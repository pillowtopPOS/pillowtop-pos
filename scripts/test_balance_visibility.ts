// Unit tests for the S1b cleanup slice:
//   fix 1: Record Payment hides when the balance due is $0 or less, on
//     every state — the rail action row now requires !paymentSettled
//     (paid >= total), joining the Financial rail button which already
//     required balance > 0. The summary's next-action picker already
//     excluded a settled payment.
//   fix 2: the route-lock banner and its disabled-menu label use the
//     "booked for <date>" wording built client-side from delivery_date,
//     not the server's older "on a truck" string.
//   fix 3: a route-locked order shows only the route-lock banner — the
//     "Delivered - use Start Exchange" footer message is excluded while
//     routeLocked, and stays for truly delivered orders.
// Pure logic and source assertions only, no database.
// Run: npx tsx scripts/test_balance_visibility.ts
import { readFileSync } from "node:fs";

let failures = 0;
function check(name: string, ok: boolean, detail = "") {
  console.log(`${ok ? "PASS" : "FAIL"} ${name}${detail ? `: ${detail}` : ""}`);
  if (!ok) failures += 1;
}

const workspace = readFileSync(
  new URL("../components/journeys/JourneyWorkspace.tsx", import.meta.url),
  "utf8"
);

// ---- fix 1: Record Payment requires an unpaid balance ----
check(
  "rail action row hides payment when settled",
  /t\.event !== "payment_completed" \|\|[\s\S]*paymentAllowed && !paymentSettled && !routeLocked/.test(
    workspace
  )
);
check(
  "Financial rail button still requires balance > 0",
  /balance !== null &&\s*balance > 0 &&\s*!routeLocked &&[\s\S]*payment_completed/.test(
    workspace
  )
);
check(
  "paymentSettled means paid >= total",
  /paid >= effectiveTotal/.test(workspace)
);

// ---- fix 2: banner wording built client-side ----
check(
  "routeLockText built from delivery_date",
  /const routeLockText = routeLock\?\.delivery_date/.test(workspace)
);
check(
  "new wording is 'booked for'",
  /This order is booked for/.test(workspace)
);
check(
  "old wording 'on a truck' is gone",
  !/on a truck/.test(workspace)
);
check(
  "banner renders routeLockText",
  /\{routeLockText\}/.test(workspace)
);
check(
  "banner still links to the day page",
  /\/delivery\/day\?date=/.test(workspace)
);

// ---- fix 3: locked orders show only the banner ----
check(
  "lines footer excludes routeLocked",
  /orderLocked && !routeLocked && lineItems\.length > 0/.test(workspace)
);
check(
  "delivered Start Exchange text still present",
  /use Start Exchange to change items/.test(workspace)
);
check(
  "route lock still folds into orderLocked (inputs disabled)",
  /const orderLocked =[\s\S]*routeLocked \|\|/.test(workspace)
);

console.log(
  failures === 0 ? "\nAll checks passed." : `\n${failures} check(s) FAILED.`
);
process.exit(failures === 0 ? 0 : 1);
