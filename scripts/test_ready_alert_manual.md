# Ready-to-schedule pop-up manual test (m199 + m200)

Client + RPC shipped uncommitted pending the harness. Dev server at
localhost:3000, TEST database with migrations through 200 applied.

Two logins in two browsers (or one browser + one incognito window):
- Window A: a user whose home/active store is the store receiving stock.
- Window B: another user at the SAME store.

## A. Receive a PO that frees a delivery order

1. Setup: a delivery order stuck in "Waiting for Inventory" because a
   unit is short, and a stock PO (destination = that store's location)
   carrying the missing product.
2. In window A, open the PO, click Receive, enter the quantity, submit.
3. Expected within a second or two (the receive fires the refresh
   event; no reload needed): BOTH windows show the pop-up:
   - Title "1 order is ready to schedule" (or "N orders..." for many).
   - "From <store name>." under it.
   - The customer's name and order number listed.
   - Buttons: "Open ready to schedule" and "Remind me in 15 minutes".
4. The same order also appears in My Work > Ready to schedule (existing
   behavior, unchanged).

## B. Buttons and keys

- [ ] "Open ready to schedule" navigates to My Work (ready section is
      first). The pop-up does not immediately reopen over it.
- [ ] Escape acts as "Remind me in 15 minutes" - pop-up closes.
- [ ] Clicking the backdrop does nothing. There is no third button and
      no permanent dismiss.
- [ ] Tab cycles between the two buttons only (focus trapped).

## C. Snooze rules

- [ ] Remind -> pop-up gone for 15 minutes on the SAME order set.
- [ ] While snoozed, receive ANOTHER PO that frees a NEW order -> the
      pop-up appears immediately showing both orders (a brand new id
      beats the snooze).
- [ ] Wait out the 15 minutes (or set the localStorage
      ready-alert:{userId}:{storeId} `until` to the past and focus the
      tab) -> pop-up returns.

## D. What hides an order

- [ ] Log a scheduling call on the order (DeliveryContactPanel
      "Log a call", any outcome) -> pop-up rechecks immediately and the
      order is gone for 48 hours (m200 raised it from 24).
- [ ] Book the order onto a delivery day (order leaves Ready to
      Schedule) -> pop-up no longer lists it. The hold is ignored from
      then on; a booking also clears the customer-level contact hold.
      Cancel the stop -> the order comes back, pop-up re-lists it.
- [ ] Pickup-only orders never appear; cancelled orders never appear.

## G. "Customer not ready, will call us back" hold (m200)

- [ ] In "Log a call", pick "Customer not ready, will call us back". A
      required date field shows, labeled "Customer will call back by
      (required)", EMPTY to start - no pre-filled date. Quick picks
      "In 3 days", "In 1 week", "In 2 weeks", "In 30 days" sit above a
      date input for a custom day. Save stays disabled until a chip or
      a date is chosen; the amber "Pick the day the customer asked us
      to call back." line shows while it is empty.
- [ ] A past date or a date more than 90 days out is rejected with an
      error (also enforced server-side).
- [ ] After saving: the order drops off the pop-up immediately AND
      stays in My Work > Ready to schedule with an indigo pill
      "On hold until <day>, customer will call". Hovering the pill
      shows the logged note. It sorts below the orders without a hold.
- [ ] Pill day format: a hold within 6 days reads with the weekday
      only ("On hold until Fri, customer will call"); more than 6 days
      out it reads weekday plus month and day ("On hold until Fri
      Dec 11, customer will call"). The count uses the company
      business timezone, so it matches the server even in the evening.
- [ ] The hold is PER ORDER: if the same customer has another ready
      order, that one still pops up and shows no pill. Only the order
      you logged the call on is held.
- [ ] Click "Clear hold" on the held row in My Work -> the pill is
      gone, the order resurfaces in the pop-up right away (even inside
      the 48h pause), and the activity feed gains "Cleared the
      will-call-back hold (was until <day>)" with who did it.
- [ ] The customer-wide fallback still works: a "No answer" call on
      one order still marks every ready order for that customer
      "Reached out" (delivery_contact_hold_days > 0), while a dated
      "Customer not ready" hold stays on its own order only.
- [ ] Wait past the hold date (or set the logged call's callback_after
      to yesterday in SQL) -> the order reappears in the pop-up and in
      My Work without any hold pill. No cron job involved.

## H. Phone width layout (client-only batch)

- [ ] Open "Log a call" on a phone-width window (390x844 or narrower)
      with the "Heads up: ..." banner showing: the "Log a call" title
      is fully visible at the top and the Save/Cancel buttons are
      fully reachable at the bottom without the dialog clipping. The
      middle scrolls; the title and buttons stay pinned.
- [ ] Same check with "Customer not ready" chosen (chips + date field
      + note all visible in the scroll area) and with the on-screen
      keyboard open on a real phone or tablet.
- [ ] Type something that produces a save error, then change the date
      or tap a chip: the error clears right away, not on the next Save.

## E. Timing and stacking

- [ ] With CallAlert open, the ready pop-up waits - never two dialogs.
- [ ] Typing in a text field elsewhere pauses the check; it does not
      yank focus.
- [ ] On /login, /store-select, /delivery/calls, and any /print page
      the pop-up never shows.
- [ ] The check re-runs on mount, every 60s, on tab focus (15s
      throttle), and after a receive/book/cancel-stop/logged call.

## F. Store scope

- [ ] A user logged in at a DIFFERENT store does not see the pop-up
      for this store's orders. Switching stores via /store-select
      moves the alert scope without a reload.
