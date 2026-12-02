-- Tax-aware refund check. This is not a migration.
--
-- Run in a Postgres harness AFTER installing migration 196. It builds a
-- throwaway company, store, owner + employee, customer, journeys with
-- line items, tax snapshots with order_tax_lines and order_line_tax,
-- sleep_trial_items / actions, payments, a written sale and commission
-- entries, all inside a transaction that rolls back. Every assertion
-- raises on failure; completing the DO block means everything passed.
--
-- Two JWT identities are used: an owner (can adjust refund amounts) and
-- an 'employee' role granted payments.record_refund but NOT
-- payments.adjust_refund_amount, so the exact-amount checks are real.
--
-- The tax fixtures are inserted directly: the refund code reads
-- order_tax_snapshots / order_tax_lines / order_line_tax and never
-- recomputes them, so hand-built snapshots behave exactly like frozen
-- real ones for this purpose.

begin;

-- ---- fixtures (mirrors fractional_rates_check) ----
insert into public.companies (name, business_timezone)
values ('__trr__', 'America/Denver');
insert into public.companies (name, business_timezone)
values ('__trr_other__', 'America/Denver');
insert into public.stores (company_id, name, street_address, city, state, zip_code)
select id, '__trr_store__', '100 Store St', 'Denver', 'CO', '80202'
from public.companies where name = '__trr__';
insert into public.stores (company_id, name, street_address, city, state, zip_code)
select id, '__trr_other_store__', '9 Else St', 'Denver', 'CO', '80202'
from public.companies where name = '__trr_other__';
insert into public.customers (
  first_name, last_name, phone, email,
  street_address, city, state, zip_code
) values
  ('TR', 'Co', '1', 'trr-co@example.com', '1 Co St', 'Denver', 'CO', '80202');

do $$
declare
  v_company uuid;
  v_company2 uuid;
  v_store uuid;
  v_store2 uuid;
  v_owner uuid := gen_random_uuid();
  v_emp uuid := gen_random_uuid();
  v_emp2 uuid := gen_random_uuid();
  v_owner_id uuid;
  v_c uuid;

  v_j_a uuid;   -- two mattresses, two jurisdictions
  v_j_b uuid;   -- restocking fee + clawback
  v_j_c uuid;   -- rounding / remainder
  v_j_d uuid;   -- no snapshot
  v_j_e uuid;   -- exempt snapshot
  v_j_f uuid;   -- manual override
  v_j_g uuid;   -- exchange action

  v_line_a uuid; v_line_b uuid; v_line_c uuid;
  v_line_d uuid; v_line_e uuid; v_line_f uuid; v_line_g uuid;
  v_sti_a uuid; v_sti_b1 uuid; v_sti_b2 uuid;
  v_sti_c uuid; v_sti_d1 uuid; v_sti_d2 uuid;
  v_sti_no uuid; v_sti_ex uuid; v_sti_m uuid; v_sti_x uuid;
  v_act_a uuid; v_act_b1 uuid; v_act_b2 uuid;
  v_act_c uuid; v_act_d1 uuid; v_act_d2 uuid;
  v_act_no uuid; v_act_ex uuid; v_act_m uuid; v_act_x uuid;
  v_pay_a uuid; v_pay_a2 uuid; v_pay_b uuid; v_pay_c uuid;
  v_pay_d uuid; v_pay_e uuid; v_pay_f uuid; v_pay_g uuid;
  v_ws_a uuid; v_ws_b uuid;
  v_ful uuid; v_jfu uuid;
  v_prod_a uuid;

  v_refund uuid;
  v_view jsonb;
  v_n numeric;
  v_i integer;
  v_msg text;
  v_bad boolean;
  v_fn text;
  v_row record;
begin
  select id into v_company from public.companies where name = '__trr__';
  select id into v_company2 from public.companies where name = '__trr_other__';
  select id into v_store from public.stores where name = '__trr_store__';
  select id into v_store2 from public.stores where name = '__trr_other_store__';
  select id into v_c from public.customers where email = 'trr-co@example.com';

  insert into auth.users (
    id, email, raw_app_meta_data, raw_user_meta_data, created_at
  ) values
    (v_owner, '__trr_owner__@example.com', '{}'::jsonb, '{}'::jsonb, now()),
    (v_emp, '__trr_emp__@example.com', '{}'::jsonb, '{}'::jsonb, now()),
    (v_emp2, '__trr_emp2__@example.com', '{}'::jsonb, '{}'::jsonb, now());

  insert into public.employees (home_store_id, first_name, role, auth_user_id)
  values (v_store, '__trr_owner__', 'owner', v_owner);
  select id into v_owner_id from public.employees
    where auth_user_id = v_owner;

  -- Non-adjust employee: record_refund but not adjust_refund_amount.
  insert into public.employees (home_store_id, first_name, role, auth_user_id)
  values (v_store, '__trr_emp__', 'employee', v_emp);
  insert into public.role_permission_grants (company_id, role, permission_key)
  values
    (v_company, 'employee', 'payments.record_refund'),
    (v_company, 'employee', 'sleep_trial.reopen_action')
  on conflict do nothing;

  -- Other-company employee for the visibility check.
  insert into public.employees (home_store_id, first_name, role, auth_user_id)
  values (v_store2, '__trr_emp2__', 'owner', v_emp2);

  perform set_config('request.jwt.claim.sub', v_owner::text, true);
  perform set_config('request.jwt.claims',
    json_build_object('sub', v_owner::text)::text, true);

  -- ================= Journey A: two mattresses, two jurisdictions ========
  -- line_a: qty 1 at $100 -> 10000c; line_b: qty 2 at $50 -> 10000c.
  -- Collected tax: line_a STATE 500 + CITY 300; line_b STATE 400 + CITY 200.
  insert into public.sleep_journeys (customer_id, store_id, fulfillment_type)
  values (v_c, v_store, 'delivery') returning id into v_j_a;
  insert into public.journey_line_items (
    journey_id, item_name, quantity, unit_price
  ) values (v_j_a, 'Mattress A', 1, 100.00) returning id into v_line_a;
  insert into public.journey_line_items (
    journey_id, item_name, quantity, unit_price
  ) values (v_j_a, 'Mattress B', 2, 50.00) returning id into v_line_b;

  insert into public.order_tax_snapshots (
    journey_id, company_id, provider, status, tax_total_cents,
    computed_at, frozen_at
  ) values (v_j_a, v_company, 'MANUAL', 'OK', 1400, now(), now());
  insert into public.order_tax_lines (
    journey_id, company_id, address_group, jurisdiction_type,
    jurisdiction_name, taxable_cents, rate_bp, tax_cents
  ) values
    (v_j_a, v_company, 'DELIVERY', 'STATE', 'STATE', 20000, 450, 900),
    (v_j_a, v_company, 'DELIVERY', 'LOCAL', 'CITY', 20000, 250, 500);
  insert into public.order_line_tax (
    line_item_id, address_group, jurisdiction_name, journey_id,
    company_id, taxable_cents, tax_cents
  ) values
    (v_line_a, 'DELIVERY', 'STATE', v_j_a, v_company, 10000, 500),
    (v_line_a, 'DELIVERY', 'CITY', v_j_a, v_company, 10000, 300),
    (v_line_b, 'DELIVERY', 'STATE', v_j_a, v_company, 10000, 400),
    (v_line_b, 'DELIVERY', 'CITY', v_j_a, v_company, 10000, 200);

  -- Quarantine fixture for the section-10 void: receive_returned_unit
  -- needs a product on the item and writes the inspection shell + a
  -- Returned position when the original comes back. The action's
  -- original_location_id points at the receiving store.
  insert into public.products (company_id, sku, item_name, charge_type)
  values (v_company, 'trr-a', 'Mattress A', 'GOODS')
  returning id into v_prod_a;
  insert into public.sleep_trial_items (
    company_id, journey_id, line_item_id, unit_index, customer_id,
    status, fee_basis_cents, product_id
  ) values
    (v_company, v_j_a, v_line_a, 1, v_c, 'RETURN_IN_PROGRESS', 10000,
     v_prod_a)
  returning id into v_sti_a;
  insert into public.sleep_trial_items (
    company_id, journey_id, line_item_id, unit_index, customer_id,
    status, fee_basis_cents
  ) values
    (v_company, v_j_a, v_line_b, 1, v_c, 'RETURN_IN_PROGRESS', 5000)
  returning id into v_sti_b1;
  insert into public.sleep_trial_items (
    company_id, journey_id, line_item_id, unit_index, customer_id,
    status, fee_basis_cents
  ) values
    (v_company, v_j_a, v_line_b, 2, v_c, 'RETURN_IN_PROGRESS', 5000)
  returning id into v_sti_b2;

  -- Paid exactly to due: price $200 + tax $14 = $214.
  insert into public.journey_events (
    journey_id, event_type, event_data, triggered_by, outcome
  ) values (
    v_j_a, 'payment_completed',
    jsonb_build_object('amount', 214, 'method', 'CARD'), 'system',
    'SUCCEEDED'
  ) returning id into v_pay_a;

  insert into public.written_sales (
    tenant_id, order_id, selling_store_id, qualifying_order_amount,
    triggering_payment_id
  ) values (v_company, v_j_a, v_store, 200.00, v_pay_a)
  returning id into v_ws_a;

  -- ==== 1. paid-to-due taxed order: unlinked credit due is ZERO ==========
  -- The pre-196 bug: credit was computed on the pre-tax price, so a fully
  -- paid order still "owed back" the tax. With no returns at all the
  -- unlinked path must refuse.
  perform set_config('request.jwt.claim.sub', v_emp::text, true);
  perform set_config('request.jwt.claims',
    json_build_object('sub', v_emp::text)::text, true);
  v_bad := false;
  begin
    perform public.record_payment_refund(
      v_pay_a, 14.00, 'CARD', 'credit back', null, null);
  exception when others then
    v_bad := true;
    v_msg := sqlerrm;
  end;
  if not v_bad or v_msg not like 'No refund is due on this order%' then
    raise exception '1: unlinked refund on paid-to-due order should refuse, msg=%', v_msg;
  end if;

  -- ==== 2. Full return of mattress A: merch + ALL its tax ==============
  insert into public.sleep_trial_actions (
    company_id, journey_id, trial_item_id, action, status,
    refund_owed_cents, original_received_on, original_location_id
  ) values (
    v_company, v_j_a, v_sti_a, 'RETURN', 'COMMITTED', 10000,
    current_date, v_store
  ) returning id into v_act_a;

  -- What receive_returned_unit writes when the original lands: an
  -- AWAITING_INSPECTION shell plus one Returned unit in quarantine.
  insert into public.returned_unit_inspections (
    company_id, action_id, journey_id, trial_item_id, variant_id,
    location_id, sublocation_id, status
  ) values (
    v_company, v_act_a, v_j_a, v_sti_a, v_prod_a, v_store, null,
    'AWAITING_INSPECTION'
  );
  insert into public.inventory_positions (
    variant_id, location_id, sublocation_id, disposition,
    on_hand_quantity, committed_quantity
  ) values (v_prod_a, v_store, null, 'Returned', 1, 0);

  v_view := public.return_refund_breakdown(v_act_a);
  if (v_view ->> 'merch_cents')::int <> 10000
     or (v_view ->> 'tax_cents')::int <> 800
     or (v_view ->> 'total_cents')::int <> 10800
     or (v_view ->> 'already_recorded')::boolean <> false then
    raise exception '2: breakdown %', v_view;
  end if;
  if jsonb_array_length(v_view -> 'by_jurisdiction') <> 2 then
    raise exception '2: expected 2 jurisdictions: %', v_view;
  end if;

  -- Merch-only amount must be rejected for a non-adjust caller.
  v_bad := false;
  begin
    perform public.record_payment_refund(
      v_pay_a, 100.00, 'CARD', 'return A', null, v_act_a);
  exception when others then
    v_bad := true;
    v_msg := sqlerrm;
  end;
  if not v_bad or v_msg not like '%exactly $108.00%' then
    raise exception '2: merch-only amount should demand $108.00, msg=%', v_msg;
  end if;

  v_refund := public.record_payment_refund(
    v_pay_a, 108.00, 'CARD', 'return A', null, v_act_a);
  if v_refund is null then
    raise exception '2: refund did not return an event id';
  end if;

  -- Ledger: two rows, merch 10000 on each, tax 500 + 300.
  if not exists (
    select 1 from public.order_tax_refunds t
    where t.refund_event_id = v_refund and t.jurisdiction = 'STATE'
      and t.merch_cents = 10000 and t.tax_cents = 500
      and t.line_item_id = v_line_a and t.action_id = v_act_a
      and t.voided_at is null
  ) then
    raise exception '2: STATE ledger row missing';
  end if;
  if not exists (
    select 1 from public.order_tax_refunds t
    where t.refund_event_id = v_refund and t.jurisdiction = 'CITY'
      and t.tax_cents = 300 and t.voided_at is null
  ) then
    raise exception '2: CITY ledger row missing';
  end if;
  if (select count(*) from public.order_tax_refunds t
      where t.refund_event_id = v_refund) <> 2 then
    raise exception '2: expected exactly 2 ledger rows';
  end if;

  -- Event data split.
  if (select (e.event_data ->> 'merchandise_cents')::int
      from public.journey_events e where e.id = v_refund) <> 10000
     or (select (e.event_data ->> 'tax_cents')::int
      from public.journey_events e where e.id = v_refund) <> 800 then
    raise exception '2: event_data split wrong: %',
      (select e.event_data from public.journey_events e where e.id = v_refund);
  end if;

  -- REFUND audit event.
  if not exists (
    select 1 from public.order_tax_events ote
    where ote.journey_id = v_j_a and ote.action = 'REFUND'
      and (ote.detail ->> 'refund_event_id')::uuid = v_refund
      and (ote.detail ->> 'tax_cents')::int = 800
  ) then
    raise exception '2: REFUND order_tax_event missing';
  end if;

  -- Preview now reports the recorded values.
  v_view := public.return_refund_breakdown(v_act_a);
  if (v_view ->> 'already_recorded')::boolean <> true
     or (v_view ->> 'merch_cents')::int <> 10000
     or (v_view ->> 'tax_cents')::int <> 800 then
    raise exception '2: recorded breakdown %', v_view;
  end if;

  -- Written sales: merchandise share only, -100.00 not -108.00.
  if not exists (
    select 1 from public.written_sale_adjustments a
    where a.order_id = v_j_a and a.adjustment_type = 'refund'
      and a.correlation_id = v_refund and a.adjustment_amount = -100.00
  ) then
    raise exception '2: written sale must drop merch only: %',
      (select jsonb_agg(a.adjustment_amount)
       from public.written_sale_adjustments a where a.order_id = v_j_a);
  end if;

  -- ==== 3. One of two mattresses: proportional share of line B =========
  insert into public.sleep_trial_actions (
    company_id, journey_id, trial_item_id, action, status,
    refund_owed_cents, original_received_on
  ) values
    (v_company, v_j_a, v_sti_b1, 'RETURN', 'COMMITTED', 5000, current_date)
  returning id into v_act_b1;
  insert into public.sleep_trial_actions (
    company_id, journey_id, trial_item_id, action, status,
    refund_owed_cents, original_received_on
  ) values
    (v_company, v_j_a, v_sti_b2, 'RETURN', 'COMMITTED', 5000, current_date)
  returning id into v_act_b2;

  -- One unit of a qty-2 line: half the line tax per jurisdiction.
  v_view := public.return_refund_breakdown(v_act_b1);
  if (v_view ->> 'tax_cents')::int <> 300
     or (v_view ->> 'total_cents')::int <> 5300 then
    raise exception '3: unit share should be 300 (200+100), got %', v_view;
  end if;
  v_refund := public.record_payment_refund(
    v_pay_a, 53.00, 'CARD', 'return B1', null, v_act_b1);
  if not exists (
    select 1 from public.order_tax_refunds t
    where t.refund_event_id = v_refund and t.jurisdiction = 'STATE'
      and t.tax_cents = 200 and t.line_item_id = v_line_b
  ) then
    raise exception '3: expected STATE 200 on unit 1 refund';
  end if;

  -- While B2's refund is pending, its owed + tax share is held money: an
  -- unlinked refund must see the pending return holding 5300, not 5000.
  -- net = 21400 - 10800 - 5300 = 5300; effective = 21400 - (10800 + 5300
  -- + 5300) = 0; credit = 5300; held = 5300; allowed = 0 -> refuse.
  v_bad := false;
  begin
    perform public.record_payment_refund(
      v_pay_a, 0.01, 'CARD', 'probe', null, null);
  exception when others then
    v_bad := true;
    v_msg := sqlerrm;
  end;
  if not v_bad or v_msg not like 'No unlinked refund is due on this order%'
    then
    raise exception '3: pending return tax must be held, msg=%', v_msg;
  end if;

  -- Second unit: cumulative merch reaches the line total -> remainder.
  v_view := public.return_refund_breakdown(v_act_b2);
  if (v_view ->> 'tax_cents')::int <> 300 then
    raise exception '3: remainder should refund the rest, got %', v_view;
  end if;
  v_refund := public.record_payment_refund(
    v_pay_a, 53.00, 'CARD', 'return B2', null, v_act_b2);
  if (select coalesce(sum(t.tax_cents), 0) from public.order_tax_refunds t
      where t.line_item_id = v_line_b and t.jurisdiction = 'STATE'
        and t.voided_at is null) <> 400 then
    raise exception '3: lifetime STATE refund on line_b must equal 400 collected';
  end if;
  if (select coalesce(sum(t.tax_cents), 0) from public.order_tax_refunds t
      where t.line_item_id = v_line_b and t.jurisdiction = 'CITY'
        and t.voided_at is null) <> 200 then
    raise exception '3: lifetime CITY refund on line_b must equal 200 collected';
  end if;

  -- Overpayment on A: owner (adjust) refunds the $10 extra.
  insert into public.journey_events (
    journey_id, event_type, event_data, triggered_by, outcome
  ) values (
    v_j_a, 'payment_completed',
    jsonb_build_object('amount', 10, 'method', 'CASH'), 'system',
    'SUCCEEDED'
  ) returning id into v_pay_a2;
  perform set_config('request.jwt.claim.sub', v_owner::text, true);
  perform set_config('request.jwt.claims',
    json_build_object('sub', v_owner::text)::text, true);
  v_refund := public.record_payment_refund(
    v_pay_a2, 10.00, 'CASH', 'overpayment', null, null);
  if (select (e.event_data ->> 'merchandise_cents')::int
      from public.journey_events e where e.id = v_refund) <> 1000
     or (select (e.event_data ->> 'tax_cents')::int
      from public.journey_events e where e.id = v_refund) <> 0 then
    raise exception '3: overpayment refund must be all merchandise';
  end if;
  -- Unlinked refunds never write ledger rows.
  if exists (
    select 1 from public.order_tax_refunds t
    where t.refund_event_id = v_refund
  ) then
    raise exception '3: unlinked refund wrote ledger rows';
  end if;

  -- ==== 4. Restocking fee + clawback merch share ========================
  insert into public.sleep_journeys (customer_id, store_id, fulfillment_type)
  values (v_c, v_store, 'delivery') returning id into v_j_b;
  insert into public.journey_line_items (
    journey_id, item_name, quantity, unit_price
  ) values (v_j_b, 'Mattress C', 1, 100.00) returning id into v_line_c;
  insert into public.order_tax_snapshots (
    journey_id, company_id, provider, status, tax_total_cents,
    computed_at, frozen_at
  ) values (v_j_b, v_company, 'MANUAL', 'OK', 800, now(), now());
  insert into public.order_tax_lines (
    journey_id, company_id, address_group, jurisdiction_type,
    jurisdiction_name, taxable_cents, rate_bp, tax_cents
  ) values (v_j_b, v_company, 'DELIVERY', 'STATE', 'STATE', 10000, 800, 800);
  insert into public.order_line_tax (
    line_item_id, address_group, jurisdiction_name, journey_id,
    company_id, taxable_cents, tax_cents
  ) values (v_line_c, 'DELIVERY', 'STATE', v_j_b, v_company, 10000, 800);
  insert into public.sleep_trial_items (
    company_id, journey_id, line_item_id, unit_index, customer_id,
    status, fee_basis_cents
  ) values (v_company, v_j_b, v_line_c, 1, v_c, 'RETURN_IN_PROGRESS', 10000)
  returning id into v_sti_c;
  insert into public.journey_events (
    journey_id, event_type, event_data, triggered_by, outcome
  ) values (
    v_j_b, 'payment_completed',
    jsonb_build_object('amount', 108, 'method', 'CARD'), 'system',
    'SUCCEEDED'
  ) returning id into v_pay_b;
  insert into public.written_sales (
    tenant_id, order_id, selling_store_id, qualifying_order_amount,
    triggering_payment_id
  ) values (v_company, v_j_b, v_store, 100.00, v_pay_b)
  returning id into v_ws_b;

  -- owed = credit 10000 - fee 2000 = 8000 -> tax share = 800 * 80% = 640.
  insert into public.sleep_trial_actions (
    company_id, journey_id, trial_item_id, action, status,
    refund_owed_cents, original_received_on, locked_fee_cents
  ) values (
    v_company, v_j_b, v_sti_c, 'RETURN', 'COMMITTED', 8000,
    current_date, 2000
  ) returning id into v_act_c;

  v_view := public.return_refund_breakdown(v_act_c);
  if (v_view ->> 'merch_cents')::int <> 8000
     or (v_view ->> 'tax_cents')::int <> 640 then
    raise exception '4: fee keeps its tax share, expected tax 640 got %',
      v_view;
  end if;

  -- Commission fixture: one fulfilled unit, one COMMISSION entry.
  insert into public.journey_fulfillments (
    journey_id, company_id, method, completed_on
  ) values (v_j_b, v_company, 'delivery', current_date)
  returning id into v_ful;
  insert into public.journey_fulfillment_units (
    fulfillment_id, journey_id, line_item_id, unit_index,
    sleep_trial_item_id
  ) values (v_ful, v_j_b, v_line_c, 1, v_sti_c)
  returning id into v_jfu;
  insert into public.commission_entries (
    company_id, journey_id, line_item_id, fulfillment_unit_id,
    employee_id, store_id, kind, amount_cents, earned_at, earned_date,
    pay_period_start, revenue_cents, credit_share_bp
  ) values (
    v_company, v_j_b, v_line_c, v_jfu, v_owner_id, v_store,
    'COMMISSION', 500, now(), current_date, current_date, 10000, 10000
  );

  perform set_config('request.jwt.claim.sub', v_emp::text, true);
  perform set_config('request.jwt.claims',
    json_build_object('sub', v_emp::text)::text, true);
  v_refund := public.record_payment_refund(
    v_pay_b, 86.40, 'CARD', 'return C', null, v_act_c);

  -- Clawback: merchandise share 8000/10000 = 80% of the 500 entry -> -400,
  -- not 86.4% (which the full 86.40 refund would have produced, -432).
  select ce.amount_cents into v_i
  from public.commission_entries ce
  where ce.journey_id = v_j_b and ce.kind = 'ADJUSTMENT'
    and 'RETURN_CLAWBACK' = any(ce.flags);
  if v_i is distinct from -400 then
    raise exception '4: clawback should be -400 (merch share), got %', v_i;
  end if;

  -- Written sales drop the merchandise share only: -80.00.
  if not exists (
    select 1 from public.written_sale_adjustments a
    where a.order_id = v_j_b and a.adjustment_type = 'refund'
      and a.correlation_id = v_refund and a.adjustment_amount = -80.00
  ) then
    raise exception '4: written sale must drop merch only';
  end if;
  -- The retained fee keeps its tax: refunded STATE tax on line_c is 640,
  -- never the collected 800, and the remainder rule must not fire.
  if (select coalesce(sum(t.tax_cents), 0) from public.order_tax_refunds t
      where t.line_item_id = v_line_c and t.voided_at is null) <> 640 then
    raise exception '4: refunded tax must stay at the proportional 640';
  end if;

  -- ==== 5. Rounding + remainder on a qty-2 line =========================
  -- Line D: 2 x $10 = 2000c, STATE tax 5c. Unit 1 proportional share:
  -- round(5 * 1000 / 2000) = round(2.5) = 3 half up. Unit 2 takes the
  -- remainder 5 - 3 = 2. Lifetime refunded = 5, never more.
  insert into public.sleep_journeys (customer_id, store_id, fulfillment_type)
  values (v_c, v_store, 'delivery') returning id into v_j_c;
  insert into public.journey_line_items (
    journey_id, item_name, quantity, unit_price
  ) values (v_j_c, 'Mattress D', 2, 10.00) returning id into v_line_d;
  insert into public.order_tax_snapshots (
    journey_id, company_id, provider, status, tax_total_cents,
    computed_at, frozen_at
  ) values (v_j_c, v_company, 'MANUAL', 'OK', 5, now(), now());
  insert into public.order_line_tax (
    line_item_id, address_group, jurisdiction_name, journey_id,
    company_id, taxable_cents, tax_cents
  ) values (v_line_d, 'DELIVERY', 'STATE', v_j_c, v_company, 2000, 5);
  insert into public.sleep_trial_items (
    company_id, journey_id, line_item_id, unit_index, customer_id,
    status, fee_basis_cents
  ) values
    (v_company, v_j_c, v_line_d, 1, v_c, 'RETURN_IN_PROGRESS', 1000)
  returning id into v_sti_d1;
  insert into public.sleep_trial_items (
    company_id, journey_id, line_item_id, unit_index, customer_id,
    status, fee_basis_cents
  ) values
    (v_company, v_j_c, v_line_d, 2, v_c, 'RETURN_IN_PROGRESS', 1000)
  returning id into v_sti_d2;
  insert into public.journey_events (
    journey_id, event_type, event_data, triggered_by, outcome
  ) values (
    v_j_c, 'payment_completed',
    jsonb_build_object('amount', 20.05, 'method', 'CARD'), 'system',
    'SUCCEEDED'
  ) returning id into v_pay_c;
  insert into public.sleep_trial_actions (
    company_id, journey_id, trial_item_id, action, status,
    refund_owed_cents, original_received_on
  ) values
    (v_company, v_j_c, v_sti_d1, 'RETURN', 'COMMITTED', 1000, current_date)
  returning id into v_act_d1;
  insert into public.sleep_trial_actions (
    company_id, journey_id, trial_item_id, action, status,
    refund_owed_cents, original_received_on
  ) values
    (v_company, v_j_c, v_sti_d2, 'RETURN', 'COMMITTED', 1000, current_date)
  returning id into v_act_d2;

  v_view := public.return_refund_breakdown(v_act_d1);
  if (v_view ->> 'tax_cents')::int <> 3 then
    raise exception '5: half-up share should be 3, got %', v_view;
  end if;
  v_refund := public.record_payment_refund(
    v_pay_c, 10.03, 'CARD', 'return D1', null, v_act_d1);
  v_view := public.return_refund_breakdown(v_act_d2);
  if (v_view ->> 'tax_cents')::int <> 2 then
    raise exception '5: remainder should be 2, got %', v_view;
  end if;
  v_refund := public.record_payment_refund(
    v_pay_c, 10.02, 'CARD', 'return D2', null, v_act_d2);
  if (select coalesce(sum(t.tax_cents), 0) from public.order_tax_refunds t
      where t.line_item_id = v_line_d and t.voided_at is null) <> 5 then
    raise exception '5: lifetime refunded tax must equal collected 5';
  end if;

  -- ==== 6. No snapshot: byte-identical to before ========================
  insert into public.sleep_journeys (customer_id, store_id, fulfillment_type)
  values (v_c, v_store, 'delivery') returning id into v_j_d;
  insert into public.journey_line_items (
    journey_id, item_name, quantity, unit_price
  ) values (v_j_d, 'Mattress E', 1, 50.00) returning id into v_line_d;
  insert into public.sleep_trial_items (
    company_id, journey_id, line_item_id, unit_index, customer_id,
    status, fee_basis_cents
  ) values (v_company, v_j_d, v_line_d, 1, v_c, 'RETURN_IN_PROGRESS', 5000)
  returning id into v_sti_no;
  insert into public.journey_events (
    journey_id, event_type, event_data, triggered_by, outcome
  ) values (
    v_j_d, 'payment_completed',
    jsonb_build_object('amount', 50, 'method', 'CARD'), 'system',
    'SUCCEEDED'
  ) returning id into v_pay_d;
  insert into public.sleep_trial_actions (
    company_id, journey_id, trial_item_id, action, status,
    refund_owed_cents, original_received_on
  ) values (
    v_company, v_j_d, v_sti_no, 'RETURN', 'COMMITTED', 5000, current_date
  ) returning id into v_act_no;

  v_view := public.return_refund_breakdown(v_act_no);
  if (v_view ->> 'merch_cents')::int <> 5000
     or (v_view ->> 'tax_cents')::int <> 0
     or (v_view ->> 'total_cents')::int <> 5000 then
    raise exception '6: no-snapshot breakdown should be merch only, got %',
      v_view;
  end if;
  v_bad := false;
  begin
    perform public.record_payment_refund(
      v_pay_d, 50.01, 'CARD', 'return E', null, v_act_no);
  exception when others then
    v_bad := true;
    v_msg := sqlerrm;
  end;
  if not v_bad or v_msg not like '%exactly $50.00%' then
    raise exception '6: no-snapshot required amount must be owed only, msg=%',
      v_msg;
  end if;
  v_refund := public.record_payment_refund(
    v_pay_d, 50.00, 'CARD', 'return E', null, v_act_no);
  if (select (e.event_data ->> 'merchandise_cents')::int
      from public.journey_events e where e.id = v_refund) <> 5000
     or (select (e.event_data ->> 'tax_cents')::int
      from public.journey_events e where e.id = v_refund) <> 0 then
    raise exception '6: no-snapshot event_data must be all merchandise';
  end if;
  if exists (
    select 1 from public.order_tax_refunds t where t.journey_id = v_j_d
  ) then
    raise exception '6: no-snapshot journey must not write ledger rows';
  end if;

  -- ==== 7. Exempt snapshot: zero tax refund =============================
  insert into public.sleep_journeys (customer_id, store_id, fulfillment_type)
  values (v_c, v_store, 'delivery') returning id into v_j_e;
  insert into public.journey_line_items (
    journey_id, item_name, quantity, unit_price
  ) values (v_j_e, 'Mattress F', 1, 50.00) returning id into v_line_e;
  insert into public.order_tax_snapshots (
    journey_id, company_id, provider, status, exempt, tax_total_cents,
    computed_at, frozen_at
  ) values (v_j_e, v_company, 'MANUAL', 'EXEMPT', true, 0, now(), now());
  insert into public.sleep_trial_items (
    company_id, journey_id, line_item_id, unit_index, customer_id,
    status, fee_basis_cents
  ) values (v_company, v_j_e, v_line_e, 1, v_c, 'RETURN_IN_PROGRESS', 5000)
  returning id into v_sti_ex;
  insert into public.journey_events (
    journey_id, event_type, event_data, triggered_by, outcome
  ) values (
    v_j_e, 'payment_completed',
    jsonb_build_object('amount', 50, 'method', 'CARD'), 'system',
    'SUCCEEDED'
  ) returning id into v_pay_e;
  insert into public.sleep_trial_actions (
    company_id, journey_id, trial_item_id, action, status,
    refund_owed_cents, original_received_on
  ) values (
    v_company, v_j_e, v_sti_ex, 'RETURN', 'COMMITTED', 5000, current_date
  ) returning id into v_act_ex;
  v_view := public.return_refund_breakdown(v_act_ex);
  if (v_view ->> 'tax_cents')::int <> 0 then
    raise exception '7: exempt order must refund no tax, got %', v_view;
  end if;
  v_refund := public.record_payment_refund(
    v_pay_e, 50.00, 'CARD', 'return F', null, v_act_ex);

  -- ==== 8. MANUAL override: stored line cents are the source ============
  insert into public.sleep_journeys (customer_id, store_id, fulfillment_type)
  values (v_c, v_store, 'delivery') returning id into v_j_f;
  insert into public.journey_line_items (
    journey_id, item_name, quantity, unit_price
  ) values (v_j_f, 'Mattress G', 1, 123.45) returning id into v_line_f;
  insert into public.order_tax_snapshots (
    journey_id, company_id, provider, status, tax_total_cents,
    computed_at, frozen_at, manual_override
  ) values (
    v_j_f, v_company, 'MANUAL', 'MANUAL', 1096, now(), now(),
    jsonb_build_object('rate_bp', 887.5, 'reason', 'test')
  );
  insert into public.order_tax_lines (
    journey_id, company_id, address_group, jurisdiction_type,
    jurisdiction_name, taxable_cents, rate_bp, tax_cents
  ) values
    (v_j_f, v_company, 'DELIVERY', 'MANUAL', 'STATE', 12345, 887.5, 1096);
  insert into public.order_line_tax (
    line_item_id, address_group, jurisdiction_name, journey_id,
    company_id, taxable_cents, tax_cents
  ) values (v_line_f, 'DELIVERY', 'STATE', v_j_f, v_company, 12345, 1096);
  insert into public.sleep_trial_items (
    company_id, journey_id, line_item_id, unit_index, customer_id,
    status, fee_basis_cents
  ) values (v_company, v_j_f, v_line_f, 1, v_c, 'RETURN_IN_PROGRESS', 12345)
  returning id into v_sti_m;
  insert into public.journey_events (
    journey_id, event_type, event_data, triggered_by, outcome
  ) values (
    v_j_f, 'payment_completed',
    jsonb_build_object('amount', 134.41, 'method', 'CARD'), 'system',
    'SUCCEEDED'
  ) returning id into v_pay_f;
  insert into public.sleep_trial_actions (
    company_id, journey_id, trial_item_id, action, status,
    refund_owed_cents, original_received_on
  ) values (
    v_company, v_j_f, v_sti_m, 'RETURN', 'COMMITTED', 12345, current_date
  ) returning id into v_act_m;
  v_view := public.return_refund_breakdown(v_act_m);
  if (v_view ->> 'tax_cents')::int <> 1096 then
    raise exception '8: override order must refund stored cents 1096, got %',
      v_view;
  end if;
  v_refund := public.record_payment_refund(
    v_pay_f, 134.41, 'CARD', 'return G', null, v_act_m);

  -- ==== 9. EXCHANGE action: tax share is always 0 =======================
  insert into public.sleep_journeys (customer_id, store_id, fulfillment_type)
  values (v_c, v_store, 'delivery') returning id into v_j_g;
  insert into public.journey_line_items (
    journey_id, item_name, quantity, unit_price
  ) values (v_j_g, 'Mattress H', 1, 100.00) returning id into v_line_g;
  insert into public.order_tax_snapshots (
    journey_id, company_id, provider, status, tax_total_cents,
    computed_at, frozen_at
  ) values (v_j_g, v_company, 'MANUAL', 'OK', 800, now(), now());
  insert into public.order_line_tax (
    line_item_id, address_group, jurisdiction_name, journey_id,
    company_id, taxable_cents, tax_cents
  ) values (v_line_g, 'DELIVERY', 'STATE', v_j_g, v_company, 10000, 800);
  insert into public.sleep_trial_items (
    company_id, journey_id, line_item_id, unit_index, customer_id,
    status, fee_basis_cents
  ) values (v_company, v_j_g, v_line_g, 1, v_c, 'EXCHANGE_IN_PROGRESS', 10000)
  returning id into v_sti_x;
  insert into public.journey_events (
    journey_id, event_type, event_data, triggered_by, outcome
  ) values (
    v_j_g, 'payment_completed',
    jsonb_build_object('amount', 108, 'method', 'CARD'), 'system',
    'SUCCEEDED'
  ) returning id into v_pay_g;
  insert into public.sleep_trial_actions (
    company_id, journey_id, trial_item_id, action, status,
    refund_owed_cents, original_received_on, replacement_delivered_on
  ) values (
    v_company, v_j_g, v_sti_x, 'EXCHANGE', 'COMMITTED', 5000,
    current_date, current_date
  ) returning id into v_act_x;
  v_view := public.return_refund_breakdown(v_act_x);
  if (v_view ->> 'tax_cents')::int <> 0
     or (v_view ->> 'merch_cents')::int <> 5000 then
    raise exception '9: exchange must be merchandise-only, got %', v_view;
  end if;
  v_refund := public.record_payment_refund(
    v_pay_g, 50.00, 'CARD', 'exchange refund', null, v_act_x);
  if (select (e.event_data ->> 'tax_cents')::int
      from public.journey_events e where e.id = v_refund) <> 0 then
    raise exception '9: exchange refund must carry zero tax';
  end if;
  if exists (
    select 1 from public.order_tax_refunds t
    where t.action_id = v_act_x
  ) then
    raise exception '9: exchange refund must not write ledger rows';
  end if;

  -- ==== 10. Void restores the ledger and the cap ========================
  -- Void journey A's first refund (act_a). If the action completed, the
  -- void delegates to reopen_sleep_trial_action (employee has
  -- sleep_trial.reopen_action); either path flips the event outcome to
  -- VOIDED, which the trigger turns into voided ledger rows + a
  -- REFUND_VOIDED event.
  select e.id into v_refund
  from public.journey_events e
  where e.journey_id = v_j_a and e.event_type = 'payment_refunded'
    and e.outcome = 'SUCCEEDED'
    and (e.event_data ->> 'action_id')::uuid = v_act_a;
  perform public.void_payment_refund(v_refund, 'void test');

  if exists (
    select 1 from public.order_tax_refunds t
    where t.refund_event_id = v_refund and t.voided_at is null
  ) then
    raise exception '10: void must void every ledger row';
  end if;
  if not exists (
    select 1 from public.order_tax_refunds t
    where t.refund_event_id = v_refund and t.voided_at is not null
  ) then
    raise exception '10: voided ledger rows missing';
  end if;
  if not exists (
    select 1 from public.order_tax_events ote
    where ote.journey_id = v_j_a and ote.action = 'REFUND_VOIDED'
      and (ote.detail ->> 'refund_event_id')::uuid = v_refund
  ) then
    raise exception '10: REFUND_VOIDED event missing';
  end if;
  -- The trigger must have run cleanly: a REFUND_VOID_FAILED row means it
  -- warned and skipped the ledger write.
  if exists (
    select 1 from public.order_tax_events ote
    where ote.action = 'REFUND_VOID_FAILED'
      and (ote.detail ->> 'refund_event_id')::uuid = v_refund
  ) then
    raise exception '10: REFUND_VOID_FAILED written - ledger void failed';
  end if;
  -- Written-sale reversal is the existing behavior: +100.00 back.
  if not exists (
    select 1 from public.written_sale_adjustments a
    where a.order_id = v_j_a and a.adjustment_type = 'refund_reversal'
      and a.correlation_id = v_refund and a.adjustment_amount = 100.00
  ) then
    raise exception '10: written-sale reversal missing';
  end if;
  -- The breakdown recomputes: voided rows no longer count, so a re-refund
  -- owes merch + full tax share again (the cap is restored).
  v_view := public.return_refund_breakdown(v_act_a);
  if (v_view ->> 'already_recorded')::boolean <> false
     or (v_view ->> 'tax_cents')::int <> 800 then
    raise exception '10: after void the breakdown must offer 800 again, got %',
      v_view;
  end if;

  -- ==== 10b. COMMITTED-path void ==========================================
  -- A COMMITTED action carrying a recorded refund only occurs when
  -- completion is blocked; every refundable fixture action completes, so
  -- act_c is flipped back to COMMITTED to exercise the un-stamp branch.
  -- The COMMITTED path is role-gated to owner/admin/manager, so this
  -- void runs under the owner identity.
  update public.sleep_trial_actions
  set status = 'COMMITTED', completed_at = null, completed_by = null
  where id = v_act_c;
  perform set_config('request.jwt.claim.sub', v_owner::text, true);
  perform set_config('request.jwt.claims',
    json_build_object('sub', v_owner::text)::text, true);

  select e.id into v_refund
  from public.journey_events e
  where e.journey_id = v_j_b and e.event_type = 'payment_refunded'
    and e.outcome = 'SUCCEEDED'
    and (e.event_data ->> 'action_id')::uuid = v_act_c;
  perform public.void_payment_refund(v_refund, 'committed void test');

  if exists (
    select 1 from public.order_tax_refunds t
    where t.refund_event_id = v_refund and t.voided_at is null
  ) then
    raise exception '10b: COMMITTED void must void every ledger row';
  end if;
  if not exists (
    select 1 from public.order_tax_refunds t
    where t.refund_event_id = v_refund and t.voided_at is not null
      and t.jurisdiction = 'STATE' and t.tax_cents = 640
  ) then
    raise exception '10b: voided 640 ledger row missing';
  end if;
  if not exists (
    select 1 from public.order_tax_events ote
    where ote.journey_id = v_j_b and ote.action = 'REFUND_VOIDED'
      and (ote.detail ->> 'refund_event_id')::uuid = v_refund
  ) then
    raise exception '10b: REFUND_VOIDED event missing';
  end if;
  if exists (
    select 1 from public.order_tax_events ote
    where ote.action = 'REFUND_VOID_FAILED'
      and (ote.detail ->> 'refund_event_id')::uuid = v_refund
  ) then
    raise exception '10b: REFUND_VOID_FAILED written - ledger void failed';
  end if;
  -- The un-stamp branch archives the refund into refund_history and
  -- clears the stamp columns.
  if (select a.refund_recorded_at from public.sleep_trial_actions a
      where a.id = v_act_c) is not null
     or jsonb_array_length((select a.refund_history
      from public.sleep_trial_actions a where a.id = v_act_c)) <> 1 then
    raise exception '10b: stamp must clear into refund_history';
  end if;
  -- Written-sale reversal restores the merchandise share (+80.00).
  if not exists (
    select 1 from public.written_sale_adjustments a
    where a.order_id = v_j_b and a.adjustment_type = 'refund_reversal'
      and a.correlation_id = v_refund and a.adjustment_amount = 80.00
  ) then
    raise exception '10b: written-sale reversal missing';
  end if;

  -- ==== 11. Cross-company visibility =====================================
  perform set_config('request.jwt.claim.sub', v_emp2::text, true);
  perform set_config('request.jwt.claims',
    json_build_object('sub', v_emp2::text)::text, true);
  v_bad := false;
  begin
    perform public.return_refund_breakdown(v_act_a);
  exception when others then
    v_bad := true;
    v_msg := sqlerrm;
  end;
  if not v_bad or v_msg <> 'journey not found' then
    raise exception '11: other-company caller must get journey not found, msg=%',
      v_msg;
  end if;
  perform set_config('request.jwt.claim.sub', v_owner::text, true);
  perform set_config('request.jwt.claims',
    json_build_object('sub', v_owner::text)::text, true);

  -- ==== final check row =================================================
  for v_row in
    select * from (values
      ('table order_tax_refunds: authenticated has no select',
       not has_table_privilege('authenticated', 'public.order_tax_refunds', 'SELECT')),
      ('table order_tax_refunds: authenticated has no insert',
       not has_table_privilege('authenticated', 'public.order_tax_refunds', 'INSERT')),
      ('table order_tax_refunds: anon has no select',
       not has_table_privilege('anon', 'public.order_tax_refunds', 'SELECT')),
      ('return_refund_breakdown: authenticated execute',
       has_function_privilege('authenticated',
         'public.return_refund_breakdown(uuid)', 'EXECUTE')),
      ('return_refund_breakdown: anon cannot execute',
       not has_function_privilege('anon',
         'public.return_refund_breakdown(uuid)', 'EXECUTE')),
      ('record_payment_refund: authenticated execute',
       has_function_privilege('authenticated',
         'public.record_payment_refund(uuid, numeric, text, text, text, uuid)', 'EXECUTE')),
      ('record_payment_refund: anon cannot execute',
       not has_function_privilege('anon',
         'public.record_payment_refund(uuid, numeric, text, text, text, uuid)', 'EXECUTE')),
      ('commission_clawback_for_refund: authenticated cannot execute',
       not has_function_privilege('authenticated',
         'public.commission_clawback_for_refund(uuid)', 'EXECUTE')),
      ('trg_tax_refund_ledger_void: authenticated cannot execute',
       not has_function_privilege('authenticated',
         'public.trg_tax_refund_ledger_void()', 'EXECUTE')),
      ('single record_payment_refund overload',
       (select count(*) = 1 from pg_proc p
        join pg_namespace n on n.oid = p.pronamespace
        where n.nspname = 'public' and p.proname = 'record_payment_refund')),
      ('single return_refund_breakdown overload',
       (select count(*) = 1 from pg_proc p
        join pg_namespace n on n.oid = p.pronamespace
        where n.nspname = 'public' and p.proname = 'return_refund_breakdown')),
      ('single commission_clawback_for_refund overload',
       (select count(*) = 1 from pg_proc p
        join pg_namespace n on n.oid = p.pronamespace
        where n.nspname = 'public' and p.proname = 'commission_clawback_for_refund')),
      ('ledger void trigger exists',
       (select count(*) = 1 from pg_trigger t
        join pg_class c on c.oid = t.tgrelid
        join pg_namespace n on n.oid = c.relnamespace
        where n.nspname = 'public' and c.relname = 'journey_events'
          and t.tgname = 'trg_zz_tax_refund_ledger_void'
          and not t.tgisinternal))
    ) as checks(name, passed)
  loop
    if not v_row.passed then
      raise exception 'final check failed: %', v_row.name;
    end if;
  end loop;

  raise notice 'tax_refund_check: all checks passed';
end $$;

rollback;
