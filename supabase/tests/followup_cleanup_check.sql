-- Follow-up cleanup check (migration 205). This is not a migration.
--
-- Run in a Postgres harness AFTER installing migration 205. It builds a
-- throwaway company, store, owner employee, customer and journeys inside
-- a transaction that rolls back. Every assertion raises on failure;
-- completing the DO block means everything passed.
--
-- A partial deposit_received on a journey creates a 'deposit' follow-up
-- ("Deposit follow-up: balance due") inside derive_journey_state. m205
-- completes every OPEN one once paid >= amount due, on any state.
-- Journeys become Scheduled via a BOOKED stop + delivery_scheduled
-- event with the guard GUC armed (same pattern as
-- scheduled_money_check.sql).

begin;

insert into public.companies (name, business_timezone)
values ('__fuc__', 'America/Denver');
insert into public.stores (company_id, name, street_address, city, state, zip_code)
select id, '__fuc_store__', '100 Store St', 'Denver', 'CO', '80202'
from public.companies where name = '__fuc__';
insert into public.customers (
  first_name, last_name, phone, email,
  street_address, city, state, zip_code
) values
  ('FU', 'Co', '1', 'fuc-co@example.com', '1 Co St', 'Denver', 'CO', '80202');

do $$
declare
  v_company uuid;
  v_store uuid;
  v_c uuid;
  v_owner uuid := gen_random_uuid();
  v_owner_id uuid;
  v_d1 date := current_date + 1;
  v_j1 uuid; v_j2 uuid; v_j3 uuid; v_j4 uuid; v_j5 uuid;
  v_open integer;
  v_total integer;
  v_state public.journey_state;
begin
  select id into v_company from public.companies where name = '__fuc__';
  select id into v_store from public.stores where name = '__fuc_store__';
  select id into v_c from public.customers where email = 'fuc-co@example.com';

  insert into auth.users (
    id, email, raw_app_meta_data, raw_user_meta_data, created_at
  ) values
    (v_owner, '__fuc_owner__@example.com', '{}'::jsonb, '{}'::jsonb, now());
  insert into public.employees (home_store_id, first_name, role, auth_user_id)
  values (v_store, '__fuc_owner__', 'owner', v_owner);
  select id into v_owner_id from public.employees where auth_user_id = v_owner;

  perform set_config('request.jwt.claim.sub', v_owner::text, true);
  perform set_config('request.jwt.claims',
    json_build_object('sub', v_owner::text)::text, true);

  -- ======================================================================
  -- Case 1: partial deposit then full payment on Scheduled completes
  -- the follow-up; an unrelated quote follow-up is untouched.
  -- ======================================================================
  insert into public.sleep_journeys (customer_id, store_id, fulfillment_type)
  values (v_c, v_store, 'delivery') returning id into v_j1;
  insert into public.journey_line_items (journey_id, item_name, quantity, unit_price)
  values (v_j1, 'Mattress', 1, 200.00);
  insert into public.delivery_stops (company_id, store_id, journey_id, delivery_date, status, booked_by)
  values (v_company, v_store, v_j1, v_d1, 'BOOKED', v_owner_id);
  perform set_config('pillowtop.delivery_event_write', 'on', true);
  insert into public.journey_events (journey_id, event_type, event_data, triggered_by)
  values (v_j1, 'delivery_scheduled',
    jsonb_build_object('delivery_date', v_d1::text), 'system');
  perform set_config('pillowtop.delivery_event_write', '', true);

  -- Partial deposit: creates the follow-up and keeps it open.
  perform public.record_payment_event(
    v_j1, jsonb_build_object('amount', 50, 'method', 'CARD', 'is_deposit', true),
    'fuc-1a', 'SUCCEEDED', 'system', null);
  select count(*) into v_open from public.follow_ups
    where journey_id = v_j1 and completed_at is null
      and notes = 'Deposit follow-up: balance due';
  if v_open <> 1 then
    raise exception '1a: expected 1 open deposit follow-up, got %', v_open;
  end if;

  -- An unrelated follow-up that must survive the balance cleanup.
  insert into public.follow_ups (journey_id, employee_id, type, due_at, notes)
  values (v_j1, v_owner_id, 'quote', now() + interval '1 day',
          'Quote follow-up (day 1)');

  -- Full payment clears the balance: deposit follow-up completes,
  -- order stays Scheduled, quote follow-up untouched.
  perform public.record_payment_event(
    v_j1, jsonb_build_object('amount', 150, 'method', 'CARD'),
    'fuc-1b', 'SUCCEEDED', 'system', null);
  select count(*) into v_open from public.follow_ups
    where journey_id = v_j1 and completed_at is null
      and notes = 'Deposit follow-up: balance due';
  if v_open <> 0 then
    raise exception '1b: deposit follow-up still open after full payment';
  end if;
  select current_state into v_state from public.sleep_journeys where id = v_j1;
  if v_state <> 'Scheduled' then
    raise exception '1c: full payment moved Scheduled order to %', v_state;
  end if;
  select count(*) into v_open from public.follow_ups
    where journey_id = v_j1 and completed_at is null
      and type = 'quote';
  if v_open <> 1 then
    raise exception '1d: unrelated quote follow-up was completed';
  end if;

  -- ======================================================================
  -- Case 2: partial deposit only leaves the follow-up open.
  -- ======================================================================
  insert into public.sleep_journeys (customer_id, store_id, fulfillment_type)
  values (v_c, v_store, 'delivery') returning id into v_j2;
  insert into public.journey_line_items (journey_id, item_name, quantity, unit_price)
  values (v_j2, 'Mattress', 1, 200.00);
  insert into public.delivery_stops (company_id, store_id, journey_id, delivery_date, status, booked_by)
  values (v_company, v_store, v_j2, v_d1, 'BOOKED', v_owner_id);
  perform set_config('pillowtop.delivery_event_write', 'on', true);
  insert into public.journey_events (journey_id, event_type, event_data, triggered_by)
  values (v_j2, 'delivery_scheduled',
    jsonb_build_object('delivery_date', v_d1::text), 'system');
  perform set_config('pillowtop.delivery_event_write', '', true);

  perform public.record_payment_event(
    v_j2, jsonb_build_object('amount', 50, 'method', 'CARD', 'is_deposit', true),
    'fuc-2', 'SUCCEEDED', 'system', null);
  select count(*) into v_open from public.follow_ups
    where journey_id = v_j2 and completed_at is null
      and notes = 'Deposit follow-up: balance due';
  if v_open <> 1 then
    raise exception '2: partial-only deposit follow-up should stay open';
  end if;

  -- ======================================================================
  -- Case 3: two partial deposits then a full payment completes BOTH.
  -- ======================================================================
  insert into public.sleep_journeys (customer_id, store_id, fulfillment_type)
  values (v_c, v_store, 'delivery') returning id into v_j3;
  insert into public.journey_line_items (journey_id, item_name, quantity, unit_price)
  values (v_j3, 'Mattress', 1, 200.00);
  insert into public.delivery_stops (company_id, store_id, journey_id, delivery_date, status, booked_by)
  values (v_company, v_store, v_j3, v_d1, 'BOOKED', v_owner_id);
  perform set_config('pillowtop.delivery_event_write', 'on', true);
  insert into public.journey_events (journey_id, event_type, event_data, triggered_by)
  values (v_j3, 'delivery_scheduled',
    jsonb_build_object('delivery_date', v_d1::text), 'system');
  perform set_config('pillowtop.delivery_event_write', '', true);

  perform public.record_payment_event(
    v_j3, jsonb_build_object('amount', 40, 'method', 'CARD', 'is_deposit', true),
    'fuc-3a', 'SUCCEEDED', 'system', null);
  perform public.record_payment_event(
    v_j3, jsonb_build_object('amount', 40, 'method', 'CASH', 'is_deposit', true),
    'fuc-3b', 'SUCCEEDED', 'system', null);
  select count(*) into v_open from public.follow_ups
    where journey_id = v_j3 and completed_at is null
      and notes = 'Deposit follow-up: balance due';
  if v_open <> 2 then
    raise exception '3a: expected 2 open deposit follow-ups, got %', v_open;
  end if;
  perform public.record_payment_event(
    v_j3, jsonb_build_object('amount', 120, 'method', 'CARD'),
    'fuc-3c', 'SUCCEEDED', 'system', null);
  select count(*) into v_open from public.follow_ups
    where journey_id = v_j3 and completed_at is null
      and notes = 'Deposit follow-up: balance due';
  select count(*) into v_total from public.follow_ups
    where journey_id = v_j3
      and notes = 'Deposit follow-up: balance due';
  if v_open <> 0 or v_total <> 2 then
    raise exception '3b: expected 2 completed follow-ups, open=% total=%', v_open, v_total;
  end if;

  -- ======================================================================
  -- Case 4: Quoted path unchanged — partial deposit opens a follow-up,
  -- paying in full moves to Sold and completes ALL follow-ups.
  -- ======================================================================
  insert into public.sleep_journeys (customer_id, store_id, fulfillment_type)
  values (v_c, v_store, 'delivery') returning id into v_j4;
  insert into public.journey_line_items (journey_id, item_name, quantity, unit_price)
  values (v_j4, 'Mattress', 1, 100.00);
  perform public.record_payment_event(
    v_j4, jsonb_build_object('amount', 40, 'method', 'CARD', 'is_deposit', true),
    'fuc-4a', 'SUCCEEDED', 'system', null);
  select count(*) into v_open from public.follow_ups
    where journey_id = v_j4 and completed_at is null
      and notes = 'Deposit follow-up: balance due';
  if v_open <> 1 then
    raise exception '4a: expected open deposit follow-up on Quoted';
  end if;
  perform public.record_payment_event(
    v_j4, jsonb_build_object('amount', 60, 'method', 'CARD'),
    'fuc-4b', 'SUCCEEDED', 'system', null);
  select current_state into v_state from public.sleep_journeys where id = v_j4;
  if v_state not in ('Sold', 'Ready to Schedule') then
    raise exception '4b: paid-in-full Quoted order should be Sold or Ready to Schedule, got %', v_state;
  end if;
  select count(*) into v_open from public.follow_ups
    where journey_id = v_j4 and completed_at is null;
  if v_open <> 0 then
    raise exception '4c: Sold order still has open follow-ups';
  end if;

  -- ======================================================================
  -- Case 5: cancelling completes the follow-up (pre-existing behavior).
  -- ======================================================================
  insert into public.sleep_journeys (customer_id, store_id, fulfillment_type)
  values (v_c, v_store, 'delivery') returning id into v_j5;
  insert into public.journey_line_items (journey_id, item_name, quantity, unit_price)
  values (v_j5, 'Mattress', 1, 100.00);
  perform public.record_payment_event(
    v_j5, jsonb_build_object('amount', 40, 'method', 'CARD', 'is_deposit', true),
    'fuc-5a', 'SUCCEEDED', 'system', null);
  insert into public.journey_events (journey_id, event_type, event_data, triggered_by)
  values (v_j5, 'journey_cancelled',
    jsonb_build_object('reason', 'fuc-5'), 'system');
  select count(*) into v_open from public.follow_ups
    where journey_id = v_j5 and completed_at is null;
  if v_open <> 0 then
    raise exception '5: cancel left follow-ups open';
  end if;

  raise notice 'followup_cleanup_check: PASS';
end $$;

-- Privilege row: the two functions m205 replaces.
select
  has_function_privilege(
    'authenticated', 'public.derive_journey_state()', 'execute'
  ) as derive_exec_auth,
  has_function_privilege(
    'authenticated', 'public.journey_route_lock_message(uuid)', 'execute'
  ) as lock_msg_exec_auth,
  has_function_privilege(
    'anon', 'public.journey_route_lock_message(uuid)', 'execute'
  ) as lock_msg_exec_anon;

rollback;
