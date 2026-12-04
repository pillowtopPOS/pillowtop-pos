// In-process checks for the ready-to-schedule pop-up decision logic
// in lib/delivery/readyAlert. Run: npx tsx scripts/test_ready_alert.ts
//
// Covers: show/hidden decisions (new id mid-snooze pops, snooze expiry
// pops, same ids stay quiet, ineligible and empty states hidden),
// storage key shape, the memory fallback when localStorage throws,
// minute grouping with no PO label, PO-labeled groups, the waiting
// tag threshold, and the title copy.

import {
  decideReadyAlert,
  groupReadyItems,
  readyAlertStorageKey,
  readyAlertSupport,
  readyAlertTitle,
  readReadyAlertSuppression,
  waitingDaysTag,
  writeReadyAlertSuppression,
  type ReadyAlertItem,
  type ReadyAlertState,
  type ReadyAlertSuppression,
} from "../lib/delivery/readyAlert";
import {
  CALLBACK_PRESETS,
  CONTACT_OUTCOMES,
  CONTACT_OUTCOME_LABELS,
  callbackPresetDate,
  holdTagOutcome,
  holdUntilDayLabel,
  pastOutcomePhrase,
  readyHoldTag,
} from "../lib/delivery/contacts";

let failures = 0;
function check(name: string, ok: boolean, detail = "") {
  console.log(`${ok ? "PASS" : "FAIL"} ${name}${detail ? `: ${detail}` : ""}`);
  if (!ok) failures += 1;
}

function item(id: string, over: Partial<ReadyAlertItem> = {}): ReadyAlertItem {
  return {
    journey_id: id,
    journey_number: "SJ-MS001",
    customer_name: "Test Customer",
    ready_since: "2026-12-02T10:00:00Z",
    waiting_days: 0,
    po_number: null,
    ...over,
  };
}

function state(
  ids: string[],
  over: Partial<ReadyAlertState> = {}
): ReadyAlertState {
  return {
    eligible: true,
    store_id: "store-1",
    store_name: "Main Street",
    count: ids.length,
    items: ids.map((id) => item(id)),
    ...over,
  };
}

const now = 1_700_000_000_000;

// ---- visibility gate ----
check("no state is hidden", decideReadyAlert(null, now, null) === "hidden");
check(
  "ineligible is hidden",
  decideReadyAlert(state(["j1"], { eligible: false }), now, null) === "hidden"
);
check(
  "zero count is hidden",
  decideReadyAlert(state(["j1"], { count: 0 }), now, null) === "hidden"
);
check(
  "empty items with count is hidden",
  decideReadyAlert(state([], { count: 3 }), now, null) === "hidden"
);
check("fresh state shows", decideReadyAlert(state(["j1"]), now, null) === "show");

// ---- snooze rules ----
const snooze: ReadyAlertSuppression = { until: now + 15 * 60_000, ids: ["j1"] };
check(
  "same ids inside the snooze stay quiet",
  decideReadyAlert(state(["j1"]), now, snooze) === "hidden"
);
check(
  "a new id mid-snooze pops immediately",
  decideReadyAlert(state(["j1", "j2"]), now, snooze) === "show"
);
check(
  "snooze expiry pops on the same ids",
  decideReadyAlert(state(["j1"]), now + 16 * 60_000, snooze) === "show"
);
check(
  "a removed id mid-snooze stays quiet",
  decideReadyAlert(state(["j2"]), now, { until: now + 1000, ids: ["j1", "j2"] }) ===
    "hidden"
);
check(
  "expired snooze with empty stored ids still needs a pop",
  decideReadyAlert(state(["j1"]), now + 1, { until: now, ids: [] }) === "show"
);

// ---- storage key + round trip through the memory fallback ----
check(
  "storage key is user and store scoped",
  readyAlertStorageKey("u1", "s1") === "ready-alert:u1:s1" &&
    readyAlertStorageKey("u1", null) === "ready-alert:u1:none"
);
writeReadyAlertSuppression("ready-alert:test:s1", { until: 123, ids: ["a", "b"] });
const roundTrip = readReadyAlertSuppression("ready-alert:test:s1");
check(
  "suppression round-trips (localStorage or memory fallback)",
  roundTrip?.until === 123 && roundTrip.ids.length === 2
);

// ---- grouping: minute clusters without PO, PO label when present ----
const g1 = groupReadyItems([
  item("a", { ready_since: "2026-12-02T10:00:30Z" }),
  item("b", { ready_since: "2026-12-02T10:00:55Z" }),
  item("c", { ready_since: "2026-12-02T10:05:10Z" }),
]);
check(
  "items in the same ready minute group together, no PO label",
  g1.length === 2 &&
    g1[0].items.length === 2 &&
    g1[0].poNumber === null &&
    g1[1].items.length === 1
);
const g2 = groupReadyItems([
  item("a", { po_number: "PO-000123" }),
  item("b", { po_number: "PO-000123" }),
  item("c", { po_number: "PO-000456" }),
]);
check(
  "same PO groups under one labeled group",
  g2.length === 2 &&
    g2[0].poNumber === "PO-000123" &&
    g2[0].items.length === 2 &&
    g2[1].poNumber === "PO-000456"
);
check(
  "items with no ready_since land in one unknown group",
  groupReadyItems([
    item("a", { ready_since: null }),
    item("b", { ready_since: "not a date" }),
  ]).length === 1
);

// ---- copy ----
check(
  "waiting tag is null under 2 days, amber wording at 2+",
  waitingDaysTag(null) === null &&
    waitingDaysTag(1) === null &&
    waitingDaysTag(2) === "Waiting 2 days" &&
    waitingDaysTag(7) === "Waiting 7 days"
);
check(
  "title singular and plural",
  readyAlertTitle(1) === "1 order is ready to schedule" &&
    readyAlertTitle(4) === "4 orders are ready to schedule"
);
check(
  "support line names the store",
  readyAlertSupport("Main Street") === "From Main Street." &&
    readyAlertSupport(null) === "From your store."
);

// ---- m200: callback presets + hold tag + hold_cleared display ----
check(
  "callback presets land on the right dates",
  callbackPresetDate(3, "2026-12-02") === "2026-12-05" &&
    callbackPresetDate(7, "2026-12-02") === "2026-12-09" &&
    callbackPresetDate(14, "2026-12-02") === "2026-12-16" &&
    callbackPresetDate(30, "2026-12-02") === "2027-01-01" &&
    callbackPresetDate(3, "2026-12-30") === "2027-01-02"
);
check(
  "callback preset labels are the four quick picks",
  CALLBACK_PRESETS.map((p) => p.days).join(",") === "3,7,14,30" &&
    CALLBACK_PRESETS.map((p) => p.label).join(",") ===
      "In 3 days,In 1 week,In 2 weeks,In 30 days"
);
check(
  "will-call-back outcomes read as a hold tag",
  readyHoldTag("not_ready", "Dec 18") ===
    "On hold until Dec 18, customer will call" &&
    readyHoldTag("will_call_back", "Dec 18") ===
      "On hold until Dec 18, customer will call" &&
    readyHoldTag("not_ready", "") === "On hold, customer will call"
);
check(
  "other outcomes keep the reached-out tag",
  readyHoldTag("voicemail", "Dec 18") === "Reached out, check back Dec 18" &&
    readyHoldTag("no_answer", "") === "Reached out" &&
    readyHoldTag(null, "Dec 18") === "Reached out, check back Dec 18"
);
check(
  "hold_cleared displays as bookkeeping, not a call outcome",
  CONTACT_OUTCOME_LABELS["hold_cleared"] === "Hold cleared" &&
    pastOutcomePhrase("hold_cleared") === "cleared the will-call-back hold" &&
    !CONTACT_OUTCOMES.some((o) => (o.value as string) === "hold_cleared")
);
check(
  "not_ready label matches the will-call-back wording",
  CONTACT_OUTCOMES.find((o) => o.value === "not_ready")?.label ===
    "Customer not ready, will call us back"
);
check(
  "holdTagOutcome prefers the order hold over the customer-key contact",
  holdTagOutcome(true, "voicemail") === "not_ready" &&
    holdTagOutcome(false, "voicemail") === "voicemail" &&
    holdTagOutcome(undefined, null) === null &&
    readyHoldTag(holdTagOutcome(true, "voicemail"), "Dec 18") ===
      "On hold until Dec 18, customer will call"
);

// ---- hold pill day label: weekday within 6 days, weekday + month/day
// beyond. Denver midnight instants (MDT = UTC-6 in June, MST = UTC-7
// in winter), counted in the company timezone, never the browser's.
const DENVER = "America/Denver";
check(
  "hold label today is the weekday only",
  holdUntilDayLabel("2025-06-10T06:00:00Z", DENVER, "2025-06-10") === "Tue"
);
check(
  "hold label tomorrow is the weekday only",
  holdUntilDayLabel("2025-06-11T06:00:00Z", DENVER, "2025-06-10") === "Wed"
);
check(
  "hold label 6 days out is still the weekday only",
  holdUntilDayLabel("2025-06-16T06:00:00Z", DENVER, "2025-06-10") === "Mon"
);
check(
  "hold label 7 days out adds the month and day",
  holdUntilDayLabel("2025-06-17T06:00:00Z", DENVER, "2025-06-10") ===
    "Tue Jun 17"
);
check(
  "hold label crossing a month",
  holdUntilDayLabel("2025-07-05T06:00:00Z", DENVER, "2025-06-28") ===
    "Sat Jul 5"
);
check(
  "hold label crossing a year",
  holdUntilDayLabel("2026-01-05T07:00:00Z", DENVER, "2025-12-29") ===
    "Mon Jan 5"
);
check(
  "hold label counts in the company zone, not UTC",
  // 11:30 PM UTC is still the 10th in Denver but the 11th in UTC:
  // the Denver count sees today, a UTC count would see tomorrow.
  holdUntilDayLabel("2025-06-10T23:30:00Z", DENVER, "2025-06-10") === "Tue"
);

console.log(failures === 0 ? "ALL PASS" : `${failures} FAILURES`);
process.exit(failures === 0 ? 0 : 1);
