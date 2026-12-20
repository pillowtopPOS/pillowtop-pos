-- Pickup-items-don't-block check (migration 208). This is not a migration.
--
-- Run in a Postgres harness AFTER installing migration 208. It builds a
-- throwaway company, store, owner employee, customer and products inside
-- a transaction that rolls back. Every assertion raises on failure;
-- completing the DO block means everything passed.
--
-- evaluate_journey_inventory runs through the same caller the stock
-- arrival paths use (evaluate_pending_inventory_for_variant) — the real
-- installed function, never a copy. Journeys are made Scheduled by a
-- BOOKED stop plus a delivery_scheduled event with the guard GUC armed;
-- handovers go through the real record_journey_fulfillment RPC.

begin;

insert into public.companies (name, business_timezone)
values ('__pdb__', 'America/Denver');
insert into public.stores (company_id, name, street_address, city, state, zip_code)
select id, '__pdb_store__', '100 Store St', 'Denver', 'CO', '80202'
from public.companies where name = '__pdb__';
insert into public.customers (
  first_name, last_name, phone, email,
  street_address, city, state, zip_code
) values
  ('PD', 'Bk', '1', 'pdb-co@example.com', '1 Co St', 'Denver', 'CO', '80202');

do $$
declare
  v_company uuid;
  v_store uuid;
  v_c uuid;
  v_del uuid;      -- stocked delivery variant
  v_pick uuid;     -- pickup variant, starts with no stock
  v_short uuid;    -- delivery variant, never stocked
  v_shared uuid;   -- one variant serving both a pickup and a delivery line
  v_pick_in uuid;  -- pickup variant, stocked from the start
  v_pick2 uuid;    -- pickup variant for the arrival/idempotency cases
  v_pick3 uuid;    -- pickup variant for the all-pickup arrival case
  v_owner uuid := gen_random_uuid();
  v_owner_id uuid;

  v_d1 date := current_date + 1;

  v_j uuid;
  v_j8 uuid;       -- the case-8/10 journey (kept across cases)
  v_line8 uuid;    -- its pickup line
  v_del_line uuid;
  v_pick_line uuid;
  v_state public.journey_state;
  v_event public.journey_event_type;
  v_is_closing boolean;
  v_count integer;
  v_open integer;
  v_status text;
begin
  select id into v_company from public.companies where name = '__pdb__';
  select id into v_store from public.stores where name = '__pdb_store__';
  select id into v_c from public.customers where email = 'pdb-co@example.com';

  insert into auth.users (
    id, email, raw_app_meta_data, raw_user_meta_data, created_at
  ) values
    (v_owner, '__pdb_owner__@example.com', '{}'::jsonb, '{}'::jsonb, now());

  insert into public.employees (home_store_id, first_name, role, auth_user_id)
  values (v_store, '__pdb_owner__', 'owner', v_owner);
  select id into v_owner_id from public.employees
    where auth_user_id = v_owner;

  insert into public.products (company_id, sku, item_name, price)
  values
    (v_company, 'PDB-DEL', 'Mattress', 60.00),
    (v_company, 'PDB-PICK', 'Pillow', 20.00),
    (v_company, 'PDB-SHORT', 'Short Mattress', 60.00),
    (v_company, 'PDB-SHARED', 'Shared Frame', 60.00),
    (v_company, 'PDB-PICKIN', 'In-Stock Pillow', 20.00),
    (v_company, 'PDB-PICK2', 'Late Pillow', 20.00),
    (v_company, 'PDB-PICK3', 'Solo Pillow', 20.00);
  select id into v_del from public.products where sku = 'PDB-DEL';
  select id into v_pick from public.products where sku = 'PDB-PICK';
  select id into v_short from public.products where sku = 'PDB-SHORT';
  select id into v_shared from public.products where sku = 'PDB-SHARED';
  select id into v_pick_in from public.products where sku = 'PDB-PICKIN';
  select id into v_pick2 from public.products where sku = 'PDB-PICK2';
  select id into v_pick3 from public.products where sku = 'PDB-PICK3';

  -- No assigned_warehouse_id on the fixture store: the delivery effective
  -- location is the store itself (same expression the function uses).
  insert into public.inventory_positions (
    variant_id, location_id, sublocation_id, disposition,
    on_hand_quantity, committed_quantity
  ) values
    (v_del, v_store, null, 'Prime', 10, 0),
    (v_pick_in, v_store, null, 'Prime', 5, 0);

  perform set_config('request.jwt.claim.sub', v_owner::text, true);
  perform set_config('request.jwt.claims',
    json_build_object('sub', v_owner::text)::text, true);

  insert into public.reservation_policies (company_id, trigger_type)
  values (v_company, 'order_creation')
  on conflict (company_id) do update set trigger_type = 'order_creation';

  -- ======================================================================
  -- Case 1: mixed order, delivery in stock, pickup item short =>
  -- Ready to Schedule (was Waiting for Inventory before 208).
  -- ======================================================================
  insert into public.sleep_journeys (customer_id, store_id, fulfillment_type)
  values (v_c, v_store, 'delivery') returning id into v_j;
  insert into public.journey_line_items (journey_id, item_name, quantity, unit_price, product_id)
  values (v_j, 'Mattress', 1, 60.00, v_del)
  returning id into v_del_line;
  insert into public.journey_line_items (journey_id, item_name, quantity, unit_price, product_id, fulfillment_type_override, pickup_location_id)
  values (v_j, 'Pillow', 1, 20.00, v_pick, 'pickup', v_store)
  returning id into v_pick_line;

  select current_state into v_state from public.sleep_journeys where id = v_j;
  if v_state <> 'Ready to Schedule' then
    raise exception '1: short pickup order is %, expected Ready to Schedule', v_state;
  end if;
  select status into v_status from public.journey_inventory_requirements
    where journey_id = v_j and variant_id = v_pick
      and status <> 'superseded';
  if v_status <> 'pending' then
    raise exception '1: pickup requirement is %, expected pending', v_status;
  end if;

  -- ======================================================================
  -- Case 2: mixed order, the DELIVERY item short => Waiting for
  -- Inventory (a short delivery item still blocks).
  -- ======================================================================
  insert into public.sleep_journeys (customer_id, store_id, fulfillment_type)
  values (v_c, v_store, 'delivery') returning id into v_j;
  insert into public.journey_line_items (journey_id, item_name, quantity, unit_price, product_id)
  values (v_j, 'Short Mattress', 1, 60.00, v_short);
  insert into public.journey_line_items (journey_id, item_name, quantity, unit_price, product_id, fulfillment_type_override, pickup_location_id)
  values (v_j, 'Pillow', 1, 20.00, v_pick, 'pickup', v_store);

  select current_state into v_state from public.sleep_journeys where id = v_j;
  if v_state <> 'Waiting for Inventory' then
    raise exception '2: short delivery order is %, expected Waiting for Inventory', v_state;
  end if;

  -- ======================================================================
  -- Case 3: pickup AND delivery lines share the same variant at the
  -- same effective location — one requirement row serves both, so the
  -- shortage still blocks.
  -- ======================================================================
  insert into public.sleep_journeys (customer_id, store_id, fulfillment_type)
  values (v_c, v_store, 'delivery') returning id into v_j;
  insert into public.journey_line_items (journey_id, item_name, quantity, unit_price, product_id)
  values (v_j, 'Shared Frame', 1, 60.00, v_shared);
  insert into public.journey_line_items (journey_id, item_name, quantity, unit_price, product_id, fulfillment_type_override, pickup_location_id)
  values (v_j, 'Shared Frame', 1, 60.00, v_shared, 'pickup', v_store);

  select count(*) into v_count from public.journey_inventory_requirements
    where journey_id = v_j and variant_id = v_shared
      and status in ('pending','ready');
  if v_count <> 1 then
    raise exception '3: shared variant made % requirements, expected 1 shared row', v_count;
  end if;
  select current_state into v_state from public.sleep_journeys where id = v_j;
  if v_state <> 'Waiting for Inventory' then
    raise exception '3: shared requirement order is %, expected Waiting for Inventory', v_state;
  end if;

  -- ======================================================================
  -- Case 4: all-pickup order short => Waiting for Inventory (unchanged).
  -- ======================================================================
  insert into public.sleep_journeys (customer_id, store_id, fulfillment_type)
  values (v_c, v_store, 'pickup') returning id into v_j;
  insert into public.journey_line_items (journey_id, item_name, quantity, unit_price, product_id, fulfillment_type_override, pickup_location_id)
  values (v_j, 'Pillow', 1, 20.00, v_pick, 'pickup', v_store);

  select current_state into v_state from public.sleep_journeys where id = v_j;
  if v_state <> 'Waiting for Inventory' then
    raise exception '4: all-pickup short order is %, expected Waiting for Inventory', v_state;
  end if;

  -- ======================================================================
  -- Case 5: all-delivery order short => Waiting for Inventory (unchanged).
  -- ======================================================================
  insert into public.sleep_journeys (customer_id, store_id, fulfillment_type)
  values (v_c, v_store, 'delivery') returning id into v_j;
  insert into public.journey_line_items (journey_id, item_name, quantity, unit_price, product_id)
  values (v_j, 'Short Mattress', 1, 60.00, v_short);

  select current_state into v_state from public.sleep_journeys where id = v_j;
  if v_state <> 'Waiting for Inventory' then
    raise exception '5: all-delivery short order is %, expected Waiting for Inventory', v_state;
  end if;

  -- ======================================================================
  -- Case 6: the whole path on a fresh mixed order — RTS with a short
  -- pickup item, book the stop, deliver the delivery group (non-closing),
  -- pickup stock arrives (requirement ready, state stays Scheduled, a
  -- call-the-customer follow-up lands), pickup handover closes the order.
  -- ======================================================================
  insert into public.sleep_journeys (customer_id, store_id, fulfillment_type)
  values (v_c, v_store, 'delivery') returning id into v_j;
  insert into public.journey_line_items (journey_id, item_name, quantity, unit_price, product_id)
  values (v_j, 'Mattress', 1, 60.00, v_del)
  returning id into v_del_line;
  insert into public.journey_line_items (journey_id, item_name, quantity, unit_price, product_id, fulfillment_type_override, pickup_location_id)
  values (v_j, 'Pillow', 1, 20.00, v_pick, 'pickup', v_store)
  returning id into v_pick_line;

  select current_state into v_state from public.sleep_journeys where id = v_j;
  if v_state <> 'Ready to Schedule' then
    raise exception '6: fixture order is %, expected Ready to Schedule', v_state;
  end if;

  insert into public.journey_events (journey_id, event_type, event_data, triggered_by, outcome)
  values (v_j, 'payment_completed',
    jsonb_build_object('amount', 80, 'method', 'CARD'), 'system', 'SUCCEEDED');
  insert into public.delivery_stops (company_id, store_id, journey_id, delivery_date, status, booked_by)
  values (v_company, v_store, v_j, v_d1, 'BOOKED', v_owner_id);
  perform set_config('pillowtop.delivery_event_write', 'on', true);
  insert into public.journey_events (journey_id, event_type, event_data, triggered_by)
  values (v_j, 'delivery_scheduled',
    jsonb_build_object('delivery_date', v_d1::text), 'system');
  perform set_config('pillowtop.delivery_event_write', '', true);

  select current_state into v_state from public.sleep_journeys where id = v_j;
  if v_state <> 'Scheduled' then
    raise exception '6: booked order is %, expected Scheduled', v_state;
  end if;

  -- Delivery group out first; pickup still waits. Non-closing.
  perform public.record_journey_fulfillment(
    v_j, jsonb_build_array(
      jsonb_build_object('line_item_id', v_del_line, 'quantity', 1)));

  select event_type into v_event from public.journey_events
    where journey_id = v_j
      and event_type in ('journey_fulfillment_recorded', 'delivery_completed')
    order by (event_type = 'delivery_completed') desc limit 1;
  if v_event <> 'journey_fulfillment_recorded' then
    raise exception '6: delivery handover wrote %, expected journey_fulfillment_recorded', v_event;
  end if;
  select f.is_closing into v_is_closing
    from public.journey_fulfillments f
    where f.journey_id = v_j order by f.recorded_at desc limit 1;
  if v_is_closing then
    raise exception '6: delivery handover marked is_closing while pickup waits';
  end if;
  select current_state into v_state from public.sleep_journeys where id = v_j;
  if v_state <> 'Scheduled' then
    raise exception '6: state moved to %, expected Scheduled to hold', v_state;
  end if;

  -- The pickup stock arrives at the store — the same caller a transfer
  -- finalize or PO receipt uses.
  insert into public.inventory_positions (
    variant_id, location_id, sublocation_id, disposition,
    on_hand_quantity, committed_quantity
  ) values (v_pick, v_store, null, 'Prime', 5, 0);
  perform public.evaluate_pending_inventory_for_variant(v_pick, v_store);

  select status into v_status from public.journey_inventory_requirements
    where journey_id = v_j and variant_id = v_pick
      and status <> 'superseded';
  if v_status <> 'ready' then
    raise exception '6: pickup requirement is %, expected ready after arrival', v_status;
  end if;
  select current_state into v_state from public.sleep_journeys where id = v_j;
  if v_state <> 'Scheduled' then
    raise exception '6: stored state moved to %, expected Scheduled to hold', v_state;
  end if;
  -- The arrival notice: a call-the-customer follow-up names the item.
  if not exists (
    select 1 from public.follow_ups
    where journey_id = v_j
      and type = 'inventory_shortage'
      and completed_at is null
      and notes like '%ready for pickup%'
  ) then
    raise exception '6: no pickup-arrival follow-up was written';
  end if;

  -- Pickup handover closes the order.
  perform public.record_journey_fulfillment(
    v_j, jsonb_build_array(
      jsonb_build_object('line_item_id', v_pick_line, 'quantity', 1)));

  select event_type into v_event from public.journey_events
    where journey_id = v_j
      and event_type in ('journey_fulfillment_recorded', 'delivery_completed')
    order by (event_type = 'delivery_completed') desc limit 1;
  if v_event <> 'delivery_completed' then
    raise exception '6: closing handover wrote %, expected delivery_completed', v_event;
  end if;
  select current_state into v_state from public.sleep_journeys where id = v_j;
  if v_state not in ('Sleep Trial', 'Completed') then
    raise exception '6: order is %, expected Sleep Trial or Completed', v_state;
  end if;

  -- ======================================================================
  -- Case 7: mixed order with the pickup item IN STOCK at creation — the
  -- requirement is inserted pending and reserved within the same call,
  -- which is NOT an arrival. Zero follow-ups; Ready to Schedule.
  -- ======================================================================
  insert into public.sleep_journeys (customer_id, store_id, fulfillment_type)
  values (v_c, v_store, 'delivery') returning id into v_j;
  insert into public.journey_line_items (journey_id, item_name, quantity, unit_price, product_id)
  values (v_j, 'Mattress', 1, 60.00, v_del);
  insert into public.journey_line_items (journey_id, item_name, quantity, unit_price, product_id, fulfillment_type_override, pickup_location_id)
  values (v_j, 'In-Stock Pillow', 1, 20.00, v_pick_in, 'pickup', v_store);

  select current_state into v_state from public.sleep_journeys where id = v_j;
  if v_state <> 'Ready to Schedule' then
    raise exception '7: in-stock pickup order is %, expected Ready to Schedule', v_state;
  end if;
  select count(*) into v_count from public.follow_ups
    where journey_id = v_j and notes like '%ready for pickup%';
  if v_count <> 0 then
    raise exception '7: % arrival follow-up(s) written for an in-stock pickup item', v_count;
  end if;

  -- ======================================================================
  -- Case 8: short pickup item, stock later arrives through the real
  -- caller — exactly ONE open follow-up, stored state untouched. A
  -- second evaluation writes no more.
  -- ======================================================================
  insert into public.sleep_journeys (customer_id, store_id, fulfillment_type)
  values (v_c, v_store, 'delivery') returning id into v_j8;
  insert into public.journey_line_items (journey_id, item_name, quantity, unit_price, product_id)
  values (v_j8, 'Mattress', 1, 60.00, v_del);
  insert into public.journey_line_items (journey_id, item_name, quantity, unit_price, product_id, fulfillment_type_override, pickup_location_id)
  values (v_j8, 'Late Pillow', 1, 20.00, v_pick2, 'pickup', v_store)
  returning id into v_line8;

  select current_state into v_state from public.sleep_journeys where id = v_j8;
  if v_state <> 'Ready to Schedule' then
    raise exception '8: fixture order is %, expected Ready to Schedule', v_state;
  end if;
  select count(*) into v_count from public.follow_ups
    where journey_id = v_j8 and notes like '%ready for pickup%';
  if v_count <> 0 then
    raise exception '8: order creation wrote % arrival follow-up(s)', v_count;
  end if;

  -- Arrival via the same caller a transfer finalize or PO receipt uses.
  insert into public.inventory_positions (
    variant_id, location_id, sublocation_id, disposition,
    on_hand_quantity, committed_quantity
  ) values (v_pick2, v_store, null, 'Prime', 1, 0);
  perform public.evaluate_pending_inventory_for_variant(v_pick2, v_store);

  select status into v_status from public.journey_inventory_requirements
    where journey_id = v_j8 and variant_id = v_pick2
      and status <> 'superseded';
  if v_status <> 'ready' then
    raise exception '8: pickup requirement is %, expected ready after arrival', v_status;
  end if;
  select current_state into v_state from public.sleep_journeys where id = v_j8;
  if v_state <> 'Ready to Schedule' then
    raise exception '8: stored state moved to %, expected Ready to Schedule to hold', v_state;
  end if;
  select count(*) into v_open from public.follow_ups
    where journey_id = v_j8 and completed_at is null
      and notes like '%ready for pickup%';
  if v_open <> 1 then
    raise exception '8: % open arrival follow-ups, expected exactly 1', v_open;
  end if;

  -- Re-evaluate: the requirement is already ready, and the open
  -- follow-up must not be duplicated.
  perform public.evaluate_journey_inventory(v_j8);
  select count(*) into v_count from public.follow_ups
    where journey_id = v_j8 and notes like '%ready for pickup%';
  select count(*) into v_open from public.follow_ups
    where journey_id = v_j8 and completed_at is null
      and notes like '%ready for pickup%';
  if v_count <> 1 or v_open <> 1 then
    raise exception '8: re-evaluation left % total / % open follow-ups, expected 1/1', v_count, v_open;
  end if;

  -- ======================================================================
  -- Case 9: arrivals that must NOT write the follow-up — a delivery
  -- item's arrival on an all-delivery order, and a pickup item's
  -- arrival on an all-pickup order.
  -- ======================================================================
  insert into public.sleep_journeys (customer_id, store_id, fulfillment_type)
  values (v_c, v_store, 'delivery') returning id into v_j;
  insert into public.journey_line_items (journey_id, item_name, quantity, unit_price, product_id)
  values (v_j, 'Short Mattress', 1, 60.00, v_short);
  select current_state into v_state from public.sleep_journeys where id = v_j;
  if v_state <> 'Waiting for Inventory' then
    raise exception '9a: fixture order is %, expected Waiting for Inventory', v_state;
  end if;
  insert into public.inventory_positions (
    variant_id, location_id, sublocation_id, disposition,
    on_hand_quantity, committed_quantity
  ) values (v_short, v_store, null, 'Prime', 4, 0);
  perform public.evaluate_pending_inventory_for_variant(v_short, v_store);
  select current_state into v_state from public.sleep_journeys where id = v_j;
  if v_state <> 'Ready to Schedule' then
    raise exception '9a: delivery-item arrival left %, expected Ready to Schedule', v_state;
  end if;
  select count(*) into v_count from public.follow_ups
    where journey_id = v_j and notes like '%ready for pickup%';
  if v_count <> 0 then
    raise exception '9a: delivery-item arrival wrote % pickup follow-up(s)', v_count;
  end if;

  insert into public.sleep_journeys (customer_id, store_id, fulfillment_type)
  values (v_c, v_store, 'pickup') returning id into v_j;
  insert into public.journey_line_items (journey_id, item_name, quantity, unit_price, product_id, fulfillment_type_override, pickup_location_id)
  values (v_j, 'Solo Pillow', 1, 20.00, v_pick3, 'pickup', v_store);
  select current_state into v_state from public.sleep_journeys where id = v_j;
  if v_state <> 'Waiting for Inventory' then
    raise exception '9b: fixture order is %, expected Waiting for Inventory', v_state;
  end if;
  insert into public.inventory_positions (
    variant_id, location_id, sublocation_id, disposition,
    on_hand_quantity, committed_quantity
  ) values (v_pick3, v_store, null, 'Prime', 4, 0);
  perform public.evaluate_pending_inventory_for_variant(v_pick3, v_store);
  select current_state into v_state from public.sleep_journeys where id = v_j;
  if v_state <> 'Ready to Schedule' then
    raise exception '9b: all-pickup arrival left %, expected Ready to Schedule', v_state;
  end if;
  select count(*) into v_count from public.follow_ups
    where journey_id = v_j and notes like '%ready for pickup%';
  if v_count <> 0 then
    raise exception '9b: all-pickup arrival wrote % follow-up(s)', v_count;
  end if;

  -- ======================================================================
  -- Case 10: a COMPLETED follow-up must not block a later, separate
  -- shortage-and-arrival on the same journey (case 8's order).
  -- Grow the pickup line past available stock (the row re-pends inside
  -- that call — not an arrival), then arrive again: one new open
  -- follow-up, two total.
  -- ======================================================================
  update public.follow_ups set completed_at = now()
    where journey_id = v_j8 and completed_at is null
      and notes like '%ready for pickup%';

  -- 1 on hand, 1 committed -> available 0; quantity 1 -> 3 re-pends.
  update public.journey_line_items set quantity = 3 where id = v_line8;
  select status into v_status from public.journey_inventory_requirements
    where journey_id = v_j8 and variant_id = v_pick2
      and status <> 'superseded';
  if v_status <> 'pending' then
    raise exception '10: grown requirement is %, expected pending', v_status;
  end if;
  select count(*) into v_open from public.follow_ups
    where journey_id = v_j8 and completed_at is null
      and notes like '%ready for pickup%';
  if v_open <> 0 then
    raise exception '10: re-pending the requirement wrote % open follow-up(s)', v_open;
  end if;

  update public.inventory_positions
    set on_hand_quantity = 4
    where variant_id = v_pick2 and location_id = v_store
      and disposition = 'Prime';
  perform public.evaluate_pending_inventory_for_variant(v_pick2, v_store);

  select count(*) into v_count from public.follow_ups
    where journey_id = v_j8 and notes like '%ready for pickup%';
  select count(*) into v_open from public.follow_ups
    where journey_id = v_j8 and completed_at is null
      and notes like '%ready for pickup%';
  if v_count <> 2 or v_open <> 1 then
    raise exception '10: second arrival left % total / % open follow-ups, expected 2/1', v_count, v_open;
  end if;

  -- Back to the default policy (harmless inside the rollback).
  update public.reservation_policies
  set trigger_type = 'paid_in_full' where company_id = v_company;

  raise notice 'pickup_items_dont_block_check: PASS';
end $$;

rollback;
