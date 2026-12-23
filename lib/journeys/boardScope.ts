// ============================================================
// Board-scope helpers (P3-lite). Pure module — no supabase — so
// scripts/test_board_scope.ts can exercise every branch directly.
// ============================================================
import { phoneDigitsMatch } from "../customers/search.ts";

// The fields the Board search matcher reads — structural so this file
// never needs to import queries.ts (which imports this file).
export type SearchableJourney = {
  journey_number: string | null;
  customer: {
    first_name: string;
    last_name: string;
    phone: string;
    phone2: string | null;
    email: string;
  } | null;
};

// The same matching rules fetchJourneys applied to its full result:
// SJ-number candidates (prefix/padding tolerant), then customer name /
// phone / phone2 / email. A blank term matches everything so callers
// can filter unconditionally.
export function buildJourneySearchMatcher(
  search: string | null | undefined
): (j: SearchableJourney) => boolean {
  const term = (search ?? "").trim().toLowerCase();
  if (!term) return () => true;
  const raw = (search ?? "")
    .trim()
    .toUpperCase()
    .replace(/[^A-Z0-9]/g, "");
  const stripped = raw.replace(/^SJ/, "");
  const numMatch = stripped.match(/^([A-Z]+[0-9]*?)([0-9]+)$/);
  const digitsOnly = /^\d+$/.test(raw);
  const numberCandidates = new Set<string>();
  if (numMatch) {
    const code = numMatch[1],
      digits = numMatch[2];
    numberCandidates.add(`SJ-${code}${digits}`);
    if (digits.length < 5)
      numberCandidates.add(`SJ-${code}${digits.padStart(5, "0")}`);
  } else if (digitsOnly) {
    numberCandidates.add(raw.padStart(5, "0"));
  }
  return (j) => {
    if (
      j.journey_number &&
      ((numMatch && numberCandidates.has(j.journey_number)) ||
        (digitsOnly && j.journey_number.endsWith(raw.padStart(5, "0"))))
    )
      return true;
    const customer = j.customer;
    if (!customer) return false;
    return (
      `${customer.first_name} ${customer.last_name}`
        .toLowerCase()
        .includes(term) ||
      customer.phone.toLowerCase().includes(term) ||
      phoneDigitsMatch(customer.phone, term) ||
      phoneDigitsMatch(customer.phone2, term) ||
      customer.email.toLowerCase().includes(term)
    );
  };
}

// The open panel keeps showing its journey even after the server-side
// board scope drops it (cancelled, completed, or moved out of the
// filter from inside the panel). Returns the same array when the
// journey is already loaded so memo deps stay stable.
export function mergeSelectedJourney<T extends { id: string }>(
  journeys: T[],
  selected: T | null | undefined
): T[] {
  if (!selected || journeys.some((j) => j.id === selected.id)) {
    return journeys;
  }
  return [...journeys, selected];
}

// Journeys the Board must still know about although they fall outside
// the state filter: journeys with a COMMITTED return/exchange action
// (a commit writes no state event — event_to_state maps no *_COMMITTED
// type — so the action outlives the journey's own state) and journeys
// with in-progress trial items. Union minus already-loaded ids.
export function boardSupplementalJourneyIds(
  loadedIds: readonly string[],
  openActionJourneyIds: readonly string[],
  parkedTrialJourneyIds: readonly string[]
): string[] {
  const loaded = new Set(loadedIds);
  const out = new Set<string>();
  for (const id of openActionJourneyIds) {
    if (!loaded.has(id)) out.add(id);
  }
  for (const id of parkedTrialJourneyIds) {
    if (!loaded.has(id)) out.add(id);
  }
  return Array.from(out);
}

// Supplemental journeys are fetched by id only — the user's store and
// employee filters are applied in memory here, with the same
// "all"/undefined-means-no-constraint rule fetchBoardJourneys uses.
export function matchesBoardFilters<
  T extends { store_id: string; assigned_employee_id: string | null }
>(
  journey: T,
  storeId: string | null | undefined,
  employeeFilter: string | null | undefined
): boolean {
  if (storeId && storeId !== "all" && journey.store_id !== storeId) {
    return false;
  }
  if (
    employeeFilter &&
    employeeFilter !== "all" &&
    journey.assigned_employee_id !== employeeFilter
  ) {
    return false;
  }
  return true;
}
