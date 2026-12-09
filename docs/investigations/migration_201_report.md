# Migration 201: cancelled-order refunds - build report

## STEP 1 answers (read-only investigation)

### a. Live definitions and free migration number

- `record_payment_refund`: live definition is in
  `supabase/migrations/196_tax_aware_refunds.sql:265-640` (196 is the
  highest-numbered file that defines it; earlier definitions at 097, 098,
  161, 162 are all superseded).
- `journey_refund_caps`: live definition is in
  `supabase/migrations/197_journey_refund_caps.sql:23-137` (only ever
  defined there).
- 201 is the next free migration number (highest existing: 200).

### b. Live math: effective total, split, cap

- Effective total (196:438-457, mirrored 197:79-98):
  `effective = greatest(journey_amount_due_cents - sum over
  COMMITTED|COMPLETED RETURN actions of (refund_owed_cents + its tax
  share), 0)`. The tax share is the ledger value once the action is
  refunded, the computed `return_refund_breakdown` value while pending.
- Merchandise/tax split of a refund: only LINKED refunds carry tax.
  merch = the action's `refund_owed_cents`; tax = proportional share per
  line per jurisdiction from `return_refund_breakdown` (196:170-237),
  with a remainder rule: when cumulative merchandise refunded on a line
  reaches the line total, all remaining tax goes with the refund
  (196:219-229). Unlinked refunds get `tax_cents = 0` and are all
  merchandise (196:507-512).
- Cap: credit = `net_paid - effective`; a non-adjust caller must pass
  exactly `credit - held_return` and is rejected when that is <= 0; an
  adjust caller may pass anything <= `net_paid - held_all`
  (196:458-475). Separately, refunds against one payment cannot exceed
  what was paid on it (196:478-490).
- What "effective total = 0" does to the split: nothing by itself - the
  split code is independent. On a cancelled taxed order an unlinked
  refund would still stamp all-merchandise, which would overstate the
  merchandise share to commission clawback and written sales. That is
  why 201 adds a journey-level tax split for cancelled orders only.

### c. Delivered journeys and un-cancelling

- Server: `record_journey_event` whitelists `journey_cancelled` with no
  state or delivered guard (183:70-78); the cancel trigger only stamps
  `cancelled_at` (194:1125-1184). So yes, a delivered journey can be
  cancelled - nothing prevents it in code or SQL.
- Un-cancel: none. No code path or migration sets `cancelled_at = null`.
  Cancel is one-way.

### d. Underpaid cancelled order - balance surfaces (report only)

- Workspace balance: already nulled - `cancelled_at` nulls the displayed
  balance (`JourneyWorkspace.tsx:1212-1218`), so no red Balance due.
- "Unresolved payments" is a payment-reconciliation concept (unreconciled
  payment events on the board, `app/board/page.tsx:174,437`), unrelated
  to balance or cancellation - unaffected.
- Follow-ups: the cancel trigger completes all open `follow_ups` rows
  (194:1132-1135). Follow-ups are only created on payment and
  reconciliation events, so nothing regenerates collect-payment
  follow-ups for a cancelled order.
- Found during this step (fixed inside 201): `reevaluate_journey_balance`
  does NOT guard on `cancelled_at` (194:987-1084). Every refund calls it,
  so a refund on a cancelled order would flip current_state Sold -> Quoted
  and write a `line_items_changed_balance_due` event. 201 skips the call
  for cancelled journeys inside `record_payment_refund` (the only new
  path); `evaluate_journey_inventory` already self-guards (194:1389).

### e. Commission, tax report, other consumers (report only)

- Commission: only SPIFF entries auto-reverse at cancellation
  (178:799-944, trigger trg_zz_spiff_cancel_reverse). Regular COMMISSION
  entries are NOT reversed at cancel - the refund clawback trigger
  (trg_zz_clawback_refund -> `commission_clawback_for_refund`, 185:920)
  is what claws them back, and it reads `merchandise_cents` first
  (196:688-690). So the refund doing the clawback is by design, and the
  merchandise/tax split being right matters: all-merchandise would
  over-claw back by the tax amount.
- Written sales: committed amount is zeroed at cancel via a
  'cancellation' adjustment (194:1139-1169). The refund path clamps its
  adjustment at `greatest(prev_committed, 0)` (196:613-629), so a
  cancelled-order refund writes no written-sale adjustment - correct.
- Tax report surface: `order_tax_events` REFUND rows and
  `order_tax_refunds` ledger rows are written only for LINKED refunds.
  Unlinked cancelled-order refunds carry `tax_cents` /
  `merchandise_cents` on the refund journey event but write no tax event
  or ledger rows - identical reporting surface to all other unlinked
  refunds. Noted as a known limitation, consistent with existing
  behavior.

None of the STEP 1 answers break the plan. The one real interaction
found (balance re-evaluation on a cancelled journey) is handled inside
the migration.

## What was built

1. `supabase/migrations/201_cancelled_order_refunds.sql`
   - `record_payment_refund`: verbatim copy of the live 196 definition
     with three targeted changes:
     a. unlinked branch computes `v_effective_cents = 0` when the
        journey's `cancelled_at` is not null, so credit = net paid;
     b. new journey-level tax split for cancelled orders only:
        proportional share `round(amount * tax_charged / amount_due)`
        capped at tax still held, plus the remainder rule - once
        cumulative merchandise refunded reaches the non-tax basis
        (amount due minus tax charged), the refund takes all remaining
        collected tax. Lifetime refunded merch/tax is read from the
        refund events' own `merchandise_cents`/`tax_cents` keys, with
        pre-196 events treated as all merchandise (the same convention
        `commission_clawback_for_refund` uses). Result: the split always
        sums to the refund amount and cumulative tax refunded never
        exceeds tax charged;
     c. `reevaluate_journey_balance` is skipped for cancelled journeys
        so the refund cannot flip the state to Quoted or write a
        balance-due event.
   - Held-money rules unchanged: open COMMITTED returns and exchanges
     still reduce `allowed` and the adjust cap on cancelled journeys.
   - Permission rules unchanged: non-adjust callers must pass exactly
     `allowed`; adjust callers may pass less, up to `net - held`.
   - `journey_refund_caps`: verbatim copy of live 197 with the same
     `cancelled_at -> effective = 0` conditional, so client caps always
     agree with the RPC.
   - Privileges re-asserted on both functions (revoke public+anon, grant
     authenticated) with a final `has_function_privilege` check row.
   - Both functions keep `set search_path = public`.

2. `app/board/page.tsx` - the cancel dialog line now reads:
   "The customer has paid $X. Cancelling does not refund them: after you
   cancel, record the refund on the cancelled order." No panel name.
   Nothing else changed client-side: with caps returning
   `credit_cents > 0` on cancelled orders, the rail "Record refund"
   button and the per-payment button in the activity feed appear by
   themselves (their existing conditions are `creditCents > 0` /
   `allowedCents > 0`), so no client patch was needed.

3. `supabase/tests/cancelled_refund_check.sql` - throws-on-failure DO
   block covering all required cases:
   - cancelled + exactly paid: caps credit/allowed = full payment;
     non-adjust smaller amount rejected, exact amount records; split
     all-merchandise on untaxed; second full refund rejected; no
     balance-due event written.
   - cancelled + underpaid ($200 deposit on $652.40): credit = $200,
     exact refund records, drained order rejects more.
   - cancelled + overpaid ($120 on $100): whole $120 is credit (was $20
     before).
   - cancelled + taxed ($200 + $14 = $214): full refund stamps
     merchandise $200.00 + tax $14.00, summing exactly, tax equal to
     collected.
   - partial refunds on a taxed cancelled order: $100 then $114 by an
     adjust caller; proportional then remainder rule lands lifetime tax
     exactly at $14.00 and merchandise at $200.00; an over-remaining
     refund is rejected.
   - non-adjust must pass the exact full amount; adjust caller may pass
     less.
   - cancelled journey with a COMMITTED return holding $50: credit $200,
     held $50, allowed $150, full refund rejected, $150 records.
   - non-cancelled exactly-paid order: caps and rejection identical to
     before (regression); the existing tax_refund_check and
     refund_caps_check files cover the rest of the pre-201 surface and
     are unchanged.
   - journey_refund_caps output asserted against the enforced values in
     every case.

4. `scripts/ttr_ping.ts`, `scripts/ttr_probe.ts` - one-character fix
   (`key!`) each; the uncommitted TTR probe scripts had a
   `string | undefined` typecheck error unrelated to this task that was
   failing the repo-wide typecheck. Still uncommitted.

## Verification

- `npm run typecheck`: clean (0 errors).
- `npm run build:verify`: compiled successfully.
- `scripts/test_refund_caps.ts`: all client cap-mapping checks pass;
  no client test asserted the old cancelled-order behavior, so none
  needed updating.
- Em dashes: none added.
- The SQL check file cannot run here (no Postgres); it is written for
  the same rollback-harness pattern as tax_refund_check.sql and will be
  exercised by Claude's real-Postgres run before install.
- Dev server hot-reloaded, verified (localhost:3000 returns 200).

## Not done

- Nothing committed; nothing installed.
- Per-jurisdiction attribution of unlinked cancelled-order refunds is
  not tracked (unlinked refunds write no order_tax_refunds rows by
  design); only the event-level merchandise/tax split is recorded.

## Fix-up pass (after Claude's harness run)

Three defects fixed:

1. `201_cancelled_order_refunds.sql` - one extra closing parenthesis in
   the lifetime-refunded select (was `0))), 0)`, now `0)), 0)`). Both
   function bodies were re-checked for paren balance after the fix
   (a per-`$$`-block depth count over the file: both return to depth 0
   with no negative dips). No other unbalanced constructs found.
2. `cancelled_refund_check.sql` journey 6 - reordered: the payment and
   the journey_cancelled event are now inserted before the COMMITTED
   return action, since `stv_guard_exchange_journey_cancel` (091:649-655)
   refuses to cancel a journey that is the parent of any COMMITTED
   action. Answer to the reachability question: NO - a return or
   exchange cannot be started on an already-cancelled journey. Two
   guards make it unreachable: cancelling voids every non-closed trial
   item (`stv_on_journey_cancel` -> `stv_void_trial_items`, 069:768-794),
   and commit requires an active trial item ("This mattress's trial is
   not active"). Conversely a COMMITTED action blocks cancellation, so
   the held-money-on-cancelled state cannot arise through the app or any
   RPC; the case is kept as a defensive check with a comment saying so.
3. `refund_caps_check.sql` section (h) - updated to the new behavior:
   net 1000 / due 5000 unchanged, effective 0, credit 1000, allowed
   1000, adjust cap 1000; the non-adjust caller refunds exactly 10.00,
   a 9.99 short refund is exact-amount rejected, and the owner 10.01
   over-cap probe is still rejected. Every other file in supabase/tests
   and scripts was grepped for "cancel": the only assertion encoding
   the old cancelled-refund behavior was this section (h). Other hits
   are unrelated (ready_alert_check excludes cancelled journeys from
   the alert; tax_calc_check voids a cancelled stop's fee;
   test_complete_fulfillment.ts checks pickup cancel warnings).

## What could actually be verified here

- Ran: `npm run typecheck` (clean), `npm run build:verify` (compiled),
  `npx tsx scripts/test_refund_caps.ts` (all client cap-mapping checks
  pass), and a mechanical parenthesis-balance scan of both $$ bodies in
  the migration file.
- Could NOT run: any SQL. No Postgres is available in this environment,
  so neither the migration nor cancelled_refund_check.sql /
  refund_caps_check.sql executed here. No assertion in those files is
  claimed as passing; they are written for Claude's harness. The j5
  expected numbers (654/9346 then 746/10654, landing on 1400/20000) are
  hand-computed from the same formula the code implements, not measured.
