# Ready-to-schedule pop-up manual test (m199)

Client + RPC shipped uncommitted pending the harness. Dev server at
localhost:3000, TEST database with migrations through 199 applied.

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
      order is gone for 24 hours.
- [ ] Book the order onto a delivery day (order leaves Ready to
      Schedule) -> pop-up no longer lists it. Cancel the stop -> the
      order comes back, pop-up re-lists it.
- [ ] Pickup-only orders never appear; cancelled orders never appear.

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
