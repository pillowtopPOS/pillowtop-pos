// In-process checks for lib/journeys/createOrderInput.ts — the pure
// builder that turns the checkout's CreateJourneyInput plus the planned
// CheckoutProgress ids into the create_order RPC's p_input.
// Run: npx tsx scripts/test_create_order_input.ts

import { buildCreateOrderInput } from "../lib/journeys/createOrderInput";
import {
  ensureCheckoutIds,
  freshCheckoutProgress,
} from "../lib/journeys/checkoutProgress";
import type {
  CreateJourneyInput,
  CustomerInput,
} from "../lib/journeys/queries";

let failures = 0;
function check(name: string, ok: boolean, detail = "") {
  console.log(`${ok ? "PASS" : "FAIL"} ${name}${detail ? `: ${detail}` : ""}`);
  if (!ok) failures += 1;
}
function throws(fn: () => unknown): string | null {
  try {
    fn();
    return null;
  } catch (e: any) {
    return e?.message ?? String(e);
  }
}

const person: CustomerInput = {
  firstName: "Rae",
  lastName: "Referral",
  phone: "3035550142",
  phone2: " 7205550163 ",
  email: "rae@example.com",
  referralSource: "Google",
  streetAddress: "9 Referral Way",
  streetAddressLine2: "Suite 4",
  city: "Denver",
  state: "CO",
  zipCode: "80202",
};

const ids = {
  plannedCustomerId: "11111111-1111-4111-8111-111111111111",
  plannedJourneyId: "22222222-2222-4222-8222-222222222222",
};

function baseQuote(overrides: Partial<CreateJourneyInput> = {}): CreateJourneyInput {
  return {
    mode: "quote",
    quoteNotes: "hold until Friday",
    customer: person,
    customerId: null,
    lineItems: [
      {
        productId: "33333333-3333-4333-8333-333333333333",
        itemName: "Firm Queen",
        quantity: 2,
        unitPrice: 899.5,
      },
      {
        productId: null,
        itemName: "Custom frame",
        quantity: 1,
        unitPrice: 100,
      },
    ],
    storeId: "44444444-4444-4444-8444-444444444444",
    assignedEmployeeId: "55555555-5555-4555-8555-555555555555",
    fulfillmentType: "delivery",
    contactPerson: null,
    ...overrides,
  } as CreateJourneyInput;
}

// -------- new customer, quote mode: every field mapped --------

{
  const p = buildCreateOrderInput(baseQuote(), ids);

  check("new customer is_new", p.customer.is_new === true);
  check(
    "new customer uses the planned id",
    p.customer.id === ids.plannedCustomerId
  );
  check(
    "customer fields map verbatim",
    p.customer.first_name === "Rae" &&
      p.customer.last_name === "Referral" &&
      p.customer.phone === "3035550142" &&
      p.customer.email === "rae@example.com" &&
      p.customer.referral_source === "Google" &&
      p.customer.street_address === "9 Referral Way" &&
      p.customer.street_address_line_2 === "Suite 4" &&
      p.customer.city === "Denver" &&
      p.customer.state === "CO" &&
      p.customer.zip_code === "80202"
  );
  check("phone2 trimmed", p.customer.phone2 === "7205550163");
  check("person is not a company", p.customer.is_company === false);
  check("person company_name null", p.customer.company_name === null);

  check("journey id is the planned id", p.journey.id === ids.plannedJourneyId);
  check(
    "journey fields map",
    p.journey.store_id === baseQuote().storeId &&
      p.journey.assigned_employee_id ===
        "55555555-5555-4555-8555-555555555555" &&
      p.journey.fulfillment_type === "delivery"
  );
  check(
    "journey product fields come from the first line",
    p.journey.product_id === "33333333-3333-4333-8333-333333333333" &&
      p.journey.product_summary === "Firm Queen"
  );

  check("items count", p.items.length === 2);
  check(
    "item fields map",
    p.items[0].item_name === "Firm Queen" &&
      p.items[0].quantity === 2 &&
      p.items[0].unit_price === 899.5 &&
      p.items[0].product_id === "33333333-3333-4333-8333-333333333333" &&
      p.items[0].fulfillment_type_override === null &&
      p.items[0].pickup_location_id === null &&
      p.items[1].product_id === null &&
      p.items[1].item_name === "Custom frame"
  );

  check("mode is quote", p.mode === "quote");
  check("quote notes carried", p.quote_notes === "hold until Friday");
}

// -------- company customer resolves names like the old insert --------

{
  const p = buildCreateOrderInput(
    baseQuote({
      customer: {
        ...person,
        isCompany: true,
        companyName: "  Acme Lodging  ",
        firstName: "Ignored",
        lastName: "Also Ignored",
      },
    }),
    ids
  );
  check(
    "company first_name is the company name",
    p.customer.first_name === "Acme Lodging"
  );
  check("company last_name blank", p.customer.last_name === "");
  check("company flag and name", p.customer.is_company === true);
  check(
    "company name trimmed",
    p.customer.company_name === "Acme Lodging"
  );
}

// -------- existing customer: reuse id, not new --------

{
  const p = buildCreateOrderInput(
    baseQuote({ customerId: "66666666-6666-4666-8666-666666666666" }),
    ids
  );
  check("existing customer is not new", p.customer.is_new === false);
  check(
    "existing customer id is the selected row",
    p.customer.id === "66666666-6666-4666-8666-666666666666"
  );
  check(
    "form fields still sent for the write-back",
    p.customer.phone === "3035550142" &&
      p.customer.street_address === "9 Referral Way"
  );
}

// -------- purchase mode: no quote_notes key --------

{
  const p = buildCreateOrderInput(
    {
      ...baseQuote(),
      mode: "purchase",
      paymentAmount: "100.00",
      paymentMethod: "Cash",
    },
    ids
  );
  check("mode is purchase", p.mode === "purchase");
  check(
    "purchase carries no quote_notes key",
    !("quote_notes" in p)
  );
  const q = buildCreateOrderInput(
    { ...baseQuote(), mode: "quote", quoteNotes: undefined },
    ids
  );
  check(
    "undefined quote notes drops the key",
    !("quote_notes" in q)
  );
}

// -------- order fulfillment follows the lines (S2 rule) --------

{
  const allPickup = buildCreateOrderInput(
    baseQuote({
      lineItems: [
        {
          productId: null,
          itemName: "A",
          quantity: 1,
          unitPrice: 1,
          fulfillmentTypeOverride: "pickup",
          pickupLocationId: "77777777-7777-4777-8777-777777777777",
        },
      ],
    }),
    ids
  );
  check(
    "all-pickup lines make a pickup order",
    allPickup.journey.fulfillment_type === "pickup" &&
      allPickup.items[0].pickup_location_id ===
        "77777777-7777-4777-8777-777777777777"
  );
  const mixed = buildCreateOrderInput(
    baseQuote({
      fulfillmentType: "pickup",
      lineItems: [
        {
          productId: null,
          itemName: "A",
          quantity: 1,
          unitPrice: 1,
          fulfillmentTypeOverride: "pickup",
        },
        {
          productId: null,
          itemName: "B",
          quantity: 1,
          unitPrice: 1,
          fulfillmentTypeOverride: "delivery",
        },
      ],
    }),
    ids
  );
  check(
    "mixed lines keep the form select",
    mixed.journey.fulfillment_type === "pickup"
  );
}

// -------- ids stable across calls with the same progress --------

{
  const progress = ensureCheckoutIds(freshCheckoutProgress());
  const a = buildCreateOrderInput(baseQuote(), {
    plannedCustomerId: progress.plannedCustomerId,
    plannedJourneyId: progress.plannedJourneyId,
  });
  const b = buildCreateOrderInput(baseQuote(), {
    plannedCustomerId: progress.plannedCustomerId,
    plannedJourneyId: progress.plannedJourneyId,
  });
  check(
    "same progress mints the same payload ids",
    a.customer.id === b.customer.id && a.journey.id === b.journey.id
  );
  check(
    "payload ids are the progress's planned ids",
    a.customer.id === progress.plannedCustomerId &&
      a.journey.id === progress.plannedJourneyId
  );
}

// -------- validation --------

{
  const empty = throws(() =>
    buildCreateOrderInput(baseQuote({ lineItems: [] }), ids)
  );
  check("empty cart rejected", empty != null, empty ?? "");
  const zeroQty = throws(() =>
    buildCreateOrderInput(
      baseQuote({
        lineItems: [
          { productId: null, itemName: "A", quantity: 0, unitPrice: 1 },
        ],
      }),
      ids
    )
  );
  check("zero quantity rejected", zeroQty != null, zeroQty ?? "");
  const negQty = throws(() =>
    buildCreateOrderInput(
      baseQuote({
        lineItems: [
          { productId: null, itemName: "A", quantity: -2, unitPrice: 1 },
        ],
      }),
      ids
    )
  );
  check("negative quantity rejected", negQty != null, negQty ?? "");
  const noIds = throws(() =>
    buildCreateOrderInput(baseQuote(), {
      plannedCustomerId: null,
      plannedJourneyId: null,
    })
  );
  check("unminted checkout ids rejected", noIds != null, noIds ?? "");
}

console.log(failures === 0 ? "ALL PASS" : `${failures} FAILURES`);
process.exit(failures === 0 ? 0 : 1);
