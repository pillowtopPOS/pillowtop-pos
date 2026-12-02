-- Tax attestation + fee flag check. This is not a migration.
--
-- Run in a Postgres harness AFTER installing migrations 190-198. It
-- creates throwaway companies, stores, auth.users and employees inside
-- a transaction, runs privilege and behavior assertions, and rolls
-- back so nothing persists. Every assertion raises on failure;
-- completing the DO block means everything passed.
--
-- Covers: the NONE -> provider attestation gate (blocks without a row,
-- allows with one, stays open after switching back to NONE), the
-- grandfather path (a company already on a provider needs no row),
-- per-company isolation, the 10-arg upsert_delivery_fee_rule flag
-- semantics (null keeps, explicit overwrites), and the CO preset's
-- PER_ORDER basis.

begin;

-- ---- privilege check row ----
select
  'privileges' as section,
  has_table_privilege('anon', 'public.company_tax_attestations', 'select') as att_anon_select,
  has_table_privilege('authenticated', 'public.company_tax_attestations', 'select') as att_auth_select,
  has_table_privilege('anon', 'public.company_tax_attestations', 'insert') as att_anon_insert,
  has_table_privilege('authenticated', 'public.company_tax_attestations', 'insert') as att_auth_insert,
  has_table_privilege('authenticated', 'public.company_tax_attestations', 'update') as att_auth_update,
  has_table_privilege('authenticated', 'public.company_tax_attestations', 'delete') as att_auth_delete,
  has_function_privilege('anon', 'public.accept_tax_attestation(text, text)', 'execute') as accept_exec_anon,
  has_function_privilege('authenticated', 'public.accept_tax_attestation(text, text)', 'execute') as accept_exec_auth,
  has_function_privilege('anon', 'public.get_tax_attestation()', 'execute') as get_exec_anon,
  has_function_privilege('authenticated', 'public.get_tax_attestation()', 'execute') as get_exec_auth,
  has_function_privilege(
    'authenticated',
    'public.upsert_delivery_fee_rule(uuid, text, text, text, text, integer, boolean, boolean, boolean, boolean)',
    'execute'
  ) as upsert_rule_exec,
  (
    select count(*)
    from pg_proc
    where proname = 'upsert_delivery_fee_rule'
      and pronamespace = 'public'::regnamespace
  ) as upsert_rule_overloads;
-- Expected: false x6 for table privileges, false/false for anon
-- functions, true x3 for authenticated, overloads 1.

-- ---- fixtures ----
insert into public.companies (name, business_timezone)
values ('__att_test__', 'America/Denver'), ('__att_grand__', 'America/Denver');

do $$
declare
  v_company uuid;
  v_grand uuid;
  v_store uuid;
  v_grand_store uuid;
  v_owner uuid;
  v_sales uuid;
  v_grand_owner uuid;
  v_att jsonb;
  v_err text;
  v_rule uuid;
  v_flag boolean;
  v_basis text;
  v_cnt integer;
begin
  select id into v_company from public.companies where name = '__att_test__';
  select id into v_grand from public.companies where name = '__att_grand__';

  insert into public.stores (company_id, name)
  values (v_company, '__att_store__') returning id into v_store;
  insert into public.stores (company_id, name)
  values (v_grand, '__att_grand_store__') returning id into v_grand_store;

  v_owner := gen_random_uuid();
  v_sales := gen_random_uuid();
  v_grand_owner := gen_random_uuid();
  insert into auth.users (
    id, email, raw_app_meta_data, raw_user_meta_data, created_at
  ) values
    (v_owner, '__att_owner__@example.com', '{}'::jsonb, '{}'::jsonb, now()),
    (v_sales, '__att_sales__@example.com', '{}'::jsonb, '{}'::jsonb, now()),
    (v_grand_owner, '__att_grand__@example.com', '{}'::jsonb, '{}'::jsonb, now());
  -- employees.name is GENERATED from first_name + last_name (010), so
  -- the insert writes first_name directly.
  insert into public.employees (home_store_id, first_name, role, auth_user_id)
  values
    (v_store, '__att_owner_emp__', 'owner', v_owner),
    (v_store, '__att_sales_emp__', 'sales', v_sales),
    (v_grand_store, '__att_grand_emp__', 'owner', v_grand_owner);

  -- The grandfathered company is already on a provider with no
  -- attestation row: the row is seeded directly, not through the
  -- gated RPC.
  insert into public.company_tax_settings (
    company_id, tax_ids, default_provider
  ) values (v_grand, '[]'::jsonb, 'MANUAL');

  -- ---- a. the gate blocks NONE -> MANUAL with no attestation ----
  perform set_config('request.jwt.claim.sub', v_owner::text, true);
  perform set_config(
    'request.jwt.claims',
    json_build_object('sub', v_owner::text)::text,
    true
  );

  begin
    perform public.upsert_company_tax_settings('[]'::jsonb, 'MANUAL', 'CO');
    raise exception 'a: NONE -> MANUAL without attestation must raise';
  exception
    when others then
      v_err := sqlerrm;
  end;
  if v_err not like '%Confirm the tax responsibility statement%' then
    raise exception 'a: wrong error: %', v_err;
  end if;

  -- ---- b. tax.manage is required to accept ----
  perform set_config('request.jwt.claim.sub', v_sales::text, true);
  perform set_config(
    'request.jwt.claims',
    json_build_object('sub', v_sales::text)::text,
    true
  );
  v_err := null;
  begin
    perform public.accept_tax_attestation('2026-12-v1', 'statement text');
    raise exception 'b: sales must not accept an attestation';
  exception
    when others then
      v_err := sqlerrm;
  end;
  if v_err not like '%do not have permission to manage tax settings%' then
    raise exception 'b: wrong error: %', v_err;
  end if;

  -- ---- c. accept writes a company-scoped row; get returns it ----
  perform set_config('request.jwt.claim.sub', v_owner::text, true);
  perform set_config(
    'request.jwt.claims',
    json_build_object('sub', v_owner::text)::text,
    true
  );
  v_att := public.accept_tax_attestation('2026-12-v1', 'I understand PillowTop calculates tax from the rates and rules I configure.');
  if v_att ->> 'statement_version' is distinct from '2026-12-v1'
     or v_att ->> 'company_id' is distinct from v_company::text
     or v_att ->> 'accepted_by_name' is null then
    raise exception 'c: accept payload wrong: %', v_att;
  end if;
  v_att := public.get_tax_attestation();
  if v_att is null
     or v_att ->> 'accepted_by_name' is null
     or v_att ->> 'statement_version' is distinct from '2026-12-v1' then
    raise exception 'c: get_tax_attestation wrong: %', v_att;
  end if;

  -- ---- d. the gate opens once a row exists ----
  perform public.upsert_company_tax_settings('[]'::jsonb, 'MANUAL', 'CO');
  if (select cts.default_provider from public.company_tax_settings cts
      where cts.company_id = v_company) is distinct from 'MANUAL' then
    raise exception 'd: provider did not switch to MANUAL';
  end if;

  -- ---- e. switching back to NONE is never gated ----
  perform public.upsert_company_tax_settings('[]'::jsonb, 'NONE', 'CO');
  if (select cts.default_provider from public.company_tax_settings cts
      where cts.company_id = v_company) is distinct from 'NONE' then
    raise exception 'e: provider did not switch back to NONE';
  end if;

  -- ---- f. the second turn-on reuses the existing attestation ----
  perform public.upsert_company_tax_settings('[]'::jsonb, 'MANUAL', 'CO');
  if (select cts.default_provider from public.company_tax_settings cts
      where cts.company_id = v_company) is distinct from 'MANUAL' then
    raise exception 'f: second turn-on must succeed on the stored row';
  end if;

  -- ---- g. grandfather: already on a provider, no attestation ----
  perform set_config('request.jwt.claim.sub', v_grand_owner::text, true);
  perform set_config(
    'request.jwt.claims',
    json_build_object('sub', v_grand_owner::text)::text,
    true
  );
  -- Their get returns null: the other company's row must not leak.
  if public.get_tax_attestation() is not null then
    raise exception 'g: attestation leaked across companies';
  end if;
  perform public.upsert_company_tax_settings('[]'::jsonb, 'TTR', 'CO');
  if (select cts.default_provider from public.company_tax_settings cts
      where cts.company_id = v_grand) is distinct from 'TTR' then
    raise exception 'g: grandfathered company must keep working';
  end if;

  -- ---- h. upsert_delivery_fee_rule: one overload, flag semantics ----
  if (select count(*) from pg_proc
      where proname = 'upsert_delivery_fee_rule'
        and pronamespace = 'public'::regnamespace) <> 1 then
    raise exception 'h: expected exactly one upsert_delivery_fee_rule overload';
  end if;

  perform set_config('request.jwt.claim.sub', v_owner::text, true);
  perform set_config(
    'request.jwt.claims',
    json_build_object('sub', v_owner::text)::text,
    true
  );

  -- New row with flag true, then a null flag keeps it, then an
  -- explicit false clears it.
  v_rule := public.upsert_delivery_fee_rule(
    null, 'CO_RDF', 'CO', 'Retail Delivery Fee', 'PER_ORDER',
    0, false, false, true, true
  );
  select r.fee_applies_to_exempt_orders into v_flag
  from public.delivery_fee_rules r where r.id = v_rule;
  if v_flag is distinct from true then
    raise exception 'h: insert did not store the flag';
  end if;

  perform public.upsert_delivery_fee_rule(
    v_rule, 'CO_RDF', 'CO', 'Retail Delivery Fee', 'PER_ORDER',
    0, false, false, true, null
  );
  select r.fee_applies_to_exempt_orders into v_flag
  from public.delivery_fee_rules r where r.id = v_rule;
  if v_flag is distinct from true then
    raise exception 'h: null flag must keep the stored value';
  end if;

  perform public.upsert_delivery_fee_rule(
    v_rule, 'CO_RDF', 'CO', 'Retail Delivery Fee', 'PER_ORDER',
    0, false, false, true, false
  );
  select r.fee_applies_to_exempt_orders into v_flag
  from public.delivery_fee_rules r where r.id = v_rule;
  if v_flag is distinct from false then
    raise exception 'h: explicit false must clear the flag';
  end if;

  -- ---- i. CO preset writes PER_ORDER and flag false ----
  perform public.apply_delivery_fee_preset('CO_RDF', true, false);
  select r.basis, r.fee_applies_to_exempt_orders into v_basis, v_flag
  from public.delivery_fee_rules r
  where r.company_id = v_company and r.preset_key = 'CO_RDF';
  if v_basis is distinct from 'PER_ORDER' then
    raise exception 'i: CO preset must write basis PER_ORDER, got %', v_basis;
  end if;
  if v_flag is distinct from false then
    raise exception 'i: CO preset flag must default false';
  end if;
end;
$$;

rollback;
