-- ============================================================================
-- 198: editable exempt-order fee flag + tax turn-on attestation
--
-- Part 1: upsert_delivery_fee_rule gains p_fee_applies_to_exempt_orders
--   (null = keep the stored value). The old 9-arg overload is dropped so
--   exactly one signature remains; PostgREST callers pass ten args. The
--   CO_RDF preset now writes basis PER_ORDER - the retail delivery fee is
--   per retail delivery, not per stop (Colorado DOR). Existing rows keep
--   their stored values until a company re-applies the preset or edits
--   the rule; this migration rewrites none of them.
--
-- Part 2: company_tax_attestations records every acceptance of the tax
--   responsibility statement (history kept, one row per acceptance).
--   upsert_company_tax_settings now refuses a NONE -> provider flip
--   until the company has one attestation row. Switching to NONE is
--   never gated; a company already on a provider keeps working without
--   a row (the gate only fires when the current provider is NONE or the
--   row does not exist).
-- ============================================================================

-- ----------------------------------------------------------------------------
-- 1. upsert_delivery_fee_rule: drop the 9-arg, create the 10-arg.
-- ----------------------------------------------------------------------------

drop function if exists public.upsert_delivery_fee_rule(
  uuid, text, text, text, text, integer, boolean, boolean, boolean
);
drop function if exists public.upsert_delivery_fee_rule(
  uuid, text, text, text, text, integer, boolean, boolean, boolean, boolean
);

create function public.upsert_delivery_fee_rule(
  p_id uuid,
  p_preset_key text,
  p_state text,
  p_legal_label text,
  p_basis text,
  p_min_taxable_goods_cents integer,
  p_fee_taxable boolean,
  p_absorbed boolean,
  p_active boolean,
  p_fee_applies_to_exempt_orders boolean default null
)
returns uuid
language plpgsql
security definer
set search_path = public
as $$
declare
  v_company_id uuid;
  v_id uuid;
begin
  if not public.has_permission('tax.manage') then
    raise exception 'You do not have permission to manage tax settings';
  end if;
  if p_state is null or btrim(p_state) = '' then
    raise exception 'state is required';
  end if;
  if p_legal_label is null or btrim(p_legal_label) = '' then
    raise exception 'legal_label is required';
  end if;
  if p_basis not in ('PER_STOP', 'PER_ORDER') then
    raise exception 'invalid basis';
  end if;
  if coalesce(p_min_taxable_goods_cents, 0) < 0 then
    raise exception 'min_taxable_goods_cents cannot be negative';
  end if;

  select s.company_id into v_company_id
  from public.employees e
  join public.stores s on s.id = e.home_store_id
  where e.auth_user_id = auth.uid()
    and e.is_active;
  if v_company_id is null then
    raise exception 'no company for caller';
  end if;

  if p_id is null then
    insert into public.delivery_fee_rules (
      company_id, preset_key, state, legal_label, basis,
      min_taxable_goods_cents, fee_taxable, absorbed, active,
      fee_applies_to_exempt_orders, created_by
    )
    select v_company_id, nullif(btrim(p_preset_key), ''),
           upper(btrim(p_state)), btrim(p_legal_label), p_basis,
           coalesce(p_min_taxable_goods_cents, 0), coalesce(p_fee_taxable, false),
           coalesce(p_absorbed, false), coalesce(p_active, false),
           coalesce(p_fee_applies_to_exempt_orders, false), e.id
    from public.employees e
    where e.auth_user_id = auth.uid() and e.is_active
    returning id into v_id;
  else
    update public.delivery_fee_rules r set
      preset_key = nullif(btrim(p_preset_key), ''),
      state = upper(btrim(p_state)),
      legal_label = btrim(p_legal_label),
      basis = p_basis,
      min_taxable_goods_cents = coalesce(p_min_taxable_goods_cents, 0),
      fee_taxable = coalesce(p_fee_taxable, false),
      absorbed = coalesce(p_absorbed, false),
      active = coalesce(p_active, false),
      fee_applies_to_exempt_orders =
        coalesce(p_fee_applies_to_exempt_orders, r.fee_applies_to_exempt_orders),
      updated_at = now()
    where r.id = p_id
      and r.company_id = v_company_id
    returning r.id into v_id;
    if v_id is null then
      raise exception 'fee rule not found';
    end if;
  end if;
  return v_id;
end;
$$;

revoke execute on function public.upsert_delivery_fee_rule(
  uuid, text, text, text, text, integer, boolean, boolean, boolean, boolean
) from public, anon;
grant execute on function public.upsert_delivery_fee_rule(
  uuid, text, text, text, text, integer, boolean, boolean, boolean, boolean
) to authenticated;

-- ----------------------------------------------------------------------------
-- 2. CO_RDF preset: basis PER_ORDER (per retail delivery). Verbatim body
--    from 193:1971 except the one v_basis line; the 2-arg wrapper (193:2066)
--    delegates and needs no change.
-- ----------------------------------------------------------------------------

create or replace function public.apply_delivery_fee_preset(
  p_preset text,
  p_active boolean,
  p_fee_applies_to_exempt_orders boolean
)
returns uuid
language plpgsql
security definer
set search_path = public
as $$
declare
  v_company_id uuid;
  v_rule_id uuid;
  v_state text;
  v_label text;
  v_basis text;
  v_min integer;
begin
  if not public.has_permission('tax.manage') then
    raise exception 'You do not have permission to manage tax settings';
  end if;
  if p_preset = 'CO_RDF' then
    v_state := 'CO';
    v_label := 'Retail Delivery Fee';
    v_basis := 'PER_ORDER';
    v_min := 0;
  elsif p_preset = 'MN_RDF' then
    v_state := 'MN';
    v_label := 'Road Improvement and Food Delivery Fee';
    v_basis := 'PER_STOP';
    v_min := 10000;
  else
    raise exception 'unknown preset';
  end if;

  select s.company_id into v_company_id
  from public.employees e
  join public.stores s on s.id = e.home_store_id
  where e.auth_user_id = auth.uid()
    and e.is_active;
  if v_company_id is null then
    raise exception 'no company for caller';
  end if;

  insert into public.delivery_fee_rules (
    company_id, preset_key, state, legal_label, basis,
    min_taxable_goods_cents, fee_taxable, absorbed, active,
    fee_applies_to_exempt_orders, created_by
  )
  select v_company_id, p_preset, v_state, v_label, v_basis, v_min,
         false, false, coalesce(p_active, false),
         coalesce(p_fee_applies_to_exempt_orders, false), e.id
  from public.employees e
  where e.auth_user_id = auth.uid() and e.is_active
  on conflict (company_id, preset_key) where preset_key is not null
  do update set
    state = excluded.state,
    legal_label = excluded.legal_label,
    basis = excluded.basis,
    min_taxable_goods_cents = excluded.min_taxable_goods_cents,
    fee_applies_to_exempt_orders = excluded.fee_applies_to_exempt_orders,
    active = excluded.active,
    updated_at = now()
  returning id into v_rule_id;

  if p_preset = 'CO_RDF' then
    insert into public.delivery_fee_schedules (
      rule_id, amount_cents, effective_from, effective_to
    ) values
      (v_rule_id, 28, date '2025-07-01', date '2026-06-30'),
      (v_rule_id, 31, date '2026-07-01', null)
    on conflict (rule_id, effective_from) do update set
      amount_cents = excluded.amount_cents,
      effective_to = excluded.effective_to;
  elsif p_preset = 'MN_RDF' then
    insert into public.delivery_fee_schedules (
      rule_id, amount_cents, effective_from, effective_to
    ) values
      (v_rule_id, 50, date '2024-07-01', null)
    on conflict (rule_id, effective_from) do update set
      amount_cents = excluded.amount_cents,
      effective_to = excluded.effective_to;
  end if;

  return v_rule_id;
end;
$$;

revoke execute on function public.apply_delivery_fee_preset(text, boolean, boolean)
  from public, anon;
grant execute on function public.apply_delivery_fee_preset(text, boolean, boolean)
  to authenticated;

-- ----------------------------------------------------------------------------
-- 3. company_tax_attestations: one row per acceptance, history kept.
--    Zero RLS policies - the only read/write paths are the definer RPCs
--    below (order_tax_refunds privilege pattern).
-- ----------------------------------------------------------------------------

create table if not exists public.company_tax_attestations (
  id                      uuid primary key default gen_random_uuid(),
  company_id              uuid not null references public.companies (id) on delete cascade,
  accepted_by_employee_id uuid references public.employees (id),
  accepted_at             timestamptz not null default now(),
  statement_version       text not null,
  statement_text          text not null
);

comment on table public.company_tax_attestations is
  'Acceptances of the tax responsibility statement. Required once before a company can switch default_provider off NONE (198). History is kept - every acceptance appends a row.';

alter table public.company_tax_attestations enable row level security;
revoke all on public.company_tax_attestations from anon, public, authenticated;

create index if not exists company_tax_attestations_company_idx
  on public.company_tax_attestations (company_id);

-- ----------------------------------------------------------------------------
-- 4. accept_tax_attestation / get_tax_attestation
-- ----------------------------------------------------------------------------

create or replace function public.accept_tax_attestation(
  p_statement_version text,
  p_statement_text text
)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_company_id uuid;
  v_emp uuid;
  v_name text;
  v_row public.company_tax_attestations%rowtype;
begin
  if not public.has_permission('tax.manage') then
    raise exception 'You do not have permission to manage tax settings';
  end if;
  if p_statement_version is null or btrim(p_statement_version) = '' then
    raise exception 'statement_version is required';
  end if;
  if p_statement_text is null or btrim(p_statement_text) = '' then
    raise exception 'statement_text is required';
  end if;

  select s.company_id, e.id, e.name
    into v_company_id, v_emp, v_name
  from public.employees e
  join public.stores s on s.id = e.home_store_id
  where e.auth_user_id = auth.uid()
    and e.is_active;
  if v_company_id is null then
    raise exception 'no company for caller';
  end if;

  insert into public.company_tax_attestations (
    company_id, accepted_by_employee_id, statement_version, statement_text
  ) values (
    v_company_id, v_emp, btrim(p_statement_version), p_statement_text
  ) returning * into v_row;

  return jsonb_build_object(
    'id', v_row.id,
    'company_id', v_row.company_id,
    'accepted_by_employee_id', v_row.accepted_by_employee_id,
    'accepted_by_name', v_name,
    'accepted_at', v_row.accepted_at,
    'statement_version', v_row.statement_version,
    'statement_text', v_row.statement_text
  );
end;
$$;

revoke execute on function public.accept_tax_attestation(text, text)
  from public, anon;
grant execute on function public.accept_tax_attestation(text, text)
  to authenticated;

create or replace function public.get_tax_attestation()
returns jsonb
language plpgsql
stable
security definer
set search_path = public
as $$
declare
  v_company_id uuid;
  v_row public.company_tax_attestations%rowtype;
  v_name text;
begin
  if not public.has_permission('tax.manage') then
    raise exception 'You do not have permission to manage tax settings';
  end if;

  select s.company_id into v_company_id
  from public.employees e
  join public.stores s on s.id = e.home_store_id
  where e.auth_user_id = auth.uid()
    and e.is_active;
  if v_company_id is null then
    return null;
  end if;

  select a.* into v_row
  from public.company_tax_attestations a
  where a.company_id = v_company_id
  order by a.accepted_at desc, a.id desc
  limit 1;
  if not found then
    return null;
  end if;

  select e.name into v_name
  from public.employees e
  where e.id = v_row.accepted_by_employee_id;

  return jsonb_build_object(
    'id', v_row.id,
    'company_id', v_row.company_id,
    'accepted_by_employee_id', v_row.accepted_by_employee_id,
    'accepted_by_name', v_name,
    'accepted_at', v_row.accepted_at,
    'statement_version', v_row.statement_version,
    'statement_text', v_row.statement_text
  );
end;
$$;

revoke execute on function public.get_tax_attestation()
  from public, anon;
grant execute on function public.get_tax_attestation()
  to authenticated;

-- ----------------------------------------------------------------------------
-- 5. upsert_company_tax_settings: NONE -> provider requires one
--    attestation row. Body verbatim from 190:533 plus the gate block.
-- ----------------------------------------------------------------------------

create or replace function public.upsert_company_tax_settings(
  p_tax_ids jsonb,
  p_default_provider text,
  p_origin_state text
)
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  v_company_id uuid;
  v_current_provider text;
begin
  if not public.has_permission('tax.manage') then
    raise exception 'You do not have permission to manage tax settings';
  end if;
  if p_default_provider not in ('MANUAL', 'TTR', 'NONE') then
    raise exception 'invalid default_provider';
  end if;

  select s.company_id into v_company_id
  from public.employees e
  join public.stores s on s.id = e.home_store_id
  where e.auth_user_id = auth.uid()
    and e.is_active;
  if v_company_id is null then
    raise exception 'no company for caller';
  end if;

  -- 198: turning tax on needs the responsibility statement confirmed
  -- once. Switching to NONE is free, and a company already on a
  -- provider is grandfathered until it goes back to NONE.
  select cts.default_provider into v_current_provider
  from public.company_tax_settings cts
  where cts.company_id = v_company_id;
  if p_default_provider <> 'NONE'
     and coalesce(v_current_provider, 'NONE') = 'NONE'
     and not exists (
       select 1
       from public.company_tax_attestations a
       where a.company_id = v_company_id
     ) then
    raise exception 'Confirm the tax responsibility statement before turning tax on.';
  end if;

  insert into public.company_tax_settings (
    company_id, tax_ids, default_provider, origin_state
  ) values (
    v_company_id, coalesce(p_tax_ids, '[]'::jsonb), p_default_provider,
    nullif(btrim(p_origin_state), '')
  )
  on conflict (company_id) do update set
    tax_ids = excluded.tax_ids,
    default_provider = excluded.default_provider,
    origin_state = excluded.origin_state,
    updated_at = now();
end;
$$;

revoke execute on function public.upsert_company_tax_settings(jsonb, text, text)
  from public, anon;
grant execute on function public.upsert_company_tax_settings(jsonb, text, text)
  to authenticated;

-- ----------------------------------------------------------------------------
-- 6. apply_order_tax_core: void rows of the other basis on a basis
--    change. The 195 definition verbatim, plus one block inside the
--    fee-rule loop: PER_ORDER voids active rows that still carry a
--    delivery_stop_id; PER_STOP voids the order-level row. Without it
--    a PER_STOP -> PER_ORDER switch leaves the old per-stop rows live
--    and the customer is charged both. The exempt branch runs first so
--    ORDER_EXEMPT stays the reason on exempt orders. Only rows for the
--    rule being applied are touched; frozen snapshots return early and
--    never reach this code.
-- ----------------------------------------------------------------------------

create or replace function public.apply_order_tax_core(
  p_journey_id uuid,
  p_groups jsonb,
  p_provider text,
  p_raw jsonb,
  p_as_of date
)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_inputs jsonb;
  v_company uuid;
  v_snap record;
  v_exempt boolean;
  v_groups jsonb;
  v_calc jsonb;
  v_status text;
  v_hash text;
  v_total integer;
  v_goods_total numeric;
  v_delivery boolean;
  v_ship_state text;
  v_rule record;
  v_amount integer;
  v_eligible boolean;
  v_fee record;
  v_stop record;
  v_successor uuid;
  v_group_row record;
  v_tl jsonb;
  v_tax_lines jsonb;
  v_taxable_base numeric;
begin
  v_inputs := public.order_tax_inputs(p_journey_id);
  if v_inputs is null then
    raise exception 'journey not found';
  end if;
  v_company := (v_inputs ->> 'company_id')::uuid;

  select * into v_snap
  from public.order_tax_snapshots s
  where s.journey_id = p_journey_id;

  if v_snap.frozen_at is not null then
    return jsonb_build_object(
      'journey_id', p_journey_id,
      'frozen', true,
      'status', v_snap.status,
      'tax_total_cents', v_snap.tax_total_cents
    );
  end if;

  -- m194: a journey already past Quoted without a snapshot gets nothing
  -- computed after the fact. Sold and every later state count as
  -- already sold; the freeze helper only ever works on a snapshot that
  -- existed before the sale.
  if v_snap.journey_id is null and exists (
    select 1
    from public.sleep_journeys j
    where j.id = p_journey_id
      and j.current_state::text in (
        'Sold', 'Waiting for Inventory', 'Ready to Schedule',
        'Scheduled', 'Sleep Trial', 'Completed'
      )
  ) then
    return jsonb_build_object(
      'journey_id', p_journey_id,
      'status', 'SOLD_NO_SNAPSHOT',
      'tax_total_cents', 0
    );
  end if;

  v_exempt := coalesce(v_snap.exempt, false);

  -- Merge derived address groups with the supplied provider results by
  -- group key; a group with no provider result records the failure.
  select coalesce(jsonb_agg(jsonb_build_object(
           'group', gm ->> 'group',
           'state', gm ->> 'state',
           'results', coalesce(pg.g -> 'results', '[]'::jsonb),
           'error', coalesce(
             pg.g ->> 'error',
             case when gm ->> 'state' is null then 'NO_ADDRESS'
                  when pg.g is null then 'NO_PROVIDER_RESULT'
                  else null end
           )
         ) order by gm ->> 'group'), '[]'::jsonb)
    into v_groups
  from jsonb_array_elements(v_inputs -> 'groups') gm
  left join lateral (
    select g
    from jsonb_array_elements(coalesce(p_groups, '[]'::jsonb)) g
    where g ->> 'group' = gm ->> 'group'
    limit 1
  ) pg on true;

  v_calc := public.calculate_order_tax(
    v_company, v_inputs -> 'lines', v_groups, v_exempt, p_as_of
  );

  v_status := v_calc ->> 'status';
  v_total := (v_calc ->> 'tax_total_cents')::integer;

  -- A manual override replaces the computation with a single MANUAL
  -- jurisdiction at the recorded rate over the full taxable base
  -- (net GOODS plus every charge type whose rule is not NOT_TAXABLE).
  if v_snap.manual_override ->> 'rate_bp' is not null then
    v_tax_lines := '[]'::jsonb;
    v_total := 0;
    for v_group_row in
      select value from jsonb_array_elements(v_groups)
    loop
      select coalesce(sum((l ->> 'quantity')::numeric
                          * (l ->> 'unit_price_cents')::numeric), 0)
        into v_taxable_base
      from jsonb_array_elements(v_inputs -> 'lines') l
      where l ->> 'address_group' = v_group_row.value ->> 'group';
      v_taxable_base := greatest(v_taxable_base, 0);
      v_tl := jsonb_build_object(
        'address_group', v_group_row.value ->> 'group',
        'jurisdiction_type', 'MANUAL',
        'jurisdiction_name', 'MANUAL',
        'jurisdiction_code', '',
        'charge_type', null,
        'taxable_cents', v_taxable_base::integer,
        'rate_bp', (v_snap.manual_override ->> 'rate_bp')::numeric,
        'tax_cents', case when v_exempt then 0 else floor(
          v_taxable_base * (v_snap.manual_override ->> 'rate_bp')::numeric
          / 10000 + 0.5)::integer end,
        'answer', 'taxable'
      );
      v_tax_lines := v_tax_lines || jsonb_build_array(v_tl);
      v_total := v_total + (v_tl ->> 'tax_cents')::integer;
    end loop;
    v_calc := jsonb_set(v_calc, '{tax_lines}', v_tax_lines);
    v_calc := jsonb_set(v_calc, '{line_tax}', '[]'::jsonb);
    v_calc := jsonb_set(v_calc, '{tax_total_cents}', to_jsonb(v_total));
    v_status := 'MANUAL';
  elsif v_status <> 'NO_ADDRESS' and v_status <> 'EXEMPT'
        and (
          not exists (
            select 1 from public.charge_type_tax_rules r
            where r.company_id = v_company
              and r.charge_type = 'GOODS' and r.enabled
          )
          or (
            p_provider = 'MANUAL'
            and exists (
              select 1
              from jsonb_array_elements(v_groups) g
              where g ->> 'state' is not null
                and not exists (
                  select 1 from public.manual_tax_rates m
                  where m.company_id = v_company
                    and m.region = upper(g ->> 'state')
                    and m.effective_from <= p_as_of
                    and (m.effective_to is null
                         or m.effective_to >= p_as_of)
                )
            )
          )
        ) then
    -- No GOODS rule configured, or the manual provider found no rate
    -- rows for a group's state: never a silent OK.
    v_status := 'NOT_CONFIGURED';
  elsif p_provider = 'MANUAL' and v_status = 'OK' then
    v_status := 'MANUAL';
  end if;

  -- Persist: snapshot upsert, then replace detail rows.
  insert into public.order_tax_snapshots (
    journey_id, company_id, provider, status, inputs_hash,
    address_groups, raw_response, rule_resolution, exempt,
    tax_total_cents, computed_at
  ) values (
    p_journey_id, v_company, p_provider, v_status, null,
    v_inputs -> 'groups', p_raw, v_calc -> 'rule_resolution', v_exempt,
    v_total, now()
  )
  on conflict (journey_id) do update set
    provider = excluded.provider,
    status = excluded.status,
    address_groups = excluded.address_groups,
    raw_response = excluded.raw_response,
    rule_resolution = excluded.rule_resolution,
    exempt = excluded.exempt,
    tax_total_cents = excluded.tax_total_cents,
    computed_at = excluded.computed_at;

  delete from public.order_tax_lines o where o.journey_id = p_journey_id;
  insert into public.order_tax_lines (
    journey_id, company_id, address_group, jurisdiction_type,
    jurisdiction_name, jurisdiction_code, charge_type, taxable_cents,
    rate_bp, tax_cents, answer
  )
  select p_journey_id, v_company,
         t ->> 'address_group', t ->> 'jurisdiction_type',
         t ->> 'jurisdiction_name', t ->> 'jurisdiction_code',
         t ->> 'charge_type', (t ->> 'taxable_cents')::integer,
         (t ->> 'rate_bp')::numeric, (t ->> 'tax_cents')::integer,
         t ->> 'answer'
  from jsonb_array_elements(v_calc -> 'tax_lines') t;

  delete from public.order_line_tax o where o.journey_id = p_journey_id;
  insert into public.order_line_tax (
    line_item_id, address_group, jurisdiction_name, journey_id,
    company_id, taxable_cents, tax_cents
  )
  select (t ->> 'line_item_id')::uuid, t ->> 'address_group',
         t ->> 'jurisdiction_name', p_journey_id, v_company,
         (t ->> 'taxable_cents')::integer, (t ->> 'tax_cents')::integer
  from jsonb_array_elements(v_calc -> 'line_tax') t;

  -- inputs_hash covers lines (charge type, quantity, price, group),
  -- address groups, the exempt flag and rule settings, so staleness is
  -- detectable without re-running the calculation.
  select md5(
    coalesce((
      select string_agg(l::text, '|' order by l ->> 'line_id')
      from jsonb_array_elements(v_inputs -> 'lines') l
    ), '')
    || '#' || coalesce((
      select string_agg(g::text, '|' order by g ->> 'group')
      from jsonb_array_elements(v_inputs -> 'groups') g
    ), '')
    || '#' || v_exempt::text
    || '#' || coalesce((
      select string_agg(
        r.charge_type || r.rule || coalesce(trim_scale(r.fixed_rate_bp)::text, '')
          || coalesce(r.provider_product_id, '') || r.updated_at::text,
        '|' order by r.charge_type)
      from public.charge_type_tax_rules r
      where r.company_id = v_company
    ), '')
    || '#' || coalesce((
      select string_agg(o.region || o.rule
          || coalesce(trim_scale(o.fixed_rate_bp)::text, ''), '|' order by o.region)
      from public.charge_type_state_overrides o
      join public.charge_type_tax_rules r on r.id = o.rule_id
      where r.company_id = v_company
    ), '')
  ) into v_hash;

  update public.order_tax_snapshots s
  set inputs_hash = v_hash
  where s.journey_id = p_journey_id;

  -- ---- delivery fees ----
  select
    greatest(
      coalesce(sum((l ->> 'quantity')::numeric
        * (l ->> 'unit_price_cents')::numeric)
        filter (where l ->> 'charge_type' = 'GOODS'), 0)
      - abs(coalesce(sum((l ->> 'quantity')::numeric
        * (l ->> 'unit_price_cents')::numeric)
        filter (where l ->> 'charge_type' = 'TRADE_IN'), 0)),
      0) as goods_total,
    coalesce(bool_or(l ->> 'address_group' = 'DELIVERY'), false)
      as has_delivery
    into v_goods_total, v_delivery
  from jsonb_array_elements(v_inputs -> 'lines') l;

  select upper(g ->> 'state') into v_ship_state
  from jsonb_array_elements(v_inputs -> 'groups') g
  where g ->> 'group' = 'DELIVERY'
  limit 1;

  for v_rule in
    select r.*
    from public.delivery_fee_rules r
    where r.company_id = v_company
      and r.active
  loop
    select sc.amount_cents into v_amount
    from public.delivery_fee_schedules sc
    where sc.rule_id = v_rule.id
      and sc.effective_from <= p_as_of
      and (sc.effective_to is null or sc.effective_to >= p_as_of)
    order by sc.effective_from desc
    limit 1;
    if v_amount is null then
      continue;
    end if;

    -- Exempt orders: the fee is skipped unless the rule opts in, and
    -- any live rows are voided.
    if v_exempt and not v_rule.fee_applies_to_exempt_orders then
      update public.order_delivery_fees f
      set voided_at = now(), voided_reason = 'ORDER_EXEMPT'
      where f.rule_id = v_rule.id
        and f.journey_id = p_journey_id
        and f.voided_at is null;
      continue;
    end if;

    -- 198: a basis change leaves rows of the other shape live, and the
    -- customer would be charged both. Void them under this rule so the
    -- reconciliation below only ever sees the current basis.
    if v_rule.basis = 'PER_ORDER' then
      update public.order_delivery_fees f
      set voided_at = now(), voided_reason = 'BASIS_CHANGED'
      where f.rule_id = v_rule.id
        and f.journey_id = p_journey_id
        and f.voided_at is null
        and f.delivery_stop_id is not null;
    else
      update public.order_delivery_fees f
      set voided_at = now(), voided_reason = 'BASIS_CHANGED'
      where f.rule_id = v_rule.id
        and f.journey_id = p_journey_id
        and f.voided_at is null
        and f.delivery_stop_id is null;
    end if;

    -- delivery_stops links to the journey only (no line or unit link),
    -- so eligibility is journey-level: delivery fulfillment, matching
    -- ship-to state, net taxable GOODS meeting the minimum.
    v_eligible := v_delivery
      and v_ship_state = v_rule.state
      and v_goods_total >= v_rule.min_taxable_goods_cents;

    if v_rule.basis = 'PER_ORDER' then
      if v_eligible then
        update public.order_delivery_fees f
        set label = v_rule.legal_label,
            amount_cents = v_amount,
            charged_cents = case when f.waived or v_rule.absorbed
                                 then 0 else v_amount end,
            absorbed = v_rule.absorbed,
            delivery_state = v_ship_state
        where f.rule_id = v_rule.id
          and f.journey_id = p_journey_id
          and f.delivery_stop_id is null
          and f.voided_at is null;
        if not found then
          insert into public.order_delivery_fees (
            company_id, journey_id, rule_id, label, amount_cents,
            charged_cents, absorbed, delivery_state
          ) values (
            v_company, p_journey_id, v_rule.id, v_rule.legal_label,
            v_amount, case when v_rule.absorbed then 0 else v_amount end,
            v_rule.absorbed, v_ship_state
          );
        end if;
      else
        update public.order_delivery_fees f
        set voided_at = now(), voided_reason = 'NOT_ELIGIBLE'
        where f.rule_id = v_rule.id
          and f.journey_id = p_journey_id
          and f.voided_at is null;
      end if;
    else
      -- PER_STOP: reconcile existing live rows first.
      for v_fee in
        select f.* from public.order_delivery_fees f
        where f.rule_id = v_rule.id
          and f.journey_id = p_journey_id
          and f.voided_at is null
      loop
        select s.status into v_stop
        from public.delivery_stops s
        where s.id = v_fee.delivery_stop_id;
        if v_stop.status in ('BOOKED', 'COMPLETED') then
          if v_eligible then
            update public.order_delivery_fees f
            set label = v_rule.legal_label,
                amount_cents = v_amount,
                charged_cents = case when f.waived or v_rule.absorbed
                                     then 0 else v_amount end,
                absorbed = v_rule.absorbed,
                delivery_state = v_ship_state
            where f.id = v_fee.id;
          else
            update public.order_delivery_fees f
            set voided_at = now(), voided_reason = 'NOT_ELIGIBLE'
            where f.id = v_fee.id;
          end if;
        elsif v_stop.status = 'CANCELLED' or v_stop.status is null then
          update public.order_delivery_fees f
          set voided_at = now(), voided_reason = 'STOP_CANCELLED'
          where f.id = v_fee.id;
        elsif v_stop.status = 'SUPERSEDED' then
          select s.id into v_successor
          from public.delivery_stops s
          where s.journey_id = p_journey_id and s.status = 'BOOKED'
          limit 1;
          if v_successor is null or exists (
            select 1 from public.order_delivery_fees f2
            where f2.rule_id = v_rule.id
              and f2.delivery_stop_id = v_successor
              and f2.voided_at is null
          ) then
            update public.order_delivery_fees f
            set voided_at = now(), voided_reason = 'STOP_SUPERSEDED'
            where f.id = v_fee.id;
          else
            update public.order_delivery_fees f
            set delivery_stop_id = v_successor,
                label = v_rule.legal_label,
                amount_cents = v_amount,
                charged_cents = case when f.waived or v_rule.absorbed
                                     then 0 else v_amount end,
                absorbed = v_rule.absorbed,
                delivery_state = v_ship_state
            where f.id = v_fee.id;
          end if;
        end if;
      end loop;

      if v_eligible then
        insert into public.order_delivery_fees (
          company_id, journey_id, rule_id, delivery_stop_id, label,
          amount_cents, charged_cents, absorbed, delivery_state
        )
        select v_company, p_journey_id, v_rule.id, s.id,
               v_rule.legal_label, v_amount,
               case when v_rule.absorbed then 0 else v_amount end,
               v_rule.absorbed, v_ship_state
        from public.delivery_stops s
        where s.journey_id = p_journey_id
          and s.status in ('BOOKED', 'COMPLETED')
          and not exists (
            select 1 from public.order_delivery_fees f
            where f.rule_id = v_rule.id
              and f.delivery_stop_id = s.id
              and f.voided_at is null
          );
      end if;
    end if;
  end loop;

  return jsonb_build_object(
    'journey_id', p_journey_id,
    'status', v_status,
    'tax_total_cents', v_total,
    'inputs_hash', v_hash
  );
end;
$$;

revoke execute on function public.apply_order_tax_core(uuid, jsonb, text, jsonb, date)
  from public, anon, authenticated, service_role;

-- ----------------------------------------------------------------------------
-- Final check: one row of booleans. Expected: attestation table locked
-- for anon and authenticated (false x4), both new RPCs executable by
-- authenticated (true x2), exactly one upsert_delivery_fee_rule
-- overload (1).
-- ----------------------------------------------------------------------------

select
  has_table_privilege(
    'anon', 'public.company_tax_attestations', 'select'
  ) as att_anon_select,
  has_table_privilege(
    'authenticated', 'public.company_tax_attestations', 'select'
  ) as att_auth_select,
  has_table_privilege(
    'anon', 'public.company_tax_attestations', 'insert'
  ) as att_anon_insert,
  has_table_privilege(
    'authenticated', 'public.company_tax_attestations', 'insert'
  ) as att_auth_insert,
  has_function_privilege(
    'authenticated', 'public.accept_tax_attestation(text, text)', 'execute'
  ) as accept_exec,
  has_function_privilege(
    'authenticated', 'public.get_tax_attestation()', 'execute'
  ) as get_exec,
  (
    select count(*)
    from pg_proc
    where proname = 'upsert_delivery_fee_rule'
      and pronamespace = 'public'::regnamespace
  ) as upsert_fee_rule_overloads;
