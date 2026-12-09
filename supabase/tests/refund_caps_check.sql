-- Refund caps check. This is not a migration.
--
-- Run in a Postgres harness AFTER installing migrations 196 and 197. It
-- builds a throwaway company, store, owner + employee, customer, and a
-- battery of journeys, all inside a transaction that rolls back. The
-- key property tested is EQUIVALENCE: journey_refund_caps must return
-- exactly what record_payment_refund enforces. For each scenario the
-- non-adjust employee must succeed at allowed_cents (when > 0) and fail
-- at allowed_cents + 1, and the owner (adjust) must succeed at
-- adjust_cap_cents and fail at +1.
--
-- Two JWT identities are used: an owner (can adjust refund amounts) and
-- an 'employee' role granted payments.record_refund but NOT
-- payments.adjust_refund_amount. RETURN-action items are inserted as
-- 'RETURN_IN_PROGRESS' (stv_action_close_item requires it). Snapshots
-- are inserted directly; journey_amount_due reads
-- order_tax_snapshots.tax_total_cents, so hand-built snapshots behave
-- exactly like frozen real ones.
--
-- Every assertion raises on failure; completing the DO block means
-- everything passed. The final section returns a row of
-- has_function_privilege booleans.

begin;

-- ---- fixtures (mirrors tax_refund_check) ----
insert into public.companies (name, business_timezone)
values ('__rc__', 'America/Denver');
insert into public.companies (name, business_timezone)
values ('__rc_other__', 'America/Denver');
insert into public.stores (company_id, name, street_address, city, state, zip_code)
select id, '__rc_store__', '100 Store St', 'Denver', 'CO', '80202'
from public.companies where name = '__rc__';
insert into public.stores (company_id, name, street_address, city, state, zip_code)
select id, '__rc_other_store__', '9 Else St', 'Denver', 'CO', '80202'
from public.companies where name = '__rc_other__';
insert into public.customers (
  first_name, last_name, phone, email,
  street_address, city, state, zip_code
) values
  ('RC', 'Co', '1', 'rc-co@example.com', '1 Co St', 'Denver', 'CO', '80202');

do $$
declare
  v_company uuid;
  v_company2 uuid;
  v_store uuid;
  v_store2 uuid;
  v_owner uuid := gen_random_uuid();
  v_emp uuid := gen_random_uuid();
  v_emp2 uuid := gen_random_uuid();
  v_c uuid;

  v_j_u uuid;   -- untaxed, paid in full (a / i)
  v_j_t uuid;   -- taxed, paid to due (b)
  v_j_o uuid;   -- taxed, overpaid (c)
  v_j_p uuid;   -- taxed, committed return, overpaid (d / e)
  v_j_q uuid;   -- taxed, two units (f)
  v_j_r uuid;   -- taxed, restocking fee (g)
  v_j_c uuid;   -- cancelled unsold with deposit (h)
  v_j_e uuid;   -- exempt snapshot (j)

  v_line uuid;
  v_sti uuid; v_sti_q2 uuid;
  v_act uuid; v_act_q2 uuid;
  v_pay uuid;

  v_caps jsonb;
  v_ret jsonb;
  v_refund uuid;
  v_bad boolean;
  v_msg text;
  v_row record;
begin
  select id into v_company from public.companies where name = '__rc__';
  select id into v_company2 from public.companies where name = '__rc_other__';
  select id into v_store from public.stores where name = '__rc_store__';
  select id into v_store2 from public.stores where name = '__rc_other_store__';
  select id into v_c from public.customers where email = 'rc-co@example.com';

  insert into auth.users (
    id, email, raw_app_meta_data, raw_user_meta_data, created_at
  ) values
    (v_owner, '__rc_owner__@example.com', '{}'::jsonb, '{}'::jsonb, now()),
    (v_emp, '__rc_emp__@example.com', '{}'::jsonb, '{}'::jsonb, now()),
    (v_emp2, '__rc_emp2__@example.com', '{}'::jsonb, '{}'::jsonb, now());

  insert into public.employees (home_store_id, first_name, role, auth_user_id)
  values (v_store, '__rc_owner__', 'owner', v_owner);

  -- Non-adjust employee: record_refund but not adjust_refund_amount.
  insert into public.employees (home_store_id, first_name, role, auth_user_id)
  values (v_store, '__rc_emp__', 'employee', v_emp);
  insert into public.role_permission_grants (company_id, role, permission_key)
  values
    (v_company, 'employee', 'payments.record_refund')
  on conflict do nothing;

  -- Other-company employee for the visibility check.
  insert into public.employees (home_store_id, first_name, role, auth_user_id)
  values (v_store2, '__rc_emp2__', 'owner', v_emp2);

  perform set_config('request.jwt.claim.sub', v_owner::text, true);
  perform set_config('request.jwt.claims',
    json_build_object('sub', v_owner::text)::text, true);

  -- ==== (a)/(i) Untaxed order paid in full, no returns ==================
  -- The no-snapshot case must reproduce the pre-tax numbers exactly:
  -- due = price, effective = price, allowed = 0.
  insert into public.sleep_journeys (customer_id, store_id, fulfillment_type)
  values (v_c, v_store, 'delivery') returning id into v_j_u;
  insert into public.journey_line_items (
    journey_id, item_name, quantity, unit_price
  ) values (v_j_u, 'Mattress U', 1, 50.00) returning id into v_line;
  insert into public.journey_events (
    journey_id, event_type, event_data, triggered_by, outcome
  ) values (
    v_j_u, 'payment_completed',
    jsonb_build_object('amount', 50, 'method', 'CARD'), 'system',
    'SUCCEEDED'
  ) returning id into v_pay;

  v_caps := public.journey_refund_caps(v_j_u);
  if (v_caps ->> 'amount_due_cents')::int <> 5000
     or (v_caps ->> 'price_cents')::int <> 5000
     or (v_caps ->> 'net_paid_cents')::int <> 5000
     or (v_caps ->> 'effective_cents')::int <> 5000
     or (v_caps ->> 'credit_cents')::int <> 0
     or (v_caps ->> 'held_return_cents')::int <> 0
     or (v_caps ->> 'held_all_cents')::int <> 0
     or (v_caps ->> 'allowed_cents')::int <> 0
     or (v_caps ->> 'adjust_cap_cents')::int <> 5000
     or jsonb_array_length(v_caps -> 'returns') <> 0 then
    raise exception 'a: untaxed caps wrong: %', v_caps;
  end if;

  -- Non-adjust: allowed is 0, so ANY amount refuses.
  perform set_config('request.jwt.claim.sub', v_emp::text, true);
  perform set_config('request.jwt.claims',
    json_build_object('sub', v_emp::text)::text, true);
  v_bad := false;
  begin
    perform public.record_payment_refund(
      v_pay, 50.01, 'CARD', 'probe', null, null);
  exception when others then
    v_bad := true; v_msg := sqlerrm;
  end;
  if not v_bad or v_msg not like 'No refund is due on this order%' then
    raise exception 'a: non-adjust refund should refuse, msg=%', v_msg;
  end if;

  -- Adjust: cap is net minus held = 5000; +1 fails, exact succeeds.
  perform set_config('request.jwt.claim.sub', v_owner::text, true);
  perform set_config('request.jwt.claims',
    json_build_object('sub', v_owner::text)::text, true);
  v_bad := false;
  begin
    perform public.record_payment_refund(
      v_pay, 50.01, 'CARD', 'probe', null, null);
  exception when others then
    v_bad := true; v_msg := sqlerrm;
  end;
  if not v_bad or v_msg not like 'This refund would touch money held%' then
    raise exception 'a: adjust over-cap should refuse, msg=%', v_msg;
  end if;
  v_refund := public.record_payment_refund(
    v_pay, 50.00, 'CARD', 'full refund', null, null);
  if v_refund is null then
    raise exception 'a: adjust cap refund should succeed';
  end if;
  v_caps := public.journey_refund_caps(v_j_u);
  if (v_caps ->> 'net_paid_cents')::int <> 0
     or (v_caps ->> 'adjust_cap_cents')::int <> 0 then
    raise exception 'a: post-refund caps wrong: %', v_caps;
  end if;

  -- ==== (b) Taxed order paid to due: allowed must be 0 =================
  -- The pre-196 bug: credit was computed on the pre-tax price so a fully
  -- paid order showed a "credit" equal to the tax.
  insert into public.sleep_journeys (customer_id, store_id, fulfillment_type)
  values (v_c, v_store, 'delivery') returning id into v_j_t;
  insert into public.journey_line_items (
    journey_id, item_name, quantity, unit_price
  ) values (v_j_t, 'Mattress T', 1, 100.00) returning id into v_line;
  insert into public.order_tax_snapshots (
    journey_id, company_id, provider, status, tax_total_cents,
    computed_at, frozen_at
  ) values (v_j_t, v_company, 'MANUAL', 'OK', 800, now(), now());
  insert into public.journey_events (
    journey_id, event_type, event_data, triggered_by, outcome
  ) values (
    v_j_t, 'payment_completed',
    jsonb_build_object('amount', 108, 'method', 'CARD'), 'system',
    'SUCCEEDED'
  ) returning id into v_pay;

  v_caps := public.journey_refund_caps(v_j_t);
  if (v_caps ->> 'amount_due_cents')::int <> 10800
     or (v_caps ->> 'price_cents')::int <> 10000
     or (v_caps ->> 'net_paid_cents')::int <> 10800
     or (v_caps ->> 'effective_cents')::int <> 10800
     or (v_caps ->> 'credit_cents')::int <> 0
     or (v_caps ->> 'allowed_cents')::int <> 0
     or (v_caps ->> 'adjust_cap_cents')::int <> 10800 then
    raise exception 'b: taxed paid-to-due caps wrong: %', v_caps;
  end if;

  perform set_config('request.jwt.claim.sub', v_emp::text, true);
  perform set_config('request.jwt.claims',
    json_build_object('sub', v_emp::text)::text, true);
  v_bad := false;
  begin
    perform public.record_payment_refund(
      v_pay, 8.00, 'CARD', 'tax share probe', null, null);
  exception when others then
    v_bad := true; v_msg := sqlerrm;
  end;
  if not v_bad or v_msg not like 'No refund is due on this order%' then
    raise exception 'b: tax share must not be refundable unlinked, msg=%',
      v_msg;
  end if;
  perform set_config('request.jwt.claim.sub', v_owner::text, true);
  perform set_config('request.jwt.claims',
    json_build_object('sub', v_owner::text)::text, true);
  v_bad := false;
  begin
    perform public.record_payment_refund(
      v_pay, 108.01, 'CARD', 'probe', null, null);
  exception when others then
    v_bad := true; v_msg := sqlerrm;
  end;
  if not v_bad or v_msg not like 'This refund would touch money held%' then
    raise exception 'b: adjust over-cap should refuse, msg=%', v_msg;
  end if;
  v_refund := public.record_payment_refund(
    v_pay, 108.00, 'CARD', 'full refund', null, null);

  -- ==== (c) Taxed order overpaid by $10 =================================
  insert into public.sleep_journeys (customer_id, store_id, fulfillment_type)
  values (v_c, v_store, 'delivery') returning id into v_j_o;
  insert into public.journey_line_items (
    journey_id, item_name, quantity, unit_price
  ) values (v_j_o, 'Mattress O', 1, 100.00) returning id into v_line;
  insert into public.order_tax_snapshots (
    journey_id, company_id, provider, status, tax_total_cents,
    computed_at, frozen_at
  ) values (v_j_o, v_company, 'MANUAL', 'OK', 800, now(), now());
  insert into public.journey_events (
    journey_id, event_type, event_data, triggered_by, outcome
  ) values (
    v_j_o, 'payment_completed',
    jsonb_build_object('amount', 118, 'method', 'CARD'), 'system',
    'SUCCEEDED'
  ) returning id into v_pay;

  v_caps := public.journey_refund_caps(v_j_o);
  if (v_caps ->> 'credit_cents')::int <> 1000
     or (v_caps ->> 'allowed_cents')::int <> 1000
     or (v_caps ->> 'adjust_cap_cents')::int <> 11800 then
    raise exception 'c: overpaid caps wrong: %', v_caps;
  end if;

  -- Non-adjust: allowed + 1 fails, allowed succeeds.
  perform set_config('request.jwt.claim.sub', v_emp::text, true);
  perform set_config('request.jwt.claims',
    json_build_object('sub', v_emp::text)::text, true);
  v_bad := false;
  begin
    perform public.record_payment_refund(
      v_pay, 10.01, 'CARD', 'probe', null, null);
  exception when others then
    v_bad := true; v_msg := sqlerrm;
  end;
  if not v_bad or v_msg not like '%exactly $10.00%' then
    raise exception 'c: overpay +1 should demand $10.00, msg=%', v_msg;
  end if;
  v_refund := public.record_payment_refund(
    v_pay, 10.00, 'CARD', 'overpayment', null, null);

  -- Adjust: cap is net minus held = 10800 after the credit refund.
  v_caps := public.journey_refund_caps(v_j_o);
  if (v_caps ->> 'net_paid_cents')::int <> 10800
     or (v_caps ->> 'allowed_cents')::int <> 0
     or (v_caps ->> 'adjust_cap_cents')::int <> 10800 then
    raise exception 'c: post-credit caps wrong: %', v_caps;
  end if;
  perform set_config('request.jwt.claim.sub', v_owner::text, true);
  perform set_config('request.jwt.claims',
    json_build_object('sub', v_owner::text)::text, true);
  v_bad := false;
  begin
    perform public.record_payment_refund(
      v_pay, 108.01, 'CARD', 'probe', null, null);
  exception when others then
    v_bad := true; v_msg := sqlerrm;
  end;
  if not v_bad or v_msg not like 'This refund would touch money held%' then
    raise exception 'c: adjust over-cap should refuse, msg=%', v_msg;
  end if;
  v_refund := public.record_payment_refund(
    v_pay, 108.00, 'CARD', 'remainder', null, null);

  -- ==== (d)/(e) Taxed order, committed unrefunded RETURN, overpaid ======
  -- owed 8000 + tax share 640 = 8640 is held money: allowed excludes it.
  insert into public.sleep_journeys (customer_id, store_id, fulfillment_type)
  values (v_c, v_store, 'delivery') returning id into v_j_p;
  insert into public.journey_line_items (
    journey_id, item_name, quantity, unit_price
  ) values (v_j_p, 'Mattress P', 1, 100.00) returning id into v_line;
  insert into public.order_tax_snapshots (
    journey_id, company_id, provider, status, tax_total_cents,
    computed_at, frozen_at
  ) values (v_j_p, v_company, 'MANUAL', 'OK', 800, now(), now());
  insert into public.order_line_tax (
    line_item_id, address_group, jurisdiction_name, journey_id,
    company_id, taxable_cents, tax_cents
  ) values (v_line, 'DELIVERY', 'STATE', v_j_p, v_company, 10000, 800);
  insert into public.sleep_trial_items (
    company_id, journey_id, line_item_id, unit_index, customer_id,
    status, fee_basis_cents
  ) values
    (v_company, v_j_p, v_line, 1, v_c, 'RETURN_IN_PROGRESS', 10000)
  returning id into v_sti;
  insert into public.journey_events (
    journey_id, event_type, event_data, triggered_by, outcome
  ) values (
    v_j_p, 'payment_completed',
    jsonb_build_object('amount', 118, 'method', 'CARD'), 'system',
    'SUCCEEDED'
  ) returning id into v_pay;
  insert into public.sleep_trial_actions (
    company_id, journey_id, trial_item_id, action, status,
    refund_owed_cents, original_received_on
  ) values (
    v_company, v_j_p, v_sti, 'RETURN', 'COMMITTED', 8000, current_date
  ) returning id into v_act;

  v_caps := public.journey_refund_caps(v_j_p);
  -- effective = 10800 - (8000 + 640) = 2160; credit = 11800 - 2160 = 9640;
  -- held = 8640; allowed = 1000; adjust cap = 11800 - 8640 = 3160.
  if (v_caps ->> 'effective_cents')::int <> 2160
     or (v_caps ->> 'credit_cents')::int <> 9640
     or (v_caps ->> 'held_return_cents')::int <> 8640
     or (v_caps ->> 'held_all_cents')::int <> 8640
     or (v_caps ->> 'allowed_cents')::int <> 1000
     or (v_caps ->> 'adjust_cap_cents')::int <> 3160
     or jsonb_array_length(v_caps -> 'returns') <> 1 then
    raise exception 'd: pending-return caps wrong: %', v_caps;
  end if;
  v_ret := v_caps -> 'returns' -> 0;
  if (v_ret ->> 'action_id')::uuid <> v_act
     or (v_ret ->> 'trial_item_id')::uuid <> v_sti
     or v_ret ->> 'status' <> 'COMMITTED'
     or (v_ret ->> 'refund_recorded')::boolean <> false
     or (v_ret ->> 'merch_cents')::int <> 8000
     or (v_ret ->> 'tax_cents')::int <> 640
     or (v_ret ->> 'total_cents')::int <> 8640
     or jsonb_array_length(v_ret -> 'by_jurisdiction') <> 1 then
    raise exception 'd: returns entry wrong: %', v_ret;
  end if;

  -- Non-adjust: allowed + 1 fails, allowed succeeds.
  perform set_config('request.jwt.claim.sub', v_emp::text, true);
  perform set_config('request.jwt.claims',
    json_build_object('sub', v_emp::text)::text, true);
  v_bad := false;
  begin
    perform public.record_payment_refund(
      v_pay, 10.01, 'CARD', 'probe', null, null);
  exception when others then
    v_bad := true; v_msg := sqlerrm;
  end;
  if not v_bad or v_msg not like '%exactly $10.00%' then
    raise exception 'd: overpay +1 should demand $10.00, msg=%', v_msg;
  end if;
  v_refund := public.record_payment_refund(
    v_pay, 10.00, 'CARD', 'overpayment', null, null);

  -- The remaining credit is all held for the pending return.
  v_bad := false;
  begin
    perform public.record_payment_refund(
      v_pay, 0.01, 'CARD', 'probe', null, null);
  exception when others then
    v_bad := true; v_msg := sqlerrm;
  end;
  if not v_bad or v_msg not like 'No unlinked refund is due on this order%'
    then
    raise exception 'd: pending return tax must be held, msg=%', v_msg;
  end if;

  -- The linked refund amount must equal returns[].total_cents exactly.
  v_caps := public.journey_refund_caps(v_j_p);
  v_bad := false;
  begin
    perform public.record_payment_refund(
      v_pay, 80.00, 'CARD', 'merch only', null, v_act);
  exception when others then
    v_bad := true; v_msg := sqlerrm;
  end;
  if not v_bad or v_msg not like '%exactly $86.40%' then
    raise exception 'd: linked merch-only should demand $86.40, msg=%',
      v_msg;
  end if;
  v_refund := public.record_payment_refund(
    v_pay,
    ((v_caps -> 'returns' -> 0 ->> 'total_cents')::numeric) / 100.0,
    'CARD', 'linked return', null, v_act);
  if v_refund is null then
    raise exception 'd: linked refund of returns[].total_cents failed';
  end if;

  -- (e) After the linked refund: the ledger reports recorded values.
  v_caps := public.journey_refund_caps(v_j_p);
  -- net = 11800 - 1000 - 8640 = 2160; effective still 2160 (ledger share);
  -- held drops to 0 (the action is stamped).
  if (v_caps ->> 'net_paid_cents')::int <> 2160
     or (v_caps ->> 'effective_cents')::int <> 2160
     or (v_caps ->> 'credit_cents')::int <> 0
     or (v_caps ->> 'held_return_cents')::int <> 0
     or (v_caps ->> 'allowed_cents')::int <> 0
     or (v_caps ->> 'adjust_cap_cents')::int <> 2160 then
    raise exception 'e: post-refund caps wrong: %', v_caps;
  end if;
  v_ret := v_caps -> 'returns' -> 0;
  if v_ret is null
     or (v_ret ->> 'refund_recorded')::boolean <> true
     or (v_ret ->> 'merch_cents')::int <> 8000
     or (v_ret ->> 'tax_cents')::int <> 640 then
    raise exception 'e: recorded returns entry wrong: %', v_ret;
  end if;

  -- Adjust: cap = net = 2160.
  perform set_config('request.jwt.claim.sub', v_owner::text, true);
  perform set_config('request.jwt.claims',
    json_build_object('sub', v_owner::text)::text, true);
  v_bad := false;
  begin
    perform public.record_payment_refund(
      v_pay, 21.61, 'CARD', 'probe', null, null);
  exception when others then
    v_bad := true; v_msg := sqlerrm;
  end;
  if not v_bad or v_msg not like 'This refund would touch money held%' then
    raise exception 'e: adjust over-cap should refuse, msg=%', v_msg;
  end if;
  v_refund := public.record_payment_refund(
    v_pay, 21.60, 'CARD', 'remainder', null, null);

  -- ==== (f) Two units on one line, one returned =========================
  -- qty-2 line at $50/unit: line tax STATE 400 + CITY 200 splits 300/unit.
  insert into public.sleep_journeys (customer_id, store_id, fulfillment_type)
  values (v_c, v_store, 'delivery') returning id into v_j_q;
  insert into public.journey_line_items (
    journey_id, item_name, quantity, unit_price
  ) values (v_j_q, 'Mattress Q', 2, 50.00) returning id into v_line;
  insert into public.order_tax_snapshots (
    journey_id, company_id, provider, status, tax_total_cents,
    computed_at, frozen_at
  ) values (v_j_q, v_company, 'MANUAL', 'OK', 600, now(), now());
  insert into public.order_line_tax (
    line_item_id, address_group, jurisdiction_name, journey_id,
    company_id, taxable_cents, tax_cents
  ) values
    (v_line, 'DELIVERY', 'STATE', v_j_q, v_company, 10000, 400),
    (v_line, 'DELIVERY', 'CITY', v_j_q, v_company, 10000, 200);
  insert into public.sleep_trial_items (
    company_id, journey_id, line_item_id, unit_index, customer_id,
    status, fee_basis_cents
  ) values
    (v_company, v_j_q, v_line, 1, v_c, 'RETURN_IN_PROGRESS', 5000)
  returning id into v_sti;
  insert into public.sleep_trial_items (
    company_id, journey_id, line_item_id, unit_index, customer_id,
    status, fee_basis_cents
  ) values
    (v_company, v_j_q, v_line, 2, v_c, 'RETURN_IN_PROGRESS', 5000)
  returning id into v_sti_q2;
  insert into public.journey_events (
    journey_id, event_type, event_data, triggered_by, outcome
  ) values (
    v_j_q, 'payment_completed',
    jsonb_build_object('amount', 106, 'method', 'CARD'), 'system',
    'SUCCEEDED'
  ) returning id into v_pay;
  insert into public.sleep_trial_actions (
    company_id, journey_id, trial_item_id, action, status,
    refund_owed_cents, original_received_on
  ) values (
    v_company, v_j_q, v_sti, 'RETURN', 'COMMITTED', 5000, current_date
  ) returning id into v_act;
  insert into public.sleep_trial_actions (
    company_id, journey_id, trial_item_id, action, status,
    refund_owed_cents, original_received_on
  ) values (
    v_company, v_j_q, v_sti_q2, 'RETURN', 'COMMITTED', 5000, current_date
  ) returning id into v_act_q2;

  v_caps := public.journey_refund_caps(v_j_q);
  -- effective = 10600 - 2 * 5300 = 0; credit = 10600; held = 10600;
  -- allowed = 0; adjust cap = 0.
  if (v_caps ->> 'effective_cents')::int <> 0
     or (v_caps ->> 'credit_cents')::int <> 10600
     or (v_caps ->> 'held_return_cents')::int <> 10600
     or (v_caps ->> 'allowed_cents')::int <> 0
     or (v_caps ->> 'adjust_cap_cents')::int <> 0
     or jsonb_array_length(v_caps -> 'returns') <> 2 then
    raise exception 'f: two-unit caps wrong: %', v_caps;
  end if;
  select e into v_ret from jsonb_array_elements(v_caps -> 'returns') e
    where (e ->> 'action_id')::uuid = v_act;
  if v_ret is null
     or (v_ret ->> 'tax_cents')::int <> 300
     or (v_ret ->> 'total_cents')::int <> 5300
     or jsonb_array_length(v_ret -> 'by_jurisdiction') <> 2 then
    raise exception 'f: unit share should be 300 (200+100): %', v_ret;
  end if;

  perform set_config('request.jwt.claim.sub', v_emp::text, true);
  perform set_config('request.jwt.claims',
    json_build_object('sub', v_emp::text)::text, true);
  v_bad := false;
  begin
    perform public.record_payment_refund(
      v_pay, 0.01, 'CARD', 'probe', null, null);
  exception when others then
    v_bad := true; v_msg := sqlerrm;
  end;
  if not v_bad or v_msg not like 'No unlinked refund is due on this order%'
    then
    raise exception 'f: pending returns hold everything, msg=%', v_msg;
  end if;
  -- Linked refund of unit 1 at returns[].total_cents = 5300.
  v_refund := public.record_payment_refund(
    v_pay,
    (v_ret ->> 'total_cents')::numeric / 100.0,
    'CARD', 'return Q1', null, v_act);

  -- After unit 1: unit 2 still held (owed + its own tax share).
  v_caps := public.journey_refund_caps(v_j_q);
  if (v_caps ->> 'net_paid_cents')::int <> 5300
     or (v_caps ->> 'effective_cents')::int <> 0
     or (v_caps ->> 'credit_cents')::int <> 5300
     or (v_caps ->> 'held_return_cents')::int <> 5300
     or (v_caps ->> 'allowed_cents')::int <> 0 then
    raise exception 'f: post-unit-1 caps wrong: %', v_caps;
  end if;
  select e into v_ret from jsonb_array_elements(v_caps -> 'returns') e
    where (e ->> 'action_id')::uuid = v_act;
  if v_ret is null
     or (v_ret ->> 'refund_recorded')::boolean <> true
     or (v_ret ->> 'tax_cents')::int <> 300 then
    raise exception 'f: recorded unit-1 entry wrong: %', v_ret;
  end if;
  select e into v_ret from jsonb_array_elements(v_caps -> 'returns') e
    where (e ->> 'action_id')::uuid = v_act_q2;
  if v_ret is null
     or (v_ret ->> 'refund_recorded')::boolean <> false
     or (v_ret ->> 'tax_cents')::int <> 300 then
    raise exception 'f: pending unit-2 entry wrong: %', v_ret;
  end if;
  perform set_config('request.jwt.claim.sub', v_owner::text, true);
  perform set_config('request.jwt.claims',
    json_build_object('sub', v_owner::text)::text, true);

  -- ==== (g) Restocking fee: retained fee keeps its tax share ============
  insert into public.sleep_journeys (customer_id, store_id, fulfillment_type)
  values (v_c, v_store, 'delivery') returning id into v_j_r;
  insert into public.journey_line_items (
    journey_id, item_name, quantity, unit_price
  ) values (v_j_r, 'Mattress R', 1, 100.00) returning id into v_line;
  insert into public.order_tax_snapshots (
    journey_id, company_id, provider, status, tax_total_cents,
    computed_at, frozen_at
  ) values (v_j_r, v_company, 'MANUAL', 'OK', 800, now(), now());
  insert into public.order_line_tax (
    line_item_id, address_group, jurisdiction_name, journey_id,
    company_id, taxable_cents, tax_cents
  ) values (v_line, 'DELIVERY', 'STATE', v_j_r, v_company, 10000, 800);
  insert into public.sleep_trial_items (
    company_id, journey_id, line_item_id, unit_index, customer_id,
    status, fee_basis_cents
  ) values
    (v_company, v_j_r, v_line, 1, v_c, 'RETURN_IN_PROGRESS', 10000)
  returning id into v_sti;
  insert into public.journey_events (
    journey_id, event_type, event_data, triggered_by, outcome
  ) values (
    v_j_r, 'payment_completed',
    jsonb_build_object('amount', 108, 'method', 'CARD'), 'system',
    'SUCCEEDED'
  ) returning id into v_pay;
  -- owed = credit 10000 - fee 2000 = 8000 -> tax share = 800 * 80% = 640.
  insert into public.sleep_trial_actions (
    company_id, journey_id, trial_item_id, action, status,
    refund_owed_cents, original_received_on, locked_fee_cents
  ) values (
    v_company, v_j_r, v_sti, 'RETURN', 'COMMITTED', 8000,
    current_date, 2000
  ) returning id into v_act;

  v_caps := public.journey_refund_caps(v_j_r);
  if (v_caps ->> 'effective_cents')::int <> 2160
     or (v_caps ->> 'credit_cents')::int <> 8640
     or (v_caps ->> 'held_return_cents')::int <> 8640
     or (v_caps ->> 'allowed_cents')::int <> 0
     or (v_caps ->> 'adjust_cap_cents')::int <> 2160 then
    raise exception 'g: fee caps wrong: %', v_caps;
  end if;
  v_ret := v_caps -> 'returns' -> 0;
  if v_ret is null
     or (v_ret ->> 'merch_cents')::int <> 8000
     or (v_ret ->> 'tax_cents')::int <> 640
     or (v_ret ->> 'total_cents')::int <> 8640 then
    raise exception 'g: fee keeps its tax share: %', v_ret;
  end if;

  -- Adjust cap 2160: +1 fails, exact succeeds. The adjust refund drains
  -- the residual due while the return's owed + tax stays held.
  v_bad := false;
  begin
    perform public.record_payment_refund(
      v_pay, 21.61, 'CARD', 'probe', null, null);
  exception when others then
    v_bad := true; v_msg := sqlerrm;
  end;
  if not v_bad or v_msg not like 'This refund would touch money held%' then
    raise exception 'g: adjust over-cap should refuse, msg=%', v_msg;
  end if;
  v_refund := public.record_payment_refund(
    v_pay, 21.60, 'CARD', 'residual', null, null);
  -- After: net 8640, effective 2160, credit 6480, held 8640. allowed is
  -- negative; the caps report the honest negative so the client never
  -- has to clamp.
  v_caps := public.journey_refund_caps(v_j_r);
  if (v_caps ->> 'net_paid_cents')::int <> 8640
     or (v_caps ->> 'credit_cents')::int <> 6480
     or (v_caps ->> 'held_return_cents')::int <> 8640
     or (v_caps ->> 'allowed_cents')::int <> -2160
     or (v_caps ->> 'adjust_cap_cents')::int <> 0 then
    raise exception 'g: post-adjust caps wrong: %', v_caps;
  end if;

  -- ==== (h) Cancelled unsold order with a deposit =======================
  insert into public.sleep_journeys (customer_id, store_id, fulfillment_type)
  values (v_c, v_store, 'delivery') returning id into v_j_c;
  insert into public.journey_line_items (
    journey_id, item_name, quantity, unit_price
  ) values (v_j_c, 'Mattress C', 1, 50.00) returning id into v_line;
  insert into public.journey_events (
    journey_id, event_type, event_data, triggered_by, outcome
  ) values (
    v_j_c, 'deposit_received',
    jsonb_build_object('amount', 10, 'method', 'CARD'), 'system',
    'SUCCEEDED'
  ) returning id into v_pay;
  -- Same path the Cancel button takes: the event itself flips the state.
  insert into public.journey_events (
    journey_id, event_type, event_data, triggered_by
  ) values (
    v_j_c, 'journey_cancelled',
    jsonb_build_object('reason', 'customer cancelled'), 'system'
  );
  if (select j.cancelled_at from public.sleep_journeys j
      where j.id = v_j_c) is null then
    raise exception 'h: journey_cancelled did not cancel the journey';
  end if;

  v_caps := public.journey_refund_caps(v_j_c);
  -- 201: a cancelled journey's effective total is 0, so the whole $10
  -- deposit is refundable credit. allowed = 1000 is the exact amount a
  -- non-adjust caller must pass; the adjust cap is the same with nothing
  -- held. net and amount_due are unchanged.
  if (v_caps ->> 'net_paid_cents')::int <> 1000
     or (v_caps ->> 'amount_due_cents')::int <> 5000
     or (v_caps ->> 'effective_cents')::int <> 0
     or (v_caps ->> 'credit_cents')::int <> 1000
     or (v_caps ->> 'allowed_cents')::int <> 1000
     or (v_caps ->> 'adjust_cap_cents')::int <> 1000 then
    raise exception 'h: cancelled caps wrong: %', v_caps;
  end if;

  -- A non-adjust caller must still pass the exact allowed amount.
  perform set_config('request.jwt.claim.sub', v_emp::text, true);
  perform set_config('request.jwt.claims',
    json_build_object('sub', v_emp::text)::text, true);
  v_bad := false;
  begin
    perform public.record_payment_refund(
      v_pay, 9.99, 'CARD', 'short', null, null);
  exception when others then
    v_bad := true; v_msg := sqlerrm;
  end;
  if not v_bad or v_msg not like 'This refund must be exactly%' then
    raise exception 'h: short refund must be exact-amount rejected, msg=%', v_msg;
  end if;
  -- The exact full deposit now records under the plain refund permission.
  v_refund := public.record_payment_refund(
    v_pay, 10.00, 'CARD', 'deposit refund', null, null);

  -- The owner over-cap probe is still refused: nothing may pass the cap.
  perform set_config('request.jwt.claim.sub', v_owner::text, true);
  perform set_config('request.jwt.claims',
    json_build_object('sub', v_owner::text)::text, true);
  v_bad := false;
  begin
    perform public.record_payment_refund(
      v_pay, 10.01, 'CARD', 'probe', null, null);
  exception when others then
    v_bad := true; v_msg := sqlerrm;
  end;
  if not v_bad then
    raise exception 'h: adjust over-cap should refuse, msg=%', v_msg;
  end if;

  -- ==== (j) Exempt snapshot: zero tax, zero tax refund ==================
  insert into public.sleep_journeys (customer_id, store_id, fulfillment_type)
  values (v_c, v_store, 'delivery') returning id into v_j_e;
  insert into public.journey_line_items (
    journey_id, item_name, quantity, unit_price
  ) values (v_j_e, 'Mattress E', 1, 50.00) returning id into v_line;
  insert into public.order_tax_snapshots (
    journey_id, company_id, provider, status, exempt, tax_total_cents,
    computed_at, frozen_at
  ) values (v_j_e, v_company, 'MANUAL', 'EXEMPT', true, 0, now(), now());
  insert into public.journey_events (
    journey_id, event_type, event_data, triggered_by, outcome
  ) values (
    v_j_e, 'payment_completed',
    jsonb_build_object('amount', 55, 'method', 'CARD'), 'system',
    'SUCCEEDED'
  ) returning id into v_pay;

  v_caps := public.journey_refund_caps(v_j_e);
  if (v_caps ->> 'amount_due_cents')::int <> 5000
     or (v_caps ->> 'net_paid_cents')::int <> 5500
     or (v_caps ->> 'effective_cents')::int <> 5000
     or (v_caps ->> 'credit_cents')::int <> 500
     or (v_caps ->> 'allowed_cents')::int <> 500
     or (v_caps ->> 'adjust_cap_cents')::int <> 5500 then
    raise exception 'j: exempt caps wrong: %', v_caps;
  end if;

  perform set_config('request.jwt.claim.sub', v_emp::text, true);
  perform set_config('request.jwt.claims',
    json_build_object('sub', v_emp::text)::text, true);
  v_bad := false;
  begin
    perform public.record_payment_refund(
      v_pay, 5.01, 'CARD', 'probe', null, null);
  exception when others then
    v_bad := true; v_msg := sqlerrm;
  end;
  if not v_bad or v_msg not like '%exactly $5.00%' then
    raise exception 'j: overpay +1 should demand $5.00, msg=%', v_msg;
  end if;
  v_refund := public.record_payment_refund(
    v_pay, 5.00, 'CARD', 'overpayment', null, null);
  perform set_config('request.jwt.claim.sub', v_owner::text, true);
  perform set_config('request.jwt.claims',
    json_build_object('sub', v_owner::text)::text, true);

  -- ==== company isolation ===============================================
  perform set_config('request.jwt.claim.sub', v_emp2::text, true);
  perform set_config('request.jwt.claims',
    json_build_object('sub', v_emp2::text)::text, true);
  v_bad := false;
  begin
    perform public.journey_refund_caps(v_j_u);
  exception when others then
    v_bad := true; v_msg := sqlerrm;
  end;
  if not v_bad or v_msg <> 'journey not found' then
    raise exception 'isolation: other-company caller must get journey not found, msg=%',
      v_msg;
  end if;
  perform set_config('request.jwt.claim.sub', v_owner::text, true);
  perform set_config('request.jwt.claims',
    json_build_object('sub', v_owner::text)::text, true);

  -- ==== final check row =================================================
  for v_row in
    select * from (values
      ('journey_refund_caps: authenticated execute',
       has_function_privilege('authenticated',
         'public.journey_refund_caps(uuid)', 'EXECUTE')),
      ('journey_refund_caps: anon cannot execute',
       not has_function_privilege('anon',
         'public.journey_refund_caps(uuid)', 'EXECUTE')),
      ('journey_refund_caps: public cannot execute',
       not has_function_privilege('public',
         'public.journey_refund_caps(uuid)', 'EXECUTE')),
      ('single journey_refund_caps overload',
       (select count(*) = 1 from pg_proc p
        join pg_namespace n on n.oid = p.pronamespace
        where n.nspname = 'public'
          and p.proname = 'journey_refund_caps'))
    ) as checks(name, passed)
  loop
    if not v_row.passed then
      raise exception 'final check failed: %', v_row.name;
    end if;
  end loop;

  raise notice 'refund_caps_check: all assertions passed';
end;
$$;

rollback;
