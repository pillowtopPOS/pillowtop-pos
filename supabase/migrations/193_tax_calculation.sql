-- ============================================================================
-- 193: tax calculation and RPCs (slice T2)
--
--   Additive only. No existing order, balance, commission, payment or
--   spiff function changes; no consumer is switched to
--   journey_amount_due yet.
--
--   THE ONE CALCULATION: calculate_order_tax(company, lines, groups,
--   exempt, as_of) is a pure function used by preview and by the
--   persisting apply functions. There is no TypeScript implementation.
--
--   Normalized inputs:
--     p_lines  [{line_id, charge_type, quantity, unit_price_cents,
--                address_group}]
--     p_groups [{group, state, results:[{charge_type, product_id,
--                jurisdictions:[{name, code, type,
--                answer:'taxable'|'exempt', rate_bp}]}], error}]
--
--   RULE RESOLUTION: per charge type per address group - a
--   charge_type_state_overrides row for the group's state, else the
--   company default row, else NOT_TAXABLE. On lookup failure (provider
--   error, missing result, unmapped product id) the rule's fallback
--   applies with applied='fallback' and a recorded reason; the snapshot
--   status becomes LOOKUP_FAILED, never a silent zero.
--
--   RULE SEMANTICS:
--     NOT_TAXABLE            no tax rows
--     TAXABLE_AT_ORDER_RATE  taxed in each jurisdiction where the GOODS
--                            answer is taxable, at the GOODS rate (for
--                            GOODS itself this resolves to its own
--                            provider answer)
--     FOLLOW_ITEMS           same jurisdiction set and rates as GOODS;
--                            stored as its own rows so reporting keeps
--                            the charge type separate
--     FIXED_RATE             one synthetic MANUAL jurisdiction at
--                            fixed_rate_bp (fallback_rate_bp when the
--                            fallback fired)
--     PROVIDER_ANSWER        the provider's own per-jurisdiction answer
--                            and rate for the charge type's
--                            provider_product_id; exempt answers are
--                            kept as zero-tax rows for reporting
--
--   TRADE_IN lines reduce the GOODS base (the absolute amount reduces;
--   never below zero) and earn no tax rows of their own unless a rule
--   says otherwise.
--
--   ROUNDING (binding): tax is computed once per jurisdiction per
--   charge type per group over the total taxable base, rounded half up
--   to the cent. Per-line allocations use largest remainder so they sum
--   EXACTLY to the jurisdiction total; ties go to the later line.
--   NUMERIC arithmetic only, never float.
--
--   DELIVERY FEES (inside apply_order_tax): delivery_stops carries no
--   link to line items or fulfillment units, so eligibility is
--   journey-level: the journey's delivery lines, ship-to state and net
--   taxable GOODS base. PER_STOP writes one fee per BOOKED or COMPLETED
--   stop; a SUPERSEDED stop moves its fee row to the current booked stop
--   (or voids it when there is no successor); a CANCELLED stop voids its
--   fee; a failed attempt leaves the row alone. PER_ORDER writes one row
--   per journey. Absorbed fees are charged_cents 0 with absorbed true.
--   Fees are never line items and never earn commission.
--
--   Re-runnable: if not exists / or replace / drop ... if exists.
--   No UPDATE or DELETE statements without a WHERE anywhere.
-- ============================================================================

-- ----------------------------------------------------------------------------
-- Internal helpers
-- ----------------------------------------------------------------------------

-- Append one audit row. Internal: revoked from everyone; called inside
-- the definer RPCs.
create or replace function public.order_tax_event(
  p_company_id uuid,
  p_journey_id uuid,
  p_action text,
  p_detail jsonb,
  p_actor_id uuid
)
returns void
language plpgsql
security definer
set search_path = public
as $$
begin
  insert into public.order_tax_events (
    company_id, journey_id, action, detail, actor_id
  ) values (
    p_company_id, p_journey_id, p_action, coalesce(p_detail, '{}'::jsonb),
    p_actor_id
  );
end;
$$;

revoke execute on function public.order_tax_event(uuid, uuid, text, jsonb, uuid)
  from public, anon, authenticated, service_role;

-- Normalized MANUAL provider result for one state from manual_tax_rates.
-- Rows with an empty jurisdiction label are the state-level rate.
create or replace function public.manual_provider_result(
  p_company_id uuid,
  p_state text,
  p_as_of date
)
returns jsonb
language plpgsql
stable
security definer
set search_path = public
as $$
declare
  v_jurs jsonb;
begin
  select coalesce(jsonb_agg(jsonb_build_object(
           'name', case when m.jurisdiction = '' then 'STATE' else m.jurisdiction end,
           'code', m.region,
           'type', case when m.jurisdiction = '' then 'STATE' else 'LOCAL' end,
           'answer', 'taxable',
           'rate_bp', m.rate_bp
         ) order by m.jurisdiction), '[]'::jsonb)
    into v_jurs
  from public.manual_tax_rates m
  where m.company_id = p_company_id
    and m.region = upper(p_state)
    and m.effective_from <= p_as_of
    and (m.effective_to is null or m.effective_to >= p_as_of);

  return jsonb_build_array(jsonb_build_object(
    'charge_type', 'GOODS', 'product_id', '1', 'jurisdictions', v_jurs
  ));
end;
$$;

revoke execute on function public.manual_provider_result(uuid, text, date)
  from public, anon, authenticated;

-- Journey tax inputs: lines grouped by delivery/pickup address group.
-- DELIVERY uses ship_to then the customer's primary address; PICKUP:<id>
-- uses that store's address. Exchange-role lines are excluded.
create or replace function public.order_tax_inputs(p_journey_id uuid)
returns jsonb
language plpgsql
stable
security definer
set search_path = public
as $$
declare
  v_j record;
  v_company uuid;
  v_lines jsonb;
  v_groups jsonb;
  v_addr record;
begin
  select j.id, j.store_id, j.customer_id, j.fulfillment_type,
         j.ship_to_address_id, s.company_id
    into v_j
  from public.sleep_journeys j
  join public.stores s on s.id = j.store_id
  where j.id = p_journey_id;
  if v_j.id is null then
    return null;
  end if;
  v_company := v_j.company_id;

  select coalesce(jsonb_agg(jsonb_build_object(
           'line_id', li.id,
           'charge_type', li.charge_type,
           'quantity', li.quantity,
           'unit_price_cents', round(li.unit_price * 100)::integer,
           'address_group',
             case
               when coalesce(li.fulfillment_type_override, v_j.fulfillment_type) = 'pickup'
                 then 'PICKUP:' || coalesce(li.pickup_location_id, v_j.store_id)::text
               else 'DELIVERY'
             end
         ) order by li.id), '[]'::jsonb)
    into v_lines
  from public.journey_line_items li
  where li.journey_id = p_journey_id
    and li.exchange_line_role is null;

  -- One group row per distinct address group. Delivery uses ship_to then
  -- the customer's primary address (0 rows tolerated: the group still
  -- exists with a null state, which downstream flags NO_ADDRESS). Pickup
  -- groups carry their store's address; the store id is the group suffix.
  with gs as (
    select distinct l ->> 'address_group' as g
    from jsonb_array_elements(v_lines) l
  )
  select coalesce(jsonb_agg(jsonb_build_object(
           'group', gs.g,
           'state', case when gs.g = 'DELIVERY' then va.state else ps.state end,
           'address', case
             when gs.g = 'DELIVERY' then jsonb_build_object(
               'street', va.street_address,
               'line2', va.street_address_line_2,
               'city', va.city,
               'state', va.state,
               'zip', va.zip_code
             )
             else jsonb_build_object(
               'street', ps.street_address,
               'city', ps.city,
               'state', ps.state,
               'zip', ps.zip_code
             )
           end,
           'store_id', ps.id,
           'verified', case when gs.g = 'DELIVERY'
                            then coalesce(va.verified, false)
                            else true end
         ) order by gs.g), '[]'::jsonb)
    into v_groups
  from gs
  left join lateral (
    select a.street_address, a.street_address_line_2, a.city, a.state,
           a.zip_code,
           exists (
             select 1
             from public.address_verifications av
             where av.company_id = v_company
               and av.street_norm = public.normalize_address_part(a.street_address)
               and av.line2_norm = public.normalize_address_part(a.street_address_line_2)
               and av.city_norm = public.normalize_address_part(a.city)
               and av.state_norm = public.normalize_address_part(a.state)
               and av.zip5 = left(coalesce(a.zip_code, ''), 5)
               and coalesce(av.verified_at, av.updated_at) is not null
           ) as verified
    from (
      select ca.street_address, ca.street_address_line_2, ca.city,
             ca.state, ca.zip_code
      from public.customer_addresses ca
      where ca.id = v_j.ship_to_address_id
      union all
      select c.street_address, c.street_address_line_2, c.city,
             c.state, c.zip_code
      from public.customers c
      where c.id = v_j.customer_id
        and v_j.ship_to_address_id is null
      limit 1
    ) a
  ) va on gs.g = 'DELIVERY'
  left join lateral (
    select s2.id, s2.street_address, s2.city, s2.state, s2.zip_code
    from public.stores s2
    where s2.id = case when gs.g like 'PICKUP:%'
                       then substring(gs.g from 8)::uuid end
  ) ps on gs.g like 'PICKUP:%';

  return jsonb_build_object(
    'company_id', v_company,
    'lines', v_lines,
    'groups', v_groups
  );
end;
$$;

revoke execute on function public.order_tax_inputs(uuid)
  from public, anon, authenticated;

-- ----------------------------------------------------------------------------
-- THE ONE CALCULATION (pure, no writes)
-- ----------------------------------------------------------------------------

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
  v_eff_rate integer;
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
          'rate_bp', coalesce((v_jur.value ->> 'rate_bp')::integer, 0),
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

-- ----------------------------------------------------------------------------
-- Persisting apply. Core is shared by apply_order_tax (service_role,
-- provider results supplied by app code) and recalculate_order_tax_manual
-- (authenticated, manual rates only).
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
        'rate_bp', (v_snap.manual_override ->> 'rate_bp')::integer,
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
         (t ->> 'rate_bp')::integer, (t ->> 'tax_cents')::integer,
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
        r.charge_type || r.rule || coalesce(r.fixed_rate_bp::text, '')
          || coalesce(r.provider_product_id, '') || r.updated_at::text,
        '|' order by r.charge_type)
      from public.charge_type_tax_rules r
      where r.company_id = v_company
    ), '')
    || '#' || coalesce((
      select string_agg(o.region || o.rule
          || coalesce(o.fixed_rate_bp::text, ''), '|' order by o.region)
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

-- The only persistence path for a provider result. Service role only:
-- no authenticated function ever accepts one for writing.
create or replace function public.apply_order_tax(
  p_journey_id uuid,
  p_provider_results jsonb,
  p_as_of date default current_date
)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_provider text;
begin
  select coalesce(
    nullif(p_provider_results ->> 'provider', ''),
    ts.default_provider, 'TTR'
  ) into v_provider
  from public.sleep_journeys j
  join public.stores s on s.id = j.store_id
  left join public.company_tax_settings ts on ts.company_id = s.company_id
  where j.id = p_journey_id;

  return public.apply_order_tax_core(
    p_journey_id,
    p_provider_results -> 'groups',
    v_provider,
    p_provider_results,
    coalesce(p_as_of, current_date)
  );
end;
$$;

revoke execute on function public.apply_order_tax(uuid, jsonb, date)
  from public, anon, authenticated;
grant execute on function public.apply_order_tax(uuid, jsonb, date)
  to service_role;

-- Manual-rate recalculation for staff: same persistence path, but the
-- provider result is built in SQL from manual_tax_rates.
create or replace function public.recalculate_order_tax_manual(
  p_journey_id uuid,
  p_as_of date default current_date
)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_company uuid;
  v_inputs jsonb;
  v_groups jsonb;
begin
  select s.company_id into v_company
  from public.sleep_journeys j
  join public.stores s on s.id = j.store_id
  where j.id = p_journey_id;
  if v_company is null or not public.is_own_company(v_company) then
    raise exception 'journey not found';
  end if;

  v_inputs := public.order_tax_inputs(p_journey_id);

  select coalesce(jsonb_agg(jsonb_build_object(
           'group', g ->> 'group',
           'state', g ->> 'state',
           'results', case when g ->> 'state' is null then '[]'::jsonb
                           else public.manual_provider_result(
                             v_company, g ->> 'state', p_as_of) end,
           'error', case when g ->> 'state' is null then 'NO_ADDRESS'
                         else null end
         ) order by g ->> 'group'), '[]'::jsonb)
    into v_groups
  from jsonb_array_elements(v_inputs -> 'groups') g;

  return public.apply_order_tax_core(
    p_journey_id, v_groups, 'MANUAL', null, coalesce(p_as_of, current_date)
  );
end;
$$;

revoke execute on function public.recalculate_order_tax_manual(uuid, date)
  from public, anon;
grant execute on function public.recalculate_order_tax_manual(uuid, date)
  to authenticated;

-- Preview: same calculation, nothing persisted, result informational.
create or replace function public.preview_order_tax(
  p_lines jsonb,
  p_address jsonb,
  p_provider_results jsonb,
  p_exempt boolean default false
)
returns jsonb
language plpgsql
stable
security definer
set search_path = public
as $$
declare
  v_company uuid;
  v_state text;
  v_groups jsonb;
  v_lines jsonb;
begin
  select s.company_id into v_company
  from public.employees e
  join public.stores s on s.id = e.home_store_id
  where e.auth_user_id = auth.uid()
    and e.is_active;
  if v_company is null then
    raise exception 'no company for caller';
  end if;

  v_state := upper(p_address ->> 'state');
  v_lines := (
    select coalesce(jsonb_agg(
             jsonb_set(l, '{address_group}',
               to_jsonb(coalesce(l ->> 'address_group', 'DELIVERY')))
           ), '[]'::jsonb)
    from jsonb_array_elements(coalesce(p_lines, '[]'::jsonb)) l
  );
  v_groups := jsonb_build_array(jsonb_build_object(
    'group', 'DELIVERY',
    'state', v_state,
    'results', case
      when jsonb_typeof(p_provider_results) = 'array'
        then p_provider_results
      else coalesce(p_provider_results -> 'results', '[]'::jsonb)
    end,
    'error', case
      when jsonb_typeof(p_provider_results) = 'object'
        then p_provider_results ->> 'error'
      else null
    end
  ));

  return public.calculate_order_tax(
    v_company, v_lines, v_groups, coalesce(p_exempt, false), current_date
  ) || jsonb_build_object('preview', true);
end;
$$;

revoke execute on function public.preview_order_tax(jsonb, jsonb, jsonb, boolean)
  from public, anon;
grant execute on function public.preview_order_tax(jsonb, jsonb, jsonb, boolean)
  to authenticated;

-- ----------------------------------------------------------------------------
-- Reads
-- ----------------------------------------------------------------------------

create or replace function public.journey_amount_due(p_journey_id uuid)
returns numeric
language plpgsql
stable
security definer
set search_path = public
as $$
declare
  v_price numeric;
  v_tax integer;
  v_fees integer;
begin
  select coalesce(j.price, 0) into v_price
  from public.sleep_journeys j
  where j.id = p_journey_id;
  if v_price is null then
    return null;
  end if;

  select coalesce(s.tax_total_cents, 0) into v_tax
  from public.order_tax_snapshots s
  where s.journey_id = p_journey_id;

  select coalesce(sum(f.charged_cents), 0) into v_fees
  from public.order_delivery_fees f
  where f.journey_id = p_journey_id
    and f.voided_at is null;

  return round(
    v_price + (coalesce(v_tax, 0) + coalesce(v_fees, 0)) / 100.0, 2
  );
end;
$$;

revoke execute on function public.journey_amount_due(uuid)
  from public, anon;
grant execute on function public.journey_amount_due(uuid)
  to authenticated, service_role;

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
          r.charge_type || r.rule || coalesce(r.fixed_rate_bp::text, '')
            || coalesce(r.provider_product_id, '') || r.updated_at::text,
          '|' order by r.charge_type)
        from public.charge_type_tax_rules r
        where r.company_id = v_company
      ), '')
      || '#' || coalesce((
        select string_agg(o.region || o.rule
            || coalesce(o.fixed_rate_bp::text, ''), '|' order by o.region)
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

-- ----------------------------------------------------------------------------
-- Exempt state (T2 addendum: reason-driven rules)
-- ----------------------------------------------------------------------------

create or replace function public.set_order_tax_exempt(
  p_journey_id uuid,
  p_exempt boolean,
  p_reason_id uuid default null,
  p_certificate_number text default null,
  p_note text default null
)
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  v_company uuid;
  v_emp uuid;
  v_snap record;
  v_reason record;
begin
  select s.company_id into v_company
  from public.sleep_journeys j
  join public.stores s on s.id = j.store_id
  where j.id = p_journey_id;
  if v_company is null or not public.is_own_company(v_company) then
    raise exception 'journey not found';
  end if;

  select e.id into v_emp
  from public.employees e
  where e.auth_user_id = auth.uid()
    and e.is_active;

  select * into v_snap
  from public.order_tax_snapshots s
  where s.journey_id = p_journey_id;

  if v_snap.frozen_at is not null then
    raise exception 'The tax snapshot is frozen';
  end if;

  if p_exempt then
    if p_reason_id is null then
      raise exception 'an exempt reason is required';
    end if;
    select * into v_reason
    from public.tax_exempt_reasons r
    where r.id = p_reason_id
      and r.company_id = v_company
      and r.active;
    if v_reason.id is null then
      raise exception 'exempt reason not found';
    end if;
    if v_reason.requires_manager
       and not public.has_permission('tax.exempt') then
      raise exception 'You do not have permission to use this exempt reason';
    end if;
    if v_reason.kind = 'PARTNER_RESALE'
       and not v_reason.partner_certificate_on_file
       and v_reason.certificate_id is null
       and not exists (
         select 1
         from public.customer_exemption_certificates c
         where c.company_id = v_company
           and c.customer_id is null
           and c.partner_name = v_reason.partner_name
       ) then
      raise exception 'The partner resale certificate is not on file';
    end if;
    if v_reason.requires_certificate_number
       and nullif(btrim(coalesce(p_certificate_number, '')), '') is null then
      raise exception 'a certificate number is required';
    end if;
    if v_reason.requires_note
       and nullif(btrim(coalesce(p_note, '')), '') is null then
      raise exception 'a note is required';
    end if;
  end if;

  insert into public.order_tax_snapshots (
    journey_id, company_id, exempt, exempt_reason_id,
    certificate_number, exempt_note, exempted_by, exempted_at, status
  ) values (
    p_journey_id, v_company, p_exempt,
    case when p_exempt then p_reason_id end,
    case when p_exempt then nullif(btrim(p_certificate_number), '') end,
    case when p_exempt then p_note end,
    case when p_exempt then v_emp end,
    case when p_exempt then now() end,
    case when p_exempt then 'EXEMPT' else 'NEEDS_RECALC' end
  )
  on conflict (journey_id) do update set
    exempt = excluded.exempt,
    exempt_reason_id = excluded.exempt_reason_id,
    certificate_number = excluded.certificate_number,
    exempt_note = excluded.exempt_note,
    exempted_by = excluded.exempted_by,
    exempted_at = excluded.exempted_at,
    status = case
      when order_tax_snapshots.frozen_at is not null
        then order_tax_snapshots.status
      else excluded.status
    end,
    -- exempt zeroes the total but keeps all tax rows for reporting
    tax_total_cents = case
      when excluded.exempt then 0
      else order_tax_snapshots.tax_total_cents
    end;

  perform public.order_tax_event(
    v_company, p_journey_id,
    case when p_exempt then 'EXEMPT_SET' else 'EXEMPT_CLEARED' end,
    jsonb_build_object(
      'reason_id', p_reason_id,
      'reason_code', v_reason.code,
      'certificate_number', p_certificate_number,
      'note', p_note
    ),
    v_emp
  );
end;
$$;

revoke execute on function public.set_order_tax_exempt(
  uuid, boolean, uuid, text, text
) from public, anon;
grant execute on function public.set_order_tax_exempt(
  uuid, boolean, uuid, text, text
) to authenticated;

-- ----------------------------------------------------------------------------
-- Manual override, fee waive, freeze, reopen
-- ----------------------------------------------------------------------------

create or replace function public.record_tax_override(
  p_journey_id uuid,
  p_rate_bp integer,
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
         else jsonb_build_object('rate_bp', p_rate_bp, 'reason', p_reason,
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
    jsonb_build_object('rate_bp', p_rate_bp, 'reason', p_reason), v_emp
  );
end;
$$;

revoke execute on function public.record_tax_override(uuid, integer, text)
  from public, anon;
grant execute on function public.record_tax_override(uuid, integer, text)
  to authenticated;

create or replace function public.waive_delivery_fee(
  p_fee_id uuid,
  p_reason text
)
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  v_fee record;
  v_emp uuid;
begin
  if not public.has_permission('tax.waive_fee') then
    raise exception 'You do not have permission to waive fees';
  end if;
  if p_reason is null or btrim(p_reason) = '' then
    raise exception 'a reason is required';
  end if;

  select * into v_fee
  from public.order_delivery_fees f
  where f.id = p_fee_id;
  if v_fee.id is null or not public.is_own_company(v_fee.company_id) then
    raise exception 'fee not found';
  end if;
  if v_fee.voided_at is not null then
    raise exception 'fee is voided';
  end if;

  select e.id into v_emp
  from public.employees e
  where e.auth_user_id = auth.uid() and e.is_active;

  update public.order_delivery_fees f
  set waived = true,
      waive_reason = p_reason,
      waived_by = v_emp,
      charged_cents = 0
  where f.id = p_fee_id;

  perform public.order_tax_event(
    v_fee.company_id, v_fee.journey_id, 'FEE_WAIVED',
    jsonb_build_object(
      'fee_id', p_fee_id, 'label', v_fee.label,
      'amount_cents', v_fee.amount_cents, 'reason', p_reason
    ),
    v_emp
  );
end;
$$;

revoke execute on function public.waive_delivery_fee(uuid, text)
  from public, anon;
grant execute on function public.waive_delivery_fee(uuid, text)
  to authenticated;

create or replace function public.finalize_order_tax(p_journey_id uuid)
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  v_company uuid;
  v_emp uuid;
begin
  select s.company_id into v_company
  from public.sleep_journeys j
  join public.stores s on s.id = j.store_id
  where j.id = p_journey_id;
  if v_company is null or not public.is_own_company(v_company) then
    raise exception 'journey not found';
  end if;
  if not exists (
    select 1 from public.order_tax_snapshots s
    where s.journey_id = p_journey_id
  ) then
    raise exception 'no tax snapshot to finalize';
  end if;

  select e.id into v_emp
  from public.employees e
  where e.auth_user_id = auth.uid() and e.is_active;

  update public.order_tax_snapshots s
  set frozen_at = coalesce(s.frozen_at, now())
  where s.journey_id = p_journey_id;

  perform public.order_tax_event(
    v_company, p_journey_id, 'FROZEN', '{}'::jsonb, v_emp
  );
end;
$$;

revoke execute on function public.finalize_order_tax(uuid)
  from public, anon;
grant execute on function public.finalize_order_tax(uuid)
  to authenticated;

create or replace function public.reopen_order_tax(
  p_journey_id uuid,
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

  update public.order_tax_snapshots s
  set frozen_at = null,
      reopened_at = now(),
      reopened_reason = p_reason,
      status = 'NEEDS_RECALC'
  where s.journey_id = p_journey_id;

  perform public.order_tax_event(
    v_company, p_journey_id, 'REOPENED',
    jsonb_build_object('reason', p_reason), v_emp
  );
end;
$$;

revoke execute on function public.reopen_order_tax(uuid, text)
  from public, anon;
grant execute on function public.reopen_order_tax(uuid, text)
  to authenticated;

-- ----------------------------------------------------------------------------
-- A line change marks the snapshot stale until the next apply. Frozen
-- snapshots stay frozen.
-- ----------------------------------------------------------------------------

create or replace function public.mark_order_tax_stale()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
begin
  update public.order_tax_snapshots s
  set status = 'NEEDS_RECALC'
  where s.journey_id = coalesce(new.journey_id, old.journey_id)
    and s.frozen_at is null
    and s.status <> 'NEEDS_RECALC';
  return coalesce(new, old);
end;
$$;

revoke execute on function public.mark_order_tax_stale()
  from public, anon, authenticated;

drop trigger if exists trg_line_items_tax_stale on public.journey_line_items;
create trigger trg_line_items_tax_stale
  after insert or update or delete on public.journey_line_items
  for each row execute function public.mark_order_tax_stale();

-- ----------------------------------------------------------------------------
-- Exempt reason preset + write RPC
-- ----------------------------------------------------------------------------

create or replace function public.apply_exempt_reasons_preset()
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
  select s.company_id into v_company_id
  from public.employees e
  join public.stores s on s.id = e.home_store_id
  where e.auth_user_id = auth.uid()
    and e.is_active;
  if v_company_id is null then
    raise exception 'no company for caller';
  end if;

  insert into public.tax_exempt_reasons (
    company_id, code, label, kind, requires_certificate_number,
    requires_manager, requires_note, partner_name, sort_order
  ) values
    (v_company_id, 'ACIMA_RESALE', 'Acima resale (lease-to-own)',
     'PARTNER_RESALE', false, false, false, 'Acima', 10),
    (v_company_id, 'NONPROFIT', 'Nonprofit organization',
     'CUSTOMER_CERT', true, false, false, null, 20),
    (v_company_id, 'GOVERNMENT', 'Government entity',
     'CUSTOMER_CERT', true, false, false, null, 30),
    (v_company_id, 'OTHER', 'Other exempt sale',
     'OTHER', false, true, true, null, 90)
  on conflict (company_id, code) do update set
    label = excluded.label,
    kind = excluded.kind,
    requires_certificate_number = excluded.requires_certificate_number,
    requires_manager = excluded.requires_manager,
    requires_note = excluded.requires_note,
    partner_name = excluded.partner_name,
    sort_order = excluded.sort_order;
end;
$$;

revoke execute on function public.apply_exempt_reasons_preset()
  from public, anon;
grant execute on function public.apply_exempt_reasons_preset()
  to authenticated;

create or replace function public.upsert_exempt_reason(
  p_id uuid,
  p_code text,
  p_label text,
  p_kind text,
  p_requires_certificate_number boolean,
  p_requires_manager boolean,
  p_requires_note boolean,
  p_partner_name text,
  p_partner_certificate_on_file boolean,
  p_certificate_id uuid,
  p_active boolean,
  p_sort_order integer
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
  if p_code is null or btrim(p_code) = '' then
    raise exception 'code is required';
  end if;
  if p_label is null or btrim(p_label) = '' then
    raise exception 'label is required';
  end if;
  if p_kind not in ('PARTNER_RESALE', 'CUSTOMER_CERT', 'OTHER') then
    raise exception 'invalid kind';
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
    insert into public.tax_exempt_reasons (
      company_id, code, label, kind, requires_certificate_number,
      requires_manager, requires_note, partner_name,
      partner_certificate_on_file, certificate_id, active, sort_order
    ) values (
      v_company_id, btrim(p_code), btrim(p_label), p_kind,
      coalesce(p_requires_certificate_number, false),
      coalesce(p_requires_manager, false),
      coalesce(p_requires_note, false),
      nullif(btrim(p_partner_name), ''),
      coalesce(p_partner_certificate_on_file, false),
      p_certificate_id,
      coalesce(p_active, true),
      coalesce(p_sort_order, 0)
    )
    on conflict (company_id, code) do update set
      label = excluded.label,
      kind = excluded.kind,
      requires_certificate_number = excluded.requires_certificate_number,
      requires_manager = excluded.requires_manager,
      requires_note = excluded.requires_note,
      partner_name = excluded.partner_name,
      partner_certificate_on_file = excluded.partner_certificate_on_file,
      certificate_id = excluded.certificate_id,
      active = excluded.active,
      sort_order = excluded.sort_order
    returning id into v_id;
  else
    update public.tax_exempt_reasons r set
      label = btrim(p_label),
      kind = p_kind,
      requires_certificate_number = coalesce(p_requires_certificate_number, false),
      requires_manager = coalesce(p_requires_manager, false),
      requires_note = coalesce(p_requires_note, false),
      partner_name = nullif(btrim(p_partner_name), ''),
      partner_certificate_on_file = coalesce(p_partner_certificate_on_file, false),
      certificate_id = p_certificate_id,
      active = coalesce(p_active, true),
      sort_order = coalesce(p_sort_order, 0)
    where r.id = p_id
      and r.company_id = v_company_id
    returning r.id into v_id;
    if v_id is null then
      raise exception 'reason not found';
    end if;
  end if;
  return v_id;
end;
$$;

revoke execute on function public.upsert_exempt_reason(
  uuid, text, text, text, boolean, boolean, boolean, text, boolean, uuid, boolean, integer
) from public, anon;
grant execute on function public.upsert_exempt_reason(
  uuid, text, text, text, boolean, boolean, boolean, text, boolean, uuid, boolean, integer
) to authenticated;

-- ----------------------------------------------------------------------------
-- Certificates: partner_name support. list_exemption_certificates gets
-- the new output column (it was created in 191 and has no callers yet),
-- and a 9-parameter upsert overload accepts p_partner_name for
-- company-held partner certificates.
-- ----------------------------------------------------------------------------

drop function if exists public.list_exemption_certificates(uuid);
create function public.list_exemption_certificates(p_customer_id uuid)
returns table (
  id uuid,
  customer_id uuid,
  partner_name text,
  cert_type text,
  cert_number text,
  state text,
  expires_on date,
  scope text,
  document_path text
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
    select c.id, c.customer_id, c.partner_name, c.cert_type,
           c.cert_number, c.state, c.expires_on, c.scope, c.document_path
    from public.customer_exemption_certificates c
    where c.company_id = v_company_id
      and (p_customer_id is null or c.customer_id = p_customer_id)
    order by c.customer_id, c.partner_name, c.state;
end;
$$;

revoke execute on function public.list_exemption_certificates(uuid)
  from public, anon;
grant execute on function public.list_exemption_certificates(uuid)
  to authenticated;

create or replace function public.upsert_exemption_certificate(
  p_id uuid,
  p_customer_id uuid,
  p_cert_type text,
  p_cert_number text,
  p_state text,
  p_expires_on date,
  p_scope text,
  p_document_path text,
  p_partner_name text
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
  if p_customer_id is null and nullif(btrim(coalesce(p_partner_name, '')), '') is null then
    raise exception 'customer_id or partner_name is required';
  end if;
  if p_cert_type is null or btrim(p_cert_type) = '' then
    raise exception 'cert_type is required';
  end if;
  if p_scope is not null and p_scope not in ('ALL', 'GOODS_ONLY', 'SPECIFIC') then
    raise exception 'invalid scope';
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
    insert into public.customer_exemption_certificates (
      company_id, customer_id, partner_name, cert_type, cert_number,
      state, expires_on, scope, document_path, created_by
    )
    select v_company_id, p_customer_id, nullif(btrim(p_partner_name), ''),
           btrim(p_cert_type), p_cert_number,
           nullif(upper(btrim(p_state)), ''), p_expires_on,
           coalesce(p_scope, 'ALL'), p_document_path, e.id
    from public.employees e
    where e.auth_user_id = auth.uid() and e.is_active
    returning id into v_id;
  else
    update public.customer_exemption_certificates c set
      customer_id = p_customer_id,
      partner_name = nullif(btrim(p_partner_name), ''),
      cert_type = btrim(p_cert_type),
      cert_number = p_cert_number,
      state = nullif(upper(btrim(p_state)), ''),
      expires_on = p_expires_on,
      scope = coalesce(p_scope, 'ALL'),
      document_path = p_document_path
    where c.id = p_id
      and c.company_id = v_company_id
    returning c.id into v_id;
    if v_id is null then
      raise exception 'certificate not found';
    end if;
  end if;
  return v_id;
end;
$$;

revoke execute on function public.upsert_exemption_certificate(
  uuid, uuid, text, text, text, date, text, text, text
) from public, anon;
grant execute on function public.upsert_exemption_certificate(
  uuid, uuid, text, text, text, date, text, text, text
) to authenticated;

-- ----------------------------------------------------------------------------
-- apply_delivery_fee_preset gains the exempt-order flag (T2 addendum):
-- apply_delivery_fee_preset(preset, active, fee_applies_to_exempt).
-- The 191 two-parameter signature delegates so existing calls are
-- unaffected.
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
    v_basis := 'PER_STOP';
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

-- The default on p_active must stay: 191 declared it and CREATE OR
-- REPLACE cannot remove a parameter default.
create or replace function public.apply_delivery_fee_preset(
  p_preset text,
  p_active boolean default false
)
returns uuid
language plpgsql
security definer
set search_path = public
as $$
begin
  return public.apply_delivery_fee_preset(p_preset, p_active, false);
end;
$$;

revoke execute on function public.apply_delivery_fee_preset(text, boolean)
  from public, anon;
grant execute on function public.apply_delivery_fee_preset(text, boolean)
  to authenticated;

-- ----------------------------------------------------------------------------
-- Final check: one row of booleans. Expected:
-- apply_order_tax NOT executable by authenticated; the internal calc and
-- inputs not executable by authenticated; preview/view/exempt/waive and
-- the amount-due read executable.
-- ----------------------------------------------------------------------------

select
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
    'authenticated', 'public.order_tax_inputs(uuid)', 'execute'
  ) as inputs_exec_auth,
  has_function_privilege(
    'authenticated', 'public.preview_order_tax(jsonb, jsonb, jsonb, boolean)',
    'execute'
  ) as preview_exec,
  has_function_privilege(
    'authenticated', 'public.journey_tax_view(uuid)', 'execute'
  ) as view_exec,
  has_function_privilege(
    'authenticated', 'public.journey_amount_due(uuid)', 'execute'
  ) as due_exec,
  has_function_privilege(
    'authenticated', 'public.set_order_tax_exempt(uuid, boolean, uuid, text, text)',
    'execute'
  ) as exempt_exec,
  has_function_privilege(
    'authenticated', 'public.waive_delivery_fee(uuid, text)', 'execute'
  ) as waive_exec;
