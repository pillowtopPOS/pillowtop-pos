// New-order checkout progress. createJourney now writes the order in a
// single create_order RPC (m219), so a failure can no longer leave
// half-built rows behind — but a retry after a lost response must
// resubmit the SAME client-minted customer and journey ids, which is
// what the planned* fields hold. The stage flags still drive the
// read-only lock and the banner once the order exists.
//
// Everything here is pure — no React, no Supabase — so the stage logic
// is unit-testable.

export type CheckoutStage = "customer" | "journey" | "items" | "quoteEvent";

export type CheckoutProgress = {
  // The customers.id and sleep_journeys.id the order already has, when
  // those rows exist.
  customerId: string | null;
  journeyId: string | null;
  journeyNumber: string | null;
  itemsSaved: boolean;
  quoteEventSaved: boolean;
  // Client-minted ids reserved for this checkout's customer and journey
  // rows. Minted once (ensureCheckoutIds) before the first submit and
  // reused on every retry, so the create_order RPC's idempotency key
  // survives a lost response.
  plannedCustomerId: string | null;
  plannedJourneyId: string | null;
  // One entry per payment intent; attempt > 1 mirrors the split -aN
  // convention for deliberately re-recorded payments.
  paymentKeys: Record<string, { base: string; attempt: number }>;
};

export function freshCheckoutProgress(): CheckoutProgress {
  return {
    customerId: null,
    journeyId: null,
    journeyNumber: null,
    itemsSaved: false,
    quoteEventSaved: false,
    plannedCustomerId: null,
    plannedJourneyId: null,
    paymentKeys: {},
  };
}

// Reserve the order's row ids before the first submit. Idempotent: once
// minted, retries keep the same pair, and resetCheckoutProgress clears
// them so the next order gets fresh ids.
export function ensureCheckoutIds(p: CheckoutProgress): CheckoutProgress {
  if (p.plannedCustomerId && p.plannedJourneyId) return p;
  return {
    ...p,
    plannedCustomerId: p.plannedCustomerId ?? crypto.randomUUID(),
    plannedJourneyId: p.plannedJourneyId ?? crypto.randomUUID(),
  };
}

// Record a completed stage. Idempotent: applying the same stage again
// returns an equivalent progress (a mid-flight double apply changes
// nothing).
export function applyCheckoutStage(
  p: CheckoutProgress,
  stage: CheckoutStage,
  ids: {
    customerId?: string;
    journeyId?: string;
    journeyNumber?: string | null;
  } = {}
): CheckoutProgress {
  switch (stage) {
    case "customer":
      return { ...p, customerId: ids.customerId ?? p.customerId };
    case "journey":
      return {
        ...p,
        journeyId: ids.journeyId ?? p.journeyId,
        journeyNumber: ids.journeyNumber ?? p.journeyNumber,
      };
    case "items":
      return { ...p, itemsSaved: true };
    case "quoteEvent":
      return { ...p, quoteEventSaved: true };
  }
}

// Once the journey row exists on the server it already carries the
// customer, store, assignee, fulfillment type and first product — so
// the form's customer section and cart are read-only from that moment
// (not just once items save), or a retry could silently write a cart
// that disagrees with the saved order. This flag drives the read-only
// lock and the banner.
export function isOrderLocked(p: CheckoutProgress): boolean {
  return p.journeyId != null;
}

export function orderBannerText(p: CheckoutProgress): string {
  const num = p.journeyNumber ? ` ${p.journeyNumber}` : "";
  if (!p.itemsSaved) {
    return `Order${num} was created but its items did not save. Click Create Purchase to retry, or open the order.`;
  }
  return `Order${num} is saved. Finish payment below, or open the order.`;
}

// A payment intent is what the salesperson MEANT to record: normalized
// amount, method and follow-up. The same intent on retry gets the same
// idempotency key, so the server dedupes it to one event; a changed
// amount/method/follow-up is a different intent and a different key.
export function paymentIntentId(input: {
  amountCents: number;
  method: string;
  followUpDueAt?: string;
}): string {
  return [
    input.amountCents,
    input.method.trim().toLowerCase(),
    (input.followUpDueAt ?? "").trim(),
  ].join("|");
}

// The stable idempotency key for an intent on a journey. First use
// mints the entry; later calls with the same intent reuse it.
export function paymentKeyFor(
  p: CheckoutProgress,
  journeyId: string,
  intentId: string
): { progress: CheckoutProgress; key: string } {
  const existing = p.paymentKeys[intentId];
  const entry = existing ?? {
    base: `pay-${journeyId}-${intentId}`,
    attempt: 1,
  };
  return {
    progress: existing
      ? p
      : {
          ...p,
          paymentKeys: { ...p.paymentKeys, [intentId]: entry },
        },
    key: entry.attempt <= 1 ? entry.base : `${entry.base}-a${entry.attempt}`,
  };
}

// Call when an event was RECORDED with a non-success outcome: a later
// submit of the same intent is a deliberate new attempt, not a retry,
// so it gets a fresh key (same -aN convention as splitIdempotencyKey).
export function bumpPaymentAttempt(
  p: CheckoutProgress,
  intentId: string
): CheckoutProgress {
  const entry = p.paymentKeys[intentId];
  if (!entry) return p;
  return {
    ...p,
    paymentKeys: {
      ...p.paymentKeys,
      [intentId]: { ...entry, attempt: entry.attempt + 1 },
    },
  };
}

// Small deterministic hash (FNV-1a 32-bit) so the split run id can
// embed the plan it was built from.
export function shortHash(s: string): string {
  let h = 0x811c9dc5;
  for (let i = 0; i < s.length; i++) {
    h ^= s.charCodeAt(i);
    h = Math.imul(h, 0x01000193) >>> 0;
  }
  return h.toString(16);
}

// The split run id derives from the journey and the plan — not a fresh
// UUID per click — so a retried submit (even after a full page reload)
// reuses the same per-part idempotency keys, while an edited plan gets
// new ones.
export function splitRunId(journeyId: string, planKey: string): string {
  return `${journeyId}-${shortHash(planKey)}`;
}
