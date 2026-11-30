-- ============================================================================
-- 189: address memory bounds fix (slice A2b)
--
--   Instinct found two splits in the 188 behavior:
--     * details writes carry coordinates with status null; validate writes
--       carry status without coordinates. When the rep types a unit number
--       the two land on different rows (different line2 key), so no row had
--       lat + lng + verified_at and get_company_address_bounds never started
--       biasing. The bounds reader now counts every row with coordinates,
--       collapsing to distinct locations.
--     * The same split left a unit row with no county or coordinates for
--       tax and routing. get_address_memory now backfills null place_id,
--       lat, lng and county from the newest sibling row on the same street
--       (any line2). Status and verified_at are never copied - the sibling
--       only lends location data.
--
--   Function signatures and grants are unchanged from 188:
--   get_company_address_bounds is service_role only, get_address_memory is
--   authenticated. Re-runnable: create or replace only. No UPDATE or
--   DELETE statements anywhere in this file.
-- ============================================================================

-- ----------------------------------------------------------------------------
-- 1. get_company_address_bounds: the bias box now reads every row with
--    coordinates, verified or not, because details writes carry lat/lng
--    without a status. Rows collapse to distinct locations (rounded to 5
--    decimals, about a meter), so unit-level duplicates cannot crowd the
--    50-location window or fake the minimum count. The 50 most recent
--    locations by coalesce(verified_at, updated_at) feed the same 5th to
--    95th percentile box padded 0.1 degrees. Null box under 5 distinct
--    locations; row_count reports the distinct count.
-- ----------------------------------------------------------------------------

create or replace function public.get_company_address_bounds(p_company_id uuid)
returns json
language plpgsql
stable
security definer
set search_path = public
as $$
declare
  v_low_lat double precision;
  v_high_lat double precision;
  v_low_lng double precision;
  v_high_lng double precision;
  v_count integer;
begin
  select
    percentile_cont(0.05) within group (order by t.lat) - 0.1,
    percentile_cont(0.95) within group (order by t.lat) + 0.1,
    percentile_cont(0.05) within group (order by t.lng) - 0.1,
    percentile_cont(0.95) within group (order by t.lng) + 0.1,
    count(*)
    into v_low_lat, v_high_lat, v_low_lng, v_high_lng, v_count
  from (
    select d.lat, d.lng
    from (
      select distinct on (round(av.lat::numeric, 5), round(av.lng::numeric, 5))
        av.lat,
        av.lng,
        coalesce(av.verified_at, av.updated_at) as recency
      from public.address_verifications av
      where av.company_id = p_company_id
        and av.lat is not null
        and av.lng is not null
      order by
        round(av.lat::numeric, 5),
        round(av.lng::numeric, 5),
        coalesce(av.verified_at, av.updated_at) desc
    ) d
    order by d.recency desc
    limit 50
  ) t;

  if v_count is null or v_count < 5 then
    return json_build_object(
      'low_lat', null, 'low_lng', null,
      'high_lat', null, 'high_lng', null,
      'row_count', coalesce(v_count, 0)
    );
  end if;

  return json_build_object(
    'low_lat', v_low_lat,
    'low_lng', v_low_lng,
    'high_lat', v_high_lat,
    'high_lng', v_high_lng,
    'row_count', v_count
  );
end;
$$;

revoke execute on function public.get_company_address_bounds(uuid)
  from public, anon, authenticated;
grant execute on function public.get_company_address_bounds(uuid)
  to service_role;

-- ----------------------------------------------------------------------------
-- 2. get_address_memory: 188 body verbatim, then sibling fill. After the
--    matching row is chosen (exact, no_line2 or place_id) every existing
--    rule stays: status is still nulled and fresh false on a line2-blind
--    match. For place_id, lat, lng and county left null on the chosen row,
--    the newest sibling - same company, same street_norm, city_norm,
--    state_norm and zip5, any line2 - that holds a non-null value lends
--    it. Status and verified_at always come from the chosen row alone.
-- ----------------------------------------------------------------------------

create or replace function public.get_address_memory(
  p_street text,
  p_line2 text,
  p_city text,
  p_state text,
  p_zip text,
  p_place_id text default null
)
returns json
language plpgsql
stable
security definer
set search_path = public
as $$
declare
  v_company_id uuid;
  v_street text;
  v_line2 text;
  v_city text;
  v_state text;
  v_zip5 text;
  v_row public.address_verifications%rowtype;
  v_match text;
  v_ignore_line2 boolean := false;
begin
  v_company_id := public.current_employee_company_id();
  if v_company_id is null then
    return null;
  end if;

  v_street := public.normalize_address_part(p_street);
  v_line2 := public.normalize_address_part(p_line2);
  v_city := public.normalize_address_part(p_city);
  v_state := public.normalize_address_part(p_state);
  v_zip5 := substring(regexp_replace(coalesce(p_zip, ''), '\D', '', 'g') from 1 for 5);

  select * into v_row
  from public.address_verifications av
  where av.company_id = v_company_id
    and av.street_norm = v_street
    and av.line2_norm = v_line2
    and av.city_norm = v_city
    and av.state_norm = v_state
    and av.zip5 = v_zip5
  order by av.verified_at desc nulls last, av.updated_at desc
  limit 1;

  if found then
    v_match := 'exact';
  else
    select * into v_row
    from public.address_verifications av
    where av.company_id = v_company_id
      and av.street_norm = v_street
      and av.city_norm = v_city
      and av.state_norm = v_state
      and av.zip5 = v_zip5
    order by av.verified_at desc nulls last, av.updated_at desc
    limit 1;

    if found then
      v_match := 'no_line2';
      v_ignore_line2 := true;
    elsif p_place_id is not null and p_place_id <> '' then
      select * into v_row
      from public.address_verifications av
      where av.company_id = v_company_id
        and av.place_id = p_place_id
      order by av.verified_at desc nulls last, av.updated_at desc
      limit 1;
      if found then
        v_match := 'place_id';
      end if;
    end if;
  end if;

  if v_match is null then
    return null;
  end if;

  -- Sibling fill (189): the details write and the validate write often
  -- land on different line2 keys for the same building, so location data
  -- one row lacks can live on a sibling. Only null fields are filled and
  -- only with non-null sibling values; the chosen row cannot lose data.
  if v_row.place_id is null then
    select av.place_id into v_row.place_id
    from public.address_verifications av
    where av.company_id = v_company_id
      and av.street_norm = v_street
      and av.city_norm = v_city
      and av.state_norm = v_state
      and av.zip5 = v_zip5
      and av.place_id is not null
    order by av.updated_at desc
    limit 1;
  end if;

  if v_row.lat is null then
    select av.lat into v_row.lat
    from public.address_verifications av
    where av.company_id = v_company_id
      and av.street_norm = v_street
      and av.city_norm = v_city
      and av.state_norm = v_state
      and av.zip5 = v_zip5
      and av.lat is not null
    order by av.updated_at desc
    limit 1;
  end if;

  if v_row.lng is null then
    select av.lng into v_row.lng
    from public.address_verifications av
    where av.company_id = v_company_id
      and av.street_norm = v_street
      and av.city_norm = v_city
      and av.state_norm = v_state
      and av.zip5 = v_zip5
      and av.lng is not null
    order by av.updated_at desc
    limit 1;
  end if;

  if v_row.county is null then
    select av.county into v_row.county
    from public.address_verifications av
    where av.company_id = v_company_id
      and av.street_norm = v_street
      and av.city_norm = v_city
      and av.state_norm = v_state
      and av.zip5 = v_zip5
      and av.county is not null
    order by av.updated_at desc
    limit 1;
  end if;

  return json_build_object(
    'match_type', v_match,
    'place_id', v_row.place_id,
    'lat', v_row.lat,
    'lng', v_row.lng,
    'county', v_row.county,
    -- A line2-blind match carries location data only: the status belongs
    -- to a different unit, so the caller must validate again.
    'status', case when v_ignore_line2 then null else v_row.status end,
    'verified_at', v_row.verified_at,
    'fresh', case
      when v_ignore_line2 then false
      when v_row.status is not null
        and v_row.verified_at is not null
        and v_row.verified_at > now() - interval '180 days' then true
      else false
    end
  );
end;
$$;

revoke execute on function public.get_address_memory(text, text, text, text, text, text)
  from public, anon;
grant execute on function public.get_address_memory(text, text, text, text, text, text)
  to authenticated;

-- ----------------------------------------------------------------------------
-- Final check: one row of booleans. Expected:
-- false x8 for the table privileges, false x3 for the service_role only
-- functions, true x2 for the authenticated functions.
-- ----------------------------------------------------------------------------

select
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
