-- KolorGram: support ticket closing + coin shop
-- Safe to run repeatedly. Does not delete existing data.

create or replace function public.kg_close_support_ticket(p_ticket_id uuid)
returns void language plpgsql security definer set search_path = pg_catalog, public as $$
declare v_owner uuid; v_role text;
begin
 if auth.uid() is null then raise exception 'Требуется авторизация'; end if;
 select user_id into v_owner from public.support_tickets where id=p_ticket_id for update;
 if not found then raise exception 'Обращение не найдено'; end if;
 select coalesce(role,'user') into v_role from public.profiles where id=auth.uid();
 if auth.uid() <> v_owner and coalesce(v_role,'user') not in ('creator','deputy','admin','senior_moderator','moderator','support') then raise exception 'Нет доступа к этому обращению'; end if;
 update public.support_tickets set status='closed' where id=p_ticket_id;
end; $$;
revoke all on function public.kg_close_support_ticket(uuid) from public, anon;
grant execute on function public.kg_close_support_ticket(uuid) to authenticated;

create table if not exists public.kg_coin_balances (
 user_id uuid primary key references auth.users(id) on delete cascade,
 balance bigint not null default 0 check(balance>=0),
 updated_at timestamptz not null default now()
);
create table if not exists public.kg_coin_ledger (
 id uuid primary key default gen_random_uuid(),
 user_id uuid not null references auth.users(id) on delete cascade,
 actor_id uuid references auth.users(id) on delete set null,
 amount bigint not null check(amount<>0),
 reason text not null default 'Операция с коинами',
 created_at timestamptz not null default now()
);

-- Upgrade an existing ledger table created by an older schema.
alter table public.kg_coin_ledger
 add column if not exists actor_id uuid references auth.users(id) on delete set null;
create index if not exists kg_coin_ledger_user_created_idx on public.kg_coin_ledger(user_id,created_at desc);
alter table public.kg_coin_balances enable row level security;
alter table public.kg_coin_ledger enable row level security;
drop policy if exists kg_coin_balances_read_own on public.kg_coin_balances;
create policy kg_coin_balances_read_own on public.kg_coin_balances for select to authenticated using(user_id=auth.uid());
drop policy if exists kg_coin_ledger_read_own on public.kg_coin_ledger;
create policy kg_coin_ledger_read_own on public.kg_coin_ledger for select to authenticated using(user_id=auth.uid());
revoke all on public.kg_coin_balances from anon,authenticated;
grant select on public.kg_coin_balances to authenticated;
revoke all on public.kg_coin_ledger from anon,authenticated;
grant select on public.kg_coin_ledger to authenticated;

create or replace function public.kg_issue_coins(p_target_user_id uuid,p_amount bigint,p_reason text default 'Начисление от администрации')
returns bigint language plpgsql security definer set search_path = pg_catalog, public as $$
declare v_role text; v_balance bigint; v_reason text;
begin
 if auth.uid() is null then raise exception 'Требуется авторизация'; end if;
 select coalesce(role,'user') into v_role from public.profiles where id=auth.uid();
 if coalesce(v_role,'user') not in ('creator','deputy') then raise exception 'Выдавать коины могут только создатель и заместитель создателя'; end if;
 if p_amount is null or p_amount<1 or p_amount>1000000 then raise exception 'Количество должно быть от 1 до 1000000'; end if;
 if not exists(select 1 from public.profiles where id=p_target_user_id) then raise exception 'Пользователь не найден'; end if;
 v_reason:=left(coalesce(nullif(trim(p_reason),''),'Начисление от администрации'),160);
 insert into public.kg_coin_balances(user_id,balance) values(p_target_user_id,p_amount)
 on conflict(user_id) do update set balance=public.kg_coin_balances.balance+excluded.balance,updated_at=now() returning balance into v_balance;
 insert into public.kg_coin_ledger(user_id,actor_id,amount,reason) values(p_target_user_id,auth.uid(),p_amount,v_reason);
 return v_balance;
end; $$;
revoke all on function public.kg_issue_coins(uuid,bigint,text) from public,anon;
grant execute on function public.kg_issue_coins(uuid,bigint,text) to authenticated;
