# T3b Step 1 - Refunds, returns and tax: read-only audit

No code changed. All line refs are to files under `supabase/migrations/` (server)
or the repo root (client). "Latest definition" means the last `create or replace`
in migration order; every function below is listed at its latest file.

## 0. The money model today

- `journey.price` = PRE-TAX line sum. Line guards freeze it
  (`guard_journey_line_item_mutation`, 185:1881); a RETURN never edits it
  (`returns.ts:3-5`).
- `journey_amount_due(p_journey_id)` = `price + tax_total_cents +
  sum(order_delivery_fees.charged_cents where voided_at is null)` / 100
  (193:1141-1172). `journey_amount_due_cents` wraps it in cents (194:50-58).
- `total_paid(p_journey_id)` = SUCCEEDED `deposit_received` +
  `payment_completed` amounts minus SUCCEEDED `payment_refunded` amounts,
  all from `journey_events.event_data->>'amount'` in dollars
  (097:38-68; latest def - 004:179 and 014:67 are older).
  **Important: `record_exchange_refund` writes no `journey_events` row,
  so exchange refunds are invisible to `total_paid` and every money
  derived from it.**
- Payments therefore already include tax (typed `payment_completed` when
  `total_paid + amount >= journey_amount_due_cents`,
  `record_payment_event` 194:800-810, `reconcile_payment_event`
  194:932-941, `reevaluate_journey_balance` 194:1022-1036,
  `derive_journey_state` 194:1093+ paid-in-full branch).

## 1. Function inventory (latest definition of each)

### Money received / paid math

- `total_paid(uuid) -> numeric`, 097:38-68. Security INVOKER, stable.
  Compares nothing to price; pure sum of event amounts.

- `stv_money_received_for_item(uuid) -> int`, 167:38-98 (only def).
  "Money received for one trial item" = (`total_paid` +
  `abs(sum(qty*unit_price) of exchange_line_role='credit' lines)`) *
  `item's line price / sum of merchandise lines` (roles null or
  'replacement'), rounded to cents; falls back to whole-journey received
  (lines 63-96). All pre-tax dollars. Caps `v_credit` in
  `quote_sleep_trial_action` (169:171-172) and `commit_sleep_trial_action`
  (169:343-344 RETURN, 169:509-510 EXCHANGE).

### Refund write paths

- `record_payment_refund(p_payment_id uuid, p_amount numeric,
  p_method text, p_reason text, p_reference text default null,
  p_action_id uuid default null) -> uuid`, 162:577-869 (latest;
  097:77 and 098:131 and 161:939 are older). Grants at 162:871-874.
  Where it compares money:
  * Linked (`p_action_id` set): locks the action; requires action in
    RETURN/EXCHANGE, COMMITTED, `refund_recorded_at is null`,
    `original_received_on` set, EXCHANGE also `replacement_delivered_on`
    (669-700). Non-adjust callers must pass exactly
    `v_action.refund_owed_cents` (702-707) - PRE-TAX cents.
  * Unlinked: `v_price` = `sleep_journeys.price` (724-726 - PRE-TAX);
    `v_net_cents` = `total_paid*100` (728); `v_effective_cents` =
    `price*100 - sum(refund_owed_cents over RETURN actions COMMITTED or
    COMPLETED)` floored at 0 (729-737); `v_credit_cents` =
    `net - effective` (738); `v_allowed_cents` = `credit -
    held_return` (739). Non-adjust must pass exactly `v_allowed_cents`
    (749-752); adjust callers capped at `net - held_all` (753-755).
    **`v_effective_cents` uses the pre-tax price, not
    `journey_amount_due_cents` - this is the cap Zach flagged.**
  * Per-payment cap: `v_already_refunded + p_amount <= payment.amount`
    (759-770). The payment amount includes tax, so the cap does not
    itself block tax refunds.
  * Writes `journey_events` type `payment_refunded` with
    `refunds_payment_id` + optional `action_id` in `event_data`
    (775-796); stamps `refund_*` on the action (800-807); writes a
    `written_sale_adjustments` row of `-least(p_amount, committed)` with
    `adjustment_type='refund'` (831-858) - subtracts the WHOLE refund
    including any tax share from the pre-tax committed amount;
    calls `reevaluate_journey_balance(j, false)` +
    `evaluate_journey_inventory(j)` (864-865).

- `void_payment_refund(p_refund_event_id uuid, p_reason text) -> uuid`,
  164:693-884 (latest). COMPLETED linked action delegates to
  `reopen_sleep_trial_action` (738-747); COMMITTED un-stamps into
  `refund_history` (764-803); VOIDEDs the event (805-808); writes a
  `written_sale_adjustments` reversal of exactly the amount the original
  'refund' adjustment took (819-835+). No amount cap - it reverses
  whatever was recorded.

- `record_exchange_refund(p_action_id uuid, p_method text,
  p_amount_cents integer, p_reference text) -> void`, 162:883-1017
  (only def). Method whitelist at 944-946
  (card|cash|check|store_credit|none). Amount must equal
  `refund_owed_cents` unless `payments.adjust_refund_amount` + reference
  (952-959). **Writes NO `journey_events` row and NO
  `written_sale_adjustments` row - only the action stamp + audit +
  interactions.** Consequence: exchange refunds do not reduce
  `total_paid`, `credit`, `money_received`, or the written-sale ledger,
  and the commission clawback trigger (which watches `payment_refunded`
  inserts) never sees them - exchange clawback is handled separately by
  `commission_clawback_for_exchange` at completion instead.

- `void_exchange_refund(p_action_id uuid, p_reason text) -> void`,
  164:1339-1448+. COMPLETED delegates to `reopen_sleep_trial_action`
  (1373-1376); COMMITTED snapshots into `refund_history` and clears
  stamp columns (1400-1425).

- `reopen_sleep_trial_action(p_action_id uuid, p_reason text) -> void`,
  164:409+. The COMPLETED void path; internally voids the linked
  `payment_refunded` event (declares `v_refund journey_events`) and
  reverses its written-sale adjustment.

### Return / exchange money computation

- `quote_sleep_trial_action(uuid, text, uuid) -> jsonb`, 169:70-261
  (latest; 167:109 older). `v_credit_cents` = `least(fee_basis_cents,
  stv_money_received_for_item)` (171-172). `v_net` = replacement + fee -
  credit (190-192). `refund_owed_cents` = `greatest(-v_net, 0)` (255).
  Comment at 188-189: "net = replacement + fee - credit (other fees /
  tax are added later on the record; quote assumes zero)".
- `commit_sleep_trial_action(uuid) -> uuid`, 169:246-739+.
  RETURN branch: `refund_owed_cents = greatest(v_credit - v_locked_fee,
  0)` (416) - credit minus restocking fee, PRE-TAX.
  EXCHANGE branch: `v_pos_total` = replacement + fee + other_fees
  (568-570); `v_credit_line` = `least(v_credit, v_pos_total)` (571);
  `refund_owed_cents = greatest(-v_net, 0)` (711); inserts child journey
  + flagged lines (roles 'replacement', 'exchange_fee', 'other_fees',
  'credit') (628-673).
- `stv_return_fee_from_exception(uuid, text, int, int) -> jsonb`,
  169:6-64. Restocking fee from exceptions; fee capped at credit.
- `receive_returned_unit(uuid, uuid, date) -> uuid`, 162:41-270.
  Physical receipt into quarantine + inspection row; stamps
  `original_received_on`; NO money math.
- `void_returned_receipt(uuid, text) -> uuid`, 164:884+. Undoes receipt.
- `cancel_sleep_trial_action(uuid, text) -> void`, 162:273-392.
  Blocks if `refund_recorded_at` set or `original_received_on` set
  (318-322 area), or `total_paid(child) > 0` (340-344); cancels the
  child journey via `journey_cancelled` event (351-361).
- `stv_action_complete_block_reason(sleep_trial_actions) -> text`,
  162:1211-1241. Refund milestone: `refund_owed_cents > 0 and
  refund_recorded_at is null` blocks completion (1237-1240).
  **Child balance check is PRE-TAX: `total_paid(v_child.id) <
  v_child.price` (1234-1237)** - if an exchange child ever carries tax
  this compare must move to `journey_amount_due_cents`.
- `stv_try_complete_sleep_trial_action(uuid, uuid) -> boolean`,
  162:1252. Calls the block-reason then completes + closes the item.

### Tax read/compute (relevant to refunds)

- `order_tax_snapshots` (192:159-186): `tax_total_cents`,
  `frozen_at`, `exempt`, `manual_override jsonb {rate_bp,...}`,
  `status`, `inputs_hash`.
- `order_tax_lines` (192:191-220): per jurisdiction/charge_type/group;
  `rate_bp` (numeric since 195), `taxable_cents`, `tax_cents`;
  charge_type null = GOODS aggregate.
- `order_line_tax` (192:222-233): **per-LINE tax allocation,
  largest-remainder, sums exactly to order_tax_lines; audit/display
  only today - nothing reads it for refunds.**
- `order_delivery_fees` (191:123-143): `amount_cents`,
  `charged_cents`, `waived`, `absorbed`, `voided_at`, `voided_reason`.
- `order_tax_events` (192:267-284): append-only, `action` free text -
  a 'REFUND' audit action needs no constraint change.
- `apply_order_tax_core(uuid,jsonb,text,jsonb,date)`, 194:227+.
  Fee sync inside: voids fees `ORDER_EXEMPT` (850-855), `NOT_ELIGIBLE`
  (889-894, 916-919), `STOP_CANCELLED` (921-924), `STOP_SUPERSEDED`
  (925-938). **Fee voiding only happens when this sync runs -
  `journey_cancelled` does not call it.**
- `order_tax_inputs(uuid)`, 193:140-180: line items EXCLUDE
  `exchange_line_role is not null` (line 180) - every exchange child
  line is flagged, so child tax inputs are empty.
- `try_freeze_order_tax(uuid)`, 194:139-214: freezes on Sold;
  `EXCHANGE_CHILD` skip for `sale_kind='EXCHANGE'` (153-168).
- `mark_order_tax_stale()` trigger, 194:665-690: watches
  `journey_line_items` column changes only; skips frozen snapshots.
  Refunds/returns never touch it. A committed return leaves the
  snapshot (and `tax_total_cents`) at the FULL original amount - the
  returned line's tax stays in the authoritative total.
- `waive_delivery_fee(uuid, text)`, 193:1500-1540: sets `charged_cents=0`
  + `FEE_WAIVED` event; moves no money (no refund side).
- `journey_financial_fingerprint(uuid)`, 194:708-729: price +
  total_paid + due-cents (when they differ).

### Commission / written sales (clawbacks)

- `trg_clawback_refund()` + trigger `trg_zz_clawback_refund`
  AFTER INSERT on `journey_events` WHEN type=`payment_refunded` and
  outcome=`SUCCEEDED` (185:870-925) ->
  `commission_clawback_for_refund(uuid)` (185:419-595):
  * `v_refund_cents` = event amount*100 (451-452).
  * Linked RETURN: `share_bp = refund / unit's COMMISSION revenue_cents`
    (474-494).
  * Unlinked: `share_bp = refund / journey's total COMMISSION
    revenue_cents` (503-521), spread per entry, capped 10000.
  * Linked EXCHANGE refunds via `record_payment_refund` are explicitly
    skipped (471-474) - exchange clawback is separate.
  * `revenue_cents` is PRE-TAX sale revenue. A refund that includes tax
    inflates `share_bp` beyond the merchandise share - up to a full
    100% clawback on a partial merchandise refund.
- `trg_clawback_refund_void` on outcome -> VOIDED (185:927-983) ->
  `commission_void_clawbacks` (185:670-752).
- `commission_clawback_for_exchange(uuid)`, 185:597-666:
  `share_bp = (original_credit - exchange_fee) / fee_basis_cents`
  (pre-tax action fields; no payment reads).
- `spiff_reverse_for_action(uuid)`, 185:754-869: on COMPLETED action,
  full reversal of SPIFF entries on that line (FULL_RETURN mode only);
  no payment reads.
- `written_sales`/`written_sale_adjustments`: refund adjustment
  `-p_amount` clamped to committed (162:831-858); cancel adjustment
  `-committed` (194:1137-1176). All pre-tax dollars by design - any
  tax share inside `p_amount` would double-reduce committed revenue.

## 2. Answers

### Q1. Max refundable amount today + "money received"

Three caps, in order of application in `record_payment_refund`
(162:577-869):
1. **Linked refund**: exactly `sleep_trial_actions.refund_owed_cents`
   (= item credit minus restocking fee, PRE-TAX) for callers without
   `payments.adjust_refund_amount` (162:702-707).
2. **Unlinked refund**: non-adjust callers must pass exactly
   `v_allowed_cents = max(net_paid - max(price*100 - RETURN_owed,0),0)
   - held_return` (162:724-752). Adjust callers capped at
   `net_paid - held_all` (162:753-755). The effective total is the
   PRE-TAX price - never updated for tax.
3. **Per-payment cap**: cumulative refunds against one payment ≤ that
   payment's amount (162:759-770). Payments include tax, so this cap
   already tolerates tax-inclusive refunds.

"Money received" (167): `stv_money_received_for_item` (167:38-98) =
pro-rata share of `total_paid + |exchange credit lines|` by the item's
line price over the merchandise total; whole journey when the item has
no line. All pre-tax. It caps the return/exchange credit so you can
never credit back more than was actually paid for that item.

### Q2. Scenarios

**(a) Full return of a fully paid, frozen order.** Today: return commits
with `refund_owed = fee_basis - fee` (pre-tax sale price). Linked refund
must be exactly that (162:702-707) - the tax share is NOT in the owed
amount, so the customer is shorted the tax on the return card. It comes
back only by accident: after the linked refund, the server's unlinked
cap computes `effective = price - all_RETURN_owed = 0`, so the residual
credit = remaining net paid (which IS the tax + fees) becomes a second
"credit due" refund. Wrong attribution, an extra manual step, and the
remittance side still shows full `tax_total_cents` on the frozen
snapshot - nothing reduces collected tax for the returned goods.

**(b) Return of one of two mattresses.** Same shape: linked refund =
item's pre-tax credit; the order's total tax (on BOTH mattresses) stays
in `effective`'s gap and becomes an unlinked "credit" that a non-adjust
caller must take as exactly (net - remaining effective). Works
arithmetically but refunds the kept item's tax too early and leaves the
money un-attributed to either item.

**(c) Return with a restocking fee.** `refund_owed = credit - fee`
(169:416). The fee is kept revenue with no tax treatment anywhere -
the snapshot still carries tax computed on the full original base,
including the now-retained fee share and the returned item's share.
Whether a restocking fee is taxable is a rules question the current
model can't even express (the RETURN branch writes no fee line item
anywhere - the fee exists only as a subtraction inside the action row).

**(d) Cancel an unsold order with a deposit paid.** `derive_journey_state`
's `journey_cancelled` branch (194:1125-1198) sets `cancelled_at`,
completes follow-ups, zeroes the written sale, cancels delivery stops -
and touches neither payments nor the tax snapshot. Server unlinked cap:
`effective = price - 0 = full price`, `credit = deposit - price <= 0`,
so a non-adjust caller gets "No refund is due on this order." - deposit
refunds on cancelled orders ALREADY require `payments.adjust_refund_amount`
today (adjust cap = `net_paid - held`, which allows the deposit back).
Pre-existing behavior, unchanged by tax, but worth noting: the
client's own credit display (`JourneyWorkspace` 1066-1071) uses the
due-based effective total and would show the deposit as credit due
while the server refuses it for non-adjust callers.

**(e) Overpayment refund.** THE flag: `v_effective_cents` uses
`price*100` pre-tax (162:724-737). On a taxed order paid exactly to due,
`credit = net - price = tax + fees` - the server thinks there's credit
due equal to tax+fees even when nothing is owed back, and demands that
exact amount from non-adjust callers. The client meanwhile computes
credit against `dueCents` (`JourneyWorkspace` 1044-1051) and would show
$0 credit due - the two disagree by exactly tax+charged fees.

**(f) Frozen vs not frozen.** Nothing in any refund path reads
`frozen_at`, `status`, `exempt`, or `manual_override`. A refund is pure
money. The only indirect effect: unfrozen snapshots can still go stale
(`mark_order_tax_stale`, 194:665-690) and recalc; frozen ones cannot.
For refund math the only sane source of "tax actually collected" is the
frozen (or current) snapshot's `order_tax_lines`/`order_line_tax` -
which exists but is unused by refunds.

**(g) Exchange with a price difference.** Exchanges are doubly off-grid:
(i) `order_tax_inputs` excludes ALL `exchange_line_role` lines
(193:180) - the parent keeps its original tax and the child's lines are
all flagged so a child computes zero/NOT_CONFIGURED, and
`try_freeze_order_tax` skips exchange children outright (194:153-168).
"Tax hand-entered on exchanges" per Zach - there is no exchange tax at
all yet. (ii) `record_exchange_refund` writes no `journey_events` row
(162:883-1017), so the cash refund never reduces `total_paid`, credit,
or written sales - the parent's money-received stays high and the
unlinked-refund cap never sees it. (iii) `refund_owed_cents` is
pre-tax credit-vs-pos-total. When exchange tax lands, all three need
revisiting together.

**(h) Colorado RDF refund on cancel/return.** `order_delivery_fees`
voids only inside `apply_order_tax_core`'s fee sync (`STOP_CANCELLED`,
`NOT_ELIGIBLE`, `ORDER_EXEMPT`, `STOP_SUPERSEDED`; 193:850-938) and that
sync only runs on apply - `journey_cancelled` (194:1180-1187) cancels
the stops but never calls the sync, so the charged fee lingers in
`journey_amount_due` until the next apply. There is no fee-specific
refund path; once voided, the fee simply stops counting in due and the
money can only come back through the generic refund flow - which, per
(e), computes credit against the pre-tax price anyway. `waive_delivery_fee`
(193:1500-1540) zeroes the charge but also moves no money.

**(i) Refund to a different method.** `record_payment_refund` takes
`p_method` as free text (no server whitelist; the client offers
`PAYMENT_METHOD_OPTIONS` in `RecordRefundModal` 243-255). Only
`record_exchange_refund` whitelists methods (162:944-946, incl.
`store_credit` and `none`). No tax interaction - but if tax share is
ever reported per refund, the method split matters for audit only.

### Q3. Linkage

- Refund -> payment: `event_data->>'refunds_payment_id'` (162:778).
- Refund -> action: `event_data->>'action_id'` (162:782-785) +
  `sleep_trial_actions.refund_*` stamp columns + `refund_history`
  snapshots on void (164:772-790).
- Refund -> line item: **none.** Refund amounts are order-level
  (event) or action-level (one action = one trial item).
  `sleep_trial_items.line_item_id` chains action -> line -> would-be
  `order_line_tax` rows, which is exactly the link needed to compute a
  per-line tax share - the data exists, no code reads it.
- `order_line_tax` (192:222-236): per-line, per-jurisdiction,
  largest-remainder allocation - purpose-built for this, currently
  audit-only.

### Q4. Client surfaces showing/limiting refund amounts

- `lib/journeys/returns.ts` (whole file): `returnedCreditCents` (15-28),
  `effectivePrice` (32-37), `heldReturnCents` (93-108),
  `allowedCreditCents` (112-116), `refundLockedAmountCents` (122-133),
  `heldActionCents` (157-171), `unlinkedRefundCapCents` (176-181) -
  every helper compares against pre-tax cents.
- `lib/journeys/paid.ts`: `refundableCentsOnPayment` (37-52),
  `refundablePaymentEvents` (55-64), `pickRefundPayment` (69-90).
- `components/RecordRefundModal.tsx`: shared dialog; `lockedAmountCents`
  (48), `serverCapCents` (81), per-payment `maxCents` (89); amount is
  order-level dollars only.
- `components/journeys/JourneyWorkspace.tsx`: `effectiveTotal =
  dueCents - returnedCreditCents` (1040-1052 - already due-inclusive,
  diverges from the server's pre-tax effective); `creditCents`
  (1066-1071); `creditRefundPick` (1076-1086); `heldCents`/`allowedCredit`
  (1092-1093); `refundServerCapCents` (1102-1109); Financial rail
  refund button ~3938.
- `components/JourneyActivity.tsx`: per-payment refund button (~659),
  `RecordRefundModal` at 1048-1076 with `allowedCreditCents` cap and
  linked `pendingReturn` defaults.
- `components/ExchangeMilestoneCard.tsx`: return refund opens the shared
  modal with a payment picker (336-345); exchange refund uses
  `recordExchangeRefund` with `refundAmount` state (133, 504, 1143).
- `components/ReturnStartModal.tsx:149`: `quote.refund_owed_cents`
  display.
- `components/SleepTrialSection.tsx:1270-1276`: exchange
  `refund_owed_cents` display.
- `app/board/page.tsx:641`: `payments.adjust_refund_amount` gate.
- `REFUNDS_TAX_READY` (`lib/journeys/tax.ts:17`, = false): read ONLY in
  `components/TaxSettings.tsx:272` for the amber warning under the
  provider radio. Nothing in any refund path reads it - it's a pure
  display flag awaiting the refunds slice.

### Q5. Commission clawback keys

`commission_clawback_for_refund` (185:419-595) keys on the refund EVENT
amount vs COMMISSION `revenue_cents` (pre-tax sale revenue):
- linked RETURN: `refund / unit revenue` (474-494);
- unlinked: `refund / total COMMISSION revenue` (503-521), capped
  10000 bp.
If refund amounts grow to include the tax share, `share_bp` inflates -
a partial merchandise refund could claw back 100% of commission.
`commission_clawback_for_exchange` uses action credit/fee fields only
(no payment reads - safe). `spiff_reverse_for_action` reverses whole
SPIFF entries (safe). `written_sale_adjustments` subtract the FULL
refund amount from committed revenue (162:845-853) - with tax inside,
committed revenue drops below the true pre-tax remainder; the void
reversal mirrors it, so the over-reduction is at least self-consistent.
Clawback/written-sales must stay pre-tax per the spec, so the refund's
merchandise share (not the whole amount) is what they should see.

### Q6. Proposal (do not build)

Compute the tax share of each refund from `order_line_tax` per
jurisdiction, attached to the action's line items:

- For a linked return: the trial item's `line_item_id` -> its
  `order_line_tax` rows -> per-jurisdiction `tax_cents` = that line's
  tax. Refund owed = merchandise (credit - fee, unchanged) + tax share.
- Per jurisdiction, cap lifetime refunded tax at that jurisdiction's
  `order_tax_lines.tax_cents` for the refunded lines; carry a running
  remainder so multiple partial refunds converge and never exceed
  collected tax (remainder to the last refund).
- Record the split on the refund event: `event_data.tax_cents`,
  optionally `tax_by_jurisdiction jsonb`, for audit + a
  `order_tax_events` 'REFUND' row (action is free text, no constraint).
- `record_payment_refund` computes owed as merchandise + tax share
  instead of bare `refund_owed_cents`; the written-sales adjustment and
  `commission_clawback_for_refund` use only the merchandise share.

Edge cases: restocking-fee taxability (is the kept fee taxable revenue?
needs a rules answer, and the RETURN branch writes no fee line today);
fee refunds (RDF) - treat as their own refundable bucket, not line tax;
multiple partial refunds - running remainder per jurisdiction;
rounding drift - allocate per-line exact `order_line_tax` cents rather
than recomputing rates; exempt orders - `exempt=true` means zero tax to
refund; orders with no snapshot - no tax share, merchandise only;
MANUAL override - `order_tax_lines` already carry the override rate and
final cents, so the per-line cents are correct by construction;
unfrozen/stale snapshots - read the frozen snapshot when frozen,
otherwise current, and consider locking the snapshot at first
tax-bearing refund; exchange children - no tax exists there yet
(`exchange_line_role` excluded), so exchange refunds stay
merchandise-only until the exchange-tax slice; cancelled orders -
deposit refunds have no returned lines, so tax share should ride on
"cancelling the sale" semantics: refund the whole payment, treat the
sale as voided (and the snapshot's tax as never collected - a remittance
question, see Q7).

### Q7. Unsure points + minimal change set

Unsure:
1. Whether the unlinked "credit due" being computed against pre-tax
   `price` (162:724-737) is merely stale pre-T4a code or an intentional
   simplification - either way it must move to amount due, and that
   changes the exact-amount errors users see.
2. Whether `journey_amount_due` should itself subtract return credits
   (today returns only lower the effective total in refund-cap math and
   client display; the canonical due never drops) - a spec question,
   bigger than refunds.
3. Whether refunding collected tax to the customer should pair with a
   tax-liability adjustment (amended snapshot/remittance credit).
   Schema has no concept of "tax refunded" - needs Zach's policy call.
4. Whether deposit refunds on cancelled orders being adjust-only is
   intended (current server behavior; predates tax).
5. Whether restocking fees and the RDF are taxable in each state -
   rules question, not a code question.
6. `record_exchange_refund` writing no journey_event looks deliberate
   (exchange clawback is separate) but leaves `total_paid` overstated
   after the refund - is there a downstream reader that compensates?
   I did not find one.
7. `stv_action_complete_block_reason`'s child balance compares
   `total_paid < child.price` pre-tax (162:1234-1237) - harmless only
   while exchange children are untaxed.
8. `order_tax_events` has no client read path and no refund action -
   audit-only for now.

Functions that would need to change (smallest safe set):

| Function | File:line | Why | Defaults/overloads to watch |
|---|---|---|---|
| `record_payment_refund` | 162:577 | owed = merch + tax share; unlinked cap vs due not price; written-sales adjust by merch share only | **2 default params** (`p_reference`, `p_action_id`) - new params must default or old overload dropped explicitly |
| `quote_sleep_trial_action` | 169:70 | owed preview gains tax share | no defaults |
| `commit_sleep_trial_action` | 169:246 | stamp a `refund_tax_cents` field alongside `refund_owed_cents` (or fold tax into owed with a merch split recorded) | no defaults |
| `record_exchange_refund` | 162:883 | eventually needs the same tax-share math + probably a payment event | no defaults; separate RPC, no overload |
| `void_payment_refund` | 164:693 | reverse the tax-share bookkeeping (refunded-tax ledger/remainder) | no defaults |
| `void_exchange_refund` | 164:1339 | same | no defaults |
| `reopen_sleep_trial_action` | 164:409 | COMPLETED void delegates here - same reversal | no defaults |
| `commission_clawback_for_refund` | 185:419 | claw back on merch share only, not full refund | no defaults |
| `stv_action_complete_block_reason` | 162:1211 | child balance vs `journey_amount_due_cents` once children are taxed | takes the row type, no defaults |
| `order_tax_event` / `order_tax_events` | 193:73 / 192:267 | add 'REFUND' audit action | action is free text - no constraint change |
| `apply_order_tax_core` fee sync | 194:227+ (body from 193:840+) | fee void on journey cancel is lazy today | signature fixed; adding a `sync` call on `journey_cancelled` is in `derive_journey_state` instead |
| `reevaluate_journey_balance` | 194:987 | `p_release_inventory` default exists; no signature change needed | 1 default param |

Client: `returns.ts` helpers, `paid.ts` (unchanged - money is money),
`RecordRefundModal` (show "includes $X tax"), `JourneyWorkspace`
credit/balance math alignment with the server's new due-based cap,
`ExchangeMilestoneCard`, `REFUNDS_TAX_READY` flag flip in
`lib/journeys/tax.ts` once ready.
