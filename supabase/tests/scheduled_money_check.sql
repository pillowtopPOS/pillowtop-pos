-- Scheduled-order money check (migration 203). This is not a migration.
--
-- Run in a Postgres harness AFTER installing migration 203. It builds a
-- throwaway company, store, owner employee, customer, products and
-- journeys inside a transaction that rolls back. Every assertion raises
-- on failure; completing the DO block means everything passed.
--
-- Journeys are made Scheduled by inserting a BOOKED stop plus a
-- delivery_scheduled event with the guard GUC armed — the same two
-- writes book_delivery_stop performs. Payments under test go through
-- the real record_payment_event RPC as the owner JWT. Line edits use
-- direct writes so the real sync_journey_price -> evaluate triggers run.

begin;

insert into public.companies (name, business_timezone)
values ('__smc__', 'America/Denver');
insert into public.stores (company_id, name, street_address, city, state, zip_code)
select id, '__smc_store__', '100 Store St', 'Denver', 'CO', '80202'
from public.companies where name = '__smc__';
insert into public.customers (
  first_name, last_name, phone, email,
  street_address, city, state, zip_code
) values
  ('SM', 'Co', '1', 'smc-co@example.com', '1 Co St', 'Denver', 'CO', '80202');

do $$
declare
  v_company uuid;
  v_store uuid;
  v_c uuid;
  v_prod uuid;   -- stocked product (case g needs a ready requirement)
  v_prod2 uuid;  -- unstocked product (case e keeps a pending requirement)
  v_owner uuid := gen_random_uuid();
  v_owner_id uuid;

  v_d1 date := current_date + 1;
  v_d2 date := current_date + 2;
  v_d3 date := current_date + 3;

  v_jA uuid; v_jB uuid; v_jD uuid; v_jE uuid; v_jF uuid;
  v_jG uuid; v_jH uuid; v_jI uuid; v_jC uuid;
  v_line uuid;
  v_num text;
  v_state public.journey_state;
  v_stop_count integer;
  v_bad boolean;
  v_msg text;
  v_due_cents integer;
  v_paid_cents integer;
  v_new_version integer;
begin
  select id into v_company from public.companies where name = '__smc__';
  select id into v_store from public.stores where name = '__smc_store__';
  select id into v_c from public.customers where email = 'smc-co@example.com';

  insert into auth.users (
    id, email, raw_app_meta_data, raw_user_meta_data, created_at
  ) values
    (v_owner, '__smc_owner__@example.com', '{}'::jsonb, '{}'::jsonb, now());

  insert into public.employees (home_store_id, first_name, role, auth_user_id)
  values (v_store, '__smc_owner__', 'owner', v_owner);
  select id into v_owner_id from public.employees
    where auth_user_id = v_owner;

  insert into public.products (company_id, sku, item_name, price)
  values
    (v_company, 'SMC-STOCK', 'Stocked Mattress', 100.00),
    (v_company, 'SMC-NOSTOCK', 'Unstocked Mattress', 100.00);
  select id into v_prod from public.products where sku = 'SMC-STOCK';
  select id into v_prod2 from public.products where sku = 'SMC-NOSTOCK';

  insert into public.inventory_positions (
    variant_id, location_id, sublocation_id, disposition,
    on_hand_quantity, committed_quantity
  ) values (v_prod, v_store, null, 'Prime', 10, 0);

  -- Capacity for the day book_delivery_stop is exercised on.
  insert into public.delivery_day_adjustments (company_id, date, extra_slots)
  values (v_company, v_d3, 5);

  perform set_config('request.jwt.claim.sub', v_owner::text, true);
  perform set_config('request.jwt.claims',
    json_build_object('sub', v_owner::text)::text, true);

  -- ======================================================================
  -- Case a: payment of the FULL balance on Scheduled stays Scheduled
  -- ======================================================================
  insert into public.sleep_journeys (customer_id, store_id, fulfillment_type)
  values (v_c, v_store, 'delivery') returning id into v_jA;
  insert into public.journey_line_items (journey_id, item_name, quantity, unit_price)
  values (v_jA, 'Mattress', 1, 137.00);
  insert into public.journey_events (journey_id, event_type, event_data, triggered_by, outcome)
  values (v_jA, 'payment_completed',
    jsonb_build_object('amount', 137, 'method', 'CARD'), 'system', 'SUCCEEDED');

  insert into public.delivery_stops (company_id, store_id, journey_id, delivery_date, status, booked_by)
  values (v_company, v_store, v_jA, v_d1, 'BOOKED', v_owner_id);
  perform set_config('pillowtop.delivery_event_write', 'on', true);
  insert into public.journey_events (journey_id, event_type, event_data, triggered_by)
  values (v_jA, 'delivery_scheduled',
    jsonb_build_object('delivery_date', v_d1::text), 'system');

  -- Raise the balance the way SJ-MS00312 did: a post-booking line.
  insert into public.journey_line_items (journey_id, item_name, quantity, unit_price)
  values (v_jA, 'Pillow', 1, 135.00);

  perform public.record_payment_event(
    v_jA, jsonb_build_object('amount', 135, 'method', 'CARD'),
    'smc-a-pay', 'SUCCEEDED', 'system', null);

  select current_state into v_state from public.sleep_journeys where id = v_jA;
  if v_state <> 'Scheduled' then
    raise exception 'a: full payment moved Scheduled order to %', v_state;
  end if;
  select count(*) into v_stop_count from public.delivery_stops
    where journey_id = v_jA and status = 'BOOKED';
  if v_stop_count <> 1 then
    raise exception 'a: full payment released the BOOKED stop';
  end if;

  -- ======================================================================
  -- Cases b + c: partial payments on Scheduled stay Scheduled
  -- ======================================================================
  insert into public.sleep_journeys (customer_id, store_id, fulfillment_type)
  values (v_c, v_store, 'delivery') returning id into v_jB;
  insert into public.journey_line_items (journey_id, item_name, quantity, unit_price)
  values (v_jB, 'Mattress', 1, 100.00);
  insert into public.journey_events (journey_id, event_type, event_data, triggered_by, outcome)
  values (v_jB, 'deposit_received',
    jsonb_build_object('amount', 60, 'method', 'CARD'), 'system', 'SUCCEEDED');

  insert into public.delivery_stops (company_id, store_id, journey_id, delivery_date, status, booked_by)
  values (v_company, v_store, v_jB, v_d1, 'BOOKED', v_owner_id);
  perform set_config('pillowtop.delivery_event_write', 'on', true);
  insert into public.journey_events (journey_id, event_type, event_data, triggered_by)
  values (v_jB, 'delivery_scheduled',
    jsonb_build_object('delivery_date', v_d1::text), 'system');

  -- First partial (a deposit_received event under the hood).
  perform public.record_payment_event(
    v_jB, jsonb_build_object('amount', 20, 'method', 'CARD'),
    'smc-b-pay1', 'SUCCEEDED', 'system', null);
  select current_state into v_state from public.sleep_journeys where id = v_jB;
  if v_state <> 'Scheduled' then
    raise exception 'b: partial payment moved Scheduled order to %', v_state;
  end if;
  select count(*) into v_stop_count from public.delivery_stops
    where journey_id = v_jB and status = 'BOOKED';
  if v_stop_count <> 1 then
    raise exception 'b: partial payment released the BOOKED stop';
  end if;

  -- Second partial (multi-payment on one booked order).
  perform public.record_payment_event(
    v_jB, jsonb_build_object('amount', 20, 'method', 'CASH'),
    'smc-b-pay2', 'SUCCEEDED', 'system', null);
  select current_state into v_state from public.sleep_journeys where id = v_jB;
  if v_state <> 'Scheduled' then
    raise exception 'c: second payment moved Scheduled order to %', v_state;
  end if;
  select count(*) into v_stop_count from public.delivery_stops
    where journey_id = v_jB and status = 'BOOKED';
  if v_stop_count <> 1 then
    raise exception 'c: second payment released the BOOKED stop';
  end if;

  -- ======================================================================
  -- Case d: fully-paid Scheduled order — line edits never rewrite state
  -- (under the default paid_in_full policy the edits keep paid >= price,
  -- so evaluate_journey_inventory runs and would rewrite Scheduled to
  -- Ready to Schedule before m203)
  -- ======================================================================
  insert into public.sleep_journeys (customer_id, store_id, fulfillment_type)
  values (v_c, v_store, 'delivery') returning id into v_jD;
  insert into public.journey_line_items (journey_id, item_name, quantity, unit_price)
  values (v_jD, 'Mattress', 1, 100.00);
  insert into public.journey_events (journey_id, event_type, event_data, triggered_by, outcome)
  values (v_jD, 'payment_completed',
    jsonb_build_object('amount', 100, 'method', 'CARD'), 'system', 'SUCCEEDED');
  insert into public.delivery_stops (company_id, store_id, journey_id, delivery_date, status, booked_by)
  values (v_company, v_store, v_jD, v_d1, 'BOOKED', v_owner_id);
  perform set_config('pillowtop.delivery_event_write', 'on', true);
  insert into public.journey_events (journey_id, event_type, event_data, triggered_by)
  values (v_jD, 'delivery_scheduled',
    jsonb_build_object('delivery_date', v_d1::text), 'system');

  -- Add a $0 line (evaluate runs; paid still >= price).
  insert into public.journey_line_items (journey_id, item_name, quantity, unit_price)
  values (v_jD, 'Freebie', 1, 0.00) returning id into v_line;
  select current_state into v_state from public.sleep_journeys where id = v_jD;
  if v_state <> 'Scheduled' then
    raise exception 'd: adding a paid-for line moved Scheduled order to %', v_state;
  end if;

  -- Change its quantity (evaluate runs again).
  update public.journey_line_items set quantity = 3 where id = v_line;
  select current_state into v_state from public.sleep_journeys where id = v_jD;
  if v_state <> 'Scheduled' then
    raise exception 'd: quantity change moved Scheduled order to %', v_state;
  end if;

  -- Flip the mattress line's fulfillment to pickup.
  update public.journey_line_items
  set fulfillment_type_override = 'pickup'
  where journey_id = v_jD and item_name = 'Mattress';
  select current_state into v_state from public.sleep_journeys where id = v_jD;
  if v_state <> 'Scheduled' then
    raise exception 'd: fulfillment flip moved Scheduled order to %', v_state;
  end if;

  -- Remove the free line.
  delete from public.journey_line_items where id = v_line;
  select current_state into v_state from public.sleep_journeys where id = v_jD;
  if v_state <> 'Scheduled' then
    raise exception 'd: line removal moved Scheduled order to %', v_state;
  end if;

  select count(*) into v_stop_count from public.delivery_stops
    where journey_id = v_jD and status = 'BOOKED';
  if v_stop_count <> 1 then
    raise exception 'd: line edits released the BOOKED stop';
  end if;

  -- ======================================================================
  -- Case f: adding a line that RAISES the balance stays Scheduled,
  -- stop BOOKED, balance due (the SJ-MS00312 shape)
  -- ======================================================================
  insert into public.sleep_journeys (customer_id, store_id, fulfillment_type)
  values (v_c, v_store, 'delivery') returning id into v_jF;
  insert into public.journey_line_items (journey_id, item_name, quantity, unit_price)
  values (v_jF, 'Mattress', 1, 100.00);
  insert into public.journey_events (journey_id, event_type, event_data, triggered_by, outcome)
  values (v_jF, 'payment_completed',
    jsonb_build_object('amount', 100, 'method', 'CARD'), 'system', 'SUCCEEDED');
  insert into public.delivery_stops (company_id, store_id, journey_id, delivery_date, status, booked_by)
  values (v_company, v_store, v_jF, v_d1, 'BOOKED', v_owner_id);
  perform set_config('pillowtop.delivery_event_write', 'on', true);
  insert into public.journey_events (journey_id, event_type, event_data, triggered_by)
  values (v_jF, 'delivery_scheduled',
    jsonb_build_object('delivery_date', v_d1::text), 'system');

  insert into public.journey_line_items (journey_id, item_name, quantity, unit_price)
  values (v_jF, 'Pillow', 1, 50.00);
  select current_state into v_state from public.sleep_journeys where id = v_jF;
  if v_state <> 'Scheduled' then
    raise exception 'f: balance-raising add moved Scheduled order to %', v_state;
  end if;
  select count(*) into v_stop_count from public.delivery_stops
    where journey_id = v_jF and status = 'BOOKED';
  if v_stop_count <> 1 then
    raise exception 'f: balance-raising add released the BOOKED stop';
  end if;
  if public.journey_amount_due_cents(v_jF)
       - round(public.total_paid(v_jF) * 100)::integer <> 5000 then
    raise exception 'f: expected $50 balance due';
  end if;

  -- ======================================================================
  -- Case e: same Scheduled-order edits under order_creation policy
  -- (the policy that runs evaluate on every line write before payment)
  -- ======================================================================
  insert into public.reservation_policies (company_id, trigger_type)
  values (v_company, 'order_creation');

  insert into public.sleep_journeys (customer_id, store_id, fulfillment_type)
  values (v_c, v_store, 'delivery') returning id into v_jE;
  insert into public.journey_line_items (journey_id, item_name, quantity, unit_price, product_id)
  values (v_jE, 'Unstocked Mattress', 1, 100.00, v_prod2);
  insert into public.journey_events (journey_id, event_type, event_data, triggered_by, outcome)
  values (v_jE, 'payment_completed',
    jsonb_build_object('amount', 100, 'method', 'CARD'), 'system', 'SUCCEEDED');
  insert into public.delivery_stops (company_id, store_id, journey_id, delivery_date, status, booked_by)
  values (v_company, v_store, v_jE, v_d1, 'BOOKED', v_owner_id);
  perform set_config('pillowtop.delivery_event_write', 'on', true);
  insert into public.journey_events (journey_id, event_type, event_data, triggered_by)
  values (v_jE, 'delivery_scheduled',
    jsonb_build_object('delivery_date', v_d1::text), 'system');

  -- Qty change on an unstocked product line: requirement stays pending;
  -- pre-m203 evaluate would have rewritten Scheduled to Waiting for
  -- Inventory.
  update public.journey_line_items
  set quantity = 2
  where journey_id = v_jE;
  select current_state into v_state from public.sleep_journeys where id = v_jE;
  if v_state <> 'Scheduled' then
    raise exception 'e: qty change under order_creation moved Scheduled order to %', v_state;
  end if;

  -- Fulfillment flip.
  update public.journey_line_items
  set fulfillment_type_override = 'pickup'
  where journey_id = v_jE;
  select current_state into v_state from public.sleep_journeys where id = v_jE;
  if v_state <> 'Scheduled' then
    raise exception 'e: fulfillment flip under order_creation moved Scheduled order to %', v_state;
  end if;

  -- Remove the product line entirely.
  delete from public.journey_line_items where journey_id = v_jE;
  select current_state into v_state from public.sleep_journeys where id = v_jE;
  if v_state <> 'Scheduled' then
    raise exception 'e: line removal under order_creation moved Scheduled order to %', v_state;
  end if;

  select count(*) into v_stop_count from public.delivery_stops
    where journey_id = v_jE and status = 'BOOKED';
  if v_stop_count <> 1 then
    raise exception 'e: edits under order_creation released the BOOKED stop';
  end if;

  -- ======================================================================
  -- Case g: book_delivery_stop refuses a balance-due order, succeeds
  -- once paid. (order_creation policy + stock => Ready to Schedule
  -- with $0 paid: the only legit balance-due bookable state)
  -- ======================================================================
  insert into public.sleep_journeys (customer_id, store_id, fulfillment_type)
  values (v_c, v_store, 'delivery') returning id into v_jG;
  insert into public.journey_line_items (journey_id, item_name, quantity, unit_price, product_id)
  values (v_jG, 'Stocked Mattress', 1, 100.00, v_prod);
  -- Line insert fired evaluate under order_creation: stocked product
  -- reserves and the order lands in Ready to Schedule unpaid.
  select current_state into v_state from public.sleep_journeys where id = v_jG;
  if v_state <> 'Ready to Schedule' then
    raise exception 'g: fixture order is %, expected Ready to Schedule', v_state;
  end if;

  v_bad := false;
  begin
    perform public.book_delivery_stop(v_jG, v_d3, null);
  exception when others then v_bad := true; v_msg := sqlerrm; end;
  if not v_bad
     or v_msg not like '%balance due of $100.00%'
     or v_msg not like '%Collect the balance before scheduling%' then
    raise exception 'g: balance-due booking not refused as expected: %', v_msg;
  end if;

  perform public.record_payment_event(
    v_jG, jsonb_build_object('amount', 100, 'method', 'CARD'),
    'smc-g-pay', 'SUCCEEDED', 'system', null);

  perform public.book_delivery_stop(v_jG, v_d3, null);
  select current_state into v_state from public.sleep_journeys where id = v_jG;
  if v_state <> 'Scheduled' then
    raise exception 'g: paid order did not reach Scheduled after booking, got %', v_state;
  end if;
  select count(*) into v_stop_count from public.delivery_stops
    where journey_id = v_jG and status = 'BOOKED' and delivery_date = v_d3;
  if v_stop_count <> 1 then
    raise exception 'g: paid order has no BOOKED stop after booking';
  end if;

  -- Back to the default policy for the rest of the checks.
  update public.reservation_policies
  set trigger_type = 'paid_in_full' where company_id = v_company;

  -- ======================================================================
  -- Case h: close_delivery_day refuses while a BOOKED stop's order is
  -- short, naming order + amount + fix; succeeds once paid.
  -- ======================================================================
  insert into public.sleep_journeys (customer_id, store_id, fulfillment_type)
  values (v_c, v_store, 'delivery') returning id into v_jH;
  insert into public.journey_line_items (journey_id, item_name, quantity, unit_price)
  values (v_jH, 'Mattress', 1, 100.00);
  insert into public.journey_events (journey_id, event_type, event_data, triggered_by, outcome)
  values (v_jH, 'payment_completed',
    jsonb_build_object('amount', 100, 'method', 'CARD'), 'system', 'SUCCEEDED');
  insert into public.delivery_stops (company_id, store_id, journey_id, delivery_date, status, booked_by)
  values (v_company, v_store, v_jH, v_d3, 'BOOKED', v_owner_id);
  perform set_config('pillowtop.delivery_event_write', 'on', true);
  insert into public.journey_events (journey_id, event_type, event_data, triggered_by)
  values (v_jH, 'delivery_scheduled',
    jsonb_build_object('delivery_date', v_d3::text), 'system');

  -- Post-booking edit raises the balance by $50; booking stays.
  update public.journey_line_items set unit_price = 150.00
  where journey_id = v_jH;
  select current_state into v_state from public.sleep_journeys where id = v_jH;
  if v_state <> 'Scheduled' then
    raise exception 'h: price edit moved Scheduled order to %', v_state;
  end if;
  select journey_number into v_num from public.sleep_journeys where id = v_jH;

  v_bad := false;
  begin
    perform public.close_delivery_day(v_d3, 0);
  exception when others then v_bad := true; v_msg := sqlerrm; end;
  if not v_bad
     or v_msg not like '%' || v_num || '%'
     or v_msg not like '%$50.00%'
     or v_msg not like '%Collect the balance, or take the order off this route%' then
    raise exception 'h: close was not refused with order/amount/fix: %', v_msg;
  end if;
  if exists (
    select 1 from public.delivery_day_plans
    where company_id = v_company and date = v_d3 and status = 'CLOSED'
  ) then
    raise exception 'h: day was closed despite a balance-due stop';
  end if;

  perform public.record_payment_event(
    v_jH, jsonb_build_object('amount', 50, 'method', 'CARD'),
    'smc-h-pay', 'SUCCEEDED', 'system', null);
  select current_state into v_state from public.sleep_journeys where id = v_jH;
  if v_state <> 'Scheduled' then
    raise exception 'h: balance payment moved Scheduled order to %', v_state;
  end if;

  v_new_version := public.close_delivery_day(v_d3, 0);
  if not exists (
    select 1 from public.delivery_day_plans
    where company_id = v_company and date = v_d3 and status = 'CLOSED'
  ) then
    raise exception 'h: day did not close after the balance was paid';
  end if;

  -- ======================================================================
  -- Case i: regressions
  -- i1: payment on Quoted still reaches Sold/RtS when paid in full
  -- i2: cancelled-order refunds (m201/202) unchanged
  -- ======================================================================
  insert into public.sleep_journeys (customer_id, store_id, fulfillment_type)
  values (v_c, v_store, 'pickup') returning id into v_jI;
  insert into public.journey_line_items (journey_id, item_name, quantity, unit_price)
  values (v_jI, 'Mattress', 1, 100.00);
  perform public.record_payment_event(
    v_jI, jsonb_build_object('amount', 100, 'method', 'CARD'),
    'smc-i-pay', 'SUCCEEDED', 'system', null);
  select current_state into v_state from public.sleep_journeys where id = v_jI;
  if v_state not in ('Sold', 'Ready to Schedule') then
    raise exception 'i1: full payment on Quoted did not move forward, got %', v_state;
  end if;

  -- Cancelled journey: refund caps (201) are unchanged beside 203.
  insert into public.sleep_journeys (customer_id, store_id, fulfillment_type)
  values (v_c, v_store, 'delivery') returning id into v_jC;
  insert into public.journey_line_items (journey_id, item_name, quantity, unit_price)
  values (v_jC, 'Mattress', 1, 100.00);
  insert into public.journey_events (journey_id, event_type, event_data, triggered_by, outcome)
  values (v_jC, 'payment_completed',
    jsonb_build_object('amount', 100, 'method', 'CARD'), 'system', 'SUCCEEDED')
  returning id into v_line;
  insert into public.journey_events (journey_id, event_type, event_data, triggered_by)
  values (v_jC, 'journey_cancelled', '{"reason":"x"}', 'system');

  if (public.journey_refund_caps(v_jC) ->> 'credit_cents')::int <> 10000 then
    raise exception 'i2: cancelled-order refund credit changed';
  end if;

  -- Removed the live-order refund refusal: refunding a fully paid live
  -- order is allowed (owner refund button, pre-203 behavior).

  raise notice 'scheduled_money_check: all assertions passed';
end;
$$;

rollback;
