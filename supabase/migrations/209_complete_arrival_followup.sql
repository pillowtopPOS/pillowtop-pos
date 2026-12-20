-- 209: auto-complete the pickup-arrival follow-up (from 208) once the
-- pickup item it announced has actually been handed over.
--
-- Hooked on journey_fulfillment_units, not journey_fulfillments:
-- record_journey_fulfillment inserts the parent fulfillment row BEFORE
-- its unit rows exist, so an AFTER trigger on journey_fulfillments can
-- never see whether the handover emptied the pickup group. Unit rows
-- are inserted one statement per unit inside the RPC's loop, so this
-- AFTER INSERT fires once per unit; only the row that leaves no
-- pickup-effective units behind completes the notice.

create or replace function public.jfu_complete_pickup_arrival_followup()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
declare
  v_method text;
  v_order_type text;
  v_remaining integer;
begin
  -- Only a pickup-method handover can settle a pickup-arrival notice.
  select f.method into v_method
  from public.journey_fulfillments f
  where f.id = new.fulfillment_id;
  if v_method is distinct from 'pickup' then
    return new;
  end if;

  select s.fulfillment_type::text into v_order_type
  from public.sleep_journeys s
  where s.id = new.journey_id;

  -- Pickup-effective units still not handed over: line quantity minus
  -- the unit rows written so far across all fulfillments (clamped so a
  -- quantity shrink below the handed count can't go negative).
  select coalesce(sum(greatest(li.quantity - coalesce(u.cnt, 0), 0)), 0)
    into v_remaining
  from public.journey_line_items li
  left join (
    select line_item_id, count(*) as cnt
    from public.journey_fulfillment_units
    group by line_item_id
  ) u on u.line_item_id = li.id
  where li.journey_id = new.journey_id
    and coalesce(li.fulfillment_type_override::text, v_order_type) = 'pickup';
  if v_remaining > 0 then
    return new;
  end if;

  -- The same completion convention 205 uses: completed_at = now(). The
  -- text match keeps every other follow-up type and wording untouched.
  update public.follow_ups
  set completed_at = now()
  where journey_id = new.journey_id
    and completed_at is null
    and type = 'inventory_shortage'
    and notes like '%is back in stock at%ready for pickup. Call the customer.%';

  return new;
end;
$$;

revoke execute on function public.jfu_complete_pickup_arrival_followup()
  from public, authenticated, anon;

drop trigger if exists trg_jfu_complete_arrival_followup
  on public.journey_fulfillment_units;
create trigger trg_jfu_complete_arrival_followup
after insert on public.journey_fulfillment_units
for each row
execute function public.jfu_complete_pickup_arrival_followup();

select
  exists (
    select 1 from pg_trigger
    where tgname = 'trg_jfu_complete_arrival_followup'
  ) as arrival_followup_trigger_exists,
  has_function_privilege(
    'authenticated', 'public.jfu_complete_pickup_arrival_followup()', 'execute'
  ) as arrival_followup_exec_authenticated,
  has_function_privilege(
    'anon', 'public.jfu_complete_pickup_arrival_followup()', 'execute'
  ) as arrival_followup_exec_anon;
