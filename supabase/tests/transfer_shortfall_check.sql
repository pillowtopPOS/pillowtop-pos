-- Transfer-shortfall check (migration 217). This is not a migration.
--
-- Run in a Postgres harness AFTER installing migration 217. It builds
-- two throwaway companies inside a transaction that rolls back, then
-- asserts:
--
--   a. finalize_transfer on an untracked line received short raises
--      'Short receipt needs confirmation' when p_confirm_short is not
--      true — and nothing changes;
--   b. with the confirm it finalizes: destination gets the received
--      quantity, the short quantity returns to the ORIGIN as physical
--      stock on hold (on_hand +short, committed +short, ATS unchanged),
--      a transfer_shortfalls row opens, and ledger + audit rows land;
--   c. resolve_transfer_shortfall 'found' releases the hold (ATS rises,
--      physical unchanged);
--   d. 'not_found' requires a reason and then writes the hold plus the
--      physical quantity off;
--   e. reconcile_committed_shortfall releases an open shortfall hold
--      BEFORE any journey reservation — a real 'ready' journey
--      reservation is untouched;
--   f. the unattributed clear can never be what removes a hold: a
--      leftover deficit after the hold released is junk only, and the
--      shortfall is consumed by the audited shortfall path;
--   g. a company A user cannot resolve or see company B's shortfall
--      (resolve raises 'Transfer is not visible to this employee', the
--      alert RPC returns nothing, RLS hides the row);
--   h. a journey waiting on the unreceived part does not move: the
--      requirement stays pending with 0 reserved and the journey's
--      state is unchanged versus before the short receive (never
--      promoted to Ready to Schedule / Scheduled);
--   j/k/l. a plain employee at the origin can mark a shortfall found,
--      but not_found (write-off = shrink) raises the
--      adjust-inventory permission error and changes nothing;
--      get_origin_shortfall_alert reports can_write_off=false for
--      them and true for the owner; they still cannot touch
--      company B's shortfall;
--   i. tracked-unit finalize and a full-quantity untracked receive
--      behave exactly as before.
--
-- __sf_results / __sf_ids are temp tables created as postgres; the
-- grants let the authenticated-role DO blocks write into them.

begin;

create temp table __sf_results (
  check_name text primary key,
  failures integer not null default 0
);
grant all on __sf_results to authenticated, anon;

insert into __sf_results (check_name) values
  ('a_short_needs_confirm'), ('a_nothing_changed'),
  ('b_confirm_finalize'), ('b_positions'), ('b_shortfall_row'),
  ('c_found'), ('d_notfound_needs_reason'), ('d_notfound_writeoff'),
  ('e_shortfall_before_journey'), ('f_unattributed_clear'),
  ('g_cross_company'), ('h_journey_stays_waiting'),
  ('i_full_receive_unchanged'), ('i_tracked_unchanged'),
  ('employee_notfound_blocked'), ('employee_found_ok'),
  ('employee_cross_company'), ('can_write_off_flags');

-- ==================================================================
-- Fixtures
-- ==================================================================

insert into public.companies (name, business_timezone)
values ('__sf_a__', 'America/Denver'), ('__sf_b__', 'America/Chicago');

insert into public.stores (company_id, name, street_address, city, state, zip_code)
select id, '__sf_a_store__', '100 A St', 'Denver', 'CO', '80202'
from public.companies where name = '__sf_a__';
insert into public.stores (company_id, name, location_type)
select id, '__sf_a_wh__', 'WAREHOUSE'::public.location_type
from public.companies where name = '__sf_a__';
insert into public.stores (company_id, name, street_address, city, state, zip_code)
select id, '__sf_b_store__', '200 B St', 'Chicago', 'IL', '60601'
from public.companies where name = '__sf_b__';
insert into public.stores (company_id, name, location_type)
select id, '__sf_b_wh__', 'WAREHOUSE'::public.location_type
from public.companies where name = '__sf_b__';

insert into auth.users (
  id, email, raw_app_meta_data, raw_user_meta_data, created_at
) values
  ('66666666-6666-4666-8666-666666666666',
   '__sf_a_owner__@example.com', '{}'::jsonb, '{}'::jsonb, now()),
  ('77777777-7777-4777-8777-777777777777',
   '__sf_a_emp__@example.com', '{}'::jsonb, '{}'::jsonb, now());

insert into public.employees (home_store_id, first_name, role, auth_user_id)
select s.id, '__sf_a_owner__', 'owner', '66666666-6666-4666-8666-666666666666'
from public.stores s where s.name = '__sf_a_store__';
-- Plain staff member at the origin: may mark a shortfall found, but a
-- write-off is shrink — needs the adjust-inventory gate.
insert into public.employees (home_store_id, first_name, role, auth_user_id)
select s.id, '__sf_a_emp__', 'employee', '77777777-7777-4777-8777-777777777777'
from public.stores s where s.name = '__sf_a_store__';

insert into public.reservation_policies (company_id)
select id from public.companies where name in ('__sf_a__', '__sf_b__');

-- Products: P1/P2 untracked for the finalize flows, P4/P5 for the
-- reconcile fixtures, P6 for the full-receive control, tracked P7 for
-- the tracked control, B's product for the cross-company shortfall.
insert into public.products (company_id, sku, item_name, charge_type, unit_tracked)
select id, '__sf_a_p1__', 'SF P1', 'GOODS', false
from public.companies where name = '__sf_a__';
insert into public.products (company_id, sku, item_name, charge_type, unit_tracked)
select id, '__sf_a_p2__', 'SF P2', 'GOODS', false
from public.companies where name = '__sf_a__';
insert into public.products (company_id, sku, item_name, charge_type, unit_tracked)
select id, '__sf_a_p4__', 'SF P4', 'GOODS', false
from public.companies where name = '__sf_a__';
insert into public.products (company_id, sku, item_name, charge_type, unit_tracked)
select id, '__sf_a_p5__', 'SF P5', 'GOODS', false
from public.companies where name = '__sf_a__';
insert into public.products (company_id, sku, item_name, charge_type, unit_tracked)
select id, '__sf_a_p6__', 'SF P6', 'GOODS', false
from public.companies where name = '__sf_a__';
insert into public.products (company_id, sku, item_name, charge_type, unit_tracked)
select id, '__sf_a_p7__', 'SF P7 Tracked', 'GOODS', true
from public.companies where name = '__sf_a__';
insert into public.products (company_id, sku, item_name, charge_type, unit_tracked)
select id, '__sf_a_p8__', 'SF P8', 'GOODS', false
from public.companies where name = '__sf_a__';
insert into public.products (company_id, sku, item_name, charge_type, unit_tracked)
select id, '__sf_b_p1__', 'SF B P1', 'GOODS', false
from public.companies where name = '__sf_b__';

create temp table __sf_ids (
  t1 uuid, l1 uuid, t2 uuid, l2 uuid, t3 uuid, l3 uuid,
  t4 uuid, l4 uuid, t5 uuid, l5 uuid, t6 uuid, l6 uuid,
  tb uuid, lb uuid,
  s1 uuid, s2 uuid, s3 uuid, s4 uuid, sb uuid,
  j1 uuid, j2 uuid, a_owner uuid, trk_unit uuid,
  a_emp uuid, s_emp uuid, t7 uuid, l7 uuid, j1_state_before text,
  b_origin uuid
);
grant all on __sf_ids to authenticated, anon;

do $$
declare
  v_a_store uuid; v_a_wh uuid; v_b_store uuid; v_b_wh uuid;
  v_a_company uuid; v_b_company uuid;
  v_p1 uuid; v_p2 uuid; v_p4 uuid; v_p5 uuid; v_p6 uuid; v_p7 uuid; v_pb uuid;
  v_t1 uuid; v_l1 uuid; v_t2 uuid; v_l2 uuid; v_t3 uuid; v_l3 uuid;
  v_t4 uuid; v_l4 uuid; v_t5 uuid; v_l5 uuid; v_t6 uuid; v_l6 uuid;
  v_t7 uuid; v_l7 uuid;
  v_tb uuid; v_lb uuid;
  v_s1 uuid; v_s2 uuid; v_s3 uuid; v_s4 uuid; v_sb uuid; v_s_emp uuid;
  v_j1 uuid; v_j2 uuid; v_owner uuid; v_unit uuid; v_cust uuid;
  v_p8 uuid; v_emp uuid;
begin
  select id into v_a_store from public.stores where name = '__sf_a_store__';
  select id into v_a_wh from public.stores where name = '__sf_a_wh__';
  select id into v_b_store from public.stores where name = '__sf_b_store__';
  select id into v_b_wh from public.stores where name = '__sf_b_wh__';
  select id into v_a_company from public.companies where name = '__sf_a__';
  select id into v_b_company from public.companies where name = '__sf_b__';
  select id into v_p1 from public.products where sku = '__sf_a_p1__';
  select id into v_p2 from public.products where sku = '__sf_a_p2__';
  select id into v_p4 from public.products where sku = '__sf_a_p4__';
  select id into v_p5 from public.products where sku = '__sf_a_p5__';
  select id into v_p6 from public.products where sku = '__sf_a_p6__';
  select id into v_p7 from public.products where sku = '__sf_a_p7__';
  select id into v_pb from public.products where sku = '__sf_b_p1__';
  select id into v_p8 from public.products where sku = '__sf_a_p8__';
  select id into v_owner from public.employees
    where first_name = '__sf_a_owner__';
  select id into v_emp from public.employees
    where first_name = '__sf_a_emp__';

  -- T1: in-transit A transfer (A store -> A wh), untracked line shipped
  -- 2, reservation fully released at ship (committed_released_qty = 2).
  insert into public.transfers (
    origin_location_id, destination_location_id, scheduled_date, status
  ) values (v_a_store, v_a_wh, current_date, 'in_transit')
  returning id into v_t1;
  insert into public.transfer_line_items (
    transfer_id, variant_id, quantity_requested, quantity_shipped,
    committed_released_qty
  ) values (v_t1, v_p1, 2, 2, 2)
  returning id into v_l1;

  -- Origin position for P1: 10 physical, nothing committed.
  insert into public.inventory_positions (
    variant_id, location_id, sublocation_id, disposition,
    on_hand_quantity, committed_quantity
  ) values (v_p1, v_a_store, null, 'Prime', 10, 0);

  -- T2: same shape, separate product — its shortfall is the not_found
  -- target.
  insert into public.transfers (
    origin_location_id, destination_location_id, scheduled_date, status
  ) values (v_a_store, v_a_wh, current_date, 'in_transit')
  returning id into v_t2;
  insert into public.transfer_line_items (
    transfer_id, variant_id, quantity_requested, quantity_shipped,
    committed_released_qty
  ) values (v_t2, v_p2, 2, 2, 2)
  returning id into v_l2;
  insert into public.inventory_positions (
    variant_id, location_id, sublocation_id, disposition,
    on_hand_quantity, committed_quantity
  ) values (v_p2, v_a_store, null, 'Prime', 5, 0);

  -- T3/T4: finalized transfers whose lines back directly-inserted
  -- shortfall rows for the reconcile tests (P4: shortfall + real
  -- journey reservation; P5: shortfall + unattributed junk).
  insert into public.transfers (
    origin_location_id, destination_location_id, scheduled_date, status
  ) values (v_a_store, v_a_wh, current_date, 'finalized')
  returning id into v_t3;
  insert into public.transfer_line_items (
    transfer_id, variant_id, quantity_requested, quantity_shipped,
    committed_released_qty
  ) values (v_t3, v_p4, 2, 2, 2)
  returning id into v_l3;
  insert into public.transfers (
    origin_location_id, destination_location_id, scheduled_date, status
  ) values (v_a_store, v_a_wh, current_date, 'finalized')
  returning id into v_t4;
  insert into public.transfer_line_items (
    transfer_id, variant_id, quantity_requested, quantity_shipped,
    committed_released_qty
  ) values (v_t4, v_p5, 2, 2, 2)
  returning id into v_l4;

  -- P4 at A store: physical 1, committed 2 = 1 shortfall hold + 1 real
  -- journey reservation. Deficit is 1; the hold must release first.
  insert into public.inventory_positions (
    variant_id, location_id, sublocation_id, disposition,
    on_hand_quantity, committed_quantity
  ) values (v_p4, v_a_store, null, 'Prime', 1, 2);
  insert into public.transfer_shortfalls (
    company_id, transfer_id, transfer_line_item_id, variant_id,
    origin_location_id, destination_location_id, quantity, status,
    created_by
  ) values (v_a_company, v_t3, v_l3, v_p4, v_a_store, v_a_wh, 1, 'open',
    v_owner)
  returning id into v_s3;

  -- P5 at A store: physical 0, committed 2 = 1 shortfall hold + 1
  -- unattributed junk. Deficit is 2: hold releases first, the leftover
  -- is cleared as unattributed.
  insert into public.inventory_positions (
    variant_id, location_id, sublocation_id, disposition,
    on_hand_quantity, committed_quantity
  ) values (v_p5, v_a_store, null, 'Prime', 0, 2);
  insert into public.transfer_shortfalls (
    company_id, transfer_id, transfer_line_item_id, variant_id,
    origin_location_id, destination_location_id, quantity, status,
    created_by
  ) values (v_a_company, v_t4, v_l4, v_p5, v_a_store, v_a_wh, 1, 'open',
    v_owner)
  returning id into v_s4;

  -- T5: tracked-line control — one IN_TRANSIT unit on an open pick row.
  insert into public.transfers (
    origin_location_id, destination_location_id, scheduled_date, status
  ) values (v_a_store, v_a_wh, current_date, 'in_transit')
  returning id into v_t5;
  insert into public.transfer_line_items (
    transfer_id, variant_id, quantity_requested, quantity_shipped,
    committed_released_qty
  ) values (v_t5, v_p7, 1, 1, 1)
  returning id into v_l5;
  insert into public.units (company_id, product_id, unit_number, status, location_id)
  values (v_a_company, v_p7, 99001, 'IN_TRANSIT', null)
  returning id into v_unit;
  insert into public.transfer_line_units (
    transfer_id, transfer_line_item_id, unit_id, unit_number, picked_status
  ) values (v_t5, v_l5, v_unit, 99001, 'STOCK');

  -- T6: full-quantity untracked control (receives all 2, no confirm).
  insert into public.transfers (
    origin_location_id, destination_location_id, scheduled_date, status
  ) values (v_a_store, v_a_wh, current_date, 'in_transit')
  returning id into v_t6;
  insert into public.transfer_line_items (
    transfer_id, variant_id, quantity_requested, quantity_shipped,
    committed_released_qty
  ) values (v_t6, v_p6, 2, 2, 2)
  returning id into v_l6;

  -- T7: finalized transfer backing an open shortfall the plain
  -- employee will try to resolve (P8 at A store: 3 physical, 1 held).
  insert into public.transfers (
    origin_location_id, destination_location_id, scheduled_date, status
  ) values (v_a_store, v_a_wh, current_date, 'finalized')
  returning id into v_t7;
  insert into public.transfer_line_items (
    transfer_id, variant_id, quantity_requested, quantity_shipped,
    committed_released_qty
  ) values (v_t7, v_p8, 2, 2, 2)
  returning id into v_l7;
  insert into public.inventory_positions (
    variant_id, location_id, sublocation_id, disposition,
    on_hand_quantity, committed_quantity
  ) values (v_p8, v_a_store, null, 'Prime', 3, 1);
  insert into public.transfer_shortfalls (
    company_id, transfer_id, transfer_line_item_id, variant_id,
    origin_location_id, destination_location_id, quantity, status,
    created_by
  ) values (v_a_company, v_t7, v_l7, v_p8, v_a_store, v_a_wh, 1, 'open',
    v_owner)
  returning id into v_s_emp;

  -- Company B shortfall (inserted directly): the cross-company target.
  insert into public.transfers (
    origin_location_id, destination_location_id, scheduled_date, status
  ) values (v_b_store, v_b_wh, current_date, 'finalized')
  returning id into v_tb;
  insert into public.transfer_line_items (
    transfer_id, variant_id, quantity_requested, quantity_shipped,
    committed_released_qty
  ) values (v_tb, v_pb, 2, 2, 2)
  returning id into v_lb;
  insert into public.transfer_shortfalls (
    company_id, transfer_id, transfer_line_item_id, variant_id,
    origin_location_id, destination_location_id, quantity, status
  ) values (v_b_company, v_tb, v_lb, v_pb, v_b_store, v_b_wh, 1, 'open')
  returning id into v_sb;

  -- J1: journey at the T1 DESTINATION waiting on 2 of P1 — proves a
  -- partial arrival keeps it pending (check h).
  insert into public.customers (
    first_name, last_name, phone, email,
    street_address, city, state, zip_code, company_id
  ) values ('SF', 'CustA', '1', 'sf-ca@example.com',
            '1 A St', 'Denver', 'CO', '80202', v_a_company)
  returning id into v_cust;
  -- Delivery lines on A-store journeys source from A's warehouse so
  -- J1's requirement lands at the T1 destination.
  update public.stores set assigned_warehouse_id = v_a_wh
  where id = v_a_store;
  insert into public.sleep_journeys (
    customer_id, store_id, fulfillment_type, current_state
  ) values (v_cust, v_a_store, 'delivery', 'Waiting for Inventory')
  returning id into v_j1;
  insert into public.journey_line_items (
    journey_id, product_id, item_name, quantity, unit_price
  ) values (v_j1, v_p1, 'SF P1', 2, 100.00);
  insert into public.journey_inventory_requirements (
    journey_id, variant_id, location_id, quantity_required,
    quantity_reserved, status
  ) values (v_j1, v_p1, v_a_wh, 2, 0, 'pending');

  -- J2: journey at A STORE holding a real 'ready' reservation on P4 —
  -- the reservation the reconcile must not touch (check e). Journey is
  -- in Waiting for Inventory, which releases FIRST in the candidate
  -- order, so the shortfall still winning proves the ordering.
  insert into public.sleep_journeys (
    customer_id, store_id, fulfillment_type, current_state
  ) values (v_cust, v_a_store, 'delivery', 'Waiting for Inventory')
  returning id into v_j2;
  insert into public.journey_inventory_requirements (
    journey_id, variant_id, location_id, quantity_required,
    quantity_reserved, status
  ) values (v_j2, v_p4, v_a_store, 1, 1, 'ready');

  insert into __sf_ids
  values (v_t1, v_l1, v_t2, v_l2, v_t3, v_l3, v_t4, v_l4, v_t5, v_l5,
          v_t6, v_l6, v_tb, v_lb, null, null, v_s3, v_s4, v_sb,
          v_j1, v_j2, v_owner, v_unit, v_emp, v_s_emp, v_t7, v_l7, null,
          v_b_store);
end $$;

-- ==================================================================
-- a. Signed in as company A's owner: short untracked receive without
--    confirm raises and changes nothing.
-- ==================================================================

select set_config('request.jwt.claim.sub',
  '66666666-6666-4666-8666-666666666666', true);
select set_config('request.jwt.claims',
  json_build_object('sub','66666666-6666-4666-8666-666666666666')::text, true);
set role authenticated;

do $$
declare
  v_err text;
begin
  begin
    perform public.finalize_transfer(
      (select t1 from __sf_ids),
      jsonb_build_object((select l1 from __sf_ids)::text, 1),
      (select a_owner from __sf_ids),
      null);
  exception when others then
    v_err := sqlerrm;
  end;
  if v_err is null
     or v_err not like 'Short receipt needs confirmation%' then
    update __sf_results set failures = failures + 1
    where check_name = 'a_short_needs_confirm';
  end if;
end $$;

reset role;

-- Post-raise state: still in_transit, line untouched, no position
-- movement, no shortfall, no ledger rows for P1.
update __sf_results set failures = failures + case
  when (select status from public.transfers t
        join __sf_ids i on i.t1 = t.id) = 'in_transit'
   and (select quantity_received from public.transfer_line_items
        where id = (select l1 from __sf_ids)) = 0
   and (select on_hand_quantity from public.inventory_positions
        where variant_id = (select variant_id from public.transfer_line_items
                            where id = (select l1 from __sf_ids))
          and location_id = (select origin_location_id from public.transfers
                             where id = (select t1 from __sf_ids))
          and disposition = 'Prime' and sublocation_id is null) = 10
   and not exists (select 1 from public.transfer_shortfalls
                   where transfer_id = (select t1 from __sf_ids))
   and not exists (select 1 from public.stock_ledger_entries
                   where reference_type = 'transfer_line_item'
                     and reason in ('transfer_receive',
                                    'transfer_shortfall_return'))
  then 0 else 1 end
where check_name = 'a_nothing_changed';

-- ==================================================================
-- b/h. Same call with p_confirm_short = true: finalizes, destination
--      +1, origin physical +1 on hold (ATS unchanged), open shortfall,
--      and J1's requirement stays pending.
-- ==================================================================

-- Capture J1's state BEFORE the short receive so check (h) can prove
-- the journey did not move (the fixture journey is unpaid, so its
-- state is whatever the journey engine set — not hardcoded).
update __sf_ids set j1_state_before = (
  select current_state from public.sleep_journeys
  where id = (select j1 from __sf_ids));

set role authenticated;

do $$
begin
  perform public.finalize_transfer(
    (select t1 from __sf_ids),
    jsonb_build_object((select l1 from __sf_ids)::text, 1),
    (select a_owner from __sf_ids),
    null, true);
end $$;

reset role;

update __sf_results set failures = failures + case
  when (select status from public.transfers t
        join __sf_ids i on i.t1 = t.id) = 'finalized'
   and (select quantity_received from public.transfer_line_items
        where id = (select l1 from __sf_ids)) = 1
  then 0 else 1 end
where check_name = 'b_confirm_finalize';

-- Destination +1 free; origin +1 physical AND +1 committed (ATS 10
-- before and after).
update __sf_results set failures = failures + case
  when (select on_hand_quantity from public.inventory_positions
        where variant_id = (select variant_id from public.transfer_line_items
                            where id = (select l1 from __sf_ids))
          and location_id = (select destination_location_id
                             from public.transfers
                             where id = (select t1 from __sf_ids))
          and disposition = 'Prime' and sublocation_id is null) = 1
   and (select on_hand_quantity from public.inventory_positions
        where variant_id = (select variant_id from public.transfer_line_items
                            where id = (select l1 from __sf_ids))
          and location_id = (select origin_location_id from public.transfers
                             where id = (select t1 from __sf_ids))
          and disposition = 'Prime' and sublocation_id is null) = 11
   and (select committed_quantity from public.inventory_positions
        where variant_id = (select variant_id from public.transfer_line_items
                            where id = (select l1 from __sf_ids))
          and location_id = (select origin_location_id from public.transfers
                             where id = (select t1 from __sf_ids))
          and disposition = 'Prime' and sublocation_id is null) = 1
   and exists (select 1 from public.stock_ledger_entries
               where variant_id = (select variant_id
                                   from public.transfer_line_items
                                   where id = (select l1 from __sf_ids))
                 and location_id = (select origin_location_id
                                    from public.transfers
                                    where id = (select t1 from __sf_ids))
                 and reason = 'transfer_shortfall_return'
                 and quantity_delta = 1)
  then 0 else 1 end
where check_name = 'b_positions';

update __sf_results set failures = failures + case
  when exists (select 1 from public.transfer_shortfalls sf
               join __sf_ids i on i.t1 = sf.transfer_id
               where sf.status = 'open'
                 and sf.quantity = 1
                 and sf.resolved_at is null)
   and exists (select 1 from public.audit_events ae
               join public.transfer_shortfalls sf
                 on sf.id = ae.entity_id
               join __sf_ids i on i.t1 = sf.transfer_id
               where ae.event_type = 'TRANSFER_SHORTFALL_OPEN')
  then 0 else 1 end
where check_name = 'b_shortfall_row';

-- h: the journey waiting on 2 of P1 at the destination got only 1 —
-- its requirement stays pending with 0 reserved, and the journey
-- state is exactly what it was before the short receive (it must not
-- be promoted to Ready to Schedule / Scheduled).
update __sf_results set failures = failures + case
  when (select jir.status from public.journey_inventory_requirements jir
        join __sf_ids i on i.j1 = jir.journey_id) = 'pending'
   and (select jir.quantity_reserved
        from public.journey_inventory_requirements jir
        join __sf_ids i on i.j1 = jir.journey_id) = 0
   and (select sj.current_state::text from public.sleep_journeys sj
        join __sf_ids i on i.j1 = sj.id)
        = (select j1_state_before from __sf_ids)
   and (select sj.current_state::text from public.sleep_journeys sj
        join __sf_ids i on i.j1 = sj.id)
        not in ('Ready to Schedule', 'Scheduled')
  then 0 else 1 end
where check_name = 'h_journey_stays_waiting';

-- ==================================================================
-- c. resolve 'found' on T1's shortfall: hold releases, physical stays.
-- ==================================================================

set role authenticated;

do $$
declare
  v_sf uuid;
begin
  select sf.id into v_sf from public.transfer_shortfalls sf
  join __sf_ids i on i.t1 = sf.transfer_id and sf.status = 'open';
  update __sf_ids set s1 = v_sf;
  perform public.resolve_transfer_shortfall(
    v_sf, 'found', null, (select a_owner from __sf_ids));
end $$;

reset role;

update __sf_results set failures = failures + case
  when (select status from public.transfer_shortfalls
        where id = (select s1 from __sf_ids)) = 'found'
   and (select on_hand_quantity from public.inventory_positions
        where variant_id = (select variant_id from public.transfer_line_items
                            where id = (select l1 from __sf_ids))
          and location_id = (select origin_location_id from public.transfers
                             where id = (select t1 from __sf_ids))
          and disposition = 'Prime' and sublocation_id is null) = 11
   and (select committed_quantity from public.inventory_positions
        where variant_id = (select variant_id from public.transfer_line_items
                            where id = (select l1 from __sf_ids))
          and location_id = (select origin_location_id from public.transfers
                             where id = (select t1 from __sf_ids))
          and disposition = 'Prime' and sublocation_id is null) = 0
   and exists (select 1 from public.stock_ledger_entries
               where reason = 'transfer_shortfall_found'
                 and quantity_delta = 0)
   and exists (select 1 from public.audit_events
               where entity_id = (select s1 from __sf_ids)
                 and event_type = 'TRANSFER_SHORTFALL_FOUND')
  then 0 else 1 end
where check_name = 'c_found';

-- ==================================================================
-- d. T2 finalize with confirm (shortfall opens), then resolve
--    'not_found': no reason raises; with reason writes off.
-- ==================================================================

set role authenticated;

do $$
begin
  perform public.finalize_transfer(
    (select t2 from __sf_ids),
    jsonb_build_object((select l2 from __sf_ids)::text, 1),
    (select a_owner from __sf_ids),
    null, true);
end $$;

do $$
declare
  v_err text;
  v_sf uuid;
begin
  select sf.id into v_sf from public.transfer_shortfalls sf
  join __sf_ids i on i.t2 = sf.transfer_id and sf.status = 'open';
  update __sf_ids set s2 = v_sf;
  begin
    perform public.resolve_transfer_shortfall(
      v_sf, 'not_found', '   ', (select a_owner from __sf_ids));
  exception when others then
    v_err := sqlerrm;
  end;
  if v_err is null or v_err <> 'A reason is required to write off a shortfall' then
    update __sf_results set failures = failures + 1
    where check_name = 'd_notfound_needs_reason';
  end if;
  if v_err is null then
    update __sf_results set failures = failures + 1
    where check_name = 'd_notfound_needs_reason';
  end if;
end $$;

do $$
begin
  perform public.resolve_transfer_shortfall(
    (select s2 from __sf_ids), 'not_found', 'gone at origin count',
    (select a_owner from __sf_ids));
end $$;

reset role;

update __sf_results set failures = failures + case
  when (select status from public.transfer_shortfalls
        where id = (select s2 from __sf_ids)) = 'written_off'
   and (select reason from public.transfer_shortfalls
        where id = (select s2 from __sf_ids)) = 'gone at origin count'
   and (select resolved_quantity from public.transfer_shortfalls
        where id = (select s2 from __sf_ids)) = 1
   -- P2 origin: was 5 physical + 1 back on hold = 6/1; write-off drops
   -- physical to 5 and committed to 0.
   and (select on_hand_quantity from public.inventory_positions
        where variant_id = (select variant_id from public.transfer_line_items
                            where id = (select l2 from __sf_ids))
          and location_id = (select origin_location_id from public.transfers
                             where id = (select t2 from __sf_ids))
          and disposition = 'Prime' and sublocation_id is null) = 5
   and (select committed_quantity from public.inventory_positions
        where variant_id = (select variant_id from public.transfer_line_items
                            where id = (select l2 from __sf_ids))
          and location_id = (select origin_location_id from public.transfers
                             where id = (select t2 from __sf_ids))
          and disposition = 'Prime' and sublocation_id is null) = 0
   and exists (select 1 from public.stock_ledger_entries
               where reason = 'transfer_shortage_writeoff'
                 and quantity_delta = -1)
   and exists (select 1 from public.audit_events
               where entity_id = (select s2 from __sf_ids)
                 and event_type = 'TRANSFER_SHORTAGE_WRITEOFF')
  then 0 else 1 end
where check_name = 'd_notfound_writeoff';

-- ==================================================================
-- e/f. Reconcile (internal — invoked as postgres, same as its real
--      callers): P4 deficit 1 must consume the SHORTFALL hold and leave
--      the 'ready' journey reservation untouched; P5 deficit 2 releases
--      the hold and clears the leftover as unattributed — the hold was
--      never removed by the clear, only by the audited shortfall path.
-- ==================================================================

select public.reconcile_committed_shortfall(
  (select variant_id from public.transfer_line_items
   where id = (select l3 from __sf_ids)),
  (select origin_location_id from public.transfers
   where id = (select t3 from __sf_ids)),
  'count correction', null);

update __sf_results set failures = failures + case
  when (select status from public.transfer_shortfalls
        where id = (select s3 from __sf_ids)) = 'shortage_reconciled'
   and (select committed_quantity from public.inventory_positions
        where variant_id = (select variant_id from public.transfer_line_items
                            where id = (select l3 from __sf_ids))
          and location_id = (select origin_location_id from public.transfers
                             where id = (select t3 from __sf_ids))
          and disposition = 'Prime' and sublocation_id is null) = 1
   and (select jir.status from public.journey_inventory_requirements jir
        join __sf_ids i on i.j2 = jir.journey_id) = 'ready'
   and (select jir.quantity_reserved
        from public.journey_inventory_requirements jir
        join __sf_ids i on i.j2 = jir.journey_id) = 1
   and (select sj.current_state from public.sleep_journeys sj
        join __sf_ids i on i.j2 = sj.id) = 'Waiting for Inventory'
   and exists (select 1 from public.audit_events
               where entity_id = (select s3 from __sf_ids)
                 and event_type = 'TRANSFER_SHORTAGE_RECONCILED')
  then 0 else 1 end
where check_name = 'e_shortfall_before_journey';

select public.reconcile_committed_shortfall(
  (select variant_id from public.transfer_line_items
   where id = (select l4 from __sf_ids)),
  (select origin_location_id from public.transfers
   where id = (select t4 from __sf_ids)),
  'count correction', null);

update __sf_results set failures = failures + case
  -- The hold released through the audited path (not silently cleared):
  -- status 'shortage_reconciled' proves the ordered loop consumed it;
  -- the leftover unattributed unit took committed to 0 via the clear.
  when (select status from public.transfer_shortfalls
        where id = (select s4 from __sf_ids)) = 'shortage_reconciled'
   and (select committed_quantity from public.inventory_positions
        where variant_id = (select variant_id from public.transfer_line_items
                            where id = (select l4 from __sf_ids))
          and location_id = (select origin_location_id from public.transfers
                             where id = (select t4 from __sf_ids))
          and disposition = 'Prime' and sublocation_id is null) = 0
   and exists (select 1 from public.audit_events
               where entity_id = (select s4 from __sf_ids)
                 and event_type = 'TRANSFER_SHORTAGE_RECONCILED')
  then 0 else 1 end
where check_name = 'f_unattributed_clear';

-- ==================================================================
-- g. Cross-company: A's owner cannot resolve or see B's shortfall.
-- ==================================================================

set role authenticated;

do $$
declare
  v_err text;
  v_alert jsonb;
  v_alert_all jsonb;
  v_visible integer;
  v_b_leak integer;
begin
  begin
    perform public.resolve_transfer_shortfall(
      (select sb from __sf_ids), 'found', null,
      (select a_owner from __sf_ids));
  exception when others then
    v_err := sqlerrm;
  end;
  -- B's origin id comes from __sf_ids (populated as postgres): reading
  -- it off the transfers table here would see nothing — B's rows are
  -- RLS-invisible under company A's JWT.
  select public.get_origin_shortfall_alert(
           (select b_origin from __sf_ids))
    into v_alert;
  select count(*) into v_visible
  from public.transfer_shortfalls
  where id = (select sb from __sf_ids);
  -- No store filter: A must get ONLY their own open items, none of B's.
  select public.get_origin_shortfall_alert(null) into v_alert_all;
  select count(*) into v_b_leak
  from jsonb_array_elements(coalesce(v_alert_all -> 'items', '[]'::jsonb)) el
  where el ->> 'shortfall_id' = (select sb from __sf_ids)::text;
  if v_err is null
     or v_err <> 'Transfer is not visible to this employee'
     or coalesce(v_alert ->> 'count', '0')::integer <> 0
     or coalesce(jsonb_array_length(v_alert -> 'items'), 0) <> 0
     or v_visible <> 0
     or v_b_leak <> 0 then
    update __sf_results set failures = failures + 1
    where check_name = 'g_cross_company';
  end if;
end $$;

reset role;

-- B's shortfall is untouched.
update __sf_results set failures = failures + case
  when (select status from public.transfer_shortfalls
        where id = (select sb from __sf_ids)) = 'open'
   and (select resolved_at from public.transfer_shortfalls
        where id = (select sb from __sf_ids)) is null
  then 0 else 1 end
where check_name = 'g_cross_company';

-- ==================================================================
-- j/k/l. Plain employee at the origin: 'not_found' is gated (shrink),
--        'found' is allowed; the alert reports can_write_off=false
--        for them and true for the owner; B's shortfall stays closed
--        to them.
-- ==================================================================

select set_config('request.jwt.claim.sub',
  '77777777-7777-4777-8777-777777777777', true);
select set_config('request.jwt.claims',
  json_build_object('sub','77777777-7777-4777-8777-777777777777')::text, true);
set role authenticated;

do $$
declare
  v_err text;
begin
  -- Write-off needs the adjust-inventory gate — a plain employee is
  -- refused before any stock is touched.
  begin
    perform public.resolve_transfer_shortfall(
      (select s_emp from __sf_ids), 'not_found', 'test reason',
      (select a_emp from __sf_ids));
  exception when others then
    v_err := sqlerrm;
  end;
  if v_err is null
     or v_err <> 'Employee is not authorized to adjust inventory' then
    update __sf_results set failures = failures + 1
    where check_name = 'employee_notfound_blocked';
  end if;
end $$;

reset role;

-- The refused write-off changed nothing.
update __sf_results set failures = failures + case
  when (select status from public.transfer_shortfalls
        where id = (select s_emp from __sf_ids)) = 'open'
   and (select resolved_at from public.transfer_shortfalls
        where id = (select s_emp from __sf_ids)) is null
   and (select committed_quantity from public.inventory_positions
        where variant_id = (select variant_id from public.transfer_line_items
                            where id = (select l7 from __sf_ids))
          and location_id = (select origin_location_id from public.transfers
                             where id = (select t7 from __sf_ids))
          and disposition = 'Prime' and sublocation_id is null) = 1
  then 0 else 1 end
where check_name = 'employee_notfound_blocked';

set role authenticated;

do $$
declare
  v_err text;
begin
  -- Same employee can mark it found — no permission gate on found.
  perform public.resolve_transfer_shortfall(
    (select s_emp from __sf_ids), 'found', null,
    (select a_emp from __sf_ids));

  -- …but company B's shortfall is still invisible to them.
  begin
    perform public.resolve_transfer_shortfall(
      (select sb from __sf_ids), 'found', null,
      (select a_emp from __sf_ids));
  exception when others then
    v_err := sqlerrm;
  end;
  if v_err is null
     or v_err <> 'Transfer is not visible to this employee' then
    update __sf_results set failures = failures + 1
    where check_name = 'employee_cross_company';
  end if;
end $$;

reset role;

update __sf_results set failures = failures + case
  when (select status from public.transfer_shortfalls
        where id = (select s_emp from __sf_ids)) = 'found'
   and (select resolved_by from public.transfer_shortfalls
        where id = (select s_emp from __sf_ids))
        = (select a_emp from __sf_ids)
   and (select committed_quantity from public.inventory_positions
        where variant_id = (select variant_id from public.transfer_line_items
                            where id = (select l7 from __sf_ids))
          and location_id = (select origin_location_id from public.transfers
                             where id = (select t7 from __sf_ids))
          and disposition = 'Prime' and sublocation_id is null) = 0
   and (select on_hand_quantity from public.inventory_positions
        where variant_id = (select variant_id from public.transfer_line_items
                            where id = (select l7 from __sf_ids))
          and location_id = (select origin_location_id from public.transfers
                             where id = (select t7 from __sf_ids))
          and disposition = 'Prime' and sublocation_id is null) = 3
  then 0 else 1 end
where check_name = 'employee_found_ok';

-- can_write_off: false under the employee JWT, true under the owner.
set role authenticated;

do $$
declare
  v_emp_flag boolean;
begin
  select coalesce(
    (public.get_origin_shortfall_alert(
      (select origin_location_id from public.transfers
       where id = (select t7 from __sf_ids))) ->> 'can_write_off'
    )::boolean, false)
  into v_emp_flag;
  if v_emp_flag then
    update __sf_results set failures = failures + 1
    where check_name = 'can_write_off_flags';
  end if;
end $$;

select set_config('request.jwt.claim.sub',
  '66666666-6666-4666-8666-666666666666', true);
select set_config('request.jwt.claims',
  json_build_object('sub','66666666-6666-4666-8666-666666666666')::text, true);

do $$
declare
  v_owner_flag boolean;
begin
  select coalesce(
    (public.get_origin_shortfall_alert(
      (select origin_location_id from public.transfers
       where id = (select t7 from __sf_ids))) ->> 'can_write_off'
    )::boolean, false)
  into v_owner_flag;
  if not v_owner_flag then
    update __sf_results set failures = failures + 1
    where check_name = 'can_write_off_flags';
  end if;
end $$;

reset role;

-- ==================================================================
-- i. Controls: full-quantity untracked receive needs no confirm and
--    opens no shortfall; the tracked-unit flow moves the unit exactly
--    as before.
-- ==================================================================

set role authenticated;

do $$
begin
  perform public.finalize_transfer(
    (select t6 from __sf_ids),
    jsonb_build_object((select l6 from __sf_ids)::text, 2),
    (select a_owner from __sf_ids),
    null);
  perform public.finalize_transfer(
    (select t5 from __sf_ids),
    jsonb_build_object((select l5 from __sf_ids)::text, 1),
    (select a_owner from __sf_ids),
    null);
end $$;

reset role;

update __sf_results set failures = failures + case
  when (select status from public.transfers t
        join __sf_ids i on i.t6 = t.id) = 'finalized'
   and (select quantity_received from public.transfer_line_items
        where id = (select l6 from __sf_ids)) = 2
   and not exists (select 1 from public.transfer_shortfalls
                   where transfer_id = (select t6 from __sf_ids))
  then 0 else 1 end
where check_name = 'i_full_receive_unchanged';

update __sf_results set failures = failures + case
  when (select status from public.transfers t
        join __sf_ids i on i.t5 = t.id) = 'finalized'
   and (select u.status from public.units u
        join __sf_ids i on i.trk_unit = u.id) = 'STOCK'
   and (select u.location_id from public.units u
        join __sf_ids i on i.trk_unit = u.id)
        = (select destination_location_id from public.transfers
           where id = (select t5 from __sf_ids))
   and exists (select 1 from public.transfer_line_units tlu
               join __sf_ids i on i.l5 = tlu.transfer_line_item_id
               where tlu.received_at is not null)
   and not exists (select 1 from public.transfer_shortfalls
                   where transfer_id = (select t5 from __sf_ids))
  then 0 else 1 end
where check_name = 'i_tracked_unchanged';

-- ==================================================================

select * from __sf_results order by check_name;
select coalesce(sum(failures), 0) as total_failures from __sf_results;

rollback;
