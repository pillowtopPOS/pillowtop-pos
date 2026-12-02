# T4d manual test -- Settings > Tax

Run on localhost:3000 as owner/admin unless a step says otherwise.
Expected after each save: the page reloads its lists once (no timers), a
"Saved" note appears for toggles, and server errors show as plain red text.

## A. Access
- [ ] Settings home shows a "Tax" card; click it -> /settings/tax loads.
- [ ] Status strip at top reads: Tax is OFF / no rates found / no GOODS
      rule (fresh company) -- plain words, no codes.

## B. Provider
- [ ] Radio: "Manual rates", "Tax provider (coming soon)" (greyed out),
      "Off". Off is selected.
- [ ] Neutral note under the radio: "Refunds on taxed orders include
      the tax share. The app records refunds; it never remits tax."
      (REFUNDS_TAX_READY is true since T3b-3e.)
- [ ] Select "Manual rates" (first turn-on, no attestation yet) ->
      statement dialog shows the responsibility statement ("I
      understand PillowTop calculates tax from the rates and rules I
      configure. I am responsible for confirming my tax settings with
      my own tax advisor. PillowTop records tax and refunds but does
      not file or remit tax."), a checkbox, and a "Turn on tax" button
      disabled until checked. Check, confirm -> strip reads "Tax is ON"
      and a "Confirmed by NAME on DATE" line appears.
- [ ] Select "Manual rates" again after going Off -> plain confirm
      dialog: "Turning on tax changes what customers owe on new and
      edited orders. Orders already sold are not changed." (No second
      statement - one attestation is kept.)
- [ ] Origin state: type "co", Save -> stored uppercase; reload page,
      still shows CO.
- [ ] Select "Off" -> saves immediately (no confirm), strip reads
      "Tax is OFF".

## C. Quick start preset (visible only with no charge-type rules)
- [ ] With a fresh company the "Quick start" section shows; its text
      reads "Loads the Colorado charge-type rules (goods taxable,
      delivery and most services not taxable). It does not load tax
      rates. Add your rates below."
- [ ] Click "Apply Colorado preset" -> confirm -> strip now reads
      "GOODS rule found" and the section disappears on reload.
- [ ] No rates are loaded by the preset; under Manual rates an amber
      line shows "No rates yet. Tax will show as not set up until you
      add rates." It disappears once a rate row exists.

## D. Manual rates
- [ ] Add: State C, rate 2.9 -> red error "State must be two letters".
- [ ] Add: State CO, rate 21 -> red error "Rate must be between 0% and 20%".
- [ ] Add: State CO, rate 8.87555 -> red error about at most four
      decimals (8.87555 would need fractions of a hundredth of a bp).
- [ ] Add: State CO, rate 2.9, From 2026-01-01, To 2025-12-31 -> red
      error "End date cannot be before start date".
- [ ] Add: State CO, jurisdiction CITY, rate 4.5, From today, To blank ->
      row appears as 4.500%.
- [ ] Add: State CO, rate 8.875, From today -> row shows 8.875%
      (fractional basis points store and display; 8.875% = 887.5bp).
- [ ] Edit that row -> form fills with 8.875, change rate to 8.4 -> row
      shows 8.400%.
- [ ] "End date" on a row -> To cell shows "Ends YYYY-MM-DD" (today or
      later). A row with a past end date shows "Ended".
- [ ] Note under heading: "Manual rates apply to every address in the
      state. For delivery to many cities use a tax provider (coming soon)."

## E. Delivery fees
- [ ] "Apply Colorado delivery fee preset" -> rule appears: CO Retail
      Delivery Fee, "Once per delivery order" selected in the basis
      dropdown, inactive, schedules 28¢ from 2025-07-01 to
      2026-06-30 and 31¢ from 2026-07-01.
- [ ] Basis dropdown: pick "Once per delivery stop" -> "Saved" appears
      beside the rule; reload -> still per stop. Pick "Once per
      delivery order" -> Saved; reload -> still per order. Help line
      under it: "Colorado charges the fee once per retail delivery.
      Other states may differ. Check your state's rules."
- [ ] Check "Charge this fee on tax-exempt orders" on the rule ->
      Saved; reload -> still checked. Help line: "Most states do not
      charge the fee when the buyer is tax exempt."
- [ ] There is no exempt checkbox next to the preset button; the
      preset always writes the flag false. Re-applying the preset
      resets the flag to false (and the rule back to inactive).
- [ ] Toggle Active -> "Saved" appears beside the rule; reload -> still on.
- [ ] Toggle Absorbed -> "Saved"; reload -> still on.
- [ ] Schedules listed read-only; no schedule editor.

## F. Exempt reasons
- [ ] "Load standard reasons" -> ACIMA_RESALE, NONPROFIT, GOVERNMENT,
      OTHER appear with kind and flags.
- [ ] ACIMA_RESALE shows amber "no Acima certificate on file".
- [ ] Edit a label inline, click away -> saves; reload keeps new label.
- [ ] Toggle cert#/note/manager/enabled -> "Saved" beside the row; reload
      keeps state.

## G. Partner certificate
- [ ] "Add a partner certificate" -> partner name "Acima", cert number,
      optional state/expiration -> Save -> ACIMA_RESALE row turns green
      "partner certificate on file (Acima)".
- [ ] Empty partner name -> red "Partner name is required".

## H. Non-admin access
- [ ] Log in as a staff account without tax.manage -> /settings/tax shows
      only "You do not have access to this page." (no sections, no
      redirect loop).

## I. Order screens react
- [ ] Provider ON: open a journey workspace -> PricingTotals shows
      Subtotal, Tax row, Total (snapshot orders get jurisdictions on
      expand).
- [ ] Provider OFF: reload workspace -> tax/fee rows and chips gone;
      Total = price on orders with no snapshot. Orders that already have
      a snapshot still show their rows.
- [ ] Provider back ON.

## I2. Auto-calculate (provider MANUAL)
- [ ] Open a workspace on an unsold order (Working / Quoted / Follow Up
      etc.) with no snapshot -> chip briefly shows "Calculating tax...",
      then tax rows appear. Network panel: exactly ONE
      recalculate_order_tax_manual call.
- [ ] Close and reopen the same workspace -> ZERO recalculate calls
      (the guard survives unmount within the page session).
- [ ] Open an order that already has a fresh snapshot -> ZERO
      recalculate calls.
- [ ] Edit the order's line items so price changes -> chip shows
      "Calculating tax..." and ONE recalculate fires silently (the
      stale chip and Recalculate button no longer wait for a click on
      unsold orders).
- [ ] Edit again so price changes again -> one more call, not a loop.
      If a recalc fails, the stale/"Not calculated" chip and the
      Recalculate button remain as the manual fallback and do not retry
      on re-render.
- [ ] Edit the price back to an earlier value (2000 -> 2100 -> 2000) ->
      each change fires its own silent recalculate; the Recalculate
      button does not come back for a value that already calculated
      successfully.
- [ ] A sold-state order with no snapshot still shows "Sold before tax
      tracking, no tax on file" with no Recalculate button and no
      silent recalculate. A sold order with a stale snapshot keeps the
      manual Recalculate button only.
- [ ] Fractional rate check: with a CO manual rate of 8.875% and an
      order priced $123.45 in CO, Tax shows $10.96 (12345 cents at
      887.5bp rounds half-up to 1096 cents).
- [ ] Record Payment sheet on an unsold no-snapshot order -> the
      remaining balance includes the new tax (due cents refetched after
      the silent recalculate); a failed recalculate still lets payment
      through.

## J. No polling
- [ ] Network panel open on /settings/tax for 30s: only the initial load
      and post-save refreshes; no repeating requests.

## K. Errors in plain words
- [ ] Block one RPC (e.g. revoke momentarily or watch a 403 on non-admin
      attempt) -> error box shows the server message, nothing crashes.

## L. Regression
- [ ] Board opens, workspace opens, Record Payment sheet opens -- no new
      console errors, pricing block unchanged from T4a behavior.
