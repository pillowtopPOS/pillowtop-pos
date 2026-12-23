-- Line-item RLS check (migration 216). This is not a migration.
--
-- Run in a Postgres harness AFTER installing migration 216. Migration
-- 215 revoked authenticated execute on exchange_child_open_for_lines,
-- which the journey_line_items INSERT/UPDATE/DELETE policies call —
-- policy expressions run as the signed-in user, so every line-item
-- write failed with "permission denied for function ...". Migration
-- 216 re-grants it. This check fails on a 215-only database at check
-- (a); that is intended.
--
--   a. Company A owner can INSERT, UPDATE and DELETE a
--      journey_line_items row on a Company A journey;
--   b. the same INSERT on a Company B journey fails the row-level
--      security policy and leaves no row;
--   c. exchange_child_open_for_lines is executable by authenticated
--      and not by anon.
--
-- __li_results is a temp table created as postgres; the grant is
-- required so the authenticated-role DO blocks can write into it.

begin;

create temp table __li_results (
  check_name text primary key,
  failures integer not null default 0
);
grant all on __li_results to authenticated, anon;

insert into __li_results (check_name) values
  ('write_same_company'), ('insert_cross_company'),
  ('ecolf_exec_auth'), ('ecolf_exec_anon');

-- ==================================================================
-- Fixtures
-- ==================================================================

insert into public.companies (name, business_timezone)
values ('__li_a__', 'America/Denver'), ('__li_b__', 'America/Chicago');

insert into public.stores (company_id, name, street_address, city, state, zip_code)
select id, '__li_a_store__', '100 A St', 'Denver', 'CO', '80202'
from public.companies where name = '__li_a__';
insert into public.stores (company_id, name, street_address, city, state, zip_code)
select id, '__li_b_store__', '200 B St', 'Chicago', 'IL', '60601'
from public.companies where name = '__li_b__';

insert into auth.users (
  id, email, raw_app_meta_data, raw_user_meta_data, created_at
) values (
  '66666666-6666-4666-8666-666666666666',
  '__li_a_owner__@example.com', '{}'::jsonb, '{}'::jsonb, now());

insert into public.employees (home_store_id, first_name, role, auth_user_id)
select s.id, '__li_a_owner__', 'owner', '66666666-6666-4666-8666-666666666666'
from public.stores s where s.name = '__li_a_store__';

insert into public.customers (
  first_name, last_name, phone, email,
  street_address, city, state, zip_code, company_id
)
select 'LI', 'CustA', '1', 'li-ca@example.com',
       '1 A St', 'Denver', 'CO', '80202', c.id
from public.companies c where c.name = '__li_a__';
insert into public.customers (
  first_name, last_name, phone, email,
  street_address, city, state, zip_code, company_id
)
select 'LI', 'CustB', '2', 'li-cb@example.com',
       '2 B St', 'Chicago', 'IL', '60601', c.id
from public.companies c where c.name = '__li_b__';

insert into public.sleep_journeys (customer_id, store_id, fulfillment_type)
select cu.id, s.id, 'pickup'
from public.customers cu, public.stores s
where cu.email = 'li-ca@example.com' and s.name = '__li_a_store__';
insert into public.sleep_journeys (customer_id, store_id, fulfillment_type)
select cu.id, s.id, 'pickup'
from public.customers cu, public.stores s
where cu.email = 'li-cb@example.com' and s.name = '__li_b_store__';

-- Journey ids for the role-scoped DO blocks — resolved as postgres
-- because B's journey is RLS-invisible under A's JWT.
create temp table __li_ids (a_journey uuid, b_journey uuid);
grant all on __li_ids to authenticated, anon;
insert into __li_ids
select
  (select sj.id from public.sleep_journeys sj
   join public.customers cu on cu.id = sj.customer_id
   where cu.email = 'li-ca@example.com'),
  (select sj.id from public.sleep_journeys sj
   join public.customers cu on cu.id = sj.customer_id
   where cu.email = 'li-cb@example.com');

-- ==================================================================
-- c. Grant surface (as postgres — metadata only).
-- ==================================================================

update __li_results set failures = case
  when has_function_privilege('authenticated',
    'public.exchange_child_open_for_lines(uuid)', 'execute')
    then 0 else 1 end
where check_name = 'ecolf_exec_auth';
update __li_results set failures = case
  when has_function_privilege('anon',
    'public.exchange_child_open_for_lines(uuid)', 'execute')
    then 1 else 0 end
where check_name = 'ecolf_exec_anon';

-- ==================================================================
-- a/b. Signed in as company A's owner.
-- ==================================================================

select set_config('request.jwt.claim.sub',
  '66666666-6666-4666-8666-666666666666', true);
select set_config('request.jwt.claims',
  json_build_object('sub','66666666-6666-4666-8666-666666666666')::text, true);
set role authenticated;

-- a. INSERT + UPDATE + DELETE on a company A journey. All three policy
--    expressions evaluate exchange_child_open_for_lines as this user.
do $$
declare
  v_journey uuid; v_line uuid;
begin
  select a_journey into v_journey from __li_ids;

  insert into public.journey_line_items (journey_id, item_name, unit_price)
  values (v_journey, '__li_line__', 50.00)
  returning id into v_line;

  update public.journey_line_items
  set unit_price = 60.00 where id = v_line;

  delete from public.journey_line_items where id = v_line;

  if exists (select 1 from public.journey_line_items where id = v_line) then
    raise exception 'line still exists after delete';
  end if;
exception
  when others then
    update __li_results set failures = 1
      where check_name = 'write_same_company';
end $$;

-- b. INSERT on a company B journey must fail the RLS policy (42501).
do $$
declare
  v_journey uuid;
begin
  select b_journey into v_journey from __li_ids;

  begin
    insert into public.journey_line_items (journey_id, item_name, unit_price)
    values (v_journey, '__li_blocked__', 10.00);
    update __li_results set failures = 1
      where check_name = 'insert_cross_company';
  exception
    when insufficient_privilege then
      update __li_results set failures = case
        when sqlerrm like '%row-level security%' then 0 else 1 end
      where check_name = 'insert_cross_company';
    when others then
      update __li_results set failures = 1
        where check_name = 'insert_cross_company';
  end;
end $$;

reset role;

-- ==================================================================
-- b (continued). No row may exist on B's journey afterwards (checked
--    as postgres, bypassing RLS).
-- ==================================================================

update __li_results set failures = failures + case
  when not exists (
    select 1 from public.journey_line_items li
    join public.sleep_journeys sj on sj.id = li.journey_id
    join public.customers cu on cu.id = sj.customer_id
    where cu.email = 'li-cb@example.com')
  then 0 else 1 end
where check_name = 'insert_cross_company';

-- ==================================================================
-- Summary: one row, every count must be 0.
-- ==================================================================

select check_name, failures from __li_results order by check_name;
select coalesce(sum(failures), 0) as total_failures from __li_results;

rollback;
