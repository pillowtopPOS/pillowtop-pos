-- 220: company reference guards.
--
-- Found by the permission matrix follow-up: the sleep_journeys and
-- journey_line_items write policies only check that the STORE is visible to
-- the caller. They never check that the rows an order points at belong to the
-- same company. Probed on a real Postgres as a plain sales employee of
-- company A:
--   - UPDATE sleep_journeys SET customer_id = <a company B customer> worked,
--     and afterwards the customers SELECT policy (a customer is visible when
--     one of my journeys points at it) let company A read that company B
--     customer's name, phone and address. Same with a direct INSERT.
--   - assigned_employee_id could be set to a company B employee.
-- Knowing another company's customer id is required (ids are random uuids),
-- but a tenant boundary must not depend on that.
--
-- Fix: BEFORE INSERT / UPDATE triggers that require the customer, assigned
-- employee, product and pickup location to belong to the same company as the
-- order's store. Enforced only for direct end-user requests (the session role
-- is 'authenticated', which is how the API runs signed-in users). The service
-- role, the SQL editor, migrations and trusted definer functions are not
-- restricted.
-- UPDATE triggers fire only when one of the reference columns changes, so
-- unrelated updates on older rows are never blocked.
--
-- The checks use definer helpers because the caller's own RLS cannot see
-- other companies (that is the point) and plain sales employees cannot read
-- the products table. The helpers only answer for the CALLER'S OWN company,
-- so they cannot be used to probe another tenant.

create or replace function public.journey_company_ref_problem(
  p_store uuid,
  p_customer uuid,
  p_employee uuid,
  p_product uuid
) returns text
language plpgsql
stable
security definer
set search_path = public
as $$
declare
  v_company uuid;
begin
  select s.company_id into v_company
  from public.stores s
  where s.id = p_store;

  if v_company is null
     or v_company is distinct from public.current_employee_company_id() then
    return 'Store not found';
  end if;

  if p_customer is not null and not exists (
    select 1 from public.customers c
    where c.id = p_customer and c.company_id = v_company
  ) then
    return 'Customer belongs to a different company';
  end if;

  if p_employee is not null and not exists (
    select 1
    from public.employees e
    join public.stores es on es.id = e.home_store_id
    where e.id = p_employee and es.company_id = v_company
  ) then
    return 'Assigned employee belongs to a different company';
  end if;

  if p_product is not null and not exists (
    select 1 from public.products p
    where p.id = p_product and p.company_id = v_company
  ) then
    return 'Product belongs to a different company';
  end if;

  return null;
end;
$$;

create or replace function public.line_item_company_ref_problem(
  p_journey uuid,
  p_product uuid,
  p_pickup uuid
) returns text
language plpgsql
stable
security definer
set search_path = public
as $$
declare
  v_company uuid;
begin
  select s.company_id into v_company
  from public.sleep_journeys sj
  join public.stores s on s.id = sj.store_id
  where sj.id = p_journey;

  if v_company is null
     or v_company is distinct from public.current_employee_company_id() then
    return 'Order not found';
  end if;

  if p_product is not null and not exists (
    select 1 from public.products p
    where p.id = p_product and p.company_id = v_company
  ) then
    return 'Product belongs to a different company';
  end if;

  if p_pickup is not null and not exists (
    select 1 from public.stores ps
    where ps.id = p_pickup and ps.company_id = v_company
  ) then
    return 'Pickup location belongs to a different company';
  end if;

  return null;
end;
$$;

create or replace function public.guard_journey_company_refs()
returns trigger
language plpgsql
security invoker
set search_path = public
as $$
declare
  v_problem text;
begin
  if current_user <> 'authenticated' then
    return new;
  end if;

  v_problem := public.journey_company_ref_problem(
    new.store_id, new.customer_id, new.assigned_employee_id, new.product_id);

  if v_problem is not null then
    raise exception '%', v_problem;
  end if;
  return new;
end;
$$;

create or replace function public.guard_line_item_company_refs()
returns trigger
language plpgsql
security invoker
set search_path = public
as $$
declare
  v_problem text;
begin
  if current_user <> 'authenticated' then
    return new;
  end if;

  v_problem := public.line_item_company_ref_problem(
    new.journey_id, new.product_id, new.pickup_location_id);

  if v_problem is not null then
    raise exception '%', v_problem;
  end if;
  return new;
end;
$$;

drop trigger if exists trg_guard_journey_company_refs_ins on public.sleep_journeys;
create trigger trg_guard_journey_company_refs_ins
  before insert on public.sleep_journeys
  for each row execute function public.guard_journey_company_refs();

drop trigger if exists trg_guard_journey_company_refs_upd on public.sleep_journeys;
create trigger trg_guard_journey_company_refs_upd
  before update of customer_id, store_id, assigned_employee_id, product_id
  on public.sleep_journeys
  for each row execute function public.guard_journey_company_refs();

drop trigger if exists trg_guard_line_item_company_refs_ins on public.journey_line_items;
create trigger trg_guard_line_item_company_refs_ins
  before insert on public.journey_line_items
  for each row execute function public.guard_line_item_company_refs();

drop trigger if exists trg_guard_line_item_company_refs_upd on public.journey_line_items;
create trigger trg_guard_line_item_company_refs_upd
  before update of journey_id, product_id, pickup_location_id
  on public.journey_line_items
  for each row execute function public.guard_line_item_company_refs();

-- Helpers and trigger functions: signed-in users and the service role only.
revoke execute on function public.journey_company_ref_problem(uuid, uuid, uuid, uuid) from public, anon;
revoke execute on function public.line_item_company_ref_problem(uuid, uuid, uuid) from public, anon;
revoke execute on function public.guard_journey_company_refs() from public, anon;
revoke execute on function public.guard_line_item_company_refs() from public, anon;
grant execute on function public.journey_company_ref_problem(uuid, uuid, uuid, uuid) to authenticated, service_role;
grant execute on function public.line_item_company_ref_problem(uuid, uuid, uuid) to authenticated, service_role;
