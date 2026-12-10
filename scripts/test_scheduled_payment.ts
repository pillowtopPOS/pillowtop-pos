// Unit tests for the m203 Scheduled-order payment transition:
//   * Scheduled offers Record Payment (payment_completed) alongside
//     Mark delivered, and the payment transition targets Scheduled
//     itself so choosing it never implies a client-side state change;
//   * the payment transition carries the same required fields as the
//     Quoted one (amount + payment method), so the existing payment
//     modal, overpayment and deposit logic all apply unchanged;
//   * the Financial rail's balance-button lookup
//     (transitions.find(t => t.event === "payment_completed")) and the
//     rail-action exclusion (paymentSettled) behave as the workspace
//     expects.
// Pure logic only, no database. Run: npx tsx scripts/test_scheduled_payment.ts
import {
  STATE_TRANSITIONS,
  getTransitionForEvent,
  getValidNextStates,
  transitionAppliesToFulfillment,
  PAYMENT_METHOD_OPTIONS,
} from "../lib/journeys/state";

let failures = 0;
function check(name: string, ok: boolean, detail = "") {
  console.log(`${ok ? "PASS" : "FAIL"} ${name}${detail ? `: ${detail}` : ""}`);
  if (!ok) failures += 1;
}

const scheduled = STATE_TRANSITIONS["Scheduled"];
const scheduledPayment = scheduled.find((t) => t.event === "payment_completed");
const scheduledDeliver = scheduled.find((t) => t.event === "delivery_completed");

// ---- the transition exists and keeps the order Scheduled ----
check("Scheduled offers a payment_completed transition", !!scheduledPayment);
check(
  "payment target is Scheduled (no state change)",
  scheduledPayment?.to === "Scheduled"
);
check(
  "payment label is Record Payment",
  scheduledPayment?.label === "Record Payment"
);
check("Mark delivered is still offered", !!scheduledDeliver);
check(
  "Mark delivered still targets Sleep Trial",
  scheduledDeliver?.to === "Sleep Trial"
);
check(
  "Mark delivered stays delivery-only",
  scheduledDeliver?.fulfillment === "delivery"
);

// ---- the modal gets the fields it expects ----
const fields = scheduledPayment?.requiredFields ?? [];
check(
  "payment requires an amount",
  fields.some((f) => f.name === "amount" && f.type === "number")
);
check(
  "payment requires a method with the shared options",
  fields.some(
    (f) =>
      f.name === "payment_method" &&
      f.type === "select" &&
      f.options === PAYMENT_METHOD_OPTIONS
  )
);

// ---- lookups used by the workspace and board ----
check(
  "getTransitionForEvent finds the payment from Scheduled",
  getTransitionForEvent("Scheduled", "payment_completed") === scheduledPayment
);
check(
  "Scheduled still self-lists as a next state via payment only",
  getValidNextStates("Scheduled").filter((s) => s === "Scheduled").length === 1
);

// ---- payment applies to every fulfillment type (no gate) ----
check(
  "payment transition applies to a delivery order",
  transitionAppliesToFulfillment(scheduledPayment!, "delivery")
);
check(
  "payment transition applies to a pickup order",
  transitionAppliesToFulfillment(scheduledPayment!, "pickup")
);

// ---- the workspace's settled-balance exclusion still works ----
// nextActionTransition skips a payment transition once paid >= due;
// Mark delivered must then be the remaining action.
const nextAction = (settled: boolean) =>
  scheduled.find((t) => !(t.event === "payment_completed" && settled));
check(
  "balance due => Record Payment is the next action",
  nextAction(false) === scheduledPayment
);
check(
  "paid in full => Mark delivered is the next action",
  nextAction(true) === scheduledDeliver
);

// ---- regression: Quoted's payment transition unchanged ----
const quotedPayment = STATE_TRANSITIONS["Quoted"].find(
  (t) => t.event === "payment_completed"
);
check("Quoted still offers payment_completed", !!quotedPayment);
check("Quoted payment still targets Sold", quotedPayment?.to === "Sold");

// ---- no other state gained a payment transition ----
const statesWithPayment = Object.entries(STATE_TRANSITIONS)
  .filter(([, list]) => list.some((t) => t.event === "payment_completed"))
  .map(([state]) => state)
  .sort();
check(
  "only Quoted and Scheduled can record a payment",
  statesWithPayment.join(",") === "Quoted,Scheduled",
  statesWithPayment.join(",")
);

if (failures > 0) {
  console.log(`\n${failures} check(s) failed`);
  process.exit(1);
}
console.log("\nAll checks passed");
