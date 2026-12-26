-- Kryptony Supermarket: offer prices, loyalty points and M-Pesa codes.
-- Run once in the Supabase dashboard under SQL Editor. Safe to run again.
--
-- Assumes the tables the original page already uses:
--   products (id, barcode, name, cost, price, vat text, qty, min_qty)
--   sales (id, created_at, total, method, vat)
--   sale_items (sale_id, name, qty, price [, product_id])
-- and that the existing restock(product, amount) function is kept.

alter table public.products
  add column if not exists offer numeric(12,2) not null default 0;

alter table public.sales
  add column if not exists phone text not null default '',
  add column if not exists mpesa_code text not null default '',
  add column if not exists points_used integer not null default 0,
  add column if not exists points_earned integer not null default 0,
  add column if not exists points_balance integer not null default 0;

-- Stops one M-Pesa payment being used for two sales, even if two tills submit it together
create unique index if not exists sales_mpesa_code_unique on public.sales (mpesa_code) where mpesa_code <> '';

create table if not exists public.customers (
  phone text primary key check (phone ~ '^0[17][0-9]{8}$'),
  points integer not null default 0 check (points >= 0)
);

-- Staff can read balances. Only create_sale_v2 below can change them.
alter table public.customers enable row level security;
drop policy if exists "staff read customers" on public.customers;
create policy "staff read customers" on public.customers
  for select to authenticated using (true);

create or replace function public.create_sale_v2(
  cart jsonb,
  pay_method text,
  loyalty_phone text default '',
  redeem boolean default false,
  mpesa text default ''
) returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  line record;
  p public.products;
  v_phone text := trim(coalesce(loyalty_phone, ''));
  v_code text := upper(trim(coalesce(mpesa, '')));
  v_sale public.sales;
  v_items jsonb := '[]'::jsonb;
  v_price numeric;
  v_gross numeric := 0;
  v_vat_raw numeric := 0;
  v_balance integer := 0;
  v_used integer := 0;
  v_earned integer := 0;
  v_total numeric;
  v_vat numeric;
  v_has_product_id boolean;
begin
  if auth.uid() is null then raise exception 'Not signed in'; end if;
  if pay_method not in ('Cash', 'M-Pesa') then raise exception 'Unknown payment method'; end if;
  if jsonb_typeof(cart) <> 'array' or jsonb_array_length(cart) = 0 then raise exception 'Cart is empty'; end if;
  if v_phone <> '' and v_phone !~ '^0[17][0-9]{8}$' then raise exception 'Invalid loyalty phone number'; end if;
  if pay_method <> 'M-Pesa' then v_code := ''; end if;
  if pay_method = 'M-Pesa' and v_code !~ '^[A-Z0-9]{10}$' then raise exception 'Enter the 10-character M-Pesa code'; end if;
  if v_code <> '' and exists (select 1 from public.sales where mpesa_code = v_code) then
    raise exception 'That M-Pesa code was already used on another sale';
  end if;

  select exists (
    select 1 from information_schema.columns
    where table_schema = 'public' and table_name = 'sale_items' and column_name = 'product_id'
  ) into v_has_product_id;

  insert into public.sales (method, total, vat) values (pay_method, 0, 0) returning * into v_sale;

  for line in
    select e->>'id' as id, sum((e->>'qty')::integer) as qty
    from jsonb_array_elements(cart) e
    group by 1
    order by 1
  loop
    if line.qty is null or line.qty < 1 then raise exception 'Bad quantity'; end if;

    select * into p from public.products where id::text = line.id for update;
    if not found then raise exception 'A product in the cart no longer exists'; end if;
    if p.qty < line.qty then raise exception 'Only % left of %', p.qty, p.name; end if;

    -- Price comes from the database, never from the browser
    v_price := case when p.offer > 0 and p.offer < p.price then p.offer else p.price end;
    v_gross := v_gross + v_price * line.qty;
    if p.vat = '16' then v_vat_raw := v_vat_raw + round(v_price * line.qty * 16 / 116, 2); end if;

    update public.products set qty = qty - line.qty where id = p.id;

    if v_has_product_id then
      execute 'insert into public.sale_items (sale_id, product_id, name, qty, price) values ($1, $2, $3, $4, $5)'
        using v_sale.id, p.id, p.name, line.qty, v_price;
    else
      execute 'insert into public.sale_items (sale_id, name, qty, price) values ($1, $2, $3, $4)'
        using v_sale.id, p.name, line.qty, v_price;
    end if;
    v_items := v_items || jsonb_build_object('name', p.name, 'qty', line.qty, 'price', v_price);
  end loop;

  if v_phone <> '' then
    insert into public.customers (phone) values (v_phone) on conflict do nothing;
    select points into v_balance from public.customers where phone = v_phone for update;
    if redeem then v_used := least(v_balance, floor(v_gross)::integer); end if;
  end if;

  v_total := v_gross - v_used;
  if v_phone <> '' then v_earned := floor(v_total / 100)::integer; end if;
  v_vat := case when v_gross > 0 then round(v_vat_raw * v_total / v_gross, 2) else 0 end;

  if v_phone <> '' then
    update public.customers set points = v_balance - v_used + v_earned where phone = v_phone;
  end if;

  update public.sales
  set total = v_total, vat = v_vat, phone = v_phone, mpesa_code = v_code,
      points_used = v_used, points_earned = v_earned,
      points_balance = case when v_phone <> '' then v_balance - v_used + v_earned else 0 end
  where id = v_sale.id
  returning * into v_sale;

  return jsonb_build_object(
    'id', v_sale.id, 'created_at', v_sale.created_at, 'method', pay_method,
    'total', v_total, 'vat', v_vat, 'phone', v_phone, 'code', v_code,
    'used', v_used, 'earned', v_earned, 'points', v_sale.points_balance, 'items', v_items
  );
end;
$$;

revoke all on function public.create_sale_v2(jsonb, text, text, boolean, text) from public, anon;
grant execute on function public.create_sale_v2(jsonb, text, text, boolean, text) to authenticated;
