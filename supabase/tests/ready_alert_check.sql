-- Ready-to-schedule alert check. This is not a migration.
--
-- Run in a Postgres harness AFTER installing migrations through 200.
-- It creates throwaway companies, stores, auth.users, employees,
-- journeys, lines and interactions inside a transaction, asserts the
-- RPC's eligibility, store scope, ready definition, 48h call pause,
-- will-call-back hold, cap and company isolation, and rolls back.
-- Every assertion raises on failure; completing the DO block means
-- everything passed.
--
-- The test company sets delivery_contact_hold_days = 0 so the no-date
-- fallback hold window never fires: the dated 'not_ready' order holds
-- below are the only holds in play, and the 48h pause is tested
-- cleanly. Section m flips it to 2 to prove the customer-wide
-- fallback still works.
--
-- Scope note (m200 amended): a 'not_ready' hold is PER ORDER - it
-- hides only the journey it was logged on. The fallback outcomes
-- (voicemail, no_answer, texted, spoke, will_call_back) still hold
-- the whole customer key.

begin;

-- ---- privilege check row ----
select
  'privileges' as section,
  has_function_privilege(
    'anon', 'public.get_ready_to_schedule_alert(uuid)', 'execute'
  ) as alert_exec_anon,
  has_function_privilege(
    'public', 'public.get_ready_to_schedule_alert(uuid)', 'execute'
  ) as alert_exec_public,
  has_function_privilege(
    'authenticated', 'public.get_ready_to_schedule_alert(uuid)', 'execute'
  ) as alert_exec_auth,
  has_function_privilege(
    'anon', 'public.clear_ready_hold(uuid)', 'execute'
  ) as clear_exec_anon,
  has_function_privilege(
    'public', 'public.clear_ready_hold(uuid)', 'execute'
  ) as clear_exec_public,
  has_function_privilege(
    'authenticated', 'public.clear_ready_hold(uuid)', 'execute'
  ) as clear_exec_auth,
  has_function_privilege(
    'anon', 'public.ready_order_hold(uuid)', 'execute'
  ) as orderhold_exec_anon,
  has_function_privilege(
    'public', 'public.ready_order_hold(uuid)', 'execute'
  ) as orderhold_exec_public,
  has_function_privilege(
    'authenticated', 'public.ready_order_hold(uuid)', 'execute'
  ) as orderhold_exec_auth;
-- Expected: false, false, true, false, false, true, false, false, false.
-- (orderhold_exec_auth is now false: migration 215 revokes authenticated
-- execute on the internal security-definer functions.)

-- ---- fixtures ----
insert into public.companies (name, business_timezone, delivery_contact_hold_days)
values ('__rts_test__', 'America/Denver', 0), ('__rts_other__', 'America/Denver', 2);

insert into public.customers (
  first_name, last_name, phone, email,
  street_address, city, state, zip_code
) values
  ('RTS', 'One', '1', 'rts1@example.com', '1 Co St', 'Denver', 'CO', '80202'),
  ('RTS', 'Two', '2', 'rts2@example.com', '2 Co St', 'Denver', 'CO', '80202');

do $$
declare
  v_company uuid;
  v_other uuid;
  v_store uuid;
  v_other_store uuid;
  v_owner uuid;
  v_sales uuid;
  v_other_user uuid;
  v_cust uuid;
  v_other_cust uuid;
  v_hold_cust uuid;
  v_product uuid;
  v_res jsonb;
  v_ready jsonb;
  v_err text;
  v_ids uuid[] := '{}';
  v_i int;
  v_j uuid;
  v_j9 uuid;
  v_j10 uuid;
  v_contact uuid;
  v_clear uuid;
  v_owner_emp uuid;
begin
  select id into v_company from public.companies where name = '__rts_test__';
  select id into v_other from public.companies where name = '__rts_other__';
  select id into v_cust from public.customers where email = 'rts1@example.com';
  select id into v_other_cust from public.customers where email = 'rts2@example.com';

  insert into public.stores (company_id, name)
  values (v_company, '__rts_store__') returning id into v_store;
  insert into public.stores (company_id, name)
  values (v_other, '__rts_other_store__') returning id into v_other_store;

  v_owner := gen_random_uuid();
  v_sales := gen_random_uuid();
  v_other_user := gen_random_uuid();
  insert into auth.users (
    id, email, raw_app_meta_data, raw_user_meta_data, created_at
  ) values
    (v_owner, '__rts_owner__@example.com', '{}'::jsonb, '{}'::jsonb, now()),
    (v_sales, '__rts_sales__@example.com', '{}'::jsonb, '{}'::jsonb, now()),
    (v_other_user, '__rts_other__@example.com', '{}'::jsonb, '{}'::jsonb, now());
  -- employees.name is GENERATED from first_name + last_name (010), so
  -- the insert writes first_name directly.
  insert into public.employees (home_store_id, first_name, role, auth_user_id)
  values
    (v_store, '__rts_owner_emp__', 'owner', v_owner),
    (v_store, '__rts_sales_emp__', 'sales', v_sales),
    (v_other_store, '__rts_other_emp__', 'owner', v_other_user);

  insert into public.products (company_id, sku, item_name, charge_type)
  values (v_company, 'RTS-1', '__rts_goods__', 'GOODS')
  returning id into v_product;

  -- Journeys at the test store. Every one gets one GOODS line with no
  -- fulfillment override except j7 (all lines overridden to pickup).
  for v_i in 1..8 loop
    insert into public.sleep_journeys (
      customer_id, store_id, fulfillment_type
    ) values (v_cust, v_store, 'delivery')
    returning id into v_j;
    v_ids := v_ids || v_j;
    insert into public.journey_line_items (
      journey_id, product_id, item_name, quantity, unit_price
    ) values (v_j, v_product, 'Goods', 1, 100.00);
  end loop;
  -- j1: plain ready delivery -> shows.
  -- j2: pickup journey -> excluded.
  update public.sleep_journeys set fulfillment_type = 'pickup'
  where id = v_ids[2];
  -- j7: delivery journey whose only line is pickup-overridden -> out.
  update public.journey_line_items
  set fulfillment_type_override = 'pickup'
  where journey_id = v_ids[7];
  -- j8: ready but cancelled -> excluded.
  update public.sleep_journeys set cancelled_at = now()
  where id = v_ids[8];

  -- The state trigger derives current_state from payments and reverts
  -- direct writes; force the test states with triggers off, then put
  -- them back.
  set local session_replication_role = replica;
  -- j3: delivery but not Ready to Schedule -> excluded.
  update public.sleep_journeys set current_state = 'Sold'
  where id = v_ids[3];
  update public.sleep_journeys
  set current_state = 'Ready to Schedule'::public.journey_state
  where id in (v_ids[1], v_ids[2], v_ids[4], v_ids[5], v_ids[6], v_ids[7], v_ids[8]);
  -- The journeys the assertions look for in 'items' get a backdated
  -- ready stamp: everything else lands ready_since = now() and ties
  -- at the 50-item cap, where membership is arbitrary.
  update public.sleep_journeys
  set ready_after_wait_at = now() - interval '2 days',
      updated_at = now() - interval '2 days'
  where id in (v_ids[1], v_ids[5], v_ids[6]);
  set local session_replication_role = origin;

  -- Verify the forced states stuck before asserting anything on them.
  if (select count(*) from public.sleep_journeys
      where id = any(v_ids)
        and current_state = 'Ready to Schedule'::public.journey_state
     ) <> 7
     or (select current_state::text from public.sleep_journeys
         where id = v_ids[3]) <> 'Sold' then
    raise exception 'fixture: forced journey states did not stick';
  end if;

  insert into public.journey_interactions (
    journey_id, customer_id, company_id, interaction_type, channel,
    direction, summary, purpose, contact_outcome, occurred_at
  ) values
    -- j4: inside the 48h pause -> excluded.
    (v_ids[4], v_cust, v_company, 'called_customer', 'phone_outbound',
     'outbound', 'tried 47 hours ago', 'SCHEDULING', 'no_answer',
     now() - interval '47 hours'),
    -- j5: outside the 48h pause -> shows (the release-at-49h case).
    (v_ids[5], v_cust, v_company, 'called_customer', 'phone_outbound',
     'outbound', 'tried 49 hours ago', 'SCHEDULING', 'voicemail',
     now() - interval '49 hours'),
    -- j6: a non-SCHEDULING call does not exclude the order.
    (v_ids[6], v_cust, v_company, 'called_customer', 'phone_outbound',
     'outbound', 'non-scheduling call', 'GENERAL', null, now());

  -- A ready delivery order at the OTHER company's store. Insert it
  -- and its line normally (triggers on, so journey_number etc. fire),
  -- then force the state with triggers off.
  insert into public.sleep_journeys (
    customer_id, store_id, fulfillment_type
  ) values (v_other_cust, v_other_store, 'delivery')
  returning id into v_j;
  insert into public.journey_line_items (
    journey_id, product_id, item_name, quantity, unit_price
  ) values (v_j, v_product, 'Goods', 1, 50.00);
  set local session_replication_role = replica;
  update public.sleep_journeys
  set current_state = 'Ready to Schedule'::public.journey_state
  where id = v_j;
  set local session_replication_role = origin;
  if (select current_state::text from public.sleep_journeys
      where id = v_j) <> 'Ready to Schedule' then
    raise exception 'fixture: other-company state did not stick';
  end if;

  -- ---- a. eligibility + item content ----
  perform set_config('request.jwt.claim.sub', v_owner::text, true);
  perform set_config(
    'request.jwt.claims',
    json_build_object('sub', v_owner::text)::text,
    true
  );
  v_res := public.get_ready_to_schedule_alert(null);
  if v_res ->> 'eligible' is distinct from 'true'
     or v_res ->> 'store_id' is distinct from v_store::text
     or v_res ->> 'store_name' is distinct from '__rts_store__' then
    raise exception 'a: eligibility or store resolution wrong: %', v_res;
  end if;
  -- Only j1, j5, j6 qualify: j2 pickup, j3 not ready, j4 inside the
  -- 48h pause, j7 all-pickup lines, j8 cancelled. j5's call is 49h
  -- old, past the pause. j6's non-SCHEDULING call does not exclude
  -- the order.
  if (v_res ->> 'count')::int <> 3 then
    raise exception 'a: expected count 3, got %', v_res;
  end if;
  if not exists (
    select 1 from jsonb_array_elements(v_res -> 'items') i
    where i ->> 'journey_id' = v_ids[1]::text
      and i ->> 'customer_name' = 'RTS One'
      and i ->> 'ready_since' is not null
      and i ->> 'po_number' is null
  ) or not exists (
    select 1 from jsonb_array_elements(v_res -> 'items') i
    where i ->> 'journey_id' = v_ids[5]::text
  ) or not exists (
    select 1 from jsonb_array_elements(v_res -> 'items') i
    where i ->> 'journey_id' = v_ids[6]::text
  ) then
    raise exception 'a: wrong item set: %', v_res;
  end if;

  -- ---- b. same result for a store-scoped sales caller ----
  perform set_config('request.jwt.claim.sub', v_sales::text, true);
  perform set_config(
    'request.jwt.claims',
    json_build_object('sub', v_sales::text)::text,
    true
  );
  v_res := public.get_ready_to_schedule_alert(v_store);
  if (v_res ->> 'count')::int <> 3 then
    raise exception 'b: sales at the same store must see count 3: %', v_res;
  end if;

  -- ---- c. store scope: another company's store raises ----
  begin
    perform public.get_ready_to_schedule_alert(v_other_store);
    raise exception 'c: cross-company store must raise';
  exception
    when others then
      v_err := sqlerrm;
  end;
  if v_err not like '%That store is not in your company%' then
    raise exception 'c: wrong error: %', v_err;
  end if;

  -- ---- d. company isolation: the other company sees only its own ----
  perform set_config('request.jwt.claim.sub', v_other_user::text, true);
  perform set_config(
    'request.jwt.claims',
    json_build_object('sub', v_other_user::text)::text,
    true
  );
  v_res := public.get_ready_to_schedule_alert(null);
  if (v_res ->> 'count')::int <> 1
     or v_res ->> 'store_id' is distinct from v_other_store::text then
    raise exception 'd: other company must see exactly its own order: %', v_res;
  end if;

  -- ---- e. cap: 50 items, count is the true total ----
  perform set_config('request.jwt.claim.sub', v_owner::text, true);
  perform set_config(
    'request.jwt.claims',
    json_build_object('sub', v_owner::text)::text,
    true
  );
  for v_i in 1..55 loop
    insert into public.sleep_journeys (
      customer_id, store_id, fulfillment_type
    ) values (v_cust, v_store, 'delivery')
    returning id into v_j;
    v_ids := v_ids || v_j;
    insert into public.journey_line_items (
      journey_id, product_id, item_name, quantity, unit_price
    ) values (v_j, v_product, 'Goods', 1, 10.00);
  end loop;
  set local session_replication_role = replica;
  update public.sleep_journeys
  set current_state = 'Ready to Schedule'::public.journey_state
  where id = any(v_ids[9:]);
  set local session_replication_role = origin;
  if (select count(*) from public.sleep_journeys
      where store_id = v_store
        and current_state = 'Ready to Schedule'::public.journey_state
     ) <> 62 then
    raise exception 'e: 62 ready journeys expected after the bulk insert';
  end if;
  v_res := public.get_ready_to_schedule_alert(null);
  if (v_res ->> 'count')::int <> 58 then
    raise exception 'e: count must be the true total 58: %', v_res ->> 'count';
  end if;
  if jsonb_array_length(v_res -> 'items') <> 50 then
    raise exception 'e: items must cap at 50: %',
      jsonb_array_length(v_res -> 'items');
  end if;

  -- ---- f. hold fixtures: j9 for the second customer (its hold cannot
  --        leak onto v_cust journeys either way), and j10 as j1's
  --        same-customer sibling for the per-order hold case. Both
  --        get backdated ready stamps so they sort inside the 50-item
  --        cap and 'in items' assertions are reliable. ----
  insert into public.customers (
    first_name, last_name, phone, email,
    street_address, city, state, zip_code
  ) values ('RTS', 'Hold', '3', 'rts3@example.com',
            '3 Co St', 'Denver', 'CO', '80202')
  returning id into v_hold_cust;

  insert into public.sleep_journeys (
    customer_id, store_id, fulfillment_type
  ) values (v_hold_cust, v_store, 'delivery')
  returning id into v_j9;
  insert into public.journey_line_items (
    journey_id, product_id, item_name, quantity, unit_price
  ) values (v_j9, v_product, 'Goods', 1, 75.00);
  insert into public.sleep_journeys (
    customer_id, store_id, fulfillment_type
  ) values (v_cust, v_store, 'delivery')
  returning id into v_j10;
  insert into public.journey_line_items (
    journey_id, product_id, item_name, quantity, unit_price
  ) values (v_j10, v_product, 'Goods', 1, 45.00);
  set local session_replication_role = replica;
  update public.sleep_journeys
  set current_state = 'Ready to Schedule'::public.journey_state,
      ready_after_wait_at = now() - interval '2 days',
      updated_at = now() - interval '2 days'
  where id in (v_j9, v_j10);
  set local session_replication_role = origin;
  if (select count(*) from public.sleep_journeys
      where id in (v_j9, v_j10)
        and current_state = 'Ready to Schedule'::public.journey_state
     ) <> 2 then
    raise exception 'f: j9/j10 states did not stick';
  end if;
  select id into v_owner_emp
  from public.employees where auth_user_id = v_owner;

  -- ---- g. the return date is validated on the server ----
  begin
    perform public.log_delivery_contact(
      v_j9, 'SCHEDULING', 'not_ready', null,
      public.delivery_company_today() - 1);
    raise exception 'g: past callback date must raise';
  exception
    when others then
      v_err := sqlerrm;
  end;
  if v_err not like '%callback date must be today or later%' then
    raise exception 'g: wrong error for past date: %', v_err;
  end if;
  begin
    perform public.log_delivery_contact(
      v_j9, 'SCHEDULING', 'not_ready', null,
      public.delivery_company_today() + 91);
    raise exception 'g: 91-day callback date must raise';
  exception
    when others then
      v_err := sqlerrm;
  end;
  if v_err not like '%callback date must be within 90 days%' then
    raise exception 'g: wrong error for 91-day date: %', v_err;
  end if;
  begin
    perform public.log_delivery_contact(
      v_j9, 'SCHEDULING', 'not_ready', null, null);
    raise exception 'g: missing callback date must raise';
  exception
    when others then
      v_err := sqlerrm;
  end;
  if v_err not like '%callback date is required%' then
    raise exception 'g: wrong error for missing date: %', v_err;
  end if;

  -- ---- h. an active hold hides the order; other orders unaffected ----
  v_contact := public.log_delivery_contact(
    v_j9, 'SCHEDULING', 'not_ready',
    'waiting on bedroom furniture',
    public.delivery_company_today() + 10);
  -- Backdate past the 48h pause so the ONLY reason it is hidden is the
  -- hold.
  update public.journey_interactions
  set occurred_at = now() - interval '49 hours',
      recorded_at = now() - interval '49 hours'
  where id = v_contact;
  v_res := public.get_ready_to_schedule_alert(null);
  if exists (
    select 1 from jsonb_array_elements(v_res -> 'items') i
    where i ->> 'journey_id' = v_j9::text
  ) or (v_res ->> 'count')::int <> 59 then
    raise exception 'h: held order must be hidden: %', v_res;
  end if;
  if not exists (
    select 1 from jsonb_array_elements(v_res -> 'items') i
    where i ->> 'journey_id' = v_ids[1]::text
  ) or not exists (
    select 1 from jsonb_array_elements(v_res -> 'items') i
    where i ->> 'journey_id' = v_j10::text
  ) then
    raise exception 'h: a hold must not hide other orders';
  end if;

  -- ---- i. the date passes and the order comes back on its own ----
  update public.journey_interactions
  set callback_after = public.delivery_company_today() - 1
  where id = v_contact;
  v_res := public.get_ready_to_schedule_alert(null);
  if not exists (
    select 1 from jsonb_array_elements(v_res -> 'items') i
    where i ->> 'journey_id' = v_j9::text
  ) or (v_res ->> 'count')::int <> 60 then
    raise exception 'i: expired hold must release the order';
  end if;

  -- ---- j. re-hold inside the pause window, then clear ----
  update public.journey_interactions
  set callback_after = public.delivery_company_today() + 10,
      occurred_at = now() - interval '47 hours',
      recorded_at = now() - interval '47 hours'
  where id = v_contact;
  v_res := public.get_ready_to_schedule_alert(null);
  if exists (
    select 1 from jsonb_array_elements(v_res -> 'items') i
    where i ->> 'journey_id' = v_j9::text
  ) then
    raise exception 'j: re-held order must be hidden';
  end if;
  v_clear := public.clear_ready_hold(v_j9);
  if not exists (
    select 1 from public.journey_interactions
    where id = v_clear
      and purpose = 'SCHEDULING'
      and contact_outcome = 'hold_cleared'
      and created_by_employee_id = v_owner_emp
      and company_id = v_company
  ) then
    raise exception 'j: clear must write the hold_cleared activity entry';
  end if;
  v_res := public.get_ready_to_schedule_alert(null);
  if not exists (
    select 1 from jsonb_array_elements(v_res -> 'items') i
    where i ->> 'journey_id' = v_j9::text
  ) then
    raise exception 'j: clearing the hold must resurface the order even inside the pause';
  end if;
  if coalesce((public.ready_order_hold(v_j9) ->> 'held')::boolean, true)
     or coalesce((public.delivery_contact_key_state(
      v_company, v_hold_cust, '3', v_j9) ->> 'held')::boolean, true) then
    raise exception 'j: both hold checks must report held=false after the clear';
  end if;

  -- ---- k. held orders stay in My Work, tagged, sorted last ----
  -- now() is one value for the whole transaction: the hold_cleared row
  -- above and the not_ready row below would tie on occurred_at AND
  -- recorded_at, making "latest wins" coin-flip. Back-date the clear
  -- so the new contact is strictly the latest.
  update public.journey_interactions
  set occurred_at = now() - interval '1 minute',
      recorded_at = now() - interval '1 minute'
  where id = v_clear;
  v_contact := public.log_delivery_contact(
    v_j9, 'SCHEDULING', 'not_ready',
    'waiting on bedroom furniture',
    public.delivery_company_today() + 10);
  v_ready := public.list_ready_journeys(true);
  if not exists (
    select 1 from jsonb_array_elements(v_ready) e
    where (e ->> 'journey_id')::uuid = v_j9
      and (e ->> 'held')::boolean
      and e ->> 'hold_until' is not null
      and e ->> 'hold_note' is not null
  ) then
    raise exception 'k: held order must stay listed in My Work with tag data: %', v_ready;
  end if;
  if (select o from jsonb_array_elements(v_ready) with ordinality t(e, o)
      where (e ->> 'journey_id')::uuid = v_j9)
     <= (select o from jsonb_array_elements(v_ready) with ordinality t(e, o)
         where (e ->> 'journey_id')::uuid = v_ids[1]) then
    raise exception 'k: held orders must sort below active ones';
  end if;

  -- ---- l. PER ORDER: a hold on one of a customer's orders leaves the
  --        sibling alone ----
  -- Same customer as j1 (v_cust). The not_ready call is backdated past
  -- the 48h pause so the order is hidden by the hold alone.
  v_contact := public.log_delivery_contact(
    v_j10, 'SCHEDULING', 'not_ready',
    'will call when the room is painted',
    public.delivery_company_today() + 5);
  update public.journey_interactions
  set occurred_at = now() - interval '49 hours',
      recorded_at = now() - interval '49 hours'
  where id = v_contact;
  v_res := public.get_ready_to_schedule_alert(null);
  if exists (
    select 1 from jsonb_array_elements(v_res -> 'items') i
    where i ->> 'journey_id' = v_j10::text
  ) or (v_res ->> 'count')::int <> 58 then
    raise exception 'l: order-held sibling must be hidden: %', v_res;
  end if;
  if not exists (
    select 1 from jsonb_array_elements(v_res -> 'items') i
    where i ->> 'journey_id' = v_ids[1]::text
  ) then
    raise exception 'l: per-order hold must NOT hide the same-customer sibling';
  end if;
  v_ready := public.list_ready_journeys(true);
  if not exists (
    select 1 from jsonb_array_elements(v_ready) e
    where (e ->> 'journey_id')::uuid = v_j10
      and (e ->> 'held')::boolean
      and (e ->> 'order_held')::boolean
  ) or exists (
    select 1 from jsonb_array_elements(v_ready) e
    where (e ->> 'journey_id')::uuid = v_ids[1]
      and ((e ->> 'held')::boolean or (e ->> 'order_held')::boolean)
  ) then
    raise exception 'l: My Work must hold j10 only, not the j1 sibling';
  end if;
  v_clear := public.clear_ready_hold(v_j10);
  v_res := public.get_ready_to_schedule_alert(null);
  if not exists (
    select 1 from jsonb_array_elements(v_res -> 'items') i
    where i ->> 'journey_id' = v_j10::text
  ) then
    raise exception 'l: clearing the sibling hold must resurface it';
  end if;

  -- ---- m. fallback holds stay customer-wide (hold_days = 2) ----
  -- Same-transaction timestamps tie again: the clear above and the
  -- no_answer below would both be 'now()'. Back-date the clear.
  update public.journey_interactions
  set occurred_at = now() - interval '1 minute',
      recorded_at = now() - interval '1 minute'
  where id = v_clear;
  update public.companies set delivery_contact_hold_days = 2
  where id = v_company;
  insert into public.journey_interactions (
    journey_id, customer_id, company_id, interaction_type, channel,
    direction, summary, purpose, contact_outcome, occurred_at
  ) values (
    v_j10, v_cust, v_company, 'called_customer', 'phone_outbound',
    'outbound', 'no answer, backdated two days', 'SCHEDULING',
    'no_answer', now());
  v_ready := public.list_ready_journeys(true);
  if not exists (
    select 1 from jsonb_array_elements(v_ready) e
    where (e ->> 'journey_id')::uuid = v_j10
      and (e ->> 'held')::boolean
      and not (e ->> 'order_held')::boolean
  ) or not exists (
    select 1 from jsonb_array_elements(v_ready) e
    where (e ->> 'journey_id')::uuid = v_ids[1]
      and (e ->> 'held')::boolean
  ) then
    raise exception 'm: a fallback hold must still cover the whole customer key';
  end if;
  v_res := public.get_ready_to_schedule_alert(null);
  if exists (
    select 1 from jsonb_array_elements(v_res -> 'items') i
    where i ->> 'journey_id' = v_ids[1]::text
  ) or exists (
    select 1 from jsonb_array_elements(v_res -> 'items') i
    where i ->> 'journey_id' = v_j10::text
  ) then
    raise exception 'm: the fallback hold must hide every order in the key: %', v_res;
  end if;
  -- Restore the no-fallback fixture and confirm both are released.
  update public.companies set delivery_contact_hold_days = 0
  where id = v_company;
  v_ready := public.list_ready_journeys(true);
  if exists (
    select 1 from jsonb_array_elements(v_ready) e
    where (e ->> 'journey_id')::uuid = v_ids[1]
      and (e ->> 'held')::boolean
  ) or exists (
    select 1 from jsonb_array_elements(v_ready) e
    where (e ->> 'journey_id')::uuid = v_j10
      and (e ->> 'held')::boolean
  ) then
    raise exception 'm: releasing the fallback must free the whole key';
  end if;
end;
$$;

rollback;
