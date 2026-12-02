# T4a manual test script (Instinct)

Client readers switched to amount due + PricingTotals. Dev server at
localhost:3000, TEST database with 190-194 applied.

Prerequisites per company:
- Provider set via Settings or SQL: MANUAL (company_tax_settings
  default_provider), or NONE for the NONE checks. Turning a company on
  via Settings now requires accepting the tax responsibility statement
  once (198); seeding via SQL bypasses the UI but not the server gate,
  so insert a company_tax_attestations row or call
  accept_tax_attestation first.

## A. Provider NONE (default today)

1. Open any unpaid order in the workspace. Financial rail shows
   Subtotal / Total / Paid / Balance due only. No Tax row, no fee
   rows, no chips, no "Not calculated".
2. Board: Record Payment on the same order. Remaining = price - paid.
   Overpay by any amount -> overpayment confirm uses the same number.
3. JourneyPeek (delivery day plan or call list): balance = price - paid.

## B. Order with no snapshot (provider MANUAL, tax not applied yet)

1. Financial rail shows a Tax row reading "Not calculated" plus the
   "Tax not set up" or "Not calculated" chip. Balance = price - paid.

## C. Snapshot with tax

1. Order priced $1,000 with a snapshot of $84.00 tax. Rail shows
   Subtotal $1,000.00, Tax $84.00 (expand: jurisdictions listed),
   Total $1,084.00, Paid, Balance.
2. Pay $1,000: stays Quoted with Balance $84.00. Pay $84: Sold,
   Tax locked (sale paid in full) chip appears.

## D. Snapshot with delivery fee

1. CO order with a Retail Delivery Fee snapshot: fee row shows its
   legal label and amount inside the totals. Total includes the fee.

## E. Stale snapshot

1. Edit a line item price on a snapshotted order. Rail shows
   "Order changed - tax needs recalculation" + Recalculate button.
2. Open Record Payment on the board for the same order: the silent
   recalc runs first; the balance shown uses the fresh amount due.
   If it stays stale, the amber note shows and payment still submits.

## F. Frozen

1. Fully paid order (C step 2): chip "Tax locked (sale paid in full)".

## G. Legacy sold order

1. Order sold before tax existed (no snapshot, state Sold or later):
   Tax row shows "-" with chip "Sold before tax tracking, no tax on
   file". Balance math identical to before.

## H. Waived / absorbed fee

1. Fee waived: fee row shows $0.00 + "Delivery fee waived"; total drops.
2. Fee absorbed: "Delivery fee absorbed by store"; total drops.
3. Exempt order with a charged fee: "(applies to exempt orders)" note.

## I. Returns (unchanged path)

1. Order with a committed return: Returned and Effective total rows
   appear between Total and Paid; Effective total = due minus returns.

## J. Fetch rate (T4a-2)

1. Open the network panel, filter on journey_tax_view, open one
   workspace. Expect at most 2 calls while opening (mount + strict
   mode double-run), then 0 per idle second.
2. Record a payment on the order: exactly 1 new call (newest event id
   changed). Edit a line price: 1 call per change, not per second.
3. Return actions / held actions / trial item rows still refire on
   every events-array change (pre-existing, T4a-2 report).

## K. Activity feed

1. On a provider-enabled company, tax events (exempt set, fee waived,
   freeze) appear as plain-language lines once the table read grant
   lands; until then the feed is unchanged.
