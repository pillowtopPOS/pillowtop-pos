-- Tax calculation check. This is not a migration.
--
-- Run in a Postgres harness AFTER installing migrations 190-193. It
-- builds throwaway companies, stores, customers, journeys, stops and
-- employees inside a transaction, runs the numbered spec assertions
-- with exact expected numbers, and rolls back so nothing persists.
-- Every assertion raises on failure; completing the DO blocks means
-- everything passed.
--
-- The service_role only apply function and the pure calculation are
-- called directly because the harness runs as a superuser or the
-- postgres role; the privilege rows prove authenticated cannot.

begin;

-- ---- privilege check rows (same shape as the migrations' finals) ----
select
  'privileges' as section,
  has_table_privilege('authenticated', 'public.order_tax_snapshots', 'select') as ots_select,
  has_table_privilege('authenticated', 'public.order_tax_snapshots', 'insert') as ots_insert,
  has_table_privilege('authenticated', 'public.order_tax_lines', 'select') as otl_select,
  has_table_privilege('authenticated', 'public.order_tax_lines', 'insert') as otl_insert,
  has_table_privilege('authenticated', 'public.order_line_tax', 'select') as olt_select,
  has_table_privilege('authenticated', 'public.order_line_tax', 'insert') as olt_insert,
  has_table_privilege('authenticated', 'public.order_tax_events', 'select') as ote_select,
  has_table_privilege('authenticated', 'public.order_tax_events', 'insert') as ote_insert,
  has_table_privilege('authenticated', 'public.tax_exempt_reasons', 'select') as ter_select,
  has_table_privilege('authenticated', 'public.tax_exempt_reasons', 'insert') as ter_insert,
  has_function_privilege(
    'authenticated', 'public.apply_order_tax(uuid, jsonb, date)', 'execute'
  ) as apply_exec_auth,
  has_function_privilege(
    'service_role', 'public.apply_order_tax(uuid, jsonb, date)', 'execute'
  ) as apply_exec_service,
  has_function_privilege(
    'authenticated',
    'public.calculate_order_tax(uuid, jsonb, jsonb, boolean, date)',
    'execute'
  ) as calc_exec_auth,
  has_function_privilege(
    'authenticated', 'public.preview_order_tax(jsonb, jsonb, jsonb, boolean)',
    'execute'
  ) as preview_exec,
  has_function_privilege(
    'authenticated', 'public.journey_tax_view(uuid)', 'execute'
  ) as view_exec;
-- Expected: false for snapshot table privileges and apply/calc exec,
-- true for tax_exempt_reasons select, false for its insert, true for
-- service apply exec, preview exec and view exec.

-- ---- fixtures ----
insert into public.companies (name, business_timezone)
values ('__taxcalc__', 'America/Denver'), ('__taxcalc_b__', 'America/Denver');

insert into public.stores (company_id, name, street_address, city, state, zip_code)
select id, '__tax_store__', '100 Store St', 'Denver', 'CO', '80202'
from public.companies where name = '__taxcalc__';
insert into public.stores (company_id, name, street_address, city, state, zip_code)
select id, '__tax_store_b__', '9 Other Ave', 'Boulder', 'CO', '80301'
from public.companies where name = '__taxcalc_b__';

-- Products (charge_type set before any JWT claim exists, so the guard
-- trigger passes on the service path).
insert into public.products (company_id, sku, item_name, charge_type)
select id, 'g1', 'Goods item', 'GOODS' from public.companies where name = '__taxcalc__';
insert into public.products (company_id, sku, item_name, charge_type)
select id, 'd1', 'Delivery', 'DELIVERY' from public.companies where name = '__taxcalc__';
insert into public.products (company_id, sku, item_name, charge_type)
select id, 'p1', 'Protection plan', 'PROTECTION' from public.companies where name = '__taxcalc__';

do $$
declare
  v_company uuid;
  v_other uuid;
  v_store uuid;
  v_owner uuid := gen_random_uuid();
  v_sales uuid := gen_random_uuid();
  v_other_user uuid := gen_random_uuid();
  v_p_goods uuid;
  v_p_del uuid;
  v_p_prot uuid;
  v_result jsonb;
  v_jurs jsonb;
  v_jurs5 jsonb;
  v_groups jsonb;
  v_lines jsonb;
  v_cnt integer;
  v_n numeric;
  v_i integer;
  v_id uuid;
begin
  select id into v_company from public.companies where name = '__taxcalc__';
  select id into v_other from public.companies where name = '__taxcalc_b__';
  select id into v_store from public.stores where name = '__tax_store__';
  select id into v_p_goods from public.products where sku = 'g1';
  select id into v_p_del from public.products where sku = 'd1';
  select id into v_p_prot from public.products where sku = 'p1';

  insert into auth.users (
    id, email, raw_app_meta_data, raw_user_meta_data, created_at
  ) values
    (v_owner, '__tc_owner__@example.com', '{}'::jsonb, '{}'::jsonb, now()),
    (v_sales, '__tc_sales__@example.com', '{}'::jsonb, '{}'::jsonb, now()),
    (v_other_user, '__tc_other__@example.com', '{}'::jsonb, '{}'::jsonb, now());
  insert into public.employees (home_store_id, first_name, role, auth_user_id)
  values
    (v_store, '__tc_owner__', 'owner', v_owner),
    (v_store, '__tc_sales__', 'sales', v_sales),
    ((select id from public.stores where name = '__tax_store_b__'),
     '__tc_other__', 'owner', v_other_user);

  -- Owner context for preset writes.
  perform set_config('request.jwt.claim.sub', v_owner::text, true);
  perform set_config('request.jwt.claims',
    json_build_object('sub', v_owner::text)::text, true);

  perform public.apply_tax_preset('COLORADO_RETAILER');
  perform public.apply_exempt_reasons_preset();

  -- Synthetic provider jurisdictions: STATE 290, CITY 450, DISTRICT 100.
  v_jurs := '[
    {"name":"STATE","code":"CO","type":"STATE","answer":"taxable","rate_bp":290},
    {"name":"CITY","code":"X","type":"CITY","answer":"taxable","rate_bp":450},
    {"name":"DISTRICT","code":"Y","type":"DISTRICT","answer":"taxable","rate_bp":100}
  ]'::jsonb;
  v_result := jsonb_build_object(
    'charge_type', 'GOODS', 'product_id', '1', 'jurisdictions', v_jurs);

  -- 1. Goods $1,000, all three jurisdictions taxable:
  --    2900 + 4500 + 1000 = 8400.
  v_lines := jsonb_build_array(jsonb_build_object(
    'line_id', '00000000-0000-0000-0000-0000000000a1',
    'charge_type', 'GOODS', 'quantity', 1,
    'unit_price_cents', 100000, 'address_group', 'DELIVERY'));
  v_groups := jsonb_build_array(jsonb_build_object(
    'group', 'DELIVERY', 'state', 'CO',
    'results', jsonb_build_array(v_result)));
  v_result := public.calculate_order_tax(v_company, v_lines, v_groups, false,
    date '2026-12-01');
  if (v_result ->> 'tax_total_cents')::integer <> 8400 then
    raise exception '1: expected 8400, got %', v_result ->> 'tax_total_cents';
  end if;
  if (v_result ->> 'status') <> 'OK' then
    raise exception '1: expected OK, got %', v_result ->> 'status';
  end if;
  if not exists (
    select 1 from jsonb_array_elements(v_result -> 'tax_lines') t
    where t ->> 'jurisdiction_name' = 'STATE' and (t ->> 'tax_cents')::int = 2900
  ) or not exists (
    select 1 from jsonb_array_elements(v_result -> 'tax_lines') t
    where t ->> 'jurisdiction_name' = 'CITY' and (t ->> 'tax_cents')::int = 4500
  ) or not exists (
    select 1 from jsonb_array_elements(v_result -> 'tax_lines') t
    where t ->> 'jurisdiction_name' = 'DISTRICT' and (t ->> 'tax_cents')::int = 1000
  ) then
    raise exception '1: jurisdiction amounts wrong: %', v_result -> 'tax_lines';
  end if;

  -- 2. Rounding: two $10.30 goods lines at a single 150 bp jurisdiction:
  --    per-order total 31 cents (NOT 30), allocations sum exactly, and a
  --    rerun is identical.
  v_jurs := '[
    {"name":"STATE","code":"CO","type":"STATE","answer":"taxable","rate_bp":150}
  ]'::jsonb;
  v_groups := jsonb_build_array(jsonb_build_object(
    'group', 'DELIVERY', 'state', 'CO',
    'results', jsonb_build_array(jsonb_build_object(
      'charge_type', 'GOODS', 'product_id', '1', 'jurisdictions', v_jurs))));
  v_lines := jsonb_build_array(
    jsonb_build_object('line_id', '00000000-0000-0000-0000-0000000000b1',
      'charge_type', 'GOODS', 'quantity', 1,
      'unit_price_cents', 1030, 'address_group', 'DELIVERY'),
    jsonb_build_object('line_id', '00000000-0000-0000-0000-0000000000b2',
      'charge_type', 'GOODS', 'quantity', 1,
      'unit_price_cents', 1030, 'address_group', 'DELIVERY'));
  v_result := public.calculate_order_tax(v_company, v_lines, v_groups, false,
    date '2026-12-01');
  if (v_result ->> 'tax_total_cents')::integer <> 31 then
    raise exception '2: expected 31, got %', v_result ->> 'tax_total_cents';
  end if;
  select coalesce(sum((t ->> 'tax_cents')::int), 0) into v_i
  from jsonb_array_elements(v_result -> 'line_tax') t;
  if v_i <> 31 then
    raise exception '2: allocations sum %, expected 31', v_i;
  end if;
  if (v_result :: jsonb) is distinct from public.calculate_order_tax(
      v_company, v_lines, v_groups, false, date '2026-12-01') then
    raise exception '2: rerun produced different output';
  end if;

  -- 3. Goods $1,000 + delivery $100 NOT_TAXABLE: tax stays 8400.
  v_jurs := '[
    {"name":"STATE","code":"CO","type":"STATE","answer":"taxable","rate_bp":290},
    {"name":"CITY","code":"X","type":"CITY","answer":"taxable","rate_bp":450},
    {"name":"DISTRICT","code":"Y","type":"DISTRICT","answer":"taxable","rate_bp":100}
  ]'::jsonb;
  v_groups := jsonb_build_array(jsonb_build_object(
    'group', 'DELIVERY', 'state', 'CO',
    'results', jsonb_build_array(jsonb_build_object(
      'charge_type', 'GOODS', 'product_id', '1', 'jurisdictions', v_jurs))));
  v_lines := jsonb_build_array(
    jsonb_build_object('line_id', '00000000-0000-0000-0000-0000000000b1',
      'charge_type', 'GOODS', 'quantity', 1,
      'unit_price_cents', 100000, 'address_group', 'DELIVERY'),
    jsonb_build_object('line_id', '00000000-0000-0000-0000-0000000000b3',
      'charge_type', 'DELIVERY', 'quantity', 1,
      'unit_price_cents', 10000, 'address_group', 'DELIVERY'));
  v_result := public.calculate_order_tax(v_company, v_lines, v_groups, false,
    date '2026-12-01');
  if (v_result ->> 'tax_total_cents')::integer <> 8400 then
    raise exception '3: expected 8400, got %', v_result ->> 'tax_total_cents';
  end if;

  -- 4. Delivery FOLLOW_ITEMS, DISTRICT exempt for goods:
  --    delivery tax = 10000 x (290 + 450) bp = 740.
  perform public.upsert_charge_type_rule(
    'DELIVERY', 'FOLLOW_ITEMS', null, 'NOT_TAXABLE', null, '166', true, true);
  v_jurs := '[
    {"name":"STATE","code":"CO","type":"STATE","answer":"taxable","rate_bp":290},
    {"name":"CITY","code":"X","type":"CITY","answer":"taxable","rate_bp":450},
    {"name":"DISTRICT","code":"Y","type":"DISTRICT","answer":"exempt","rate_bp":100}
  ]'::jsonb;
  v_groups := jsonb_build_array(jsonb_build_object(
    'group', 'DELIVERY', 'state', 'CO',
    'results', jsonb_build_array(jsonb_build_object(
      'charge_type', 'GOODS', 'product_id', '1', 'jurisdictions', v_jurs))));
  v_result := public.calculate_order_tax(v_company, v_lines, v_groups, false,
    date '2026-12-01');
  if not exists (
    select 1 from jsonb_array_elements(v_result -> 'tax_lines') t
    where t ->> 'charge_type' = 'DELIVERY'
      and t ->> 'jurisdiction_name' = 'STATE' and (t ->> 'tax_cents')::int = 290
  ) or not exists (
    select 1 from jsonb_array_elements(v_result -> 'tax_lines') t
    where t ->> 'charge_type' = 'DELIVERY'
      and t ->> 'jurisdiction_name' = 'CITY' and (t ->> 'tax_cents')::int = 450
  ) or exists (
    select 1 from jsonb_array_elements(v_result -> 'tax_lines') t
    where t ->> 'charge_type' = 'DELIVERY'
      and t ->> 'jurisdiction_name' = 'DISTRICT' and (t ->> 'tax_cents')::int <> 0
  ) then
    raise exception '4: delivery FOLLOW_ITEMS wrong: %', v_result -> 'tax_lines';
  end if;

  -- 5. Delivery PROVIDER_ANSWER with STATE exempt, CITY and DISTRICT
  --    taxable: 10000 x 550 bp = 550; exempt STATE row kept.
  perform public.upsert_charge_type_rule(
    'DELIVERY', 'PROVIDER_ANSWER', null, 'NOT_TAXABLE', null, '166', true, true);
  v_jurs5 := '[
    {"name":"STATE","code":"CO","type":"STATE","answer":"exempt","rate_bp":290},
    {"name":"CITY","code":"X","type":"CITY","answer":"taxable","rate_bp":450},
    {"name":"DISTRICT","code":"Y","type":"DISTRICT","answer":"taxable","rate_bp":100}
  ]'::jsonb;
  v_groups := jsonb_build_array(jsonb_build_object(
    'group', 'DELIVERY', 'state', 'CO',
    'results', jsonb_build_array(
      jsonb_build_object('charge_type', 'GOODS', 'product_id', '1',
        'jurisdictions', '[
          {"name":"STATE","code":"CO","type":"STATE","answer":"taxable","rate_bp":290},
          {"name":"CITY","code":"X","type":"CITY","answer":"taxable","rate_bp":450},
          {"name":"DISTRICT","code":"Y","type":"DISTRICT","answer":"taxable","rate_bp":100}
        ]'::jsonb),
      jsonb_build_object('charge_type', 'DELIVERY', 'product_id', '166',
        'jurisdictions', v_jurs5))));
  v_result := public.calculate_order_tax(v_company, v_lines, v_groups, false,
    date '2026-12-01');
  if not exists (
    select 1 from jsonb_array_elements(v_result -> 'tax_lines') t
    where t ->> 'charge_type' = 'DELIVERY'
      and t ->> 'jurisdiction_name' = 'STATE' and (t ->> 'tax_cents')::int = 0
      and t ->> 'answer' = 'exempt'
  ) then
    raise exception '5: exempt STATE row for delivery missing: %',
      v_result -> 'tax_lines';
  end if;
  select coalesce(sum((t ->> 'tax_cents')::int), 0) into v_i
  from jsonb_array_elements(v_result -> 'tax_lines') t
  where t ->> 'charge_type' = 'DELIVERY';
  if v_i <> 550 then
    raise exception '5: delivery tax % expected 550', v_i;
  end if;

  -- 6. Lookup failure: provider error, fallback applies, status
  --    LOOKUP_FAILED, reason recorded, never a silent zero on GOODS.
  v_groups := jsonb_build_array(jsonb_build_object(
    'group', 'DELIVERY', 'state', 'CO', 'error', 'PROVIDER_ERROR'));
  v_result := public.calculate_order_tax(v_company, v_lines, v_groups, false,
    date '2026-12-01');
  if (v_result ->> 'status') <> 'LOOKUP_FAILED' then
    raise exception '6: expected LOOKUP_FAILED, got %', v_result ->> 'status';
  end if;
  if (v_result -> 'rule_resolution' -> 'GOODS' ->> 'applied') <> 'fallback'
     or (v_result -> 'rule_resolution' -> 'GOODS' ->> 'reason') is null then
    raise exception '6: fallback or reason missing: %',
      v_result -> 'rule_resolution';
  end if;

  -- 7. Goods $1,000 with a $200 TRADE_IN: goods base $800,
  --    STATE tax = 80000 x 290 bp = 2320.
  perform public.upsert_charge_type_rule(
    'DELIVERY', 'NOT_TAXABLE', null, 'NOT_TAXABLE', null, '166', true, true);
  v_lines := v_lines || jsonb_build_array(jsonb_build_object(
    'line_id', '00000000-0000-0000-0000-0000000000b4',
    'charge_type', 'TRADE_IN', 'quantity', 1,
    'unit_price_cents', -20000, 'address_group', 'DELIVERY'));
  v_groups := jsonb_build_array(jsonb_build_object(
    'group', 'DELIVERY', 'state', 'CO',
    'results', jsonb_build_array(jsonb_build_object(
      'charge_type', 'GOODS', 'product_id', '1',
      'jurisdictions', '[
        {"name":"STATE","code":"CO","type":"STATE","answer":"taxable","rate_bp":290},
        {"name":"CITY","code":"X","type":"CITY","answer":"taxable","rate_bp":450},
        {"name":"DISTRICT","code":"Y","type":"DISTRICT","answer":"taxable","rate_bp":100}
      ]'::jsonb))));
  v_result := public.calculate_order_tax(v_company, v_lines, v_groups, false,
    date '2026-12-01');
  if not exists (
    select 1 from jsonb_array_elements(v_result -> 'tax_lines') t
    where t ->> 'jurisdiction_name' = 'STATE' and t ->> 'charge_type' is null
      and (t ->> 'taxable_cents')::int = 80000 and (t ->> 'tax_cents')::int = 2320
  ) then
    raise exception '7: goods base after trade-in wrong: %', v_result -> 'tax_lines';
  end if;

  -- 8. Exempt: tax 0, status EXEMPT, jurisdiction rows kept.
  v_result := public.calculate_order_tax(v_company, v_lines, v_groups, true,
    date '2026-12-01');
  if (v_result ->> 'status') <> 'EXEMPT'
     or (v_result ->> 'tax_total_cents')::integer <> 0
     or jsonb_array_length(v_result -> 'tax_lines') < 3 then
    raise exception '8: exempt result wrong: %', v_result;
  end if;

  raise notice 'calculation assertions passed';
end;
$$;

-- ---- journey-level fixtures ----
-- j1: CO delivery, goods $1000 + delivery $100, two active stops
--     (one BOOKED, one COMPLETED - the unique index allows only one
--     BOOKED stop per journey).
-- j2: pickup order (all pickup lines). j3: TX delivery. j4: MN delivery.
insert into public.customers (
  first_name, last_name, phone, email,
  street_address, city, state, zip_code
) values
  ('TC', 'Co', '1', 'tc-co@example.com', '1 Co St', 'Denver', 'CO', '80202'),
  ('TC', 'Tx', '1', 'tc-tx@example.com', '1 Tx St', 'Austin', 'TX', '73301'),
  ('TC', 'Mn', '1', 'tc-mn@example.com', '1 Mn St', 'St Paul', 'MN', '55101'),
  ('TC', 'Ex', '1', 'tc-ex@example.com', '2 Co St', 'Denver', 'CO', '80202');

do $$
declare
  v_company uuid;
  v_other uuid;
  v_store uuid;
  v_owner uuid;
  v_sales uuid;
  v_other_user uuid;
  v_p_goods uuid;
  v_p_del uuid;
  v_p_prot uuid;
  v_c_co uuid;
  v_c_tx uuid;
  v_c_mn uuid;
  v_c_ex uuid;
  v_addr_co uuid;
  v_addr_tx uuid;
  v_addr_mn uuid;
  v_addr_ex uuid;
  v_j1 uuid;
  v_j2 uuid;
  v_j3 uuid;
  v_j4 uuid;
  v_j5 uuid;
  v_j6 uuid;
  v_jb uuid;
  v_store_b uuid;
  v_stop1 uuid;
  v_stop2 uuid;
  v_stop3 uuid;
  v_rule_id uuid;
  v_fee1 uuid;
  v_fee2 uuid;
  v_provider jsonb;
  v_view jsonb;
  v_cnt integer;
  v_i integer;
  v_reason_acima uuid;
  v_reason_nonprofit uuid;
  v_reason_other uuid;
  v_emp_sales uuid;
begin
  select id into v_company from public.companies where name = '__taxcalc__';
  select id into v_other from public.companies where name = '__taxcalc_b__';
  select id into v_store from public.stores where name = '__tax_store__';
  select id into v_p_goods from public.products where sku = 'g1';
  select id into v_p_del from public.products where sku = 'd1';
  select id into v_p_prot from public.products where sku = 'p1';
  select e.auth_user_id into v_owner from public.employees e
    where e.first_name = '__tc_owner__';
  select e.auth_user_id, e.id into v_sales, v_emp_sales
    from public.employees e where e.first_name = '__tc_sales__';
  select e.auth_user_id into v_other_user from public.employees e
    where e.first_name = '__tc_other__';

  select id into v_c_co from public.customers where email = 'tc-co@example.com';
  select id into v_c_tx from public.customers where email = 'tc-tx@example.com';
  select id into v_c_mn from public.customers where email = 'tc-mn@example.com';
  select id into v_c_ex from public.customers where email = 'tc-ex@example.com';

  insert into public.customer_addresses (
    company_id, customer_id, street_address, city, state, zip_code
  ) values
    (v_company, v_c_co, '1 Co St', 'Denver', 'CO', '80202'),
    (v_company, v_c_tx, '1 Tx St', 'Austin', 'TX', '73301'),
    (v_company, v_c_mn, '1 Mn St', 'St Paul', 'MN', '55101'),
    (v_company, v_c_ex, '2 Co St', 'Denver', 'CO', '80202');
  select id into v_addr_co from public.customer_addresses
    where customer_id = v_c_co;
  select id into v_addr_tx from public.customer_addresses
    where customer_id = v_c_tx;
  select id into v_addr_mn from public.customer_addresses
    where customer_id = v_c_mn;
  select id into v_addr_ex from public.customer_addresses
    where customer_id = v_c_ex;

  insert into public.sleep_journeys (
    customer_id, store_id, fulfillment_type, ship_to_address_id
  ) values
    (v_c_co, v_store, 'delivery', v_addr_co),
    (v_c_co, v_store, 'pickup', null),
    (v_c_tx, v_store, 'delivery', v_addr_tx),
    (v_c_mn, v_store, 'delivery', v_addr_mn),
    (v_c_ex, v_store, 'delivery', v_addr_ex),
    (v_c_co, v_store, 'pickup', null);
  select id into v_j1 from public.sleep_journeys
    where ship_to_address_id = v_addr_co;
  select id into v_j2 from public.sleep_journeys
    where customer_id = v_c_co and ship_to_address_id is null
    order by created_at asc limit 1;
  select id into v_j6 from public.sleep_journeys
    where customer_id = v_c_co and ship_to_address_id is null
    order by created_at desc limit 1;
  select id into v_j3 from public.sleep_journeys
    where ship_to_address_id = v_addr_tx;
  select id into v_j4 from public.sleep_journeys
    where ship_to_address_id = v_addr_mn;
  select id into v_j5 from public.sleep_journeys
    where ship_to_address_id = v_addr_ex;
  select id into v_store_b from public.stores where name = '__tax_store_b__';

  insert into public.journey_line_items (journey_id, product_id, item_name, quantity, unit_price)
  values (v_j1, v_p_goods, 'Goods item', 1, 1000.00);
  insert into public.journey_line_items (journey_id, product_id, item_name, quantity, unit_price)
  values (v_j1, v_p_del, 'Delivery', 1, 100.00);
  insert into public.journey_line_items (journey_id, product_id, item_name, quantity, unit_price)
  values (v_j2, v_p_goods, 'Goods item', 1, 500.00);
  insert into public.journey_line_items (journey_id, product_id, item_name, quantity, unit_price)
  values (v_j3, v_p_goods, 'Goods item', 1, 200.00);
  insert into public.journey_line_items (journey_id, product_id, item_name, quantity, unit_price)
  values (v_j4, v_p_goods, 'Goods item', 1, 99.99);
  insert into public.journey_line_items (journey_id, product_id, item_name, quantity, unit_price)
  values (v_j5, v_p_goods, 'Goods item', 1, 1000.00);
  insert into public.journey_line_items (journey_id, product_id, item_name, quantity, unit_price)
  values (v_j6, v_p_goods, 'Goods item', 1, 250.00);

  insert into public.delivery_stops (company_id, store_id, journey_id, delivery_date, status)
  values
    (v_company, v_store, v_j1, date '2026-12-02', 'BOOKED'),
    (v_company, v_store, v_j1, date '2026-12-03', 'COMPLETED'),
    (v_company, v_store, v_j4, date '2026-12-02', 'BOOKED'),
    (v_company, v_store, v_j5, date '2026-12-02', 'BOOKED');
  select id into v_stop1 from public.delivery_stops
    where journey_id = v_j1 and status = 'BOOKED';
  select id into v_stop2 from public.delivery_stops
    where journey_id = v_j1 and status = 'COMPLETED';

  -- Owner context for the opt-in presets.
  perform set_config('request.jwt.claim.sub', v_owner::text, true);
  perform set_config('request.jwt.claims',
    json_build_object('sub', v_owner::text)::text, true);
  v_rule_id := public.apply_delivery_fee_preset('CO_RDF', true, true);
  perform public.apply_delivery_fee_preset('MN_RDF', true, false);
  -- 198: the CO preset now writes PER_ORDER. Section 9 asserts
  -- per-stop fees, so pin this company's rule back to PER_STOP. The
  -- upsert keeps the preset's schedule rows and the exempt flag.
  perform public.upsert_delivery_fee_rule(
    v_rule_id, 'CO_RDF', 'CO', 'Retail Delivery Fee', 'PER_STOP',
    0, false, false, true, true);

  -- The service_role-only apply is called directly here; the privilege
  -- row above proves authenticated cannot.
  v_provider := jsonb_build_object(
    'provider', 'TTR',
    'groups', jsonb_build_array(jsonb_build_object(
      'group', 'DELIVERY', 'state', 'CO',
      'results', jsonb_build_array(jsonb_build_object(
        'charge_type', 'GOODS', 'product_id', '1',
        'jurisdictions', '[
          {"name":"STATE","code":"CO","type":"STATE","answer":"taxable","rate_bp":290},
          {"name":"CITY","code":"X","type":"CITY","answer":"taxable","rate_bp":450},
          {"name":"DISTRICT","code":"Y","type":"DISTRICT","answer":"taxable","rate_bp":100}
        ]'::jsonb)))));

  -- 9a. as_of 2026-12-01: two active CO stops on j1 -> two 31-cent fees.
  perform public.apply_order_tax(v_j1, v_provider, date '2026-12-01');
  if (select count(*) from public.order_delivery_fees f
      where f.journey_id = v_j1 and f.voided_at is null) <> 2
     or (select sum(f.charged_cents) from public.order_delivery_fees f
         where f.journey_id = v_j1 and f.voided_at is null) <> 62 then
    raise exception '9a: expected two 31-cent fees';
  end if;
  select id into v_fee1 from public.order_delivery_fees f
    where f.delivery_stop_id = v_stop1 and f.voided_at is null;
  select id into v_fee2 from public.order_delivery_fees f
    where f.delivery_stop_id = v_stop2 and f.voided_at is null;
  if v_fee1 is null or v_fee2 is null then
    raise exception '9a: fee rows must link the stops';
  end if;

  -- waive one: charged total drops to 31, row kept.
  perform public.waive_delivery_fee(v_fee1, 'test waive');
  if (select sum(f.charged_cents) from public.order_delivery_fees f
      where f.journey_id = v_j1 and f.voided_at is null) <> 31
     or not exists (
       select 1 from public.order_delivery_fees f
       where f.id = v_fee1 and f.waived and f.charged_cents = 0
     ) then
    raise exception '9a: waive math wrong';
  end if;

  -- absorbed rule: charged 0, flagged, still tracked.
  perform public.upsert_delivery_fee_rule(
    v_rule_id, 'CO_RDF', 'CO', 'Retail Delivery Fee', 'PER_STOP',
    0, false, true, true, null);
  perform public.apply_order_tax(v_j1, v_provider, date '2026-12-01');
  if exists (
    select 1 from public.order_delivery_fees f
    where f.journey_id = v_j1 and f.voided_at is null
      and (f.charged_cents <> 0 or not f.absorbed)
  ) then
    raise exception '9a: absorbed fees must charge 0 and stay tracked';
  end if;
  perform public.upsert_delivery_fee_rule(
    v_rule_id, 'CO_RDF', 'CO', 'Retail Delivery Fee', 'PER_STOP',
    0, false, false, true, null);
  perform public.apply_order_tax(v_j1, v_provider, date '2026-12-01');

  -- pickup order: no fee.
  perform public.apply_order_tax(v_j2, jsonb_build_object('provider', 'TTR',
    'groups', '[]'::jsonb), date '2026-12-01');
  if exists (
    select 1 from public.order_delivery_fees f
    where f.journey_id = v_j2 and f.voided_at is null
  ) then
    raise exception '9b: pickup order must not be charged the fee';
  end if;

  -- non-CO delivery: no fee.
  perform public.apply_order_tax(v_j3, v_provider, date '2026-12-01');
  if exists (
    select 1 from public.order_delivery_fees f
    where f.journey_id = v_j3 and f.voided_at is null
  ) then
    raise exception '9c: non-CO delivery must not be charged the fee';
  end if;

  -- reschedule moves the same fee row: supersede the booked stop, book
  -- a new one, re-apply; the fee id must survive on the new stop.
  update public.delivery_stops set status = 'SUPERSEDED'
  where id = v_stop1;
  insert into public.delivery_stops (company_id, store_id, journey_id, delivery_date, status)
  values (v_company, v_store, v_j1, date '2026-12-05', 'BOOKED')
  returning id into v_stop3;
  perform public.apply_order_tax(v_j1, v_provider, date '2026-12-01');
  if not exists (
    select 1 from public.order_delivery_fees f
    where f.id = v_fee1 and f.delivery_stop_id = v_stop3
      and f.voided_at is null
  ) then
    raise exception '9d: reschedule must move the same fee row';
  end if;

  -- cancel voids the fee.
  update public.delivery_stops set status = 'CANCELLED'
  where id = v_stop3;
  perform public.apply_order_tax(v_j1, v_provider, date '2026-12-01');
  if not exists (
    select 1 from public.order_delivery_fees f
    where f.id = v_fee1 and f.voided_at is not null
  ) then
    raise exception '9e: cancelled stop must void its fee';
  end if;

  -- dated schedule: as_of 2026-06-30 -> 28 cents on the surviving stop.
  perform public.apply_order_tax(v_j1, v_provider, date '2026-06-30');
  if not exists (
    select 1 from public.order_delivery_fees f
    where f.journey_id = v_j1 and f.voided_at is null
      and f.amount_cents = 28
  ) then
    raise exception '9f: as_of 2026-06-30 must price the fee at 28';
  end if;

  -- MN: $99.99 taxable goods -> none; $100.00 -> 50 cents.
  perform public.apply_order_tax(v_j4, jsonb_build_object('provider', 'TTR',
    'groups', jsonb_build_array(jsonb_build_object(
      'group', 'DELIVERY', 'state', 'MN',
      'results', jsonb_build_array(jsonb_build_object(
        'charge_type', 'GOODS', 'product_id', '1',
        'jurisdictions', '[
          {"name":"STATE","code":"MN","type":"STATE","answer":"taxable","rate_bp":688}
        ]'::jsonb))))), date '2026-12-01');
  if exists (
    select 1 from public.order_delivery_fees f
    where f.journey_id = v_j4 and f.voided_at is null
  ) then
    raise exception '9g: MN fee must not apply at $99.99 taxable goods';
  end if;
  insert into public.journey_line_items (journey_id, product_id, item_name, quantity, unit_price)
  values (v_j4, v_p_goods, 'Goods item', 1, 0.01);
  perform public.apply_order_tax(v_j4, jsonb_build_object('provider', 'TTR',
    'groups', jsonb_build_array(jsonb_build_object(
      'group', 'DELIVERY', 'state', 'MN',
      'results', jsonb_build_array(jsonb_build_object(
        'charge_type', 'GOODS', 'product_id', '1',
        'jurisdictions', '[
          {"name":"STATE","code":"MN","type":"STATE","answer":"taxable","rate_bp":688}
        ]'::jsonb))))), date '2026-12-01');
  if not exists (
    select 1 from public.order_delivery_fees f
    where f.journey_id = v_j4 and f.voided_at is null
      and f.amount_cents = 50
  ) then
    raise exception '9h: MN fee must apply at $100.00 taxable goods';
  end if;

  -- 10. journey_amount_due: no snapshot -> price; with snapshot ->
  --     price + tax + charged fees.
  if public.journey_amount_due(v_j6) is distinct from
     (select price from public.sleep_journeys where id = v_j6) then
    raise exception '10: amount due must equal price without a snapshot';
  end if;
  perform public.apply_order_tax(v_j5, v_provider, date '2026-12-01');
  -- j5: $1000 goods, CO, one booked stop -> 8400 tax + 31 fee = 1084.31
  if public.journey_amount_due(v_j5) is distinct from 1084.31 then
    raise exception '10: amount due wrong: %', public.journey_amount_due(v_j5);
  end if;

  -- 11. Stale: change a line price after apply -> is_stale true.
  update public.journey_line_items set unit_price = 1050.00
  where journey_id = v_j5 and product_id = v_p_goods;
  v_view := public.journey_tax_view(v_j5);
  if (v_view ->> 'is_stale')::boolean is distinct from true then
    raise exception '11: changed inputs must mark the snapshot stale';
  end if;

  -- NOT_CONFIGURED (a): a company with no GOODS rule row gets
  -- NOT_CONFIGURED even when the provider lookup also fails.
  insert into public.sleep_journeys (customer_id, store_id, fulfillment_type)
  values (v_c_co, v_store_b, 'pickup') returning id into v_jb;
  insert into public.journey_line_items (journey_id, product_id, item_name, quantity, unit_price)
  values (v_jb, null, 'Misc goods', 1, 10.00);
  perform public.apply_order_tax(v_jb, jsonb_build_object(
    'provider', 'TTR',
    'groups', jsonb_build_array(jsonb_build_object(
      'group', 'PICKUP:' || v_store_b::text, 'state', 'CO',
      'error', 'PROVIDER_ERROR'))), date '2026-12-01');
  if (select status from public.order_tax_snapshots
      where journey_id = v_jb) <> 'NOT_CONFIGURED' then
    raise exception 'NC1: no-rules company must report NOT_CONFIGURED';
  end if;

  -- NOT_CONFIGURED (b): the MANUAL provider finds no matching rate rows.
  perform public.recalculate_order_tax_manual(v_j6, date '2026-12-01');
  if (select status from public.order_tax_snapshots
      where journey_id = v_j6) <> 'NOT_CONFIGURED' then
    raise exception 'NC2: manual provider with no rates must report NOT_CONFIGURED';
  end if;

  -- 12. Frozen: apply after finalize leaves the snapshot unchanged;
  --     reopen requires tax.manage.
  perform public.apply_order_tax(v_j5, v_provider, date '2026-12-01');
  perform public.finalize_order_tax(v_j5);
  v_view := public.apply_order_tax(v_j5, v_provider, date '2026-12-01');
  if (v_view ->> 'frozen')::boolean is distinct from true then
    raise exception '12: frozen snapshot must not recompute';
  end if;
  perform set_config('request.jwt.claim.sub', v_sales::text, true);
  perform set_config('request.jwt.claims',
    json_build_object('sub', v_sales::text)::text, true);
  begin
    perform public.reopen_order_tax(v_j5, 'no');
    raise exception '12: sales reopened a frozen snapshot';
  exception when raise_exception then
    if sqlerrm not like '%permission%' then raise; end if;
  end;
  perform set_config('request.jwt.claim.sub', v_owner::text, true);
  perform set_config('request.jwt.claims',
    json_build_object('sub', v_owner::text)::text, true);
  perform public.reopen_order_tax(v_j5, 'tax correction');
  perform public.apply_order_tax(v_j5, v_provider, date '2026-12-01');
  if (select status from public.order_tax_snapshots where journey_id = v_j5)
      = 'NEEDS_RECALC' then
    raise exception '12: reopen + apply must recompute';
  end if;

  -- ---- exempt reasons (addendum) ----
  select id into v_reason_acima from public.tax_exempt_reasons
    where company_id = v_company and code = 'ACIMA_RESALE';
  select id into v_reason_nonprofit from public.tax_exempt_reasons
    where company_id = v_company and code = 'NONPROFIT';
  select id into v_reason_other from public.tax_exempt_reasons
    where company_id = v_company and code = 'OTHER';
  -- partner certificate on file via the reason flag
  perform public.upsert_exempt_reason(
    v_reason_acima, 'ACIMA_RESALE', 'Acima resale (lease-to-own)',
    'PARTNER_RESALE', false, false, false, 'Acima', true, null, true, 10);

  -- rep (sales) sets ACIMA_RESALE: no manager needed.
  perform set_config('request.jwt.claim.sub', v_sales::text, true);
  perform set_config('request.jwt.claims',
    json_build_object('sub', v_sales::text)::text, true);
  perform public.set_order_tax_exempt(v_j5, true, v_reason_acima, null, null);
  if not exists (
    select 1 from public.order_tax_snapshots s
    where s.journey_id = v_j5 and s.exempt
      and s.exempt_reason_id = v_reason_acima
  ) then
    raise exception 'E1: rep must be able to set ACIMA_RESALE';
  end if;
  -- rep cannot set OTHER (requires_manager).
  begin
    perform public.set_order_tax_exempt(v_j5, true, v_reason_other, null, 'x');
    raise exception 'E2: sales used a manager-gated reason';
  exception when raise_exception then
    if sqlerrm not like '%permission%' then raise; end if;
  end;
  -- NONPROFIT requires a certificate number.
  begin
    perform public.set_order_tax_exempt(v_j5, true, v_reason_nonprofit, null, null);
    raise exception 'E3: NONPROFIT exempted without a certificate number';
  exception when raise_exception then
    if sqlerrm not like '%certificate number%' then raise; end if;
  end;
  perform public.set_order_tax_exempt(
    v_j5, true, v_reason_nonprofit, 'NP-123', null);
  -- manager-gated reason works for a manager-level permission holder.
  perform set_config('request.jwt.claim.sub', v_owner::text, true);
  perform set_config('request.jwt.claims',
    json_build_object('sub', v_owner::text)::text, true);
  perform public.set_order_tax_exempt(
    v_j5, true, v_reason_other, null, 'owner override');
  -- audit rows exist for the exempt changes.
  if (select count(*) from public.order_tax_events e
      where e.journey_id = v_j5
        and e.action in ('EXEMPT_SET', 'EXEMPT_CLEARED')) < 3 then
    raise exception 'E4: exempt changes must write audit events';
  end if;
  -- view returns the reason label and who set it.
  v_view := public.journey_tax_view(v_j5);
  if (v_view ->> 'exempt_reason_label') is distinct from 'Other exempt sale'
     or (v_view ->> 'exempted_by_name') is null then
    raise exception 'E5: exempt reason label or actor missing: %', v_view;
  end if;

  -- RDF on an exempt order: flag true keeps the fee; flag false voids it.
  perform public.apply_order_tax(v_j5, v_provider, date '2026-12-01');
  if not exists (
    select 1 from public.order_delivery_fees f
    where f.journey_id = v_j5 and f.voided_at is null
  ) then
    raise exception 'E6: CO fee must still apply on exempt orders (flag true)';
  end if;
  perform public.apply_delivery_fee_preset('CO_RDF', true, false);
  perform public.apply_order_tax(v_j5, v_provider, date '2026-12-01');
  if exists (
    select 1 from public.order_delivery_fees f
    where f.journey_id = v_j5 and f.voided_at is null
  ) then
    raise exception 'E7: exempt order must void the fee when flag false';
  end if;

  -- 9i (198): the CO preset itself writes PER_ORDER, so one fee per
  -- order even with two active stops. Revive the cancelled stop so j1
  -- has two again.
  perform public.apply_delivery_fee_preset('CO_RDF', true, false);
  if not exists (
    select 1 from public.delivery_fee_rules r
    where r.id = v_rule_id and r.basis = 'PER_ORDER'
  ) then
    raise exception '9i: CO preset must write basis PER_ORDER';
  end if;
  update public.delivery_stops set status = 'BOOKED' where id = v_stop3;
  perform public.apply_order_tax(v_j1, v_provider, date '2026-12-01');
  if (select count(*) from public.order_delivery_fees f
      where f.journey_id = v_j1 and f.voided_at is null
        and f.charged_cents > 0) <> 1
     or (select sum(f.charged_cents) from public.order_delivery_fees f
         where f.journey_id = v_j1 and f.voided_at is null) <> 31 then
    raise exception '9i: PER_ORDER must charge one 31-cent fee on a two-stop order';
  end if;
  -- the stale per-stop rows are voided, not live alongside
  if exists (
    select 1 from public.order_delivery_fees f
    where f.journey_id = v_j1 and f.rule_id = v_rule_id
      and f.voided_at is null
      and f.delivery_stop_id is not null
  ) then
    raise exception '9i: per-stop rows must be voided on basis change';
  end if;

  -- 9j (198): back to PER_STOP - the order-level row voids as
  -- BASIS_CHANGED and each active stop gets exactly one live row at
  -- the as_of amount (31 on 2026-12-01).
  perform public.upsert_delivery_fee_rule(
    v_rule_id, 'CO_RDF', 'CO', 'Retail Delivery Fee', 'PER_STOP',
    0, false, false, true, null);
  perform public.apply_order_tax(v_j1, v_provider, date '2026-12-01');
  if not exists (
    select 1 from public.order_delivery_fees f
    where f.journey_id = v_j1 and f.rule_id = v_rule_id
      and f.delivery_stop_id is null
      and f.voided_at is not null
      and f.voided_reason = 'BASIS_CHANGED'
  ) then
    raise exception '9j: order-level row must be voided BASIS_CHANGED';
  end if;
  if (select count(*) from public.order_delivery_fees f
      where f.journey_id = v_j1 and f.rule_id = v_rule_id
        and f.voided_at is null) <>
     (select count(*) from public.delivery_stops s
      where s.journey_id = v_j1
        and s.status in ('BOOKED', 'COMPLETED'))
     or exists (
       select 1 from public.order_delivery_fees f
       where f.journey_id = v_j1 and f.rule_id = v_rule_id
         and f.voided_at is null
         and (f.delivery_stop_id is null or f.amount_cents <> 31)
     ) then
    raise exception '9j: every active stop must hold exactly one 31-cent row';
  end if;

  -- ---- 13. security ----
  perform set_config('request.jwt.claim.sub', v_sales::text, true);
  perform set_config('request.jwt.claims',
    json_build_object('sub', v_sales::text)::text, true);
  begin
    update public.products set charge_type = 'FEE' where id = v_p_goods;
    raise exception '13: sales changed a product charge_type';
  exception when raise_exception then
    if sqlerrm not like '%tax class%' then raise; end if;
  end;
  -- client cannot pick a line tax class: the trigger overwrites it.
  insert into public.journey_line_items (
    journey_id, product_id, item_name, quantity, unit_price, charge_type
  ) values (v_j5, v_p_del, 'Delivery', 1, 50.00, 'FEE');
  if (select charge_type from public.journey_line_items
      where journey_id = v_j5 and product_id = v_p_del) <> 'DELIVERY' then
    raise exception '13: trigger must override a client-set charge_type';
  end if;
  delete from public.journey_line_items
  where journey_id = v_j5 and product_id = v_p_del;

  -- cross-company isolation on every new table.
  perform set_config('request.jwt.claim.sub', v_other_user::text, true);
  perform set_config('request.jwt.claims',
    json_build_object('sub', v_other_user::text)::text, true);
  if public.has_provider_credential('TTR') is distinct from false then
    raise exception '13: cross-company credential leak';
  end if;
  if (select count(*) from public.list_charge_type_tax_rules()) <> 0
     or (select count(*) from public.list_delivery_fee_rules()) <> 0
     or (select count(*) from public.list_manual_tax_rates()) <> 0
     or (select count(*) from public.tax_exempt_reasons r
         where r.company_id = v_other) <> 0 then
    raise exception '13: cross-company read leak';
  end if;
  begin
    perform public.set_order_tax_exempt(v_j5, true, v_reason_other, null, 'x');
    raise exception '13: other company exempted a journey';
  exception when raise_exception then
    if sqlerrm <> 'journey not found' then raise; end if;
  end;

  -- ---- 14. regression: price math and commission are untouched ----
  perform set_config('request.jwt.claim.sub', v_owner::text, true);
  perform set_config('request.jwt.claims',
    json_build_object('sub', v_owner::text)::text, true);
  if (select price from public.sleep_journeys where id = v_j5)
      is distinct from 1050.00 then
    raise exception '14: journey price changed by tax work';
  end if;
  if exists (
    select 1 from public.commission_entries ce
    where ce.journey_id in (v_j1, v_j2, v_j3, v_j4, v_j5)
  ) then
    raise exception '14: commission entries changed by tax work';
  end if;

  raise notice 'journey-level assertions passed';
end;
$$;

-- If the DO blocks completed without raising, every assertion passed.
rollback;
