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
// read RPC yet; until a read grant lands this returns []. Wrapped so
// the feed never breaks on it.
export async function fetchOrderTaxEvents(
  journeyId: string
): Promise<OrderTaxEvent[]> {
  try {
    const supabase = createClient();
    const { data, error } = await supabase
      .from("order_tax_events")
      .select("id, action, detail, actor_id, created_at")
      .eq("journey_id", journeyId)
      .order("created_at", { ascending: true });
    if (error) return [];
    return (data ?? []) as OrderTaxEvent[];
  } catch {
    return [];
  }
}
