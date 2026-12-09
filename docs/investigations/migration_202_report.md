# Migration 202: multi-payment refunds - build report

## STEP 1 answers (read-only investigation)

### a. Every place the exact-amount rule is enforced or prefilled

- Server: `record_payment_refund`, live definition in
  `supabase/migrations/201_cancelled_order_refunds.sql`. The non-adjust
  branch (201:256-270) requires `v_amount_cents` to equal
  `v_allowed_cents` exactly - the whole journey-level credit - and the
  per-payment cap (201:322-329) separately refuses more than the
  payment's remaining. On a multi-payment order no positive amount can
  satisfy both when allowed > payment remaining.
- `journey_refund_caps` (201): exposes `allowed_cents` and
  `adjust_cap_cents` only; it has no per-payment fields and enforces
  nothing.
- `lib/journeys/refundCaps.ts`: `refundEntryNothingDue` (147-156) uses
  `allowedCents` as the non-adjust ceiling for button visibility;
  `unlinkedCapsModal` (175-192) sets `lockedAmountCents = allowed` and
  `defaultAmountCents = allowed` for non-adjust callers.
- Rail "Record refund" button, `JourneyWorkspace.tsx:3359-3399`:
  visibility is `canRecordRefund && creditCents > 0 &&
  creditRefundPick.payment !== null` (plus held-money disabled states).
  `lockedRefundCents` (1164-1172) resolves to `allowed` for non-adjust;
  the modal call (4060+) passes `payments={refundablePayments}`,
  `initialPaymentId={creditRefundPick.payment?.id}`.
- Per-payment button, `JourneyActivity.tsx:715-737`: shows when
  `refundableCents > 0 && !refundNothingDue`; its modal call (1068+)
  passes `payments={[refundTarget]}` (single, no picker) and the same
  journey-level `lockedAmountCents`.
- `RecordRefundModal.tsx`: initial amount was
  `lockedAmountCents ?? min(defaultAmountCents, maxCents)` (97-99);
  `pickPayment` early-returned for locked callers (128-136), so the
  prefill never re-bound to the selected payment; helper text (276-280)
  read "A manager can change it." for every locked amount.

### b. Default payment selection and per-payment remaining

- The rail modal's list is `refundablePaymentEvents`
  (`lib/journeys/paid.ts:55-66`): SUCCEEDED payment events with
  remaining > 0, newest first. `initialPaymentId` comes from
  `pickRefundPayment` (`paid.ts:71-90`): first payment that can cover
  the whole credit, else the one with the most left.
- Per-payment remaining is `refundableCentsOnPayment`
  (`paid.ts:37-53`): payment amount minus SUCCEEDED `payment_refunded`
  events whose `refunds_payment_id` is that payment. Computed client-side
  from the event feed; the server computes the same thing inside
  `record_payment_refund`.

### c. Why the overpayment banner wins on cancelled orders

At `JourneyWorkspace.tsx:3352-3418` the overpayment banner renders first
(`effectiveTotal !== null && creditCents > 0`), and the cancelled-order
banner additionally suppressed itself whenever
`paid > effectiveTotal`. Since migration 201 makes `effective_cents = 0`
on cancelled journeys, `paid > 0` always exceeds it, so the cancelled
banner was always suppressed and the overpayment wording always showed.

### d. The "Returned" row on a cancelled order (report only)

`totalsReturnedCents` (`refundCaps.ts:114-123`) returns
`caps.amount_due_cents - caps.effective_cents`, rendered as the Returned
row in `PricingTotals` via `JourneyWorkspace.tsx:3296-3299`. On a
cancelled order effective is 0, so the whole amount due ($2723.00) shows
as "Returned" before any refund exists. The number is really "order
total no longer owed", not merchandise returned - nothing was returned
on a cancelled order. Showing it under the Returned label is incorrect;
the correct display would suppress or relabel that row for cancelled
journeys. Not changed in this task (report only).

## What was built

1. `supabase/migrations/202_multi_payment_refund_amount.sql`
   - `record_payment_refund`: verbatim copy of the live 201 definition
     with two changes:
     a. the per-payment remaining (`v_payment_left_cents`) is computed
        once before the branches and reused by the existing cap check;
     b. the non-adjust required unlinked amount is now
        `least(v_allowed_cents, v_payment_left_cents)`. A drained
        payment with credit still on the order raises "This payment has
        nothing left to refund; choose another payment on this order.";
        a wrong amount raises "This refund must be exactly $X, the most
        that can be refunded from this payment." when the payment binds,
        and keeps the 201 "credit due minus money held" message when the
        credit binds. Linked refunds, adjust callers, held money, the
        per-payment cap, the cancelled-order tax split and the
        balance-reevaluation skip are all unchanged.
   - `journey_refund_caps` intentionally unchanged: the per-payment
     remaining is a payment fact the client already computes locally;
     no new cap field is needed.
   - Privileges re-asserted and a final has_function_privilege check row
     for the function.

2. `components/RecordRefundModal.tsx`
   - Non-adjust prefill is `min(locked, selected payment remaining)` for
     unlinked refunds; linked refunds keep their action total.
   - `pickPayment` re-prefills for locked callers too, recomputing
     `min(locked, that payment's remaining)`.
   - Helper text: payment-bound locked amounts say "This is the most
     that can be refunded from this payment." instead of "A manager can
     change it."; credit-bound keeps the old line.
   - New line when allowed exceeds the selected payment's remaining on
     an unlinked refund: "$X can still be refunded from other payments
     on this order."

3. `components/journeys/JourneyWorkspace.tsx`
   - The overpayment banner now requires `!journey.cancelled_at`; the
     cancelled-order banner lost its overpayment suppression, so a
     cancelled order with money paid shows "The customer paid $X on this
     cancelled order. Refund them in your payment system, then record
     the refund here." The exchange-refund banner still suppresses it.
   - The rail button already stays while credit/allowed > 0 (payment
     pick refreshes), so after refunding one payment the next payment
     can be refunded without further change.

4. `lib/journeys/refundCaps.ts` - comment updated only: the locked
   amount is journey-level and the dialog binds it to the selected
   payment. No signature or logic change; `test_refund_caps.ts` mapping
   tests all still pass unmodified.

5. `supabase/tests/multi_payment_refund_check.sql` - covers:
   - cancelled, $2598 + $125: non-adjust wrong amount names the payment
     max, exact per-payment amounts record in order, the drained payment
     refuses while credit remains, nothing left at the end.
   - same shape, small payment first: wrong amount rejected on the
     payment-bound side, then the credit-bound message on the big
     payment, both exact refunds record.
   - adjust caller partial amount OK, over-cap probe rejected.
   - NOT cancelled overpaid ($100 due, $15 + $105 paid, $20 credit):
     credit larger than one payment refunds across payments, live order
     then refuses.
   - cancelled taxed two payments ($200 + $14 on $200 + $14 due): the
     201 proportional + remainder split still lands lifetime exactly on
     $200.00 merch / $14.00 tax.
   - caps output asserted against enforced values throughout.
   - Existing tests: grep across supabase/tests and scripts found no
     test pinning the old exact rule against a multi-payment scenario;
     the single-payment exact assertions in cancelled_refund_check and
     refund_caps_check (h) still hold (required = allowed there).

## Verification actually run here

- Ran: `npm run typecheck` (0 errors), `npm run build:verify`
  (compiled), `npx tsx scripts/test_refund_caps.ts` (all pass, no test
  updates needed), a per-`$$` parenthesis-depth scan of the migration
  (balanced), zero new em dashes.
- Could NOT run: any SQL. No Postgres in this environment; neither the
  migration nor the check file executed. Expected test values are
  hand-derived from the formula, not measured. Claude's harness run is
  the real verification.
- Dev server hot-reloaded, verified.
