-- PillowTop POS m204: "truck lock" (slice S3)
--
-- A journey is LOCKED when it has a BOOKED delivery stop whose delivery
-- day plan (same company + date) is CLOSED. It unlocks when the stop is
-- no longer BOOKED (completed / cancelled / superseded) or the day is
-- reopened (reopen_delivery_day flips the plan back to OPEN).
--
-- While locked, for EVERY role including owner/admin/manager, the
-- server rejects:
--   a) journey_line_items insert / update / delete — a new BEFORE
--      trigger on the table. Metadata-only updates (trial_ineligible_
--      reason, updated_at) still pass, the same carve-out 076/185 use
--      for system bookkeeping.
--   b) record_payment_event — SUCCEEDED payment/deposit events only.
--      FAILED / UNKNOWN still record so payment results reconcile.
--   c) journey_cancelled — a new BEFORE INSERT trigger on
--      journey_events. record_journey_event is the only client door
--      (183), but the trigger also covers every definer insert path.
--   d) record_payment_refund, record_exchange_refund and both voids.
--   e) Starting or committing returns/exchanges: create_exchange_draft,
--      update_exchange_draft, commit_sleep_trial_action,
--      request_trial_item_exception, request_concern_exchange.
--
-- Still allowed (how an order comes off the truck): mark delivered,
-- cancel_delivery_stop, reschedule_delivery_stop, reopen_delivery_day,
-- close_delivery_day, truck/route edits, window/contact logging, notes.
-- Both cancel_delivery_stop and reschedule_delivery_stop already work
-- on a CLOSED day (no day-status check in 129) — unchanged.
--
-- In-progress work that predates the lock keeps finishing:
--   complete_sleep_trial_action and cancel_sleep_trial_action stay
--   open (an exchange/return already COMMITTED can complete or unwind),
--   and they plus record_journey_fulfillment arm the transaction-local
--   bypass 'pillowtop.route_lock_write' for any system bookkeeping they
--   write inside the call. No client request can set it — PostgREST
--   exposes no generic set_config (same argument as
--   pillowtop.delivery_event_write in 129 and pillowtop.exchange_cancel
--   in 091).
--
-- PARKED HOOK: a future per-retailer "driver sales on truck" setting
-- will let a driver add a truck-stock line and take payment while
-- locked. The exemption point is commented inside
-- guard_route_lock_line_mutation — nowhere else.
--
-- Idempotent: every object is create or replace / drop if exists +
-- create. Privileges re-asserted to match each source migration.

-- ============================================================================
-- 1. Private helpers — the lock signal and the shared message.
--    Not callable by clients: revoked from every PostgREST role.
-- ============================================================================

create or replace function public.journey_is_route_locked(p_journey_id uuid)
returns boolean
language plpgsql
stable
security definer
set search_path = public
as $$
begin
  return exists (
    select 1
    from public.delivery_stops ds
    join public.delivery_day_plans dp
      on dp.company_id = ds.company_id
     and dp.date = ds.delivery_date
    where ds.journey_id = p_journey_id
      and ds.status = 'BOOKED'
      and dp.status = 'CLOSED'
  );
end;
$$;

create or replace function public.journey_route_lock_message(p_journey_id uuid)
returns text
language plpgsql
stable
security definer
set search_path = public
as $$
declare
  v_date date;
begin
  select ds.delivery_date into v_date
  from public.delivery_stops ds
  join public.delivery_day_plans dp
    on dp.company_id = ds.company_id
   and dp.date = ds.delivery_date
  where ds.journey_id = p_journey_id
    and ds.status = 'BOOKED'
    and dp.status = 'CLOSED'
  order by ds.delivery_date
  limit 1;

  if v_date is null then
    return null;
  end if;

  return 'This order is on a truck for '
    || to_char(v_date, 'Dy Mon FMDD, YYYY')
    || ' and the route is closed. It is locked until the truck is back. '
    || 'To change it, reopen the day on the Delivery page, or cancel the stop.';
end;
$$;

revoke execute on function public.journey_is_route_locked(uuid)
  from public, anon, authenticated;
revoke execute on function public.journey_route_lock_message(uuid)
  from public, anon, authenticated;

-- ============================================================================
-- 2. journey_delivery_lock_status — client read, guarded like
--    get_journey_delivery (130): active employee, same company, visible.
-- ============================================================================

create or replace function public.journey_delivery_lock_status(p_journey_id uuid)
returns jsonb
language plpgsql
stable
security definer
set search_path = public
as $$
declare
  v_company_id uuid;
  v_journey_company uuid;
  v_stop record;
  v_day_closed boolean := false;
  v_confirmed boolean := false;
  v_locked boolean;
  v_message text;
begin
  v_company_id := public.delivery_caller_company();
  if v_company_id is null then
    raise exception 'Only active employees can view deliveries.';
  end if;

  select s.company_id into v_journey_company
  from public.sleep_journeys sj
  join public.stores s on s.id = sj.store_id
  where sj.id = p_journey_id;

  if v_journey_company is null or v_journey_company <> v_company_id then
    raise exception 'That order is not in your company.';
  end if;
  if not public.is_journey_visible(p_journey_id) then
    raise exception 'You cannot view deliveries for that order.';
  end if;

  select ds.id, ds.delivery_date, ds.status, ds.truck_id,
         ds.window_start, ds.window_end
  into v_stop
  from public.delivery_stops ds
  where ds.journey_id = p_journey_id
    and ds.status = 'BOOKED'
  order by ds.created_at desc
  limit 1;

  if v_stop.id is not null then
    select (dp.status = 'CLOSED') into v_day_closed
    from public.delivery_day_plans dp
    where dp.company_id = v_company_id and dp.date = v_stop.delivery_date;
    v_day_closed := coalesce(v_day_closed, false);

    select exists (
      select 1 from public.journey_interactions ji
      where ji.journey_id = p_journey_id
        and ji.purpose = 'CONFIRMATION'
    ) into v_confirmed;
  end if;

  v_locked := v_stop.id is not null and v_day_closed;
  if v_locked then
    v_message := public.journey_route_lock_message(p_journey_id);
  end if;

  return jsonb_build_object(
    'locked', v_locked,
    'delivery_date', v_stop.delivery_date,
    'day_closed', v_day_closed,
    'has_active_stop', v_stop.id is not null,
    'stop_status', v_stop.status,
    'truck_assigned', v_stop.truck_id is not null,
    'window_set',
      v_stop.window_start is not null or v_stop.window_end is not null,
    'confirmation_call_logged', v_confirmed,
    'message', v_message
  );
end;
$$;

revoke execute on function public.journey_delivery_lock_status(uuid)
  from public, anon;
grant execute on function public.journey_delivery_lock_status(uuid)
  to authenticated;

-- ============================================================================
-- 3. Line-item lock trigger — BEFORE write, blocks business changes on a
--    locked journey. Runs alongside every existing trigger on the table
--    (076 delivered lock, 093 exchange guard, 159 fulfillment guard,
--    192 charge_type, 193 tax stale, sync_journey_price).
-- ============================================================================

create or replace function public.guard_route_lock_line_mutation()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
declare
  v_journey_id uuid;
begin
  -- Trusted security-definer writers (delivery completion, in-progress
  -- exchange completion/cancellation, trial bookkeeping) arm this for
  -- the writes inside their own call. No client request can set it.
  if coalesce(current_setting('pillowtop.route_lock_write', true), '')
       = 'on' then
    return coalesce(new, old);
  end if;

  v_journey_id := coalesce(new.journey_id, old.journey_id);
  if not public.journey_is_route_locked(v_journey_id) then
    return coalesce(new, old);
  end if;

  -- PARKED HOOK — driver truck sales (not built): when the retailer
  -- setting exists, a driver may add a truck-stock line here while
  -- locked. The exemption belongs at THIS spot only — check the
  -- per-retailer flag and return new for whitelisted truck-stock
  -- inserts. It must not weaken any other check.

  -- Metadata-only updates (trial_ineligible_reason, updated_at) are
  -- system bookkeeping, not an edit — the same carve-out the 076/185
  -- delivered-order lock makes so trial provisioning still lands.
  if tg_op = 'UPDATE'
     and new.journey_id = old.journey_id
     and new.product_id is not distinct from old.product_id
     and new.item_name is not distinct from old.item_name
     and new.quantity is not distinct from old.quantity
     and new.unit_price is not distinct from old.unit_price
     and new.fulfillment_type_override
           is not distinct from old.fulfillment_type_override
     and new.pickup_location_id is not distinct from old.pickup_location_id
     and new.pair_group_id is not distinct from old.pair_group_id
     and new.sold_condition is not distinct from old.sold_condition
     and new.exchange_action_id is not distinct from old.exchange_action_id
     and new.exchange_line_role is not distinct from old.exchange_line_role
  then
    return new;
  end if;

  raise exception '%', public.journey_route_lock_message(v_journey_id);
end;
$$;

drop trigger if exists journey_line_items_route_lock
  on public.journey_line_items;
create trigger journey_line_items_route_lock
  before insert or update or delete on public.journey_line_items
  for each row execute function public.guard_route_lock_line_mutation();

revoke execute on function public.guard_route_lock_line_mutation()
  from public, anon, authenticated;

-- ============================================================================
-- 4. Cancel lock — BEFORE INSERT on journey_events. Cancelling works
--    through record_journey_event (the only client door since 183); the
--    trigger covers that plus every definer insert path.
-- ============================================================================

create or replace function public.guard_route_lock_journey_cancel()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
begin
  if new.event_type <> 'journey_cancelled' then
    return new;
  end if;
  if coalesce(current_setting('pillowtop.route_lock_write', true), '')
       = 'on' then
    return new;
  end if;
  if public.journey_is_route_locked(new.journey_id) then
    raise exception '%', public.journey_route_lock_message(new.journey_id);
  end if;
  return new;
end;
$$;

drop trigger if exists trg_route_lock_journey_cancel
  on public.journey_events;
create trigger trg_route_lock_journey_cancel
  before insert on public.journey_events
  for each row execute function public.guard_route_lock_journey_cancel();

revoke execute on function public.guard_route_lock_journey_cancel()
  from public, anon, authenticated;


-- 5. record_payment_event (203 body + route lock)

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
  v_state public.journey_state;
  v_lock_msg text;
begin
  v_outcome := p_outcome::public.payment_outcome;
  v_amount := coalesce((p_event_data->>'amount')::numeric, 0);

  if v_amount <= 0 then
    raise exception 'Payment amount must be greater than zero';
  end if;

  if not public.is_journey_visible(p_journey_id) then
    raise exception 'Not authorized to record a payment for this journey';
  end if;

  -- m204: no SUCCEEDED money on a closed route — an order with a
  -- balance due must not go out, and no payments happen on the truck.
  -- FAILED/UNKNOWN outcomes still record so results reconcile.
  if v_outcome = 'SUCCEEDED' then
  -- m204: on a closed route the order is locked for every role.
  v_lock_msg := public.journey_route_lock_message(p_journey_id);
  if v_lock_msg is not null then
    raise exception '%', v_lock_msg;
  end if;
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
  select current_state into v_state
  from public.sleep_journeys where id = p_journey_id;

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

    -- m203: the deposit floor sizes the FIRST payment of a sale. A
    -- booked order collecting its balance is past that point — any
    -- amount counts toward what is owed.
    if not v_consumed_exists
       and v_state is distinct from 'Scheduled'::public.journey_state
       and (v_running + v_amount) < v_required then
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
-- 6. record_payment_refund (202 body + route lock)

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
  v_lock_msg text;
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

  -- m204: on a closed route the order is locked for every role.
  v_lock_msg := public.journey_route_lock_message(v_payment.journey_id);
  if v_lock_msg is not null then
    raise exception '%', v_lock_msg;
  end if;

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
-- 7. record_exchange_refund (162 body + route lock)

create or replace function public.record_exchange_refund(
  p_action_id uuid,
  p_method text,
  p_amount_cents integer,
  p_reference text
)
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  v_action public.sleep_trial_actions%rowtype;
  v_lock_msg text;
  v_journey public.sleep_journeys%rowtype;
  v_employee uuid;
  v_employee_name text;
begin
  select * into v_action
  from public.sleep_trial_actions
  where id = p_action_id
  for update;
  if not found then
    raise exception 'Exchange action not found';
  end if;
  if not public.is_journey_visible(v_action.journey_id) then
    raise exception 'Not authorized for this journey';
  end if;
  -- m204: on a closed route the order is locked for every role.
  -- Checks the parent and the exchange child.
  v_lock_msg := coalesce(
    public.journey_route_lock_message(v_action.journey_id),
    public.journey_route_lock_message(v_action.child_journey_id));
  if v_lock_msg is not null then
    raise exception '%', v_lock_msg;
  end if;
  if v_action.action <> 'EXCHANGE' then
    raise exception 'This function records exchange refunds. Record a return refund from the payment refund dialog.';
  end if;

  if not public.has_permission('payments.record_refund') then
    raise exception 'You do not have permission to record a refund. Ask a manager.';
  end if;
  select e.id, e.name into v_employee, v_employee_name
  from public.employees e
  where e.auth_user_id = auth.uid()
    and e.is_active;
  if v_employee is null then
    raise exception 'Employee record not found';
  end if;

  if v_action.status <> 'COMMITTED' then
    raise exception 'Only a committed exchange can record a refund (status %)',
      v_action.status;
  end if;
  if coalesce(v_action.refund_owed_cents, 0) <= 0 then
    raise exception 'No refund is owed on this exchange';
  end if;
  if v_action.refund_recorded_at is not null then
    raise exception 'A refund was already recorded on this exchange';
  end if;

  -- R2: the money step comes last, after both physical steps.
  if v_action.original_received_on is null then
    raise exception 'The original mattress has not been received yet. Mark it received first.';
  end if;
  if v_action.replacement_delivered_on is null then
    raise exception 'The replacement has not been delivered yet. Deliver it before recording the refund.';
  end if;

  if p_method not in ('card','cash','check','store_credit','none') then
    raise exception 'refund method must be card, cash, check, store_credit or none';
  end if;
  if p_amount_cents is null or p_amount_cents < 0 then
    raise exception 'refund amount must be a non-negative integer cents value';
  end if;
  -- R1: a differing settled amount needs payments.adjust_refund_amount
  -- and, as before, a reference documenting it.
  if p_amount_cents is distinct from v_action.refund_owed_cents then
    if not public.has_permission('payments.adjust_refund_amount') then
      raise exception 'This refund must be exactly $%, the amount owed on the exchange.',
        to_char(v_action.refund_owed_cents / 100.0, 'FM999999990.00');
    end if;
    if nullif(btrim(coalesce(p_reference, '')), '') is null then
      raise exception 'The amount differs from the owed refund - a reference is required to document a different settled amount';
    end if;
  end if;

  update public.sleep_trial_actions
  set refund_method = p_method,
      refund_amount_cents = p_amount_cents,
      refund_reference = nullif(btrim(p_reference), ''),
      refund_recorded_by = v_employee,
      refund_recorded_at = now()
  where id = v_action.id;

  perform public.log_audit_event(
    p_company_id := v_action.company_id,
    p_entity_type := 'sleep_trial_action',
    p_entity_id := v_action.id,
    p_event_type := 'EXCHANGE_REFUND_RECORDED',
    p_after := jsonb_build_object(
      'refund_method', p_method,
      'refund_amount_cents', p_amount_cents,
      'refund_owed_cents', v_action.refund_owed_cents,
      'refund_reference', nullif(btrim(p_reference), '')),
    p_journey_id := v_action.journey_id,
    p_actor_employee_id := v_employee);

  -- R3: the refund is the last milestone for an exchange that owes money
  -- back to the customer; both physical steps are already verified above.
  perform public.stv_try_complete_sleep_trial_action(p_action_id, v_employee);

  select * into v_journey
  from public.sleep_journeys
  where id = v_action.journey_id;

  insert into public.journey_interactions (
    journey_id, customer_id, interaction_type, channel, direction,
    topic, summary, created_by_employee_id, source_domain,
    source_record_id, is_internal
  ) values (
    v_action.journey_id, v_journey.customer_id,
    'internal_note', 'internal', 'internal', 'return_exchange',
    'Exchange refund recorded by ' || coalesce(v_employee_name, 'an employee')
      || ' - ' || p_method
      || ' $' || to_char(p_amount_cents / 100.0, 'FM999999990.00')
      || coalesce(' (ref ' || nullif(btrim(p_reference), '') || ')', ''),
    v_employee, 'sleep_trial_action', v_action.id, true
  );
  if v_action.child_journey_id is not null then
    insert into public.journey_interactions (
      journey_id, customer_id, interaction_type, channel, direction,
      topic, summary, created_by_employee_id, source_domain,
      source_record_id, is_internal
    ) values (
      v_action.child_journey_id, v_journey.customer_id,
      'internal_note', 'internal', 'internal', 'return_exchange',
      'Exchange refund recorded - see the original journey for details',
      v_employee, 'sleep_trial_action', v_action.id, true
    );
  end if;
end;
$$;
-- 8. void_payment_refund (164 body + route lock)

create or replace function public.void_payment_refund(
  p_refund_event_id uuid,
  p_reason text
)
returns uuid
language plpgsql
security definer
set search_path = public
as $$
declare
  v_refund public.journey_events%rowtype;
  v_log_id uuid;
  v_reversal_amount numeric;
  v_sale_id uuid;
  v_sale_tenant uuid;
  v_prev_committed numeric;
  v_action public.sleep_trial_actions%rowtype;
  v_emp_id uuid;
  v_lock_msg text;
  v_recorded_by_name text;
  v_snapshot jsonb;
begin
  select * into v_refund
  from public.journey_events
  where id = p_refund_event_id
  for update;

  if not found or v_refund.event_type <> 'payment_refunded' then
    raise exception 'Refund event not found';
  end if;

  -- m204: on a closed route the order is locked for every role.
  v_lock_msg := public.journey_route_lock_message(v_refund.journey_id);
  if v_lock_msg is not null then
    raise exception '%', v_lock_msg;
  end if;
  if v_refund.outcome = 'VOIDED' then
    raise exception 'This refund was already voided';
  end if;
  if v_refund.outcome <> 'SUCCEEDED' then
    raise exception 'Only a recorded refund can be voided';
  end if;
  if nullif(btrim(coalesce(p_reason, '')), '') is null then
    raise exception 'A reason is required to void a refund';
  end if;

  -- A refund recorded through record_payment_refund with p_action_id
  -- carries 'action_id' in its event_data and stamped the action's
  -- refund fields. On a COMPLETED action the void IS the reopen, so it
  -- delegates to reopen_sleep_trial_action BEFORE the void caller check
  -- below: reopen needs sleep_trial.reopen_action, which it enforces
  -- itself (164). COMMITTED and unlinked voids keep the original gate.
  if v_refund.event_data ? 'action_id' then
    select * into v_action
    from public.sleep_trial_actions
    where id = (v_refund.event_data ->> 'action_id')::uuid
    for update;
    if found and v_action.status = 'COMPLETED' then
      perform public.reopen_sleep_trial_action(v_action.id, p_reason);
      return p_refund_event_id;
    end if;
  end if;

  -- Same caller check as before: void stays owner/admin/manager.
  if not exists (
    select 1 from public.employees e
    join public.stores es on es.id = e.home_store_id
    join public.sleep_journeys sj on sj.id = v_refund.journey_id
    join public.stores js on js.id = sj.store_id
    where e.auth_user_id = auth.uid() and es.company_id = js.company_id
      and e.role::text in ('owner', 'admin', 'manager')
  ) then
    raise exception 'Only owner, admin, or manager may void a refund';
  end if;
  select id into v_emp_id from public.employees where auth_user_id = auth.uid();

  -- Voiding a linked refund un-stamps the action so the refund
  -- milestone is unmet again (COMPLETED delegated above).
  if v_action.id is not null then
    if v_action.status = 'COMMITTED' then
        select e.name into v_recorded_by_name
        from public.employees e
        where e.id = v_action.refund_recorded_by;

        -- Snapshot FIRST, same 091 shape: the voided record stays
        -- readable in refund_history after the stamp columns clear.
        v_snapshot := jsonb_build_object(
          'refund_method', v_action.refund_method,
          'refund_amount_cents', v_action.refund_amount_cents,
          'refund_reference', v_action.refund_reference,
          'recorded_by', v_action.refund_recorded_by,
          'recorded_by_name', v_recorded_by_name,
          'recorded_at', v_action.refund_recorded_at,
          'voided_by', v_emp_id,
          'voided_at', now(),
          'void_reason', btrim(p_reason));

        update public.sleep_trial_actions
        set refund_history = refund_history || jsonb_build_array(v_snapshot),
            refund_method = null,
            refund_amount_cents = null,
            refund_reference = null,
            refund_recorded_by = null,
            refund_recorded_at = null
        where id = v_action.id;

        perform public.log_audit_event(
          p_company_id := v_action.company_id,
          p_entity_type := 'sleep_trial_action',
          p_entity_id := v_action.id,
          p_event_type := v_action.action || '_REFUND_VOIDED',
          p_after := jsonb_build_object(
            'voided_refund_event_id', p_refund_event_id,
            'reason', btrim(p_reason)),
          p_journey_id := v_action.journey_id,
          p_actor_employee_id := v_emp_id);
    end if;
  end if;

  update public.journey_events
  set outcome = 'VOIDED',
      reconciled_at = now()
  where id = p_refund_event_id;

  -- Same audit shape reconcile_payment_event writes.
  insert into public.payment_reconciliation_events (
    payment_id, previous_outcome, new_outcome, previous_event_type,
    new_event_type, reconciliation_source, actor_id, notes
  ) values (
    p_refund_event_id, v_refund.outcome, 'VOIDED', v_refund.event_type,
    v_refund.event_type, 'manual', auth.uid()::text, btrim(p_reason)
  ) returning id into v_log_id;

  -- Reversal adjustment: put back exactly what this refund's 'refund'
  -- adjustment took out (clamped refunds reverse the clamped amount, not
  -- the raw refund amount; a refund that wrote no adjustment reverses
  -- nothing). correlation_id points at the refund event being reversed.
  select -coalesce(sum(a.adjustment_amount), 0)
    into v_reversal_amount
  from public.written_sale_adjustments a
  join public.written_sales ws on ws.id = a.written_sale_id
  where ws.order_id = v_refund.journey_id
    and a.adjustment_type = 'refund'
    and a.correlation_id = p_refund_event_id;

  select ws.id, ws.tenant_id,
         ws.qualifying_order_amount + coalesce(adj.total, 0)
    into v_sale_id, v_sale_tenant, v_prev_committed
  from public.written_sales ws
  left join (
    select written_sale_id, sum(adjustment_amount) as total
    from public.written_sale_adjustments
    group by written_sale_id
  ) adj on adj.written_sale_id = ws.id
  where ws.order_id = v_refund.journey_id;

  -- A cancelled journey's committed amount is already zeroed by the
  -- 'cancellation' adjustment: voiding a refund must not add money back.
  -- The void itself, the audit row, and the re-evaluations still happen.
  if v_sale_id is not null and v_reversal_amount > 0
     and not exists (
       select 1 from public.sleep_journeys sj
       where sj.id = v_refund.journey_id
         and sj.cancelled_at is not null
     ) then
    insert into public.written_sale_adjustments (
      written_sale_id, tenant_id, order_id, adjustment_amount,
      previous_qualifying_committed_amount,
      new_qualifying_committed_amount,
      adjustment_type, adjustment_reason, actor_id, correlation_id
    ) values (
      v_sale_id, v_sale_tenant, v_refund.journey_id, v_reversal_amount,
      v_prev_committed, v_prev_committed + v_reversal_amount,
      'refund_reversal', btrim(p_reason), auth.uid()::text, p_refund_event_id
    );
  end if;

  -- Net paid went back up: re-run the balance and inventory evaluations
  -- without releasing reservations (same rule as record_payment_refund).
  perform public.reevaluate_journey_balance(v_refund.journey_id, false);
  perform public.evaluate_journey_inventory(v_refund.journey_id);

  return p_refund_event_id;
end;
$$;
-- 9. void_exchange_refund (164 body + route lock)

create or replace function public.void_exchange_refund(
  p_action_id uuid,
  p_reason text
)
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  v_action public.sleep_trial_actions%rowtype;
  v_lock_msg text;
  v_journey public.sleep_journeys%rowtype;
  v_employee uuid;
  v_employee_name text;
  v_recorded_by_name text;
  v_snapshot jsonb;
begin
  select * into v_action
  from public.sleep_trial_actions
  where id = p_action_id
  for update;
  if not found then
    raise exception 'Exchange action not found';
  end if;
  if not public.is_journey_visible(v_action.journey_id) then
    raise exception 'Not authorized for this journey';
  end if;
  -- m204: on a closed route the order is locked for every role.
  -- Checks the parent and the exchange child.
  v_lock_msg := coalesce(
    public.journey_route_lock_message(v_action.journey_id),
    public.journey_route_lock_message(v_action.child_journey_id));
  if v_lock_msg is not null then
    raise exception '%', v_lock_msg;
  end if;

  -- 164: on a COMPLETED exchange the void IS the reopen (the recorded
  -- refund voids, the item reopens, the journey derives back). It
  -- delegates BEFORE the void_refund gate because the reopen path runs
  -- on sleep_trial.reopen_action, which reopen_sleep_trial_action
  -- enforces itself; COMMITTED falls through to the original
  -- snapshot-then-clear below.
  if v_action.status = 'COMPLETED' then
    perform public.reopen_sleep_trial_action(v_action.id, p_reason);
    return;
  end if;

  if not public.has_permission('sleep_trial.void_refund') then
    raise exception 'Missing permission: sleep_trial.void_refund';
  end if;
  select e.id, e.name into v_employee, v_employee_name
  from public.employees e
  where e.auth_user_id = auth.uid()
    and e.is_active;
  if v_employee is null then
    raise exception 'Employee record not found';
  end if;

  if nullif(btrim(coalesce(p_reason, '')), '') is null then
    raise exception 'A reason is required to void a refund';
  end if;
  if v_action.status <> 'COMMITTED' then
    raise exception 'Only a committed exchange can void a refund (status %)',
      v_action.status;
  end if;
  if v_action.refund_recorded_at is null then
    raise exception 'No recorded refund to void on this exchange';
  end if;

  select e.name into v_recorded_by_name
  from public.employees e
  where e.id = v_action.refund_recorded_by;

  -- Snapshot FIRST: the voided record stays readable in refund_history
  -- forever; the active columns are cleared afterwards.
  v_snapshot := jsonb_build_object(
    'refund_method', v_action.refund_method,
    'refund_amount_cents', v_action.refund_amount_cents,
    'refund_reference', v_action.refund_reference,
    'recorded_by', v_action.refund_recorded_by,
    'recorded_by_name', v_recorded_by_name,
    'recorded_at', v_action.refund_recorded_at,
    'voided_by', v_employee,
    'voided_by_name', v_employee_name,
    'voided_at', now(),
    'void_reason', btrim(p_reason));

  update public.sleep_trial_actions
  set refund_history = refund_history || jsonb_build_array(v_snapshot),
      refund_method = null,
      refund_amount_cents = null,
      refund_reference = null,
      refund_recorded_by = null,
      refund_recorded_at = null
  where id = v_action.id;

  perform public.log_audit_event(
    p_company_id := v_action.company_id,
    p_entity_type := 'sleep_trial_action',
    p_entity_id := v_action.id,
    p_event_type := 'EXCHANGE_REFUND_VOIDED',
    p_before := v_snapshot,
    p_after := jsonb_build_object(
      'refund_recorded_at', null,
      'refund_history_count',
        jsonb_array_length(v_action.refund_history) + 1),
    p_journey_id := v_action.journey_id,
    p_actor_employee_id := v_employee);

  select * into v_journey
  from public.sleep_journeys
  where id = v_action.journey_id;

  insert into public.journey_interactions (
    journey_id, customer_id, interaction_type, channel, direction,
    topic, summary, created_by_employee_id, source_domain,
    source_record_id, is_internal
  ) values (
    v_action.journey_id, v_journey.customer_id,
    'internal_note', 'internal', 'internal', 'return_exchange',
    'Exchange refund voided by ' || coalesce(v_employee_name, 'an employee')
      || ' - ' || btrim(p_reason)
      || ' (was ' || coalesce(v_action.refund_method, '?')
      || ' $' || to_char(coalesce(v_action.refund_amount_cents, 0) / 100.0,
                          'FM999999990.00') || ')',
    v_employee, 'sleep_trial_action', v_action.id, true
  );
  if v_action.child_journey_id is not null then
    insert into public.journey_interactions (
      journey_id, customer_id, interaction_type, channel, direction,
      topic, summary, created_by_employee_id, source_domain,
      source_record_id, is_internal
    ) values (
      v_action.child_journey_id, v_journey.customer_id,
      'internal_note', 'internal', 'internal', 'return_exchange',
      'Exchange refund voided - the refund is owed again',
      v_employee, 'sleep_trial_action', v_action.id, true
    );
  end if;
end;
$$;
-- 10. create_exchange_draft (185 body + route lock)

create or replace function public.create_exchange_draft(
  p_trial_item_id uuid,
  p_action text,
  p_replacement_product_id uuid,
  p_replacement_variant_id uuid,
  p_fulfillment_method text,
  p_idempotency_key text
)
returns uuid
language plpgsql
security definer
set search_path = public
as $$
declare
  v_item public.sleep_trial_items%rowtype;
  v_company uuid;
  v_employee uuid;
  v_existing uuid;
  v_existing_item uuid;
  v_existing_action text;
  v_open record;
  v_quote jsonb;
  v_action_id uuid;
  v_exception_id uuid;
  v_lock_msg text;
begin
  if p_action not in ('EXCHANGE','RETURN') then
    raise exception 'action must be EXCHANGE or RETURN';
  end if;

  if p_action = 'EXCHANGE'
     and not public.has_permission('sleep_trial.start_exchange') then
    raise exception 'Missing permission: sleep_trial.start_exchange';
  end if;
  if p_action = 'RETURN'
     and not public.has_permission('sleep_trial.start_return') then
    raise exception 'Missing permission: sleep_trial.start_return';
  end if;

  if p_fulfillment_method is not null
     and p_fulfillment_method not in ('delivery','pickup') then
    raise exception 'fulfillment_method must be delivery or pickup';
  end if;

  select e.id into v_employee
  from public.employees e
  where e.auth_user_id = auth.uid()
    and e.is_active;
  if v_employee is null then
    raise exception 'Employee record not found';
  end if;

  -- Lock the trial item: the ACTIVE check and the open-action check must
  -- serialize against a concurrent draft/commit on the same mattress.
  select * into v_item
  from public.sleep_trial_items
  where id = p_trial_item_id
  for update;
  if not found then
    raise exception 'Trial item not found';
  end if;
  if not public.is_journey_visible(v_item.journey_id) then
    raise exception 'Not authorized for this journey';
  end if;

  -- m204: on a closed route the order is locked for every role.
  v_lock_msg := public.journey_route_lock_message(v_item.journey_id);
  if v_lock_msg is not null then
    raise exception '%', v_lock_msg;
  end if;

  select st.company_id into v_company
  from public.sleep_journeys sj
  join public.stores st on st.id = sj.store_id
  where sj.id = v_item.journey_id;

  -- Idempotent retry: the same key returns the stored id, but only when
  -- the replay is for the same trial item and action - a key reused with
  -- different parameters is an error, not a silent hit.
  if p_idempotency_key is not null then
    select a.id, a.trial_item_id, a.action
      into v_existing, v_existing_item, v_existing_action
    from public.sleep_trial_actions a
    where a.company_id = v_company
      and a.idempotency_key = p_idempotency_key;
    if v_existing is not null then
      if v_existing_item is distinct from p_trial_item_id
         or v_existing_action is distinct from p_action then
        raise exception
          'Idempotency key "%" was already used for a different draft',
          p_idempotency_key;
      end if;
      return v_existing;
    end if;
  end if;

  -- The replacement variant must belong to this company (the quote only
  -- validates replacement_product_id).
  if p_replacement_variant_id is not null
     and not exists (
       select 1 from public.products p
       where p.id = p_replacement_variant_id
         and p.company_id = v_company) then
    raise exception 'Replacement variant not found in this company';
  end if;

  if v_item.status <> 'ACTIVE' then
    raise exception 'This mattress''s trial is not active (status %)',
      v_item.status;
  end if;

  -- Friendly pre-check; the partial unique index is the real guarantee.
  select a.id, e.name into v_open
  from public.sleep_trial_actions a
  left join public.employees e on e.id = a.created_by
  where a.trial_item_id = p_trial_item_id
    and a.status in ('DRAFT','COMMITTED')
  limit 1;
  if v_open.id is not null then
    raise exception 'An exchange or return is already in progress for this mattress (started by %)',
      coalesce(v_open.name, 'another employee');
  end if;

  v_quote := public.quote_sleep_trial_action(
    p_trial_item_id, p_action, p_replacement_product_id);

  v_exception_id := nullif(
    v_quote #>> '{applicable_exception,exception_id}', '')::uuid;

  insert into public.sleep_trial_actions (
    company_id,
    journey_id,
    trial_item_id,
    action,
    status,
    locked_evaluation,
    locked_fee_cents,
    exception_id,
    replacement_product_id,
    replacement_variant_id,
    replacement_quantity,
    replacement_price_cents,
    original_credit_cents,
    exchange_fee_cents,
    other_fees_cents,
    net_cents,
    refund_owed_cents,
    commission_basis_cents,
    sale_attribution_employee_id,
    fulfillment_method,
    idempotency_key,
    created_by
  ) values (
    v_company,
    v_item.journey_id,
    p_trial_item_id,
    p_action,
    'DRAFT',
    v_quote -> 'evaluation',
    nullif(v_quote ->> 'locked_fee_cents', '')::int,
    v_exception_id,
    p_replacement_product_id,
    p_replacement_variant_id,
    case when p_action = 'EXCHANGE' then 1 else null end,
    nullif(v_quote ->> 'replacement_price_cents', '')::int,
    nullif(v_quote ->> 'original_credit_cents', '')::int,
    nullif(v_quote ->> 'locked_fee_cents', '')::int,
    0,
    nullif(v_quote ->> 'net_cents', '')::int,
    nullif(v_quote ->> 'refund_owed_cents', '')::int,
    nullif(v_quote ->> 'commission_basis_cents', '')::int,
    null,  -- 185: no credit choice yet; default = original seller(s)
    p_fulfillment_method,
    p_idempotency_key,
    v_employee
  )
  returning id into v_action_id;

  perform public.log_audit_event(
    p_company_id := v_company,
    p_entity_type := 'sleep_trial_action',
    p_entity_id := v_action_id,
    p_event_type := 'EXCHANGE_DRAFT_CREATED',
    p_after := jsonb_build_object(
      'action', p_action,
      'status', 'DRAFT',
      'trial_item_id', p_trial_item_id,
      'replacement_product_id', p_replacement_product_id,
      'fulfillment_method', p_fulfillment_method,
      'net_cents', nullif(v_quote ->> 'net_cents', '')::int,
      'exception_id', v_exception_id),
    p_journey_id := v_item.journey_id,
    p_actor_employee_id := v_employee
  );

  return v_action_id;
exception
  when unique_violation then
    -- Race: either the idempotency key or the open-action index tripped.
    if p_idempotency_key is not null then
      select a.id, a.trial_item_id, a.action
        into v_existing, v_existing_item, v_existing_action
      from public.sleep_trial_actions a
      where a.company_id = v_company
        and a.idempotency_key = p_idempotency_key;
      if v_existing is not null then
        if v_existing_item is distinct from p_trial_item_id
           or v_existing_action is distinct from p_action then
          raise exception
            'Idempotency key "%" was already used for a different draft',
            p_idempotency_key;
        end if;
        return v_existing;
      end if;
    end if;
    raise exception 'An exchange or return is already in progress for this mattress';
end;
$$;
-- 11. update_exchange_draft (088 body + route lock)

create or replace function public.update_exchange_draft(
  p_action_id uuid,
  p_replacement_product_id uuid default null,
  p_fulfillment_method text default null,
  p_other_fees_cents integer default null,
  p_tax_cents integer default null,
  p_replacement_price_cents integer default null,
  p_price_reason text default null
)
returns uuid
language plpgsql
security definer
set search_path = public
as $$
declare
  v_action public.sleep_trial_actions%rowtype;
  v_lock_msg text;
  v_employee uuid;
  v_can_complete boolean;
  v_default_price int;
  v_old_price int;
  v_pos_total int;
  v_net int;
  v_price_overridden boolean := false;
begin
  select e.id into v_employee
  from public.employees e
  where e.auth_user_id = auth.uid()
    and e.is_active;
  if v_employee is null then
    raise exception 'Employee record not found';
  end if;

  select * into v_action
  from public.sleep_trial_actions
  where id = p_action_id
  for update;
  if not found then
    raise exception 'Exchange action not found';
  end if;
  if not public.is_journey_visible(v_action.journey_id) then
    raise exception 'Not authorized for this journey';
  end if;
  -- m204: on a closed route the order is locked for every role.
  -- Checks the parent and the exchange child.
  v_lock_msg := coalesce(
    public.journey_route_lock_message(v_action.journey_id),
    public.journey_route_lock_message(v_action.child_journey_id));
  if v_lock_msg is not null then
    raise exception '%', v_lock_msg;
  end if;
  if v_action.status <> 'DRAFT' then
    raise exception 'Only a draft can be edited (status %)', v_action.status;
  end if;

  v_can_complete := public.has_permission('sleep_trial.complete_exchange');
  if v_action.created_by is distinct from v_employee
     and not v_can_complete then
    raise exception 'Only the starter or a manager can edit this draft';
  end if;

  if p_fulfillment_method is not null
     and p_fulfillment_method not in ('delivery','pickup') then
    raise exception 'fulfillment_method must be delivery or pickup';
  end if;
  if (p_other_fees_cents is not null and p_other_fees_cents < 0)
     or (p_tax_cents is not null and p_tax_cents < 0)
     or (p_replacement_price_cents is not null and p_replacement_price_cents < 0) then
    raise exception 'Amounts must be non-negative integer cents';
  end if;

  -- Product change: re-check the company, reset the price to the default
  -- and clear any price-override reason.
  if p_replacement_product_id is not null
     and p_replacement_product_id is distinct from v_action.replacement_product_id then
    select round(coalesce(p.sale_price, p.price) * 100)::int
      into v_default_price
    from public.products p
    where p.id = p_replacement_product_id
      and p.company_id = v_action.company_id;
    if v_default_price is null then
      raise exception 'Replacement product not found in this company';
    end if;
    v_action.replacement_product_id := p_replacement_product_id;
    -- "variant" and "product" are the same row in this schema.
    v_action.replacement_variant_id := p_replacement_product_id;
    v_action.replacement_price_cents := v_default_price;
    v_action.replacement_price_reason := null;
  end if;

  -- Price override, applied after any product reset: manager only and a
  -- non-empty reason is mandatory.
  if p_replacement_price_cents is not null
     and p_replacement_price_cents is distinct from v_action.replacement_price_cents then
    if not v_can_complete then
      raise exception 'Missing permission: sleep_trial.complete_exchange (price override)';
    end if;
    if nullif(btrim(coalesce(p_price_reason, '')), '') is null then
      raise exception 'A reason is required to override the replacement price';
    end if;
    v_old_price := v_action.replacement_price_cents;
    v_action.replacement_price_cents := p_replacement_price_cents;
    v_action.replacement_price_reason := btrim(p_price_reason);
    v_price_overridden := true;
  end if;

  v_action.other_fees_cents := coalesce(
    p_other_fees_cents, v_action.other_fees_cents, 0);
  v_action.tax_cents := coalesce(p_tax_cents, v_action.tax_cents, 0);
  if p_fulfillment_method is not null then
    v_action.fulfillment_method := p_fulfillment_method;
  end if;

  -- Credit math: the credit line is capped at the positive total so the
  -- child price never goes below zero; the remainder is refund_owed.
  v_pos_total := coalesce(v_action.replacement_price_cents, 0)
                 + coalesce(v_action.exchange_fee_cents, 0)
                 + coalesce(v_action.other_fees_cents, 0);
  v_net := v_pos_total - coalesce(v_action.original_credit_cents, 0);

  update public.sleep_trial_actions
  set replacement_product_id = v_action.replacement_product_id,
      replacement_variant_id = v_action.replacement_variant_id,
      replacement_price_cents = v_action.replacement_price_cents,
      replacement_price_reason = v_action.replacement_price_reason,
      other_fees_cents = v_action.other_fees_cents,
      tax_cents = v_action.tax_cents,
      fulfillment_method = v_action.fulfillment_method,
      net_cents = v_net,
      refund_owed_cents = greatest(-v_net, 0),
      commission_basis_cents = v_net
  where id = v_action.id;

  if v_price_overridden then
    perform public.log_audit_event(
      p_company_id := v_action.company_id,
      p_entity_type := 'sleep_trial_action',
      p_entity_id := v_action.id,
      p_event_type := 'EXCHANGE_PRICE_OVERRIDDEN',
      p_after := jsonb_build_object(
        'previous_price_cents', v_old_price,
        'replacement_price_cents', v_action.replacement_price_cents,
        'reason', v_action.replacement_price_reason),
      p_journey_id := v_action.journey_id,
      p_actor_employee_id := v_employee);
  end if;

  return v_action.id;
end;
$$;
-- 12. commit_sleep_trial_action (169 body + route lock)

create or replace function public.commit_sleep_trial_action(p_action_id uuid)
returns uuid
language plpgsql
security definer
set search_path = public
as $$
declare
  v_action public.sleep_trial_actions%rowtype;
  v_item public.sleep_trial_items%rowtype;
  v_journey public.sleep_journeys%rowtype;
  v_employee uuid;
  v_employee_name text;
  v_eval jsonb;
  v_x jsonb;
  v_applied_id uuid;
  v_check jsonb;
  v_exc record;
  v_waiver_id uuid;
  v_waiver_fee int;
  v_policy_fee int;
  v_locked_fee int;
  v_fee_src jsonb;
  v_used int;
  v_repl_entry jsonb;
  v_repl_rule text;
  v_credit int;
  v_pos_total int;
  v_credit_line int;
  v_net int;
  v_child uuid;
  v_active_store uuid;
  v_child_store uuid;
  v_repl_name text;
  v_fulfillment public.fulfillment_type;
  v_exc_ids uuid[] := '{}'::uuid[];
  v_lock_msg text;
begin
  -- Lock order: action, trial item, then inserts.
  select * into v_action
  from public.sleep_trial_actions
  where id = p_action_id
  for update;
  if not found then
    raise exception 'Exchange action not found';
  end if;
  if not public.is_journey_visible(v_action.journey_id) then
    raise exception 'Not authorized for this journey';
  end if;

  -- m204: on a closed route the order is locked for every role.
  -- Checks the parent and the exchange child.
  v_lock_msg := coalesce(
    public.journey_route_lock_message(v_action.journey_id),
    public.journey_route_lock_message(v_action.child_journey_id));
  if v_lock_msg is not null then
    raise exception '%', v_lock_msg;
  end if;

  -- RETURN branch (161): no child journey. The action is COMMITTED once
  -- its item moves to RETURN_IN_PROGRESS; receiving, the refund and the
  -- close-out happen later through receive_returned_unit,
  -- record_payment_refund (with p_action_id) and
  -- complete_sleep_trial_action. Returns null because there is no child.
  if v_action.action = 'RETURN' then
    if not public.has_permission('sleep_trial.start_return') then
      raise exception 'Missing permission: sleep_trial.start_return';
    end if;

    select e.id, e.name into v_employee, v_employee_name
    from public.employees e
    where e.auth_user_id = auth.uid()
      and e.is_active;
    if v_employee is null then
      raise exception 'Employee record not found';
    end if;

    -- Idempotent retry, same rule as the exchange path.
    if v_action.status = 'COMMITTED' then
      return null;
    end if;
    if v_action.status <> 'DRAFT' then
      raise exception 'Only a draft can be committed (status %)', v_action.status;
    end if;

    select * into v_item
    from public.sleep_trial_items
    where id = v_action.trial_item_id
    for update;
    if not found then
      raise exception 'Trial item not found';
    end if;
    if v_item.status <> 'ACTIVE' then
      raise exception 'This mattress''s trial is not active (status %)',
        v_item.status;
    end if;

    select * into v_journey
    from public.sleep_journeys
    where id = v_action.journey_id;

    -- The refund is the item's recorded sale price minus the return fee;
    -- a null basis must not read as a zero refund.
    if v_item.fee_basis_cents is null then
      raise exception 'This mattress has no recorded sale price (fee basis), so a refund amount cannot be computed';
    end if;
    -- 167: never credit more than the money actually received for this
    -- mattress.
    v_credit := least(v_item.fee_basis_cents,
      public.stv_money_received_for_item(v_item.id));

    -- Gate: evaluate before the item moves to in-progress.
    v_eval := public.stv_eval_one(v_action.trial_item_id, null);
    v_x := v_eval #> '{actions,RETURN}';
    if coalesce(v_x ->> 'status', '') <> 'ELIGIBLE' then
      raise exception 'This return is not eligible right now: %',
        coalesce(v_x ->> 'explanation', v_x ->> 'reason_code', 'unknown reason');
    end if;

    -- The evaluator's applied exception must still be usable before it is
    -- consumed; a stale or expired approval gets a friendly refusal.
    v_applied_id := nullif(v_x ->> 'applied_exception_id', '')::uuid;
    if v_applied_id is not null then
      v_check := public.stv_validate_trial_item_exception(v_applied_id);
      if not coalesce((v_check ->> 'usable')::boolean, false) then
        raise exception 'The approval covering this return is no longer valid (%) - request a new approval',
          coalesce(v_check ->> 'detail', v_check ->> 'reason', 'not usable');
      end if;
    end if;

    -- Fee source, separate from the gate (169): the newest usable
    -- approved FEE_WAIVER or RETURN_EXCEPTION carrying fee terms for
    -- this item + RETURN sets the charged fee; otherwise the policy
    -- fee stands. Same helper the quote uses.
    v_policy_fee := coalesce((v_x #>> '{fee,amount_cents}')::int, 0);
    v_locked_fee := v_policy_fee;
    v_waiver_id := null;
    v_waiver_fee := null;
    v_fee_src := public.stv_return_fee_from_exception(
      v_action.trial_item_id, 'RETURN', v_credit, v_policy_fee);
    v_locked_fee := coalesce(
      (v_fee_src ->> 'fee_cents')::int, v_policy_fee);
    v_waiver_id := nullif(
      v_fee_src ->> 'source_exception_id', '')::uuid;

    -- Now the item moves to in-progress (re-locks and re-validates ACTIVE
    -- inside).
    perform public.stv_action_set_item_in_progress(v_item.id, 'RETURN');

    -- Consume exceptions: coverage exception first, then the fee
    -- source when it is a different row (169: the coverage exception
    -- can itself carry the fee terms; it is consumed only once).
    if v_applied_id is not null then
      perform public.stv_consume_trial_item_exception(
        v_applied_id, 'return', v_action.id, v_employee);
      update public.sleep_trial_exceptions
      set financial_impact_cents = case
        when v_waiver_id = v_applied_id
          then greatest(v_policy_fee - v_locked_fee, 0)
        else 0 end
      where id = v_applied_id;
      v_exc_ids := array_append(v_exc_ids, v_applied_id);
    end if;
    if v_waiver_id is not null
       and v_waiver_id is distinct from v_applied_id then
      perform public.stv_consume_trial_item_exception(
        v_waiver_id, 'return', v_action.id, v_employee);
      update public.sleep_trial_exceptions
      set financial_impact_cents = greatest(v_policy_fee - v_locked_fee, 0)
      where id = v_waiver_id;
      v_exc_ids := array_append(v_exc_ids, v_waiver_id);
    end if;

    update public.sleep_trial_actions
    set status = 'COMMITTED',
        locked_evaluation = v_eval,
        locked_fee_cents = v_locked_fee,
        exception_id = coalesce(v_applied_id, v_waiver_id, exception_id),
        original_credit_cents = v_credit,
        exchange_fee_cents = v_locked_fee,
        net_cents = v_locked_fee - v_credit,
        refund_owed_cents = greatest(v_credit - v_locked_fee, 0),
        commission_basis_cents = v_locked_fee - v_credit,
        committed_by = v_employee,
        committed_at = now()
    where id = v_action.id;

    perform public.log_audit_event(
      p_company_id := v_action.company_id,
      p_entity_type := 'sleep_trial_action',
      p_entity_id := v_action.id,
      p_event_type := 'RETURN_COMMITTED',
      p_after := jsonb_build_object(
        'locked_evaluation', v_eval,
        'locked_fee_cents', v_locked_fee,
        'exception_ids', to_jsonb(v_exc_ids),
        'refund_owed_cents', greatest(v_credit - v_locked_fee, 0)),
      p_journey_id := v_action.journey_id,
      p_actor_employee_id := v_employee);

    insert into public.journey_interactions (
      journey_id, customer_id, interaction_type, channel, direction,
      topic, summary, created_by_employee_id, source_domain,
      source_record_id, is_internal
    ) values (
      v_action.journey_id, v_journey.customer_id,
      'internal_note', 'internal', 'internal', 'return_exchange',
      'Return committed by ' || coalesce(v_employee_name, 'an employee')
        || ': ' || coalesce(v_item.product_name_snapshot, 'original item'),
      v_employee, 'sleep_trial_action', v_action.id, true
    );

    return null;
  end if;

  if not public.has_permission('sleep_trial.start_exchange') then
    raise exception 'Missing permission: sleep_trial.start_exchange';
  end if;

  select e.id, e.name into v_employee, v_employee_name
  from public.employees e
  where e.auth_user_id = auth.uid()
    and e.is_active;
  if v_employee is null then
    raise exception 'Employee record not found';
  end if;

  -- Idempotent retry: a re-commit returns the existing child.
  if v_action.status = 'COMMITTED' then
    return v_action.child_journey_id;
  end if;
  if v_action.status <> 'DRAFT' then
    raise exception 'Only a draft can be committed (status %)', v_action.status;
  end if;
  if coalesce(v_action.replacement_variant_id,
              v_action.replacement_product_id) is null then
    raise exception 'Choose a replacement mattress before committing this exchange';
  end if;

  select * into v_item
  from public.sleep_trial_items
  where id = v_action.trial_item_id
  for update;
  if not found then
    raise exception 'Trial item not found';
  end if;
  if v_item.status <> 'ACTIVE' then
    raise exception 'This mattress''s trial is not active (status %)',
      v_item.status;
  end if;

  select * into v_journey
  from public.sleep_journeys
  where id = v_action.journey_id;

  -- Delivery needs an address BEFORE the child is inserted (the generic
  -- trigger would also block, but with a less helpful message).
  v_fulfillment := coalesce(
    v_action.fulfillment_method, 'delivery')::public.fulfillment_type;
  if v_fulfillment = 'delivery'
     and not exists (
       select 1 from public.customers c
       where c.id = v_journey.customer_id
         and nullif(btrim(coalesce(c.street_address, '')), '') is not null) then
    raise exception 'The customer has no street address - add one or switch the replacement to pickup';
  end if;

  -- The credit is the item's recorded sale price and is required (a null
  -- basis must not read as a zero credit).
  if v_item.fee_basis_cents is null then
    raise exception 'This mattress has no recorded sale price (fee basis), so a credit amount cannot be computed';
  end if;
  -- 167: never credit more than the money actually received for this
  -- mattress.
  v_credit := least(v_item.fee_basis_cents,
    public.stv_money_received_for_item(v_item.id));

  -- Gate: evaluate before the item moves to in-progress.
  v_eval := public.stv_eval_one(v_action.trial_item_id, null);
  v_x := v_eval #> '{actions,EXCHANGE}';
  if coalesce(v_x ->> 'status', '') <> 'ELIGIBLE' then
    raise exception 'This exchange is not eligible right now: %',
      coalesce(v_x ->> 'explanation', v_x ->> 'reason_code', 'unknown reason');
  end if;

  -- The evaluator's applied exception must still be usable before it is
  -- consumed; a stale or expired approval gets a friendly refusal.
  v_applied_id := nullif(v_x ->> 'applied_exception_id', '')::uuid;
  if v_applied_id is not null then
    v_check := public.stv_validate_trial_item_exception(v_applied_id);
    if not coalesce((v_check ->> 'usable')::boolean, false) then
      raise exception 'The approval covering this exchange is no longer valid (%) - request a new approval',
        coalesce(v_check ->> 'detail', v_check ->> 'reason', 'not usable');
    end if;
  end if;

  -- Fee source, separate from the gate (169): the newest usable
  -- approved FEE_WAIVER carrying fee terms for this item + EXCHANGE
  -- sets the charged fee; otherwise the policy fee stands. Same helper
  -- the quote uses (RETURN_EXCEPTION never applies to exchanges).
  v_policy_fee := coalesce((v_x #>> '{fee,amount_cents}')::int, 0);
  v_locked_fee := v_policy_fee;
  v_waiver_id := null;
  v_waiver_fee := null;
  v_fee_src := public.stv_return_fee_from_exception(
    v_action.trial_item_id, 'EXCHANGE', v_credit, v_policy_fee);
  v_locked_fee := coalesce(
    (v_fee_src ->> 'fee_cents')::int, v_policy_fee);
  v_waiver_id := nullif(
    v_fee_src ->> 'source_exception_id', '')::uuid;

  -- Replacement trial: only rule NONE is supported in EB-2. Read the
  -- original item's SNAPSHOTTED resolved_terms (not live policy),
  -- indexed by exchange number; FULL_NEW / REMAINING / FIXED arrive in
  -- EB-2b.
  v_used := coalesce((v_eval #>> '{display,exchanges_used}')::int, 0);
  v_repl_entry := null;
  if v_item.resolved_terms #> '{exchange,replacement_trial}' is not null then
    select e.val into v_repl_entry
    from jsonb_array_elements(
      v_item.resolved_terms #> '{exchange,replacement_trial}') as e(val)
    where (e.val ->> 'n')::int = v_used + 1
    limit 1;
  end if;
  v_repl_rule := coalesce(v_repl_entry ->> 'rule', 'NONE');
  if v_repl_rule <> 'NONE' then
    raise exception 'This mattress''s trial policy gives the replacement a new sleep trial (rule %), which is not supported yet - this exchange cannot be committed',
      v_repl_rule;
  end if;

  -- Money (decision 2): the credit LINE is capped at the positive total
  -- so the child price never goes below zero; the remainder of the
  -- credit is refund_owed_cents.
  v_pos_total := coalesce(v_action.replacement_price_cents, 0)
                 + v_locked_fee
                 + coalesce(v_action.other_fees_cents, 0);
  v_credit_line := least(v_credit, v_pos_total);
  v_net := v_pos_total - v_credit;

  -- Child store (decision 7): the caller's active_store_id JWT claim,
  -- validated against the company; fall back to the employee's home store.
  v_active_store := null;
  begin
    v_active_store :=
      (auth.jwt() -> 'user_metadata' ->> 'active_store_id')::uuid;
  exception when others then
    v_active_store := null;
  end;
  select s.id into v_child_store
  from public.stores s
  where s.id = v_active_store
    and s.company_id = v_action.company_id;
  if v_child_store is null then
    select e.home_store_id into v_child_store
    from public.employees e
    where e.id = v_employee;
  end if;
  if v_child_store is null then
    raise exception 'Could not determine a store for the replacement journey';
  end if;

  select p.item_name into v_repl_name
  from public.products p
  where p.id = coalesce(v_action.replacement_variant_id,
                        v_action.replacement_product_id);
  if v_repl_name is null then
    raise exception 'Replacement product not found in this company';
  end if;

  -- Child: default Quoted state; same customer; committer assigned;
  -- exchange kind; parent + action links; fulfillment from the action.
  insert into public.sleep_journeys (
    customer_id,
    store_id,
    assigned_employee_id,
    product_id,
    fulfillment_type,
    parent_journey_id,
    exchange_action_id,
    sale_kind
  ) values (
    v_journey.customer_id,
    v_child_store,
    v_employee,
    coalesce(v_action.replacement_variant_id, v_action.replacement_product_id),
    v_fulfillment,
    v_action.journey_id,
    v_action.id,
    'EXCHANGE'
  ) returning id into v_child;

  -- Flagged lines in the required order. unit_price is cents / 100.0.
  -- EB-2c: exchange_line_role is the stable marker the recompute uses.
  insert into public.journey_line_items (
    journey_id, product_id, item_name, quantity, unit_price,
    trial_ineligible_reason, exchange_action_id, exchange_line_role
  ) values (
    v_child,
    coalesce(v_action.replacement_variant_id, v_action.replacement_product_id),
    v_repl_name,
    greatest(coalesce(v_action.replacement_quantity, 1), 1),
    coalesce(v_action.replacement_price_cents, 0) / 100.0,
    'EXCHANGE_NO_NEW_TRIAL',
    v_action.id,
    'replacement'
  );

  if v_locked_fee > 0 then
    insert into public.journey_line_items (
      journey_id, item_name, quantity, unit_price, exchange_action_id,
      exchange_line_role
    ) values (
      v_child, 'Exchange fee', 1, v_locked_fee / 100.0, v_action.id,
      'exchange_fee');
  end if;

  if coalesce(v_action.other_fees_cents, 0) > 0 then
    insert into public.journey_line_items (
      journey_id, item_name, quantity, unit_price, exchange_action_id,
      exchange_line_role
    ) values (
      v_child, 'Other fees', 1, v_action.other_fees_cents / 100.0,
      v_action.id, 'other_fees');
  end if;

  -- Credit LAST: the negative line lands after the positives so a
  -- zero-or-below net flips the child to Sold here.
  if v_credit_line > 0 then
    insert into public.journey_line_items (
      journey_id, item_name, quantity, unit_price, exchange_action_id,
      exchange_line_role
    ) values (
      v_child,
      'Exchange credit - ' || coalesce(v_item.product_name_snapshot, 'returned mattress'),
      1,
      -v_credit_line / 100.0,
      v_action.id,
      'credit');
  end if;

  -- Now the original item moves to in-progress (re-locks and re-validates
  -- ACTIVE inside).
  perform public.stv_action_set_item_in_progress(v_item.id, 'EXCHANGE');

  -- Consume exceptions: coverage exception first, then the fee
  -- source when it is a different row (169: the coverage exception
  -- can itself carry the fee terms; it is consumed only once).
  if v_applied_id is not null then
    perform public.stv_consume_trial_item_exception(
      v_applied_id, 'exchange', v_action.id, v_employee);
    update public.sleep_trial_exceptions
    set financial_impact_cents = case
      when v_waiver_id = v_applied_id
        then greatest(v_policy_fee - v_locked_fee, 0)
      else 0 end
    where id = v_applied_id;
    v_exc_ids := array_append(v_exc_ids, v_applied_id);
  end if;
  if v_waiver_id is not null
     and v_waiver_id is distinct from v_applied_id then
    perform public.stv_consume_trial_item_exception(
      v_waiver_id, 'exchange', v_action.id, v_employee);
    update public.sleep_trial_exceptions
    set financial_impact_cents = greatest(v_policy_fee - v_locked_fee, 0)
    where id = v_waiver_id;
    v_exc_ids := array_append(v_exc_ids, v_waiver_id);
  end if;

  update public.sleep_trial_actions
  set status = 'COMMITTED',
      locked_evaluation = v_eval,
      locked_fee_cents = v_locked_fee,
      exception_id = coalesce(v_applied_id, v_waiver_id, exception_id),
      original_credit_cents = v_credit,
      exchange_fee_cents = v_locked_fee,
      net_cents = v_net,
      refund_owed_cents = greatest(-v_net, 0),
      commission_basis_cents = v_net,
      child_journey_id = v_child,
      committed_by = v_employee,
      committed_at = now()
  where id = v_action.id;

  perform public.log_audit_event(
    p_company_id := v_action.company_id,
    p_entity_type := 'sleep_trial_action',
    p_entity_id := v_action.id,
    p_event_type := 'EXCHANGE_COMMITTED',
    p_after := jsonb_build_object(
      'locked_evaluation', v_eval,
      'locked_fee_cents', v_locked_fee,
      'exception_ids', to_jsonb(v_exc_ids),
      'child_journey_id', v_child,
      'net_cents', v_net,
      'refund_owed_cents', greatest(-v_net, 0)),
    p_journey_id := v_action.journey_id,
    p_actor_employee_id := v_employee);

  -- Journey Activity on both journeys (correct_trial_start pattern).
  insert into public.journey_interactions (
    journey_id, customer_id, interaction_type, channel, direction,
    topic, summary, created_by_employee_id, source_domain,
    source_record_id, is_internal
  ) values (
    v_action.journey_id, v_journey.customer_id,
    'internal_note', 'internal', 'internal', 'return_exchange',
    'Exchange committed by ' || coalesce(v_employee_name, 'an employee')
      || ': ' || coalesce(v_item.product_name_snapshot, 'original item')
      || ' -> ' || v_repl_name,
    v_employee, 'sleep_trial_action', v_action.id, true
  );
  insert into public.journey_interactions (
    journey_id, customer_id, interaction_type, channel, direction,
    topic, summary, created_by_employee_id, source_domain,
    source_record_id, is_internal
  ) values (
    v_child, v_journey.customer_id,
    'internal_note', 'internal', 'internal', 'return_exchange',
    'Replacement journey created by exchange (original: '
      || coalesce(v_item.product_name_snapshot, 'trial item') || ')',
    v_employee, 'sleep_trial_action', v_action.id, true
  );

  return v_child;
end;
$$;
-- 13. request_trial_item_exception (168 body + route lock)

create or replace function public.request_trial_item_exception(
  p_trial_item_id uuid,
  p_exception_type public.sleep_trial_exception_type,
  p_action text default null,        -- required when p_exception_type = 'FEE_WAIVER'
  p_reason_code_id uuid default null,
  p_reason_note text default null,
  p_requested_terms jsonb default '{}'::jsonb,
  p_customer_circumstances text default null,
  p_notes text default null,
  p_attachments jsonb default '[]'::jsonb,
  p_idempotency_key text default null
)
returns uuid
language plpgsql
security definer
set search_path = public
as $$
declare
  v_item public.sleep_trial_items%rowtype;
  v_reason public.sleep_trial_exception_reasons%rowtype;
  v_employee_id uuid;
  v_today date;
  v_eval jsonb;
  v_res jsonb;
  v_action text;
  v_rule_ref text;
  v_reason_required boolean;
  v_self_auth boolean := false;
  v_valid_days int;
  v_req_nights int;
  v_status public.sleep_trial_exception_status := 'PENDING';
  v_decision public.sleep_trial_exception_decision;
  v_id uuid;
  v_cname text;
  v_event text;
  v_summary text;
  v_lock_msg text;
begin
  -- PROTECTOR_OVERRIDE is not a requestable type here: protector overrides
  -- are a direct, self-authorized write through
  -- override_sleep_trial_protector (072) - a single audited write path.
  -- (Spec 15.4's diagram routes them through this RPC; 072 shipped the
  -- direct path first and it stays.)
  if p_exception_type = 'PROTECTOR_OVERRIDE' then
    raise exception
      'Protector overrides go through override_sleep_trial_protector, not an exception request';
  end if;

  -- Types the evaluator cannot confirm a blocker for yet: a request must
  -- never be self-authorized or queued against an unverifiable blocker.
  if p_exception_type in
     ('INSPECTION_OVERRIDE','REPLACEMENT_TRIAL','NON_ELIGIBLE_ITEM') then
    raise exception 'Not available for this exception type yet';
  end if;

  -- Type -> action. FEE_WAIVER has no fixed action: the caller says which
  -- action's fee is being waived.
  v_action := case p_exception_type
    when 'EARLY_EXCHANGE' then 'EXCHANGE'
    when 'EXPIRED_EXCHANGE' then 'EXCHANGE'
    when 'EXTRA_EXCHANGE' then 'EXCHANGE'
    when 'RETURN_NOT_ALLOWED' then 'RETURN'
    when 'RETURN_APPROVAL' then 'RETURN'
    when 'EXPIRED_RETURN' then 'RETURN'
    when 'RETURN_EXCEPTION' then 'RETURN'
    when 'EXTEND_TRIAL' then 'TRIAL'
    else p_action
  end;

  if p_exception_type = 'FEE_WAIVER' then
    if p_action is null or p_action not in ('EXCHANGE','RETURN') then
      raise exception 'A fee waiver needs an action - EXCHANGE or RETURN';
    end if;
    v_action := p_action;
  elsif p_action is not null and p_action <> v_action then
    raise exception 'action % does not match exception type %',
      p_action, p_exception_type;
  end if;

  select * into v_item from public.sleep_trial_items where id = p_trial_item_id;
  if not found then
    raise exception 'Sleep trial item not found';
  end if;
  if not public.is_journey_visible(v_item.journey_id) then
    raise exception 'Not authorized for this journey';
  end if;

  -- m204: on a closed route the order is locked for every role.
  v_lock_msg := public.journey_route_lock_message(v_item.journey_id);
  if v_lock_msg is not null then
    raise exception '%', v_lock_msg;
  end if;
  if v_item.status in ('CLOSED','VOIDED') then
    raise exception 'This trial item is already closed';
  end if;

  if not public.has_permission('sleep_trial.request_exceptions') then
    raise exception 'You do not have permission to request exceptions';
  end if;

  select e.id into v_employee_id
  from public.employees e
  where e.auth_user_id = auth.uid()
    and e.is_active;
  if v_employee_id is null then
    raise exception 'Employee record not found';
  end if;

  -- Idempotent retry (060 pattern): a replayed key returns the row it made.
  if p_idempotency_key is not null then
    select e.id into v_id
    from public.sleep_trial_exceptions e
    where e.idempotency_key = p_idempotency_key;
    if v_id is not null then
      return v_id;
    end if;
  end if;

  select public.business_today(sj.store_id) into v_today
  from public.sleep_journeys sj where sj.id = v_item.journey_id;
  v_today := coalesce(v_today, (now() at time zone 'UTC')::date);

  -- Re-evaluate first (Section 15.4): the request is only meaningful while
  -- the blocker it addresses is still the system's answer.
  v_eval := public.stv_eval_one(v_item.id, v_today);

  if p_exception_type = 'EXTEND_TRIAL' then
    -- No evaluator blocker corresponds to an extension; the bound terms
    -- and item status are the gate.
    if v_item.status <> 'ACTIVE' then
      raise exception 'Extensions can only be requested on an active trial';
    end if;
    if not coalesce(
      (v_item.resolved_terms #>> '{trial,extensions_allowed}')::boolean,
      false) then
      raise exception 'This item''s policy does not allow trial extensions';
    end if;
    v_req_nights := coalesce(
      (p_requested_terms ->> 'extension_nights')::int, 0);
    if v_req_nights <= 0 then
      raise exception 'requested_terms.extension_nights is required';
    end if;
    if v_req_nights > coalesce(
      (v_item.resolved_terms #>> '{trial,max_extension_nights}')::int, 0) then
      raise exception 'Requested extension exceeds the policy maximum';
    end if;
    v_rule_ref := 'trial.extensions';
  elsif p_exception_type = 'FEE_WAIVER' then
    -- A waiver modifies a fee; it unblocks nothing, so "eligible" is the
    -- normal state here. The gate is that a fee actually exists to waive.
    if not coalesce(
      (v_item.resolved_terms #>> '{fees,waiver_allowed}')::boolean,
      true) then
      raise exception 'This item''s policy does not allow fee waivers';
    end if;
    v_res := v_eval -> 'actions' -> v_action;
    if coalesce((v_res #>> '{fee,amount_cents}')::int, 0) <= 0 then
      raise exception 'There is no fee to waive for this action';
    end if;
    v_rule_ref := v_res #>> '{fee,schedule_key}';
  else
    v_res := v_eval -> 'actions' -> v_action;
    if v_res ->> 'status' = 'ELIGIBLE' then
      raise exception 'Customer is now eligible - no exception needed';
    end if;
    -- The evaluator names which exception type the current blocker takes;
    -- anything else is rejected (employees never pick from a list - 15.1).
    if v_res ->> 'exception_type' is distinct from p_exception_type::text
       or not coalesce((v_res ->> 'exception_available')::boolean, false) then
      raise exception '%', coalesce(
        v_res ->> 'explanation',
        'This exception type is not available for the current blocker');
    end if;
    v_rule_ref := v_res ->> 'reason_code';
  end if;

  -- Friendly pre-check; the unique partial index is the real guard, and
  -- the insert below converts a lost race into the same clean error.
  if exists (
    select 1 from public.sleep_trial_exceptions e
    where e.trial_item_id = v_item.id
      and e.exception_type = p_exception_type
      and e.status = 'PENDING') then
    raise exception
      'An exception request of this type is already pending for this item';
  end if;

  -- Reason validation against the bound policy's exceptions.* terms.
  if p_attachments is not null
     and jsonb_typeof(p_attachments) <> 'array' then
    raise exception 'attachments must be a jsonb array of file refs';
  end if;
  if jsonb_array_length(coalesce(p_attachments, '[]'::jsonb)) > 0
     and not coalesce(
       (v_item.resolved_terms #>> '{exceptions,attachments_allowed}')::boolean,
       true) then
    raise exception 'This item''s policy does not allow exception attachments';
  end if;

  if p_reason_code_id is not null then
    select * into v_reason
    from public.sleep_trial_exception_reasons r
    where r.id = p_reason_code_id
      and r.company_id = v_item.company_id
      and r.is_active;
    if v_reason.id is null then
      raise exception 'Unknown or inactive reason code';
    end if;
    if v_reason.requires_note
       and (p_reason_note is null or btrim(p_reason_note) = '') then
      raise exception 'A note is required for reason "%"', v_reason.label;
    end if;
  end if;
  v_reason_required := coalesce(
    (v_item.resolved_terms #>> '{exceptions,reason_required}')::boolean,
    true);
  if v_reason_required and p_reason_code_id is null then
    raise exception 'A reason code is required';
  end if;

  -- Self-authorization (Section 15.4, D10): both permissions required.
  -- One record, no pending queue - status APPROVED, decision
  -- SELF_AUTHORIZED.
  -- 168: RETURN_EXCEPTION self-approval needs approve_return_exceptions
  -- (not approve_exceptions); every other type is unchanged.
  v_self_auth := case when p_exception_type::text = 'RETURN_EXCEPTION'
       then public.has_permission('sleep_trial.approve_return_exceptions')
       else public.has_permission('sleep_trial.approve_exceptions') end
             and public.has_permission('sleep_trial.approve_own_exceptions');
  if v_self_auth then
    if coalesce(
         (v_item.resolved_terms #>> '{exceptions,self_approval_note_required}')::boolean,
         true)
       and (p_reason_note is null or btrim(p_reason_note) = '') then
      raise exception 'Self-authorized exceptions require a written note';
    end if;
    v_status := 'APPROVED';
    v_decision := 'SELF_AUTHORIZED';
  end if;

  v_valid_days := coalesce(
    (v_item.resolved_terms #>> '{exceptions,approval_valid_days}')::int, 14);

  begin
    insert into public.sleep_trial_exceptions (
      company_id, journey_id, trial_item_id,
      exception_type, action, original_evaluation,
      policy_version_id, rule_reference,
      requested_terms, reason_code_id, reason_note,
      customer_circumstances, notes, attachments,
      requester_employee_id, requested_at,
      status, decision, approved_terms,
      approver_employee_id, decided_at, self_authorized,
      valid_until, facts_hash, idempotency_key
    ) values (
      v_item.company_id, v_item.journey_id, v_item.id,
      p_exception_type, v_action, v_eval,
      v_item.policy_version_id, v_rule_ref,
      p_requested_terms, v_reason.id, nullif(btrim(coalesce(p_reason_note,'')), ''),
      p_customer_circumstances, p_notes, coalesce(p_attachments, '[]'::jsonb),
      v_employee_id, now(),
      v_status, v_decision,
      case when v_self_auth then p_requested_terms end,
      case when v_self_auth then v_employee_id end,
      case when v_self_auth then now() end,
      v_self_auth,
      case when v_self_auth
           then now() + make_interval(days => v_valid_days) end,
      case when v_self_auth then
        -- Section 15.7: the approval covers exactly these facts. (The
        -- "limit to this replacement" binding is set by the approver at
        -- decision time, which is Phase 3 - it can only apply to
        -- non-self-authorized flows anyway.)
        public.stv_sha256(
          v_item.id::text || '|' || v_action || '|'
          || coalesce(p_requested_terms::text, '{}') || '|'
          || coalesce(v_item.fee_basis_cents::text, ''))
      end,
      p_idempotency_key
    )
    returning id into v_id;
  exception
    when unique_violation then
      get stacked diagnostics v_cname = constraint_name;
      if v_cname = 'idx_sleep_trial_exceptions_pending' then
        raise exception
          'An exception request of this type is already pending for this item';
      elsif v_cname = 'idx_sleep_trial_exceptions_idempotency' then
        -- Retry raced the first write; return the row that won.
        select e.id into v_id
        from public.sleep_trial_exceptions e
        where e.idempotency_key = p_idempotency_key;
        return v_id;
      end if;
      raise;
  end;

  -- Audit + Journey Activity line (Section 15.8 pattern).
  v_event := case when v_self_auth
    then 'SLEEP_TRIAL_EXCEPTION_SELF_AUTHORIZED'
    else 'SLEEP_TRIAL_EXCEPTION_REQUESTED' end;

  perform public.log_audit_event(
    p_company_id := v_item.company_id,
    p_entity_type := 'sleep_trial_exception',
    p_entity_id := v_id,
    p_event_type := v_event,
    p_after := jsonb_build_object(
      'exception_type', p_exception_type,
      'action', v_action,
      'status', v_status,
      'decision', v_decision,
      'reason_code_id', v_reason.id,
      'reason', v_reason.label,
      'requested_terms', p_requested_terms),
    p_journey_id := v_item.journey_id,
    p_actor_employee_id := v_employee_id
  );

  v_summary := p_exception_type::text || ' exception '
    || case when v_self_auth then 'self-authorized' else 'requested' end
    || ' for ' || coalesce(v_item.product_name_snapshot, 'this mattress')
    || '. Reason: '
    || coalesce(v_reason.label, '(no reason code)')
    || coalesce(' - ' || nullif(btrim(p_reason_note), ''), '');

  insert into public.journey_interactions (
    journey_id, customer_id, interaction_type, channel, direction,
    topic, summary, created_by_employee_id, source_domain, source_record_id,
    is_internal
  )
  select v_item.journey_id, sj.customer_id,
    'customer_request', 'internal', 'internal', 'return_exchange',
    v_summary, v_employee_id, 'sleep_trial_exception', v_id, true
  from public.sleep_journeys sj
  where sj.id = v_item.journey_id;

  return v_id;
end;
$$;
-- 14. request_concern_exchange (070 body + route lock)

create or replace function public.request_concern_exchange(p_concern_id uuid)
returns uuid
language plpgsql
security definer
set search_path = public
as $$
declare
  v_concern public.sleep_concerns%rowtype;
  v_employee_id uuid;
  v_item_id uuid;
  v_eval jsonb;
  v_x jsonb;
  v_lock_msg text;
begin
  select * into v_concern from public.sleep_concerns where id = p_concern_id;
  if v_concern.id is null then
    raise exception 'Concern not found';
  end if;
  if not public.is_journey_visible(v_concern.journey_id) then
    raise exception 'Not authorized for this journey';
  end if;

  -- m204: on a closed route the order is locked for every role.
  v_lock_msg := public.journey_route_lock_message(v_concern.journey_id);
  if v_lock_msg is not null then
    raise exception '%', v_lock_msg;
  end if;

  select id into v_employee_id
  from public.employees where auth_user_id = auth.uid();
  if v_employee_id is null then
    raise exception 'Employee record not found';
  end if;

  -- The concern's linked item, else the journey's earliest-started live item.
  v_item_id := v_concern.trial_item_id;
  if v_item_id is null then
    select i.id into v_item_id
    from public.sleep_trial_items i
    where i.journey_id = v_concern.journey_id
      and i.status not in ('CLOSED','VOIDED')
    order by i.started_on asc nulls last, i.unit_index asc
    limit 1;
  end if;
  if v_item_id is null then
    raise exception 'This order has no sleep trial item to exchange';
  end if;

  v_eval := public.stv_eval_one(v_item_id, null);
  v_x := v_eval #> '{actions,EXCHANGE}';
  if coalesce(v_x ->> 'status', 'UNKNOWN') <> 'ELIGIBLE' then
    raise exception '%', coalesce(
      v_x ->> 'explanation',
      'This trial is not eligible for exchange.');
  end if;

  -- Atomic: the terminal-status predicate is re-checked under the row
  -- lock, so a concurrent exchange request can't double-write.
  update public.sleep_concerns
  set status = 'exchange_requested', updated_at = now()
  where id = p_concern_id
    and status not in ('resolved','exchange_requested');

  if not found then
    raise exception 'Concern is already %', v_concern.status;
  end if;

  perform public.append_sleep_concern_entry(
    p_concern_id, v_concern.journey_id, v_concern.customer_id, v_employee_id,
    'status_change',
    'Customer wants an exchange — exchange requested.',
    null, null, null, null, null, null, null, 'internal'
  );

  return p_concern_id;
end;
$$;
-- 15. complete_sleep_trial_action (162 body + bypass arm — allowed)

create or replace function public.complete_sleep_trial_action(p_action_id uuid)
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  v_action public.sleep_trial_actions%rowtype;
  v_journey public.sleep_journeys%rowtype;
  v_child public.sleep_journeys%rowtype;
  v_employee uuid;
  v_employee_name text;
begin
  select * into v_action
  from public.sleep_trial_actions
  where id = p_action_id
  for update;
  if not found then
    raise exception 'Sleep trial action not found';
  end if;
  if not public.is_journey_visible(v_action.journey_id) then
    raise exception 'Not authorized for this journey';
  end if;

  if not public.has_permission('sleep_trial.complete_exchange') then
    raise exception 'Missing permission: sleep_trial.complete_exchange';
  end if;
  select e.id, e.name into v_employee, v_employee_name
  from public.employees e
  where e.auth_user_id = auth.uid()
    and e.is_active;
  if v_employee is null then
    raise exception 'Employee record not found';
  end if;

  -- m204: this is an allowed action on a locked order. Arm the
  -- transaction-local bypass so system bookkeeping (trial metadata
  -- stamps, exchange bookkeeping, event writes inside this call)
  -- passes the route-lock guards. Transaction-local only: a browser
  -- client has no way to set it.
  perform set_config('pillowtop.route_lock_write', 'on', true);

  if v_action.status <> 'COMMITTED' then
    raise exception 'Only a committed % can be completed (status %)',
      lower(v_action.action), v_action.status;
  end if;

  select * into v_journey
  from public.sleep_journeys
  where id = v_action.journey_id;
  select * into v_child
  from public.sleep_journeys
  where id = v_action.child_journey_id;

  -- Milestones in order; refuse with the first unmet one. A return has
  -- no replacement journey, so only the receive and refund milestones
  -- apply to it.
  if v_action.action = 'EXCHANGE'
     and v_action.replacement_delivered_on is null then
    raise exception 'The replacement has not been delivered yet';
  end if;
  if v_action.original_received_on is null then
    raise exception 'The original mattress has not been received yet';
  end if;
  if v_child.id is not null
     and coalesce(v_child.price, 0) > 0
     and public.total_paid(v_child.id) < v_child.price then
    raise exception 'The replacement still has an unpaid balance';
  end if;
  if coalesce(v_action.refund_owed_cents, 0) > 0
     and v_action.refund_recorded_at is null then
    raise exception 'The owed refund has not been recorded yet';
  end if;

  perform public.stv_action_close_item(v_action.trial_item_id, v_action.action);

  update public.sleep_trial_actions
  set status = 'COMPLETED',
      completed_by = v_employee,
      completed_at = now()
  where id = v_action.id;

  perform public.log_audit_event(
    p_company_id := v_action.company_id,
    p_entity_type := 'sleep_trial_action',
    p_entity_id := v_action.id,
    p_event_type := v_action.action || '_COMPLETED',
    p_after := jsonb_build_object(
      'status', 'COMPLETED',
      'child_journey_id', v_action.child_journey_id),
    p_journey_id := v_action.journey_id,
    p_actor_employee_id := v_employee);

  insert into public.journey_interactions (
    journey_id, customer_id, interaction_type, channel, direction,
    topic, summary, created_by_employee_id, source_domain,
    source_record_id, is_internal
  ) values (
    v_action.journey_id, v_journey.customer_id,
    'internal_note', 'internal', 'internal', 'return_exchange',
    case when v_action.action = 'RETURN'
         then 'Return completed by '
              || coalesce(v_employee_name, 'an employee')
              || ', original closed as RETURNED'
         else 'Exchange completed by '
              || coalesce(v_employee_name, 'an employee')
              || ', original closed as EXCHANGED'
    end,
    v_employee, 'sleep_trial_action', v_action.id, true
  );
  if v_action.child_journey_id is not null then
    insert into public.journey_interactions (
      journey_id, customer_id, interaction_type, channel, direction,
      topic, summary, created_by_employee_id, source_domain,
      source_record_id, is_internal
    ) values (
      v_action.child_journey_id, v_journey.customer_id,
      'internal_note', 'internal', 'internal', 'return_exchange',
      'Exchange completed - this replacement fulfilled it',
      v_employee, 'sleep_trial_action', v_action.id, true
    );
  end if;

  -- 092 close-out: the item just closed as EXCHANGED or RETURNED. When no
  -- live trial item remains on the original journey, its sleep trial is
  -- over: write the same trial_completed event the automatic timer
  -- inserts (empty event_data, triggered_by 'system'; automation.ts:44-50)
  -- and let derive_journey_state take the journey to Completed. Other
  -- live items (multi-mattress orders) leave the journey alone, as does
  -- any state where trial_completed wouldn't apply. Best-effort: this
  -- step can warn in the log but must never undo a completed action.
  begin
    if not exists (
      select 1
      from public.sleep_trial_items sti
      where sti.journey_id = v_action.journey_id
        and sti.status in
          ('ACTIVE','EXCHANGE_IN_PROGRESS','RETURN_IN_PROGRESS')
    ) and exists (
      select 1
      from public.sleep_journeys sj
      where sj.id = v_action.journey_id
        and sj.current_state = 'Sleep Trial'
        and sj.cancelled_at is null
    ) then
      insert into public.journey_events (
        journey_id, event_type, event_data, triggered_by
      ) values (
        v_action.journey_id, 'trial_completed', '{}'::jsonb, 'system'
      );

      insert into public.journey_interactions (
        journey_id, customer_id, interaction_type, channel, direction,
        topic, summary, created_by_employee_id, source_domain,
        source_record_id, is_internal
      ) values (
        v_action.journey_id, v_journey.customer_id,
        'internal_note', 'internal', 'internal', 'return_exchange',
        case when v_action.action = 'RETURN'
             then 'Sleep trial completed: the return was completed'
             else 'Sleep trial completed: the exchange was completed'
        end,
        v_employee, 'sleep_trial_action', v_action.id, true
      );
    end if;
  exception
    when others then
      raise warning
        'complete_sleep_trial_action: trial_completed close-out skipped: %',
        sqlerrm;
  end;
end;
$$;
-- 16. cancel_sleep_trial_action (162 body + bypass arm — allowed)

create or replace function public.cancel_sleep_trial_action(
  p_action_id uuid,
  p_reason text
)
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  v_action public.sleep_trial_actions%rowtype;
  v_journey public.sleep_journeys%rowtype;
  v_employee uuid;
  v_employee_name text;
  v_noun text;
  v_perm text;
begin
  select * into v_action
  from public.sleep_trial_actions
  where id = p_action_id
  for update;
  if not found then
    raise exception 'Sleep trial action not found';
  end if;
  if not public.is_journey_visible(v_action.journey_id) then
    raise exception 'Not authorized for this journey';
  end if;

  select e.id, e.name into v_employee, v_employee_name
  from public.employees e
  where e.auth_user_id = auth.uid()
    and e.is_active;
  if v_employee is null then
    raise exception 'Employee record not found';
  end if;

  -- m204: this is an allowed action on a locked order. Arm the
  -- transaction-local bypass so system bookkeeping (trial metadata
  -- stamps, exchange bookkeeping, event writes inside this call)
  -- passes the route-lock guards. Transaction-local only: a browser
  -- client has no way to set it.
  perform set_config('pillowtop.route_lock_write', 'on', true);

  v_noun := lower(v_action.action);
  v_perm := case when v_action.action = 'RETURN'
                 then 'sleep_trial.start_return'
                 else 'sleep_trial.start_exchange' end;
  if not public.has_permission(v_perm) then
    raise exception 'Missing permission: %', v_perm;
  end if;

  if v_action.status <> 'COMMITTED' then
    raise exception 'Only a committed % can be cancelled (status %)',
      v_noun, v_action.status;
  end if;

  if nullif(btrim(coalesce(p_reason, '')), '') is null then
    raise exception 'A reason is required to cancel a %', v_noun;
  end if;
  if v_action.original_received_on is not null then
    raise exception 'The original mattress was already received - this % cannot be cancelled',
      v_noun;
  end if;
  if v_action.refund_recorded_at is not null then
    raise exception 'A refund was already recorded on this % - it cannot be cancelled',
      v_noun;
  end if;
  if exists (
    select 1 from public.sleep_journeys sj
    where sj.id = v_action.child_journey_id
      and sj.delivered_at is not null) then
    raise exception 'The replacement was already delivered - this % cannot be cancelled',
      v_noun;
  end if;
  if coalesce(public.total_paid(v_action.child_journey_id), 0) > 0 then
    raise exception 'The replacement has a payment on record - resolve it before cancelling the %',
      v_noun;
  end if;

  select * into v_journey
  from public.sleep_journeys
  where id = v_action.journey_id;

  -- Let the BEFORE INSERT guard pass for this action only, then cancel
  -- the child through the standard event (state, follow-ups, written
  -- sale and inventory hooks all hang off journey_cancelled).
  perform set_config('pillowtop.exchange_cancel', v_action.id::text, true);
  if v_action.child_journey_id is not null then
    insert into public.journey_events (
      journey_id, event_type, event_data, triggered_by
    ) values (
      v_action.child_journey_id,
      'journey_cancelled',
      jsonb_build_object(
        'reason', coalesce(nullif(btrim(p_reason), ''), 'Exchange cancelled')),
      auth.uid()::text
    );
  end if;

  perform public.stv_action_reopen_item(v_action.trial_item_id);

  update public.sleep_trial_actions
  set status = 'CANCELLED',
      cancelled_by = v_employee,
      cancelled_at = now(),
      cancel_reason = nullif(btrim(p_reason), '')
  where id = v_action.id;

  perform public.log_audit_event(
    p_company_id := v_action.company_id,
    p_entity_type := 'sleep_trial_action',
    p_entity_id := v_action.id,
    p_event_type := v_action.action || '_CANCELLED',
    p_after := jsonb_build_object(
      'status', 'CANCELLED',
      'reason', nullif(btrim(p_reason), ''),
      'child_journey_id', v_action.child_journey_id),
    p_journey_id := v_action.journey_id,
    p_actor_employee_id := v_employee);

  insert into public.journey_interactions (
    journey_id, customer_id, interaction_type, channel, direction,
    topic, summary, created_by_employee_id, source_domain,
    source_record_id, is_internal
  ) values (
    v_action.journey_id, v_journey.customer_id,
    'internal_note', 'internal', 'internal', 'return_exchange',
    initcap(v_noun) || ' cancelled by ' || coalesce(v_employee_name, 'an employee')
      || coalesce(' - ' || nullif(btrim(p_reason), ''), ''),
    v_employee, 'sleep_trial_action', v_action.id, true
  );
  if v_action.child_journey_id is not null then
    insert into public.journey_interactions (
      journey_id, customer_id, interaction_type, channel, direction,
      topic, summary, created_by_employee_id, source_domain,
      source_record_id, is_internal
    ) values (
      v_action.child_journey_id, v_journey.customer_id,
      'internal_note', 'internal', 'internal', 'return_exchange',
      'Replacement journey cancelled with the exchange',
      v_employee, 'sleep_trial_action', v_action.id, true
    );
  end if;
end;
$$;
-- 17. record_journey_fulfillment (166 body + bypass arm — allowed)

create or replace function public.record_journey_fulfillment(
  p_journey_id   uuid,
  p_lines        jsonb,
  p_completed_on date default null,
  p_reason       text default null
)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_emp        public.employees%rowtype;
  v_j          public.sleep_journeys%rowtype;
  v_company    uuid;
  v_tz         text;
  v_today      date;
  v_date       date;
  v_created    date;
  v_method     text;
  v_backdated  boolean;
  v_reason     text := nullif(btrim(coalesce(p_reason, '')), '');
  v_prev_date  date;
  v_state      public.journey_state;
  v_active     uuid;
  v_locs       uuid[];
  v_loc_names  text;
  v_fulfillment_id uuid;
  v_is_closing boolean;
  v_location   uuid;
  v_sel        record;
  v_line       record;
  v_unit       int;
  v_sti        uuid;
  v_req        record;
  v_units_json jsonb := '[]'::jsonb;
  v_units_taken int := 0;
  v_existing_units int;
  v_total_qty  int;
  v_stop_id    uuid;
  v_stop_company uuid;
  v_stop_date  date;
  v_emp_name   text;
  v_remaining  int;
begin
  if auth.uid() is null then
    raise exception 'Not signed in.';
  end if;

  select * into v_emp
  from public.employees e
  where e.auth_user_id = auth.uid() and e.is_active;
  if not found then
    raise exception 'Not signed in as an active employee.';
  end if;

  if not public.is_journey_visible(p_journey_id) then
    raise exception 'Order not found.';
  end if;

  -- m204: this is an allowed action on a locked order. Arm the
  -- transaction-local bypass so system bookkeeping (trial metadata
  -- stamps, exchange bookkeeping, event writes inside this call)
  -- passes the route-lock guards. Transaction-local only: a browser
  -- client has no way to set it.
  perform set_config('pillowtop.route_lock_write', 'on', true);

  -- Lock the order so two people clicking at once cannot double-fulfill.
  select * into v_j
  from public.sleep_journeys
  where id = p_journey_id
  for update;
  if not found then
    raise exception 'Order not found.';
  end if;

  if v_j.cancelled_at is not null then
    raise exception 'This order is cancelled.';
  end if;

  if v_j.delivered_at is not null or exists (
    select 1 from public.journey_events e
    where e.journey_id = p_journey_id and e.event_type = 'delivery_completed'
  ) then
    v_prev_date := v_j.delivered_at;
    raise exception 'This order is already marked % on %.',
      case when v_j.fulfillment_type = 'pickup' then 'picked up' else 'delivered' end,
      coalesce(to_char(v_prev_date, 'Mon DD, YYYY'), 'an earlier date');
  end if;

  -- ---------------- selection validation ----------------
  if p_lines is null
     or jsonb_typeof(p_lines) <> 'array'
     or jsonb_array_length(p_lines) = 0 then
    raise exception 'Choose at least one item.';
  end if;

  create temporary table if not exists tmp_fulfill_sel (
    line_item_id uuid primary key,
    quantity int not null
  ) on commit drop;
  delete from tmp_fulfill_sel where true;

  insert into tmp_fulfill_sel (line_item_id, quantity)
  select (x->>'line_item_id')::uuid,
         (x->>'quantity')::int
  from jsonb_array_elements(p_lines) x;

  if (select count(*) from tmp_fulfill_sel)
     <> jsonb_array_length(p_lines) then
    raise exception 'Each item can be selected only once.';
  end if;

  if exists (select 1 from tmp_fulfill_sel where quantity < 1) then
    raise exception 'Choose at least one item.';
  end if;

  if exists (
    select 1 from tmp_fulfill_sel s
    where not exists (
      select 1 from public.journey_line_items li
      where li.id = s.line_item_id and li.journey_id = p_journey_id
    )
  ) then
    raise exception 'That item is not on this order.';
  end if;

  -- Remaining units per selected line.
  for v_sel in
    select s.line_item_id, s.quantity, li.quantity as line_qty
    from tmp_fulfill_sel s
    join public.journey_line_items li on li.id = s.line_item_id
  loop
    select count(*) into v_remaining
    from public.journey_fulfillment_units jfu
    where jfu.line_item_id = v_sel.line_item_id;
    v_remaining := v_sel.line_qty - v_remaining;
    if v_sel.quantity > v_remaining then
      raise exception 'More units were chosen than remain on this item.';
    end if;
  end loop;

  -- One method per call.
  select case
           when coalesce(li.fulfillment_type_override::text, v_j.fulfillment_type::text) = 'pickup'
             then 'pickup' else 'delivery'
         end
    into v_method
  from public.journey_line_items li
  where li.id = (select line_item_id from tmp_fulfill_sel limit 1);

  if exists (
    select 1
    from tmp_fulfill_sel s
    join public.journey_line_items li on li.id = s.line_item_id
    where (case
             when coalesce(li.fulfillment_type_override::text, v_j.fulfillment_type::text) = 'pickup'
               then 'pickup' else 'delivery'
           end) <> v_method
  ) then
    raise exception 'Pickup items and delivery items are handled separately.';
  end if;

  -- ---------------- permission and state rules ----------------
  if v_method = 'pickup' then
    if not public.has_permission('orders.mark_fulfilled') then
      raise exception 'You do not have permission to mark orders picked up.';
    end if;
  else
    if not public.can_finalize_delivery() then
      raise exception 'Deliveries are finalized by the warehouse team, an admin or an owner. You do not have permission to mark this delivered.';
    end if;
  end if;

  if v_method = 'pickup' then
    if v_j.current_state not in ('Sold', 'Ready to Schedule', 'Scheduled', 'Waiting for Inventory') then
      raise exception 'This order is not ready for pickup yet (it is %).', v_j.current_state;
    end if;

    -- Location rule, scoped to the lines being taken: the selected items
    -- must be leaving the location the person is working in today.
    if not public.has_permission('orders.pickup_any_location') then
      begin
        v_active := nullif(auth.jwt() -> 'user_metadata' ->> 'active_store_id', '')::uuid;
      exception when others then
        v_active := null;
      end;
      v_active := coalesce(v_active, v_emp.home_store_id);

      select array_agg(distinct loc) into v_locs
      from (
        select coalesce(li.pickup_location_id, v_j.store_id) as loc
        from tmp_fulfill_sel s
        join public.journey_line_items li on li.id = s.line_item_id
      ) q;

      if v_locs is null or exists (
        select 1 from unnest(v_locs) l where l is distinct from v_active
      ) then
        select string_agg(s.name, ' and ' order by s.name) into v_loc_names
        from public.stores s where s.id = any (coalesce(v_locs, array[v_j.store_id]));
        raise exception 'This order is picked up at %. Log in to that location to mark it picked up.',
          coalesce(v_loc_names, 'another location');
      end if;
    end if;
  else
    if v_j.current_state <> 'Scheduled' then
      raise exception 'Book a delivery before marking this order delivered (it is %).', v_j.current_state;
    end if;

    -- A delivery hands over all remaining delivery items together.
    if exists (
      select 1
      from public.journey_line_items li
      where li.journey_id = p_journey_id
        and coalesce(li.fulfillment_type_override::text, v_j.fulfillment_type::text) <> 'pickup'
        and li.quantity > (
          select count(*) from public.journey_fulfillment_units jfu
          where jfu.line_item_id = li.id
        )
        and not exists (
          select 1 from tmp_fulfill_sel s
          where s.line_item_id = li.id
            and s.quantity = li.quantity - (
              select count(*) from public.journey_fulfillment_units jfu2
              where jfu2.line_item_id = li.id
            )
        )
    ) then
      raise exception 'A delivery hands over all remaining delivery items together.';
    end if;
  end if;

  -- ---------------- date rules ----------------
  select coalesce(nullif(s.timezone, ''), 'America/Phoenix') into v_tz
  from public.stores s where s.id = v_j.store_id;

  v_today := (now() at time zone v_tz)::date;
  v_date  := coalesce(p_completed_on, v_today);

  if v_date > v_today then
    raise exception 'The date cannot be in the future.';
  end if;

  v_created := v_j.created_at::date;
  if v_date < v_created - 1 then
    raise exception 'The date cannot be before this order was created.';
  end if;

  v_backdated := v_date < v_today;
  if v_backdated then
    if not public.has_permission('orders.backdate_fulfillment') then
      raise exception 'Only an owner, admin or manager can record an earlier date. Use today''s date.';
    end if;
    if v_reason is null or length(v_reason) < 3 then
      raise exception 'Enter a reason for the earlier date.';
    end if;
  end if;

  -- ---------------- stock gate, per selected line ----------------
  create temporary table if not exists tmp_fulfill_req (
    line_item_id uuid primary key,
    requirement_id uuid,
    variant_id uuid,
    location_id uuid,
    units int not null
  ) on commit drop;
  delete from tmp_fulfill_req where true;

  for v_line in
    select li.id as line_item_id, li.product_id, li.quantity, li.pickup_location_id,
           li.fulfillment_type_override
    from tmp_fulfill_sel s
    join public.journey_line_items li on li.id = s.line_item_id
  loop
    select r.* into v_req
    from public.journey_inventory_requirements r
    where false;
    if v_line.product_id is not null then
      select r.* into v_req
      from public.journey_inventory_requirements r
      where r.journey_id = p_journey_id
        and r.variant_id = v_line.product_id
        and r.location_id = case
          when coalesce(v_line.fulfillment_type_override, v_j.fulfillment_type) = 'pickup'
            then coalesce(v_line.pickup_location_id, v_j.store_id)
          else coalesce((select assigned_warehouse_id from public.stores where id = v_j.store_id), v_j.store_id)
        end
        and r.status in ('ready', 'pending')
      limit 1;

      -- A line with no live requirement row can still be handed over; its
      -- units are recorded with requirement_id null and no stock movement,
      -- matching pre-existing behavior for unreserved lines.
      if v_req.id is not null
         and (v_req.status = 'pending'
              or (v_req.quantity_reserved - v_req.quantity_fulfilled)
                 < (select quantity from tmp_fulfill_sel where line_item_id = v_line.line_item_id)) then
        raise exception 'Some items on this order are not in stock yet. Receive or transfer the stock before marking it %.',
          case when v_method = 'pickup' then 'picked up' else 'delivered' end;
      end if;
    end if;

    insert into tmp_fulfill_req (line_item_id, requirement_id, variant_id, location_id, units)
    values (
      v_line.line_item_id,
      v_req.id,
      v_line.product_id,
      case when v_req.id is not null then v_req.location_id else null end,
      (select quantity from tmp_fulfill_sel where line_item_id = v_line.line_item_id)
    );
  end loop;

  -- ---------------- closing decision, before any writes ----------------
  select count(*) into v_existing_units
  from public.journey_fulfillment_units jfu
  where jfu.journey_id = p_journey_id;

  select coalesce(sum(quantity), 0) into v_units_taken
  from tmp_fulfill_sel;

  select coalesce(sum(li.quantity), 0) into v_total_qty
  from public.journey_line_items li
  where li.journey_id = p_journey_id;

  v_is_closing := (v_existing_units + v_units_taken) = v_total_qty;

  select company_id into v_company from public.stores where id = v_j.store_id;

  -- Header location: for pickup, the single effective pickup location of
  -- the selected lines (the location rule already forces one location
  -- unless the caller has orders.pickup_any_location); for delivery, the
  -- order's store.
  if v_method = 'pickup' then
    select coalesce(li.pickup_location_id, v_j.store_id) into v_location
    from tmp_fulfill_sel s
    join public.journey_line_items li on li.id = s.line_item_id
    order by coalesce(li.pickup_location_id, v_j.store_id)
    limit 1;
    v_location := coalesce(v_location, v_active, v_j.store_id);
  else
    v_location := v_j.store_id;
  end if;

  v_emp_name := coalesce(
    nullif(btrim(coalesce(v_emp.first_name, '') || ' ' || coalesce(v_emp.last_name, '')), ''),
    v_emp.name);

  insert into public.journey_fulfillments (
    journey_id, company_id, method, location_id, completed_on,
    recorded_by, recorded_by_name, backdated, backdate_reason, is_closing
  ) values (
    p_journey_id, v_company, v_method, v_location, v_date,
    v_emp.id, v_emp_name, v_backdated,
    case when v_backdated then v_reason end,
    v_is_closing
  ) returning id into v_fulfillment_id;

  -- ---------------- units, stock, trials ----------------
  perform pg_advisory_xact_lock(hashtextextended(p_journey_id::text, 7137));

  for v_line in
    select s.line_item_id, s.quantity, li.quantity as line_qty,
           r.requirement_id, r.variant_id, r.location_id
    from tmp_fulfill_sel s
    join public.journey_line_items li on li.id = s.line_item_id
    left join tmp_fulfill_req r on r.line_item_id = s.line_item_id
    order by s.line_item_id
  loop
    for v_unit in
      select g.i
      from generate_series(1, v_line.line_qty) g(i)
      where not exists (
        select 1 from public.journey_fulfillment_units jfu
        where jfu.line_item_id = v_line.line_item_id
          and jfu.unit_index = g.i
      )
      order by g.i
      limit v_line.quantity
    loop
      select sti.id into v_sti
      from public.sleep_trial_items sti
      where sti.line_item_id = v_line.line_item_id
        and sti.unit_index = v_unit
        and sti.status = 'PENDING_FULFILLMENT'
      limit 1;

      insert into public.journey_fulfillment_units (
        fulfillment_id, journey_id, line_item_id, unit_index,
        requirement_id, sleep_trial_item_id
      ) values (
        v_fulfillment_id, p_journey_id, v_line.line_item_id, v_unit,
        v_line.requirement_id, v_sti
      );

      if v_sti is not null then
        perform public.stv_start_trial_item(
          v_sti, v_date,
          case when v_method = 'pickup' then 'PICKUP' else 'DELIVERY' end
        );
      end if;
    end loop;

    v_units_json := v_units_json || jsonb_build_object(
      'line_item_id', v_line.line_item_id,
      'quantity', v_line.quantity);
  end loop;

  -- Stock deduction per requirement row, aggregated over selected lines.
  for v_req in
    select requirement_id, variant_id, location_id, sum(units) as units
    from tmp_fulfill_req
    where requirement_id is not null
    group by requirement_id, variant_id, location_id
    order by variant_id, location_id
  loop
    perform pg_advisory_xact_lock(hashtextextended(v_req.variant_id::text || ':' || v_req.location_id::text || ':Prime', 7137));

    update public.inventory_positions
    set on_hand_quantity = greatest(0, on_hand_quantity - v_req.units),
        committed_quantity = greatest(0, committed_quantity - v_req.units),
        updated_at = now()
    where variant_id = v_req.variant_id and location_id = v_req.location_id
      and disposition = 'Prime' and sublocation_id is null;

    insert into public.stock_ledger_entries (
      variant_id, location_id, disposition, quantity_delta,
      reason, reference_type, actor_id, correlation_id
    ) values (
      v_req.variant_id, v_req.location_id, 'Prime', -v_req.units,
      'sale_delivery', 'sleep_journey', v_emp.id::text, p_journey_id
    );

    update public.journey_inventory_requirements
    set quantity_fulfilled = quantity_fulfilled + v_req.units
    where id = v_req.requirement_id;
  end loop;

  -- ---------------- event ----------------
  perform set_config('pillowtop.fulfillment_write', 'on', true);

  if v_is_closing then
    insert into public.journey_events (
      journey_id, event_type, event_data, triggered_by
    ) values (
      p_journey_id,
      'delivery_completed',
      jsonb_strip_nulls(jsonb_build_object(
        'delivered_at',    to_char(v_date, 'YYYY-MM-DD'),
        'method',          v_method,
        'recorded_by',     v_emp.id,
        'recorded_by_name', v_emp_name,
        'recorded_at',     now(),
        'backdated',       v_backdated,
        'backdate_reason', case when v_backdated then v_reason end
      )),
      auth.uid()::text
    );
  else
    insert into public.journey_events (
      journey_id, event_type, event_data, triggered_by
    ) values (
      p_journey_id,
      'journey_fulfillment_recorded',
      jsonb_strip_nulls(jsonb_build_object(
        'fulfillment_id',  v_fulfillment_id,
        'method',          v_method,
        'completed_on',    to_char(v_date, 'YYYY-MM-DD'),
        'backdated',       v_backdated,
        'backdate_reason', case when v_backdated then v_reason end,
        'recorded_by',     v_emp.id,
        'recorded_by_name', v_emp_name,
        'units',           v_units_json
      )),
      auth.uid()::text
    );

    -- A delivery hands over every remaining delivery line, so the order's
    -- BOOKED stop is done even though the order stays open for other
    -- items. Same write derive_journey_state performs at m129:505-527.
    if v_method = 'delivery' then
      update public.delivery_stops
      set status = 'COMPLETED',
          updated_at = now()
      where journey_id = p_journey_id
        and status = 'BOOKED'
      returning id, company_id, delivery_date into v_stop_id, v_stop_company, v_stop_date;

      if v_stop_id is not null then
        insert into public.delivery_stop_events (
          company_id, stop_id, journey_id, action, to_date, actor_id
        ) values (
          v_stop_company, v_stop_id, p_journey_id, 'COMPLETED',
          v_stop_date, v_emp.id
        );
      end if;
    end if;
  end if;

  perform set_config('pillowtop.fulfillment_write', 'off', true);

  select current_state into v_state
  from public.sleep_journeys where id = p_journey_id;

  return jsonb_build_object(
    'fulfillment_id', v_fulfillment_id,
    'units',          v_units_taken,
    'is_closing',     v_is_closing,
    'method',         v_method,
    'completed_on',   v_date,
    'state',          v_state
  );
end;
$$;

-- ============================================================================
-- Privileges — re-asserted to match each function's source migration.
-- ============================================================================

revoke execute on function public.record_payment_event(
  uuid, jsonb, text, text, text, uuid) from public, anon;
grant execute on function public.record_payment_event(
  uuid, jsonb, text, text, text, uuid) to authenticated;

revoke execute on function public.record_payment_refund(
  uuid, numeric, text, text, text, uuid) from public, anon;
grant execute on function public.record_payment_refund(
  uuid, numeric, text, text, text, uuid) to authenticated;

revoke execute on function public.record_exchange_refund(
  uuid, text, integer, text) from public, anon;
grant execute on function public.record_exchange_refund(
  uuid, text, integer, text) to authenticated;

revoke execute on function public.void_payment_refund(uuid, text)
  from public, anon;
grant execute on function public.void_payment_refund(uuid, text)
  to authenticated;

revoke execute on function public.void_exchange_refund(uuid, text)
  from public, anon;
grant execute on function public.void_exchange_refund(uuid, text)
  to authenticated;

revoke execute on function public.create_exchange_draft(
  uuid, text, uuid, uuid, text, text) from public, anon;
grant execute on function public.create_exchange_draft(
  uuid, text, uuid, uuid, text, text) to authenticated;

revoke execute on function public.update_exchange_draft(
  uuid, uuid, text, integer, integer, integer, text) from public, anon;
grant execute on function public.update_exchange_draft(
  uuid, uuid, text, integer, integer, integer, text) to authenticated;

revoke execute on function public.commit_sleep_trial_action(uuid)
  from public, anon;
grant execute on function public.commit_sleep_trial_action(uuid)
  to authenticated;

revoke execute on function public.request_trial_item_exception(
  uuid, public.sleep_trial_exception_type, text, uuid, text, jsonb,
  text, text, jsonb, text) from public, anon;
grant execute on function public.request_trial_item_exception(
  uuid, public.sleep_trial_exception_type, text, uuid, text, jsonb,
  text, text, jsonb, text) to authenticated;

revoke execute on function public.request_concern_exchange(uuid)
  from public, anon;
grant execute on function public.request_concern_exchange(uuid)
  to authenticated;

revoke execute on function public.complete_sleep_trial_action(uuid)
  from public, anon;
grant execute on function public.complete_sleep_trial_action(uuid)
  to authenticated;

revoke execute on function public.cancel_sleep_trial_action(uuid, text)
  from public, anon;
grant execute on function public.cancel_sleep_trial_action(uuid, text)
  to authenticated;

revoke execute on function public.record_journey_fulfillment(
  uuid, jsonb, date, text) from public, anon;
grant execute on function public.record_journey_fulfillment(
  uuid, jsonb, date, text) to authenticated;

-- ============================================================================
-- Final check row: one boolean per added or replaced function.
-- ============================================================================

select
  has_function_privilege(
    'anon', 'public.journey_is_route_locked(uuid)', 'execute'
  ) as lock_bool_exec_anon,
  has_function_privilege(
    'authenticated', 'public.journey_is_route_locked(uuid)', 'execute'
  ) as lock_bool_exec_auth,
  has_function_privilege(
    'anon', 'public.journey_route_lock_message(uuid)', 'execute'
  ) as lock_msg_exec_anon,
  has_function_privilege(
    'authenticated', 'public.journey_route_lock_message(uuid)', 'execute'
  ) as lock_msg_exec_auth,
  has_function_privilege(
    'anon', 'public.journey_delivery_lock_status(uuid)', 'execute'
  ) as lock_status_exec_anon,
  has_function_privilege(
    'authenticated', 'public.journey_delivery_lock_status(uuid)', 'execute'
  ) as lock_status_exec_auth,
  has_function_privilege(
    'authenticated', 'public.guard_route_lock_line_mutation()', 'execute'
  ) as line_guard_exec_auth,
  has_function_privilege(
    'authenticated', 'public.guard_route_lock_journey_cancel()', 'execute'
  ) as cancel_guard_exec_auth,
  has_function_privilege(
    'authenticated', 'public.record_payment_event(uuid, jsonb, text, text, text, uuid)', 'execute'
  ) as rpe_exec_auth,
  has_function_privilege(
    'authenticated', 'public.record_payment_refund(uuid, numeric, text, text, text, uuid)', 'execute'
  ) as rpr_exec_auth,
  has_function_privilege(
    'authenticated', 'public.record_exchange_refund(uuid, text, integer, text)', 'execute'
  ) as rer_exec_auth,
  has_function_privilege(
    'authenticated', 'public.void_payment_refund(uuid, text)', 'execute'
  ) as vpr_exec_auth,
  has_function_privilege(
    'authenticated', 'public.void_exchange_refund(uuid, text)', 'execute'
  ) as ver_exec_auth,
  has_function_privilege(
    'authenticated', 'public.create_exchange_draft(uuid, text, uuid, uuid, text, text)', 'execute'
  ) as ced_exec_auth,
  has_function_privilege(
    'authenticated', 'public.update_exchange_draft(uuid, uuid, text, integer, integer, integer, text)', 'execute'
  ) as ued_exec_auth,
  has_function_privilege(
    'authenticated', 'public.commit_sleep_trial_action(uuid)', 'execute'
  ) as commit_exec_auth,
  has_function_privilege(
    'authenticated', 'public.request_trial_item_exception(uuid, public.sleep_trial_exception_type, text, uuid, text, jsonb, text, text, jsonb, text)', 'execute'
  ) as rtie_exec_auth,
  has_function_privilege(
    'authenticated', 'public.request_concern_exchange(uuid)', 'execute'
  ) as rce_exec_auth,
  has_function_privilege(
    'authenticated', 'public.complete_sleep_trial_action(uuid)', 'execute'
  ) as complete_exec_auth,
  has_function_privilege(
    'authenticated', 'public.cancel_sleep_trial_action(uuid, text)', 'execute'
  ) as cancel_exec_auth,
  has_function_privilege(
    'authenticated', 'public.record_journey_fulfillment(uuid, jsonb, date, text)', 'execute'
  ) as rjf_exec_auth;
