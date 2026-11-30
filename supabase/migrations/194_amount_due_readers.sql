-- 194_amount_due_readers.sql
--
-- T3a: paid-in-full readers switch from sleep_journeys.price (pre-tax
-- merchandise total) to journey_amount_due_cents (price + snapshot tax +
-- non-voided delivery fee charges), compared in whole cents so float
-- dust can never shift a boundary. With no snapshot, amount due equals
-- round(price*100) exactly, so every reader behaves identically to the
-- pre-194 code.
--
-- What changes:
--   1. journey_amount_due_cents(uuid): integer wrapper over
--      journey_amount_due. Same privileges as journey_amount_due.
--   2. order_tax_inputs_hash(uuid, boolean): internal staleness helper
--      extracting the inputs-hash formula used by apply_order_tax_core
--      and journey_tax_view, so try_freeze_order_tax does not carry a
--      third copy.
--   3. try_freeze_order_tax(uuid): freezes the snapshot at the moment an
--      order flips to Sold. Called from BOTH Sold-flip sites
--      (derive_journey_state and reevaluate_journey_balance). Never
--      raises; every outcome lands in order_tax_events.
--   4. apply_order_tax_core: a journey already past Quoted (Sold or any
--      later state) with no snapshot returns SOLD_NO_SNAPSHOT and
--      persists nothing.
--   4b. mark_order_tax_stale: bookkeeping-only line updates (cost
--      snapshots, fulfilled units, updated_at) no longer stale the
--      snapshot, so a normal sale can still freeze it.
--   5. Whole-cents paid-vs-due compares replace paid-vs-price compares
--      in record_payment_event, reconcile_payment_event,
--      reevaluate_journey_balance, derive_journey_state,
--      evaluate_journey_inventory and spiff_earn_for_sale (gate only;
--      spiff amounts stay pre-tax).
--   6. journey_updated_to_sold / line_items_changed_balance_due events
--      carry balance_due = amount due minus paid, same shape as today.
--   7. journey_financial_fingerprint: identical output when amount due
--      equals price; amount-due cents join the hash input only when a
--      snapshot makes them differ.
--
-- What does NOT change: price, total_paid, calculate_required_deposit
-- (deposit floor stays on pre-tax price), commission/spiff/bonus bases,
-- written_sales qualifying_order_amount, refund math, exchange gates.
--
-- Rollback: recreate each replaced function from its source migration
-- (listed in each section header) and drop the three new functions.

-- ============================================================================
-- 1. journey_amount_due_cents: the single "what is owed" read, in cents.
--    Same privileges as journey_amount_due (193:1175-1178).
-- ============================================================================

create or replace function public.journey_amount_due_cents(p_journey_id uuid)
returns integer
language sql
stable
security definer
set search_path = public
as $$
  select round(public.journey_amount_due(p_journey_id) * 100)::integer;
$$;

revoke execute on function public.journey_amount_due_cents(uuid)
  from public, anon;
grant execute on function public.journey_amount_due_cents(uuid)
  to authenticated, service_role;

-- ============================================================================
-- 2. order_tax_inputs_hash: the md5 over lines, groups, exempt flag and
--    rule settings. Identical formula to apply_order_tax_core
--    (193:779-804) and journey_tax_view (193:1231-1256). Internal:
--    revoked from every caller-facing role.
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

  return v_hash;
end;
$$;

revoke execute on function public.order_tax_inputs_hash(uuid, boolean)
  from public, anon, authenticated, service_role;

-- ============================================================================
-- 3. try_freeze_order_tax: freeze the snapshot when an order becomes
--    Sold. Eligibility: snapshot exists, is not already frozen, is not
--    stale (same test journey_tax_view reports), status is not
--    NOT_CONFIGURED, and the journey is not an exchange child (exchange
--    tax belongs to a later slice). Eligible snapshots get the exact
--    freeze body finalize_order_tax runs (frozen_at coalesce + FROZEN
--    event) inlined because this path must never raise; every other
--    outcome writes a FREEZE_SKIPPED event with the reason. Internal:
--    no caller-facing grants.
-- ============================================================================

create or replace function public.try_freeze_order_tax(p_journey_id uuid)
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  v_company uuid;
  v_child boolean;
  v_snap record;
  v_hash text;
  v_reason text;
  v_emp uuid;
begin
  select s.company_id, coalesce(j.sale_kind = 'EXCHANGE', false)
    into v_company, v_child
  from public.sleep_journeys j
  join public.stores s on s.id = j.store_id
  where j.id = p_journey_id;

  select e.id into v_emp
  from public.employees e
  where e.auth_user_id = auth.uid() and e.is_active;

  if v_company is null then
    return;
  end if;

  if v_child then
    v_reason := 'EXCHANGE_CHILD';
  else
    select * into v_snap
    from public.order_tax_snapshots s
    where s.journey_id = p_journey_id;

    if v_snap.journey_id is null then
      v_reason := 'NO_SNAPSHOT';
    elsif v_snap.frozen_at is not null then
      v_reason := 'ALREADY_FROZEN';
    elsif v_snap.status = 'NOT_CONFIGURED' then
      v_reason := 'NOT_CONFIGURED';
    else
      v_hash := public.order_tax_inputs_hash(
        p_journey_id, coalesce(v_snap.exempt, false));
      if v_snap.inputs_hash is distinct from v_hash
         or v_snap.status = 'NEEDS_RECALC' then
        v_reason := 'STALE_SNAPSHOT';
      end if;
    end if;
  end if;

  if v_reason is null then
    update public.order_tax_snapshots s
    set frozen_at = coalesce(s.frozen_at, now())
    where s.journey_id = p_journey_id;

    perform public.order_tax_event(
      v_company, p_journey_id, 'FROZEN', '{}'::jsonb, v_emp);
  else
    perform public.order_tax_event(
      v_company, p_journey_id, 'FREEZE_SKIPPED',
      jsonb_build_object('reason', v_reason), v_emp);
  end if;
exception
  when others then
    -- A freeze failure must never block the sale. Record the skip and
    -- swallow; if even the audit insert fails there is nothing to do.
    begin
      perform public.order_tax_event(
        v_company, p_journey_id, 'FREEZE_SKIPPED',
        jsonb_build_object('reason', 'EXCEPTION', 'error', sqlerrm), v_emp);
    exception
      when others then null;
    end;
end;
$$;

revoke execute on function public.try_freeze_order_tax(uuid)
  from public, anon, authenticated, service_role;

-- ============================================================================
-- 4. apply_order_tax_core (from 193:580-982): identical except ONE added
--    guard: an already-Sold journey with no snapshot returns
--    SOLD_NO_SNAPSHOT and persists nothing (sold orders must come in
--    through try_freeze_order_tax on an existing snapshot, never get a
--    back-computed one after the fact).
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

-- ============================================================================
-- 4b. mark_order_tax_stale (from 193:1650-1672): identical except an
--     UPDATE that only touches bookkeeping columns (cost snapshots,
--     fulfilled units, updated_at, list price snapshot) no longer marks
--     the snapshot stale. Only columns that feed the tax inputs hash
--     count: journey_id, product_id, item_name, quantity, unit_price,
--     charge_type, fulfillment_type_override, pickup_location_id,
--     exchange_line_role. INSERT and DELETE still mark stale, and the
--     frozen_at guard is unchanged.
-- ============================================================================

create or replace function public.mark_order_tax_stale()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
begin
  if tg_op = 'UPDATE'
     and new.journey_id is not distinct from old.journey_id
     and new.product_id is not distinct from old.product_id
     and new.item_name is not distinct from old.item_name
     and new.quantity is not distinct from old.quantity
     and new.unit_price is not distinct from old.unit_price
     and new.charge_type is not distinct from old.charge_type
     and new.fulfillment_type_override
         is not distinct from old.fulfillment_type_override
     and new.pickup_location_id
         is not distinct from old.pickup_location_id
     and new.exchange_line_role
         is not distinct from old.exchange_line_role
  then
    return new;
  end if;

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

-- ============================================================================
-- 5. journey_financial_fingerprint (from 022:67-77): identical output
--    while amount due equals price; the amount-due cents join the hash
--    input only when a snapshot makes them differ, so approvals written
--    before tax existed stay valid.
-- ============================================================================

create or replace function public.journey_financial_fingerprint(p_journey_id uuid)
returns text
language sql
stable
security invoker
set search_path = public
as $$
  select md5(
    sj.price::text || ':' || public.total_paid(p_journey_id)::text
    || case
         when public.journey_amount_due_cents(p_journey_id)
              is distinct from round(sj.price * 100)::integer
         then ':' || public.journey_amount_due_cents(p_journey_id)::text
         else ''
       end
  )
  from public.sleep_journeys sj
  where sj.id = p_journey_id;
$$;

-- ============================================================================
-- 6. record_payment_event (from 022:285-419): identical except the
--    completed-vs-deposit typing compare moves to whole cents against
--    journey_amount_due_cents. The deposit floor still uses
--    calculate_required_deposit on pre-tax price.
-- ============================================================================

create or replace function public.record_payment_event(
  p_journey_id uuid,
  p_event_data jsonb,
  p_idempotency_key text,
  p_outcome text,
  p_actor_id text default 'system',
  p_deposit_approval_id uuid default null
)
returns uuid
language plpgsql
security definer
set search_path = public
as $$
declare
  existing_id uuid;
  unresolved_unknown uuid;
  new_id uuid;
  v_outcome public.payment_outcome;
  v_event_type public.journey_event_type;
  v_amount numeric;
  v_running numeric;
  v_total_cents integer;
  v_due_cents integer;
  v_required numeric;
  v_fingerprint text;
  v_approval_status text;
  v_approval_min numeric;
  v_approval_fingerprint text;
  v_approval_journey uuid;
  v_consumed_exists boolean;
begin
  v_outcome := p_outcome::public.payment_outcome;
  v_amount := coalesce((p_event_data->>'amount')::numeric, 0);

  if v_amount <= 0 then
    raise exception 'Payment amount must be greater than zero';
  end if;

  if not public.is_journey_visible(p_journey_id) then
    raise exception 'Not authorized to record a payment for this journey';
  end if;

  select id into existing_id
  from public.journey_events
  where idempotency_key = p_idempotency_key;

  if existing_id is not null then
    return existing_id;
  end if;

  select id into unresolved_unknown
  from public.journey_events
  where journey_id = p_journey_id
    and event_type in ('deposit_received', 'payment_completed')
    and outcome = 'UNKNOWN'
  limit 1;

  if unresolved_unknown is not null then
    raise exception 'This order has an unresolved payment. Reconcile it before recording a new payment.';
  end if;

  v_required := public.calculate_required_deposit(p_journey_id);
  v_running := public.total_paid(p_journey_id);

  if p_deposit_approval_id is not null then
    v_fingerprint := public.journey_financial_fingerprint(p_journey_id);

    with consumed as (
      update public.deposit_approval_requests
      set status = 'consumed'
      where id = p_deposit_approval_id
        and entity_id = p_journey_id
        and status = 'approved'
        and journey_financial_fingerprint = v_fingerprint
      returning proposed_payment_amount, journey_financial_fingerprint, entity_id
    )
    select proposed_payment_amount, journey_financial_fingerprint, entity_id
    into v_approval_min, v_approval_fingerprint, v_approval_journey
    from consumed;

    if v_approval_journey is null then
      raise exception 'Deposit approval is not approved, was already consumed, the journey changed, or does not belong to this journey';
    end if;

    if v_amount < v_approval_min then
      raise exception 'Payment is below the approved minimum exception amount';
    end if;
  else
    select exists (
      select 1
      from public.deposit_approval_requests
      where entity_id = p_journey_id
        and status = 'consumed'
    ) into v_consumed_exists;

    if not v_consumed_exists and (v_running + v_amount) < v_required then
      raise exception 'Payment is below the required deposit. Request an exception first.';
    end if;
  end if;

  -- m194: paid-in-full is judged against the amount due (price + tax +
  -- fees) in whole cents, not the pre-tax price.
  v_due_cents := public.journey_amount_due_cents(p_journey_id);
  v_total_cents := round(v_running * 100)::integer
                 + round(v_amount * 100)::integer;

  if v_total_cents >= v_due_cents then
    v_event_type := 'payment_completed';
  else
    v_event_type := 'deposit_received';
  end if;

  insert into public.journey_events (
    journey_id,
    event_type,
    event_data,
    triggered_by,
    outcome,
    idempotency_key
  ) values (
    p_journey_id,
    v_event_type,
    p_event_data,
    p_actor_id,
    v_outcome,
    p_idempotency_key
  )
  returning id into new_id;

  if v_outcome = 'SUCCEEDED' and v_amount > 0 then
    perform public.ensure_written_sale_established(p_journey_id, new_id);
  end if;

  return new_id;
end;
$$;

-- ============================================================================
-- 7. reconcile_payment_event (from 098:392-489): identical except the
--    SUCCEEDED retype compare moves to whole cents against
--    journey_amount_due_cents.
-- ============================================================================

create or replace function public.reconcile_payment_event(
  p_event_id uuid, p_new_outcome text, p_source text default 'manual',
  p_actor_id text default 'system', p_notes text default null
)
returns uuid language plpgsql security definer set search_path = public
as $$
declare
  v_current public.payment_outcome; v_current_event_type public.journey_event_type;
  v_journey_id uuid; v_event_data jsonb; v_created_at timestamptz;
  v_log_id uuid; v_new public.payment_outcome; v_new_event_type public.journey_event_type;
  v_amount numeric; v_running numeric; v_total_cents integer;
  v_due_cents integer;
  v_emp_id uuid; v_store_rec public.stores%rowtype;
  v_follow_up_due timestamptz; v_max_due timestamptz;
begin
  select je.outcome, je.event_type, je.journey_id, je.event_data, je.created_at
  into v_current, v_current_event_type, v_journey_id, v_event_data, v_created_at
  from public.journey_events je where je.id = p_event_id;
  if v_current is null then raise exception 'Payment event not found'; end if;
  if not exists (
    select 1 from public.employees e
    join public.stores es on es.id = e.home_store_id
    join public.sleep_journeys sj on sj.id = v_journey_id
    join public.stores js on js.id = sj.store_id
    where e.auth_user_id = auth.uid() and es.company_id = js.company_id
      and e.role::text in ('owner', 'admin', 'manager')
  ) then raise exception 'Only owner, admin, or manager may reconcile this payment'; end if;
  select id into v_emp_id from public.employees where auth_user_id = auth.uid();
  v_new := p_new_outcome::public.payment_outcome;
  v_new_event_type := v_current_event_type;

  if v_current = v_new then
    insert into public.payment_reconciliation_events (
      payment_id, previous_outcome, new_outcome, previous_event_type,
      new_event_type, reconciliation_source, actor_id, notes
    ) values (p_event_id, v_current, v_new, v_current_event_type,
      v_new_event_type, p_source, p_actor_id, p_notes) returning id into v_log_id;
    return p_event_id;
  end if;

  -- Refunds recorded against this payment must be voided before its
  -- outcome can move to anything but SUCCEEDED — otherwise they keep
  -- subtracting in total_paid while the payment no longer counts, and
  -- net paid goes negative.
  if v_new <> 'SUCCEEDED' and exists (
    select 1 from public.journey_events je
    where je.journey_id = v_journey_id
      and je.event_type = 'payment_refunded'
      and je.outcome = 'SUCCEEDED'
      and je.event_data->>'refunds_payment_id' = p_event_id::text
  ) then
    raise exception 'Void the refunds on this payment first.';
  end if;

  if v_new = 'SUCCEEDED' then
    v_amount := coalesce((v_event_data->>'amount')::numeric, 0);
    v_running := public.total_paid(v_journey_id);
    -- m194: the retype compare is against amount due in whole cents.
    v_due_cents := public.journey_amount_due_cents(v_journey_id);
    v_total_cents := round(v_running * 100)::integer
                   + round(v_amount * 100)::integer;
    if v_total_cents >= v_due_cents then v_new_event_type := 'payment_completed';
    else v_new_event_type := 'deposit_received'; end if;
  end if;

  update public.journey_events set outcome = v_new,
    event_type = v_new_event_type, reconciled_at = now() where id = p_event_id;

  insert into public.payment_reconciliation_events (
    payment_id, previous_outcome, new_outcome, previous_event_type,
    new_event_type, reconciliation_source, actor_id, notes
  ) values (p_event_id, v_current, v_new, v_current_event_type,
    v_new_event_type, p_source, p_actor_id, p_notes) returning id into v_log_id;

  if v_new = 'SUCCEEDED' then
    perform public.ensure_written_sale_established(v_journey_id, p_event_id);
    perform public.reevaluate_journey_balance(v_journey_id);
    perform public.evaluate_journey_inventory(v_journey_id);

    if v_new_event_type = 'payment_completed' then
      update public.follow_ups set completed_at = now()
      where journey_id = v_journey_id and completed_at is null;
    elsif v_new_event_type = 'deposit_received' then
      select * into v_store_rec from public.stores
      where id = (select store_id from public.sleep_journeys where id = v_journey_id);
      v_follow_up_due := v_created_at + (v_store_rec.deposit_follow_up_default_days || ' days')::interval;
      v_max_due := v_created_at + (v_store_rec.deposit_follow_up_max_days || ' days')::interval;
      if v_event_data->>'follow_up_due_at' is not null then
        begin v_follow_up_due := (v_event_data->>'follow_up_due_at')::timestamptz;
        exception when others then
          v_follow_up_due := v_created_at + (v_store_rec.deposit_follow_up_default_days || ' days')::interval;
        end;
        if v_follow_up_due > v_max_due then v_follow_up_due := v_max_due; end if;
        if v_follow_up_due < v_created_at then v_follow_up_due := v_created_at; end if;
      end if;
      insert into public.follow_ups (journey_id, employee_id, type, due_at, notes)
      values (v_journey_id, v_emp_id, 'deposit', v_follow_up_due, 'Deposit follow-up: balance due');
    end if;
  end if;
  return p_event_id;
end;
$$;

-- ============================================================================
-- 8. reevaluate_journey_balance (from 098:38-126): identical except the
--    paid-vs-owed compare uses whole cents, balance_due is amount due
--    minus paid, and a Sold flip runs try_freeze_order_tax.
-- ============================================================================

create or replace function public.reevaluate_journey_balance(
  p_journey_id uuid,
  p_release_inventory boolean default true
)
returns void language plpgsql security definer set search_path = public
as $$
declare
  v_current public.journey_state;
  v_price numeric;
  v_paid numeric;
  v_paid_cents integer;
  v_due_cents integer;
  v_new_state public.journey_state;
  v_emp_id text;
begin
  select current_state, price into v_current, v_price
  from public.sleep_journeys where id = p_journey_id;

  if v_price is null or v_current not in (
    'Quoted'::public.journey_state,
    'Sold'::public.journey_state,
    'Waiting for Inventory'::public.journey_state,
    'Ready to Schedule'::public.journey_state
  ) then return; end if;

  -- No line items: a $0 order is not a sale and has no balance to enforce.
  -- Prevents emptying an order from flipping Quoted -> Sold via
  -- journey_updated_to_sold with price 0.
  if not exists (
    select 1 from public.journey_line_items where journey_id = p_journey_id
  ) then
    return;
  end if;

  select id::text into v_emp_id from public.employees where auth_user_id = auth.uid();
  v_paid := public.total_paid(p_journey_id);
  -- m194: owed is the amount due (price + tax + fees) in whole cents.
  v_paid_cents := round(v_paid * 100)::integer;
  v_due_cents := public.journey_amount_due_cents(p_journey_id);

  if v_current in (
    'Waiting for Inventory'::public.journey_state,
    'Ready to Schedule'::public.journey_state
  ) and v_paid_cents >= v_due_cents then return; end if;

  if v_paid_cents >= v_due_cents then
    v_new_state := 'Sold'::public.journey_state;
  else
    v_new_state := 'Quoted'::public.journey_state;
  end if;

  if v_new_state = v_current then
    -- A Journey already in Quoted must not retain a stale ready indicator.
    -- Gated on p_release_inventory: a refund keeps the reservation, so the
    -- ready flag remains honest and nothing is released.
    if v_new_state = 'Quoted'::public.journey_state and p_release_inventory then
      update public.sleep_journeys
      set inventory_ready_notified_at = null
      where id = p_journey_id and inventory_ready_notified_at is not null;
      perform public.supersede_journey_inventory_reservations(p_journey_id);
    end if;
    return;
  end if;

  update public.sleep_journeys
  set current_state = v_new_state,
      inventory_ready_notified_at = case
        when v_new_state = 'Quoted'::public.journey_state then null
        else inventory_ready_notified_at
      end,
      updated_at = now()
  where id = p_journey_id;

  if v_new_state = 'Sold' then
    -- m194: the sale just completed; freeze the tax snapshot now.
    perform public.try_freeze_order_tax(p_journey_id);
    insert into public.journey_events (journey_id, event_type, event_data, triggered_by)
    values (
      p_journey_id, 'journey_updated_to_sold',
      jsonb_build_object('total_paid', v_paid, 'price', v_price,
        'balance_due', v_due_cents / 100.0 - v_paid),
      coalesce(v_emp_id, 'system')
    );
  else
    insert into public.journey_events (journey_id, event_type, event_data, triggered_by)
    values (
      p_journey_id, 'line_items_changed_balance_due',
      jsonb_build_object('total_paid', v_paid, 'price', v_price,
        'balance_due', v_due_cents / 100.0 - v_paid),
      coalesce(v_emp_id, 'system')
    );
    -- Gated on p_release_inventory: a refund keeps the reservation.
    if p_release_inventory then
      perform public.supersede_journey_inventory_reservations(p_journey_id);
    end if;
  end if;
end;
$$;

-- ============================================================================
-- 9. derive_journey_state (from 129:269-528): identical except the
--    paid-in-full compare uses whole cents against
--    journey_amount_due_cents and a Sold target runs
--    try_freeze_order_tax.
-- ============================================================================

create or replace function public.derive_journey_state()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
declare
  target public.journey_state;
  journey_price numeric;
  paid numeric;
  v_paid_cents integer;
  v_due_cents integer;
  new_price numeric;
  store_rec public.stores%rowtype;
  emp_id uuid;
  follow_up_due timestamptz;
  max_due timestamptz;
  cadence int;
  v_written_sale_id uuid;
  v_previous_committed numeric;
  v_new_committed numeric;
  v_adjustment numeric;
  v_stop_id uuid;
  v_stop_company uuid;
  v_stop_date date;
  v_stop_actor uuid;
  v_prev_state public.journey_state;
begin
  select id into emp_id
  from public.employees
  where auth_user_id = auth.uid();

  if new.event_type = 'journey_cancelled' then
    update public.sleep_journeys
    set cancelled_at = now(),
        cancelled_reason = coalesce(new.event_data->>'reason', 'No reason provided'),
        updated_at = now()
    where id = new.journey_id;

    update public.follow_ups
    set completed_at = now()
    where journey_id = new.journey_id
      and completed_at is null;

    select id into v_written_sale_id
    from public.written_sales
    where order_id = new.journey_id;

    if v_written_sale_id is not null then
      v_previous_committed := (
        select ws.qualifying_order_amount + coalesce(sum(wsa.adjustment_amount), 0)
        from public.written_sales ws
        left join public.written_sale_adjustments wsa on wsa.written_sale_id = ws.id
        where ws.id = v_written_sale_id
        group by ws.qualifying_order_amount
      );

      v_new_committed := 0;
      v_adjustment := v_new_committed - v_previous_committed;

      insert into public.written_sale_adjustments (
        written_sale_id,
        tenant_id,
        order_id,
        adjustment_amount,
        previous_qualifying_committed_amount,
        new_qualifying_committed_amount,
        adjustment_type,
        adjustment_reason,
        actor_id
      )
      select
        v_written_sale_id,
        ws.tenant_id,
        new.journey_id,
        v_adjustment,
        v_previous_committed,
        v_new_committed,
        'cancellation',
        coalesce(new.event_data->>'reason', 'No reason provided'),
        new.triggered_by
      from public.written_sales ws
      where ws.id = v_written_sale_id;
    end if;

    -- m129: a cancelled order must not keep a live delivery stop — the
    -- slot frees immediately and the release is logged.
    update public.delivery_stops
    set status = 'CANCELLED',
        cancelled_at = now(),
        cancel_reason = 'Order is no longer scheduled',
        updated_at = now()
    where journey_id = new.journey_id
      and status = 'BOOKED'
    returning id, company_id, delivery_date into v_stop_id, v_stop_company, v_stop_date;

    if v_stop_id is not null then
      insert into public.delivery_stop_events (
        company_id, stop_id, journey_id, action, from_date, reason, actor_id
      ) values (
        v_stop_company, v_stop_id, new.journey_id, 'CANCELLED',
        v_stop_date, 'Order is no longer scheduled', null
      );
    end if;

    return new;
  end if;

  target := public.event_to_state(new.event_type);

  if target is null then
    return new;
  end if;

  if new.event_type in ('deposit_received', 'payment_completed') then
    if new.outcome = 'SUCCEEDED' then
      select price into journey_price
      from public.sleep_journeys
      where id = new.journey_id;

      paid := public.total_paid(new.journey_id);
      -- m194: paid-in-full is judged against the amount due in whole
      -- cents; with no snapshot that equals round(price*100).
      v_due_cents := public.journey_amount_due_cents(new.journey_id);
      v_paid_cents := round(paid * 100)::integer;

      if journey_price is not null and v_paid_cents >= v_due_cents then
        target := 'Sold'::public.journey_state;
      else
        target := 'Quoted'::public.journey_state;
      end if;
    else
      target := 'Quoted'::public.journey_state;
    end if;
  end if;

  if new.event_type in ('quote_created', 'quote_sent')
    and new.event_data->>'amount' ~ '^[0-9]+(\.[0-9]+)?$'
  then
    new_price := (new.event_data->>'amount')::numeric;
  end if;

  -- m129: capture the state BEFORE this event moves it — needed below
  -- to release a stop when the order leaves Scheduled.
  select current_state into v_prev_state
  from public.sleep_journeys
  where id = new.journey_id;

  update public.sleep_journeys
  set current_state = target,
      price = coalesce(price, new_price),
      updated_at = now()
  where id = new.journey_id;

  if target = 'Sold'::public.journey_state then
    -- m194: the order just became Sold; freeze the tax snapshot now.
    perform public.try_freeze_order_tax(new.journey_id);
    update public.follow_ups
    set completed_at = now()
    where journey_id = new.journey_id
      and completed_at is null;
  end if;

  if new.event_type = 'quote_sent' then
    select * into store_rec
    from public.stores
    where id = (select store_id from public.sleep_journeys where id = new.journey_id);

    for cadence in
      select jsonb_array_elements_text(coalesce(store_rec.quote_follow_up_cadence, '[1]'::jsonb))::int
    loop
      insert into public.follow_ups (journey_id, employee_id, type, due_at, notes)
      values (
        new.journey_id,
        emp_id,
        'quote',
        new.created_at + (cadence || ' days')::interval,
        'Quote follow-up (day ' || cadence || ')'
      );
    end loop;
  end if;

  if new.event_type = 'deposit_received' and new.outcome = 'SUCCEEDED' then
    select * into store_rec
    from public.stores
    where id = (select store_id from public.sleep_journeys where id = new.journey_id);

    follow_up_due := new.created_at + (store_rec.deposit_follow_up_default_days || ' days')::interval;
    max_due := new.created_at + (store_rec.deposit_follow_up_max_days || ' days')::interval;

    if new.event_data->>'follow_up_due_at' is not null then
      begin
        follow_up_due := (new.event_data->>'follow_up_due_at')::timestamptz;
      exception when others then
        follow_up_due := new.created_at + (store_rec.deposit_follow_up_default_days || ' days')::interval;
      end;

      if follow_up_due > max_due then
        follow_up_due := max_due;
      end if;
      if follow_up_due < new.created_at then
        follow_up_due := new.created_at;
      end if;
    end if;

    insert into public.follow_ups (journey_id, employee_id, type, due_at, notes)
    values (
      new.journey_id,
      emp_id,
      'deposit',
      follow_up_due,
      'Deposit follow-up: balance due'
    );
  end if;

  -- m129: a BOOKED stop must never outlive the order being Scheduled.
  -- Any event that moves the order OUT of Scheduled (other than the two
  -- delivery lifecycle events, handled separately) cancels the stop and
  -- frees the slot immediately.
  if v_prev_state = 'Scheduled'
     and target is distinct from 'Scheduled'
     and new.event_type not in ('delivery_completed', 'delivery_unscheduled')
  then
    update public.delivery_stops
    set status = 'CANCELLED',
        cancelled_at = now(),
        cancel_reason = 'Order is no longer scheduled',
        updated_at = now()
    where journey_id = new.journey_id
      and status = 'BOOKED'
    returning id, company_id, delivery_date into v_stop_id, v_stop_company, v_stop_date;

    if v_stop_id is not null then
      insert into public.delivery_stop_events (
        company_id, stop_id, journey_id, action, from_date, reason, actor_id
      ) values (
        v_stop_company, v_stop_id, new.journey_id, 'CANCELLED',
        v_stop_date, 'Order is no longer scheduled', null
      );
    end if;
  end if;

  -- m129: Mark Delivered closes the order's open delivery stop and logs
  -- COMPLETED. Orders with no stop (legacy) match nothing.
  if new.event_type = 'delivery_completed' then
    update public.delivery_stops
    set status = 'COMPLETED',
        updated_at = now()
    where journey_id = new.journey_id
      and status = 'BOOKED'
    returning id, company_id, delivery_date into v_stop_id, v_stop_company, v_stop_date;

    if v_stop_id is not null then
      select e.id into v_stop_actor
      from public.employees e
      where e.auth_user_id = auth.uid() and e.is_active;

      insert into public.delivery_stop_events (
        company_id, stop_id, journey_id, action, to_date, actor_id
      ) values (
        v_stop_company, v_stop_id, new.journey_id, 'COMPLETED',
        v_stop_date, v_stop_actor
      );
    end if;
  end if;

  return new;
end;
$$;

-- ============================================================================
-- 10. evaluate_journey_inventory (from 152:60-328): identical except the
--     paid_in_full reservation trigger compares in whole cents against
--     journey_amount_due_cents.
-- ============================================================================

create or replace function public.evaluate_journey_inventory(p_journey_id uuid)
returns void language plpgsql security definer set search_path = public
as $$
declare
  v_journey public.sleep_journeys%rowtype;
  v_company uuid;
  v_trigger text;
  v_paid numeric;
  v_should_run boolean := false;
  v_any_short boolean := false;
  v_req record;
  v_available integer;
  v_needed integer;
  v_outstanding integer;
  v_release integer;
  v_old_state public.journey_state;
  v_new_state public.journey_state;
  v_event_type public.journey_event_type;
begin
  select * into v_journey from public.sleep_journeys where id = p_journey_id for update;
  if not found or v_journey.cancelled_at is not null then return; end if;
  if v_journey.delivered_at is not null then return; end if;

  select company_id into v_company from public.stores where id = v_journey.store_id;
  if v_company is null then return; end if;
  select trigger_type into v_trigger from public.reservation_policies where company_id = v_company;
  v_trigger := coalesce(v_trigger, 'paid_in_full');

  if v_trigger = 'order_creation' then
    v_should_run := exists (select 1 from public.journey_line_items where journey_id = p_journey_id and product_id is not null);
  elsif v_trigger = 'deposit_received' then
    v_should_run := exists (select 1 from public.journey_events where journey_id = p_journey_id and event_type = 'deposit_received' and outcome = 'SUCCEEDED');
  elsif v_trigger = 'order_confirmed' then
    v_should_run := exists (select 1 from public.journey_events where journey_id = p_journey_id and event_type::text = 'order_confirmed');
  else
    v_paid := public.total_paid(p_journey_id);
    -- m194: paid-in-full is judged against the amount due in whole cents.
    v_should_run := v_journey.price is not null
      and round(v_paid * 100)::integer
          >= public.journey_amount_due_cents(p_journey_id);
  end if;
  if not v_should_run then return; end if;

  insert into public.journey_inventory_requirements (journey_id, variant_id, location_id, quantity_required)
  select p_journey_id, effective.variant_id, effective.location_id, sum(effective.quantity)
  from (
    select
      jli.product_id as variant_id,
      jli.quantity,
      case
        when coalesce(jli.fulfillment_type_override, v_journey.fulfillment_type) = 'pickup'
          then coalesce(jli.pickup_location_id, v_journey.store_id)
        else coalesce((select assigned_warehouse_id from public.stores where id = v_journey.store_id), v_journey.store_id)
      end as location_id
    from public.journey_line_items jli
    where jli.journey_id = p_journey_id and jli.product_id is not null
  ) effective
  where not exists (
    select 1 from public.journey_inventory_requirements existing
    where existing.journey_id = p_journey_id
      and existing.variant_id = effective.variant_id
      and existing.location_id = effective.location_id
      and existing.status in ('pending', 'ready')
  )
  group by effective.variant_id, effective.location_id
  on conflict (journey_id, variant_id, location_id)
    where status in ('pending', 'ready') do nothing;

  perform pg_advisory_xact_lock(hashtextextended(p_journey_id::text, 7137));

  -- Supersede active requirements whose (variant_id, location_id) is no
  -- longer in the effective set for the Journey's current line items — e.g.
  -- rows left at the store after fulfillment moved sourcing to the store's
  -- warehouse. Releases their committed quantity under the same
  -- variant:location advisory locks and variant/location ordering as the
  -- reserve loop below, so stale rows can never hold stock or keep the
  -- Journey waiting. Slice 2: release only the unfulfilled remainder;
  -- fulfilled units already surrendered committed stock at handover.
  for v_req in
    select jir.* from public.journey_inventory_requirements jir
    where jir.journey_id = p_journey_id
      and jir.status in ('pending', 'ready')
      and not exists (
        select 1
        from (
          select
            jli.product_id as variant_id,
            case
              when coalesce(jli.fulfillment_type_override, v_journey.fulfillment_type) = 'pickup'
                then coalesce(jli.pickup_location_id, v_journey.store_id)
              else coalesce((select assigned_warehouse_id from public.stores where id = v_journey.store_id), v_journey.store_id)
            end as location_id
          from public.journey_line_items jli
          where jli.journey_id = p_journey_id and jli.product_id is not null
        ) effective
        where effective.variant_id is not distinct from jir.variant_id
          and effective.location_id = jir.location_id
      )
    order by jir.variant_id, jir.location_id
    for update of jir
  loop
    v_release := greatest(v_req.quantity_reserved - v_req.quantity_fulfilled, 0);
    if v_release > 0 then
      perform pg_advisory_xact_lock(hashtextextended(v_req.variant_id::text || ':' || v_req.location_id::text || ':Prime', 7137));
      update public.inventory_positions
      set committed_quantity = greatest(0, committed_quantity - v_release),
          updated_at = now()
      where variant_id = v_req.variant_id
        and location_id = v_req.location_id
        and disposition = 'Prime'
        and sublocation_id is null;
    end if;
    update public.journey_inventory_requirements
    set status = 'superseded'
    where id = v_req.id;
  end loop;

  -- INV-QTY: reconcile surviving active requirements against the current
  -- effective line quantities. The supersede block above already removed
  -- rows whose (variant, location) no longer matches, so every active row
  -- joined here has an effective group. Same effective-location expression
  -- as the insert and supersede blocks; same lock order (journey advisory
  -- held -> requirement rows FOR UPDATE ordered by variant/location ->
  -- variant:location advisory -> position row). created_at is untouched so
  -- the row keeps its FIFO place in evaluate_pending_inventory_for_variant.
  -- Slice 2: reconcile on outstanding units — effective minus fulfilled —
  -- so handed-over units are never re-reserved or re-released.
  for v_req in
    select jir.*, eff.effective_qty
    from public.journey_inventory_requirements jir
    join (
      select
        jli.product_id as variant_id,
        case
          when coalesce(jli.fulfillment_type_override, v_journey.fulfillment_type) = 'pickup'
            then coalesce(jli.pickup_location_id, v_journey.store_id)
          else coalesce((select assigned_warehouse_id from public.stores where id = v_journey.store_id), v_journey.store_id)
        end as location_id,
        sum(jli.quantity) as effective_qty
      from public.journey_line_items jli
      where jli.journey_id = p_journey_id and jli.product_id is not null
      group by 1, 2
    ) eff
      on eff.variant_id is not distinct from jir.variant_id
      and eff.location_id = jir.location_id
    where jir.journey_id = p_journey_id
      and jir.status in ('pending', 'ready')
    order by jir.variant_id, jir.location_id
    for update of jir
  loop
    if v_req.effective_qty <= v_req.quantity_fulfilled then
      -- Everything required is already handed over. Release only the
      -- committed stock still held for unfulfilled units, but keep the row
      -- live: marking it fulfilled here would free the (variant, location)
      -- slot and the next evaluation would insert a fresh full-quantity
      -- requirement and re-reserve units already handed over. Status
      -- 'fulfilled' is written only by consume_journey_inventory_on_delivery
      -- at the closing delivery.
      v_release := greatest(v_req.quantity_reserved - v_req.quantity_fulfilled, 0);
      if v_release > 0 then
        perform pg_advisory_xact_lock(hashtextextended(v_req.variant_id::text || ':' || v_req.location_id::text || ':Prime', 7137));
        update public.inventory_positions
        set committed_quantity = greatest(0, committed_quantity - v_release),
            updated_at = now()
        where variant_id = v_req.variant_id
          and location_id = v_req.location_id
          and disposition = 'Prime'
          and sublocation_id is null;
      end if;
      update public.journey_inventory_requirements
      set quantity_required = greatest(v_req.effective_qty, v_req.quantity_fulfilled),
          quantity_reserved = v_req.quantity_fulfilled
      where id = v_req.id;
    elsif v_req.effective_qty > v_req.quantity_required then
      -- Case (a): quantity grew. Raise the requirement; a ready row drops
      -- to pending so the reserve loop below tops up only the delta —
      -- the units already held are never released.
      update public.journey_inventory_requirements
      set quantity_required = v_req.effective_qty,
          status = case when status = 'ready' then 'pending' else status end
      where id = v_req.id;
    elsif v_req.effective_qty < v_req.quantity_required then
      -- Case (b): quantity shrank. Lower the requirement and release any
      -- reservation held for units no longer on the order. Slice 2: the
      -- release is measured against outstanding reserved units only, and
      -- quantity_reserved never drops below quantity_fulfilled.
      update public.journey_inventory_requirements
      set quantity_required = v_req.effective_qty
      where id = v_req.id;
      v_outstanding := greatest(v_req.effective_qty - v_req.quantity_fulfilled, 0);
      v_release := greatest(
        (v_req.quantity_reserved - v_req.quantity_fulfilled) - v_outstanding,
        0);
      if v_release > 0 then
        perform pg_advisory_xact_lock(hashtextextended(v_req.variant_id::text || ':' || v_req.location_id::text || ':Prime', 7137));
        update public.inventory_positions
        set committed_quantity = greatest(0, committed_quantity - v_release),
            updated_at = now()
        where variant_id = v_req.variant_id
          and location_id = v_req.location_id
          and disposition = 'Prime'
          and sublocation_id is null;
        update public.journey_inventory_requirements
        set quantity_reserved = v_req.quantity_fulfilled + v_outstanding
        where id = v_req.id;
      end if;
    end if;
    -- Case (c): equal — no change.
  end loop;

  -- An order with no line items has nothing to fulfill. Stale reservations
  -- were released above; do not rewrite current_state, emit events, or stamp
  -- inventory_ready_notified_at — an emptied order must not land on
  -- Ready to Schedule.
  if not exists (
    select 1 from public.journey_line_items where journey_id = p_journey_id
  ) then
    return;
  end if;

  for v_req in
    select * from public.journey_inventory_requirements
    where journey_id = p_journey_id and status = 'pending'
    order by variant_id, location_id
  loop
    perform pg_advisory_xact_lock(hashtextextended(v_req.variant_id::text || ':' || v_req.location_id::text || ':Prime', 7137));
    v_needed := v_req.quantity_required - v_req.quantity_reserved;
    if v_needed <= 0 then
      update public.journey_inventory_requirements set status = 'ready' where id = v_req.id;
      continue;
    end if;

    select coalesce(on_hand_quantity - committed_quantity, 0) into v_available
    from public.inventory_positions
    where variant_id = v_req.variant_id and location_id = v_req.location_id
      and disposition = 'Prime' and sublocation_id is null
    for update;

    if coalesce(v_available, 0) >= v_needed then
      update public.inventory_positions
      set committed_quantity = committed_quantity + v_needed, updated_at = now()
      where variant_id = v_req.variant_id and location_id = v_req.location_id
        and disposition = 'Prime' and sublocation_id is null;
      update public.journey_inventory_requirements
      set quantity_reserved = quantity_reserved + v_needed, status = 'ready'
      where id = v_req.id;
    else
      v_any_short := true;
    end if;
  end loop;

  select exists (select 1 from public.journey_inventory_requirements where journey_id = p_journey_id and status = 'pending') into v_any_short;
  v_old_state := v_journey.current_state;
  v_new_state := case when v_any_short then 'Waiting for Inventory' else 'Ready to Schedule' end;

  update public.sleep_journeys
  set current_state = v_new_state,
      inventory_ready_notified_at = case
        when v_any_short then null
        when inventory_ready_notified_at is null then now()
        else inventory_ready_notified_at
      end,
      updated_at = now()
  where id = p_journey_id;

  if v_old_state is distinct from v_new_state then
    v_event_type := case when v_any_short then 'inventory_required' else 'inventory_received' end;
    insert into public.journey_events (journey_id, event_type, event_data, triggered_by)
    values (p_journey_id, v_event_type, jsonb_build_object('automated', true, 'requirements_ready', not v_any_short), 'system');
  end if;
end;
$$;

revoke execute on function public.evaluate_journey_inventory(uuid) from authenticated, anon;

-- ============================================================================
-- 11. spiff_earn_for_sale (from 184:378-580): identical except the
--     full-paid gate compares in whole cents against
--     journey_amount_due_cents. Spiff amounts still come from line
--     unit_price math, pre-tax, as before.
-- ============================================================================

create or replace function public.spiff_earn_for_sale(
  p_journey_id uuid,
  p_sold_at timestamptz
)
returns integer
language plpgsql
security definer
set search_path = public
as $$
declare
  v_j record;
  v_sold_at timestamptz;
  v_sale_date date;
  v_line record;
  v_rule record;
  v_share record;
  v_amount integer;
  v_inserted integer;
  v_written integer := 0;
  v_discount numeric;
  v_skip boolean;
begin
  select j.id, j.store_id, j.price, j.cancelled_at, s.company_id,
         coalesce(s.timezone, c.business_timezone) as tz,
         c.spiffs_enabled
    into v_j
  from public.sleep_journeys j
  join public.stores s on s.id = j.store_id
  join public.companies c on c.id = s.company_id
  where j.id = p_journey_id;

  -- The event row that fired the trigger cannot be trusted (see the
  -- comment on trg_zz_spiff_earn below), so "sold" is proven here
  -- instead of taken from current_state: the journey must exist, be
  -- uncancelled, carry at least one line item, be priced above zero,
  -- be paid in full, and the company must have spiffs turned on.
  -- Turning spiffs off only stops NEW earning; existing entries stay
  -- payable and there is no backfill when it turns back on.
  if v_j.id is null
     or not v_j.spiffs_enabled
     or v_j.cancelled_at is not null
     or v_j.price is null
     or v_j.price <= 0
     or not exists (
       select 1 from public.journey_line_items li
       where li.journey_id = p_journey_id
     )
     -- m194: paid in full means the amount due (price + tax + fees),
     -- compared in whole cents.
     or round(coalesce(public.total_paid(p_journey_id), 0) * 100)::integer
        < public.journey_amount_due_cents(p_journey_id) then
    return 0;
  end if;

  -- The sale time is the FIRST journey_updated_to_sold event ever
  -- written, or when there is none (pickup orders can go straight to
  -- payment_completed) the FIRST payment_completed event. It is never
  -- the current event, so a re-fired, hand-inserted or later payment
  -- event can never move the sale date forward onto a newer rule. A
  -- deposit alone does not mark the sale; the first completed payment
  -- does.
  select coalesce(
    (select min(e.created_at)
       from public.journey_events e
      where e.journey_id = p_journey_id
        and e.event_type = 'journey_updated_to_sold'),
    (select min(e.created_at)
       from public.journey_events e
      where e.journey_id = p_journey_id
        and e.event_type = 'payment_completed')
  ) into v_sold_at;

  if v_sold_at is null then
    return 0;
  end if;

  v_sale_date := (v_sold_at at time zone coalesce(v_j.tz, 'UTC'))::date;

  for v_line in
    select li.id as line_item_id, li.product_id, li.quantity,
           li.unit_price, li.list_price_snapshot,
           p.brand, pc.name as category_name
    from public.journey_line_items li
    join public.products p on p.id = li.product_id
    left join public.product_categories pc on pc.id = p.category_id
    where li.journey_id = p_journey_id
      and li.product_id is not null
      and li.quantity > 0
  loop
    for v_rule in
      select r.id, r.amount_cents,
             r.max_discount_type, r.max_discount_value
      from public.spiff_rules r
      where r.company_id = v_j.company_id
        and r.is_active
        and (r.starts_on is null or r.starts_on <= v_sale_date)
        and (r.ends_on is null or r.ends_on >= v_sale_date)
        and (
          (r.scope = 'PRODUCT' and r.product_id = v_line.product_id)
          or (r.scope = 'BRAND' and v_line.brand is not null
              and lower(btrim(r.scope_value)) = lower(btrim(v_line.brand)))
          or (r.scope = 'CATEGORY' and v_line.category_name is not null
              and lower(btrim(r.scope_value))
                  = lower(btrim(v_line.category_name)))
        )
    loop
      -- Optional per-rule cap: the per-unit discount is the list
      -- snapshot minus the sold unit price, floored at zero, and only
      -- measured when the snapshot exists. DOLLAR compares dollars;
      -- PERCENT compares discount * 100 > limit * snapshot so no
      -- rounding ever shifts the boundary. A skipped rule only misses
      -- this line; other rules and other lines are untouched.
      v_skip := false;
      v_discount := null;
      if v_rule.max_discount_value is not null
         and v_line.list_price_snapshot is not null then
        v_discount := greatest(
          v_line.list_price_snapshot - v_line.unit_price, 0);
        v_skip :=
          (v_rule.max_discount_type = 'DOLLAR'
           and v_discount > v_rule.max_discount_value)
          or
          (v_rule.max_discount_type = 'PERCENT'
           and v_discount * 100
               > v_rule.max_discount_value * v_line.list_price_snapshot);
      end if;

      if v_skip then
        -- One audit row per line and rule: repeated payment events on
        -- the same journey re-run this function and must not spam.
        if not exists (
          select 1 from public.audit_events a
          where a.company_id = v_j.company_id
            and a.event_type = 'SPIFF_SKIPPED_DISCOUNT'
            and a.journey_id = p_journey_id
            and a.entity_id = v_rule.id
            and a.after ->> 'line_item_id' = v_line.line_item_id::text
        ) then
          perform public.log_audit_event(
            v_j.company_id,
            'spiff_rule',
            v_rule.id,
            'SPIFF_SKIPPED_DISCOUNT',
            null,
            jsonb_build_object(
              'journey_id', p_journey_id,
              'line_item_id', v_line.line_item_id,
              'spiff_rule_id', v_rule.id,
              'unit_price', v_line.unit_price,
              'list_price_snapshot', v_line.list_price_snapshot,
              'discount_per_unit', v_discount,
              'max_discount_type', v_rule.max_discount_type,
              'max_discount_value', v_rule.max_discount_value
            ),
            null,
            null,
            p_journey_id,
            'SYSTEM'
          );
        end if;
        continue;
      end if;

      for v_share in
        select cs.employee_id, cs.share_bp
        from public.commission_credit_shares(p_journey_id) cs
        where cs.kind = 'EMPLOYEE'
          and cs.employee_id is not null
      loop
        -- cents per unit * quantity * share, rounded half up.
        v_amount := floor(
          v_rule.amount_cents::numeric * v_line.quantity
            * v_share.share_bp / 10000 + 0.5
        )::integer;

        insert into public.commission_entries (
          company_id, journey_id, line_item_id, fulfillment_unit_id,
          employee_id, store_id, kind, amount_cents, earned_at,
          earned_date, pay_period_start, revenue_cents, cost_cents,
          rate_bp, credit_share_bp, flags, spiff_rule_id, review_spiff_id
        ) values (
          v_j.company_id, p_journey_id, v_line.line_item_id, null,
          v_share.employee_id, v_j.store_id, 'SPIFF', v_amount,
          v_sold_at, v_sale_date,
          coalesce(
            public.commission_pay_period_start(v_j.company_id, v_sale_date),
            v_sale_date
          ),
          null, null, null, v_share.share_bp, '{}',
          v_rule.id, null
        )
        on conflict (line_item_id, employee_id, spiff_rule_id)
          where kind = 'SPIFF'
            and reverses_entry_id is null
            and spiff_rule_id is not null
          do nothing;

        get diagnostics v_inserted = row_count;
        v_written := v_written + v_inserted;
      end loop;
    end loop;
  end loop;

  return v_written;
end;
$$;

revoke execute on function public.spiff_earn_for_sale(uuid, timestamptz)
  from public, anon, authenticated;

-- ============================================================================
-- Final check row: execute privileges for every new or changed function.
-- ============================================================================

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
    'anon', 'public.apply_order_tax_core(uuid, jsonb, text, jsonb, date)',
    'execute'
  ) as core_exec_anon,
  has_function_privilege(
    'authenticated',
    'public.record_payment_event(uuid, jsonb, text, text, text, uuid)',
    'execute'
  ) as record_exec_auth,
  has_function_privilege(
    'authenticated',
    'public.reconcile_payment_event(uuid, text, text, text, text)',
    'execute'
  ) as reconcile_exec_auth,
  has_function_privilege(
    'authenticated', 'public.reevaluate_journey_balance(uuid, boolean)',
    'execute'
  ) as reeval_exec_auth,
  has_function_privilege(
    'authenticated', 'public.derive_journey_state()', 'execute'
  ) as derive_exec_auth,
  has_function_privilege(
    'authenticated', 'public.evaluate_journey_inventory(uuid)', 'execute'
  ) as inventory_exec_auth,
  has_function_privilege(
    'authenticated', 'public.mark_order_tax_stale()', 'execute'
  ) as stale_exec_auth,
  has_function_privilege(
    'anon', 'public.mark_order_tax_stale()', 'execute'
  ) as stale_exec_anon,
  has_function_privilege(
    'authenticated', 'public.spiff_earn_for_sale(uuid, timestamptz)',
    'execute'
  ) as spiff_exec_auth,
  has_function_privilege(
    'authenticated', 'public.journey_financial_fingerprint(uuid)', 'execute'
  ) as fingerprint_exec_auth;
