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

// Manual rate entry helpers (T4d). Rates display as a percent to 3
// decimals but store as integer basis points, so only values landing
// on a whole basis point are valid (0.010% = 1bp is fine; 0.001% is
// 0.1bp and cannot be stored).
export function percentStringToBp(s: string): number | null {
  const t = s.trim();
  if (t === "") return null;
  const n = Number(t);
  if (!Number.isFinite(n) || n < 0) return null;
  const bp = n * 100;
  const r = Math.round(bp);
  if (Math.abs(bp - r) > 1e-9) return null;
  return r;
}

export function bpToPercentString(bp: number): string {
  return (bp / 100).toFixed(3);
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
    return "Rate must be a whole basis point (at most two decimal places of a percent)";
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
