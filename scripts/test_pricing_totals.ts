// In-process checks for the T4a cents math in lib/journeys/taxTotals.
// Run: npx tsx scripts/test_pricing_totals.ts
//
// Covers: 0.1 + 0.2 style sums, the 1084.31 vs 1084.30 cent edge,
// overpaid (negative balance), waived and absorbed fees, exempt,
// provider-NONE totals identical to the pre-tax screens, and the
// status-chip wording gates.

import {
  aggregateJurisdictions,
  computePricingTotals,
  eventsRefreshKey,
  formatCents,
  SOLD_OR_LATER_STATES,
  taxChip,
  taxRowsEnabled,
} from "../lib/journeys/taxTotals";

let failures = 0;
function check(name: string, ok: boolean, detail = "") {
  console.log(`${ok ? "PASS" : "FAIL"} ${name}${detail ? `: ${detail}` : ""}`);
  if (!ok) failures += 1;
}

// --- cents edges ------------------------------------------------------------

// 0.1 + 0.2 in dollars is the classic float trap; in cents it is 30.
{
  const paid = Math.round(0.1 * 100) + Math.round(0.2 * 100);
  const t = computePricingTotals({
    subtotalCents: 30,
    taxCents: 0,
    fees: [],
    paidCents: paid,
  });
  check("0.1 + 0.2 reaches 0.30 owed", t.balanceCents === 0, `balance=${t.balanceCents}`);
}

// Due $1,084.31: paying 1084.30 leaves 1 cent, 1084.31 settles.
{
  const short = computePricingTotals({
    subtotalCents: 100000,
    taxCents: 8400,
    fees: [{ chargedCents: 31 }],
    paidCents: 108430,
  });
  check("1084.30 of 1084.31 leaves 1 cent", short.balanceCents === 1, `balance=${short.balanceCents}`);
  const exact = computePricingTotals({
    subtotalCents: 100000,
    taxCents: 8400,
    fees: [{ chargedCents: 31 }],
    paidCents: 108431,
  });
  check("1084.31 of 1084.31 settles", exact.balanceCents === 0, `balance=${exact.balanceCents}`);
  check("due total is 108431 cents", exact.totalCents === 108431);
}

// Overpaid: balance goes negative, rendered as a credit.
{
  const t = computePricingTotals({
    subtotalCents: 10000,
    taxCents: 0,
    fees: [],
    paidCents: 12000,
  });
  check("overpaid balance is negative", t.balanceCents === -2000, `balance=${t.balanceCents}`);
  check("negative cents format", formatCents(t.balanceCents) === "-$20.00");
}

// --- fees -------------------------------------------------------------------

// Waived fee: charged 0, adds nothing to the total.
{
  const t = computePricingTotals({
    subtotalCents: 100000,
    taxCents: 8400,
    fees: [{ chargedCents: 0 }],
    paidCents: 0,
  });
  check("waived fee adds nothing", t.totalCents === 108400, `total=${t.totalCents}`);
}

// Absorbed fee: charged 0, adds nothing.
{
  const t = computePricingTotals({
    subtotalCents: 100000,
    taxCents: 8400,
    fees: [{ chargedCents: 0 }],
    paidCents: 0,
  });
  check("absorbed fee adds nothing", t.totalCents === 108400);
}

// Charged fee lands in the total exactly once.
{
  const t = computePricingTotals({
    subtotalCents: 100000,
    taxCents: 8400,
    fees: [{ chargedCents: 31 }],
    paidCents: 0,
  });
  check("charged fee counted once", t.totalCents === 108431 && t.feeCents === 31);
}

// --- exempt / no snapshot ---------------------------------------------------

// Exempt order: tax zeroes but a charged fee still applies.
{
  const t = computePricingTotals({
    subtotalCents: 100000,
    taxCents: 0,
    fees: [{ chargedCents: 31 }],
    paidCents: 0,
  });
  check("exempt still pays the fee", t.totalCents === 100031);
}

// No snapshot (taxCents null): total is price only, same as before tax.
{
  const t = computePricingTotals({
    subtotalCents: 100000,
    taxCents: null,
    fees: [],
    paidCents: 25000,
  });
  check(
    "no snapshot equals price",
    t.totalCents === 100000 && t.balanceCents === 75000
  );
}

// Provider NONE path: the component passes taxCents 0 and no fees, so
// totals are exactly what the screens showed before tax existed.
{
  const t = computePricingTotals({
    subtotalCents: 25000,
    taxCents: 0,
    fees: [],
    paidCents: 10000,
  });
  check(
    "provider NONE totals identical",
    t.totalCents === 25000 && t.balanceCents === 15000
  );
}

// --- jurisdiction aggregation ------------------------------------------------

{
  const rows = aggregateJurisdictions([
    { group: "DELIVERY", name: "STATE", cents: 2900 },
    { group: "DELIVERY", name: "CITY", cents: 4500 },
    { group: "DELIVERY", name: "STATE", cents: 100 }, // second charge type
    { group: "PICKUP:x", name: "STATE", cents: 400 },
  ]);
  check(
    "jurisdictions summed per group",
    rows.length === 3 &&
      rows.find((r) => r.group === "DELIVERY" && r.name === "STATE")?.cents === 3000,
    JSON.stringify(rows)
  );
}

// --- chips -------------------------------------------------------------------

check(
  "provider NONE shows no chip",
  taxChip({
    providerEnabled: false,
    hasSnapshot: false,
    status: null,
    isStale: false,
    frozen: false,
    soldState: false,
  }) === null
);

check(
  "legacy sold order chip",
  taxChip({
    providerEnabled: true,
    hasSnapshot: false,
    status: null,
    isStale: false,
    frozen: false,
    soldState: true,
  })?.text === "Sold before tax tracking, no tax on file"
);

check(
  "unsold no-snapshot chip",
  taxChip({
    providerEnabled: true,
    hasSnapshot: false,
    status: null,
    isStale: false,
    frozen: false,
    soldState: false,
  })?.text === "Not calculated"
);

check(
  "stale snapshot chip",
  taxChip({
    providerEnabled: true,
    hasSnapshot: true,
    status: "OK",
    isStale: true,
    frozen: false,
    soldState: false,
  })?.text === "Order changed - tax needs recalculation"
);

check(
  "frozen chip",
  taxChip({
    providerEnabled: true,
    hasSnapshot: true,
    status: "OK",
    isStale: false,
    frozen: true,
    soldState: true,
  })?.text === "Tax locked (sale paid in full)"
);

check(
  "NOT_CONFIGURED chip",
  taxChip({
    providerEnabled: true,
    hasSnapshot: true,
    status: "NOT_CONFIGURED",
    isStale: false,
    frozen: false,
    soldState: false,
  })?.text === "Tax not set up (owner: add rates in Settings > Tax)"
);

check(
  "NO_ADDRESS chip",
  taxChip({
    providerEnabled: true,
    hasSnapshot: true,
    status: "NO_ADDRESS",
    isStale: false,
    frozen: false,
    soldState: false,
  })?.text === "Tax needs a ship-to or customer address"
);

check(
  "LOOKUP_FAILED chip",
  taxChip({
    providerEnabled: true,
    hasSnapshot: true,
    status: "LOOKUP_FAILED",
    isStale: false,
    frozen: false,
    soldState: false,
  })?.text === "Tax estimated with fallback rates - verify before collecting"
);

// Item 2: provider NONE + existing snapshot still renders tax/fee
// rows and chips (amount due must stay explainable); provider NONE
// with no snapshot renders none.
check(
  "provider NONE with snapshot shows rows",
  taxRowsEnabled(false, true) === true
);
check(
  "provider NONE without snapshot hides rows",
  taxRowsEnabled(false, false) === false
);
check(
  "provider NONE with snapshot still gives a chip",
  taxChip({
    providerEnabled: true, // what the component passes once a snapshot exists
    hasSnapshot: true,
    status: "NEEDS_RECALC",
    isStale: true,
    frozen: false,
    soldState: false,
  })?.text === "Order changed - tax needs recalculation"
);
{
  // same snapshot math the component runs when rows are shown
  const t = computePricingTotals({
    subtotalCents: 100000,
    taxCents: 8400,
    fees: [{ chargedCents: 31 }],
    paidCents: 0,
  });
  check(
    "snapshot totals include tax and fee under provider NONE",
    t.totalCents === 108431
  );
}

check(
  "clean snapshot shows no chip",
  taxChip({
    providerEnabled: true,
    hasSnapshot: true,
    status: "OK",
    isStale: false,
    frozen: false,
    soldState: true,
  }) === null
);

// T4a-2: the tax fetch keys on eventsRefreshKey, not array identity.
// The board passes a freshly filtered array every render; same length
// + same newest id must produce the same key (no refetch), a new
// event must produce a different one.
{
  const a = [{ id: "e1" }, { id: "e2" }, { id: "e3" }];
  const b = [...a]; // fresh identity, same contents
  const c = a.slice(0, 2).concat([{ id: "e3" }]); // fresh objects, same newest
  check(
    "fresh array, same events -> same key",
    eventsRefreshKey(a) === eventsRefreshKey(b),
    eventsRefreshKey(b)
  );
  check(
    "fresh objects, same newest id -> same key",
    eventsRefreshKey(a) === eventsRefreshKey(c)
  );
  check(
    "new event -> new key",
    eventsRefreshKey(a) !== eventsRefreshKey([...a, { id: "e4" }])
  );
  check(
    "same newest, fewer events -> new key",
    eventsRefreshKey(a) !== eventsRefreshKey([{ id: "e3" }])
  );
  check(
    "empty feed has a stable key",
    eventsRefreshKey([]) === eventsRefreshKey([])
  );
}

check(
  "sold-state set covers the full list",
  ["Sold", "Waiting for Inventory", "Ready to Schedule", "Scheduled", "Sleep Trial", "Completed"].every(
    (s) => SOLD_OR_LATER_STATES.has(s)
  ) && !SOLD_OR_LATER_STATES.has("Quoted") && !SOLD_OR_LATER_STATES.has("Deposit Made")
);

console.log(failures === 0 ? "\nAll checks passed" : `\n${failures} FAILURES`);
process.exit(failures === 0 ? 0 : 1);
