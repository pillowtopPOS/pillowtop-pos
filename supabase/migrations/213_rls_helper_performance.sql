-- PillowTop POS: migration 213 -- set-based RLS policies.
--
-- pg_stat showed employees seq-scanned ~20.8M times and stores ~39.7M
-- times. Cause: the four is_*_visible helpers are VOLATILE plpgsql
-- SECURITY DEFINER functions that re-run an employees->stores lookup on
-- every call, and they sit behind ~64 policies on ~45 tables, evaluated
-- per row (worse when nested: is_customer_visible loops journeys, each
-- calling is_journey_visible -> is_store_visible). Measured on 80k
-- journey_events rows, even single-level function calls are ~4x slower
-- than today's baseline and do not flatten with data growth.
--
-- The helpers stay exactly as they are -- ~80 RPC functions call them
-- once per call, where the cost is irrelevant. The fix is in the
-- policies: each helper call becomes a set-membership test against a
-- new STABLE SQL set-returning function (my_store_ids and friends).
-- "X in (select public.my_store_ids())" plans as a hashed initplan --
-- evaluated once per statement, not per row -- which is ~20x faster on
-- 80k rows and stays flat as data grows.
--
-- Semantics are unchanged: is_store_visible(x) was "x is a store in the
-- caller's company"; x in my_store_ids() is the same set. A caller with
-- no employee row gets an empty set -> false, matching the old false.
--
-- No table, policy list (roles/command/type), other function, or client
-- file is touched -- only policy USING/WITH CHECK expressions.

-- ==================================================================
-- 1. Set-returning membership functions
-- ==================================================================

create or replace function public.my_store_ids()
returns setof uuid
language sql
stable
security definer
set search_path = public
as $$
  select s.id
  from public.stores s
  where s.company_id = (select public.current_employee_company_id());
$$;

create or replace function public.my_journey_ids()
returns setof uuid
language sql
stable
security definer
set search_path = public
as $$
  select sj.id
  from public.sleep_journeys sj
  where sj.store_id in (select public.my_store_ids());
$$;

create or replace function public.my_customer_ids()
returns setof uuid
language sql
stable
security definer
set search_path = public
as $$
  select sj.customer_id
  from public.sleep_journeys sj
  where sj.store_id in (select public.my_store_ids());
$$;

create or replace function public.my_employee_ids()
returns setof uuid
language sql
stable
security definer
set search_path = public
as $$
  select e.id
  from public.employees e
  join public.stores s on s.id = e.home_store_id
  where s.company_id = (select public.current_employee_company_id());
$$;

-- Same grant shape as every internal function: nothing for anon or
-- PUBLIC, execute for authenticated and service_role.
revoke execute on function public.my_store_ids() from public;
revoke execute on function public.my_journey_ids() from public;
revoke execute on function public.my_customer_ids() from public;
revoke execute on function public.my_employee_ids() from public;

grant execute on function public.my_store_ids() to authenticated;
grant execute on function public.my_journey_ids() to authenticated;
grant execute on function public.my_customer_ids() to authenticated;
grant execute on function public.my_employee_ids() to authenticated;

do $$
begin
  if exists (select 1 from pg_roles where rolname = 'anon') then
    execute 'revoke execute on function public.my_store_ids() from anon';
    execute 'revoke execute on function public.my_journey_ids() from anon';
    execute 'revoke execute on function public.my_customer_ids() from anon';
    execute 'revoke execute on function public.my_employee_ids() from anon';
  end if;
  if exists (select 1 from pg_roles where rolname = 'service_role') then
    execute 'grant execute on function public.my_store_ids() to service_role';
    execute 'grant execute on function public.my_journey_ids() to service_role';
    execute 'grant execute on function public.my_customer_ids() to service_role';
    execute 'grant execute on function public.my_employee_ids() to service_role';
  end if;
end $$;

-- ==================================================================
-- 2. Rewrite every policy that calls one of the four helpers.
--
--    For each policy whose USING or WITH CHECK contains a call to
--    is_store_visible / is_journey_visible / is_customer_visible /
--    is_employee_visible (with or without a public. prefix), replace
--    helper(X) with (X in (select public.my_*_ids())), parenthesized.
--    The argument must be a plain column or alias.column -- anything
--    else raises, as does a call under NOT or in a comparison, or a
--    policy that still references a helper after rewriting. Roles,
--    command and permissive/restrictive type are untouched. Idempotent:
--    a second run finds no helper calls and rewrites 0 policies.
-- ==================================================================

do $$
declare
  v_pol record;
  v_new_qual text;
  v_new_wc text;
  v_count int := 0;
  v_helpers constant text :=
    'is_store_visible|is_journey_visible|is_customer_visible|is_employee_visible';
  v_callpat text;
  v_both text;
  v_setfn text;
  v_h text;
begin
  for v_pol in
    select schemaname, tablename, policyname, qual, with_check
    from pg_policies
    where schemaname = 'public'
      and (coalesce(qual, '') ~*
             ('\y(public\.)?(' || v_helpers || ')\s*\(')
        or coalesce(with_check, '') ~*
             ('\y(public\.)?(' || v_helpers || ')\s*\('))
  loop
    v_new_qual := v_pol.qual;
    v_new_wc := v_pol.with_check;
    v_both := coalesce(v_new_qual, '') || ' ' || coalesce(v_new_wc, '');

    -- Forbidden shapes: a call under NOT, or used in a comparison.
    -- The set rewrite keeps boolean semantics only for a bare call.
    if v_both ~* ('\ynot\s+\(?\s*(public\.)?(' || v_helpers || ')\s*\(') then
      raise exception 'policy "%" on %.% uses a visibility helper under NOT',
        v_pol.policyname, v_pol.schemaname, v_pol.tablename;
    end if;
    if v_both ~* ('(public\.)?(' || v_helpers ||
        ')\s*\([^)]*\)\s*(=|<>|<=|>=|<|>|!=|is\s+(not\s+)?(true|false|unknown))') then
      raise exception 'policy "%" on %.% compares a visibility helper result',
        v_pol.policyname, v_pol.schemaname, v_pol.tablename;
    end if;
    if v_both ~* ('(=|<>|<=|>=|<|>|!=)\s*(public\.)?(' || v_helpers || ')\s*\(') then
      raise exception 'policy "%" on %.% compares a visibility helper result',
        v_pol.policyname, v_pol.schemaname, v_pol.tablename;
    end if;

    foreach v_h in array string_to_array(v_helpers, '|') loop
      v_setfn := case v_h
        when 'is_store_visible' then 'my_store_ids'
        when 'is_journey_visible' then 'my_journey_ids'
        when 'is_customer_visible' then 'my_customer_ids'
        else 'my_employee_ids'
      end;
      v_callpat := '\y(public\.)?' || v_h ||
        '\s*\(\s*([a-zA-Z_][a-zA-Z0-9_]*(?:\.[a-zA-Z_][a-zA-Z0-9_]*)?)\s*\)';
      v_new_qual := regexp_replace(v_new_qual, v_callpat,
        '(\2 in (select public.' || v_setfn || '()))', 'gi');
      v_new_wc := regexp_replace(v_new_wc, v_callpat,
        '(\2 in (select public.' || v_setfn || '()))', 'gi');
    end loop;

    -- Any surviving call means its argument did not match the strict
    -- column / alias.column form: fail loudly instead of half-applying.
    if coalesce(v_new_qual, '') ~* ('\y(public\.)?(' || v_helpers || ')\s*\(')
       or coalesce(v_new_wc, '') ~* ('\y(public\.)?(' || v_helpers || ')\s*\(') then
      raise exception 'policy "%" on %.% still references a visibility helper after rewrite',
        v_pol.policyname, v_pol.schemaname, v_pol.tablename;
    end if;

    if v_new_qual is distinct from v_pol.qual then
      execute format('alter policy %I on %I.%I using (%s)',
        v_pol.policyname, v_pol.schemaname, v_pol.tablename, v_new_qual);
    end if;
    if v_new_wc is distinct from v_pol.with_check then
      execute format('alter policy %I on %I.%I with check (%s)',
        v_pol.policyname, v_pol.schemaname, v_pol.tablename, v_new_wc);
    end if;
    if v_new_qual is distinct from v_pol.qual
       or v_new_wc is distinct from v_pol.with_check then
      v_count := v_count + 1;
    end if;
  end loop;

  raise notice 'policy rewrite: % policies rewritten', v_count;
end $$;

-- ==================================================================
-- Check row: expect 0 / 4 / 0 / 4 after install.
-- ==================================================================

select
  (select count(*)
     from pg_policies
    where schemaname = 'public'
      and (coalesce(qual, '') ~*
             '\y(public\.)?(is_store_visible|is_journey_visible|is_customer_visible|is_employee_visible)\s*\('
        or coalesce(with_check, '') ~*
             '\y(public\.)?(is_store_visible|is_journey_visible|is_customer_visible|is_employee_visible)\s*\(')
  ) as policies_referencing_helpers,
  (select count(*)
     from pg_proc p
     join pg_namespace n on n.oid = p.pronamespace
     join pg_language l on l.oid = p.prolang
    where n.nspname = 'public'
      and p.proname in ('my_store_ids', 'my_journey_ids',
                        'my_customer_ids', 'my_employee_ids')
      and l.lanname = 'sql'
      and p.provolatile = 's'
      and p.prosecdef
  ) as set_functions_sql_stable_secdef,
  (select count(*)
     from pg_proc p
     join pg_namespace n on n.oid = p.pronamespace
    where n.nspname = 'public'
      and p.proname in ('my_store_ids', 'my_journey_ids',
                        'my_customer_ids', 'my_employee_ids')
      and has_function_privilege('anon', p.oid, 'execute')
  ) as anon_executable_set_functions,
  (select count(*)
     from pg_proc p
     join pg_namespace n on n.oid = p.pronamespace
    where n.nspname = 'public'
      and p.proname in ('my_store_ids', 'my_journey_ids',
                        'my_customer_ids', 'my_employee_ids')
      and has_function_privilege('authenticated', p.oid, 'execute')
  ) as authenticated_executable_set_functions;
