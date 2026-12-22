import { createClient } from "../supabase/client.ts";
import type { Employee, Store } from "../journeys/queries";

// ============================================================
// Shared session context — one cached answer for "who am I, which
// stores, which employees, which company" per tab. Replaces the
// per-component employee/store/company lookups that produced
// auth.getUser x6, employees x8, stores x6, companies x3 on one
// Board load (see docs/investigations/board_request_inventory.md).
//
// Discipline:
//   * user id + active store come from auth.getSession() (local).
//   * auth.getUser() (network) runs once per user per tab in the
//     background to validate the session — never in the read path.
//   * One in-flight resolution is shared by concurrent callers, but
//     only when its key AND generation still match — a call after
//     invalidateSessionContext() starts its own resolution.
//   * Cache key = userId + active_store_id. TTLs: 5 min on a fully
//     successful resolution (same value the delivery cutoff cache
//     uses), 15 s when the user has no employee row (negative cache,
//     avoids a request storm), 3 s when any read failed (failures are
//     never cached long — one timeout must not blank the app).
//   * Callers always get fail-soft values (null / empty lists) —
//     this module never throws to them.
//   * Store-select, sign-out, USER_UPDATED and any employee/store/
//     company write invalidate the cache.
//   * Column lists mirror lib/journeys/queries.ts (EMPLOYEE_COLUMNS)
//     and the fetchStores select, plus stores.timezone which the
//     delivery cutoff context needs.
// ============================================================

// IMPORTANT: this string must stay identical to EMPLOYEE_COLUMNS in
// lib/journeys/queries.ts — scripts/test_session_context.ts asserts it.
// (Not imported to avoid a module cycle: queries.ts imports this file.)
export const EMPLOYEE_COLUMNS =
  "id, name, first_name, last_name, role, home_store_id, auth_user_id, birthday, hire_date, is_active";

const STORE_COLUMNS =
  "id, company_id, name, store_code, address, street_address, city, state, zip_code, phone, is_active, trial_length_nights, minimum_adjustment_nights, trial_ending_warning_days, location_type, parent_location_id, assigned_warehouse_id, transfer_schedule_day, timezone, created_at";

const COMPANY_COLUMNS =
  "business_timezone, delivery_cutoff_time, delivery_last_call_time";

const TTL_OK_MS = 5 * 60_000;
const TTL_NO_EMPLOYEE_MS = 15_000;
const TTL_ERROR_MS = 3_000;

export type SessionCompany = {
  business_timezone: string | null;
  delivery_cutoff_time: string | null;
  delivery_last_call_time: string | null;
};

export type SessionContext = {
  userId: string;
  activeStoreId: string | null;
  // The caller's employees row (auth_user_id match, same columns and
  // same no-is_active-filter semantics as the old fetchCurrentEmployee).
  employee: Employee | null;
  // Every employees row the caller can see, ordered by name.
  employees: Employee[];
  // Every store row including inactive, ordered by name (fetchStores
  // variants filter is_active in memory).
  stores: Store[];
  // The row fields the delivery cutoff/last-call reads use; null when
  // the employee's home store cannot be resolved to a company.
  company: SessionCompany | null;
  // The caller's whole permission set from rpc("get_my_permissions")
  // (migration 214), keyed by permission key. Empty when the rpc failed
  // (the resolution is then marked failed and gets the 3 s TTL) or the
  // catalog is empty — callers fall back to rpc("has_permission").
  permissions: Record<string, boolean>;
};

// Minimal client surface this module touches — loose enough for the
// test's mock while the real client satisfies it structurally.
type SessionClient = {
  auth: {
    getSession(): Promise<{ data: { session: any } }>;
    getUser(): Promise<{ data: { user: any }; error?: any }>;
    onAuthStateChange(
      cb: (event: string, session: any) => void
    ): { data: { subscription: { unsubscribe(): void } } };
  };
  from(table: string): any;
  rpc(
    name: string,
    args?: Record<string, unknown>
  ): PromiseLike<{ data: any; error: any }>;
};

let clientFactory: () => SessionClient = () =>
  createClient() as unknown as SessionClient;
let now: () => number = () => Date.now();

let cache: {
  key: string;
  at: number;
  ttlMs: number;
  value: SessionContext;
} | null = null;
let inflight: {
  key: string;
  gen: number;
  promise: Promise<SessionContext>;
} | null = null;
let generation = 0;
let lastKnownUserId: string | null = null;
let validationFiredFor: string | null = null;
let listenerClient: SessionClient | null = null;

/** Drop the cached context. Called by /store-select, signOut, the auth
 *  listener, and every employee/store/company write path. Bumping the
 *  generation also prevents an in-flight resolution started before the
 *  invalidate from being reused or stored. */
export function invalidateSessionContext(): void {
  cache = null;
  generation += 1;
}

function ensureAuthListener(client: SessionClient): void {
  if (listenerClient === client) return;
  listenerClient = client;
  try {
    client.auth.onAuthStateChange((event, session) => {
      if (event === "SIGNED_OUT" || event === "USER_UPDATED") {
        invalidateSessionContext();
        if (event === "SIGNED_OUT") lastKnownUserId = null;
        return;
      }
      const uid = session?.user?.id as string | undefined;
      // Sign-in as a different user (or a token carrying a different
      // user) must never see the previous user's context.
      if (uid && lastKnownUserId && uid !== lastKnownUserId) {
        invalidateSessionContext();
      }
      if (uid) lastKnownUserId = uid;
    });
  } catch {
    // A client without realtime auth events (never in the app) simply
    // gets no listener — invalidation still works via the key check.
  }
}

function keyFor(userId: string, activeStoreId: string | null): string {
  return `${userId}|${activeStoreId ?? ""}`;
}

function emptyContext(
  userId: string,
  activeStoreId: string | null
): SessionContext {
  return {
    userId,
    activeStoreId,
    employee: null,
    employees: [],
    stores: [],
    company: null,
    permissions: {},
  };
}

type Resolution = { value: SessionContext; ttlMs: number };

// One table read, fail-soft: a PostgREST error or a rejected promise
// both become { data: null, failed: true } — callers never see a throw.
async function read(q: PromiseLike<{ data: any; error: any }>) {
  try {
    const r = await q;
    return { data: r.data ?? null, failed: !!r.error };
  } catch {
    return { data: null, failed: true };
  }
}

async function resolveContext(
  client: SessionClient,
  userId: string,
  activeStoreId: string | null
): Promise<Resolution> {
  // Background validation: exactly one auth.getUser() per user per tab.
  // A dead or mismatched session drops the cache so the next call
  // re-resolves; the read path never waits on it.
  if (validationFiredFor !== userId) {
    validationFiredFor = userId;
    client.auth
      .getUser()
      .then(({ data, error }) => {
        if (error || data?.user?.id !== userId) {
          invalidateSessionContext();
        }
      })
      .catch(() => {});
  }

  // One employees read serves both the caller's row and the full list;
  // one get_my_permissions rpc serves every hasPermission key.
  const [storesRes, employeesRes, permsRes] = await Promise.all([
    read(client.from("stores").select(STORE_COLUMNS).order("name")),
    read(client.from("employees").select(EMPLOYEE_COLUMNS).order("name")),
    read(client.rpc("get_my_permissions")),
  ]);
  const stores = (storesRes.data ?? []) as Store[];
  const employees = (employeesRes.data ?? []) as Employee[];
  const employee =
    employees.find((e) => e.auth_user_id === userId) ?? null;

  let company: SessionCompany | null = null;
  let companyFailed = false;
  const companyId =
    stores.find((s) => s.id === employee?.home_store_id)?.company_id ??
    null;
  if (companyId) {
    const c = await read(
      client
        .from("companies")
        .select(COMPANY_COLUMNS)
        .eq("id", companyId)
        .maybeSingle()
    );
    companyFailed = c.failed;
    company = (c.data as SessionCompany | null) ?? null;
  }

  const permissions: Record<string, boolean> = {};
  if (!permsRes.failed) {
    for (const row of (permsRes.data ?? []) as {
      permission_key: string;
      allowed: boolean;
    }[]) {
      permissions[row.permission_key] = row.allowed === true;
    }
  }

  const failed =
    storesRes.failed ||
    employeesRes.failed ||
    companyFailed ||
    permsRes.failed;
  const ttlMs = failed
    ? TTL_ERROR_MS
    : employee
      ? TTL_OK_MS
      : TTL_NO_EMPLOYEE_MS;
  return {
    value: {
      userId,
      activeStoreId,
      employee,
      employees,
      stores,
      company,
      permissions,
    },
    ttlMs,
  };
}

/**
 * The shared session context. null when there is no session — callers
 * behave exactly as the old helpers did for a signed-out user
 * (null employee, empty lists).
 */
export async function getSessionContext(): Promise<SessionContext | null> {
  const client = clientFactory();
  ensureAuthListener(client);

  const {
    data: { session },
  } = await client.auth.getSession();
  const user = session?.user;
  if (!user) return null;

  const userId = user.id as string;
  const activeStoreId =
    (user.user_metadata?.active_store_id as string | null | undefined) ??
    null;
  if (lastKnownUserId === null) lastKnownUserId = userId;

  const key = keyFor(userId, activeStoreId);
  if (cache && cache.key === key && now() - cache.at < cache.ttlMs) {
    return cache.value;
  }
  // An in-flight resolution is shared only when it began under the same
  // key AND the same generation — a post-invalidate call starts its own.
  if (inflight && inflight.key === key && inflight.gen === generation) {
    return inflight.promise;
  }

  const gen = generation;
  const promise = resolveContext(client, userId, activeStoreId)
    .catch(() => ({
      value: emptyContext(userId, activeStoreId),
      ttlMs: TTL_ERROR_MS,
    }))
    .then((r) => {
      // A stale in-flight resolution (cache dropped or key changed
      // while it was running) never overwrites newer state.
      if (generation === gen) {
        cache = { key, at: now(), ttlMs: r.ttlMs, value: r.value };
      }
      return r.value;
    });
  inflight = { key, gen, promise };
  try {
    return await promise;
  } finally {
    if (inflight?.promise === promise) inflight = null;
  }
}

/**
 * One permission check. Answers from the context's cached map when the
 * key is present; when it is not (unknown key, or the map is empty
 * because get_my_permissions failed) falls back to the original single
 * rpc("has_permission"). False on error, same as the old helper.
 *
 * The map only decides what the UI shows — the server still enforces
 * every permission, so a stale map can never grant real access.
 */
export async function hasSessionPermission(key: string): Promise<boolean> {
  const ctx = await getSessionContext().catch(() => null);
  const cached = ctx?.permissions[key];
  if (cached !== undefined) return cached;
  const client = clientFactory();
  const { data, error } = await client.rpc("has_permission", {
    p_key: key,
  });
  if (error) {
    console.error("has_permission error", error);
    return false;
  }
  return data === true;
}

// --- Test hooks (scripts/test_session_context.ts) -----------------

export function __setSessionClientFactoryForTests(
  factory: (() => SessionClient) | null
): void {
  clientFactory =
    factory ?? (() => createClient() as unknown as SessionClient);
  __resetSessionContextForTests();
}

export function __setSessionNowForTests(fn: (() => number) | null): void {
  now = fn ?? (() => Date.now());
}

export function __resetSessionContextForTests(): void {
  cache = null;
  inflight = null;
  generation += 1;
  lastKnownUserId = null;
  validationFiredFor = null;
  listenerClient = null;
  now = () => Date.now();
}

export const __SESSION_CONTEXT_TTL_MS = TTL_OK_MS;
export const __SESSION_CONTEXT_TTL_ERROR_MS = TTL_ERROR_MS;
export const __SESSION_CONTEXT_TTL_NO_EMPLOYEE_MS = TTL_NO_EMPLOYEE_MS;
