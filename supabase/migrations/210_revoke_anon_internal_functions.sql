-- 210: close the anon surface on security-definer functions.
--
-- Supabase's default privileges grant EXECUTE on every new function to
-- PUBLIC and anon, so ~98 internal security-definer functions in public
-- are callable by a signed-out request: evaluate_journey_inventory,
-- release_journey_inventory, create_delivery_truck, set_day_extra_slots,
-- complete_follow_up, record_journey_interaction, and the rest.
--
-- Client audit (Step 1): nothing in app/, components/, lib/,
-- middleware, the app/api routes or scripts calls an RPC without a
-- signed-in session. Every API route gates on auth.getUser() or
-- CRON_SECRET with a service-role client. The allowlist below is
-- therefore empty; if a real signed-out caller ever exists, add its
-- 'public.name(argtypes)' signature to v_allowlist and it is skipped.

do $$
declare
  v_fn record;
  v_sig text;
  -- SECURITY DEFINER functions in public that must stay callable by the
  -- signed-out anon role. Format: 'public.function_name(arg types)' as
  -- produced by pg_get_function_identity_arguments. Empty: no such
  -- caller exists today.
  v_allowlist text[] := array[]::text[];
  -- Role guards keep this migration runnable on a plain Postgres
  -- harness where Supabase's roles may not exist.
  v_has_anon boolean := exists (
    select 1 from pg_roles where rolname = 'anon');
  v_has_service boolean := exists (
    select 1 from pg_roles where rolname = 'service_role');
  v_auth boolean;
begin
  for v_fn in
    select p.oid, p.proname,
           pg_get_function_identity_arguments(p.oid) as args
    from pg_proc p
    join pg_namespace n on n.oid = p.pronamespace
    where n.nspname = 'public'
      and p.prosecdef
      and p.prokind = 'f'
      and p.prorettype <> 'trigger'::regtype
      and v_has_anon
      -- anon-reachable directly OR through the PUBLIC grant:
      -- has_function_privilege counts PUBLIC access toward the role.
      and has_function_privilege('anon', p.oid, 'execute')
  loop
    v_sig := format('public.%I(%s)', v_fn.proname, v_fn.args);
    if v_sig = any(v_allowlist) then
      continue;
    end if;
    -- Snapshot authenticated's reach first: some functions are callable
    -- by signed-in users ONLY through the PUBLIC grant, and the revoke
    -- below would silently remove their access. Re-grant afterwards.
    v_auth := has_function_privilege('authenticated', v_fn.oid, 'execute');
    -- Revoking PUBLIC closes the anon-through-PUBLIC path too.
    execute format(
      'revoke execute on function %s from public, anon', v_sig);
    if v_auth then
      execute format(
        'grant execute on function %s to authenticated', v_sig);
    end if;
    if v_has_service then
      -- The server-side service_role client must keep calling these.
      execute format(
        'grant execute on function %s to service_role', v_sig);
    end if;
  end loop;
end $$;

-- run_transfer_cron_for_date: reachable in production only by the
-- Vercel cron route (app/api/cron/route.ts) through the service-role
-- admin client -- it is not for signed-in users either. Migrations
-- 040/042/048 already revoked it from authenticated and public; the
-- loop above now removes the stray anon grant too. Re-asserted here so
-- the intent is explicit and self-contained.
do $$
begin
  if exists (select 1 from pg_roles where rolname = 'anon') then
    execute 'revoke execute on function public.run_transfer_cron_for_date(date) from anon';
  end if;
  if exists (select 1 from pg_roles where rolname = 'service_role') then
    execute 'grant execute on function public.run_transfer_cron_for_date(date) to service_role';
  end if;
end $$;

-- Future functions must not leak to signed-out callers by default.
-- The built-in default that gives PUBLIC execute on every new function
-- is a GLOBAL default ACL entry, so a schema-scoped
-- "alter default privileges in schema public revoke ... from public"
-- is ignored by PostgreSQL; the global form (no IN SCHEMA) is the one
-- that actually strips it. The in-schema anon revoke below stays
-- schema-scoped because Supabase's anon default grant is schema-level.
-- A new function that the app needs to call still gets its usual
-- explicit GRANT to authenticated from the migration that creates it
-- (or Supabase's own default privileges).
alter default privileges
  revoke execute on functions from public;

do $$
begin
  if exists (select 1 from pg_roles where rolname = 'anon') then
    execute 'alter default privileges in schema public revoke execute on functions from anon';
  end if;
end $$;

-- Check row: expect 0 / ~98 / ~98 / ~98 / f / f after install.
select
  (select count(*)
     from pg_proc p
     join pg_namespace n on n.oid = p.pronamespace
    where n.nspname = 'public'
      and p.prosecdef
      and p.prokind = 'f'
      and p.prorettype <> 'trigger'::regtype
      and has_function_privilege('anon', p.oid, 'execute')
  ) as anon_executable_secdef_remaining,
  (select count(*)
     from pg_proc p
     join pg_namespace n on n.oid = p.pronamespace
    where n.nspname = 'public'
      and p.prosecdef
      and p.prokind = 'f'
      and p.prorettype <> 'trigger'::regtype
      and has_function_privilege('authenticated', p.oid, 'execute')
  ) as authenticated_executable_secdef_count,
  (select count(*)
     from pg_proc p
     join pg_namespace n on n.oid = p.pronamespace
    where n.nspname = 'public'
      and p.prosecdef
      and p.prokind = 'f'
      and p.prorettype <> 'trigger'::regtype
  ) as total_secdef_count,
  (select count(*)
     from pg_proc p
     join pg_namespace n on n.oid = p.pronamespace
    where n.nspname = 'public'
      and p.prosecdef
      and p.prokind = 'f'
      and p.prorettype <> 'trigger'::regtype
      and has_function_privilege('service_role', p.oid, 'execute')
  ) as service_role_executable_secdef_count,
  has_function_privilege(
    'anon', 'public.evaluate_journey_inventory(uuid)', 'execute'
  ) as eval_exec_anon,
  has_function_privilege(
    'authenticated', 'public.evaluate_journey_inventory(uuid)', 'execute'
  ) as eval_exec_authenticated;
