-- Cancelled-order refund check. This is not a migration.
--
-- Run in a Postgres harness AFTER installing migration 201. It builds a
-- throwaway company, store, owner + non-adjust employee, customer, and
-- cancelled journeys inside a transaction that rolls back. Every
-- assertion raises on failure; completing the DO block means
-- everything passed.
--
-- Two JWT identities are used: an owner (payments.adjust_refund_amount
-- is implicit for owner) and an 'employee' role granted
-- payments.record_refund but NOT payments.adjust_refund_amount, so the
-- exact-amount checks are real.
--
-- Cancelling is done by inserting the journey_cancelled event itself so
-- the real cancel trigger runs. The tax fixtures are inserted directly:
-- the refund code reads order_tax_snapshots / order_tax_lines and never
-- recomputes them, so hand-built snapshots behave exactly like frozen
-- real ones for this purpose.

begin;

insert into public.companies (name, business_timezone)
values ('__crr__', 'America/Denver');
insert into public.stores (company_id, name, street_address, city, state, zip_code)
select id, '__crr_store__', '100 Store St', 'Denver', 'CO', '80202'
from public.companies where name = '__crr__';
insert into public.customers (
  first_name, last_name, phone, email,
  street_address, city, state, zip_code
) values
  ('CR', 'Co', '1', 'crr-co@example.com', '1 Co St', 'Denver', 'CO', '80202');

do $$
declare
  v_company uuid;
  v_store uuid;
  v_c uuid;
  v_owner uuid := gen_random_uuid();
  v_emp uuid := gen_random_uuid();
  v_owner_id uuid;

  v_j1 uuid;  -- cancelled, exactly paid, untaxed ($100 paid on $100)
  v_j2 uuid;  -- cancelled, underpaid ($200 deposit on $652.40)
  v_j3 uuid;  -- cancelled, overpaid ($120 paid on $100)
  v_j4 uuid;  -- cancelled, taxed, exactly paid ($200 + $14 tax = $214)
  v_j5 uuid;  -- cancelled, taxed, partial refunds by adjust caller
  v_j6 uuid;  -- cancelled, open COMMITTED return holding $50
  v_j7 uuid;  -- NOT cancelled, exactly paid (regression)

  v_line uuid;
  v_sti uuid;
  v_pay1 uuid; v_pay2 uuid; v_pay3 uuid; v_pay4 uuid;
  v_pay5 uuid; v_pay6 uuid; v_pay7 uuid;

  v_caps jsonb;
  v_ev public.journey_events%rowtype;
  v_bad boolean;
  v_msg text;
  v_tax_total integer;
  v_merch_total integer;
begin
  select id into v_company from public.companies where name = '__crr__';
  select id into v_store from public.stores where name = '__crr_store__';
  select id into v_c from public.customers where email = 'crr-co@example.com';

  insert into auth.users (
    id, email, raw_app_meta_data, raw_user_meta_data, created_at
  ) values
    (v_owner, '__crr_owner__@example.com', '{}'::jsonb, '{}'::jsonb, now()),
    (v_emp, '__crr_emp__@example.com', '{}'::jsonb, '{}'::jsonb, now());

  insert into public.employees (home_store_id, first_name, role, auth_user_id)
  values (v_store, '__crr_owner__', 'owner', v_owner);
  select id into v_owner_id from public.employees
    where auth_user_id = v_owner;

  insert into public.employees (home_store_id, first_name, role, auth_user_id)
  values (v_store, '__crr_emp__', 'employee', v_emp);
  insert into public.role_permission_grants (company_id, role, permission_key)
  values (v_company, 'employee', 'payments.record_refund')
  on conflict do nothing;

  perform set_config('request.jwt.claim.sub', v_owner::text, true);
  perform set_config('request.jwt.claims',
    json_build_object('sub', v_owner::text)::text, true);

  -- ============ Journey 1: cancelled, exactly paid, untaxed ============
  insert into public.sleep_journeys (customer_id, store_id, fulfillment_type)
  values (v_c, v_store, 'delivery') returning id into v_j1;
  insert into public.journey_line_items (
    journey_id, item_name, quantity, unit_price
  ) values (v_j1, 'Mattress', 1, 100.00);
  insert into public.journey_events (
    journey_id, event_type, event_data, triggered_by, outcome
  ) values (v_j1, 'payment_completed',
    jsonb_build_object('amount', 100, 'method', 'CARD'), 'system',
    'SUCCEEDED') returning id into v_pay1;
  insert into public.journey_events (journey_id, event_type, event_data, triggered_by)
  values (v_j1, 'journey_cancelled', '{"reason":"changed mind"}', 'system');

  v_caps := public.journey_refund_caps(v_j1);
  if (v_caps ->> 'effective_cents')::int <> 0
     or (v_caps ->> 'credit_cents')::int <> 10000
     or (v_caps ->> 'allowed_cents')::int <> 10000
     or (v_caps ->> 'adjust_cap_cents')::int <> 10000 then
    raise exception 'j1 caps wrong: %', v_caps;
  end if;

  -- Non-adjust: a smaller amount must be rejected, the exact amount ok.
  perform set_config('request.jwt.claim.sub', v_emp::text, true);
  perform set_config('request.jwt.claims',
    json_build_object('sub', v_emp::text)::text, true);
  v_bad := false;
  begin
    perform public.record_payment_refund(v_pay1, 50.00, 'CARD', 'short', null, null);
  exception when others then v_bad := true; v_msg := sqlerrm; end;
  if not v_bad or v_msg not like 'This refund must be exactly%' then
    raise exception 'j1 partial refund was not exact-amount rejected: %', v_msg;
  end if;

  perform public.record_payment_refund(v_pay1, 100.00, 'CARD', 'cancel refund', null, null);

  select * into v_ev from public.journey_events
    where journey_id = v_j1 and event_type = 'payment_refunded';
  if (v_ev.event_data ->> 'tax_cents')::int <> 0
     or (v_ev.event_data ->> 'merchandise_cents')::int <> 10000 then
    raise exception 'j1 refund event split wrong: %', v_ev.event_data;
  end if;

  -- A second refund on the drained payment must fail.
  v_bad := false;
  begin
    perform public.record_payment_refund(v_pay1, 100.00, 'CARD', 'again', null, null);
  exception when others then v_bad := true; v_msg := sqlerrm; end;
  if not v_bad then
    raise exception 'j1 second full refund was not rejected';
  end if;

  -- The cancelled journey's state must not have moved to Quoted and no
  -- balance-due event may exist.
  if exists (
    select 1 from public.journey_events
    where journey_id = v_j1
      and event_type = 'line_items_changed_balance_due'
  ) then
    raise exception 'j1 got a balance-due event on a cancelled journey';
  end if;

  -- ============ Journey 2: cancelled, underpaid =======================
  insert into public.sleep_journeys (customer_id, store_id, fulfillment_type)
  values (v_c, v_store, 'delivery') returning id into v_j2;
  insert into public.journey_line_items (
    journey_id, item_name, quantity, unit_price
  ) values (v_j2, 'Mattress', 1, 652.40);
  insert into public.journey_events (
    journey_id, event_type, event_data, triggered_by, outcome
  ) values (v_j2, 'deposit_received',
    jsonb_build_object('amount', 200, 'method', 'CARD'), 'system',
    'SUCCEEDED') returning id into v_pay2;
  insert into public.journey_events (journey_id, event_type, event_data, triggered_by)
  values (v_j2, 'journey_cancelled', '{"reason":"x"}', 'system');

  v_caps := public.journey_refund_caps(v_j2);
  if (v_caps ->> 'credit_cents')::int <> 20000
     or (v_caps ->> 'allowed_cents')::int <> 20000 then
    raise exception 'j2 caps wrong: %', v_caps;
  end if;
  perform public.record_payment_refund(v_pay2, 200.00, 'CARD', 'cancel refund', null, null);
  v_bad := false;
  begin
    perform public.record_payment_refund(v_pay2, 1.00, 'CARD', 'more', null, null);
  exception when others then v_bad := true; end;
  if not v_bad then
    raise exception 'j2 refund after the deposit was repaid was not rejected';
  end if;

  -- ============ Journey 3: cancelled, overpaid ========================
  insert into public.sleep_journeys (customer_id, store_id, fulfillment_type)
  values (v_c, v_store, 'delivery') returning id into v_j3;
  insert into public.journey_line_items (
    journey_id, item_name, quantity, unit_price
  ) values (v_j3, 'Mattress', 1, 100.00);
  insert into public.journey_events (
    journey_id, event_type, event_data, triggered_by, outcome
  ) values (v_j3, 'payment_completed',
    jsonb_build_object('amount', 120, 'method', 'CARD'), 'system',
    'SUCCEEDED') returning id into v_pay3;
  insert into public.journey_events (journey_id, event_type, event_data, triggered_by)
  values (v_j3, 'journey_cancelled', '{"reason":"x"}', 'system');

  -- Pre-201 the credit here was only $20; the whole $120 is owed back.
  v_caps := public.journey_refund_caps(v_j3);
  if (v_caps ->> 'credit_cents')::int <> 12000
     or (v_caps ->> 'allowed_cents')::int <> 12000 then
    raise exception 'j3 caps wrong: %', v_caps;
  end if;
  perform public.record_payment_refund(v_pay3, 120.00, 'CARD', 'cancel refund', null, null);

  -- ============ Journey 4: cancelled, taxed, exact payment ============
  insert into public.sleep_journeys (customer_id, store_id, fulfillment_type)
  values (v_c, v_store, 'delivery') returning id into v_j4;
  insert into public.journey_line_items (
    journey_id, item_name, quantity, unit_price
  ) values (v_j4, 'Mattress', 1, 200.00) returning id into v_line;
  insert into public.order_tax_snapshots (
    journey_id, company_id, provider, status, tax_total_cents,
    computed_at, frozen_at
  ) values (v_j4, v_company, 'MANUAL', 'OK', 1400, now(), now());
  insert into public.order_tax_lines (
    journey_id, company_id, address_group, jurisdiction_type,
    jurisdiction_name, taxable_cents, rate_bp, tax_cents
  ) values
    (v_j4, v_company, 'DELIVERY', 'STATE', 'STATE', 20000, 450, 900),
    (v_j4, v_company, 'DELIVERY', 'LOCAL', 'CITY', 20000, 250, 500);
  insert into public.order_line_tax (
    line_item_id, address_group, jurisdiction_name, journey_id,
    company_id, taxable_cents, tax_cents
  ) values
    (v_line, 'DELIVERY', 'STATE', v_j4, v_company, 20000, 900),
    (v_line, 'DELIVERY', 'CITY', v_j4, v_company, 20000, 500);
  insert into public.journey_events (
    journey_id, event_type, event_data, triggered_by, outcome
  ) values (v_j4, 'payment_completed',
    jsonb_build_object('amount', 214, 'method', 'CARD'), 'system',
    'SUCCEEDED') returning id into v_pay4;
  insert into public.journey_events (journey_id, event_type, event_data, triggered_by)
  values (v_j4, 'journey_cancelled', '{"reason":"x"}', 'system');

  v_caps := public.journey_refund_caps(v_j4);
  if (v_caps ->> 'allowed_cents')::int <> 21400 then
    raise exception 'j4 caps wrong: %', v_caps;
  end if;
  perform public.record_payment_refund(v_pay4, 214.00, 'CARD', 'cancel refund', null, null);
  select * into v_ev from public.journey_events
    where journey_id = v_j4 and event_type = 'payment_refunded';
  -- Split must sum exactly to the refund and land exactly on collected
  -- tax: a full refund returns every tax cent.
  if (v_ev.event_data ->> 'tax_cents')::int <> 1400
     or (v_ev.event_data ->> 'merchandise_cents')::int <> 20000
     or (v_ev.event_data ->> 'merchandise_cents')::int
          + (v_ev.event_data ->> 'tax_cents')::int <> 21400 then
    raise exception 'j4 refund split wrong: %', v_ev.event_data;
  end if;

  -- ============ Journey 5: cancelled, taxed, partial refunds ==========
  insert into public.sleep_journeys (customer_id, store_id, fulfillment_type)
  values (v_c, v_store, 'delivery') returning id into v_j5;
  insert into public.journey_line_items (
    journey_id, item_name, quantity, unit_price
  ) values (v_j5, 'Mattress', 1, 200.00) returning id into v_line;
  insert into public.order_tax_snapshots (
    journey_id, company_id, provider, status, tax_total_cents,
    computed_at, frozen_at
  ) values (v_j5, v_company, 'MANUAL', 'OK', 1400, now(), now());
  insert into public.order_tax_lines (
    journey_id, company_id, address_group, jurisdiction_type,
    jurisdiction_name, taxable_cents, rate_bp, tax_cents
  ) values
    (v_j5, v_company, 'DELIVERY', 'STATE', 'STATE', 20000, 450, 900),
    (v_j5, v_company, 'DELIVERY', 'LOCAL', 'CITY', 20000, 250, 500);
  insert into public.order_line_tax (
    line_item_id, address_group, jurisdiction_name, journey_id,
    company_id, taxable_cents, tax_cents
  ) values
    (v_line, 'DELIVERY', 'STATE', v_j5, v_company, 20000, 900),
    (v_line, 'DELIVERY', 'CITY', v_j5, v_company, 20000, 500);
  insert into public.journey_events (
    journey_id, event_type, event_data, triggered_by, outcome
  ) values (v_j5, 'payment_completed',
    jsonb_build_object('amount', 214, 'method', 'CARD'), 'system',
    'SUCCEEDED') returning id into v_pay5;
  insert into public.journey_events (journey_id, event_type, event_data, triggered_by)
  values (v_j5, 'journey_cancelled', '{"reason":"x"}', 'system');

  -- Adjust caller (owner) refunds $100 then the $114 remainder.
  perform set_config('request.jwt.claim.sub', v_owner::text, true);
  perform set_config('request.jwt.claims',
    json_build_object('sub', v_owner::text)::text, true);

  v_caps := public.journey_refund_caps(v_j5);
  if (v_caps ->> 'adjust_cap_cents')::int <> 21400 then
    raise exception 'j5 adjust cap wrong: %', v_caps;
  end if;

  perform public.record_payment_refund(v_pay5, 100.00, 'CARD', 'part one', null, null);
  -- Proportional: round(10000 * 1400 / 21400) = 654 cents of tax.
  select * into v_ev from public.journey_events
    where journey_id = v_j5 and event_type = 'payment_refunded'
    order by created_at desc limit 1;
  if (v_ev.event_data ->> 'tax_cents')::int <> 654
     or (v_ev.event_data ->> 'merchandise_cents')::int <> 9346 then
    raise exception 'j5 first split wrong: %', v_ev.event_data;
  end if;

  -- Second refund is limited to what remains: $214 - $100 = $114.
  v_caps := public.journey_refund_caps(v_j5);
  if (v_caps ->> 'credit_cents')::int <> 11400
     or (v_caps ->> 'adjust_cap_cents')::int <> 11400 then
    raise exception 'j5 caps after first refund wrong: %', v_caps;
  end if;
  v_bad := false;
  begin
    perform public.record_payment_refund(v_pay5, 200.00, 'CARD', 'too much', null, null);
  exception when others then v_bad := true; end;
  if not v_bad then
    raise exception 'j5 over-remaining refund was not rejected';
  end if;

  perform public.record_payment_refund(v_pay5, 114.00, 'CARD', 'part two', null, null);

  -- Remainder rule: cumulative merchandise hits the $200 basis, so the
  -- second refund takes all remaining tax. Lifetime tax refunded must
  -- land exactly on the $14 collected, never more.
  select coalesce(sum((je.event_data ->> 'tax_cents')::int), 0),
         coalesce(sum((je.event_data ->> 'merchandise_cents')::int), 0)
    into v_tax_total, v_merch_total
  from public.journey_events je
  where je.journey_id = v_j5 and je.event_type = 'payment_refunded'
    and je.outcome = 'SUCCEEDED';
  if v_tax_total <> 1400 or v_merch_total <> 20000 then
    raise exception 'j5 lifetime split wrong: tax %, merch %',
      v_tax_total, v_merch_total;
  end if;

  -- ====== Journey 6: cancelled with an open return holding money ======
  insert into public.sleep_journeys (customer_id, store_id, fulfillment_type)
  values (v_c, v_store, 'delivery') returning id into v_j6;
  insert into public.journey_line_items (
    journey_id, item_name, quantity, unit_price
  ) values (v_j6, 'Mattress', 1, 200.00) returning id into v_line;
  insert into public.sleep_trial_items (
    company_id, journey_id, line_item_id, unit_index, customer_id,
    status, fee_basis_cents
  ) values (v_company, v_j6, v_line, 1, v_c, 'RETURN_IN_PROGRESS', 20000)
  returning id into v_sti;
  insert into public.journey_events (
    journey_id, event_type, event_data, triggered_by, outcome
  ) values (v_j6, 'payment_completed',
    jsonb_build_object('amount', 200, 'method', 'CARD'), 'system',
    'SUCCEEDED') returning id into v_pay6;
  insert into public.journey_events (journey_id, event_type, event_data, triggered_by)
  values (v_j6, 'journey_cancelled', '{"reason":"x"}', 'system');

  -- Defensive case only, not a reachable app state: the cancel guard
  -- (stv_guard_exchange_journey_cancel, 091:649) refuses to cancel a
  -- journey that is the parent of any COMMITTED action, and cancelling
  -- first voids every non-closed trial item so no return or exchange
  -- can be started afterwards. A cancelled journey with a COMMITTED
  -- un-refunded return can therefore only exist through direct writes;
  -- inserting the action after the cancel event verifies held money is
  -- still protected if one ever does.
  insert into public.sleep_trial_actions (
    company_id, journey_id, trial_item_id, action, status,
    refund_owed_cents, original_received_on
  ) values (v_company, v_j6, v_sti, 'RETURN', 'COMMITTED', 5000,
            current_date);

  -- Credit is the full $200, but $50 is held for the open return.
  v_caps := public.journey_refund_caps(v_j6);
  if (v_caps ->> 'credit_cents')::int <> 20000
     or (v_caps ->> 'held_return_cents')::int <> 5000
     or (v_caps ->> 'allowed_cents')::int <> 15000
     or (v_caps ->> 'adjust_cap_cents')::int <> 15000 then
    raise exception 'j6 caps wrong: %', v_caps;
  end if;

  perform set_config('request.jwt.claim.sub', v_emp::text, true);
  perform set_config('request.jwt.claims',
    json_build_object('sub', v_emp::text)::text, true);
  v_bad := false;
  begin
    perform public.record_payment_refund(v_pay6, 200.00, 'CARD', 'all', null, null);
  exception when others then v_bad := true; v_msg := sqlerrm; end;
  if not v_bad then
    raise exception 'j6 full refund past held money was not rejected';
  end if;
  perform public.record_payment_refund(v_pay6, 150.00, 'CARD', 'free credit', null, null);

  -- ============ Journey 7: NOT cancelled regression ===================
  insert into public.sleep_journeys (customer_id, store_id, fulfillment_type)
  values (v_c, v_store, 'delivery') returning id into v_j7;
  insert into public.journey_line_items (
    journey_id, item_name, quantity, unit_price
  ) values (v_j7, 'Mattress', 1, 100.00);
  insert into public.journey_events (
    journey_id, event_type, event_data, triggered_by, outcome
  ) values (v_j7, 'payment_completed',
    jsonb_build_object('amount', 100, 'method', 'CARD'), 'system',
    'SUCCEEDED') returning id into v_pay7;

  v_caps := public.journey_refund_caps(v_j7);
  if (v_caps ->> 'effective_cents')::int <> 10000
     or (v_caps ->> 'credit_cents')::int <> 0
     or (v_caps ->> 'allowed_cents')::int <> 0 then
    raise exception 'j7 live-order caps changed: %', v_caps;
  end if;
  v_bad := false;
  begin
    perform public.record_payment_refund(v_pay7, 100.00, 'CARD', 'nope', null, null);
  exception when others then v_bad := true; v_msg := sqlerrm; end;
  if not v_bad or v_msg <> 'No refund is due on this order.' then
    raise exception 'j7 live order stopped refusing refunds: %', v_msg;
  end if;

  raise notice 'cancelled_refund_check: all assertions passed';
end;
$$;

rollback;
