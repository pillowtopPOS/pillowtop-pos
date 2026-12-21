-- Tenant-isolation check (migration 211). This is not a migration.
--
-- Run in a Postgres harness AFTER installing migration 211. It builds
-- two throwaway companies (stores incl. a warehouse + its quarantine,
-- employees with auth users, customers with journeys, cron_state rows)
-- inside a transaction that rolls back, then reads as role
-- authenticated under each user's JWT claim. Every assertion raises on
-- failure; completing both DO blocks means everything passed.
--
-- Roles authenticated and service_role are used directly -- the
-- Supabase harness provides both (service_role bypasses RLS there).

begin;

insert into public.companies (name, business_timezone)
values ('__ti_a__', 'America/Denver'), ('__ti_b__', 'America/Chicago');
insert into public.stores (company_id, name, street_address, city, state, zip_code)
select id, '__ti_a_store__', '100 Store St', 'Denver', 'CO', '80202'
from public.companies where name = '__ti_a__';
insert into public.stores (company_id, name, street_address, city, state, zip_code)
select id, '__ti_b_store__', '200 Store St', 'Chicago', 'IL', '60601'
from public.companies where name = '__ti_b__';
-- A warehouse for company A: the provision trigger auto-creates the
-- WAREHOUSE_QUARANTINE row, giving A three visible location rows.
insert into public.stores (company_id, name, location_type)
select id, '__ti_a_wh__', 'WAREHOUSE'::public.location_type
from public.companies where name = '__ti_a__';

insert into auth.users (
  id, email, raw_app_meta_data, raw_user_meta_data, created_at
) values
  ('11111111-1111-4111-8111-111111111111',
   '__ti_a_user__@example.com', '{}'::jsonb, '{}'::jsonb, now()),
  ('22222222-2222-4222-8222-222222222222',
   '__ti_b_user__@example.com', '{}'::jsonb, '{}'::jsonb, now());

insert into public.employees (home_store_id, first_name, role, auth_user_id)
select s.id, '__ti_a_user__', 'owner', '11111111-1111-4111-8111-111111111111'
from public.stores s where s.name = '__ti_a_store__';
insert into public.employees (home_store_id, first_name, role, auth_user_id)
select s.id, '__ti_b_user__', 'owner', '22222222-2222-4222-8222-222222222222'
from public.stores s where s.name = '__ti_b_store__';
-- A non-owner (sales) employee in company A for the role-side checks.
insert into auth.users (
  id, email, raw_app_meta_data, raw_user_meta_data, created_at
) values
  ('33333333-3333-4333-8333-333333333333',
   '__ti_a_sales__@example.com', '{}'::jsonb, '{}'::jsonb, now());
insert into public.employees (home_store_id, first_name, role, auth_user_id)
select s.id, '__ti_a_sales__', 'sales', '33333333-3333-4333-8333-333333333333'
from public.stores s where s.name = '__ti_a_store__';

insert into public.reservation_policies (company_id)
select id from public.companies where name in ('__ti_a__','__ti_b__');

insert into public.customers (
  first_name, last_name, phone, email,
  street_address, city, state, zip_code, company_id
)
select 'TI', 'CustA', '1', 'ti-ca@example.com',
       '1 Co St', 'Denver', 'CO', '80202', c.id
from public.companies c where c.name = '__ti_a__';
insert into public.customers (
  first_name, last_name, phone, email,
  street_address, city, state, zip_code, company_id
)
select 'TI', 'CustB', '2', 'ti-cb@example.com',
       '2 Co St', 'Chicago', 'IL', '60601', c.id
from public.companies c where c.name = '__ti_b__';

-- A journey per customer so the customers-UPDATE USING predicate passes.
insert into public.sleep_journeys (customer_id, store_id, fulfillment_type)
select cu.id, s.id, 'pickup'
from public.customers cu, public.stores s
where cu.email = 'ti-ca@example.com' and s.name = '__ti_a_store__';
insert into public.sleep_journeys (customer_id, store_id, fulfillment_type)
select cu.id, s.id, 'pickup'
from public.customers cu, public.stores s
where cu.email = 'ti-cb@example.com' and s.name = '__ti_b_store__';

insert into public.cron_state (task_name, last_run_date)
values ('transfers', current_date), ('internal_task', current_date);

-- ==================================================================
-- Company A's user
-- ==================================================================
select set_config('request.jwt.claim.sub',
  '11111111-1111-4111-8111-111111111111', true);
select set_config('request.jwt.claims',
  json_build_object('sub','11111111-1111-4111-8111-111111111111')::text, true);
set role authenticated;

do $$
declare
  v_ca uuid; v_cb uuid;
  v_cust uuid;
  v_count int;
  v_blocked boolean;
begin
  select id into v_ca from public.companies where name = '__ti_a__';
  select id into v_cb from public.companies where name = '__ti_b__';
  select id into v_cust from public.customers where email = 'ti-ca@example.com';

  -- stores: all of A's rows visible (retail + warehouse + quarantine),
  -- none of B's.
  select count(*) into v_count from public.stores;
  if v_count < 3 then
    raise exception 'A sees % stores, expected at least 3', v_count;
  end if;
  if exists (select 1 from public.stores where company_id <> v_ca) then
    raise exception 'A can see a store outside its company';
  end if;
  if not exists (select 1 from public.stores
      where company_id = v_ca and location_type = 'STORE')
     or not exists (select 1 from public.stores
      where company_id = v_ca and location_type = 'WAREHOUSE')
     or not exists (select 1 from public.stores
      where company_id = v_ca and location_type = 'WAREHOUSE_QUARANTINE') then
    raise exception 'A cannot see all of its own store types';
  end if;

  -- companies: exactly A's row.
  select count(*) into v_count from public.companies;
  if v_count <> 1 or not exists (
    select 1 from public.companies where id = v_ca) then
    raise exception 'A sees % company rows, expected exactly its own', v_count;
  end if;

  -- unit_transitions: global rules table, no read policy at all.
  select count(*) into v_count from public.unit_transitions;
  if v_count <> 0 then
    raise exception 'A sees % unit_transitions rows, expected 0', v_count;
  end if;

  -- cron_state: only the transfers row the page displays.
  select count(*) into v_count from public.cron_state;
  if v_count <> 1 or not exists (
    select 1 from public.cron_state where task_name = 'transfers') then
    raise exception 'A sees % cron_state rows, expected only transfers', v_count;
  end if;

  -- customers: an own-company update works; rewriting company_id to B
  -- is refused by the WITH CHECK.
  update public.customers set first_name = 'Renamed' where id = v_cust;

  v_blocked := false;
  begin
    update public.customers set company_id = v_cb where id = v_cust;
  exception when others then
    v_blocked := true;
  end;
  if not v_blocked then
    raise exception 'cross-company customer UPDATE was not rejected';
  end if;
  if exists (select 1 from public.customers
      where id = v_cust and company_id <> v_ca) then
    raise exception 'customer row was rewritten into another company';
  end if;

  -- --------------------------------------------------------------
  -- Write isolation (211 sections f-i): an owner inside company A
  -- can still write A's rows but can never reach or re-point B's.
  -- --------------------------------------------------------------
  declare
    v_store_a uuid := (select id from public.stores
      where name = '__ti_a_store__');
    v_store_b uuid := (select id from public.stores
      where name = '__ti_b_store__');
    v_new_store uuid;
    v_rows int;
    v_rows2 int;
  begin
    -- INSERT a store into company B: WITH CHECK rejects.
    v_blocked := false;
    begin
      insert into public.stores (company_id, name)
      values (v_cb, '__ti_evil__');
    exception when others then
      v_blocked := true;
    end;
    if not v_blocked or exists (select 1 from public.stores where name = '__ti_evil__') then
      raise exception 'A inserted a store into company B';
    end if;

    -- UPDATE a store of company B: USING hides it, 0 rows affected.
    update public.stores set name = 'hijacked' where id = v_store_b;
    get diagnostics v_rows = row_count;
    if v_rows <> 0 or exists (select 1 from public.stores where name = 'hijacked') then
      raise exception 'A updated a store of company B';
    end if;

    -- Re-point own store at company B: WITH CHECK rejects.
    v_blocked := false;
    begin
      update public.stores set company_id = v_cb where id = v_store_a;
    exception when others then
      v_blocked := true;
    end;
    if not v_blocked
       or (select company_id from public.stores where id = v_store_a) <> v_ca then
      raise exception 'A re-pointed its own store at company B';
    end if;

    -- reservation_policies: B's row untouched, own row can't be
    -- re-pointed at B.
    update public.reservation_policies set trigger_type = 'order_creation'
      where company_id = v_cb;
    get diagnostics v_rows = row_count;
    if v_rows <> 0 then
      raise exception 'A updated company B reservation_policies';
    end if;
    v_blocked := false;
    begin
      update public.reservation_policies set company_id = v_cb
        where company_id = v_ca;
    exception when others then
      v_blocked := true;
    end;
    if not v_blocked or not exists (
      select 1 from public.reservation_policies where company_id = v_ca) then
      raise exception 'A re-pointed reservation_policies at company B';
    end if;

    -- cron_state: no write path at all for signed-in users.
    v_blocked := false;
    begin
      insert into public.cron_state (task_name) values ('evil_task');
    exception when others then
      v_blocked := true;
    end;
    update public.cron_state set last_run_date = current_date - 1
      where task_name = 'transfers';
    get diagnostics v_rows = row_count;
    delete from public.cron_state where task_name = 'transfers';
    get diagnostics v_rows2 = row_count;
    if not v_blocked
       or v_rows <> 0 or v_rows2 <> 0
       or exists (select 1 from public.cron_state where task_name = 'evil_task') then
      raise exception 'A wrote to cron_state (insert blocked=%, update %, delete % rows)',
        v_blocked, v_rows, v_rows2;
    end if;

    -- The legitimate path still works: owner inserts and updates a
    -- store of their own company.
    insert into public.stores (company_id, name)
    values (v_ca, '__ti_a_store2__')
    returning id into v_new_store;
    update public.stores set name = '__ti_a_store2_renamed__'
      where id = v_new_store;
    get diagnostics v_rows = row_count;
    if v_rows <> 1 then
      raise exception 'legitimate own-company store update failed';
    end if;
  end;
end $$;

reset role;

-- ==================================================================
-- Non-owner (sales) user in company A: role checks still apply.
-- ==================================================================
select set_config('request.jwt.claim.sub',
  '33333333-3333-4333-8333-333333333333', true);
select set_config('request.jwt.claims',
  json_build_object('sub','33333333-3333-4333-8333-333333333333')::text, true);
set role authenticated;

do $$
declare
  v_ca uuid;
  v_store_a uuid;
  v_rows int;
  v_blocked boolean := false;
begin
  select id into v_ca from public.companies where name = '__ti_a__';
  select id into v_store_a from public.stores where name = '__ti_a_store__';
  begin
    insert into public.stores (company_id, name)
    values (v_ca, '__ti_sales_store__');
  exception when others then
    v_blocked := true;
  end;
  if not v_blocked then
    raise exception 'a sales employee inserted a store';
  end if;
  update public.stores set name = 'sales_renamed' where id = v_store_a;
  get diagnostics v_rows = row_count;
  if v_rows <> 0 then
    raise exception 'a sales employee updated a store';
  end if;
end $$;

reset role;

-- ==================================================================
-- Company B's user (mirror image)
-- ==================================================================
select set_config('request.jwt.claim.sub',
  '22222222-2222-4222-8222-222222222222', true);
select set_config('request.jwt.claims',
  json_build_object('sub','22222222-2222-4222-8222-222222222222')::text, true);
set role authenticated;

do $$
declare
  v_ca uuid; v_cb uuid;
  v_cust uuid;
  v_count int;
  v_blocked boolean;
begin
  select id into v_ca from public.companies where name = '__ti_a__';
  select id into v_cb from public.companies where name = '__ti_b__';
  select id into v_cust from public.customers where email = 'ti-cb@example.com';

  select count(*) into v_count from public.stores;
  if v_count <> 1 then
    raise exception 'B sees % stores, expected exactly its 1', v_count;
  end if;
  if exists (select 1 from public.stores where company_id <> v_cb) then
    raise exception 'B can see a store outside its company';
  end if;

  select count(*) into v_count from public.companies;
  if v_count <> 1 or not exists (
    select 1 from public.companies where id = v_cb) then
    raise exception 'B sees % company rows, expected exactly its own', v_count;
  end if;

  select count(*) into v_count from public.cron_state;
  if v_count <> 1 then
    raise exception 'B sees % cron_state rows, expected 1', v_count;
  end if;

  update public.customers set first_name = 'Renamed' where id = v_cust;
  v_blocked := false;
  begin
    update public.customers set company_id = v_ca where id = v_cust;
  exception when others then
    v_blocked := true;
  end;
  if not v_blocked then
    raise exception 'B cross-company customer UPDATE was not rejected';
  end if;

  -- Reverse write checks: B's owner cannot reach company A either.
  declare
    v_store_a uuid := (select id from public.stores
      where name = '__ti_a_store__');
    v_rows int;
  begin
    v_blocked := false;
    begin
      insert into public.stores (company_id, name)
      values (v_ca, '__ti_evil_b__');
    exception when others then
      v_blocked := true;
    end;
    if not v_blocked or exists (select 1 from public.stores where name = '__ti_evil_b__') then
      raise exception 'B inserted a store into company A';
    end if;
    update public.stores set name = 'hijacked_b' where id = v_store_a;
    get diagnostics v_rows = row_count;
    if v_rows <> 0 then
      raise exception 'B updated a store of company A';
    end if;
    update public.reservation_policies set trigger_type = 'order_creation'
      where company_id = v_ca;
    get diagnostics v_rows = row_count;
    if v_rows <> 0 then
      raise exception 'B updated company A reservation_policies';
    end if;
    v_blocked := false;
    begin
      insert into public.cron_state (task_name) values ('evil_b_task');
    exception when others then
      v_blocked := true;
    end;
    if not v_blocked then
      raise exception 'B inserted into cron_state';
    end if;
  end;
end $$;

reset role;

-- ==================================================================
-- service_role still reads cron_state (and everything else) -- the
-- cron route depends on it. RLS does not apply to service_role.
-- ==================================================================
set role service_role;
do $$
declare
  v_count int;
begin
  select count(*) into v_count from public.cron_state;
  if v_count <> 2 then
    raise exception 'service_role sees % cron_state rows, expected 2', v_count;
  end if;
  raise notice 'tenant_isolation_open_policies_check: PASS';
end $$;
reset role;

rollback;
