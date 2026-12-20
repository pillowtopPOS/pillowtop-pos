-- Anon-hardening check (migration 210). This is not a migration.
--
-- Run in a psql harness (psql -f) AFTER installing migration 210's
-- dependencies (any migrations that create security-definer functions
-- in public). The file re-executes the real migration bytes inside a
-- rolled-back transaction, so it proves both that the migration works
-- and that it is idempotent. Roles anon, authenticated and
-- service_role are used directly -- the Supabase harness provides all
-- three. Every assertion raises on failure; completing the DO blocks
-- means everything passed.

begin;

-- ------------------------------------------------------------------
-- Probe functions simulating the pre-210 world: a security-definer
-- function with the grants Supabase defaults would have given it, a
-- security-definer TRIGGER function (never reachable via RPC, must be
-- untouched), and a security-INVOKER function (out of scope, must be
-- untouched).
-- ------------------------------------------------------------------
create or replace function public.__ah_probe()
returns text language sql security definer set search_path = public
as $$ select 'ok' $$;
grant execute on function public.__ah_probe()
  to public, anon, authenticated, service_role;

create or replace function public.__ah_probe_trg()
returns trigger language plpgsql security definer set search_path = public
as $$ begin return new; end $$;
grant execute on function public.__ah_probe_trg() to public, anon;

create or replace function public.__ah_probe_plain()
returns text language sql security invoker set search_path = public
as $$ select 'ok' $$;
grant execute on function public.__ah_probe_plain() to public, anon;

-- Authenticated reaches this one ONLY through PUBLIC -- the shape 10
-- real functions had before 210. Revoking PUBLIC must not strip it.
create or replace function public.__ah_probe_pub()
returns text language sql security definer set search_path = public
as $$ select 'ok' $$;
grant execute on function public.__ah_probe_pub() to public, anon;
revoke execute on function public.__ah_probe_pub() from authenticated;

-- ------------------------------------------------------------------
-- Run the real migration body inside this transaction.
-- ------------------------------------------------------------------
\ir ../migrations/210_revoke_anon_internal_functions.sql

do $$
begin
  -- The secdef probe loses anon + PUBLIC execute.
  if has_function_privilege('anon', 'public.__ah_probe()', 'execute') then
    raise exception 'secdef probe is still executable by anon';
  end if;
  if has_function_privilege('public', 'public.__ah_probe()', 'execute') then
    raise exception 'secdef probe is still executable by PUBLIC';
  end if;
  -- authenticated and service_role keep their access.
  if not has_function_privilege('authenticated', 'public.__ah_probe()', 'execute') then
    raise exception 'secdef probe lost authenticated execute';
  end if;
  if not has_function_privilege('service_role', 'public.__ah_probe()', 'execute') then
    raise exception 'secdef probe lost service_role execute';
  end if;
  -- Trigger functions are out of scope: anon grant stays.
  if not has_function_privilege('anon', 'public.__ah_probe_trg()', 'execute') then
    raise exception 'trigger-function probe lost anon execute';
  end if;
  -- Non-security-definer functions are out of scope: anon grant stays.
  if not has_function_privilege('anon', 'public.__ah_probe_plain()', 'execute') then
    raise exception 'security-invoker probe lost anon execute';
  end if;
  -- Authenticated-through-PUBLIC probe: signed-in access is preserved
  -- by the re-grant, anon access is gone.
  if not has_function_privilege('authenticated', 'public.__ah_probe_pub()', 'execute') then
    raise exception 'PUBLIC-only probe lost authenticated execute';
  end if;
  if has_function_privilege('anon', 'public.__ah_probe_pub()', 'execute') then
    raise exception 'PUBLIC-only probe is still executable by anon';
  end if;
  -- Whole catalog: no security-definer non-trigger function in public
  -- remains executable by anon (allowlist is empty).
  if exists (
    select 1 from pg_proc p
    join pg_namespace n on n.oid = p.pronamespace
    where n.nspname = 'public'
      and p.prosecdef and p.prokind = 'f'
      and p.prorettype <> 'trigger'::regtype
      and has_function_privilege('anon', p.oid, 'execute')
  ) then
    raise exception 'some security-definer functions remain executable by anon';
  end if;
end $$;

-- ------------------------------------------------------------------
-- A function created AFTER the migration inherits no anon/PUBLIC
-- grant at all (default privileges were altered).
-- ------------------------------------------------------------------
create or replace function public.__ah_probe_future()
returns text language sql security definer set search_path = public
as $$ select 'ok' $$;

do $$
begin
  if has_function_privilege('anon', 'public.__ah_probe_future()', 'execute') then
    raise exception 'new function inherits anon execute';
  end if;
  if has_function_privilege('public', 'public.__ah_probe_future()', 'execute') then
    raise exception 'new function inherits PUBLIC execute';
  end if;
end $$;

-- ------------------------------------------------------------------
-- Re-running the whole migration changes nothing: probe stays revoked,
-- authenticated/service_role stay granted, and no error is raised.
-- ------------------------------------------------------------------
\ir ../migrations/210_revoke_anon_internal_functions.sql

do $$
begin
  if has_function_privilege('anon', 'public.__ah_probe()', 'execute') then
    raise exception 'second run left secdef probe executable by anon';
  end if;
  if not has_function_privilege('authenticated', 'public.__ah_probe()', 'execute') then
    raise exception 'second run removed authenticated execute';
  end if;
  if not has_function_privilege('service_role', 'public.__ah_probe()', 'execute') then
    raise exception 'second run removed service_role execute';
  end if;
  if not has_function_privilege('anon', 'public.__ah_probe_trg()', 'execute') then
    raise exception 'second run touched the trigger-function probe';
  end if;
  if not has_function_privilege('authenticated', 'public.__ah_probe_pub()', 'execute') then
    raise exception 'second run removed the PUBLIC-only probe re-grant';
  end if;
  if exists (
    select 1 from pg_proc p
    join pg_namespace n on n.oid = p.pronamespace
    where n.nspname = 'public'
      and p.prosecdef and p.prokind = 'f'
      and p.prorettype <> 'trigger'::regtype
      and has_function_privilege('anon', p.oid, 'execute')
  ) then
    raise exception 'second run left security-definer functions executable by anon';
  end if;
  raise notice 'anon_hardening_check: PASS';
end $$;

rollback;
