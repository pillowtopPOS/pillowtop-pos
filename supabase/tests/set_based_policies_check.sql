-- Set-based policies check (migration 213). This is not a migration.
--
-- Run in a Postgres harness AFTER installing 213. Builds two companies
-- (literal uuids in a range unique to this file) with stores, employees
-- with auth users, customers, sleep_journeys and one journey_events row
-- each, plus a third auth user with no employee row -- all inside a
-- transaction that rolls back. Assertions run as role authenticated and
-- accumulate into a temp table (granted to authenticated and anon
-- because the role switches mid-file); the last select emits one
-- summary row whose counts must all be 0.
--
-- No timing assertions: equivalence matters, not speed.

begin;

-- ==================================================================
-- Fixtures (literal uuids)
--   ca = e1352213-0000-4000-8000-000000000001
--   cb = e1352213-0000-4000-8000-000000000002
-- ==================================================================

insert into public.companies (id, name, business_timezone)
values
  ('e1352213-0000-4000-8000-000000000001', '__sp_a__', 'America/Denver'),
  ('e1352213-0000-4000-8000-000000000002', '__sp_b__', 'America/Chicago');

insert into public.stores (id, company_id, name, street_address, city, state, zip_code)
values
  ('e1352213-0000-4000-8000-000000000011',
   'e1352213-0000-4000-8000-000000000001',
   '__sp_a_store__', '100 Set St', 'Denver', 'CO', '80202'),
  ('e1352213-0000-4000-8000-000000000012',
   'e1352213-0000-4000-8000-000000000002',
   '__sp_b_store__', '200 Set St', 'Chicago', 'IL', '60601');

insert into auth.users (
  id, email, raw_app_meta_data, raw_user_meta_data, created_at
) values
  ('e1352213-0000-4000-8000-000000000021',
   '__sp_a_user__@example.com', '{}'::jsonb, '{}'::jsonb, now()),
  ('e1352213-0000-4000-8000-000000000022',
   '__sp_b_user__@example.com', '{}'::jsonb, '{}'::jsonb, now()),
  ('e1352213-0000-4000-8000-000000000023',
   '__sp_no_emp__@example.com', '{}'::jsonb, '{}'::jsonb, now());

insert into public.employees (id, home_store_id, first_name, role, auth_user_id)
values
  ('e1352213-0000-4000-8000-000000000031',
   'e1352213-0000-4000-8000-000000000011',
   '__sp_a_user__', 'owner', 'e1352213-0000-4000-8000-000000000021'),
  ('e1352213-0000-4000-8000-000000000032',
   'e1352213-0000-4000-8000-000000000012',
   '__sp_b_user__', 'owner', 'e1352213-0000-4000-8000-000000000022');
-- e1352213-...023 deliberately has no employees row.

insert into public.customers (
  id, first_name, last_name, phone, email,
  street_address, city, state, zip_code, company_id
) values
  ('e1352213-0000-4000-8000-000000000041',
   'SP', 'CustA', '1', 'sp-ca@example.com',
   '1 Set St', 'Denver', 'CO', '80202',
   'e1352213-0000-4000-8000-000000000001'),
  ('e1352213-0000-4000-8000-000000000042',
   'SP', 'CustB', '2', 'sp-cb@example.com',
   '2 Set St', 'Chicago', 'IL', '60601',
   'e1352213-0000-4000-8000-000000000002');

insert into public.sleep_journeys (id, customer_id, store_id, fulfillment_type)
values
  ('e1352213-0000-4000-8000-000000000051',
   'e1352213-0000-4000-8000-000000000041',
   'e1352213-0000-4000-8000-000000000011', 'pickup'),
  ('e1352213-0000-4000-8000-000000000052',
   'e1352213-0000-4000-8000-000000000042',
   'e1352213-0000-4000-8000-000000000012', 'pickup');

insert into public.journey_events (id, journey_id, event_type)
values
  ('e1352213-0000-4000-8000-000000000061',
   'e1352213-0000-4000-8000-000000000051', 'line_item_added'),
  ('e1352213-0000-4000-8000-000000000062',
   'e1352213-0000-4000-8000-000000000052', 'line_item_added');

-- Failure accumulator; the role switches below need explicit grants on
-- the temp table or inserts as authenticated/anon would be denied.
create temporary table __sp_results (
  who text not null,
  area text not null,
  failures int not null
);
grant all on __sp_results to authenticated;
grant all on __sp_results to anon;

-- ==================================================================
-- User A (owner in company A): sees only company A rows
-- ==================================================================

select set_config('request.jwt.claim.sub',
  'e1352213-0000-4000-8000-000000000021', true);
select set_config('request.jwt.claims',
  json_build_object('sub','e1352213-0000-4000-8000-000000000021')::text, true);
set role authenticated;

insert into __sp_results select 'A', 'customers',
  (case when (select count(*) from public.customers) = 1 then 0 else 1 end)
+ (case when exists (select 1 from public.customers
        where id = 'e1352213-0000-4000-8000-000000000041') then 0 else 1 end)
+ (case when exists (select 1 from public.customers
        where id = 'e1352213-0000-4000-8000-000000000042') then 1 else 0 end);

insert into __sp_results select 'A', 'journeys',
  (case when (select count(*) from public.sleep_journeys) = 1 then 0 else 1 end)
+ (case when exists (select 1 from public.sleep_journeys
        where id = 'e1352213-0000-4000-8000-000000000051') then 0 else 1 end)
+ (case when exists (select 1 from public.sleep_journeys
        where id = 'e1352213-0000-4000-8000-000000000052') then 1 else 0 end);

insert into __sp_results select 'A', 'events',
  (case when (select count(*) from public.journey_events) = 1 then 0 else 1 end)
+ (case when exists (select 1 from public.journey_events
        where journey_id = 'e1352213-0000-4000-8000-000000000052') then 1 else 0 end);

insert into __sp_results select 'A', 'my_ids',
  (case when (select count(*) from public.my_store_ids()) = 1
         and exists (select 1 from public.my_store_ids()
             where my_store_ids = 'e1352213-0000-4000-8000-000000000011')
        then 0 else 1 end)
+ (case when exists (select 1 from public.my_journey_ids()
        where my_journey_ids = 'e1352213-0000-4000-8000-000000000051')
        and not exists (select 1 from public.my_journey_ids()
             where my_journey_ids = 'e1352213-0000-4000-8000-000000000052')
        then 0 else 1 end)
+ (case when exists (select 1 from public.my_customer_ids()
        where my_customer_ids = 'e1352213-0000-4000-8000-000000000041')
        and not exists (select 1 from public.my_customer_ids()
             where my_customer_ids = 'e1352213-0000-4000-8000-000000000042')
        then 0 else 1 end)
+ (case when (select count(*) from public.my_employee_ids()) = 1
         and exists (select 1 from public.my_employee_ids()
             where my_employee_ids = 'e1352213-0000-4000-8000-000000000031')
        then 0 else 1 end);

reset role;

-- ==================================================================
-- User B (owner in company B): mirror checks
-- ==================================================================

select set_config('request.jwt.claim.sub',
  'e1352213-0000-4000-8000-000000000022', true);
select set_config('request.jwt.claims',
  json_build_object('sub','e1352213-0000-4000-8000-000000000022')::text, true);
set role authenticated;

insert into __sp_results select 'B', 'customers',
  (case when (select count(*) from public.customers) = 1 then 0 else 1 end)
+ (case when exists (select 1 from public.customers
        where id = 'e1352213-0000-4000-8000-000000000042') then 0 else 1 end)
+ (case when exists (select 1 from public.customers
        where id = 'e1352213-0000-4000-8000-000000000041') then 1 else 0 end);

insert into __sp_results select 'B', 'journeys',
  (case when (select count(*) from public.sleep_journeys) = 1 then 0 else 1 end)
+ (case when exists (select 1 from public.sleep_journeys
        where id = 'e1352213-0000-4000-8000-000000000052') then 0 else 1 end)
+ (case when exists (select 1 from public.sleep_journeys
        where id = 'e1352213-0000-4000-8000-000000000051') then 1 else 0 end);

insert into __sp_results select 'B', 'events',
  (case when (select count(*) from public.journey_events) = 1 then 0 else 1 end)
+ (case when exists (select 1 from public.journey_events
        where journey_id = 'e1352213-0000-4000-8000-000000000051') then 1 else 0 end);

insert into __sp_results select 'B', 'my_ids',
  (case when (select count(*) from public.my_store_ids()) = 1
         and exists (select 1 from public.my_store_ids()
             where my_store_ids = 'e1352213-0000-4000-8000-000000000012')
        then 0 else 1 end)
+ (case when exists (select 1 from public.my_journey_ids()
        where my_journey_ids = 'e1352213-0000-4000-8000-000000000052')
        and not exists (select 1 from public.my_journey_ids()
             where my_journey_ids = 'e1352213-0000-4000-8000-000000000051')
        then 0 else 1 end)
+ (case when exists (select 1 from public.my_customer_ids()
        where my_customer_ids = 'e1352213-0000-4000-8000-000000000042')
        and not exists (select 1 from public.my_customer_ids()
             where my_customer_ids = 'e1352213-0000-4000-8000-000000000041')
        then 0 else 1 end)
+ (case when (select count(*) from public.my_employee_ids()) = 1
         and exists (select 1 from public.my_employee_ids()
             where my_employee_ids = 'e1352213-0000-4000-8000-000000000032')
        then 0 else 1 end);

reset role;

-- ==================================================================
-- User with NO employee row: zero rows everywhere, empty id sets
-- ==================================================================

select set_config('request.jwt.claim.sub',
  'e1352213-0000-4000-8000-000000000023', true);
select set_config('request.jwt.claims',
  json_build_object('sub','e1352213-0000-4000-8000-000000000023')::text, true);
set role authenticated;

insert into __sp_results select 'none', 'no_employee',
  (select count(*) from public.customers)
+ (select count(*) from public.sleep_journeys)
+ (select count(*) from public.journey_events)
+ (select count(*) from public.my_store_ids())
+ (select count(*) from public.my_journey_ids())
+ (select count(*) from public.my_customer_ids())
+ (select count(*) from public.my_employee_ids());

reset role;

-- ==================================================================
-- Catalog: the rewrite must actually be in place -- zero policies in
-- public still call the four helpers in USING or WITH CHECK.
-- ==================================================================

insert into __sp_results select 'catalog', 'policies',
  (select count(*) from pg_policies
    where schemaname = 'public'
      and (coalesce(qual, '') ~*
             '\y(public\.)?(is_store_visible|is_journey_visible|is_customer_visible|is_employee_visible)\s*\('
        or coalesce(with_check, '') ~*
             '\y(public\.)?(is_store_visible|is_journey_visible|is_customer_visible|is_employee_visible)\s*\('));

-- ==================================================================
-- Summary: one row, every count must be 0.
-- ==================================================================

select
  coalesce(sum(failures) filter (where area = 'customers'), 0)
    as customers_failures,
  coalesce(sum(failures) filter (where area = 'journeys'), 0)
    as journeys_failures,
  coalesce(sum(failures) filter (where area = 'events'), 0)
    as events_failures,
  coalesce(sum(failures) filter (where area = 'my_ids'), 0)
    as my_ids_failures,
  coalesce(sum(failures) filter (where area = 'no_employee'), 0)
    as no_employee_failures,
  coalesce(sum(failures) filter (where area = 'policies'), 0)
    as policies_referencing_helpers
from __sp_results;

rollback;
