# Edit-order delivery method for added items - investigation

Read-only. No code changed, nothing installed or committed.

## 1. How New Order chooses delivery method

`app/journeys/new/page.tsx` offers fulfillment at two levels:

- Order level: `fulfillmentType` state, "delivery" | "pickup" (line 187),
  rendered as an order-level choice; feeds `createJourney`'s
  `fulfillmentType` input (lines 616, 854-907) which becomes
  `sleep_journeys.fulfillment_type`.
- Line level: each `LineItem` carries `fulfillment_type_override`
  ("delivery" | "pickup" | null) and `pickup_location_id` (lines 88,
  558). Effective fulfillment is
  `item.fulfillment_type_override ?? fulfillmentType` (lines 529, 860,
  904, 1555). Pickup lines also get a pickup location select; choosing a
  location forces an explicit 'pickup' override via
  `lineItemFulfillmentPayload` (`lib/journeys/fulfillment.ts:43-71`) so
  the location column passes the m032 CHECK (a location is only legal on
  an explicit-pickup line).
- Written fields per line: product, name, qty, unit price, discount,
  `fulfillment_type_override`, `pickup_location_id` (payload built at
  lines 602-611). There is no "ship" option in this codebase - the enum
  is exactly `('delivery', 'pickup')`
  (`supabase/migrations/031_fulfillment_sourcing.sql:8`).

Delivery fees are NOT line items: they are `order_delivery_fees` rows
(191:123-142) written by the tax engine (`apply_order_tax_core` and its
195 copy), keyed to a rule and optionally a delivery stop. PER_ORDER
rules attach a fee when any line lands in the DELIVERY address group
(195:1139: `bool_or(address_group = 'DELIVERY')`).

## 2. How Edit order adds an item

Component: `components/journeys/JourneyWorkspace.tsx`. With
`orderEditing` on (line 1371) and `!orderLocked` (delivered / cancelled /
Sleep Trial / Completed lock it, 2293-2299), a `ProductPicker` renders
inside the line list (lines 3012, 3200) calling `addLineItem` (2175)
which delegates to `doAddLineItem` (2229-2239):

```
await createJourneyLineItem({
  journey_id, product_id, item_name, quantity: 1, unit_price: unitPrice,
});
```

`createJourneyLineItem` (`lib/journeys/queries.ts:1201-1216`) does a
plain `journey_line_items` insert. It accepts
`fulfillment_type_override` and `pickup_location_id`, but
`doAddLineItem` never passes them, so both write null. Effective
fulfillment is therefore `journey.fulfillment_type` - decided by the
omission in `doAddLineItem`, not by any rule.

The per-line delivery/pickup select for EXISTING lines lives at
`JourneyWorkspace.tsx:3123-3146` (with the pickup-location select
3147-3190), and it is gated on `canReassign`, which is
`canReassignJourneys(role)` = owner/admin/manager only
(`lib/journeys/queries.ts:298-301`, wired at `app/board/page.tsx:1848`).
Sales-role users get no fulfillment control at all in Edit order.

## 3. Data-model read of the three cases

- PICKUP order + added item: override null -> effective 'pickup',
  pickup location null -> sources from the order's store
  (`031_fulfillment_sourcing.sql:164`). Correct outcome by accident of
  inheritance.
- DELIVERY order + item the customer will pick up: the line writes
  override null -> 'delivery'. At add time nobody can choose pickup
  (ProductPicker emits only product/price). After it is added, a
  manager/admin/owner CAN flip it with the per-line dropdown
  (3123-3190) - a two-write workaround; a sales user cannot flip it at
  all.
- Mixed orders: there is no fulfillment-groups table. Mixedness is
  per-line `fulfillment_type_override` (+ `pickup_location_id`), exactly
  the new-order mechanism. The tax engine independently groups lines
  into address groups from
  `coalesce(li.fulfillment_type_override, journey.fulfillment_type)` at
  `supabase/migrations/193_tax_calculation.sql:172` (and mirrored in
  194/195). Edit order shows per-line fulfillment only through the
  `canReassign` dropdown - invisible to sales.

## 4. Money effects

- Delivery fee: adding a line does not touch `order_delivery_fees`
  directly. Line INSERT marks the tax snapshot `NEEDS_RECALC`
  (`mark_order_tax_stale`, 194:664-690 - INSERT/DELETE always mark
  stale; fulfillment columns count as tax inputs). On the next tax
  recalc the fee rules re-evaluate `has_delivery` from the lines'
  effective fulfillment. So fee correctness depends on the override
  being right: a wrongly-"delivery" line on an all-pickup order would
  flip `has_delivery` true and could charge a retail delivery fee that
  does not apply; a wrongly-"pickup" line on a delivery order could drop
  a fee that does. Colorado retail delivery fee prep is exactly this
  surface.
- Amount due: `journey.price` re-syncs from line totals (033 trigger),
  amount due = price + tax + charged fees (194); so a line added at the
  right unit price lands in amount due correctly once tax recalculates.
- Taxability: the line's address_group drives which jurisdiction/tax
  answer applies (193:172, 1107), so the override affects tax, not just
  fees - a "pickup at store" line is taxed at the store's rates, a
  "delivery" line at the ship-to address's rates.

## 5. Inventory and scheduling effects

- Sourcing: pickup lines reserve at
  `coalesce(pickup_location_id, journey.store_id)`; delivery lines at the
  store's assigned warehouse (031:164 area, and the client mirror
  `resolveLineItemLocation`, `lib/journeys/fulfillment.ts:13-25`).
  Changing fulfillment rebuilds reservations (032 trigger,
  release-then-re-reserve).
- A pickup item wrongly marked delivery reserves stock at the warehouse
  instead of the pickup store, counts toward delivery readiness, and the
  order expects a delivery stop for it: the delivery board / ready-to-
  schedule pipeline treats it as deliverable work. If the customer takes
  it home from the store, the order is left waiting on a delivery that
  will never happen (delivery-complete / fulfilment-units flow expects
  delivery), and the reservation sits at the wrong location.

## 6. Removing or changing an item by edit

- `updateJourneyLineItem` (`queries.ts:1217-1232`) already accepts
  `quantity`, `unit_price`, `fulfillment_type_override`,
  `pickup_location_id`; quantity/price are editable for anyone who can
  edit the order, fulfillment fields only surface in the `canReassign`
  UI block (3123-3190). RLS-flagged exchange lines
  (`exchange_line_role`/`exchange_action_id`) are read-only in the UI
  and locked server-side (088 policy).
- `deleteJourneyLineItem` (`queries.ts:1234-1240`) deletes the row;
  price re-syncs, snapshot marks stale, and removing the last paid line
  prompts a confirm (2271-2278).
- Validation trigger `trg_validate_line_item_fulfillment` (032) rejects
  a pickup_location_id on a non-pickup line - the same guard the new
  order payload respects.

## 7. Verdict

(b) real gap only in a specific condition, plus a sales-role variant:

- Single-fulfillment orders where the add matches the order type (pickup
  item on a pickup order, delivery item on a delivery order): works
  correctly by inheritance. Zach's "it assumes delivery" is really "it
  assumes the order's fulfillment type".
- DELIVERY order + item that should be pickup (or the reverse on a
  pickup order): a real gap for sales-role users - there is no control
  at add time and no dropdown at all. For owner/admin/manager it is a
  two-step workaround (add, then flip the line's dropdown in the same
  edit session), not a dead end, but invisible and easy to miss.
- The wrong marking is not cosmetic: it drives reservation location,
  delivery-board inclusion, the delivery-fee test and the tax
  jurisdiction on recalc (sections 4-5).

## 8. Smallest proposed fix (not built)

Plain words: let the person who can edit order lines also pick the
line's fulfillment, at the moment they add it.

- `components/journeys/JourneyWorkspace.tsx`: move the per-line
  delivery/pickup + pickup-location selects (3123-3190) out from under
  the `canReassign` gate so anyone allowed to edit the order's lines can
  use them (fulfillment of a line is order content, not reassignment of
  the order - check the permission that guards line editing and reuse
  it; if line editing itself is sales-open, the dropdown should be too).
  The added line then appears in the list with its dropdown ready, and
  `doAddLineItem` can stay as-is because the override is set in the same
  edit session - or, one notch better, have `doAddLineItem` pass an
  explicit override copied from the order's `fulfillment_type` so the
  intent is stamped, not inherited.
- No migration needed: `fulfillment_type_override`,
  `pickup_location_id`, the validation trigger, reservation rebuild and
  tax-stale marking already exist. `createJourneyLineItem` already
  accepts both fields.
- Optional polish: disable "Delivery" on the dropdown when the order has
  no delivery address (the select already does this via
  `hasDeliveryAddress`, 3135).

Risks to existing orders: none structural - flipping a line's override
rebuilds that order's reservations and marks its tax snapshot
NEEDS_RECALC, which are the intended effects; the risk is only that
sales users now can change fulfillment on paid orders, so the permission
choice should be deliberate (mirror whatever gates quantity/price edits
today) and the UI should keep exchange-flagged lines read-only.
