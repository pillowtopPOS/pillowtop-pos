// S2b pickup items don't block delivery: unit tests for the new shared
// helpers (deliveryGroupStockReady, pickupShortOnly,
// pickupShortNoticeText) plus source checks that migration 208's verdict
// is delivery-aware and every surface is wired.
// Pure logic only, no database. Run: npx tsx scripts/test_partial_delivery.ts
import { readFileSync } from "node:fs";
import {
  deliveryGroupStockReady,
  pickupShortNoticeText,
  pickupShortOnly,
  type FulfillmentGroupLine,
  type FulfillmentRequirementRow,
} from "../lib/journeys/fulfillmentGroups";

let failures = 0;
function check(name: string, ok: boolean, detail = "") {
  console.log(`${ok ? "PASS" : "FAIL"} ${name}${detail ? `: ${detail}` : ""}`);
  if (!ok) failures += 1;
}

const line = (
  id: string,
  over: "delivery" | "pickup" | null = null,
  qty = 1,
  product: string | null = "p1",
  loc: string | null = null,
  name: string | null = null
): FulfillmentGroupLine => ({
  id,
  product_id: product,
  item_name: name,
  quantity: qty,
  fulfillment_type_override: over,
  pickup_location_id: loc,
});

const req = (
  variant: string,
  location: string,
  status: string,
  required = 1,
  fulfilled = 0
): FulfillmentRequirementRow => ({
  variant_id: variant,
  location_id: location,
  status,
  quantity_required: required,
  quantity_fulfilled: fulfilled,
});

// ---------- deliveryGroupStockReady -------------------------------------
// Mixed order: delivery line at the warehouse, pickup line at the store.
const mixed = [
  line("d1", "delivery", 1, "pDel", null, "Mattress"),
  line("p1", "pickup", 1, "pPick", "storeA", "Pillow"),
];
check(
  "delivery group ready when its requirement is ready at the delivery location",
  deliveryGroupStockReady({
    items: mixed,
    orderFulfillment: "delivery",
    deliveryLocationId: "wh",
    requirements: [req("pDel", "wh", "ready"), req("pPick", "storeA", "pending")],
  }) === true
);
check(
  "delivery group not ready when its requirement is pending",
  deliveryGroupStockReady({
    items: mixed,
    orderFulfillment: "delivery",
    deliveryLocationId: "wh",
    requirements: [req("pDel", "wh", "pending")],
  }) === false
);
check(
  "delivery group ready when no requirement row exists",
  deliveryGroupStockReady({
    items: mixed,
    orderFulfillment: "delivery",
    deliveryLocationId: "wh",
    requirements: [req("pPick", "storeA", "pending")],
  }) === true
);
check(
  "delivery group ready null when requirements not loaded",
  deliveryGroupStockReady({
    items: mixed,
    orderFulfillment: "delivery",
    deliveryLocationId: "wh",
    requirements: null,
  }) === null
);
check(
  "delivery group ignores a handed-over line",
  deliveryGroupStockReady({
    items: mixed,
    orderFulfillment: "delivery",
    deliveryLocationId: "wh",
    byLine: { d1: 1 },
    requirements: [req("pDel", "wh", "pending")],
  }) === true
);
check(
  "delivery group not ready when ready row under-covers the remaining units",
  deliveryGroupStockReady({
    items: [line("d1", "delivery", 3, "pDel")],
    orderFulfillment: "delivery",
    deliveryLocationId: "wh",
    byLine: { d1: 1 },
    requirements: [req("pDel", "wh", "ready", 2, 1)], // 1 left on req < 2 to go
  }) === false
);

// ---------- pickupShortOnly ----------------------------------------------
check(
  "pickupShortOnly finds the short pickup line and its location",
  (() => {
    const s = pickupShortOnly({
      items: mixed,
      orderFulfillment: "delivery",
      journeyStoreId: "storeA",
      requirements: [req("pDel", "wh", "ready"), req("pPick", "storeA", "pending")],
    });
    return s?.length === 1 && s[0].line.id === "p1" && s[0].locationId === "storeA";
  })()
);
check(
  "pickupShortOnly empty when every pickup line is covered",
  (() => {
    const s = pickupShortOnly({
      items: mixed,
      orderFulfillment: "delivery",
      journeyStoreId: "storeA",
      requirements: [req("pPick", "storeA", "ready")],
    });
    return s !== null && s.length === 0;
  })()
);
check(
  "pickupShortOnly flags a ready row that under-covers the line",
  (() => {
    const s = pickupShortOnly({
      items: [line("p1", "pickup", 3, "pPick", "storeA")],
      orderFulfillment: "delivery",
      journeyStoreId: "storeA",
      byLine: { p1: 1 },
      requirements: [req("pPick", "storeA", "ready", 2, 1)],
    });
    return s?.length === 1;
  })()
);
check(
  "pickupShortOnly ignores delivery lines and handed-over pickup units",
  (() => {
    const s = pickupShortOnly({
      items: mixed,
      orderFulfillment: "delivery",
      journeyStoreId: "storeA",
      byLine: { p1: 1 },
      requirements: [req("pDel", "wh", "pending"), req("pPick", "storeA", "pending")],
    });
    return s !== null && s.length === 0;
  })()
);
check(
  "pickupShortOnly null when requirements not loaded",
  pickupShortOnly({
    items: mixed,
    orderFulfillment: "delivery",
    journeyStoreId: "storeA",
    requirements: null,
  }) === null
);
check(
  "pickupShortOnly ignores a line with no requirement row and no product",
  (() => {
    const s = pickupShortOnly({
      items: [
        line("p1", "pickup", 1, "pPick", "storeA"),
        line("p2", "pickup", 1, null, "storeA"),
      ],
      orderFulfillment: "delivery",
      journeyStoreId: "storeA",
      requirements: [req("pPick", "storeA", "ready")],
    });
    return s !== null && s.length === 0;
  })()
);
check(
  "pickupShortOnly reads pickup_location_id, falling back to the order store",
  (() => {
    const s = pickupShortOnly({
      items: [line("p1", "pickup", 1, "pPick", "otherStore")],
      orderFulfillment: "pickup",
      journeyStoreId: "storeA",
      requirements: [req("pPick", "storeA", "pending"), req("pPick", "otherStore", "ready")],
    });
    return s !== null && s.length === 0;
  })()
);

// ---------- pickupShortNoticeText -----------------------------------------
const storeName = (loc: string) => (loc === "storeA" ? "Denver" : loc);
check(
  "notice names the item, the store and the go-ahead",
  pickupShortNoticeText(
    [{ line: line("p1", "pickup", 1, "pPick", "storeA", "Pillow"), locationId: "storeA" }],
    storeName
  ) ===
    "Pillow is out of stock at Denver. The delivery can go ahead; Pillow waits for pickup."
);
check(
  "notice pluralizes for several short items",
  pickupShortNoticeText(
    [
      { line: line("p1", "pickup", 1, "pA", "storeA", "Pillow"), locationId: "storeA" },
      { line: line("p2", "pickup", 1, "pB", "storeB", "Topper"), locationId: "storeB" },
    ],
    storeName
  ) ===
    "Pillow and 1 more are out of stock at Denver, storeB. The delivery can go ahead; they wait for pickup."
);
check(
  "notice null for no shorts",
  pickupShortNoticeText([], storeName) === null
);

// ---------- migration 208 source checks ----------------------------------
const mig = readFileSync(
  "supabase/migrations/208_pickup_items_dont_block_delivery.sql",
  "utf8"
);
check(
  "208 verdict excludes pickup-only pending requirements",
  /not v_has_delivery_line[\s\S]{0,400}exists \([\s\S]{0,400}'delivery'[\s\S]{0,400}v_delivery_location = jir\.location_id/.test(mig)
);
check(
  "208 computes the delivery line flag and effective location once",
  mig.includes("into v_has_delivery_line") &&
    mig.includes("v_delivery_location := coalesce(") &&
    mig.includes("assigned_warehouse_id")
);
check(
  "208 writes the pickup-arrival follow-up inside the reserve branch",
  mig.includes("insert into public.follow_ups") &&
    mig.includes("'inventory_shortage'") &&
    mig.includes("ready for pickup")
);
check(
  "208 snapshots pending requirement ids before the insert and only fires on those",
  mig.includes("v_pending_before") &&
    /v_req\.id = any \(v_pending_before\)/.test(mig) &&
    /array_agg\(id\)[\s\S]{0,200}status = 'pending'/.test(mig)
);
check(
  "208 skips the insert when an open follow-up with the same text exists",
  mig.includes("completed_at is null") &&
    mig.includes("notes = v_pickup_note")
);
check(
  "208 keeps evaluate_journey_inventory internal (no caller grants)",
  mig.includes(
    "revoke execute on function public.evaluate_journey_inventory(uuid)"
  ) && !/grant execute on function public\.evaluate_journey_inventory/.test(mig)
);
check(
  "208 ends with a has_function_privilege check row",
  /has_function_privilege\(\s*'authenticated', 'public\.evaluate_journey_inventory/.test(mig) &&
    /has_function_privilege\(\s*'anon', 'public\.evaluate_journey_inventory/.test(mig)
);
check(
  "208 changes no other function",
  (mig.match(/create or replace function/g) ?? []).length === 1
);
const check_sql = readFileSync(
  "supabase/tests/pickup_items_dont_block_check.sql",
  "utf8"
);
check(
  "check file guards superseded requirement rows and fixes case-4 override",
  (check_sql.match(/status <> 'superseded'/g) ?? []).length >= 3 &&
    /values \(v_j, 'Solo Pillow'[\s\S]{0,80}'pickup', v_store\)/.test(check_sql) &&
    /values \(v_j, 'Pillow', 1, 20\.00, v_pick, 'pickup', v_store\)/.test(check_sql)
);

// ---------- client wiring source checks ----------------------------------
const queries = readFileSync("lib/journeys/queries.ts", "utf8");
check(
  "queries exposes fetchPickupShortNotice composing the shared helpers",
  queries.includes("export async function fetchPickupShortNotice") &&
    queries.includes("pickupShortOnly") &&
    queries.includes("pickupShortNoticeText")
);
const panel = readFileSync("components/journeys/JourneyWorkspace.tsx", "utf8");
check(
  "panel computes and renders the pickup-short notice",
  panel.includes("pickupShortNote") &&
    panel.includes("pickupShortNoticeText") &&
    /pickupShortNote=\{pickupShortNote\}/.test(panel)
);
const modal = readFileSync("components/delivery/DeliveryBookingModal.tsx", "utf8");
check(
  "booking modal fetches and renders the notice above the button",
  modal.includes("fetchPickupShortNotice") &&
    modal.includes("pickupNotice") &&
    modal.includes('data-testid="delivery-book-pickup-short"')
);
const board = readFileSync("app/board/page.tsx", "utf8");
check(
  "board chips a Ready-to-Schedule order with a short pickup item",
  board.includes("Pickup item waiting on stock") &&
    board.includes("pickupShort") &&
    /Ready to Schedule/.test(board)
);
const groups = readFileSync("lib/journeys/fulfillmentGroups.ts", "utf8");
check(
  "display derivation carries pickupShort for board and panel",
  groups.includes("pickupShort: PickupShortItem[] | null") &&
    groups.includes("pickupShort,")
);

console.log(failures === 0 ? "\nALL PASS" : `\n${failures} FAILURES`);
process.exit(failures === 0 ? 0 : 1);
