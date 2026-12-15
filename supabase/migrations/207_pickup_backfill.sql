-- 207_pickup_backfill.sql
-- S2 follow-up: one-time idempotent backfill for orders created before
-- the 206 createJourney fix. Those orders can hold order-level
-- fulfillment_type 'delivery' while every line is pickup-effective
-- (SJ-MS00318). Setting the field to 'pickup' makes order-level readers
-- — the book_delivery_stop guard, the pickup-by default, the rail
-- select — agree with what the lines already say.
--
-- Safety — only rows that cannot have moved are touched:
--   * not cancelled
--   * order-level 'delivery'
--   * at least one line, and EVERY line effective 'pickup' (with
--     order-level 'delivery' that means an explicit 'pickup' override
--     on every line)
--   * no BOOKED delivery stop
--   * no journey_fulfillments rows (nothing handed over)
--   * current_state in
--     ('Quoted', 'Sold', 'Ready to Schedule', 'Waiting for Inventory')
-- Every other column and table is untouched.
--
-- Trigger audit (read, not run):
--   * trg_journey_fulfillment_change (m031, fn m159) — fires on this
--     UPDATE: release_journey_reservations_keep_fulfilled +
--     evaluate_journey_inventory per flipped order. Desired: held stock
--     is re-reserved against pickup-location requirements. Writes no
--     journey events or notifications.
--   * trg_guard_journey_fulfillment_method (m159) — blocks a method
--     change only when journey_fulfillment_units exist; excluded above.
--   * trg_validate_journey_delivery_address (m036) — only fires toward
--     'delivery'; a flip to 'pickup' passes.
--   * trg_guard_journey_direct_update (m147) — only guards
--     current_state / delivered_at; untouched here.
--   * stamp_ready_after_wait (m082), assign_journey_number (m108) and
--     the cancelled_at / current_state / delivered_at observers do not
--     react to fulfillment_type.
--   * sleep_journeys_delivered_fulfillment_lock (m077) — blocks a type
--     change on delivered orders; the state filter already excludes
--     them, this is a harmless backstop.

update public.sleep_journeys sj
set fulfillment_type = 'pickup'
where sj.cancelled_at is null
  and sj.fulfillment_type = 'delivery'
  and sj.current_state in (
        'Quoted',
        'Sold',
        'Ready to Schedule',
        'Waiting for Inventory'
      )
  and exists (
    select 1
    from public.journey_line_items li
    where li.journey_id = sj.id
  )
  and not exists (
    select 1
    from public.journey_line_items li
    where li.journey_id = sj.id
      and coalesce(li.fulfillment_type_override, 'delivery') <> 'pickup'
  )
  and not exists (
    select 1
    from public.delivery_stops ds
    where ds.journey_id = sj.id
      and ds.status = 'BOOKED'
  )
  and not exists (
    select 1
    from public.journey_fulfillments jf
    where jf.journey_id = sj.id
  );

-- Final check row for the founder to paste back: orders still matching
-- the backfill criteria — expected 0.
select count(*) as remaining_backfill_candidates
from public.sleep_journeys sj
where sj.cancelled_at is null
  and sj.fulfillment_type = 'delivery'
  and sj.current_state in (
        'Quoted',
        'Sold',
        'Ready to Schedule',
        'Waiting for Inventory'
      )
  and exists (
    select 1
    from public.journey_line_items li
    where li.journey_id = sj.id
  )
  and not exists (
    select 1
    from public.journey_line_items li
    where li.journey_id = sj.id
      and coalesce(li.fulfillment_type_override, 'delivery') <> 'pickup'
  )
  and not exists (
    select 1
    from public.delivery_stops ds
    where ds.journey_id = sj.id
      and ds.status = 'BOOKED'
  )
  and not exists (
    select 1
    from public.journey_fulfillments jf
    where jf.journey_id = sj.id
  );
