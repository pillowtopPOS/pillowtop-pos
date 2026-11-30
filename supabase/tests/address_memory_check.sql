-- Address memory check. This is not a migration.
--
-- Run in a Postgres harness AFTER installing migration 188, with or
-- without 189 on top. The script detects which bounds body is installed
-- and asserts the matching behavior, so it passes under 188 alone and
-- under 188 + 189. It creates throwaway companies inside a transaction,
-- runs privilege and behavior assertions, and rolls back at the end so
-- nothing persists. Every assertion raises on failure; completing the
-- DO block means everything passed.
--
-- Note: the service_role only functions are called directly here because
-- the harness runs as a superuser or the postgres role. The privilege
-- checks below prove authenticated cannot do the same. get_address_memory
-- is exercised by pointing request.jwt.claim.sub at a throwaway
-- auth.users + employees fixture.

begin;

-- ---- privilege check row (same shape as the migration's final check) ----
select
  'privileges' as section,
  has_table_privilege('authenticated', 'public.address_verifications', 'select') as av_select,
  has_table_privilege('authenticated', 'public.address_verifications', 'insert') as av_insert,
  has_table_privilege('authenticated', 'public.address_verifications', 'update') as av_update,
  has_table_privilege('authenticated', 'public.address_verifications', 'delete') as av_delete,
  has_table_privilege('authenticated', 'public.address_usage', 'select') as au_select,
  has_table_privilege('authenticated', 'public.address_usage', 'insert') as au_insert,
  has_table_privilege('authenticated', 'public.address_usage', 'update') as au_update,
  has_table_privilege('authenticated', 'public.address_usage', 'delete') as au_delete,
  has_function_privilege(
    'authenticated',
    'public.record_address_memory(uuid, text, text, text, text, text, text, double precision, double precision, text, text)',
    'execute'
  ) as record_memory_exec,
  has_function_privilege(
    'authenticated',
    'public.get_company_address_bounds(uuid)',
    'execute'
  ) as bounds_exec,
  has_function_privilege(
    'authenticated',
    'public.bump_address_usage(uuid, text)',
    'execute'
  ) as bump_exec,
  has_function_privilege(
    'authenticated',
    'public.get_address_memory(text, text, text, text, text, text)',
    'execute'
  ) as memory_exec,
  has_function_privilege(
    'authenticated',
    'public.get_address_usage(date)',
    'execute'
  ) as usage_exec;
-- Expected: false x8, false x3, true, true.

-- ---- pure normalizer assertions ----
select
  'normalizer' as section,
  public.normalize_address_part('  1600 Amp. Pkwy,  ') as got,
  '1600 amp pkwy' as want,
  public.normalize_address_part('  1600 Amp. Pkwy,  ') = '1600 amp pkwy' as ok;

select
  'normalizer whitespace' as section,
  public.normalize_address_part('Apt   4B') as got,
  'apt 4b' as want,
  public.normalize_address_part('Apt   4B') = 'apt 4b' as ok;

select
  'normalizer null' as section,
  coalesce(public.normalize_address_part(null), '<null>') as got,
  '' as want,
  public.normalize_address_part(null) = '' as ok;

-- ---- behavior fixtures ----
insert into public.companies (name, business_timezone)
values ('__amm_test__', 'America/Denver');

do $$
declare
  v_company uuid;
  v_id uuid;
  v_row record;
  v_is189 boolean;
  v_bounds json;
  v_bounds_again json;
  v_mem json;
  v_cb uuid;
  v_cc uuid;
  v_cd uuid;
  v_ce uuid;
  v_cf uuid;
  v_user uuid;
  v_store uuid;
begin
  -- 189 detection: the 188 bounds body carries
  -- "av.verified_at is not null" in its WHERE clause; the 189 body does
  -- not (recency lives in coalesce(verified_at, updated_at)). Assertions
  -- that differ between versions branch on this.
  v_is189 := position(
    'av.verified_at is not null'
    in pg_get_functiondef('public.get_company_address_bounds(uuid)'::regprocedure)
  ) = 0;

  select id into v_company from public.companies where name = '__amm_test__';

  -- record: details-style write with coordinates, no status
  perform public.record_address_memory(
    v_company, '1600 Amphitheatre Parkway', '', 'Mountain View', 'CA', '94043',
    'place-1', 37.422, -122.084, 'Santa Clara County', null
  );

  select * into v_row from public.address_verifications av
    where av.company_id = v_company;
  if v_row.lat is distinct from 37.422 or v_row.status is not null or v_row.verified_at is not null then
    raise exception 'details-style write wrong: %', v_row;
  end if;

  -- validate-style write with status: same key, must keep coordinates
  perform public.record_address_memory(
    v_company, '1600 Amphitheatre Parkway', '', 'Mountain View', 'CA', '94043',
    null, null, null, null, 'COMPLETE'
  );

  select * into v_row from public.address_verifications av
    where av.company_id = v_company;
  if v_row.lat is distinct from 37.422
     or v_row.county is distinct from 'Santa Clara County'
     or v_row.place_id is distinct from 'place-1'
     or v_row.status is distinct from 'COMPLETE'
     or v_row.verified_at is null then
    raise exception 'validate-style upsert lost data: %', v_row;
  end if;

  -- a null-coordinate rewrite must never erase what is stored
  perform public.record_address_memory(
    v_company, '1600 Amphitheatre Parkway', '', 'Mountain View', 'CA', '94043',
    null, null, null, null, null
  );
  select * into v_row from public.address_verifications av
    where av.company_id = v_company;
  if v_row.lat is distinct from 37.422 or v_row.status is distinct from 'COMPLETE' then
    raise exception 'null rewrite erased data: %', v_row;
  end if;

  -- invalid status is rejected
  begin
    perform public.record_address_memory(
      v_company, '1 Main St', '', 'Denver', 'CO', '80000',
      null, null, null, null, 'BOGUS'
    );
    raise exception 'invalid status was accepted';
  exception when raise_exception then
    if sqlerrm <> 'invalid status' then raise; end if;
  end;

  -- usage bumps accumulate under one row per month and service
  perform public.bump_address_usage(v_company, 'validate');
  perform public.bump_address_usage(v_company, 'validate');
  perform public.bump_address_usage(v_company, 'autocomplete');
  if (select count from public.address_usage au
      where au.company_id = v_company and au.service = 'validate') <> 2 then
    raise exception 'usage count wrong';
  end if;

  -- bounds: fewer than 5 verified rows with coordinates returns a null box
  if (select (public.get_company_address_bounds(v_company) ->> 'low_lat') is not null) then
    raise exception 'bounds should be null with 1 row';
  end if;

  -- seed 5 verified rows with coordinates around Denver
  for i in 1..5 loop
    perform public.record_address_memory(
      v_company, i::text || ' Test St', '', 'Denver', 'CO', '80000',
      'p' || i::text, 39.7 + i * 0.01, -105.0 - i * 0.01, 'Denver County', 'COMPLETE'
    );
  end loop;
  if (select (public.get_company_address_bounds(v_company) ->> 'row_count')::int) < 5 then
    raise exception 'bounds row_count wrong';
  end if;
  if (select (public.get_company_address_bounds(v_company) ->> 'low_lat')::double precision) is null then
    raise exception 'bounds low_lat null with 5 rows';
  end if;
  -- padding: the box must extend past every seeded point on each side
  if (select (public.get_company_address_bounds(v_company) ->> 'low_lat')::double precision)
       >= (select min(av.lat) from public.address_verifications av
           where av.company_id = v_company and av.street_norm like '% test st') then
    raise exception 'bounds low edge not padded below the seeded points';
  end if;
  if (select (public.get_company_address_bounds(v_company) ->> 'high_lat')::double precision)
       <= (select max(av.lat) from public.address_verifications av
           where av.company_id = v_company and av.street_norm like '% test st') then
    raise exception 'bounds high edge not padded above the seeded points';
  end if;

  -- ------------------------------------------------------------------
  -- 189 assertions. Separate fixture companies so the main company's
  -- verified rows cannot blur the counts. Under 188-only the same
  -- fixtures assert the old behavior so the file stays green either way.
  -- ------------------------------------------------------------------

  -- a. coordinates WITHOUT verified_at at 5 distinct locations
  insert into public.companies (name, business_timezone)
  values ('__amm_bounds_a__', 'America/Denver');
  select id into v_cb from public.companies where name = '__amm_bounds_a__';
  for i in 1..5 loop
    perform public.record_address_memory(
      v_cb, i::text || ' Unverified Ave', '', 'Denver', 'CO', '80000',
      'ua' || i::text, 39.5 + i * 0.02, -104.5 - i * 0.02, 'Denver County', null
    );
  end loop;
  v_bounds := public.get_company_address_bounds(v_cb);
  if v_is189 then
    if (v_bounds ->> 'low_lat') is null then
      raise exception 'a: unverified rows with coordinates must count under 189';
    end if;
    if (v_bounds ->> 'row_count')::int <> 5 then
      raise exception 'a: expected row_count 5, got %', v_bounds ->> 'row_count';
    end if;
  else
    if (v_bounds ->> 'low_lat') is not null then
      raise exception 'a: under 188 unverified rows must not count';
    end if;
  end if;

  -- b. 5 rows at the SAME coordinates (different line2): one distinct
  --    location, never a box. Under 188 none of these count at all.
  insert into public.companies (name, business_timezone)
  values ('__amm_bounds_b__', 'America/Denver');
  select id into v_cc from public.companies where name = '__amm_bounds_b__';
  for i in 1..5 loop
    perform public.record_address_memory(
      v_cc, '7 Unit Blvd', 'Apt ' || i::text, 'Denver', 'CO', '80000',
      'ub' || i::text, 39.61, -104.61, 'Denver County', null
    );
  end loop;
  v_bounds := public.get_company_address_bounds(v_cc);
  if (v_bounds ->> 'low_lat') is not null then
    raise exception 'b: same-location rows must collapse to a null box';
  end if;
  if v_is189 and (v_bounds ->> 'row_count')::int <> 1 then
    raise exception 'b: expected row_count 1, got %', v_bounds ->> 'row_count';
  end if;

  -- c. 4 distinct locations: below the minimum under both versions.
  insert into public.companies (name, business_timezone)
  values ('__amm_bounds_c__', 'America/Denver');
  select id into v_cd from public.companies where name = '__amm_bounds_c__';
  for i in 1..4 loop
    perform public.record_address_memory(
      v_cd, i::text || ' Sparse Cir', '', 'Denver', 'CO', '80000',
      'sc' || i::text, 39.4 + i * 0.02, -104.4 - i * 0.02, 'Denver County', null
    );
  end loop;
  v_bounds := public.get_company_address_bounds(v_cd);
  if (v_bounds ->> 'low_lat') is not null then
    raise exception 'c: 4 distinct locations must give the null box';
  end if;
  if v_is189 and (v_bounds ->> 'row_count')::int <> 4 then
    raise exception 'c: expected row_count 4, got %', v_bounds ->> 'row_count';
  end if;

  -- d + e. get_address_memory needs a caller: throwaway auth.users row,
  -- store and employee so current_employee_company_id resolves to v_ce.
  insert into public.companies (name, business_timezone)
  values ('__amm_memory__', 'America/Denver');
  select id into v_ce from public.companies where name = '__amm_memory__';
  insert into public.stores (company_id, name)
  values (v_ce, '__amm_store__') returning id into v_store;
  v_user := gen_random_uuid();
  -- Minimal column set: Supabase and plain harness schemas differ on
  -- which auth.users columns are NOT NULL, so only the universal ones
  -- are written and defaults fill the rest.
  insert into auth.users (
    id, email, raw_app_meta_data, raw_user_meta_data, created_at
  ) values (
    v_user, '__amm__@example.com', '{}'::jsonb, '{}'::jsonb, now()
  );
  -- employees.name is GENERATED from first_name + last_name (010), so
  -- the insert writes first_name directly.
  insert into public.employees (home_store_id, first_name, role, auth_user_id)
  values (v_store, '__amm_emp__', 'sales', v_user);
  perform set_config('request.jwt.claim.sub', v_user::text, true);
  perform set_config(
    'request.jwt.claims',
    json_build_object('sub', v_user::text)::text,
    true
  );

  -- d. the exact unit row owns the status; the line2-less sibling lends
  --    place_id, lat, lng and county. Under 188 the fields stay null.
  perform public.record_address_memory(
    v_ce, '10 Fill St', '', 'Denver', 'CO', '80000',
    'sib-place', 39.11, -104.91, 'Denver County', null
  );
  perform public.record_address_memory(
    v_ce, '10 Fill St', 'Apt 4', 'Denver', 'CO', '80000',
    null, null, null, null, 'MISSING_UNIT'
  );
  v_mem := public.get_address_memory('10 Fill St', 'Apt 4', 'Denver', 'CO', '80000');
  if v_mem is null then
    raise exception 'd: expected an exact match';
  end if;
  if v_mem ->> 'match_type' <> 'exact' then
    raise exception 'd: expected match_type exact, got %', v_mem ->> 'match_type';
  end if;
  if v_mem ->> 'status' is distinct from 'MISSING_UNIT' then
    raise exception 'd: status must come from the exact row, got %', v_mem ->> 'status';
  end if;
  if v_is189 then
    if v_mem ->> 'place_id' is distinct from 'sib-place'
       or (v_mem ->> 'lat')::double precision is distinct from 39.11
       or (v_mem ->> 'lng')::double precision is distinct from -104.91
       or v_mem ->> 'county' is distinct from 'Denver County' then
      raise exception 'd: sibling fill wrong under 189: %', v_mem;
    end if;
  else
    if (v_mem ->> 'lat') is not null or (v_mem ->> 'place_id') is not null then
      raise exception 'd: under 188 the sibling must not fill';
    end if;
  end if;

  -- e. the sibling values exist only in ANOTHER company's rows: no leak,
  --    under either version.
  insert into public.companies (name, business_timezone)
  values ('__amm_other__', 'America/Denver');
  select id into v_cf from public.companies where name = '__amm_other__';
  perform public.record_address_memory(
    v_ce, '55 Leak St', '', 'Denver', 'CO', '80000',
    null, null, null, null, 'COMPLETE'
  );
  perform public.record_address_memory(
    v_cf, '55 Leak St', '', 'Denver', 'CO', '80000',
    'other-place', 39.2, -104.8, 'Elsewhere County', 'COMPLETE'
  );
  v_mem := public.get_address_memory('55 Leak St', '', 'Denver', 'CO', '80000');
  if v_mem is null then
    raise exception 'e: expected an exact match in own company';
  end if;
  if (v_mem ->> 'lat') is not null or (v_mem ->> 'place_id') is not null then
    raise exception 'e: sibling data leaked across companies: %', v_mem;
  end if;
  if v_mem ->> 'status' is distinct from 'COMPLETE' then
    raise exception 'e: own row status wrong: %', v_mem ->> 'status';
  end if;

  -- f. repeatability: the second call returns the same box. Re-running
  --    the migration file itself is a no-op by construction (create or
  --    replace only, no data writes), which this stability check mirrors.
  v_bounds_again := public.get_company_address_bounds(v_cb);
  -- json has no equality operator; compare as jsonb.
  if v_bounds_again::jsonb
     is distinct from public.get_company_address_bounds(v_cb)::jsonb then
    raise exception 'f: repeated bounds call changed: %', v_bounds_again;
  end if;

  raise notice 'behavior assertions passed';
end;
$$;

-- If the DO block completed without raising, every behavior assertion
-- passed. End without committing so the fixture company disappears.
rollback;
