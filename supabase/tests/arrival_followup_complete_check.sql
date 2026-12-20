-- Arrival-follow-up auto-complete check (migration 209). This is not a
-- migration.
--
-- Run in a Postgres harness AFTER installing migration 209. It builds a
-- throwaway company, store, owner employee, customer and products inside
-- a transaction that rolls back. Every assertion raises on failure;
-- completing the DO block means everything passed.
--
-- Every handover goes through the real record_journey_fulfillment RPC so
-- the trg_jfu_complete_arrival_followup trigger fires exactly as it does
-- in production. The follow-up itself is created by the real
-- evaluate_journey_inventory (208) through its real caller
-- evaluate_pending_inventory_for_variant. Journeys are made Scheduled by
-- a BOOKED stop plus a delivery_scheduled event with the guard GUC
-- armed; events are counted deterministically, never by created_at.

begin;

insert into public.companies (name, business_timezone)
values ('__afc__', 'America/Denver');
insert into public.stores (company_id, name, street_address, city, state, zip_code)
select id, '__afc_store__', '100 Store St', 'Denver', 'CO', '80202'
from public.companies where name = '__afc__';
insert into public.customers (
  first_name, last_name, phone, email,
  street_address, city, state, zip_code
) values
  ('AF', 'Ck', '1', 'afc-co@example.com', '1 Co St', 'Denver', 'CO', '80202');

do $$
declare
  v_company uuid;
  v_store uuid;
  v_c uuid;
  v_del uuid;      -- stocked delivery variant
  v_p1 uuid;       -- pickup variant, single-unit cases
  v_p2 uuid;       -- pickup variant, two-unit case
  v_p3 uuid;       -- pickup variant, delivery-first case
  v_p4 uuid;       -- pickup variant, two-line case (line A)
  v_p5 uuid;       -- pickup variant, two-line case (line B)
  v_owner uuid := gen_random_uuid();
  v_owner_id uuid;

  v_d1 date := current_date + 1;

  v_j uuid;
  v_del_line uuid;
  v_pick_line uuid;
  v_pick_b uuid;
  v_state public.journey_state;
  v_count integer;
  v_open integer;
begin
  select id into v_company from public.companies where name = '__afc__';
  select id into v_store from public.stores where name = '__afc_store__';
  select id into v_c from public.customers where email = 'afc-co@example.com';

  insert into auth.users (
    id, email, raw_app_meta_data, raw_user_meta_data, created_at
  ) values
    (v_owner, '__afc_owner__@example.com', '{}'::jsonb, '{}'::jsonb, now());

  insert into public.employees (home_store_id, first_name, role, auth_user_id)
  values (v_store, '__afc_owner__', 'owner', v_owner);
  select id into v_owner_id from public.employees
    where auth_user_id = v_owner;

  insert into public.products (company_id, sku, item_name, price)
  values
    (v_company, 'AFC-DEL', 'Mattress', 60.00),
    (v_company, 'AFC-P1', 'Pillow One', 20.00),
    (v_company, 'AFC-P2', 'Pillow Two', 20.00),
    (v_company, 'AFC-P3', 'Pillow Three', 20.00),
    (v_company, 'AFC-P4', 'Pillow Four', 20.00),
    (v_company, 'AFC-P5', 'Pillow Five', 20.00);
  select id into v_del from public.products where sku = 'AFC-DEL';
  select id into v_p1 from public.products where sku = 'AFC-P1';
  select id into v_p2 from public.products where sku = 'AFC-P2';
  select id into v_p3 from public.products where sku = 'AFC-P3';
  select id into v_p4 from public.products where sku = 'AFC-P4';
  select id into v_p5 from public.products where sku = 'AFC-P5';

  insert into public.inventory_positions (
    variant_id, location_id, sublocation_id, disposition,
    on_hand_quantity, committed_quantity
  ) values (v_del, v_store, null, 'Prime', 10, 0);

  perform set_config('request.jwt.claim.sub', v_owner::text, true);
  perform set_config('request.jwt.claims',
    json_build_object('sub', v_owner::text)::text, true);

  insert into public.reservation_policies (company_id, trigger_type)
  values (v_company, 'order_creation')
  on conflict (company_id) do update set trigger_type = 'order_creation';

  -- ======================================================================
  -- Case 1: pickup handover of the last pickup unit completes the
  -- arrival follow-up; unrelated open follow-ups stay open.
  -- ======================================================================
  insert into public.sleep_journeys (customer_id, store_id, fulfillment_type)
  values (v_c, v_store, 'delivery') returning id into v_j;
  insert into public.journey_line_items (journey_id, item_name, quantity, unit_price, product_id)
  values (v_j, 'Mattress', 1, 60.00, v_del)
  returning id into v_del_line;
  insert into public.journey_line_items (journey_id, item_name, quantity, unit_price, product_id, fulfillment_type_override, pickup_location_id)
  values (v_j, 'Pillow One', 1, 20.00, v_p1, 'pickup', v_store)
  returning id into v_pick_line;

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

  -- The pickup stock arrives — real caller, real evaluate (208 writes
  -- the follow-up).
  insert into public.inventory_positions (
    variant_id, location_id, sublocation_id, disposition,
    on_hand_quantity, committed_quantity
  ) values (v_p1, v_store, null, 'Prime', 5, 0);
  perform public.evaluate_pending_inventory_for_variant(v_p1, v_store);

  select count(*) into v_open from public.follow_ups
    where journey_id = v_j and completed_at is null
      and type = 'inventory_shortage'
      and notes like '%ready for pickup. Call the customer.%';
  if v_open <> 1 then
    raise exception '1: % open arrival follow-ups, expected 1', v_open;
  end if;

  -- Unrelated open follow-ups on the same journey: a different type
  -- carrying the same wording, and the same type with different wording.
  -- Neither may be touched by the trigger.
  insert into public.follow_ups (journey_id, employee_id, type, due_at, notes, method)
  values
    (v_j, v_owner_id, 'interaction', now(),
     'Pillow One is back in stock at the store and ready for pickup. Call the customer.',
     'phone'),
    (v_j, v_owner_id, 'inventory_shortage', now(),
     'Some other shortage note.', 'phone');

  -- The pickup handover (the last pickup unit goes out).
  perform public.record_journey_fulfillment(
    v_j, jsonb_build_array(
      jsonb_build_object('line_item_id', v_pick_line, 'quantity', 1)));

  select count(*) into v_count from public.follow_ups
    where journey_id = v_j and completed_at is not null
      and type = 'inventory_shortage'
      and notes like '%is back in stock at%ready for pickup. Call the customer.%';
  select count(*) into v_open from public.follow_ups
    where journey_id = v_j and completed_at is null
      and type = 'inventory_shortage'
      and notes like '%is back in stock at%ready for pickup. Call the customer.%';
  if v_count <> 1 or v_open <> 0 then
    raise exception '1: pickup handover left % completed / % open arrival follow-ups, expected 1/0',
      v_count, v_open;
  end if;
  select count(*) into v_open from public.follow_ups
    where journey_id = v_j and completed_at is null
      and notes in (
        'Pillow One is back in stock at the store and ready for pickup. Call the customer.',
        'Some other shortage note.');
  if v_open <> 2 then
    raise exception '1: % unrelated follow-ups still open, expected 2', v_open;
  end if;

  -- ======================================================================
  -- Case 2: handing over only part of a multi-unit pickup line does
  -- NOT complete; the second unit does.
  -- ======================================================================
  insert into public.sleep_journeys (customer_id, store_id, fulfillment_type)
  values (v_c, v_store, 'delivery') returning id into v_j;
  insert into public.journey_line_items (journey_id, item_name, quantity, unit_price, product_id)
  values (v_j, 'Mattress', 1, 60.00, v_del)
  returning id into v_del_line;
  insert into public.journey_line_items (journey_id, item_name, quantity, unit_price, product_id, fulfillment_type_override, pickup_location_id)
  values (v_j, 'Pillow Two', 2, 20.00, v_p2, 'pickup', v_store)
  returning id into v_pick_line;

  insert into public.journey_events (journey_id, event_type, event_data, triggered_by, outcome)
  values (v_j, 'payment_completed',
    jsonb_build_object('amount', 100, 'method', 'CARD'), 'system', 'SUCCEEDED');
  insert into public.delivery_stops (company_id, store_id, journey_id, delivery_date, status, booked_by)
  values (v_company, v_store, v_j, v_d1, 'BOOKED', v_owner_id);
  perform set_config('pillowtop.delivery_event_write', 'on', true);
  insert into public.journey_events (journey_id, event_type, event_data, triggered_by)
  values (v_j, 'delivery_scheduled',
    jsonb_build_object('delivery_date', v_d1::text), 'system');
  perform set_config('pillowtop.delivery_event_write', '', true);

  insert into public.inventory_positions (
    variant_id, location_id, sublocation_id, disposition,
    on_hand_quantity, committed_quantity
  ) values (v_p2, v_store, null, 'Prime', 5, 0);
  perform public.evaluate_pending_inventory_for_variant(v_p2, v_store);

  select count(*) into v_open from public.follow_ups
    where journey_id = v_j and completed_at is null
      and notes like '%ready for pickup. Call the customer.%';
  if v_open <> 1 then
    raise exception '2: % open arrival follow-ups, expected 1', v_open;
  end if;

  -- First of two units: one pickup unit remains, notice stays open.
  perform public.record_journey_fulfillment(
    v_j, jsonb_build_array(
      jsonb_build_object('line_item_id', v_pick_line, 'quantity', 1)));

  select count(*) into v_open from public.follow_ups
    where journey_id = v_j and completed_at is null
      and notes like '%ready for pickup. Call the customer.%';
  if v_open <> 1 then
    raise exception '2: partial pickup closed the notice (% open), expected 1 open', v_open;
  end if;

  -- Second of two units: the pickup group is empty, notice completes.
  perform public.record_journey_fulfillment(
    v_j, jsonb_build_array(
      jsonb_build_object('line_item_id', v_pick_line, 'quantity', 1)));

  select count(*) into v_open from public.follow_ups
    where journey_id = v_j and completed_at is null
      and notes like '%ready for pickup. Call the customer.%';
  if v_open <> 0 then
    raise exception '2: final pickup unit left % open arrival follow-ups', v_open;
  end if;

  -- ======================================================================
  -- Case 3: a DELIVERY handover does not complete an open notice.
  -- ======================================================================
  insert into public.sleep_journeys (customer_id, store_id, fulfillment_type)
  values (v_c, v_store, 'delivery') returning id into v_j;
  insert into public.journey_line_items (journey_id, item_name, quantity, unit_price, product_id)
  values (v_j, 'Mattress', 1, 60.00, v_del)
  returning id into v_del_line;
  insert into public.journey_line_items (journey_id, item_name, quantity, unit_price, product_id, fulfillment_type_override, pickup_location_id)
  values (v_j, 'Pillow Three', 1, 20.00, v_p3, 'pickup', v_store)
  returning id into v_pick_line;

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

  insert into public.inventory_positions (
    variant_id, location_id, sublocation_id, disposition,
    on_hand_quantity, committed_quantity
  ) values (v_p3, v_store, null, 'Prime', 5, 0);
  perform public.evaluate_pending_inventory_for_variant(v_p3, v_store);

  select count(*) into v_open from public.follow_ups
    where journey_id = v_j and completed_at is null
      and notes like '%ready for pickup. Call the customer.%';
  if v_open <> 1 then
    raise exception '3: % open arrival follow-ups, expected 1', v_open;
  end if;

  -- Delivery group out first — the trigger fires but the method is not
  -- pickup, so the notice must stay open.
  perform public.record_journey_fulfillment(
    v_j, jsonb_build_array(
      jsonb_build_object('line_item_id', v_del_line, 'quantity', 1)));

  select count(*) into v_open from public.follow_ups
    where journey_id = v_j and completed_at is null
      and notes like '%ready for pickup. Call the customer.%';
  if v_open <> 1 then
    raise exception '3: delivery handover closed the notice (% open), expected 1 open', v_open;
  end if;

  -- Pickup handover now completes it.
  perform public.record_journey_fulfillment(
    v_j, jsonb_build_array(
      jsonb_build_object('line_item_id', v_pick_line, 'quantity', 1)));

  select count(*) into v_open from public.follow_ups
    where journey_id = v_j and completed_at is null
      and notes like '%ready for pickup. Call the customer.%';
  if v_open <> 0 then
    raise exception '3: pickup handover left % open arrival follow-ups', v_open;
  end if;

  -- ======================================================================
  -- Case 4: two short pickup lines — both notices open, the first
  -- handover keeps them open, the second completes both, and a later
  -- DELIVERY handover changes nothing (the trigger re-runs and returns
  -- on method before touching anything).
  -- ======================================================================
  insert into public.sleep_journeys (customer_id, store_id, fulfillment_type)
  values (v_c, v_store, 'delivery') returning id into v_j;
  insert into public.journey_line_items (journey_id, item_name, quantity, unit_price, product_id)
  values (v_j, 'Mattress', 1, 60.00, v_del)
  returning id into v_del_line;
  insert into public.journey_line_items (journey_id, item_name, quantity, unit_price, product_id, fulfillment_type_override, pickup_location_id)
  values (v_j, 'Pillow Four', 1, 20.00, v_p4, 'pickup', v_store)
  returning id into v_pick_line;
  insert into public.journey_line_items (journey_id, item_name, quantity, unit_price, product_id, fulfillment_type_override, pickup_location_id)
  values (v_j, 'Pillow Five', 1, 20.00, v_p5, 'pickup', v_store)
  returning id into v_pick_b;

  insert into public.journey_events (journey_id, event_type, event_data, triggered_by, outcome)
  values (v_j, 'payment_completed',
    jsonb_build_object('amount', 100, 'method', 'CARD'), 'system', 'SUCCEEDED');
  insert into public.delivery_stops (company_id, store_id, journey_id, delivery_date, status, booked_by)
  values (v_company, v_store, v_j, v_d1, 'BOOKED', v_owner_id);
  perform set_config('pillowtop.delivery_event_write', 'on', true);
  insert into public.journey_events (journey_id, event_type, event_data, triggered_by)
  values (v_j, 'delivery_scheduled',
    jsonb_build_object('delivery_date', v_d1::text), 'system');
  perform set_config('pillowtop.delivery_event_write', '', true);

  insert into public.inventory_positions (
    variant_id, location_id, sublocation_id, disposition,
    on_hand_quantity, committed_quantity
  ) values
    (v_p4, v_store, null, 'Prime', 5, 0),
    (v_p5, v_store, null, 'Prime', 5, 0);
  perform public.evaluate_pending_inventory_for_variant(v_p4, v_store);
  perform public.evaluate_pending_inventory_for_variant(v_p5, v_store);

  select count(*) into v_open from public.follow_ups
    where journey_id = v_j and completed_at is null
      and type = 'inventory_shortage'
      and notes like '%ready for pickup. Call the customer.%';
  if v_open <> 2 then
    raise exception '4: % open arrival follow-ups, expected 2', v_open;
  end if;

  -- First pickup line out: line B still has a unit, notices stay open.
  perform public.record_journey_fulfillment(
    v_j, jsonb_build_array(
      jsonb_build_object('line_item_id', v_pick_line, 'quantity', 1)));

  select count(*) into v_open from public.follow_ups
    where journey_id = v_j and completed_at is null
      and notes like '%ready for pickup. Call the customer.%';
  if v_open <> 2 then
    raise exception '4: first pickup handover closed notices (% open), expected 2 open', v_open;
  end if;

  -- Second pickup line out: pickup group empty, both notices complete.
  perform public.record_journey_fulfillment(
    v_j, jsonb_build_array(
      jsonb_build_object('line_item_id', v_pick_b, 'quantity', 1)));

  select count(*) into v_count from public.follow_ups
    where journey_id = v_j and completed_at is not null
      and notes like '%ready for pickup. Call the customer.%';
  select count(*) into v_open from public.follow_ups
    where journey_id = v_j and completed_at is null
      and notes like '%ready for pickup. Call the customer.%';
  if v_count <> 2 or v_open <> 0 then
    raise exception '4: second pickup handover left % completed / % open, expected 2/0',
      v_count, v_open;
  end if;

  -- The delivery group is still out pending — handing it over fires the
  -- trigger again; method is 'delivery' so it returns without touching
  -- the completed rows.
  perform public.record_journey_fulfillment(
    v_j, jsonb_build_array(
      jsonb_build_object('line_item_id', v_del_line, 'quantity', 1)));

  select count(*) into v_count from public.follow_ups
    where journey_id = v_j and completed_at is not null
      and notes like '%ready for pickup. Call the customer.%';
  if v_count <> 2 then
    raise exception '4: a later delivery handover changed the completed notices (% completed)',
      v_count;
  end if;
  select current_state into v_state from public.sleep_journeys where id = v_j;
  if v_state not in ('Sleep Trial', 'Completed') then
    raise exception '4: order is %, expected Sleep Trial or Completed', v_state;
  end if;

  -- ======================================================================
  -- Case 5: an all-pickup order — the same rule applies (its own
  -- arrival notice completes on the last pickup unit).
  -- ======================================================================
  insert into public.sleep_journeys (customer_id, store_id, fulfillment_type)
  values (v_c, v_store, 'pickup') returning id into v_j;
  insert into public.journey_line_items (journey_id, item_name, quantity, unit_price, product_id, fulfillment_type_override, pickup_location_id)
  values (v_j, 'Pillow One', 1, 20.00, v_p1, 'pickup', v_store)
  returning id into v_pick_line;

  -- All-pickup orders never get the 208 arrival follow-up (no delivery
  -- line), so hand over the single unit and assert NO arrival notice
  -- exists and nothing errors — the trigger still ran.
  insert into public.journey_events (journey_id, event_type, event_data, triggered_by, outcome)
  values (v_j, 'payment_completed',
    jsonb_build_object('amount', 20, 'method', 'CARD'), 'system', 'SUCCEEDED');

  perform public.record_journey_fulfillment(
    v_j, jsonb_build_array(
      jsonb_build_object('line_item_id', v_pick_line, 'quantity', 1)));

  select count(*) into v_count from public.follow_ups
    where journey_id = v_j
      and notes like '%ready for pickup. Call the customer.%';
  if v_count <> 0 then
    raise exception '5: all-pickup order produced % arrival notices, expected 0', v_count;
  end if;

  raise notice 'arrival_followup_complete_check: PASS';
end $$;

rollback;
