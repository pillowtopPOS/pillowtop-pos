// In-process checks for the T3b-3b refund caps mapping in
// lib/journeys/refundCaps. Run: npx tsx scripts/test_refund_caps.ts
//
// Covers caps -> modal values: no tax, with tax, negative allowed,
// null caps fallback, linked versus unlinked versus adjust callers,
// the restocking-fee share and a two-unit line.

import {
  findReturnCapsEntry,
  linkedCapsModal,
  refundEntryNothingDue,
  refundMoneySource,
  returnsSplit,
  totalsReturnedCents,
  unlinkedCapsModal,
  type JourneyRefundCaps,
  type RefundCapsReturn,
} from "../lib/journeys/refundCaps";

let failures = 0;
function check(name: string, ok: boolean, detail = "") {
  console.log(`${ok ? "PASS" : "FAIL"} ${name}${detail ? `: ${detail}` : ""}`);
  if (!ok) failures += 1;
}

function ret(over: Partial<RefundCapsReturn> = {}): RefundCapsReturn {
  return {
    action_id: "act-1",
    trial_item_id: "sti-1",
    status: "COMMITTED",
    refund_recorded: false,
    merch_cents: 10000,
    tax_cents: 800,
    total_cents: 10800,
    by_jurisdiction: [
      { jurisdiction: "STATE", tax_cents: 500 },
      { jurisdiction: "CITY", tax_cents: 300 },
    ],
    ...over,
  };
}

function caps(over: Partial<JourneyRefundCaps> = {}): JourneyRefundCaps {
  return {
    amount_due_cents: 10800,
    price_cents: 10000,
    net_paid_cents: 10800,
    effective_cents: 10800,
    credit_cents: 0,
    held_return_cents: 0,
    held_all_cents: 0,
    allowed_cents: 0,
    adjust_cap_cents: 10800,
    returns: [],
    ...over,
  };
}

// --- null caps: fail open to the local fallback ------------------------------

check(
  "null caps -> null (caller falls back)",
  unlinkedCapsModal({ caps: null, canAdjust: false }) === null
);
check(
  "null caps entry lookup -> null",
  findReturnCapsEntry(null, "act-1") === null
);
check(
  "undefined actionId -> null",
  findReturnCapsEntry(caps(), undefined) === null
);

// --- no tax: unlinked, paid to due -------------------------------------------

{
  const v = unlinkedCapsModal({ caps: caps(), canAdjust: false })!;
  check("paid-to-due: locked 0", v.lockedAmountCents === 0);
  check("paid-to-due: default 0", v.defaultAmountCents === 0);
  check("paid-to-due: nothing due", v.nothingDue === true);
  check("paid-to-due: adjust cap = net", v.serverCapCents === 10800);
}

// --- overpaid order: allowed is the credit -----------------------------------

{
  const c = caps({ credit_cents: 1000, allowed_cents: 1000 });
  const v = unlinkedCapsModal({ caps: c, canAdjust: false })!;
  check("overpaid: locked = allowed", v.lockedAmountCents === 1000);
  check("overpaid: default = allowed", v.defaultAmountCents === 1000);
  check("overpaid: due", v.nothingDue === false);
}

// --- negative allowed / adjust cap read as 0 ---------------------------------

{
  const c = caps({
    net_paid_cents: 8640,
    effective_cents: 2160,
    credit_cents: 6480,
    held_return_cents: 8640,
    held_all_cents: 8640,
    allowed_cents: -2160,
    adjust_cap_cents: 0,
  });
  const v = unlinkedCapsModal({ caps: c, canAdjust: false })!;
  check("negative allowed -> locked 0", v.lockedAmountCents === 0);
  check("negative allowed -> default 0", v.defaultAmountCents === 0);
  check("negative allowed -> nothing due", v.nothingDue === true);
  check("negative allowed -> cap 0", v.serverCapCents === 0);
}

// --- adjust caller: free amount up to the cap --------------------------------

{
  const c = caps({
    credit_cents: 1000,
    allowed_cents: 1000,
    held_all_cents: 8640,
    adjust_cap_cents: 3160,
  });
  const v = unlinkedCapsModal({ caps: c, canAdjust: true })!;
  check("adjust: unlocked", v.lockedAmountCents === null);
  check("adjust: default still the free credit", v.defaultAmountCents === 1000);
  check("adjust: cap = adjust_cap", v.serverCapCents === 3160);
  check("adjust: nothingDue from allowed", v.nothingDue === false);
}

// --- linked return with tax: locked to total_cents ---------------------------

{
  const entry = ret();
  const v = linkedCapsModal({
    entry,
    owedCentsFallback: 10000,
    canAdjust: false,
  });
  check("linked: locked = merch + tax", v.lockedAmountCents === 10800);
  check("linked: default = total", v.defaultAmountCents === 10800);
  check("linked: breakdown passed through", v.breakdown === entry);
  check(
    "linked: jurisdictions intact",
    v.breakdown?.by_jurisdiction.length === 2 &&
      v.breakdown.by_jurisdiction[1].tax_cents === 300
  );
}

// --- linked, adjust caller: unlocked but defaults to the required total ------

{
  const v = linkedCapsModal({
    entry: ret(),
    owedCentsFallback: 10000,
    canAdjust: true,
  });
  check("linked adjust: unlocked", v.lockedAmountCents === null);
  check("linked adjust: default = total", v.defaultAmountCents === 10800);
}

// --- linked, caps entry missing: merch-only fallback -------------------------

{
  const v = linkedCapsModal({
    entry: null,
    owedCentsFallback: 10000,
    canAdjust: false,
  });
  check("linked missing entry: locked = owed", v.lockedAmountCents === 10000);
  check("linked missing entry: no breakdown", v.breakdown === null);
}

// --- restocking fee: the retained fee keeps its tax share --------------------

{
  // $100 item, $20 fee -> merch 8000, tax share 640 of 800 collected.
  const entry = ret({
    merch_cents: 8000,
    tax_cents: 640,
    total_cents: 8640,
    by_jurisdiction: [{ jurisdiction: "STATE", tax_cents: 640 }],
  });
  const v = linkedCapsModal({ entry, owedCentsFallback: 8000, canAdjust: false });
  check("fee: locked = merch + proportional tax", v.lockedAmountCents === 8640);
  check("fee: tax share is 640 not 800", v.breakdown?.tax_cents === 640);
}

// --- two units on one line: each return claims its own share ------------------

{
  const c = caps({
    returns: [
      ret({ action_id: "act-q1", total_cents: 5300, tax_cents: 300 }),
      ret({ action_id: "act-q2", total_cents: 5300, tax_cents: 300 }),
    ],
  });
  const e1 = findReturnCapsEntry(c, "act-q1");
  const e2 = findReturnCapsEntry(c, "act-q2");
  check("two units: first found", e1?.action_id === "act-q1");
  check("two units: second found", e2?.total_cents === 5300);
  check("two units: no cross-talk", findReturnCapsEntry(c, "nope") === null);
}

// --- T3b-3c: rail source selection ------------------------------------------
// A snapshotted order with no caps read is "unavailable" (the rail shows
// "Balance unavailable" and refund entry points hide) - it must never
// render the pre-tax fallback. Without a snapshot the fallback stays.

check(
  "source: caps loaded -> server",
  refundMoneySource({ caps: caps(), hasSnapshot: true }) === "server"
);
check(
  "source: caps loaded, untaxed -> server",
  refundMoneySource({ caps: caps(), hasSnapshot: false }) === "server"
);
check(
  "source: null caps + snapshot -> unavailable",
  refundMoneySource({ caps: null, hasSnapshot: true }) === "unavailable"
);
check(
  "source: null caps + no snapshot -> fallback",
  refundMoneySource({ caps: null, hasSnapshot: false }) === "fallback"
);

// --- T3b-3c: the sales-role caller -------------------------------------------
// Sales holds payments.record_refund but not payments.adjust_refund_amount:
// canAdjust false locks the unlinked refund to the server's allowed_cents,
// and allowed <= 0 reads as "Nothing due". The Record refund button itself
// gates on canRecordRefund in the board/workspace, same as before.

{
  const c = caps({ credit_cents: 1000, allowed_cents: 1000 });
  const v = unlinkedCapsModal({ caps: c, canAdjust: false })!;
  check(
    "sales (no adjust): locked to allowed",
    v.lockedAmountCents === 1000 && v.serverCapCents === 10800
  );
  const zero = unlinkedCapsModal({
    caps: caps({ allowed_cents: -50 }),
    canAdjust: false,
  })!;
  check(
    "sales (no adjust): negative allowed -> nothing due",
    zero.nothingDue === true && zero.lockedAmountCents === 0
  );
}

// --- T3b-3d: the totals block foots on server numbers -------------------------
// SJ-MS00300: $123.45 + $20.10 tax = $143.55 due, full return refunded
// $129.18 ($111.10 merch + $18.08 tax), paid $143.55 -> effective $14.37.
// Returned must be due - effective (12918), so Total - Returned =
// Effective = Paid -> Balance 0. The merch-only number (11110) is the
// bug this section guards.

{
  const c = caps({
    amount_due_cents: 14355,
    price_cents: 12345,
    net_paid_cents: 1437,
    effective_cents: 1437,
    returns: [
      ret({
        merch_cents: 11110,
        tax_cents: 1808,
        total_cents: 12918,
        status: "COMPLETED",
        refund_recorded: true,
      }),
    ],
  });
  const returned = totalsReturnedCents({
    caps: c,
    capsUnavailable: false,
    merchReturnedCents: 11110,
  });
  check(
    "footing taxed full refund: returned = due - effective",
    returned === 12918,
    `got ${returned}`
  );
  check(
    "footing taxed full refund: due - returned = effective",
    c.amount_due_cents - returned === c.effective_cents
  );
  const split = returnsSplit(c)!;
  check(
    "footing taxed full refund: split merch + tax",
    split.merch_cents === 11110 && split.tax_cents === 1808
  );
}

{
  // Partial refund: $80.00 merch + $6.40 tax refunded of the $143.55.
  const c = caps({
    amount_due_cents: 14355,
    effective_cents: 5715,
    returns: [ret({ merch_cents: 8000, tax_cents: 640, total_cents: 8640 })],
  });
  const returned = totalsReturnedCents({
    caps: c,
    capsUnavailable: false,
    merchReturnedCents: 8000,
  });
  check(
    "footing partial refund: returned includes tax share",
    returned === 8640 && c.amount_due_cents - returned === 5715
  );
}

{
  // Restocking fee: $20 fee kept, refund = merch 8000 + fee's tax share.
  const c = caps({
    amount_due_cents: 14355,
    effective_cents: 14355 - 8640,
    returns: [ret({ merch_cents: 8000, tax_cents: 640, total_cents: 8640 })],
  });
  check(
    "footing restocking fee: returned = merch + proportional tax",
    totalsReturnedCents({
      caps: c,
      capsUnavailable: false,
      merchReturnedCents: 8000,
    }) === 8640
  );
}

{
  // Untaxed: amount due equals price, returned is merch only and the
  // server number equals the local fallback.
  const c = caps({
    amount_due_cents: 5000,
    price_cents: 5000,
    effective_cents: 2000,
    returns: [ret({ merch_cents: 3000, tax_cents: 0, total_cents: 3000 })],
  });
  check(
    "footing untaxed: returned = merch owed",
    totalsReturnedCents({
      caps: c,
      capsUnavailable: false,
      merchReturnedCents: 3000,
    }) === 3000
  );
}

{
  // Unavailable (null caps on a snapshotted order): returned 0 hides
  // the Returned and Effective total rows; no snapshot keeps merch.
  check(
    "unavailable: returned 0 hides rows",
    totalsReturnedCents({
      caps: null,
      capsUnavailable: true,
      merchReturnedCents: 11110,
    }) === 0
  );
  check(
    "no snapshot: merch fallback kept",
    totalsReturnedCents({
      caps: null,
      capsUnavailable: false,
      merchReturnedCents: 11110,
    }) === 11110
  );
}

// --- T3b-3d: payment-row refund button hides on nothing refundable ------------

check(
  "button hides at allowed 0 (sales)",
  refundEntryNothingDue({
    pendingReturnLinked: false,
    canAdjust: false,
    allowedCents: 0,
    adjustCapCents: 1437,
  }) === true
);
check(
  "button stays for adjust cap room",
  refundEntryNothingDue({
    pendingReturnLinked: false,
    canAdjust: true,
    allowedCents: 0,
    adjustCapCents: 1000,
  }) === false
);
check(
  "button hides at adjust cap 0",
  refundEntryNothingDue({
    pendingReturnLinked: false,
    canAdjust: true,
    allowedCents: -50,
    adjustCapCents: 0,
  }) === true
);
check(
  "button stays with a pending return",
  refundEntryNothingDue({
    pendingReturnLinked: true,
    canAdjust: false,
    allowedCents: 0,
    adjustCapCents: 0,
  }) === false
);
check(
  "button stays with free credit",
  refundEntryNothingDue({
    pendingReturnLinked: false,
    canAdjust: false,
    allowedCents: 1000,
    adjustCapCents: 1000,
  }) === false
);

if (failures > 0) {
  console.log(`\n${failures} check(s) failed`);
  process.exit(1);
}
console.log("\nAll refund caps checks passed");
