-- ============================================================================
-- MIGRATION 217: transfer short receipts return to origin as "Needs check"
-- ============================================================================
--
-- An untracked transfer line finalized short (shipped N, received < N) used
-- to finalize silently: the missing quantity existed in no location and no
-- screen showed it. Now, with an explicit receiver confirmation, the
-- unreceived quantity returns to the ORIGIN Prime position as a "needs
-- check" hold — physical (on_hand) goes up by the shortfall but committed
-- goes up with it, so ATS does not and the quantity cannot sell until
-- verified. A transfer_shortfalls row tracks it; the origin store's
-- employees get an alert and resolve it: found = hold released (sellable
-- again); not_found = written off with a required reason.
--
-- Sections:
--   1. transfer_shortfalls table (+ RLS, grants)
--   2. finalize_transfer: 117 body verbatim + p_confirm_short arg +
--      shortfall write-back (4-arg signature dropped)
--   3. reconcile_committed_shortfall: 084 body verbatim + open shortfall
--      holds release BEFORE journey reservations; the unattributed clear
--      can never remove an open hold
--   4. preview_committed_shortfall: 084 body verbatim + same shortfall
--      subtraction so the preview mirrors the reconcile
--   5. resolve_transfer_shortfall: found / not_found outcomes
--   6. get_origin_shortfall_alert: open shortfalls for visible origins
--   7. Closing assertions
-- ============================================================================

-- ============================================================================
-- 1. transfer_shortfalls
-- ============================================================================

create table if not exists public.transfer_shortfalls (
  id uuid primary key default gen_random_uuid(),
  company_id uuid not null references public.companies(id),
  transfer_id uuid not null references public.transfers(id),
  transfer_line_item_id uuid not null references public.transfer_line_items(id),
  variant_id uuid not null references public.products(id),
  origin_location_id uuid not null references public.stores(id),
  destination_location_id uuid not null references public.stores(id),
  quantity integer not null check (quantity > 0),
  status text not null default 'open'
    check (status in ('open', 'found', 'written_off', 'shortage_reconciled')),
  reason text,
  resolved_quantity integer,
  created_at timestamptz not null default now(),
  created_by uuid references public.employees(id),
  resolved_at timestamptz,
  resolved_by uuid references public.employees(id)
);

create index if not exists transfer_shortfalls_origin_status
  on public.transfer_shortfalls (origin_location_id, status);
create index if not exists transfer_shortfalls_transfer
  on public.transfer_shortfalls (transfer_id);

alter table public.transfer_shortfalls enable row level security;

-- Read-only to signed-in users at stores that can see either end of the
-- transfer; all writes go through the security-definer functions below.
drop policy if exists transfer_shortfalls_select on public.transfer_shortfalls;
create policy transfer_shortfalls_select on public.transfer_shortfalls
  for select to authenticated
  using (public.is_store_visible(origin_location_id)
      or public.is_store_visible(destination_location_id));

-- Lock the table down: Supabase's default grants give authenticated
-- INSERT/UPDATE/DELETE/TRUNCATE/REFERENCES/TRIGGER on new tables — RLS
-- blocks row writes but NOT truncate. Strip everything, then re-grant
-- read-only for signed-in users; writes go through the secdef RPCs.
revoke all on table public.transfer_shortfalls from public, anon, authenticated;
grant select on public.transfer_shortfalls to authenticated;
grant all on public.transfer_shortfalls to service_role;

-- ============================================================================
-- 2. finalize_transfer — 117 definition verbatim plus p_confirm_short and
--    the origin write-back. The 4-arg signature is dropped so named-arg
--    callers land on this version (both new params have defaults).
-- ============================================================================

drop function if exists public.finalize_transfer(uuid, jsonb, uuid, jsonb);

create or replace function public.finalize_transfer(
  p_transfer_id uuid,
  p_received jsonb,
  p_employee_id uuid,
  p_unit_receipts jsonb default null,
  p_confirm_short boolean default false
)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_actor uuid;
  v_t public.transfers%rowtype;
  v_line public.transfer_line_items%rowtype;
  v_recv integer;
  v_pos public.inventory_positions%rowtype;
  v_new_on_hand integer;
  v_release integer;
  v_company uuid;
  -- unit receive state
  v_shipped_ids uuid[];
  v_shipped_count integer;
  v_all_ids uuid[];
  v_open_ids uuid[];
  v_pre_miss_ids uuid[];
  v_open_count integer;
  v_recv_done integer;
  v_recv_new_target integer;
  v_entry jsonb;
  v_recv_ids uuid[];
  v_miss_ids uuid[];
  v_recv_add uuid[];
  v_miss_add uuid[];
  v_all_recv uuid[] := '{}';
  v_all_recv_nums bigint[] := '{}';
  v_missing jsonb := '[]'::jsonb;
  v_assigned_ids uuid[] := '{}';
  v_assigned_all uuid[] := '{}';
  v_assign_failed boolean := false;
  v_assignments jsonb := '[]'::jsonb;
  v_tlu record;
  v_uid uuid;
  v_target text;
  v_journey uuid;
  i integer;
  -- m217: untracked short-receipt handling
  v_short integer;
  v_short_detail text;
  v_short_total integer;
  v_origin_pos public.inventory_positions%rowtype;
  v_sf_id uuid;
begin
  select s.company_id into v_company
  from public.transfers t
  join public.stores s on s.id = t.destination_location_id
  where t.id = p_transfer_id;
  if v_company is null then raise exception 'Transfer not found'; end if;

  v_actor := public.verify_transfer_receiver(p_employee_id,
    (select destination_location_id from public.transfers
      where id = p_transfer_id));

  select * into v_t
  from public.transfers
  where id = p_transfer_id
  for update;

  if v_t.status <> 'in_transit' then
    raise exception 'Only in_transit transfers can be finalized';
  end if;
  if not (public.is_store_visible(v_t.origin_location_id) or public.is_store_visible(v_t.destination_location_id)) then
    raise exception 'Transfer is not visible to this employee';
  end if;

  -- m217: an untracked line received short sends the missing quantity
  -- back to the origin as a "needs check" hold. The receiver must
  -- explicitly confirm that outcome; tracked lines are unchanged —
  -- they already must name each missing unit below.
  if not coalesce(p_confirm_short, false) then
    select string_agg(
             format('%s (%s shipped, %s received)',
                    v_ln.id,
                    v_ln.quantity_shipped,
                    coalesce((p_received ->> v_ln.id::text)::integer,
                             v_ln.quantity_shipped)),
             '; ' order by v_ln.id),
           coalesce(sum(v_ln.quantity_shipped
             - coalesce((p_received ->> v_ln.id::text)::integer,
                        v_ln.quantity_shipped)), 0)
      into v_short_detail, v_short_total
    from public.transfer_line_items v_ln
    where v_ln.transfer_id = p_transfer_id
      and not public.is_unit_tracked(v_ln.variant_id)
      and coalesce((p_received ->> v_ln.id::text)::integer,
                   v_ln.quantity_shipped) < v_ln.quantity_shipped;
    if v_short_total > 0 then
      raise exception
        'Short receipt needs confirmation: % unit(s) not received: %',
        v_short_total, v_short_detail;
    end if;
  end if;

  for v_line in
    select * from public.transfer_line_items where transfer_id = p_transfer_id for update
  loop
    if p_received is null or not (p_received ? v_line.id::text) then
      v_recv := v_line.quantity_shipped;
    else
      v_recv := (p_received ->> v_line.id::text)::integer;
    end if;

    if v_recv is null or v_recv < 0 or v_recv > v_line.quantity_shipped then
      raise exception 'Invalid received quantity for line %', v_line.id;
    end if;

    perform pg_advisory_xact_lock(
      hashtextextended(v_line.variant_id::text || ':' || v_t.destination_location_id::text || ':Prime', 7137)
    );

    select * into v_pos
    from public.inventory_positions
    where variant_id = v_line.variant_id
      and location_id = v_t.destination_location_id
      and disposition = 'Prime'
      and sublocation_id is null
    for update;

    if not found then
      insert into public.inventory_positions (
        variant_id, location_id, sublocation_id, disposition,
        on_hand_quantity, committed_quantity
      ) values (
        v_line.variant_id, v_t.destination_location_id, null, 'Prime',
        v_recv, 0
      ) returning * into v_pos;
    else
      v_new_on_hand := v_pos.on_hand_quantity + v_recv;
      update public.inventory_positions
        set on_hand_quantity = v_new_on_hand,
            updated_at = now()
      where id = v_pos.id;
    end if;

    insert into public.stock_ledger_entries (
      variant_id, location_id, disposition, quantity_delta,
      reason, reference_type, actor_id
    ) values (
      v_line.variant_id, v_t.destination_location_id, 'Prime', v_recv,
      'transfer_receive', 'transfer_line_item', v_actor::text
    );

    -- Release whatever remains of the approval-time reservation at the
    -- origin: ship already released committed_released_qty.
    v_release := v_line.quantity_requested - v_line.committed_released_qty;
    perform pg_advisory_xact_lock(
      hashtextextended(v_line.variant_id::text || ':' || v_t.origin_location_id::text || ':Prime', 7137)
    );
    update public.inventory_positions
      set committed_quantity = greatest(0, committed_quantity - v_release),
          updated_at = now()
    where variant_id = v_line.variant_id
      and location_id = v_t.origin_location_id
      and disposition = 'Prime'
      and sublocation_id is null;

    update public.transfer_line_items
      set quantity_received = v_recv
    where id = v_line.id;

    -- Stock just arrived at the destination; wake any Journey waiting on it.
    perform public.evaluate_pending_inventory_for_variant(
      v_line.variant_id, v_t.destination_location_id
    );

    -- m217: untracked short receipt — the unreceived quantity returns to
    -- the ORIGIN Prime position as a "needs check" hold: physical goes
    -- up by the shortfall but committed goes up with it, so ATS is
    -- unchanged and it cannot sell until verified. (Confirmed above;
    -- reaching here means p_confirm_short was true or nothing is short.)
    v_short := v_line.quantity_shipped - v_recv;
    if v_short > 0 and not public.is_unit_tracked(v_line.variant_id) then
      perform pg_advisory_xact_lock(
        hashtextextended(v_line.variant_id::text || ':' || v_t.origin_location_id::text || ':Prime', 7137)
      );

      select * into v_origin_pos
      from public.inventory_positions
      where variant_id = v_line.variant_id
        and location_id = v_t.origin_location_id
        and disposition = 'Prime'
        and sublocation_id is null
      for update;

      if not found then
        insert into public.inventory_positions (
          variant_id, location_id, sublocation_id, disposition,
          on_hand_quantity, committed_quantity
        ) values (
          v_line.variant_id, v_t.origin_location_id, null, 'Prime',
          v_short, v_short
        ) returning * into v_origin_pos;
      else
        update public.inventory_positions
          set on_hand_quantity = v_origin_pos.on_hand_quantity + v_short,
              committed_quantity = v_origin_pos.committed_quantity + v_short,
              updated_at = now()
        where id = v_origin_pos.id;
      end if;

      insert into public.stock_ledger_entries (
        variant_id, location_id, disposition, quantity_delta,
        reason, reference_type, actor_id
      ) values (
        v_line.variant_id, v_t.origin_location_id, 'Prime', v_short,
        'transfer_shortfall_return', 'transfer_line_item', v_actor::text
      );

      insert into public.transfer_shortfalls (
        company_id, transfer_id, transfer_line_item_id, variant_id,
        origin_location_id, destination_location_id, quantity, status,
        created_by
      ) values (
        v_company, p_transfer_id, v_line.id, v_line.variant_id,
        v_t.origin_location_id, v_t.destination_location_id, v_short,
        'open', v_actor
      ) returning id into v_sf_id;

      insert into public.audit_events (
        company_id, actor_type, actor_employee_id, entity_type,
        entity_id, event_type, after
      ) values (
        v_company, 'EMPLOYEE', v_actor, 'transfer_shortfall', v_sf_id,
        'TRANSFER_SHORTFALL_OPEN',
        jsonb_build_object(
          'transfer_id', p_transfer_id,
          'transfer_line_item_id', v_line.id,
          'variant_id', v_line.variant_id,
          'origin_location_id', v_t.origin_location_id,
          'destination_location_id', v_t.destination_location_id,
          'quantity', v_short));
    end if;

    -- ---- unit-level receive / missing (picked lines only) -------------
    if public.is_unit_tracked(v_line.variant_id) then
      -- Every pick row left on this line IS a shipped unit: ship deletes
      -- the rows of units that stayed behind. Rows may already be resolved
      -- (received_at / missing_at set by an earlier mark_transfer_unit_missing).
      select array_agg(tlu.unit_id order by tlu.unit_number),
             count(*)
        into v_shipped_ids, v_shipped_count
      from public.transfer_line_units tlu
      where tlu.transfer_line_item_id = v_line.id;

      if v_shipped_ids is not null then
        if v_shipped_count <> v_line.quantity_shipped then
          raise exception
            'Unit/quantity mismatch on line %: % units in flight vs % shipped',
            v_line.id, v_shipped_count, v_line.quantity_shipped;
        end if;

        select coalesce(array_agg(tlu.unit_id), '{}'),
               coalesce(array_agg(tlu.unit_id) filter (
                 where tlu.received_at is null and tlu.missing_at is null), '{}'),
               coalesce(array_agg(tlu.unit_id) filter (
                 where tlu.missing_at is not null), '{}'),
               count(*) filter (where tlu.received_at is not null)
          into v_all_ids, v_open_ids, v_pre_miss_ids, v_recv_done
        from public.transfer_line_units tlu
        where tlu.transfer_line_item_id = v_line.id;

        v_open_count := coalesce(array_length(v_open_ids, 1), 0);
        v_recv_new_target := v_recv - v_recv_done;
        if v_recv_new_target < 0 or v_recv_new_target > v_open_count then
          raise exception
            'Line %: % already resolved, % still open — cannot receive %',
            v_line.id, v_shipped_count - v_open_count, v_open_count, v_recv;
        end if;

        v_entry := null;
        if p_unit_receipts is not null then
          select p into v_entry
          from jsonb_array_elements(p_unit_receipts) p
          where (p ->> 'line_item_id')::uuid = v_line.id
          limit 1;
        end if;

        v_recv_ids := null; v_miss_ids := null;
        if v_entry is not null then
          select coalesce(array_agg(x::uuid), '{}') into v_recv_ids
          from jsonb_array_elements_text(
            coalesce(v_entry -> 'received_unit_ids', '[]'::jsonb)) x;
          select coalesce(array_agg(x::uuid), '{}') into v_miss_ids
          from jsonb_array_elements_text(
            coalesce(v_entry -> 'missing_unit_ids', '[]'::jsonb)) x;
          if coalesce(jsonb_array_length(v_entry -> 'received_unit_numbers'), 0) > 0 then
            select coalesce(array_agg(u.id), '{}') into v_recv_add
            from public.units u
            where u.unit_number in (
              select n::bigint
                from jsonb_array_elements_text(
                  v_entry -> 'received_unit_numbers') n)
              and u.id = any (v_open_ids);
            v_recv_ids := v_recv_ids || v_recv_add;
          end if;
          if coalesce(jsonb_array_length(v_entry -> 'missing_unit_numbers'), 0) > 0 then
            select coalesce(array_agg(u.id), '{}') into v_miss_add
            from public.units u
            where u.unit_number in (
              select n::bigint
                from jsonb_array_elements_text(
                  v_entry -> 'missing_unit_numbers') n)
              and u.id = any (v_open_ids);
            v_miss_ids := v_miss_ids || v_miss_add;
          end if;
        end if;

        -- Normalize over the OPEN set: whichever lists were given, derive
        -- the other side. Nothing is ever guessed; a short count with no
        -- entry is an error, and a RESERVED unit is never defaulted.
        if v_recv_ids is null and v_miss_ids is null then
          if v_recv_new_target <> v_open_count then
            raise exception
              'Line % is short % units — staff must name which units are missing',
              v_line.id, v_open_count - v_recv_new_target;
          end if;
          v_recv_ids := v_open_ids;
          v_miss_ids := '{}';
        else
          v_recv_ids := coalesce(v_recv_ids, '{}');
          v_miss_ids := coalesce(v_miss_ids, '{}');
          if v_recv_ids = '{}' and v_miss_ids <> '{}' then
            select coalesce(array_agg(u), '{}') into v_recv_ids
            from unnest(v_open_ids) u
            where not (u = any (v_miss_ids));
          elsif v_miss_ids = '{}' and v_recv_ids <> '{}' then
            select coalesce(array_agg(u), '{}') into v_miss_ids
            from unnest(v_open_ids) u
            where not (u = any (v_recv_ids));
          end if;
          select coalesce(array_agg(distinct x), '{}') into v_recv_ids
          from unnest(v_recv_ids) x;
          select coalesce(array_agg(distinct x), '{}') into v_miss_ids
          from unnest(v_miss_ids) x;
          if exists (select 1 from unnest(v_recv_ids || v_miss_ids) e
                     group by e having count(*) > 1)
             or exists (select 1 from unnest(v_recv_ids) r
                        where not (r = any (v_open_ids)))
             or exists (select 1 from unnest(v_miss_ids) m
                        where not (m = any (v_open_ids))) then
            raise exception
              'Receive/missing unit lists for line % must be disjoint subsets of the shipped units',
              v_line.id;
          end if;
          if coalesce(array_length(v_recv_ids, 1), 0) <> v_recv_new_target
             or coalesce(array_length(v_miss_ids, 1), 0)
                <> v_open_count - v_recv_new_target then
            raise exception
              'Line %: received + missing units must cover the open units (% received, % missing expected)',
              v_line.id, v_recv_new_target, v_open_count - v_recv_new_target;
          end if;
        end if;

        -- Units already marked missing before finalize join the result.
        for v_tlu in
          select tlu.unit_id, tlu.unit_number, tlu.missing_reason
          from public.transfer_line_units tlu
          where tlu.transfer_line_item_id = v_line.id
            and tlu.missing_at is not null
        loop
          v_missing := v_missing || jsonb_build_object(
            'unit_id', v_tlu.unit_id,
            'unit_number', v_tlu.unit_number,
            'transfer_line_item_id', v_line.id,
            'variant_id', v_line.variant_id,
            'reason', v_tlu.missing_reason);
        end loop;

        -- Move newly received units to the destination.
        for i in 1..coalesce(array_length(v_recv_ids, 1), 0) loop
          v_uid := v_recv_ids[i];
          select case when tlu.picked_status = 'RESERVED'
                      then 'RESERVED' else 'STOCK' end,
                 (select jir.journey_id
                    from public.journey_inventory_requirements jir
                   where jir.id = tlu.picked_requirement_id)
            into v_target, v_journey
          from public.transfer_line_units tlu
          where tlu.unit_id = v_uid
            and tlu.transfer_line_item_id = v_line.id;
          perform public.move_unit(v_uid, v_target, v_t.destination_location_id,
            jsonb_build_object(
              'transfer_id', p_transfer_id,
              'event_type', 'UNIT_RECEIVED',
              'journey_id', v_journey));
          -- A customer-bound unit whose order was cancelled/quoted/superseded
          -- while it was on the truck arrives as ordinary STOCK: release it
          -- through the standard RESERVED -> STOCK path (clears assignment).
          if v_target = 'RESERVED' and not exists (
               select 1
               from public.units u2
               join public.journey_inventory_requirements jr2
                 on jr2.id = u2.assigned_requirement_id
               join public.sleep_journeys sj2 on sj2.id = jr2.journey_id
               where u2.id = v_uid
                 and sj2.cancelled_at is null
                 and sj2.current_state <> 'Quoted'
                 and jr2.status not in ('cancelled', 'superseded')) then
            perform public.move_unit(v_uid, 'STOCK', null, '{}'::jsonb);
          end if;
          update public.transfer_line_units
            set received_at = now(), received_by = v_actor
          where unit_id = v_uid and transfer_line_item_id = v_line.id;
          v_all_recv := v_all_recv || v_uid;
          v_all_recv_nums := v_all_recv_nums || (
            select unit_number from public.units where id = v_uid);
        end loop;

        -- Move newly missing units to MISSING with an audit trail.
        for i in 1..coalesce(array_length(v_miss_ids, 1), 0) loop
          v_uid := v_miss_ids[i];
          perform public.move_unit(v_uid, 'MISSING', null,
            jsonb_build_object(
              'transfer_id', p_transfer_id,
              'event_type', 'UNIT_MISSING',
              'reason', coalesce(v_entry ->> 'missing_reason',
                                 'not received')));
          update public.transfer_line_units
            set missing_at = now(), missing_by = v_actor,
                missing_reason = coalesce(v_entry ->> 'missing_reason',
                                          'not received')
          where unit_id = v_uid and transfer_line_item_id = v_line.id;
          v_missing := v_missing || jsonb_build_object(
            'unit_id', v_uid,
            'unit_number', (select unit_number from public.units where id = v_uid),
            'transfer_line_item_id', v_line.id,
            'variant_id', v_line.variant_id,
            'reason', coalesce(v_entry ->> 'missing_reason', 'not received'));
          insert into public.audit_events (
            company_id, actor_type, actor_employee_id, entity_type,
            entity_id, event_type, after
          ) values (
            v_company, 'EMPLOYEE', v_actor, 'transfer_line_unit',
            (select id from public.transfer_line_units
              where unit_id = v_uid and transfer_line_item_id = v_line.id),
            'TRANSFER_UNIT_MISSING',
            jsonb_build_object('unit_id', v_uid, 'transfer_id', p_transfer_id,
              'reason', coalesce(v_entry ->> 'missing_reason', 'not received')));
        end loop;

        -- Arriving STOCK units may fill waiting orders at the destination.
        if v_recv_ids <> '{}' then
          begin
            select public.assign_received_units_to_orders(
              v_recv_ids, v_line.variant_id,
              v_t.destination_location_id, v_company)
            into v_assigned_ids;
            v_assigned_all := v_assigned_all
              || coalesce(v_assigned_ids, '{}');
          exception when others then
            v_assign_failed := true;
            insert into public.audit_events (
              company_id, actor_type, entity_type, entity_id,
              event_type, after
            ) values (
              v_company, 'SYSTEM', 'transfer_line_item', v_line.id,
              'UNIT_ORDER_ASSIGN_FAILED',
              jsonb_build_object('error', sqlerrm,
                'variant_id', v_line.variant_id,
                'location_id', v_t.destination_location_id));
          end;
        end if;
      end if;
    end if;
  end loop;

  -- Same assignment result shape as receive_purchase_order_line.
  if v_all_recv <> '{}' or v_assigned_ids <> '{}' then
    select coalesce(jsonb_agg(jsonb_build_object(
        'unit_id', u.id,
        'unit_number', u.unit_number,
        'journey_id', jir.journey_id,
        'journey_number', sj.journey_number,
        'customer_name', nullif(trim(concat_ws(' ', c.first_name, c.last_name)), ''),
        'requirement_id', jir.id
      ) order by u.unit_number), '[]'::jsonb)
    into v_assignments
    from public.units u
    join public.journey_inventory_requirements jir
      on jir.id = u.assigned_requirement_id
    join public.sleep_journeys sj on sj.id = jir.journey_id
    join public.customers c on c.id = sj.customer_id
    where u.id = any(v_all_recv || v_assigned_all);
  end if;

  update public.transfers
    set status = 'finalized',
        finalized_at = now(),
        finalized_by = v_actor
  where id = p_transfer_id;

  return jsonb_build_object(
    'received_unit_ids', v_all_recv,
    'unit_numbers', v_all_recv_nums,
    'assignments', v_assignments,
    'missing_units', v_missing,
    'assign_failed', v_assign_failed);
end;
$$;

grant execute on function public.finalize_transfer(uuid, jsonb, uuid, jsonb, boolean)
  to authenticated;
revoke execute on function public.finalize_transfer(uuid, jsonb, uuid, jsonb, boolean)
  from public, anon;


-- ============================================================================
-- 3. reconcile_committed_shortfall — 084 definition verbatim plus the
--    shortfall-first release loop (marked m217). Internal: stays revoked.
-- ============================================================================

create or replace function public.reconcile_committed_shortfall(
  p_variant_id uuid,
  p_location_id uuid,
  p_reason text,
  p_correlation uuid
)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_pos public.inventory_positions%rowtype;
  v_deficit integer;
  v_req record;
  v_employee uuid;
  v_interaction uuid;
  v_released jsonb := '[]'::jsonb;
  v_unattributed integer := 0;
  -- m217: transfer-shortfall holds release before journey reservations
  v_sf record;
  v_sf_release integer;
  v_company uuid;
begin
  select * into v_pos
  from public.inventory_positions
  where variant_id = p_variant_id
    and location_id = p_location_id
    and disposition = 'Prime'
    and sublocation_id is null
  for update;

  if not found then
    return jsonb_build_object('released', '[]'::jsonb, 'unattributed_units', 0);
  end if;

  v_deficit := v_pos.committed_quantity - v_pos.on_hand_quantity;
  if v_deficit <= 0 then
    return jsonb_build_object('released', '[]'::jsonb, 'unattributed_units', 0);
  end if;

  select e.id into v_employee
  from public.employees e
  where e.auth_user_id = auth.uid();

  select s.company_id into v_company
  from public.stores s
  where s.id = p_location_id;

  -- m217: open transfer_shortfalls are attributed holds. When physical
  -- drops below committed they release BEFORE any journey reservation —
  -- the hold is the reason committed stayed high, so a stock shortage
  -- eats the unverified return before it touches a real order. Only the
  -- deficit amount is released: a shortfall larger than the deficit
  -- stays open with its quantity reduced. The unattributed clear below
  -- can never remove an open hold — a leftover deficit after this loop
  -- means every open shortfall here was already consumed.
  for v_sf in
    select id, quantity
    from public.transfer_shortfalls
    where variant_id = p_variant_id
      and origin_location_id = p_location_id
      and status = 'open'
    order by created_at
  loop
    exit when v_deficit <= 0;

    v_sf_release := least(v_sf.quantity, v_deficit);

    if v_sf_release >= v_sf.quantity then
      update public.transfer_shortfalls
      set status = 'shortage_reconciled',
          resolved_at = now(),
          resolved_by = v_employee
      where id = v_sf.id;
    else
      update public.transfer_shortfalls
      set quantity = quantity - v_sf_release
      where id = v_sf.id;
    end if;

    update public.inventory_positions
    set committed_quantity = committed_quantity - v_sf_release,
        updated_at = now()
    where id = v_pos.id;

    insert into public.stock_ledger_entries (
      variant_id, location_id, disposition, quantity_delta,
      reason, reference_type, actor_id
    ) values (
      p_variant_id, p_location_id, 'Prime', 0,
      'transfer_shortage_reconciled', 'transfer_shortfall', v_employee::text
    );

    insert into public.audit_events (
      company_id, actor_type, actor_employee_id, entity_type,
      entity_id, event_type, after
    ) values (
      v_company,
      case when v_employee is not null then 'EMPLOYEE' else 'SYSTEM' end,
      v_employee, 'transfer_shortfall', v_sf.id,
      'TRANSFER_SHORTAGE_RECONCILED',
      jsonb_build_object(
        'transfer_shortfall_id', v_sf.id,
        'variant_id', p_variant_id,
        'location_id', p_location_id,
        'released_quantity', v_sf_release,
        'reason', coalesce(p_reason, 'stock reduced below committed'),
        'correlation_id', p_correlation));

    v_deficit := v_deficit - v_sf_release;
  end loop;

  for v_req in
    -- Derived table: ORDER BY may not reference a select-list alias inside
    -- an expression, so delivery_date is materialized as a real column of q.
    select q.*
    from (
      select
        jir.id, jir.journey_id, jir.quantity_reserved, jir.created_at,
        sj.current_state, sj.assigned_employee_id,
        (select (je.event_data ->> 'delivery_date')::date
         from public.journey_events je
         where je.journey_id = sj.id
           and je.event_type = 'delivery_scheduled'
         order by je.created_at desc
         limit 1) as delivery_date
      from public.journey_inventory_requirements jir
      join public.sleep_journeys sj on sj.id = jir.journey_id
      where jir.variant_id = p_variant_id
        and jir.location_id = p_location_id
        and jir.status = 'ready'
        and jir.quantity_reserved > 0
        and sj.cancelled_at is null
        and sj.delivered_at is null
        and sj.current_state in ('Waiting for Inventory', 'Ready to Schedule', 'Scheduled')
    ) q
    order by
      case q.current_state
        when 'Waiting for Inventory' then 0
        when 'Ready to Schedule' then 1
        else 2 end,
      case when q.current_state in ('Waiting for Inventory', 'Ready to Schedule')
           then q.created_at end desc,
      case when q.current_state = 'Scheduled'
           then q.delivery_date end desc nulls last,
      q.created_at desc
  loop
    exit when v_deficit <= 0;

    -- Deterministic journey lock order = the release order above; callers
    -- already hold the variant:location lock so this is variant -> journey,
    -- same as the stock-arrival paths.
    perform pg_advisory_xact_lock(
      hashtextextended(v_req.journey_id::text, 7137)
    );

    -- Re-check under the journey lock: a concurrent release/fulfillment may
    -- have moved the row while we waited.
    if not exists (
      select 1
      from public.journey_inventory_requirements
      where id = v_req.id
        and status = 'ready'
        and quantity_reserved = v_req.quantity_reserved
    ) then
      continue;
    end if;

    update public.journey_inventory_requirements
    set status = 'pending', quantity_reserved = 0
    where id = v_req.id;

    update public.inventory_positions
    set committed_quantity = greatest(0, committed_quantity - v_req.quantity_reserved),
        updated_at = now()
    where id = v_pos.id;

    v_deficit := v_deficit - v_req.quantity_reserved;

    -- State moves via the event trigger, not a direct update: Scheduled and
    -- Ready to Schedule both land on Waiting for Inventory. The
    -- delivery_scheduled event stays in history unmodified. Journeys
    -- already in Waiting for Inventory get no event — their state does not
    -- change — and no follow-up, since no customer promise was broken.
    if v_req.current_state <> 'Waiting for Inventory' then
      insert into public.journey_events (journey_id, event_type, event_data, triggered_by)
      values (
        v_req.journey_id,
        'inventory_required',
        jsonb_build_object(
          'automated', true,
          'requirements_ready', false,
          'reason', coalesce(p_reason, 'stock reduced below committed'),
          'correlation_id', p_correlation,
          'released_quantity', v_req.quantity_reserved,
          'released_from_state', v_req.current_state),
        'system'
      );
    end if;

    -- Timeline entry: who reduced the stock and why.
    insert into public.journey_interactions (
      journey_id, customer_id, interaction_type, channel, direction,
      topic, summary, created_by_employee_id, source_domain, source_record_id,
      is_internal
    )
    select
      v_req.journey_id, sj.customer_id, 'internal_note', 'internal', 'internal',
      'inventory_eta',
      'Stock reduced below committed: ' || v_req.quantity_reserved
        || ' reserved unit(s) released'
        || case when v_req.current_state = 'Waiting for Inventory'
             then ' (journey already in Waiting for Inventory; no state change).'
             else ' and the journey moved back to Waiting for Inventory.'
           end
        || coalesce(' Reason: ' || btrim(p_reason) || '.', ''),
      v_employee, 'inventory', v_req.id, true
    from public.sleep_journeys sj
    where sj.id = v_req.journey_id
    returning id into v_interaction;

    if v_req.current_state <> 'Waiting for Inventory' then
      insert into public.follow_ups (
        journey_id, employee_id, type, due_at, notes, method,
        journey_interaction_id, idempotency_key
      ) values (
        v_req.journey_id,
        v_req.assigned_employee_id,
        'inventory_shortage',
        now(),
        case when v_req.current_state = 'Scheduled'
          then 'Delivery on '
               || coalesce(to_char(v_req.delivery_date, 'Mon DD, YYYY'),
                           'the scheduled date')
               || ' cannot happen: inventory was off. Call the customer.'
          else 'Reserved stock was pulled and this journey is back to Waiting for Inventory. Tell the customer if they were told it was ready.'
        end,
        'phone',
        v_interaction,
        'inventory_shortage:' || v_req.id::text || ':'
          || coalesce(p_correlation::text, 'none')
      )
      on conflict (idempotency_key) where idempotency_key is not null
      do nothing;
    end if;

    v_released := v_released || jsonb_build_object(
      'journey_id', v_req.journey_id,
      'requirement_id', v_req.id,
      'current_state', v_req.current_state,
      'already_waiting', v_req.current_state = 'Waiting for Inventory',
      'quantity_released', v_req.quantity_reserved,
      'delivery_date', v_req.delivery_date);
  end loop;

  -- Reserved units left over after every journey-held reservation has been
  -- released are unattributed (fulfilled/cancelled journeys, legacy rows).
  -- Clear them so committed never exceeds what is physically on hand.
  if v_deficit > 0 then
    update public.inventory_positions
    set committed_quantity = greatest(0, on_hand_quantity),
        updated_at = now()
    where id = v_pos.id;
    v_unattributed := v_deficit;
  end if;

  return jsonb_build_object(
    'released', v_released,
    'unattributed_units', v_unattributed
  );
end;
$$;

revoke execute on function public.reconcile_committed_shortfall(uuid, uuid, text, uuid)
  from public, anon, authenticated;

-- ============================================================================
-- 4. preview_committed_shortfall — 084 definition verbatim plus the same
--    shortfall subtraction so the dialog shows exactly what the reconcile
--    will do.
-- ============================================================================

create or replace function public.preview_committed_shortfall(
  p_variant_id uuid,
  p_location_id uuid,
  p_new_on_hand integer
)
returns jsonb
language plpgsql
stable
security definer
set search_path = public
as $$
declare
  v_committed integer;
  v_deficit integer;
  v_items jsonb;
  v_total_reserved integer;
  v_unattributed integer;
  v_shortfall_qty integer;
begin
  if not public.is_store_visible(p_location_id) then
    return jsonb_build_object('items', '[]'::jsonb, 'unattributed_units', 0);
  end if;

  select committed_quantity into v_committed
  from public.inventory_positions
  where variant_id = p_variant_id
    and location_id = p_location_id
    and disposition = 'Prime'
    and sublocation_id is null;

  v_deficit := coalesce(v_committed, 0) - greatest(p_new_on_hand, 0);
  if v_deficit <= 0 then
    return jsonb_build_object('items', '[]'::jsonb, 'unattributed_units', 0);
  end if;

  -- m217: open transfer_shortfalls are attributed holds and release
  -- before any journey reservation, so the deficit the journey list
  -- walks is net of what the holds absorb first — mirrors
  -- reconcile_committed_shortfall.
  select coalesce(sum(quantity), 0)
  into v_shortfall_qty
  from public.transfer_shortfalls
  where variant_id = p_variant_id
    and origin_location_id = p_location_id
    and status = 'open';

  v_deficit := greatest(0, v_deficit - v_shortfall_qty);
  if v_deficit <= 0 then
    return jsonb_build_object('items', '[]'::jsonb, 'unattributed_units', 0);
  end if;

  -- Release order shared with reconcile_committed_shortfall: Waiting for
  -- Inventory first (newest created_at first — releasing their leftover
  -- reservations changes no journey state), then Ready to Schedule (newest
  -- first), then Scheduled (latest delivery date first). will_release
  -- walks the deficit so the UI shows exactly which journeys lose units;
  -- already_waiting flags rows whose journey state stays put.
  with candidates as (
    select
      jir.id as requirement_id,
      sj.id as journey_id,
      (c.first_name || ' ' || c.last_name) as customer_name,
      sj.current_state,
      jir.quantity_reserved,
      jir.created_at,
      (select (je.event_data ->> 'delivery_date')::date
       from public.journey_events je
       where je.journey_id = sj.id
         and je.event_type = 'delivery_scheduled'
       order by je.created_at desc
       limit 1) as delivery_date
    from public.journey_inventory_requirements jir
    join public.sleep_journeys sj on sj.id = jir.journey_id
    join public.customers c on c.id = sj.customer_id
    where jir.variant_id = p_variant_id
      and jir.location_id = p_location_id
      and jir.status = 'ready'
      and jir.quantity_reserved > 0
      and sj.cancelled_at is null
      and sj.delivered_at is null
      and sj.current_state in ('Waiting for Inventory', 'Ready to Schedule', 'Scheduled')
  ),
  running as (
    select
      c.*,
      coalesce(sum(c.quantity_reserved) over (
        order by
          case c.current_state
            when 'Waiting for Inventory' then 0
            when 'Ready to Schedule' then 1
            else 2 end,
          case when c.current_state in ('Waiting for Inventory', 'Ready to Schedule')
               then c.created_at end desc,
          case when c.current_state = 'Scheduled'
               then c.delivery_date end desc nulls last,
          c.created_at desc
        rows between unbounded preceding and 1 preceding
      ), 0) as prior_released
    from candidates c
  )
  select
    coalesce(jsonb_agg(
      jsonb_build_object(
        'journey_id', r.journey_id,
        'requirement_id', r.requirement_id,
        'customer_name', r.customer_name,
        'current_state', r.current_state,
        'quantity_reserved', r.quantity_reserved,
        'delivery_date', r.delivery_date,
        'already_waiting', r.current_state = 'Waiting for Inventory',
        'will_release', r.prior_released < v_deficit
      )
      order by
        case r.current_state
          when 'Waiting for Inventory' then 0
          when 'Ready to Schedule' then 1
          else 2 end,
        case when r.current_state in ('Waiting for Inventory', 'Ready to Schedule')
             then r.created_at end desc,
        case when r.current_state = 'Scheduled'
             then r.delivery_date end desc nulls last,
        r.created_at desc
    ), '[]'::jsonb),
    coalesce(sum(r.quantity_reserved), 0)
  into v_items, v_total_reserved
  from running r;

  -- Reserved units left over after every journey-held reservation is
  -- released are unattributed (cancelled/delivered journeys, legacy rows).
  v_unattributed := greatest(0, v_deficit - coalesce(v_total_reserved, 0));

  return jsonb_build_object(
    'items', v_items,
    'unattributed_units', v_unattributed
  );
end;
$$;

grant execute on function public.preview_committed_shortfall(uuid, uuid, integer)
  to authenticated;


-- ============================================================================
-- 5. resolve_transfer_shortfall — found / not_found. Caller must be the
--    named employee and see the origin store. 'found' releases the hold —
--    any active employee at the origin may do it. 'not_found' writes stock
--    off (shrink), so it keeps the adjust_inventory_position gate (084):
--    owner/admin, or manager when companies.managers_can_adjust_inventory.
-- ============================================================================

create or replace function public.resolve_transfer_shortfall(
  p_shortfall_id uuid,
  p_outcome text,
  p_reason text,
  p_employee_id uuid
)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_emp public.employees%rowtype;
  v_sf public.transfer_shortfalls%rowtype;
  v_allowed boolean := false;
  v_pos_id uuid;
  v_on_hand integer;
  v_committed integer;
  v_written integer := 0;
begin
  if p_employee_id is null then
    raise exception 'Employee id is required';
  end if;

  select * into v_emp from public.employees where id = p_employee_id;
  if not found then
    raise exception 'Employee not found';
  end if;
  if not v_emp.is_active then
    raise exception 'Employee is not active';
  end if;
  if v_emp.auth_user_id is distinct from auth.uid() then
    raise exception 'Employee does not match the authenticated user';
  end if;

  select * into v_sf
  from public.transfer_shortfalls
  where id = p_shortfall_id
  for update;

  if not found then
    raise exception 'Shortfall not found';
  end if;

  -- Company boundary: caller must see the shortfall's origin store.
  if not public.is_store_visible(v_sf.origin_location_id) then
    raise exception 'Transfer is not visible to this employee';
  end if;

  if v_sf.status <> 'open' then
    raise exception 'Shortfall is already resolved';
  end if;

  if p_outcome not in ('found', 'not_found') then
    raise exception 'Outcome must be found or not_found';
  end if;

  -- 'found' is open to any active employee who can see the origin
  -- (checked above). 'not_found' writes stock off — that's shrink, so
  -- it keeps the same gate as adjust_inventory_position: owner/admin
  -- anywhere; manager only when the company allows manager adjustments.
  if p_outcome = 'not_found' then
    if v_emp.role::text in ('owner', 'admin') then
      v_allowed := true;
    elsif v_emp.role::text = 'manager' then
      select coalesce(managers_can_adjust_inventory, false)
      into v_allowed
      from public.companies
      where id = v_sf.company_id;
    end if;
    if not v_allowed then
      raise exception 'Employee is not authorized to adjust inventory';
    end if;
    if p_reason is null or btrim(p_reason) = '' then
      raise exception 'A reason is required to write off a shortfall';
    end if;
  end if;

  perform pg_advisory_xact_lock(
    hashtextextended(v_sf.variant_id::text || ':' || v_sf.origin_location_id::text || ':Prime', 7137)
  );

  select id, on_hand_quantity, committed_quantity
  into v_pos_id, v_on_hand, v_committed
  from public.inventory_positions
  where variant_id = v_sf.variant_id
    and location_id = v_sf.origin_location_id
    and disposition = 'Prime'
    and sublocation_id is null
  for update;

  v_on_hand := coalesce(v_on_hand, 0);
  v_committed := coalesce(v_committed, 0);

  if p_outcome = 'found' then
    -- Stock verified present: release the hold. Physical already counted
    -- the quantity, so ATS rises by the released amount with no on_hand
    -- change.
    if v_pos_id is not null then
      update public.inventory_positions
      set committed_quantity = greatest(0, committed_quantity - v_sf.quantity),
          updated_at = now()
      where id = v_pos_id;
    end if;

    insert into public.stock_ledger_entries (
      variant_id, location_id, disposition, quantity_delta,
      reason, reference_type, actor_id
    ) values (
      v_sf.variant_id, v_sf.origin_location_id, 'Prime', 0,
      'transfer_shortfall_found', 'transfer_shortfall', v_emp.id::text
    );

    update public.transfer_shortfalls
    set status = 'found',
        reason = p_reason,
        resolved_quantity = v_sf.quantity,
        resolved_at = now(),
        resolved_by = v_emp.id
    where id = v_sf.id;

    insert into public.audit_events (
      company_id, actor_type, actor_employee_id, entity_type,
      entity_id, event_type, after
    ) values (
      v_sf.company_id, 'EMPLOYEE', v_emp.id, 'transfer_shortfall', v_sf.id,
      'TRANSFER_SHORTFALL_FOUND',
      jsonb_build_object(
        'transfer_id', v_sf.transfer_id,
        'variant_id', v_sf.variant_id,
        'origin_location_id', v_sf.origin_location_id,
        'quantity', v_sf.quantity,
        'reason', p_reason));

    -- The released quantity is sellable at the origin again; wake any
    -- journey waiting on this variant there.
    perform public.evaluate_pending_inventory_for_variant(
      v_sf.variant_id, v_sf.origin_location_id);
  else
    -- Not found: the presumed stock never existed. Physical drops by
    -- what is actually there to remove; the hold releases in full.
    v_written := least(v_sf.quantity, v_on_hand);
    if v_pos_id is not null then
      update public.inventory_positions
      set on_hand_quantity = on_hand_quantity - v_written,
          committed_quantity = greatest(0, committed_quantity - v_sf.quantity),
          updated_at = now()
      where id = v_pos_id;
    end if;

    insert into public.stock_ledger_entries (
      variant_id, location_id, disposition, quantity_delta,
      reason, reference_type, actor_id
    ) values (
      v_sf.variant_id, v_sf.origin_location_id, 'Prime', -v_written,
      'transfer_shortage_writeoff', 'transfer_shortfall', v_emp.id::text
    );

    update public.transfer_shortfalls
    set status = 'written_off',
        reason = btrim(p_reason),
        resolved_quantity = v_written,
        resolved_at = now(),
        resolved_by = v_emp.id
    where id = v_sf.id;

    insert into public.audit_events (
      company_id, actor_type, actor_employee_id, entity_type,
      entity_id, event_type, after
    ) values (
      v_sf.company_id, 'EMPLOYEE', v_emp.id, 'transfer_shortfall', v_sf.id,
      'TRANSFER_SHORTAGE_WRITEOFF',
      jsonb_build_object(
        'transfer_id', v_sf.transfer_id,
        'variant_id', v_sf.variant_id,
        'origin_location_id', v_sf.origin_location_id,
        'quantity', v_sf.quantity,
        'written_off_quantity', v_written,
        'reason', btrim(p_reason)));
  end if;

  return jsonb_build_object(
    'shortfall_id', v_sf.id,
    'status', case when p_outcome = 'found' then 'found' else 'written_off' end,
    'written_off_quantity', v_written);
end;
$$;

revoke execute on function public.resolve_transfer_shortfall(uuid, text, text, uuid)
  from public, anon;
grant execute on function public.resolve_transfer_shortfall(uuid, text, text, uuid)
  to authenticated, service_role;

-- ============================================================================
-- 6. get_origin_shortfall_alert — open shortfalls at origin stores the
--    caller can see (optionally narrowed to one store).
-- ============================================================================

create or replace function public.get_origin_shortfall_alert(
  p_store_id uuid default null
)
returns jsonb
language plpgsql
stable
security definer
set search_path = public
as $$
declare
  v_items jsonb;
  v_count integer;
  v_eligible boolean;
  v_store_name text;
  v_emp_role text;
  v_caller_company uuid;
  v_can_write_off boolean := false;
begin
  -- Real employee, and the store (when given) must be one they can see.
  select e.role::text, s.company_id
  into v_emp_role, v_caller_company
  from public.employees e
  join public.stores s on s.id = e.home_store_id
  where e.auth_user_id = auth.uid();

  v_eligible := v_emp_role is not null
    and (p_store_id is null or public.is_store_visible(p_store_id));

  -- Write-off capability = the same gate resolve_transfer_shortfall
  -- applies to 'not_found': owner/admin, or manager when the caller's
  -- company enables manager inventory adjustments.
  if v_emp_role in ('owner', 'admin') then
    v_can_write_off := true;
  elsif v_emp_role = 'manager' then
    select coalesce(c.managers_can_adjust_inventory, false)
    into v_can_write_off
    from public.companies c
    where c.id = v_caller_company;
  end if;

  if not v_eligible then
    return jsonb_build_object(
      'eligible', false, 'store_id', p_store_id,
      'store_name', null, 'items', '[]'::jsonb, 'count', 0,
      'can_write_off', false);
  end if;

  select s.name into v_store_name
  from public.stores s where s.id = p_store_id;

  select coalesce(jsonb_agg(jsonb_build_object(
      'shortfall_id', sf.id,
      'variant_id', sf.variant_id,
      'item_name', prod.item_name,
      'quantity', sf.quantity,
      'transfer_id', sf.transfer_id,
      'reference_code', t.reference_code,
      'origin_location_id', sf.origin_location_id,
      'destination_name', dst.name,
      'created_at', sf.created_at
    ) order by sf.created_at), '[]'::jsonb),
    count(*)
  into v_items, v_count
  from public.transfer_shortfalls sf
  join public.products prod on prod.id = sf.variant_id
  join public.transfers t on t.id = sf.transfer_id
  join public.stores dst on dst.id = sf.destination_location_id
  where sf.status = 'open'
    and public.is_store_visible(sf.origin_location_id)
    and (p_store_id is null or sf.origin_location_id = p_store_id);

  return jsonb_build_object(
    'eligible', true,
    'store_id', p_store_id,
    'store_name', v_store_name,
    'items', v_items,
    'count', v_count,
    'can_write_off', v_can_write_off);
end;
$$;

revoke execute on function public.get_origin_shortfall_alert(uuid)
  from public, anon;
grant execute on function public.get_origin_shortfall_alert(uuid)
  to authenticated, service_role;

-- ============================================================================
-- 7. Closing assertions
-- ============================================================================

do $$
begin
  if to_regclass('public.transfer_shortfalls') is null then
    raise exception 'm217: transfer_shortfalls table missing';
  end if;
  if to_regprocedure('public.finalize_transfer(uuid,jsonb,uuid,jsonb)') is not null then
    raise exception 'm217: old 4-arg finalize_transfer still present';
  end if;
  if to_regprocedure('public.finalize_transfer(uuid,jsonb,uuid,jsonb,boolean)') is null then
    raise exception 'm217: 5-arg finalize_transfer missing';
  end if;
  if position('p_confirm_short' in pg_get_functiondef(
       'public.finalize_transfer(uuid,jsonb,uuid,jsonb,boolean)'::regprocedure)) = 0 then
    raise exception 'm217: finalize_transfer is missing p_confirm_short';
  end if;
  if position('transfer_shortfalls' in pg_get_functiondef(
       'public.reconcile_committed_shortfall(uuid,uuid,text,uuid)'::regprocedure)) = 0 then
    raise exception 'm217: reconcile_committed_shortfall is missing the shortfall release';
  end if;
  if not has_function_privilege('authenticated',
       'public.resolve_transfer_shortfall(uuid,text,text,uuid)', 'execute')
     or not has_function_privilege('service_role',
       'public.resolve_transfer_shortfall(uuid,text,text,uuid)', 'execute')
     or not has_function_privilege('authenticated',
       'public.get_origin_shortfall_alert(uuid)', 'execute')
     or not has_function_privilege('service_role',
       'public.get_origin_shortfall_alert(uuid)', 'execute')
     or not has_function_privilege('authenticated',
       'public.finalize_transfer(uuid,jsonb,uuid,jsonb,boolean)', 'execute')
  then
    raise exception 'm217: function grants wrong';
  end if;
  if has_function_privilege('anon',
       'public.resolve_transfer_shortfall(uuid,text,text,uuid)', 'execute')
     or has_function_privilege('anon',
       'public.get_origin_shortfall_alert(uuid)', 'execute')
     or has_function_privilege('anon',
       'public.finalize_transfer(uuid,jsonb,uuid,jsonb,boolean)', 'execute')
  then
    raise exception 'm217: anon must not execute shortfall functions';
  end if;

  -- Table surface: authenticated gets SELECT only — write privileges
  -- (including TRUNCATE, which RLS cannot block) must be gone; anon
  -- gets nothing at all.
  if not has_table_privilege('authenticated', 'public.transfer_shortfalls', 'select')
     or has_table_privilege('authenticated', 'public.transfer_shortfalls', 'insert')
     or has_table_privilege('authenticated', 'public.transfer_shortfalls', 'update')
     or has_table_privilege('authenticated', 'public.transfer_shortfalls', 'delete')
     or has_table_privilege('authenticated', 'public.transfer_shortfalls', 'truncate')
     or has_table_privilege('anon', 'public.transfer_shortfalls', 'select')
  then
    raise exception 'm217: transfer_shortfalls table privileges wrong';
  end if;
end $$;
