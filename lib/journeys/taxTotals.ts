// ============================================================
// Pricing math for order totals (T4a). Whole cents only: convert
// dollars to cents exactly once at the boundary and never re-round.
// Pure module (no supabase) so scripts/test_pricing_totals.ts can
// exercise it directly.
// ============================================================

export type PricingFee = {
  label: string;
  chargedCents: number;
  waived?: boolean;
  absorbed?: boolean;
};

export type PricingJurisdiction = {
  group: string;
  name: string;
  cents: number;
};

export type PricingTotals = {
  feeCents: number;
  taxShownCents: number;
  totalCents: number;
  paidCents: number;
  balanceCents: number;
};

// total = subtotal + tax + charged fees. This mirrors
// journey_amount_due_cents server-side: waived and absorbed fees
// carry charged_cents 0 and add nothing.
export function computePricingTotals(input: {
  subtotalCents: number;
  taxCents: number | null;
  fees: { chargedCents: number }[];
  paidCents: number;
}): PricingTotals {
  const feeCents = input.fees.reduce((s, f) => s + f.chargedCents, 0);
  const taxShownCents = input.taxCents ?? 0;
  const totalCents = input.subtotalCents + taxShownCents + feeCents;
  return {
    feeCents,
    taxShownCents,
    totalCents,
    paidCents: input.paidCents,
    balanceCents: totalCents - input.paidCents,
  };
}

// order_tax_lines carries one row per (address group, jurisdiction,
// charge type); the expandable Tax row shows each jurisdiction once,
// summed across charge types.
export function aggregateJurisdictions(
  lines: { group: string; name: string; cents: number }[]
): PricingJurisdiction[] {
  const m = new Map<string, PricingJurisdiction>();
  for (const l of lines) {
    const key = `${l.group}|${l.name}`;
    const cur = m.get(key);
    if (cur) cur.cents += l.cents;
    else m.set(key, { group: l.group, name: l.name, cents: l.cents });
  }
  return Array.from(m.values());
}

export function formatCents(cents: number): string {
  const sign = cents < 0 ? "-" : "";
  return `${sign}$${(Math.abs(cents) / 100).toFixed(2)}`;
}

// Manual rate entry helpers. Rates display as a percent but store as
// basis points, which are now plain numeric (migration 195), so a
// percent can carry up to four decimals: 8.875% = 887.5bp and 0.0001%
// = 0.01bp are storable. Conversion uses integer ten-thousandths, not
// floating multiplication, so 8.875 is exactly 887.5 (8.875 * 100 in
// floats is 887.5000000000001).
export function percentStringToBp(s: string): number | null {
  const m = /^(\d+)(?:\.(\d{1,4}))?$/.exec(s.trim());
  if (!m) return null;
  // percent in ten-thousandths; bp = percent * 100, so bp = tt / 100
  // and carries at most two decimals.
  const tt = Number(m[1]) * 10000 + Number((m[2] ?? "").padEnd(4, "0"));
  if (tt > 10000000) return null; // over 1000% = over 100000bp
  return tt / 100;
}

// Display: percent with at least three decimals; a nonzero fourth
// decimal shows (290bp = "2.900", 887.5bp = "8.875", 881.25bp =
// "8.8125"). Integer ten-thousandths again, no float math.
export function bpToPercentString(bp: number): string {
  const tt = Math.round(Number(bp) * 100);
  if (!Number.isFinite(tt)) return "0.000";
  const int = Math.trunc(tt / 10000);
  const frac = String(tt - int * 10000).padStart(4, "0");
  const dec = frac.endsWith("0") ? frac.slice(0, 3) : frac;
  return `${int}.${dec}`;
}

// Manual rate form validation. Returns the error text, or null when
// the input can be sent to upsert_manual_tax_rate.
export function validateManualRate(input: {
  state: string;
  rateBp: number | null;
  effectiveFrom: string;
  effectiveTo: string | null;
}): string | null {
  if (!/^[A-Za-z]{2}$/.test(input.state.trim())) {
    return "State must be two letters";
  }
  if (input.rateBp === null) {
    return "Rate must be a percent with at most four decimals (for example 8.875)";
  }
  if (input.rateBp < 0 || input.rateBp > 2000) {
    return "Rate must be between 0% and 20%";
  }
  if (!input.effectiveFrom) {
    return "Start date is required";
  }
  if (input.effectiveTo && input.effectiveTo < input.effectiveFrom) {
    return "End date cannot be before start date";
  }
  return null;
}

// T4d-2/T4d-3: an unsold order on the manual provider gets one silent
// recalculate_order_tax_manual per journey per page session when it
// has no snapshot or its snapshot is stale. The attempt set is module-
// level on purpose: a component-scoped guard dies with the workspace
// unmount and the recalc refires on every close and reopen. The key
// includes price because a price change means the lines changed.
const autoCalcAttempts = new Set<string>();

export function autoCalcAttemptKey(
  journeyId: string,
  price: number | null | undefined
): string {
  return `${journeyId}:${price ?? "null"}`;
}

export function hasAutoCalcAttempted(key: string): boolean {
  return autoCalcAttempts.has(key);
}

export function markAutoCalcAttempted(key: string): void {
  autoCalcAttempts.add(key);
}

// A successful recalc whose refetched view is fresh retires the
// attempt: editing the price back to this value recalculates silently
// again instead of showing the Recalculate button (a fresh snapshot
// is never stale, so clearing cannot loop). Only a failure keeps the
// key, so re-renders do not retry a failed call.
export function clearAutoCalcAttempted(key: string): void {
  autoCalcAttempts.delete(key);
}

export function shouldAutoCalculateTax(input: {
  provider: string | null;
  hasSnapshot: boolean;
  isStale: boolean;
  journeyState: string;
  alreadyAttempted: boolean;
}): boolean {
  if (input.alreadyAttempted) return false;
  if (input.provider !== "MANUAL") return false;
  if (SOLD_OR_LATER_STATES.has(input.journeyState)) return false;
  return !input.hasSnapshot || input.isStale;
}

// journey_state values at or past Sold: a snapshot-less order in one
// of these is a legacy order sold before tax tracking existed, not an
// order still waiting on a calculation.
export const SOLD_OR_LATER_STATES = new Set([
  "Sold",
  "Waiting for Inventory",
  "Ready to Schedule",
  "Scheduled",
  "Sleep Trial",
  "Completed",
]);

// Tax and fee rows render when the provider is on OR the order
// already has a snapshot, so a company that later switches tax off
// still explains amount due on orders priced with one.
// Stable effect key for an events feed ordered ascending (the board's
// fetchJourneyEvents ordering): newest is the last element. The board
// passes the workspace a freshly filtered array every render, so the
// array identity can never key an effect; length + newest id is what
// can actually change amount due.
export function eventsRefreshKey(events: { id: string }[]): string {
  return `${events.length}:${events.length > 0 ? events[events.length - 1].id : ""}`;
}

// Stronger signature for consumers that read mutable event fields:
// journey_events rows are edited in place (outcome flips UNKNOWN to a
// confirmed value or VOIDED — migrations 022, 097, 162, 194, 204) and
// event_data can be patched, neither of which changes length:lastId.
// Key effects/memos that consume event content on this instead, so an
// in-place edit refires them while a fresh array identity alone does
// not. Computed inline each render — do NOT wrap in useMemo keyed on
// the array (its identity churns every render).
export function eventContentSignal(
  events: { id: string; outcome: string | null; event_data: unknown }[]
): string {
  return events
    .map((e) => `${e.id}:${e.outcome ?? ""}:${JSON.stringify(e.event_data ?? null)}`)
    .join(",");
}

export function taxRowsEnabled(
  providerEnabled: boolean,
  hasSnapshot: boolean
): boolean {
  return providerEnabled || hasSnapshot;
}

export type TaxChipTone = "warn" | "info" | "ok";

export type TaxChip = { text: string; tone: TaxChipTone };

// One chip under the Tax row. null means no chip. When the provider
// is NONE nothing tax-related renders at all, so callers never reach
// this for unconfigured companies.
export function taxChip(input: {
  providerEnabled: boolean;
  hasSnapshot: boolean;
  status: string | null;
  isStale: boolean;
  frozen: boolean;
  soldState: boolean;
}): TaxChip | null {
  if (!input.providerEnabled) return null;
  if (input.frozen) {
    return { text: "Tax locked (sale paid in full)", tone: "ok" };
  }
  if (!input.hasSnapshot) {
    if (input.soldState) {
      return {
        text: "Sold before tax tracking, no tax on file",
        tone: "info",
      };
    }
    return { text: "Not calculated", tone: "warn" };
  }
  if (input.isStale || input.status === "NEEDS_RECALC") {
    return {
      text: "Order changed - tax needs recalculation",
      tone: "warn",
    };
  }
  switch (input.status) {
    case "NOT_CONFIGURED":
      return {
        text: "Tax not set up (owner: add rates in Settings > Tax)",
        tone: "warn",
      };
    case "NO_ADDRESS":
      return {
        text: "Tax needs a ship-to or customer address",
        tone: "warn",
      };
    case "LOOKUP_FAILED":
      return {
        text: "Tax estimated with fallback rates - verify before collecting",
        tone: "warn",
      };
    default:
      return null;
  }
}
