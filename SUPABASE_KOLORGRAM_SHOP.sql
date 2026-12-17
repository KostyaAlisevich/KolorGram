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
