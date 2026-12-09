// Unit tests for the Edit-order line fulfillment decisions:
//   * the add-items control defaults to the order's type and writes an
//     override only when the choice differs (New Order contract);
//   * who may change a line's fulfillment, by role and by whether a
//     delivery stop is already booked;
//   * the plain-text effective fulfillment shown for every line.
// Pure logic only, no database. Run: npx tsx scripts/test_edit_line_fulfillment.ts
import {
  effectiveLineFulfillment,
  lineItemFulfillmentPayload,
  lineFulfillmentText,
  hasActiveDeliveryStop,
  canEditLineFulfillment,
} from "../lib/journeys/fulfillment";

let failures = 0;
function check(name: string, ok: boolean, detail = "") {
  console.log(`${ok ? "PASS" : "FAIL"} ${name}${detail ? `: ${detail}` : ""}`);
  if (!ok) failures += 1;
}

// ---- add-items control default ----
// null choice = "follow the order"; the control displays the effective.
check("control defaults to a delivery order's type",
  effectiveLineFulfillment(null, "delivery") === "delivery");
check("control defaults to a pickup order's type",
  effectiveLineFulfillment(null, "pickup") === "pickup");

// ---- override written on add ----
const sameDelivery = lineItemFulfillmentPayload({
  explicitChoice: "delivery",
  pickupLocationId: null,
  orderFulfillment: "delivery",
});
check("delivery on a delivery order writes no override",
  sameDelivery.fulfillmentTypeOverride === null &&
    sameDelivery.pickupLocationId === null);

const samePickup = lineItemFulfillmentPayload({
  explicitChoice: "pickup",
  pickupLocationId: null,
  orderFulfillment: "pickup",
});
check("pickup on a pickup order writes no override",
  samePickup.fulfillmentTypeOverride === null &&
    samePickup.pickupLocationId === null);

const pickupOnDelivery = lineItemFulfillmentPayload({
  explicitChoice: "pickup",
  pickupLocationId: null,
  orderFulfillment: "delivery",
});
check("pickup on a delivery order writes explicit pickup, no location",
  pickupOnDelivery.fulfillmentTypeOverride === "pickup" &&
    pickupOnDelivery.pickupLocationId === null);

const deliveryOnPickup = lineItemFulfillmentPayload({
  explicitChoice: "delivery",
  pickupLocationId: null,
  orderFulfillment: "pickup",
});
check("delivery on a pickup order writes explicit delivery",
  deliveryOnPickup.fulfillmentTypeOverride === "delivery" &&
    deliveryOnPickup.pickupLocationId === null);

const pickupWithLocation = lineItemFulfillmentPayload({
  explicitChoice: "pickup",
  pickupLocationId: "store-1",
  orderFulfillment: "delivery",
});
check("pickup with a location carries both fields",
  pickupWithLocation.fulfillmentTypeOverride === "pickup" &&
    pickupWithLocation.pickupLocationId === "store-1");

// ---- who may edit a line's fulfillment ----
check("sales may edit before any stop",
  canEditLineFulfillment({
    exchangeFlagged: false, canReassign: false, hasActiveStop: false,
  }) === true);
check("sales is locked once a stop exists",
  canEditLineFulfillment({
    exchangeFlagged: false, canReassign: false, hasActiveStop: true,
  }) === false);
check("manager may edit even with a stop",
  canEditLineFulfillment({
    exchangeFlagged: false, canReassign: true, hasActiveStop: true,
  }) === true);
check("exchange-flagged line is read-only for a manager",
  canEditLineFulfillment({
    exchangeFlagged: true, canReassign: true, hasActiveStop: false,
  }) === false);
check("exchange-flagged line is read-only for sales",
  canEditLineFulfillment({
    exchangeFlagged: true, canReassign: false, hasActiveStop: false,
  }) === false);

// ---- active stop proxy ----
check("Scheduled means a BOOKED stop",
  hasActiveDeliveryStop({ current_state: "Scheduled" }) === true);
check("Sold has no active stop",
  hasActiveDeliveryStop({ current_state: "Sold" }) === false);
check("Ready to Schedule has no active stop",
  hasActiveDeliveryStop({ current_state: "Ready to Schedule" }) === false);

// ---- plain-text effective fulfillment ----
const name = (id: string) => (id === "store-1" ? "Bannock" : null);
check("delivery line reads Delivery",
  lineFulfillmentText({
    fulfillmentTypeOverride: null,
    orderFulfillment: "delivery",
    storeName: name,
  }) === "Delivery");
check("pickup line without a location reads Pickup",
  lineFulfillmentText({
    fulfillmentTypeOverride: "pickup",
    pickupLocationId: null,
    orderFulfillment: "delivery",
    storeName: name,
  }) === "Pickup");
check("pickup line names its location",
  lineFulfillmentText({
    fulfillmentTypeOverride: "pickup",
    pickupLocationId: "store-1",
    orderFulfillment: "delivery",
    storeName: name,
  }) === "Pickup at Bannock");
check("pickup line with an unknown location falls back to Pickup",
  lineFulfillmentText({
    fulfillmentTypeOverride: "pickup",
    pickupLocationId: "store-9",
    orderFulfillment: "delivery",
    storeName: name,
  }) === "Pickup");
check("inherited pickup on a pickup order reads Pickup",
  lineFulfillmentText({
    fulfillmentTypeOverride: null,
    orderFulfillment: "pickup",
    storeName: name,
  }) === "Pickup");

if (failures > 0) {
  console.log(`\n${failures} check(s) failed`);
  process.exit(1);
}
console.log("\nAll checks passed");
