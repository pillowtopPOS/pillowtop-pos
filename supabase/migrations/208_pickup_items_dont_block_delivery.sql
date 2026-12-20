-- 208_pickup_items_dont_block_delivery.sql
-- S2b: a pickup item never holds up the delivery. evaluate_journey_inventory
-- is replaced verbatim from 203_money_after_scheduling.sql with changes in
-- exactly two places:
--
--   1. Verdict: when the journey has at least one delivery-effective line
--      (fulfillment_type_override ?? fulfillment_type = 'delivery'), a
--      pending requirement does not count toward Waiting for Inventory
--      unless a delivery-effective line shares its (variant_id, effective
--      location) — requirement rows can serve both a pickup and a delivery
--      line at one location, and those still block. A journey with no
--      delivery line is judged exactly as before.
--
--   2. Arrival notice: inside the reserve loop, when a pickup-only
--      requirement turns ready, insert a call-the-customer follow-up.
--      Scheduled-or-later orders skip the state write entirely (203), and
--      the ready popup (list_ready_journeys, 200:665-666) only lists
--      'Ready to Schedule' order-level-delivery journeys — without this,
--      nothing tells the store the pickup item arrived.
--
-- Reservations, supersede and reconcile loops are untouched.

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
  v_has_delivery_line boolean := false;
  v_delivery_location uuid;
  v_pickup_item_name text;
  v_pickup_store_name text;
  v_pickup_note text;
  v_pending_before uuid[] := '{}';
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

  -- m208: which requirements were already short when this call began.
  -- The reserve loop below only treats those rows' pending -> ready
  -- flips as arrivals; a requirement created in this call (inserted
  -- pending then reserved in the same pass) or a ready row re-pended by
  -- a quantity increase is not a stocked-out item coming back.
  select coalesce(array_agg(id), '{}') into v_pending_before
  from public.journey_inventory_requirements
  where journey_id = p_journey_id and status = 'pending';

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

  -- m208: a pickup item must never hold the delivery. Both the reserve
  -- loop (arrival notice) and the verdict below need the same two facts:
  -- whether any line is delivery-effective, and the delivery effective
  -- location (the same expression the requirement blocks use).
  select exists (
    select 1
    from public.journey_line_items jli
    where jli.journey_id = p_journey_id
      and jli.product_id is not null
      and coalesce(jli.fulfillment_type_override, v_journey.fulfillment_type) = 'delivery'
  ) into v_has_delivery_line;

  v_delivery_location := coalesce(
    (select assigned_warehouse_id from public.stores where id = v_journey.store_id),
    v_journey.store_id);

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
      -- m208: this requirement just went pending -> ready. When it backs
      -- only pickup lines the stored state is already Scheduled-or-later
      -- (or Ready to Schedule) and nothing else announces the arrival —
      -- the state write is skipped and the ready popup only lists
      -- 'Ready to Schedule' journeys. Leave a call-the-customer
      -- follow-up so the store knows the pickup item is in.
      if v_req.id = any (v_pending_before)
         and v_has_delivery_line
         and not exists (
           select 1
           from public.journey_line_items dli
           where dli.journey_id = p_journey_id
             and dli.product_id = v_req.variant_id
             and coalesce(dli.fulfillment_type_override, v_journey.fulfillment_type) = 'delivery'
             and v_delivery_location = v_req.location_id
         )
      then
        select name into v_pickup_store_name
        from public.stores where id = v_req.location_id;
        select item_name into v_pickup_item_name
        from public.journey_line_items
        where journey_id = p_journey_id
          and product_id = v_req.variant_id
          and coalesce(fulfillment_type_override, v_journey.fulfillment_type) = 'pickup'
        order by created_at
        limit 1;
        v_pickup_note := coalesce(v_pickup_item_name, 'A pickup item')
          || ' is back in stock at '
          || coalesce(v_pickup_store_name, 'the pickup store')
          || ' and ready for pickup. Call the customer.';
        -- One open notice at a time (completed_at is the column 205
        -- closes); once it is completed a later new shortage-and-arrival
        -- cycle may write a fresh one.
        if not exists (
          select 1 from public.follow_ups
          where journey_id = p_journey_id
            and completed_at is null
            and notes = v_pickup_note
        ) then
          insert into public.follow_ups (journey_id, employee_id, type, due_at, notes, method)
          values (
            p_journey_id,
            v_journey.assigned_employee_id,
            'inventory_shortage',
            now(),
            v_pickup_note,
            'phone'
          );
        end if;
      end if;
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

  -- m208: when the journey has a delivery-effective line, a pending
  -- requirement holds the order only if a delivery-effective line shares
  -- its (variant_id, effective location) — requirement rows can serve a
  -- pickup and a delivery line at the same location, and those still
  -- block. With no delivery line every pending row counts, as before.
  select exists (
    select 1
    from public.journey_inventory_requirements jir
    where jir.journey_id = p_journey_id
      and jir.status = 'pending'
      and (
        not v_has_delivery_line
        or exists (
          select 1
          from public.journey_line_items dli
          where dli.journey_id = p_journey_id
            and dli.product_id = jir.variant_id
            and coalesce(dli.fulfillment_type_override, v_journey.fulfillment_type) = 'delivery'
            and v_delivery_location = jir.location_id
        )
      )
  ) into v_any_short;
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

-- Privileges: unchanged — the function stays internal (no authenticated or
-- anon execute; the callers are triggers and other security-definer code).

revoke execute on function public.evaluate_journey_inventory(uuid)
  from authenticated, anon;

select
  has_function_privilege(
    'authenticated', 'public.evaluate_journey_inventory(uuid)', 'execute'
  ) as eval_exec_authenticated,
  has_function_privilege(
    'anon', 'public.evaluate_journey_inventory(uuid)', 'execute'
  ) as eval_exec_anon;
