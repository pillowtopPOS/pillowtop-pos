// Unit tests for lib/journeys/boardScope.ts (P3-lite):
//   buildJourneySearchMatcher — the in-memory Board search, same
//     rules fetchJourneys applied server-side-result filtering.
//   mergeSelectedJourney — keeps the open panel's journey displayed.
//   boardSupplementalJourneyIds — union of open-action and parked
//     trial journeys minus the loaded set.
//   Plus a drift guard: the board state filter IS BOARD_STATES (the
//   same constant the column memo maps over).
// Run: node scripts/test_board_scope.ts
import {
  boardSupplementalJourneyIds,
  buildJourneySearchMatcher,
  matchesBoardFilters,
  mergeSelectedJourney,
  type SearchableJourney,
} from "../lib/journeys/boardScope.ts";
import {
  BOARD_STATES,
  SLEEP_JOURNEY_STATES,
} from "../lib/constants.ts";

let failures = 0;
function check(name: string, actual: unknown, expected: unknown) {
  const ok = JSON.stringify(actual) === JSON.stringify(expected);
  if (!ok) failures++;
  console.log(
    `${ok ? "PASS" : "FAIL"} ${name}${ok ? "" : ` — got ${JSON.stringify(actual)}, want ${JSON.stringify(expected)}`}`
  );
}

const CUST = {
  first_name: "Dana",
  last_name: "Smith",
  phone: "303-555-0100",
  phone2: "303-555-0200",
  email: "Dana@Example.com",
};
const j = (
  n: string | null,
  customer: SearchableJourney["customer"] = CUST
): SearchableJourney => ({ journey_number: n, customer });

// --- buildJourneySearchMatcher ---
// Real journey numbers are SJ-<store code><5 digits> (m108): SJ-MS00012.
check("blank search matches", buildJourneySearchMatcher("")(j("SJ-MS00012")), true);
check("null search matches", buildJourneySearchMatcher(null)(j("SJ-MS00012")), true);
check("full SJ number", buildJourneySearchMatcher("SJ-MS00012")(j("SJ-MS00012")), true);
check("SJ short digits, same code", buildJourneySearchMatcher("SJ-MS12")(j("SJ-MS00012")), true);
check("SJ no dash", buildJourneySearchMatcher("SJMS00012")(j("SJ-MS00012")), true);
check("code+digits, no SJ prefix", buildJourneySearchMatcher("MS00012")(j("SJ-MS00012")), true);
check("short code digits pad to 5", buildJourneySearchMatcher("ms7")(j("SJ-MS00007")), true);
check("bare digits match suffix", buildJourneySearchMatcher("12")(j("SJ-MS00012")), true);
check("bare digits padded", buildJourneySearchMatcher("42")(j("SJ-MS00042")), true);
check("SJ digits without code miss", buildJourneySearchMatcher("SJ-12")(j("SJ-MS00012", null)), false);
check("wrong number misses", buildJourneySearchMatcher("SJ-MS99999")(j("SJ-MS00012", null)), false);
check("name case-insensitive", buildJourneySearchMatcher("dana smith")(j("SJ-MS1")), true);
check("name partial", buildJourneySearchMatcher("Smi")(j(null)), true);
check("phone digits", buildJourneySearchMatcher("3035550100")(j(null)), true);
check("phone2 digits", buildJourneySearchMatcher("5550200")(j(null)), true);
check("phone substring (<3 digits raw)", buildJourneySearchMatcher("303-555")(j(null)), true);
check("email case-insensitive", buildJourneySearchMatcher("DANA@EXAMPLE")(j(null)), true);
check("no customer falls to number only", buildJourneySearchMatcher("smith")(j("SJ-MS00007", null)), false);
check("no customer but number hit", buildJourneySearchMatcher("sj-ms7")(j("SJ-MS00007", null)), true);
check("no match", buildJourneySearchMatcher("zebra")(j("SJ-MS00012")), false);

// --- mergeSelectedJourney ---
const A = { id: "a" }, B = { id: "b" };
const list = [A];
check("selected absent -> appended", mergeSelectedJourney(list, B), [A, B]);
check("selected present -> same array", mergeSelectedJourney(list, A) === list, true);
check("null selected -> same array", mergeSelectedJourney(list, null) === list, true);

// --- boardSupplementalJourneyIds ---
check(
  "action + parked minus loaded",
  boardSupplementalJourneyIds(["a", "b"], ["b", "c"], ["c", "d"]),
  ["c", "d"]
);
check("all loaded -> empty", boardSupplementalJourneyIds(["a"], ["a"], ["a"]), []);
check("empty inputs -> empty", boardSupplementalJourneyIds([], [], []), []);

// --- matchesBoardFilters (supplemental journeys keep the user's scope) ---
const SJ1 = { store_id: "s1", assigned_employee_id: "e1" };
const SJ2 = { store_id: "s2", assigned_employee_id: null };
check("store filter keeps match", matchesBoardFilters(SJ1, "s1", "all"), true);
check("store filter drops other store", matchesBoardFilters(SJ2, "s1", "all"), false);
check("employee filter keeps match", matchesBoardFilters(SJ1, "all", "e1"), true);
check("employee filter drops other employee", matchesBoardFilters(SJ1, "all", "e2"), false);
check("employee filter drops unassigned", matchesBoardFilters(SJ2, "all", "e1"), false);
check("both filters AND", matchesBoardFilters(SJ1, "s1", "e1"), true);
check("both: store fails", matchesBoardFilters(SJ2, "s1", "e1"), false);
check("both: employee fails", matchesBoardFilters(SJ1, "s1", "e9"), false);
check("neither constraint", matchesBoardFilters(SJ2, "all", "all"), true);
check("undefined = no constraint", matchesBoardFilters(SJ2, undefined, undefined), true);

// --- drift guard: the server-side filter list IS the column set ---
check(
  "BOARD_STATES = the 6 rendered columns",
  [...BOARD_STATES],
  [
    "Quoted",
    "Sold",
    "Waiting for Inventory",
    "Ready to Schedule",
    "Scheduled",
    "Sleep Trial",
  ]
);
check(
  "every board state is a real journey state",
  BOARD_STATES.every((s) => (SLEEP_JOURNEY_STATES as readonly string[]).includes(s)),
  true
);

console.log(failures === 0 ? "\nAll tests passed." : `\n${failures} FAILURES`);
process.exit(failures === 0 ? 0 : 1);
