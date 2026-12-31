// The p_input payload for the create_order RPC (m219). createJourney used
// to build these rows across four round trips; now one JSON document
// carries the customer, journey, line items and mode so the database can
// write them in a single transaction.
//
// Pure — no React, no Supabase — so the mapping is unit-testable.

import type { CreateJourneyInput } from "./queries";
import { orderFulfillmentFromLines } from "./fulfillmentGroups";

// The client-minted ids reserved for this checkout's customer and journey
// rows. They live in CheckoutProgress (ensureCheckoutIds) so every retry
// resubmits the SAME journey id and the RPC's idempotency returns the
// existing order instead of writing a second one.
export type CreateOrderPlanIds = {
  plannedCustomerId: string | null;
  plannedJourneyId: string | null;
};

export type CreateOrderPayload = {
  customer: {
    id: string;
    is_new: boolean;
    first_name: string;
    last_name: string;
    is_company: boolean;
    company_name: string | null;
    phone: string;
    phone2: string | null;
    email: string;
    referral_source: string | null;
    street_address: string | null;
    street_address_line_2: string | null;
    city: string | null;
    state: string | null;
    zip_code: string | null;
  };
  journey: {
    id: string;
    store_id: string;
    assigned_employee_id: string | null;
    product_id: string | null;
    product_summary: string | null;
    fulfillment_type: "delivery" | "pickup";
  };
  items: {
    product_id: string | null;
    item_name: string;
    quantity: number;
    unit_price: number;
    fulfillment_type_override: "delivery" | "pickup" | null;
    pickup_location_id: string | null;
  }[];
  mode: "quote" | "purchase";
  quote_notes?: string;
};

export function buildCreateOrderInput(
  input: CreateJourneyInput,
  ids: CreateOrderPlanIds
): CreateOrderPayload {
  if (input.lineItems.length === 0) {
    throw new Error("An order needs at least one line item");
  }
  for (const item of input.lineItems) {
    if (!Number.isFinite(item.quantity) || item.quantity <= 0) {
      throw new Error("Every line item needs a positive quantity");
    }
  }

  const journeyId = ids.plannedJourneyId;
  if (!journeyId) {
    throw new Error("Checkout ids are not minted");
  }

  // Repeat customer picked on the form: reuse its row; otherwise the
  // planned customer id is the row the RPC inserts.
  const isNew = input.customerId == null;
  const customerId = input.customerId ?? ids.plannedCustomerId;
  if (!customerId) {
    throw new Error("Checkout ids are not minted");
  }

  const isCompany = input.customer.isCompany === true;
  const companyName = input.customer.companyName?.trim() || "";
  const firstItem = input.lineItems[0];

  // Same rule the old createJourney applied: the order-level type follows
  // the lines when they agree; a mixed cart keeps the form's select.
  const orderFulfillment = orderFulfillmentFromLines({
    requested: input.fulfillmentType ?? "delivery",
    lines: input.lineItems,
  });

  const p_input: CreateOrderPayload = {
    customer: {
      id: customerId,
      is_new: isNew,
      first_name: isCompany
        ? companyName || input.customer.firstName
        : input.customer.firstName,
      last_name: isCompany ? "" : input.customer.lastName,
      is_company: isCompany,
      company_name: isCompany ? companyName || null : null,
      phone: input.customer.phone,
      phone2: input.customer.phone2?.trim() || null,
      email: input.customer.email,
      referral_source: input.customer.referralSource || null,
      street_address: input.customer.streetAddress ?? null,
      street_address_line_2: input.customer.streetAddressLine2 ?? null,
      city: input.customer.city ?? null,
      state: input.customer.state ?? null,
      zip_code: input.customer.zipCode ?? null,
    },
    journey: {
      id: journeyId,
      store_id: input.storeId,
      assigned_employee_id: input.assignedEmployeeId,
      product_id: firstItem?.productId ?? null,
      product_summary: firstItem?.itemName ?? null,
      fulfillment_type: orderFulfillment,
    },
    items: input.lineItems.map((item) => ({
      product_id: item.productId,
      item_name: item.itemName,
      quantity: item.quantity,
      unit_price: item.unitPrice,
      fulfillment_type_override: item.fulfillmentTypeOverride ?? null,
      pickup_location_id: item.pickupLocationId ?? null,
    })),
    mode: input.mode,
  };

  // Matches the old event_data: the notes key exists only when the form
  // supplied a value (JSON.stringify drops undefined).
  if (input.mode === "quote" && input.quoteNotes !== undefined) {
    p_input.quote_notes = input.quoteNotes;
  }

  return p_input;
}
