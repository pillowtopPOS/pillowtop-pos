// Unit tests for the payment-box slice (client only, no database):
//   * equal split keeps the remainder cent on the LAST part
//     ($100.01 / 3 -> 3333 / 3333 / 3335);
//   * percent parts must add to 100, dollar parts must add to the
//     amount being split, splits cap at 4 parts;
//   * per-part idempotency keys are unique across parts and stable on
//     retry - a retried part records exactly once;
//   * a mid-run failure keeps recorded parts and retries only the rest
//     (simulated sequential recorder matching the page loops);
//   * the overpayment guard and Full-balance wiring exist in both
//     payment entry points.
// Run: npx tsx scripts/test_payment_box.ts
import { readFileSync } from "node:fs";
import {
  equalSplitCents,
  percentSplitCents,
  centsSum,
  percentsTotal,
  splitIdempotencyKey,
  splitOutcomeForMethod,
  splitPlanKey,
  parseDollarsToCents,
  validateSplitPlan,
  MAX_SPLIT_PARTS,
  MIN_SPLIT_PARTS,
} from "../lib/payments/split";

let failures = 0;
function check(name: string, ok: boolean, detail = "") {
  console.log(`${ok ? "PASS" : "FAIL"} ${name}${detail ? `: ${detail}` : ""}`);
  if (!ok) failures += 1;
}

// ---- equal split, remainder on the last part ----
check(
  "$100.01 in 3 equal parts -> 3333/3333/3335 cents",
  JSON.stringify(equalSplitCents(10001, 3)) === "[3333,3333,3335]"
);
check(
  "equal parts sum exactly",
  centsSum(equalSplitCents(9997, 4)) === 9997
);
check(
  "even split stays even ($60 in 3)",
  JSON.stringify(equalSplitCents(6000, 3)) === "[2000,2000,2000]"
);

// ---- percent mode ----
check("percents 50/50 total 100", percentsTotal([50, 50]) === 100);
check(
  "33/33/34 on $100.01 sums exactly",
  centsSum(percentSplitCents(10001, [33, 33, 34])) === 10001
);
const badPct = validateSplitPlan({
  totalCents: 10000,
  count: 2,
  mode: "percent",
  percents: [50, 40],
  dollarCents: [null, null],
});
check("percent != 100 is rejected", badPct.parts === null);
const badPctSum = validateSplitPlan({
  totalCents: 10000,
  count: 3,
  mode: "percent",
  percents: [40, 30, 30],
  dollarCents: [null, null, null],
});
check("percent 40/30/30 produces 3 parts", badPctSum.parts?.length === 3);
// Float-summed percents that land a hair off 100 must still validate.
for (const [label, percents] of [
  ["33.33/33.33/33.34", [33.33, 33.33, 33.34]],
  ["33.3/33.3/33.4", [33.3, 33.3, 33.4]],
  ["50/50", [50, 50]],
  ["0.1/99.9", [0.1, 99.9]],
] as const) {
  const r = validateSplitPlan({
    totalCents: 10000,
    count: percents.length,
    mode: "percent",
    percents: [...percents],
    dollarCents: [],
  });
  check(`percent ${label} is valid`, r.parts !== null, r.problem ?? "");
}
const pctUnder = validateSplitPlan({
  totalCents: 10000,
  count: 3,
  mode: "percent",
  percents: [33.33, 33.33, 33.33],
  dollarCents: [null, null, null],
});
check(
  "percent 33.33/33.33/33.33 rejected with '99.99'",
  pctUnder.parts === null && (pctUnder.problem ?? "").includes("99.99"),
  pctUnder.problem ?? ""
);

// ---- dollars mode ----
const dollarsOk = validateSplitPlan({
  totalCents: 10001,
  count: 2,
  mode: "dollars",
  percents: [],
  dollarCents: [5000, 5001],
});
check("dollar parts matching the amount pass", dollarsOk.parts !== null);
const dollarsShort = validateSplitPlan({
  totalCents: 10001,
  count: 2,
  mode: "dollars",
  percents: [],
  dollarCents: [5000, 5000],
});
check("dollar parts short by a cent are rejected", dollarsShort.parts === null);
check(
  "shortfall message names the gap",
  (dollarsShort.problem ?? "").includes("$0.01 short")
);

// ---- part-count limits ----
check("max parts is 4", MAX_SPLIT_PARTS === 4);
check("min parts is 2", MIN_SPLIT_PARTS === 2);
const tooMany = validateSplitPlan({
  totalCents: 10000,
  count: 5,
  mode: "equal",
  percents: [],
  dollarCents: [],
});
check("5 parts rejected", tooMany.parts === null);

// ---- idempotency keys ----
const k1 = splitIdempotencyKey("abc", 0);
const k2 = splitIdempotencyKey("abc", 1);
check("keys unique per part", k1 !== k2);
check(
  "same part + same split id -> same key (stable retry)",
  splitIdempotencyKey("abc", 0) === k1
);
check(
  "different split id -> different keys",
  splitIdempotencyKey("def", 0) !== k1
);
check(
  "key carries split id and part number",
  k1 === "split-abc-part-1" && k2 === "split-abc-part-2"
);
check(
  "attempt 1 is the bare key (default)",
  splitIdempotencyKey("abc", 0, 1) === "split-abc-part-1"
);
check(
  "attempt 2 suffixes -a2 (new event after recorded FAILED)",
  splitIdempotencyKey("abc", 0, 2) === "split-abc-part-1-a2"
);
check(
  "attempt 3 distinct from attempt 2",
  splitIdempotencyKey("abc", 0, 3) !== splitIdempotencyKey("abc", 0, 2)
);

// ---- partial failure: sequential recorder simulation ----
// Mirrors the page loops: record parts in order, stop on failure, keep
// the recorded count, retry with the SAME keys from that index.
{
  const parts = [3333, 3333, 3335];
  const recordedKeys: string[] = [];
  let part2FailedOnce = false;
  const failingRpc = (key: string, i: number) => {
    if (i === 1 && !part2FailedOnce) {
      part2FailedOnce = true;
      throw new Error("declined");
    }
    recordedKeys.push(key);
    return `evt-${i}`;
  };
  let cursor = 0;
  const runOnce = () => {
    for (let i = cursor; i < parts.length; i++) {
      try {
        failingRpc(splitIdempotencyKey("run1", i), i);
        cursor = i + 1;
      } catch {
        return;
      }
    }
  };
  runOnce();
  check("part 1 recorded before failure", recordedKeys.length === 1);
  check("cursor stopped at failed part 2", cursor === 1);
  // retry: part 2 now succeeds
  runOnce();
  check("retry records parts 2 and 3", recordedKeys.length === 3);
  check(
    "retry never re-recorded part 1",
    recordedKeys[1] === "split-run1-part-2" &&
      recordedKeys[2] === "split-run1-part-3" &&
      recordedKeys[0] === "split-run1-part-1"
  );
}

// ---- part-state machine: FAILED / UNKNOWN outcomes ----
// Mirrors the page semantics: a non-SUCCEEDED outcome still wrote the
// event, so a deliberate retry of that part is a NEW attempt (-aN key);
// only SUCCEEDED advances the cursor.
{
  const parts = [5750, 5750];
  const events: { key: string; outcome: string }[] = [];
  const recordRpc = (key: string, outcome: string) => {
    events.push({ key, outcome });
    return `evt-${events.length}`;
  };
  // run 1: part 1 Cash SUCCEEDED, part 2 simulated-failure -> FAILED
  const outcomes = ["SUCCEEDED", "FAILED"];
  const attempts = [1, 1];
  let recorded = 0;
  let stopIndex = -1;
  for (let i = recorded; i < parts.length; i++) {
    const evtId = recordRpc(
      splitIdempotencyKey("s1", i, attempts[i]),
      outcomes[i]
    );
    if (outcomes[i] !== "SUCCEEDED") {
      stopIndex = i;
      break;
    }
    recorded = i + 1;
  }
  check("FAILED run: part 1 recorded", recorded === 1);
  check("FAILED run: stopped at part 2", stopIndex === 1);
  check(
    "FAILED run: part 2's event exists with its stable key",
    events[1].key === "split-s1-part-2" && events[1].outcome === "FAILED"
  );
  // retry the FAILED part -> new attempt key, part 1 untouched
  attempts[1] += 1;
  outcomes[1] = "SUCCEEDED";
  for (let i = stopIndex; i < parts.length; i++) {
    recordRpc(splitIdempotencyKey("s1", i, attempts[i]), outcomes[i]);
    if (outcomes[i] === "SUCCEEDED") recorded = i + 1;
  }
  check("retry of FAILED part used -a2 key", events[2].key === "split-s1-part-2-a2");
  check(
    "retry never re-recorded part 1",
    events.filter((e) => e.key === "split-s1-part-1").length === 1
  );
  check("all parts recorded after retry", recorded === 2);
}

{
  // part 1 FAILED: nothing else is attempted
  const events: string[] = [];
  const outcomes = ["FAILED", "SUCCEEDED"];
  let recorded = 0;
  let stopped = -1;
  for (let i = recorded; i < 2; i++) {
    events.push(splitIdempotencyKey("s2", i, 1));
    if (outcomes[i] !== "SUCCEEDED") {
      stopped = i;
      break;
    }
    recorded = i + 1;
  }
  check("part-1 FAILED: no part succeeded", recorded === 0);
  check("part-1 FAILED: stopped at part 1", stopped === 0);
  check(
    "part-1 FAILED: part 2 never attempted",
    events.length === 1 && events[0] === "split-s2-part-1"
  );
}

{
  // UNKNOWN outcome: event recorded, reconcile SUCCEEDED resumes parts
  const events: { key: string; outcome: string }[] = [];
  const outcomes = ["UNKNOWN", "SUCCEEDED"];
  let recorded = 0;
  let stoppedAt = -1;
  for (let i = recorded; i < 2; i++) {
    events.push({ key: splitIdempotencyKey("s3", i, 1), outcome: outcomes[i] });
    if (outcomes[i] !== "SUCCEEDED") {
      stoppedAt = i;
      break;
    }
    recorded = i + 1;
  }
  check("UNKNOWN run: stopped at part 1 unresolved", stoppedAt === 0);
  // Mark payment succeeded -> reconcile, then resume from index+1
  outcomes[0] = "SUCCEEDED";
  recorded = stoppedAt + 1;
  for (let i = recorded; i < 2; i++) {
    events.push({ key: splitIdempotencyKey("s3", i, 1), outcome: outcomes[i] });
    recorded = i + 1;
  }
  check("reconcile-resume recorded part 2", recorded === 2);
  check(
    "reconcile-resume never re-recorded part 1",
    events.filter((e) => e.key === "split-s3-part-1").length === 1
  );
}

// ---- method -> outcome mapping matches the app's convention ----
check("card succeeds", splitOutcomeForMethod("Credit card") === "SUCCEEDED");
check(
  "simulated timeout -> UNKNOWN",
  splitOutcomeForMethod("Simulated card - timeout") === "UNKNOWN"
);
check(
  "simulated failure -> FAILED",
  splitOutcomeForMethod("Simulated card - failure") === "FAILED"
);

// ---- parse + validation edge cases ----
check("parse '12.34' -> 1234", parseDollarsToCents("12.34") === 1234);
check("parse 'abc' -> null", parseDollarsToCents("abc") === null);
check("parse '1.234' -> null (3 decimals)", parseDollarsToCents("1.234") === null);
const noTotal = validateSplitPlan({
  totalCents: 0,
  count: 2,
  mode: "equal",
  percents: [],
  dollarCents: [],
});
check("zero split total rejected", noTotal.parts === null);

// ---- over-limit split total (C) ----
const overLimit = validateSplitPlan({
  totalCents: 300000,
  count: 2,
  mode: "equal",
  percents: [],
  dollarCents: [],
  maxCents: 259800,
  maxLabel: "the balance due",
});
check("split total over the cap rejected", overLimit.parts === null);
check(
  "over-limit message names the cap and the label",
  overLimit.problem === "The most you can split is $2598.00, the balance due."
);
const atLimit = validateSplitPlan({
  totalCents: 259800,
  count: 2,
  mode: "equal",
  percents: [],
  dollarCents: [],
  maxCents: 259800,
});
check("split total at the cap is valid", atLimit.parts !== null);
const noCap = validateSplitPlan({
  totalCents: 999999,
  count: 2,
  mode: "equal",
  percents: [],
  dollarCents: [],
});
check("no cap passed -> any total allowed", noCap.parts !== null);

// ---- stable plan key (the render-loop fix) ----
// The planner emits onPlan only when this key changes. The bug was
// keying on fresh arrays/objects, so every render looked new.
const keyInput = {
  totalCents: 11500,
  count: 2,
  mode: "dollars" as const,
  partCents: [6000, 5500] as (number | null)[],
  methods: ["Cash", "Credit card"],
  refs: ["", ""],
};
check(
  "plan key identical for identical inputs",
  splitPlanKey(keyInput) === splitPlanKey({ ...keyInput })
);
check(
  "plan key identical for fresh array instances",
  splitPlanKey(keyInput) ===
    splitPlanKey({
      ...keyInput,
      partCents: [...keyInput.partCents],
      methods: [...keyInput.methods],
      refs: [...keyInput.refs],
    })
);
check(
  "plan key differs when a part amount changes",
  splitPlanKey(keyInput) !==
    splitPlanKey({ ...keyInput, partCents: [6000, 5501] })
);
check(
  "plan key differs when a method changes",
  splitPlanKey(keyInput) !==
    splitPlanKey({ ...keyInput, methods: ["Cash", "Check"] })
);
check(
  "plan key differs when a reference changes",
  splitPlanKey(keyInput) !==
    splitPlanKey({ ...keyInput, refs: ["", "ck-42"] })
);
check(
  "plan key differs when the split total changes",
  splitPlanKey(keyInput) !== splitPlanKey({ ...keyInput, totalCents: 5000 })
);
check(
  "plan key differs between invalid and valid (partCents null)",
  splitPlanKey({ ...keyInput, partCents: null }) !== splitPlanKey(keyInput)
);
// NOTE: no react-test-renderer/jsdom is installed, so a real render
// counting onPlan calls could not be added - the extracted key is the
// tested seam.

// ---- source wiring in both entry points ----
const board = readFileSync(
  new URL("../app/board/page.tsx", import.meta.url),
  "utf8"
);
const checkout = readFileSync(
  new URL("../app/journeys/new/page.tsx", import.meta.url),
  "utf8"
);
check(
  "board modal has a Full balance button",
  /Full balance \(\$\{/.test(board)
);
check(
  "board modal hosts the split planner",
  /<SplitPaymentPlanner[\s\S]*?methods=\{PAYMENT_METHOD_OPTIONS\}/.test(board)
);
check(
  "board overpayment guard on the split total",
  /toRecordCents > remainingCents/.test(board)
);
check(
  "board records parts with stable split keys",
  /splitIdempotencyKey\(\s*progress\.splitId,\s*i,\s*progress\.attempts/.test(
    board
  )
);
check(
  "board caps the planner at the balance due",
  /maxTotalCents=\{balanceCents\}/.test(board) &&
    /maxLabel="the balance due"/.test(board)
);
check(
  "board keeps a stopped run inside the modal",
  /setSplitStop\(\{ index: i, kind: "outcome"/.test(board) &&
    /Done - keep recorded parts/.test(board)
);
check(
  "board offers reconcile + retry on the stopped part",
  /reconcileSplitPart\("SUCCEEDED"\)/.test(board) &&
    /Retry part \{splitStop\.index \+ 1\}/.test(board)
);
check(
  "checkout has a Full balance button",
  /Full balance \(\$\{total\.toFixed\(2\)\}\)/.test(checkout)
);
check(
  "checkout hosts the split planner",
  /<SplitPaymentPlanner[\s\S]*?methods=\{PAYMENT_METHODS\}/.test(checkout)
);
check(
  "checkout blocks split overpayment",
  /splitPlan\.totalCents > Math\.round\(total \* 100\)/.test(checkout)
);
check(
  "checkout records parts with stable split keys",
  /splitIdempotencyKey\(splitId, i, tries\[i\]/.test(checkout)
);
check(
  "checkout follow-up date attaches to part 1 only",
  /followUpDueAt: i === 0/.test(checkout)
);
check(
  "checkout caps the planner at the order total",
  /maxTotalCents=\{Math\.round\(total \* 100\)\}/.test(checkout) &&
    /maxLabel="the order total"/.test(checkout)
);
check(
  "checkout names the stopped part and offers retry",
  /Done - keep recorded parts/.test(checkout) &&
    /reconcileSplitPart\("SUCCEEDED"\)/.test(checkout)
);
check(
  "reconcile to SUCCEEDED resumes the split (checkout)",
  /reconcileSplitPart[\s\S]*?recordSplit\(\s*splitRun\.journeyId[\s\S]*?index \+ 1/.test(
    checkout
  )
);
check(
  "required deposit shown in both dialogs",
  /Required deposit/.test(board) && /Required deposit/.test(checkout) &&
    /fetchRequiredDeposit/.test(board) && /fetchRequiredDeposit/.test(checkout)
);

const plannerSrc = readFileSync(
  new URL("../components/SplitPaymentPlanner.tsx", import.meta.url),
  "utf8"
);
check(
  "green parts-total line only when the plan is fully valid",
  /plan && !problem[\s\S]*?matches the amount/.test(plannerSrc)
);
check(
  "problem line shows in amber",
  /text-amber-700[\s\S]*?Choose a payment method for each part/.test(plannerSrc)
);
check(
  "planner passes the cap into validation",
  /maxCents: maxTotalCents/.test(plannerSrc)
);
check(
  "planner emits onPlan keyed on inputs, not object identity",
  /lastPlanKey\.current === planKey|planKey === lastPlanKey\.current/.test(
    plannerSrc
  ) && /\}, \[planKey, onPlan\]\)/.test(plannerSrc)
);
check(
  "board refreshes the journey after each recorded part",
  /recorded: i \+ 1 \};\s*\n\s*setSplitProgress\(progress\);\s*\n[\s\S]*?handleReassigned\(journey\.id\)/.test(
    board
  )
);
check(
  "payment modal body scrolls with a pinned footer",
  /max-h-\[90vh\] flex flex-col overflow-hidden/.test(board) &&
    /overflow-y-auto/.test(board) &&
    /flex shrink-0 gap-2 border-t/.test(board)
);

console.log(
  failures === 0 ? "\nAll checks passed." : `\n${failures} check(s) FAILED.`
);
process.exit(failures === 0 ? 0 : 1);
