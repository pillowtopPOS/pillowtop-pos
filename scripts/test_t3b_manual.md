# T3b step 3b manual test -- server refund caps and the tax split

Run on localhost:3000 as owner/admin unless a step says otherwise.
Migrations 196 and 197 must be installed. These checks prove the client
shows the server's numbers: it never computes a cap or a tax share.

Setup: one order taxed with three manual rates - CO STATE 2.9%, CO CITY
4.5%, CO STATE special district 8.875% (all GOODS, three jurisdiction
rows in Settings > Tax). Order: one mattress line, $123.45, delivery to
a CO address. Wait for the tax snapshot (Recalculate if needed) -> Tax
row shows $20.10, Amount due $143.55. Pay the full $143.55.

Per-jurisdiction math: 123.45 x 2.9% = $3.58, x 4.5% = $5.56,
x 8.875% = $10.96. Total tax $20.10.

## A. Full return, no fee
- [ ] Before starting the return: the Financial rail shows "Paid in
      full" and NO credit-due banner or Record refund button (the old
      bug showed a $20.10 "credit" here). journey_refund_caps must
      report allowed_cents = 0.
- [ ] Sleep Trial > the mattress > Start return -> quote shows Sale
      price $123.45, Restocking fee $0.00, Refund to customer $123.45,
      and the line "Tax on this item is refunded with the payout."
- [ ] Commit the return, mark the original received.
- [ ] Open the refund dialog (return card or Financial rail): the
      amount is locked to $143.55. Above it: Merchandise $123.45, Tax
      $20.10, Total $143.55, and under the amount "Includes $20.10 tax."
- [ ] Tap the Tax row: the jurisdiction list expands (three rows:
      $3.58, $5.56, $10.96).
- [ ] A non-adjust employee sees the same locked $143.55; entering
      $123.45 (merch only) is refused by the server with "must be
      exactly $143.45"-style wording ($143.55).

## B. Credit due before and after
- [ ] While the return is committed but not yet refunded: Financial
      rail credit-due display shows $0 refundable (the $143.55 is held
      for the open return); the unlinked Record refund button is
      disabled with the held-money note.
- [ ] Record the linked refund -> the action completes. After: credit
      due is $0, the order effectively owes $0.00, no refund buttons.

## C. Return with a restocking fee
- [ ] Fresh order, same $123.45 + $20.10 tax, paid in full. Start a
      return with a $20.00 restocking fee -> quote: Refund to customer
      $103.45 plus the tax note.
- [ ] Refund dialog locks to merch + proportional tax: Merchandise
      $103.45, Tax = 2010 x 103.45/123.45 -> $16.85 (server computed),
      Total about $120.30. The number must come from the dialog, not
      this doc: assert the Total equals what the server demands by
      submitting and seeing no error.
- [ ] The retained fee keeps its own tax share; nothing else changes.

## D. Untaxed order
- [ ] Order with no tax snapshot (provider off or exempt order): every
      refund dialog and cap behaves exactly as before - merch-only
      amounts, no Tax row, no "Includes" label, same error texts.

## E. Two units on one line (rounding)
- [ ] Order: one line, quantity 2, $50.00 each, STATE tax only. Return
      unit 1 -> dialog locks merch $50.00 + half the line tax. Return
      unit 2 -> the second refund takes the remainder; lifetime
      refunded tax equals the collected line tax exactly.

## F. Voids
- [ ] Void the recorded refund (Journey Activity, Void refund). The
      return card's refund dialog shows the full merch + tax amount
      again (the cap restores); reopening a completed return lands the
      item back in RETURN_IN_PROGRESS.
