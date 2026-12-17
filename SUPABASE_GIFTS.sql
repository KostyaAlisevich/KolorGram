-- KolorGram Gifts: catalog, transfers, privacy and secure coin charging.
-- Run after SUPABASE_COINS_AND_SUPPORT_CLOSE.sql. Safe to run repeatedly.

create table if not exists public.kg_gifts (
 id uuid primary key default gen_random_uuid(),
 name text not null check (char_length(name) between 1 and 80),
 description text not null default '',
 image_url text not null,
 price bigint not null check (price > 0 and price <= 100000000),
 rarity text not null default 'common' check (rarity in ('common','rare','epic','legendary')),
 is_active boolean not null default true,
 created_at timestamptz not null default now(),
 updated_at timestamptz not null default now()
);

create table if not exists public.kg_gift_transfers (
 id uuid primary key default gen_random_uuid(),
 sender_id uuid not null references auth.users(id) on delete cascade,
 recipient_id uuid not null references auth.users(id) on delete cascade,
 gift_id uuid references public.kg_gifts(id) on delete set null,
 gift_name text not null,
 gift_image_url text not null,
 gift_rarity text not null default 'common',
 price bigint not null check(price > 0),
 message text not null default '',
 is_private boolean not null default false,
 created_at timestamptz not null default now(),
 constraint kg_gift_message_len check(char_length(message) <= 180)
);

create index if not exists kg_gift_transfers_recipient_idx
 on public.kg_gift_transfers(recipient_id,created_at desc);
create index if not exists kg_gift_transfers_sender_idx
 on public.kg_gift_transfers(sender_id,created_at desc);

alter table public.kg_gifts enable row level security;
alter table public.kg_gift_transfers enable row level security;

drop policy if exists kg_gifts_read_active on public.kg_gifts;
create policy kg_gifts_read_active on public.kg_gifts
 for select to authenticated
 using(is_active or exists(select 1 from public.profiles p where p.id=auth.uid() and p.role='creator'));

drop policy if exists kg_gifts_creator_manage on public.kg_gifts;
create policy kg_gifts_creator_manage on public.kg_gifts
 for all to authenticated
 using(exists(select 1 from public.profiles p where p.id=auth.uid() and p.role='creator'))
 with check(exists(select 1 from public.profiles p where p.id=auth.uid() and p.role='creator'));

drop policy if exists kg_gift_transfers_read_visible on public.kg_gift_transfers;
create policy kg_gift_transfers_read_visible on public.kg_gift_transfers
 for select to authenticated
 using(sender_id=auth.uid() or recipient_id=auth.uid() or (is_private=false and exists(select 1 from public.profiles p where p.id=auth.uid() and p.role='creator')));

revoke all on public.kg_gifts from anon,authenticated;
grant select,insert,update on public.kg_gifts to authenticated;
revoke all on public.kg_gift_transfers from anon,authenticated;
grant select on public.kg_gift_transfers to authenticated;

create or replace function public.kg_send_gift(
 p_recipient_id uuid,
 p_gift_id uuid,
 p_message text default '',
 p_is_private boolean default false
) returns jsonb
language plpgsql security definer set search_path=pg_catalog,public as $$
declare
 v_sender uuid:=auth.uid();
 v_gift public.kg_gifts%rowtype;
 v_balance bigint;
 v_transfer_id uuid;
 v_message text:=left(coalesce(p_message,''),180);
begin
 if v_sender is null then raise exception 'Требуется авторизация'; end if;
 if p_recipient_id is null or p_recipient_id=v_sender then raise exception 'Выберите другого пользователя'; end if;
 if not exists(select 1 from public.profiles where id=p_recipient_id) then raise exception 'Получатель не найден'; end if;
 select * into v_gift from public.kg_gifts where id=p_gift_id and is_active=true for share;
 if not found then raise exception 'Подарок недоступен'; end if;
 insert into public.kg_coin_balances(user_id,balance)
 values(v_sender,0) on conflict(user_id) do nothing;
 select balance into v_balance from public.kg_coin_balances where user_id=v_sender for update;
 if v_balance < v_gift.price then raise exception 'Недостаточно коинов'; end if;
 update public.kg_coin_balances set balance=balance-v_gift.price,updated_at=now() where user_id=v_sender;
 insert into public.kg_coin_ledger(user_id,actor_id,amount,reason)
 values(v_sender,null,-v_gift.price,'Подарок пользователю: '||v_gift.name);
 insert into public.kg_gift_transfers(sender_id,recipient_id,gift_id,gift_name,gift_image_url,gift_rarity,price,message,is_private)
 values(v_sender,p_recipient_id,v_gift.id,v_gift.name,v_gift.image_url,v_gift.rarity,v_gift.price,v_message,coalesce(p_is_private,false))
 returning id into v_transfer_id;
 return jsonb_build_object('success',true,'transfer_id',v_transfer_id,'gift_name',v_gift.name,'balance',v_balance-v_gift.price);
end; $$;

revoke all on function public.kg_send_gift(uuid,uuid,text,boolean) from public,anon;
grant execute on function public.kg_send_gift(uuid,uuid,text,boolean) to authenticated;

-- Realtime publication is optional; UI can also refresh the collection on profile open.
