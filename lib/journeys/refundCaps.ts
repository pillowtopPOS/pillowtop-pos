// ============================================================
// Refund caps client reads (T3b step 3b). journey_refund_caps (197)
// is the single server read for every refund cap: what record_payment_refund
// enforces is what the client displays. The client never recomputes
// caps or tax shares - returns[] entries come from
// return_refund_breakdown (196) verbatim.
//
// Every read fails OPEN to null: consumers keep the pre-197 local
// derivation as the fallback, so a failed read never blocks a refund.
// The server still enforces regardless of what the client showed.
// ============================================================

import { createClient } from "@/lib/supabase/client";

// The breakdown a return's refund carries (196): merchandise share,
// refunded tax share per jurisdiction and the exact required total.
export type RefundBreakdown = {
  merch_cents: number;
  tax_cents: number;
  total_cents: number;
  by_jurisdiction: { jurisdiction: string; tax_cents: number }[];
};

export type ReturnRefundBreakdown = RefundBreakdown & {
  already_recorded: boolean;
};

export type RefundCapsReturn = RefundBreakdown & {
  action_id: string;
  trial_item_id: string | null;
  status: string;
  refund_recorded: boolean;
};

export type JourneyRefundCaps = {
  amount_due_cents: number;
  price_cents: number;
  net_paid_cents: number;
  effective_cents: number;
  credit_cents: number;
  held_return_cents: number;
  held_all_cents: number;
  allowed_cents: number;
  adjust_cap_cents: number;
  returns: RefundCapsReturn[];
};

export async function fetchJourneyRefundCaps(
  journeyId: string
): Promise<JourneyRefundCaps | null> {
  try {
    const supabase = createClient();
    const { data, error } = await supabase.rpc("journey_refund_caps", {
      p_journey_id: journeyId,
    });
    if (error || !data) return null;
    return data as JourneyRefundCaps;
  } catch {
    return null;
  }
}

export async function fetchReturnRefundBreakdown(
  actionId: string
): Promise<ReturnRefundBreakdown | null> {
  try {
    const supabase = createClient();
    const { data, error } = await supabase.rpc("return_refund_breakdown", {
      p_action_id: actionId,
    });
    if (error || !data) return null;
    return data as ReturnRefundBreakdown;
  } catch {
    return null;
  }
}

// The caps entry for one return action. A missing entry means the caps
// predate the commit - callers fall back to refund_owed_cents and the
// server answers with the exact required amount.
export function findReturnCapsEntry(
  caps: JourneyRefundCaps | null | undefined,
  actionId: string | null | undefined
): RefundCapsReturn | null {
  if (!caps || !actionId) return null;
  return caps.returns.find((r) => r.action_id === actionId) ?? null;
}

// What the shared refund dialog needs for an UNLINKED refund, mapped
// straight from the server caps. allowed_cents and adjust_cap_cents
// can come back negative; the client treats negative as 0 ("Nothing
// due"). A non-adjust caller is locked to allowed; an adjust caller
// types freely up to the cap. null return means caps were not read -
// the caller uses its local fallback and the server still enforces.
export function unlinkedCapsModal(opts: {
  caps: JourneyRefundCaps | null;
  canAdjust: boolean;
}): {
  lockedAmountCents: number | null;
  defaultAmountCents: number;
  serverCapCents: number;
  nothingDue: boolean;
} | null {
  if (!opts.caps) return null;
  const allowed = Math.max(0, opts.caps.allowed_cents);
  return {
    lockedAmountCents: opts.canAdjust ? null : allowed,
    defaultAmountCents: allowed,
    serverCapCents: Math.max(0, opts.caps.adjust_cap_cents),
    nothingDue: allowed <= 0,
  };
}

// A refund LINKED to a return action: the server requires exactly the
// entry's total (merchandise + tax share). Adjust callers keep their
// edit latitude - locked stays null but the default is still the
// required total, so merch-only amounts do not silently pass.
export function linkedCapsModal(opts: {
  entry: RefundCapsReturn | null;
  owedCentsFallback: number;
  canAdjust: boolean;
}): {
  lockedAmountCents: number | null;
  defaultAmountCents: number;
  breakdown: RefundBreakdown | null;
} {
  const total = opts.entry?.total_cents ?? opts.owedCentsFallback;
  return {
    lockedAmountCents: opts.canAdjust ? null : total,
    defaultAmountCents: total,
    breakdown: opts.entry,
  };
}
