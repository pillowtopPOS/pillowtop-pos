// S2 mixed orders: one shared derivation for "what group is done, what
// is left, what the order should be called". Board column, panel header
// pill, Current state cell, rail and attention strip all read this —
// stored journey.current_state is never rewritten for the new labels.
//
// Groups are decided per line by the existing rule
// (fulfillment_type_override ?? order fulfillment_type). "Delivered" is
// judged from journey_fulfillments.method, NOT delivered_at — a mixed
// order whose delivery group went out keeps delivered_at null (the stamp
// only fires on the closing delivery_completed event).

export type FulfillmentGroupLine = {
  id?: string;
  product_id?: string | null;
  item_name?: string | null;
  quantity?: number;
  fulfillment_type_override?: "delivery" | "pickup" | null;
  pickup_location_id?: string | null;
};

export type FulfillmentRequirementRow = {
  variant_id: string;
  location_id: string;
  status: string;
  quantity_required?: number;
  quantity_fulfilled?: number;
};

export type FulfillmentMethod = "delivery" | "pickup";

export type FulfillmentGroup = {
  unitsTotal: number;
  unitsOut: number;
};

export type FulfillmentGroups = {
  hasPickupLine: boolean;
  hasDeliveryLine: boolean;
  delivery: FulfillmentGroup;
  pickup: FulfillmentGroup & {
    // null = requirement data not loaded; callers decide conservative.
    stockReady: boolean | null;
  };
};

function effective(
  line: FulfillmentGroupLine,
  orderType: FulfillmentMethod
): FulfillmentMethod {
  return line.fulfillment_type_override ?? orderType;
}

function lineQty(line: FulfillmentGroupLine): number {
  return line.quantity ?? 1;
}

function lineOut(line: FulfillmentGroupLine, byLine?: Record<string, number>): number {
  return line.id ? byLine?.[line.id] ?? 0 : 0;
}

// Units still to hand over on one line.
function lineRemaining(
  line: FulfillmentGroupLine,
  byLine?: Record<string, number>
): number {
  return Math.max(lineQty(line) - lineOut(line, byLine), 0);
}

// Per-group totals and out counts from line items + the fulfillment
// summary's byLine map (absent map = nothing handed over yet).
export function fulfillmentGroups(
  items: FulfillmentGroupLine[],
  orderType: FulfillmentMethod,
  byLine?: Record<string, number>
): FulfillmentGroups {
  const groups: FulfillmentGroups = {
    hasPickupLine: false,
    hasDeliveryLine: false,
    delivery: { unitsTotal: 0, unitsOut: 0 },
    pickup: { unitsTotal: 0, unitsOut: 0, stockReady: null },
  };
  for (const line of items) {
    const eff = effective(line, orderType);
    const g = eff === "pickup" ? groups.pickup : groups.delivery;
    g.unitsTotal += lineQty(line);
    g.unitsOut += lineOut(line, byLine);
    if (eff === "pickup") groups.hasPickupLine = true;
    else groups.hasDeliveryLine = true;
  }
  return groups;
}

// Whether every pickup-effective line that still has units is backed by
// a 'ready' requirement at its pickup location
// (pickup_location_id ?? store). Mirrors the RPC's stock gate: a line
// with no live requirement row can be handed over, so it counts ready;
// a 'pending' row or short remaining stock does not. null rows (data
// not loaded / read failed) make the answer null, not false.
export function pickupGroupStockReady(opts: {
  items: FulfillmentGroupLine[];
  orderFulfillment: FulfillmentMethod;
  journeyStoreId: string;
  byLine?: Record<string, number>;
  requirements?: FulfillmentRequirementRow[] | null;
}): boolean | null {
  if (opts.requirements == null) return null;
  const pickupLines = opts.items.filter(
    (i) =>
      effective(i, opts.orderFulfillment) === "pickup" &&
      lineRemaining(i, opts.byLine) > 0
  );
  if (pickupLines.length === 0) return true;
  return pickupLines.every((line) => {
    if (line.product_id == null) return true;
    const loc = line.pickup_location_id ?? opts.journeyStoreId;
    const req = opts.requirements!.find(
      (r) => r.variant_id === line.product_id && r.location_id === loc
    );
    if (!req) return true;
    if (req.status !== "ready") return false;
    const remainingOnReq =
      (req.quantity_required ?? 0) - (req.quantity_fulfilled ?? 0);
    return remainingOnReq >= lineRemaining(line, opts.byLine);
  });
}

// S2b: whether every delivery-effective line that still has units is
// backed by a 'ready' requirement at the delivery location — same rules
// as pickupGroupStockReady, evaluated at the delivery effective location
// (the store's assigned_warehouse_id ?? the store).
export function deliveryGroupStockReady(opts: {
  items: FulfillmentGroupLine[];
  orderFulfillment: FulfillmentMethod;
  deliveryLocationId: string;
  byLine?: Record<string, number>;
  requirements?: FulfillmentRequirementRow[] | null;
}): boolean | null {
  if (opts.requirements == null) return null;
  const deliveryLines = opts.items.filter(
    (i) =>
      effective(i, opts.orderFulfillment) === "delivery" &&
      lineRemaining(i, opts.byLine) > 0
  );
  if (deliveryLines.length === 0) return true;
  return deliveryLines.every((line) => {
    if (line.product_id == null) return true;
    const req = opts.requirements!.find(
      (r) =>
        r.variant_id === line.product_id &&
        r.location_id === opts.deliveryLocationId
    );
    if (!req) return true;
    if (req.status !== "ready") return false;
    const remainingOnReq =
      (req.quantity_required ?? 0) - (req.quantity_fulfilled ?? 0);
    return remainingOnReq >= lineRemaining(line, opts.byLine);
  });
}

export type PickupShortItem = {
  line: FulfillmentGroupLine;
  // The pickup effective location the item is short at.
  locationId: string;
};

// S2b: the pickup-effective lines whose remaining units their
// requirement cannot cover — pending, or ready-but-under-reserved.
// Mirrors pickupGroupStockReady's per-line test inverted: a line with no
// live requirement row is not short. null = requirement data not loaded.
export function pickupShortOnly(opts: {
  items: FulfillmentGroupLine[];
  orderFulfillment: FulfillmentMethod;
  journeyStoreId: string;
  byLine?: Record<string, number>;
  requirements?: FulfillmentRequirementRow[] | null;
}): PickupShortItem[] | null {
  if (opts.requirements == null) return null;
  const shorts: PickupShortItem[] = [];
  for (const line of opts.items) {
    if (effective(line, opts.orderFulfillment) !== "pickup") continue;
    if (lineRemaining(line, opts.byLine) <= 0) continue;
    if (line.product_id == null) continue;
    const locationId = line.pickup_location_id ?? opts.journeyStoreId;
    const req = opts.requirements.find(
      (r) => r.variant_id === line.product_id && r.location_id === locationId
    );
    if (!req) continue;
    const remainingOnReq =
      (req.quantity_required ?? 0) - (req.quantity_fulfilled ?? 0);
    if (
      req.status !== "ready" ||
      remainingOnReq < lineRemaining(line, opts.byLine)
    ) {
      shorts.push({ line, locationId });
    }
  }
  return shorts;
}

// The one notice string the panel and the booking modal both show:
// "<item> is out of stock at <store>. The delivery can go ahead;
// <item> waits for pickup."
export function pickupShortNoticeText(
  shorts: PickupShortItem[],
  storeName: (locationId: string) => string
): string | null {
  if (shorts.length === 0) return null;
  const firstName = shorts[0].line.item_name ?? "A pickup item";
  if (shorts.length === 1) {
    return `${firstName} is out of stock at ${storeName(
      shorts[0].locationId
    )}. The delivery can go ahead; ${firstName} waits for pickup.`;
  }
  const stores = Array.from(
    new Set(shorts.map((s) => storeName(s.locationId)))
  ).join(", ");
  return `${firstName} and ${shorts.length - 1} more are out of stock at ${stores}. The delivery can go ahead; they wait for pickup.`;
}

export type FulfillmentDisplay = {
  groups: FulfillmentGroups;
  // The board column id; equals the stored state except for the two
  // derived cases (Ready for Pickup / post-delivery waiting-on-stock).
  column: string;
  // Header pill / Current state cell text.
  label: string;
  // Secondary "what is left" text, e.g. "delivery items to go".
  note: string | null;
  // S2b: pickup-effective lines short on stock (null = requirements not
  // loaded). The board chip and the panel notice read this.
  pickupShort: PickupShortItem[] | null;
};

// The one derivation. Callers pass everything they already read; the
// board feeds it bulk reads, the panel feeds it the loaded summary.
export function deriveFulfillmentDisplay(opts: {
  journey: {
    cancelled_at: string | null;
    current_state: string;
    store_id: string;
    fulfillment_type: FulfillmentMethod;
  };
  items: FulfillmentGroupLine[];
  byLine?: Record<string, number>;
  fulfillments?: { method: string }[];
  requirements?: FulfillmentRequirementRow[] | null;
}): FulfillmentDisplay {
  const { journey } = opts;
  const groups = fulfillmentGroups(opts.items, journey.fulfillment_type, opts.byLine);
  groups.pickup.stockReady = pickupGroupStockReady({
    items: opts.items,
    orderFulfillment: journey.fulfillment_type,
    journeyStoreId: journey.store_id,
    byLine: opts.byLine,
    requirements: opts.requirements,
  });
  const pickupShort = pickupShortOnly({
    items: opts.items,
    orderFulfillment: journey.fulfillment_type,
    journeyStoreId: journey.store_id,
    byLine: opts.byLine,
    requirements: opts.requirements,
  });

  const stored = journey.current_state;
  const deliveryWaiting = groups.delivery.unitsTotal - groups.delivery.unitsOut > 0;
  const pickupWaiting = groups.pickup.unitsTotal - groups.pickup.unitsOut > 0;
  const pickupOut = groups.pickup.unitsOut > 0;
  const deliveryHandedOver = (opts.fulfillments ?? []).some(
    (f) => f.method === "delivery"
  );

  // Case 5: delivery group fully out (a delivery fulfillment ran) and
  // pickup items still wait. Stored state stays 'Scheduled'; the card
  // moves to Ready for Pickup only when the pickup stock is there.
  if (
    !journey.cancelled_at &&
    groups.hasPickupLine &&
    deliveryHandedOver &&
    !deliveryWaiting &&
    pickupWaiting
  ) {
    const ready = groups.pickup.stockReady === true;
    return {
      groups,
      column: ready ? "Ready for Pickup" : "Waiting for Inventory",
      label: ready
        ? "Delivered, pickup items waiting"
        : "Delivered, pickup items waiting on stock",
      note: null,
      pickupShort,
    };
  }

  // All-pickup order still waiting on units: the existing derived
  // "Ready for Pickup" rule (was isReadyForPickup).
  if (
    !journey.cancelled_at &&
    (stored === "Sold" || stored === "Ready to Schedule") &&
    groups.hasPickupLine &&
    !groups.hasDeliveryLine &&
    pickupWaiting
  ) {
    return {
      groups,
      column: "Ready for Pickup",
      label: "Ready for Pickup",
      note: null,
      pickupShort,
    };
  }

  // Case 4: some pickup units went out while delivery is pending.
  // Stored state untouched; the note names what is left.
  if (
    !journey.cancelled_at &&
    pickupOut &&
    deliveryWaiting
  ) {
    return {
      groups,
      column: stored,
      label: stored,
      note: "delivery items to go",
      pickupShort,
    };
  }

  return { groups, column: stored, label: stored, note: null, pickupShort };
}

// Order-level fulfillment at creation: the lines decide when they agree
// — all pickup-effective → 'pickup', all delivery-effective →
// 'delivery'. A mixed order keeps the form's select as the default
// group. Empty orders keep the requested type.
export function orderFulfillmentFromLines(opts: {
  requested: FulfillmentMethod;
  lines: { fulfillmentTypeOverride?: FulfillmentMethod | null }[];
}): FulfillmentMethod {
  if (opts.lines.length === 0) return opts.requested;
  const types = opts.lines.map(
    (l) => l.fulfillmentTypeOverride ?? opts.requested
  );
  if (types.every((t) => t === "pickup")) return "pickup";
  if (types.every((t) => t === "delivery")) return "delivery";
  return opts.requested;
}

// "Order stays open: delivery items still to go" — names the group the
// current handover leaves behind. null when nothing other-method
// remains (the order is closing).
export function orderStaysOpenText(opts: {
  orderFulfillment: FulfillmentMethod;
  method: FulfillmentMethod;
  items: FulfillmentGroupLine[];
  byLine?: Record<string, number>;
}): string | null {
  const other = opts.items.find(
    (i) =>
      effective(i, opts.orderFulfillment) !== opts.method &&
      lineRemaining(i, opts.byLine) > 0
  );
  if (!other) return null;
  const group = effective(other, opts.orderFulfillment);
  return `Order stays open: ${group} items still to go`;
}

// What the rail's Fulfillment card renders as. Uniform line-level
// effective fulfillment wins over the order-level field — legacy orders
// (pre-S2 createJourney) can hold a stale order-level 'delivery' with
// all-pickup lines; the rail must read the lines, not the stale field.
// Mixed orders stay two-group; lineless orders fall back to order-level.
export function railFulfillmentMode(
  items: FulfillmentGroupLine[],
  orderType: FulfillmentMethod
): FulfillmentMethod | "mixed" {
  const groups = fulfillmentGroups(items, orderType);
  if (groups.hasPickupLine && groups.hasDeliveryLine) return "mixed";
  if (groups.hasPickupLine) return "pickup";
  if (groups.hasDeliveryLine) return "delivery";
  return orderType;
}

// Every unit in the group handed over. False for a zero-unit group so a
// lineless legacy order is never read as "delivered" by this rule.
export function groupFullyOut(group: FulfillmentGroup): boolean {
  return group.unitsTotal > 0 && group.unitsOut >= group.unitsTotal;
}

// completed_on of the group's most recent handover. The fulfillment
// summary lists records newest first, so the first method match wins.
export function groupCompletedOn(
  fulfillments:
    | { method: "pickup" | "delivery"; completed_on: string }[]
    | undefined,
  method: "pickup" | "delivery"
): string | null {
  for (const f of fulfillments ?? []) {
    if (f.method === method) return f.completed_on;
  }
  return null;
}

// What the rail's delivery card renders once it is mounted at all (the
// component keeps its own order-type / cancelled gate for whether the
// card exists). "delivered" wins over every button state: once the
// delivery group is fully out there is nothing left to book, move or
// cancel, no matter what state the order still sits in.
export type DeliveryRailMode =
  | "delivered"
  | "stop"
  | "unbooked"
  | "book"
  | "hidden";

export function deliveryRailMode(opts: {
  currentState: string;
  deliveryUnitsTotal: number;
  deliveryUnitsOut: number;
  hasBookedStop: boolean;
}): DeliveryRailMode {
  if (
    opts.deliveryUnitsTotal > 0 &&
    opts.deliveryUnitsOut >= opts.deliveryUnitsTotal
  ) {
    return "delivered";
  }
  if (opts.currentState === "Scheduled") {
    return opts.hasBookedStop ? "stop" : "unbooked";
  }
  if (opts.currentState === "Ready to Schedule") return "book";
  return "hidden";
}
