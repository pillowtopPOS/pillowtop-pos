// In-process checks for the m217 short-receipt logic in
// lib/transfers/shortfall.ts and lib/transfers/shortfallAlert.ts.
// Run: npx tsx scripts/test_shortfall_alert.ts
//
// Covers: show/hidden decisions (a new shortfall id pops mid-snooze,
// snooze expiry pops, same ids stay quiet, ineligible and empty
// states hidden), hidden paths, popup gating, storage key shape,
// the memory fallback when localStorage throws, the untracked-short
// computation the finalize/receive modals use, and the confirm and
// card-status copy.

import {
  computeShortLines,
  isUntrackedLine,
  nextConfirmSig,
  receivedCountMap,
  shortfallConfirmLabel,
  shortfallStatusLabel,
  shortfallWarningText,
  shortSignature,
  totalShort,
} from "../lib/transfers/shortfall";
import {
  decideShortfallAlert,
  isShortfallAlertHiddenPath,
  readShortfallAlertSuppression,
  shortfallAlertStorageKey,
  shortfallAlertSupport,
  shortfallAlertTitle,
  shortfallCanWriteOff,
  shouldShowShortfallPopup,
  writeShortfallAlertSuppression,
  type ShortfallAlertItem,
  type ShortfallAlertState,
} from "../lib/transfers/shortfallAlert";

let failures = 0;
function check(name: string, ok: boolean, detail = "") {
  console.log(`${ok ? "PASS" : "FAIL"} ${name}${detail ? `: ${detail}` : ""}`);
  if (!ok) failures += 1;
}

function item(id: string, over: Partial<ShortfallAlertItem> = {}): ShortfallAlertItem {
  return {
    shortfall_id: id,
    item_name: "Twin XL Foundation",
    quantity: 1,
    reference_code: "TRF-000032",
    destination_name: "Boulder",
    created_at: "2026-12-02T10:00:00Z",
    ...over,
  };
}

function state(
  ids: string[],
  over: Partial<ShortfallAlertState> = {}
): ShortfallAlertState {
  return {
    eligible: true,
    store_id: "store-1",
    store_name: "Main Street",
    count: ids.length,
    items: ids.map((id) => item(id)),
    ...over,
  };
}

const NOW = Date.parse("2026-12-02T12:00:00Z");

// ---------------- decideShortfallAlert ----------------

check("eligible state with items shows", decideShortfallAlert(state(["s1"]), NOW, null) === "show");
check("ineligible state hidden", decideShortfallAlert(state(["s1"], { eligible: false }), NOW, null) === "hidden");
check("zero count hidden", decideShortfallAlert(state([], { count: 0 }), NOW, null) === "hidden");
check("null state hidden", decideShortfallAlert(null, NOW, null) === "hidden");
check(
  "same ids inside snooze stay hidden",
  decideShortfallAlert(state(["s1", "s2"]), NOW, { until: NOW + 900_000, ids: ["s1", "s2"] }) === "hidden"
);
check(
  "a NEW shortfall id pops mid-snooze",
  decideShortfallAlert(state(["s1", "s2", "s3"]), NOW, { until: NOW + 900_000, ids: ["s1", "s2"] }) === "show"
);
check(
  "expired snooze pops with same ids",
  decideShortfallAlert(state(["s1"]), NOW, { until: NOW - 1, ids: ["s1"] }) === "show"
);
check(
  "resolved shortfall gone, remainder still snoozed",
  decideShortfallAlert(state(["s2"]), NOW, { until: NOW + 900_000, ids: ["s1", "s2"] }) === "hidden"
);
check(
  "items present but count missing stays hidden",
  decideShortfallAlert(state(["s1"], { count: undefined }), NOW, null) === "hidden"
);

// ---------------- hidden paths ----------------

check("store-select hidden", isShortfallAlertHiddenPath("/store-select"));
check("login hidden", isShortfallAlertHiddenPath("/login"));
check("new-order wizard hidden", isShortfallAlertHiddenPath("/journeys/new/items"));
check("print view hidden", isShortfallAlertHiddenPath("/journeys/abc/print"));
check("calls list hidden", isShortfallAlertHiddenPath("/delivery/calls"));
check("transfers page visible", !isShortfallAlertHiddenPath("/transfers"));
check("inventory page visible", !isShortfallAlertHiddenPath("/inventory"));
check("null path hidden", isShortfallAlertHiddenPath(null));

// ---------------- shouldShowShortfallPopup ----------------

check(
  "show decision opens",
  shouldShowShortfallPopup({ pathname: "/transfers", anotherDialogOpen: false, typingActive: false, decision: "show" })
);
check(
  "hidden decision never opens",
  !shouldShowShortfallPopup({ pathname: "/transfers", anotherDialogOpen: false, typingActive: false, decision: "hidden" })
);
check(
  "another modal defers",
  !shouldShowShortfallPopup({ pathname: "/transfers", anotherDialogOpen: true, typingActive: false, decision: "show" })
);
check(
  "active input defers",
  !shouldShowShortfallPopup({ pathname: "/transfers", anotherDialogOpen: false, typingActive: true, decision: "show" })
);
check(
  "hidden path defers even with show",
  !shouldShowShortfallPopup({ pathname: "/store-select", anotherDialogOpen: false, typingActive: false, decision: "show" })
);

// ---------------- copy ----------------

check("title singular", shortfallAlertTitle(1) === "1 item came back for check");
check("title plural", shortfallAlertTitle(3) === "3 items came back for check");
check("support with store", shortfallAlertSupport("Main Street") === "Check the stock at Main Street.");
check("support fallback", shortfallAlertSupport(null) === "Check the stock.");

// ---------------- can_write_off gate (server-computed flag) --------

check(
  "can_write_off true shows write-off",
  shortfallCanWriteOff(state(["s1"], { can_write_off: true }))
);
check(
  "can_write_off false hides write-off",
  !shortfallCanWriteOff(state(["s1"], { can_write_off: false }))
);
check(
  "missing can_write_off hides write-off (fail-closed)",
  !shortfallCanWriteOff(state(["s1"])) && !shortfallCanWriteOff(null)
);

// ---------------- suppression storage ----------------

check(
  "storage key is per user+store",
  shortfallAlertStorageKey("u1", "store-1") === "shortfall-alert:u1:store-1" &&
    shortfallAlertStorageKey("u1", null) === "shortfall-alert:u1:none"
);

// No window.localStorage in this process: the memory fallback path is
// what runs — write then read must round-trip.
writeShortfallAlertSuppression("k1", { until: NOW + 1, ids: ["s9"] });
check(
  "memory fallback round-trips",
  readShortfallAlertSuppression("k1")?.ids.join(",") === "s9" &&
    readShortfallAlertSuppression("k1")?.until === NOW + 1
);
check("unknown key reads null", readShortfallAlertSuppression("nope") === null);

// ---------------- computeShortLines / receivedCountMap ----------------

type FakeLine = {
  id: string;
  quantity_shipped: number;
  variant?: { item_name: string } | null;
  picks?: unknown[] | null;
};
const lines: FakeLine[] = [
  { id: "l1", quantity_shipped: 2, variant: { item_name: "P1" }, picks: [] },
  { id: "l2", quantity_shipped: 3, variant: { item_name: "P2" }, picks: [{ unit_id: "u1" }] },
  { id: "l3", quantity_shipped: 4, variant: { item_name: "P3" }, picks: [] },
];

check("line with picks is tracked", !isUntrackedLine(lines[1]));
check("line without picks is untracked", isUntrackedLine(lines[0]));
check("undefined picks is untracked", isUntrackedLine({ picks: undefined }));

const short1 = computeShortLines(lines, { l1: 1, l2: 0, l3: 4 });
check(
  "only the short untracked line is reported",
  short1.length === 1 && short1[0].lineId === "l1" && short1[0].short === 1
);
check(
  "a tracked line at zero received is NOT a shortfall",
  computeShortLines(lines, { l1: 2, l2: 0, l3: 4 }).length === 0
);
check(
  "missing entry defaults to full shipped",
  computeShortLines(lines, { l1: 2, l2: 0, l3: 2 }).length === 1
);
check(
  "short detail carries received/shipped",
  short1[0].received === 1 && short1[0].shipped === 2 && short1[0].itemName === "P1"
);
check("totalShort sums", totalShort([{ lineId: "a", itemName: "", shipped: 3, received: 1, short: 2 }, { lineId: "b", itemName: "", shipped: 2, received: 1, short: 1 }]) === 3);

// ---------------- shortSignature (stale-confirm guard) ----------------

const sigLines = [
  { lineId: "l2", itemName: "P2", shipped: 3, received: 1, short: 2 },
  { lineId: "l1", itemName: "P1", shipped: 2, received: 1, short: 1 },
];
check(
  "same short set same signature regardless of order",
  shortSignature(sigLines) ===
    shortSignature([sigLines[1], sigLines[0]])
);
check(
  "editing a received quantity changes the signature",
  shortSignature(sigLines) !==
    shortSignature([
      { ...sigLines[0], short: 1, received: 2 },
      sigLines[1],
    ])
);
check(
  "a new short line changes the signature",
  shortSignature(sigLines) !==
    shortSignature([...sigLines, { lineId: "l3", itemName: "P3", shipped: 2, received: 1, short: 1 }])
);
check(
  "a resolved line dropping out changes the signature",
  shortSignature(sigLines) !== shortSignature([sigLines[1]])
);
check("no short lines gives the empty signature", shortSignature([]) === "");
check(
  "signature is stable for identical input",
  shortSignature(sigLines) === shortSignature(sigLines.map((l) => ({ ...l })))
);

// ---------------- nextConfirmSig (stale-confirm state) ----------------

// TRF-000035 repro: box checked at received=1 (stored "L:1"), editing to
// received=2 empties the short set (signature "") — the stored confirm
// must be dropped so that editing back to received=1 cannot re-check it.
let stored: string | null = "L:1";
stored = nextConfirmSig(stored, "");
check("short set going empty clears the stored confirm", stored === null);
stored = nextConfirmSig(stored, "L:1");
check(
  "same signature returning keeps the box unchecked",
  stored === null
);
check(
  "unchanged current keeps stored",
  nextConfirmSig("L:1", "L:1") === "L:1"
);
check("changed current clears stored", nextConfirmSig("L:1", "L:2") === null);
check("null stored stays null", nextConfirmSig(null, "L:1") === null);

const countMap = receivedCountMap(lines, { l1: "1", l2: "", l3: "bogus" });
check(
  "receivedCountMap parses, defaults blanks and junk to shipped",
  countMap.l1 === 1 && countMap.l2 === 3 && countMap.l3 === 4
);

// ---------------- modal + card copy ----------------

check(
  "warning text singular",
  shortfallWarningText(
    [{ lineId: "l1", itemName: "P1", shipped: 2, received: 1, short: 1 }],
    "Main Street"
  ) === "1 unit will go back to Main Street for check"
);
check(
  "warning text plural + fallback origin",
  shortfallWarningText(
    [{ lineId: "l1", itemName: "P1", shipped: 3, received: 0, short: 3 }],
    null
  ) === "3 units will go back to the origin for check"
);
check(
  "confirm label singular",
  shortfallConfirmLabel(
    [{ lineId: "l1", itemName: "P1", shipped: 2, received: 1, short: 1 }],
    "Main Street"
  ) === "Send the missing unit back to Main Street for check"
);
check(
  "confirm label plural",
  shortfallConfirmLabel(
    [{ lineId: "l1", itemName: "P1", shipped: 3, received: 0, short: 3 }],
    "Main Street"
  ) === "Send the missing 3 units back to Main Street for check"
);

check(
  "card label open",
  shortfallStatusLabel({ id: "s1", quantity: 1, status: "open", reason: null }) ===
    "1 returned for check"
);
check(
  "card label found",
  shortfallStatusLabel({ id: "s1", quantity: 1, status: "found", reason: null }) ===
    "1 found at origin"
);
check(
  "card label written off with reason",
  shortfallStatusLabel({ id: "s1", quantity: 2, status: "written_off", reason: "gone at count" }) ===
    "2 written off (gone at count)"
);
check(
  "card label written off without reason",
  shortfallStatusLabel({ id: "s1", quantity: 2, status: "written_off", reason: null }) ===
    "2 written off"
);
check(
  "card label reconciled",
  shortfallStatusLabel({ id: "s1", quantity: 1, status: "shortage_reconciled", reason: null }) ===
    "1 written off by count"
);

console.log(failures === 0 ? "ALL PASS" : `${failures} FAILURES`);
process.exit(failures === 0 ? 0 : 1);
