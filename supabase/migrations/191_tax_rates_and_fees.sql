-- ============================================================================
-- 191: tax rate tables and retail delivery fees (slice T1)
--
--   Additive only. No existing order behavior, trigger or function
--   changes. Nothing in this file computes or charges tax yet.
--
--   1. manual_tax_rates: the hand-entered rate table (provider MANUAL).
--   2. delivery_fee_rules + delivery_fee_schedules: per-company opt-in
--      state retail delivery fees with dated rate rows (Colorado's fee
--      is indexed every July, so rates are never a constant). Presets
--      live inside apply_delivery_fee_preset and stay off unless a
--      company calls it.
--   3. order_delivery_fees: where charged fees land. Created now, no
--      writers in this slice - the calculation arrives with the tax
--      snapshot work. Fees are NEVER journey_line_items.
--   4. customer_exemption_certificates.
--   5. Read/write RPCs (tax.manage for writes, own-company reads).
--
--   Note for the next slice (order_tax_lines): its unique index must
--   treat a null charge_type as one value - use a coalesce expression
--   index, e.g. unique (snapshot_id, jurisdiction_name,
--   jurisdiction_code, coalesce(charge_type, '')).
--
--   Re-runnable: if not exists / or replace / drop ... if exists.
--   No UPDATE or DELETE statements without a WHERE anywhere.
-- ============================================================================

-- ----------------------------------------------------------------------------
-- 1. manual_tax_rates: hand-entered jurisdiction rates with effective
--    dates. rate_bp is basis points (725 = 7.25 percent).
-- ----------------------------------------------------------------------------

create table if not exists public.manual_tax_rates (
  id uuid primary key default gen_random_uuid(),
  company_id uuid not null references public.companies (id) on delete cascade,
  region text not null,
  jurisdiction text not null default '',
  rate_bp integer not null check (rate_bp between 0 and 100000),
  effective_from date not null,
  effective_to date,
  notes text,
  created_by uuid references public.employees (id) on delete set null,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  check (effective_to is null or effective_to >= effective_from)
);

comment on table public.manual_tax_rates is
  'Hand-entered tax rates per region and jurisdiction with effective dates. The MANUAL provider resolves the newest row whose window contains the order date.';

create index if not exists idx_manual_tax_rates_lookup
  on public.manual_tax_rates (company_id, region, effective_from);

alter table public.manual_tax_rates enable row level security;
revoke all on public.manual_tax_rates from anon, public, authenticated;

-- ----------------------------------------------------------------------------
-- 2. delivery_fee_rules + delivery_fee_schedules
--
--    A rule is a per-company opt-in to a state retail delivery fee.
--    basis: PER_STOP (one fee per fulfillment delivery to an eligible
--    in-state address) or PER_ORDER (one per journey). Schedules are
--    dated rows; the fee calculator picks the row whose window contains
--    the delivery date.
-- ----------------------------------------------------------------------------

create table if not exists public.delivery_fee_rules (
  id uuid primary key default gen_random_uuid(),
  company_id uuid not null references public.companies (id) on delete cascade,
  preset_key text,
  state text not null,
  legal_label text not null check (btrim(legal_label) <> ''),
  basis text not null check (basis in ('PER_STOP', 'PER_ORDER')),
  min_taxable_goods_cents integer not null default 0
    check (min_taxable_goods_cents >= 0),
  fee_taxable boolean not null default false,
  absorbed boolean not null default false,
  active boolean not null default false,
  created_by uuid references public.employees (id) on delete set null,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);

comment on table public.delivery_fee_rules is
  'Per-company opt-in retail delivery fee rules. absorbed = the retailer pays the fee and does not charge or state it to the customer (it is still tracked for reporting). active is the retailer on/off switch; presets never default it on.';

-- At most one row per preset per company; custom rules (preset_key null)
-- are unrestricted.
create unique index if not exists idx_delivery_fee_rules_preset
  on public.delivery_fee_rules (company_id, preset_key)
  where preset_key is not null;

create table if not exists public.delivery_fee_schedules (
  id uuid primary key default gen_random_uuid(),
  rule_id uuid not null references public.delivery_fee_rules (id) on delete cascade,
  amount_cents integer not null check (amount_cents >= 0),
  effective_from date not null,
  effective_to date,
  created_at timestamptz not null default now(),
  unique (rule_id, effective_from),
  check (effective_to is null or effective_to >= effective_from)
);

comment on table public.delivery_fee_schedules is
  'Dated rate rows for a delivery fee rule. Rates are indexed over time (Colorado raises the fee every July), so an amount is never stored as a constant on the rule.';

create index if not exists idx_delivery_fee_schedules_rule
  on public.delivery_fee_schedules (rule_id, effective_from);

alter table public.delivery_fee_rules enable row level security;
alter table public.delivery_fee_schedules enable row level security;
revoke all on public.delivery_fee_rules from anon, public, authenticated;
revoke all on public.delivery_fee_schedules from anon, public, authenticated;

-- ----------------------------------------------------------------------------
-- 3. order_delivery_fees: charged fee instances. Created now so the
--    shape is settled; NOTHING writes rows in this slice. A fee the
--    retailer absorbs is still recorded (charged_cents 0-equivalent
--    reporting) but hidden from customer-facing totals. Voided rows
--    stay for audit and release the uniqueness slots.
-- ----------------------------------------------------------------------------

create table if not exists public.order_delivery_fees (
  id uuid primary key default gen_random_uuid(),
  company_id uuid not null references public.companies (id) on delete cascade,
  journey_id uuid not null references public.sleep_journeys (id) on delete cascade,
  rule_id uuid not null references public.delivery_fee_rules (id),
  delivery_stop_id uuid references public.delivery_stops (id) on delete set null,
  label text not null,
  amount_cents integer not null check (amount_cents >= 0),
  charged_cents integer not null default 0 check (charged_cents >= 0),
  waived boolean not null default false,
  waive_reason text,
  waived_by uuid references public.employees (id) on delete set null,
  absorbed boolean not null default false,
  delivery_state text,
  voided_at timestamptz,
  voided_reason text,
  created_at timestamptz not null default now()
);

comment on table public.order_delivery_fees is
  'Charged state retail delivery fees for a journey. amount_cents is the statutory amount; charged_cents is what the customer pays (0 when waived or absorbed). delivery_stop_id is set for PER_STOP rules, null for PER_ORDER. Never a line item.';

-- One live fee per rule per journey for PER_ORDER rules (delivery_stop_id
-- null); one live fee per rule per stop for PER_STOP rules.
create unique index if not exists idx_order_delivery_fees_per_order
  on public.order_delivery_fees (rule_id, journey_id)
  where delivery_stop_id is null and voided_at is null;

create unique index if not exists idx_order_delivery_fees_per_stop
  on public.order_delivery_fees (rule_id, delivery_stop_id)
  where delivery_stop_id is not null and voided_at is null;

create index if not exists idx_order_delivery_fees_journey
  on public.order_delivery_fees (journey_id) where voided_at is null;

alter table public.order_delivery_fees enable row level security;
revoke all on public.order_delivery_fees from anon, public, authenticated;

-- ----------------------------------------------------------------------------
-- 4. customer_exemption_certificates
-- ----------------------------------------------------------------------------

create table if not exists public.customer_exemption_certificates (
  id uuid primary key default gen_random_uuid(),
  company_id uuid not null references public.companies (id) on delete cascade,
  customer_id uuid not null references public.customers (id) on delete cascade,
  cert_type text not null,
  cert_number text,
  state text,
  expires_on date,
  scope text not null default 'ALL'
    check (scope in ('ALL', 'GOODS_ONLY', 'SPECIFIC')),
  document_path text,
  created_by uuid references public.employees (id) on delete set null,
  created_at timestamptz not null default now()
);

comment on table public.customer_exemption_certificates is
  'Customer tax exemption certificates. scope: ALL exempts the whole order, GOODS_ONLY the goods lines, SPECIFIC individual lines (line list arrives with the snapshot work).';

create index if not exists idx_exemption_certs_customer
  on public.customer_exemption_certificates (company_id, customer_id);

alter table public.customer_exemption_certificates enable row level security;
revoke all on public.customer_exemption_certificates from anon, public, authenticated;

-- ----------------------------------------------------------------------------
-- 5. RPCs. Reads: own company only, any authenticated employee. Writes:
--    tax.manage. All definer, set search_path = public, revoked from
--    public and anon.
-- ----------------------------------------------------------------------------

create or replace function public.list_manual_tax_rates()
returns table (
  id uuid,
  region text,
  jurisdiction text,
  rate_bp integer,
  effective_from date,
  effective_to date,
  notes text
)
language plpgsql
stable
security definer
set search_path = public
as $$
declare
  v_company_id uuid;
begin
  select s.company_id into v_company_id
  from public.employees e
  join public.stores s on s.id = e.home_store_id
  where e.auth_user_id = auth.uid()
    and e.is_active;
  if v_company_id is null then
    return;
  end if;

  return query
    select m.id, m.region, m.jurisdiction, m.rate_bp, m.effective_from,
           m.effective_to, m.notes
    from public.manual_tax_rates m
    where m.company_id = v_company_id
    order by m.region, m.jurisdiction, m.effective_from;
end;
$$;

revoke execute on function public.list_manual_tax_rates()
  from public, anon;
grant execute on function public.list_manual_tax_rates()
  to authenticated;

create or replace function public.upsert_manual_tax_rate(
  p_id uuid,
  p_region text,
  p_jurisdiction text,
  p_rate_bp integer,
  p_effective_from date,
  p_effective_to date,
  p_notes text default null
)
returns uuid
language plpgsql
security definer
set search_path = public
as $$
declare
  v_company_id uuid;
  v_id uuid;
begin
  if not public.has_permission('tax.manage') then
    raise exception 'You do not have permission to manage tax settings';
  end if;
  if p_region is null or btrim(p_region) = '' then
    raise exception 'region is required';
  end if;
  if p_rate_bp is null or p_rate_bp < 0 or p_rate_bp > 100000 then
    raise exception 'rate_bp must be between 0 and 100000';
  end if;
  if p_effective_from is null then
    raise exception 'effective_from is required';
  end if;
  if p_effective_to is not null and p_effective_to < p_effective_from then
    raise exception 'effective_to cannot be before effective_from';
  end if;

  select s.company_id into v_company_id
  from public.employees e
  join public.stores s on s.id = e.home_store_id
  where e.auth_user_id = auth.uid()
    and e.is_active;
  if v_company_id is null then
    raise exception 'no company for caller';
  end if;

  if p_id is null then
    insert into public.manual_tax_rates (
      company_id, region, jurisdiction, rate_bp, effective_from,
      effective_to, notes, created_by
    )
    select v_company_id, upper(btrim(p_region)),
           coalesce(btrim(p_jurisdiction), ''), p_rate_bp,
           p_effective_from, p_effective_to, p_notes, e.id
    from public.employees e
    where e.auth_user_id = auth.uid() and e.is_active
    returning id into v_id;
  else
    update public.manual_tax_rates m set
      region = upper(btrim(p_region)),
      jurisdiction = coalesce(btrim(p_jurisdiction), ''),
      rate_bp = p_rate_bp,
      effective_from = p_effective_from,
      effective_to = p_effective_to,
      notes = p_notes,
      updated_at = now()
    where m.id = p_id
      and m.company_id = v_company_id
    returning m.id into v_id;
    if v_id is null then
      raise exception 'rate row not found';
    end if;
  end if;
  return v_id;
end;
$$;

revoke execute on function public.upsert_manual_tax_rate(
  uuid, text, text, integer, date, date, text
) from public, anon;
grant execute on function public.upsert_manual_tax_rate(
  uuid, text, text, integer, date, date, text
) to authenticated;

create or replace function public.delete_manual_tax_rate(p_id uuid)
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  v_company_id uuid;
begin
  if not public.has_permission('tax.manage') then
    raise exception 'You do not have permission to manage tax settings';
  end if;

  select s.company_id into v_company_id
  from public.employees e
  join public.stores s on s.id = e.home_store_id
  where e.auth_user_id = auth.uid()
    and e.is_active;
  if v_company_id is null then
    raise exception 'no company for caller';
  end if;

  delete from public.manual_tax_rates m
  where m.id = p_id and m.company_id = v_company_id;
end;
$$;

revoke execute on function public.delete_manual_tax_rate(uuid)
  from public, anon;
grant execute on function public.delete_manual_tax_rate(uuid)
  to authenticated;

-- Delivery fee config: each rule with its schedules aggregated.
create or replace function public.list_delivery_fee_rules()
returns table (
  id uuid,
  preset_key text,
  state text,
  legal_label text,
  basis text,
  min_taxable_goods_cents integer,
  fee_taxable boolean,
  absorbed boolean,
  active boolean,
  schedules jsonb
)
language plpgsql
stable
security definer
set search_path = public
as $$
declare
  v_company_id uuid;
begin
  select s.company_id into v_company_id
  from public.employees e
  join public.stores s on s.id = e.home_store_id
  where e.auth_user_id = auth.uid()
    and e.is_active;
  if v_company_id is null then
    return;
  end if;

  return query
    select r.id, r.preset_key, r.state, r.legal_label, r.basis,
           r.min_taxable_goods_cents, r.fee_taxable, r.absorbed, r.active,
           coalesce(
             (
               select jsonb_agg(jsonb_build_object(
                 'id', sc.id,
                 'amount_cents', sc.amount_cents,
                 'effective_from', sc.effective_from,
                 'effective_to', sc.effective_to
               ) order by sc.effective_from)
               from public.delivery_fee_schedules sc
               where sc.rule_id = r.id
             ),
             '[]'::jsonb
           )
    from public.delivery_fee_rules r
    where r.company_id = v_company_id
    order by r.state, r.legal_label;
end;
$$;

revoke execute on function public.list_delivery_fee_rules()
  from public, anon;
grant execute on function public.list_delivery_fee_rules()
  to authenticated;

create or replace function public.upsert_delivery_fee_rule(
  p_id uuid,
  p_preset_key text,
  p_state text,
  p_legal_label text,
  p_basis text,
  p_min_taxable_goods_cents integer,
  p_fee_taxable boolean,
  p_absorbed boolean,
  p_active boolean
)
returns uuid
language plpgsql
security definer
set search_path = public
as $$
declare
  v_company_id uuid;
  v_id uuid;
begin
  if not public.has_permission('tax.manage') then
    raise exception 'You do not have permission to manage tax settings';
  end if;
  if p_state is null or btrim(p_state) = '' then
    raise exception 'state is required';
  end if;
  if p_legal_label is null or btrim(p_legal_label) = '' then
    raise exception 'legal_label is required';
  end if;
  if p_basis not in ('PER_STOP', 'PER_ORDER') then
    raise exception 'invalid basis';
  end if;
  if coalesce(p_min_taxable_goods_cents, 0) < 0 then
    raise exception 'min_taxable_goods_cents cannot be negative';
  end if;

  select s.company_id into v_company_id
  from public.employees e
  join public.stores s on s.id = e.home_store_id
  where e.auth_user_id = auth.uid()
    and e.is_active;
  if v_company_id is null then
    raise exception 'no company for caller';
  end if;

  if p_id is null then
    insert into public.delivery_fee_rules (
      company_id, preset_key, state, legal_label, basis,
      min_taxable_goods_cents, fee_taxable, absorbed, active, created_by
    )
    select v_company_id, nullif(btrim(p_preset_key), ''),
           upper(btrim(p_state)), btrim(p_legal_label), p_basis,
           coalesce(p_min_taxable_goods_cents, 0), coalesce(p_fee_taxable, false),
           coalesce(p_absorbed, false), coalesce(p_active, false), e.id
    from public.employees e
    where e.auth_user_id = auth.uid() and e.is_active
    returning id into v_id;
  else
    update public.delivery_fee_rules r set
      preset_key = nullif(btrim(p_preset_key), ''),
      state = upper(btrim(p_state)),
      legal_label = btrim(p_legal_label),
      basis = p_basis,
      min_taxable_goods_cents = coalesce(p_min_taxable_goods_cents, 0),
      fee_taxable = coalesce(p_fee_taxable, false),
      absorbed = coalesce(p_absorbed, false),
      active = coalesce(p_active, false),
      updated_at = now()
    where r.id = p_id
      and r.company_id = v_company_id
    returning r.id into v_id;
    if v_id is null then
      raise exception 'fee rule not found';
    end if;
  end if;
  return v_id;
end;
$$;

revoke execute on function public.upsert_delivery_fee_rule(
  uuid, text, text, text, text, integer, boolean, boolean, boolean
) from public, anon;
grant execute on function public.upsert_delivery_fee_rule(
  uuid, text, text, text, text, integer, boolean, boolean, boolean
) to authenticated;

create or replace function public.upsert_delivery_fee_schedule(
  p_id uuid,
  p_rule_id uuid,
  p_amount_cents integer,
  p_effective_from date,
  p_effective_to date
)
returns uuid
language plpgsql
security definer
set search_path = public
as $$
declare
  v_company_id uuid;
  v_id uuid;
begin
  if not public.has_permission('tax.manage') then
    raise exception 'You do not have permission to manage tax settings';
  end if;
  if p_amount_cents is null or p_amount_cents < 0 then
    raise exception 'amount_cents must be 0 or more';
  end if;
  if p_effective_from is null then
    raise exception 'effective_from is required';
  end if;
  if p_effective_to is not null and p_effective_to < p_effective_from then
    raise exception 'effective_to cannot be before effective_from';
  end if;

  select r.company_id into v_company_id
  from public.delivery_fee_rules r
  where r.id = p_rule_id;
  if v_company_id is null or not public.is_own_company(v_company_id) then
    raise exception 'fee rule not found';
  end if;

  if p_id is null then
    insert into public.delivery_fee_schedules (
      rule_id, amount_cents, effective_from, effective_to
    ) values (
      p_rule_id, p_amount_cents, p_effective_from, p_effective_to
    )
    on conflict (rule_id, effective_from) do update set
      amount_cents = excluded.amount_cents,
      effective_to = excluded.effective_to
    returning id into v_id;
  else
    update public.delivery_fee_schedules sc set
      amount_cents = p_amount_cents,
      effective_from = p_effective_from,
      effective_to = p_effective_to
    where sc.id = p_id
      and sc.rule_id = p_rule_id
    returning sc.id into v_id;
    if v_id is null then
      raise exception 'schedule row not found';
    end if;
  end if;
  return v_id;
end;
$$;

revoke execute on function public.upsert_delivery_fee_schedule(
  uuid, uuid, integer, date, date
) from public, anon;
grant execute on function public.upsert_delivery_fee_schedule(
  uuid, uuid, integer, date, date
) to authenticated;

create or replace function public.delete_delivery_fee_schedule(p_id uuid)
returns void
language plpgsql
security definer
set search_path = public
as $$
begin
  if not public.has_permission('tax.manage') then
    raise exception 'You do not have permission to manage tax settings';
  end if;

  delete from public.delivery_fee_schedules sc
  using public.delivery_fee_rules r
  where sc.rule_id = r.id
    and sc.id = p_id
    and public.is_own_company(r.company_id);
end;
$$;

revoke execute on function public.delete_delivery_fee_schedule(uuid)
  from public, anon;
grant execute on function public.delete_delivery_fee_schedule(uuid)
  to authenticated;

-- ----------------------------------------------------------------------------
-- apply_delivery_fee_preset: creates the company's rule from a preset
-- with active as given by the caller (default false - a preset is never
-- on unless the retailer asks). Presets:
--   CO_RDF  Colorado Retail Delivery Fee, label "Retail Delivery Fee",
--           PER_STOP, no minimum, not taxable, customer-charged:
--           28 cents 2025-07-01 to 2026-06-30, 31 cents from 2026-07-01.
--   MN_RDF  Minnesota fee, label "Road Improvement and Food Delivery
--           Fee", PER_STOP, only when taxable goods reach 10000 cents:
--           50 cents from 2024-07-01.
-- Idempotent: the rule upserts on (company_id, preset_key) and each
-- schedule upserts on (rule_id, effective_from).
-- ----------------------------------------------------------------------------

create or replace function public.apply_delivery_fee_preset(
  p_preset text,
  p_active boolean default false
)
returns uuid
language plpgsql
security definer
set search_path = public
as $$
declare
  v_company_id uuid;
  v_rule_id uuid;
  v_state text;
  v_label text;
  v_basis text;
  v_min integer;
begin
  if not public.has_permission('tax.manage') then
    raise exception 'You do not have permission to manage tax settings';
  end if;
  if p_preset = 'CO_RDF' then
    v_state := 'CO';
    v_label := 'Retail Delivery Fee';
    v_basis := 'PER_STOP';
    v_min := 0;
  elsif p_preset = 'MN_RDF' then
    v_state := 'MN';
    v_label := 'Road Improvement and Food Delivery Fee';
    v_basis := 'PER_STOP';
    v_min := 10000;
  else
    raise exception 'unknown preset';
  end if;

  select s.company_id into v_company_id
  from public.employees e
  join public.stores s on s.id = e.home_store_id
  where e.auth_user_id = auth.uid()
    and e.is_active;
  if v_company_id is null then
    raise exception 'no company for caller';
  end if;

  insert into public.delivery_fee_rules (
    company_id, preset_key, state, legal_label, basis,
    min_taxable_goods_cents, fee_taxable, absorbed, active, created_by
  )
  select v_company_id, p_preset, v_state, v_label, v_basis, v_min,
         false, false, coalesce(p_active, false), e.id
  from public.employees e
  where e.auth_user_id = auth.uid() and e.is_active
  on conflict (company_id, preset_key) where preset_key is not null
  do update set
    state = excluded.state,
    legal_label = excluded.legal_label,
    basis = excluded.basis,
    min_taxable_goods_cents = excluded.min_taxable_goods_cents,
    active = excluded.active,
    updated_at = now()
  returning id into v_rule_id;

  if p_preset = 'CO_RDF' then
    insert into public.delivery_fee_schedules (
      rule_id, amount_cents, effective_from, effective_to
    ) values
      (v_rule_id, 28, date '2025-07-01', date '2026-06-30'),
      (v_rule_id, 31, date '2026-07-01', null)
    on conflict (rule_id, effective_from) do update set
      amount_cents = excluded.amount_cents,
      effective_to = excluded.effective_to;
  elsif p_preset = 'MN_RDF' then
    insert into public.delivery_fee_schedules (
      rule_id, amount_cents, effective_from, effective_to
    ) values
      (v_rule_id, 50, date '2024-07-01', null)
    on conflict (rule_id, effective_from) do update set
      amount_cents = excluded.amount_cents,
      effective_to = excluded.effective_to;
  end if;

  return v_rule_id;
end;
$$;

revoke execute on function public.apply_delivery_fee_preset(text, boolean)
  from public, anon;
grant execute on function public.apply_delivery_fee_preset(text, boolean)
  to authenticated;

-- ----------------------------------------------------------------------------
-- Exemption certificates.
-- ----------------------------------------------------------------------------

create or replace function public.list_exemption_certificates(p_customer_id uuid)
returns table (
  id uuid,
  customer_id uuid,
  cert_type text,
  cert_number text,
  state text,
  expires_on date,
  scope text,
  document_path text
)
language plpgsql
stable
security definer
set search_path = public
as $$
declare
  v_company_id uuid;
begin
  select s.company_id into v_company_id
  from public.employees e
  join public.stores s on s.id = e.home_store_id
  where e.auth_user_id = auth.uid()
    and e.is_active;
  if v_company_id is null then
    return;
  end if;

  return query
    select c.id, c.customer_id, c.cert_type, c.cert_number, c.state,
           c.expires_on, c.scope, c.document_path
    from public.customer_exemption_certificates c
    where c.company_id = v_company_id
      and (p_customer_id is null or c.customer_id = p_customer_id)
    order by c.customer_id, c.state;
end;
$$;

revoke execute on function public.list_exemption_certificates(uuid)
  from public, anon;
grant execute on function public.list_exemption_certificates(uuid)
  to authenticated;

create or replace function public.upsert_exemption_certificate(
  p_id uuid,
  p_customer_id uuid,
  p_cert_type text,
  p_cert_number text,
  p_state text,
  p_expires_on date,
  p_scope text,
  p_document_path text default null
)
returns uuid
language plpgsql
security definer
set search_path = public
as $$
declare
  v_company_id uuid;
  v_id uuid;
begin
  if not public.has_permission('tax.manage') then
    raise exception 'You do not have permission to manage tax settings';
  end if;
  if p_customer_id is null then
    raise exception 'customer_id is required';
  end if;
  if p_cert_type is null or btrim(p_cert_type) = '' then
    raise exception 'cert_type is required';
  end if;
  if p_scope is not null and p_scope not in ('ALL', 'GOODS_ONLY', 'SPECIFIC') then
    raise exception 'invalid scope';
  end if;

  select s.company_id into v_company_id
  from public.employees e
  join public.stores s on s.id = e.home_store_id
  where e.auth_user_id = auth.uid()
    and e.is_active;
  if v_company_id is null then
    raise exception 'no company for caller';
  end if;

  if p_id is null then
    insert into public.customer_exemption_certificates (
      company_id, customer_id, cert_type, cert_number, state,
      expires_on, scope, document_path, created_by
    )
    select v_company_id, p_customer_id, btrim(p_cert_type), p_cert_number,
           nullif(upper(btrim(p_state)), ''), p_expires_on,
           coalesce(p_scope, 'ALL'), p_document_path, e.id
    from public.employees e
    where e.auth_user_id = auth.uid() and e.is_active
    returning id into v_id;
  else
    update public.customer_exemption_certificates c set
      customer_id = p_customer_id,
      cert_type = btrim(p_cert_type),
      cert_number = p_cert_number,
      state = nullif(upper(btrim(p_state)), ''),
      expires_on = p_expires_on,
      scope = coalesce(p_scope, 'ALL'),
      document_path = p_document_path
    where c.id = p_id
      and c.company_id = v_company_id
    returning c.id into v_id;
    if v_id is null then
      raise exception 'certificate not found';
    end if;
  end if;
  return v_id;
end;
$$;

revoke execute on function public.upsert_exemption_certificate(
  uuid, uuid, text, text, text, date, text, text
) from public, anon;
grant execute on function public.upsert_exemption_certificate(
  uuid, uuid, text, text, text, date, text, text
) to authenticated;

create or replace function public.delete_exemption_certificate(p_id uuid)
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  v_company_id uuid;
begin
  if not public.has_permission('tax.manage') then
    raise exception 'You do not have permission to manage tax settings';
  end if;

  select s.company_id into v_company_id
  from public.employees e
  join public.stores s on s.id = e.home_store_id
  where e.auth_user_id = auth.uid()
    and e.is_active;
  if v_company_id is null then
    raise exception 'no company for caller';
  end if;

  delete from public.customer_exemption_certificates c
  where c.id = p_id and c.company_id = v_company_id;
end;
$$;

revoke execute on function public.delete_exemption_certificate(uuid)
  from public, anon;
grant execute on function public.delete_exemption_certificate(uuid)
  to authenticated;

-- ----------------------------------------------------------------------------
-- Final check: one row of booleans. Expected:
-- false x15 for the table privileges (5 tables x select/insert/update),
-- true x3 for read RPC grants (rates, fee rules, certs).
-- ----------------------------------------------------------------------------

select
  has_table_privilege('authenticated', 'public.manual_tax_rates', 'select') as mtr_select,
  has_table_privilege('authenticated', 'public.manual_tax_rates', 'insert') as mtr_insert,
  has_table_privilege('authenticated', 'public.manual_tax_rates', 'update') as mtr_update,
  has_table_privilege('authenticated', 'public.delivery_fee_rules', 'select') as dfr_select,
  has_table_privilege('authenticated', 'public.delivery_fee_rules', 'insert') as dfr_insert,
  has_table_privilege('authenticated', 'public.delivery_fee_rules', 'update') as dfr_update,
  has_table_privilege('authenticated', 'public.delivery_fee_schedules', 'select') as dfs_select,
  has_table_privilege('authenticated', 'public.delivery_fee_schedules', 'insert') as dfs_insert,
  has_table_privilege('authenticated', 'public.delivery_fee_schedules', 'update') as dfs_update,
  has_table_privilege('authenticated', 'public.order_delivery_fees', 'select') as odf_select,
  has_table_privilege('authenticated', 'public.order_delivery_fees', 'insert') as odf_insert,
  has_table_privilege('authenticated', 'public.order_delivery_fees', 'update') as odf_update,
  has_table_privilege('authenticated', 'public.customer_exemption_certificates', 'select') as cec_select,
  has_table_privilege('authenticated', 'public.customer_exemption_certificates', 'insert') as cec_insert,
  has_table_privilege('authenticated', 'public.customer_exemption_certificates', 'update') as cec_update,
  has_function_privilege('authenticated', 'public.list_manual_tax_rates()', 'execute') as rates_list_exec,
  has_function_privilege('authenticated', 'public.list_delivery_fee_rules()', 'execute') as rules_list_exec,
  has_function_privilege('authenticated', 'public.list_exemption_certificates(uuid)', 'execute') as certs_list_exec;
