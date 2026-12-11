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
  /splitIdempotencyKey\(progress\.splitId, i\)/.test(board)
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
  /splitIdempotencyKey\(splitId, i\)/.test(checkout)
);
check(
  "checkout follow-up date attaches to part 1 only",
  /followUpDueAt: i === 0/.test(checkout)
);

console.log(
  failures === 0 ? "\nAll checks passed." : `\n${failures} check(s) FAILED.`
);
process.exit(failures === 0 ? 0 : 1);
