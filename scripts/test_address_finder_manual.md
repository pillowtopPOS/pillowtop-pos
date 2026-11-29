# AddressFinder manual test script

Component-level automated testing is not set up in this repo (no test
runner), so the interactive behavior is verified by hand against the dev
server. Run through this once per screen the first time, then spot check
one screen after any change to `components/AddressFinder.tsx`.

Prerequisites: dev server running at localhost:3000, signed in. These
steps work with or without a real Google key; where behavior differs the
step says so.

Screens to cover (same component everywhere, so one full pass plus a
smoke pass on the others is enough):

1. New order, step 1, primary address block (new customer)
2. New order, step 2 or 3 ship-to "New address" block
3. Customer page, Address section (primary)
4. Customer page, Addresses section, add or edit saved address
5. Journey workspace, Change Delivery Address, New address

## Full pass (screen 1)

1. Type `1600 amp` slowly in Street address. After the third character
   and a short pause, a dropdown appears under the input with up to 5
   rows. (No key configured: nothing appears, typing works as before.
   That is the correct fallback.)
2. Press ArrowDown twice, then ArrowUp once: the highlighted row moves.
   Press Escape: the dropdown closes and the typed text is unchanged.
3. Type again so the dropdown reopens. Click outside the input: the
   dropdown closes.
4. Type so the dropdown reopens, then pick a suggestion with the mouse:
   Street, City, State and ZIP fill in. Address Line 2 keeps whatever it
   had (test this: type `Unit 5` in Line 2 before picking).
5. After the pick, a small green line "Address looks complete" or an
   amber line appears under the fields. Nothing is disabled; Save or
   Continue still work.
6. Edit the ZIP by hand: the note disappears while the edited address is
   different, then revalidates when you leave the ZIP field.
7. Keyboard-only pass: reopen the dropdown, use arrows, press Enter on a
   row: same fill behavior as the mouse pick.
8. Stale response check: type `1600 amp` and immediately keep typing
   more characters. The dropdown never shows results that do not match
   the final text.
9. Enter a full address by hand (no picking): type street, city, ZIP,
   then tab out of ZIP. The note appears under the fields once. Tabbing
   back and forth does not spam the network (validate is cached per
   distinct address; check the Network tab: one validate call per unique
   address).
10. Missing unit check: pick or type a large apartment building address
    with no unit number. The amber "may need an apartment or unit
    number" note should appear. Add a unit to Line 2 and leave the
    field: the note clears or flips to complete.
11. Nonsense address like `zzz zzz` typed by hand: either no dropdown
    appears or the amber "We could not confirm this address. You can
    keep it." note shows after validation. Save still works.
12. Throttle check (optional): hold a key or type quickly for over a
    minute. The dropdown simply stops appearing; manual typing is
    unaffected and no error banner shows.

## Smoke pass (screens 2 to 5)

1. Dropdown appears after 3 characters.
2. Picking a suggestion fills street, city, state, zip and preserves
   line 2.
3. Every field stays editable afterward.
4. The note never blocks saving.

## Network and key safety

1. In the browser Network tab, autocomplete, details and validate calls
   go to `/api/address/...` only. No call to googleapis.com is made from
   the browser, and the key string appears nowhere in any request or
   response.
2. Sign out in a second tab and repeat step 1 in the first: the input
   simply behaves like a plain input (the routes return 401 and the
   component falls back quietly).
