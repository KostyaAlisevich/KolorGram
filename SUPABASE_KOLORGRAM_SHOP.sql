-- KOLORGRAM SHOP CATALOG
-- Run after SUPABASE_COINS_AND_SUPPORT_CLOSE.sql.
-- Does not delete existing user or coin data.
-- Safe to run more than once.

create table if not exists public.kg_shop_products (
  id uuid primary key default gen_random_uuid(),
  name text not null check (char_length(name) between 1 and 80),
  description text not null default '',
  price bigint not null check (price > 0 and price <= 100000000),
  image_url text,
  stock integer default null check (stock is null or stock >= 0),
  is_active boolean not null default true,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);

create table if not exists public.kg_shop_purchases (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null references auth.users(id) on delete cascade,
  product_id uuid references public.kg_shop_products(id) on delete set null,
  product_name text not null,
  price bigint not null check (price > 0),
  created_at timestamptz not null default now()
);

-- Keep updated_at current when the creator edits a product.
create or replace function public.kg_shop_update_timestamp()
returns trigger
language plpgsql
set search_path = public
as $$
begin
  new.updated_at := now();
  return new;
end;
$$;

drop trigger if exists kg_shop_products_updated on public.kg_shop_products;
create trigger kg_shop_products_updated
before update on public.kg_shop_products
for each row execute function public.kg_shop_update_timestamp();

alter table public.kg_shop_products enable row level security;
alter table public.kg_shop_purchases enable row level security;

drop policy if exists "kg_shop_products_read" on public.kg_shop_products;
create policy "kg_shop_products_read"
on public.kg_shop_products
for select to authenticated
using (
  is_active = true
  or exists (
    select 1 from public.profiles
    where id = auth.uid() and role = 'creator'
  )
);

drop policy if exists "kg_shop_products_creator_manage" on public.kg_shop_products;
create policy "kg_shop_products_creator_manage"
on public.kg_shop_products
for all to authenticated
using (
  exists (
    select 1 from public.profiles
    where id = auth.uid() and role = 'creator'
  )
)
with check (
  exists (
    select 1 from public.profiles
    where id = auth.uid() and role = 'creator'
  )
);

drop policy if exists "kg_shop_purchases_read_own" on public.kg_shop_purchases;
create policy "kg_shop_purchases_read_own"
on public.kg_shop_purchases
for select to authenticated
using (user_id = auth.uid());

grant select, insert, update on public.kg_shop_products to authenticated;
grant select on public.kg_shop_purchases to authenticated;

create or replace function public.kg_buy_shop_product(p_product_id uuid)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_user_id uuid;
  v_product public.kg_shop_products%rowtype;
  v_balance bigint;
begin
  v_user_id := auth.uid();

  if v_user_id is null then
    raise exception 'Необходима авторизация';
  end if;

  select *
    into v_product
  from public.kg_shop_products
  where id = p_product_id and is_active = true
  for update;

  if not found then
    raise exception 'Товар не найден или недоступен';
  end if;

  if v_product.stock is not null and v_product.stock <= 0 then
    raise exception 'Товар закончился';
  end if;

  select balance
    into v_balance
  from public.kg_coin_balances
  where user_id = v_user_id
  for update;

  if not found or v_balance < v_product.price then
    raise exception 'Недостаточно коинов';
  end if;

  update public.kg_coin_balances
  set balance = balance - v_product.price,
      updated_at = now()
  where user_id = v_user_id;

  insert into public.kg_coin_ledger (user_id, actor_id, amount, reason)
  values (v_user_id, null, -v_product.price, 'Покупка: ' || v_product.name);

  insert into public.kg_shop_purchases (user_id, product_id, product_name, price)
  values (v_user_id, v_product.id, v_product.name, v_product.price);

  if v_product.stock is not null then
    update public.kg_shop_products
    set stock = stock - 1, updated_at = now()
    where id = v_product.id;
  end if;

  return jsonb_build_object(
    'success', true,
    'product', v_product.name,
    'spent', v_product.price,
    'balance', v_balance - v_product.price
  );
end;
$$;

revoke all on function public.kg_buy_shop_product(uuid) from public;
grant execute on function public.kg_buy_shop_product(uuid) to authenticated;


-- Shop product inventory and gifting of already purchased shop items.
-- Existing purchases are migrated into inventory once; purchase history is preserved.
create table if not exists public.kg_shop_inventory (
 id uuid primary key default gen_random_uuid(),
 user_id uuid not null references auth.users(id) on delete cascade,
 product_id uuid not null,
 product_name text not null,
 image_url text,
 price bigint not null check(price > 0),
 quantity integer not null default 0 check(quantity >= 0),
 updated_at timestamptz not null default now(),
 unique(user_id,product_id)
);
create index if not exists kg_shop_inventory_user_idx
 on public.kg_shop_inventory(user_id);

alter table public.kg_shop_inventory enable row level security;
drop policy if exists kg_shop_inventory_read_own on public.kg_shop_inventory;
create policy kg_shop_inventory_read_own
 on public.kg_shop_inventory for select to authenticated
 using(user_id=auth.uid());
revoke all on public.kg_shop_inventory from anon,authenticated;
grant select on public.kg_shop_inventory to authenticated;

-- Backfill all historical shop purchases, without deleting purchase history.
insert into public.kg_shop_inventory(user_id,product_id,product_name,image_url,price,quantity,updated_at)
select p.user_id,p.product_id,
       max(p.product_name),
       max(pr.image_url),
       max(p.price),
       count(*)::integer,
       now()
from public.kg_shop_purchases p
left join public.kg_shop_products pr on pr.id=p.product_id
where p.product_id is not null
group by p.user_id,p.product_id
on conflict(user_id,product_id) do nothing;

create or replace function public.kg_send_owned_shop_product(
 p_recipient_id uuid,
 p_product_id uuid,
 p_message text default '',
 p_is_private boolean default false
) returns jsonb
language plpgsql
security definer
set search_path=pg_catalog,public
as $$
declare
 v_sender uuid:=auth.uid();
 v_item public.kg_shop_inventory%rowtype;
 v_transfer_id uuid;
begin
 if v_sender is null then raise exception 'Требуется авторизация'; end if;
 if p_recipient_id is null or p_recipient_id=v_sender then raise exception 'Выберите другого пользователя'; end if;
 if not exists(select 1 from public.profiles where id=p_recipient_id) then raise exception 'Получатель не найден'; end if;
 select * into v_item
 from public.kg_shop_inventory
 where user_id=v_sender and product_id=p_product_id and quantity>0
 for update;
 if not found then raise exception 'Этого товара нет в инвентаре'; end if;
 if v_item.quantity=1 then
  delete from public.kg_shop_inventory where id=v_item.id;
 else
  update public.kg_shop_inventory
  set quantity=quantity-1,updated_at=now()
  where id=v_item.id;
 end if;
 insert into public.kg_gift_transfers(
  sender_id,recipient_id,gift_id,gift_name,gift_image_url,gift_rarity,
  price,message,is_private
 ) values(
  v_sender,p_recipient_id,null,v_item.product_name,coalesce(v_item.image_url,''),
  'common',v_item.price,left(coalesce(p_message,''),180),coalesce(p_is_private,false)
 ) returning id into v_transfer_id;
 return jsonb_build_object(
  'success',true,'transfer_id',v_transfer_id,
  'gift_name',v_item.product_name,'quantity',greatest(v_item.quantity-1,0)
 );
end;
$$;
revoke all on function public.kg_send_owned_shop_product(uuid,uuid,text,boolean) from public,anon;
grant execute on function public.kg_send_owned_shop_product(uuid,uuid,text,boolean) to authenticated;


-- Updated purchase function: every new shop purchase also adds one inventory item.
create or replace function public.kg_buy_shop_product(p_product_id uuid)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_user_id uuid;
  v_product public.kg_shop_products%rowtype;
  v_balance bigint;
begin
  v_user_id := auth.uid();
  if v_user_id is null then raise exception 'Необходима авторизация'; end if;

  select * into v_product
  from public.kg_shop_products
  where id = p_product_id and is_active = true
  for update;
  if not found then raise exception 'Товар не найден или недоступен'; end if;
  if v_product.stock is not null and v_product.stock <= 0 then
    raise exception 'Товар закончился';
  end if;

  select balance into v_balance
  from public.kg_coin_balances
  where user_id = v_user_id
  for update;
  if not found or v_balance < v_product.price then
    raise exception 'Недостаточно коинов';
  end if;

  update public.kg_coin_balances
  set balance = balance - v_product.price, updated_at = now()
  where user_id = v_user_id;

  insert into public.kg_coin_ledger(user_id,actor_id,amount,reason)
  values(v_user_id,null,-v_product.price,'Покупка: '||v_product.name);

  insert into public.kg_shop_purchases(user_id,product_id,product_name,price)
  values(v_user_id,v_product.id,v_product.name,v_product.price);

  insert into public.kg_shop_inventory(user_id,product_id,product_name,image_url,price,quantity,updated_at)
  values(v_user_id,v_product.id,v_product.name,v_product.image_url,v_product.price,1,now())
  on conflict(user_id,product_id) do update
  set quantity=public.kg_shop_inventory.quantity+1,
      product_name=excluded.product_name,
      image_url=excluded.image_url,
      price=excluded.price,
      updated_at=now();

  if v_product.stock is not null then
    update public.kg_shop_products
    set stock=stock-1,updated_at=now()
    where id=v_product.id;
  end if;

  return jsonb_build_object(
    'success',true,'product',v_product.name,
    'spent',v_product.price,'balance',v_balance-v_product.price
  );
end;
$$;
revoke all on function public.kg_buy_shop_product(uuid) from public;
grant execute on function public.kg_buy_shop_product(uuid) to authenticated;
