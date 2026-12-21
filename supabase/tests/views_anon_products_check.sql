-- Views/anon/products-scope check (migration 212). This is not a migration.
--
-- Run in a Postgres harness AFTER installing migration 212. Builds two
-- throwaway companies (literal uuids for every id -- the anon block must
-- not subselect anything, because anon can no longer read any public
-- table), exercises the three _public views, the products RLS branches,
-- and the journey_interactions company_id backfill, all inside a
-- transaction that rolls back. Every assertion raises on failure.
--
-- Roles anon, authenticated and service_role are used directly -- the
-- Supabase harness provides them.

begin;

-- ==================================================================
-- Fixtures (literal uuids; see variable names in comments)
--   ca = aaaa2101-0000-4000-8000-000000000001   (company A)
--   cb = aaaa2102-0000-4000-8000-000000000002   (company B)
-- ==================================================================

insert into public.companies (id, name, business_timezone, managers_can_edit_products)
values
  ('aaaa2101-0000-4000-8000-000000000001', '__va_a__', 'America/Denver', true),
  ('aaaa2102-0000-4000-8000-000000000002', '__va_b__', 'America/Chicago', true);

insert into public.stores (id, company_id, name, street_address, city, state, zip_code)
values
  ('aaaa2111-0000-4000-8000-000000000001',
   'aaaa2101-0000-4000-8000-000000000001',
   '__va_a_store__', '100 Store St', 'Denver', 'CO', '80202'),
  ('aaaa2112-0000-4000-8000-000000000002',
   'aaaa2102-0000-4000-8000-000000000002',
   '__va_b_store__', '200 Store St', 'Chicago', 'IL', '60601');

insert into auth.users (
  id, email, raw_app_meta_data, raw_user_meta_data, created_at
) values
  ('aaaa2121-0000-4000-8000-000000000001',
   '__va_a_owner__@example.com', '{}'::jsonb, '{}'::jsonb, now()),
  ('aaaa2122-0000-4000-8000-000000000002',
   '__va_b_owner__@example.com', '{}'::jsonb, '{}'::jsonb, now()),
  ('aaaa2123-0000-4000-8000-000000000003',
   '__va_a_mgr__@example.com', '{}'::jsonb, '{}'::jsonb, now()),
  ('aaaa2124-0000-4000-8000-000000000004',
   '__va_a_sales__@example.com', '{}'::jsonb, '{}'::jsonb, now());

insert into public.employees (home_store_id, first_name, role, auth_user_id)
values
  ('aaaa2111-0000-4000-8000-000000000001',
   '__va_a_owner__', 'owner', 'aaaa2121-0000-4000-8000-000000000001'),
  ('aaaa2112-0000-4000-8000-000000000002',
   '__va_b_owner__', 'owner', 'aaaa2122-0000-4000-8000-000000000002'),
  ('aaaa2111-0000-4000-8000-000000000001',
   '__va_a_mgr__', 'manager', 'aaaa2123-0000-4000-8000-000000000003'),
  ('aaaa2111-0000-4000-8000-000000000001',
   '__va_a_sales__', 'sales', 'aaaa2124-0000-4000-8000-000000000004');

insert into public.products (id, company_id, sku, item_name, cost, price)
values
  ('aaaa2151-0000-4000-8000-000000000001',
   'aaaa2101-0000-4000-8000-000000000001',
   'VA-A1', 'VA Prod A', 100, 200),
  ('aaaa2152-0000-4000-8000-000000000002',
   'aaaa2102-0000-4000-8000-000000000002',
   'VA-B1', 'VA Prod B', 50, 90);

insert into public.customers (
  id, first_name, last_name, phone, email,
  street_address, city, state, zip_code, company_id
) values
  ('aaaa2131-0000-4000-8000-000000000001',
   'VA', 'CustA', '1', 'va-ca@example.com',
   '1 Co St', 'Denver', 'CO', '80202',
   'aaaa2101-0000-4000-8000-000000000001'),
  ('aaaa2132-0000-4000-8000-000000000002',
   'VA', 'CustB', '2', 'va-cb@example.com',
   '2 Co St', 'Chicago', 'IL', '60601',
   'aaaa2102-0000-4000-8000-000000000002');

insert into public.sleep_journeys (id, customer_id, store_id, fulfillment_type)
values
  ('aaaa2141-0000-4000-8000-000000000001',
   'aaaa2131-0000-4000-8000-000000000001',
   'aaaa2111-0000-4000-8000-000000000001', 'pickup'),
  ('aaaa2142-0000-4000-8000-000000000002',
   'aaaa2132-0000-4000-8000-000000000002',
   'aaaa2112-0000-4000-8000-000000000002', 'pickup');

-- Legacy-shaped rows: company_id NULL, resolvable via the journey's store.
insert into public.journey_interactions (
  journey_id, customer_id, interaction_type, channel, direction,
  summary, company_id
) values
  ('aaaa2141-0000-4000-8000-000000000001',
   'aaaa2131-0000-4000-8000-000000000001',
   'internal_note', 'internal', 'internal', '__va_null_co_a__', null),
  ('aaaa2142-0000-4000-8000-000000000002',
   'aaaa2132-0000-4000-8000-000000000002',
   'internal_note', 'internal', 'internal', '__va_null_co_b__', null);

-- ==================================================================
-- Backfill: the migration's UPDATE, run here so the fixture rows prove
-- the resolution (the real install already ran it; rows inserted after
-- install must be covered by the same statement).
-- ==================================================================

update public.journey_interactions ji
set company_id = s.company_id
from public.sleep_journeys j
join public.stores s on s.id = j.store_id
where ji.journey_id = j.id
  and ji.company_id is null;

do $$
declare
  v_got uuid;
begin
  select company_id into v_got from public.journey_interactions
   where summary = '__va_null_co_a__';
  if v_got is distinct from 'aaaa2101-0000-4000-8000-000000000001'::uuid then
    raise exception 'backfill: A row has company_id %', v_got;
  end if;
  select company_id into v_got from public.journey_interactions
   where summary = '__va_null_co_b__';
  if v_got is distinct from 'aaaa2102-0000-4000-8000-000000000002'::uuid then
    raise exception 'backfill: B row has company_id %', v_got;
  end if;
end $$;

-- ==================================================================
-- Anon: no read or write on the views, no read on base tables
-- (literal uuids only -- anon cannot read any public table to look
-- anything up).
-- ==================================================================

set role anon;

do $$
declare
  v_ca uuid := 'aaaa2101-0000-4000-8000-000000000001';
  v_blocked boolean;
begin
  v_blocked := false;
  begin
    perform 1 from public.products_public limit 1;
  exception when others then v_blocked := true;
  end;
  if not v_blocked then
    raise exception 'anon can still SELECT products_public';
  end if;

  v_blocked := false;
  begin
    insert into public.products_public (company_id, sku, item_name)
    values (v_ca, 'VA-ANON', 'anon product');
  exception when others then v_blocked := true;
  end;
  if not v_blocked then
    raise exception 'anon INSERT into products_public was not rejected';
  end if;

  v_blocked := false;
  begin
    update public.products_public set item_name = 'anon write';
  exception when others then v_blocked := true;
  end;
  if not v_blocked then
    raise exception 'anon UPDATE on products_public was not rejected';
  end if;

  v_blocked := false;
  begin
    delete from public.products_public;
  exception when others then v_blocked := true;
  end;
  if not v_blocked then
    raise exception 'anon DELETE on products_public was not rejected';
  end if;

  -- Blanket revoke: a base table must be unreadable too.
  v_blocked := false;
  begin
    perform 1 from public.stores limit 1;
  exception when others then v_blocked := true;
  end;
  if not v_blocked then
    raise exception 'anon can still SELECT public.stores';
  end if;

  v_blocked := false;
  begin
    perform 1 from public.inventory_positions_public limit 1;
  exception when others then v_blocked := true;
  end;
  if not v_blocked then
    raise exception 'anon can still SELECT inventory_positions_public';
  end if;
end $$;

reset role;

-- ==================================================================
-- Owner of company A
-- ==================================================================

select set_config('request.jwt.claim.sub',
  'aaaa2121-0000-4000-8000-000000000001', true);
select set_config('request.jwt.claims',
  json_build_object('sub','aaaa2121-0000-4000-8000-000000000001')::text, true);
set role authenticated;

do $$
declare
  v_ca uuid := 'aaaa2101-0000-4000-8000-000000000001';
  v_cb uuid := 'aaaa2102-0000-4000-8000-000000000002';
  v_count int;
  v_blocked boolean;
  v_id uuid;
begin
  -- products scoped to own company on SELECT
  if exists (select 1 from public.products where company_id <> v_ca) then
    raise exception 'owner A can see another company''s products';
  end if;
  select count(*) into v_count from public.products;
  if v_count < 1 then
    raise exception 'owner A cannot see its own products';
  end if;

  -- views still readable, company-scoped
  select count(*) into v_count from public.products_public;
  if v_count < 1 then
    raise exception 'owner A cannot SELECT products_public';
  end if;
  if exists (select 1 from public.products_public where company_id <> v_ca) then
    raise exception 'products_public leaks another company to owner A';
  end if;

  -- every write on every one of the three views is refused
  v_blocked := false;
  begin
    insert into public.products_public (company_id, sku, item_name)
    values (v_ca, 'VA-X', 'x');
  exception when others then v_blocked := true;
  end;
  if not v_blocked then
    raise exception 'authenticated INSERT into products_public allowed';
  end if;
  v_blocked := false;
  begin
    update public.products_public set item_name = 'x';
  exception when others then v_blocked := true;
  end;
  if not v_blocked then
    raise exception 'authenticated UPDATE on products_public allowed';
  end if;
  v_blocked := false;
  begin
    delete from public.products_public;
  exception when others then v_blocked := true;
  end;
  if not v_blocked then
    raise exception 'authenticated DELETE on products_public allowed';
  end if;

  v_blocked := false;
  begin
    insert into public.inventory_positions_public (id)
    values (gen_random_uuid());
  exception when others then v_blocked := true;
  end;
  if not v_blocked then
    raise exception 'authenticated INSERT into inventory_positions_public allowed';
  end if;
  v_blocked := false;
  begin
    update public.inventory_positions_public set id = id;
  exception when others then v_blocked := true;
  end;
  if not v_blocked then
    raise exception 'authenticated UPDATE on inventory_positions_public allowed';
  end if;
  v_blocked := false;
  begin
    delete from public.inventory_positions_public;
  exception when others then v_blocked := true;
  end;
  if not v_blocked then
    raise exception 'authenticated DELETE on inventory_positions_public allowed';
  end if;

  v_blocked := false;
  begin
    insert into public.inventory_count_items_public (id)
    values (gen_random_uuid());
  exception when others then v_blocked := true;
  end;
  if not v_blocked then
    raise exception 'authenticated INSERT into inventory_count_items_public allowed';
  end if;
  v_blocked := false;
  begin
    update public.inventory_count_items_public set id = id;
  exception when others then v_blocked := true;
  end;
  if not v_blocked then
    raise exception 'authenticated UPDATE on inventory_count_items_public allowed';
  end if;
  v_blocked := false;
  begin
    delete from public.inventory_count_items_public;
  exception when others then v_blocked := true;
  end;
  if not v_blocked then
    raise exception 'authenticated DELETE on inventory_count_items_public allowed';
  end if;

  -- owner A: own-company write works, cross-company is refused
  insert into public.products (company_id, sku, item_name)
  values (v_ca, 'VA-A2', 'VA Prod A2')
  returning id into v_id;
  update public.products set price = 210 where id = v_id;

  v_blocked := false;
  begin
    insert into public.products (company_id, sku, item_name)
    values (v_cb, 'VA-INJ', 'cross-company product');
  exception when others then v_blocked := true;
  end;
  if not v_blocked then
    raise exception 'owner A inserted a product into company B';
  end if;

  update public.products set price = 1 where sku = 'VA-B1';
  get diagnostics v_count = row_count;
  if v_count <> 0 then
    raise exception 'owner A updated a company B product';
  end if;
end $$;

reset role;

-- ==================================================================
-- Owner of company B (reverse checks)
-- ==================================================================

select set_config('request.jwt.claim.sub',
  'aaaa2122-0000-4000-8000-000000000002', true);
select set_config('request.jwt.claims',
  json_build_object('sub','aaaa2122-0000-4000-8000-000000000002')::text, true);
set role authenticated;

do $$
declare
  v_ca uuid := 'aaaa2101-0000-4000-8000-000000000001';
  v_cb uuid := 'aaaa2102-0000-4000-8000-000000000002';
  v_count int;
  v_blocked boolean;
begin
  if exists (select 1 from public.products where company_id <> v_cb) then
    raise exception 'owner B can see another company''s products';
  end if;
  if exists (select 1 from public.products_public where company_id <> v_cb) then
    raise exception 'products_public leaks another company to owner B';
  end if;

  v_blocked := false;
  begin
    insert into public.products (company_id, sku, item_name)
    values (v_ca, 'VA-INJ2', 'cross-company product');
  exception when others then v_blocked := true;
  end;
  if not v_blocked then
    raise exception 'owner B inserted a product into company A';
  end if;

  update public.products set price = 1 where sku = 'VA-A1';
  get diagnostics v_count = row_count;
  if v_count <> 0 then
    raise exception 'owner B updated a company A product';
  end if;
end $$;

reset role;

-- ==================================================================
-- Manager of company A: managers_can_edit_products = true -> allowed
-- ==================================================================

select set_config('request.jwt.claim.sub',
  'aaaa2123-0000-4000-8000-000000000003', true);
select set_config('request.jwt.claims',
  json_build_object('sub','aaaa2123-0000-4000-8000-000000000003')::text, true);
set role authenticated;

do $$
declare
  v_ca uuid := 'aaaa2101-0000-4000-8000-000000000001';
  v_cb uuid := 'aaaa2102-0000-4000-8000-000000000002';
  v_blocked boolean;
  v_id uuid;
begin
  insert into public.products (company_id, sku, item_name)
  values (v_ca, 'VA-M1', 'manager product')
  returning id into v_id;
  update public.products set price = 55 where id = v_id;

  -- manager still cannot write into another company even with the toggle
  v_blocked := false;
  begin
    insert into public.products (company_id, sku, item_name)
    values (v_cb, 'VA-MINJ', 'manager cross-company');
  exception when others then v_blocked := true;
  end;
  if not v_blocked then
    raise exception 'manager inserted a product into company B';
  end if;
end $$;

reset role;

-- Toggle off, then the same insert must be refused.
update public.companies set managers_can_edit_products = false
where id = 'aaaa2101-0000-4000-8000-000000000001';

select set_config('request.jwt.claim.sub',
  'aaaa2123-0000-4000-8000-000000000003', true);
select set_config('request.jwt.claims',
  json_build_object('sub','aaaa2123-0000-4000-8000-000000000003')::text, true);
set role authenticated;

do $$
declare
  v_ca uuid := 'aaaa2101-0000-4000-8000-000000000001';
  v_blocked boolean;
begin
  v_blocked := false;
  begin
    insert into public.products (company_id, sku, item_name)
    values (v_ca, 'VA-M2', 'manager denied product');
  exception when others then v_blocked := true;
  end;
  if not v_blocked then
    raise exception 'manager wrote a product with the toggle OFF';
  end if;
end $$;

reset role;

-- ==================================================================
-- Salesperson of company A: no base-table access, products_public only,
-- cost masked to NULL.
-- ==================================================================

select set_config('request.jwt.claim.sub',
  'aaaa2124-0000-4000-8000-000000000004', true);
select set_config('request.jwt.claims',
  json_build_object('sub','aaaa2124-0000-4000-8000-000000000004')::text, true);
set role authenticated;

do $$
declare
  v_ca uuid := 'aaaa2101-0000-4000-8000-000000000001';
  v_count int;
  v_cost numeric;
begin
  select count(*) into v_count from public.products;
  if v_count <> 0 then
    raise exception 'salesperson can read products base table (%)', v_count;
  end if;

  select count(*) into v_count from public.products_public;
  if v_count < 1 then
    raise exception 'salesperson cannot read products_public';
  end if;
  if exists (select 1 from public.products_public where company_id <> v_ca) then
    raise exception 'products_public leaks another company to sales';
  end if;

  select cost into v_cost from public.products_public where sku = 'VA-A1';
  if v_cost is not null then
    raise exception 'salesperson sees product cost %', v_cost;
  end if;
end $$;

reset role;

-- ==================================================================
-- service_role still reads the views
-- ==================================================================

set role service_role;

do $$
declare
  v_count int;
begin
  select count(*) into v_count from public.products_public;
  if v_count < 1 then
    raise exception 'service_role cannot read products_public';
  end if;
end $$;

reset role;

rollback;
