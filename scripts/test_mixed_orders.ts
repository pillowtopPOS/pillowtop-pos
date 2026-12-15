// S2 mixed orders: unit tests for the shared group derivation and the
// order-level fulfillment rule at creation, plus source checks for the
// 206 guards and the surfaces that must read the helper.
// Pure logic only, no database. Run: npx tsx scripts/test_mixed_orders.ts
import { readFileSync } from "node:fs";
import {
  deriveFulfillmentDisplay,
  fulfillmentGroups,
  orderFulfillmentFromLines,
  orderStaysOpenText,
  pickupGroupStockReady,
  railFulfillmentMode,
  type FulfillmentGroupLine,
  type FulfillmentMethod,
  type FulfillmentRequirementRow,
} from "../lib/journeys/fulfillmentGroups";
import { fulfillmentMethodChip } from "../lib/journeys/completion";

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
  loc: string | null = null
): FulfillmentGroupLine => ({
  id,
  product_id: product,
  quantity: qty,
  fulfillment_type_override: over,
  pickup_location_id: loc,
});

const jrn = (
  state: string,
  fulfillment: FulfillmentMethod,
  cancelled = false
) => ({
  cancelled_at: cancelled ? "2026-01-01" : null,
  current_state: state,
  store_id: "storeA",
  fulfillment_type: fulfillment,
});

const display = (opts: {
  state?: string;
  fulfillment?: FulfillmentMethod;
  cancelled?: boolean;
  items?: FulfillmentGroupLine[];
  byLine?: Record<string, number>;
  methods?: string[];
  reqs?: FulfillmentRequirementRow[] | null;
}) =>
  deriveFulfillmentDisplay({
    journey: jrn(opts.state ?? "Scheduled", opts.fulfillment ?? "delivery", opts.cancelled ?? false),
    items: opts.items ?? [],
    byLine: opts.byLine,
    fulfillments: (opts.methods ?? []).map((m) => ({ method: m })),
    requirements: opts.reqs ?? null,
  });

// ---- fulfillmentGroups ----
{
  const g = fulfillmentGroups(
    [line("a", null, 2), line("b", "pickup", 1, "p2", "storeB")],
    "delivery",
    { a: 1, b: 1 }
  );
  check("groups split delivery vs pickup units",
    g.delivery.unitsTotal === 2 && g.delivery.unitsOut === 1 &&
      g.pickup.unitsTotal === 1 && g.pickup.unitsOut === 1 &&
      g.hasPickupLine && g.hasDeliveryLine);
}
{
  const g = fulfillmentGroups([line("a")], "pickup");
  check("no lines mixes nothing",
    !g.hasDeliveryLine && g.hasPickupLine && g.pickup.unitsTotal === 1);
}

// ---- pickupGroupStockReady ----
const reqs = (
  variant: string,
  loc: string,
  status: string,
  required = 1,
  fulfilled = 0
): FulfillmentRequirementRow => ({
  variant_id: variant,
  location_id: loc,
  status,
  quantity_required: required,
  quantity_fulfilled: fulfilled,
});
{
  const items = [line("p", "pickup", 1, "p2", "storeB")];
  const base = { items, orderFulfillment: "delivery" as const, journeyStoreId: "storeA", byLine: {} };
  check("pickup ready when requirement ready at pickup location",
    pickupGroupStockReady({ ...base, requirements: [reqs("p2", "storeB", "ready")] }) === true);
  check("pickup not ready on pending requirement",
    pickupGroupStockReady({ ...base, requirements: [reqs("p2", "storeB", "pending")] }) === false);
  check("pickup not ready on short remaining stock",
    pickupGroupStockReady({ ...base, requirements: [reqs("p2", "storeB", "ready", 1, 1)] }) === false);
  check("pickup line with no requirement row counts ready",
    pickupGroupStockReady({ ...base, requirements: [] }) === true);
  check("pickup readiness unknown without requirement data",
    pickupGroupStockReady({ ...base, requirements: null }) === null);
  check("requirement at a different location does not count",
    pickupGroupStockReady({ ...base, requirements: [reqs("p2", "wh1", "ready")] }) === true);
  check("fully handed pickup lines need no stock",
    pickupGroupStockReady({ ...base, byLine: { p: 1 }, requirements: [] }) === true);
}

// ---- deriveFulfillmentDisplay: the six cases ----
check("case 1 all delivery keeps stored state",
  display({ state: "Scheduled", items: [line("a")] }).label === "Scheduled" &&
    display({ state: "Scheduled", items: [line("a")] }).column === "Scheduled");
check("case 2 all pickup waiting reads Ready for Pickup",
  display({ state: "Sold", fulfillment: "pickup", items: [line("p")] }).label === "Ready for Pickup" &&
    display({ state: "Sold", fulfillment: "pickup", items: [line("p")] }).column === "Ready for Pickup");
check("case 2 all pickup done does not read Ready for Pickup",
  display({ state: "Sold", fulfillment: "pickup", items: [line("p")], byLine: { p: 1 } }).label === "Sold");
check("case 3 mixed nothing out keeps stored state",
  display({ state: "Ready to Schedule", items: [line("a"), line("p", "pickup")] }).label === "Ready to Schedule");
{
  const d = display({
    state: "Scheduled",
    items: [line("a"), line("p", "pickup")],
    byLine: { p: 1 },
    methods: ["pickup"],
  });
  check("case 4 pickup out, delivery pending: stored state + note",
    d.label === "Scheduled" && d.column === "Scheduled" && d.note === "delivery items to go");
}
{
  const ready = display({
    state: "Scheduled",
    items: [line("a"), line("p", "pickup", 1, "p2", "storeA")],
    byLine: { a: 1 },
    methods: ["delivery"],
    reqs: [reqs("p2", "storeA", "ready")],
  });
  check("case 5 delivered + pickup waiting (stock) → Ready for Pickup",
    ready.label === "Delivered, pickup items waiting" && ready.column === "Ready for Pickup");
  const noStock = display({
    state: "Scheduled",
    items: [line("a"), line("p", "pickup", 1, "p2", "storeA")],
    byLine: { a: 1 },
    methods: ["delivery"],
    reqs: [reqs("p2", "storeA", "pending")],
  });
  check("case 5 delivered + pickup waiting on stock → Waiting for Inventory",
    noStock.label === "Delivered, pickup items waiting on stock" && noStock.column === "Waiting for Inventory");
  check("case 5 needs a real delivery fulfillment (method, not delivered_at)",
    display({
      state: "Scheduled",
      items: [line("a"), line("p", "pickup", 1, "p2", "storeA")],
      byLine: { a: 1 },
      methods: [],
      reqs: [reqs("p2", "storeA", "ready")],
    }).label === "Scheduled");
}
check("case 6 everything out keeps stored (closing) state",
  display({
    state: "Sleep Trial",
    items: [line("a"), line("p", "pickup")],
    byLine: { a: 1, p: 1 },
    methods: ["delivery", "pickup"],
  }).label === "Sleep Trial");
check("cancelled mixed order never derives",
  display({
    state: "Scheduled",
    cancelled: true,
    items: [line("a"), line("p", "pickup")],
    byLine: { a: 1 },
    methods: ["delivery"],
    reqs: [reqs("p2", "storeA", "ready")],
  }).label === "Scheduled");

// ---- orderFulfillmentFromLines (createJourney rule) ----
check("a line inheriting the order does not force pickup",
  orderFulfillmentFromLines({
    requested: "delivery",
    lines: [{ fulfillmentTypeOverride: "pickup" }, { fulfillmentTypeOverride: null }],
  }) === "delivery");
check("every line explicitly pickup forces order pickup",
  orderFulfillmentFromLines({
    requested: "delivery",
    lines: [{ fulfillmentTypeOverride: "pickup" }, { fulfillmentTypeOverride: "pickup" }],
  }) === "pickup");
check("every delivery line forces order delivery",
  orderFulfillmentFromLines({
    requested: "pickup",
    lines: [{ fulfillmentTypeOverride: "delivery" }, { fulfillmentTypeOverride: "delivery" }],
  }) === "delivery");
check("mixed lines keep the select's group",
  orderFulfillmentFromLines({
    requested: "delivery",
    lines: [{ fulfillmentTypeOverride: "delivery" }, { fulfillmentTypeOverride: "pickup" }],
  }) === "delivery" &&
    orderFulfillmentFromLines({
      requested: "pickup",
      lines: [{ fulfillmentTypeOverride: "delivery" }, { fulfillmentTypeOverride: "pickup" }],
    }) === "pickup");
check("empty order keeps requested type",
  orderFulfillmentFromLines({ requested: "pickup", lines: [] }) === "pickup");

// ---- chip text + stays-open note ----
check("mixed chip reads Pickup + Delivery",
  fulfillmentMethodChip({ fulfillment: "delivery", hasPickupLine: true, hasDeliveryLine: true }) === "Pickup + Delivery");
check("stays-open note names the delivery group",
  orderStaysOpenText({
    orderFulfillment: "delivery",
    method: "pickup",
    items: [line("a"), line("p", "pickup")],
    byLine: { p: 1 },
  }) === "Order stays open: delivery items still to go");
check("stays-open note names the pickup group",
  orderStaysOpenText({
    orderFulfillment: "delivery",
    method: "delivery",
    items: [line("a"), line("p", "pickup")],
    byLine: { a: 1 },
  }) === "Order stays open: pickup items still to go");
check("no note when the handover closes the order",
  orderStaysOpenText({
    orderFulfillment: "delivery",
    method: "delivery",
    items: [line("a")],
    byLine: {},
  }) === null);

// ---- railFulfillmentMode ----
check("rail mode: all-pickup overrides beat stale order-level delivery",
  railFulfillmentMode(
    [line("a", "pickup"), line("b", "pickup")], "delivery"
  ) === "pickup");
check("rail mode: all-delivery overrides beat stale order-level pickup",
  railFulfillmentMode(
    [line("a", "delivery"), line("b", "delivery")], "pickup"
  ) === "delivery");
check("rail mode: null overrides follow the order (order pickup)",
  railFulfillmentMode(
    [line("a"), line("b")], "pickup"
  ) === "pickup");
check("rail mode: mixed lines read mixed",
  railFulfillmentMode(
    [line("a", "pickup"), line("b")], "delivery"
  ) === "mixed");
check("rail mode: mixed via explicit delivery override reads mixed",
  railFulfillmentMode(
    [line("a", "pickup"), line("b", "delivery")], "pickup"
  ) === "mixed");
check("rail mode: lineless order falls back to order-level pickup",
  railFulfillmentMode([], "pickup") === "pickup");
check("rail mode: lineless order falls back to order-level delivery",
  railFulfillmentMode([], "delivery") === "delivery");
check("rail mode: single all-pickup order like SJ-MS00318 reads pickup",
  railFulfillmentMode([line("a", "pickup", 1, "p1", "storeA")], "delivery") === "pickup");

// ---- source checks ----
const mig = readFileSync("supabase/migrations/206_mixed_orders.sql", "utf8");
check("206 refuses stops on orders with no delivery-effective line",
  mig.includes("This order has no items for delivery.") &&
    mig.includes("coalesce(li.fulfillment_type_override::text, v_journey.fulfillment_type) = 'delivery'"));
check("206 pickup handover requires zero balance",
  mig.includes("Take payment for the remaining balance, then hand over the items.") &&
    mig.includes("journey_amount_due_cents(p_journey_id)") &&
    mig.includes("total_paid(p_journey_id)"));
check("206 keeps the order-level pickup guard",
  mig.includes("Pickup orders don''t go on a delivery truck."));
check("206 asserts privileges",
  mig.includes("has_function_privilege("));

const board = readFileSync("app/board/page.tsx", "utf8");
check("board column uses the shared derivation",
  board.includes("deriveFulfillmentDisplay({") &&
    board.includes('columnOf(j) === "Ready for Pickup"'));
check("board shows the derived label on the card",
  board.includes("displayLabel !== journey.current_state"));

const panel = readFileSync("components/journeys/JourneyWorkspace.tsx", "utf8");
check("panel pill and attention strip use the shared derivation",
  panel.includes("deriveFulfillmentDisplay({") &&
    panel.includes("attentionItems.push({ text: groupDisplay.label"));
check("rail shows both groups from line-level reads",
  panel.includes('railMode === "mixed"') &&
    panel.includes('"Pickup + Delivery"'));
check("rail header and select use the uniform line mode",
  panel.includes('railMode === "pickup"') &&
    panel.includes("railFulfillmentMode(lineItems, journey.fulfillment_type)"));
check("rail add-items-as defaults to the uniform line type",
  (panel.match(/addItemFulfillment \?\?[\s\S]{0,80}railMode === "mixed"/g) ?? [])
    .length === 2);
check("lock banner keeps pickup handover allowed",
  panel.includes("Pickup items can still be handed over."));
check("Mark picked up path is not routeLocked-gated",
  !/pickupSecondaryActive[^}]*routeLocked/.test(panel));

const queries = readFileSync("lib/journeys/queries.ts", "utf8");
check("createJourney derives order fulfillment from the lines",
  queries.includes("orderFulfillmentFromLines({") &&
    queries.includes("fulfillment_type: orderFulfillment"));

const mig207 = readFileSync("supabase/migrations/207_pickup_backfill.sql", "utf8");
check("207 flips only all-pickup-effective delivery orders",
  mig207.includes("set fulfillment_type = 'pickup'") &&
    mig207.includes("sj.fulfillment_type = 'delivery'") &&
    mig207.includes("coalesce(li.fulfillment_type_override, 'delivery') <> 'pickup'"));
check("207 excludes moved orders (stop, handover, cancel, state)",
  mig207.includes("ds.status = 'BOOKED'") &&
    mig207.includes("journey_fulfillments") &&
    mig207.includes("sj.cancelled_at is null") &&
    mig207.includes("'Waiting for Inventory'"));
check("207 ends with a remaining-candidates check row",
  mig207.includes("remaining_backfill_candidates"));

const checkout = readFileSync("app/journeys/new/page.tsx", "utf8");
check("checkout paid-in-full copy honors all-pickup lines",
  checkout.includes('"Ready for Pickup"') &&
    /lineItems\.every\([\s\S]{0,140}===\s*"pickup"/.test(checkout));

console.log(failures === 0 ? "\nALL PASS" : `\n${failures} FAILURES`);
process.exit(failures === 0 ? 0 : 1);
