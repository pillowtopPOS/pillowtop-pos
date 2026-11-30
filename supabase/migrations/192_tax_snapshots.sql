-- ============================================================================
-- 192: product tax class and tax snapshot tables (slice T2)
--
--   Additive only. No existing order, balance, commission, payment or
--   spiff function changes, and no consumer is switched to the new
--   amount-due function.
--
--   1. products.charge_type: the catalog tax class. A guard trigger
--      keeps it changeable only by owner/admin/manager (the roles that
--      manage products); reps cannot set it. Existing products and
--      existing product write paths are untouched.
--   2. A BEFORE trigger on journey_line_items derives charge_type from
--      the line's product, so a client can never choose a line's tax
--      class. Lines with exchange_line_role keep whatever they have and
--      are excluded from tax calculation this slice (exchange tax is a
--      later slice). The select below reports how many such lines exist
--      at migration time.
--   3. Snapshot tables: order_tax_snapshots (one row per journey),
--      order_tax_lines (per jurisdiction per charge type per address
--      group; the unique index coalesces a null charge_type so the
--      GOODS aggregate row - stored with charge_type null - is one
--      value), order_line_tax (per line display/audit allocation).
--   4. order_tax_events: append-only audit log for exempt, override,
--      waive, freeze and reopen actions, same immutable shape as
--      delivery_stop_events.
--   5. tax_exempt_reasons: company-configurable exempt reasons
--      (T2 addendum). RLS own-company read; writes only through RPCs.
--   6. customer_exemption_certificates extended: customer_id nullable
--      plus partner_name, so a partner resale certificate (the partner's
--      document, not the customer's) lives in the same company-held
--      certificate store and reuses the same RPC surface.
--   7. delivery_fee_rules.fee_applies_to_exempt_orders: Minnesota
--      exempts exempt purchasers; Colorado still charges the fee on
--      lease-to-own deliveries per TBM's accountant.
--
--   ROUNDING CONTRACT (binding): tax is computed once per jurisdiction
--   per charge type per address group over the total taxable base and
--   rounded half up to the cent. Per-line allocations in order_line_tax
--   use largest remainder so they sum exactly to the jurisdiction total;
--   ties go to the later line. All money is integer cents; all rate
--   math is NUMERIC, never float.
--
--   Privilege pattern: RLS on every new table, revoke all from
--   anon/public/authenticated (except tax_exempt_reasons select, which
--   is intentionally readable own-company), access only through
--   security definer functions with set search_path = public.
--   Re-runnable: if not exists / or replace / drop ... if exists.
--   No UPDATE or DELETE statements without a WHERE anywhere.
-- ============================================================================

-- ----------------------------------------------------------------------------
-- 1. products.charge_type + guard trigger
-- ----------------------------------------------------------------------------

alter table public.products
  add column if not exists charge_type text not null default 'GOODS';

alter table public.products
  drop constraint if exists products_charge_type_check;
alter table public.products
  add constraint products_charge_type_check
  check (charge_type in (
    'GOODS', 'DELIVERY', 'HAUL_AWAY', 'INSTALLATION', 'PROTECTION',
    'OTHER_SERVICE', 'TRADE_IN', 'FEE'
  ));

comment on column public.products.charge_type is
  'Catalog tax class copied onto new line items by trg_line_item_charge_type. Only owner, admin and manager can set a non-GOODS value.';

-- The products table is writable through RLS by any company employee
-- today, so the "who may change the tax class" rule lives in this
-- trigger: a non-GOODS insert value or any charge_type update needs an
-- owner, admin or manager caller. Calls with no auth.uid (service role,
-- migration-time writes) pass.
create or replace function public.guard_product_charge_type()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
declare
  v_role text;
begin
  if tg_op = 'INSERT' and new.charge_type = 'GOODS' then
    return new;
  end if;
  if tg_op = 'UPDATE'
     and new.charge_type is not distinct from old.charge_type then
    return new;
  end if;

  if auth.uid() is null then
    return new;
  end if;
  select e.role into v_role
  from public.employees e
  where e.auth_user_id = auth.uid()
    and e.is_active;
  if v_role in ('owner', 'admin', 'manager') then
    return new;
  end if;
  raise exception 'You do not have permission to change product tax class';
end;
$$;

revoke execute on function public.guard_product_charge_type()
  from public, anon, authenticated;

drop trigger if exists trg_product_charge_type on public.products;
create trigger trg_product_charge_type
  before insert or update on public.products
  for each row execute function public.guard_product_charge_type();

-- ----------------------------------------------------------------------------
-- 2. journey_line_items charge_type derivation trigger. The client's
--    column grant stays (visible), but this trigger makes the value
--    server-owned: product lines inherit products.charge_type, product-
--    less lines are GOODS, exchange_role lines are left alone.
-- ----------------------------------------------------------------------------

create or replace function public.derive_line_item_charge_type()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
begin
  if new.exchange_line_role is null then
    if new.product_id is not null then
      select p.charge_type into new.charge_type
      from public.products p
      where p.id = new.product_id;
      new.charge_type := coalesce(new.charge_type, 'GOODS');
    else
      new.charge_type := 'GOODS';
    end if;
  end if;
  return new;
end;
$$;

revoke execute on function public.derive_line_item_charge_type()
  from public, anon, authenticated;

drop trigger if exists trg_line_item_charge_type on public.journey_line_items;
create trigger trg_line_item_charge_type
  before insert or update on public.journey_line_items
  for each row execute function public.derive_line_item_charge_type();

-- Report: exchange lines excluded from tax calculation this slice.
select count(*) as exchange_lines_excluded_from_tax
from public.journey_line_items
where exchange_line_role is not null;

-- ----------------------------------------------------------------------------
-- 3. Snapshot tables.
-- ----------------------------------------------------------------------------

create table if not exists public.order_tax_snapshots (
  journey_id uuid primary key references public.sleep_journeys (id) on delete cascade,
  company_id uuid not null references public.companies (id) on delete cascade,
  provider text,
  status text not null default 'NEEDS_RECALC'
    check (status in (
      'OK', 'LOOKUP_FAILED', 'MANUAL', 'EXEMPT', 'NO_ADDRESS',
      'NEEDS_RECALC', 'NOT_CONFIGURED'
    )),
  inputs_hash text,
  address_groups jsonb not null default '[]',
  raw_response jsonb,
  rule_resolution jsonb not null default '{}',
  manual_override jsonb,
  exempt boolean not null default false,
  exempt_reason_id uuid,
  certificate_number text,
  exempt_note text,
  exempted_by uuid references public.employees (id) on delete set null,
  exempted_at timestamptz,
  exempt_certificate_id uuid,
  tax_total_cents integer not null default 0 check (tax_total_cents >= 0),
  computed_at timestamptz,
  frozen_at timestamptz,
  reopened_at timestamptz,
  reopened_reason text,
  created_at timestamptz not null default now()
);

comment on table public.order_tax_snapshots is
  'One tax computation snapshot per journey. exempt_reason_id points at tax_exempt_reasons (added below); exempt_certificate_id at customer_exemption_certificates. manual_override: {rate_bp, reason, employee_id, at}.';

create table if not exists public.order_tax_lines (
  id uuid primary key default gen_random_uuid(),
  journey_id uuid not null
    references public.order_tax_snapshots (journey_id) on delete cascade,
  company_id uuid not null references public.companies (id) on delete cascade,
  address_group text not null,
  jurisdiction_type text,
  jurisdiction_name text not null,
  jurisdiction_code text,
  charge_type text
    check (charge_type is null or charge_type in (
      'GOODS', 'DELIVERY', 'HAUL_AWAY', 'INSTALLATION', 'PROTECTION',
      'OTHER_SERVICE', 'TRADE_IN', 'FEE'
    )),
  taxable_cents integer not null default 0,
  rate_bp integer not null default 0,
  tax_cents integer not null default 0,
  answer text check (answer is null or answer in ('taxable', 'exempt')),
  created_at timestamptz not null default now()
);

comment on table public.order_tax_lines is
  'Authoritative tax per jurisdiction per charge type per address group. charge_type null is the GOODS aggregate. Jurisdictions the provider answered exempt are kept with zero tax for reporting.';

-- A null charge_type is one value, not distinct rows.
create unique index if not exists idx_order_tax_lines_unique
  on public.order_tax_lines (
    journey_id, address_group, jurisdiction_name,
    coalesce(jurisdiction_code, ''), coalesce(charge_type, '')
  );

create table if not exists public.order_line_tax (
  line_item_id uuid not null
    references public.journey_line_items (id) on delete cascade,
  address_group text not null,
  jurisdiction_name text not null,
  journey_id uuid not null
    references public.sleep_journeys (id) on delete cascade,
  company_id uuid not null references public.companies (id) on delete cascade,
  taxable_cents integer not null default 0,
  tax_cents integer not null default 0,
  primary key (line_item_id, address_group, jurisdiction_name)
);

comment on table public.order_line_tax is
  'Per-line tax allocation for display and audit only; largest-remainder sums match order_tax_lines exactly. The jurisdiction totals in order_tax_lines are authoritative.';

alter table public.order_tax_snapshots enable row level security;
alter table public.order_tax_lines enable row level security;
alter table public.order_line_tax enable row level security;

-- Own-company select policies exist for defense in depth; the grants are
-- still fully revoked, so all reads go through journey_tax_view.
drop policy if exists tax_snapshots_select_own on public.order_tax_snapshots;
create policy tax_snapshots_select_own on public.order_tax_snapshots
  for select to authenticated
  using (public.is_own_company(company_id));

drop policy if exists tax_lines_select_own on public.order_tax_lines;
create policy tax_lines_select_own on public.order_tax_lines
  for select to authenticated
  using (public.is_own_company(company_id));

drop policy if exists line_tax_select_own on public.order_line_tax;
create policy line_tax_select_own on public.order_line_tax
  for select to authenticated
  using (public.is_own_company(company_id));

revoke all on public.order_tax_snapshots from anon, public, authenticated;
revoke all on public.order_tax_lines from anon, public, authenticated;
revoke all on public.order_line_tax from anon, public, authenticated;

-- ----------------------------------------------------------------------------
-- 4. order_tax_events: append-only audit (delivery_stop_events shape).
-- ----------------------------------------------------------------------------

create table if not exists public.order_tax_events (
  id uuid primary key default gen_random_uuid(),
  company_id uuid not null references public.companies (id) on delete cascade,
  journey_id uuid not null references public.sleep_journeys (id) on delete cascade,
  action text not null,
  detail jsonb not null default '{}',
  actor_id uuid references public.employees (id) on delete set null,
  created_at timestamptz not null default now()
);

comment on table public.order_tax_events is
  'Append-only audit for tax actions: exempt set/cleared, manual override, fee waived, frozen, reopened.';

create index if not exists idx_order_tax_events_journey
  on public.order_tax_events (journey_id);

alter table public.order_tax_events enable row level security;
revoke all on public.order_tax_events from anon, public, authenticated;

create or replace function public.order_tax_events_immutable()
returns trigger
language plpgsql
as $$
begin
  raise exception 'Tax event history cannot be changed.';
end;
$$;

revoke execute on function public.order_tax_events_immutable()
  from public, anon, authenticated;

drop trigger if exists trg_order_tax_events_immutable on public.order_tax_events;
create trigger trg_order_tax_events_immutable
  before update or delete on public.order_tax_events
  for each row execute function public.order_tax_events_immutable();

-- ----------------------------------------------------------------------------
-- 5. tax_exempt_reasons: company-configurable reasons an order may be
--    exempted under. Read is own-company (the UI lists reasons on the
--    order form); writes only through tax.manage RPCs in 193.
-- ----------------------------------------------------------------------------

create table if not exists public.tax_exempt_reasons (
  id uuid primary key default gen_random_uuid(),
  company_id uuid not null references public.companies (id) on delete cascade,
  code text not null,
  label text not null,
  kind text not null
    check (kind in ('PARTNER_RESALE', 'CUSTOMER_CERT', 'OTHER')),
  requires_certificate_number boolean not null default false,
  requires_manager boolean not null default false,
  requires_note boolean not null default false,
  partner_name text,
  partner_certificate_on_file boolean not null default false,
  certificate_id uuid
    references public.customer_exemption_certificates (id) on delete set null,
  active boolean not null default true,
  sort_order integer not null default 0,
  created_at timestamptz not null default now(),
  unique (company_id, code)
);

comment on table public.tax_exempt_reasons is
  'Company-configurable exempt reasons. PARTNER_RESALE needs the partner resale certificate on file (flag or a linked company certificate); requires_certificate_number / requires_manager / requires_note gate set_order_tax_exempt.';

alter table public.order_tax_snapshots
  drop constraint if exists order_tax_snapshots_exempt_reason_id_fkey;
alter table public.order_tax_snapshots
  add constraint order_tax_snapshots_exempt_reason_id_fkey
  foreign key (exempt_reason_id)
  references public.tax_exempt_reasons (id) on delete set null;

alter table public.order_tax_snapshots
  drop constraint if exists order_tax_snapshots_exempt_certificate_id_fkey;
alter table public.order_tax_snapshots
  add constraint order_tax_snapshots_exempt_certificate_id_fkey
  foreign key (exempt_certificate_id)
  references public.customer_exemption_certificates (id) on delete set null;

alter table public.tax_exempt_reasons enable row level security;
drop policy if exists tax_exempt_reasons_select_own on public.tax_exempt_reasons;
create policy tax_exempt_reasons_select_own on public.tax_exempt_reasons
  for select to authenticated
  using (public.is_own_company(company_id));

-- The reason list is intentionally readable; no direct writes.
grant select on public.tax_exempt_reasons to authenticated;
revoke insert, update, delete on public.tax_exempt_reasons
  from anon, public, authenticated;
revoke all on public.tax_exempt_reasons from anon, public;

-- ----------------------------------------------------------------------------
-- 6. Company-level (partner) certificates live in the same store:
--    customer_id becomes nullable and partner_name marks a certificate
--    held for a financing/leasing partner rather than a customer.
-- ----------------------------------------------------------------------------

alter table public.customer_exemption_certificates
  alter column customer_id drop not null;
alter table public.customer_exemption_certificates
  add column if not exists partner_name text;
alter table public.customer_exemption_certificates
  drop constraint if exists customer_exemption_certificates_holder_check;
alter table public.customer_exemption_certificates
  add constraint customer_exemption_certificates_holder_check
  check (customer_id is not null or partner_name is not null);

comment on column public.customer_exemption_certificates.partner_name is
  'Set for company-held partner certificates (a resale certificate belongs to the partner, not a customer). Exactly one of customer_id or partner_name must be set.';

-- ----------------------------------------------------------------------------
-- 7. delivery_fee_rules: whether the fee still applies on exempt orders.
-- ----------------------------------------------------------------------------

alter table public.delivery_fee_rules
  add column if not exists fee_applies_to_exempt_orders boolean not null default false;

comment on column public.delivery_fee_rules.fee_applies_to_exempt_orders is
  'When false the fee is skipped (and live rows voided) on exempt orders (Minnesota exempts exempt purchasers). The Better Mattress Colorado setup passes true: the retail delivery fee still applies to lease-to-own deliveries.';

-- ----------------------------------------------------------------------------
-- Final check: one row of booleans. Expected:
-- false x16 for the snapshot/event tables (4 tables x select/insert/
-- update/delete), tax_exempt_reasons select TRUE, its insert/update/
-- delete FALSE, products charge_type guard and the line trigger present.
-- ----------------------------------------------------------------------------

select
  has_table_privilege('authenticated', 'public.order_tax_snapshots', 'select') as ots_select,
  has_table_privilege('authenticated', 'public.order_tax_snapshots', 'insert') as ots_insert,
  has_table_privilege('authenticated', 'public.order_tax_snapshots', 'update') as ots_update,
  has_table_privilege('authenticated', 'public.order_tax_snapshots', 'delete') as ots_delete,
  has_table_privilege('authenticated', 'public.order_tax_lines', 'select') as otl_select,
  has_table_privilege('authenticated', 'public.order_tax_lines', 'insert') as otl_insert,
  has_table_privilege('authenticated', 'public.order_tax_lines', 'update') as otl_update,
  has_table_privilege('authenticated', 'public.order_tax_lines', 'delete') as otl_delete,
  has_table_privilege('authenticated', 'public.order_line_tax', 'select') as olt_select,
  has_table_privilege('authenticated', 'public.order_line_tax', 'insert') as olt_insert,
  has_table_privilege('authenticated', 'public.order_line_tax', 'update') as olt_update,
  has_table_privilege('authenticated', 'public.order_line_tax', 'delete') as olt_delete,
  has_table_privilege('authenticated', 'public.order_tax_events', 'select') as ote_select,
  has_table_privilege('authenticated', 'public.order_tax_events', 'insert') as ote_insert,
  has_table_privilege('authenticated', 'public.order_tax_events', 'update') as ote_update,
  has_table_privilege('authenticated', 'public.order_tax_events', 'delete') as ote_delete,
  has_table_privilege('authenticated', 'public.tax_exempt_reasons', 'select') as ter_select,
  has_table_privilege('authenticated', 'public.tax_exempt_reasons', 'insert') as ter_insert,
  has_table_privilege('authenticated', 'public.tax_exempt_reasons', 'update') as ter_update,
  has_table_privilege('authenticated', 'public.tax_exempt_reasons', 'delete') as ter_delete;
