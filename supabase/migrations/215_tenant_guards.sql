-- 215: tenant guards — close the authenticated surface on internal
-- security-definer functions, and add the missing company-visibility
-- guard inside pick_transfer_units.
--
-- Audit: a signed-in user of company A can call each of the 14
-- functions below with a company B id and read or change B's data.
-- Earlier migrations revoked authenticated/anon on several of them, but
-- a later drop+create (which restores the built-in PUBLIC execute
-- grant) or an explicit re-grant reopened the door. Every revoke here
-- names public, anon AND authenticated so the hole stays shut no
-- matter which grant path left it open.
--
-- Safe because: all 14 are internal. No client call site, no RLS
-- policy, no view, and no non-security-definer function calls them;
-- only other security-definer server functions do, and those execute
-- as the function owner, whose EXECUTE is not affected by these
-- revokes. Claude tested the exact bytes in real Postgres: revoking
-- direct execute leaves nested calls and all regression suites intact.
-- The client never calls any of them directly, so nothing user-facing
-- changes. service_role keeps execute explicitly (it is not implied
-- by the PUBLIC grant once PUBLIC is revoked).
--
-- pick_transfer_units is the one exception: the client DOES call it,
-- so instead of a revoke it gets the same visibility guard every
-- other transfer function already has — is_store_visible on origin or
-- destination, same exception wording (migration 115 body verbatim
-- plus that guard).

-- ============================================================================
-- 1. Revoke direct execute on the 14 internal functions.
--    Idempotent: revoking a grant that does not exist is a no-op.
-- ============================================================================

revoke execute on function public.consume_journey_inventory_on_delivery(uuid)
  from public, anon, authenticated;
grant execute on function public.consume_journey_inventory_on_delivery(uuid)
  to service_role;

revoke execute on function public.reevaluate_journey_balance(uuid, boolean)
  from public, anon, authenticated;
grant execute on function public.reevaluate_journey_balance(uuid, boolean)
  to service_role;

revoke execute on function public.rebuild_journey_inventory_reservations(uuid)
  from public, anon, authenticated;
grant execute on function public.rebuild_journey_inventory_reservations(uuid)
  to service_role;

revoke execute on function public.release_journey_inventory(uuid)
  from public, anon, authenticated;
grant execute on function public.release_journey_inventory(uuid)
  to service_role;

revoke execute on function public.supersede_journey_inventory_reservations(uuid)
  from public, anon, authenticated;
grant execute on function public.supersede_journey_inventory_reservations(uuid)
  to service_role;

revoke execute on function public.evaluate_journey_inventory(uuid)
  from public, anon, authenticated;
grant execute on function public.evaluate_journey_inventory(uuid)
  to service_role;

revoke execute on function public.evaluate_pending_inventory_for_variant(uuid, uuid)
  from public, anon, authenticated;
grant execute on function public.evaluate_pending_inventory_for_variant(uuid, uuid)
  to service_role;

revoke execute on function public.ensure_written_sale_established(uuid, uuid)
  from public, anon, authenticated;
grant execute on function public.ensure_written_sale_established(uuid, uuid)
  to service_role;

revoke execute on function public.ready_order_hold(uuid)
  from public, anon, authenticated;
grant execute on function public.ready_order_hold(uuid)
  to service_role;

revoke execute on function public.delivery_contact_key_state(uuid, uuid, text, uuid)
  from public, anon, authenticated;
grant execute on function public.delivery_contact_key_state(uuid, uuid, text, uuid)
  to service_role;

revoke execute on function public.quarantine_area_for(uuid)
  from public, anon, authenticated;
grant execute on function public.quarantine_area_for(uuid)
  to service_role;

revoke execute on function public.resolve_journey_inventory_location(uuid)
  from public, anon, authenticated;
grant execute on function public.resolve_journey_inventory_location(uuid)
  to service_role;

revoke execute on function public.exchange_child_open_for_lines(uuid)
  from public, anon, authenticated;
grant execute on function public.exchange_child_open_for_lines(uuid)
  to service_role;

revoke execute on function public.journey_amount_due(uuid)
  from public, anon, authenticated;
grant execute on function public.journey_amount_due(uuid)
  to service_role;

-- Deliberately NOT revoked: journey_amount_due_cents, business_today,
-- is_unit_tracked, company_week_start_date — the client or RLS
-- policies call those directly.

-- ============================================================================
-- 2. pick_transfer_units — client calls this one, so it gets the guard
--    inside the function instead. Body is the migration-115 definition
--    verbatim with the visibility check inserted right after the
--    transfer row is loaded and found (same test and wording as
--    mark_transfer_in_transit 116, finalize_transfer 116/117,
--    cancel_transfer 118, confirm_transfer_receipt 120 and
--    preview_transfer_units 115).
-- ============================================================================

create or replace function public.pick_transfer_units(
  p_transfer_id uuid,
  p_picks jsonb,
  p_employee_id uuid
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
  v_pick record;
  v_unit record;
  v_uid uuid;
  v_ids uuid[];
  v_expected integer;
  v_count integer;
  v_result jsonb := '[]'::jsonb;
begin
  v_actor := public.verify_transfer_approver(p_employee_id);

  select * into v_t from public.transfers
  where id = p_transfer_id for update;
  if not found then raise exception 'Transfer not found'; end if;

  -- Company boundary: caller must see the origin or the destination.
  if not (public.is_store_visible(v_t.origin_location_id)
          or public.is_store_visible(v_t.destination_location_id)) then
    raise exception 'Transfer is not visible to this employee';
  end if;

  if v_t.status <> 'pending' then
    raise exception 'Units can only be picked while the transfer is pending';
  end if;

  -- Re-pick replaces the whole set: delete first so overrides are clean.
  delete from public.transfer_line_units where transfer_id = p_transfer_id;

  for v_line in
    select * from public.transfer_line_items
    where transfer_id = p_transfer_id
  loop
    if not public.is_unit_tracked(v_line.variant_id) then
      continue;
    end if;

    -- Resolve this line's pick: explicit ids from p_picks, else auto.
    v_ids := null;
    if p_picks is not null then
      select array_agg(x::uuid) into v_ids
      from jsonb_array_elements_text(
        coalesce(
          (select p -> 'unit_ids'
             from jsonb_array_elements(p_picks) p
            where (p ->> 'line_item_id')::uuid = v_line.id
            limit 1),
          '[]'::jsonb)) x;
    end if;

    if v_ids is null then
      select array_agg(unit_id order by ord) into v_ids from (
        select c.unit_id, row_number() over (
                 order by c.is_order_bound desc, c.unit_number) as ord
        from public.transfer_line_unit_candidates(v_line.id) c
        limit v_line.quantity_requested
      ) s;
    end if;

    v_count := coalesce(array_length(v_ids, 1), 0);
    if v_count <> v_line.quantity_requested then
      raise exception
        'Line % needs % units picked, got % (only % eligible units at origin)',
        v_line.id, v_line.quantity_requested, v_count,
        (select count(*) from public.transfer_line_unit_candidates(v_line.id));
    end if;

    foreach v_uid in array v_ids loop
      -- Re-validate each explicit pick (auto picks come pre-validated).
      if p_picks is not null then
        select u.id, u.product_id, u.location_id, u.status::text,
               u.unit_number, u.assigned_requirement_id,
               jir.location_id as req_location
          into v_unit
        from public.units u
        left join public.journey_inventory_requirements jir
          on jir.id = u.assigned_requirement_id
        where u.id = v_uid
        for update of u;
        if not found then
          raise exception 'Unit % not found', v_uid;
        end if;
        if v_unit.product_id <> v_line.variant_id then
          raise exception 'Unit % is a different product', v_unit.unit_number;
        end if;
        if v_unit.location_id <> v_t.origin_location_id then
          raise exception 'Unit % is not at the transfer origin', v_unit.unit_number;
        end if;
        if v_unit.status not in ('STOCK', 'RESERVED') then
          raise exception 'Unit % is not available (status %)',
            v_unit.unit_number, v_unit.status;
        end if;
        if v_unit.status = 'RESERVED'
           and (v_unit.req_location is null
                or v_unit.req_location <> v_t.destination_location_id) then
          raise exception
            'Unit % is reserved for an order at a different store',
            v_unit.unit_number;
        end if;
        if exists (
          select 1 from public.transfer_line_units tlu
          where tlu.unit_id = v_uid
            and tlu.received_at is null and tlu.missing_at is null
        ) then
          raise exception 'Unit % is already on another shipment',
            v_unit.unit_number;
        end if;
      end if;

      insert into public.transfer_line_units (
        transfer_id, transfer_line_item_id, unit_id, unit_number,
        picked_status, picked_requirement_id, picked_by
      ) values (
        p_transfer_id, v_line.id, v_uid,
        (select unit_number from public.units where id = v_uid),
        (select status::text from public.units where id = v_uid),
        (select assigned_requirement_id from public.units where id = v_uid),
        v_actor
      );
    end loop;

    v_result := v_result || jsonb_build_object(
      'line_item_id', v_line.id,
      'unit_ids', to_jsonb(v_ids)
    );
  end loop;

  return jsonb_build_object('transfer_id', p_transfer_id, 'lines', v_result);
end;
$$;

-- Client calls it signed-in: keep authenticated + service_role, keep
-- anon and PUBLIC out.
revoke execute on function public.pick_transfer_units(uuid, jsonb, uuid)
  from public, anon;
grant execute on function public.pick_transfer_units(uuid, jsonb, uuid)
  to authenticated, service_role;

-- ============================================================================
-- 3. verify_transfer_receiver — same hole one level down: any owner or
--    admin of ANY company passed for any destination, which let
--    mark_transfer_unit_missing (its caller that takes a unit id, not a
--    transfer id, so it could not carry its own store check) mark
--    another tenant's unit missing. Guarding the verifier covers every
--    caller — finalize_transfer, mark_transfer_unit_missing and future
--    ones. Body is the migration-119 definition verbatim with the
--    visibility check inserted right after the employee row is loaded
--    and the active / auth.uid() checks pass. verify_transfer_approver
--    is NOT touched: its callers each carry their own store check.
-- ============================================================================

create or replace function public.verify_transfer_receiver(
  p_employee_id uuid,
  p_destination_location_id uuid
)
returns uuid
language plpgsql
security definer
set search_path = public
as $$
declare
  v_emp public.employees%rowtype;
  v_dest_name text;
  v_dest_type text;
  v_tz text;
  v_active_store uuid;
  v_confirmed_at timestamptz;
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

  -- Company boundary: caller must see the destination store.
  if not public.is_store_visible(p_destination_location_id) then
    raise exception 'Transfer is not visible to this employee';
  end if;

  select s.name, s.location_type::text,
         coalesce(s.timezone, c.business_timezone)
    into v_dest_name, v_dest_type, v_tz
  from public.stores s
  join public.companies c on c.id = s.company_id
  where s.id = p_destination_location_id;

  if v_dest_type = 'STORE' then
    -- Store destination: owner/admin anywhere; everyone else must be checked
    -- in at THIS store today, where today is the store's local business day.
    if v_emp.role::text not in ('owner', 'admin') then
      v_active_store := (auth.jwt() -> 'user_metadata' ->> 'active_store_id')::uuid;
      v_confirmed_at := nullif(auth.jwt() -> 'user_metadata' ->> 'active_store_confirmed_at', '')::timestamptz;
      if v_active_store is distinct from p_destination_location_id
         or v_confirmed_at is null
         or (v_confirmed_at at time zone v_tz)::date
            <> (now() at time zone v_tz)::date then
        raise exception
          'Check in at % first. Only an employee checked in at the destination store today, or an owner or admin, can receive this transfer.',
          v_dest_name;
      end if;
    end if;
  else
    -- Warehouse (and quarantine warehouse) destination: unchanged rule.
    if v_emp.role::text not in ('owner', 'admin')
       and v_emp.home_store_id is distinct from p_destination_location_id
       and not exists (
         select 1 from public.stores s
         where s.id = v_emp.home_store_id
           and s.location_type = 'WAREHOUSE'
       ) then
      raise exception
        'Only the destination store''s staff, a manager, or warehouse staff can receive a transfer';
    end if;
  end if;

  return v_emp.id;
end;
$$;

-- Grants exactly as they stand today (authenticated + service_role,
-- nothing for anon or PUBLIC).
revoke execute on function public.verify_transfer_receiver(uuid, uuid)
  from public, anon;
grant execute on function public.verify_transfer_receiver(uuid, uuid)
  to authenticated, service_role;

-- ============================================================================
-- 4. Assert the final surface: none of the 14 executable by
--    authenticated or anon, all still executable by service_role, and
--    pick_transfer_units still callable by authenticated.
-- ============================================================================

do $$
declare
  v_sigs text[] := array[
    'public.consume_journey_inventory_on_delivery(uuid)',
    'public.reevaluate_journey_balance(uuid, boolean)',
    'public.rebuild_journey_inventory_reservations(uuid)',
    'public.release_journey_inventory(uuid)',
    'public.supersede_journey_inventory_reservations(uuid)',
    'public.evaluate_journey_inventory(uuid)',
    'public.evaluate_pending_inventory_for_variant(uuid, uuid)',
    'public.ensure_written_sale_established(uuid, uuid)',
    'public.ready_order_hold(uuid)',
    'public.delivery_contact_key_state(uuid, uuid, text, uuid)',
    'public.quarantine_area_for(uuid)',
    'public.resolve_journey_inventory_location(uuid)',
    'public.exchange_child_open_for_lines(uuid)',
    'public.journey_amount_due(uuid)'
  ];
  v_sig text;
  -- Role guards keep this runnable on a plain Postgres harness where
  -- Supabase's roles may not exist.
  v_has_anon boolean := exists (
    select 1 from pg_roles where rolname = 'anon');
  v_has_auth boolean := exists (
    select 1 from pg_roles where rolname = 'authenticated');
  v_has_sr boolean := exists (
    select 1 from pg_roles where rolname = 'service_role');
begin
  foreach v_sig in array v_sigs loop
    if v_has_auth
       and has_function_privilege('authenticated', v_sig, 'execute') then
      raise exception 'm215: % is still executable by authenticated', v_sig;
    end if;
    if v_has_anon
       and has_function_privilege('anon', v_sig, 'execute') then
      raise exception 'm215: % is still executable by anon', v_sig;
    end if;
    if v_has_sr
       and not has_function_privilege('service_role', v_sig, 'execute') then
      raise exception 'm215: % lost service_role execute', v_sig;
    end if;
  end loop;

  if v_has_auth and not has_function_privilege(
       'authenticated', 'public.pick_transfer_units(uuid, jsonb, uuid)',
       'execute') then
    raise exception 'm215: pick_transfer_units lost authenticated execute';
  end if;

  -- The receiver guard is cheap to prove from the function text.
  if position('is_store_visible(p_destination_location_id)' in
       pg_get_functiondef(
         'public.verify_transfer_receiver(uuid, uuid)'::regprocedure)) = 0 then
    raise exception 'm215: verify_transfer_receiver is missing the visibility guard';
  end if;
end $$;
