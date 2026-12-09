import type { Store } from "@/lib/journeys/queries";

type FulfillmentLineItem = {
  fulfillment_type_override?: "delivery" | "pickup" | null;
  pickup_location_id?: string | null;
};

type FulfillmentJourney = {
  store_id: string;
  fulfillment_type: "delivery" | "pickup";
};

export function resolveLineItemLocation(
  item: FulfillmentLineItem,
  journey: FulfillmentJourney,
  stores: Pick<Store, "id" | "assigned_warehouse_id">[]
): string {
  const effectiveType = item.fulfillment_type_override ?? journey.fulfillment_type;
  if (effectiveType === "pickup") {
    return item.pickup_location_id ?? journey.store_id;
  }

  const journeyStore = stores.find((store) => store.id === journey.store_id);
  return journeyStore?.assigned_warehouse_id ?? journey.store_id;
}

// The line's own dropdown choice: null means the line follows the order.
// Picking a pickup LOCATION alone does not count as an explicit choice.
export type LineFulfillmentChoice = "delivery" | "pickup" | null;

export function effectiveLineFulfillment(
  choice: LineFulfillmentChoice,
  orderFulfillment: "delivery" | "pickup"
): "delivery" | "pickup" {
  return choice ?? orderFulfillment;
}

// DB payload for one line. m032 allows pickup_location_id only when the
// line's own fulfillment_type_override is 'pickup', so a chosen location
// on an otherwise-inherited pickup line is sent with an explicit 'pickup'
// override. When the effective fulfillment matches the order's, the
// override is stored null (inherit) and no location is sent.
export function lineItemFulfillmentPayload(opts: {
  explicitChoice: LineFulfillmentChoice;
  pickupLocationId?: string | null;
  orderFulfillment: "delivery" | "pickup";
}): {
  fulfillmentTypeOverride: "delivery" | "pickup" | null;
  pickupLocationId: string | null;
} {
  const effective = effectiveLineFulfillment(
    opts.explicitChoice,
    opts.orderFulfillment
  );
  if (effective === "delivery") {
    return {
      fulfillmentTypeOverride:
        effective === opts.orderFulfillment ? null : "delivery",
      pickupLocationId: null,
    };
  }
  const location = opts.pickupLocationId ?? null;
  if (location) {
    return { fulfillmentTypeOverride: "pickup", pickupLocationId: location };
  }
  return {
    fulfillmentTypeOverride:
      effective === opts.orderFulfillment ? null : "pickup",
    pickupLocationId: null,
  };
}

// "Pickup at <place>" summary for an order. Pickup lines without their
// own location collect at the order's store; lines with one collect
// there instead. Multiple distinct locations are all named.
export function pickupCollectionLabel(opts: {
  items: {
    fulfillment_type_override?: "delivery" | "pickup" | null;
    pickup_location_id?: string | null;
  }[];
  journeyFulfillment: "delivery" | "pickup";
  journeyStoreId: string;
  storeName: (id: string) => string | null;
}): string | null {
  const ids = new Set<string>();
  for (const item of opts.items) {
    const effective = item.fulfillment_type_override ?? opts.journeyFulfillment;
    if (effective === "pickup") {
      ids.add(item.pickup_location_id ?? opts.journeyStoreId);
    }
  }
  if (ids.size === 0) return null;
  const names = Array.from(ids)
    .map((id) => opts.storeName(id))
    .filter((n): n is string => !!n);
  if (names.length === 0) return "Pickup";
  if (names.length === 1) return `Pickup at ${names[0]}`;
  return `Pickup at ${names.slice(0, -1).join(", ")} and ${names[names.length - 1]}`;
}

// One line's effective fulfillment as plain text. Pickup lines name
// their collection location when the line carries one; a pickup line
// with no location collects at the order's store and just says "Pickup".
export function lineFulfillmentText(opts: {
  fulfillmentTypeOverride?: "delivery" | "pickup" | null;
  pickupLocationId?: string | null;
  orderFulfillment: "delivery" | "pickup";
  storeName: (id: string) => string | null;
}): string {
  const effective = effectiveLineFulfillment(
    opts.fulfillmentTypeOverride ?? null,
    opts.orderFulfillment
  );
  if (effective === "delivery") return "Delivery";
  if (!opts.pickupLocationId) return "Pickup";
  const name = opts.storeName(opts.pickupLocationId);
  return name ? `Pickup at ${name}` : "Pickup";
}

// Whether an order has a live delivery stop. delivery_stops has no
// client-readable policy (129); the workspace uses the same proxy as
// the Fulfillment rail: the journey is Scheduled exactly while a BOOKED
// stop exists (delivery_scheduled -> Scheduled, delivery_unscheduled ->
// Ready to Schedule). Staged/on-truck/day-plan stops are all BOOKED.
export function hasActiveDeliveryStop(journey: {
  current_state?: string | null;
}): boolean {
  return journey.current_state === "Scheduled";
}

// Who may change a line's fulfillment in Edit order. Exchange-flagged
// lines are read-only for everyone (RLS-flagged anyway). Reassignment
// roles (owner/admin/manager) may change a line even under a BOOKED
// stop; everyone else may only before a stop exists, because the write
// is legal but leaves the booked stop/route/fee stale.
export function canEditLineFulfillment(opts: {
  exchangeFlagged: boolean;
  canReassign: boolean;
  hasActiveStop: boolean;
}): boolean {
  if (opts.exchangeFlagged) return false;
  if (opts.canReassign) return true;
  return !opts.hasActiveStop;
}
