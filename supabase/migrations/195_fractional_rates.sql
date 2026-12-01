-- ============================================================================
-- Migration 195: fractional tax rates (basis points with up to 2 decimals)
-- and the delivery fee exempt-orders flag read.
--
-- Rates stay in basis points but are now plain numeric, so 8.875 percent
-- (887.5 bp) works. Callers may send up to 2 decimals of basis points
-- (4 decimals of percent). The column type is PLAIN numeric - never
-- numeric(10,3) - so an existing integer value like 725 keeps the text
-- '725' and the inputs_hash is unchanged for integer rates. Where a hash
-- term renders a rate as text (fixed_rate_bp::text), the new expression
-- is trim_scale(col)::text: trim_scale(725.00) = 725, so an integer-
-- valued rate stores as '725.00' or '725' and still hashes to '725',
-- identical to the integer column text before this migration. Fractional
-- values hash as '887.5'.
--
-- Apply order:
--   1. check constraints dropped by discovered pg_constraint names,
--      columns altered to numeric, checks re-added verbatim.
--   2. list_charge_type_tax_rules  (return type -> drop + recreate)
--   3. upsert_charge_type_rule     (param types -> drop old overload)
--   4. upsert_charge_type_override (param types -> drop old overload)
--   5. list_manual_tax_rates       (return type -> drop + recreate)
--   6. upsert_manual_tax_rate      (param types -> drop old overload)
--   7. list_delivery_fee_rules     (return type -> drop + recreate,
--      now returns fee_applies_to_exempt_orders)
--   8. calculate_order_tax         (v_eff_rate + a rate cast -> numeric;
--      same signature)
--   9. apply_order_tax_core        (194 version: rate casts + hash terms)
--  10. order_tax_inputs_hash       (hash terms only)
--  11. journey_tax_view            (inline hash terms only)
--  12. record_tax_override         (p_rate_bp -> numeric; drop overload)
--
-- Every step is idempotent so the file can run twice.
-- ============================================================================

-- ============================================================================
-- 1. Column types. The rate CHECKs were created as inline column checks
--    (auto-named by Postgres), so their real names are looked up in
--    pg_constraint: any CHECK on the target table whose definition
--    references the column AND the 0..100000 bound is dropped, the column
--    type changed, then the constraint re-added under its original name
--    and definition text. order_tax_lines.rate_bp has no rate check, so
--    it only gets the type change. All integer-valued data keeps its
--    text under plain numeric.
-- ============================================================================

do $$
declare
  v_col record;
  v_con record;
begin
  create temp table if not exists _rate_col_checks(
    tbl text, conname text, condef text
  ) on commit drop;
  delete from _rate_col_checks;

  for v_col in
    select tbl, col from (values
      ('public.manual_tax_rates', 'rate_bp'),
      ('public.charge_type_tax_rules', 'fixed_rate_bp'),
      ('public.charge_type_tax_rules', 'fallback_rate_bp'),
      ('public.charge_type_state_overrides', 'fixed_rate_bp'),
      ('public.order_tax_lines', 'rate_bp')
    ) as t(tbl, col)
  loop
    -- Drop every CHECK on this table that bounds the column at
    -- 0..100000 (the rate bound); unrelated checks like
    -- "rule <> 'FIXED_RATE' or fixed_rate_bp is not null" do not
    -- mention 100000 and are left alone.
    for v_con in
      select c.conname, pg_get_constraintdef(c.oid) as condef
      from pg_constraint c
      where c.conrelid = v_col.tbl::regclass
        and c.contype = 'c'
        and pg_get_constraintdef(c.oid) ~ ('\m' || v_col.col || '\M')
        and pg_get_constraintdef(c.oid) like '%100000%'
    loop
      insert into _rate_col_checks values (v_col.tbl, v_con.conname, v_con.condef);
      execute format('alter table %s drop constraint %I', v_col.tbl, v_con.conname);
    end loop;

    -- Plain numeric, no precision or scale: integer values keep '725'.
    if exists (
      select 1
      from information_schema.columns
      where table_schema || '.' || table_name = v_col.tbl
        and column_name = v_col.col
        and data_type <> 'numeric'
    ) then
      execute format(
        'alter table %s alter column %I type numeric using %I::numeric',
        v_col.tbl, v_col.col, v_col.col);
    end if;

    -- Re-add under the discovered name with the verbatim definition.
    for v_con in
      select conname, condef from _rate_col_checks where tbl = v_col.tbl
    loop
      if not exists (
        select 1 from pg_constraint
        where conrelid = v_col.tbl::regclass and conname = v_con.conname
      ) then
        execute format('alter table %s add constraint %I %s',
          v_col.tbl, v_con.conname, v_con.condef);
      end if;
    end loop;
    delete from _rate_col_checks where tbl = v_col.tbl;
  end loop;
end;
$$;

-- ============================================================================
-- 2. list_charge_type_tax_rules: fixed/fallback rate columns now numeric.
--    Return type changes require a drop.
-- ============================================================================

drop function if exists public.list_charge_type_tax_rules();

create or replace function public.list_charge_type_tax_rules()
returns table (
  charge_type text,
  rule text,
  fixed_rate_bp numeric,
  fallback_rule text,
  fallback_rate_bp numeric,
  provider_product_id text,
  counts_toward_commission boolean,
  enabled boolean,
  overrides jsonb
)
language plpgsql
stable
security definer
set search_path = public
as $$
declare
  v_company_id uuid;
begin
  select s.company_id into v_company_id
  from public.employees e
  join public.stores s on s.id = e.home_store_id
  where e.auth_user_id = auth.uid()
    and e.is_active;
  if v_company_id is null then
    return;
  end if;

  return query
    select r.charge_type, r.rule, r.fixed_rate_bp, r.fallback_rule,
           r.fallback_rate_bp, r.provider_product_id,
           r.counts_toward_commission, r.enabled,
           coalesce(
             (
               select jsonb_agg(jsonb_build_object(
                 'id', o.id,
                 'region', o.region,
                 'rule', o.rule,
                 'fixed_rate_bp', o.fixed_rate_bp,
                 'provider_product_id', o.provider_product_id
               ) order by o.region)
               from public.charge_type_state_overrides o
               where o.rule_id = r.id
             ),
             '[]'::jsonb
           )
    from public.charge_type_tax_rules r
    where r.company_id = v_company_id
    order by r.charge_type;
end;
$$;

revoke execute on function public.list_charge_type_tax_rules()
  from public, anon;
grant execute on function public.list_charge_type_tax_rules()
  to authenticated;

-- ============================================================================
-- 3. upsert_charge_type_rule: rate params integer -> numeric. The old
--    overload must be dropped explicitly or the two signatures coexist
--    and calls go ambiguous. Rates are rounded to 2 decimals on write.
-- ============================================================================

drop function if exists public.upsert_charge_type_rule(
  text, text, integer, text, integer, text, boolean, boolean
);

create or replace function public.upsert_charge_type_rule(
  p_charge_type text,
  p_rule text,
  p_fixed_rate_bp numeric default null,
  p_fallback_rule text default 'NOT_TAXABLE',
  p_fallback_rate_bp numeric default null,
  p_provider_product_id text default null,
  p_counts_toward_commission boolean default true,
  p_enabled boolean default true
)
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  v_company_id uuid;
begin
  if not public.has_permission('tax.manage') then
    raise exception 'You do not have permission to manage tax settings';
  end if;
  if p_charge_type not in (
    'GOODS', 'DELIVERY', 'HAUL_AWAY', 'INSTALLATION', 'PROTECTION',
    'OTHER_SERVICE', 'TRADE_IN', 'FEE'
  ) then
    raise exception 'invalid charge_type';
  end if;
  if p_rule not in (
    'NOT_TAXABLE', 'TAXABLE_AT_ORDER_RATE', 'FOLLOW_ITEMS',
    'FIXED_RATE', 'PROVIDER_ANSWER'
  ) then
    raise exception 'invalid rule';
  end if;
  if p_rule = 'FIXED_RATE' and p_fixed_rate_bp is null then
    raise exception 'FIXED_RATE needs fixed_rate_bp';
  end if;
  if p_fallback_rule not in (
    'NOT_TAXABLE', 'TAXABLE_AT_ORDER_RATE', 'FOLLOW_ITEMS', 'FIXED_RATE'
  ) then
    raise exception 'invalid fallback_rule';
  end if;
  if p_fallback_rule = 'FIXED_RATE' and p_fallback_rate_bp is null then
    raise exception 'FIXED_RATE fallback needs fallback_rate_bp';
  end if;

  select s.company_id into v_company_id
  from public.employees e
  join public.stores s on s.id = e.home_store_id
  where e.auth_user_id = auth.uid()
    and e.is_active;
  if v_company_id is null then
    raise exception 'no company for caller';
  end if;

  insert into public.charge_type_tax_rules (
    company_id, charge_type, rule, fixed_rate_bp, fallback_rule,
    fallback_rate_bp, provider_product_id, counts_toward_commission,
    enabled
  ) values (
    v_company_id, p_charge_type, p_rule, round(p_fixed_rate_bp, 2), p_fallback_rule,
    round(p_fallback_rate_bp, 2), nullif(btrim(p_provider_product_id), ''),
    p_counts_toward_commission, p_enabled
  )
  on conflict (company_id, charge_type) do update set
    rule = excluded.rule,
    fixed_rate_bp = excluded.fixed_rate_bp,
    fallback_rule = excluded.fallback_rule,
    fallback_rate_bp = excluded.fallback_rate_bp,
    provider_product_id = excluded.provider_product_id,
    counts_toward_commission = excluded.counts_toward_commission,
    enabled = excluded.enabled,
    updated_at = now();
end;
$$;

revoke execute on function public.upsert_charge_type_rule(
  text, text, numeric, text, numeric, text, boolean, boolean
) from public, anon;
grant execute on function public.upsert_charge_type_rule(
  text, text, numeric, text, numeric, text, boolean, boolean
) to authenticated;

-- ============================================================================
-- 4. upsert_charge_type_override: rate param integer -> numeric.
-- ============================================================================

drop function if exists public.upsert_charge_type_override(
  text, text, text, integer, text
);

create or replace function public.upsert_charge_type_override(
  p_charge_type text,
  p_region text,
  p_rule text,
  p_fixed_rate_bp numeric default null,
  p_provider_product_id text default null
)
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  v_company_id uuid;
  v_rule_id uuid;
  v_region text;
begin
  if not public.has_permission('tax.manage') then
    raise exception 'You do not have permission to manage tax settings';
  end if;
  if p_region is null or btrim(p_region) = '' then
    raise exception 'region is required';
  end if;
  if p_rule not in (
    'NOT_TAXABLE', 'TAXABLE_AT_ORDER_RATE', 'FOLLOW_ITEMS',
    'FIXED_RATE', 'PROVIDER_ANSWER'
  ) then
    raise exception 'invalid rule';
  end if;
  if p_rule = 'FIXED_RATE' and p_fixed_rate_bp is null then
    raise exception 'FIXED_RATE needs fixed_rate_bp';
  end if;

  select s.company_id into v_company_id
  from public.employees e
  join public.stores s on s.id = e.home_store_id
  where e.auth_user_id = auth.uid()
    and e.is_active;
  if v_company_id is null then
    raise exception 'no company for caller';
  end if;

  v_region := upper(btrim(p_region));

  insert into public.charge_type_tax_rules (company_id, charge_type, rule)
  values (v_company_id, p_charge_type, 'NOT_TAXABLE')
  on conflict (company_id, charge_type) do nothing
  returning id into v_rule_id;
  if v_rule_id is null then
    select id into v_rule_id
    from public.charge_type_tax_rules
    where company_id = v_company_id and charge_type = p_charge_type;
  end if;

  insert into public.charge_type_state_overrides (
    rule_id, region, rule, fixed_rate_bp, provider_product_id
  ) values (
    v_rule_id, v_region, p_rule, round(p_fixed_rate_bp, 2),
    nullif(btrim(p_provider_product_id), '')
  )
  on conflict (rule_id, region) do update set
    rule = excluded.rule,
    fixed_rate_bp = excluded.fixed_rate_bp,
    provider_product_id = excluded.provider_product_id;
end;
$$;

revoke execute on function public.upsert_charge_type_override(
  text, text, text, numeric, text
) from public, anon;
grant execute on function public.upsert_charge_type_override(
  text, text, text, numeric, text
) to authenticated;

-- ============================================================================
-- 5. list_manual_tax_rates: rate_bp return column integer -> numeric.
-- ============================================================================

drop function if exists public.list_manual_tax_rates();

create or replace function public.list_manual_tax_rates()
returns table (
  id uuid,
  region text,
  jurisdiction text,
  rate_bp numeric,
  effective_from date,
  effective_to date,
  notes text
)
language plpgsql
stable
security definer
set search_path = public
as $$
declare
  v_company_id uuid;
begin
  select s.company_id into v_company_id
  from public.employees e
  join public.stores s on s.id = e.home_store_id
  where e.auth_user_id = auth.uid()
    and e.is_active;
  if v_company_id is null then
    return;
  end if;

  return query
    select m.id, m.region, m.jurisdiction, m.rate_bp, m.effective_from,
           m.effective_to, m.notes
    from public.manual_tax_rates m
    where m.company_id = v_company_id
    order by m.region, m.jurisdiction, m.effective_from;
end;
$$;

revoke execute on function public.list_manual_tax_rates()
  from public, anon;
grant execute on function public.list_manual_tax_rates()
  to authenticated;

-- ============================================================================
-- 6. upsert_manual_tax_rate: p_rate_bp integer -> numeric, rounded to 2
--    decimals on write; the 0..100000 validation is unchanged.
-- ============================================================================

drop function if exists public.upsert_manual_tax_rate(
  uuid, text, text, integer, date, date, text
);

create or replace function public.upsert_manual_tax_rate(
  p_id uuid,
  p_region text,
  p_jurisdiction text,
  p_rate_bp numeric,
  p_effective_from date,
  p_effective_to date,
  p_notes text default null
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
  if p_region is null or btrim(p_region) = '' then
    raise exception 'region is required';
  end if;
  if p_rate_bp is null or p_rate_bp < 0 or p_rate_bp > 100000 then
    raise exception 'rate_bp must be between 0 and 100000';
  end if;
  if p_effective_from is null then
    raise exception 'effective_from is required';
  end if;
  if p_effective_to is not null and p_effective_to < p_effective_from then
    raise exception 'effective_to cannot be before effective_from';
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
    insert into public.manual_tax_rates (
      company_id, region, jurisdiction, rate_bp, effective_from,
      effective_to, notes, created_by
    )
    select v_company_id, upper(btrim(p_region)),
           coalesce(btrim(p_jurisdiction), ''), round(p_rate_bp, 2),
           p_effective_from, p_effective_to, p_notes, e.id
    from public.employees e
    where e.auth_user_id = auth.uid() and e.is_active
    returning id into v_id;
  else
    update public.manual_tax_rates m set
      region = upper(btrim(p_region)),
      jurisdiction = coalesce(btrim(p_jurisdiction), ''),
      rate_bp = round(p_rate_bp, 2),
      effective_from = p_effective_from,
      effective_to = p_effective_to,
      notes = p_notes,
      updated_at = now()
    where m.id = p_id
      and m.company_id = v_company_id
    returning m.id into v_id;
    if v_id is null then
      raise exception 'rate row not found';
    end if;
  end if;
  return v_id;
end;
$$;

revoke execute on function public.upsert_manual_tax_rate(
  uuid, text, text, numeric, date, date, text
) from public, anon;
grant execute on function public.upsert_manual_tax_rate(
  uuid, text, text, numeric, date, date, text
) to authenticated;

-- ============================================================================
-- 7. list_delivery_fee_rules: adds fee_applies_to_exempt_orders (the
--    column landed in 192, after this function was written in 191, and
--    was never exposed). Return type change requires a drop.
-- ============================================================================

drop function if exists public.list_delivery_fee_rules();

create or replace function public.list_delivery_fee_rules()
returns table (
  id uuid,
  preset_key text,
  state text,
  legal_label text,
  basis text,
  min_taxable_goods_cents integer,
  fee_taxable boolean,
  absorbed boolean,
  active boolean,
  fee_applies_to_exempt_orders boolean,
  schedules jsonb
)
language plpgsql
stable
security definer
set search_path = public
as $$
declare
  v_company_id uuid;
begin
  select s.company_id into v_company_id
  from public.employees e
  join public.stores s on s.id = e.home_store_id
  where e.auth_user_id = auth.uid()
    and e.is_active;
  if v_company_id is null then
    return;
  end if;

  return query
    select r.id, r.preset_key, r.state, r.legal_label, r.basis,
           r.min_taxable_goods_cents, r.fee_taxable, r.absorbed, r.active,
           r.fee_applies_to_exempt_orders,
           coalesce(
             (
               select jsonb_agg(jsonb_build_object(
                 'id', sc.id,
                 'amount_cents', sc.amount_cents,
                 'effective_from', sc.effective_from,
                 'effective_to', sc.effective_to
               ) order by sc.effective_from)
               from public.delivery_fee_schedules sc
               where sc.rule_id = r.id
             ),
             '[]'::jsonb
           )
    from public.delivery_fee_rules r
    where r.company_id = v_company_id
    order by r.state, r.legal_label;
end;
$$;

revoke execute on function public.list_delivery_fee_rules()
  from public, anon;
grant execute on function public.list_delivery_fee_rules()
  to authenticated;

-- ============================================================================
-- 8. calculate_order_tax: v_eff_rate integer -> numeric and the emitted
--    tax-line rate cast ::integer -> ::numeric. Signature unchanged, so
--    create or replace is sufficient; the tax math itself is untouched
--    (already numeric with half-up rounding per jurisdiction).
-- ============================================================================

create or replace function public.calculate_order_tax(
  p_company_id uuid,
  p_lines jsonb,
  p_groups jsonb,
  p_exempt boolean,
  p_as_of date
)
returns jsonb
language plpgsql
stable
security definer
set search_path = public
as $$
declare
  v_tax_lines jsonb := '[]'::jsonb;
  v_line_tax jsonb := '[]'::jsonb;
  v_resolution jsonb := '{}'::jsonb;
  v_total integer := 0;
  v_lookup_failed boolean := false;
  v_status text;
  v_lines_count integer;
  v_group record;
  v_group_lines jsonb;
  v_goods_sum numeric;
  v_tradein_sum numeric;
  v_goods_base numeric;
  v_goods_jurs jsonb;
  v_ct text;
  v_rule record;
  v_base numeric;
  v_attempt integer;
  v_eff_rule text;
  v_eff_rate numeric;
  v_eff_product text;
  v_applied text;
  v_reason text;
  v_fail boolean;
  v_jurs jsonb;
  v_result jsonb;
  v_jur record;
  v_answer text;
  v_tax integer;
  v_store_charge text;
  v_line_ids uuid[];
  v_bases numeric[];
  v_fracs numeric[];
  v_allocs integer[];
  v_i integer;
  v_sum_floor integer;
  v_remaining integer;
  v_rank record;
  v_li record;
begin
  v_lines_count := coalesce(jsonb_array_length(p_lines), 0);

  for v_group in
    select value from jsonb_array_elements(coalesce(p_groups, '[]'::jsonb))
  loop
    select coalesce(jsonb_agg(l), '[]'::jsonb)
      into v_group_lines
    from jsonb_array_elements(coalesce(p_lines, '[]'::jsonb)) l
    where l ->> 'address_group' = v_group.value ->> 'group';

    select
      coalesce(sum((l ->> 'quantity')::numeric * (l ->> 'unit_price_cents')::numeric)
        filter (where l ->> 'charge_type' = 'GOODS'), 0),
      coalesce(sum((l ->> 'quantity')::numeric * (l ->> 'unit_price_cents')::numeric)
        filter (where l ->> 'charge_type' = 'TRADE_IN'), 0)
      into v_goods_sum, v_tradein_sum
    from jsonb_array_elements(v_group_lines) l;
    v_goods_base := greatest(v_goods_sum - abs(v_tradein_sum), 0);

    -- GOODS jurisdictions are resolved first because order-rate and
    -- follow-items rules tax at the GOODS answers.
    v_goods_jurs := '[]'::jsonb;

    for v_ct in
      select ct from (
        select distinct l ->> 'charge_type' as ct
        from jsonb_array_elements(v_group_lines) l
      ) q
      order by case when ct = 'GOODS' then 0 else 1 end, ct
    loop
      -- Rule resolution: state override, else company default, else
      -- NOT_TAXABLE. The values-driving join guarantees one row.
      select coalesce(coalesce(o.rule, r.rule), 'NOT_TAXABLE') as rule,
             coalesce(o.fixed_rate_bp, r.fixed_rate_bp) as fixed_rate_bp,
             coalesce(r.fallback_rule, 'NOT_TAXABLE') as fallback_rule,
             r.fallback_rate_bp,
             coalesce(o.provider_product_id, r.provider_product_id)
             as provider_product_id
        into v_rule
      from (values (true)) d(x)
      left join public.charge_type_tax_rules r
        on r.company_id = p_company_id
        and r.charge_type = v_ct
        and r.enabled
      left join public.charge_type_state_overrides o
        on o.rule_id = r.id
        and o.region = upper(v_group.value ->> 'state');

      if v_ct = 'GOODS' then
        v_base := v_goods_base;
      else
        select coalesce(sum((l ->> 'quantity')::numeric
                            * (l ->> 'unit_price_cents')::numeric), 0)
          into v_base
        from jsonb_array_elements(v_group_lines) l
        where l ->> 'charge_type' = v_ct;
      end if;

      -- Attempt 1: the resolved rule. Attempt 2: the fallback (only on
      -- lookup failure; fallbacks cannot be PROVIDER_ANSWER by check).
      v_attempt := 0;
      v_jurs := '[]'::jsonb;
      v_reason := null;
      loop
        v_attempt := v_attempt + 1;
        if v_attempt = 1 then
          v_eff_rule := v_rule.rule;
          v_eff_rate := v_rule.fixed_rate_bp;
          v_eff_product := v_rule.provider_product_id;
          v_applied := 'rule';
        else
          v_eff_rule := v_rule.fallback_rule;
          v_eff_rate := v_rule.fallback_rate_bp;
          v_eff_product := v_rule.provider_product_id;
          v_applied := 'fallback';
        end if;
        v_fail := false;
        v_jurs := '[]'::jsonb;

        if v_eff_rule = 'NOT_TAXABLE' then
          null;
        elsif v_eff_rule = 'FIXED_RATE' then
          v_jurs := jsonb_build_array(jsonb_build_object(
            'name', 'MANUAL', 'code', '', 'type', 'MANUAL',
            'answer', 'taxable', 'rate_bp', v_eff_rate));
        elsif v_eff_rule in ('TAXABLE_AT_ORDER_RATE', 'FOLLOW_ITEMS')
              and v_ct <> 'GOODS' then
          select coalesce(jsonb_agg(j order by j ->> 'name'), '[]'::jsonb)
            into v_jurs
          from jsonb_array_elements(v_goods_jurs) j
          where j ->> 'answer' = 'taxable';
        else
          -- PROVIDER_ANSWER, and GOODS' own order/follow resolution:
          -- look up this charge type's product in the group results.
          if v_group.value ->> 'error' is not null then
            v_fail := true;
            v_reason := coalesce(v_reason, v_group.value ->> 'error');
          elsif v_eff_product is null then
            select r2.value into v_result
            from jsonb_array_elements(coalesce(v_group.value -> 'results', '[]'::jsonb)) r2
            where r2.value ->> 'charge_type' = v_ct
            limit 1;
            if v_result is null then
              v_fail := true;
              v_reason := 'UNMAPPED_PRODUCT_ID';
            end if;
          else
            select r2.value into v_result
            from jsonb_array_elements(coalesce(v_group.value -> 'results', '[]'::jsonb)) r2
            where r2.value ->> 'product_id' = v_eff_product
            limit 1;
            if v_result is null then
              select r2.value into v_result
              from jsonb_array_elements(coalesce(v_group.value -> 'results', '[]'::jsonb)) r2
              where r2.value ->> 'charge_type' = v_ct
              limit 1;
            end if;
            if v_result is null then
              v_fail := true;
              v_reason := 'MISSING_RESULT';
            end if;
          end if;
          if not v_fail then
            v_jurs := coalesce(v_result -> 'jurisdictions', '[]'::jsonb);
          end if;
        end if;

        exit when not v_fail or v_attempt = 2;
      end loop;

      if v_applied = 'fallback' then
        v_lookup_failed := true;
      end if;

      v_resolution := v_resolution || jsonb_build_object(v_ct,
        jsonb_build_object(
          'rule', v_rule.rule,
          'product_id', v_eff_product,
          'applied', v_applied,
          'reason', v_reason
        ));

      if v_ct = 'GOODS' then
        v_goods_jurs := v_jurs;
      end if;

      -- Emit one tax row per jurisdiction; exempt answers stay as rows
      -- with zero tax. GOODS rows carry charge_type null (the goods
      -- aggregate; the unique index coalesces it).
      for v_jur in
        select value from jsonb_array_elements(v_jurs)
      loop
        v_answer := coalesce(v_jur.value ->> 'answer', 'taxable');
        v_tax := case
          when p_exempt or v_answer = 'exempt' then 0
          else floor(
            v_base * coalesce((v_jur.value ->> 'rate_bp')::numeric, 0)
            / 10000 + 0.5
          )::integer
        end;
        v_store_charge := case when v_ct = 'GOODS' then null else v_ct end;
        v_tax_lines := v_tax_lines || jsonb_build_array(jsonb_build_object(
          'address_group', v_group.value ->> 'group',
          'jurisdiction_type', v_jur.value ->> 'type',
          'jurisdiction_name', coalesce(v_jur.value ->> 'name', ''),
          'jurisdiction_code', v_jur.value ->> 'code',
          'charge_type', v_store_charge,
          'taxable_cents', v_base::integer,
          'rate_bp', coalesce((v_jur.value ->> 'rate_bp')::numeric, 0),
          'tax_cents', v_tax,
          'answer', v_answer
        ));
        v_total := v_total + v_tax;

        -- Per-line allocation: largest remainder over the charge type's
        -- lines, ties to the later line, summing exactly to v_tax.
        v_line_ids := null;
        v_bases := null;
        v_fracs := null;
        v_allocs := null;
        for v_li in
          select (l ->> 'line_id')::uuid as lid,
                 (l ->> 'quantity')::numeric
                   * (l ->> 'unit_price_cents')::numeric as lbase
          from jsonb_array_elements(v_group_lines) l
          where l ->> 'charge_type' = v_ct
          order by l ->> 'line_id'
        loop
          v_line_ids := array_append(v_line_ids, v_li.lid);
          v_bases := array_append(v_bases, v_li.lbase);
          v_fracs := array_append(v_fracs,
            v_li.lbase * coalesce((v_jur.value ->> 'rate_bp')::numeric, 0)
            / 10000 - floor(
                v_li.lbase * coalesce((v_jur.value ->> 'rate_bp')::numeric, 0)
                / 10000));
          v_allocs := array_append(v_allocs,
            case when p_exempt or v_answer = 'exempt' then 0
                 else floor(
                   v_li.lbase * coalesce((v_jur.value ->> 'rate_bp')::numeric, 0)
                   / 10000)::integer
            end);
        end loop;
        if v_allocs is not null then
          select coalesce(sum(a), 0) into v_sum_floor
          from unnest(v_allocs) a;
          v_remaining := v_tax - v_sum_floor;
          if v_remaining > 0 then
            for v_rank in
              select f.idx
              from unnest(v_fracs) with ordinality as f(frac, idx)
              order by f.frac desc, f.idx desc
            loop
              exit when v_remaining <= 0;
              v_allocs[v_rank.idx] := v_allocs[v_rank.idx] + 1;
              v_remaining := v_remaining - 1;
            end loop;
          end if;
          for v_i in 1..array_length(v_allocs, 1) loop
            v_line_tax := v_line_tax || jsonb_build_array(jsonb_build_object(
              'line_item_id', v_line_ids[v_i],
              'address_group', v_group.value ->> 'group',
              'jurisdiction_name', coalesce(v_jur.value ->> 'name', ''),
              'taxable_cents', v_bases[v_i]::integer,
              'tax_cents', v_allocs[v_i]
            ));
          end loop;
        end if;
      end loop;
    end loop;
  end loop;

  if v_lines_count = 0 or coalesce(jsonb_array_length(p_groups), 0) = 0 then
    v_status := 'NO_ADDRESS';
  elsif p_exempt then
    v_status := 'EXEMPT';
  elsif v_lookup_failed then
    v_status := 'LOOKUP_FAILED';
  else
    v_status := 'OK';
  end if;

  return jsonb_build_object(
    'status', v_status,
    'tax_total_cents', v_total,
    'rule_resolution', v_resolution,
    'tax_lines', v_tax_lines,
    'line_tax', v_line_tax
  );
end;
$$;

-- Pure calculation: not directly callable by any client; the preview and
-- apply RPCs invoke it as owner.
revoke execute on function public.calculate_order_tax(uuid, jsonb, jsonb, boolean, date)
  from public, anon, authenticated;

-- ============================================================================
-- 9. apply_order_tax_core (the 194 definition, which supersedes 193):
--    the manual-override and order_tax_lines insert casts go to
--    ::numeric, and the two hash terms become trim_scale(col)::text so
--    integer-valued rates keep producing '725' (see header). Same
--    signature: create or replace.
-- ============================================================================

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

-- ============================================================================
-- 10. order_tax_inputs_hash (194): same trim_scale hash terms. Same
--     signature: create or replace.
-- ============================================================================

create or replace function public.order_tax_inputs_hash(
  p_journey_id uuid,
  p_exempt boolean
)
returns text
language plpgsql
stable
security definer
set search_path = public
as $$
declare
  v_inputs jsonb;
  v_company uuid;
  v_hash text;
begin
  v_inputs := public.order_tax_inputs(p_journey_id);
  if v_inputs is null then
    return null;
  end if;
  v_company := (v_inputs ->> 'company_id')::uuid;

  select md5(
    coalesce((
      select string_agg(l::text, '|' order by l ->> 'line_id')
      from jsonb_array_elements(v_inputs -> 'lines') l
    ), '')
    || '#' || coalesce((
      select string_agg(g::text, '|' order by g ->> 'group')
      from jsonb_array_elements(v_inputs -> 'groups') g
    ), '')
    || '#' || coalesce(p_exempt, false)::text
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

  return v_hash;
end;
$$;

revoke execute on function public.order_tax_inputs_hash(uuid, boolean)
  from public, anon, authenticated, service_role;

-- ============================================================================
-- 11. journey_tax_view (193): carries its own copy of the inputs hash
--     concat; the two fixed_rate_bp::text terms become trim_scale
--     versions for the same reason. Same signature: create or replace.
-- ============================================================================

create or replace function public.journey_tax_view(p_journey_id uuid)
returns jsonb
language plpgsql
stable
security definer
set search_path = public
as $$
declare
  v_company uuid;
  v_price numeric;
  v_snap record;
  v_lines jsonb;
  v_fees jsonb;
  v_stale boolean := false;
  v_inputs jsonb;
  v_hash text;
  v_amount integer;
begin
  select s.company_id, coalesce(j.price, 0)
    into v_company, v_price
  from public.sleep_journeys j
  join public.stores s on s.id = j.store_id
  where j.id = p_journey_id;
  if v_company is null or not public.is_own_company(v_company) then
    raise exception 'journey not found';
  end if;

  select * into v_snap
  from public.order_tax_snapshots s
  where s.journey_id = p_journey_id;

  select coalesce(jsonb_agg(t order by t.address_group,
    t.jurisdiction_name, t.charge_type), '[]'::jsonb)
    into v_lines
  from public.order_tax_lines t
  where t.journey_id = p_journey_id;

  select coalesce(jsonb_agg(jsonb_build_object(
           'id', f.id, 'label', f.label, 'amount_cents', f.amount_cents,
           'charged_cents', f.charged_cents, 'waived', f.waived,
           'absorbed', f.absorbed, 'delivery_stop_id', f.delivery_stop_id,
           'delivery_state', f.delivery_state
         ) order by f.created_at), '[]'::jsonb)
    into v_fees
  from public.order_delivery_fees f
  where f.journey_id = p_journey_id
    and f.voided_at is null;

  -- Recompute the inputs hash and compare: true staleness detection.
  if v_snap.journey_id is not null then
    v_inputs := public.order_tax_inputs(p_journey_id);
    select md5(
      coalesce((
        select string_agg(l::text, '|' order by l ->> 'line_id')
        from jsonb_array_elements(v_inputs -> 'lines') l
      ), '')
      || '#' || coalesce((
        select string_agg(g::text, '|' order by g ->> 'group')
        from jsonb_array_elements(v_inputs -> 'groups') g
      ), '')
      || '#' || coalesce(v_snap.exempt, false)::text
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
    v_stale := v_snap.inputs_hash is distinct from v_hash
               or v_snap.status = 'NEEDS_RECALC';
  end if;

  v_amount := round(v_price * 100)::integer
    + coalesce(v_snap.tax_total_cents, 0)
    + coalesce((
        select sum(f.charged_cents)
        from public.order_delivery_fees f
        where f.journey_id = p_journey_id and f.voided_at is null
      ), 0);

  return jsonb_build_object(
    'journey_id', p_journey_id,
    'status', coalesce(v_snap.status, 'NEEDS_RECALC'),
    'snapshot', case when v_snap.journey_id is null then null
                     else to_jsonb(v_snap) - 'company_id' end,
    'exempt_reason_label', (
      select er.label from public.tax_exempt_reasons er
      where er.id = v_snap.exempt_reason_id
    ),
    'exempted_by_name', (
      select e.name from public.employees e
      where e.id = v_snap.exempted_by
    ),
    'address_groups', coalesce(v_snap.address_groups, '[]'::jsonb),
    'tax_lines', v_lines,
    'fees', v_fees,
    'is_stale', v_stale,
    'tax_total_cents', coalesce(v_snap.tax_total_cents, 0),
    'amount_due_cents', v_amount
  );
end;
$$;

revoke execute on function public.journey_tax_view(uuid)
  from public, anon;
grant execute on function public.journey_tax_view(uuid)
  to authenticated;

-- ============================================================================
-- 12. record_tax_override: p_rate_bp integer -> numeric, rate rounded to
--     2 decimals on write. Drop the old overload first.
-- ============================================================================

drop function if exists public.record_tax_override(uuid, integer, text);

create or replace function public.record_tax_override(
  p_journey_id uuid,
  p_rate_bp numeric,
  p_reason text
)
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  v_company uuid;
  v_emp uuid;
begin
  if not public.has_permission('tax.manage') then
    raise exception 'You do not have permission to manage tax settings';
  end if;
  if p_reason is null or btrim(p_reason) = '' then
    raise exception 'a reason is required';
  end if;
  if p_rate_bp is not null and (p_rate_bp < 0 or p_rate_bp > 100000) then
    raise exception 'rate_bp must be between 0 and 100000';
  end if;

  select s.company_id into v_company
  from public.sleep_journeys j
  join public.stores s on s.id = j.store_id
  where j.id = p_journey_id;
  if v_company is null or not public.is_own_company(v_company) then
    raise exception 'journey not found';
  end if;
  select e.id into v_emp
  from public.employees e
  where e.auth_user_id = auth.uid() and e.is_active;

  insert into public.order_tax_snapshots (journey_id, company_id, manual_override, status)
  values (
    p_journey_id, v_company,
    case when p_rate_bp is null then null
         else jsonb_build_object('rate_bp', round(p_rate_bp, 2), 'reason', p_reason,
                                 'employee_id', v_emp, 'at', now()) end,
    'NEEDS_RECALC'
  )
  on conflict (journey_id) do update set
    manual_override = excluded.manual_override,
    status = case
      when order_tax_snapshots.frozen_at is null then 'NEEDS_RECALC'
      else order_tax_snapshots.status
    end;

  perform public.order_tax_event(
    v_company, p_journey_id, 'MANUAL_OVERRIDE',
    jsonb_build_object('rate_bp', round(p_rate_bp, 2), 'reason', p_reason), v_emp
  );
end;
$$;

revoke execute on function public.record_tax_override(uuid, numeric, text)
  from public, anon;
grant execute on function public.record_tax_override(uuid, numeric, text)
  to authenticated;
