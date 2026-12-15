-- Mixed-orders check (migration 206). This is not a migration.
--
-- Run in a Postgres harness AFTER installing migration 206. It builds a
-- throwaway company, store, owner employee, customer and products
-- inside a transaction that rolls back. Every assertion raises on
-- failure; completing the DO block means everything passed.
--
-- Journeys are made Scheduled by inserting a BOOKED stop plus a
-- delivery_scheduled event with the guard GUC armed — the same two
-- writes book_delivery_stop performs. Payments under test go through
-- the real record_payment_event RPC as the owner JWT. Handovers go
-- through the real record_journey_fulfillment RPC.

begin;

insert into public.companies (name, business_timezone)
values ('__moc__', 'America/Denver');
insert into public.stores (company_id, name, street_address, city, state, zip_code)
select id, '__moc_store__', '100 Store St', 'Denver', 'CO', '80202'
from public.companies where name = '__moc__';
insert into public.customers (
  first_name, last_name, phone, email,
  street_address, city, state, zip_code
) values
  ('MO', 'Co', '1', 'moc-co@example.com', '1 Co St', 'Denver', 'CO', '80202');

do $$
declare
  v_company uuid;
  v_store uuid;
  v_c uuid;
  v_prod uuid;
  v_owner uuid := gen_random_uuid();
  v_owner_id uuid;

  v_d1 date := current_date + 1;
  v_d3 date := current_date + 3;

  v_j uuid;
  v_jAll uuid;
  v_jMix uuid;
  v_jLock uuid;
  v_del_line uuid;
  v_pick_line uuid;
  v_state public.journey_state;
  v_bad boolean;
  v_msg text;
  v_count integer;
  v_fulfillment_id uuid;
  v_method text;
  v_is_closing boolean;
  v_event public.journey_event_type;
begin
  select id into v_company from public.companies where name = '__moc__';
  select id into v_store from public.stores where name = '__moc_store__';
  select id into v_c from public.customers where email = 'moc-co@example.com';

  insert into auth.users (
    id, email, raw_app_meta_data, raw_user_meta_data, created_at
  ) values
    (v_owner, '__moc_owner__@example.com', '{}'::jsonb, '{}'::jsonb, now());

  insert into public.employees (home_store_id, first_name, role, auth_user_id)
  values (v_store, '__moc_owner__', 'owner', v_owner);
  select id into v_owner_id from public.employees
    where auth_user_id = v_owner;

  insert into public.products (company_id, sku, item_name, price)
  values (v_company, 'MOC-STOCK', 'Stocked Pillow', 60.00);
  select id into v_prod from public.products where sku = 'MOC-STOCK';

  insert into public.inventory_positions (
    variant_id, location_id, sublocation_id, disposition,
    on_hand_quantity, committed_quantity
  ) values (v_prod, v_store, null, 'Prime', 10, 0);

  insert into public.delivery_day_adjustments (company_id, date, extra_slots)
  values (v_company, v_d3, 5);

  perform set_config('request.jwt.claim.sub', v_owner::text, true);
  perform set_config('request.jwt.claims',
    json_build_object('sub', v_owner::text)::text, true);

  -- order_creation reservation policy: a line insert reserves stock and
  -- lands the order in Ready to Schedule unpaid (the only legit
  -- balance-due, handover-allowed state).
  insert into public.reservation_policies (company_id, trigger_type)
  values (v_company, 'order_creation')
  on conflict (company_id) do update set trigger_type = 'order_creation';

  -- ======================================================================
  -- Case 1: book_delivery_stop refuses an order whose lines are ALL
  -- pickup overrides even though order-level says 'delivery'.
  -- ======================================================================
  insert into public.sleep_journeys (customer_id, store_id, fulfillment_type)
  values (v_c, v_store, 'delivery') returning id into v_jAll;
  insert into public.journey_line_items (journey_id, item_name, quantity, unit_price, product_id, fulfillment_type_override, pickup_location_id)
  values
    (v_jAll, 'Pillow', 1, 60.00, v_prod, 'pickup', v_store),
    (v_jAll, 'Sheets', 1, 40.00, v_prod, 'pickup', v_store);

  -- Stocked pickup lines reserve under order_creation and the order
  -- lands Ready to Schedule unpaid — the refusal below must be the
  -- no-delivery-lines check, never "not ready".
  select current_state into v_state from public.sleep_journeys where id = v_jAll;
  if v_state <> 'Ready to Schedule' then
    raise exception '1: fixture order is %, expected Ready to Schedule', v_state;
  end if;

  v_bad := false;
  begin
    perform public.book_delivery_stop(v_jAll, v_d3, null);
  exception when others then v_bad := true; v_msg := sqlerrm; end;
  if not v_bad or v_msg <> 'This order has no items for delivery.' then
    raise exception '1: all-pickup-override order was not refused: %', v_msg;
  end if;

  -- ======================================================================
  -- Case 2: pickup handover refused with a balance due, allowed at $0.
  -- Order-level 'delivery', single pickup line, stocked at the store.
  -- ======================================================================
  insert into public.sleep_journeys (customer_id, store_id, fulfillment_type)
  values (v_c, v_store, 'delivery') returning id into v_j;
  insert into public.journey_line_items (journey_id, item_name, quantity, unit_price, product_id, fulfillment_type_override, pickup_location_id)
  values (v_j, 'Pillow', 1, 60.00, v_prod, 'pickup', v_store)
  returning id into v_pick_line;

  select current_state into v_state from public.sleep_journeys where id = v_j;
  if v_state not in ('Ready to Schedule', 'Waiting for Inventory') then
    raise exception '2: fixture order is %, expected a handover-allowed state', v_state;
  end if;

  v_bad := false;
  begin
    perform public.record_journey_fulfillment(
      v_j, jsonb_build_array(
        jsonb_build_object('line_item_id', v_pick_line, 'quantity', 1)));
  exception when others then v_bad := true; v_msg := sqlerrm; end;
  if not v_bad
     or v_msg not like '%balance due of $60.00%'
     or v_msg not like '%Take payment for the remaining balance, then hand over the items%' then
    raise exception '2: balance-due pickup handover not refused: %', v_msg;
  end if;

  perform public.record_payment_event(
    v_j, jsonb_build_object('amount', 60, 'method', 'CARD'),
    'moc-2-pay', 'SUCCEEDED', 'system', null);

  perform public.record_journey_fulfillment(
    v_j, jsonb_build_array(
      jsonb_build_object('line_item_id', v_pick_line, 'quantity', 1)));

  select count(*) into v_count from public.journey_fulfillment_units
    where journey_id = v_j;
  if v_count <> 1 then
    raise exception '2: paid pickup handover wrote % units, expected 1', v_count;
  end if;

  -- ======================================================================
  -- Cases 4-6: the mixed-order event stream on one Scheduled journey:
  --   delivery line + pickup line, paid in full, BOOKED stop.
  -- ======================================================================
  insert into public.sleep_journeys (customer_id, store_id, fulfillment_type)
  values (v_c, v_store, 'delivery') returning id into v_jMix;
  insert into public.journey_line_items (journey_id, item_name, quantity, unit_price)
  values (v_jMix, 'Mattress', 1, 137.00)
  returning id into v_del_line;
  insert into public.journey_line_items (journey_id, item_name, quantity, unit_price, fulfillment_type_override, pickup_location_id)
  values (v_jMix, 'Pillow', 1, 20.00, 'pickup', v_store)
  returning id into v_pick_line;
  insert into public.journey_events (journey_id, event_type, event_data, triggered_by, outcome)
  values (v_jMix, 'payment_completed',
    jsonb_build_object('amount', 157, 'method', 'CARD'), 'system', 'SUCCEEDED');

  insert into public.delivery_stops (company_id, store_id, journey_id, delivery_date, status, booked_by)
  values (v_company, v_store, v_jMix, v_d1, 'BOOKED', v_owner_id);
  perform set_config('pillowtop.delivery_event_write', 'on', true);
  insert into public.journey_events (journey_id, event_type, event_data, triggered_by)
  values (v_jMix, 'delivery_scheduled',
    jsonb_build_object('delivery_date', v_d1::text), 'system');
  perform set_config('pillowtop.delivery_event_write', '', true);

  select current_state into v_state from public.sleep_journeys where id = v_jMix;
  if v_state <> 'Scheduled' then
    raise exception '4-6: fixture order is %, expected Scheduled', v_state;
  end if;

  -- Case 4: pickup lines out first, delivery pending. Non-closing
  -- journey_fulfillment_recorded; state stays Scheduled.
  perform public.record_journey_fulfillment(
    v_jMix, jsonb_build_array(
      jsonb_build_object('line_item_id', v_pick_line, 'quantity', 1)));

  select event_type into v_event from public.journey_events
    where journey_id = v_jMix
      and event_type in ('journey_fulfillment_recorded', 'delivery_completed')
    order by (event_type = 'delivery_completed') desc limit 1;
  if v_event <> 'journey_fulfillment_recorded' then
    raise exception '4: partial pickup wrote %, expected journey_fulfillment_recorded', v_event;
  end if;
  select f.method, f.is_closing into v_method, v_is_closing
    from public.journey_fulfillments f
    where f.journey_id = v_jMix order by f.recorded_at desc limit 1;
  if v_method <> 'pickup' or v_is_closing then
    raise exception '4: fulfillment row wrong (method %, closing %)', v_method, v_is_closing;
  end if;
  select current_state into v_state from public.sleep_journeys where id = v_jMix;
  if v_state <> 'Scheduled' then
    raise exception '4: state moved to %, expected Scheduled to hold', v_state;
  end if;

  -- Case 5: delivery group done, pickup pending... wait — case 4 already
  -- took the pickup. Reorder the stream: reset by making a second mixed
  -- order for case 5 (delivery first, pickup pending).
  insert into public.sleep_journeys (customer_id, store_id, fulfillment_type)
  values (v_c, v_store, 'delivery') returning id into v_jLock;
  insert into public.journey_line_items (journey_id, item_name, quantity, unit_price)
  values (v_jLock, 'Mattress', 1, 137.00)
  returning id into v_del_line;
  insert into public.journey_line_items (journey_id, item_name, quantity, unit_price, fulfillment_type_override, pickup_location_id)
  values (v_jLock, 'Pillow', 1, 20.00, 'pickup', v_store)
  returning id into v_pick_line;
  insert into public.journey_events (journey_id, event_type, event_data, triggered_by, outcome)
  values (v_jLock, 'payment_completed',
    jsonb_build_object('amount', 157, 'method', 'CARD'), 'system', 'SUCCEEDED');
  insert into public.delivery_stops (company_id, store_id, journey_id, delivery_date, status, booked_by)
  values (v_company, v_store, v_jLock, v_d1, 'BOOKED', v_owner_id);
  perform set_config('pillowtop.delivery_event_write', 'on', true);
  insert into public.journey_events (journey_id, event_type, event_data, triggered_by)
  values (v_jLock, 'delivery_scheduled',
    jsonb_build_object('delivery_date', v_d1::text), 'system');
  perform set_config('pillowtop.delivery_event_write', '', true);

  -- Case 5: every delivery line out together while pickup waits.
  perform public.record_journey_fulfillment(
    v_jLock, jsonb_build_array(
      jsonb_build_object('line_item_id', v_del_line, 'quantity', 1)));

  select event_type into v_event from public.journey_events
    where journey_id = v_jLock
      and event_type in ('journey_fulfillment_recorded', 'delivery_completed')
    order by (event_type = 'delivery_completed') desc limit 1;
  if v_event <> 'journey_fulfillment_recorded' then
    raise exception '5: delivery-group handover wrote %, expected journey_fulfillment_recorded', v_event;
  end if;
  select f.is_closing into v_is_closing
    from public.journey_fulfillments f
    where f.journey_id = v_jLock order by f.recorded_at desc limit 1;
  if v_is_closing then
    raise exception '5: non-closing handover marked is_closing';
  end if;
  select status into v_method from public.delivery_stops
    where journey_id = v_jLock;
  if v_method <> 'COMPLETED' then
    raise exception '5: BOOKED stop is %, expected COMPLETED', v_method;
  end if;
  select current_state into v_state from public.sleep_journeys where id = v_jLock;
  if v_state <> 'Scheduled' then
    raise exception '5: state moved to %, expected Scheduled to hold', v_state;
  end if;
  select delivered_at is not null into v_bad from public.sleep_journeys where id = v_jLock;
  if v_bad then
    raise exception '5: delivered_at stamped on a non-closing handover';
  end if;

  -- Case 3a: pickup handover under a CLOSED route lock stays allowed.
  -- Lock it AFTER the delivery group went out is impossible (stop is
  -- COMPLETED), so lock the case-4 order instead — it still has a BOOKED
  -- stop on a closable day and its pickup line is already out; the
  -- remaining delivery line is what stays locked.
  insert into public.delivery_day_plans (company_id, date, status, closed_at)
  values (v_company, v_d1, 'CLOSED', now())
  on conflict (company_id, date) do update set status = 'CLOSED', closed_at = now();

  if not public.journey_is_route_locked(v_jMix) then
    raise exception '3a: case-4 order is not route-locked';
  end if;

  -- The case-4 order's only remaining group is delivery — locked for
  -- fulfilment? No: deliveries are finalized by warehouse, and the lock
  -- spec only frees pickup. A locked order CAN still take its remaining
  -- pickup items — verify on the locked order by re-picking with the
  -- already-taken line (refused) then a fresh locked journey.
  insert into public.sleep_journeys (customer_id, store_id, fulfillment_type)
  values (v_c, v_store, 'delivery') returning id into v_j;
  insert into public.journey_line_items (journey_id, item_name, quantity, unit_price, fulfillment_type_override, pickup_location_id)
  values (v_j, 'Pillow', 1, 60.00, 'pickup', v_store)
  returning id into v_pick_line;
  insert into public.journey_line_items (journey_id, item_name, quantity, unit_price)
  values (v_j, 'Mattress', 1, 100.00)
  returning id into v_del_line;
  insert into public.journey_events (journey_id, event_type, event_data, triggered_by, outcome)
  values (v_j, 'payment_completed',
    jsonb_build_object('amount', 160, 'method', 'CARD'), 'system', 'SUCCEEDED');
  insert into public.delivery_stops (company_id, store_id, journey_id, delivery_date, status, booked_by)
  values (v_company, v_store, v_j, v_d1, 'BOOKED', v_owner_id);
  perform set_config('pillowtop.delivery_event_write', 'on', true);
  insert into public.journey_events (journey_id, event_type, event_data, triggered_by)
  values (v_j, 'delivery_scheduled',
    jsonb_build_object('delivery_date', v_d1::text), 'system');
  perform set_config('pillowtop.delivery_event_write', '', true);

  if not public.journey_is_route_locked(v_j) then
    raise exception '3a: fresh locked order is not route-locked';
  end if;

  perform public.record_journey_fulfillment(
    v_j, jsonb_build_array(
      jsonb_build_object('line_item_id', v_pick_line, 'quantity', 1)));
  select count(*) into v_count from public.journey_fulfillment_units
    where journey_id = v_j;
  if v_count <> 1 then
    raise exception '3a: pickup under route lock wrote % units, expected 1', v_count;
  end if;

  -- Payments and edits still refuse under the same lock.
  v_bad := false;
  begin
    perform public.record_payment_event(
      v_j, jsonb_build_object('amount', 1, 'method', 'CARD'),
      'moc-3-pay', 'SUCCEEDED', 'system', null);
  exception when others then v_bad := true; v_msg := sqlerrm; end;
  if not v_bad or v_msg not like '%route is closed%' then
    raise exception '3a: payment under lock was not refused: %', v_msg;
  end if;
  -- Real requests are separate transactions; the armed bypass from the
  -- pickup handover above would otherwise let this edit through.
  perform set_config('pillowtop.route_lock_write', '', true);
  v_bad := false;
  begin
    update public.journey_line_items set unit_price = 1 where id = v_del_line;
  exception when others then v_bad := true; v_msg := sqlerrm; end;
  if not v_bad or v_msg not like '%route is closed%' then
    raise exception '3a: line edit under lock was not refused: %', v_msg;
  end if;

  -- Case 6: everything out → closing delivery_completed → Completed
  -- (no sleep trial items on product-less lines). v_pick_line points at
  -- case 3a's order now; re-select this order's pickup line.
  select id into v_pick_line from public.journey_line_items
    where journey_id = v_jLock and fulfillment_type_override = 'pickup';
  perform public.record_journey_fulfillment(
    v_jLock, jsonb_build_array(
      jsonb_build_object('line_item_id', v_pick_line, 'quantity', 1)));

  select event_type into v_event from public.journey_events
    where journey_id = v_jLock
      and event_type in ('journey_fulfillment_recorded', 'delivery_completed')
    order by (event_type = 'delivery_completed') desc limit 1;
  if v_event <> 'delivery_completed' then
    raise exception '6: closing handover wrote %, expected delivery_completed', v_event;
  end if;
  select current_state into v_state from public.sleep_journeys where id = v_jLock;
  if v_state not in ('Sleep Trial', 'Completed') then
    raise exception '6: order is %, expected Sleep Trial or Completed', v_state;
  end if;

  -- Back to the default policy (harmless inside the rollback, keeps the
  -- diff honest if a harness ever runs without it).
  update public.reservation_policies
  set trigger_type = 'paid_in_full' where company_id = v_company;

  raise notice 'mixed_orders_check: PASS';
end $$;

rollback;
