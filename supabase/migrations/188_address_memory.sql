-- ============================================================================
-- 188: address memory and usage meter (slice A2)
--
--   1. public.address_verifications: what Google told us about an address,
--      keyed by company and normalized address parts. Keeps coordinates,
--      county, place id and validation status for later tax and routing
--      work. Never readable or writable directly; everything goes through
--      security definer functions.
--   2. public.normalize_address_part: one immutable normalizer so keys are
--      consistent everywhere.
--   3. public.get_address_memory: the caller's company's best matching row
--      (exact, then ignoring line 2 with status nulled, then by place id),
--      with a fresh flag for the 180 day reuse window.
--   4. public.record_address_memory: service_role only upsert. Never
--      overwrites a non-null lat, lng, county or place id with null, and
--      only stamps status / verified_at when a status is supplied.
--   5. public.get_company_address_bounds: service_role only. Bounding
--      box of the 50 most recently verified rows (5th to 95th
--      percentile, padded), used to bias autocomplete suggestions
--      toward the retailer's region.
--   6. public.address_usage + bump/get: per company, per month, per
--      service Google call counting. Owners and admins read their own
--      company's rows through get_address_usage.
--
-- Re-runnable: create if not exists, create or replace, drop policy if
-- exists. No UPDATE or DELETE without WHERE anywhere in this file.
-- ============================================================================

-- ----------------------------------------------------------------------------
-- 1. Tables
-- ----------------------------------------------------------------------------

create table if not exists public.address_verifications (
  id uuid primary key default gen_random_uuid(),
  company_id uuid not null references public.companies (id) on delete cascade,
  street_norm text not null,
  line2_norm text not null default '',
  city_norm text not null,
  state_norm text not null,
  zip5 text not null,
  place_id text null,
  lat double precision null,
  lng double precision null,
  county text null,
  status text null check (status in ('COMPLETE', 'MISSING_UNIT', 'NOT_CONFIRMED')),
  verified_at timestamptz null,
  source text not null default 'GOOGLE',
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);

create unique index if not exists idx_address_verifications_key
  on public.address_verifications
  (company_id, street_norm, line2_norm, city_norm, state_norm, zip5);

create index if not exists idx_address_verifications_place
  on public.address_verifications (company_id, place_id)
  where place_id is not null;

create index if not exists idx_address_verifications_verified
  on public.address_verifications (company_id, verified_at desc);

alter table public.address_verifications enable row level security;

revoke all on public.address_verifications from anon, public, authenticated;

create table if not exists public.address_usage (
  company_id uuid not null references public.companies (id) on delete cascade,
  month date not null,
  service text not null check (service in ('autocomplete', 'details', 'validate')),
  count integer not null default 0,
  primary key (company_id, month, service)
);

alter table public.address_usage enable row level security;

revoke all on public.address_usage from anon, public, authenticated;

-- ----------------------------------------------------------------------------
-- 2. normalize_address_part: lowercase, trim, collapse inner whitespace,
--    strip commas and periods. Immutable so it is safe in keys.
-- ----------------------------------------------------------------------------

create or replace function public.normalize_address_part(p_text text)
returns text
language sql
immutable
parallel safe
set search_path = public
as $$
  select regexp_replace(
           regexp_replace(lower(trim(coalesce(p_text, ''))), '[,.]', '', 'g'),
           '\s+', ' ', 'g'
         )
$$;

revoke execute on function public.normalize_address_part(text) from public, anon;
grant execute on function public.normalize_address_part(text) to authenticated, service_role;

-- ----------------------------------------------------------------------------
-- 3. get_address_memory: best matching row for the caller's company as one
--    json object or null. Exact key first; then street/city/state/zip
--    ignoring line 2 with status nulled out so the caller re-validates the
--    unit; then by place id. fresh is true only when a status exists and
--    verified_at is within 180 days.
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
-- 4. record_address_memory: service_role only upsert on the normalized key.
-- ----------------------------------------------------------------------------

create or replace function public.record_address_memory(
  p_company_id uuid,
  p_street text,
  p_line2 text,
  p_city text,
  p_state text,
  p_zip text,
  p_place_id text,
  p_lat double precision,
  p_lng double precision,
  p_county text,
  p_status text
)
returns uuid
language plpgsql
security definer
set search_path = public
as $$
declare
  v_street text;
  v_line2 text;
  v_city text;
  v_state text;
  v_zip5 text;
  v_id uuid;
begin
  if p_company_id is null then
    raise exception 'company id is required';
  end if;
  if p_street is null or trim(p_street) = '' then
    raise exception 'street is required';
  end if;
  if p_status is not null and p_status not in ('COMPLETE', 'MISSING_UNIT', 'NOT_CONFIRMED') then
    raise exception 'invalid status';
  end if;

  v_street := public.normalize_address_part(p_street);
  v_line2 := public.normalize_address_part(p_line2);
  v_city := public.normalize_address_part(p_city);
  v_state := public.normalize_address_part(p_state);
  v_zip5 := substring(regexp_replace(coalesce(p_zip, ''), '\D', '', 'g') from 1 for 5);

  insert into public.address_verifications as av (
    company_id, street_norm, line2_norm, city_norm, state_norm, zip5,
    place_id, lat, lng, county, status, verified_at
  ) values (
    p_company_id, v_street, v_line2, v_city, v_state, v_zip5,
    nullif(p_place_id, ''),
    p_lat, p_lng, nullif(p_county, ''),
    p_status,
    case when p_status is not null then now() else null end
  )
  on conflict (company_id, street_norm, line2_norm, city_norm, state_norm, zip5)
  do update set
    -- Coordinates, county and place id are never overwritten with null:
    -- once Google tells us where an address is, later partial writes
    -- (like a validate that only knows the status) cannot erase it.
    place_id = coalesce(excluded.place_id, av.place_id),
    lat = coalesce(excluded.lat, av.lat),
    lng = coalesce(excluded.lng, av.lng),
    county = coalesce(excluded.county, av.county),
    status = case
      when excluded.status is not null then excluded.status
      else av.status
    end,
    verified_at = case
      when excluded.status is not null then excluded.verified_at
      else av.verified_at
    end,
    updated_at = now()
  returning id into v_id;

  return v_id;
end;
$$;

revoke execute on function public.record_address_memory(
  uuid, text, text, text, text, text, text, double precision, double precision, text, text
) from public, anon, authenticated;
grant execute on function public.record_address_memory(
  uuid, text, text, text, text, text, text, double precision, double precision, text, text
) to service_role;

-- ----------------------------------------------------------------------------
-- 5. get_company_address_bounds: service_role only. Bounding box of the
--    50 most recently verified rows that have coordinates, using the 5th
--    and 95th percentile of lat and lng so one far-away outlier cannot
--    stretch the box, padded by 0.1 degrees on each side. Null box when
--    fewer than 5 rows, so the caller knows not to bias.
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
    select av.lat, av.lng
    from public.address_verifications av
    where av.company_id = p_company_id
      and av.lat is not null
      and av.lng is not null
      and av.verified_at is not null
    order by av.verified_at desc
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
-- 6. Usage meter
-- ----------------------------------------------------------------------------

create or replace function public.bump_address_usage(p_company_id uuid, p_service text)
returns void
language plpgsql
security definer
set search_path = public
as $$
begin
  if p_company_id is null then
    raise exception 'company id is required';
  end if;
  if p_service not in ('autocomplete', 'details', 'validate') then
    raise exception 'invalid service';
  end if;

  insert into public.address_usage as au (company_id, month, service, count)
  values (p_company_id, date_trunc('month', now())::date, p_service, 1)
  on conflict (company_id, month, service)
  do update set count = au.count + 1;
end;
$$;

revoke execute on function public.bump_address_usage(uuid, text)
  from public, anon, authenticated;
grant execute on function public.bump_address_usage(uuid, text)
  to service_role;

create or replace function public.get_address_usage(
  p_month date default date_trunc('month', now())::date
)
returns table (month date, service text, count integer)
language plpgsql
stable
security definer
set search_path = public
as $$
declare
  v_role text;
  v_company_id uuid;
begin
  -- Same owner/admin check the company settings functions use.
  select e.role, s.company_id into v_role, v_company_id
  from public.employees e
  join public.stores s on s.id = e.home_store_id
  where e.auth_user_id = auth.uid() and e.is_active;

  if v_role is null or v_role not in ('owner', 'admin') then
    raise exception 'You do not have permission to see address usage';
  end if;

  return query
    select au.month, au.service, au.count
    from public.address_usage au
    where au.company_id = v_company_id
      and au.month = p_month
    order by au.service;
end;
$$;

revoke execute on function public.get_address_usage(date)
  from public, anon;
grant execute on function public.get_address_usage(date)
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
