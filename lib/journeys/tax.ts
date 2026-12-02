// ============================================================
// Tax + delivery fee client reads (T4a). journey_tax_view is the
// single display read: snapshot, per-jurisdiction lines, fees,
// staleness and amount due in one call. journey_amount_due_cents
// is the scalar owed figure for gates; it equals round(price*100)
// whenever no snapshot exists, so callers can use it for every
// order including unconfigured and legacy ones.
// ============================================================

import { createClient } from "@/lib/supabase/client";
import { localTodayISO } from "@/lib/dates";

export type TaxProvider = "MANUAL" | "TTR" | "NONE";

// T3b-3e: refunds on taxed orders carry the tax share end to end
// (196/197 server, 3b-3d client; Instinct batches AQ-AS). The flag
// stays exported for TaxSettings' note.
export const REFUNDS_TAX_READY = true;

// Read once per session. A failed read fails OPEN as tax-capable:
// the due math below equals price whenever no snapshot exists, so
// showing the rows is the safer error than silently hiding them.
// Failures are not cached so the next mount retries.
let providerCache: TaxProvider | null = null;
export async function fetchTaxProvider(): Promise<TaxProvider> {
  if (providerCache) return providerCache;
  try {
    const supabase = createClient();
    const { data, error } = await supabase.rpc("get_company_tax_settings");
    if (error) return "MANUAL";
    const row = Array.isArray(data) ? data[0] : data;
    const p = row?.default_provider;
    const provider: TaxProvider =
      p === "MANUAL" || p === "TTR" || p === "NONE" ? p : "NONE";
    providerCache = provider;
    return provider;
  } catch {
    return "MANUAL";
  }
}

export type JourneyTaxLine = {
  address_group: string;
  jurisdiction_name: string;
  jurisdiction_type: string | null;
  jurisdiction_code: string | null;
  charge_type: string | null;
  taxable_cents: number;
  rate_bp: number;
  tax_cents: number;
  answer: string | null;
};

export type JourneyDeliveryFee = {
  id: string;
  label: string;
  amount_cents: number;
  charged_cents: number;
  waived: boolean;
  absorbed: boolean;
  delivery_stop_id: string | null;
  delivery_state: string | null;
};

export type JourneyTaxView = {
  journey_id: string;
  status: string;
  snapshot: {
    status: string;
    exempt: boolean;
    frozen_at: string | null;
    tax_total_cents: number;
    [key: string]: unknown;
  } | null;
  exempt_reason_label: string | null;
  exempted_by_name: string | null;
  tax_lines: JourneyTaxLine[];
  fees: JourneyDeliveryFee[];
  is_stale: boolean;
  tax_total_cents: number;
  amount_due_cents: number;
};

export async function fetchJourneyTaxView(
  journeyId: string
): Promise<JourneyTaxView | null> {
  try {
    const supabase = createClient();
    const { data, error } = await supabase.rpc("journey_tax_view", {
      p_journey_id: journeyId,
    });
    if (error || !data) return null;
    return data as JourneyTaxView;
  } catch {
    return null;
  }
}

// Whole cents owed (price + tax + charged fees), or price cents when
// no snapshot exists. null on read failure.
export async function fetchJourneyAmountDueCents(
  journeyId: string
): Promise<number | null> {
  try {
    const supabase = createClient();
    const { data, error } = await supabase.rpc("journey_amount_due_cents", {
      p_journey_id: journeyId,
    });
    if (error || typeof data !== "number") return null;
    return data;
  } catch {
    return null;
  }
}

// Silent manual-provider recompute (payment-sheet open path). Never
// throws; false means the caller should show the stale chip and
// continue anyway.
export async function recalculateOrderTax(
  journeyId: string
): Promise<boolean> {
  try {
    const supabase = createClient();
    const { error } = await supabase.rpc("recalculate_order_tax_manual", {
      p_journey_id: journeyId,
      p_as_of: localTodayISO(),
    });
    return !error;
  } catch {
    return false;
  }
}

export type OrderTaxEvent = {
  id: string;
  action: string;
  detail: Record<string, unknown>;
  actor_id: string | null;
  created_at: string;
};

// order_tax_events is revoked from authenticated in 192 and has no
// read RPC yet - the table read 403s on every workspace open, so this
// returns [] without a network call until a read RPC exists.
export async function fetchOrderTaxEvents(
  _journeyId: string
): Promise<OrderTaxEvent[]> {
  return [];
}

// ============================================================
// Settings > Tax reads and writes (T4d). Every write goes through
// the 190-193 RPCs; the server is the authority and enforces
// tax.manage on each one. Callers throw on error and show the
// server message verbatim.
// ============================================================

export type CompanyTaxSettings = {
  tax_ids: unknown;
  default_provider: TaxProvider;
  origin_state: string | null;
  updated_at: string;
};

export async function fetchCompanyTaxSettings(): Promise<CompanyTaxSettings | null> {
  const supabase = createClient();
  const { data, error } = await supabase.rpc("get_company_tax_settings");
  if (error) throw new Error(error.message);
  const row = Array.isArray(data) ? data[0] : data;
  return (row as CompanyTaxSettings) ?? null;
}

export async function saveCompanyTaxSettings(input: {
  tax_ids: unknown;
  default_provider: TaxProvider;
  origin_state: string | null;
}): Promise<void> {
  const supabase = createClient();
  const { error } = await supabase.rpc("upsert_company_tax_settings", {
    p_tax_ids: input.tax_ids ?? [],
    p_default_provider: input.default_provider,
    p_origin_state: input.origin_state,
  });
  if (error) throw new Error(error.message);
}

export type ChargeTypeRule = {
  charge_type: string;
  rule: string;
  fixed_rate_bp: number | null;
  fallback_rule: string | null;
  fallback_rate_bp: number | null;
  provider_product_id: string | null;
  counts_toward_commission: boolean;
  enabled: boolean;
  overrides: unknown;
};

export async function fetchChargeTypeRules(): Promise<ChargeTypeRule[]> {
  const supabase = createClient();
  const { data, error } = await supabase.rpc("list_charge_type_tax_rules");
  if (error) throw new Error(error.message);
  return (data ?? []) as ChargeTypeRule[];
}

export async function applyTaxPreset(preset: string): Promise<void> {
  const supabase = createClient();
  const { error } = await supabase.rpc("apply_tax_preset", {
    p_preset: preset,
  });
  if (error) throw new Error(error.message);
}

export type ManualTaxRate = {
  id: string;
  region: string;
  jurisdiction: string;
  rate_bp: number;
  effective_from: string;
  effective_to: string | null;
  notes: string | null;
};

export async function fetchManualRates(): Promise<ManualTaxRate[]> {
  const supabase = createClient();
  const { data, error } = await supabase.rpc("list_manual_tax_rates");
  if (error) throw new Error(error.message);
  return (data ?? []) as ManualTaxRate[];
}

export async function saveManualRate(input: {
  id: string | null;
  region: string;
  jurisdiction: string;
  rate_bp: number;
  effective_from: string;
  effective_to: string | null;
  notes: string | null;
}): Promise<void> {
  const supabase = createClient();
  const { error } = await supabase.rpc("upsert_manual_tax_rate", {
    p_id: input.id,
    p_region: input.region,
    p_jurisdiction: input.jurisdiction,
    p_rate_bp: input.rate_bp,
    p_effective_from: input.effective_from,
    p_effective_to: input.effective_to,
    p_notes: input.notes,
  });
  if (error) throw new Error(error.message);
}

export type DeliveryFeeSchedule = {
  id: string;
  amount_cents: number;
  effective_from: string;
  effective_to: string | null;
};

export type DeliveryFeeRule = {
  id: string;
  preset_key: string | null;
  state: string;
  legal_label: string;
  basis: string;
  min_taxable_goods_cents: number;
  fee_taxable: boolean;
  absorbed: boolean;
  active: boolean;
  fee_applies_to_exempt_orders: boolean;
  schedules: DeliveryFeeSchedule[];
};

export async function fetchDeliveryFeeRules(): Promise<DeliveryFeeRule[]> {
  const supabase = createClient();
  const { data, error } = await supabase.rpc("list_delivery_fee_rules");
  if (error) throw new Error(error.message);
  return (data ?? []) as DeliveryFeeRule[];
}

// Fee basis options for the Settings > Tax rule editor. Value is what
// upsert_delivery_fee_rule stores in delivery_fee_rules.basis.
export const DELIVERY_FEE_BASIS_OPTIONS = [
  { value: "PER_ORDER", label: "Once per delivery order" },
  { value: "PER_STOP", label: "Once per delivery stop" },
] as const;

// exemptFlag: undefined sends the rule's own flag (the exempt checkbox
// path); null tells the server to keep the stored value, so edits to
// other fields can never clobber the flag with stale UI state.
export async function saveDeliveryFeeRule(
  rule: DeliveryFeeRule,
  exemptFlag?: boolean | null
): Promise<void> {
  const supabase = createClient();
  const { error } = await supabase.rpc("upsert_delivery_fee_rule", {
    p_id: rule.id,
    p_preset_key: rule.preset_key,
    p_state: rule.state,
    p_legal_label: rule.legal_label,
    p_basis: rule.basis,
    p_min_taxable_goods_cents: rule.min_taxable_goods_cents,
    p_fee_taxable: rule.fee_taxable,
    p_absorbed: rule.absorbed,
    p_active: rule.active,
    p_fee_applies_to_exempt_orders:
      exemptFlag === undefined ? rule.fee_applies_to_exempt_orders : exemptFlag,
  });
  if (error) throw new Error(error.message);
}

// ============================================================
// Tax responsibility attestation (198). Turning tax on from NONE
// needs one stored acceptance; the server enforces it in
// upsert_company_tax_settings. The client mirrors the same gate so
// the statement dialog only appears when it is actually needed.
// ============================================================

export const TAX_ATTESTATION_VERSION = "2026-12-v1";
export const TAX_ATTESTATION_TEXT =
  "I understand PillowTop calculates tax from the rates and rules I configure. " +
  "I am responsible for confirming my tax settings with my own tax advisor. " +
  "PillowTop records tax and refunds but does not file or remit tax.";

export type TaxAttestation = {
  accepted_by_employee_id: string;
  accepted_by_name: string | null;
  accepted_at: string;
  statement_version: string;
};

// Whether picking `next` must show the statement first. Mirrors the
// server gate: only a flip off NONE needs a stored row, switching to
// NONE is free, and a company already on a provider is grandfathered.
export function taxAttestationRequired(opts: {
  currentProvider: TaxProvider;
  nextProvider: TaxProvider;
  hasAttestation: boolean;
}): boolean {
  return (
    opts.nextProvider !== "NONE" &&
    opts.currentProvider === "NONE" &&
    !opts.hasAttestation
  );
}

export async function fetchTaxAttestation(): Promise<TaxAttestation | null> {
  const supabase = createClient();
  const { data, error } = await supabase.rpc("get_tax_attestation");
  if (error) return null;
  return (data ?? null) as TaxAttestation | null;
}

export async function acceptTaxAttestation(): Promise<TaxAttestation> {
  const supabase = createClient();
  const { data, error } = await supabase.rpc("accept_tax_attestation", {
    p_statement_version: TAX_ATTESTATION_VERSION,
    p_statement_text: TAX_ATTESTATION_TEXT,
  });
  if (error) throw new Error(error.message);
  return data as TaxAttestation;
}

// The 3-arg overload (193:1971) also sets fee_applies_to_exempt_orders
// on the preset row; that flag has no other write path in v1.
export async function applyDeliveryFeePreset(input: {
  preset: string;
  active: boolean;
  appliesToExempt: boolean;
}): Promise<void> {
  const supabase = createClient();
  const { error } = await supabase.rpc("apply_delivery_fee_preset", {
    p_preset: input.preset,
    p_active: input.active,
    p_fee_applies_to_exempt_orders: input.appliesToExempt,
  });
  if (error) throw new Error(error.message);
}

export type ExemptReason = {
  id: string;
  code: string;
  label: string;
  kind: "PARTNER_RESALE" | "CUSTOMER_CERT" | "OTHER";
  requires_certificate_number: boolean;
  requires_manager: boolean;
  requires_note: boolean;
  partner_name: string | null;
  partner_certificate_on_file: boolean;
  certificate_id: string | null;
  active: boolean;
  sort_order: number;
};

// Direct select: tax_exempt_reasons has an own-company select policy
// (192); writes go through upsert_exempt_reason only.
export async function fetchExemptReasons(): Promise<ExemptReason[]> {
  const supabase = createClient();
  const { data, error } = await supabase
    .from("tax_exempt_reasons")
    .select(
      "id, code, label, kind, requires_certificate_number, requires_manager, requires_note, partner_name, partner_certificate_on_file, certificate_id, active, sort_order"
    )
    .order("sort_order", { ascending: true });
  if (error) throw new Error(error.message);
  return (data ?? []) as ExemptReason[];
}

export async function applyExemptReasonsPreset(): Promise<void> {
  const supabase = createClient();
  const { error } = await supabase.rpc("apply_exempt_reasons_preset");
  if (error) throw new Error(error.message);
}

export async function saveExemptReason(r: ExemptReason): Promise<void> {
  const supabase = createClient();
  const { error } = await supabase.rpc("upsert_exempt_reason", {
    p_id: r.id,
    p_code: r.code,
    p_label: r.label,
    p_kind: r.kind,
    p_requires_certificate_number: r.requires_certificate_number,
    p_requires_manager: r.requires_manager,
    p_requires_note: r.requires_note,
    p_partner_name: r.partner_name,
    p_partner_certificate_on_file: r.partner_certificate_on_file,
    p_certificate_id: r.certificate_id,
    p_active: r.active,
    p_sort_order: r.sort_order,
  });
  if (error) throw new Error(error.message);
}

export type ExemptionCertificate = {
  id: string;
  customer_id: string | null;
  partner_name: string | null;
  cert_type: string;
  cert_number: string | null;
  state: string | null;
  expires_on: string | null;
  scope: string;
  document_path: string | null;
};

export async function fetchExemptionCertificates(): Promise<
  ExemptionCertificate[]
> {
  const supabase = createClient();
  const { data, error } = await supabase.rpc("list_exemption_certificates", {
    p_customer_id: null,
  });
  if (error) throw new Error(error.message);
  return (data ?? []) as ExemptionCertificate[];
}

export async function saveExemptionCertificate(input: {
  id: string | null;
  customer_id: string | null;
  cert_type: string;
  cert_number: string | null;
  state: string | null;
  expires_on: string | null;
  scope: string | null;
  document_path: string | null;
  partner_name: string | null;
}): Promise<void> {
  const supabase = createClient();
  const { error } = await supabase.rpc("upsert_exemption_certificate", {
    p_id: input.id,
    p_customer_id: input.customer_id,
    p_cert_type: input.cert_type,
    p_cert_number: input.cert_number,
    p_state: input.state,
    p_expires_on: input.expires_on,
    p_scope: input.scope,
    p_document_path: input.document_path,
    p_partner_name: input.partner_name,
  });
  if (error) throw new Error(error.message);
}
