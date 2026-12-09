# Edit order: choose Delivery or Pickup for added items - report

Client-only change. No migration, no server function touched.

## STEP 1 answers (read-only)

### a. Can Sales UPDATE fulfillment columns? YES.

The live UPDATE policy on `journey_line_items` (rewritten in
`supabase/migrations/093_exchange_add_ons.sql:556-570`):

```
create policy "Journey line items updatable by authenticated users"
  on public.journey_line_items for update to authenticated
  using (public.is_journey_visible(journey_id)
         and exchange_action_id is null
         and public.exchange_child_open_for_lines(journey_id))
  with check (same);
```

There is NO role or permission check in the policy: any authenticated
employee who can see the journey may UPDATE any column of a
non-exchange-flagged line. `exchange_child_open_for_lines`
(093:514-532) returns true for ordinary journeys and for an exchange
child only while its action is COMMITTED with no refund recorded. The
only trigger on those columns is `trg_validate_line_item_fulfillment`
(032), which enforces the pickup-location consistency CHECK, not
roles. So the `canReassign` gate in the UI is purely client-side; a
sales-role UPDATE of `fulfillment_type_override` / `pickup_location_id`
will pass RLS. Build proceeds.

### b. Active delivery stop, and what breaks

- Table `delivery_stops` (129:122-136): `journey_id`, `status` in
  BOOKED | COMPLETED | CANCELLED | SUPERSEDED. ACTIVE = `BOOKED` (at most
  one per journey, unique index `delivery_stops_one_booked_per_journey`,
  129:141). Staged / on a truck / in a day plan are all still BOOKED
  rows that additionally carry `truck_id` / `route_position` / window
  columns (132:45+) and a `delivery_day_plan_stops` junction row
  (132:86).
- The client cannot SELECT `delivery_stops`: RLS enabled with NO client
  policies (129:170-175); all access via security-definer RPCs such as
  `get_journey_delivery` (130:15). JourneyWorkspace does not call it.
- The proxy the workspace already trusts is
  `journey.current_state === "Scheduled"` (JourneyWorkspace.tsx:1627,
  comment at 1626-1628): `delivery_scheduled` -> Scheduled,
  `delivery_unscheduled` -> Ready to Schedule (129:251-252).
  JourneyDelivery.tsx:246 treats Scheduled-without-active-stop as the
  anomaly, confirming the mapping.
- Does editing a line's fulfillment on a stopped order break the stop?
  Nothing breaks mechanically: stops have no per-line contents, no FK or
  trigger ties a stop to a line's fulfillment, and nothing server-side
  blocks the update. What goes stale operationally: reservations
  re-reserve at the other location (032 rebuild trigger), PER_STOP
  `order_delivery_fees` rows reference the stop and only get corrected
  on the next tax recalc, and the booked route expects to deliver the
  line. So the sales lockout is product policy for an inconsistent-but-
  legal write, not data-integrity protection.

### c. ProductPicker room and New Order wording

- The edit-order picker is a block element at
  `JourneyWorkspace.tsx:3200` (`ProductPicker` renders a `space-y-2`
  div with a "Search products" label). A compact labeled row placed
  directly above it reads naturally; a side-by-side select would crowd
  the full-width search input.
- New Order's per-line control is a select with options "Delivery"
  (disabled when `!hasDeliveryAddress`) and "Pickup"
  (app/journeys/new/page.tsx:1575-1589), value
  `override ?? fulfillmentType`, writing an explicit override only when
  the choice differs. The edit screen matches this wording and look.

## What was built

All changes are client-side. No migration, no server function touched.

### lib/journeys/fulfillment.ts (three new pure helpers)

- `lineFulfillmentText({fulfillmentTypeOverride, pickupLocationId,
  orderFulfillment, storeName})` -> "Delivery" | "Pickup" |
  "Pickup at <name>".
- `hasActiveDeliveryStop(journey)` -> `current_state === "Scheduled"`,
  the same proxy the Fulfillment rail already uses (the client cannot
  read `delivery_stops`; a BOOKED stop and the Scheduled state move
  together via delivery_scheduled / delivery_unscheduled).
- `canEditLineFulfillment({exchangeFlagged, canReassign,
  hasActiveStop})` -> exchange-flagged lines never editable;
  reassignment roles always; everyone else only while no stop exists.

### components/journeys/JourneyWorkspace.tsx

- New state `addItemFulfillment` ("delivery" | "pickup" | null; null =
  follow the order). Derived: `activeDeliveryStop` =
  `hasActiveDeliveryStop(journey)`, `lineFulfillmentLocked` =
  `!canReassign && activeDeliveryStop`.
- `doAddLineItem` now calls `lineItemFulfillmentPayload({
  explicitChoice: addItemFulfillment ?? journey.fulfillment_type,
  pickupLocationId: null, orderFulfillment: journey.fulfillment_type })`
  and passes `fulfillment_type_override` + `pickup_location_id` to
  `createJourneyLineItem` (which already accepted both). Choice equal to
  the order type writes null/null, so same-type adds are unchanged.
- Edit list, every line (all roles): a plain-text line shows effective
  fulfillment ("Delivery" / "Pickup" / "Pickup at <store>") under the
  item name, including on exchange-flagged lines.
- Edit list, per-line selects: the `canReassign &&` gate is removed;
  the Delivery/Pickup select and the pickup-location select render for
  everyone who can edit the order (the Edit order button itself is
  gated only by `!orderLocked`). When `lineFulfillmentLocked`, both
  selects are disabled and the line shows "Delivery is already
  scheduled. Ask a manager to change this." Owner/admin/manager keep
  the selects active even under a stop. Exchange-flagged lines still
  never show selects. The Delivery option stays disabled when the
  order has no delivery address, as before.
- Above the edit-mode ProductPicker: an "Add items as" row with a
  Delivery/Pickup select defaulting to the order's fulfillment type,
  disabled (locked to the order's type) while `lineFulfillmentLocked`.
- The empty-order ProductPicker (line ~2830, shown when an order has no
  lines at all) is unchanged: `doAddLineItem` still applies the add
  choice, which defaults to the order's type there.

### scripts/test_edit_line_fulfillment.ts

20 pure-logic checks: control default, all override-write cases, the
role x stop x exchange-flag matrix for `canEditLineFulfillment`, the
Scheduled proxy, and every `lineFulfillmentText` shape. No database.

## What I deliberately did NOT do

- Did not call `fetchJourneyDelivery` from the workspace: it would add
  an RPC call per workspace load and `get_journey_delivery` is already
  fetched by the JourneyDelivery card inside the same rail; the
  Scheduled-state proxy is the established client convention.
- Did not gate the add-items picker itself: adding a line that follows
  the order's type stays allowed on scheduled orders; only the
  fulfillment CHOICE locks, matching the per-line rule.
- Did not change the pickup-location default on add (spec: null ->
  sources from the order's store). The exchange-child warehouse default
  (`exchangePickupDefaultLocationId`) still applies to the existing
  line selects, unchanged.

## Verification (what I ran and could not run)

Ran: `npx tsx scripts/test_edit_line_fulfillment.ts` (20/20 PASS),
`npx tsx scripts/test_refund_caps.ts` (all pass),
`npx tsx scripts/test_line_fulfillment_payload.ts` (all pass,
including its live-DB payload inserts), `npm run typecheck` (0
errors), `npm run build:verify` (compiled). Dev server hot-reloaded,
verified (localhost:3000 -> 200).

Could not run: any interactive browser check or Postgres assertion
against the real TEST data (no DB harness here). The RLS answer in (a)
is read from policy text, not executed.

