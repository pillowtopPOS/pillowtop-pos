// In-process checks for wallClockToUtcIso / storeWallClockToUtcIso in
// lib/delivery/availability.ts — the naive datetime-local -> UTC instant
// conversion used by recordPaymentEvent's deposit follow-up due_at.
// Run: npx tsx scripts/test_followup_time.ts
//
// Covers: standard conversions in each US store timezone (winter and
// summer offsets), the DST spring-forward gap (nonexistent wall time ->
// the FIRST valid instant after it), the fall-back overlap (ambiguous
// wall time -> the EARLIER occurrence), empty/invalid input -> null,
// and the store->company timezone fallback.

import {
  storeWallClockToUtcIso,
  wallClockToUtcIso,
} from "../lib/delivery/availability";

let failures = 0;
function check(name: string, ok: boolean, detail = "") {
  console.log(`${ok ? "PASS" : "FAIL"} ${name}${detail ? `: ${detail}` : ""}`);
  if (!ok) failures += 1;
}

// ---------------- wallClockToUtcIso: offsets ----------------

check(
  "December Mountain 10:00 -> 17:00Z (MST, UTC-7)",
  wallClockToUtcIso("2026-12-24T10:00", "America/Denver") ===
    "2026-12-24T17:00:00.000Z"
);
check(
  "July Mountain 10:00 -> 16:00Z (MDT, UTC-6)",
  wallClockToUtcIso("2026-07-15T10:00", "America/Denver") ===
    "2026-07-15T16:00:00.000Z"
);
check(
  "December Eastern 10:00 -> 15:00Z (EST, UTC-5)",
  wallClockToUtcIso("2026-12-24T10:00", "America/New_York") ===
    "2026-12-24T15:00:00.000Z"
);
check(
  "December Pacific 10:00 -> 18:00Z (PST, UTC-8)",
  wallClockToUtcIso("2026-12-24T10:00", "America/Los_Angeles") ===
    "2026-12-24T18:00:00.000Z"
);
check(
  "July Pacific 10:00 -> 17:00Z (PDT, UTC-7)",
  wallClockToUtcIso("2026-07-15T10:00", "America/Los_Angeles") ===
    "2026-07-15T17:00:00.000Z"
);

// ---------------- DST edges ----------------

// US DST 2026: springs forward Mar 8 (02:00 -> 03:00 local), falls back
// Nov 1 (02:00 -> 01:00 local). 02:30 on Mar 8 does not exist in Denver;
// 01:30 on Nov 1 happens twice.
check(
  "spring-forward gap 02:30 -> first valid instant (03:00 MDT = 09:00Z)",
  wallClockToUtcIso("2026-03-08T02:30", "America/Denver") ===
    "2026-03-08T09:00:00.000Z"
);
check(
  "gap boundary 02:00 -> first valid instant (03:00 MDT = 09:00Z)",
  wallClockToUtcIso("2026-03-08T02:00", "America/Denver") ===
    "2026-03-08T09:00:00.000Z"
);
check(
  "gap boundary 02:59 -> first valid instant (03:00 MDT = 09:00Z)",
  wallClockToUtcIso("2026-03-08T02:59", "America/Denver") ===
    "2026-03-08T09:00:00.000Z"
);
check(
  "fall-back overlap 01:30 -> earlier occurrence (01:30 MDT = 07:30Z)",
  wallClockToUtcIso("2026-11-01T01:30", "America/Denver") ===
    "2026-11-01T07:30:00.000Z"
);
check(
  "fall-back day 00:30 before the overlap -> 06:30Z (MDT)",
  wallClockToUtcIso("2026-11-01T00:30", "America/Denver") ===
    "2026-11-01T06:30:00.000Z"
);
check(
  "day after gap is normal again",
  wallClockToUtcIso("2026-03-09T02:30", "America/Denver") ===
    "2026-03-09T08:30:00.000Z"
);

// ---------------- invalid / empty input ----------------

check("empty string -> null", wallClockToUtcIso("", "America/Denver") === null);
check("null input -> null", wallClockToUtcIso(null, "America/Denver") === null);
check(
  "undefined input -> null",
  wallClockToUtcIso(undefined, "America/Denver") === null
);
check(
  "non-date string -> null",
  wallClockToUtcIso("not-a-date", "America/Denver") === null
);
check(
  "date only (no time) -> null",
  wallClockToUtcIso("2026-12-24", "America/Denver") === null
);
check(
  "hour out of range -> null",
  wallClockToUtcIso("2026-12-24T25:00", "America/Denver") === null
);
check(
  "impossible calendar date -> null",
  wallClockToUtcIso("2026-02-30T10:00", "America/Denver") === null
);
check(
  "unknown timezone -> null",
  wallClockToUtcIso("2026-12-24T10:00", "Not/AZone") === null
);
check(
  "null timezone -> null",
  wallClockToUtcIso("2026-12-24T10:00", null) === null
);

// ---------------- storeWallClockToUtcIso: fallback ----------------

check(
  "store timezone wins over company timezone",
  storeWallClockToUtcIso(
    "2026-12-24T10:00",
    "America/Denver",
    "America/New_York"
  ) === "2026-12-24T17:00:00.000Z"
);
check(
  "store with no timezone falls back to company timezone",
  storeWallClockToUtcIso(
    "2026-12-24T10:00",
    null,
    "America/New_York"
  ) === "2026-12-24T15:00:00.000Z"
);
check(
  "empty-string store timezone also falls back to company",
  storeWallClockToUtcIso(
    "2026-12-24T10:00",
    "",
    "America/New_York"
  ) === "2026-12-24T15:00:00.000Z"
);
check(
  "neither timezone resolves -> null (caller passes raw)",
  storeWallClockToUtcIso("2026-12-24T10:00", null, null) === null
);

// ---------------- contract: naive never passes through ----------------

check(
  "result is an ISO instant (Z suffix) whenever a timezone resolves",
  wallClockToUtcIso("2026-12-24T10:00", "America/Denver")?.endsWith("Z") ===
    true
);
check(
  "result never echoes the naive input",
  wallClockToUtcIso("2026-12-24T10:00", "America/Denver") !==
    "2026-12-24T10:00"
);

console.log(failures === 0 ? "ALL PASS" : `${failures} FAILURES`);
process.exit(failures === 0 ? 0 : 1);
