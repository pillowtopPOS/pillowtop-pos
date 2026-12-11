// Split-payment math for the payment box slice. PillowTop only RECORDS
// payments - money moves in the card terminal or cash drawer - so a
// split is a sequence of separate payment events, each with its own
// method and its own idempotency key.
//
// Everything here is pure: no Supabase, no React. The board modal and
// the New Order checkout both use these helpers; the sequential
// recording loop lives next to each page's existing recordPayment path.

export const MAX_SPLIT_PARTS = 4;
export const MIN_SPLIT_PARTS = 2;

export type SplitMode = "equal" | "percent" | "dollars";

export type SplitPart = {
  amountCents: number;
  method: string;
  reference: string;
};

// Identity key for a plan's INPUTS, not object identity: the planner
// recomputes the partCents array on every render, so depending on the
// array/object reference makes every render look like a new plan and
// re-fires the parent's onPlan -> setState -> re-render forever.
// Identical inputs produce an identical string; any change a submit
// would read produces a different one.
export function splitPlanKey(input: {
  totalCents: number;
  count: number;
  mode: SplitMode;
  partCents: (number | null)[] | null;
  methods: (string | undefined)[];
  refs: (string | undefined)[];
}): string {
  return JSON.stringify([
    input.totalCents,
    input.count,
    input.mode,
    input.partCents,
    input.methods,
    input.refs,
  ]);
}

// Equal split: every part gets the floor share, the LAST part takes the
// remainder cent(s) so the parts always sum exactly to the total.
// $100.01 / 3 -> [3333, 3333, 3335] cents.
export function equalSplitCents(totalCents: number, count: number): number[] {
  if (count < 1 || totalCents <= 0) return [];
  const share = Math.floor(totalCents / count);
  const parts = Array.from({ length: count }, () => share);
  parts[count - 1] = totalCents - share * (count - 1);
  return parts;
}

// Percent split: each part is round(total * pct / 100); the LAST part
// takes the remainder so the parts still sum exactly. Callers must
// only use this when percentsTotal === 100.
export function percentSplitCents(
  totalCents: number,
  percents: number[]
): number[] {
  if (totalCents <= 0 || percents.length === 0) return [];
  const parts = percents.map((p) => Math.round((totalCents * p) / 100));
  const drift = totalCents - parts.reduce((a, b) => a + b, 0);
  parts[parts.length - 1] += drift;
  return parts;
}

export function centsSum(cents: number[]): number {
  return cents.reduce((a, b) => a + b, 0);
}

export function percentsTotal(percents: number[]): number {
  return percents.reduce((a, b) => a + b, 0);
}

// A retry of the same part must reuse the same key - the server's
// idempotency key is what makes a retried part record exactly once.
// A part whose payment event was recorded but FAILED gets a NEW event
// on a deliberate re-attempt: attempt 2+ appends -aN so it is not the
// same logical payment. Transport-failure retries keep attempt 1.
export function splitIdempotencyKey(
  splitId: string,
  partIndex: number,
  attempt = 1
): string {
  const base = `split-${splitId}-part-${partIndex + 1}`;
  return attempt <= 1 ? base : `${base}-a${attempt}`;
}

// Parse a dollars string to whole cents; null when not a clean number.
export function parseDollarsToCents(raw: string): number | null {
  const trimmed = raw.trim();
  if (!/^\d+(\.\d{1,2})?$/.test(trimmed)) return null;
  return Math.round(parseFloat(trimmed) * 100);
}

// Per-part outcome: same method-name mapping the single-payment paths
// use (simulated timeout/failure are test hooks already in the app).
export function splitOutcomeForMethod(
  method: string
): "SUCCEEDED" | "UNKNOWN" | "FAILED" {
  if (method.includes("timeout")) return "UNKNOWN";
  if (method.includes("failure")) return "FAILED";
  return "SUCCEEDED";
}

// What a plan validation produces: parts (when every amount is pinned
// and positive) or the reason it is not submittable yet.
export function validateSplitPlan(input: {
  totalCents: number;
  count: number;
  mode: SplitMode;
  percents: number[];
  dollarCents: (number | null)[];
  // Optional cap: the split total can never exceed what is due (the
  // remaining balance on the board, the order total at checkout).
  maxCents?: number;
  maxLabel?: string;
}): { parts: number[] | null; problem: string | null } {
  const { totalCents, count, mode, percents, dollarCents, maxCents, maxLabel } =
    input;
  if (totalCents <= 0) return { parts: null, problem: "Enter an amount to split." };
  if (maxCents != null && totalCents > maxCents) {
    return {
      parts: null,
      problem: `The most you can split is $${(maxCents / 100).toFixed(2)}${
        maxLabel ? `, ${maxLabel}` : ""
      }.`,
    };
  }
  if (count < MIN_SPLIT_PARTS || count > MAX_SPLIT_PARTS) {
    return { parts: null, problem: `Splits are ${MIN_SPLIT_PARTS}-${MAX_SPLIT_PARTS} payments.` };
  }
  if (mode === "equal") {
    const parts = equalSplitCents(totalCents, count);
    if (parts.some((p) => p <= 0)) {
      return { parts: null, problem: "Each part must be more than $0." };
    }
    return { parts, problem: null };
  }
  if (mode === "percent") {
    if (percents.length !== count || percents.some((p) => !(p > 0))) {
      return { parts: null, problem: "Every percent must be more than 0." };
    }
    // Rounded comparison: 33.33 + 33.33 + 33.34 can land a hair off 100
    // in floating point and must not be rejected.
    const pctTotal = Math.round(percentsTotal(percents) * 10000) / 10000;
    if (pctTotal !== 100) {
      return {
        parts: null,
        problem: `Percents add to ${parseFloat(
          percentsTotal(percents).toFixed(2)
        )} - they must add to 100.`,
      };
    }
    return { parts: percentSplitCents(totalCents, percents), problem: null };
  }
  // dollars
  if (
    dollarCents.length !== count ||
    dollarCents.some((c) => c === null || c <= 0)
  ) {
    return { parts: null, problem: "Every part needs a dollar amount." };
  }
  const parts = dollarCents as number[];
  const sum = centsSum(parts);
  if (sum !== totalCents) {
    const diff = totalCents - sum;
    return {
      parts: null,
      problem:
        diff > 0
          ? `Parts are $${(diff / 100).toFixed(2)} short of the amount.`
          : `Parts are $${(-diff / 100).toFixed(2)} over the amount.`,
    };
  }
  return { parts, problem: null };
}
