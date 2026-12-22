// Unit tests for the two P2 pure helpers:
//   shouldReuseBoardEvals (lib/sleepTrial/boardEvals.ts) — the
//     order panel's once-per-mount reuse of the Board's trial evals.
//   eventContentSignal (lib/journeys/taxTotals.ts) — the signature
//     that keys JourneyWorkspace event consumers so in-place edits
//     (outcome flips, event_data patches) refire them.
// Run: node scripts/test_panel_signals.ts
import {
  BOARD_EVALS_REUSE_MS,
  shouldReuseBoardEvals,
} from "../lib/sleepTrial/boardEvals.ts";
import { eventContentSignal } from "../lib/journeys/taxTotals.ts";
import type { SleepTrialEvaluation } from "../lib/journeys/sleepTrial.ts";

let failures = 0;
function check(name: string, actual: unknown, expected: unknown) {
  const ok = JSON.stringify(actual) === JSON.stringify(expected);
  if (!ok) failures++;
  console.log(
    `${ok ? "PASS" : "FAIL"} ${name}${ok ? "" : ` — got ${JSON.stringify(actual)}, want ${JSON.stringify(expected)}`}`
  );
}

const NOW = 1_000_000;
const FRESH_AT = NOW - 10_000; // 10 s old
const STALE_AT = NOW - BOARD_EVALS_REUSE_MS - 1; // just over 60 s
const EVALS = [{}] as SleepTrialEvaluation[];

// --- shouldReuseBoardEvals ---
check(
  "fresh covered evals reuse",
  shouldReuseBoardEvals(EVALS, FRESH_AT, NOW, false),
  true
);
check(
  "fresh covered EMPTY list still reuses (map covered it)",
  shouldReuseBoardEvals([], FRESH_AT, NOW, false),
  true
);
check(
  "stale evals (>60s) do not reuse",
  shouldReuseBoardEvals(EVALS, STALE_AT, NOW, false),
  false
);
check(
  "undefined evals do not reuse",
  shouldReuseBoardEvals(undefined, FRESH_AT, NOW, false),
  false
);
check(
  "undefined timestamp does not reuse",
  shouldReuseBoardEvals(EVALS, undefined, NOW, false),
  false
);
check(
  "already consumed does not reuse",
  shouldReuseBoardEvals(EVALS, FRESH_AT, NOW, true),
  false
);
check(
  "boundary: exactly 60s does not reuse",
  shouldReuseBoardEvals(EVALS, NOW - BOARD_EVALS_REUSE_MS, NOW, false),
  false
);

// --- eventContentSignal ---
const e1 = { id: "e1", outcome: "UNKNOWN", event_data: null };
const e2 = {
  id: "e2",
  outcome: "SUCCEEDED",
  event_data: { refunds_payment_id: "p1", amount_cents: 5000 },
};
const base = [e1, e2];

check(
  "same events give same string",
  eventContentSignal(base) === eventContentSignal([e1, e2]),
  true
);
check(
  "same content in a NEW array gives same string (identity ignored)",
  eventContentSignal(base) ===
    eventContentSignal([{ ...e1 }, { ...e2, event_data: { ...e2.event_data } }]),
  true
);
check(
  "outcome flip changes the string",
  eventContentSignal(base) !==
    eventContentSignal([{ ...e1, outcome: "VOIDED" }, e2]),
  true
);
check(
  "event_data patch changes the string",
  eventContentSignal(base) !==
    eventContentSignal([
      e1,
      { ...e2, event_data: { ...e2.event_data, amount_cents: 4000 } },
    ]),
  true
);
check(
  "new event changes the string",
  eventContentSignal(base) !==
    eventContentSignal([...base, { id: "e3", outcome: null, event_data: null }]),
  true
);
check(
  "removed event changes the string",
  eventContentSignal(base) !== eventContentSignal([e1]),
  true
);
check(
  "empty list gives a stable string",
  eventContentSignal([]) === eventContentSignal([]),
  true
);

console.log(failures === 0 ? "\nAll tests passed." : `\n${failures} FAILURES`);
process.exit(failures === 0 ? 0 : 1);
