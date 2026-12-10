# Payments on scheduled orders — investigation

Read-only. No code, migrations, or data changed. The TEST database was
queried read-only (SELECT only) for SJ-MS00312 facts and the Demo
company's reservation policy; everything else is read from code and
flagged where it could not be executed.

## 1. Where Record Payment is gated

The only "Record Payment" control is a transition button. The
transition table `STATE_TRANSITIONS` in `lib/journeys/state.ts:60-110`
defines `payment_completed` / "Record Payment" (with `amount` and
`payment_method` required fields) in exactly ONE state list: `Quoted`
(state.ts:62-75). `Scheduled` lists only `delivery_completed` /
"Mark delivered" (state.ts:96-103); `Deposit Made`, `Sold`,
`Waiting for Inventory`, `Sleep Trial`, `Completed` list no payment
transition either.

Two client surfaces render transition buttons, both reading that same
table, so both are gated identically:

- The rail action buttons
  (`components/journeys/JourneyWorkspace.tsx:2671`, filtered by
  `paymentAllowed`) — the row never exists for Scheduled because the
  transition is not in the Scheduled list.
- The Financial rail "Record Payment" balance button
  (`JourneyWorkspace.tsx:3492-3498`): rendered only when
  `balance > 0` AND `transitions.find(t => t.event ===
  "payment_completed")` returns an entry — which fails on Scheduled, so
  the button is absent even with balance due. This is exactly Zach's
  observation on SJ-MS00312.

Intentional or accidental? Accidental in effect, structural in origin.
No comment or doc says "Scheduled cannot collect"; the table simply
models payment as a Quoted step — under the original flow an order
could not leave Quoted unpaid, so no other state needed the button.
The assumption broke the moment edits could raise the balance after
scheduling (and once `evaluate_journey_inventory`'s policy gate can
reach Ready to Schedule while unpaid — see Q2/Q3).

Other payment entry points (all funnel to the same
`record_payment_event` RPC, all gated by the same transitions table):

- Board transition modal submit, `app/board/page.tsx:1199-1240`
  (fetches total paid + amount due, then `recordPayment` at 1303).
- Deposit-exception path, `app/board/page.tsx:1278-1340`
  (`recordPayment` with `p_deposit_approval_id` at 1337) — also
  reached only through the Quoted transition.
- New Order checkout, `app/journeys/new/page.tsx:695` and `:798`
  (`recordPaymentEvent` for deposit and full payment at creation —
  creation-time only, not an entry point for existing orders).
- The overpayment confirm modal (`confirmOverpayment`,
  board/page.tsx:2652) re-enters the same submit path.
- My Work / attention items only navigate to the journey card; they
  have no payment surface of their own.

So there is no second, differently-gated path: every in-app payment
on an existing order requires the Quoted-state transition to exist,
and the server accepts whatever the client sends (see Q5).

## 2. Payment / reservation policy

- Storage: `reservation_policies` (created 028:7-14): one row per
  `company_id`, column `trigger_type`, check values
  `('order_creation', 'deposit_received', 'order_confirmed',
  'paid_in_full')`, default `'paid_in_full'`. Seeded for every existing
  company at 028:15-18.
- Readers: only `evaluate_journey_inventory` (the live copy in
  194:1394; same read in 095/152/081/080/079/035/028 versions). It
  controls WHEN reservations and the Ready-to-Schedule evaluation run:
  `order_creation` = as soon as a product line exists;
  `deposit_received` = after a SUCCEEDED deposit;
  `order_confirmed` = after an `order_confirmed` event;
  `paid_in_full` (default) = `paid >= price`. Neither
  `reevaluate_journey_balance` nor `book_delivery_stop` reads it —
  booking checks state and fulfillment type only (129:730-744), so the
  policy can never block a booking by itself.
- UI: none. `reservation_policies` appears nowhere in `lib/`, `app/`,
  or `components/`. RLS allows owner/admin UPDATE (028:346-351) but
  there is no screen; it can only change via SQL.
- Demo company value (verified on TEST, read-only):
  `paid_in_full` — PillowTop Demo, company
  `8c50a093-d950-49bb-85a7-8eeb01398a3c`, untouched since seed
  (created = updated = 2026-08-25).
- Deposit policy interaction: `deposit_policies` (021) +
  `calculate_required_deposit` (021:55, live copy 088:600) govern only
  the FIRST deposit amount floor (10% of order total for Demo, per the
  Settings screen Zach saw) and deposit-approval exceptions (022). It
  is entirely separate from `reservation_policies`: the deposit policy
  sizes the first payment; the reservation trigger decides when
  readiness runs. Under `paid_in_full`, a 10% deposit alone cannot
  move an order toward Ready to Schedule — the order must reach
  `paid >= price` first, which is why SJ-MS00312's $2-of-$2 "fully
  paid" state mattered (Q3).

## 3. How SJ-MS00312 reached Scheduled with $135 due

TEST facts (read-only SELECTs): journey
`b1c82ce4`, delivery order, price $137, state Scheduled, 2 lines.
Timeline from `journey_events`:

- 12:55:17 `line_item_added` — Helix Midnight Luxe King @ **$2**.
- 12:55:20 `deposit_received` SUCCEEDED, $1 cash.
- 12:55:56 `payment_completed` SUCCEEDED, $1 cash → paid $2 = price $2.
- 12:55:56 `inventory_received` (automated) — with the Demo
  `paid_in_full` policy, `paid >= price` triggered
  `evaluate_journey_inventory`, which reserved and set
  `Ready to Schedule` (inventory_ready_notified_at stamped).
- 12:56:14 `delivery_scheduled` for 2026-12-11 — `book_delivery_stop`
  found state `Ready to Schedule` and `fulfillment_type = 'delivery'`,
  its only two gates (129:730-744). No balance or paid check exists.
- 12:56:28 `line_item_added` — Avocado Latex Pillow @ **$135**, by the
  Sales-side actor (employee id `3d5dfbfd`), i.e. the earlier Instinct
  repro. `sync_journey_price` re-synced price to $137; the
  `line_item_updated` siblings are the fulfillment-field writes from
  the same edit session.
- After the add: `reevaluate_journey_balance` early-returns because
  Scheduled is absent from its state list (194:1001-1007);
  `evaluate_journey_inventory` early-returns because `paid ($2) <
  price ($137)` under `paid_in_full`. Result: Scheduled, $135 due,
  no transition offers Record Payment.

Verdict: case **(b) — booked fully paid (at a trivial $2 price), then
an edit raised the balance**. The booking itself was legal under every
rule that exists today; the gap is that nothing ever re-gates or
re-checks money after scheduling.

(A sub-case of (a) also exists in code: in an `order_creation` or
`deposit_received` policy company, an order can reach Ready to
Schedule while still owing money, and `book_delivery_stop` would book
it with a balance due from the start. Not what happened here.)

## 4. Skipped / failed deliveries

What exists:

- Stop statuses (129:128-129): BOOKED, COMPLETED, CANCELLED,
  SUPERSEDED. There is NO skip/failed/refused status and no
  customer-not-home outcome field anywhere in `delivery_stops` or
  `delivery_stop_events` (actions: BOOKED, RESCHEDULED, CANCELLED,
  COMPLETED; route events add TRUCK_ASSIGNED, REORDERED, UNROUTED,
  WINDOW_SET, PLAN_CLOSED, PLAN_REOPENED — 132:82-91).
- RPCs: `cancel_delivery_stop` (frees the slot, emits
  `delivery_unscheduled` → order returns to `Ready to Schedule`,
  129:1049+ and event_to_state 129:252), `reschedule_delivery_stop`
  (SUPERSEDED + new BOOKED, 129:841+), and completion via the
  `delivery_completed` journey event (client-side `can_finalize_delivery`
  guard, 149:106; stop → COMPLETED, state → Sleep Trial).
- UI: the delivery day page offers Cancel a stop and
  Move-to-another-day (reschedule) (`app/delivery/day/page.tsx:755`,
  `:1424-1431`); the journey card offers "Mark delivered". There is NO
  skip/fail/not-home button anywhere — a failed delivery is modelled as
  cancel-or-reschedule, and the reason lives only in `cancel_reason`
  text.
- After a cancel ("skip"): order is `Ready to Schedule`, the stop is
  CANCELLED, the slot is free. It is editable again (Edit order is
  only gated by `orderLocked`) — BUT it is still NOT payable: RtS has
  no `payment_completed` transition either, so an RtS order with a
  balance due hits the same dead end until a further line edit trips
  `reevaluate_journey_balance` into `line_items_changed_balance_due` →
  Quoted (RtS IS in its state list), which then re-enables Record
  Payment.

## 5. Server side

`record_payment_event` (live copy in
`supabase/migrations/194_amount_due_readers.sql`) rejects only:
`amount <= 0` (function body +35-36), journey not visible
(+39-40), idempotency-replay guard (+47), an unresolved UNKNOWN
payment (+58-59), and deposit-approval plumbing (+65). There is NO
`current_state`, cancelled, or delivered check — the state block is
client-only, and it is really a transition-list absence, not a rule.

Earlier claim CONFIRMED, with one clarification. The derive trigger
(129:381-394) maps any SUCCEEDED `deposit_received`/`payment_completed`
to `target = 'Sold'` when `paid >= price` (else Quoted),
unconditionally on prior state. On a Scheduled order the full-price
balance payment therefore produces Scheduled → Sold, which trips the
release block (129:480-505: `v_prev_state = 'Scheduled'`, target not
Scheduled, event not a delivery lifecycle event) → the BOOKED stop is
CANCELLED and logged. The clarification: a payment that does NOT cover
the balance flips Scheduled → Quoted — same release block, same
cancelled stop. So on a scheduled order ANY recorded payment
cancels the stop today, and the only reason SJ-MS00312's stop
survives is that the client offers no button to press.

For the founder's rules this means: "payments allowed while the day is
OPEN" is currently impossible to express — every payment on a
scheduled order unbooks it — and the fix is not just adding a button;
it is adding a state guard/preservation to the derive path.

## Verified vs could not run

Verified by reading code: all gating locations, transition table,
policy table/readers, `book_delivery_stop` checks,
`record_payment_event` guards, derive/release blocks, stop statuses,
day-page buttons. Verified on TEST by read-only SELECT: SJ-MS00312's
state, lines, full event timeline, and Demo's `paid_in_full` policy.
Could not run: no Postgres harness — the Scheduled→Sold→stop-cancel
chain is traced through code, not executed; the exact `target` value
on SJ-MS00312's hypothetical payment depends on `total_paid` vs the
amount-due reader at runtime.

## Founder decisions needed

- When a balance payment lands on a scheduled order on an OPEN day,
  should the order stay Scheduled (recommended: yes, plus a
  "balance paid" event for the feed)?
- Should booking require `balance due = 0` even under
  `order_creation`/`deposit_received` policies (founder rule says yes —
  a hard `amount_due` check inside `book_delivery_stop`)?
- Does the CLOSED-day lock cover reschedule/cancel too, or only line
  edits and payments (the founder text lists "payments, edits, cancels
  or refunds" — reschedule/unschedule presumably included, confirm)?
- Is a customer-not-home outcome wanted (new stop action + order
  state), or is cancel-with-reason sufficient for now?
- Who may lift the closed-day payment lock (e.g. office vs driver
  collecting cash at the door after the day closed)?
