// In-process checks for the T4d settings helpers in
// lib/journeys/taxTotals. Run: npx tsx scripts/test_tax_settings.ts
//
// Covers percent <-> basis points round trips (fractional bp since
// migration 195), manual rate validation, the auto-calc attempt
// guard, and cents formatting.

import {
  autoCalcAttemptKey,
  bpToPercentString,
  clearAutoCalcAttempted,
  formatCents,
  hasAutoCalcAttempted,
  markAutoCalcAttempted,
  percentStringToBp,
  shouldAutoCalculateTax,
  SOLD_OR_LATER_STATES,
  validateManualRate,
} from "../lib/journeys/taxTotals";

let failures = 0;
function check(name: string, ok: boolean, detail = "") {
  console.log(`${ok ? "PASS" : "FAIL"} ${name}${detail ? `: ${detail}` : ""}`);
  if (!ok) failures += 1;
}

// --- percent to basis points --------------------------------------------------

check("0.1% -> 10bp", percentStringToBp("0.1") === 10);
check("2.9% -> 290bp", percentStringToBp("2.9") === 290);
check("4.5% -> 450bp", percentStringToBp("4.5") === 450);
check("8.4% -> 840bp", percentStringToBp("8.4") === 840);
check("8.875% -> 887.5bp", percentStringToBp("8.875") === 887.5);
check("8.8125% -> 881.25bp", percentStringToBp("8.8125") === 881.25);
check("0.0001% -> 0.01bp", percentStringToBp("0.0001") === 0.01);
check("100% -> 10000bp", percentStringToBp("100") === 10000);
check("1000% -> 100000bp", percentStringToBp("1000") === 100000);
check("0.001% is 0.1bp and stored", percentStringToBp("0.001") === 0.1);
check("0.010% is 1bp and stored", percentStringToBp("0.010") === 1);
check("blank rejected", percentStringToBp("") === null);
check("non-numeric rejected", percentStringToBp("abc") === null);
check("negative rejected", percentStringToBp("-1") === null);
check(
  "five decimals rejected",
  percentStringToBp("8.87555") === null
);
check(
  "over 1000% rejected",
  percentStringToBp("1000.0001") === null
);
check("trailing dot rejected", percentStringToBp("8.") === null);
check("leading dot rejected", percentStringToBp(".5") === null);
check("scientific rejected", percentStringToBp("1e3") === null);

// --- basis points to percent ---------------------------------------------------

check("10bp -> 0.100%", bpToPercentString(10) === "0.100");
check("290bp -> 2.900%", bpToPercentString(290) === "2.900");
check("450bp -> 4.500%", bpToPercentString(450) === "4.500");
check("840bp -> 8.400%", bpToPercentString(840) === "8.400");
check("1bp -> 0.010%", bpToPercentString(1) === "0.010");
check("887.5bp -> 8.875%", bpToPercentString(887.5) === "8.875");
check("881.25bp -> 8.8125%", bpToPercentString(881.25) === "8.8125");
check("0.01bp -> 0.0001%", bpToPercentString(0.01) === "0.0001");
check("10000bp -> 100.000%", bpToPercentString(10000) === "100.000");

// round trip
for (const bp of [0, 1, 10, 31, 50, 290, 450, 840, 2000]) {
  check(
    `round trip ${bp}bp`,
    percentStringToBp(bpToPercentString(bp)) === bp
  );
}
for (const bp of [0.01, 0.1, 31.75, 887.5, 881.25, 1999.99]) {
  check(
    `round trip ${bp}bp`,
    percentStringToBp(bpToPercentString(bp)) === bp
  );
}
// Sampled sweep: every 137th value of 0..100 percent in 0.0001 steps
// must round-trip through both directions exactly.
for (let i = 0; i <= 1000000; i += 137) {
  const pct = (i / 10000).toFixed(4);
  const bp = i / 100;
  check(
    `sweep ${pct}%`,
    percentStringToBp(pct) === bp &&
      bpToPercentString(bp) === (i % 10 === 0 ? pct.slice(0, -1) : pct) &&
      percentStringToBp(bpToPercentString(bp)) === bp
  );
}

// --- validation ----------------------------------------------------------------

check(
  "valid state rate",
  validateManualRate({
    state: "CO",
    rateBp: 290,
    effectiveFrom: "2026-01-01",
    effectiveTo: null,
  }) === null
);
check(
  "state must be two letters",
  validateManualRate({
    state: "COL",
    rateBp: 290,
    effectiveFrom: "2026-01-01",
    effectiveTo: null,
  }) === "State must be two letters"
);
check(
  "one letter rejected",
  validateManualRate({
    state: "C",
    rateBp: 290,
    effectiveFrom: "2026-01-01",
    effectiveTo: null,
  }) === "State must be two letters"
);
check(
  "rate above 20% rejected",
  validateManualRate({
    state: "CO",
    rateBp: 2001,
    effectiveFrom: "2026-01-01",
    effectiveTo: null,
  }) === "Rate must be between 0% and 20%"
);
check(
  "rate at exactly 20% allowed",
  validateManualRate({
    state: "CO",
    rateBp: 2000,
    effectiveFrom: "2026-01-01",
    effectiveTo: null,
  }) === null
);
check(
  "unparseable rate rejected",
  validateManualRate({
    state: "CO",
    rateBp: null,
    effectiveFrom: "2026-01-01",
    effectiveTo: null,
  }) !== null
);
check(
  "fractional rate allowed",
  validateManualRate({
    state: "CO",
    rateBp: 887.5,
    effectiveFrom: "2026-01-01",
    effectiveTo: null,
  }) === null
);
check(
  "missing start date rejected",
  validateManualRate({
    state: "CO",
    rateBp: 290,
    effectiveFrom: "",
    effectiveTo: null,
  }) === "Start date is required"
);
check(
  "end before start rejected",
  validateManualRate({
    state: "CO",
    rateBp: 290,
    effectiveFrom: "2026-01-01",
    effectiveTo: "2025-12-31",
  }) === "End date cannot be before start date"
);
check(
  "same-day window allowed",
  validateManualRate({
    state: "CO",
    rateBp: 290,
    effectiveFrom: "2026-01-01",
    effectiveTo: "2026-01-01",
  }) === null
);

// --- cents formatting ------------------------------------------------------------

check("cents format", formatCents(31) === "$0.31");
check("cents format dollars", formatCents(8400) === "$84.00");
check("cents format zero", formatCents(0) === "$0.00");
check("cents format negative", formatCents(-50) === "-$0.50");

// --- auto-calculate decision (T4d-2/T4d-3) -------------------------------------

// Happy path: manual provider, unsold state, no snapshot, not attempted.
check(
  "auto-calc: manual + unsold + no snapshot",
  shouldAutoCalculateTax({
    provider: "MANUAL",
    hasSnapshot: false,
    isStale: false,
    journeyState: "Working",
    alreadyAttempted: false,
  }) === true
);

// Provider gating: only MANUAL calculates, even when stale.
for (const p of ["NONE", "TTR", null]) {
  check(
    `auto-calc: provider ${p} never fires`,
    shouldAutoCalculateTax({
      provider: p,
      hasSnapshot: false,
      isStale: true,
      journeyState: "Working",
      alreadyAttempted: false,
    }) === false
  );
}

// A fresh snapshot never triggers a recalculate.
check(
  "auto-calc: fresh snapshot never fires",
  shouldAutoCalculateTax({
    provider: "MANUAL",
    hasSnapshot: true,
    isStale: false,
    journeyState: "Working",
    alreadyAttempted: false,
  }) === false
);

// A stale snapshot does (T4d-3: replaces the manual Recalculate path
// for unsold manual orders).
check(
  "auto-calc: stale snapshot fires",
  shouldAutoCalculateTax({
    provider: "MANUAL",
    hasSnapshot: true,
    isStale: true,
    journeyState: "Working",
    alreadyAttempted: false,
  }) === true
);

// Sold-or-later states never trigger, stale or not.
for (const s of Array.from(SOLD_OR_LATER_STATES)) {
  check(
    `auto-calc: sold-or-later ${s} never fires`,
    shouldAutoCalculateTax({
      provider: "MANUAL",
      hasSnapshot: true,
      isStale: true,
      journeyState: s,
      alreadyAttempted: false,
    }) === false &&
      shouldAutoCalculateTax({
        provider: "MANUAL",
        hasSnapshot: false,
        isStale: false,
        journeyState: s,
        alreadyAttempted: false,
      }) === false
  );
}

// Pre-sold states do trigger.
for (const s of ["Working", "Follow Up", "Needs Review", "Quoted"]) {
  check(
    `auto-calc: pre-sold ${s} fires`,
    shouldAutoCalculateTax({
      provider: "MANUAL",
      hasSnapshot: false,
      isStale: false,
      journeyState: s,
      alreadyAttempted: false,
    }) === true
  );
}

// The once-per-session guard blocks repeats regardless of inputs.
check(
  "auto-calc: already attempted never fires",
  shouldAutoCalculateTax({
    provider: "MANUAL",
    hasSnapshot: false,
    isStale: false,
    journeyState: "Working",
    alreadyAttempted: true,
  }) === false
);

// Module-level attempt guard (T4d-3): survives close and reopen, and
// the price key re-arms after a line-item change.
const gJourney = "guard-test-journey";
check(
  "guard: not attempted before mark",
  hasAutoCalcAttempted(autoCalcAttemptKey(gJourney, 2000)) === false
);
markAutoCalcAttempted(autoCalcAttemptKey(gJourney, 2000));
check(
  "guard: attempted after mark at same price",
  hasAutoCalcAttempted(autoCalcAttemptKey(gJourney, 2000)) === true
);
check(
  "guard: price change produces a fresh key",
  hasAutoCalcAttempted(autoCalcAttemptKey(gJourney, 2198)) === false
);
check(
  "guard: other journey produces a fresh key",
  hasAutoCalcAttempted(autoCalcAttemptKey("other-journey", 2000)) === false
);

// T4d-4: a successful recalc with a fresh view clears the key, so an
// edit back to a prior price recalculates silently again. A failed
// recalc keeps the key so re-renders never retry.
const g2 = "guard-clear-journey";
const gKey = autoCalcAttemptKey(g2, 2000);
markAutoCalcAttempted(gKey);
check("clear-guard: marked", hasAutoCalcAttempted(gKey) === true);
// Simulated success path: RPC returned and the refetched view is not
// stale, so the caller clears the key.
clearAutoCalcAttempted(gKey);
check(
  "clear-guard: success clears the key",
  hasAutoCalcAttempted(gKey) === false
);
// After the clear the same journeyId:price may recalculate again
// (the edit-back-to-prior-price case).
check(
  "clear-guard: edit back to prior price recalculates",
  shouldAutoCalculateTax({
    provider: "MANUAL",
    hasSnapshot: true,
    isStale: true,
    journeyState: "Working",
    alreadyAttempted: hasAutoCalcAttempted(autoCalcAttemptKey(g2, 2000)),
  }) === true
);
// Simulated failure path: marked and never cleared.
const g3 = "guard-fail-journey";
markAutoCalcAttempted(autoCalcAttemptKey(g3, 2000));
check(
  "clear-guard: failure keeps the key",
  hasAutoCalcAttempted(autoCalcAttemptKey(g3, 2000)) === true
);
check(
  "clear-guard: failed recalc does not retry on re-render",
  shouldAutoCalculateTax({
    provider: "MANUAL",
    hasSnapshot: true,
    isStale: true,
    journeyState: "Working",
    alreadyAttempted: hasAutoCalcAttempted(autoCalcAttemptKey(g3, 2000)),
  }) === false
);

console.log(failures === 0 ? "\nAll checks passed" : `\n${failures} FAILURES`);
process.exit(failures === 0 ? 0 : 1);
