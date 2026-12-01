-- Fractional tax rates check. This is not a migration.
--
-- Run in a Postgres harness AFTER installing migration 195. It builds a
-- throwaway company, store, owner, customer, addresses, journeys and
-- line items inside a transaction, exercises every fractional-rate
-- assertion with exact expected numbers, and rolls back so nothing
-- persists. Every assertion raises on failure; completing the DO block
-- means everything passed.
--
-- Permission-gated RPCs (upserts, preset, recalculate, view) run under
-- the owner JWT claim like the earlier checks. The pure calculation and
-- the internal hash helper are called directly because the harness runs
-- as a superuser; the privilege row at the end proves the real grants.

begin;

-- ---- fixtures (mirrors tax_calc_check) ----
insert into public.companies (name, business_timezone)
values ('__frac__', 'America/Denver');
insert into public.stores (company_id, name, street_address, city, state, zip_code)
select id, '__frac_store__', '100 Store St', 'Denver', 'CO', '80202'
from public.companies where name = '__frac__';
insert into public.products (company_id, sku, item_name, charge_type)
select id, 'fg1', 'Goods item', 'GOODS' from public.companies where name = '__frac__';
insert into public.customers (
  first_name, last_name, phone, email,
  street_address, city, state, zip_code
) values
  ('FR', 'Co', '1', 'frac-co@example.com', '1 Co St', 'Denver', 'CO', '80202');

do $$
declare
  v_company uuid;
  v_store uuid;
  v_owner uuid := gen_random_uuid();
  v_p_goods uuid;
  v_c_co uuid;
  v_addr_co uuid;
  v_j uuid;
  v_j2 uuid;
  v_rate_id uuid;
  v_rate record;
  v_provider jsonb;
  v_groups jsonb;
  v_lines jsonb;
  v_result jsonb;
  v_rule record;
  v_fee_rule record;
  v_n numeric;
  v_i integer;
  v_snap record;
  v_view jsonb;
  v_bad boolean;
  v_fn text;
begin
  select id into v_company from public.companies where name = '__frac__';
  select id into v_store from public.stores where name = '__frac_store__';
  select id into v_p_goods from public.products where sku = 'fg1';
  select id into v_c_co from public.customers where email = 'frac-co@example.com';

  insert into auth.users (
    id, email, raw_app_meta_data, raw_user_meta_data, created_at
  ) values
    (v_owner, '__frac_owner__@example.com', '{}'::jsonb, '{}'::jsonb, now());
  insert into public.employees (home_store_id, first_name, role, auth_user_id)
  values (v_store, '__frac_owner__', 'owner', v_owner);

  perform set_config('request.jwt.claim.sub', v_owner::text, true);
  perform set_config('request.jwt.claims',
    json_build_object('sub', v_owner::text)::text, true);

  insert into public.customer_addresses (
    company_id, customer_id, street_address, city, state, zip_code
  ) values (v_company, v_c_co, '1 Co St', 'Denver', 'CO', '80202');
  select id into v_addr_co from public.customer_addresses
    where customer_id = v_c_co;

  -- Journey: one GOODS line at 12345 cents delivering to CO. Base 12345
  -- is chosen so 887.5 bp rounds visibly: 12345 * 0.08875 = 1095.61875,
  -- half-up = 1096.
  insert into public.sleep_journeys (
    customer_id, store_id, fulfillment_type, ship_to_address_id
  ) values (v_c_co, v_store, 'delivery', v_addr_co);
  select id into v_j from public.sleep_journeys
    where ship_to_address_id = v_addr_co;
  insert into public.journey_line_items (
    journey_id, product_id, item_name, quantity, unit_price
  ) values (v_j, v_p_goods, 'Goods item', 1, 123.45);

  perform public.apply_tax_preset('COLORADO_RETAILER');

  -- ============ a. 887.5 bp saves, reads back, taxes correctly ============
  v_rate_id := public.upsert_manual_tax_rate(
    null, 'CO', '', 887.5, date '2020-01-01', null, null);
  select * into v_rate from public.list_manual_tax_rates() l
    where l.id = v_rate_id;
  if v_rate.rate_bp <> 887.5 then
    raise exception 'a: rate read back %, expected 887.5', v_rate.rate_bp;
  end if;

  -- The manual provider emits the fractional rate; a 12345-cent base
  -- taxes to 1096 cents (1095.61875 half-up).
  v_provider := public.manual_provider_result(v_company, 'CO', date '2026-12-01');
  if not exists (
    select 1
    from jsonb_array_elements(v_provider -> 0 -> 'jurisdictions') jr
    where (jr ->> 'rate_bp')::numeric = 887.5
  ) then
    raise exception 'a: provider result missing 887.5: %', v_provider;
  end if;

  v_lines := jsonb_build_array(jsonb_build_object(
    'line_id', '00000000-0000-0000-0000-0000000000f1',
    'charge_type', 'GOODS', 'quantity', 1,
    'unit_price_cents', 12345, 'address_group', 'DELIVERY'));
  v_groups := jsonb_build_array(jsonb_build_object(
    'group', 'DELIVERY', 'state', 'CO',
    'results', jsonb_build_array(v_provider -> 0)));
  v_result := public.calculate_order_tax(v_company, v_lines, v_groups, false,
    date '2026-12-01');
  if (v_result ->> 'tax_total_cents')::integer <> 1096 then
    raise exception 'a: expected 1096 (12345c at 887.5bp half-up), got %',
      v_result ->> 'tax_total_cents';
  end if;
  if not exists (
    select 1 from jsonb_array_elements(v_result -> 'tax_lines') t
    where (t ->> 'rate_bp')::numeric = 887.5
  ) then
    raise exception 'a: tax line must carry 887.5: %', v_result -> 'tax_lines';
  end if;

  -- ============ b. integer rates behave exactly as before ============
  -- Same numbers as the 193 check: STATE 290 + CITY 450 + DISTRICT 100
  -- on $1,000 = 8400 cents.
  v_groups := jsonb_build_array(jsonb_build_object(
    'group', 'DELIVERY', 'state', 'CO',
    'results', jsonb_build_array(jsonb_build_object(
      'charge_type', 'GOODS', 'product_id', '1',
      'jurisdictions', '[
        {"name":"STATE","code":"CO","type":"STATE","answer":"taxable","rate_bp":290},
        {"name":"CITY","code":"X","type":"CITY","answer":"taxable","rate_bp":450},
        {"name":"DISTRICT","code":"Y","type":"DISTRICT","answer":"taxable","rate_bp":100}
      ]'::jsonb))));
  v_lines := jsonb_build_array(jsonb_build_object(
    'line_id', '00000000-0000-0000-0000-0000000000f2',
    'charge_type', 'GOODS', 'quantity', 1,
    'unit_price_cents', 100000, 'address_group', 'DELIVERY'));
  v_result := public.calculate_order_tax(v_company, v_lines, v_groups, false,
    date '2026-12-01');
  if (v_result ->> 'tax_total_cents')::integer <> 8400 then
    raise exception 'b: expected 8400, got %', v_result ->> 'tax_total_cents';
  end if;
  -- A single 725 bp jurisdiction on 12345 cents: 894.5125 half-up = 895.
  v_groups := jsonb_build_array(jsonb_build_object(
    'group', 'DELIVERY', 'state', 'CO',
    'results', jsonb_build_array(jsonb_build_object(
      'charge_type', 'GOODS', 'product_id', '1',
      'jurisdictions', '[
        {"name":"STATE","code":"CO","type":"STATE","answer":"taxable","rate_bp":725}
      ]'::jsonb))));
  v_lines := jsonb_build_array(jsonb_build_object(
    'line_id', '00000000-0000-0000-0000-0000000000f3',
    'charge_type', 'GOODS', 'quantity', 1,
    'unit_price_cents', 12345, 'address_group', 'DELIVERY'));
  v_result := public.calculate_order_tax(v_company, v_lines, v_groups, false,
    date '2026-12-01');
  if (v_result ->> 'tax_total_cents')::integer <> 895 then
    raise exception 'b: expected 895, got %', v_result ->> 'tax_total_cents';
  end if;

  -- ============ c. order_tax_lines stores 887.5; override works ========
  perform public.recalculate_order_tax_manual(v_j);
  if not exists (
    select 1 from public.order_tax_lines t
    where t.journey_id = v_j and t.rate_bp = 887.5 and t.tax_cents = 1096
  ) then
    raise exception 'c: order_tax_lines missing 887.5/1096 row: %',
      (select jsonb_agg(t) from public.order_tax_lines t
       where t.journey_id = v_j);
  end if;

  perform public.record_tax_override(v_j, 887.5, 'fractional override');
  if (select (s.manual_override ->> 'rate_bp')::numeric
      from public.order_tax_snapshots s where s.journey_id = v_j)
      <> 887.5 then
    raise exception 'c: manual_override rate_bp not 887.5';
  end if;
  perform public.recalculate_order_tax_manual(v_j);
  if not exists (
    select 1 from public.order_tax_lines t
    where t.journey_id = v_j and t.jurisdiction_type = 'MANUAL'
      and t.rate_bp = 887.5 and t.tax_cents = 1096
  ) then
    raise exception 'c: override line missing 887.5/1096: %',
      (select jsonb_agg(t) from public.order_tax_lines t
       where t.journey_id = v_j);
  end if;

  -- ============ d. hash stability: snapshot not stale ==================
  -- A pre-migration snapshot stored the hash text produced when
  -- fixed_rate_bp was integer ('725'). Post-migration the same integer-
  -- valued numeric must render identically, which is why the hash terms
  -- use trim_scale: trim_scale(725.00) is 725 and trim_scale(887.50) is
  -- 887.5. Prove the text contract, then prove the snapshot hash equals
  -- what the canonical order_tax_inputs_hash computes now (the same
  -- concat apply_order_tax_core writes) and the view reports no stale.
  if trim_scale(725.00::numeric)::text <> '725'
     or trim_scale(887.50::numeric)::text <> '887.5'
     or trim_scale(887.55::numeric)::text <> '887.55' then
    raise exception 'd: trim_scale text contract broken';
  end if;

  select * into v_snap from public.order_tax_snapshots s
    where s.journey_id = v_j;
  if v_snap.inputs_hash is distinct from
       public.order_tax_inputs_hash(v_j, coalesce(v_snap.exempt, false)) then
    raise exception 'd: snapshot hash % differs from canonical hash %',
      v_snap.inputs_hash,
      public.order_tax_inputs_hash(v_j, coalesce(v_snap.exempt, false));
  end if;
  v_view := public.journey_tax_view(v_j);
  if (v_view ->> 'is_stale')::boolean then
    raise exception 'd: fresh snapshot reported stale';
  end if;

  -- ============ e. FIXED_RATE fractions; bounds enforced ===============
  perform public.upsert_charge_type_rule(
    'GOODS', 'FIXED_RATE', 887.5, 'FIXED_RATE', 650.25, null, true, true);
  select * into v_rule from public.list_charge_type_tax_rules() l
    where l.charge_type = 'GOODS';
  if v_rule.fixed_rate_bp <> 887.5 or v_rule.fallback_rate_bp <> 650.25 then
    raise exception 'e: rule rates % / %, expected 887.5 / 650.25',
      v_rule.fixed_rate_bp, v_rule.fallback_rate_bp;
  end if;
  -- The FIXED_RATE rule emits a MANUAL jurisdiction at 887.5 end to end.
  perform public.recalculate_order_tax_manual(v_j);
  if not exists (
    select 1 from public.order_tax_lines t
    where t.journey_id = v_j and t.rate_bp = 887.5 and t.tax_cents = 1096
  ) then
    raise exception 'e: FIXED_RATE path missing 887.5/1096';
  end if;

  v_bad := false;
  begin
    perform public.upsert_charge_type_rule(
      'GOODS', 'FIXED_RATE', 100001, 'NOT_TAXABLE', null, null, true, true);
  exception when check_violation or raise_exception then
    v_bad := true;
  end;
  if not v_bad then
    raise exception 'e: fixed_rate_bp above 100000 accepted';
  end if;
  v_bad := false;
  begin
    perform public.upsert_charge_type_rule(
      'GOODS', 'FIXED_RATE', -1, 'NOT_TAXABLE', null, null, true, true);
  exception when check_violation or raise_exception then
    v_bad := true;
  end;
  if not v_bad then
    raise exception 'e: fixed_rate_bp below 0 accepted';
  end if;
  v_bad := false;
  begin
    perform public.upsert_manual_tax_rate(
      null, 'CO', '', 100001, date '2020-01-01', null, null);
  exception when check_violation or raise_exception then
    v_bad := true;
  end;
  if not v_bad then
    raise exception 'e: manual rate above 100000 accepted';
  end if;
  v_bad := false;
  begin
    perform public.upsert_manual_tax_rate(
      null, 'CO', '', -1, date '2020-01-01', null, null);
  exception when check_violation or raise_exception then
    v_bad := true;
  end;
  if not v_bad then
    raise exception 'e: manual rate below 0 accepted';
  end if;

  -- ============ f. exempt flag returned by list_delivery_fee_rules =====
  -- The flag has no param on upsert_delivery_fee_rule (9 params); it is
  -- set through the 3-arg apply_delivery_fee_preset, so that is what
  -- this exercises.
  perform public.apply_delivery_fee_preset('CO_RDF', false, true);
  select * into v_fee_rule from public.list_delivery_fee_rules() l
    where l.preset_key = 'CO_RDF';
  if v_fee_rule.fee_applies_to_exempt_orders is distinct from true then
    raise exception 'f: exempt flag must read true after preset, got %',
      v_fee_rule.fee_applies_to_exempt_orders;
  end if;
  perform public.apply_delivery_fee_preset('CO_RDF', false, false);
  select * into v_fee_rule from public.list_delivery_fee_rules() l
    where l.preset_key = 'CO_RDF';
  if v_fee_rule.fee_applies_to_exempt_orders is distinct from false then
    raise exception 'f: exempt flag must read false after re-apply, got %',
      v_fee_rule.fee_applies_to_exempt_orders;
  end if;

  -- ============ g. no duplicate overloads ==============================
  -- Legitimate pre-existing overloads (NOT recreated here):
  --   apply_delivery_fee_preset: (text, boolean) and
  --     (text, boolean, boolean) - intentional overload pair from 193.
  -- Every function recreated by 195 must exist exactly once.
  for v_fn in
    select fn from (values
      ('list_charge_type_tax_rules'),
      ('upsert_charge_type_rule'),
      ('upsert_charge_type_override'),
      ('list_manual_tax_rates'),
      ('upsert_manual_tax_rate'),
      ('list_delivery_fee_rules'),
      ('calculate_order_tax'),
      ('apply_order_tax_core'),
      ('order_tax_inputs_hash'),
      ('journey_tax_view'),
      ('record_tax_override')
    ) t(fn)
  loop
    select count(*) into v_i
    from pg_proc p
    join pg_namespace n on n.oid = p.pronamespace
    where n.nspname = 'public' and p.proname = v_fn;
    if v_i <> 1 then
      raise exception 'g: % has % overloads, expected 1', v_fn, v_i;
    end if;
  end loop;

  raise notice 'fractional rate assertions passed';
end;
$$;

-- ============ h. grants on every recreated function ===================
-- Expected: anon cannot execute anything; authenticated can execute the
-- caller-facing RPCs (lists, upserts, view, record_tax_override) and
-- cannot execute the internals (calculate_order_tax,
-- apply_order_tax_core, order_tax_inputs_hash).
select
  'function_grants' as section,
  has_function_privilege('anon', 'public.list_charge_type_tax_rules()', 'execute') as anon_lctr,
  has_function_privilege('authenticated', 'public.list_charge_type_tax_rules()', 'execute') as auth_lctr,
  has_function_privilege('anon', 'public.upsert_charge_type_rule(text, text, numeric, text, numeric, text, boolean, boolean)', 'execute') as anon_uctr,
  has_function_privilege('authenticated', 'public.upsert_charge_type_rule(text, text, numeric, text, numeric, text, boolean, boolean)', 'execute') as auth_uctr,
  has_function_privilege('anon', 'public.upsert_charge_type_override(text, text, text, numeric, text)', 'execute') as anon_ucto,
  has_function_privilege('authenticated', 'public.upsert_charge_type_override(text, text, text, numeric, text)', 'execute') as auth_ucto,
  has_function_privilege('anon', 'public.list_manual_tax_rates()', 'execute') as anon_lmtr,
  has_function_privilege('authenticated', 'public.list_manual_tax_rates()', 'execute') as auth_lmtr,
  has_function_privilege('anon', 'public.upsert_manual_tax_rate(uuid, text, text, numeric, date, date, text)', 'execute') as anon_umtr,
  has_function_privilege('authenticated', 'public.upsert_manual_tax_rate(uuid, text, text, numeric, date, date, text)', 'execute') as auth_umtr,
  has_function_privilege('anon', 'public.list_delivery_fee_rules()', 'execute') as anon_ldfr,
  has_function_privilege('authenticated', 'public.list_delivery_fee_rules()', 'execute') as auth_ldfr,
  has_function_privilege('anon', 'public.calculate_order_tax(uuid, jsonb, jsonb, boolean, date)', 'execute') as anon_calc,
  has_function_privilege('authenticated', 'public.calculate_order_tax(uuid, jsonb, jsonb, boolean, date)', 'execute') as auth_calc,
  has_function_privilege('anon', 'public.apply_order_tax_core(uuid, jsonb, text, jsonb, date)', 'execute') as anon_core,
  has_function_privilege('authenticated', 'public.apply_order_tax_core(uuid, jsonb, text, jsonb, date)', 'execute') as auth_core,
  has_function_privilege('anon', 'public.order_tax_inputs_hash(uuid, boolean)', 'execute') as anon_hash,
  has_function_privilege('authenticated', 'public.order_tax_inputs_hash(uuid, boolean)', 'execute') as auth_hash,
  has_function_privilege('anon', 'public.journey_tax_view(uuid)', 'execute') as anon_jtv,
  has_function_privilege('authenticated', 'public.journey_tax_view(uuid)', 'execute') as auth_jtv,
  has_function_privilege('anon', 'public.record_tax_override(uuid, numeric, text)', 'execute') as anon_rto,
  has_function_privilege('authenticated', 'public.record_tax_override(uuid, numeric, text)', 'execute') as auth_rto;

-- If the DO block completed and this row returns, every assertion
-- passed; the row itself documents the grant state to eyeball.
rollback;
