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

export type FulfillmentDisplay = {
  groups: FulfillmentGroups;
  // The board column id; equals the stored state except for the two
  // derived cases (Ready for Pickup / post-delivery waiting-on-stock).
  column: string;
  // Header pill / Current state cell text.
  label: string;
  // Secondary "what is left" text, e.g. "delivery items to go".
  note: string | null;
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
    };
  }

  return { groups, column: stored, label: stored, note: null };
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
