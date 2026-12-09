# Cancel-refund dead end investigation (SJ-SS00006)

Read-only investigation. No code changed, nothing committed. Database
access was read-only SELECTs against the TEST project via PostgREST.

## 1. Where the cancel flow lives and what it says about refunds

The journey cancel dialog lives in the board page, not the workspace:

- `app/board/page.tsx:2673-2720` - the "Cancel Journey" modal (reason
  textarea, red Cancel Journey button). It opens from the workspace
  panel's cancel action, wired at `app/board/page.tsx:1873`
  (`onCancel={setCancelJourneyState}`) into `JourneyWorkspace`.

The exact refund wording in it (`app/board/page.tsx:2690-2697`):

```
The customer has paid $<netPaid>.
Cancelling does not refund them: record the refund in
Journey Activity after you cancel.
```

Condition: shown only when `cancelNetPaid !== null && cancelNetPaid > 0`
(line 2690). `cancelNetPaid` is `computeNetPaid(events)` for the journey
being cancelled (`app/board/page.tsx:525-542`, helper in
`lib/journeys/paid.ts:21`): payments minus refunds already recorded. No
payment, no message. Any positive net paid, the message always reads the
same regardless of state, tax, or permissions.

Two sibling messages in the same product area:

- `components/journeys/JourneyWorkspace.tsx:3403-3418` - inside the open
  cancelled order's totals rail:
  "The customer paid $<paid> on this cancelled order. Refund them in
  your payment system, then record the refund here."
  Condition: `journey.cancelled_at && paid > 0` and no other refund
  banner already showing (no exchange refund owed, not already an
  overpayment credit banner).
- `components/journeys/JourneyWorkspace.tsx:3352-3357` - overpayment
  banner (any order, not just cancelled): "The customer has paid $<x>
  more than the order total. Refund them in your payment system, then
  record the refund here." Condition: `effectiveTotal !== null &&
  creditCents > 0`.
- `components/ExchangeMilestoneCard.tsx:83` - exchange-cancel guard
  message: "The replacement already has a payment on record. Record a
  refund for the payment first (Journey Activity, Payments), then come
  back and cancel the exchange..." This is server-error text for
  cancelling a committed exchange whose child has a payment, not the
  journey cancel flow.

## 2. Every place a refund can be recorded today

Three entry points, all rendering the shared `RecordRefundModal`:

a. The workspace totals rail "Record refund" button,
   `components/journeys/JourneyWorkspace.tsx:3359-3399`.
   Conditions, all required: caller has `payments.record_refund`;
   `creditCents > 0` (money paid over the effective total - overpayment
   credit only); a refundable payment exists (`creditRefundPick.payment
   !== null`); and not blocked by the pending-return holds. For a
   non-adjust caller the amount is locked to exactly the allowed credit;
   `payments.adjust_refund_amount` callers can type up to the server cap.

b. The per-payment-event "Record refund" button inside the Journey
   Activity feed, `components/JourneyActivity.tsx:715-737` (small 11px
   button on each successful payment row). Conditions: `canRecordRefund`
   (permission passed in from the board), `refundableCents > 0` on that
   payment (payment minus refunds against it), `!refundCapsUnavailable`,
   and `!refundNothingDue` - where refundNothingDue is computed in
   `JourneyWorkspace` (lines 1203-1209) via `refundEntryNothingDue`
   (`lib/journeys/refundCaps.ts:145-156`): for non-adjust callers it is
   `allowedCents <= 0`; for adjust callers it is `adjustCapCents <= 0`.
   The modal opens with the same caps (`components/JourneyActivity.tsx:
   1069-1101`).

c. The return/exchange card "Record refund" button,
   `components/ExchangeMilestoneCard.tsx:792-815`. This is the linked
   path for sleep trial returns and exchanges: for a return, caller needs
   `payments.record_refund`, action COMMITTED, owed > 0, refund not yet
   recorded (and the original received before the server will accept it).
   Not relevant to a plain cancel - a cancelled order has no return card.

The server side explicitly anticipates refund-after-cancel:
`supabase/migrations/097_payment_refunds.sql:72-74` - "Allowed on
cancelled and delivered journeys - refund-after-cancel is the common
case."

MoveCreditModal exists (`components/MoveCreditModal.tsx`) but is only
mounted in the commission page (`app/commission/page.tsx:1672`). No
journey screen uses it. There is no move-credit path for orders.

## 3. Is there a path from the cancel dialog or cancelled order to the refund?

No. After cancelling, the workspace rail banner says "record the refund
here", but the rail button next to it requires `creditCents > 0` and is
not rendered for a normally-paid order. The only theoretically available
control is the small per-payment button inside the Journey Activity
feed, and only for callers who also hold `payments.adjust_refund_amount`
(details below). The cancel dialog itself closes after success and
offers no link or button. Screens: board cancel modal closes into the
journey workspace panel (`JourneyWorkspace`), whose right column is the
`JourneyActivity` feed.

Why the buttons vanish: the refund system's money math keys everything
off overpayment credit. `journey_refund_caps`
(`supabase/migrations/197_journey_refund_caps.sql:79-102`) computes
`effective = amount_due - returns` and `credit = greatest(net_paid -
effective, 0)`. Cancellation never reduces `journey_amount_due_cents` -
`cancelJourney` (`lib/journeys/queries.ts:1159-1180`) only writes a
`journey_cancelled` event; price and amount due are untouched. A customer
who paid exactly the order total therefore has credit 0 forever, even
though the entire payment is now owed back. The same formula is enforced
inside `record_payment_refund`
(`supabase/migrations/196_tax_aware_refunds.sql`, net/effective/credit/
allowed block): a non-adjust caller refunding on such an order gets the
server error "No refund is due on this order." even if they could reach
a button. An adjust caller is capped only by net paid minus held money,
so the full amount is technically refundable by owner/admin/manager -
but only through the small feed button, with a modal whose default
amount is $0.00 (`unlinkedCapsModal`, `lib/journeys/refundCaps.ts:
175-195`: default = allowed = 0).

## 4. SJ-SS00006 in the TEST database (read-only facts)

- Journey `7865833a-db0d-41bd-b79f-de2a29d48e5d`, customer Gustavo
  Hilldebrand, store "Sycamore St", company Demo
  (`8c50a093-d950-49bb-85a7-8eeb01398a3c`).
- State: `current_state` "Sold" (cancellation intentionally does not
  rewrite state), `cancelled_at` 2026-12-09T12:45:58Z, never delivered,
  fulfillment delivery, created 2026-08-13.
- Order total: price $652.40 (one line, Brooklyn Bedding CopperFlex
  Foam King x1 @ $652.40). No tax snapshot lines surfaced in events;
  the order predates the tax work, effectively untaxed.
- Payments: exactly one - `payment_completed` SUCCEEDED $652.40,
  "Credit card", 2026-08-13T02:32:26Z. Paid exactly the price.
- Refunds: none. No `payment_refunded` events at all.
- Credit: none recorded anywhere.
- Events at cancel time: exactly one `journey_cancelled` row
  (2026-12-09T12:45:58Z, reason "asd"). Nothing else was written - no
  interaction rows, no credit, no refund-owed marker. The interactions
  table is empty for this journey.
- Who cancelled: `triggered_by` on that event is auth user
  `d5643f7a-...`, which maps to exactly one employee row: "Sales Test",
  role `sales` (Main Street store, same company). It was not the owner
  login (Zach's owner employee row is auth user `654635ec-...`). Note
  `triggered_by` is an auth user id, not an employee id.

Why the refund action was not available on it, step by step:
net paid $652.40 minus effective total $652.40 gives credit $0. The
cancelling user is role sales, which holds `payments.record_refund`
(migration 162 role grants, `supabase/migrations/162_return_refund_rules.
sql:551-554`) but NOT `payments.adjust_refund_amount` (admin/manager
only, lines 557-558; owner is implicitly everything via
`has_permission`, `supabase/migrations/104_employee_permission_overrides.
sql:229-231`). With allowed credit 0: the rail button is not rendered
(creditCents 0), the feed button is not rendered (refundNothingDue,
because the non-adjust ceiling is `allowedCents` = 0), and the server
itself would have answered "No refund is due on this order." Even the
owner would only have gotten the small feed button (adjust cap = full
$652.40) with a $0.00 default in the modal. The banner text "record the
refund here" / "record the refund in Journey Activity" was unactionable
for the user who saw it.

## 5. Strings that point users to "Journey Activity"

The heading is still "Journey Activity" today
(`components/JourneyActivity.tsx:591`). User-facing strings that send a
user there:

- `app/board/page.tsx:2693-2694` - cancel dialog: "record the refund in
  Journey Activity after you cancel."
- `components/ExchangeMilestoneCard.tsx:83` - exchange cancel guard:
  "Record a refund for the payment first (Journey Activity, Payments)..."
- `components/journeys/JourneyWorkspace.tsx:3411-3412` - cancelled-order
  banner: "record the refund here" (does not name it, but points at the
  same panel; worth fixing in the same pass).
- `components/journeys/JourneyWorkspace.tsx:3356` - overpayment banner:
  "record the refund here" (same).
- `components/JourneyActivity.tsx:95` - the feed filter tab label
  "Payments" (what "Journey Activity, Payments" refers to).

(The many "Journey Activity" hits in supabase/migrations/*.sql and
lib/journeys/*.ts are code comments, not user-facing.)

## 6. Verdict

(b) real gap in a specific condition: a cancelled order where the
customer's net paid is not more than the amount due - which is the
normal case, since cancellation never lowers the amount due. In that
condition the entire refund design keys off overpayment credit that is
$0, so staff without `payments.adjust_refund_amount` (sales) have no
control at all and the server would reject the refund anyway; staff
with it (owner/admin/manager) get only the buried per-payment button in
the activity feed with a $0.00 default amount. SJ-SS00006 is exactly
this: paid exactly $652.40, cancelled by a sales-role login, and no path
existed. It is not an odd or unusual order; any exactly-paid or
under-paid cancelled order hits it, and even overpaid cancelled orders
can only refund the overpayment slice, never the principal, through the
designed path.

## 7. Smallest proposed fix (not built)

Make cancellation reduce the effective total to zero in the refund
math, in the two server functions that share the formula, so the money
the customer paid becomes ordinary refundable credit everywhere at once:

- `record_payment_refund` (currently in
  `supabase/migrations/196_tax_aware_refunds.sql`): when the journey's
  `cancelled_at` is not null, compute `v_effective_cents` as 0 instead
  of amount due minus returns. Then `credit = net paid` and
  `allowed = net paid - held` for the exact same code path.
- `journey_refund_caps` (`supabase/migrations/197_journey_refund_caps.
  sql`): the same one-line conditional, so the client-facing caps match
  what the RPC enforces (they must never disagree - that is the point
  of 197).

One migration, no client math changes: the rail "Record refund" button
then appears on cancelled orders by itself (creditCents > 0), the
non-adjust exact amount becomes the full net paid, the feed button
unhides, and the existing banners become true. Optionally in the same
pass, reword the cancel dialog line in `app/board/page.tsx:2693` from
"record the refund in Journey Activity" to "record the refund on the
cancelled order" so it stops pointing at a panel name that is being
renamed anyway. Held-money rules for open returns/exchanges are
untouched - they already subtract correctly in both formulas.
