// Address/booking safety: unit tests for the pure helpers plus source
// checks on the three surfaces (AddressFinder focus gating, in-flow
// suggestion list, fill note + undo; wizard + booking modal echo; the
// day-labelled button and the loading guard in pickDay).
// Pure logic and source reading only, no database. Run:
//   npx tsx scripts/test_address_finder.ts
import { readFileSync } from "node:fs";
import {
  shouldOpenSuggestions,
  suggestionPickNote,
} from "../components/AddressFinder";

let failures = 0;
function check(name: string, ok: boolean, detail = "") {
  console.log(`${ok ? "PASS" : "FAIL"} ${name}${detail ? `: ${detail}` : ""}`);
  if (!ok) failures += 1;
}

// ---- pure helpers ----
check("shouldOpenSuggestions: focused + response → open",
  shouldOpenSuggestions(true, true) === true);
check("shouldOpenSuggestions: blurred + response → closed",
  shouldOpenSuggestions(false, true) === false);
check("shouldOpenSuggestions: focused + empty → closed",
  shouldOpenSuggestions(true, false) === false);
check("shouldOpenSuggestions: blurred + empty → closed",
  shouldOpenSuggestions(false, false) === false);

check("suggestionPickNote: full parts",
  suggestionPickNote({
    street: "104 Test Rd",
    city: "York",
    state: "PA",
    zip: "17404",
  }) === "Filled from suggestion: 104 Test Rd, York, PA 17404. Check it.");
check("suggestionPickNote: missing zip still reads cleanly",
  suggestionPickNote({
    street: "104 Test Rd",
    city: "York",
    state: "PA",
    zip: "",
  }) === "Filled from suggestion: 104 Test Rd, York, PA. Check it.");
check("suggestionPickNote: street only",
  suggestionPickNote({ street: "104 Test Rd", city: "", state: "", zip: "" })
    === "Filled from suggestion: 104 Test Rd. Check it.");

// ---- AddressFinder source checks ----
const finder = readFileSync("components/AddressFinder.tsx", "utf8");
check("suggestions gated on focus",
  finder.includes(
    "setOpen(shouldOpenSuggestions(focusedRef.current, list.length > 0))"
  ));
check("street input blur closes the list",
  /onBlur=\{\(\) => \{\s*focusedRef\.current = false;\s*setOpen\(false\);/.test(
    finder
  ));
check("suggestion list is not absolutely positioned",
  !/ul className="[^"]*absolute/.test(finder));
check("fill note text and check-it line present",
  finder.includes("Filled from suggestion:") &&
    finder.includes("Check it."));
check("undo restores the pre-pick values through onFill",
  finder.includes("onFill(fillNote.restore)") &&
    finder.includes("restore: AddressFillParts") &&
    finder.includes("restore,"));
check("no save-time validation rewrite was added",
  !/validate.*rewrite|rewrite.*validate/i.test(finder));

// ---- wizard echo source checks ----
const wizard = readFileSync("app/journeys/new/page.tsx", "utf8");
check("wizard computes the order address line",
  wizard.includes("orderAddressLine") &&
    wizard.includes("formatShipToLine({"));
check("wizard echo shows only when a delivery line exists",
  wizard.includes("hasAnyDeliveryLine") &&
    (wizard.match(/hasAnyDeliveryLine && \(/g) ?? []).length === 2 &&
    wizard.includes("Address on this order"));
check("echo covers existing-customer ship-to choices",
  wizard.includes('shipToChoice === "saved"') &&
    wizard.includes('shipToChoice === "new"'));

// ---- booking modal source checks ----
const modal = readFileSync("components/delivery/DeliveryBookingModal.tsx", "utf8");
check("button shows the chosen day",
  modal.includes("`Book ${dayLabel(selected)}`") &&
    modal.includes("`Move to ${dayLabel(selected)}`"));
check("pickDay ignores clicks while days are loading",
  /function pickDay[\s\S]{0,220}if \(daysLoading\) return;/.test(modal));
check("unselectable days produce a visible reason",
  modal.includes("setPickNote(") &&
    modal.includes("is fully booked.") &&
    modal.includes("has no trucks scheduled.") &&
    modal.includes("is past the booking cutoff.") &&
    modal.includes("is the day already booked."));
check("old week is dimmed and non-clickable while loading",
  modal.includes("pointer-events-none opacity-50"));
check("booking modal echoes the address above the button",
  modal.includes("Address on this order") &&
    modal.includes('data-testid="delivery-book-address"'));
check("missing-address warning kept",
  modal.includes("No delivery address on file"));

console.log(failures === 0 ? "\nALL PASS" : `\n${failures} FAILURES`);
process.exit(failures === 0 ? 0 : 1);
