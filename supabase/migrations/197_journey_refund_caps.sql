-- 197_journey_refund_caps.sql
--
-- T3b follow-up: one read-only function that returns exactly what
-- record_payment_refund (196) enforces for unlinked refunds, so the
-- client never derives caps itself. The cap math below is copied
-- verbatim from the unlinked branch of record_payment_refund in
-- 196_tax_aware_refunds.sql (held-money select and the
-- v_net/effective/credit block), not reinterpreted; the per-action
-- numbers come from return_refund_breakdown so nothing is duplicated.
--
--   public.journey_refund_caps(p_journey_id uuid) -> jsonb:
--     amount_due_cents, price_cents, net_paid_cents, effective_cents,
--     credit_cents, held_return_cents, held_all_cents, allowed_cents
--     (the exact amount a non-adjust caller must pass),
--     adjust_cap_cents (net minus all held money), and
--     returns: one entry per RETURN action in COMMITTED or COMPLETED
--     with the return_refund_breakdown output.
--
-- Read-only, stable, security definer. Same visibility rule as
-- journey_tax_view and return_refund_breakdown: callers outside the
-- journey's company get 'journey not found'. No client write path.

create or replace function public.journey_refund_caps(p_journey_id uuid)
returns jsonb
language plpgsql
stable
security definer
set search_path = public
as $$
declare
  v_company uuid;
  v_price numeric;
  v_due integer;
  v_net_cents integer;
  v_effective_cents integer;
  v_credit_cents integer;
  v_held_cents integer;
  v_held_return_cents integer;
  v_allowed_cents integer;
  v_action record;
  v_breakdown jsonb;
  v_returns jsonb := '[]'::jsonb;
begin
  -- Same-company visibility, the journey_tax_view pattern.
  select s.company_id, coalesce(j.price, 0)
    into v_company, v_price
  from public.sleep_journeys j
  join public.stores s on s.id = j.store_id
  where j.id = p_journey_id;
  if v_company is null or not public.is_own_company(v_company) then
    raise exception 'journey not found';
  end if;

  v_due := public.journey_amount_due_cents(p_journey_id);

  -- Mirrors record_payment_refund (196): the held-money select verbatim.
  -- Held money includes each pending RETURN's computed tax share so its
  -- tax cannot be refunded once here and again through the linked path;
  -- exchange shares are always 0.
  select coalesce(sum(a.refund_owed_cents
            + coalesce((public.return_refund_breakdown(a.id)
                        ->> 'tax_cents')::integer, 0)), 0),
           coalesce(sum((a.refund_owed_cents
            + coalesce((public.return_refund_breakdown(a.id)
                        ->> 'tax_cents')::integer, 0)))
                      filter (where a.action = 'RETURN'), 0)
    into v_held_cents, v_held_return_cents
  from public.sleep_trial_actions a
  where a.journey_id = p_journey_id
    and a.status = 'COMMITTED'
    and a.refund_recorded_at is null
    and coalesce(a.refund_owed_cents, 0) > 0;

  -- Mirrors record_payment_refund (196): v_net_cents, v_effective_cents
  -- (amount due minus COMMITTED|COMPLETED RETURN owed + tax share;
  -- ledger value once refunded, computed value while pending; floored
  -- at 0) and v_credit_cents, verbatim.
  v_net_cents := round(public.total_paid(p_journey_id) * 100)::int;
  v_effective_cents := greatest(
    v_due - coalesce((
      select sum(
        coalesce(a.refund_owed_cents, 0) +
        case
          when a.refund_recorded_at is not null then
            coalesce((select sum(t.tax_cents)
                      from public.order_tax_refunds t
                      where t.action_id = a.id
                        and t.voided_at is null), 0)
          else
            coalesce((public.return_refund_breakdown(a.id)
                      ->> 'tax_cents')::integer, 0)
          end)
      from public.sleep_trial_actions a
      where a.journey_id = p_journey_id
        and a.action = 'RETURN'
        and a.status in ('COMMITTED', 'COMPLETED')
    ), 0),
    0);
  v_credit_cents := greatest(v_net_cents - v_effective_cents, 0);
  -- allowed and the adjust cap: the same expressions the RPC enforces
  -- (v_allowed_cents and the v_net_cents - v_held_cents adjust check).
  v_allowed_cents := v_credit_cents - v_held_return_cents;

  for v_action in
    select a.id, a.trial_item_id, a.status, a.refund_recorded_at
    from public.sleep_trial_actions a
    where a.journey_id = p_journey_id
      and a.action = 'RETURN'
      and a.status in ('COMMITTED', 'COMPLETED')
    order by a.created_at, a.id
  loop
    v_breakdown := public.return_refund_breakdown(v_action.id);
    v_returns := v_returns || jsonb_build_array(jsonb_build_object(
      'action_id', v_action.id,
      'trial_item_id', v_action.trial_item_id,
      'status', v_action.status,
      'refund_recorded', v_action.refund_recorded_at is not null,
      'merch_cents', (v_breakdown ->> 'merch_cents')::integer,
      'tax_cents', (v_breakdown ->> 'tax_cents')::integer,
      'total_cents', (v_breakdown ->> 'total_cents')::integer,
      'by_jurisdiction',
        coalesce(v_breakdown -> 'by_jurisdiction', '[]'::jsonb)));
  end loop;

  return jsonb_build_object(
    'amount_due_cents', v_due,
    'price_cents', round(v_price * 100)::integer,
    'net_paid_cents', v_net_cents,
    'effective_cents', v_effective_cents,
    'credit_cents', v_credit_cents,
    'held_return_cents', v_held_return_cents,
    'held_all_cents', v_held_cents,
    'allowed_cents', v_allowed_cents,
    'adjust_cap_cents', v_net_cents - v_held_cents,
    'returns', v_returns);
end;
$$;

revoke execute on function public.journey_refund_caps(uuid)
  from public, anon;
grant execute on function public.journey_refund_caps(uuid)
  to authenticated;
