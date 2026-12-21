-- PillowTop POS: migration 212 -- view write privileges, products
-- company scoping, anon table privileges, journey_interactions backfill.
--
-- Three proven holes:
--
-- A) products_public, inventory_positions_public and
--    inventory_count_items_public carry Supabase default privileges:
--    INSERT/UPDATE/DELETE/TRUNCATE/REFERENCES/TRIGGER to anon AND
--    authenticated. Simple views pass writes through to the base table
--    and views skip RLS, so a signed-out INSERT into products_public
--    created real products rows for any company_id, and the inventory
--    views bypass adjust_inventory_position and its ledger. These views
--    are read paths only; writes are revoked.
--
-- B) products RLS checked role but never company: any company's owner,
--    admin or manager could read, insert or update every company's
--    products. Both branches are now scoped with is_own_company; the
--    manager clause is unchanged otherwise.
--
-- C) journey_interactions has legacy rows with company_id NULL
--    (pre-m134 inserts and writers that never set it). Backfilled from
--    the journey's store, matching how the writers set company_id
--    (sleep_journeys -> stores.company_id). Column stays nullable --
--    NULL also means "not a delivery contact" per m134's comment.
--
-- Plus defense in depth: revoke every privilege on every table, view,
-- materialized view and sequence in public from anon, and remove anon
-- from the schema-level default privileges so future objects are not
-- exposed. Step-1 audit found zero signed-out table reads in the client
-- (login/store-select only touch the auth API), so nothing legitimately
-- needs anon access to public data.

-- ==================================================================
-- 1. View privileges: revoke all from anon and PUBLIC, revoke writes
--    from authenticated, keep SELECT for authenticated + service_role.
-- ==================================================================

do $$
begin
  if exists (select 1 from pg_roles where rolname = 'anon') then
    revoke all privileges on public.products_public from anon;
    revoke all privileges on public.inventory_positions_public from anon;
    revoke all privileges on public.inventory_count_items_public from anon;
  end if;
end $$;

revoke all privileges on public.products_public from public;
revoke all privileges on public.inventory_positions_public from public;
revoke all privileges on public.inventory_count_items_public from public;

revoke insert, update, delete, truncate, references, trigger
  on public.products_public from authenticated;
revoke insert, update, delete, truncate, references, trigger
  on public.inventory_positions_public from authenticated;
revoke insert, update, delete, truncate, references, trigger
  on public.inventory_count_items_public from authenticated;

grant select on public.products_public to authenticated;
grant select on public.inventory_positions_public to authenticated;
grant select on public.inventory_count_items_public to authenticated;

do $$
begin
  if exists (select 1 from pg_roles where rolname = 'service_role') then
    grant select on public.products_public to service_role;
    grant select on public.inventory_positions_public to service_role;
    grant select on public.inventory_count_items_public to service_role;
  end if;
end $$;

-- ==================================================================
-- 2. Anon has no legitimate read of any public table or view. Revoke
--    everything, and remove anon from the schema-level default
--    privileges so future objects are not granted to it. The schema
--    form is correct here: Supabase grants anon access through
--    schema-level default privileges, and (unlike the built-in PUBLIC
--    function default) those schema-level grants CAN be removed with
--    the in-schema form.
-- ==================================================================

do $$
declare
  v_rel record;
begin
  if exists (select 1 from pg_roles where rolname = 'anon') then
    for v_rel in
      select c.relname, c.relkind
      from pg_class c
      join pg_namespace n on n.oid = c.relnamespace
      where n.nspname = 'public'
        and c.relkind in ('r', 'v', 'm', 'S')
    loop
      if v_rel.relkind = 'S' then
        execute format('revoke all privileges on sequence %I.%I from anon',
          'public', v_rel.relname);
      else
        execute format('revoke all privileges on %I.%I from anon',
          'public', v_rel.relname);
      end if;
    end loop;

    execute 'alter default privileges in schema public
      revoke all on tables from anon';
    execute 'alter default privileges in schema public
      revoke all on sequences from anon';
  end if;
end $$;

-- ==================================================================
-- 3. products policies: keep the role checks identical, add
--    is_own_company(company_id) so a tenant can never touch another
--    company's catalog. The manager clause (toggle via
--    companies.managers_can_edit_products + is_product_visible_by_company)
--    is copied verbatim.
-- ==================================================================

drop policy if exists "Products viewable by owner/admin/manager" on public.products;
create policy "Products viewable by owner/admin/manager"
  on public.products for select
  to authenticated
  using (
    public.current_employee_role()::text in ('owner', 'admin', 'manager')
    and public.is_own_company(company_id)
  );

drop policy if exists "Products insertable by owner/admin/manager" on public.products;
create policy "Products insertable by owner/admin/manager"
  on public.products for insert
  to authenticated
  with check (
    public.is_own_company(company_id)
    and (
      public.current_employee_role()::text in ('owner', 'admin')
      or (
        public.current_employee_role()::text = 'manager'
        and public.is_product_visible_by_company(company_id)
        and (select coalesce(managers_can_edit_products, false)
             from public.companies
             where id = company_id)
      )
    )
  );

drop policy if exists "Products updatable by owner/admin/manager" on public.products;
create policy "Products updatable by owner/admin/manager"
  on public.products for update
  to authenticated
  using (
    public.is_own_company(company_id)
    and (
      public.current_employee_role()::text in ('owner', 'admin')
      or (
        public.current_employee_role()::text = 'manager'
        and public.is_product_visible_by_company(company_id)
        and (select coalesce(managers_can_edit_products, false)
             from public.companies
             where id = company_id)
      )
    )
  )
  with check (
    public.is_own_company(company_id)
    and (
      public.current_employee_role()::text in ('owner', 'admin')
      or (
        public.current_employee_role()::text = 'manager'
        and public.is_product_visible_by_company(company_id)
        and (select coalesce(managers_can_edit_products, false)
             from public.companies
             where id = company_id)
      )
    )
  );

-- ==================================================================
-- 4. Backfill journey_interactions.company_id from the journey's
--    store -- the same resolution the secdef writers use
--    (sleep_journeys -> stores.company_id). Idempotent: only NULL rows
--    are touched and re-running is a no-op. Rows whose journey is
--    missing stay NULL and are reported by the check row below.
-- ==================================================================

update public.journey_interactions ji
set company_id = s.company_id
from public.sleep_journeys j
join public.stores s on s.id = j.store_id
where ji.journey_id = j.id
  and ji.company_id is null;

-- ==================================================================
-- Check row
-- ==================================================================

select
  (select count(*) from information_schema.role_table_grants
   where table_schema = 'public'
     and table_name in ('products_public', 'inventory_positions_public',
                        'inventory_count_items_public')
     and grantee = 'anon'
     and privilege_type in ('INSERT','UPDATE','DELETE','TRUNCATE',
                            'REFERENCES','TRIGGER')
  ) as anon_view_write_privs,
  (select count(*) from information_schema.role_table_grants
   where table_schema = 'public'
     and table_name in ('products_public', 'inventory_positions_public',
                        'inventory_count_items_public')
     and grantee = 'authenticated'
     and privilege_type in ('INSERT','UPDATE','DELETE','TRUNCATE',
                            'REFERENCES','TRIGGER')
  ) as authenticated_view_write_privs,
  (select count(*) from information_schema.role_table_grants
   where table_schema = 'public' and grantee = 'anon')
  +
  (select count(*) from pg_class c
   join pg_namespace n on n.oid = c.relnamespace
   where n.nspname = 'public' and c.relkind = 'S'
     and (has_sequence_privilege('anon', c.oid, 'USAGE')
          or has_sequence_privilege('anon', c.oid, 'SELECT')
          or has_sequence_privilege('anon', c.oid, 'UPDATE'))
  ) as anon_table_privilege_count,
  (select count(*) from pg_policies
   where schemaname = 'public' and tablename = 'products'
     and case
       when cmd = 'SELECT' then
         coalesce(qual, '') not like '%is_own_company%'
       when cmd = 'INSERT' then
         coalesce(with_check, '') not like '%is_own_company%'
       when cmd in ('UPDATE', 'DELETE', 'ALL') then
         coalesce(qual, '') not like '%is_own_company%'
         or coalesce(with_check, '') not like '%is_own_company%'
       else false
     end
  ) as products_policies_lacking_company_scope,
  (select count(*) from public.journey_interactions
   where company_id is null) as journey_interactions_null_company_remaining;
