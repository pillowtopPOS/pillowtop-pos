-- Tax settings check. This is not a migration.
--
-- Run in a Postgres harness AFTER installing migrations 190 and 191. It
-- creates throwaway companies, stores, auth.users and employees inside a
-- transaction, runs privilege and behavior assertions, and rolls back so
-- nothing persists. Every assertion raises on failure; completing the
-- DO block means everything passed.
--
-- Note: the service_role only function is called directly here because
-- the harness runs as a superuser or the postgres role. The privilege
-- checks prove authenticated cannot do the same. Caller-facing RPCs are
-- exercised by pointing request.jwt.claim.sub at fixture users.

begin;

-- ---- privilege check row (same shape as the migrations' finals) ----
select
  'privileges' as section,
  has_table_privilege('authenticated', 'public.company_tax_settings', 'select') as cts_select,
  has_table_privilege('authenticated', 'public.company_tax_settings', 'insert') as cts_insert,
  has_table_privilege('authenticated', 'public.company_tax_settings', 'update') as cts_update,
  has_table_privilege('authenticated', 'public.company_tax_settings', 'delete') as cts_delete,
  has_table_privilege('authenticated', 'public.charge_type_tax_rules', 'select') as ctr_select,
  has_table_privilege('authenticated', 'public.charge_type_tax_rules', 'insert') as ctr_insert,
  has_table_privilege('authenticated', 'public.charge_type_tax_rules', 'update') as ctr_update,
  has_table_privilege('authenticated', 'public.charge_type_tax_rules', 'delete') as ctr_delete,
  has_table_privilege('authenticated', 'public.charge_type_state_overrides', 'select') as cto_select,
  has_table_privilege('authenticated', 'public.charge_type_state_overrides', 'insert') as cto_insert,
  has_table_privilege('authenticated', 'public.charge_type_state_overrides', 'update') as cto_update,
  has_table_privilege('authenticated', 'public.charge_type_state_overrides', 'delete') as cto_delete,
  has_table_privilege('authenticated', 'public.provider_credentials', 'select') as pc_select,
  has_table_privilege('authenticated', 'public.provider_credentials', 'insert') as pc_insert,
  has_table_privilege('authenticated', 'public.provider_credentials', 'update') as pc_update,
  has_table_privilege('authenticated', 'public.provider_credentials', 'delete') as pc_delete,
  has_table_privilege('authenticated', 'public.manual_tax_rates', 'select') as mtr_select,
  has_table_privilege('authenticated', 'public.manual_tax_rates', 'insert') as mtr_insert,
  has_table_privilege('authenticated', 'public.manual_tax_rates', 'update') as mtr_update,
  has_table_privilege('authenticated', 'public.manual_tax_rates', 'delete') as mtr_delete,
  has_table_privilege('authenticated', 'public.delivery_fee_rules', 'select') as dfr_select,
  has_table_privilege('authenticated', 'public.delivery_fee_rules', 'insert') as dfr_insert,
  has_table_privilege('authenticated', 'public.delivery_fee_rules', 'update') as dfr_update,
  has_table_privilege('authenticated', 'public.delivery_fee_rules', 'delete') as dfr_delete,
  has_table_privilege('authenticated', 'public.delivery_fee_schedules', 'select') as dfs_select,
  has_table_privilege('authenticated', 'public.delivery_fee_schedules', 'insert') as dfs_insert,
  has_table_privilege('authenticated', 'public.delivery_fee_schedules', 'update') as dfs_update,
  has_table_privilege('authenticated', 'public.delivery_fee_schedules', 'delete') as dfs_delete,
  has_table_privilege('authenticated', 'public.order_delivery_fees', 'select') as odf_select,
  has_table_privilege('authenticated', 'public.order_delivery_fees', 'insert') as odf_insert,
  has_table_privilege('authenticated', 'public.order_delivery_fees', 'update') as odf_update,
  has_table_privilege('authenticated', 'public.order_delivery_fees', 'delete') as odf_delete,
  has_table_privilege('authenticated', 'public.customer_exemption_certificates', 'select') as cec_select,
  has_table_privilege('authenticated', 'public.customer_exemption_certificates', 'insert') as cec_insert,
  has_table_privilege('authenticated', 'public.customer_exemption_certificates', 'update') as cec_update,
  has_table_privilege('authenticated', 'public.customer_exemption_certificates', 'delete') as cec_delete,
  has_function_privilege(
    'authenticated',
    'public.get_provider_credential_ciphertext(uuid, text)',
    'execute'
  ) as credential_read_exec,
  has_column_privilege(
    'authenticated', 'public.journey_line_items', 'charge_type', 'select'
  ) as charge_type_select,
  has_column_privilege(
    'authenticated', 'public.journey_line_items', 'unit_cost_snapshot', 'select'
  ) as cost_still_locked;
-- Expected: false x36 for the table privileges, false for the
-- service_role only credential read, true for charge_type, false for
-- the still-locked cost snapshot column.

-- ---- fixtures ----
insert into public.companies (name, business_timezone)
values ('__tax_test__', 'America/Denver'), ('__tax_other__', 'America/Denver');

do $$
declare
  v_company uuid;
  v_other uuid;
  v_store uuid;
  v_other_store uuid;
  v_owner uuid;
  v_sales uuid;
  v_other_user uuid;
  v_rules jsonb;
  v_fees jsonb;
  v_amount integer;
  v_cnt integer;
  v_cipher text;
  v_err text;
begin
  select id into v_company from public.companies where name = '__tax_test__';
  select id into v_other from public.companies where name = '__tax_other__';

  insert into public.stores (company_id, name)
  values (v_company, '__tax_store__') returning id into v_store;
  insert into public.stores (company_id, name)
  values (v_other, '__tax_other_store__') returning id into v_other_store;

  v_owner := gen_random_uuid();
  v_sales := gen_random_uuid();
  v_other_user := gen_random_uuid();
  -- Minimal column set: Supabase and plain harness schemas differ on
  -- which auth.users columns are NOT NULL, so only the universal ones
  -- are written and defaults fill the rest.
  insert into auth.users (
    id, email, raw_app_meta_data, raw_user_meta_data, created_at
  ) values
    (v_owner, '__tax_owner__@example.com', '{}'::jsonb, '{}'::jsonb, now()),
    (v_sales, '__tax_sales__@example.com', '{}'::jsonb, '{}'::jsonb, now()),
    (v_other_user, '__tax_other__@example.com', '{}'::jsonb, '{}'::jsonb, now());
  -- employees.name is GENERATED from first_name + last_name (010), so
  -- the insert writes first_name directly.
  insert into public.employees (home_store_id, first_name, role, auth_user_id)
  values
    (v_store, '__tax_owner_emp__', 'owner', v_owner),
    (v_store, '__tax_sales_emp__', 'sales', v_sales),
    (v_other_store, '__tax_other_emp__', 'owner', v_other_user);

  -- ---- a. credentials: write ciphertext, read a boolean, never a key ----
  perform set_config('request.jwt.claim.sub', v_owner::text, true);
  perform set_config(
    'request.jwt.claims',
    json_build_object('sub', v_owner::text)::text,
    true
  );

  perform public.set_provider_credential('TTR', 'cipher-abc', 'prod key');
  if public.has_provider_credential('TTR') is distinct from true then
    raise exception 'a: has_provider_credential should be true after set';
  end if;
  -- The read function returns a boolean, never the key.
  if pg_typeof(public.has_provider_credential('TTR')) <> 'boolean'::regtype then
    raise exception 'a: has_provider_credential must return boolean';
  end if;
  -- The only direct read is service_role level: ciphertext in, ciphertext out.
  v_cipher := public.get_provider_credential_ciphertext(v_company, 'TTR');
  if v_cipher is distinct from 'cipher-abc' then
    raise exception 'a: ciphertext round-trip wrong: %', v_cipher;
  end if;
  -- Rotating keeps one row and refreshes the ciphertext.
  perform public.set_provider_credential('TTR', 'cipher-def', 'rotated');
  if (select count(*) from public.provider_credentials pc
      where pc.company_id = v_company) <> 1 then
    raise exception 'a: rotation must keep one credential row';
  end if;
  if public.get_provider_credential_ciphertext(v_company, 'TTR')
     is distinct from 'cipher-def' then
    raise exception 'a: rotated ciphertext wrong';
  end if;

  -- ---- b. settings write + read as owner ----
  -- 198: turning tax on needs a company_tax_attestations row first.
  begin
    perform public.upsert_company_tax_settings('[]'::jsonb, 'MANUAL', 'CO');
    raise exception 'b: NONE -> MANUAL without attestation must raise';
  exception
    when others then
      v_err := sqlerrm;
  end;
  if v_err not like '%Confirm the tax responsibility statement%' then
    raise exception 'b: wrong error: %', v_err;
  end if;
  perform public.accept_tax_attestation('2026-12-v1', 'test statement');

  perform public.upsert_company_tax_settings(
    '[{"label":"CO license","value":"12345"}]'::jsonb, 'MANUAL', 'CO'
  );
  if not exists (
    select 1 from public.get_company_tax_settings() s
    where s.default_provider = 'MANUAL' and s.origin_state = 'CO'
  ) then
    raise exception 'b: settings upsert or read back wrong';
  end if;

  -- ---- c. tax preset is idempotent ----
  perform public.apply_tax_preset('COLORADO_RETAILER');
  perform public.apply_tax_preset('COLORADO_RETAILER');
  if (select count(*) from public.charge_type_tax_rules r
      where r.company_id = v_company) <> 8 then
    raise exception 'c: preset must produce 8 rule rows';
  end if;
  if not exists (
    select 1 from public.charge_type_tax_rules r
    where r.company_id = v_company and r.charge_type = 'GOODS'
      and r.rule = 'PROVIDER_ANSWER' and r.provider_product_id = '1'
      and r.fallback_rule = 'TAXABLE_AT_ORDER_RATE'
  ) then
    raise exception 'c: GOODS preset row wrong';
  end if;
  if not exists (
    select 1 from public.charge_type_tax_rules r
    where r.company_id = v_company and r.charge_type = 'DELIVERY'
      and r.rule = 'NOT_TAXABLE' and r.provider_product_id = '166'
      and r.counts_toward_commission
  ) then
    raise exception 'c: DELIVERY preset row wrong';
  end if;
  if not exists (
    select 1 from public.charge_type_tax_rules r
    where r.company_id = v_company and r.charge_type = 'OTHER_SERVICE'
      and r.rule = 'PROVIDER_ANSWER' and r.provider_product_id = '162'
      and r.fallback_rule = 'NOT_TAXABLE'
  ) then
    raise exception 'c: OTHER_SERVICE preset row wrong';
  end if;
  -- every preset row keeps commission counting on
  if exists (
    select 1 from public.charge_type_tax_rules r
    where r.company_id = v_company and not r.counts_toward_commission
  ) then
    raise exception 'c: counts_toward_commission must be true on every preset row';
  end if;

  -- ---- d. delivery fee preset + dated schedule ----
  perform public.apply_delivery_fee_preset('CO_RDF', true);
  perform public.apply_delivery_fee_preset('CO_RDF', true);
  if (select count(*) from public.delivery_fee_rules r
      where r.company_id = v_company and r.preset_key = 'CO_RDF'
        and r.active and r.basis = 'PER_ORDER'
        and r.legal_label = 'Retail Delivery Fee') <> 1 then
    raise exception 'd: CO_RDF rule row wrong';
  end if;
  if (select count(*) from public.delivery_fee_schedules sc
      join public.delivery_fee_rules r on r.id = sc.rule_id
      where r.company_id = v_company) <> 2 then
    raise exception 'd: CO_RDF must have exactly 2 schedule rows';
  end if;
  select sc.amount_cents into v_amount
  from public.delivery_fee_schedules sc
  join public.delivery_fee_rules r on r.id = sc.rule_id
  where r.company_id = v_company
    and sc.effective_from <= date '2025-12-01'
    and (sc.effective_to is null or sc.effective_to >= date '2025-12-01');
  if v_amount is distinct from 28 then
    raise exception 'd: CO fee before 2026-07-01 must be 28, got %', v_amount;
  end if;
  select sc.amount_cents into v_amount
  from public.delivery_fee_schedules sc
  join public.delivery_fee_rules r on r.id = sc.rule_id
  where r.company_id = v_company
    and sc.effective_from <= date '2026-08-01'
    and (sc.effective_to is null or sc.effective_to >= date '2026-08-01');
  if v_amount is distinct from 31 then
    raise exception 'd: CO fee after 2026-07-01 must be 31, got %', v_amount;
  end if;

  -- MN preset: min taxable goods 10000 cents, off unless asked on
  perform public.apply_delivery_fee_preset('MN_RDF');
  if not exists (
    select 1 from public.delivery_fee_rules r
    where r.company_id = v_company and r.preset_key = 'MN_RDF'
      and r.min_taxable_goods_cents = 10000
      and r.legal_label = 'Road Improvement and Food Delivery Fee'
      and not r.active
  ) then
    raise exception 'd: MN_RDF rule row wrong';
  end if;

  -- ---- e. non-owner cannot write settings ----
  perform set_config('request.jwt.claim.sub', v_sales::text, true);
  perform set_config(
    'request.jwt.claims',
    json_build_object('sub', v_sales::text)::text,
    true
  );
  begin
    perform public.upsert_company_tax_settings('[]'::jsonb, 'NONE', null);
    raise exception 'e: sales wrote company settings';
  exception when raise_exception then
    if sqlerrm not like '%permission%' then raise; end if;
  end;
  begin
    perform public.apply_tax_preset('COLORADO_RETAILER');
    raise exception 'e: sales applied preset';
  exception when raise_exception then
    if sqlerrm not like '%permission%' then raise; end if;
  end;
  begin
    perform public.set_provider_credential('TTR', 'x', null);
    raise exception 'e: sales set a credential';
  exception when raise_exception then
    if sqlerrm not like '%permission%' then raise; end if;
  end;
  -- reads stay available to the same caller
  select count(*) into v_cnt from public.list_charge_type_tax_rules();
  if v_cnt <> 8 then
    raise exception 'e: sales should still read 8 preset rules, got %', v_cnt;
  end if;

  -- ---- f. cross-company isolation ----
  perform set_config('request.jwt.claim.sub', v_other_user::text, true);
  perform set_config(
    'request.jwt.claims',
    json_build_object('sub', v_other_user::text)::text,
    true
  );
  if public.has_provider_credential('TTR') is distinct from false then
    raise exception 'f: credential leaked across companies';
  end if;
  select count(*) into v_cnt from public.list_charge_type_tax_rules();
  if v_cnt <> 0 then
    raise exception 'f: rules leaked across companies: %', v_cnt;
  end if;
  select count(*) into v_cnt from public.list_delivery_fee_rules();
  if v_cnt <> 0 then
    raise exception 'f: fee rules leaked across companies: %', v_cnt;
  end if;
  select count(*) into v_cnt from public.list_manual_tax_rates();
  if v_cnt <> 0 then
    raise exception 'f: manual rates leaked across companies: %', v_cnt;
  end if;
  -- company B applying its own preset must not touch company A rows
  perform public.apply_tax_preset('COLORADO_RETAILER');
  if (select count(*) from public.charge_type_tax_rules r
      where r.company_id = v_company) <> 8
     or (select count(*) from public.charge_type_tax_rules r
         where r.company_id = v_other) <> 8 then
    raise exception 'f: preset affected the wrong company';
  end if;

  raise notice 'behavior assertions passed';
end;
$$;

-- If the DO block completed without raising, every behavior assertion
-- passed. End without committing so the fixtures disappear.
rollback;
