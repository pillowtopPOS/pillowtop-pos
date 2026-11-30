-- Address memory check. This is not a migration.
--
-- Run in a Postgres harness AFTER installing migration 188. The script
-- creates its own throwaway company inside a transaction, runs privilege
-- and behavior assertions, and rolls back at the end so nothing persists.
-- Every assertion row returns name, expected, actual and ok; ok must be
-- true everywhere.
--
-- Note: the service_role only functions are called directly here because
-- the harness runs as a superuser or the postgres role. The privilege
-- checks below prove authenticated cannot do the same.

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
begin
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

  raise notice 'behavior assertions passed';
end;
$$;

-- If the DO block completed without raising, every behavior assertion
-- passed. End without committing so the fixture company disappears.
rollback;
