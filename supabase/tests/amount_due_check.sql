-- Amount-due readers check. This is not a migration.
--
-- Run in a Postgres harness AFTER installing migrations 190-194. It
-- builds a throwaway company, store, employees, products, journeys,
-- snapshots and payment events inside a transaction, runs the T3a spec
-- assertions with exact expected numbers, and rolls back so nothing
-- persists. Every assertion raises on failure; completing the DO block
-- means everything passed.
--
-- The service_role-only apply function and the internal helpers are
-- called directly because the harness runs as a superuser or the
-- postgres role; the privilege rows prove authenticated/anon cannot.

begin;

-- ---- privilege check rows (same shape as the migrations' finals) ----
select
  'privileges' as section,
  has_function_privilege(
    'authenticated', 'public.journey_amount_due_cents(uuid)', 'execute'
  ) as due_cents_exec_auth,
  has_function_privilege(
    'anon', 'public.journey_amount_due_cents(uuid)', 'execute'
  ) as due_cents_exec_anon,
  has_function_privilege(
    'authenticated', 'public.order_tax_inputs_hash(uuid, boolean)', 'execute'
  ) as hash_exec_auth,
  has_function_privilege(
    'anon', 'public.order_tax_inputs_hash(uuid, boolean)', 'execute'
  ) as hash_exec_anon,
  has_function_privilege(
    'authenticated', 'public.try_freeze_order_tax(uuid)', 'execute'
  ) as freeze_exec_auth,
  has_function_privilege(
    'anon', 'public.try_freeze_order_tax(uuid)', 'execute'
  ) as freeze_exec_anon,
  has_function_privilege(
    'authenticated', 'public.apply_order_tax_core(uuid, jsonb, text, jsonb, date)',
    'execute'
  ) as core_exec_auth,
  has_function_privilege(
    'authenticated', 'public.evaluate_journey_inventory(uuid)', 'execute'
  ) as inventory_exec_auth,
  has_function_privilege(
    'authenticated', 'public.spiff_earn_for_sale(uuid, timestamptz)',
    'execute'
  ) as spiff_exec_auth;
-- Expected: due_cents auth true; every anon false; hash, freeze, core,
-- inventory and spiff auth false (internal helpers only).
-- (inventory_exec_auth stays false: migration 215 revokes authenticated
-- execute on the internal security-definer functions.)

-- ---- fixtures ----
insert into public.companies (name, business_timezone, spiffs_enabled)
values ('__amtdue__', 'America/Denver', true);

insert into public.stores (company_id, name, street_address, city, state, zip_code)
select id, '__ad_store__', '100 Store St', 'Denver', 'CO', '80202'
from public.companies where name = '__amtdue__';

insert into public.products (company_id, sku, item_name, charge_type)
select id, 'g1', 'Goods item', 'GOODS' from public.companies where name = '__amtdue__';

insert into public.customers (
  first_name, last_name, phone, email,
  street_address, city, state, zip_code
) values
  ('AD', 'Cust', '1', 'ad@example.com', '1 Co St', 'Denver', 'CO', '80202');

do $$
declare
  v_company uuid;
  v_store uuid;
  v_owner uuid := gen_random_uuid();
  v_sales uuid := gen_random_uuid();
  v_emp_sales uuid;
  v_p_goods uuid;
  v_cust uuid;
  v_ja uuid;
  v_jb uuid;
  v_jc uuid;
  v_jd uuid;
  v_je uuid;
  v_jf uuid;
  v_jg uuid;
  v_jg1 uuid;
  v_jg2 uuid;
  v_jh uuid;
  v_jq uuid;
  v_jq2 uuid;
  v_jc_payment uuid;
  v_line uuid;
  v_provider jsonb;
  v_event uuid;
  v_result jsonb;
  v_cnt integer;
  v_n numeric;
  v_state text;
begin
  select id into v_company from public.companies where name = '__amtdue__';
  select id into v_store from public.stores where name = '__ad_store__';
  select id into v_p_goods from public.products where sku = 'g1';
  select id into v_cust from public.customers where email = 'ad@example.com';

  insert into auth.users (
    id, email, raw_app_meta_data, raw_user_meta_data, created_at
  ) values
    (v_owner, '__ad_owner__@example.com', '{}'::jsonb, '{}'::jsonb, now()),
    (v_sales, '__ad_sales__@example.com', '{}'::jsonb, '{}'::jsonb, now());
  insert into public.employees (home_store_id, first_name, role, auth_user_id)
  values
    (v_store, '__ad_owner__', 'owner', v_owner),
    (v_store, '__ad_sales__', 'sales', v_sales);
  select id into v_emp_sales from public.employees
    where first_name = '__ad_sales__';

  -- Owner context for preset writes and the permission-checked RPCs.
  perform set_config('request.jwt.claim.sub', v_owner::text, true);
  perform set_config('request.jwt.claims',
    json_build_object('sub', v_owner::text)::text, true);

  perform public.apply_tax_preset('COLORADO_RETAILER');
  perform public.apply_delivery_fee_preset('CO_RDF', true, true);

  insert into public.spiff_rules (
    company_id, name, scope, product_id, amount_cents, is_active
  ) values (v_company, 'sp1', 'PRODUCT', v_p_goods, 500, true);

  -- Stock so the paid_in_full reservation can actually commit units.
  insert into public.inventory_positions (
    variant_id, location_id, disposition, sublocation_id,
    on_hand_quantity, committed_quantity
  ) values (v_p_goods, v_store, 'Prime', null, 50, 0);

  -- Provider result for the store-state CO pickup group: 290+450+100 =
  -- 840bp on the line base.
  v_provider := jsonb_build_object(
    'provider', 'TTR',
    'groups', jsonb_build_array(jsonb_build_object(
      'group', 'PICKUP:' || v_store::text, 'state', 'CO',
      'results', jsonb_build_array(jsonb_build_object(
        'charge_type', 'GOODS', 'product_id', '1',
        'jurisdictions', '[
          {"name":"STATE","code":"CO","type":"STATE","answer":"taxable","rate_bp":290},
          {"name":"CITY","code":"X","type":"CITY","answer":"taxable","rate_bp":450},
          {"name":"DISTRICT","code":"Y","type":"DISTRICT","answer":"taxable","rate_bp":100}
        ]'::jsonb)))));

  -- Journeys. jA: no snapshot, $250. jB/jC: $1000 with an 8400-cent
  -- snapshot (due $1084.00). jD: delivery, $1000 + 8400 tax + 31 fee
  -- (due $1084.31). jE: $0.30 no snapshot. jF: $500 snapshot, marked
  -- stale. jG: exchange child with a snapshot. jG1/jG2: identical $300
  -- orders, one snapshot, one not. created_at is transaction time, so
  -- each insert returns its own id.
  insert into public.sleep_journeys (
    customer_id, store_id, fulfillment_type, assigned_employee_id
  ) values (v_cust, v_store, 'pickup', v_emp_sales)
  returning id into v_ja;
  insert into public.sleep_journeys (
    customer_id, store_id, fulfillment_type, assigned_employee_id
  ) values (v_cust, v_store, 'pickup', v_emp_sales)
  returning id into v_jb;
  insert into public.sleep_journeys (
    customer_id, store_id, fulfillment_type, assigned_employee_id
  ) values (v_cust, v_store, 'pickup', v_emp_sales)
  returning id into v_jc;
  insert into public.sleep_journeys (
    customer_id, store_id, fulfillment_type, assigned_employee_id
  ) values (v_cust, v_store, 'delivery', v_emp_sales)
  returning id into v_jd;
  insert into public.sleep_journeys (
    customer_id, store_id, fulfillment_type, assigned_employee_id
  ) values (v_cust, v_store, 'pickup', v_emp_sales)
  returning id into v_je;
  insert into public.sleep_journeys (
    customer_id, store_id, fulfillment_type, assigned_employee_id
  ) values (v_cust, v_store, 'pickup', v_emp_sales)
  returning id into v_jf;
  insert into public.sleep_journeys (
    customer_id, store_id, fulfillment_type, assigned_employee_id
  ) values (v_cust, v_store, 'pickup', v_emp_sales)
  returning id into v_jg1;
  insert into public.sleep_journeys (
    customer_id, store_id, fulfillment_type, assigned_employee_id
  ) values (v_cust, v_store, 'pickup', v_emp_sales)
  returning id into v_jg2;

  insert into public.journey_line_items (journey_id, product_id, item_name, quantity, unit_price)
  values (v_ja, v_p_goods, 'Goods item', 1, 250.00);
  insert into public.journey_line_items (journey_id, product_id, item_name, quantity, unit_price)
  values (v_jb, v_p_goods, 'Goods item', 1, 1000.00);
  insert into public.journey_line_items (journey_id, product_id, item_name, quantity, unit_price)
  values (v_jc, v_p_goods, 'Goods item', 1, 1000.00);
  insert into public.journey_line_items (journey_id, product_id, item_name, quantity, unit_price)
  values (v_jd, v_p_goods, 'Goods item', 1, 1000.00);
  insert into public.journey_line_items (journey_id, product_id, item_name, quantity, unit_price)
  values (v_je, v_p_goods, 'Goods item', 1, 0.30);
  insert into public.journey_line_items (journey_id, product_id, item_name, quantity, unit_price)
  values (v_jf, v_p_goods, 'Goods item', 1, 500.00);
  insert into public.journey_line_items (journey_id, product_id, item_name, quantity, unit_price)
  values (v_jg1, v_p_goods, 'Goods item', 1, 300.00);
  insert into public.journey_line_items (journey_id, product_id, item_name, quantity, unit_price)
  values (v_jg2, v_p_goods, 'Goods item', 1, 300.00);

  -- Snapshots on jB, jC, jD (CO delivery needs the BOOKED stop for the
  -- 31-cent PER_ORDER fee) and jF, jG2.
  perform public.apply_order_tax(v_jb, v_provider, date '2026-12-01');
  perform public.apply_order_tax(v_jc, v_provider, date '2026-12-01');
  insert into public.delivery_stops (company_id, store_id, journey_id, delivery_date, status)
  values (v_company, v_store, v_jd, date '2026-12-02', 'BOOKED');
  v_result := public.apply_order_tax(v_jd, jsonb_build_object(
    'provider', 'TTR',
    'groups', jsonb_build_array(jsonb_build_object(
      'group', 'DELIVERY', 'state', 'CO',
      'results', jsonb_build_array(jsonb_build_object(
        'charge_type', 'GOODS', 'product_id', '1',
        'jurisdictions', '[
          {"name":"STATE","code":"CO","type":"STATE","answer":"taxable","rate_bp":290},
          {"name":"CITY","code":"X","type":"CITY","answer":"taxable","rate_bp":450},
          {"name":"DISTRICT","code":"Y","type":"DISTRICT","answer":"taxable","rate_bp":100}
        ]'::jsonb))))), date '2026-12-01');
  perform public.apply_order_tax(v_jf, v_provider, date '2026-12-01');
  perform public.apply_order_tax(v_jg2, v_provider, date '2026-12-01');

  -- Amount due cents are the expected figures before anything moves.
  if public.journey_amount_due_cents(v_ja) is distinct from 25000
     or public.journey_amount_due_cents(v_jb) is distinct from 108400
     or public.journey_amount_due_cents(v_jd) is distinct from 108431
     or public.journey_amount_due_cents(v_je) is distinct from 30
     or public.journey_amount_due_cents(v_jf) is distinct from 54200
     or public.journey_amount_due_cents(v_jg2) is distinct from 32520 then
    raise exception 'setup: journey_amount_due_cents figures wrong';
  end if;

  -- ======================= a. no snapshot, identical behavior =========
  v_event := public.record_payment_event(
    v_ja, '{"amount": 250.00}'::jsonb, 'ad-a1', 'SUCCEEDED');
  if (select event_type::text from public.journey_events where id = v_event)
     <> 'payment_completed' then
    raise exception 'a: full payment must type payment_completed';
  end if;
  if (select current_state::text from public.sleep_journeys where id = v_ja)
     = 'Quoted' then
    raise exception 'a: full payment must move the journey off Quoted';
  end if;
  if not exists (
    select 1 from public.commission_entries ce
    where ce.journey_id = v_ja and ce.kind = 'SPIFF'
      and ce.amount_cents = 500
  ) then
    raise exception 'a: spiff did not earn on a fully paid order';
  end if;
  if not exists (
    select 1 from public.journey_inventory_requirements r
    where r.journey_id = v_ja and r.status = 'ready'
      and r.quantity_reserved = 1
  ) then
    raise exception 'a: paid-in-full reservation missing';
  end if;
  if not exists (
    select 1 from public.written_sales ws
    where ws.order_id = v_ja and ws.qualifying_order_amount = 250.00
  ) then
    raise exception 'a: written sale missing or amount wrong';
  end if;
  if not exists (
    select 1 from public.order_tax_events e
    where e.journey_id = v_ja and e.action = 'FREEZE_SKIPPED'
      and e.detail ->> 'reason' = 'NO_SNAPSHOT'
  ) then
    raise exception 'a: missing FREEZE_SKIPPED NO_SNAPSHOT audit row';
  end if;

  -- ============== b. snapshot tax: price alone is not paid in full ====
  v_event := public.record_payment_event(
    v_jb, '{"amount": 1000.00}'::jsonb, 'ad-b1', 'SUCCEEDED');
  if (select event_type::text from public.journey_events where id = v_event)
     <> 'deposit_received' then
    raise exception 'b: price-only payment must type deposit_received';
  end if;
  if (select current_state::text from public.sleep_journeys where id = v_jb)
     <> 'Quoted' then
    raise exception 'b: price-only payment must leave the journey Quoted';
  end if;
  if exists (
    select 1 from public.journey_inventory_requirements r
    where r.journey_id = v_jb
  ) then
    raise exception 'b: price-only payment must not reserve inventory';
  end if;
  if exists (
    select 1 from public.commission_entries ce where ce.journey_id = v_jb
  ) then
    raise exception 'b: price-only payment must not earn the spiff';
  end if;
  if (select frozen_at from public.order_tax_snapshots s
      where s.journey_id = v_jb) is not null then
    raise exception 'b: snapshot froze before the sale completed';
  end if;

  v_event := public.record_payment_event(
    v_jb, '{"amount": 84.00}'::jsonb, 'ad-b2', 'SUCCEEDED');
  if (select event_type::text from public.journey_events where id = v_event)
     <> 'payment_completed' then
    raise exception 'b: paying the tax balance must type payment_completed';
  end if;
  if (select current_state::text from public.sleep_journeys where id = v_jb)
     = 'Quoted' then
    raise exception 'b: full amount due must move the journey off Quoted';
  end if;
  if not exists (
    select 1 from public.journey_inventory_requirements r
    where r.journey_id = v_jb and r.status = 'ready'
  ) then
    raise exception 'b: full amount due must reserve inventory';
  end if;
  if not exists (
    select 1 from public.commission_entries ce
    where ce.journey_id = v_jb and ce.kind = 'SPIFF'
      and ce.amount_cents = 500
  ) then
    raise exception 'b: spiff did not earn after the full amount due';
  end if;
  if (select frozen_at from public.order_tax_snapshots s
      where s.journey_id = v_jb) is null then
    raise exception 'b/d: snapshot did not freeze at the Sold flip';
  end if;
  if (select count(*) from public.order_tax_events e
      where e.journey_id = v_jb and e.action = 'FROZEN') <> 1 then
    raise exception 'd: snapshot must freeze exactly once';
  end if;

  -- balance_due = amount due - paid on the reevaluate path: reconcile an
  -- UNKNOWN payment of the exact due to SUCCEEDED, then refund 10.
  v_event := public.record_payment_event(
    v_jc, '{"amount": 1084.00}'::jsonb, 'ad-c1', 'UNKNOWN');
  v_jc_payment := v_event;
  perform public.reconcile_payment_event(v_jc_payment, 'SUCCEEDED');
  if (select (event_data ->> 'balance_due')::numeric
      from public.journey_events
      where journey_id = v_jc and event_type = 'journey_updated_to_sold'
      order by created_at desc limit 1) is distinct from 0::numeric then
    raise exception 'b: journey_updated_to_sold balance_due must be 0';
  end if;
  if (select frozen_at from public.order_tax_snapshots s
      where s.journey_id = v_jc) is null then
    raise exception 'b/d: reconcile Sold flip did not freeze the snapshot';
  end if;

  -- ======================= c. cent edges =============================
  v_event := public.record_payment_event(
    v_jd, '{"amount": 1084.30}'::jsonb, 'ad-d1', 'SUCCEEDED');
  if (select event_type::text from public.journey_events where id = v_event)
     <> 'deposit_received' then
    raise exception 'c: 1 cent short must type deposit_received';
  end if;
  if (select current_state::text from public.sleep_journeys where id = v_jd)
     <> 'Quoted' then
    raise exception 'c: 1 cent short must stay Quoted';
  end if;
  v_event := public.record_payment_event(
    v_jd, '{"amount": 0.01}'::jsonb, 'ad-d2', 'SUCCEEDED');
  if (select event_type::text from public.journey_events where id = v_event)
     <> 'payment_completed' then
    raise exception 'c: the last cent must type payment_completed';
  end if;
  if (select current_state::text from public.sleep_journeys where id = v_jd)
     = 'Quoted' then
    raise exception 'c: exact due must move the journey off Quoted';
  end if;

  -- 0.1 + 0.2 = 0.3 must not leave the order 1 cent short.
  v_event := public.record_payment_event(
    v_je, '{"amount": 0.10}'::jsonb, 'ad-e1', 'SUCCEEDED');
  if (select event_type::text from public.journey_events where id = v_event)
     <> 'deposit_received' then
    raise exception 'c: 0.10 of 0.30 must type deposit_received';
  end if;
  v_event := public.record_payment_event(
    v_je, '{"amount": 0.20}'::jsonb, 'ad-e2', 'SUCCEEDED');
  if (select event_type::text from public.journey_events where id = v_event)
     <> 'payment_completed' then
    raise exception 'c: 0.10 + 0.20 must reach 0.30 and type completed';
  end if;
  if (select current_state::text from public.sleep_journeys where id = v_je)
     = 'Quoted' then
    raise exception 'c: 0.10 + 0.20 must move the journey off Quoted';
  end if;

  -- ============ d. stale snapshot skips the freeze, sale succeeds =====
  update public.order_tax_snapshots s
  set status = 'NEEDS_RECALC'
  where s.journey_id = v_jf;
  v_event := public.record_payment_event(
    v_jf, '{"amount": 542.00}'::jsonb, 'ad-f1', 'SUCCEEDED');
  if (select current_state::text from public.sleep_journeys where id = v_jf)
     = 'Quoted' then
    raise exception 'd: stale snapshot must not block the sale';
  end if;
  if (select frozen_at from public.order_tax_snapshots s
      where s.journey_id = v_jf) is not null then
    raise exception 'd: stale snapshot must not freeze';
  end if;
  if not exists (
    select 1 from public.order_tax_events e
    where e.journey_id = v_jf and e.action = 'FREEZE_SKIPPED'
      and e.detail ->> 'reason' = 'STALE_SNAPSHOT'
  ) then
    raise exception 'd: missing FREEZE_SKIPPED STALE_SNAPSHOT audit row';
  end if;

  -- exchange child: snapshot exists but the freeze is skipped.
  insert into public.sleep_journeys (
    customer_id, store_id, fulfillment_type, assigned_employee_id,
    parent_journey_id, sale_kind
  ) values (
    v_cust, v_store, 'pickup', v_emp_sales, v_ja, 'EXCHANGE'
  ) returning id into v_jg;
  insert into public.journey_line_items (journey_id, product_id, item_name, quantity, unit_price)
  values (v_jg, v_p_goods, 'Goods item', 1, 100.00);
  perform public.apply_order_tax(v_jg, v_provider, date '2026-12-01');
  if public.journey_amount_due_cents(v_jg) is null then
    raise exception 'd: exchange child snapshot did not apply';
  end if;
  perform public.record_payment_event(
    v_jg, '{"amount": 108.40}'::jsonb, 'ad-g1', 'SUCCEEDED');
  if (select frozen_at from public.order_tax_snapshots s
      where s.journey_id = v_jg) is not null then
    raise exception 'd: exchange child must not freeze';
  end if;
  if not exists (
    select 1 from public.order_tax_events e
    where e.journey_id = v_jg and e.action = 'FREEZE_SKIPPED'
      and e.detail ->> 'reason' = 'EXCHANGE_CHILD'
  ) then
    raise exception 'd: missing FREEZE_SKIPPED EXCHANGE_CHILD audit row';
  end if;

  -- the helper never raises, even on a journey that does not exist.
  perform public.try_freeze_order_tax(gen_random_uuid());
  perform public.try_freeze_order_tax(v_ja);

  -- jB's normal paid-in-full flow froze with no STALE skip.
  if exists (
    select 1 from public.order_tax_events e
    where e.journey_id = v_jb and e.action = 'FREEZE_SKIPPED'
      and e.detail ->> 'reason' = 'STALE_SNAPSHOT'
  ) then
    raise exception 'd: normal sale must not hit a STALE skip';
  end if;

  -- == d2. mark_order_tax_stale: bookkeeping writes do not stale =======
  insert into public.sleep_journeys (
    customer_id, store_id, fulfillment_type, assigned_employee_id
  ) values (v_cust, v_store, 'pickup', v_emp_sales)
  returning id into v_jh;
  insert into public.journey_line_items (journey_id, product_id, item_name, quantity, unit_price)
  values (v_jh, v_p_goods, 'Goods item', 1, 100.00)
  returning id into v_line;
  v_result := public.apply_order_tax(v_jh, v_provider, date '2026-12-01');
  if v_result ->> 'status' is distinct from 'OK' then
    raise exception 'd2: fresh snapshot should be OK';
  end if;

  -- bookkeeping-only updates (cost snapshot, updated_at) leave it OK.
  update public.journey_line_items
  set unit_cost_snapshot = 80.00, updated_at = now()
  where id = v_line;
  if (select status from public.order_tax_snapshots s
      where s.journey_id = v_jh) is distinct from 'OK' then
    raise exception 'd2: bookkeeping update must not stale the snapshot';
  end if;

  -- a tax-relevant column marks it stale again.
  update public.journey_line_items
  set unit_price = 110.00
  where id = v_line;
  if (select status from public.order_tax_snapshots s
      where s.journey_id = v_jh) is distinct from 'NEEDS_RECALC' then
    raise exception 'd2: unit_price change must stale the snapshot';
  end if;

  -- re-apply clears it; a quantity change stales it again.
  v_result := public.apply_order_tax(v_jh, v_provider, date '2026-12-01');
  update public.journey_line_items
  set quantity = 2
  where id = v_line;
  if (select status from public.order_tax_snapshots s
      where s.journey_id = v_jh) is distinct from 'NEEDS_RECALC' then
    raise exception 'd2: quantity change must stale the snapshot';
  end if;

  -- ============ e. SOLD_NO_SNAPSHOT persists nothing =================
  -- jA sold in test a and inventory evaluation moved it on to
  -- Ready to Schedule: every state past Quoted counts as already sold.
  if (select current_state::text from public.sleep_journeys where id = v_ja)
     is distinct from 'Ready to Schedule' then
    raise exception 'e: jA should be Ready to Schedule after its sale';
  end if;
  v_result := public.apply_order_tax(v_ja, v_provider, date '2026-12-01');
  if v_result ->> 'status' is distinct from 'SOLD_NO_SNAPSHOT' then
    raise exception 'e: apply on a Sold order must return SOLD_NO_SNAPSHOT';
  end if;
  if exists (
    select 1 from public.order_tax_snapshots s where s.journey_id = v_ja
  ) or exists (
    select 1 from public.order_tax_lines t where t.journey_id = v_ja
  ) or exists (
    select 1 from public.order_delivery_fees f where f.journey_id = v_ja
  ) then
    raise exception 'e: SOLD_NO_SNAPSHOT must persist nothing';
  end if;

  -- Pre-Sold states still get a snapshot: Quoted and Deposit Made.
  insert into public.sleep_journeys (
    customer_id, store_id, fulfillment_type, assigned_employee_id
  ) values (v_cust, v_store, 'pickup', v_emp_sales)
  returning id into v_jq;
  insert into public.journey_line_items (journey_id, product_id, item_name, quantity, unit_price)
  values (v_jq, v_p_goods, 'Goods item', 1, 50.00);
  perform public.apply_order_tax(v_jq, v_provider, date '2026-12-01');
  if not exists (
    select 1 from public.order_tax_snapshots s where s.journey_id = v_jq
  ) then
    raise exception 'e: Quoted journey must still get a snapshot';
  end if;

  insert into public.sleep_journeys (
    customer_id, store_id, fulfillment_type, assigned_employee_id
  ) values (v_cust, v_store, 'pickup', v_emp_sales)
  returning id into v_jq2;
  insert into public.journey_line_items (journey_id, product_id, item_name, quantity, unit_price)
  values (v_jq2, v_p_goods, 'Goods item', 1, 60.00);
  update public.sleep_journeys
  set current_state = 'Deposit Made'::public.journey_state
  where id = v_jq2;
  perform public.apply_order_tax(v_jq2, v_provider, date '2026-12-01');
  if not exists (
    select 1 from public.order_tax_snapshots s where s.journey_id = v_jq2
  ) then
    raise exception 'e: Deposit Made journey must still get a snapshot';
  end if;

  -- ============ f. refund drops Sold back to Quoted ==================
  perform public.record_payment_refund(v_jc_payment, 10.00, 'cash', 'test refund');
  if not exists (
    select 1 from public.journey_events e
    where e.journey_id = v_jc and e.event_type = 'payment_refunded'
      and e.outcome = 'SUCCEEDED'
      and (e.event_data ->> 'amount')::numeric = 10.00
  ) then
    raise exception 'f: refund event missing on jC';
  end if;
  select current_state::text into v_state
  from public.sleep_journeys where id = v_jc;
  if v_state is distinct from 'Quoted' then
    raise exception 'f: refund below amount due must return to Quoted';
  end if;
  select (event_data ->> 'balance_due')::numeric into v_n
  from public.journey_events
  where journey_id = v_jc
    and event_type = 'line_items_changed_balance_due'
  order by created_at desc limit 1;
  if v_n is distinct from 10.00 then
    raise exception 'f: balance_due must be amount due minus paid (10.00)';
  end if;

  -- ====== g. commission and written sales identical, snapshot or not ==
  perform public.record_payment_event(
    v_jg1, '{"amount": 300.00}'::jsonb, 'ad-h1', 'SUCCEEDED');
  perform public.record_payment_event(
    v_jg2, '{"amount": 325.20}'::jsonb, 'ad-h2', 'SUCCEEDED');
  if (select coalesce(sum(ce.amount_cents), 0)
      from public.commission_entries ce where ce.journey_id = v_jg1)
     <> (select coalesce(sum(ce.amount_cents), 0)
         from public.commission_entries ce where ce.journey_id = v_jg2) then
    raise exception 'g: commission amounts differ between snapshot orders';
  end if;
  if (select ws.qualifying_order_amount from public.written_sales ws
      where ws.order_id = v_jg1) <> 300.00
     or (select ws.qualifying_order_amount from public.written_sales ws
         where ws.order_id = v_jg2) <> 300.00 then
    raise exception 'g: written sale amounts must stay on pre-tax price';
  end if;

  -- ============ h. helpers not executable by browser roles ===========
  if has_function_privilege(
    'authenticated', 'public.try_freeze_order_tax(uuid)', 'execute')
     or has_function_privilege(
    'anon', 'public.try_freeze_order_tax(uuid)', 'execute')
     or has_function_privilege(
    'authenticated', 'public.order_tax_inputs_hash(uuid, boolean)', 'execute')
     or has_function_privilege(
    'anon', 'public.order_tax_inputs_hash(uuid, boolean)', 'execute')
     or has_function_privilege(
    'authenticated', 'public.apply_order_tax_core(uuid, jsonb, text, jsonb, date)',
    'execute')
  then
    raise exception 'h: internal helpers must not be executable';
  end if;
end;
$$;

rollback;
