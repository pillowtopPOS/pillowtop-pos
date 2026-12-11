-- PillowTop POS m205: slice S1b cleanup
--
-- Two independent fixes:
--   1. derive_journey_state (203 body verbatim + one addition): when a
--      SUCCEEDED deposit_received / payment_completed clears the balance
--      on ANY state, every OPEN 'Deposit follow-up: balance due'
--      follow-up is completed. Until now only the Quoted -> Sold path
--      completed follow-ups (it completes all of them); a Scheduled
--      order kept its booking on payment so the collector's reminder
--      outlived the debt. journey_cancelled already completes every
--      open follow-up (unchanged), so the cancelled path needs nothing.
--   2. journey_route_lock_message (204 body reworded): "on a truck for
--      <date>" -> "booked for <date>". Migration 204 is installed; this
--      create or replace carries the new text forward.
--
-- Idempotent: both are create or replace. Privileges re-asserted to
-- match 203 / 204.

-- ============================================================================
-- 1. derive_journey_state (203 body + balance-cleared follow-up cleanup)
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

  -- m205: a payment that clears the balance retires the balance-due
  -- deposit follow-up on ANY state. The Sold branch above completes
  -- every open follow-up; a booked order stays Scheduled after payment,
  -- so it needs its own completion or the nudge outlives the debt.
  -- Only the balance-due note is matched: quote cadence and other
  -- follow-ups are not the collector's reminder.
  if new.event_type in ('deposit_received', 'payment_completed')
     and new.outcome = 'SUCCEEDED'
     and v_paid_cents is not null
     and v_due_cents is not null
     and v_paid_cents >= v_due_cents
  then
    update public.follow_ups
    set completed_at = now()
    where journey_id = new.journey_id
      and type = 'deposit'
      and notes = 'Deposit follow-up: balance due'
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
-- 2. journey_route_lock_message (204 body, reworded)
-- ============================================================================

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

  return 'This order is booked for '
    || to_char(v_date, 'Dy Mon FMDD, YYYY')
    || ' and the route is closed. It is locked until the truck is back. '
    || 'To change it, reopen the day on the Delivery page, or cancel the stop.';
end;
$$;

-- ============================================================================
-- Privileges — same as the source migrations set.
-- ============================================================================

-- derive_journey_state carries no explicit grants (trigger function);
-- none to re-assert. The lock message stays private: not callable by
-- any PostgREST role.
revoke execute on function public.journey_route_lock_message(uuid)
  from public, anon, authenticated;

-- ============================================================================
-- Final check row: one boolean per replaced function.
-- ============================================================================

select
  has_function_privilege(
    'authenticated', 'public.derive_journey_state()', 'execute'
  ) as derive_exec_auth,
  has_function_privilege(
    'authenticated', 'public.journey_route_lock_message(uuid)', 'execute'
  ) as lock_msg_exec_auth,
  has_function_privilege(
    'anon', 'public.journey_route_lock_message(uuid)', 'execute'
  ) as lock_msg_exec_anon;
