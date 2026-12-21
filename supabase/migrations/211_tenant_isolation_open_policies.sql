-- 211: tenant isolation -- close the five open policies from the TEST
-- audit (a signed-in user could read other companies' data; the Add
-- truck bug surfaced it when the app picked another company's
-- warehouse from the stores list).
--
-- Step-1 audit findings that shaped each fix:
--   * Every client read of stores/companies runs behind a session with
--     an employee record and resolves the company through
--     employee.home_store_id first -- nothing needs cross-company or
--     pre-employee visibility.
--   * unit_transitions is a GLOBAL lookup table (primary key
--     from_status,to_status; no company_id and none meaningful -- the
--     transition ruleset is shared by every company). The only reader
--     is the security-definer move_unit, which bypasses RLS. No client
--     code selects from it, so the readable policy is dropped instead
--     of fake-scoped.
--   * cron_state has exactly one client read: the transfers page's
--     "last consolidation run" timestamp (fetchTransferConsolidationLastRun,
--     task_name='transfers'). The policy keeps that row readable and
--     nothing else, so future cron bookkeeping cannot leak to other
--     tenants. The cron route itself uses the service-role client,
--     which bypasses RLS.
--   * is_own_company(uuid) resolves the caller's company through
--     employees -> stores inside a security-definer function, so it can
--     be used on stores/companies without recursing into this policy.

-- a) stores: own company only.
drop policy if exists "Stores are viewable by authenticated users" on public.stores;
create policy "Stores are viewable by authenticated users"
  on public.stores for select
  to authenticated
  using (public.is_own_company(company_id));

-- b) companies: own company row only.
drop policy if exists "Companies viewable by authenticated users" on public.companies;
create policy "Companies viewable by authenticated users"
  on public.companies for select
  to authenticated
  using (public.is_own_company(id));

-- c) unit_transitions: drop the authenticated read entirely (global
-- rules table, no client reader, no tenant data to partition).
drop policy if exists "Unit transitions readable" on public.unit_transitions;

-- d) cron_state: keep only the row the transfers page shows.
drop policy if exists "Cron state viewable by authenticated" on public.cron_state;
create policy "Cron state viewable by authenticated" on public.cron_state
  for select to authenticated using (task_name = 'transfers');

-- e) customers UPDATE: the USING predicate stays; the WITH CHECK was
-- true, which let a row be rewritten to anything (including another
-- company_id). The new row must still belong to the caller's company
-- and still satisfy the same visibility predicate.
drop policy if exists "Customers updatable for visible journeys" on public.customers;
create policy "Customers updatable for visible journeys"
  on public.customers for update
  to authenticated
  using (
    exists (
      select 1
      from public.sleep_journeys sj
      where sj.customer_id = customers.id
        and public.is_journey_visible(sj.id)
    )
  )
  with check (
    public.is_own_company(company_id)
    and exists (
      select 1
      from public.sleep_journeys sj
      where sj.customer_id = customers.id
        and public.is_journey_visible(sj.id)
    )
  );

-- f) cron_state FOR ALL policy: "Cron state manageable by owner admin"
--    let any company's owner read AND write every cron row (role-only
--    qual, policies OR together, so it defeated the scoped SELECT
--    above). Step 1 found no signed-in write path anywhere: the cron
--    route and run_transfer_consolidation_now both run as
--    service_role / security definer. Dropped entirely.
drop policy if exists "Cron state manageable by owner admin" on public.cron_state;

-- g) stores INSERT: keep the role check and the quarantine-type guard
--    exactly as they are; add the own-company check. stores.company_id
--    is supplied by the client at insert time (StoreManagement passes
--    the visible company id), so it is present when WITH CHECK runs --
--    nothing fills it later.
drop policy if exists "Stores insertable by owner/admin" on public.stores;
create policy "Stores insertable by owner/admin"
  on public.stores for insert
  to authenticated
  with check (
    public.current_employee_role() in ('owner', 'admin')
    and location_type <> 'WAREHOUSE_QUARANTINE'
    and public.is_own_company(company_id)
  );

-- h) stores UPDATE: role check AND company scope on both sides so an
--    owner can neither edit another company's store nor re-point their
--    own row at a different company_id.
drop policy if exists "Stores updatable by owner/admin" on public.stores;
create policy "Stores updatable by owner/admin"
  on public.stores for update
  to authenticated
  using (
    public.current_employee_role() in ('owner', 'admin')
    and public.is_own_company(company_id)
  )
  with check (
    public.current_employee_role() in ('owner', 'admin')
    and public.is_own_company(company_id)
  );

-- i) reservation_policies UPDATE: same pattern -- role-only quals let an
--    owner rewrite or re-point another company's policy row.
drop policy if exists "Reservation policies updatable by owner/admin" on public.reservation_policies;
create policy "Reservation policies updatable by owner/admin"
  on public.reservation_policies for update
  to authenticated
  using (
    public.current_employee_role()::text in ('owner', 'admin')
    and public.is_own_company(company_id)
  )
  with check (
    public.current_employee_role()::text in ('owner', 'admin')
    and public.is_own_company(company_id)
  );

-- Check rows: no open (using-true) policies remain on the four tables,
-- then the full policy listing for the five.
select
  (select count(*) from pg_policies
    where schemaname = 'public' and tablename = 'stores'
      and cmd = 'SELECT' and qual = 'true') as stores_open_select_policies,
  (select count(*) from pg_policies
    where schemaname = 'public' and tablename = 'companies'
      and cmd = 'SELECT' and qual = 'true') as companies_open_select_policies,
  (select count(*) from pg_policies
    where schemaname = 'public' and tablename = 'unit_transitions'
      and cmd = 'SELECT' and qual = 'true') as unit_transitions_open_select_policies,
  (select count(*) from pg_policies
    where schemaname = 'public' and tablename = 'cron_state'
      and cmd = 'SELECT' and qual = 'true') as cron_state_open_select_policies,
  (select count(*) from pg_policies
    where schemaname = 'public' and tablename = 'customers'
      and cmd = 'UPDATE' and (with_check is null or with_check = 'true')
  ) as customers_open_update_policies,
  (select count(*) from pg_policies
    where schemaname = 'public' and tablename = 'cron_state'
      and cmd in ('ALL','INSERT','UPDATE','DELETE')
      and 'authenticated' = any(roles)
  ) as cron_state_write_policies_to_authenticated,
  (select count(*) from pg_policies
    where schemaname = 'public' and tablename = 'stores'
      and cmd in ('INSERT','UPDATE')
      and coalesce(with_check, '') not like '%is_own_company%'
  ) as stores_write_policies_unscoped,
  (select count(*) from pg_policies
    where schemaname = 'public' and tablename = 'reservation_policies'
      and cmd = 'UPDATE'
      and coalesce(with_check, '') not like '%is_own_company%'
  ) as reservation_policies_update_unscoped;

select schemaname, tablename, policyname, cmd, roles,
       qual, with_check
  from pg_policies
 where schemaname = 'public'
   and tablename in ('stores','companies','unit_transitions','cron_state','customers')
 order by tablename, policyname;
