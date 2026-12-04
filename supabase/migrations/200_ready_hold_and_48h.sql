-- ============================================================================
-- 200: ready-to-schedule part 2 - longer post-call pause (48h) and the
-- "customer not ready, will call us back" hold.
--
-- The hold is NOT new columns on sleep_journeys: it reuses the delivery
-- contact machinery from 134/135/138 so the pop-up and My Work can never
-- disagree. A SCHEDULING interaction with outcome 'not_ready' and a
-- callback_after date already IS the hold - log_delivery_contact already
-- requires the date, rejects past dates, and caps it at 90 days. What is
-- new is WHERE it is read: not_ready holds are per order (this task),
-- computed by ready_order_hold below; the customer-wide fallback holds
-- stay in delivery_contact_key_state exactly as today.
--
-- What this migration adds:
--
--   1. 'hold_cleared' joins the SCHEDULING outcome list. It is written
--      only by clear_ready_hold (below), never by log_delivery_contact.
--      Because key_state keys off the LATEST scheduling row, a
--      'hold_cleared' row un-holds the customer in one write - and the
--      row itself is the activity entry (who, when, what was cleared).
--
--   2. delivery_contact_key_state: 'hold_cleared' rows never become
--      last_contact (they are bookkeeping, not a contact); the held
--      computation now honors an explicit callback_after even when
--      delivery_contact_hold_days = 0 (0 still disables the no-date
--      fallback window - an explicit date is a real commitment, not a
--      fallback); the result gains 'hold_note' (the summary of the
--      hold-setting contact, for My Work's hover text).
--
--   3. ready_order_hold(p_journey_id): the per-order 'not_ready' hold.
--      An order is held while the latest non-error SCHEDULING row on
--      THAT journey is 'not_ready' with a callback_after day still in
--      the future, and no delivery_stop was created on it after the
--      contact.
--
--   4. clear_ready_hold(p_journey_id): same caller rules as
--      log_delivery_contact - is_journey_visible plus an active employee
--      record. Writes the 'hold_cleared' interaction and returns its id.
--
--   5. get_ready_to_schedule_alert: v_call_cooldown 24h -> 48h; the pause
--      ignores 'hold_cleared' rows AND stops counting a call that a newer
--      'hold_cleared' row superseded (clearing means "this order is
--      actionable again", so it must pop even inside the pause window);
--      entered_in_error rows no longer pause; an order is hidden when
--      EITHER the customer-key fallback hold (key_state) OR its own
--      order-hold (ready_order_hold) is active.
--
--   6. list_ready_journeys: held rows sort below active ones; each row's
--      held / hold_until / hold_note merge the customer-key state with
--      that journey's own order-hold.
--
-- Scope, per Zach: a 'not_ready' hold is PER ORDER - it hides only the
-- order it was logged on, never the customer's other ready orders. The
-- customer-wide fallback holds (voicemail, no_answer, texted, spoke,
-- will_call_back) are unchanged: 'not_ready' is simply removed from
-- key_state's hold list, and the per-order rule lives in
-- ready_order_hold. The 48h pause stays per-journey.
--
-- Leaving Ready to Schedule: the hold is ignored, not cleared - the
-- alert only scans ready orders, and a new booking already clears the
-- hold through the delivery_stops rule in both computations.
--
-- create or replace / drop-if-exists throughout: safe to run twice.
-- ============================================================================

-- 1. 'hold_cleared' outcome ---------------------------------------------------
alter table public.journey_interactions
  drop constraint if exists journey_interactions_contact_outcome_check;
alter table public.journey_interactions
  add constraint journey_interactions_contact_outcome_check
  check (
    contact_outcome is null
    or (purpose = 'SCHEDULING' and contact_outcome in (
      'spoke', 'voicemail', 'no_answer', 'texted',
      'will_call_back', 'not_ready', 'wrong_number', 'hold_cleared'))
    or (purpose = 'CONFIRMATION')
  );

comment on column public.journey_interactions.contact_outcome is
  'Structured delivery-contact outcome. SCHEDULING values: spoke, voicemail, no_answer, texted, will_call_back, not_ready, wrong_number, plus hold_cleared written by clear_ready_hold (bookkeeping, not a contact). CONFIRMATION values defined by the confirmation-calls slice.';

-- 2. delivery_contact_key_state - verbatim 138 body plus the four
--    changes described in the header.
create or replace function public.delivery_contact_key_state(
  p_company_id uuid,
  p_customer_id uuid,
  p_norm_phone text,
  p_journey_id uuid
)
returns jsonb
language plpgsql
stable
security definer
set search_path = public
as $$
declare
  v_tz text;
  v_today date;
  v_hold_days integer;
  v_latest record;
  v_cand record;
  v_newer boolean;
  v_stop boolean;
  v_hold_until timestamptz;
  v_held boolean := false;
  v_callback_due boolean := false;
  v_bad_number boolean := false;
  v_recent_minutes integer;
begin
  if p_company_id is null or p_customer_id is null then
    return jsonb_build_object(
      'last_contact', null, 'held', false, 'hold_until', null,
      'callback_due', false, 'bad_number', false,
      'recent_contact_minutes', null, 'hold_note', null);
  end if;

  select c.business_timezone, c.delivery_contact_hold_days
    into v_tz, v_hold_days
  from public.companies c where c.id = p_company_id;
  v_tz := coalesce(v_tz, 'America/Denver');
  v_hold_days := coalesce(v_hold_days, 2);
  v_today := (now() at time zone v_tz)::date;

  -- Latest SCHEDULING contact across the whole customer key.
  -- CONFIRMATION rows are invisible to this function entirely.
  -- 'hold_cleared' rows are bookkeeping, not contacts: they clear the
  -- hold via the candidate below but never become last_contact.
  select
    ji.id, ji.journey_id, ji.occurred_at, ji.recorded_at,
    ji.purpose, ji.contact_outcome, ji.callback_after,
    ji.created_by_employee_id, ji.summary,
    sjn.journey_number,
    jc.first_name || ' ' || jc.last_name as customer_name,
    e.name as employee_name
  into v_latest
  from public.journey_interactions ji
  join public.sleep_journeys sjn on sjn.id = ji.journey_id
  join public.customers jc on jc.id = ji.customer_id
  left join public.employees e on e.id = ji.created_by_employee_id
  where ji.company_id = p_company_id
    and ji.entered_in_error_at is null
    and ji.purpose = 'SCHEDULING'
    and ji.contact_outcome is distinct from 'hold_cleared'
    and (ji.customer_id = p_customer_id
         or (p_norm_phone is not null
             and public.delivery_norm_phone(jc.phone) = p_norm_phone))
  order by ji.occurred_at desc, ji.recorded_at desc
  limit 1;

  if v_latest.id is null then
    return jsonb_build_object(
      'last_contact', null, 'held', false, 'hold_until', null,
      'callback_due', false, 'bad_number', false,
      'recent_contact_minutes', null, 'hold_note', null);
  end if;

  v_recent_minutes := greatest(
    0, floor(extract(epoch from (now() - v_latest.occurred_at)) / 60)
  )::integer;
  v_callback_due := v_latest.callback_after is not null
    and v_latest.callback_after <= v_today;
  v_bad_number := v_latest.purpose = 'SCHEDULING'
    and v_latest.contact_outcome = 'wrong_number';

  -- Latest SCHEDULING contact is the hold candidate. 'hold_cleared'
  -- rows DO land here: as the newest row they are not a hold outcome,
  -- so the hold drops.
  select
    ji.id, ji.journey_id, ji.occurred_at, ji.recorded_at,
    ji.contact_outcome, ji.callback_after, ji.summary
  into v_cand
  from public.journey_interactions ji
  join public.customers jc on jc.id = ji.customer_id
  where ji.company_id = p_company_id
    and ji.entered_in_error_at is null
    and ji.purpose = 'SCHEDULING'
    and (ji.customer_id = p_customer_id
         or (p_norm_phone is not null
             and public.delivery_norm_phone(jc.phone) = p_norm_phone))
  order by ji.occurred_at desc, ji.recorded_at desc
  limit 1;

  if v_cand.id is not null then
    -- Any newer SCHEDULING contact anywhere in the key clears the
    -- hold. CONFIRMATION rows never count here.
    select exists (
      select 1
      from public.journey_interactions ji2
      join public.customers jc2 on jc2.id = ji2.customer_id
      where ji2.company_id = p_company_id
        and ji2.entered_in_error_at is null
        and ji2.purpose = 'SCHEDULING'
        and (ji2.customer_id = p_customer_id
             or (p_norm_phone is not null
                 and public.delivery_norm_phone(jc2.phone) = p_norm_phone))
        and (ji2.occurred_at > v_cand.occurred_at
             or (ji2.occurred_at = v_cand.occurred_at
                 and ji2.recorded_at > v_cand.recorded_at))
    ) into v_newer;

    -- A stop created for ANY journey in the key after the contact
    -- (booking counts - on this order or a sibling) clears the hold.
    select exists (
      select 1
      from public.delivery_stops ds
      join public.sleep_journeys sjk on sjk.id = ds.journey_id
      join public.stores stk on stk.id = sjk.store_id
      join public.customers ck on ck.id = sjk.customer_id
      where ds.company_id = p_company_id
        and stk.company_id = p_company_id
        and ds.created_at > v_cand.occurred_at
        and (sjk.customer_id = p_customer_id
             or (p_norm_phone is not null
                 and public.delivery_norm_phone(ck.phone) = p_norm_phone))
    ) into v_stop;

    v_hold_until := case
      when v_cand.callback_after is not null
        then (v_cand.callback_after::timestamp at time zone v_tz)
      else v_cand.occurred_at + make_interval(days => v_hold_days)
    end;

    -- 200: an explicit callback_after is a real commitment - it holds
    -- even when delivery_contact_hold_days is 0. The 0 setting still
    -- disables the no-date fallback window. 'not_ready' is NOT in this
    -- list: its hold is per order and lives in ready_order_hold.
    v_held := v_cand.contact_outcome in (
        'voicemail', 'no_answer', 'texted', 'will_call_back',
        'spoke')
      and (v_cand.callback_after is not null or v_hold_days > 0)
      and not v_newer
      and not v_stop
      and now() < v_hold_until;
  end if;

  return jsonb_build_object(
    'last_contact', jsonb_build_object(
      'purpose', v_latest.purpose,
      'contact_outcome', v_latest.contact_outcome,
      'occurred_at', v_latest.occurred_at,
      'employee_name', v_latest.employee_name,
      'journey_id', v_latest.journey_id,
      'journey_number', v_latest.journey_number,
      'customer_name', v_latest.customer_name,
      'on_this_order', v_latest.journey_id = p_journey_id),
    'held', v_held,
    'hold_until', v_hold_until,
    'callback_due', v_callback_due,
    'bad_number', v_bad_number,
    'recent_contact_minutes', v_recent_minutes,
    'hold_note', case when v_held then v_cand.summary else null end);
end;
$$;

-- 3. ready_order_hold - the per-order "customer not ready, will call us
--    back" hold. An order is order-held when the latest non-error
--    SCHEDULING interaction on THIS journey is 'not_ready' with a
--    callback_after day that is still in the future (company-local, same
--    day-boundary math as key_state), and no delivery_stop was created
--    on this journey after the contact. A 'hold_cleared' row after the
--    not_ready wins automatically: it becomes the latest row. An
--    explicit callback_after holds regardless of
--    delivery_contact_hold_days - the 0 setting controls only the
--    customer-wide fallback window in key_state.
create or replace function public.ready_order_hold(p_journey_id uuid)
returns jsonb
language plpgsql
stable
security definer
set search_path = public
as $$
declare
  v_company_id uuid;
  v_tz text;
  v_latest record;
  v_stop boolean;
  v_hold_until timestamptz;
  v_held boolean := false;
begin
  select st.company_id, coalesce(c.business_timezone, 'America/Denver')
    into v_company_id, v_tz
  from public.sleep_journeys sj
  join public.stores st on st.id = sj.store_id
  join public.companies c on c.id = st.company_id
  where sj.id = p_journey_id;
  if v_company_id is null then
    return jsonb_build_object(
      'held', false, 'hold_until', null, 'hold_note', null);
  end if;

  -- Latest non-error SCHEDULING interaction on THIS journey only.
  select ji.occurred_at, ji.contact_outcome, ji.callback_after, ji.summary
  into v_latest
  from public.journey_interactions ji
  where ji.journey_id = p_journey_id
    and ji.entered_in_error_at is null
    and ji.purpose = 'SCHEDULING'
  order by ji.occurred_at desc, ji.recorded_at desc
  limit 1;

  if v_latest.contact_outcome is distinct from 'not_ready'
     or v_latest.callback_after is null then
    return jsonb_build_object(
      'held', false, 'hold_until', null, 'hold_note', null);
  end if;

  -- A stop booked on this journey after the contact releases the hold,
  -- same rule as key_state but order-scoped.
  select exists (
    select 1
    from public.delivery_stops ds
    where ds.journey_id = p_journey_id
      and ds.created_at > v_latest.occurred_at
  ) into v_stop;

  v_hold_until := v_latest.callback_after::timestamp at time zone v_tz;
  v_held := not v_stop and now() < v_hold_until;

  return jsonb_build_object(
    'held', v_held,
    'hold_until', v_hold_until,
    'hold_note', case when v_held then v_latest.summary else null end);
end;
$$;

-- 4. clear_ready_hold ---------------------------------------------------------
-- Same caller rules as log_delivery_contact (134): the journey must be
-- visible to the caller and the caller must be an active employee. The
-- 'hold_cleared' row it writes is itself the activity entry - employee,
-- timestamp, and what the hold had been until. Latest SCHEDULING row
-- wins in key_state, so this one insert clears the hold everywhere.
create or replace function public.clear_ready_hold(p_journey_id uuid)
returns uuid
language plpgsql
security definer
set search_path = public
as $$
declare
  v_employee_id uuid;
  v_customer_id uuid;
  v_company_id uuid;
  v_norm_phone text;
  v_prior jsonb;
  v_summary text;
  v_id uuid;
begin
  if not public.is_journey_visible(p_journey_id) then
    raise exception 'Not authorized to log a delivery contact for this order';
  end if;

  select id into v_employee_id
  from public.employees
  where auth_user_id = auth.uid() and is_active;
  if v_employee_id is null then
    raise exception 'Employee record not found';
  end if;

  select sj.customer_id, st.company_id,
         public.delivery_norm_phone(c.phone)
    into v_customer_id, v_company_id, v_norm_phone
  from public.sleep_journeys sj
  join public.stores st on st.id = sj.store_id
  join public.customers c on c.id = sj.customer_id
  where sj.id = p_journey_id;
  if v_customer_id is null then
    raise exception 'Order not found';
  end if;

  -- Quote the hold being cleared in the activity entry: the order-held
  -- date when there is one, else the customer-wide fallback hold.
  v_prior := public.ready_order_hold(p_journey_id);
  if not coalesce((v_prior ->> 'held')::boolean, false) then
    v_prior := public.delivery_contact_key_state(
      v_company_id, v_customer_id, v_norm_phone, p_journey_id);
  end if;
  if coalesce((v_prior ->> 'held')::boolean, false)
     and v_prior ->> 'hold_until' is not null then
    v_summary := 'Cleared the will-call-back hold (was until '
      || to_char((v_prior ->> 'hold_until')::timestamptz, 'Mon DD')
      || ').';
  else
    v_summary := 'Cleared the will-call-back hold (no hold was active).';
  end if;

  insert into public.journey_interactions (
    journey_id, customer_id, interaction_type, channel, direction,
    topic, topic_label, summary, outcome, waiting_on,
    occurred_at, created_by_employee_id, source_domain, is_internal,
    purpose, contact_outcome, company_id
  ) values (
    p_journey_id, v_customer_id, 'status_update', 'internal', 'internal',
    'scheduling', 'Delivery scheduling', v_summary, 'resolved',
    'nothing', now(), v_employee_id, 'manual', true,
    'SCHEDULING', 'hold_cleared', v_company_id
  )
  returning id into v_id;

  return v_id;
end;
$$;

-- 5. get_ready_to_schedule_alert - 48h pause, supersede-aware, holds.
create or replace function public.get_ready_to_schedule_alert(
  p_store_id uuid default null
)
returns jsonb
language plpgsql
stable
security definer
set search_path = public
as $$
declare
  v_employee_id uuid;
  v_company_id uuid;
  v_store_id uuid;
  v_store_name text;
  -- Orders with a logged scheduling call inside this window drop off
  -- the list. One place to tune the 48-hour exclusion: here. Nothing
  -- else (including My Work) shares this cooldown - the customer-level
  -- hold below is the shared piece.
  v_call_cooldown constant interval := interval '48 hours';
  v_total integer;
  v_items jsonb;
begin
  select e.id, s.company_id
    into v_employee_id, v_company_id
  from public.employees e
  join public.stores s on s.id = e.home_store_id
  where e.auth_user_id = auth.uid() and e.is_active;
  if v_company_id is null then
    return jsonb_build_object('eligible', false);
  end if;

  -- Store resolution: an explicit store must sit in the caller's
  -- company; otherwise the caller's home store.
  if p_store_id is not null then
    select st.id, st.name
      into v_store_id, v_store_name
    from public.stores st
    where st.id = p_store_id
      and st.company_id = v_company_id;
    if v_store_id is null then
      raise exception 'That store is not in your company.';
    end if;
  else
    select e.home_store_id, st.name
      into v_store_id, v_store_name
    from public.employees e
    join public.stores st on st.id = e.home_store_id
    where e.id = v_employee_id;
  end if;

  with ready as materialized (
    select
      sj.id as journey_id,
      sj.journey_number,
      sj.customer_id,
      public.delivery_norm_phone(c.phone) as norm_phone,
      c.first_name || ' ' || c.last_name as customer_name,
      coalesce(ready_ev.ready_at, sj.ready_after_wait_at, sj.updated_at)
        as ready_since
    from public.sleep_journeys sj
    join public.customers c on c.id = sj.customer_id
    left join lateral (
      select max(je.created_at) as ready_at
      from public.journey_events je
      where je.journey_id = sj.id
        and je.event_type = 'inventory_received'
    ) ready_ev on true
    where sj.store_id = v_store_id
      and sj.current_state = 'Ready to Schedule'
      and sj.fulfillment_type = 'delivery'
      and sj.cancelled_at is null
      and sj.delivered_at is null
      and exists (
        select 1
        from public.journey_line_items li2
        where li2.journey_id = sj.id
          and coalesce(li2.fulfillment_type_override, sj.fulfillment_type)
              <> 'pickup'
      )
      -- 48h post-call pause. 'hold_cleared' rows are bookkeeping, not
      -- calls; a call superseded by a newer 'hold_cleared' row is
      -- resolved (clearing means "this order is actionable again").
      and not exists (
        select 1
        from public.journey_interactions ji
        where ji.journey_id = sj.id
          and ji.purpose = 'SCHEDULING'
          and ji.entered_in_error_at is null
          and ji.contact_outcome is distinct from 'hold_cleared'
          and ji.occurred_at > now() - v_call_cooldown
          and not exists (
            select 1
            from public.journey_interactions jc
            where jc.journey_id = sj.id
              and jc.purpose = 'SCHEDULING'
              and jc.entered_in_error_at is null
              and jc.contact_outcome = 'hold_cleared'
              and (jc.occurred_at > ji.occurred_at
                   or (jc.occurred_at = ji.occurred_at
                       and jc.recorded_at > ji.recorded_at))
          )
      )
  ),
  -- Same hold computations My Work uses: the customer-key fallback
  -- (key_state) plus this journey's own 'not_ready' hold
  -- (ready_order_hold). Either one drops the order from the pop-up
  -- until the hold expires or someone clears it.
  flagged as materialized (
    select r.*,
      public.delivery_contact_key_state(
        v_company_id, r.customer_id, r.norm_phone, r.journey_id) as dc,
      public.ready_order_hold(r.journey_id) as oh
    from ready r
  ),
  eligible as (
    select * from flagged
    where not coalesce((dc ->> 'held')::boolean, false)
      and not coalesce((oh ->> 'held')::boolean, false)
  ),
  capped as (
    select * from eligible
    order by ready_since asc
    limit 50
  )
  select
    (select count(*) from eligible),
    coalesce((
      select jsonb_agg(
        jsonb_build_object(
          'journey_id', c.journey_id,
          'journey_number', c.journey_number,
          'customer_name', c.customer_name,
          'ready_since', c.ready_since,
          'waiting_days', greatest(
            floor(extract(epoch from (now() - c.ready_since)) / 86400
              )::int,
            0
          ),
          'po_number', null
        )
        order by c.ready_since asc
      )
      from capped c
    ), '[]'::jsonb)
    into v_total, v_items;

  return jsonb_build_object(
    'eligible', true,
    'store_id', v_store_id,
    'store_name', v_store_name,
    'count', v_total,
    'items', v_items
  );
end;
$$;

-- 6. list_ready_journeys - verbatim 136 body plus: held rows sort below
--    active ones, and each row gains 'hold_note' (the hold-setting
--    contact's summary, for My Work's hover text).
create or replace function public.list_ready_journeys(p_all_stores boolean default false)
returns jsonb
language plpgsql
stable
security definer
set search_path = public
as $$
declare
  v_employee public.employees%rowtype;
  v_active_store uuid;
  v_company_id uuid;
  v_tz text;
begin
  select * into v_employee
  from public.employees
  where auth_user_id = auth.uid()
    and is_active;
  if v_employee.id is null then
    return '[]'::jsonb;
  end if;

  -- Same claim is_store_visible reads; a missing or malformed value means
  -- rule 2 simply does not apply rather than raising a cast error.
  begin
    v_active_store := (auth.jwt() -> 'user_metadata' ->> 'active_store_id')::uuid;
  exception when others then
    v_active_store := null;
  end;

  -- Caller's company via their home store - the same resolution
  -- has_permission and the rest of the app use. Null home store means
  -- no company rows, which is the safe direction.
  select s.company_id, coalesce(c.business_timezone, 'America/Denver')
    into v_company_id, v_tz
  from public.stores s
  join public.companies c on c.id = s.company_id
  where s.id = v_employee.home_store_id;

  return coalesce((
    -- MATERIALIZED is load-bearing: without it the planner inlines these
    -- CTEs and re-runs delivery_contact_key_state once per joined row
    -- (measured: ~4.2s for 500 rows vs ~33ms materialized at 20k
    -- interactions).
    with base as materialized (
      select
        sj.id as journey_id,
        sj.customer_id,
        sj.journey_number,
        sj.ready_after_wait_at,
        sj.assigned_employee_id,
        public.delivery_norm_phone(c.phone) as norm_phone,
        c.first_name || ' ' || c.last_name as customer_name,
        nullif(btrim(c.phone), '') as customer_phone,
        nullif(btrim(c.email), '') as customer_email,
        s.name as store_name,
        e.name as assigned_employee_name,
        coalesce(ready_ev.ready_at, sj.ready_after_wait_at, sj.updated_at) as ready_at,
        coalesce(ready_ev.ready_at, sj.ready_after_wait_at, sj.updated_at) as stamp,
        last_sched.summary as order_hold_note,
        -- This order's own 'not_ready' hold: latest non-error
        -- SCHEDULING row on the journey is not_ready with a
        -- callback_after day still in the future and no newer stop.
        (last_sched.contact_outcome = 'not_ready'
         and last_sched.callback_after is not null
         and not coalesce(stop_chk.stop_after, false)
         and now() < (last_sched.callback_after::timestamp
                      at time zone v_tz)
        ) as order_held,
        (last_sched.callback_after::timestamp at time zone v_tz)
          as order_hold_until
      from public.sleep_journeys sj
      join public.customers c on c.id = sj.customer_id
      join public.stores s on s.id = sj.store_id
      left join public.employees e on e.id = sj.assigned_employee_id
      left join lateral (
        select max(je.created_at) as ready_at
        from public.journey_events je
        where je.journey_id = sj.id
          and je.event_type = 'inventory_received'
      ) ready_ev on true
      -- 200: this journey's latest non-error SCHEDULING row, for the
      -- per-order 'not_ready' hold. Index-driven (journey_id), one
      -- lookup per base row.
      left join lateral (
        select ji.occurred_at, ji.contact_outcome, ji.callback_after,
               ji.summary
        from public.journey_interactions ji
        where ji.journey_id = sj.id
          and ji.entered_in_error_at is null
          and ji.purpose = 'SCHEDULING'
        order by ji.occurred_at desc, ji.recorded_at desc
        limit 1
      ) last_sched on true
      -- A stop created on THIS journey after that contact releases the
      -- order-level hold, mirroring key_state's customer-level rule.
      left join lateral (
        select exists (
          select 1
          from public.delivery_stops ds
          where ds.journey_id = sj.id
            and ds.created_at > last_sched.occurred_at
        ) as stop_after
      ) stop_chk on true
      where sj.current_state = 'Ready to Schedule'
        and sj.fulfillment_type = 'delivery'
        and sj.cancelled_at is null
        and sj.delivered_at is null
        and exists (
          select 1
          from public.journey_line_items li2
          where li2.journey_id = sj.id
            and coalesce(li2.fulfillment_type_override, sj.fulfillment_type) <> 'pickup'
        )
        and s.company_id = v_company_id
        and (
          p_all_stores
          or sj.assigned_employee_id = v_employee.id
          or (v_active_store is not null and v_active_store = sj.store_id)
          or (v_employee.role = 'manager'
              and v_employee.home_store_id = sj.store_id)
        )
    ),
    -- One key-state computation per distinct customer key, not per row:
    -- several ready orders for the same person share the same contact
    -- set, and the per-call cost is a scan of that company's contacts.
    keys as materialized (
      select distinct customer_id, norm_phone
      from base
    ),
    states as materialized (
      select k.customer_id, k.norm_phone,
        public.delivery_contact_key_state(
          v_company_id, k.customer_id, k.norm_phone, null) as dc
      from keys k
    )
    -- 200: held rows sort below active ones so the pop-up-worthy work
    -- stays on top.
    select jsonb_agg(r.row order by r.held asc, r.ready_at asc nulls last, r.stamp)
    from (
      select
        b.ready_at,
        b.stamp,
        -- held = the customer-wide fallback OR this order's own
        -- 'not_ready' hold. The order's values win the display keys
        -- when both apply.
        (coalesce((st.dc ->> 'held')::boolean, false)
         or b.order_held) as held,
        jsonb_build_object(
          'journey_id', b.journey_id,
          'journey_number', b.journey_number,
          'customer_name', b.customer_name,
          'customer_phone', b.customer_phone,
          'customer_email', b.customer_email,
          'store_name', b.store_name,
          'ready_after_wait_at', b.ready_after_wait_at,
          'ready_at', b.ready_at,
          'assigned_employee_name', b.assigned_employee_name,
          'item_summary', case
            when items.n = 0 then null
            when items.n = 1 then items.first_name
            else items.first_name || ' and ' || (items.n - 1) || ' more'
          end,
          'last_contact', case
            when jsonb_typeof(st.dc -> 'last_contact') = 'object'
            then (st.dc -> 'last_contact') || jsonb_build_object(
              'on_this_order',
              (st.dc -> 'last_contact' ->> 'journey_id') = b.journey_id::text)
            else null
          end,
          'held', coalesce((st.dc ->> 'held')::boolean, false)
                  or b.order_held,
          'order_held', b.order_held,
          'hold_until', case when b.order_held
            then to_jsonb(b.order_hold_until)
            else st.dc -> 'hold_until' end,
          'hold_note', case when b.order_held
            then to_jsonb(b.order_hold_note)
            else st.dc -> 'hold_note' end,
          'callback_due', coalesce((st.dc ->> 'callback_due')::boolean, false),
          'bad_number', coalesce((st.dc ->> 'bad_number')::boolean, false)
        ) as row
      from base b
      join states st
        on st.customer_id = b.customer_id
       and st.norm_phone is not distinct from b.norm_phone
      left join lateral (
        select
          (array_agg(li.item_name order by li.created_at))[1] as first_name,
          count(*) as n
        from public.journey_line_items li
        where li.journey_id = b.journey_id
      ) items on true
    ) r
  ), '[]'::jsonb);
end;
$$;

-- Privileges: re-assert on the replaced functions, apply the pattern to
-- the new one. Anonymous and public get nothing; authenticated only.
revoke execute on function public.delivery_contact_key_state(uuid, uuid, text, uuid)
  from public, anon;
grant execute on function public.delivery_contact_key_state(uuid, uuid, text, uuid)
  to authenticated;

revoke execute on function public.get_ready_to_schedule_alert(uuid)
  from public, anon;
grant execute on function public.get_ready_to_schedule_alert(uuid)
  to authenticated;

revoke execute on function public.list_ready_journeys(boolean)
  from public, anon;
grant execute on function public.list_ready_journeys(boolean)
  to authenticated;

revoke execute on function public.clear_ready_hold(uuid)
  from public, anon;
grant execute on function public.clear_ready_hold(uuid)
  to authenticated;

revoke execute on function public.ready_order_hold(uuid)
  from public, anon;
grant execute on function public.ready_order_hold(uuid)
  to authenticated;

-- Final check row. Expected: all false for anon and public, all true
-- for authenticated.
select
  has_function_privilege(
    'anon', 'public.get_ready_to_schedule_alert(uuid)', 'execute'
  ) as alert_exec_anon,
  has_function_privilege(
    'public', 'public.get_ready_to_schedule_alert(uuid)', 'execute'
  ) as alert_exec_public,
  has_function_privilege(
    'authenticated', 'public.get_ready_to_schedule_alert(uuid)', 'execute'
  ) as alert_exec_auth,
  has_function_privilege(
    'anon', 'public.clear_ready_hold(uuid)', 'execute'
  ) as clear_exec_anon,
  has_function_privilege(
    'public', 'public.clear_ready_hold(uuid)', 'execute'
  ) as clear_exec_public,
  has_function_privilege(
    'authenticated', 'public.clear_ready_hold(uuid)', 'execute'
  ) as clear_exec_auth,
  has_function_privilege(
    'anon', 'public.ready_order_hold(uuid)', 'execute'
  ) as orderhold_exec_anon,
  has_function_privilege(
    'public', 'public.ready_order_hold(uuid)', 'execute'
  ) as orderhold_exec_public,
  has_function_privilege(
    'authenticated', 'public.ready_order_hold(uuid)', 'execute'
  ) as orderhold_exec_auth;
