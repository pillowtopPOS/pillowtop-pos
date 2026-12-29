import { createClient } from "@/lib/supabase/client";
import { describeError } from "@/lib/utils";
import type { SleepJourneyState } from "@/lib/constants";
import { BOARD_STATES } from "@/lib/constants";
import type { JourneyEventType } from "./state";
import { buildJourneySearchMatcher } from "./boardScope";
import type { OpenTrialAction } from "./exchange";
import { partitionWork } from "./exchange";
import { hasPermission } from "@/lib/inventory/queries";
import { isReturnedTrialItem } from "./returns";
import {
  getSessionContext,
  invalidateSessionContext,
} from "@/lib/session/sessionContext";
import { storeWallClockToUtcIso } from "@/lib/delivery/availability";
import {
  orderFulfillmentFromLines,
  pickupShortOnly,
  pickupShortNoticeText,
} from "./fulfillmentGroups";

export type JourneyWithDetails = {
  id: string;
  current_state: SleepJourneyState;
  journey_number: string | null;
  product_summary: string | null;
  price: number | null;
  cancelled_at: string | null;
  fulfillment_type: "delivery" | "pickup";
  delivered_at: string | null;
  inventory_ready_notified_at: string | null;
  trial_length_nights: number | null;
  minimum_adjustment_nights: number | null;
  created_at: string;
  updated_at: string;
  store_id: string;
  assigned_employee_id: string | null;
  // Exchange Builder (087): 'EXCHANGE' marks a replacement journey;
  // parent_journey_id points back to the original sale.
  sale_kind: "STANDARD" | "EXCHANGE";
  parent_journey_id: string | null;
  exchange_action_id: string | null;
  // m145: per-order ship-to. Null means the customer's primary address.
  ship_to_address_id: string | null;
  ship_to: {
    id: string;
    label: string | null;
    street_address: string;
    street_address_line_2: string | null;
    city: string | null;
    state: string | null;
    zip_code: string | null;
  } | null;
  customer: {
    id: string;
    first_name: string;
    last_name: string;
    phone: string;
    phone2: string | null;
    email: string;
    street_address: string | null;
    street_address_line_2: string | null;
    city: string | null;
    state: string | null;
    zip_code: string | null;
  } | null;
  employee: {
    id: string;
    name: string;
  } | null;
  store: {
    id: string;
    name: string;
    trial_length_nights: number;
    minimum_adjustment_nights: number | null;
    trial_ending_warning_days: number | null;
  } | null;
};

const JOURNEY_DETAIL_SELECT = `id, journey_number, current_state, product_summary, price, cancelled_at, fulfillment_type, delivered_at, inventory_ready_notified_at, trial_length_nights, minimum_adjustment_nights, created_at, updated_at, store_id, assigned_employee_id, sale_kind, parent_journey_id, exchange_action_id, ship_to_address_id,
      ship_to:customer_addresses!ship_to_address_id ( id, label, street_address, street_address_line_2, city, state, zip_code ),
      customer:customers!customer_id ( id, first_name, last_name, phone, phone2, email, street_address, street_address_line_2, city, state, zip_code ),
      employee:employees!assigned_employee_id ( id, name ),
      store:stores!store_id ( id, name, trial_length_nights, minimum_adjustment_nights, trial_ending_warning_days )`;

export type JourneyEvent = {
  id: string;
  journey_id: string;
  event_type: string;
  event_data: Record<string, unknown> | null;
  outcome: string | null;
  triggered_by: string;
  created_at: string;
};

export type JourneyReassignmentEvent = {
  id: string;
  journey_id: string;
  from_store_id: string | null;
  to_store_id: string | null;
  from_employee_id: string | null;
  to_employee_id: string | null;
  reason: string | null;
  actor_employee_id: string | null;
  created_at: string;
  from_store: { id: string; name: string } | null;
  to_store: { id: string; name: string } | null;
  from_employee: { id: string; name: string } | null;
  to_employee: { id: string; name: string } | null;
  actor: { id: string; name: string } | null;
};

export type FollowUp = {
  id: string;
  journey_id: string;
  employee_id: string | null;
  type: "quote" | "deposit" | "interaction" | "sleep_concern" | "inventory_shortage";
  due_at: string;
  completed_at: string | null;
  notes: string | null;
  method: string | null;
  journey_interaction_id: string | null;
  sleep_concern_id: string | null;
  journey?: JourneyWithDetails;
  sleep_concerns?: { status: string } | null;
};

export const FOLLOW_UP_METHOD_LABELS: Record<string, string> = {
  call: "Call",
  text: "Text",
  email: "Email",
  in_person: "In person",
};

export const FOLLOW_UP_TYPE_LABELS: Record<string, string> = {
  quote: "Quote",
  deposit: "Deposit",
  interaction: "Follow-up",
  sleep_concern: "Sleep Concern",
};

export type JourneyLineItem = {
  id: string;
  journey_id: string;
  product_id: string | null;
  item_name: string;
  quantity: number;
  unit_price: number;
  fulfillment_type_override?: "delivery" | "pickup" | null;
  pickup_location_id?: string | null;
  pair_group_id?: string | null;
  sold_condition?: string | null;
  trial_ineligible_reason?: string | null;
  // Set on lines written by an exchange commit (088): replacement, fee,
  // other fees and the negative credit line. RLS-locked client-side.
  exchange_action_id?: string | null;
  // 093: 'replacement' | 'exchange_fee' | 'other_fees' | 'credit' on the
  // flagged lines; null on ordinary lines (including exchange add-ons).
  exchange_line_role?: string | null;
  created_at: string;
  updated_at: string;
};

export type Opportunity = {
  id: string;
  first_name: string;
  last_name: string;
  phone: string;
  email: string;
  product_summary: string | null;
  source: string | null;
  notes: string | null;
  status: string;
  store_id: string;
  created_at: string;
};

export type Store = {
  id: string;
  company_id: string;
  name: string;
  store_code: string | null;
  address: string | null;
  street_address: string | null;
  city: string | null;
  state: string | null;
  zip_code: string | null;
  phone: string | null;
  is_active: boolean;
  trial_length_nights: number;
  minimum_adjustment_nights: number | null;
  trial_ending_warning_days: number | null;
  location_type: "STORE" | "WAREHOUSE" | "WAREHOUSE_QUARANTINE";
  parent_location_id: string | null;
  assigned_warehouse_id: string | null;
  transfer_schedule_day: number | null;
  // Arrives with migration 066; absent from fetchStores until then so the app
  // keeps working pre-migration. StoreManagement merges it in separately.
  timezone?: string | null;
  created_at?: string | null;
};

export type EmployeeRole =
  | "owner"
  | "manager"
  | "sales"
  | "admin"
  | "employee";

export type Employee = {
  id: string;
  name: string;
  first_name: string;
  last_name: string | null;
  role: string;
  home_store_id: string | null;
  auth_user_id: string | null;
  birthday: string | null;
  hire_date: string | null;
  is_active: boolean;
};

// IMPORTANT: this string must stay identical to EMPLOYEE_COLUMNS in
// lib/session/sessionContext.ts — scripts/test_session_context.ts asserts it.
// (Not imported from there to avoid a module cycle: this file imports it.)
const EMPLOYEE_COLUMNS =
  "id, name, first_name, last_name, role, home_store_id, auth_user_id, birthday, hire_date, is_active";

export async function fetchJourneys(
  storeId?: string,
  search?: string,
  assignedEmployeeId?: string
): Promise<JourneyWithDetails[]> {
  const supabase = createClient();

  let query = supabase
    .from("sleep_journeys")
    .select(JOURNEY_DETAIL_SELECT)
    .order("updated_at", { ascending: false });

  if (storeId && storeId !== "all") {
    query = query.eq("store_id", storeId);
  }

  if (assignedEmployeeId && assignedEmployeeId !== "all") {
    query = query.eq("assigned_employee_id", assignedEmployeeId);
  }

  const { data, error } = await query;

  if (error) {
    console.error("fetchJourneys error", error);
    return [];
  }

  let journeys = (data as unknown as JourneyWithDetails[]) ?? [];

  // The matcher is shared with the Board's in-memory search
  // (buildJourneySearchMatcher in boardScope.ts — keep them identical).
  if (search?.trim()) {
    journeys = journeys.filter(buildJourneySearchMatcher(search));
  }

  return journeys;
}

// P3-lite: the Board's own fetch. Same row shape as fetchJourneys but
// server-filtered to the states the board can render — BOARD_STATES is
// the same constant the column memo maps over, so the two can never
// drift — and to non-cancelled rows. Other callers (spiffs,
// purchase-orders/new) keep the unfiltered fetchJourneys. The Board
// applies its search in memory on this set; journeys outside the
// filter that still matter (open trial actions, in-progress trial
// items) come back via fetchJourneysByIds.
export async function fetchBoardJourneys(
  storeId?: string,
  assignedEmployeeId?: string
): Promise<JourneyWithDetails[]> {
  const supabase = createClient();
  let query = supabase
    .from("sleep_journeys")
    .select(JOURNEY_DETAIL_SELECT)
    .in("current_state", [...BOARD_STATES])
    .is("cancelled_at", null)
    .order("updated_at", { ascending: false });

  if (storeId && storeId !== "all") {
    query = query.eq("store_id", storeId);
  }

  if (assignedEmployeeId && assignedEmployeeId !== "all") {
    query = query.eq("assigned_employee_id", assignedEmployeeId);
  }

  const { data, error } = await query;
  if (error) {
    console.error("fetchBoardJourneys error", error);
    return [];
  }
  return (data as unknown as JourneyWithDetails[]) ?? [];
}

// P3-lite supplement: a small id-list fetch for journeys that fall
// outside the board state filter but still matter to it (open
// RETURN/EXCHANGE actions, in-progress trial items). No state or
// cancelled filter — the caller decides what to show.
export async function fetchJourneysByIds(
  ids: string[]
): Promise<JourneyWithDetails[]> {
  if (ids.length === 0) return [];
  const supabase = createClient();
  const { data, error } = await supabase
    .from("sleep_journeys")
    .select(JOURNEY_DETAIL_SELECT)
    .in("id", ids)
    .order("updated_at", { ascending: false });
  if (error) {
    console.error("fetchJourneysByIds error", error);
    return [];
  }
  return (data as unknown as JourneyWithDetails[]) ?? [];
}

export async function fetchJourneyEvents(journeyId: string): Promise<JourneyEvent[]> {
  const supabase = createClient();
  const { data, error } = await supabase
    .from("journey_events")
    .select("*")
    .eq("journey_id", journeyId)
    .order("created_at", { ascending: true });

  if (error) {
    console.error(`fetchJourneyEvents error: ${describeError(error)}`);
    return [];
  }

  return (data as unknown as JourneyEvent[]) ?? [];
}

export const REASSIGNMENT_ROLES = ["owner", "admin", "manager"];

export function canReassignJourneys(role: string | null | undefined): boolean {
  return !!role && REASSIGNMENT_ROLES.includes(role);
}

export async function fetchJourneyById(
  journeyId: string
): Promise<JourneyWithDetails | null> {
  const supabase = createClient();
  const { data, error } = await supabase
    .from("sleep_journeys")
    .select(JOURNEY_DETAIL_SELECT)
    .eq("id", journeyId)
    .maybeSingle();

  if (error) {
    console.error(`fetchJourneyById error: ${describeError(error)}`);
    return null;
  }

  return (data as unknown as JourneyWithDetails) ?? null;
}

export async function fetchJourneyReassignments(
  journeyId: string
): Promise<JourneyReassignmentEvent[]> {
  const supabase = createClient();
  const { data, error } = await supabase
    .from("journey_reassignment_events")
    .select(
      `id, journey_id, from_store_id, to_store_id, from_employee_id, to_employee_id, reason, actor_employee_id, created_at,
      from_store:stores!from_store_id ( id, name ),
      to_store:stores!to_store_id ( id, name ),
      from_employee:employees!from_employee_id ( id, name ),
      to_employee:employees!to_employee_id ( id, name ),
      actor:employees!actor_employee_id ( id, name )`
    )
    .eq("journey_id", journeyId)
    .order("created_at", { ascending: false });

  if (error) {
    console.error(`fetchJourneyReassignments error: ${describeError(error)}`);
    return [];
  }

  return (data as unknown as JourneyReassignmentEvent[]) ?? [];
}

async function insertReassignment(row: {
  journey_id: string;
  to_store_id?: string;
  to_employee_id?: string;
  reason: string | null;
}) {
  const supabase = createClient();

  const {
    data: { session },
    error: sessionError,
  } = await supabase.auth.refreshSession();

  if (sessionError || !session?.user) {
    throw new Error("Not authenticated");
  }

  const { error } = await supabase.from("journey_reassignment_events").insert(row);
  if (error) throw new Error(error.message);
}

export async function updateJourneyFulfillment(
  journeyId: string,
  fulfillmentType: "delivery" | "pickup"
) {
  const supabase = createClient();
  const { error } = await supabase
    .from("sleep_journeys")
    .update({ fulfillment_type: fulfillmentType })
    .eq("id", journeyId);
  if (error) throw new Error(error.message);
}

export async function reassignJourneyStore(
  journeyId: string,
  toStoreId: string,
  reason?: string
) {
  await insertReassignment({
    journey_id: journeyId,
    to_store_id: toStoreId,
    reason: reason?.trim() ? reason.trim() : null,
  });
}

export async function reassignJourneyEmployee(
  journeyId: string,
  toEmployeeId: string,
  reason?: string
) {
  await insertReassignment({
    journey_id: journeyId,
    to_employee_id: toEmployeeId,
    reason: reason?.trim() ? reason.trim() : null,
  });
}

export async function fetchJourneyFollowUps(journeyId: string): Promise<FollowUp[]> {
  const supabase = createClient();
  const { data, error } = await supabase
    .from("follow_ups")
    .select("*")
    .eq("journey_id", journeyId)
    .order("due_at", { ascending: true });

  if (error) {
    console.error(`fetchJourneyFollowUps error: ${describeError(error)}`);
    return [];
  }

  return (data as unknown as FollowUp[]) ?? [];
}

export async function fetchStores(activeOnly = false): Promise<Store[]> {
  const ctx = await getSessionContext();
  const stores = ctx?.stores ?? [];
  return activeOnly ? stores.filter((s) => s.is_active) : stores;
}

/** Oct 30 rule (store-picker): active-store pickers list only real STORE
 *  locations. WAREHOUSE and WAREHOUSE_QUARANTINE rows appear only for a
 *  warehouse-based employee, defined the same way as the DB helper
 *  (home_store_id points at a WAREHOUSE location). The home store type is
 *  looked up inside the same stores list. Display-only filtering; a
 *  server-side guard on active_store_id is a separate item. */
export function selectableStores(
  stores: Store[],
  currentEmployee: Employee | null
): Store[] {
  const homeType = stores.find(
    (s) => s.id === currentEmployee?.home_store_id
  )?.location_type;
  if (homeType === "WAREHOUSE") return stores;
  return stores.filter((s) => s.location_type === "STORE");
}

export async function createStore(store: Partial<Store>) {
  const supabase = createClient();
  const { data, error } = await supabase
    .from("stores")
    .insert({
      company_id: store.company_id,
      name: store.name,
      store_code: store.store_code?.trim() || null,
      street_address: store.street_address,
      city: store.city,
      state: store.state,
      zip_code: store.zip_code,
      phone: store.phone,
      is_active: store.is_active ?? true,
      // Store-level trial fields are retired (L5): trial terms come from the
      // company Sleep Trial policy. The columns still exist until Phase 4 and
      // take their DB defaults (120/60/14).
      location_type: (store.location_type as any) ?? "STORE",
      assigned_warehouse_id: store.assigned_warehouse_id ?? null,
      transfer_schedule_day: store.transfer_schedule_day ?? null,
      // undefined is dropped by JSON serialization, so pre-migration callers
      // that don't pass a timezone don't break on the missing column.
      timezone: store.timezone,
    })
    .select("id")
    .single();

  if (error) throw new Error(error.message);
  invalidateSessionContext();
  return (data as { id: string } | null)?.id;
}

export async function updateStore(id: string, updates: Partial<Store>) {
  const supabase = createClient();
  const { data, error } = await supabase
    .from("stores")
    .update({
      name: updates.name,
      // undefined → field omitted from the PATCH, so partial updates
      // (e.g. toggling is_active) don't wipe an existing store code.
      store_code: updates.store_code === undefined ? undefined : updates.store_code?.trim() || null,
      street_address: updates.street_address,
      city: updates.city,
      state: updates.state,
      zip_code: updates.zip_code,
      phone: updates.phone,
      is_active: updates.is_active,
      // Store-level trial fields are retired (L5) — no longer written here.
      assigned_warehouse_id: updates.assigned_warehouse_id,
      transfer_schedule_day: updates.transfer_schedule_day ?? null,
      // undefined → field omitted from the PATCH; null clears the override.
      timezone: updates.timezone,
    })
    .eq("id", id)
    .select("id")
    .maybeSingle();

  if (error) throw new Error(error.message);
  if (!data) throw new Error("Store update failed - row not found or not authorized.");
  invalidateSessionContext();
}

export async function countActiveJourneysForStore(storeId: string): Promise<number> {
  const supabase = createClient();
  const { count, error } = await supabase
    .from("sleep_journeys")
    .select("id", { count: "exact", head: true })
    .eq("store_id", storeId)
    .neq("current_state", "Completed")
    .neq("current_state", "Cancelled")
    .is("cancelled_at", null);

  if (error) {
    console.error("countActiveJourneysForStore error", error);
    return 0;
  }
  return count ?? 0;
}

export async function fetchEmployees(activeOnly = false): Promise<Employee[]> {
  const ctx = await getSessionContext();
  const employees = ctx?.employees ?? [];
  return activeOnly ? employees.filter((e) => e.is_active) : employees;
}

export type EmployeeInput = {
  first_name: string;
  last_name: string | null;
  role: EmployeeRole;
  home_store_id: string | null;
  birthday: string | null;
  hire_date: string | null;
  is_active: boolean;
};

// No `.select()` here: the employees SELECT policy gates on is_employee_visible(),
// a security-definer function that re-queries employees and cannot see the row being
// inserted, so a RETURNING clause fails the policy and rolls the insert back.
export async function createEmployee(input: EmployeeInput) {
  const supabase = createClient();
  const { error } = await supabase.from("employees").insert({
    first_name: input.first_name,
    last_name: input.last_name,
    role: input.role,
    home_store_id: input.home_store_id,
    birthday: input.birthday,
    hire_date: input.hire_date,
    is_active: input.is_active,
  });

  if (error) throw new Error(error.message);
  invalidateSessionContext();
}

export type CreateEmployeeWithLoginInput = EmployeeInput & {
  email: string;
  password: string;
};

export async function createEmployeeWithLogin(input: CreateEmployeeWithLoginInput): Promise<Employee> {
  const res = await fetch("/api/employees", {
    method: "POST",
    headers: { "Content-Type": "application/json" },
    body: JSON.stringify(input),
  });

  const data = await res.json();
  if (!res.ok) {
    throw new Error(data.error ?? "Failed to create employee");
  }

  invalidateSessionContext();
  return data.employee;
}

export async function fetchEmployeeRoles(): Promise<string[]> {
  const res = await fetch("/api/employee-roles");
  if (!res.ok) {
    const data = await res.json();
    throw new Error(data.error ?? "Failed to load employee roles");
  }

  const data = await res.json();
  return data.roles ?? [];
}

export async function updateEmployee(
  id: string,
  updates: Partial<EmployeeInput>
) {
  const supabase = createClient();
  const { data, error } = await supabase
    .from("employees")
    .update(updates)
    .eq("id", id)
    .select("id")
    .maybeSingle();

  if (error) throw new Error(error.message);
  if (!data) {
    throw new Error("Employee update failed - row not found or not authorized.");
  }
  invalidateSessionContext();
}

export type Celebration = {
  employee_id: string;
  first_name: string;
  type: "birthday" | "anniversary";
  years: number | null;
};

function isSameMonthDay(date: string, today: Date) {
  const [, month, day] = date.split("-").map(Number);
  return month === today.getMonth() + 1 && day === today.getDate();
}

function yearsSince(date: string, today: Date) {
  const [year, month, day] = date.split("-").map(Number);
  let years = today.getFullYear() - year;
  const monthDayPassed =
    today.getMonth() + 1 > month ||
    (today.getMonth() + 1 === month && today.getDate() >= day);
  if (!monthDayPassed) years -= 1;
  return years;
}

// Company-wide: RLS already scopes employees to the caller's company, and celebrations
// are intentionally not filtered by store. Matching ignores the year.
export async function fetchTodaysCelebrations(
  today: Date = new Date()
): Promise<Celebration[]> {
  const employees = await fetchEmployees(true);
  const celebrations: Celebration[] = [];

  for (const employee of employees) {
    if (employee.birthday && isSameMonthDay(employee.birthday, today)) {
      celebrations.push({
        employee_id: employee.id,
        first_name: employee.first_name,
        type: "birthday",
        years: null,
      });
    }

    if (employee.hire_date && isSameMonthDay(employee.hire_date, today)) {
      const years = yearsSince(employee.hire_date, today);
      if (years > 0) {
        celebrations.push({
          employee_id: employee.id,
          first_name: employee.first_name,
          type: "anniversary",
          years,
        });
      }
    }
  }

  return celebrations;
}

export async function countActiveJourneysForEmployee(
  employeeId: string
): Promise<number> {
  const supabase = createClient();
  const { count, error } = await supabase
    .from("sleep_journeys")
    .select("id", { count: "exact", head: true })
    .eq("assigned_employee_id", employeeId)
    .neq("current_state", "Completed")
    .is("cancelled_at", null);

  if (error) {
    console.error("countActiveJourneysForEmployee error", error);
    return 0;
  }
  return count ?? 0;
}

export async function fetchCurrentEmployee(): Promise<Employee | null> {
  const ctx = await getSessionContext();
  return ctx?.employee ?? null;
}

/** Live (not CLOSED/VOIDED) sleep-trial item statuses for journeys that
 *  have at least one item parked in an exchange/return. Two queries so no
 *  .in() list ever grows with board size - the first selects only the
 *  affected journey ids (inherently a small set), the second fetches
 *  their live items. On any error: logs and returns an empty map, so
 *  callers keep showing every journey instead of hiding wrongly. */
export async function fetchLiveTrialItemStatuses(): Promise<
  Map<string, string[]>
> {
  const map = new Map<string, string[]>();
  const supabase = createClient();

  const { data: parked, error: parkedError } = await supabase
    .from("sleep_trial_items")
    .select("journey_id")
    .in("status", ["EXCHANGE_IN_PROGRESS", "RETURN_IN_PROGRESS"]);
  if (parkedError) {
    console.error(
      "fetchLiveTrialItemStatuses parked-items error",
      parkedError
    );
    return map;
  }
  const journeyIds = Array.from(
    new Set(
      ((parked ?? []) as { journey_id: string }[]).map((r) => r.journey_id)
    )
  );
  if (journeyIds.length === 0) return map;

  const { data, error } = await supabase
    .from("sleep_trial_items")
    .select("journey_id,status")
    .in("journey_id", journeyIds)
    .not("status", "in", '("CLOSED","VOIDED")');
  if (error) {
    console.error("fetchLiveTrialItemStatuses error", error);
    return map;
  }
  for (const row of (data ?? []) as { journey_id: string; status: string }[]) {
    const list = map.get(row.journey_id) ?? [];
    list.push(row.status);
    map.set(row.journey_id, list);
  }
  return map;
}

export function subscribeToJourneyChanges(callback: () => void) {
  const supabase = createClient();

  const channel = supabase
    .channel("journey_changes")
    .on(
      "postgres_changes",
      { event: "*", schema: "public", table: "sleep_journeys" },
      callback
    )
    .on(
      "postgres_changes",
      { event: "INSERT", schema: "public", table: "journey_events" },
      callback
    )
    // Trial-item closes (returns, exchanges) do not always write a
    // journey_events row, so the badge reads need this table too.
    .on(
      "postgres_changes",
      { event: "*", schema: "public", table: "sleep_trial_items" },
      callback
    )
    .subscribe();

  return () => {
    supabase.removeChannel(channel);
  };
}

export async function recordJourneyEvent(
  journeyId: string,
  eventType: JourneyEventType,
  eventData: Record<string, unknown> = {}
) {
  // m147: delivery_completed is written only by the
  // complete_journey_fulfillment RPC, which enforces permissions,
  // state rules, and backdate reasons. A direct insert is refused by
  // the database; fail loudly here so no caller can regress to it.
  if (eventType === "delivery_completed") {
    throw new Error(
      "delivery_completed must go through completeJourneyFulfillment()."
    );
  }

  const supabase = createClient();

  const {
    data: { session },
    error: sessionError,
  } = await supabase.auth.refreshSession();

  if (sessionError || !session?.user) {
    throw new Error("Not authenticated");
  }

  // m183: the table is closed to direct inserts; this definer RPC is the
  // only write path and whitelists the client-owned event types itself.
  const { error } = await supabase.rpc("record_journey_event", {
    p_journey_id: journeyId,
    p_event_type: eventType,
    p_event_data: eventData,
  });

  if (error) {
    throw new Error(error.message);
  }
}

export type CompleteFulfillmentResult = {
  journey_id: string;
  delivered_at: string;
  method: "pickup" | "delivery";
  backdated: boolean;
  state: string;
};

// The only supported way to mark an order delivered or picked up
// (m147). completedOn null means "today in the store's time zone";
// the RPC resolves it server-side. The database's plain-English
// errors are thrown as-is for the caller to display.
export async function completeJourneyFulfillment(
  journeyId: string,
  options: { completedOn?: string | null; reason?: string | null } = {}
): Promise<CompleteFulfillmentResult> {
  const supabase = createClient();
  const { data, error } = await supabase.rpc("complete_journey_fulfillment", {
    p_journey_id: journeyId,
    p_completed_on: options.completedOn ?? null,
    p_reason: options.reason ?? null,
  });
  if (error) throw new Error(error.message);
  return data as CompleteFulfillmentResult;
}

export type RecordFulfillmentResult = {
  fulfillment_id: string;
  units: number;
  is_closing: boolean;
  method: "pickup" | "delivery";
  completed_on: string;
  state: string;
};

// m156: per-unit handover. Caller passes the lines and quantities leaving
// now; the RPC allocates unit indexes, checks permissions per method,
// decrements stock, starts trial items, and emits either
// journey_fulfillment_recorded (partial) or delivery_completed (closing).
// The database's plain-English errors are thrown as-is for display.
export async function recordJourneyFulfillment(
  journeyId: string,
  lines: { lineItemId: string; quantity: number }[],
  opts: { completedOn?: string | null; reason?: string | null } = {}
): Promise<RecordFulfillmentResult> {
  const supabase = createClient();
  const { data, error } = await supabase.rpc("record_journey_fulfillment", {
    p_journey_id: journeyId,
    p_lines: lines.map((l) => ({
      line_item_id: l.lineItemId,
      quantity: l.quantity,
    })),
    p_completed_on: opts.completedOn ?? null,
    p_reason: opts.reason ?? null,
  });
  if (error) throw new Error(error.message);
  return data as RecordFulfillmentResult;
}

export type JourneyFulfillment = {
  id: string;
  method: "pickup" | "delivery";
  completed_on: string;
  recorded_by_name: string | null;
  backdated: boolean;
  is_closing: boolean;
  location_id: string | null;
};

export type JourneyFulfillmentSummary = {
  byLine: Record<string, number>;
  fulfillments: JourneyFulfillment[];
  // Latest fulfillment touching each line, for the order summary's
  // "Picked up Nov 19" per-line status. Keyed by line_item_id.
  lastOutByLine: Record<string, { completed_on: string; method: "pickup" | "delivery" }>;
};

// Slice 2a: what has been handed over on this order. byLine maps each
// line_item_id to its handed-over unit count; fulfillments lists the
// handover records newest first. Throws on read failure so callers do not
// mistake an error for "nothing handed over".
export async function fetchJourneyFulfillmentSummary(
  journeyId: string
): Promise<JourneyFulfillmentSummary> {
  const supabase = createClient();
  const [{ data: units, error: unitsError }, { data: fulfillments, error: fulfillmentsError }] =
    await Promise.all([
      supabase
        .from("journey_fulfillment_units")
        .select("line_item_id, unit_index, fulfillment_id")
        .eq("journey_id", journeyId),
      supabase
        .from("journey_fulfillments")
        .select("id, method, completed_on, recorded_by_name, backdated, is_closing, location_id")
        .eq("journey_id", journeyId)
        .order("recorded_at", { ascending: false }),
    ]);
  if (unitsError) throw new Error(unitsError.message);
  if (fulfillmentsError) throw new Error(fulfillmentsError.message);

  const byLine: Record<string, number> = {};
  const fulfillById = new Map(
    ((fulfillments ?? []) as JourneyFulfillment[]).map((f) => [f.id, f])
  );
  const lastOutByLine: JourneyFulfillmentSummary["lastOutByLine"] = {};
  for (const row of (units ?? []) as { line_item_id: string; fulfillment_id: string }[]) {
    byLine[row.line_item_id] = (byLine[row.line_item_id] ?? 0) + 1;
    const f = fulfillById.get(row.fulfillment_id);
    if (f) {
      const cur = lastOutByLine[row.line_item_id];
      if (!cur || f.completed_on > cur.completed_on) {
        lastOutByLine[row.line_item_id] = {
          completed_on: f.completed_on,
          method: f.method,
        };
      }
    }
  }
  return {
    byLine,
    fulfillments: (fulfillments ?? []) as JourneyFulfillment[],
    lastOutByLine,
  };
}

// Board badge helper: handed-over unit counts for many journeys in one
// read. Missing journeys simply have no key.
export async function fetchJourneysFulfillmentCounts(
  journeyIds: string[]
): Promise<Record<string, number>> {
  if (journeyIds.length === 0) return {};
  const supabase = createClient();
  const { data, error } = await supabase
    .from("journey_fulfillment_units")
    .select("journey_id")
    .in("journey_id", journeyIds);
  if (error) {
    console.error("fetchJourneysFulfillmentCounts error", error);
    return {};
  }
  const out: Record<string, number> = {};
  for (const row of (data ?? []) as { journey_id: string }[]) {
    out[row.journey_id] = (out[row.journey_id] ?? 0) + 1;
  }
  return out;
}

// Board load dedup: ONE read of journey_fulfillment_units plus one of
// journey_fulfillments feeding both the per-journey handed-over count
// (old fetchJourneysFulfillmentCounts) and the per-line groups
// (fetchJourneysFulfillmentGroups). The old helpers stay for
// single-journey callers; the Board uses this so the unit rows are
// fetched once. Identical derivation -> identical output.
export async function fetchJourneysFulfillmentData(
  journeyIds: string[]
): Promise<{
  counts: Record<string, number>;
  groups: Record<
    string,
    { byLine: Record<string, number>; fulfillmentMethods: string[] }
  >;
}> {
  const counts: Record<string, number> = {};
  const groups: Record<
    string,
    { byLine: Record<string, number>; fulfillmentMethods: string[] }
  > = {};
  if (journeyIds.length === 0) return { counts, groups };
  const supabase = createClient();
  const [{ data: units, error: unitsError }, { data: fulfillments, error: fulErr }] =
    await Promise.all([
      supabase
        .from("journey_fulfillment_units")
        .select("journey_id, line_item_id, fulfillment_id")
        .in("journey_id", journeyIds),
      supabase
        .from("journey_fulfillments")
        .select("id, journey_id, method")
        .in("journey_id", journeyIds),
    ]);
  if (unitsError || fulErr) {
    console.error("fetchJourneysFulfillmentData error", unitsError ?? fulErr);
    return { counts: {}, groups: {} };
  }
  for (const f of (fulfillments ?? []) as {
    id: string;
    journey_id: string;
    method: string;
  }[]) {
    const entry = groups[f.journey_id] ?? { byLine: {}, fulfillmentMethods: [] };
    entry.fulfillmentMethods.push(f.method);
    groups[f.journey_id] = entry;
  }
  for (const u of (units ?? []) as {
    journey_id: string;
    line_item_id: string;
    fulfillment_id: string;
  }[]) {
    counts[u.journey_id] = (counts[u.journey_id] ?? 0) + 1;
    const entry = groups[u.journey_id] ?? { byLine: {}, fulfillmentMethods: [] };
    entry.byLine[u.line_item_id] = (entry.byLine[u.line_item_id] ?? 0) + 1;
    groups[u.journey_id] = entry;
  }
  return { counts, groups };
}

// S2 board bulk read: per-line handed-over counts plus the fulfillment
// methods recorded, for many journeys in two queries. The derived
// mixed-order labels ("Delivered, pickup items waiting") need both —
// a total count alone cannot tell which group went out.
export async function fetchJourneysFulfillmentGroups(
  journeyIds: string[]
): Promise<
  Record<
    string,
    { byLine: Record<string, number>; fulfillmentMethods: string[] }
  >
> {
  if (journeyIds.length === 0) return {};
  const supabase = createClient();
  const [{ data: units, error: unitsError }, { data: fulfillments, error: fulErr }] =
    await Promise.all([
      supabase
        .from("journey_fulfillment_units")
        .select("journey_id, line_item_id, fulfillment_id")
        .in("journey_id", journeyIds),
      supabase
        .from("journey_fulfillments")
        .select("id, journey_id, method")
        .in("journey_id", journeyIds),
    ]);
  if (unitsError || fulErr) {
    console.error("fetchJourneysFulfillmentGroups error", unitsError ?? fulErr);
    return {};
  }
  const out: Record<
    string,
    { byLine: Record<string, number>; fulfillmentMethods: string[] }
  > = {};
  for (const f of (fulfillments ?? []) as {
    id: string;
    journey_id: string;
    method: string;
  }[]) {
    const entry = out[f.journey_id] ?? { byLine: {}, fulfillmentMethods: [] };
    entry.fulfillmentMethods.push(f.method);
    out[f.journey_id] = entry;
  }
  for (const u of (units ?? []) as {
    journey_id: string;
    line_item_id: string;
    fulfillment_id: string;
  }[]) {
    const entry = out[u.journey_id] ?? { byLine: {}, fulfillmentMethods: [] };
    entry.byLine[u.line_item_id] = (entry.byLine[u.line_item_id] ?? 0) + 1;
    out[u.journey_id] = entry;
  }
  return out;
}

// S2 board bulk read: the line rows the group derivation needs — id,
// product, quantity, override and pickup location — for many journeys
// in one query. Aggregated readers can't tell groups apart.
export async function fetchJourneysLineItems(
  journeyIds: string[]
): Promise<
  Record<
    string,
    {
      id: string;
      product_id: string | null;
      quantity: number;
      fulfillment_type_override: "delivery" | "pickup" | null;
      pickup_location_id: string | null;
    }[]
  >
> {
  if (journeyIds.length === 0) return {};
  const supabase = createClient();
  const { data, error } = await supabase
    .from("journey_line_items")
    .select(
      "journey_id, id, product_id, quantity, fulfillment_type_override, pickup_location_id"
    )
    .in("journey_id", journeyIds);
  if (error) {
    console.error("fetchJourneysLineItems error", error);
    return {};
  }
  const out: Record<
    string,
    {
      id: string;
      product_id: string | null;
      quantity: number;
      fulfillment_type_override: "delivery" | "pickup" | null;
      pickup_location_id: string | null;
    }[]
  > = {};
  for (const row of (data ?? []) as {
    journey_id: string;
    id: string;
    product_id: string | null;
    quantity: number;
    fulfillment_type_override: "delivery" | "pickup" | null;
    pickup_location_id: string | null;
  }[]) {
    const { journey_id, ...line } = row;
    (out[journey_id] ??= []).push(line);
  }
  return out;
}

// S2 board bulk read: live inventory requirement rows (variant,
// location, status, quantities) for many journeys — the pickup group's
// stock-ready answer needs the location split, which the per-variant
// status map cannot give.
export async function fetchJourneysRequirements(
  journeyIds: string[]
): Promise<
  Record<
    string,
    {
      variant_id: string;
      location_id: string;
      status: string;
      quantity_required: number;
      quantity_fulfilled: number;
    }[]
  >
> {
  if (journeyIds.length === 0) return {};
  const supabase = createClient();
  const { data, error } = await supabase
    .from("journey_inventory_requirements")
    .select(
      "journey_id, variant_id, location_id, status, quantity_required, quantity_fulfilled"
    )
    .in("journey_id", journeyIds)
    .in("status", ["pending", "ready"]);
  if (error) {
    console.error("fetchJourneysRequirements error", error);
    return {};
  }
  const out: Record<
    string,
    {
      variant_id: string;
      location_id: string;
      status: string;
      quantity_required: number;
      quantity_fulfilled: number;
    }[]
  > = {};
  for (const row of (data ?? []) as {
    journey_id: string;
    variant_id: string;
    location_id: string;
    status: string;
    quantity_required: number;
    quantity_fulfilled: number;
  }[]) {
    (out[row.journey_id] ??= []).push(row);
  }
  return out;
}

// S2b: the pickup-item-short notice text for one order — the panel and
// the booking modal show the same line. Composes the shared helper with
// the journey row, its line items, live requirements and store names.
// null = nothing short (or a read failed; the notice is advisory so it
// fails closed rather than claiming a shortage).
export async function fetchPickupShortNotice(
  journeyId: string
): Promise<string | null> {
  const supabase = createClient();
  const [journeyRes, items, reqMap, stores] = await Promise.all([
    supabase
      .from("sleep_journeys")
      .select("store_id, fulfillment_type")
      .eq("id", journeyId)
      .maybeSingle(),
    fetchJourneyLineItems(journeyId),
    fetchJourneysRequirements([journeyId]),
    fetchStores(),
  ]);
  const journey = journeyRes.data as {
    store_id: string;
    fulfillment_type: "delivery" | "pickup";
  } | null;
  if (journeyRes.error || !journey) return null;
  const shorts = pickupShortOnly({
    items,
    orderFulfillment: journey.fulfillment_type,
    journeyStoreId: journey.store_id,
    requirements: reqMap[journeyId] ?? [],
  });
  if (!shorts || shorts.length === 0) return null;
  return pickupShortNoticeText(
    shorts,
    (loc) => stores.find((s) => s.id === loc)?.name ?? "the pickup store"
  );
}

// Board card helper: total line quantities for many journeys in one
// read, plus the effective-method mix of each journey's lines (for the
// "N of M picked up/delivered/items out" badge and the Pickup/Delivery
// chip). Missing journeys simply have no key; a failed read returns {}
// so callers show no badge rather than wrong numbers.
// Board load dedup: pure aggregation shared by fetchJourneysLineItemQuantities
// and the Board, which derives the same numbers from the wider
// fetchJourneysLineItems read (its columns are a superset) so
// journey_line_items is fetched once per load.
export function deriveJourneyLineItemQuantities(
  journeys: { id: string; fulfillment_type: "delivery" | "pickup" | null }[],
  rows: {
    journey_id: string;
    quantity: number;
    fulfillment_type_override: "delivery" | "pickup" | null;
  }[]
): Record<
  string,
  { units: number; hasPickupLine: boolean; hasDeliveryLine: boolean }
> {
  const types = new Map(journeys.map((j) => [j.id, j.fulfillment_type]));
  const out: Record<
    string,
    { units: number; hasPickupLine: boolean; hasDeliveryLine: boolean }
  > = {};
  for (const row of rows) {
    const entry = out[row.journey_id] ?? {
      units: 0,
      hasPickupLine: false,
      hasDeliveryLine: false,
    };
    entry.units += row.quantity ?? 0;
    const effective = row.fulfillment_type_override ?? types.get(row.journey_id);
    if (effective === "pickup") entry.hasPickupLine = true;
    if (effective === "delivery") entry.hasDeliveryLine = true;
    out[row.journey_id] = entry;
  }
  return out;
}

export async function fetchJourneysLineItemQuantities(
  journeys: { id: string; fulfillment_type: "delivery" | "pickup" | null }[]
): Promise<
  Record<
    string,
    { units: number; hasPickupLine: boolean; hasDeliveryLine: boolean }
  >
> {
  if (journeys.length === 0) return {};
  const supabase = createClient();
  const { data, error } = await supabase
    .from("journey_line_items")
    .select("journey_id, quantity, fulfillment_type_override")
    .in(
      "journey_id",
      journeys.map((j) => j.id)
    );
  if (error) {
    console.error("fetchJourneysLineItemQuantities error", error);
    return {};
  }
  return deriveJourneyLineItemQuantities(
    journeys,
    (data ?? []) as {
      journey_id: string;
      quantity: number;
      fulfillment_type_override: "delivery" | "pickup" | null;
    }[]
  );
}

// Total units on a line-item set; pairs with byLine counts for
// "N of M items out" displays.
export function totalUnits(lineItems: { quantity: number }[]): number {
  return (lineItems ?? []).reduce((sum, item) => sum + (item.quantity ?? 0), 0);
}

// m149: whether the current user may finalize a delivery
// (owner/admin role grant, warehouse manager, or a per-employee grant).
// Fetched once per panel open; the RPC re-checks on write.
export async function canFinalizeDelivery(): Promise<boolean> {
  const supabase = createClient();
  const { data, error } = await supabase.rpc("can_finalize_delivery");
  if (error) {
    console.error("can_finalize_delivery error", error);
    return false;
  }
  return data === true;
}

// m204 truck lock: whether the order sits on a BOOKED stop on a CLOSED
// delivery day. While locked the server rejects line edits, payments,
// cancels, refunds and new returns/exchanges for every role; delivery
// actions (mark delivered, cancel/move the stop, reopen the day) stay.
// A failed read reports not-locked — the server still enforces.
export type JourneyRouteLock = {
  locked: boolean;
  delivery_date: string | null;
  day_closed: boolean;
  has_active_stop: boolean;
  stop_status: string | null;
  truck_assigned: boolean;
  window_set: boolean;
  confirmation_call_logged: boolean;
  message: string | null;
};

export async function fetchJourneyRouteLock(
  journeyId: string
): Promise<JourneyRouteLock> {
  const supabase = createClient();
  const { data, error } = await supabase.rpc("journey_delivery_lock_status", {
    p_journey_id: journeyId,
  });
  if (error) {
    console.error("journey_delivery_lock_status error", error);
    return {
      locked: false,
      delivery_date: null,
      day_closed: false,
      has_active_stop: false,
      stop_status: null,
      truck_assigned: false,
      window_set: false,
      confirmation_call_logged: false,
      message: null,
    };
  }
  return data as JourneyRouteLock;
}

// Per-line stock readout for the completion dialog: requirement status
// keyed by variant_id (the line item's product_id). Only 'ready' and
// 'pending' drive the tag; 'cancelled' or a missing row means unknown.
export async function fetchJourneyRequirementStatuses(
  journeyId: string
): Promise<Record<string, string>> {
  const supabase = createClient();
  const { data, error } = await supabase
    .from("journey_inventory_requirements")
    .select("variant_id, status")
    .eq("journey_id", journeyId);
  if (error) {
    console.error("fetchJourneyRequirementStatuses error", error);
    return {};
  }
  const out: Record<string, string> = {};
  for (const row of (data ?? []) as { variant_id: string; status: string }[]) {
    out[row.variant_id] = row.status;
  }
  return out;
}

// Live (PENDING_FULFILLMENT / ACTIVE) sleep trial item statuses for one
// journey. Feeds the completion dialog's destination line so it matches
// complete_order_without_trial() (m149): no live item on a STANDARD order
// means the order lands on Completed, not Sleep Trial. Errors read as
// "unknown" (empty list is ambiguous, so callers pass null on failure).
export async function fetchJourneyLiveTrialStatuses(
  journeyId: string
): Promise<string[] | null> {
  const supabase = createClient();
  const { data, error } = await supabase
    .from("sleep_trial_items")
    .select("status")
    .eq("journey_id", journeyId)
    .in("status", [
      "PENDING_FULFILLMENT",
      "ACTIVE",
      "EXCHANGE_IN_PROGRESS",
      "RETURN_IN_PROGRESS",
    ]);
  if (error) {
    console.error("fetchJourneyLiveTrialStatuses error", error);
    return null;
  }
  return ((data ?? []) as { status: string }[]).map((r) => r.status);
}

export type TrialItemStatusRow = {
  id: string;
  line_item_id: string | null;
  status: string;
  close_reason: string | null;
  closed_at: string | null;
  product_name_snapshot: string | null;
};

/** Slice 2b: every non-VOIDED trial item on one journey. Powers the
 *  per-line "Returned" status and the order's returned pill. */
export async function fetchJourneyTrialItemRows(
  journeyId: string
): Promise<TrialItemStatusRow[]> {
  const supabase = createClient();
  const { data, error } = await supabase
    .from("sleep_trial_items")
    .select("id,line_item_id,status,close_reason,closed_at,product_name_snapshot")
    .eq("journey_id", journeyId)
    .neq("status", "VOIDED");
  if (error) {
    console.error("fetchJourneyTrialItemRows error", error);
    return [];
  }
  return (data ?? []) as TrialItemStatusRow[];
}

// Board load dedup: ONE sleep_trial_items read feeding both
// fetchReturnedTrialCounts (board journeys, non-VOIDED, close_reason)
// and fetchLiveTrialItemStatuses (parked journey discovery + their
// live items). The union filter covers both row sets:
//   (journey_id IN boardIds AND status != VOIDED)
//   OR (status IN exchange/return in progress — the parked set is
//       global and inherently small).
// Live statuses for a parked journey NOT on the board are a subset
// (only its parked rows are in the read); board consumers only look up
// board journeys, so nothing visible changes. The old helpers stay for
// single-journey callers.
export async function fetchBoardTrialItemData(
  journeyIds: string[]
): Promise<{
  returnedCounts: Record<string, { returned: number; total: number }>;
  liveStatuses: Map<string, string[]>;
}> {
  const returnedCounts: Record<string, { returned: number; total: number }> = {};
  const liveStatuses = new Map<string, string[]>();
  const board = new Set(journeyIds);
  const supabase = createClient();
  let query = supabase
    .from("sleep_trial_items")
    .select("journey_id, status, close_reason");
  if (journeyIds.length === 0) {
    query = query.in("status", [
      "EXCHANGE_IN_PROGRESS",
      "RETURN_IN_PROGRESS",
    ]);
  } else {
    query = query.or(
      `and(journey_id.in.(${journeyIds.join(",")}),status.neq.VOIDED),` +
        `status.in.(EXCHANGE_IN_PROGRESS,RETURN_IN_PROGRESS)`
    );
  }
  const { data, error } = await query;
  if (error) {
    console.error("fetchBoardTrialItemData error", error);
    return { returnedCounts, liveStatuses };
  }
  const rows = (data ?? []) as {
    journey_id: string;
    status: string;
    close_reason: string | null;
  }[];
  const parkedJourneys = new Set(
    rows
      .filter(
        (r) =>
          r.status === "EXCHANGE_IN_PROGRESS" ||
          r.status === "RETURN_IN_PROGRESS"
      )
      .map((r) => r.journey_id)
  );
  for (const row of rows) {
    if (board.has(row.journey_id) && row.status !== "VOIDED") {
      const entry = returnedCounts[row.journey_id] ?? {
        returned: 0,
        total: 0,
      };
      entry.total += 1;
      if (isReturnedTrialItem(row.status, row.close_reason)) {
        entry.returned += 1;
      }
      returnedCounts[row.journey_id] = entry;
    }
    if (
      parkedJourneys.has(row.journey_id) &&
      row.status !== "CLOSED" &&
      row.status !== "VOIDED"
    ) {
      const list = liveStatuses.get(row.journey_id) ?? [];
      list.push(row.status);
      liveStatuses.set(row.journey_id, list);
    }
  }
  return { returnedCounts, liveStatuses };
}

/** Slice 2b board badge: units CLOSED as RETURNED and total non-VOIDED
 *  trial items per journey, one batched read for every card on the
 *  board. RETURN_IN_PROGRESS also covers committed exchanges, so only
 *  closed items count. */
export async function fetchReturnedTrialCounts(
  journeyIds: string[]
): Promise<Record<string, { returned: number; total: number }>> {
  if (journeyIds.length === 0) return {};
  const supabase = createClient();
  const { data, error } = await supabase
    .from("sleep_trial_items")
    .select("journey_id,status,close_reason")
    .in("journey_id", journeyIds)
    .neq("status", "VOIDED");
  if (error) {
    console.error("fetchReturnedTrialCounts error", error);
    return {};
  }
  const out: Record<string, { returned: number; total: number }> = {};
  for (const row of (data ?? []) as {
    journey_id: string;
    status: string;
    close_reason: string | null;
  }[]) {
    const entry = out[row.journey_id] ?? { returned: 0, total: 0 };
    entry.total += 1;
    if (isReturnedTrialItem(row.status, row.close_reason)) {
      entry.returned += 1;
    }
    out[row.journey_id] = entry;
  }
  return out;
}

export async function cancelJourney(journeyId: string, reason: string) {
  const supabase = createClient();

  const {
    data: { session },
    error: sessionError,
  } = await supabase.auth.refreshSession();

  if (sessionError || !session?.user) {
    throw new Error("Not authenticated");
  }

  const { error } = await supabase.rpc("record_journey_event", {
    p_journey_id: journeyId,
    p_event_type: "journey_cancelled",
    p_event_data: { reason },
  });

  if (error) {
    throw new Error(error.message);
  }
}

export async function fetchJourneyLineItems(
  journeyId: string
): Promise<JourneyLineItem[]> {
  const supabase = createClient();
  const { data, error } = await supabase
    .from("journey_line_items")
    .select(
      "id, journey_id, product_id, item_name, quantity, unit_price, fulfillment_type_override, pickup_location_id, pair_group_id, sold_condition, trial_ineligible_reason, exchange_action_id, exchange_line_role, created_at, updated_at"
    )
    .eq("journey_id", journeyId)
    .order("created_at", { ascending: true });

  if (error) {
    console.error("fetchJourneyLineItems error", error);
    return [];
  }
  return (data as unknown as JourneyLineItem[]) ?? [];
}

export async function createJourneyLineItem(
  item: Omit<JourneyLineItem, "id" | "created_at" | "updated_at">
) {
  const supabase = createClient();
  const { error } = await supabase.from("journey_line_items").insert({
    journey_id: item.journey_id,
    product_id: item.product_id,
    item_name: item.item_name,
    quantity: item.quantity,
    unit_price: item.unit_price,
    fulfillment_type_override: item.fulfillment_type_override ?? null,
    pickup_location_id: item.pickup_location_id ?? null,
  });
  if (error) throw new Error(error.message);
}

export async function updateJourneyLineItem(
  id: string,
  updates: {
    quantity?: number;
    unit_price?: number;
    fulfillment_type_override?: "delivery" | "pickup" | null;
    pickup_location_id?: string | null;
  }
) {
  const supabase = createClient();
  const { error } = await supabase
    .from("journey_line_items")
    .update(updates)
    .eq("id", id);
  if (error) throw new Error(error.message);
}

export async function deleteJourneyLineItem(id: string) {
  const supabase = createClient();
  const { error } = await supabase.from("journey_line_items").delete().eq("id", id);
  if (error) throw new Error(error.message);
}

export async function updateCustomerAddress(
  customerId: string,
  address: {
    street_address: string | null;
    street_address_line_2: string | null;
    city: string | null;
    state: string | null;
    zip_code: string | null;
  }
) {
  const supabase = createClient();
  const { data, error, status, statusText } = await supabase
    .from("customers")
    .update(address)
    .eq("id", customerId)
    .select("id")
    .maybeSingle();

  if (error) throw new Error(error.message);
  if (!data) {
    throw new Error(
      status === 204
        ? "Customer address was not updated. You may not have permission to edit this customer."
        : `Customer address update returned no row (${status} ${statusText}).`
    );
  }
}

export type CustomerInput = {
  firstName: string;
  lastName: string;
  // Company customer (m143): the company name stands in for first_name and
  // last_name is stored blank; the database trigger mirrors it anyway.
  isCompany?: boolean;
  companyName?: string;
  phone: string;
  phone2?: string;
  email: string;
  referralSource?: string;
  streetAddress?: string;
  streetAddressLine2?: string;
  city?: string;
  state?: string;
  zipCode?: string;
};

export type LineItemInput = {
  productId: string | null;
  itemName: string;
  quantity: number;
  unitPrice: number;
  fulfillmentTypeOverride?: "delivery" | "pickup" | null;
  pickupLocationId?: string | null;
};

type BaseCreateInput = {
  customer: CustomerInput;
  // When set (repeat customer picked on the form), the journey reuses this
  // customers row instead of inserting a new one; changed fields are
  // written back to it once. company_id is set by the m142 trigger.
  customerId?: string | null;
  lineItems: LineItemInput[];
  storeId: string;
  assignedEmployeeId: string | null;
  fulfillmentType?: "delivery" | "pickup";
  // Optional contact person for a company customer. Inserted into
  // customer_contacts only after the journey exists, because contact
  // RLS requires the customer to have a visible order.
  contactPerson?: { name: string; phone?: string; role?: string } | null;
};

export type QuoteCreateInput = BaseCreateInput & {
  mode: "quote";
  quoteNotes?: string;
};

export type PurchaseCreateInput = BaseCreateInput & {
  mode: "purchase";
  paymentAmount: string;
  paymentMethod: string;
  followUpDueAt?: string;
};

export type CreateJourneyInput = QuoteCreateInput | PurchaseCreateInput;

export type CreateJourneyResult = {
  journeyId: string;
  customerId: string;
  // Set when the optional contact person could not be saved. The order
  // itself always succeeds; the caller surfaces this as a notice.
  contactWarning: string | null;
};

export type CreateJourneyHooks = {
  // Ids/flags from an earlier attempt: completed stages are skipped
  // instead of re-run, so a retry never mints a second customer or
  // journey.
  resume?: {
    customerId?: string | null;
    journeyId?: string | null;
    itemsSaved?: boolean;
    quoteEventSaved?: boolean;
  };
  // Called after each stage lands; the caller records it so a retry
  // after a failure can resume.
  onStage?: (
    stage: "customer" | "journey" | "items" | "quoteEvent",
    ids: {
      customerId?: string;
      journeyId?: string;
      journeyNumber?: string | null;
    }
  ) => void;
};

// Repeat customer: diff the form values against the stored row and
// write back only what changed. Scalars in one update; the address
// goes through updateCustomerAddress so its error handling and the
// m036 trigger apply. Exported so tests can exercise the exact
// write-back createJourney performs.
export async function syncRepeatCustomerFields(
  supabase: ReturnType<typeof createClient>,
  customerId: string,
  customer: CustomerInput
) {
  const { data: existing, error: existingError } = await supabase
    .from("customers")
    .select(
      "first_name, last_name, phone, phone2, email, referral_source, street_address, street_address_line_2, city, state, zip_code"
    )
    .eq("id", customerId)
    .single();

  if (existingError || !existing) {
    throw new Error(existingError?.message ?? "Selected customer not found");
  }
  // referral_source/phone2 are m142 columns and may be absent from the
  // generated types until the migration ships.
  const ex = existing as Record<string, string | null>;

  const scalarUpdates: Record<string, string | null> = {};
  const scalars: Array<[string, string | null | undefined, string | null]> = [
    ["phone", customer.phone, ex.phone],
    ["phone2", customer.phone2, ex.phone2],
    ["email", customer.email, ex.email],
    ["referral_source", customer.referralSource, ex.referral_source],
  ];
  for (const [col, next, prev] of scalars) {
    const nextTrim = next?.trim() || null;
    const prevTrim = prev?.trim() || null;
    if (nextTrim !== prevTrim) scalarUpdates[col] = nextTrim;
  }
  if (Object.keys(scalarUpdates).length > 0) {
    const { data: updated, error: updateError } = await supabase
      .from("customers")
      .update(scalarUpdates)
      .eq("id", customerId)
      .select("id")
      .maybeSingle();
    if (updateError) throw new Error(updateError.message);
    if (!updated) throw new Error("Could not update this customer");
  }

  const address = {
    street_address: customer.streetAddress ?? null,
    street_address_line_2: customer.streetAddressLine2 ?? null,
    city: customer.city ?? null,
    state: customer.state ?? null,
    zip_code: customer.zipCode ?? null,
  };
  const addressChanged =
    (address.street_address?.trim() || null) !== (ex.street_address?.trim() || null) ||
    (address.street_address_line_2?.trim() || null) !== (ex.street_address_line_2?.trim() || null) ||
    (address.city?.trim() || null) !== (ex.city?.trim() || null) ||
    (address.state?.trim() || null) !== (ex.state?.trim() || null) ||
    (address.zip_code?.trim() || null) !== (ex.zip_code?.trim() || null);
  if (addressChanged) {
    await updateCustomerAddress(customerId, address);
  }
}

export async function createJourney(
  input: CreateJourneyInput,
  hooks?: CreateJourneyHooks
): Promise<CreateJourneyResult> {
  const supabase = createClient();

  const {
    data: { session },
    error: sessionError,
  } = await supabase.auth.refreshSession();

  if (sessionError || !session?.user) {
    throw new Error("Not authenticated");
  }

  let customerId = hooks?.resume?.customerId ?? input.customerId ?? null;

  if (customerId) {
    await syncRepeatCustomerFields(supabase, customerId, input.customer);
  } else {
    customerId = crypto.randomUUID();

    const isCompany = input.customer.isCompany === true;
    const companyName = input.customer.companyName?.trim() || "";
    const { error: customerError } = await supabase.from("customers").insert({
      id: customerId,
      first_name: isCompany ? companyName || input.customer.firstName : input.customer.firstName,
      last_name: isCompany ? "" : input.customer.lastName,
      ...(isCompany
        ? { is_company: true, company_name: companyName || null }
        : {}),
      phone: input.customer.phone,
      phone2: input.customer.phone2?.trim() || null,
      email: input.customer.email,
      referral_source: input.customer.referralSource || null,
      street_address: input.customer.streetAddress ?? null,
      street_address_line_2: input.customer.streetAddressLine2 ?? null,
      city: input.customer.city ?? null,
      state: input.customer.state ?? null,
      zip_code: input.customer.zipCode ?? null,
    });

    if (customerError) {
      throw new Error(customerError.message);
    }
  }
  hooks?.onStage?.("customer", { customerId });

  let journeyId = hooks?.resume?.journeyId ?? null;
  if (!journeyId) {
    const firstItem = input.lineItems[0];
    const firstProductId = firstItem?.productId ?? null;

    // S2: the order-level type follows the lines when they agree — an
    // all-pickup order writes 'pickup', all-delivery writes 'delivery';
    // a mixed order keeps the form's select as the default group.
    const orderFulfillment = orderFulfillmentFromLines({
      requested: input.fulfillmentType ?? "delivery",
      lines: input.lineItems,
    });

    const { data: journey, error: journeyError } = await supabase
      .from("sleep_journeys")
      .insert({
        customer_id: customerId,
        store_id: input.storeId,
        assigned_employee_id: input.assignedEmployeeId,
        product_id: firstProductId,
        product_summary: firstItem?.itemName ?? null,
        fulfillment_type: orderFulfillment,
      })
      .select("id, journey_number")
      .single();

    if (journeyError || !journey) {
      throw new Error(journeyError?.message ?? "Failed to create journey");
    }
    journeyId = (journey as { id: string; journey_number?: string | null }).id;
    hooks?.onStage?.("journey", {
      journeyId,
      journeyNumber:
        (journey as { journey_number?: string | null }).journey_number ?? null,
    });
  }

  if (!hooks?.resume?.itemsSaved) {
    if (input.lineItems.length > 0) {
      const { error: itemsError } = await supabase
        .from("journey_line_items")
        .insert(
          input.lineItems.map((item) => ({
            journey_id: journeyId,
            product_id: item.productId,
            item_name: item.itemName,
            quantity: item.quantity,
            unit_price: item.unitPrice,
            fulfillment_type_override: item.fulfillmentTypeOverride ?? null,
            pickup_location_id: item.pickupLocationId ?? null,
          }))
        );

      if (itemsError) {
        throw new Error(itemsError.message);
      }
    }
    hooks?.onStage?.("items", {});
  }

  const total = input.lineItems.reduce(
    (sum, item) => sum + item.quantity * item.unitPrice,
    0
  );

  if (input.mode === "quote" && !hooks?.resume?.quoteEventSaved) {
    await recordJourneyEvent(
      journeyId,
      "quote_sent",
      {
        amount: total,
        notes: input.quoteNotes,
      }
    );
    hooks?.onStage?.("quoteEvent", {});
  }

  // Optional company contact person. Runs last so a failure here can
  // never fail or retry the order; the warning is returned instead.
  let contactWarning: string | null = null;
  const contactName = input.contactPerson?.name?.trim();
  if (contactName && customerId) {
    try {
      const wanted = contactName.toLowerCase();
      const { data: existing, error: lookupError } = await supabase
        .from("customer_contacts")
        .select("id, name")
        .eq("customer_id", customerId);
      if (lookupError) throw new Error(lookupError.message);
      const duplicate = (existing ?? []).some(
        (c) => (c.name ?? "").trim().toLowerCase() === wanted
      );
      if (!duplicate) {
        const { error: contactError } = await supabase
          .from("customer_contacts")
          .insert({
            customer_id: customerId,
            name: contactName,
            role_label: input.contactPerson?.role?.trim() || null,
            phone: input.contactPerson?.phone?.trim() || null,
          });
        if (contactError) throw new Error(contactError.message);
      }
    } catch (e: any) {
      contactWarning =
        e?.message ?? "The contact person could not be saved.";
    }
  }

  return { journeyId, customerId, contactWarning };
}

export type PaymentOutcome =
  | "SUCCEEDED"
  | "FAILED"
  | "UNKNOWN"
  | "CANCELLED"
  | "VOIDED"
  | "REFUNDED";

export async function fetchTotalPaid(journeyId: string): Promise<number> {
  const supabase = createClient();
  const { data, error } = await (supabase.rpc as any)("total_paid", {
    p_journey_id: journeyId,
  });
  if (error) throw new Error(error.message);
  return (data as number) ?? 0;
}

export async function recordPayment(
  journeyId: string,
  amount: number,
  paymentMethod: string,
  depositApprovalId?: string
): Promise<{ paymentEventId: string; outcome: PaymentOutcome }> {
  const supabase = createClient();

  const {
    data: { session },
    error: sessionError,
  } = await supabase.auth.refreshSession();

  if (sessionError || !session?.user) {
    throw new Error("Not authenticated");
  }

  const outcome: PaymentOutcome = paymentMethod.includes("timeout")
    ? "UNKNOWN"
    : paymentMethod.includes("failure")
    ? "FAILED"
    : "SUCCEEDED";

  const { data, error } = await supabase.rpc("record_payment_event", {
    p_journey_id: journeyId,
    p_event_data: { amount, payment_method: paymentMethod },
    p_idempotency_key: crypto.randomUUID(),
    p_outcome: outcome,
    p_actor_id: session.user.id,
    p_deposit_approval_id: depositApprovalId ?? null,
  });

  if (error) {
    throw new Error(error.message);
  }

  return { paymentEventId: data as string, outcome };
}

// The checkout's deposit follow-up picker produces a naive wall time
// ("2026-12-24T10:00") meant in the ORDER'S store timezone — but
// derive_journey_state casts naive strings in the DB session zone
// (UTC), shifting every picked time by the store's UTC offset.
// Convert to a real instant here, once, so every caller gets the same
// semantics. Resolution: the journey's store timezone, else the
// company business_timezone (same pick as fetchDeliveryCutoffContext).
// Fail-soft: an unparseable value or an unresolvable timezone sends
// the original string — checkout is never blocked — after one warn.
let followUpTzWarned = false;
async function followUpDueAtToUtc(
  local: string,
  journeyId: string
): Promise<string> {
  try {
    const supabase = createClient();
    const [ctx, journeyRes] = await Promise.all([
      getSessionContext(),
      supabase
        .from("sleep_journeys")
        .select("store_id")
        .eq("id", journeyId)
        .maybeSingle(),
    ]);
    const storeId = (journeyRes.data as { store_id?: string } | null)
      ?.store_id;
    const iso = storeWallClockToUtcIso(
      local,
      storeId
        ? ctx?.stores.find((s) => s.id === storeId)?.timezone
        : null,
      ctx?.company?.business_timezone
    );
    if (iso) return iso;
  } catch {
    // Fall through to the raw passthrough below.
  }
  if (!followUpTzWarned) {
    followUpTzWarned = true;
    console.warn(
      "[recordPaymentEvent] follow_up_due_at sent unconverted: " +
        "could not resolve the order store's timezone"
    );
  }
  return local;
}

export async function recordPaymentEvent(options: {
  journeyId: string;
  amount: number;
  paymentMethod: string;
  idempotencyKey: string;
  outcome: PaymentOutcome;
  followUpDueAt?: string;
  depositApprovalId?: string;
  // Optional note stored on the event (split payments record a
  // per-part reference for the card terminal slip).
  reference?: string;
}) {
  const supabase = createClient();

  const {
    data: { session },
    error: sessionError,
  } = await supabase.auth.refreshSession();

  if (sessionError || !session?.user) {
    throw new Error("Not authenticated");
  }

  const eventData: Record<string, unknown> = {
    amount: options.amount,
    payment_method: options.paymentMethod,
  };

  if (options.followUpDueAt) {
    eventData.follow_up_due_at = await followUpDueAtToUtc(
      options.followUpDueAt,
      options.journeyId
    );
  }
  if (options.reference) {
    eventData.reference = options.reference;
  }

  const { data, error } = await supabase.rpc("record_payment_event", {
    p_journey_id: options.journeyId,
    p_event_data: eventData,
    p_idempotency_key: options.idempotencyKey,
    p_outcome: options.outcome,
    p_actor_id: session.user.id,
    p_deposit_approval_id: options.depositApprovalId ?? null,
  });

  if (error) {
    throw new Error(error.message);
  }

  return data as string;
}

export async function reconcilePayment(
  paymentEventId: string,
  newOutcome: PaymentOutcome
): Promise<string> {
  const supabase = createClient();

  const {
    data: { session },
    error: sessionError,
  } = await supabase.auth.refreshSession();

  if (sessionError || !session?.user) {
    throw new Error("Not authenticated");
  }

  const { data, error } = await supabase.rpc("reconcile_payment_event", {
    p_event_id: paymentEventId,
    p_new_outcome: newOutcome,
    p_source: "manual",
    p_actor_id: session.user.id,
    p_notes: null,
  });

  if (error) {
    throw new Error(error.message);
  }

  return data as string;
}

export async function recordPaymentRefund(
  paymentEventId: string,
  amount: number,
  method: string,
  reason: string,
  reference?: string,
  actionId?: string
): Promise<string> {
  const supabase = createClient();

  const {
    data: { session },
    error: sessionError,
  } = await supabase.auth.refreshSession();

  if (sessionError || !session?.user) {
    throw new Error("Not authenticated");
  }

  const { data, error } = await supabase.rpc("record_payment_refund", {
    p_payment_id: paymentEventId,
    p_amount: amount,
    p_method: method,
    p_reason: reason,
    p_reference: reference ?? null,
    // 161: when set, the same transaction stamps the return action's
    // refund fields so the complete milestone is met.
    p_action_id: actionId ?? null,
  });

  if (error) {
    throw new Error(error.message);
  }

  return data as string;
}

export async function voidPaymentRefund(
  refundEventId: string,
  reason: string
): Promise<string> {
  const supabase = createClient();

  const {
    data: { session },
    error: sessionError,
  } = await supabase.auth.refreshSession();

  if (sessionError || !session?.user) {
    throw new Error("Not authenticated");
  }

  const { data, error } = await supabase.rpc("void_payment_refund", {
    p_refund_event_id: refundEventId,
    p_reason: reason,
  });

  if (error) {
    throw new Error(error.message);
  }

  return data as string;
}

export async function fetchOpportunities(storeId?: string): Promise<Opportunity[]> {
  const supabase = createClient();
  let query = supabase
    .from("opportunities")
    .select("*")
    .order("created_at", { ascending: false });

  if (storeId && storeId !== "all") {
    query = query.eq("store_id", storeId);
  }

  const { data, error } = await query;
  if (error) {
    console.error("fetchOpportunities error", error);
    return [];
  }

  return (data as unknown as Opportunity[]) ?? [];
}

export type PendingApproval = {
  id: string;
  journey_id: string;
  trial_item_id: string | null;
  exception_type: string;
  action: string;
  rule_reference: string | null;
  requested_terms: Record<string, unknown> | null;
  requested_at: string;
  requester_employee_id: string | null;
  requester_name: string | null;
  reason_label: string | null;
  reason_note: string | null;
  customer_name: string | null;
};

export type ReadyJourney = {
  journey_id: string;
  journey_number: string | null;
  customer_name: string | null;
  store_name: string | null;
  ready_after_wait_at: string | null;
  ready_at: string | null;
  assigned_employee_name: string | null;
  item_summary: string | null;
  // m136: customer's own contact info for quick call/email from My Work.
  customer_phone?: string | null;
  customer_email?: string | null;
  // m134 delivery-contact fields (absent until the migration is live).
  last_contact?: import("@/lib/delivery/contacts").DeliveryContactLastContact | null;
  held?: boolean;
  hold_until?: string | null;
  // m200: the hold-setting contact's summary, shown on the held pill's
  // hover in My Work. order_held = the per-order 'not_ready' hold (as
  // opposed to the customer-wide fallback), used for pill wording.
  hold_note?: string | null;
  order_held?: boolean;
  callback_due?: boolean;
  bad_number?: boolean;
};

export type MyWorkItem =
  | { kind: "follow_up"; data: FollowUp & { journey: JourneyWithDetails | null } }
  | { kind: "opportunity"; data: Opportunity }
  | { kind: "approval"; data: PendingApproval }
  | { kind: "ready_for_scheduling"; data: ReadyJourney };

export async function fetchMyWork(opts?: {
  allStores?: boolean;
}): Promise<MyWorkItem[]> {
  const supabase = createClient();

  // m123 adds p_all_stores to list_ready_journeys. Until it is installed
  // the call errors (PGRST202) — fall back to the recipient-scoped list
  // so the toggle degrades to today's behavior instead of breaking.
  const readyPromise = opts?.allStores
    ? supabase
        .rpc("list_ready_journeys", { p_all_stores: true })
        .then((res) =>
          res.error ? supabase.rpc("list_ready_journeys") : res
        )
    : supabase.rpc("list_ready_journeys");

  const [
    { data: followUps, error: followError },
    { data: opportunities, error: oppError },
    { data: approvals, error: apprError },
    { data: ready, error: readyError },
  ] =
    await Promise.all([
      supabase
        .from("follow_ups")
        .select("*, sleep_concerns(status)")
        .is("completed_at", null)
        .order("due_at", { ascending: true }),
      supabase
        .from("opportunities")
        .select("*")
        .eq("status", "new")
        .order("created_at", { ascending: false }),
      // Sleep-trial exceptions pending the caller's decision (075 — the
      // My Work APPROVAL kind). Derived at query time server-side so the
      // approver set is never a stale copy.
      supabase.rpc("list_pending_exception_approvals"),
      // Ready-to-schedule delivery orders (122). Derived like approvals —
      // drops out when the journey is scheduled or leaves the state.
      // allStores widens recipients to the whole company (m123).
      readyPromise,
    ]);

  if (followError) console.error("fetchMyWork follow_ups error", followError);
  if (oppError) console.error("fetchMyWork opportunities error", oppError);
  if (apprError) console.error("fetchMyWork approvals error", apprError);
  if (readyError) console.error("fetchMyWork ready journeys error", readyError);

  const journeyIds = ((followUps as unknown as FollowUp[]) ?? [])
    .map((f) => f.journey_id)
    .filter((id, idx, arr) => arr.indexOf(id) === idx);

  const { data: journeys, error: journeyError } = await supabase
    .from("sleep_journeys")
    .select(JOURNEY_DETAIL_SELECT)
    .in("id", journeyIds);

  if (journeyError) console.error("fetchMyWork sleep_journeys error", journeyError);

  const journeyMap = new Map<string, JourneyWithDetails>();
  for (const j of (journeys as unknown as JourneyWithDetails[]) ?? []) {
    journeyMap.set(j.id, j);
  }

  const items: MyWorkItem[] = [];

  for (const f of (followUps as unknown as FollowUp[]) ?? []) {
    items.push({
      kind: "follow_up",
      data: { ...f, journey: journeyMap.get(f.journey_id) ?? null } as FollowUp & {
        journey: JourneyWithDetails | null;
      },
    });
  }

  for (const o of (opportunities as unknown as Opportunity[]) ?? []) {
    items.push({ kind: "opportunity", data: o });
  }

  for (const a of (approvals as unknown as PendingApproval[]) ?? []) {
    items.push({ kind: "approval", data: a });
  }

  for (const r of (ready as unknown as ReadyJourney[]) ?? []) {
    items.push({ kind: "ready_for_scheduling", data: r });
  }

  // Display order: inventory_shortage follow-ups first (oldest due first),
  // then ready journeys (oldest ready first), overdue follow-ups (oldest
  // due first), approvals (oldest request first), new opportunities
  // (newest first), then not-yet-due follow-ups (soonest first).
  const overdue = (d: string) => new Date(d) < new Date();
  const rank = (i: MyWorkItem) =>
    i.kind === "follow_up" && i.data.type === "inventory_shortage"
      ? -1
      : i.kind === "ready_for_scheduling"
        ? 0
        : i.kind === "follow_up" && overdue(i.data.due_at)
          ? 1
          : i.kind === "approval"
            ? 2
            : i.kind === "follow_up"
              ? 4
              : 3;
  const sortKey = (i: MyWorkItem) =>
    i.kind === "ready_for_scheduling"
      ? (i.data.ready_at ?? i.data.ready_after_wait_at ?? i.data.journey_id)
      : i.kind === "follow_up"
        ? i.data.due_at
        : i.kind === "approval"
          ? i.data.requested_at
          : i.data.created_at;
  // Deterministic tie-break so rows with identical timestamps cannot
  // swap positions between reloads. Ready rows order by journey_number
  // then journey_id; other kinds fall back to their own stable id.
  const itemSortId = (i: MyWorkItem): string => {
    switch (i.kind) {
      case "follow_up":
        return i.data.id;
      case "ready_for_scheduling":
        return `${i.data.journey_number ?? ""}|${i.data.journey_id}`;
      case "approval":
        return i.data.id;
      default:
        return i.data.id;
    }
  };
  items.sort((a, b) => {
    const d = rank(a) - rank(b);
    if (d !== 0) return d;
    // Within the ready section only, held ("Waiting on customer") rows
    // sink below rows that still need a call. callback_due and
    // bad_number do NOT sink - they are more visible, not less.
    if (a.kind === "ready_for_scheduling" && b.kind === "ready_for_scheduling") {
      const held = Number(!!a.data.held) - Number(!!b.data.held);
      if (held !== 0) return held;
    }
    const ta = new Date(sortKey(a)).getTime();
    const tb = new Date(sortKey(b)).getTime();
    const t = a.kind === "opportunity" ? tb - ta : ta - tb;
    if (t !== 0) return t;
    return itemSortId(a).localeCompare(itemSortId(b));
  });

  return items;
}

// Badge count for the My Work nav item - counts what the page renders:
// the four kept sections (ready, follow-ups, approvals, opportunities)
// plus the caller's Needs you rows from the same partitionWork inputs the
// page uses. Waiting-on-others rows are intentionally not counted.
export async function fetchMyWorkCount(): Promise<number> {
  const supabase = createClient();
  const { data: { session } } = await supabase.auth.getSession();
  const activeStoreId =
    session?.user?.user_metadata?.active_store_id ?? null;

  const [followUps, opportunities, approvals, ready, openActions, emp, storeList, canInspectPerm, canRefund] =
    await Promise.all([
      supabase
        .from("follow_ups")
        .select("id", { count: "exact", head: true })
        .is("completed_at", null),
      supabase
        .from("opportunities")
        .select("id", { count: "exact", head: true })
        .eq("status", "new"),
      supabase.rpc("list_pending_exception_approvals"),
      supabase.rpc("list_ready_journeys"),
      supabase.rpc("list_open_trial_actions"),
      fetchCurrentEmployee(),
      fetchStores(),
      hasPermission("inventory.inspect_returns"),
      hasPermission("payments.record_refund"),
    ]);

  const homeType = storeList.find(
    (s) => s.id === emp?.home_store_id
  )?.location_type;
  const { needsYou } = partitionWork(
    (openActions.data as OpenTrialAction[] | null) ?? [],
    {
      employeeId: emp?.id ?? null,
      storeId: activeStoreId ?? emp?.home_store_id ?? null,
      canInspect: canInspectPerm || homeType === "WAREHOUSE",
      canRecordRefund: canRefund,
    }
  );

  const rpcLen = (d: unknown) => (Array.isArray(d) ? d.length : 0);
  return (
    (followUps.count ?? 0) +
    (opportunities.count ?? 0) +
    rpcLen(approvals.data) +
    rpcLen(ready.data) +
    needsYou.length
  );
}

export async function completeFollowUp(followUpId: string) {
  const supabase = createClient();
  const { error } = await supabase.rpc("complete_follow_up", {
    p_follow_up_id: followUpId,
  });

  if (error) throw new Error(error.message);
}
