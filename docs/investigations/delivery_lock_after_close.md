# Delivery lock after route close — investigation and design

Read-only investigation. No code, migrations, or data changed.
Unless noted, every claim below was verified by reading the cited
migration or source file, not by executing it. I cannot run Postgres or
the browser here; anything marked "unverified" needs a harness check.

## PART A — LOCK

### A1. What releases or supersedes a stop today

A BOOKED stop (`delivery_stops.status`, m129:122-136; one per journey,
unique index at 129:141) is released only through these paths, all in
`supabase/migrations/129_delivery_stops.sql`:

- Journey cancelled: the `journey_cancelled` branch of the derive
  trigger cancels BOOKED stops and logs a `delivery_stop_events` row
  (129:352-368).
- Any event that moves the order OUT of `Scheduled`: the derive trigger
  captures `v_prev_state` before writing `current_state` and, when the
  previous state was Scheduled and the new one is not (and the event is
  not `delivery_completed` / `delivery_unscheduled`), cancels the stop
  with reason "Order is no longer scheduled" (129:400-505).
- `delivery_completed` flips the stop to COMPLETED (129:510-537).
- `delivery_unscheduled` via `cancel_delivery_stop` RPC sets CANCELLED
  with caller reason (129:1049-1058).
- `reschedule_delivery_stop` marks the old row SUPERSEDED and books a
  new one (129:841+).
- `book_delivery_stop` defensively cancels any stray BOOKED row with
  reason "Released before rebooking" (129:745-762).

For the specific edits in the task:

- (a) Line add: NO release. A line insert fires `sync_journey_price`
  (033:238-243), which re-syncs `journey.price`, writes a
  `line_item_added` event, calls `reevaluate_journey_balance` (which
  early-returns for Scheduled — see B5) and
  `evaluate_journey_inventory`. Nothing touches `delivery_stops`.
  The Instinct test (Sales adds a $135 pillow to a Scheduled order,
  stop kept) is TRUE. If LIVING_AsBuilt claims a line edit releases the
  stop, the doc is wrong; the release only exists as a side effect of
  state transitions, and a plain add produces none on a Scheduled order.
- (b) Line remove / qty / price change: NO direct release. Same
  trigger; see the latent bug below.
- (c) Per-line fulfillment flip: NO release.
  `sync_journey_price` calls `supersede_journey_inventory_reservations`
  only when state is Sold/WfI/RtS — Scheduled is deliberately excluded
  (033:216-228). Reservations are still reconciled inside
  `evaluate_journey_inventory` regardless.
- (d) Payment: YES, indirectly, and this is a live hazard.
  `record_payment_event` has no state guard (194, function head: only
  amount/authorization/unresolved checks). A SUCCEEDED payment event
  makes the derive trigger compute `target = 'Sold'` whenever
  `paid >= price`, unconditionally on prior state (129:374-394). On a
  Scheduled order that means Scheduled -> Sold, which trips the
  release block and CANCELS the stop. So today a balance payment taken
  on a scheduled order unschedules it. Founder decision 5 ("payments
  stay allowed after close", stop kept) is currently broken, not merely
  unspecified.
- (e) Address change: NO release. `ship_to_address_id` on
  `sleep_journeys` is written directly by the client
  (`lib/journeys/queries.ts` ship-to/update paths, ~1253, ~1394) and no
  trigger watches it. Nothing links an address change to the stop.

**Latent bug found (evidence for A6/B5):** `evaluate_journey_inventory`
(194 version) has no `current_state` guard. When its payment-policy
check passes (default `paid_in_full`: `paid >= price`), it unconditionally
rewrites `current_state` to `Waiting for Inventory` or `Ready to
Schedule` and emits `inventory_required`/`inventory_received`. On a
Scheduled order, that happens AFTER the row's state is already changed,
so the derive trigger's `v_prev_state` reads the new state, not
'Scheduled', and the stop is NOT cancelled — leaving a BOOKED stop on a
non-Scheduled order. Trigger order in `sync_journey_price` means this
fires whenever a line write leaves `paid >= price`: e.g. removing a
line, lowering qty/price, or flipping a line on a fully paid Scheduled
order in a `paid_in_full` company — and ANY line write on a Scheduled
order in an `order_creation` company (`v_should_run` is just "has
product lines"). The Instinct pillow add did not trip it only because
the add pushed price above paid, making `v_should_run` false. This is
unverified by execution; it is what the code path says.

### A2. The closed-day signal

Link: `delivery_stops.company_id` + `delivery_stops.delivery_date`
against `delivery_day_plans (company_id, date)` (132:21-30). There is
no stop-to-plan junction table; a day with no plan row is OPEN (132:5).
`status = 'CLOSED'` is set by `close_delivery_day` (132:564+) and can
be undone by `reopen_delivery_day` (132:636+); both write
`delivery_route_events` (PLAN_CLOSED / PLAN_REOPENED).

`delivery_stops` has RLS enabled with NO client policies (129:170-175),
so the client needs a security-definer read. Proposed:

```sql
create or replace function public.journey_delivery_lock_status(
  p_journey_id uuid
)
returns jsonb
language plpgsql
stable
security definer
set search_path = public
```

Guards: same as `get_journey_delivery` (130:15+): caller is an active
employee, journey is in the caller's company, `is_journey_visible`.
Return shape:

- `has_active_stop` boolean — `ds.status = 'BOOKED'` exists.
- `stop_status` text — BOOKED/COMPLETED/etc of the live row, else null.
- `delivery_date` date — the BOOKED stop's date.
- `day_closed` boolean — exists `delivery_day_plans` row at
  `(company_id, delivery_date)` with `status = 'CLOSED'`. No plan row or
  OPEN row => false.
- `truck_assigned` boolean — `ds.truck_id is not null`.
- `window_set` boolean — `ds.window_start is not null` (window columns
  added in 132:45+).
- `confirmation_call_logged` boolean — exists `journey_interactions`
  row for the journey with `purpose = 'CONFIRMATION'` (134:67-70).

Privileges, same convention as neighboring functions:
`revoke execute ... from public, anon; grant execute ... to
authenticated;`. The same function doubles as the client-side gate that
replaces today's `current_state === "Scheduled"` proxy
(`lib/journeys/fulfillment.ts:hasActiveDeliveryStop`) when the rail
needs the closed-day fact.

### A3. Every write path to journey_line_items

User-initiated (must be blockable after close):

- Client direct insert/update/delete:
  `createJourneyLineItem`, `updateJourneyLineItem`,
  `deleteJourneyLineItem` (`lib/journeys/queries.ts:1201-1240`).
  These are the only paths the Edit order UI uses.

User-initiated but routed through security-definer RPCs (writes flagged
or bookkeeping fields; keep working, decide per case):

- Exchange commit: inserts flagged replacement/fee/credit lines
  (088:1689-1719) and updates flagged lines (088:717-749).
- Exchange add-on commit (093:296-331).
- Sleep-trial item resolution writes `trial_ineligible_reason` on
  ordinary lines (069:431-463) — system bookkeeping, not commerce.

System / triggers (must never be blocked):

- `sync_journey_price` (033) — reads lines, writes `sleep_journeys` and
  `journey_events`; does not write `journey_line_items`.
- `mark_order_tax_stale`, `trg_line_item_fulfillment_rebuild`,
  `validate_line_item_fulfillment` — touch snapshots, reservations, or
  reject bad input; none write line rows.
- The tax engine and reservation machinery read lines; they do not
  insert or delete them.
- One-time migration backfills (093:437-468) are not runtime paths.

So the enforcement surface is exactly the three client write helpers;
every other writer is an RPC that can set a transaction-local GUC.

### A4. Server enforcement design

New trigger on `journey_line_items`, BEFORE INSERT OR UPDATE OR DELETE,
function e.g. `guard_line_edit_after_close()`:

1. Resolve the journey for `coalesce(new.journey_id, old.journey_id)`.
2. Look up the BOOKED stop and its `delivery_day_plans` row; if no
   closed day, return.
3. Bypass check: `current_setting('pillowtop.route_closed_line_write',
   true) = 'on'` — a transaction-local GUC only RPC code can set (the
   exact pattern 129 uses for `pillowtop.delivery_event_write`;
   PostgREST clients cannot set it because each request is its own
   transaction). Exchange and sleep-trial RPCs that must still write
   lines set it at their head. This is the exemption that does not open
   a hole.
4. Permission check: caller must have a new permission, proposed
   `orders.edit_after_route_close`, seeded in
   `role_permission_grants` for owner, admin, manager — the same seed
   pattern as `sleep_trial.manage_policy` in 129:88-102 (role ->
   permission rows, granted to authenticated).
5. Reason check for the permitted-but-not-owner roles: require an
   unconsumed, fresh flag row (see A5). Or simpler and still honest:
   the trigger requires the permission only, and the reason is captured
   client-side before the write; but spec says "must enter a reason",
   so enforce it server-side: the trigger asserts
   `exists (select 1 from journey_after_close_edits f where
   f.journey_id = v_journey and f.employee_id = caller and
   f.created_at > now() - interval '1 hour')`. A manager who skips the
   reason dialog physically cannot write. Sales (no permission) is
   rejected regardless of flags.

Why a table and not a session GUC for the reason: PostgREST runs each
HTTP request in its own transaction and may use pooled sessions, so a
`set_config` reason cannot reliably carry from the modal's "save" call
to the subsequent line writes. The flag row survives across requests;
the 1-hour window makes it a per-edit-session token rather than a
permanent pass. Alternative worth naming: route all after-close edits
through a new `edit_journey_line_after_close(line_id, changes, reason)`
RPC that writes the flag and the line atomically — cleaner audit, but a
larger client change (three helpers become one RPC); the flag-table
approach keeps today's direct writes.

Sales lockout also needs the matching client change: hide Edit order /
qty / price / delete / "Add items as" / fulfillment selects when
`day_closed` and caller lacks the permission (the A2 function supplies
`day_closed`; permission comes from the existing
`has_permission`-backed client check).

### A5. Audit and flag

- Reason storage: new table `journey_after_close_edits` (`id`,
  `company_id`, `journey_id`, `employee_id`, `reason text not null`,
  `created_at`). RLS: select by company members via the usual
  `is_journey_visible`-style check; insert only via the security-definer
  RPC `flag_order_edit_after_close(p_journey_id, p_reason)` which also
  stamps `employee_id` and writes a `journey_events` row for the feed
  (e.g. `order_edited_after_close` with `event_data.reason`).
- Activity feed: `line_item_added/updated/removed` events already exist
  and are written by `sync_journey_price` (033:178-201) — my earlier
  "no writers" note was wrong; the writers are in SQL, not the client.
  The real gap: `event_data` carries only `product_id`, `item_name`,
  `quantity`, `unit_price` — no `fulfillment_type_override` or
  `pickup_location_id`, old or new. So a fulfillment flip shows "Item
  changed: X" with no visible diff, and a qty-1->1/price-same update
  looks identical to a fulfillment change. Fix: include both old and
  new fulfillment fields (and qty/price old/new) in `v_event_data`, and
  extend `activityLabels.ts` `line_item_updated` to render
  "now Delivery" / "now Pickup at <store>".
- Day-plan flag: `get_delivery_day_plan` (132:193+) already returns per-
  stop rows; add `changed_after_close boolean` per stop =
  `exists (journey_after_close_edits f where f.journey_id = ds.journey_id
  and f.created_at > plan.closed_at)` — i.e. a reason logged after the
  day was closed. Same flag can drive the route sheet. A reopened day
  resets `closed_at` on re-close, so the flag naturally tracks the
  current closure.

### A6. Keep-the-day logic

Release the BOOKED stop only when:

- The order has zero delivery-effective lines left
  (`coalesce(jli.fulfillment_type_override, j.fulfillment_type) =
  'delivery'` counts zero across lines, or the order is emptied), OR
- The delivery address changes (ship-to row or
  `ship_to_address_id` on the journey). Today nothing watches this
  (A1e) — it needs a new check, either in the ship-to write path or a
  trigger on `sleep_journeys.ship_to_address_id`, that calls the
  unschedule path with reason "Delivery address changed".

Everything else keeps the stop: adds, removes, qty/price, per-line
flips that leave at least one delivery line, and payments (which
currently release it — A1d — and must be fixed to not).

Line flipped to Pickup with other delivery lines remaining: stop stays;
the line's reservation moves to the pickup location via the existing
rebuild; the driver manifest should then show only delivery-effective
lines (today `get_delivery_day_plan` is order-level — the stop row
names the order, not its lines; per-line driver detail is a gap to
note for the founder).

## PART B — MIXED ORDERS (Instinct AY T6)

### B1. Why a mixed order never reaches the delivery queue

Two stacked gates:

- Order-level state: `evaluate_journey_inventory` requires EVERY
  `journey_inventory_requirement` (all lines, pickup and delivery)
  ready before setting `Ready to Schedule`; any pending requirement ->
  `Waiting for Inventory` (095:240-270 / 194 same). With the pickup
  mattress at stock 0, the order stays WfI as a whole; the ready pillow
  cannot surface it.
- Boarding lists key off `journey.current_state` alone: the
  JourneyDelivery card and booking affordances render only when
  `current_state in ('Ready to Schedule','Scheduled')`
  (`JourneyDelivery.tsx:115-121`) and My Work's needs-scheduling bucket
  is likewise state-driven (ReadyToScheduleAlert / board column). A
  mixed order in WfI is invisible to all of them even when its delivery
  lines are fully reserved.

### B2. Can book_delivery_stop book a mixed order?

No. `book_delivery_stop` raises `'Pickup orders don''t go on a delivery
truck.'` when `journey.fulfillment_type <> 'delivery'` (129:730-732) —
order-level only, no per-line awareness. It also requires state
`Ready to Schedule` (129:734-744), which the mixed order cannot reach
(B1). If it were allowed, the stop is per-journey with no line
granularity: `get_delivery_day_plan` (132:232+) returns the order, its
address, window, truck — the driver would see the whole order with no
distinction of which lines deliver.

### B3. Why the rail shows only Pickup

`JourneyDelivery` renders only when `journey.fulfillment_type ===
'delivery'` (JourneyDelivery.tsx:115-121). The rail reads the ORDER-
level column, never the per-line overrides; a mixed order created as
order-level pickup gets only the Pickup section. The board card's
"Pickup + Delivery" label comes from a different, per-line-aware helper
(`pickupCollectionLabel` / fulfillment counts in
`lib/journeys/fulfillment.ts` / `completion.ts`), which is why the card
and the rail disagree.

### B4. What the single order state means under mixed readiness

Today `current_state` is one value for the whole order, so "the order
is Ready to Schedule" really means "every line's sourcing is satisfied"
— pickup lines can hold a delivery-ready order hostage and vice versa.
Smallest consistent rule, no schema change to states: readiness for the
DELIVERY group alone drives `Waiting for Inventory` /
`Ready to Schedule` / scheduling eligibility; pickup-line readiness is
surfaced separately (rail text + My Work pickup lane) but does not gate
scheduling. Concretely: `evaluate_journey_inventory`'s
`v_new_state` should be computed from requirements belonging to
delivery-effective lines only (or a second, per-group status column;
recommend computing delivery-group readiness and keeping the single
state as the delivery axis, with pickup readiness read live from
requirements on pickup-effective lines). `book_delivery_stop`'s
fulfillment check must then accept "order has at least one
delivery-effective line" instead of `fulfillment_type = 'delivery'`.

### B5. Why order A derailed and order C did not

`reevaluate_journey_balance` (194:987+) early-returns unless
`current_state in (Quoted, Sold, Waiting for Inventory, Ready to
Schedule)` — Scheduled is deliberately absent. Order A (unscheduled,
paid, edit raised the balance above paid): reevaluate computes
`v_new_state = 'Quoted'`, writes `line_items_changed_balance_due`,
clears `inventory_ready_notified_at` and supersedes reservations on the
Quoted path — intended behavior per the code's explicit state list and
the comments. Order C (Scheduled): reevaluate returns immediately, so
it keeps its state and stop with a balance due — also per the same
deliberate exclusion. The asymmetry IS intentional in the code
("don't unbook a trucked order over money"), but it composes badly with
two unguarded neighbors: `evaluate_journey_inventory`'s unconditional
state rewrite (A1 latent bug) and the payment -> Sold -> stop-cancel
path (A1d). Whether Scheduled orders should be allowed to sit
balance-due indefinitely is a product question; mechanically, the
current split is caused by the state list in reevaluate plus the
missing guards in the other two paths.

### B6. Proposed rail design

Two groups in the Fulfillment rail:

- Pickup group: location (per-line, or the order store for
  location-less pickup lines), per-group readiness ("Ready" / "Waiting
  for inventory" from requirements on pickup-effective lines), and the
  existing pickup-by date.
- Delivery group: ship-to address, booking status ("Not scheduled" /
  "Scheduled <date>" / "Scheduled <date>, truck <n>, window <t>"), and
  the booking affordance gated on delivery-group readiness, not order
  state alone.
- Combined balance due stays in the Financial rail as today (balance is
  order-level; splitting it per group would double-count tax/fees).

This is presentation-only over the B4 rule; no new columns needed.

## PART C — DELIVERABLES

### Recommended design (migration 203 — next free number confirmed;
highest existing is 202)

1. `journey_delivery_lock_status(p_journey_id)` security-definer read
   (A2 shape, `set search_path = public`, revoke public/anon, grant
   authenticated).
2. `orders.edit_after_route_close` permission seeded for owner, admin,
   manager (role_permission_grants pattern from 129:88-102).
3. `journey_after_close_edits` table (reason + audit + day-plan flag
   source) + `flag_order_edit_after_close` RPC (writes flag row and a
   feed event; requires the permission).
4. `guard_line_edit_after_close` trigger on `journey_line_items`
   I/U/D: closed-day + BOOKED stop => require permission + fresh flag
   row for the caller; bypass GUC
   `pillowtop.route_closed_line_write` for exchange/trial RPCs.
5. Fixes the investigation exposed, in the same migration or 204:
   - `record_payment_event` / derive path must not flip Scheduled ->
     Sold on a payment (keep state, keep stop; mark balance-paid).
   - `evaluate_journey_inventory` must not rewrite `current_state` on
     Scheduled orders (and probably not cancel-ready when it leaves
     `paid >= price` companies' Scheduled rows).
   - Ship-to change releases the stop (A6).
   - `line_item_*` event_data gains old/new fulfillment fields; feed
     label update.
   - `evaluate_journey_inventory` delivery-group-only readiness +
     `book_delivery_stop` "has delivery lines" rule (B4) — the slice
     that fixes the mixed-order dead end.
   - `get_delivery_day_plan` adds `changed_after_close` per stop.

### Test cases for a real Postgres harness

- Closed day, Sales: line insert, update, delete, qty, price,
  fulfillment flip -> all rejected with the new error; line NOT written.
- Closed day, manager: same edits after `flag_order_edit_after_close`
  succeed; a second manager without the flag row is rejected; flag row
  older than the window is rejected.
- Closed day, owner/admin: same as manager.
- Closed day, system write: exchange commit and trial-item resolution
  on a flagged/ordinary line still write (GUC bypass) — a closed day on
  the PARENT order must not break a committed exchange.
- Open day: every prior edit still works for every role (regression).
- Reopened day: close, reopen (`PLAN_REOPENED`), verify lock lifts;
  re-close, verify lock returns and `closed_at` flag logic resets.
- Stop kept: edit lines on a closed-day order with a BOOKED stop ->
  stop stays BOOKED, day plan shows `changed_after_close` = true.
- Stop released: flip every delivery line to pickup -> stop released;
  change ship-to -> stop released with the new reason.
- Payment on closed day: payment event succeeds AND state stays
  Scheduled AND stop stays BOOKED (the A1d fix).
- Multi-payment: payment on a closed-day order with two card payments
  still splits/refunds per migration 202 rules.
- Mixed order: pickup line short + delivery line ready -> order reaches
  delivery-ready eligibility, appears in booking picker, books a stop;
  driver manifest shows only the delivery line; pickup readiness shows
  on the rail but does not gate.
- Feed: fulfillment flip writes `line_item_updated` carrying old/new
  override + location; label renders "now Pickup at <store>".
- Privileges: `journey_delivery_lock_status` executable by
  authenticated, denied to anon; flag RPC denied to Sales.

### Slice order

- Slice 1 (smallest, fixes the Instinct dead end):
  `journey_delivery_lock_status` + client gating (hide/disable edit
  controls on closed days for Sales) + the two stop-kept bug fixes
  (payment-keeps-stop, evaluate-no-Scheduled-rewrite). Low risk, no new
  tables, no enforcement yet — closes the mixed-order invisibility only
  if B4 is included; B4 itself is the true fix for the dead end, so
  include the delivery-group readiness change here if it fits, else:
- Slice 2: mixed-order readiness and booking (B4/B6) — unblocks the
  orders currently invisible to scheduling.
- Slice 3: hard enforcement (permission, flag table, trigger, day-plan
  flag) — needs Slice 1's read function and is safest last, after the
  bug fixes prove the stop is actually kept.

The mixed-order dead end is fixed by Slice 2's `book_delivery_stop`
rule change plus `JourneyDelivery`'s per-line check; the other slices
can ship without it but the dead end persists.

### Risks, unknowns, questions for the founder

- Risk: the trigger sees ALL writes including inside RPCs; every
  security-definer writer (exchange commit, add-on commit, trial item
  resolution, any future RPC) must set the bypass GUC or it silently
  breaks on closed-day journeys. Audit `journey_line_items` writers per
  migration before shipping.
- Risk: flag-window vs per-edit granularity — a 1-hour window lets a
  manager make many edits on one reason; if the founder wants a reason
  per edit, use the `edit_journey_line_after_close` RPC approach
  instead (bigger client change).
- Unknown/unverified: the A1d payment-cancels-stop behavior and the
  evaluate-state-rewrite are read from code, not executed; the Instinct
  harness should confirm both before building the fix.
- Question: after a closed day, may owner/admin/manager edit a line's
  fulfillment TO pickup (removing it from the route)? The spec locks
  Sales from ALL edits but is silent on managers shrinking the delivery
  set — recommend allowing it (it is covered by the reason + flag) but
  confirming.
- Question: should a reopened day clear the `changed_after_close`
  flags, or keep the audit trail attached to the previous closure?
  Recommended: keep flags; the flag compares `created_at` to the
  CURRENT `closed_at`, so a re-close naturally resets visibility.
- Question: does "the customer will not be home" reschedule on a closed
  day route through the same reason flow, or is
  `reschedule_delivery_stop` (which already takes a reason) sufficient
  as-is?
