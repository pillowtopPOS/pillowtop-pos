-- Multi-payment refund check. This is not a migration.
--
-- Run in a Postgres harness AFTER installing migration 202. It builds a
-- throwaway company, store, owner + non-adjust employee, customer, and
-- multi-payment journeys inside a transaction that rolls back. Every
-- assertion raises on failure; completing the DO block means
-- everything passed.
--
-- Two JWT identities are used: an owner (payments.adjust_refund_amount
-- is implicit for owner) and an 'employee' role granted
-- payments.record_refund but NOT payments.adjust_refund_amount, so the
-- exact-amount checks are real.

begin;

insert into public.companies (name, business_timezone)
values ('__mpr__', 'America/Denver');
insert into public.stores (company_id, name, street_address, city, state, zip_code)
select id, '__mpr_store__', '100 Store St', 'Denver', 'CO', '80202'
from public.companies where name = '__mpr__';
insert into public.customers (
  first_name, last_name, phone, email,
  street_address, city, state, zip_code
) values
  ('MP', 'Co', '1', 'mpr-co@example.com', '1 Co St', 'Denver', 'CO', '80202');

do $$
declare
  v_company uuid;
  v_store uuid;
  v_c uuid;
  v_owner uuid := gen_random_uuid();
  v_emp uuid := gen_random_uuid();

  v_j1 uuid;  -- cancelled, two payments 2598 + 125 (net 2723), pay big first
  v_j2 uuid;  -- cancelled, two payments, pay small first
  v_j3 uuid;  -- cancelled, two payments, adjust caller partials
  v_j4 uuid;  -- NOT cancelled, overpaid, two payments, credit > one payment
  v_j5 uuid;  -- cancelled, taxed, two payments

  v_line uuid;
  v_p1a uuid; v_p1b uuid;
  v_p2a uuid; v_p2b uuid;
  v_p3a uuid; v_p3b uuid;
  v_p4a uuid; v_p4b uuid;
  v_p5a uuid; v_p5b uuid;

  v_caps jsonb;
  v_ev public.journey_events%rowtype;
  v_bad boolean;
  v_msg text;
  v_tax_total integer;
  v_merch_total integer;
begin
  select id into v_company from public.companies where name = '__mpr__';
  select id into v_store from public.stores where name = '__mpr_store__';
  select id into v_c from public.customers where email = 'mpr-co@example.com';

  insert into auth.users (
    id, email, raw_app_meta_data, raw_user_meta_data, created_at
  ) values
    (v_owner, '__mpr_owner__@example.com', '{}'::jsonb, '{}'::jsonb, now()),
    (v_emp, '__mpr_emp__@example.com', '{}'::jsonb, '{}'::jsonb, now());

  insert into public.employees (home_store_id, first_name, role, auth_user_id)
  values (v_store, '__mpr_owner__', 'owner', v_owner);
  insert into public.employees (home_store_id, first_name, role, auth_user_id)
  values (v_store, '__mpr_emp__', 'employee', v_emp);
  insert into public.role_permission_grants (company_id, role, permission_key)
  values (v_company, 'employee', 'payments.record_refund')
  on conflict do nothing;

  perform set_config('request.jwt.claim.sub', v_owner::text, true);
  perform set_config('request.jwt.claims',
    json_build_object('sub', v_owner::text)::text, true);

  -- ====== Journey 1: cancelled, $2598 + $125 card payments ============
  -- The reported bug: allowed $2723 prefills on the $2598 payment.
  insert into public.sleep_journeys (customer_id, store_id, fulfillment_type)
  values (v_c, v_store, 'delivery') returning id into v_j1;
  insert into public.journey_line_items (
    journey_id, item_name, quantity, unit_price
  ) values (v_j1, 'Mattress', 1, 2723.00);
  insert into public.journey_events (
    journey_id, event_type, event_data, triggered_by, outcome
  ) values
    (v_j1, 'payment_completed',
     jsonb_build_object('amount', 2598, 'method', 'CARD'), 'system',
     'SUCCEEDED'),
    (v_j1, 'payment_completed',
     jsonb_build_object('amount', 125, 'method', 'CARD'), 'system',
     'SUCCEEDED');
  select id into v_p1a from public.journey_events
    where journey_id = v_j1 and event_type = 'payment_completed'
      and (event_data ->> 'amount')::numeric = 2598;
  select id into v_p1b from public.journey_events
    where journey_id = v_j1 and event_type = 'payment_completed'
      and (event_data ->> 'amount')::numeric = 125;
  insert into public.journey_events (journey_id, event_type, event_data, triggered_by)
  values (v_j1, 'journey_cancelled', '{"reason":"x"}', 'system');

  v_caps := public.journey_refund_caps(v_j1);
  if (v_caps ->> 'credit_cents')::int <> 272300
     or (v_caps ->> 'allowed_cents')::int <> 272300 then
    raise exception 'j1 caps wrong: %', v_caps;
  end if;

  perform set_config('request.jwt.claim.sub', v_emp::text, true);
  perform set_config('request.jwt.claims',
    json_build_object('sub', v_emp::text)::text, true);

  -- A non-exact amount on the big payment names the payment's max.
  v_bad := false;
  begin
    perform public.record_payment_refund(v_p1a, 100.00, 'CARD', 'short', null, null);
  exception when others then v_bad := true; v_msg := sqlerrm; end;
  if not v_bad
     or v_msg not like 'This refund must be exactly%'
     or v_msg not like '%most that can be refunded from this payment%' then
    raise exception 'j1 short refund wrong rejection: %', v_msg;
  end if;

  -- The per-payment amount itself is what the non-adjust caller owes.
  perform public.record_payment_refund(v_p1a, 2598.00, 'CARD', 'refund one', null, null);

  -- With $125 still owed, the drained payment refuses clearly.
  v_caps := public.journey_refund_caps(v_j1);
  if (v_caps ->> 'allowed_cents')::int <> 12500 then
    raise exception 'j1 caps after first refund wrong: %', v_caps;
  end if;
  v_bad := false;
  begin
    perform public.record_payment_refund(v_p1a, 1.00, 'CARD', 'again', null, null);
  exception when others then v_bad := true; v_msg := sqlerrm; end;
  if not v_bad
     or v_msg not like 'This payment has nothing left to refund%' then
    raise exception 'j1 drained payment wrong rejection: %', v_msg;
  end if;

  perform public.record_payment_refund(v_p1b, 125.00, 'CARD', 'refund two', null, null);

  -- Fully repaid: nothing left anywhere.
  v_bad := false;
  begin
    perform public.record_payment_refund(v_p1b, 1.00, 'CARD', 'more', null, null);
  exception when others then v_bad := true; end;
  if not v_bad then
    raise exception 'j1 refund after full repayment was not rejected';
  end if;

  -- ====== Journey 2: same order shape, small payment selected first ===
  insert into public.sleep_journeys (customer_id, store_id, fulfillment_type)
  values (v_c, v_store, 'delivery') returning id into v_j2;
  insert into public.journey_line_items (
    journey_id, item_name, quantity, unit_price
  ) values (v_j2, 'Mattress', 1, 2723.00);
  insert into public.journey_events (
    journey_id, event_type, event_data, triggered_by, outcome
  ) values
    (v_j2, 'payment_completed',
     jsonb_build_object('amount', 2598, 'method', 'CARD'), 'system',
     'SUCCEEDED'),
    (v_j2, 'payment_completed',
     jsonb_build_object('amount', 125, 'method', 'CARD'), 'system',
     'SUCCEEDED');
  select id into v_p2a from public.journey_events
    where journey_id = v_j2 and event_type = 'payment_completed'
      and (event_data ->> 'amount')::numeric = 2598;
  select id into v_p2b from public.journey_events
    where journey_id = v_j2 and event_type = 'payment_completed'
      and (event_data ->> 'amount')::numeric = 125;
  insert into public.journey_events (journey_id, event_type, event_data, triggered_by)
  values (v_j2, 'journey_cancelled', '{"reason":"x"}', 'system');

  -- Wrong amount on the small payment: rejected (payment binds at $125).
  v_bad := false;
  begin
    perform public.record_payment_refund(v_p2b, 50.00, 'CARD', 'short', null, null);
  exception when others then v_bad := true; v_msg := sqlerrm; end;
  if not v_bad
     or v_msg not like 'This refund must be exactly%'
     or v_msg not like '%most that can be refunded from this payment%' then
    raise exception 'j2 short refund wrong rejection: %', v_msg;
  end if;

  perform public.record_payment_refund(v_p2b, 125.00, 'CARD', 'small first', null, null);

  -- On the big payment the credit binds now ($2598 left = allowed).
  v_bad := false;
  begin
    perform public.record_payment_refund(v_p2a, 100.00, 'CARD', 'short', null, null);
  exception when others then v_bad := true; v_msg := sqlerrm; end;
  if not v_bad or v_msg not like 'This refund must be exactly%' then
    raise exception 'j2 big-payment short refund not rejected: %', v_msg;
  end if;
  perform public.record_payment_refund(v_p2a, 2598.00, 'CARD', 'rest', null, null);

  -- ====== Journey 3: adjust caller may refund less than required ======
  insert into public.sleep_journeys (customer_id, store_id, fulfillment_type)
  values (v_c, v_store, 'delivery') returning id into v_j3;
  insert into public.journey_line_items (
    journey_id, item_name, quantity, unit_price
  ) values (v_j3, 'Mattress', 1, 150.00);
  insert into public.journey_events (
    journey_id, event_type, event_data, triggered_by, outcome
  ) values
    (v_j3, 'payment_completed',
     jsonb_build_object('amount', 100, 'method', 'CARD'), 'system',
     'SUCCEEDED'),
    (v_j3, 'payment_completed',
     jsonb_build_object('amount', 50, 'method', 'CARD'), 'system',
     'SUCCEEDED');
  select id into v_p3a from public.journey_events
    where journey_id = v_j3 and event_type = 'payment_completed'
      and (event_data ->> 'amount')::numeric = 100;
  select id into v_p3b from public.journey_events
    where journey_id = v_j3 and event_type = 'payment_completed'
      and (event_data ->> 'amount')::numeric = 50;
  insert into public.journey_events (journey_id, event_type, event_data, triggered_by)
  values (v_j3, 'journey_cancelled', '{"reason":"x"}', 'system');

  perform set_config('request.jwt.claim.sub', v_owner::text, true);
  perform set_config('request.jwt.claims',
    json_build_object('sub', v_owner::text)::text, true);
  -- Owner (adjust) refunds a partial amount under the cap.
  perform public.record_payment_refund(v_p3a, 60.00, 'CARD', 'partial', null, null);
  -- And past the net-paid ceiling is still refused.
  v_bad := false;
  begin
    perform public.record_payment_refund(v_p3b, 200.00, 'CARD', 'probe', null, null);
  exception when others then v_bad := true; end;
  if not v_bad then
    raise exception 'j3 over-cap refund was not rejected';
  end if;

  -- ====== Journey 4: NOT cancelled, overpaid, credit > one payment ====
  -- due $100, paid $15 + $105 -> credit $20 larger than the $15 payment.
  insert into public.sleep_journeys (customer_id, store_id, fulfillment_type)
  values (v_c, v_store, 'delivery') returning id into v_j4;
  insert into public.journey_line_items (
    journey_id, item_name, quantity, unit_price
  ) values (v_j4, 'Mattress', 1, 100.00);
  insert into public.journey_events (
    journey_id, event_type, event_data, triggered_by, outcome
  ) values
    (v_j4, 'payment_completed',
     jsonb_build_object('amount', 15, 'method', 'CARD'), 'system',
     'SUCCEEDED'),
    (v_j4, 'payment_completed',
     jsonb_build_object('amount', 105, 'method', 'CARD'), 'system',
     'SUCCEEDED');
  select id into v_p4a from public.journey_events
    where journey_id = v_j4 and event_type = 'payment_completed'
      and (event_data ->> 'amount')::numeric = 15;
  select id into v_p4b from public.journey_events
    where journey_id = v_j4 and event_type = 'payment_completed'
      and (event_data ->> 'amount')::numeric = 105;

  perform set_config('request.jwt.claim.sub', v_emp::text, true);
  perform set_config('request.jwt.claims',
    json_build_object('sub', v_emp::text)::text, true);

  v_caps := public.journey_refund_caps(v_j4);
  if (v_caps ->> 'credit_cents')::int <> 2000
     or (v_caps ->> 'allowed_cents')::int <> 2000 then
    raise exception 'j4 caps wrong: %', v_caps;
  end if;
  -- Credit $20 does not fit in the $15 payment: required binds to the
  -- payment, then the remaining $5 lands on the other payment.
  perform public.record_payment_refund(v_p4a, 15.00, 'CARD', 'part one', null, null);
  perform public.record_payment_refund(v_p4b, 5.00, 'CARD', 'part two', null, null);
  -- Credit gone: live order refuses more.
  v_bad := false;
  begin
    perform public.record_payment_refund(v_p4b, 1.00, 'CARD', 'more', null, null);
  exception when others then v_bad := true; v_msg := sqlerrm; end;
  if not v_bad or v_msg <> 'No refund is due on this order.' then
    raise exception 'j4 live order stopped refusing refunds: %', v_msg;
  end if;

  -- ====== Journey 5: cancelled, taxed, two payments ===================
  -- price $200 + tax $14 = due $214; payments $200 and $14.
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
  ) values
    (v_j5, 'payment_completed',
     jsonb_build_object('amount', 200, 'method', 'CARD'), 'system',
     'SUCCEEDED'),
    (v_j5, 'payment_completed',
     jsonb_build_object('amount', 14, 'method', 'CARD'), 'system',
     'SUCCEEDED');
  select id into v_p5a from public.journey_events
    where journey_id = v_j5 and event_type = 'payment_completed'
      and (event_data ->> 'amount')::numeric = 200;
  select id into v_p5b from public.journey_events
    where journey_id = v_j5 and event_type = 'payment_completed'
      and (event_data ->> 'amount')::numeric = 14;
  insert into public.journey_events (journey_id, event_type, event_data, triggered_by)
  values (v_j5, 'journey_cancelled', '{"reason":"x"}', 'system');

  -- Non-adjust refunds each payment exactly; the 201 tax split still
  -- runs per refund and must sum exactly across both.
  perform public.record_payment_refund(v_p5a, 200.00, 'CARD', 'one', null, null);
  select * into v_ev from public.journey_events
    where journey_id = v_j5 and event_type = 'payment_refunded';
  -- Proportional: round(20000 * 1400 / 21400) = 1308 cents of tax.
  if (v_ev.event_data ->> 'tax_cents')::int <> 1308
     or (v_ev.event_data ->> 'merchandise_cents')::int <> 18692 then
    raise exception 'j5 first split wrong: %', v_ev.event_data;
  end if;

  perform public.record_payment_refund(v_p5b, 14.00, 'CARD', 'two', null, null);

  -- Remainder rule: cumulative merchandise reaches the $200 basis, so
  -- the second refund takes the remaining tax. Lifetime split lands
  -- exactly on $200.00 merch + $14.00 tax.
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

  raise notice 'multi_payment_refund_check: all assertions passed';
end;
$$;

rollback;
