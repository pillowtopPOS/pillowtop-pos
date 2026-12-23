-- Tenant-guards check (migration 215). This is not a migration.
--
-- Run in a Postgres harness AFTER installing migration 215. It builds
-- two throwaway companies (stores + a warehouse each, an employee with
-- an auth user, products, transfers, a customer and journey) inside a
-- transaction that rolls back, then asserts:
--
--   a. none of the 14 internal security-definer functions is
--      executable by authenticated or anon, and all remain executable
--      by service_role — except exchange_child_open_for_lines, which
--      migration 216 re-grants to authenticated because the
--      journey_line_items RLS policies call it;
--   b. pick_transfer_units called by a company A manager on a company B
--      transfer raises 'Transfer is not visible to this employee' and
--      leaves B's transfer_line_units untouched;
--   c. the same call on company A's own transfer still works;
--   d. the nested path still works signed in: an UNKNOWN payment
--      reconciled to SUCCEEDED runs ensure_written_sale_established,
--      reevaluate_journey_balance and evaluate_journey_inventory inside
--      reconcile_payment_event (m194:954-956) and moves the order;
--   e. mark_transfer_unit_missing called by a company A OWNER on a
--      company B in-transit unit raises 'Transfer is not visible to
--      this employee' (the new verify_transfer_receiver guard) and
--      changes nothing;
--   f. the same call on company A's own in-transit unit still works
--      (unit becomes MISSING), and a same-company finalize_transfer by
--      the owner still finalizes.
--
-- __tg_results is a temp table created as postgres; the grant is
-- required so the authenticated-role DO blocks can write into it.

begin;

create temp table __tg_results (
  check_name text primary key,
  failures integer not null default 0
);
grant all on __tg_results to authenticated, anon;

insert into __tg_results (check_name) values
  ('auth_exec_13'), ('anon_exec_14'), ('service_exec_14'),
  ('pick_auth_exec'), ('pick_cross_company'),
  ('cross_company_unchanged'), ('pick_same_company'),
  ('nested_payment_path'), ('missing_cross_company'),
  ('missing_same_company'), ('finalize_same_company');

-- ==================================================================
-- Fixtures
-- ==================================================================

insert into public.companies (name, business_timezone)
values ('__tg_a__', 'America/Denver'), ('__tg_b__', 'America/Chicago');

insert into public.stores (company_id, name, street_address, city, state, zip_code)
select id, '__tg_a_store__', '100 A St', 'Denver', 'CO', '80202'
from public.companies where name = '__tg_a__';
insert into public.stores (company_id, name, location_type)
select id, '__tg_a_wh__', 'WAREHOUSE'::public.location_type
from public.companies where name = '__tg_a__';
insert into public.stores (company_id, name, street_address, city, state, zip_code)
select id, '__tg_b_store__', '200 B St', 'Chicago', 'IL', '60601'
from public.companies where name = '__tg_b__';
insert into public.stores (company_id, name, location_type)
select id, '__tg_b_wh__', 'WAREHOUSE'::public.location_type
from public.companies where name = '__tg_b__';

insert into auth.users (
  id, email, raw_app_meta_data, raw_user_meta_data, created_at
) values
  ('44444444-4444-4444-8444-444444444444',
   '__tg_a_mgr__@example.com', '{}'::jsonb, '{}'::jsonb, now()),
  ('55555555-5555-4555-8555-555555555555',
   '__tg_a_owner__@example.com', '{}'::jsonb, '{}'::jsonb, now());

-- Company A manager home-based at A's warehouse: eligible for
-- verify_transfer_approver, so the pick call reaches the new guard.
insert into public.employees (home_store_id, first_name, role, auth_user_id)
select s.id, '__tg_a_mgr__', 'manager', '44444444-4444-4444-8444-444444444444'
from public.stores s where s.name = '__tg_a_wh__';
-- Company A owner: passes the old receiver role check for ANY company,
-- which is exactly the hole the new guard closes.
insert into public.employees (home_store_id, first_name, role, auth_user_id)
select s.id, '__tg_a_owner__', 'owner', '55555555-5555-4555-8555-555555555555'
from public.stores s where s.name = '__tg_a_store__';

insert into public.reservation_policies (company_id)
select id from public.companies where name in ('__tg_a__', '__tg_b__');

-- Ids the role-scoped DO blocks need.
create temp table __tg_ids (
  b_transfer uuid, a_transfer uuid, b_tlu uuid, a_employee uuid,
  a_owner uuid, b_unit2 uuid, b_tlu2 uuid, a_unit uuid, a_tlu uuid,
  a_fin_transfer uuid, a_fin_line uuid
);
grant all on __tg_ids to authenticated, anon;

-- Products: B's is unit-tracked (its transfer carries a real picked
-- unit); A's is not, so picking A's transfer needs no units.
insert into public.products (company_id, sku, item_name, charge_type, unit_tracked)
select id, '__tg_b_sku__', 'TG B Tracked', 'GOODS', true
from public.companies where name = '__tg_b__';
insert into public.products (company_id, sku, item_name, charge_type, unit_tracked)
select id, '__tg_a_sku__', 'TG A Untracked', 'GOODS', false
from public.companies where name = '__tg_a__';
-- A unit-tracked A product too: the same-company missing/finalize
-- fixtures carry real unit rows.
insert into public.products (company_id, sku, item_name, charge_type, unit_tracked)
select id, '__tg_a_trk__', 'TG A Tracked', 'GOODS', true
from public.companies where name = '__tg_a__';

do $$
declare
  v_a_store uuid; v_a_wh uuid; v_b_store uuid; v_b_wh uuid;
  v_b_company uuid; v_a_company uuid;
  v_b_product uuid; v_a_product uuid; v_a_trk uuid;
  v_b_transfer uuid; v_b_line uuid; v_b_unit uuid;
  v_a_transfer uuid; v_a_line uuid;
  v_b_transfer2 uuid; v_b_line2 uuid; v_b_unit2 uuid;
  v_a_transfer2 uuid; v_a_line2 uuid; v_a_unit uuid;
  v_a_fin uuid; v_a_fin_line uuid;
begin
  select id into v_a_store from public.stores where name = '__tg_a_store__';
  select id into v_a_wh from public.stores where name = '__tg_a_wh__';
  select id into v_b_store from public.stores where name = '__tg_b_store__';
  select id into v_b_wh from public.stores where name = '__tg_b_wh__';
  select id into v_b_company from public.companies where name = '__tg_b__';
  select id into v_a_company from public.companies where name = '__tg_a__';
  select id into v_b_product from public.products where sku = '__tg_b_sku__';
  select id into v_a_product from public.products where sku = '__tg_a_sku__';
  select id into v_a_trk from public.products where sku = '__tg_a_trk__';

  -- Company B transfer with a line and one already-picked unit.
  insert into public.transfers (
    origin_location_id, destination_location_id, scheduled_date
  ) values (v_b_store, v_b_wh, current_date)
  returning id into v_b_transfer;
  insert into public.transfer_line_items (transfer_id, variant_id, quantity_requested)
  values (v_b_transfer, v_b_product, 1)
  returning id into v_b_line;
  insert into public.units (company_id, product_id, unit_number, status, location_id)
  values (v_b_company, v_b_product, 77001, 'STOCK', v_b_store)
  returning id into v_b_unit;
  insert into public.transfer_line_units (
    transfer_id, transfer_line_item_id, unit_id, unit_number, picked_status
  ) values (v_b_transfer, v_b_line, v_b_unit, 77001, 'STOCK');

  -- Company A transfer, one untracked line: picking it succeeds with
  -- no units involved.
  insert into public.transfers (
    origin_location_id, destination_location_id, scheduled_date
  ) values (v_a_store, v_a_wh, current_date)
  returning id into v_a_transfer;
  insert into public.transfer_line_items (transfer_id, variant_id, quantity_requested)
  values (v_a_transfer, v_a_product, 2)
  returning id into v_a_line;

  -- Second company B transfer, in transit, carrying one IN_TRANSIT
  -- unit on an unresolved line-unit row: the cross-company target for
  -- mark_transfer_unit_missing.
  insert into public.transfers (
    origin_location_id, destination_location_id, scheduled_date, status
  ) values (v_b_store, v_b_wh, current_date, 'in_transit')
  returning id into v_b_transfer2;
  insert into public.transfer_line_items (transfer_id, variant_id, quantity_requested)
  values (v_b_transfer2, v_b_product, 1)
  returning id into v_b_line2;
  insert into public.units (company_id, product_id, unit_number, status, location_id)
  values (v_b_company, v_b_product, 77002, 'IN_TRANSIT', null)
  returning id into v_b_unit2;
  insert into public.transfer_line_units (
    transfer_id, transfer_line_item_id, unit_id, unit_number, picked_status
  ) values (v_b_transfer2, v_b_line2, v_b_unit2, 77002, 'STOCK');

  -- Same for company A: the same-company control.
  insert into public.transfers (
    origin_location_id, destination_location_id, scheduled_date, status
  ) values (v_a_store, v_a_wh, current_date, 'in_transit')
  returning id into v_a_transfer2;
  insert into public.transfer_line_items (transfer_id, variant_id, quantity_requested)
  values (v_a_transfer2, v_a_trk, 1)
  returning id into v_a_line2;
  insert into public.units (company_id, product_id, unit_number, status, location_id)
  values (v_a_company, v_a_trk, 88001, 'IN_TRANSIT', null)
  returning id into v_a_unit;
  insert into public.transfer_line_units (
    transfer_id, transfer_line_item_id, unit_id, unit_number, picked_status
  ) values (v_a_transfer2, v_a_line2, v_a_unit, 88001, 'STOCK');

  -- A third A transfer for the same-company finalize check: one
  -- untracked line fully shipped (untracked skips the unit-receipt
  -- machinery entirely).
  insert into public.transfers (
    origin_location_id, destination_location_id, scheduled_date, status
  ) values (v_a_store, v_a_wh, current_date, 'in_transit')
  returning id into v_a_fin;
  insert into public.transfer_line_items (
    transfer_id, variant_id, quantity_requested, quantity_shipped
  ) values (v_a_fin, v_a_product, 2, 2)
  returning id into v_a_fin_line;

  -- Persist the ids for the role-scoped DO blocks below.
  insert into __tg_ids
  select v_b_transfer, v_a_transfer,
         (select id from public.transfer_line_units
           where transfer_id = v_b_transfer limit 1),
         (select id from public.employees
           where first_name = '__tg_a_mgr__'),
         (select id from public.employees
           where first_name = '__tg_a_owner__'),
         v_b_unit2,
         (select id from public.transfer_line_units
           where transfer_id = v_b_transfer2 limit 1),
         v_a_unit,
         (select id from public.transfer_line_units
           where transfer_id = v_a_transfer2 limit 1),
         v_a_fin, v_a_fin_line;
end $$;

-- A customer and a $100 pickup journey for the nested payment path.
insert into public.customers (
  first_name, last_name, phone, email,
  street_address, city, state, zip_code, company_id
)
select 'TG', 'CustA', '1', 'tg-ca@example.com',
       '1 A St', 'Denver', 'CO', '80202', c.id
from public.companies c where c.name = '__tg_a__';
insert into public.sleep_journeys (customer_id, store_id, fulfillment_type)
select cu.id, s.id, 'pickup'
from public.customers cu, public.stores s
where cu.email = 'tg-ca@example.com' and s.name = '__tg_a_store__';
insert into public.journey_line_items (journey_id, product_id, item_name, quantity, unit_price)
select sj.id, p.id, 'TG Goods', 1, 100.00
from public.sleep_journeys sj
join public.customers cu on cu.id = sj.customer_id
join public.products p on p.sku = '__tg_a_sku__'
where cu.email = 'tg-ca@example.com';

-- ==================================================================
-- a. Grant surface: the 14 must not be executable by authenticated or
--    anon, must stay executable by service_role; pick_transfer_units
--    keeps authenticated execute.
-- ==================================================================

with sigs(sig) as (
  values
    ('public.consume_journey_inventory_on_delivery(uuid)'),
    ('public.reevaluate_journey_balance(uuid, boolean)'),
    ('public.rebuild_journey_inventory_reservations(uuid)'),
    ('public.release_journey_inventory(uuid)'),
    ('public.supersede_journey_inventory_reservations(uuid)'),
    ('public.evaluate_journey_inventory(uuid)'),
    ('public.evaluate_pending_inventory_for_variant(uuid, uuid)'),
    ('public.ensure_written_sale_established(uuid, uuid)'),
    ('public.ready_order_hold(uuid)'),
    ('public.delivery_contact_key_state(uuid, uuid, text, uuid)'),
    ('public.quarantine_area_for(uuid)'),
    ('public.resolve_journey_inventory_location(uuid)'),
    ('public.journey_amount_due(uuid)')
)
update __tg_results set failures = (
  select count(*) from sigs
  where has_function_privilege('authenticated', sig, 'execute')
) where check_name = 'auth_exec_13';
with sigs(sig) as (
  values
    ('public.consume_journey_inventory_on_delivery(uuid)'),
    ('public.reevaluate_journey_balance(uuid, boolean)'),
    ('public.rebuild_journey_inventory_reservations(uuid)'),
    ('public.release_journey_inventory(uuid)'),
    ('public.supersede_journey_inventory_reservations(uuid)'),
    ('public.evaluate_journey_inventory(uuid)'),
    ('public.evaluate_pending_inventory_for_variant(uuid, uuid)'),
    ('public.ensure_written_sale_established(uuid, uuid)'),
    ('public.ready_order_hold(uuid)'),
    ('public.delivery_contact_key_state(uuid, uuid, text, uuid)'),
    ('public.quarantine_area_for(uuid)'),
    ('public.resolve_journey_inventory_location(uuid)'),
    ('public.exchange_child_open_for_lines(uuid)'),
    ('public.journey_amount_due(uuid)')
)
update __tg_results set failures = (
  select count(*) from sigs
  where has_function_privilege('anon', sig, 'execute')
) where check_name = 'anon_exec_14';
with sigs(sig) as (
  values
    ('public.consume_journey_inventory_on_delivery(uuid)'),
    ('public.reevaluate_journey_balance(uuid, boolean)'),
    ('public.rebuild_journey_inventory_reservations(uuid)'),
    ('public.release_journey_inventory(uuid)'),
    ('public.supersede_journey_inventory_reservations(uuid)'),
    ('public.evaluate_journey_inventory(uuid)'),
    ('public.evaluate_pending_inventory_for_variant(uuid, uuid)'),
    ('public.ensure_written_sale_established(uuid, uuid)'),
    ('public.ready_order_hold(uuid)'),
    ('public.delivery_contact_key_state(uuid, uuid, text, uuid)'),
    ('public.quarantine_area_for(uuid)'),
    ('public.resolve_journey_inventory_location(uuid)'),
    ('public.exchange_child_open_for_lines(uuid)'),
    ('public.journey_amount_due(uuid)')
)
update __tg_results set failures = (
  select count(*) from sigs
  where not has_function_privilege('service_role', sig, 'execute')
) where check_name = 'service_exec_14';

update __tg_results set failures = case
  when has_function_privilege('authenticated',
    'public.pick_transfer_units(uuid, jsonb, uuid)', 'execute') then 0
  else 1 end
where check_name = 'pick_auth_exec';

-- ==================================================================
-- b/c/d. Signed in as company A's manager.
-- ==================================================================

select set_config('request.jwt.claim.sub',
  '44444444-4444-4444-8444-444444444444', true);
select set_config('request.jwt.claims',
  json_build_object('sub','44444444-4444-4444-8444-444444444444')::text, true);
set role authenticated;

-- b. Cross-company pick must raise the not-visible error and write
--    nothing.
do $$
declare
  v_b uuid; v_emp uuid;
begin
  select b_transfer, a_employee into v_b, v_emp from __tg_ids;
  begin
    perform public.pick_transfer_units(v_b, null, v_emp);
    update __tg_results set failures = 1
      where check_name = 'pick_cross_company';
  exception
    when others then
      update __tg_results set failures = case
        when sqlerrm = 'Transfer is not visible to this employee'
          then 0 else 1 end
      where check_name = 'pick_cross_company';
  end;
end $$;

-- c. Same-company pick still works (line is untracked: the loop skips
--    it and the call returns normally).
do $$
declare
  v_a uuid; v_emp uuid; v_result jsonb;
begin
  select a_transfer, a_employee into v_a, v_emp from __tg_ids;
  begin
    v_result := public.pick_transfer_units(v_a, null, v_emp);
    update __tg_results set failures = case
      when v_result ->> 'transfer_id' = v_a::text then 0 else 1 end
      where check_name = 'pick_same_company';
  exception
    when others then
      update __tg_results set failures = 1
        where check_name = 'pick_same_company';
  end;
end $$;

-- d. Nested path: record an UNKNOWN payment, then reconcile it to
--    SUCCEEDED as the signed-in manager. reconcile_payment_event calls
--    ensure_written_sale_established, reevaluate_journey_balance and
--    evaluate_journey_inventory internally (three of the 14) — all as
--    the function owner, so the revokes must not break it.
do $$
declare
  v_journey uuid; v_event uuid; v_state text; v_type text;
begin
  select sj.id into v_journey
  from public.sleep_journeys sj
  join public.customers cu on cu.id = sj.customer_id
  where cu.email = 'tg-ca@example.com';

  v_event := public.record_payment_event(
    v_journey, '{"amount": 100.00}'::jsonb, 'tg-d1', 'UNKNOWN');

  perform public.reconcile_payment_event(v_event, 'SUCCEEDED');

  select event_type::text into v_type
  from public.journey_events where id = v_event;
  select current_state::text into v_state
  from public.sleep_journeys where id = v_journey;

  update __tg_results set failures = case
    when v_type = 'payment_completed'
         and v_state <> 'Active Opportunity' then 0 else 1 end
    where check_name = 'nested_payment_path';
exception
  when others then
    update __tg_results set failures = 1
      where check_name = 'nested_payment_path';
end $$;

reset role;

-- ==================================================================
-- e/f. Signed in as company A's OWNER — the role that used to pass
--      verify_transfer_receiver for ANY company's destination.
-- ==================================================================

select set_config('request.jwt.claim.sub',
  '55555555-5555-4555-8555-555555555555', true);
select set_config('request.jwt.claims',
  json_build_object('sub','55555555-5555-4555-8555-555555555555')::text, true);
set role authenticated;

-- e. Cross-company missing report must raise the not-visible error.
do $$
declare
  v_unit uuid; v_emp uuid;
begin
  select b_unit2, a_owner into v_unit, v_emp from __tg_ids;
  begin
    perform public.mark_transfer_unit_missing(v_unit, 'tg test', v_emp);
    update __tg_results set failures = 1
      where check_name = 'missing_cross_company';
  exception
    when others then
      update __tg_results set failures = case
        when sqlerrm = 'Transfer is not visible to this employee'
          then 0 else 1 end
      where check_name = 'missing_cross_company';
  end;
end $$;

-- f1. Same-company missing report still works.
do $$
declare
  v_unit uuid; v_emp uuid; v_res jsonb;
begin
  select a_unit, a_owner into v_unit, v_emp from __tg_ids;
  begin
    v_res := public.mark_transfer_unit_missing(v_unit, 'tg test', v_emp);
  exception
    when others then
      update __tg_results set failures = 1
        where check_name = 'missing_same_company';
  end;
end $$;

-- f2. Same-company finalize still works for the owner at the
--     destination (untracked line: p_received is {line_id: qty}).
do $$
declare
  v_t uuid; v_line uuid; v_emp uuid; v_res jsonb;
begin
  select a_fin_transfer, a_fin_line, a_owner
    into v_t, v_line, v_emp from __tg_ids;
  begin
    v_res := public.finalize_transfer(
      v_t, jsonb_build_object(v_line::text, 2), v_emp);
  exception
    when others then
      update __tg_results set failures = 1
        where check_name = 'finalize_same_company';
  end;
end $$;

reset role;

-- ==================================================================
-- b (continued). B's picked row must be exactly as it was — the guard
--    fires before the re-pick delete.
-- ==================================================================

update __tg_results set failures = case
  when exists (
    select 1 from public.transfer_line_units tlu
    join __tg_ids i on i.b_tlu = tlu.id
    where tlu.transfer_id = i.b_transfer
      and tlu.unit_number = 77001
      and tlu.picked_status = 'STOCK'
      and tlu.received_at is null and tlu.missing_at is null)
    and (select count(*) from public.transfer_line_units tlu
         join __tg_ids i on i.b_transfer = tlu.transfer_id) = 1
  then 0 else 1 end
where check_name = 'cross_company_unchanged';

-- e (continued). Company B's unit and its shipment row must be
--    untouched: the guard fired inside verify_transfer_receiver before
--    any write.
update __tg_results set failures = failures + case
  when (select status from public.units u
        join __tg_ids i on i.b_unit2 = u.id) = 'IN_TRANSIT'
    and exists (
      select 1 from public.transfer_line_units tlu
      join __tg_ids i on i.b_tlu2 = tlu.id
      where tlu.missing_at is null and tlu.received_at is null)
  then 0 else 1 end
where check_name = 'missing_cross_company';

-- f1 (continued). A's unit really went MISSING and its row resolved.
update __tg_results set failures = failures + case
  when (select status from public.units u
        join __tg_ids i on i.a_unit = u.id) = 'MISSING'
    and exists (
      select 1 from public.transfer_line_units tlu
      join __tg_ids i on i.a_tlu = tlu.id
      where tlu.missing_at is not null)
  then 0 else 1 end
where check_name = 'missing_same_company';

-- f2 (continued). The finalize actually landed.
update __tg_results set failures = failures + case
  when (select status::text from public.transfers t
        join __tg_ids i on i.a_fin_transfer = t.id) = 'finalized'
    and (select quantity_received from public.transfer_line_items li
         join __tg_ids i on i.a_fin_line = li.id) = 2
  then 0 else 1 end
where check_name = 'finalize_same_company';

-- ==================================================================
-- Summary: one row, every count must be 0.
-- ==================================================================

select check_name, failures from __tg_results order by check_name;
select coalesce(sum(failures), 0) as total_failures from __tg_results;

rollback;
