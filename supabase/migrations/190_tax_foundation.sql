-- ============================================================================
-- 190: tax foundation (slice T1)
--
--   Additive only. No existing order behavior, trigger or function changes.
--
--   1. Permission keys tax.manage, tax.exempt, tax.waive_fee (178's
--      is_valid_permission_key and seed bodies verbatim plus the new
--      keys, then the usual company backfill).
--   2. company_tax_settings: per-company tax configuration.
--   3. charge_type_tax_rules + charge_type_state_overrides: the default
--      tax rule per charge type with optional per-region overrides.
--   4. journey_line_items.charge_type: ordinary lines classify as goods,
--      delivery, haul-away, installation, protection, other service,
--      trade-in or fee. Tax itself and the state retail delivery fee are
--      NEVER line items - they live in the snapshot and fee tables of
--      later migrations.
--   5. provider_credentials: ciphertext only, zero policies, nothing
--      readable to a browser; no function ever returns plaintext.
--   6. Settings read/write RPCs and the COLORADO_RETAILER preset.
--
--   Privilege pattern: RLS on every new table, revoke all from
--   anon/public/authenticated, access only through security definer
--   functions with set search_path = public and permission checks inside.
--   Re-runnable: if not exists / or replace / drop ... if exists.
--   No UPDATE or DELETE statements without a WHERE anywhere.
-- ============================================================================

-- ----------------------------------------------------------------------------
-- 1. Permission keys: 178's bodies verbatim plus tax.manage (owner, admin),
--    tax.exempt (owner, admin, manager) and tax.waive_fee (owner, admin).
-- ----------------------------------------------------------------------------

create or replace function public.is_valid_permission_key(p_key text)
returns boolean
language sql
immutable
as $$
  select p_key in (
    'sleep_trial.manage_concerns',
    'sleep_trial.start_exchange',
    'sleep_trial.start_return',
    'sleep_trial.request_exceptions',
    'sleep_trial.approve_exceptions',
    'sleep_trial.approve_own_exceptions',
    'sleep_trial.approve_return_exceptions',
    'sleep_trial.override_protector',
    'sleep_trial.correct_dates',
    'sleep_trial.manage_policy',
    'sleep_trial.view_policy_details',
    'inventory.reduce_below_committed',
    'sleep_trial.complete_exchange',
    'inventory.inspect_returns',
    'inventory.manage_inspection_checklist',
    'sleep_trial.void_refund',
    'sleep_trial.reopen_action',
    'units.assign',
    'units.unassign',
    'units.override_set',
    'units.swap',
    'units.void',
    'units.manage_settings',
    'inventory.receive_po',
    'delivery.manage_trucks',
    'delivery.manage_calendar',
    'delivery.book_inside_cutoff',
    'delivery.log_confirmation_calls',
    'delivery.set_windows',
    'orders.mark_fulfilled',
    'orders.backdate_fulfillment',
    'delivery.finalize',
    'orders.pickup_any_location',
    'payments.record_refund',
    'payments.adjust_refund_amount',
    'commission.manage',
    'commission.view_own',
    'commission.payouts_view',
    'commission.payouts_manage',
    'commission.spiffs_manage',
    'commission.spiffs_log_review',
    'tax.manage',
    'tax.exempt',
    'tax.waive_fee'
  );
$$;

revoke execute on function public.is_valid_permission_key(text) from anon;

create or replace function public.seed_sleep_trial_permission_defaults(p_company_id uuid)
returns void
language plpgsql
security definer
set search_path = public
as $$
begin
  insert into public.role_permission_grants (company_id, role, permission_key)
  select p_company_id, g.role, g.permission_key
  from (
    values
      -- manage_concerns: all roles
      ('owner',    'sleep_trial.manage_concerns'),
      ('admin',    'sleep_trial.manage_concerns'),
      ('manager',  'sleep_trial.manage_concerns'),
      ('sales',    'sleep_trial.manage_concerns'),
      ('employee', 'sleep_trial.manage_concerns'),
      -- start_exchange: all roles
      ('owner',    'sleep_trial.start_exchange'),
      ('admin',    'sleep_trial.start_exchange'),
      ('manager',  'sleep_trial.start_exchange'),
      ('sales',    'sleep_trial.start_exchange'),
      ('employee', 'sleep_trial.start_exchange'),
      -- start_return: all roles (161)
      ('owner',    'sleep_trial.start_return'),
      ('admin',    'sleep_trial.start_return'),
      ('manager',  'sleep_trial.start_return'),
      ('sales',    'sleep_trial.start_return'),
      ('employee', 'sleep_trial.start_return'),
      -- request_exceptions: all roles
      ('owner',    'sleep_trial.request_exceptions'),
      ('admin',    'sleep_trial.request_exceptions'),
      ('manager',  'sleep_trial.request_exceptions'),
      ('sales',    'sleep_trial.request_exceptions'),
      ('employee', 'sleep_trial.request_exceptions'),
      -- approve_exceptions: owner, admin, manager
      ('owner',    'sleep_trial.approve_exceptions'),
      ('admin',    'sleep_trial.approve_exceptions'),
      ('manager',  'sleep_trial.approve_exceptions'),
      -- approve_own_exceptions: owner, admin
      ('owner',    'sleep_trial.approve_own_exceptions'),
      ('admin',    'sleep_trial.approve_own_exceptions'),
      -- approve_return_exceptions (168): owner, admin
      ('owner',    'sleep_trial.approve_return_exceptions'),
      ('admin',    'sleep_trial.approve_return_exceptions'),
      -- override_protector: owner, admin
      ('owner',    'sleep_trial.override_protector'),
      ('admin',    'sleep_trial.override_protector'),
      -- correct_dates: owner, admin, manager
      ('owner',    'sleep_trial.correct_dates'),
      ('admin',    'sleep_trial.correct_dates'),
      ('manager',  'sleep_trial.correct_dates'),
      -- manage_policy: owner, admin
      ('owner',    'sleep_trial.manage_policy'),
      ('admin',    'sleep_trial.manage_policy'),
      -- view_policy_details: all roles
      ('owner',    'sleep_trial.view_policy_details'),
      ('admin',    'sleep_trial.view_policy_details'),
      ('manager',  'sleep_trial.view_policy_details'),
      ('sales',    'sleep_trial.view_policy_details'),
      ('employee', 'sleep_trial.view_policy_details'),
      -- reduce_below_committed (084 owner/manager, 085 admin):
      -- owner, admin, manager
      ('owner',    'inventory.reduce_below_committed'),
      ('admin',    'inventory.reduce_below_committed'),
      ('manager',  'inventory.reduce_below_committed'),
      -- complete_exchange (087): owner, admin
      ('owner',    'sleep_trial.complete_exchange'),
      ('admin',    'sleep_trial.complete_exchange'),
      -- inspect_returns (087): owner, admin, manager
      ('owner',    'inventory.inspect_returns'),
      ('admin',    'inventory.inspect_returns'),
      ('manager',  'inventory.inspect_returns'),
      -- manage_inspection_checklist (087): owner, admin
      ('owner',    'inventory.manage_inspection_checklist'),
      ('admin',    'inventory.manage_inspection_checklist'),
      -- void_refund (091): owner, admin
      ('owner',    'sleep_trial.void_refund'),
      ('admin',    'sleep_trial.void_refund'),
      -- reopen_action (164): admin, manager (owner implicit)
      ('admin',    'sleep_trial.reopen_action'),
      ('manager',  'sleep_trial.reopen_action'),
      -- record_refund (162): all roles (R1)
      ('owner',    'payments.record_refund'),
      ('admin',    'payments.record_refund'),
      ('manager',  'payments.record_refund'),
      ('sales',    'payments.record_refund'),
      ('employee', 'payments.record_refund'),
      -- adjust_refund_amount (162): admin, manager
      ('admin',    'payments.adjust_refund_amount'),
      ('manager',  'payments.adjust_refund_amount'),
      -- commission.manage (174): owner, admin
      ('owner',    'commission.manage'),
      ('admin',    'commission.manage'),
      -- commission.view_own (174): all roles
      ('owner',    'commission.view_own'),
      ('admin',    'commission.view_own'),
      ('manager',  'commission.view_own'),
      ('sales',    'commission.view_own'),
      ('employee', 'commission.view_own'),
      -- commission.payouts_view (176): owner, admin
      ('owner',    'commission.payouts_view'),
      ('admin',    'commission.payouts_view'),
      -- commission.payouts_manage (176): owner, admin
      ('owner',    'commission.payouts_manage'),
      ('admin',    'commission.payouts_manage'),
      -- commission.spiffs_manage (178): owner, admin
      ('owner',    'commission.spiffs_manage'),
      ('admin',    'commission.spiffs_manage'),
      -- commission.spiffs_log_review (178): all roles
      ('owner',    'commission.spiffs_log_review'),
      ('admin',    'commission.spiffs_log_review'),
      ('manager',  'commission.spiffs_log_review'),
      ('sales',    'commission.spiffs_log_review'),
      ('employee', 'commission.spiffs_log_review'),
      -- tax.manage (190): owner, admin
      ('owner',    'tax.manage'),
      ('admin',    'tax.manage'),
      -- tax.exempt (190): owner, admin, manager
      ('owner',    'tax.exempt'),
      ('admin',    'tax.exempt'),
      ('manager',  'tax.exempt'),
      -- tax.waive_fee (190): owner, admin
      ('owner',    'tax.waive_fee'),
      ('admin',    'tax.waive_fee')
  ) as g(role, permission_key)
  on conflict (company_id, role, permission_key) do nothing;
end;
$$;

revoke execute on function public.seed_sleep_trial_permission_defaults(uuid)
  from public, anon, authenticated;

-- Backfill every existing company (new ones get it through the
-- companies-insert trigger installed in 066).
select public.seed_sleep_trial_permission_defaults(id) from public.companies;

-- ----------------------------------------------------------------------------
-- 2. company_tax_settings: one row per company, only through RPCs.
--    tax_ids is a jsonb array of {label, value} pairs so a company can
--    carry several registrations (state license, local, other country
--    later). No tax-inclusive flag in this slice.
-- ----------------------------------------------------------------------------

create table if not exists public.company_tax_settings (
  company_id uuid primary key references public.companies (id) on delete cascade,
  tax_ids jsonb not null default '[]',
  default_provider text not null default 'NONE'
    check (default_provider in ('MANUAL', 'TTR', 'NONE')),
  origin_state text,
  updated_at timestamptz not null default now(),
  created_at timestamptz not null default now()
);

comment on table public.company_tax_settings is
  'Per-company tax configuration. default_provider picks the rate source; tax_ids holds {label, value} registration numbers.';

alter table public.company_tax_settings enable row level security;
revoke all on public.company_tax_settings from anon, public, authenticated;

-- ----------------------------------------------------------------------------
-- 3. charge_type_tax_rules: the retailer default rule per charge type,
--    plus per-region overrides in the child table. Rules:
--      NOT_TAXABLE            - never taxed
--      TAXABLE_AT_ORDER_RATE  - taxed like the goods on the order
--      FOLLOW_ITEMS           - base split pro rata to taxable goods
--      FIXED_RATE             - hand-entered rate (fixed_rate_bp)
--      PROVIDER_ANSWER        - the provider's taxable/exempt answer and
--                               rate for provider_product_id
--    When a lookup cannot run or fails, fallback_rule applies (any rule
--    except PROVIDER_ANSWER, which would recurse into another lookup).
--    counts_toward_commission defaults true for every charge type: the
--    margin-based engine in 175+ must see identical lines before and
--    after this work. Nothing here changes commission behavior.
-- ----------------------------------------------------------------------------

create table if not exists public.charge_type_tax_rules (
  id uuid primary key default gen_random_uuid(),
  company_id uuid not null references public.companies (id) on delete cascade,
  charge_type text not null
    check (charge_type in (
      'GOODS', 'DELIVERY', 'HAUL_AWAY', 'INSTALLATION', 'PROTECTION',
      'OTHER_SERVICE', 'TRADE_IN', 'FEE'
    )),
  rule text not null
    check (rule in (
      'NOT_TAXABLE', 'TAXABLE_AT_ORDER_RATE', 'FOLLOW_ITEMS',
      'FIXED_RATE', 'PROVIDER_ANSWER'
    )),
  fixed_rate_bp integer
    check (fixed_rate_bp is null or fixed_rate_bp between 0 and 100000),
  fallback_rule text not null default 'NOT_TAXABLE'
    check (fallback_rule in (
      'NOT_TAXABLE', 'TAXABLE_AT_ORDER_RATE', 'FOLLOW_ITEMS', 'FIXED_RATE'
    )),
  fallback_rate_bp integer
    check (fallback_rate_bp is null or fallback_rate_bp between 0 and 100000),
  provider_product_id text,
  counts_toward_commission boolean not null default true,
  enabled boolean not null default true,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  unique (company_id, charge_type),
  check (rule <> 'FIXED_RATE' or fixed_rate_bp is not null),
  check (fallback_rule <> 'FIXED_RATE' or fallback_rate_bp is not null)
);

comment on table public.charge_type_tax_rules is
  'Retailer default tax rule per charge type, with a fallback used when a provider lookup cannot run or fails. Per-region overrides live in charge_type_state_overrides.';

create table if not exists public.charge_type_state_overrides (
  id uuid primary key default gen_random_uuid(),
  rule_id uuid not null references public.charge_type_tax_rules (id) on delete cascade,
  region text not null,
  rule text not null
    check (rule in (
      'NOT_TAXABLE', 'TAXABLE_AT_ORDER_RATE', 'FOLLOW_ITEMS',
      'FIXED_RATE', 'PROVIDER_ANSWER'
    )),
  fixed_rate_bp integer
    check (fixed_rate_bp is null or fixed_rate_bp between 0 and 100000),
  provider_product_id text,
  created_at timestamptz not null default now(),
  unique (rule_id, region),
  check (rule <> 'FIXED_RATE' or fixed_rate_bp is not null)
);

comment on table public.charge_type_state_overrides is
  'Per-region override of the company default rule for a charge type. region is an uppercase 2-letter state today; free text for later regions.';

create index if not exists idx_charge_type_overrides_rule
  on public.charge_type_state_overrides (rule_id);

alter table public.charge_type_tax_rules enable row level security;
alter table public.charge_type_state_overrides enable row level security;
revoke all on public.charge_type_tax_rules from anon, public, authenticated;
revoke all on public.charge_type_state_overrides from anon, public, authenticated;

-- ----------------------------------------------------------------------------
-- 4. journey_line_items.charge_type. Ordinary lines classify themselves;
--    exchange lines keep exchange_line_role precedence when set (the tax
--    engine reads exchange_line_role first). The 187 cost lock replaced
--    the table-level SELECT with column grants, so the new column needs
--    its own explicit grant - intentional, per the 187 comment.
-- ----------------------------------------------------------------------------

alter table public.journey_line_items
  add column if not exists charge_type text not null default 'GOODS';

alter table public.journey_line_items
  drop constraint if exists journey_line_items_charge_type_check;
alter table public.journey_line_items
  add constraint journey_line_items_charge_type_check
  check (charge_type in (
    'GOODS', 'DELIVERY', 'HAUL_AWAY', 'INSTALLATION', 'PROTECTION',
    'OTHER_SERVICE', 'TRADE_IN', 'FEE'
  ));

create index if not exists idx_journey_line_items_charge_type
  on public.journey_line_items (charge_type);

grant select (charge_type) on public.journey_line_items to authenticated;

comment on column public.journey_line_items.charge_type is
  'Tax classification of the line. GOODS for every pre-190 line. exchange_line_role takes precedence when set. Never holds sales tax or a state retail delivery fee - those are never line items.';

-- ----------------------------------------------------------------------------
-- 5. provider_credentials: ciphertext only. The app server encrypts the
--    key before saving (AES-GCM, server-only env key) and only the
--    service role reads ciphertext back. Zero policies: nothing is
--    readable or writable directly, and no function returns plaintext.
-- ----------------------------------------------------------------------------

create table if not exists public.provider_credentials (
  id uuid primary key default gen_random_uuid(),
  company_id uuid not null references public.companies (id) on delete cascade,
  provider text not null,
  key_ciphertext text not null check (btrim(key_ciphertext) <> ''),
  label text,
  created_by uuid references public.employees (id) on delete set null,
  created_at timestamptz not null default now(),
  rotated_at timestamptz not null default now(),
  unique (company_id, provider)
);

comment on table public.provider_credentials is
  'Provider API keys stored as ciphertext only. Zero RLS policies: the only write path is set_provider_credential (tax.manage) and the only read path is get_provider_credential_ciphertext (service_role). No function ever returns plaintext.';

alter table public.provider_credentials enable row level security;
revoke all on public.provider_credentials from anon, public, authenticated;

create or replace function public.set_provider_credential(
  p_provider text,
  p_key_ciphertext text,
  p_label text default null
)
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
  if p_provider is null or btrim(p_provider) = '' then
    raise exception 'provider is required';
  end if;
  if p_key_ciphertext is null or btrim(p_key_ciphertext) = '' then
    raise exception 'key ciphertext is required';
  end if;

  select s.company_id into v_company_id
  from public.employees e
  join public.stores s on s.id = e.home_store_id
  where e.auth_user_id = auth.uid()
    and e.is_active;
  if v_company_id is null then
    raise exception 'no company for caller';
  end if;

  insert into public.provider_credentials (
    company_id, provider, key_ciphertext, label, created_by, rotated_at
  )
  select v_company_id, btrim(p_provider), p_key_ciphertext, p_label,
         e.id, now()
  from public.employees e
  where e.auth_user_id = auth.uid()
    and e.is_active
  on conflict (company_id, provider) do update set
    key_ciphertext = excluded.key_ciphertext,
    label = excluded.label,
    rotated_at = now();
end;
$$;

revoke execute on function public.set_provider_credential(text, text, text)
  from public, anon;
grant execute on function public.set_provider_credential(text, text, text)
  to authenticated;

-- Boolean only: the UI can show "key configured" without ever seeing it.
create or replace function public.has_provider_credential(p_provider text)
returns boolean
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
    return false;
  end if;

  return exists (
    select 1
    from public.provider_credentials pc
    where pc.company_id = v_company_id
      and pc.provider = p_provider
  );
end;
$$;

revoke execute on function public.has_provider_credential(text)
  from public, anon;
grant execute on function public.has_provider_credential(text)
  to authenticated;

-- The only read path for a stored key, and it returns ciphertext.
create or replace function public.get_provider_credential_ciphertext(
  p_company_id uuid,
  p_provider text
)
returns text
language plpgsql
stable
security definer
set search_path = public
as $$
begin
  return (
    select pc.key_ciphertext
    from public.provider_credentials pc
    where pc.company_id = p_company_id
      and pc.provider = p_provider
    limit 1
  );
end;
$$;

revoke execute on function public.get_provider_credential_ciphertext(uuid, text)
  from public, anon, authenticated;
grant execute on function public.get_provider_credential_ciphertext(uuid, text)
  to service_role;

-- ----------------------------------------------------------------------------
-- 6. Settings read/write RPCs. Reads are own-company only; writes need
--    tax.manage (owner + admin defaults).
-- ----------------------------------------------------------------------------

create or replace function public.get_company_tax_settings()
returns table (
  tax_ids jsonb,
  default_provider text,
  origin_state text,
  updated_at timestamptz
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
    select ts.tax_ids, ts.default_provider, ts.origin_state, ts.updated_at
    from public.company_tax_settings ts
    where ts.company_id = v_company_id;
end;
$$;

revoke execute on function public.get_company_tax_settings()
  from public, anon;
grant execute on function public.get_company_tax_settings()
  to authenticated;

create or replace function public.upsert_company_tax_settings(
  p_tax_ids jsonb,
  p_default_provider text,
  p_origin_state text
)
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
  if p_default_provider not in ('MANUAL', 'TTR', 'NONE') then
    raise exception 'invalid default_provider';
  end if;

  select s.company_id into v_company_id
  from public.employees e
  join public.stores s on s.id = e.home_store_id
  where e.auth_user_id = auth.uid()
    and e.is_active;
  if v_company_id is null then
    raise exception 'no company for caller';
  end if;

  insert into public.company_tax_settings (
    company_id, tax_ids, default_provider, origin_state
  ) values (
    v_company_id, coalesce(p_tax_ids, '[]'::jsonb), p_default_provider,
    nullif(btrim(p_origin_state), '')
  )
  on conflict (company_id) do update set
    tax_ids = excluded.tax_ids,
    default_provider = excluded.default_provider,
    origin_state = excluded.origin_state,
    updated_at = now();
end;
$$;

revoke execute on function public.upsert_company_tax_settings(jsonb, text, text)
  from public, anon;
grant execute on function public.upsert_company_tax_settings(jsonb, text, text)
  to authenticated;

-- One row per charge type with its region overrides aggregated as jsonb.
create or replace function public.list_charge_type_tax_rules()
returns table (
  charge_type text,
  rule text,
  fixed_rate_bp integer,
  fallback_rule text,
  fallback_rate_bp integer,
  provider_product_id text,
  counts_toward_commission boolean,
  enabled boolean,
  overrides jsonb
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
    select r.charge_type, r.rule, r.fixed_rate_bp, r.fallback_rule,
           r.fallback_rate_bp, r.provider_product_id,
           r.counts_toward_commission, r.enabled,
           coalesce(
             (
               select jsonb_agg(jsonb_build_object(
                 'id', o.id,
                 'region', o.region,
                 'rule', o.rule,
                 'fixed_rate_bp', o.fixed_rate_bp,
                 'provider_product_id', o.provider_product_id
               ) order by o.region)
               from public.charge_type_state_overrides o
               where o.rule_id = r.id
             ),
             '[]'::jsonb
           )
    from public.charge_type_tax_rules r
    where r.company_id = v_company_id
    order by r.charge_type;
end;
$$;

revoke execute on function public.list_charge_type_tax_rules()
  from public, anon;
grant execute on function public.list_charge_type_tax_rules()
  to authenticated;

create or replace function public.upsert_charge_type_rule(
  p_charge_type text,
  p_rule text,
  p_fixed_rate_bp integer default null,
  p_fallback_rule text default 'NOT_TAXABLE',
  p_fallback_rate_bp integer default null,
  p_provider_product_id text default null,
  p_counts_toward_commission boolean default true,
  p_enabled boolean default true
)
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
  if p_charge_type not in (
    'GOODS', 'DELIVERY', 'HAUL_AWAY', 'INSTALLATION', 'PROTECTION',
    'OTHER_SERVICE', 'TRADE_IN', 'FEE'
  ) then
    raise exception 'invalid charge_type';
  end if;
  if p_rule not in (
    'NOT_TAXABLE', 'TAXABLE_AT_ORDER_RATE', 'FOLLOW_ITEMS',
    'FIXED_RATE', 'PROVIDER_ANSWER'
  ) then
    raise exception 'invalid rule';
  end if;
  if p_rule = 'FIXED_RATE' and p_fixed_rate_bp is null then
    raise exception 'FIXED_RATE needs fixed_rate_bp';
  end if;
  if p_fallback_rule not in (
    'NOT_TAXABLE', 'TAXABLE_AT_ORDER_RATE', 'FOLLOW_ITEMS', 'FIXED_RATE'
  ) then
    raise exception 'invalid fallback_rule';
  end if;
  if p_fallback_rule = 'FIXED_RATE' and p_fallback_rate_bp is null then
    raise exception 'FIXED_RATE fallback needs fallback_rate_bp';
  end if;

  select s.company_id into v_company_id
  from public.employees e
  join public.stores s on s.id = e.home_store_id
  where e.auth_user_id = auth.uid()
    and e.is_active;
  if v_company_id is null then
    raise exception 'no company for caller';
  end if;

  insert into public.charge_type_tax_rules (
    company_id, charge_type, rule, fixed_rate_bp, fallback_rule,
    fallback_rate_bp, provider_product_id, counts_toward_commission,
    enabled
  ) values (
    v_company_id, p_charge_type, p_rule, p_fixed_rate_bp, p_fallback_rule,
    p_fallback_rate_bp, nullif(btrim(p_provider_product_id), ''),
    p_counts_toward_commission, p_enabled
  )
  on conflict (company_id, charge_type) do update set
    rule = excluded.rule,
    fixed_rate_bp = excluded.fixed_rate_bp,
    fallback_rule = excluded.fallback_rule,
    fallback_rate_bp = excluded.fallback_rate_bp,
    provider_product_id = excluded.provider_product_id,
    counts_toward_commission = excluded.counts_toward_commission,
    enabled = excluded.enabled,
    updated_at = now();
end;
$$;

revoke execute on function public.upsert_charge_type_rule(
  text, text, integer, text, integer, text, boolean, boolean
) from public, anon;
grant execute on function public.upsert_charge_type_rule(
  text, text, integer, text, integer, text, boolean, boolean
) to authenticated;

-- Region override upsert: the base rule row is auto-created with safe
-- defaults (NOT_TAXABLE) when missing, so an override-only setup works.
create or replace function public.upsert_charge_type_override(
  p_charge_type text,
  p_region text,
  p_rule text,
  p_fixed_rate_bp integer default null,
  p_provider_product_id text default null
)
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  v_company_id uuid;
  v_rule_id uuid;
  v_region text;
begin
  if not public.has_permission('tax.manage') then
    raise exception 'You do not have permission to manage tax settings';
  end if;
  if p_region is null or btrim(p_region) = '' then
    raise exception 'region is required';
  end if;
  if p_rule not in (
    'NOT_TAXABLE', 'TAXABLE_AT_ORDER_RATE', 'FOLLOW_ITEMS',
    'FIXED_RATE', 'PROVIDER_ANSWER'
  ) then
    raise exception 'invalid rule';
  end if;
  if p_rule = 'FIXED_RATE' and p_fixed_rate_bp is null then
    raise exception 'FIXED_RATE needs fixed_rate_bp';
  end if;

  select s.company_id into v_company_id
  from public.employees e
  join public.stores s on s.id = e.home_store_id
  where e.auth_user_id = auth.uid()
    and e.is_active;
  if v_company_id is null then
    raise exception 'no company for caller';
  end if;

  v_region := upper(btrim(p_region));

  insert into public.charge_type_tax_rules (company_id, charge_type, rule)
  values (v_company_id, p_charge_type, 'NOT_TAXABLE')
  on conflict (company_id, charge_type) do nothing
  returning id into v_rule_id;
  if v_rule_id is null then
    select id into v_rule_id
    from public.charge_type_tax_rules
    where company_id = v_company_id and charge_type = p_charge_type;
  end if;

  insert into public.charge_type_state_overrides (
    rule_id, region, rule, fixed_rate_bp, provider_product_id
  ) values (
    v_rule_id, v_region, p_rule, p_fixed_rate_bp,
    nullif(btrim(p_provider_product_id), '')
  )
  on conflict (rule_id, region) do update set
    rule = excluded.rule,
    fixed_rate_bp = excluded.fixed_rate_bp,
    provider_product_id = excluded.provider_product_id;
end;
$$;

revoke execute on function public.upsert_charge_type_override(
  text, text, text, integer, text
) from public, anon;
grant execute on function public.upsert_charge_type_override(
  text, text, text, integer, text
) to authenticated;

create or replace function public.delete_charge_type_override(
  p_charge_type text,
  p_region text
)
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

  delete from public.charge_type_state_overrides o
  using public.charge_type_tax_rules r
  where o.rule_id = r.id
    and r.company_id = v_company_id
    and r.charge_type = p_charge_type
    and o.region = upper(btrim(p_region));
end;
$$;

revoke execute on function public.delete_charge_type_override(text, text)
  from public, anon;
grant execute on function public.delete_charge_type_override(text, text)
  to authenticated;

-- ----------------------------------------------------------------------------
-- 7. apply_tax_preset: owner/admin applies a retailer preset to their own
--    company. Idempotent upsert on (company_id, charge_type). Only
--    'COLORADO_RETAILER' exists today:
--      GOODS         PROVIDER_ANSWER product 1, falling back to the
--                    order rate when no provider is configured or a
--                    lookup fails.
--      DELIVERY      NOT_TAXABLE (product 166 stored so a later switch to
--                    PROVIDER_ANSWER needs no other change)
--      HAUL_AWAY     NOT_TAXABLE (product 165 stored the same way)
--      INSTALLATION  NOT_TAXABLE (product 163 stored)
--      PROTECTION    NOT_TAXABLE (product id unmapped)
--      OTHER_SERVICE PROVIDER_ANSWER product 162, fallback NOT_TAXABLE
--      TRADE_IN      NOT_TAXABLE (product 164 stored)
--      FEE           NOT_TAXABLE
--    Every row keeps counts_toward_commission true: commission behavior
--    is unchanged by this preset. Nothing runs for a company that does
--    not call it.
-- ----------------------------------------------------------------------------

create or replace function public.apply_tax_preset(p_preset text)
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
  if p_preset <> 'COLORADO_RETAILER' then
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

  insert into public.charge_type_tax_rules (
    company_id, charge_type, rule, fallback_rule, provider_product_id,
    counts_toward_commission, enabled
  ) values
    (v_company_id, 'GOODS',         'PROVIDER_ANSWER', 'TAXABLE_AT_ORDER_RATE', '1',   true, true),
    (v_company_id, 'DELIVERY',      'NOT_TAXABLE',     'NOT_TAXABLE',           '166', true, true),
    (v_company_id, 'HAUL_AWAY',     'NOT_TAXABLE',     'NOT_TAXABLE',           '165', true, true),
    (v_company_id, 'INSTALLATION',  'NOT_TAXABLE',     'NOT_TAXABLE',           '163', true, true),
    (v_company_id, 'PROTECTION',    'NOT_TAXABLE',     'NOT_TAXABLE',           null,  true, true),
    (v_company_id, 'OTHER_SERVICE', 'PROVIDER_ANSWER', 'NOT_TAXABLE',           '162', true, true),
    (v_company_id, 'TRADE_IN',      'NOT_TAXABLE',     'NOT_TAXABLE',           '164', true, true),
    (v_company_id, 'FEE',           'NOT_TAXABLE',     'NOT_TAXABLE',           null,  true, true)
  on conflict (company_id, charge_type) do update set
    rule = excluded.rule,
    fallback_rule = excluded.fallback_rule,
    provider_product_id = excluded.provider_product_id,
    counts_toward_commission = excluded.counts_toward_commission,
    enabled = excluded.enabled,
    updated_at = now();
end;
$$;

revoke execute on function public.apply_tax_preset(text)
  from public, anon;
grant execute on function public.apply_tax_preset(text)
  to authenticated;

-- ----------------------------------------------------------------------------
-- Final check: one row of booleans. Expected:
-- false x12 for the table privileges (4 tables x select/insert/update),
-- false for the service_role only credential read, true for the
-- charge_type column grant, false for the still-locked cost snapshot,
-- true for the settings read RPC grant.
-- ----------------------------------------------------------------------------

select
  has_table_privilege('authenticated', 'public.company_tax_settings', 'select') as cts_select,
  has_table_privilege('authenticated', 'public.company_tax_settings', 'insert') as cts_insert,
  has_table_privilege('authenticated', 'public.company_tax_settings', 'update') as cts_update,
  has_table_privilege('authenticated', 'public.charge_type_tax_rules', 'select') as ctr_select,
  has_table_privilege('authenticated', 'public.charge_type_tax_rules', 'insert') as ctr_insert,
  has_table_privilege('authenticated', 'public.charge_type_tax_rules', 'update') as ctr_update,
  has_table_privilege('authenticated', 'public.charge_type_state_overrides', 'select') as cto_select,
  has_table_privilege('authenticated', 'public.charge_type_state_overrides', 'insert') as cto_insert,
  has_table_privilege('authenticated', 'public.charge_type_state_overrides', 'update') as cto_update,
  has_table_privilege('authenticated', 'public.provider_credentials', 'select') as pc_select,
  has_table_privilege('authenticated', 'public.provider_credentials', 'insert') as pc_insert,
  has_table_privilege('authenticated', 'public.provider_credentials', 'update') as pc_update,
  has_function_privilege(
    'authenticated',
    'public.get_provider_credential_ciphertext(uuid, text)',
    'execute'
  ) as credential_read_exec,
  has_column_privilege(
    'authenticated', 'public.journey_line_items', 'charge_type', 'select'
  ) as charge_type_select,
  has_column_privilege(
    'authenticated', 'public.journey_line_items', 'unit_cost_snapshot', 'select'
  ) as cost_still_locked,
  has_function_privilege(
    'authenticated',
    'public.get_company_tax_settings()',
    'execute'
  ) as settings_read_exec;
