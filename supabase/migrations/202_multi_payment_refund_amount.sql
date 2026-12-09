-- 202_multi_payment_refund_amount.sql
--
-- Multi-payment refund fix. The 162/201 exact-amount rule made a
-- non-adjust caller refund the full journey-level allowed amount in one
-- call - correct on a single-payment order, impossible when the credit
-- is spread over several payments (or one payment is smaller than the
-- credit). Reproduced on a cancelled two-payment order: allowed $2723,
-- selected payment had $2598 left, and no amount the caller could type
-- satisfied both the exact rule and the per-payment cap.
--
--   record_payment_refund (from 201): for a caller WITHOUT
--   payments.adjust_refund_amount, the required unlinked amount becomes
--   least(allowed_cents, the selected payment's remaining refundable
--   cents) instead of allowed_cents. The payment-bound case gets its own
--   message; the credit-bound case keeps the 201 message. A drained
--   payment with credit still on the order is refused with a payment
--   message, not a $0.00 exact-amount riddle. Callers WITH adjust
--   permission are unchanged. Held-money rules, the per-payment cap, the
--   cancelled-order tax split and all other 201 behavior are unchanged.
--
-- journey_refund_caps needs no change: the per-payment remaining is a
-- payment fact, not a journey cap, and the client already computes it
-- locally from the event feed (refundableCentsOnPayment).
--
-- Idempotent: create-or-replace only.

-- ============================================================================
-- record_payment_refund: latest definition (201) with the per-payment
-- remaining hoisted before the branches and the least() exact rule.
-- Signature and defaults kept.
-- ============================================================================

create or replace function public.record_payment_refund(
  p_payment_id uuid,
  p_amount numeric,
  p_method text,
  p_reason text,
  p_reference text default null,
  p_action_id uuid default null
)
returns uuid
language plpgsql
security definer
set search_path = public
as $$
declare
  v_payment public.journey_events%rowtype;
  v_payment_amount numeric;
  v_already_refunded numeric;
  v_emp_id uuid;
  v_new_id uuid;
  v_sale_id uuid;
  v_sale_tenant uuid;
  v_prev_committed numeric;
  v_adjust numeric;
  v_action public.sleep_trial_actions%rowtype;
  v_event_data jsonb;
  v_can_adjust boolean;
  v_net_cents integer;
  v_tax_share_cents integer := 0;
  v_breakdown jsonb;
  v_jur jsonb;
  v_line_item_id uuid;
  v_charge_type text;
  v_effective_cents integer;
  v_credit_cents integer;
  v_held_cents integer;
  v_held_return_cents integer;
  v_allowed_cents integer;
  v_amount_cents integer;
  v_cancelled boolean;
  v_tax_charged integer;
  v_tax_refunded integer;
  v_merch_refunded integer;
  v_due_cents integer;
  v_share integer;
  v_payment_left_cents integer;
  v_required_cents integer;
begin
  -- Lock the payment row first: the refund cap must be checked against a
  -- stable row, and this serializes two refunds against the same payment.
  select * into v_payment
  from public.journey_events
  where id = p_payment_id
  for update;

  if not found then
    raise exception 'Payment event not found';
  end if;

  -- Same-company caller check, before any other work on the payment:
  -- has_permission() only proves what the caller may do inside their own
  -- company, so the caller's active employee must belong to the journey's
  -- company (employee home store company = journey store company).
  if not exists (
    select 1 from public.employees e
    join public.stores es on es.id = e.home_store_id
    join public.sleep_journeys sj on sj.id = v_payment.journey_id
    join public.stores js on js.id = sj.store_id
    where e.auth_user_id = auth.uid() and e.is_active
      and es.company_id = js.company_id
  ) then
    raise exception 'Not authorized for this journey';
  end if;

  -- 201: cancelled_at decides the refund math below. Read it once on the
  -- journey row behind the locked payment.
  select j.cancelled_at is not null into v_cancelled
  from public.sleep_journeys j
  where j.id = v_payment.journey_id;

  if v_payment.event_type not in ('deposit_received', 'payment_completed')
     or v_payment.outcome <> 'SUCCEEDED' then
    raise exception 'Refunds can only be recorded against a successful payment';
  end if;
  if p_amount is null or p_amount <= 0 then
    raise exception 'Refund amount must be greater than zero';
  end if;
  if nullif(btrim(coalesce(p_reason, '')), '') is null then
    raise exception 'A reason is required to record a refund';
  end if;

  -- R1: any employee with payments.record_refund may record a refund;
  -- payments.adjust_refund_amount decides whether the amount can differ
  -- from the system-computed one.
  if not public.has_permission('payments.record_refund') then
    raise exception 'You do not have permission to record a refund. Ask a manager.';
  end if;
  v_can_adjust := public.has_permission('payments.adjust_refund_amount');
  select e.id into v_emp_id
  from public.employees e
  where e.auth_user_id = auth.uid()
    and e.is_active;
  if v_emp_id is null then
    raise exception 'Employee record not found';
  end if;

  v_amount_cents := round(p_amount * 100)::int;

  -- 202: what is still refundable from the selected payment is needed by
  -- the unlinked exact-amount rule below as well as the cap check after
  -- the branches, so compute it once here.
  v_payment_amount := coalesce((v_payment.event_data->>'amount')::numeric, 0);
  select coalesce(sum((je.event_data->>'amount')::numeric), 0)
    into v_already_refunded
  from public.journey_events je
  where je.journey_id = v_payment.journey_id
    and je.event_type = 'payment_refunded'
    and je.outcome = 'SUCCEEDED'
    and je.event_data->>'refunds_payment_id' = p_payment_id::text;
  v_payment_left_cents := greatest(
    round((v_payment_amount - v_already_refunded) * 100)::int, 0);

  -- Linked refund: the action is locked and validated here so the event
  -- and the action stamp land in one transaction. The link is checked
  -- server-side: journey, action kind, committed and not yet refunded.
  if p_action_id is not null then
    select * into v_action
    from public.sleep_trial_actions
    where id = p_action_id
    for update;
    if not found then
      raise exception 'Sleep trial action not found';
    end if;
    if v_action.journey_id <> v_payment.journey_id then
      raise exception 'That action does not belong to this order';
    end if;
    if v_action.action not in ('RETURN', 'EXCHANGE') then
      raise exception 'Refunds can only be linked to a return or exchange action';
    end if;
    if v_action.status <> 'COMMITTED' then
      raise exception 'Only a committed action can take a refund (status %)',
        v_action.status;
    end if;
    if v_action.refund_recorded_at is not null then
      raise exception 'A refund was already recorded on this action';
    end if;

    -- R2: the refund is the last money step, so the physical steps must
    -- have landed first. A return needs the original back; an exchange
    -- needs the original back and the replacement delivered.
    if v_action.original_received_on is null then
      raise exception 'The original mattress has not been received yet. Mark it received first.';
    end if;
    if v_action.action = 'EXCHANGE'
       and v_action.replacement_delivered_on is null then
      raise exception 'The replacement has not been delivered yet. Deliver it before recording the refund.';
    end if;

    -- Tax share (196): the merchandise refunded on a RETURN carries a
    -- proportional share of the line's collected tax; exchanges and
    -- untaxed orders get 0. The required amount is merchandise + tax.
    v_breakdown := public.return_refund_breakdown(p_action_id);
    v_tax_share_cents := coalesce((v_breakdown ->> 'tax_cents')::integer, 0);

    if not v_can_adjust
       and v_amount_cents is distinct from
           (v_action.refund_owed_cents + v_tax_share_cents) then
      raise exception 'This refund must be exactly $%, the amount owed on the %.',
        to_char(coalesce(v_action.refund_owed_cents + v_tax_share_cents, 0) / 100.0, 'FM999999990.00'),
        lower(v_action.action);
    end if;
  else
    -- Requirement A: refund_owed_cents on committed, un-refunded actions
    -- is held money. Credit due only drops for RETURN actions (the order
    -- price is what falls), so the non-adjust amount subtracts only the
    -- RETURN share; the adjust-caller cap still protects all held money,
    -- exchange refunds included.
    -- Held money includes each pending RETURN's computed tax share:
    -- without it the tax portion would be refundable as an unlinked
    -- "credit" while the linked refund still demands owed + tax, so the
    -- same tax would be paid out twice. Exchange shares are always 0.
    select coalesce(sum(a.refund_owed_cents
              + coalesce((public.return_refund_breakdown(a.id)
                          ->> 'tax_cents')::integer, 0)), 0),
           coalesce(sum((a.refund_owed_cents
              + coalesce((public.return_refund_breakdown(a.id)
                          ->> 'tax_cents')::integer, 0)))
                      filter (where a.action = 'RETURN'), 0)
      into v_held_cents, v_held_return_cents
    from public.sleep_trial_actions a
    where a.journey_id = v_payment.journey_id
      and a.status = 'COMMITTED'
      and a.refund_recorded_at is null
      and coalesce(a.refund_owed_cents, 0) > 0;

    -- Effective total is the amount due (price + tax + charged fees)
    -- minus what committed and completed returns already owed back:
    -- merchandise plus that action's tax share. The tax share comes from
    -- the ledger once refunded, and is computed while still pending.
    -- Orders with no snapshot have due = price and share 0, identical to
    -- the pre-196 formula.
    -- 201: on a cancelled journey the order no longer exists to be paid
    -- for, so the effective total is 0 and the whole net paid is credit.
    v_net_cents := round(public.total_paid(v_payment.journey_id) * 100)::int;
    v_effective_cents := case when v_cancelled then 0 else greatest(
      public.journey_amount_due_cents(v_payment.journey_id) - coalesce((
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
        where a.journey_id = v_payment.journey_id
          and a.action = 'RETURN'
          and a.status in ('COMMITTED', 'COMPLETED')
      ), 0),
      0) end;
    v_credit_cents := greatest(v_net_cents - v_effective_cents, 0);
    v_allowed_cents := v_credit_cents - v_held_return_cents;

    if not v_can_adjust then
      if v_allowed_cents <= 0 then
        if v_held_return_cents > 0 then
          raise exception 'No unlinked refund is due on this order; the credit is held for an open return. Record it from the return card.';
        else
          raise exception 'No refund is due on this order.';
        end if;
      end if;
      -- 202: the required amount is the smaller of the journey credit
      -- and what is still refundable from the selected payment, so a
      -- credit spread over several payments (or larger than one
      -- payment) refunds payment by payment. A drained payment with
      -- credit still on the order is refused outright; a wrong amount
      -- gets the payment-bound message when the payment is what binds
      -- and the credit-bound message otherwise.
      v_required_cents := least(v_allowed_cents, v_payment_left_cents);
      if v_required_cents <= 0 then
        raise exception 'This payment has nothing left to refund; choose another payment on this order.';
      end if;
      if v_amount_cents is distinct from v_required_cents then
        if v_required_cents < v_allowed_cents then
          raise exception 'This refund must be exactly $%, the most that can be refunded from this payment.',
            to_char(v_required_cents / 100.0, 'FM999999990.00');
        else
          raise exception 'This refund must be exactly $%, the credit due minus money held for open returns.',
            to_char(v_allowed_cents / 100.0, 'FM999999990.00');
        end if;
      end if;
    elsif v_amount_cents > v_net_cents - v_held_cents then
      raise exception 'This refund would touch money held for a committed return or exchange. Record that refund from the return card.';
    end if;

    -- 201 tax split: on a cancelled taxed order the refund returns tax
    -- along with merchandise, so the event carries the true merchandise
    -- share (commission clawback and written sales read it). Proportional
    -- to the order's tax ratio and capped at the tax still held, with
    -- the same remainder rule return_refund_breakdown uses per line
    -- applied at journey level: once cumulative merchandise refunded
    -- reaches the non-tax basis, all remaining collected tax goes with
    -- the refund, so lifetime refunded tax lands exactly on collected
    -- tax and never exceeds it. Non-cancelled orders keep tax share 0.
    if v_cancelled then
      select coalesce(sum(tl.tax_cents), 0)
        into v_tax_charged
      from public.order_tax_lines tl
      where tl.journey_id = v_payment.journey_id;

      if v_tax_charged > 0 then
        -- Lifetime refunded amounts on the journey from the refund
        -- events themselves (covers linked and unlinked). Pre-196 events
        -- have no merchandise_cents key and fall back to the full
        -- amount, the same convention commission_clawback_for_refund
        -- uses.
        select coalesce(sum(coalesce(
                 (je.event_data ->> 'merchandise_cents')::numeric,
                 round((je.event_data ->> 'amount')::numeric * 100))), 0),
               coalesce(sum(coalesce(
                 (je.event_data ->> 'tax_cents')::numeric, 0)), 0)
          into v_merch_refunded, v_tax_refunded
        from public.journey_events je
        where je.journey_id = v_payment.journey_id
          and je.event_type = 'payment_refunded'
          and je.outcome = 'SUCCEEDED';

        v_due_cents := public.journey_amount_due_cents(v_payment.journey_id);
        if v_due_cents > 0 then
          v_share := least(
            round(v_amount_cents::numeric * v_tax_charged / v_due_cents)::integer,
            greatest(v_tax_charged - v_tax_refunded, 0),
            v_amount_cents);
          if v_merch_refunded + (v_amount_cents - v_share)
             >= greatest(v_due_cents - v_tax_charged, 0) then
            v_share := least(
              greatest(v_tax_charged - v_tax_refunded, 0),
              v_amount_cents);
          end if;
          v_tax_share_cents := greatest(v_share, 0);
        end if;
      end if;
    end if;
  end if;

  -- Cap: refunds recorded against one payment cannot exceed what was paid.
  if v_already_refunded + p_amount > v_payment_amount then
    raise exception 'This refund is more than what was paid on that payment.';
  end if;

  -- The event carries the same keys as before; 'action_id' joins it only
  -- when the refund settles a return so void_payment_refund can find and
  -- un-stamp the action.
  v_event_data := jsonb_build_object(
    'amount', p_amount,
    'method', p_method,
    'refunds_payment_id', p_payment_id,
    'reason', btrim(p_reason),
    'reference', nullif(btrim(coalesce(p_reference, '')), '')
  );
  if p_action_id is not null then
    v_event_data := v_event_data
      || jsonb_build_object('action_id', p_action_id);
  end if;

  -- Tax split (196): merchandise_cents is the pre-tax share of this
  -- refund, tax_cents the refunded tax. Commission clawback and written
  -- sales read merchandise_cents; unlinked refunds are all merchandise
  -- except on cancelled taxed orders (201).
  v_event_data := v_event_data || jsonb_build_object(
    'merchandise_cents', v_amount_cents - v_tax_share_cents,
    'tax_cents', v_tax_share_cents);

  insert into public.journey_events (
    journey_id, event_type, event_data, triggered_by, outcome
  ) values (
    v_payment.journey_id,
    'payment_refunded',
    v_event_data,
    auth.uid()::text,
    'SUCCEEDED'
  )
  returning id into v_new_id;

  -- Stamp the action so the refund milestone is satisfied by this same
  -- call, then try to complete: the refund is often the last step (R3).
  if p_action_id is not null then
    update public.sleep_trial_actions
    set refund_method = p_method,
        refund_amount_cents = round(p_amount * 100)::int,
        refund_reference = nullif(btrim(coalesce(p_reference, '')), ''),
        refund_recorded_by = v_emp_id,
        refund_recorded_at = now()
    where id = v_action.id;

    perform public.log_audit_event(
      p_company_id := v_action.company_id,
      p_entity_type := 'sleep_trial_action',
      p_entity_id := v_action.id,
      p_event_type := v_action.action || '_REFUND_RECORDED',
      p_after := jsonb_build_object(
        'refund_method', p_method,
        'refund_amount_cents', round(p_amount * 100)::int,
        'refund_owed_cents', v_action.refund_owed_cents,
        'payment_refund_event_id', v_new_id,
        'refund_reference', nullif(btrim(coalesce(p_reference, '')), '')),
      p_journey_id := v_action.journey_id,
      p_actor_employee_id := v_emp_id);

    perform public.stv_try_complete_sleep_trial_action(p_action_id, v_emp_id);

    -- Tax ledger (196): one row per jurisdiction share. merch_cents is
    -- this refund's merchandise share; cumulative merchandise per line
    -- is read per refund event (max across its rows), which is what the
    -- remainder rule in return_refund_breakdown consumes.
    if v_tax_share_cents > 0 then
      select sti.line_item_id into v_line_item_id
      from public.sleep_trial_items sti
      where sti.id = v_action.trial_item_id;
      select li.charge_type into v_charge_type
      from public.journey_line_items li
      where li.id = v_line_item_id;
      for v_jur in
        select j.value
        from jsonb_array_elements(v_breakdown -> 'by_jurisdiction') j
      loop
        if coalesce((v_jur ->> 'tax_cents')::integer, 0) > 0 then
          insert into public.order_tax_refunds (
            company_id, journey_id, action_id, refund_event_id,
            line_item_id, jurisdiction, charge_type, merch_cents,
            tax_cents
          ) values (
            v_action.company_id, v_action.journey_id, v_action.id,
            v_new_id, v_line_item_id, v_jur ->> 'jurisdiction',
            v_charge_type, v_amount_cents - v_tax_share_cents,
            (v_jur ->> 'tax_cents')::integer
          );
        end if;
      end loop;
    end if;

    perform public.order_tax_event(
      v_action.company_id, v_action.journey_id, 'REFUND',
      jsonb_build_object(
        'refund_event_id', v_new_id,
        'action_id', p_action_id,
        'amount_cents', v_amount_cents,
        'merchandise_cents', v_amount_cents - v_tax_share_cents,
        'tax_cents', v_tax_share_cents,
        'by_jurisdiction',
          coalesce(v_breakdown -> 'by_jurisdiction', '[]'::jsonb)),
      v_emp_id);
  end if;

  -- Written-sale ledger: the refund reduces the committed order amount by
  -- the refunded dollars, against the same written sale (so it lands on
  -- the same salesperson attribution). correlation_id links the
  -- adjustment back to the refund event; void_payment_refund writes the
  -- matching reversal.
  select ws.id, ws.tenant_id,
         ws.qualifying_order_amount + coalesce(adj.total, 0)
    into v_sale_id, v_sale_tenant, v_prev_committed
  from public.written_sales ws
  left join (
    select written_sale_id, sum(adjustment_amount) as total
    from public.written_sale_adjustments
    group by written_sale_id
  ) adj on adj.written_sale_id = ws.id
  where ws.order_id = v_payment.journey_id;

  -- Clamp to what is still committed: after a cancellation the committed
  -- amount is already 0 and a later refund must not push it negative.
  if v_sale_id is not null then
    -- Merchandise share only (196): tax stays out of written sales.
    v_adjust := least(p_amount - v_tax_share_cents / 100.0,
                      greatest(v_prev_committed, 0));
    if v_adjust > 0 then
      insert into public.written_sale_adjustments (
        written_sale_id, tenant_id, order_id, adjustment_amount,
        previous_qualifying_committed_amount,
        new_qualifying_committed_amount,
        adjustment_type, adjustment_reason, actor_id, correlation_id
      ) values (
        v_sale_id, v_sale_tenant, v_payment.journey_id, -v_adjust,
        v_prev_committed, v_prev_committed - v_adjust,
        'refund', btrim(p_reason), auth.uid()::text, v_new_id
      );
    end if;
  end if;

  -- Net paid dropped: re-run the balance and inventory evaluations. The
  -- balance re-evaluation still flips a now-underpaid journey to Quoted
  -- and logs the balance-due event, but does NOT release reservations:
  -- refunds never release stock (cancel or an explicit supersede does).
  -- 201: a cancelled journey has no balance and its current_state must
  -- not move, so the balance re-evaluation is skipped for it.
  if not v_cancelled then
    perform public.reevaluate_journey_balance(v_payment.journey_id, false);
  end if;
  perform public.evaluate_journey_inventory(v_payment.journey_id);

  return v_new_id;
end;
$$;

revoke execute on function public.record_payment_refund(uuid, numeric, text, text, text, uuid)
  from public, anon;
grant execute on function public.record_payment_refund(uuid, numeric, text, text, text, uuid)
  to authenticated;

-- Final check row. Expected: all false for anon and public, all true
-- for authenticated.
select
  has_function_privilege(
    'anon', 'public.record_payment_refund(uuid, numeric, text, text, text, uuid)', 'execute'
  ) as refund_exec_anon,
  has_function_privilege(
    'public', 'public.record_payment_refund(uuid, numeric, text, text, text, uuid)', 'execute'
  ) as refund_exec_public,
  has_function_privilege(
    'authenticated', 'public.record_payment_refund(uuid, numeric, text, text, text, uuid)', 'execute'
  ) as refund_exec_auth;
