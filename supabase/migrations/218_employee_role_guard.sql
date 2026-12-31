-- 218: employee role guard.
--
-- Found by the API routes audit follow-up: the employees RLS policies let any
-- admin write ANY employee row in their company directly from the browser
-- (supabase.from('employees').update/insert). Probed on a real Postgres:
-- an admin could promote themselves to owner, demote or deactivate the real
-- owner, and insert owner-role rows. The /api/employees route and the UI now
-- restrict this, but the database is the real guard.
--
-- Rules, enforced only for signed-in end users (auth.uid() is not null).
-- The service role, the SQL editor and migrations (auth.uid() is null) are
-- not restricted:
--   1. Only an owner can create an owner or admin employee row.
--   2. Only an owner can change a role into or out of owner/admin.
--   3. Only an owner can deactivate, reactivate or move the home store of an
--      owner or admin row.
--   4. Nobody can demote or deactivate the last active owner of a company.
-- A signed-in user with no employee row (first-owner onboarding) is not
-- restricted by rules 1 to 3.

create or replace function public.employees_role_guard()
returns trigger
language plpgsql
security invoker
set search_path = public
as $$
declare
  v_caller_role public.employee_role;
  v_company uuid;
  v_other_owners integer;
begin
  if auth.uid() is null then
    return new;
  end if;

  v_caller_role := public.current_employee_role();

  if tg_op = 'INSERT' then
    if v_caller_role is not null
       and v_caller_role <> 'owner'
       and new.role in ('owner', 'admin') then
      raise exception 'Only an owner can create owner or admin employees';
    end if;
    return new;
  end if;

  -- UPDATE
  if v_caller_role is not null and v_caller_role <> 'owner' then
    if new.role is distinct from old.role
       and (new.role in ('owner', 'admin') or old.role in ('owner', 'admin')) then
      raise exception 'Only an owner can change owner or admin roles';
    end if;

    if old.role in ('owner', 'admin')
       and (new.is_active is distinct from old.is_active
            or new.home_store_id is distinct from old.home_store_id) then
      raise exception 'Only an owner can change an owner or admin account';
    end if;
  end if;

  -- Last active owner protection (applies to owners too).
  if old.role = 'owner' and old.is_active
     and (new.role <> 'owner' or not new.is_active) then
    select s.company_id into v_company
      from public.stores s where s.id = old.home_store_id;

    select count(*) into v_other_owners
      from public.employees e
      join public.stores s on s.id = e.home_store_id
     where s.company_id = v_company
       and e.role = 'owner'
       and e.is_active
       and e.id <> old.id;

    if v_other_owners = 0 then
      raise exception 'A company must keep at least one active owner';
    end if;
  end if;

  return new;
end;
$$;

drop trigger if exists employees_role_guard on public.employees;
create trigger employees_role_guard
  before insert or update on public.employees
  for each row execute function public.employees_role_guard();

revoke execute on function public.employees_role_guard() from public, anon;
