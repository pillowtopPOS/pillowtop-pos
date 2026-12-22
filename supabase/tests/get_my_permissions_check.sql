-- get_my_permissions() check (migration 214). This is not a migration.
--
-- Run in a Postgres harness AFTER installing 214. Builds two companies
-- (literal uuids in a range unique to this file) whose inserts also
-- seed role_permission_grants via the companies trigger, plus stores,
-- employees of several roles with auth users, and two
-- employee_permission_overrides rows -- all inside a transaction that
-- rolls back. Assertions run as role authenticated (and one as anon)
-- and accumulate into a temp table (granted to authenticated and anon
-- because the role switches mid-file); the last select emits one
-- summary row whose counts must all be 0.
--
-- For every user the check compares get_my_permissions() against
-- has_permission(key) for EVERY catalog key -- the same literal list
-- 214 embeds. If the two ever drift (e.g. a key added to one place
-- only), the row-count and mismatch terms catch it here too.

begin;

-- ==================================================================
-- Fixtures (literal uuids)
--   ca = e2140214-0000-4000-8000-000000000001
--   cb = e2140214-0000-4000-8000-000000000002
-- ==================================================================

insert into public.companies (id, name, business_timezone)
values
  ('e2140214-0000-4000-8000-000000000001', '__mp_a__', 'America/Denver'),
  ('e2140214-0000-4000-8000-000000000002', '__mp_b__', 'America/Chicago');
-- The companies insert trigger seeds each company's
-- role_permission_grants, so every role below has real grants.

insert into public.stores (id, company_id, name, street_address, city, state, zip_code)
values
  ('e2140214-0000-4000-8000-000000000011',
   'e2140214-0000-4000-8000-000000000001',
   '__mp_a_store__', '100 Perm St', 'Denver', 'CO', '80202'),
  ('e2140214-0000-4000-8000-000000000012',
   'e2140214-0000-4000-8000-000000000002',
   '__mp_b_store__', '200 Perm St', 'Chicago', 'IL', '60601');

insert into auth.users (
  id, email, raw_app_meta_data, raw_user_meta_data, created_at
) values
  ('e2140214-0000-4000-8000-000000000021',
   '__mp_owner__@example.com', '{}'::jsonb, '{}'::jsonb, now()),
  ('e2140214-0000-4000-8000-000000000022',
   '__mp_mgr__@example.com', '{}'::jsonb, '{}'::jsonb, now()),
  ('e2140214-0000-4000-8000-000000000023',
   '__mp_sales__@example.com', '{}'::jsonb, '{}'::jsonb, now()),
  ('e2140214-0000-4000-8000-000000000024',
   '__mp_grant__@example.com', '{}'::jsonb, '{}'::jsonb, now()),
  ('e2140214-0000-4000-8000-000000000025',
   '__mp_deny__@example.com', '{}'::jsonb, '{}'::jsonb, now()),
  ('e2140214-0000-4000-8000-000000000026',
   '__mp_inactive__@example.com', '{}'::jsonb, '{}'::jsonb, now()),
  ('e2140214-0000-4000-8000-000000000027',
   '__mp_b_sales__@example.com', '{}'::jsonb, '{}'::jsonb, now());

insert into public.employees (id, home_store_id, first_name, role, auth_user_id)
values
  ('e2140214-0000-4000-8000-000000000031',
   'e2140214-0000-4000-8000-000000000011',
   '__mp_owner__', 'owner', 'e2140214-0000-4000-8000-000000000021'),
  ('e2140214-0000-4000-8000-000000000032',
   'e2140214-0000-4000-8000-000000000011',
   '__mp_mgr__', 'manager', 'e2140214-0000-4000-8000-000000000022'),
  ('e2140214-0000-4000-8000-000000000033',
   'e2140214-0000-4000-8000-000000000011',
   '__mp_sales__', 'sales', 'e2140214-0000-4000-8000-000000000023'),
  ('e2140214-0000-4000-8000-000000000034',
   'e2140214-0000-4000-8000-000000000011',
   '__mp_grant__', 'sales', 'e2140214-0000-4000-8000-000000000024'),
  ('e2140214-0000-4000-8000-000000000035',
   'e2140214-0000-4000-8000-000000000011',
   '__mp_deny__', 'sales', 'e2140214-0000-4000-8000-000000000025'),
  ('e2140214-0000-4000-8000-000000000036',
   'e2140214-0000-4000-8000-000000000011',
   '__mp_inactive__', 'sales', 'e2140214-0000-4000-8000-000000000026'),
  ('e2140214-0000-4000-8000-000000000037',
   'e2140214-0000-4000-8000-000000000012',
   '__mp_b_sales__', 'sales', 'e2140214-0000-4000-8000-000000000027');

update public.employees set is_active = false
  where id = 'e2140214-0000-4000-8000-000000000036';

-- Grant override: sales normally lacks tax.manage (owner, admin only).
-- Deny override: sales normally HAS sleep_trial.manage_concerns
-- (seeded for every role).
insert into public.employee_permission_overrides
  (company_id, employee_id, permission_key, granted, created_by)
values
  ('e2140214-0000-4000-8000-000000000001',
   'e2140214-0000-4000-8000-000000000034',
   'tax.manage', true,
   'e2140214-0000-4000-8000-000000000031'),
  ('e2140214-0000-4000-8000-000000000001',
   'e2140214-0000-4000-8000-000000000035',
   'sleep_trial.manage_concerns', false,
   'e2140214-0000-4000-8000-000000000031');

-- Failure accumulator; the role switches below need explicit grants on
-- the temp table or inserts as authenticated/anon would be denied.
create temporary table __mp_results (
  who text not null,
  area text not null,
  failures int not null
);
grant all on __mp_results to authenticated;
grant all on __mp_results to anon;

-- The catalog 214 embeds, repeated so this file fails loudly if the
-- function's list and the app's expected list ever drift.
create temporary table __mp_keys (permission_key text primary key);
grant all on __mp_keys to authenticated, anon;
insert into __mp_keys values
  ('sleep_trial.manage_concerns'),
  ('sleep_trial.start_exchange'),
  ('sleep_trial.start_return'),
  ('sleep_trial.request_exceptions'),
  ('sleep_trial.approve_exceptions'),
  ('sleep_trial.approve_own_exceptions'),
  ('sleep_trial.approve_return_exceptions'),
  ('sleep_trial.override_protector'),
  ('sleep_trial.correct_dates'),
  ('sleep_trial.manage_policy'),
  ('sleep_trial.view_policy_details'),
  ('inventory.reduce_below_committed'),
  ('sleep_trial.complete_exchange'),
  ('inventory.inspect_returns'),
  ('inventory.manage_inspection_checklist'),
  ('sleep_trial.void_refund'),
  ('sleep_trial.reopen_action'),
  ('units.assign'),
  ('units.unassign'),
  ('units.override_set'),
  ('units.swap'),
  ('units.void'),
  ('units.manage_settings'),
  ('inventory.receive_po'),
  ('delivery.manage_trucks'),
  ('delivery.manage_calendar'),
  ('delivery.book_inside_cutoff'),
  ('delivery.log_confirmation_calls'),
  ('delivery.set_windows'),
  ('orders.mark_fulfilled'),
  ('orders.backdate_fulfillment'),
  ('delivery.finalize'),
  ('orders.pickup_any_location'),
  ('payments.record_refund'),
  ('payments.adjust_refund_amount'),
  ('commission.manage'),
  ('commission.view_own'),
  ('commission.payouts_view'),
  ('commission.payouts_manage'),
  ('commission.spiffs_manage'),
  ('commission.spiffs_log_review'),
  ('tax.manage'),
  ('tax.exempt'),
  ('tax.waive_fee');

-- ==================================================================
-- Equivalence, one block per caller: count keys where
-- get_my_permissions() disagrees with has_permission(key), is missing
-- a catalog key, or returns extras -- every term must be 0.
-- ==================================================================

-- Owner in company A: owner shortcut makes every key true.
select set_config('request.jwt.claim.sub',
  'e2140214-0000-4000-8000-000000000021', true);
select set_config('request.jwt.claims',
  json_build_object('sub','e2140214-0000-4000-8000-000000000021')::text, true);
set role authenticated;

insert into __mp_results select 'owner', 'equivalence',
  (select count(*)
     from __mp_keys k
     left join public.get_my_permissions() p
       on p.permission_key = k.permission_key
    where p.permission_key is null
       or p.allowed is distinct from public.has_permission(k.permission_key))
+ (select count(*)
     from public.get_my_permissions() p
     left join __mp_keys k on k.permission_key = p.permission_key
    where k.permission_key is null)
+ (case when (select count(*) from public.get_my_permissions()
               where allowed) = (select count(*) from __mp_keys)
        then 0 else 1 end);

reset role;

-- Manager in company A.
select set_config('request.jwt.claim.sub',
  'e2140214-0000-4000-8000-000000000022', true);
select set_config('request.jwt.claims',
  json_build_object('sub','e2140214-0000-4000-8000-000000000022')::text, true);
set role authenticated;

insert into __mp_results select 'manager', 'equivalence',
  (select count(*)
     from __mp_keys k
     left join public.get_my_permissions() p
       on p.permission_key = k.permission_key
    where p.permission_key is null
       or p.allowed is distinct from public.has_permission(k.permission_key));

reset role;

-- Sales in company A.
select set_config('request.jwt.claim.sub',
  'e2140214-0000-4000-8000-000000000023', true);
select set_config('request.jwt.claims',
  json_build_object('sub','e2140214-0000-4000-8000-000000000023')::text, true);
set role authenticated;

insert into __mp_results select 'sales', 'equivalence',
  (select count(*)
     from __mp_keys k
     left join public.get_my_permissions() p
       on p.permission_key = k.permission_key
    where p.permission_key is null
       or p.allowed is distinct from public.has_permission(k.permission_key));

reset role;

-- Sales with a GRANT override on tax.manage.
select set_config('request.jwt.claim.sub',
  'e2140214-0000-4000-8000-000000000024', true);
select set_config('request.jwt.claims',
  json_build_object('sub','e2140214-0000-4000-8000-000000000024')::text, true);
set role authenticated;

insert into __mp_results select 'grant_override', 'equivalence',
  (select count(*)
     from __mp_keys k
     left join public.get_my_permissions() p
       on p.permission_key = k.permission_key
    where p.permission_key is null
       or p.allowed is distinct from public.has_permission(k.permission_key))
+ (case when exists (select 1 from public.get_my_permissions()
        where permission_key = 'tax.manage' and allowed)
        then 0 else 1 end);

reset role;

-- Sales with a DENY override on sleep_trial.manage_concerns.
select set_config('request.jwt.claim.sub',
  'e2140214-0000-4000-8000-000000000025', true);
select set_config('request.jwt.claims',
  json_build_object('sub','e2140214-0000-4000-8000-000000000025')::text, true);
set role authenticated;

insert into __mp_results select 'deny_override', 'equivalence',
  (select count(*)
     from __mp_keys k
     left join public.get_my_permissions() p
       on p.permission_key = k.permission_key
    where p.permission_key is null
       or p.allowed is distinct from public.has_permission(k.permission_key))
+ (case when exists (select 1 from public.get_my_permissions()
        where permission_key = 'sleep_trial.manage_concerns' and not allowed)
        then 0 else 1 end);

reset role;

-- Inactive employee: has_permission returns false for every key, so
-- the map must be all-false too.
select set_config('request.jwt.claim.sub',
  'e2140214-0000-4000-8000-000000000026', true);
select set_config('request.jwt.claims',
  json_build_object('sub','e2140214-0000-4000-8000-000000000026')::text, true);
set role authenticated;

insert into __mp_results select 'inactive', 'equivalence',
  (select count(*)
     from __mp_keys k
     left join public.get_my_permissions() p
       on p.permission_key = k.permission_key
    where p.permission_key is null
       or p.allowed is distinct from public.has_permission(k.permission_key))
+ (case when (select count(*) from public.get_my_permissions()
               where allowed) = 0 then 0 else 1 end);

reset role;

-- Sales in company B: same role, different company's grants.
select set_config('request.jwt.claim.sub',
  'e2140214-0000-4000-8000-000000000027', true);
select set_config('request.jwt.claims',
  json_build_object('sub','e2140214-0000-4000-8000-000000000027')::text, true);
set role authenticated;

insert into __mp_results select 'other_company', 'equivalence',
  (select count(*)
     from __mp_keys k
     left join public.get_my_permissions() p
       on p.permission_key = k.permission_key
    where p.permission_key is null
       or p.allowed is distinct from public.has_permission(k.permission_key));

reset role;

-- ==================================================================
-- anon must not be able to execute the function at all.
-- ==================================================================

set role anon;

do $$
begin
  perform public.get_my_permissions();
  insert into __mp_results values ('anon', 'no_execute', 1);
exception
  when insufficient_privilege then
    insert into __mp_results values ('anon', 'no_execute', 0);
end $$;

reset role;

-- ==================================================================
-- Summary: one row, every count must be 0.
-- ==================================================================

select
  coalesce(sum(failures) filter (where who = 'owner'), 0)
    as owner_failures,
  coalesce(sum(failures) filter (where who = 'manager'), 0)
    as manager_failures,
  coalesce(sum(failures) filter (where who = 'sales'), 0)
    as sales_failures,
  coalesce(sum(failures) filter (where who = 'grant_override'), 0)
    as grant_override_failures,
  coalesce(sum(failures) filter (where who = 'deny_override'), 0)
    as deny_override_failures,
  coalesce(sum(failures) filter (where who = 'inactive'), 0)
    as inactive_failures,
  coalesce(sum(failures) filter (where who = 'other_company'), 0)
    as other_company_failures,
  coalesce(sum(failures) filter (where who = 'anon'), 0)
    as anon_exec_failures
from __mp_results;

rollback;
