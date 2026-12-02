-- 196_tax_aware_refunds.sql
--
-- T3b: tax-aware return refunds. Orders now carry tax (195 and earlier):
-- journey.price is the PRE-TAX line sum while journey_amount_due_cents
-- adds snapshot tax and charged delivery fees, so payments received
-- include tax and refund caps computed on price alone cannot return the
-- tax share.
--
--   1. order_tax_refunds: per-refund, per-line, per-jurisdiction ledger
--      of merchandise and tax cents refunded. Written only by
--      record_payment_refund; no client read path.
--   2. return_refund_breakdown(p_action_id): preview of the merchandise
--      and tax shares a linked return refund owes.
--   3. record_payment_refund: linked refunds require merchandise + tax
--      share; the unlinked credit-due math uses the amount due instead
--      of the pre-tax price; held money includes pending tax shares;
--      written sales see the merchandise share only.
--   4. commission_clawback_for_refund: share_bp on merchandise_cents
--      with the old amount as fallback.
--   5. trg_zz_tax_refund_ledger_void: voids ledger rows when a refund
--      event's outcome flips to VOIDED.
--
-- Quantity rule (D1): sleep_trial_items is ONE ROW PER UNIT
-- (line_item_id + unit_index), and a RETURN action targets one unit.
-- order_line_tax.tax_cents is the WHOLE LINE's tax for a jurisdiction,
-- so the proportional share of a refund is
--     tax_cents * merch_refund / line_total_cents
-- where line_total_cents = unit_price * quantity * 100. That is the
-- spec formula - line_tax * merch / item price basis - with the item
-- basis of one unit times the quantity in the denominator, i.e. the
-- line tax split across the line's units. A retained restocking fee
-- keeps its share because refund_owed = credit - fee is the merch
-- refunded. When cumulative merchandise refunded on a line reaches the
-- line total, the refund takes all remaining tax (remainder rule), so
-- lifetime refunded tax never exceeds collected tax.
--
-- Idempotent: all objects use create-if-not-exists / or-replace /
-- drop-trigger-if-exists.

-- ============================================================================
-- 1. order_tax_refunds ledger
-- ============================================================================

create table if not exists public.order_tax_refunds (
  id uuid primary key default gen_random_uuid(),
  company_id uuid not null references public.companies (id) on delete cascade,
  journey_id uuid not null references public.sleep_journeys (id) on delete cascade,
  action_id uuid references public.sleep_trial_actions (id) on delete cascade,
  refund_event_id uuid not null
    references public.journey_events (id) on delete cascade,
  line_item_id uuid
    references public.journey_line_items (id) on delete cascade,
  jurisdiction text,
  charge_type text,
  merch_cents integer not null default 0,
  tax_cents integer not null default 0 check (tax_cents >= 0),
  created_at timestamptz not null default now(),
  voided_at timestamptz,
  voided_reason text
);

comment on table public.order_tax_refunds is
  'Per-refund tax ledger (196): one row per jurisdiction share of a linked '
  'return refund. merch_cents is the refund event''s merchandise share and is '
  'repeated on every row of that event; cumulative merchandise per line is '
  'read as the per-event max, not the row sum. jurisdiction is '
  'order_line_tax.jurisdiction_name; address groups are collapsed onto it. '
  'Voids flip voided_at via trg_zz_tax_refund_ledger_void; rows are never '
  'deleted.';

create index if not exists idx_order_tax_refunds_journey
  on public.order_tax_refunds (journey_id);
create index if not exists idx_order_tax_refunds_event
  on public.order_tax_refunds (refund_event_id);
create index if not exists idx_order_tax_refunds_line_jurisdiction
  on public.order_tax_refunds (line_item_id, jurisdiction)
  where voided_at is null;

alter table public.order_tax_refunds enable row level security;
revoke all on public.order_tax_refunds from anon, public, authenticated;

-- ============================================================================
-- 2. return_refund_breakdown
--    {merch_cents, tax_cents, total_cents,
--     by_jurisdiction: [{jurisdiction, tax_cents}], already_recorded}
--    Authenticated may execute; the caller must be able to see the
--    journey (same is_own_company check journey_tax_view uses).
-- ============================================================================

create or replace function public.return_refund_breakdown(
  p_action_id uuid
)
returns jsonb
language plpgsql
stable
security definer
set search_path = public
as $$
declare
  v_action public.sleep_trial_actions%rowtype;
  v_company uuid;
  v_line_item_id uuid;
  v_line_total integer;
  v_merch integer;
  v_merch_before integer;
  v_tax integer := 0;
  v_refunded integer;
  v_remaining integer;
  v_share integer;
  v_by_jur jsonb := '[]'::jsonb;
  v_jur record;
begin
  select * into v_action
  from public.sleep_trial_actions
  where id = p_action_id;

  if not found then
    raise exception 'Sleep trial action not found';
  end if;

  -- Same-company visibility, the journey_tax_view pattern.
  select s.company_id into v_company
  from public.sleep_journeys j
  join public.stores s on s.id = j.store_id
  where j.id = v_action.journey_id;
  if v_company is null or not public.is_own_company(v_company) then
    raise exception 'journey not found';
  end if;

  -- Already recorded: report the ledger (non-voided rows). Refunds
  -- recorded before this table existed, and exchange refunds which never
  -- write rows, fall back to the stamped refund amount with zero tax.
  if v_action.refund_recorded_at is not null then
    select coalesce(sum(m.merch), 0) into v_merch
    from (
      select refund_event_id, max(merch_cents) as merch
      from public.order_tax_refunds t
      where t.action_id = p_action_id
        and t.voided_at is null
      group by refund_event_id
    ) m;
    select coalesce(sum(t.tax_cents), 0) into v_tax
    from public.order_tax_refunds t
    where t.action_id = p_action_id
      and t.voided_at is null;
    select coalesce(jsonb_agg(jsonb_build_object(
             'jurisdiction', s.jurisdiction,
             'tax_cents', s.tax_cents) order by s.jurisdiction),
           '[]'::jsonb)
      into v_by_jur
    from (
      select t.jurisdiction, sum(t.tax_cents) as tax_cents
      from public.order_tax_refunds t
      where t.action_id = p_action_id
        and t.voided_at is null
      group by t.jurisdiction
    ) s;
    if v_merch = 0 and v_tax = 0 then
      v_merch := coalesce(v_action.refund_amount_cents,
                          v_action.refund_owed_cents, 0);
    end if;
    return jsonb_build_object(
      'merch_cents', v_merch,
      'tax_cents', v_tax,
      'total_cents', v_merch + v_tax,
      'by_jurisdiction', v_by_jur,
      'already_recorded', true);
  end if;

  v_merch := greatest(coalesce(v_action.refund_owed_cents, 0), 0);

  -- Tax share: RETURN actions only (D2 keeps exchanges merchandise-only).
  if v_action.action = 'RETURN' and v_merch > 0 then
    select sti.line_item_id into v_line_item_id
    from public.sleep_trial_items sti
    where sti.id = v_action.trial_item_id;

    if v_line_item_id is not null then
      select greatest(round(li.unit_price * li.quantity * 100)::integer, 0)
        into v_line_total
      from public.journey_line_items li
      where li.id = v_line_item_id;
    end if;

    -- Cumulative merchandise already refunded on the line (non-voided).
    -- Each refund event repeats merch_cents on all of its rows, so the
    -- per-event max is summed, never the raw row sum.
    if v_line_item_id is not null then
      select coalesce(sum(m.merch), 0) into v_merch_before
      from (
        select refund_event_id, max(merch_cents) as merch
        from public.order_tax_refunds t
        where t.line_item_id = v_line_item_id
          and t.voided_at is null
        group by refund_event_id
      ) m;
    end if;

    if v_line_total is not null and v_line_total > 0 then
      for v_jur in
        select olt.jurisdiction_name as jurisdiction,
               sum(olt.tax_cents)::integer as collected
        from public.order_line_tax olt
        where olt.line_item_id = v_line_item_id
        group by olt.jurisdiction_name
        order by olt.jurisdiction_name
      loop
        select coalesce(sum(t.tax_cents), 0) into v_refunded
        from public.order_tax_refunds t
        where t.line_item_id = v_line_item_id
          and t.jurisdiction = v_jur.jurisdiction
          and t.voided_at is null;

        v_remaining := greatest(v_jur.collected - v_refunded, 0);
        if v_remaining <= 0 then
          continue;
        end if;

        if v_merch_before + v_merch >= v_line_total then
          -- Remainder rule: the last merchandise refunded on the line
          -- takes all remaining tax, absorbing rounding drift.
          v_share := v_remaining;
        else
          -- Proportional share, rounded half up, capped at what the
          -- jurisdiction still holds for this line.
          v_share := least(
            round(v_jur.collected::numeric * v_merch / v_line_total)::integer,
            v_remaining);
        end if;

        if v_share > 0 then
          v_tax := v_tax + v_share;
          v_by_jur := v_by_jur || jsonb_build_array(jsonb_build_object(
            'jurisdiction', v_jur.jurisdiction, 'tax_cents', v_share));
        end if;
      end loop;
    end if;
  end if;

  return jsonb_build_object(
    'merch_cents', v_merch,
    'tax_cents', v_tax,
    'total_cents', v_merch + v_tax,
    'by_jurisdiction', v_by_jur,
    'already_recorded', false);
end;
$$;

revoke execute on function public.return_refund_breakdown(uuid)
  from public, anon;
grant execute on function public.return_refund_breakdown(uuid)
  to authenticated;

-- ============================================================================
-- 3. record_payment_refund: latest definition (162:577) with:
--    a. linked refunds require refund_owed_cents + tax share, write the
--       ledger and a REFUND order_tax_event, and carry merchandise_cents
--       and tax_cents on the refund event;
--    b. the unlinked cap computes the effective total on the amount due;
--       held money includes each pending return's tax share;
--    c. the written-sale adjustment is the merchandise share only;
--    d. the per-payment cap is unchanged. Signature and defaults kept.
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
    v_net_cents := round(public.total_paid(v_payment.journey_id) * 100)::int;
    v_effective_cents := greatest(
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
      0);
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
      if v_amount_cents is distinct from v_allowed_cents then
        raise exception 'This refund must be exactly $%, the credit due minus money held for open returns.',
          to_char(v_allowed_cents / 100.0, 'FM999999990.00');
      end if;
    elsif v_amount_cents > v_net_cents - v_held_cents then
      raise exception 'This refund would touch money held for a committed return or exchange. Record that refund from the return card.';
    end if;
  end if;

  -- Cap: refunds recorded against one payment cannot exceed what was paid.
  v_payment_amount := coalesce((v_payment.event_data->>'amount')::numeric, 0);
  select coalesce(sum((je.event_data->>'amount')::numeric), 0)
  into v_already_refunded
  from public.journey_events je
  where je.journey_id = v_payment.journey_id
    and je.event_type = 'payment_refunded'
    and je.outcome = 'SUCCEEDED'
    and je.event_data->>'refunds_payment_id' = p_payment_id::text;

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
  -- sales read merchandise_cents; unlinked refunds are all merchandise.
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
  perform public.reevaluate_journey_balance(v_payment.journey_id, false);
  perform public.evaluate_journey_inventory(v_payment.journey_id);

  return v_new_id;
end;
$$;

revoke execute on function public.record_payment_refund(uuid, numeric, text, text, text, uuid)
  from public, anon;
grant execute on function public.record_payment_refund(uuid, numeric, text, text, text, uuid)
  to authenticated;


-- ============================================================================
-- 4. commission_clawback_for_refund: latest definition (185:419) with
--    v_refund_cents reading merchandise_cents first. Signature kept.
-- ============================================================================

create or replace function public.commission_clawback_for_refund(
  p_refund_event_id uuid
)
returns integer
language plpgsql
security definer
set search_path = public
as $$
declare
  v_ev public.journey_events%rowtype;
  v_action public.sleep_trial_actions%rowtype;
  v_j record;
  v_refund_cents integer;
  v_sale_cents integer;
  v_total_rev bigint;
  v_share_bp integer;
  v_landing record;
  v_flags text[];
  v_orig record;
  v_status text;
  v_written integer := 0;
  v_skipped uuid[] := '{}';
begin
  select * into v_ev
  from public.journey_events
  where id = p_refund_event_id;
  if not found
     or v_ev.event_type <> 'payment_refunded'
     or v_ev.outcome <> 'SUCCEEDED' then
    return 0;
  end if;

  -- 196: claw back on the merchandise share only. Refund events written
  -- after 196 carry merchandise_cents (pre-tax dollars); older events do
  -- not, so the whole amount is used exactly as before.
  v_refund_cents :=
    coalesce((v_ev.event_data ->> 'merchandise_cents')::numeric,
             round((v_ev.event_data ->> 'amount')::numeric * 100))::int;
  if v_refund_cents is null or v_refund_cents <= 0 then
    return 0;
  end if;

  select j.store_id, s.company_id
    into v_j
  from public.sleep_journeys j
  join public.stores s on s.id = j.store_id
  where j.id = v_ev.journey_id;
  if v_j.store_id is null then
    return 0;
  end if;

  -- Linked refund: RETURN claws back the action's returned unit,
  -- EXCHANGE is owned by the action-completion clawback so a cash
  -- refund on the same exchange is never counted twice.
  if v_ev.event_data ? 'action_id' then
    select * into v_action
    from public.sleep_trial_actions
    where id = (v_ev.event_data ->> 'action_id')::uuid;
    if not found or v_action.action = 'EXCHANGE' then
      return 0;
    end if;

    -- Sale price of the returned unit = the revenue the unit's
    -- COMMISSION entries recorded at earn time.
    select max(ce.revenue_cents) into v_sale_cents
    from public.sleep_trial_items sti
    join public.journey_fulfillment_units jfu
      on jfu.journey_id = sti.journey_id
     and (jfu.sleep_trial_item_id = sti.id
          or (jfu.line_item_id = sti.line_item_id
              and jfu.unit_index = sti.unit_index))
    join public.commission_entries ce
      on ce.fulfillment_unit_id = jfu.id
     and ce.kind = 'COMMISSION'
     and ce.reverses_entry_id is null
    where sti.id = v_action.trial_item_id;

    if v_sale_cents is null or v_sale_cents <= 0 then
      return 0;
    end if;
    v_share_bp := least(
      10000,
      round(10000.0 * v_refund_cents / v_sale_cents))::int;
    if v_share_bp <= 0 then
      return 0;
    end if;

    return public.commission_clawback_for_unit(
      v_action.trial_item_id, v_share_bp, p_refund_event_id,
      array['RETURN_CLAWBACK'], 'Return clawback');
  end if;

  -- Unlinked refund: spread across the journey's earning entries by
  -- refund / sale revenue, capped at a full clawback. Sale revenue is
  -- summed per fulfillment unit, not per entry: split-credit units write
  -- one COMMISSION row per payee and each carries the full unit revenue,
  -- so summing the rows would count a split sale twice and claw back too
  -- little. Null-unit rows (none in v1) group by their own id.
  select coalesce(sum(u.rev), 0) into v_total_rev
  from (
    select max(ce.revenue_cents) as rev
    from public.commission_entries ce
    where ce.journey_id = v_ev.journey_id
      and ce.kind = 'COMMISSION'
      and ce.reverses_entry_id is null
    group by coalesce(ce.fulfillment_unit_id, ce.id)
  ) u;

  if v_total_rev <= 0 then
    return 0;
  end if;
  v_share_bp := least(
    10000,
    round(10000.0 * v_refund_cents / v_total_rev))::int;
  if v_share_bp <= 0 then
    return 0;
  end if;

  select * into v_landing
  from public.commission_landing_for(
    v_j.company_id,
    coalesce(public.business_today(v_j.store_id), current_date));
  if v_landing.earned_date is null then
    return 0;
  end if;

  v_flags := array['RETURN_CLAWBACK', 'UNLINKED_REFUND'];
  if v_landing.landed_late then
    v_flags := array_append(v_flags, 'LANDED_IN_LATER_PERIOD'::text);
  end if;

  for v_orig in
    select ce.id
    from public.commission_entries ce
    where ce.journey_id = v_ev.journey_id
      and ce.kind = 'COMMISSION'
      and ce.reverses_entry_id is null
  loop
    v_status := public.commission_write_clawback(
      v_orig.id, v_share_bp, p_refund_event_id, v_flags,
      v_landing.earned_date, v_landing.pay_period_start,
      'Unlinked refund clawback');
    if v_status = 'WRITTEN' then
      v_written := v_written + 1;
    elsif v_status = 'SKIP_NULL_AMOUNT' then
      v_skipped := array_append(v_skipped, v_orig.id);
    end if;
  end loop;

  if array_length(v_skipped, 1) is not null then
    perform public.log_audit_event(
      v_j.company_id,
      'journey_event',
      p_refund_event_id,
      'COMMISSION_CLAWBACK_SKIPPED',
      null,
      jsonb_build_object(
        'source_id', p_refund_event_id,
        'skipped_entry_ids', to_jsonb(v_skipped),
        'reason', 'original entry has no computed amount'),
      null,
      'Clawback skipped: original commission could not be calculated',
      v_ev.journey_id,
      'SYSTEM');
  end if;

  return v_written;
end;
$$;

revoke execute on function public.commission_clawback_for_refund(uuid)
  from public, anon, authenticated;



-- ============================================================================
-- 5. Ledger void trigger. Both refund void paths flip
--    journey_events.outcome to 'VOIDED' (void_payment_refund 164:805 and
--    reopen_sleep_trial_action 164:523); outcome is the real column both
--    update, next to reconciled_at. AFTER UPDATE OF outcome with the same
--    WHEN clause trg_zz_clawback_refund_void uses catches both paths
--    without editing them. The void reason is written to
--    payment_reconciliation_events.notes AFTER the journey_events update,
--    so it is usually not visible yet at trigger time; it is looked up
--    anyway and the ledger falls back to a literal reason.
-- ============================================================================

create or replace function public.trg_tax_refund_ledger_void()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
declare
  v_company_id uuid;
  v_reason text;
  v_rows integer;
begin
  select r.notes into v_reason
  from public.payment_reconciliation_events r
  where r.payment_id = new.id
    and r.new_outcome = 'VOIDED'
  order by r.reconciled_at desc
  limit 1;

  update public.order_tax_refunds t
  set voided_at = now(),
      voided_reason = coalesce(v_reason, 'refund voided')
  where t.refund_event_id = new.id
    and t.voided_at is null;
  get diagnostics v_rows = row_count;

  if v_rows > 0 then
    select s.company_id into v_company_id
    from public.sleep_journeys j
    join public.stores s on s.id = j.store_id
    where j.id = new.journey_id;

    perform public.order_tax_event(
      v_company_id, new.journey_id, 'REFUND_VOIDED',
      jsonb_build_object(
        'refund_event_id', new.id,
        'rows_voided', v_rows,
        'reason', coalesce(v_reason, 'refund voided')),
      null);
  end if;

  return new;
exception when others then
  -- Same contract as trg_clawback_refund_void: a ledger failure warns and
  -- audits but never blocks the void itself.
  raise warning 'tax refund ledger void failed for refund %: %',
    new.id, sqlerrm;

  select s.company_id into v_company_id
  from public.sleep_journeys j
  join public.stores s on s.id = j.store_id
  where j.id = new.journey_id;

  begin
    -- Visible failure marker: REFUND_VOID_FAILED on the tax event log
    -- means the ledger rows were NOT voided and need manual repair.
    insert into public.order_tax_events (
      company_id, journey_id, action, detail, actor_id
    ) values (
      v_company_id, new.journey_id, 'REFUND_VOID_FAILED',
      jsonb_build_object(
        'refund_event_id', new.id,
        'sqlstate', sqlstate,
        'error', sqlerrm),
      null);

    perform public.log_audit_event(
      v_company_id,
      'journey_event',
      new.id,
      'TAX_REFUND_LEDGER_ERROR',
      null,
      jsonb_build_object(
        'event_id', new.id,
        'sqlstate', sqlstate,
        'error', sqlerrm
      ),
      'TAX_REFUND_LEDGER_VOID_FAILED',
      sqlerrm,
      new.journey_id,
      'SYSTEM'
    );
  exception when others then
    raise warning 'tax refund ledger void audit write failed for refund %: %',
      new.id, sqlerrm;
  end;

  return new;
end;
$$;

revoke execute on function public.trg_tax_refund_ledger_void()
  from public, anon, authenticated;

drop trigger if exists trg_zz_tax_refund_ledger_void on public.journey_events;
create trigger trg_zz_tax_refund_ledger_void
  after update of outcome on public.journey_events
  for each row
  when (new.event_type = 'payment_refunded'
        and old.outcome is distinct from 'VOIDED'
        and new.outcome = 'VOIDED')
  execute function public.trg_tax_refund_ledger_void();
