// S2c live-testing fixes: unit tests for the new pure helpers
// (groupFullyOut, groupCompletedOn, deliveryRailMode in
// fulfillmentGroups.ts; isReadyAlertHiddenPath, shouldShowReadyPopup in
// readyAlert.ts) plus source checks that the rail-after-delivery UI, the
// ready-popup suppression and migration 209 are wired correctly.
// Pure logic only, no database. Run: npx tsx scripts/test_s2c.ts
import { readFileSync } from "node:fs";
import {
  deliveryRailMode,
  groupCompletedOn,
  groupFullyOut,
} from "../lib/journeys/fulfillmentGroups";
import {
  isReadyAlertHiddenPath,
  shouldShowReadyPopup,
} from "../lib/delivery/readyAlert";

let failures = 0;
function check(name: string, ok: boolean, detail = "") {
  console.log(`${ok ? "PASS" : "FAIL"} ${name}${detail ? `: ${detail}` : ""}`);
  if (!ok) failures += 1;
}

// ---------- groupFullyOut -----------------------------------------------
check(
  "groupFullyOut: a zero-unit group is never 'out'",
  !groupFullyOut({ unitsTotal: 0, unitsOut: 0 })
);
check(
  "groupFullyOut: partial handover is not out",
  !groupFullyOut({ unitsTotal: 3, unitsOut: 2 })
);
check(
  "groupFullyOut: fully handed over",
  groupFullyOut({ unitsTotal: 2, unitsOut: 2 }) &&
    groupFullyOut({ unitsTotal: 1, unitsOut: 3 })
);

// ---------- groupCompletedOn --------------------------------------------
const ffs = [
  { method: "delivery" as const, completed_on: "2026-05-02" },
  { method: "pickup" as const, completed_on: "2026-05-01" },
  { method: "delivery" as const, completed_on: "2026-04-28" },
];
check(
  "groupCompletedOn: newest first wins per method",
  groupCompletedOn(ffs, "delivery") === "2026-05-02" &&
    groupCompletedOn(ffs, "pickup") === "2026-05-01" &&
    groupCompletedOn(undefined, "delivery") === null &&
    groupCompletedOn([], "pickup") === null
);

// ---------- deliveryRailMode ---------------------------------------------
check(
  "rail mode: fully out beats every button state",
  deliveryRailMode({
    currentState: "Scheduled",
    deliveryUnitsTotal: 2,
    deliveryUnitsOut: 2,
    hasBookedStop: true,
  }) === "delivered" &&
    deliveryRailMode({
      currentState: "Scheduled",
      deliveryUnitsTotal: 2,
      deliveryUnitsOut: 2,
      hasBookedStop: false,
    }) === "delivered" &&
    deliveryRailMode({
      currentState: "Ready to Schedule",
      deliveryUnitsTotal: 1,
      deliveryUnitsOut: 1,
      hasBookedStop: false,
    }) === "delivered"
);
check(
  "rail mode: lineless (zero-unit) orders keep the old states",
  deliveryRailMode({
    currentState: "Scheduled",
    deliveryUnitsTotal: 0,
    deliveryUnitsOut: 0,
    hasBookedStop: true,
  }) === "stop" &&
    deliveryRailMode({
      currentState: "Scheduled",
      deliveryUnitsTotal: 0,
      deliveryUnitsOut: 0,
      hasBookedStop: false,
    }) === "unbooked" &&
    deliveryRailMode({
      currentState: "Ready to Schedule",
      deliveryUnitsTotal: 0,
      deliveryUnitsOut: 0,
      hasBookedStop: false,
    }) === "book"
);
check(
  "rail mode: partial out keeps booking/stop states",
  deliveryRailMode({
    currentState: "Scheduled",
    deliveryUnitsTotal: 3,
    deliveryUnitsOut: 1,
    hasBookedStop: true,
  }) === "stop" &&
    deliveryRailMode({
      currentState: "Scheduled",
      deliveryUnitsTotal: 3,
      deliveryUnitsOut: 1,
      hasBookedStop: false,
    }) === "unbooked" &&
    deliveryRailMode({
      currentState: "Ready to Schedule",
      deliveryUnitsTotal: 3,
      deliveryUnitsOut: 2,
      hasBookedStop: true,
    }) === "book"
);
check(
  "rail mode: other states hide",
  deliveryRailMode({
    currentState: "Completed",
    deliveryUnitsTotal: 0,
    deliveryUnitsOut: 0,
    hasBookedStop: false,
  }) === "hidden" &&
    deliveryRailMode({
      currentState: "Waiting for Inventory",
      deliveryUnitsTotal: 2,
      deliveryUnitsOut: 0,
      hasBookedStop: false,
    }) === "hidden"
);

// ---------- ready-popup pure helpers -------------------------------------
check(
  "hidden path: new order wizard and subpaths",
  isReadyAlertHiddenPath("/journeys/new") &&
    isReadyAlertHiddenPath("/journeys/new/confirm")
);
check(
  "hidden path: auth, store-select, print, calls",
  isReadyAlertHiddenPath("/") &&
    isReadyAlertHiddenPath("/login") &&
    isReadyAlertHiddenPath("/logout") &&
    isReadyAlertHiddenPath("/store-select") &&
    isReadyAlertHiddenPath("/journeys/abc/print") &&
    isReadyAlertHiddenPath("/delivery/calls") &&
    isReadyAlertHiddenPath("/delivery/calls/2026-05-01") &&
    isReadyAlertHiddenPath(null) &&
    isReadyAlertHiddenPath(undefined)
);
check(
  "visible path: board, my-work, delivery pages keep the nag",
  !isReadyAlertHiddenPath("/board") &&
    !isReadyAlertHiddenPath("/my-work") &&
    !isReadyAlertHiddenPath("/delivery") &&
    !isReadyAlertHiddenPath("/delivery/day") &&
    !isReadyAlertHiddenPath("/journeys/abc")
);
check(
  "shouldShowReadyPopup: decision 'show' on a free screen opens",
  shouldShowReadyPopup({
    pathname: "/board",
    anotherDialogOpen: false,
    typingActive: false,
    decision: "show",
  })
);
check(
  "shouldShowReadyPopup: hidden decision never opens",
  !shouldShowReadyPopup({
    pathname: "/board",
    anotherDialogOpen: false,
    typingActive: false,
    decision: "hidden",
  })
);
check(
  "shouldShowReadyPopup: wizard blocks even a 'show' decision",
  !shouldShowReadyPopup({
    pathname: "/journeys/new",
    anotherDialogOpen: false,
    typingActive: false,
    decision: "show",
  })
);
check(
  "shouldShowReadyPopup: an open dialog defers without touching the snooze",
  !shouldShowReadyPopup({
    pathname: "/board",
    anotherDialogOpen: true,
    typingActive: false,
    decision: "show",
  }) &&
    !shouldShowReadyPopup({
      pathname: "/my-work",
      anotherDialogOpen: false,
      typingActive: true,
      decision: "show",
    })
);

// ---------- Fix A source checks ------------------------------------------
const deliveryCard = readFileSync(
  "components/delivery/JourneyDelivery.tsx",
  "utf8"
);
check(
  "rail card takes the group's unit counts and delivered date",
  deliveryCard.includes("deliveryUnitsTotal") &&
    deliveryCard.includes("deliveryUnitsOut") &&
    deliveryCard.includes("deliveredOn") &&
    deliveryCard.includes("deliveryRailMode")
);
check(
  "rail card renders a static 'Delivered <date>' line when fully out",
  deliveryCard.includes('railMode === "delivered"') &&
    deliveryCard.includes('data-testid="delivery-done"') &&
    /Delivered\{deliveredOn/.test(deliveryCard)
);
check(
  "delivered branch precedes the load/error fallback (no RPC needed)",
  deliveryCard.indexOf('railMode === "delivered"') <
    deliveryCard.indexOf("!delivery ? (")
);
check(
  "no action buttons survive in delivered mode (gates use railMode)",
  deliveryCard.includes('railMode === "stop"') &&
    deliveryCard.includes('railMode === "unbooked"') &&
    deliveryCard.includes('railMode === "book"') &&
    deliveryCard.includes("showLogButton={railMode === \"book\"}")
);
check(
  "My Work ?book=1 handoff cannot open the picker for a delivered group",
  /!deliveryDone &&\s*\(journey\.current_state === "Ready to Schedule"/.test(
    deliveryCard
  )
);
const panel = readFileSync("components/journeys/JourneyWorkspace.tsx", "utf8");
check(
  "panel passes the delivery group's counts and delivered date to the card",
  panel.includes("deliveryUnitsTotal={groupDisplay.groups.delivery.unitsTotal}") &&
    panel.includes("deliveryUnitsOut={groupDisplay.groups.delivery.unitsOut}") &&
    panel.includes('groupCompletedOn(') &&
    panel.includes('"delivery"')
);
check(
  "panel renders 'Picked up <date>' when the pickup group is fully out",
  panel.includes("groupFullyOut(groupDisplay.groups.pickup)") &&
    /Picked up\s/.test(panel)
);

// ---------- Fix B source checks ------------------------------------------
const alert = readFileSync("components/ReadyToScheduleAlert.tsx", "utf8");
check(
  "alert uses the shared hidden-path rule (wizard included)",
  alert.includes("isReadyAlertHiddenPath(pathname)") &&
    !alert.includes('HIDE_PATHS.includes(pathname)')
);
check(
  "alert re-verifies route + dialogs right before opening",
  alert.includes("shouldShowReadyPopup({") &&
    alert.includes("pathname: pathnameRef.current") &&
    alert.includes("anotherDialogOpen: modalBusyUi(openRef.current)") &&
    alert.includes("typingActive: typingActiveUi()")
);
check(
  "alert yields when a dialog opens on top and re-checks when it closes",
  alert.includes("MODAL_LAYERS_CHANGED_EVENT") &&
    /openRef\.current && openModalCount\(\) > 1/.test(alert) &&
    /!openRef\.current && openModalCount\(\) === 0/.test(alert)
);
const modalSrc = readFileSync("components/Modal.tsx", "utf8");
check(
  "Modal broadcasts layer changes on mount and unmount",
  modalSrc.includes('MODAL_LAYERS_CHANGED_EVENT = "modal-layers-changed"') &&
    (modalSrc.match(/emitLayersChanged\(\)/g) ?? []).length >= 3
);

// ---------- Fix C source checks ------------------------------------------
const m209 = readFileSync(
  "supabase/migrations/209_complete_arrival_followup.sql",
  "utf8"
);
check(
  "migration 209 hooks AFTER INSERT on journey_fulfillment_units",
  /after insert on public\.journey_fulfillment_units/.test(m209) &&
    m209.includes("for each row")
);
check(
  "trigger only acts on pickup handovers with no pickup units left",
  /v_method is distinct from 'pickup'/.test(m209) &&
    m209.includes("fulfillment_type_override") &&
    /if v_remaining > 0 then/.test(m209)
);
check(
  "only the 208 arrival notice completes (type + text match, open only)",
  m209.includes("type = 'inventory_shortage'") &&
    m209.includes("completed_at is null") &&
    m209.includes(
      "%is back in stock at%ready for pickup. Call the customer.%"
    )
);
check(
  "trigger function is locked down and the check row is last",
  m209.includes(
    "revoke execute on function public.jfu_complete_pickup_arrival_followup()"
  ) &&
    m209.includes("has_function_privilege") &&
    m209.includes("trg_jfu_complete_arrival_followup")
);
const checkSql = readFileSync(
  "supabase/tests/arrival_followup_complete_check.sql",
  "utf8"
);
check(
  "check file drives real record_journey_fulfillment handovers",
  (checkSql.match(/record_journey_fulfillment/g) ?? []).length >= 7 &&
    checkSql.includes("evaluate_pending_inventory_for_variant") &&
    checkSql.includes("rollback;")
);

// ------------------------------------------------------------------------
console.log("");
if (failures > 0) {
  console.log(`${failures} check(s) FAILED`);
  process.exit(1);
}
console.log("ALL PASS");
