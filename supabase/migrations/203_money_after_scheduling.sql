-- PillowTop POS m203: money after scheduling (slice S1)
--
-- Founder rules:
--   * an order must never be scheduled with a balance due;
--   * payments on a booked (Scheduled) order are allowed while the
--     delivery day is OPEN and must keep the order Scheduled and keep
--     its BOOKED stop;
--   * an edit that raises the balance on a booked order keeps the
--     booking, but closing that delivery day is blocked until the
--     balance is cleared or the order leaves the route.
--
-- What this file does:
--   1. derive_journey_state (from 194:1093-1637): a deposit_received /
--      payment_completed event on a Scheduled journey keeps target =
--      Scheduled, so the stop-release block (unchanged) never fires on
--      a payment. Every other state behaves exactly as before. The
--      m129 v_prev_state capture moved above the payment block; its
--      read happens one statement earlier but sees the same row state.
--   2. record_payment_event (from 194:735-877): on a Scheduled journey
--      the required-deposit floor no longer applies — the deposit rule
--      sizes the FIRST payment of a sale, and a booked order collecting
--      its balance is past it. Every other check (amount > 0, journey
--      visibility, idempotency, unresolved UNKNOWN, approval path)
--      is unchanged.
--   3. evaluate_journey_inventory (from 194:1369-1650): never rewrites
--      current_state for Scheduled / Sleep Trial / Completed journeys.
--      Requirement reconciliation and reservations still run; only the
--      state write and its inventory_* events are skipped.
--   4. book_delivery_stop (from 129:676-839): rejects when the order's
--      balance due (journey_amount_due_cents - total_paid) is positive.
--      reschedule_delivery_stop is deliberately NOT given the check:
--      moving an already-booked stop to another day is the remediation
--      the close message prescribes, not a fresh scheduling.
--   5. close_delivery_day (from 132:564-632): refuses to close a day
--      whose BOOKED stops include a balance-due order; the message
--      lists each order number, its balance, and the fix.
--
-- NOT changed: reevaluate_journey_balance (founder: a Scheduled order
-- stays Scheduled with a balance due — today's behavior already does
-- that because Scheduled is absent from its state list).
--
-- Idempotent: every object is create or replace. Privileges are
-- re-asserted to match each function's source migration.

-- ============================================================================
-- 1. derive_journey_state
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

  -- m129/m203: capture the state BEFORE this event moves it — needed by
  -- the payment branch (a booked order keeps its booking) and by the
  -- stop-release block below.
  select current_state into v_prev_state
  from public.sleep_journeys
  where id = new.journey_id;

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
    -- m203: a payment on a booked order clears money, never the
    -- booking. Full, partial, failed or unknown — the order stays
    -- Scheduled and keeps its BOOKED stop (the release block below
    -- only fires when the target is not Scheduled).
    if v_prev_state = 'Scheduled'::public.journey_state then
      target := 'Scheduled'::public.journey_state;
    end if;
  end if;

  if new.event_type in ('quote_created', 'quote_sent')
    and new.event_data->>'amount' ~ '^[0-9]+(\.[0-9]+)?$'
  then
    new_price := (new.event_data->>'amount')::numeric;
  end if;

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
-- 2. record_payment_event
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
  v_state public.journey_state;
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

-- ============================================================================
-- 3. evaluate_journey_inventory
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

  -- m203: a Scheduled-or-later order's state is never rewritten. A
  -- booked stop must not be silently unscheduled — nor a trial or
  -- completed order dragged back — by an inventory evaluation.
  -- Reservations and requirements above still reconcile; only the
  -- state write and its inventory events are skipped.
  if v_journey.current_state in (
    'Scheduled'::public.journey_state,
    'Sleep Trial'::public.journey_state,
    'Completed'::public.journey_state
  ) then
    return;
  end if;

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

-- ============================================================================
-- 4. book_delivery_stop
-- ============================================================================

create or replace function public.book_delivery_stop(
  p_journey_id uuid,
  p_date date,
  p_override_reason text default null
)
returns uuid
language plpgsql
security definer
set search_path = public
as $$
declare
  v_company_id uuid;
  v_employee_id uuid;
  v_journey record;
  v_earliest jsonb;
  v_earliest_date date;
  v_today date;
  v_inside boolean := false;
  v_reason text := nullif(trim(coalesce(p_override_reason, '')), '');
  v_capacity integer;
  v_booked integer;
  v_due_cents integer;
  v_paid_cents integer;
  v_stop_id uuid;
  v_stop_company uuid;
  v_stop_date date;
begin
  v_company_id := public.delivery_caller_company();
  if v_company_id is null then
    raise exception 'Only active employees can book deliveries.';
  end if;

  select e.id into v_employee_id
  from public.employees e
  where e.auth_user_id = auth.uid() and e.is_active;
  if v_employee_id is null then
    raise exception 'Only active employees can book deliveries.';
  end if;

  select sj.id, sj.current_state::text as current_state,
         sj.fulfillment_type::text as fulfillment_type, sj.store_id,
         sj.cancelled_at, s.company_id
  into v_journey
  from public.sleep_journeys sj
  join public.stores s on s.id = sj.store_id
  where sj.id = p_journey_id;

  if v_journey.id is null or v_journey.company_id <> v_company_id then
    raise exception 'That order is not in your company.';
  end if;
  if v_journey.cancelled_at is not null then
    raise exception 'That order is cancelled.';
  end if;
  if not public.is_journey_visible(p_journey_id) then
    raise exception 'You cannot schedule deliveries for that order.';
  end if;
  if v_journey.fulfillment_type <> 'delivery' then
    raise exception 'Pickup orders don''t go on a delivery truck.';
  end if;

  -- Ready to Schedule, or legacy Scheduled with no active stop.
  if v_journey.current_state = 'Scheduled' then
    if exists (
      select 1 from public.delivery_stops ds
      where ds.journey_id = p_journey_id and ds.status = 'BOOKED'
    ) then
      raise exception 'That order already has a delivery booked. Reschedule it instead.';
    end if;
  elsif v_journey.current_state <> 'Ready to Schedule' then
    raise exception 'That order is not ready to schedule a delivery.';
  end if;

  -- m203: an order is never scheduled with a balance due. Judged in
  -- whole cents by the same amount-due reader the app uses.
  v_due_cents := public.journey_amount_due_cents(p_journey_id);
  v_paid_cents := round(public.total_paid(p_journey_id) * 100)::integer;
  if v_due_cents - v_paid_cents > 0 then
    raise exception 'This order still has a balance due of $%. Collect the balance before scheduling a delivery.',
      to_char((v_due_cents - v_paid_cents) / 100.0, 'FM999,990.00');
  end if;

  -- Defensive: a stray BOOKED stop on a re-bookable order (data drift,
  -- a bug, a manual fix) is released with a log row instead of hitting
  -- the unique index as a raw database error.
  update public.delivery_stops
  set status = 'CANCELLED',
      cancelled_at = now(),
      cancel_reason = 'Released before rebooking',
      updated_at = now()
  where journey_id = p_journey_id
    and status = 'BOOKED'
  returning id, company_id, delivery_date into v_stop_id, v_stop_company, v_stop_date;

  if v_stop_id is not null then
    insert into public.delivery_stop_events (
      company_id, stop_id, journey_id, action, from_date, reason, actor_id
    ) values (
      v_stop_company, v_stop_id, p_journey_id, 'CANCELLED',
      v_stop_date, 'Released before rebooking', v_employee_id
    );
  end if;

  if p_date is null then
    raise exception 'Pick a delivery day.';
  end if;

  v_earliest := public.get_earliest_bookable_date(p_journey_id);
  v_earliest_date := (v_earliest->>'earliest_date')::date;
  v_today := (v_earliest->>'today_local')::date;

  -- Today and the past are NEVER bookable, override or not.
  if p_date <= v_today then
    raise exception 'Deliveries can''t be booked for today or earlier.';
  end if;

  if p_date < v_earliest_date then
    if not public.has_permission('delivery.book_inside_cutoff') then
      raise exception 'Booking before % requires the inside-cutoff permission.',
        to_char(v_earliest_date, 'Dy Mon FMDD');
    end if;
    if v_reason is null then
      raise exception 'Give a reason for booking inside the cutoff window.';
    end if;
    v_inside := true;
  end if;

  -- Lock the day, then check capacity.
  perform pg_advisory_xact_lock(
    hashtextextended(v_company_id::text || ':' || p_date::text, 0)
  );

  v_capacity := public.delivery_day_capacity(v_company_id, p_date);
  select count(*) into v_booked
  from public.delivery_stops ds
  where ds.company_id = v_company_id
    and ds.delivery_date = p_date
    and ds.status in ('BOOKED', 'COMPLETED');

  if v_capacity - v_booked <= 0 then
    raise exception 'That day is fully booked. Ask someone who manages the delivery calendar to add spots.';
  end if;

  insert into public.delivery_stops (
    company_id, store_id, journey_id, delivery_date, status,
    inside_cutoff, override_reason, booked_by
  ) values (
    v_company_id, v_journey.store_id, p_journey_id, p_date, 'BOOKED',
    v_inside, case when v_inside then v_reason else null end, v_employee_id
  ) returning id into v_stop_id;

  insert into public.delivery_stop_events (
    company_id, stop_id, journey_id, action, to_date, reason, "override", actor_id
  ) values (
    v_company_id, v_stop_id, p_journey_id, 'BOOKED', p_date,
    case when v_inside then v_reason else null end, v_inside, v_employee_id
  );

  -- Arm the guard, then write the journey event (trigger verifies the
  -- matching BOOKED stop exists — inserted above, same transaction).
  perform set_config('pillowtop.delivery_event_write', 'on', true);
  insert into public.journey_events (journey_id, event_type, event_data, triggered_by)
  values (
    p_journey_id,
    'delivery_scheduled',
    jsonb_build_object('delivery_date', p_date::text, 'delivery_stop_id', v_stop_id),
    auth.uid()::text
  );

  return v_stop_id;
end;
$$;

-- ============================================================================
-- 5. close_delivery_day
-- ============================================================================

create or replace function public.close_delivery_day(
  p_date date,
  p_expected_version integer
)
returns integer
language plpgsql
security definer
set search_path = public
as $$
declare
  v_company_id uuid;
  v_employee_id uuid;
  v_plan record;
  v_new_version integer;
  v_due_list text;
begin
  v_company_id := public.delivery_caller_company();
  if v_company_id is null then
    raise exception 'Only active employees can manage deliveries.';
  end if;
  if not public.has_permission('delivery.manage_calendar') then
    raise exception 'You do not have permission to manage the delivery calendar.';
  end if;
  perform public.delivery_assert_day_writable(p_date);

  v_employee_id := public.delivery_caller_employee_id();

  perform pg_advisory_xact_lock(
    hashtextextended(v_company_id::text || ':' || p_date::text, 0)
  );

  select * into v_plan
  from public.delivery_day_plans
  where company_id = v_company_id and date = p_date
  for update;

  if coalesce(v_plan.version, 0) <> coalesce(p_expected_version, -1) then
    raise exception 'This day was changed by someone else. Reload and try again.';
  end if;
  if v_plan.status = 'CLOSED' then
    raise exception 'That day is already closed.';
  end if;

  -- m203: a closed route must not carry money still owed. List every
  -- BOOKED stop's order that is short, what it is short by, and the
  -- fix — same raise-as-blocker style as the checks above.
  select string_agg(
           o.journey_number || ' owes $' ||
             to_char(o.balance_cents / 100.0, 'FM999,990.00'),
           '; ' order by o.journey_number)
  into v_due_list
  from (
    select sj.journey_number,
           public.journey_amount_due_cents(sj.id)
             - round(public.total_paid(sj.id) * 100)::integer
             as balance_cents
    from public.delivery_stops ds
    join public.sleep_journeys sj on sj.id = ds.journey_id
    where ds.company_id = v_company_id
      and ds.delivery_date = p_date
      and ds.status = 'BOOKED'
  ) o
  where o.balance_cents > 0;

  if v_due_list is not null then
    raise exception 'Cannot close this delivery day: %. Collect the balance, or take the order off this route (move it to another day or cancel the stop).',
      v_due_list;
  end if;

  insert into public.delivery_day_plans (
    company_id, date, status, version, closed_at, closed_by,
    reviewed_at, updated_at
  )
  values (v_company_id, p_date, 'CLOSED', 1, now(), v_employee_id,
          now(), now())
  on conflict (company_id, date) do update
    set status = 'CLOSED',
        closed_at = now(),
        closed_by = v_employee_id,
        reviewed_at = now(),
        version = public.delivery_day_plans.version + 1,
        updated_at = now();

  insert into public.delivery_route_events (
    company_id, date, action, actor_id
  ) values (
    v_company_id, p_date, 'PLAN_CLOSED', v_employee_id
  );

  v_new_version := coalesce(v_plan.version, 0) + 1;
  return v_new_version;
end;
$$;

-- ============================================================================
-- Privileges — same grants/revokes each function's source migration set.
-- ============================================================================

revoke execute on function public.evaluate_journey_inventory(uuid)
  from authenticated, anon;

revoke execute on function public.book_delivery_stop(uuid, date, text)
  from public, anon;
grant execute on function public.book_delivery_stop(uuid, date, text)
  to authenticated;

revoke execute on function public.reschedule_delivery_stop(uuid, date, text)
  from public, anon;
grant execute on function public.reschedule_delivery_stop(uuid, date, text)
  to authenticated;

revoke execute on function public.close_delivery_day(date, integer)
  from public, anon;
grant execute on function public.close_delivery_day(date, integer)
  to authenticated;

revoke execute on function public.record_payment_event(
  uuid, jsonb, text, text, text, uuid)
  from public, anon;
grant execute on function public.record_payment_event(
  uuid, jsonb, text, text, text, uuid)
  to authenticated;

-- ============================================================================
-- Final check row: one boolean per replaced function for the harness.
-- ============================================================================

select
  has_function_privilege(
    'authenticated', 'public.derive_journey_state()', 'execute'
  ) as derive_exec_auth,
  has_function_privilege(
    'anon', 'public.record_payment_event(uuid, jsonb, text, text, text, uuid)', 'execute'
  ) as rpe_exec_anon,
  has_function_privilege(
    'public', 'public.record_payment_event(uuid, jsonb, text, text, text, uuid)', 'execute'
  ) as rpe_exec_public,
  has_function_privilege(
    'authenticated', 'public.record_payment_event(uuid, jsonb, text, text, text, uuid)', 'execute'
  ) as rpe_exec_auth,
  has_function_privilege(
    'anon', 'public.evaluate_journey_inventory(uuid)', 'execute'
  ) as eval_exec_anon,
  has_function_privilege(
    'authenticated', 'public.evaluate_journey_inventory(uuid)', 'execute'
  ) as eval_exec_auth,
  has_function_privilege(
    'anon', 'public.book_delivery_stop(uuid, date, text)', 'execute'
  ) as book_exec_anon,
  has_function_privilege(
    'authenticated', 'public.book_delivery_stop(uuid, date, text)', 'execute'
  ) as book_exec_auth,
  has_function_privilege(
    'anon', 'public.reschedule_delivery_stop(uuid, date, text)', 'execute'
  ) as resched_exec_anon,
  has_function_privilege(
    'authenticated', 'public.reschedule_delivery_stop(uuid, date, text)', 'execute'
  ) as resched_exec_auth,
  has_function_privilege(
    'anon', 'public.close_delivery_day(date, integer)', 'execute'
  ) as close_exec_anon,
  has_function_privilege(
    'authenticated', 'public.close_delivery_day(date, integer)', 'execute'
  ) as close_exec_auth;
