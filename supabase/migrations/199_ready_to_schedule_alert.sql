-- ============================================================================
-- 199: get_ready_to_schedule_alert - read-only feed for the "orders
-- are ready to schedule" pop-up. No writes, no new tables.
--
-- Eligibility: the surfaces this feeds have no permission key.
-- list_ready_journeys (122) and book_delivery_stop (129) check
-- active-employee status and journey visibility only, so eligibility
-- here is "active employee of the company" and the store scope rule
-- from get_delivery_confirmation_list (141): an explicit p_store_id
-- must sit in the caller's company, otherwise the home store.
--
-- Ready definition: verbatim from list_ready_journeys (122) minus the
-- per-employee recipient rule - the pop-up is deliberately broadcast
-- to the whole store team. State Ready to Schedule, fulfillment
-- delivery with at least one non-pickup line, not cancelled or
-- delivered. ready_since is the latest inventory_received
-- journey_event, then ready_after_wait_at, then updated_at.
--
-- Call cooldown: an order with a SCHEDULING journey_interactions row
-- inside v_call_cooldown drops off the list - someone already called.
-- Tune in one place: the v_call_cooldown constant below.
--
-- po_number is always null: stock PO lines link to journeys only by
-- variant through the wake-up evaluator (078), so there is no reliable
-- journey -> PO join. The client groups by the ready minute instead.
-- ============================================================================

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
  -- the list. One place to tune the 24-hour exclusion: here.
  v_call_cooldown constant interval := interval '24 hours';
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

  with ready as (
    select
      sj.id as journey_id,
      sj.journey_number,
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
      and not exists (
        select 1
        from public.journey_interactions ji
        where ji.journey_id = sj.id
          and ji.purpose = 'SCHEDULING'
          and ji.occurred_at > now() - v_call_cooldown
      )
  ),
  capped as (
    select * from ready
    order by ready_since asc
    limit 50
  )
  select
    (select count(*) from ready),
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

revoke execute on function public.get_ready_to_schedule_alert(uuid)
  from public, anon;
grant execute on function public.get_ready_to_schedule_alert(uuid)
  to authenticated;

-- Final check row. Expected: false for anon and public, true for
-- authenticated.
select
  has_function_privilege(
    'anon', 'public.get_ready_to_schedule_alert(uuid)', 'execute'
  ) as alert_exec_anon,
  has_function_privilege(
    'public', 'public.get_ready_to_schedule_alert(uuid)', 'execute'
  ) as alert_exec_public,
  has_function_privilege(
    'authenticated', 'public.get_ready_to_schedule_alert(uuid)', 'execute'
  ) as alert_exec_auth;
