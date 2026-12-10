// Unit tests for the m204 truck-lock client wiring:
//   * fetchJourneyRouteLock calls journey_delivery_lock_status and
//     reports not-locked when the read fails (the server still
//     enforces; a hidden banner must never look like an unlock);
//   * JourneyWorkspace folds the route lock into orderLocked, hides
//     Record Payment / Record refund / Cancel Journey while locked,
//     and renders the banner with a link to the Delivery page.
// Pure logic and source assertions only, no database.
// Run: npx tsx scripts/test_truck_lock.ts
import { readFileSync } from "node:fs";
import { STATE_TRANSITIONS } from "../lib/journeys/state";

let failures = 0;
function check(name: string, ok: boolean, detail = "") {
  console.log(`${ok ? "PASS" : "FAIL"} ${name}${detail ? `: ${detail}` : ""}`);
  if (!ok) failures += 1;
}

const workspace = readFileSync(
  new URL("../components/journeys/JourneyWorkspace.tsx", import.meta.url),
  "utf8"
);
const queries = readFileSync(
  new URL("../lib/journeys/queries.ts", import.meta.url),
  "utf8"
);

// ---- the query helper exists and fails safe ----
check(
  "fetchJourneyRouteLock exported from queries.ts",
  /export async function fetchJourneyRouteLock\(/.test(queries)
);
check(
  "calls journey_delivery_lock_status",
  queries.includes('rpc("journey_delivery_lock_status"')
);
check(
  "failed read reports locked: false (server still enforces)",
  /locked:\s*false/.test(queries)
);
check(
  "lock type carries the banner message",
  /message:\s*string \| null/.test(queries)
);

// ---- the workspace mirrors the server lock ----
check(
  "orderLocked includes routeLocked",
  /const orderLocked =[\s\S]*routeLocked/.test(workspace)
);
check(
  "payment transition gated by routeLocked",
  /t\.event !== "payment_completed" \|\|[\s\S]*!routeLocked/.test(workspace)
);
check(
  "Financial rail Record Payment gated",
  /balance > 0 &&[\s\S]*!routeLocked[\s\S]*payment_completed/.test(workspace)
);
check(
  "canRecordRefund pass-through gated",
  /canRecordRefund=\{canRecordRefund && !routeLocked\}/.test(workspace)
);
check(
  "credit refund block gated",
  /canRecordRefund &&\s*!routeLocked &&\s*creditCents > 0/.test(workspace)
);
check(
  "Cancel Journey gated while locked",
  /routeLocked[\s\S]*Cancel this from the exchange/.test(workspace) &&
    /routeLocked\s*\?\s*\[/.test(workspace)
);
check(
  "lock banner links to the Delivery page for the date",
  /routeLocked && \([\s\S]*\/delivery\/day\?date=/.test(workspace)
);
check(
  "banner renders the server message text",
  /routeLock\?\.message/.test(workspace)
);

// ---- the lock read refetches when the panel refreshes ----
check(
  "routeLock fetched per journey and refresh",
  /fetchJourneyRouteLock\(journey\.id\)/.test(workspace) &&
    /\[journey\.id, activityRefreshKey\]/.test(workspace)
);

// ---- Mark delivered must stay available while locked ----
const scheduled = STATE_TRANSITIONS["Scheduled"];
check(
  "Mark delivered still offered on Scheduled",
  !!scheduled.find((t) => t.event === "delivery_completed")
);
check(
  "Scheduled still offers Record Payment (open-day collecting)",
  !!scheduled.find((t) => t.event === "payment_completed")
);

console.log(
  failures === 0 ? "\nAll checks passed." : `\n${failures} check(s) FAILED.`
);
process.exit(failures === 0 ? 0 : 1);
