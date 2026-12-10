-- Truck-lock check (migration 204). This is not a migration.
--
-- Run in a Postgres harness AFTER installing migrations 203 and 204.
-- It builds a throwaway company, store, owner/manager/sales employees,
-- customer, product and journeys inside a transaction that rolls back.
-- Every assertion raises on failure; completing the DO block means
-- everything passed.
--
-- A locked journey = BOOKED delivery_stops row + CLOSED
-- delivery_day_plans row for the same company and date. The lock is
-- checked through the real guarded paths: direct line writes (the
-- trigger), record_payment_event, record_payment_refund,
-- journey_cancelled inserts, and the lock-status RPC as the caller JWT.

begin;

insert into public.companies (name, business_timezone)
values ('__tl__', 'America/Denver');
insert into public.stores (company_id, name, street_address, city, state, zip_code)
select id, '__tl_store__', '100 Store St', 'Denver', 'CO', '80202'
from public.companies where name = '__tl__';
insert into public.customers (
  first_name, last_name, phone, email,
  street_address, city, state, zip_code
) values
  ('TL', 'Co', '1', 'tl-co@example.com', '1 Co St', 'Denver', 'CO', '80202');

do $$
declare
  v_company uuid;
  v_store uuid;
  v_c uuid;
  v_prod uuid;
  v_owner uuid := gen_random_uuid();
  v_mgr uuid := gen_random_uuid();
  v_sales uuid := gen_random_uuid();
  v_owner_id uuid;
  v_mgr_id uuid;
  v_sales_id uuid;

  v_d1 date := current_date + 1;

  v_j uuid;
  v_j2 uuid;
  v_line uuid;
  v_event uuid;
  v_stop uuid;
  v_ver integer;
  v_company2 uuid;
  v_store2 uuid;
  v_msg text;
  v_locked_msg text;
  v_status jsonb;
  v_state public.journey_state;
  v_count integer;
begin
  select id into v_company from public.companies where name = '__tl__';
  select id into v_store from public.stores where name = '__tl_store__';
  select id into v_c from public.customers where email = 'tl-co@example.com';

  insert into auth.users (
    id, email, raw_app_meta_data, raw_user_meta_data, created_at
  ) values
    (v_owner, '__tl_owner__@example.com', '{}'::jsonb, '{}'::jsonb, now()),
    (v_mgr, '__tl_mgr__@example.com', '{}'::jsonb, '{}'::jsonb, now()),
    (v_sales, '__tl_sales__@example.com', '{}'::jsonb, '{}'::jsonb, now());

  insert into public.employees (home_store_id, first_name, role, auth_user_id)
  values
    (v_store, '__tl_owner__', 'owner', v_owner),
    (v_store, '__tl_mgr__', 'manager', v_mgr),
    (v_store, '__tl_sales__', 'sales', v_sales);
  select id into v_owner_id from public.employees where auth_user_id = v_owner;
  select id into v_mgr_id from public.employees where auth_user_id = v_mgr;
  select id into v_sales_id from public.employees where auth_user_id = v_sales;

  insert into public.products (company_id, sku, item_name, price)
  values (v_company, 'TL-STOCK', 'Stocked Mattress', 100.00);
  select id into v_prod from public.products where sku = 'TL-STOCK';

  perform set_config('request.jwt.claim.sub', v_owner::text, true);
  perform set_config('request.jwt.claims',
    json_build_object('sub', v_owner::text)::text, true);

  -- ======================================================================
  -- Setup: a paid, Scheduled order on a BOOKED stop on a CLOSED day.
  -- ======================================================================
  insert into public.sleep_journeys (customer_id, store_id, fulfillment_type)
  values (v_c, v_store, 'delivery') returning id into v_j;
  insert into public.journey_line_items (journey_id, item_name, quantity, unit_price)
  values
    (v_j, 'Mattress', 1, 137.00),
    (v_j, 'Pillow', 2, 20.00);
  insert into public.journey_events (journey_id, event_type, event_data, triggered_by, outcome)
  values (v_j, 'payment_completed',
    jsonb_build_object('amount', 177, 'method', 'CARD'), 'system', 'SUCCEEDED');

  insert into public.delivery_stops (company_id, store_id, journey_id, delivery_date, status, booked_by)
  values (v_company, v_store, v_j, v_d1, 'BOOKED', v_owner_id);
  perform set_config('pillowtop.delivery_event_write', 'on', true);
  insert into public.journey_events (journey_id, event_type, event_data, triggered_by)
  values (v_j, 'delivery_scheduled',
    jsonb_build_object('delivery_date', v_d1::text), 'system');
  perform set_config('pillowtop.delivery_event_write', '', true);

  insert into public.delivery_day_plans (company_id, date, status, closed_at)
  values (v_company, v_d1, 'CLOSED', now());

  if not public.journey_is_route_locked(v_j) then
    raise exception 'setup: journey is not route-locked';
  end if;
  v_locked_msg := public.journey_route_lock_message(v_j);
  if v_locked_msg is null or v_locked_msg not like '%route is closed%' then
    raise exception 'setup: lock message missing or wrong: %', v_locked_msg;
  end if;

  -- ======================================================================
  -- Case 1: line inserts rejected for owner, manager and sales.
  -- ======================================================================
  begin
    insert into public.journey_line_items (journey_id, item_name, quantity, unit_price)
    values (v_j, 'Sheet', 1, 10.00);
    raise exception '1a: owner line insert not refused';
  exception when raise_exception then
    v_msg := null;
    get stacked diagnostics v_msg = message_text;
    if v_msg is null or v_msg not like '%locked until the truck is back%' then
      raise;
    elsif v_msg like '%owner line insert not refused%' then
      raise;
    end if;
  end;

  perform set_config('request.jwt.claim.sub', v_mgr::text, true);
  perform set_config('request.jwt.claims',
    json_build_object('sub', v_mgr::text)::text, true);
  begin
    insert into public.journey_line_items (journey_id, item_name, quantity, unit_price)
    values (v_j, 'Sheet', 1, 10.00);
    raise exception '1b: manager line insert not refused';
  exception when raise_exception then
    get stacked diagnostics v_msg = message_text;
    if v_msg not like '%locked until the truck is back%' then
      raise;
    end if;
  end;

  perform set_config('request.jwt.claim.sub', v_sales::text, true);
  perform set_config('request.jwt.claims',
    json_build_object('sub', v_sales::text)::text, true);
  begin
    insert into public.journey_line_items (journey_id, item_name, quantity, unit_price)
    values (v_j, 'Sheet', 1, 10.00);
    raise exception '1c: sales line insert not refused';
  exception when raise_exception then
    get stacked diagnostics v_msg = message_text;
    if v_msg not like '%locked until the truck is back%' then
      raise;
    end if;
  end;
  perform set_config('request.jwt.claim.sub', v_owner::text, true);
  perform set_config('request.jwt.claims',
    json_build_object('sub', v_owner::text)::text, true);

  -- ======================================================================
  -- Case 2: line updates (qty, price, fulfillment flip) and deletes
  -- rejected while locked.
  -- ======================================================================
  select id into v_line from public.journey_line_items
    where journey_id = v_j and item_name = 'Pillow' limit 1;

  begin
    update public.journey_line_items set quantity = 5 where id = v_line;
    raise exception '2a: qty update not refused';
  exception when raise_exception then
    get stacked diagnostics v_msg = message_text;
    if v_msg not like '%locked until the truck is back%' then raise; end if;
  end;
  begin
    update public.journey_line_items set unit_price = 1.00 where id = v_line;
    raise exception '2b: price update not refused';
  exception when raise_exception then
    get stacked diagnostics v_msg = message_text;
    if v_msg not like '%locked until the truck is back%' then raise; end if;
  end;
  begin
    update public.journey_line_items
      set fulfillment_type_override = 'pickup' where id = v_line;
    raise exception '2c: fulfillment flip not refused';
  exception when raise_exception then
    get stacked diagnostics v_msg = message_text;
    if v_msg not like '%locked until the truck is back%' then raise; end if;
  end;
  begin
    delete from public.journey_line_items where id = v_line;
    raise exception '2d: line delete not refused';
  exception when raise_exception then
    get stacked diagnostics v_msg = message_text;
    if v_msg not like '%locked until the truck is back%' then raise; end if;
  end;

  -- Metadata-only update is bookkeeping, not an edit: still lands.
  update public.journey_line_items
    set updated_at = now() where id = v_line;

  -- ======================================================================
  -- Case 3: payment and deposit rejected while locked.
  -- ======================================================================
  begin
    perform public.record_payment_event(
      v_j, jsonb_build_object('amount', 1, 'method', 'CARD'),
      'tl-3a', 'SUCCEEDED', 'system', null);
    raise exception '3a: payment not refused';
  exception when raise_exception then
    get stacked diagnostics v_msg = message_text;
    if v_msg not like '%locked until the truck is back%' then raise; end if;
  end;
  begin
    perform public.record_payment_event(
      v_j, jsonb_build_object('amount', 1, 'method', 'CARD', 'is_deposit', true),
      'tl-3b', 'SUCCEEDED', 'system', null);
    raise exception '3b: deposit not refused';
  exception when raise_exception then
    get stacked diagnostics v_msg = message_text;
    if v_msg not like '%locked until the truck is back%' then raise; end if;
  end;
  -- A FAILED result is reconciliation data, not money: still recorded.
  perform public.record_payment_event(
    v_j, jsonb_build_object('amount', 1, 'method', 'CARD'),
    'tl-3c', 'FAILED', 'system', null);
  select count(*) into v_count from public.journey_events
    where journey_id = v_j and outcome = 'FAILED';
  if v_count <> 1 then
    raise exception '3c: FAILED payment not recorded while locked';
  end if;

  -- ======================================================================
  -- Case 4: cancel rejected while locked (journey_cancelled insert path).
  -- ======================================================================
  begin
    insert into public.journey_events (journey_id, event_type, event_data, triggered_by)
    values (v_j, 'journey_cancelled',
      jsonb_build_object('reason', 'test'), 'system');
    raise exception '4: cancel not refused';
  exception when raise_exception then
    get stacked diagnostics v_msg = message_text;
    if v_msg not like '%locked until the truck is back%' then raise; end if;
  end;
  select count(*) into v_count from public.journey_events
    where journey_id = v_j and event_type = 'journey_cancelled';
  if v_count <> 0 then
    raise exception '4: cancel event still landed';
  end if;

  -- ======================================================================
  -- Case 5: refund rejected while locked.
  -- ======================================================================
  select id into v_event from public.journey_events
    where journey_id = v_j and event_type = 'payment_completed'
      and outcome = 'SUCCEEDED' limit 1;
  begin
    perform public.record_payment_refund(v_event, 10.00, 'CARD', 'tl-5', null, null);
    raise exception '5: refund not refused';
  exception when raise_exception then
    get stacked diagnostics v_msg = message_text;
    if v_msg not like '%locked until the truck is back%' then raise; end if;
  end;

  -- ======================================================================
  -- Case 6: journey_delivery_lock_status output.
  -- ======================================================================
  v_status := public.journey_delivery_lock_status(v_j);
  if (v_status->>'locked')::boolean is not true
     or (v_status->>'day_closed')::boolean is not true
     or (v_status->>'has_active_stop')::boolean is not true
     or v_status->>'stop_status' <> 'BOOKED'
     or (v_status->>'delivery_date')::date <> v_d1
     or v_status->>'message' not like '%locked until the truck is back%' then
    raise exception '6a: locked status wrong: %', v_status;
  end if;

  -- ======================================================================
  -- Case 7: an OPEN-day BOOKED stop is NOT locked; writes succeed.
  -- ======================================================================
  update public.delivery_day_plans set status = 'OPEN'
    where company_id = v_company and date = v_d1;
  if public.journey_is_route_locked(v_j) then
    raise exception '7a: open day still locked';
  end if;
  v_status := public.journey_delivery_lock_status(v_j);
  if (v_status->>'locked')::boolean is not false
     or (v_status->>'day_closed')::boolean is not false
     or (v_status->>'has_active_stop')::boolean is not true then
    raise exception '7b: open-day status wrong: %', v_status;
  end if;
  insert into public.journey_line_items (journey_id, item_name, quantity, unit_price)
  values (v_j, 'Sheet', 1, 10.00) returning id into v_line;
  update public.journey_line_items set quantity = 2 where id = v_line;
  delete from public.journey_line_items where id = v_line;
  perform public.record_payment_event(
    v_j, jsonb_build_object('amount', 5, 'method', 'CARD'),
    'tl-7', 'SUCCEEDED', 'system', null);
  select current_state into v_state from public.sleep_journeys where id = v_j;
  if v_state <> 'Scheduled' then
    raise exception '7c: open-day payment moved Scheduled order to %', v_state;
  end if;

  -- ======================================================================
  -- Case 8: closing the day again re-locks; reopening via the real RPC
  -- unlocks; cancel_delivery_stop unlocks.
  -- ======================================================================
  update public.delivery_day_plans set status = 'CLOSED'
    where company_id = v_company and date = v_d1;
  if not public.journey_is_route_locked(v_j) then
    raise exception '8a: reclosed day not locked';
  end if;

  select version into v_ver from public.delivery_day_plans
    where company_id = v_company and date = v_d1;
  perform public.reopen_delivery_day(v_d1, v_ver);
  if public.journey_is_route_locked(v_j) then
    raise exception '8b: reopen_delivery_day did not unlock';
  end if;

  update public.delivery_day_plans set status = 'CLOSED'
    where company_id = v_company and date = v_d1;
  select id into v_stop from public.delivery_stops
    where journey_id = v_j and status = 'BOOKED';
  perform public.cancel_delivery_stop(v_stop, 'tl-8 cancel');
  if public.journey_is_route_locked(v_j) then
    raise exception '8c: cancelled stop still locked';
  end if;
  v_status := public.journey_delivery_lock_status(v_j);
  if (v_status->>'locked')::boolean is not false
     or (v_status->>'has_active_stop')::boolean is not false then
    raise exception '8d: no-stop status wrong: %', v_status;
  end if;
  -- Unlocked after the stop is gone: a write lands.
  insert into public.journey_line_items (journey_id, item_name, quantity, unit_price)
  values (v_j, 'Sheet', 1, 10.00);

  -- ======================================================================
  -- Case 9: a completed (delivered) stop is not route-locked; the
  -- delivered-order lock (076) is the guard that still fires.
  -- ======================================================================
  insert into public.sleep_journeys (customer_id, store_id, fulfillment_type)
  values (v_c, v_store, 'delivery') returning id into v_j2;
  insert into public.journey_line_items (journey_id, item_name, quantity, unit_price)
  values (v_j2, 'Mattress', 1, 100.00) returning id into v_line;
  insert into public.journey_events (journey_id, event_type, event_data, triggered_by, outcome)
  values (v_j2, 'payment_completed',
    jsonb_build_object('amount', 100, 'method', 'CARD'), 'system', 'SUCCEEDED');
  insert into public.delivery_stops (company_id, store_id, journey_id, delivery_date, status, booked_by)
  values (v_company, v_store, v_j2, v_d1, 'BOOKED', v_owner_id);
  perform set_config('pillowtop.delivery_event_write', 'on', true);
  insert into public.journey_events (journey_id, event_type, event_data, triggered_by)
  values (v_j2, 'delivery_scheduled',
    jsonb_build_object('delivery_date', v_d1::text), 'system');
  perform set_config('pillowtop.delivery_event_write', '', true);

  -- Complete the delivery the way the fulfillment RPC leaves it: the
  -- journey stamped delivered and the stop COMPLETED. (The RPC itself
  -- is an allowed action; case 10 covers its bypass writes.)
  update public.sleep_journeys set delivered_at = now() where id = v_j2;
  update public.delivery_stops set status = 'COMPLETED'
    where journey_id = v_j2 and status = 'BOOKED';
  if public.journey_is_route_locked(v_j2) then
    raise exception '9a: completed stop still route-locked';
  end if;

  begin
    insert into public.journey_line_items (journey_id, item_name, quantity, unit_price)
    values (v_j2, 'Sheet', 1, 10.00);
    raise exception '9b-OWN: delivered order took a line insert';
  exception when raise_exception then
    get stacked diagnostics v_msg = message_text;
    if v_msg like '%locked until the truck is back%' then
      raise exception '9b: wrong guard fired (route lock on delivered)';
    elsif v_msg like '%9b-OWN%' then
      raise; -- the insert landed: fail
    end if;
    -- any other refusal (the 076 delivered-order lock): expected.
  end;

  -- ======================================================================
  -- Case 10: system writes inside an allowed action are not blocked —
  -- the bypass the trusted RPCs arm (same mechanism they use).
  -- ======================================================================
  update public.delivery_day_plans set status = 'CLOSED'
    where company_id = v_company and date = v_d1;
  insert into public.delivery_stops (company_id, store_id, journey_id, delivery_date, status, booked_by)
  values (v_company, v_store, v_j, v_d1, 'BOOKED', v_owner_id);
  if not public.journey_is_route_locked(v_j) then
    raise exception '10a: re-booked closed-day journey not locked';
  end if;
  perform set_config('pillowtop.route_lock_write', 'on', true);
  insert into public.journey_line_items (journey_id, item_name, quantity, unit_price)
  values (v_j, 'System line', 1, 0.00);
  update public.journey_line_items
    set item_name = 'System line 2'
    where journey_id = v_j and item_name = 'System line';
  perform set_config('pillowtop.route_lock_write', '', true);

  -- ======================================================================
  -- Case 11: reschedule_delivery_stop works on a CLOSED day (item 6):
  -- the stop can move to another day while locked.
  -- ======================================================================
  -- reschedule_delivery_stop requires the order to be Scheduled and the
  -- target day to have capacity: put v_j back in Scheduled with the same
  -- event write the booking RPC performs, and open slots on v_d1 + 1.
  perform set_config('pillowtop.delivery_event_write', 'on', true);
  insert into public.journey_events (journey_id, event_type, event_data, triggered_by)
  values (v_j, 'delivery_scheduled',
    jsonb_build_object('delivery_date', v_d1::text), 'system');
  select id into v_stop from public.delivery_stops
    where journey_id = v_j and status = 'BOOKED';
  insert into public.delivery_day_adjustments (company_id, date, extra_slots)
  values (v_company, v_d1 + 1, 5) on conflict do nothing;
  perform public.reschedule_delivery_stop(v_stop, v_d1 + 1);
  if public.journey_is_route_locked(v_j) then
    raise exception '11: stop moved off the closed day still locked';
  end if;

  -- ======================================================================
  -- Case 12: lock-status refuses another company's journey.
  -- ======================================================================
  insert into public.companies (name, business_timezone)
  values ('__tl2__', 'America/Denver')
  returning id into v_company2;
  insert into public.stores (company_id, name, street_address, city, state, zip_code)
  values (v_company2, '__tl2_store__', '1 Store St', 'Denver', 'CO', '80202')
  returning id into v_store2;
  insert into public.sleep_journeys (customer_id, store_id, fulfillment_type)
  values (v_c, v_store2, 'delivery') returning id into v_j2;
  begin
    perform public.journey_delivery_lock_status(v_j2);
    raise exception '12: other-company status not refused';
  exception when raise_exception then
    get stacked diagnostics v_msg = message_text;
    if v_msg like '%other-company status not refused%' then raise; end if;
    -- expected: any refusal (company mismatch / visibility)
  end;

  -- ======================================================================
  -- Case 13: multi-payment order — every payment while locked refused.
  -- v_j's stop moved to v_d1 + 1 in case 11; closing that day re-locks.
  -- ======================================================================
  insert into public.delivery_day_plans (company_id, date, status, closed_at)
  values (v_company, v_d1 + 1, 'CLOSED', now());
  if not public.journey_is_route_locked(v_j) then
    raise exception '13a: rescheduled day not locked after close';
  end if;
  begin
    perform public.record_payment_event(
      v_j, jsonb_build_object('amount', 2, 'method', 'CASH'),
      'tl-13a', 'SUCCEEDED', 'system', null);
    raise exception '13b: first payment not refused';
  exception when raise_exception then
    get stacked diagnostics v_msg = message_text;
    if v_msg not like '%locked until the truck is back%' then raise; end if;
  end;
  begin
    perform public.record_payment_event(
      v_j, jsonb_build_object('amount', 3, 'method', 'CARD'),
      'tl-13b', 'SUCCEEDED', 'system', null);
    raise exception '13c: second payment not refused';
  exception when raise_exception then
    get stacked diagnostics v_msg = message_text;
    if v_msg not like '%locked until the truck is back%' then raise; end if;
  end;

  raise notice 'truck_lock_check: PASS';
end $$;

-- Privilege row: booleans Zach can read at a glance.
select
  has_function_privilege(
    'authenticated', 'public.journey_delivery_lock_status(uuid)', 'execute'
  ) as status_auth,
  has_function_privilege(
    'anon', 'public.journey_delivery_lock_status(uuid)', 'execute'
  ) as status_anon,
  has_function_privilege(
    'authenticated', 'public.journey_is_route_locked(uuid)', 'execute'
  ) as lock_bool_auth,
  has_function_privilege(
    'authenticated', 'public.journey_route_lock_message(uuid)', 'execute'
  ) as lock_msg_auth,
  has_function_privilege(
    'authenticated', 'public.record_payment_event(uuid, jsonb, text, text, text, uuid)', 'execute'
  ) as rpe_auth,
  has_function_privilege(
    'authenticated', 'public.record_payment_refund(uuid, numeric, text, text, text, uuid)', 'execute'
  ) as rpr_auth,
  has_function_privilege(
    'authenticated', 'public.cancel_delivery_stop(uuid, text)', 'execute'
  ) as cds_auth;

rollback;
