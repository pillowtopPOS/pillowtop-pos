// Unit tests for lib/session/sessionContext.ts — the shared session
// cache. Run: node scripts/test_session_context.ts
// The Supabase client is a mock that counts every table request and
// auth call, can fail or throw per-table, and can pause queries, so
// single-flight, key, TTL and invalidation behavior are all observable.
// Time is an injected clock — no real sleeps.
import { readFileSync } from "node:fs";
import {
  getSessionContext,
  invalidateSessionContext,
  hasSessionPermission,
  EMPLOYEE_COLUMNS,
  __setSessionClientFactoryForTests,
  __setSessionNowForTests,
  __resetSessionContextForTests,
  __SESSION_CONTEXT_TTL_MS,
  __SESSION_CONTEXT_TTL_ERROR_MS,
  __SESSION_CONTEXT_TTL_NO_EMPLOYEE_MS,
} from "../lib/session/sessionContext.ts";

let failures = 0;
function check(name: string, actual: unknown, expected: unknown) {
  const ok = JSON.stringify(actual) === JSON.stringify(expected);
  if (!ok) failures++;
  console.log(
    `${ok ? "PASS" : "FAIL"} ${name}${ok ? "" : ` — got ${JSON.stringify(actual)}, want ${JSON.stringify(expected)}`}`
  );
}

// --- mock Supabase client -------------------------------------------------

type Row = Record<string, any>;

type Fixture = {
  user: any; // session user object; null = signed out
  stores: Row[];
  employees: Row[];
  companies: Row[];
  // get_my_permissions rows; hasPermissionResult answers the fallback rpc.
  permissions?: Row[];
  hasPermissionResult?: boolean;
  // errors[table] -> the read resolves { error }; throws[table] -> rejects.
  errors?: Record<string, boolean>;
  throws?: Record<string, boolean>;
  // When set, every query waits on this promise before resolving.
  pause?: Promise<void> | null;
};

function makeClient(fixture: Fixture) {
  const counts = {
    stores: 0,
    employees: 0,
    companies: 0,
    getUser: 0,
    rpc: {} as Record<string, number>,
  };
  const listeners: ((event: string, session: any) => void)[] = [];
  const errObj = (table: string) => ({ message: `${table} read failed` });

  function query(table: keyof typeof counts | string) {
    const rows = () =>
      table === "stores"
        ? fixture.stores
        : table === "employees"
          ? fixture.employees
          : fixture.companies;
    const filters: Record<string, any> = {};
    const finish = () =>
      Promise.resolve(fixture.pause ?? null).then(() => {
        if (fixture.throws?.[table]) throw errObj(table);
        if (fixture.errors?.[table]) return { data: null, error: errObj(table) };
        return { data: rows(), error: null };
      });
    const self: any = {
      select: () => self,
      order: () => self,
      eq: (col: string, val: any) => {
        filters[col] = val;
        return self;
      },
      maybeSingle: () =>
        finish()
          .then((r) => ({
            ...r,
            data:
              r.data === null
                ? null
                : (r.data as Row[]).filter((row) =>
                    Object.entries(filters).every(([k, v]) => row[k] === v)
                  )[0] ?? null,
          }))
          .catch((e) => Promise.reject(e)),
      then: (onFulfilled: any, onRejected: any) =>
        finish()
          .then((r) => ({
            ...r,
            data:
              r.data === null
                ? null
                : (r.data as Row[]).filter((row) =>
                    Object.entries(filters).every(([k, v]) => row[k] === v)
                  ),
          }))
          .then(onFulfilled, onRejected),
    };
    return self;
  }

  const client = {
    counts,
    emit(event: string, session: any) {
      for (const cb of listeners) cb(event, session);
    },
    auth: {
      getSession: () =>
        Promise.resolve({
          data: { session: fixture.user ? { user: fixture.user } : null },
        }),
      getUser: () => {
        counts.getUser++;
        return Promise.resolve({ data: { user: fixture.user }, error: null });
      },
      onAuthStateChange: (cb: (event: string, session: any) => void) => {
        listeners.push(cb);
        return { data: { subscription: { unsubscribe() {} } } };
      },
    },
    from: (table: string) => {
      if (table in counts) counts[table as keyof typeof counts]++;
      return query(table);
    },
    rpc: (name: string, _args?: any) => {
      counts.rpc[name] = (counts.rpc[name] ?? 0) + 1;
      return Promise.resolve(fixture.pause ?? null).then(() => {
        if (fixture.throws?.[name]) throw errObj(name);
        if (fixture.errors?.[name]) return { data: null, error: errObj(name) };
        if (name === "get_my_permissions") {
          return { data: fixture.permissions ?? [], error: null };
        }
        if (name === "has_permission") {
          return { data: fixture.hasPermissionResult ?? true, error: null };
        }
        return { data: null, error: null };
      });
    },
  };
  return client;
}

const userA = { id: "user-a", user_metadata: { active_store_id: "store-1" } };
const userB = { id: "user-b", user_metadata: { active_store_id: "store-1" } };

const fixture: Fixture = {
  user: userA as any,
  stores: [
    { id: "store-1", name: "Main", company_id: "co-1", is_active: true },
    { id: "store-2", name: "Old", company_id: "co-1", is_active: false },
  ],
  employees: [
    {
      id: "emp-a",
      name: "Ann",
      auth_user_id: "user-a",
      home_store_id: "store-1",
      is_active: true,
    },
    {
      id: "emp-b",
      name: "Bob",
      auth_user_id: "user-b",
      home_store_id: "store-1",
      is_active: false,
    },
  ],
  companies: [
    {
      id: "co-1",
      business_timezone: "America/Chicago",
      delivery_cutoff_time: "14:00",
      delivery_last_call_time: "16:30",
    },
  ],
  permissions: [
    { permission_key: "sleep_trial.manage_concerns", allowed: true },
    { permission_key: "inventory.inspect_returns", allowed: true },
    { permission_key: "tax.manage", allowed: false },
  ],
};

// Injected clock — the module's now() is replaced once per client set.
let t = 1_000_000;
function setFakeClock() {
  __setSessionNowForTests(() => t);
}

async function main() {
  const client = makeClient(fixture);
  __setSessionClientFactoryForTests(() => client as any);
  setFakeClock();

  // --- 1. five concurrent callers share one in-flight resolution ---
  const results = await Promise.all([
    getSessionContext(),
    getSessionContext(),
    getSessionContext(),
    getSessionContext(),
    getSessionContext(),
  ]);
  check("concurrent: stores read once", client.counts.stores, 1);
  check("concurrent: employees read once", client.counts.employees, 1);
  check("concurrent: companies read once", client.counts.companies, 1);
  check(
    "concurrent: all five get the same context",
    results.every((r) => r === results[0]),
    true
  );
  check("concurrent: userId", results[0]?.userId, "user-a");
  check("concurrent: current employee", results[0]?.employee?.id, "emp-a");
  check(
    "concurrent: company fields",
    [
      results[0]?.company?.delivery_cutoff_time,
      results[0]?.company?.delivery_last_call_time,
    ],
    ["14:00", "16:30"]
  );
  // Give the background getUser microtask a tick to run.
  await Promise.resolve();
  check("concurrent: one background getUser", client.counts.getUser, 1);

  // --- cached hit does not re-request ---
  await getSessionContext();
  check(
    "cached: no extra reads",
    client.counts.stores + client.counts.employees,
    2
  );

  // --- 2. store change drops the cache via the key ---
  fixture.user = { ...userA, user_metadata: { active_store_id: "store-2" } };
  const ctxS2 = await getSessionContext();
  check("store change: refetched stores", client.counts.stores, 2);
  check("store change: new active store", ctxS2?.activeStoreId, "store-2");

  // --- 3. user change drops the cache ---
  fixture.user = userB;
  client.emit("SIGNED_IN", { user: userB });
  const ctxB = await getSessionContext();
  check("user change: refetched", client.counts.employees, 3);
  check("user change: new employee", ctxB?.employee?.id, "emp-b");
  check("user change: userId", ctxB?.userId, "user-b");

  // --- 4. sign-out drops the cache ---
  client.emit("SIGNED_OUT", null);
  fixture.user = null;
  const ctxOut = await getSessionContext();
  check("sign-out: null context", ctxOut, null);
  fixture.user = userA;
  const ctxBack = await getSessionContext();
  check("re-login: refetched", client.counts.employees, 4);
  check("re-login: employee", ctxBack?.employee?.id, "emp-a");

  // --- 5. TTL expiry refetches; success stays cached the full window ---
  const storesBefore = client.counts.employees;
  t += __SESSION_CONTEXT_TTL_MS - 1;
  await getSessionContext();
  check("TTL: still cached before 5 min", client.counts.employees, storesBefore);
  t += 2; // now past the 5-minute mark
  await getSessionContext();
  check(
    "TTL: refetched after expiry",
    client.counts.employees,
    storesBefore + 1
  );

  // --- 6. inactive store is still in the list ---
  const storeIds = (ctxBack?.stores ?? []).map((s) => s.id).sort();
  check("stores list keeps inactive", storeIds, ["store-1", "store-2"]);
  const inactive = ctxBack?.stores.find((s) => s.id === "store-2");
  check("inactive store flag", inactive?.is_active, false);
  check("employees list keeps inactive", ctxBack?.employees.length, 2);

  // --- 7. explicit invalidate drops the cache ---
  invalidateSessionContext();
  await getSessionContext();
  check("invalidate(): refetched", client.counts.employees, storesBefore + 2);

  // --- 8. a failed stores read is cached for only 3 s ---
  fixture.errors = { stores: true };
  invalidateSessionContext();
  const errCtx1 = await getSessionContext();
  check("stores error: fail-soft empty stores", errCtx1?.stores, []);
  const employeesAfterErr = client.counts.employees;
  const storesAfterErr = client.counts.stores;
  t += __SESSION_CONTEXT_TTL_ERROR_MS - 1;
  const errCtx2 = await getSessionContext();
  check(
    "stores error: shared within 3 s",
    errCtx2 === errCtx1 && client.counts.stores === storesAfterErr,
    true
  );
  t += 2; // past 3 s — well inside the old 5-minute window
  await getSessionContext();
  check(
    "stores error: refetched after 3 s",
    client.counts.stores,
    storesAfterErr + 1
  );
  // The retry still fails and still gets only the short TTL.
  t += __SESSION_CONTEXT_TTL_ERROR_MS + 1;
  await getSessionContext();
  check(
    "stores error: retry re-cached only 3 s",
    client.counts.stores,
    storesAfterErr + 2
  );
  fixture.errors = undefined;
  invalidateSessionContext();
  await getSessionContext(); // healthy cache again for the next block

  // --- 9. a throwing employees read behaves the same ---
  fixture.throws = { employees: true };
  invalidateSessionContext();
  const thrownCtx = await getSessionContext();
  check(
    "employees throw: caller gets fail-soft, not a rejection",
    [thrownCtx?.employee ?? null, thrownCtx?.employees],
    [null, []]
  );
  const storesAfterThrow = client.counts.stores;
  t += __SESSION_CONTEXT_TTL_ERROR_MS - 1;
  await getSessionContext();
  check(
    "employees throw: shared within 3 s",
    client.counts.stores,
    storesAfterThrow
  );
  t += 2;
  await getSessionContext();
  check(
    "employees throw: refetched after 3 s",
    client.counts.stores,
    storesAfterThrow + 1
  );
  fixture.throws = undefined;

  // --- 10. a failed companies read gets the short TTL too ---
  fixture.errors = { companies: true };
  invalidateSessionContext();
  const coErrCtx = await getSessionContext();
  check("companies error: company is null", coErrCtx?.company, null);
  check("companies error: employee still resolved", coErrCtx?.employee?.id, "emp-a");
  const companiesAfterErr = client.counts.companies;
  t += __SESSION_CONTEXT_TTL_ERROR_MS - 1;
  await getSessionContext();
  check(
    "companies error: shared within 3 s",
    client.counts.companies,
    companiesAfterErr
  );
  t += 2;
  await getSessionContext();
  check(
    "companies error: refetched after 3 s",
    client.counts.companies,
    companiesAfterErr + 1
  );
  fixture.errors = undefined;

  // --- 11. signed in with no employee row: 15 s negative cache ---
  const noEmpFixture = { ...fixture, employees: [] as Row[] };
  const clientNoEmp = makeClient(noEmpFixture);
  __setSessionClientFactoryForTests(() => clientNoEmp as any);
  setFakeClock();
  const noEmp1 = await getSessionContext();
  check("no employee: null employee", noEmp1?.employee, null);
  check("no employee: employees read once", clientNoEmp.counts.employees, 1);
  t += __SESSION_CONTEXT_TTL_NO_EMPLOYEE_MS - 1;
  await getSessionContext();
  check("no employee: cached within 15 s", clientNoEmp.counts.employees, 1);
  t += 2;
  await getSessionContext();
  check("no employee: refetched after 15 s", clientNoEmp.counts.employees, 2);

  // --- 12. invalidate during an in-flight resolution ---
  __setSessionClientFactoryForTests(() => client as any);
  setFakeClock();
  let releasePause!: () => void;
  fixture.pause = new Promise<void>((r) => {
    releasePause = r;
  });
  const pA = getSessionContext(); // gen G resolution, held by pause
  // Yield so A's getSession continuation runs and its reads are issued
  // (and paused) before the invalidate lands.
  await new Promise((r) => setTimeout(r, 0));
  const storesAfterA = client.counts.stores;
  invalidateSessionContext(); // gen G+1 while A's reads are still held
  const pB = getSessionContext(); // must start its own resolution
  await new Promise((r) => setTimeout(r, 0));
  check(
    "in-flight invalidate: new resolution started",
    client.counts.stores,
    storesAfterA + 1
  );
  releasePause();
  const [ctxA, ctxB2] = await Promise.all([pA, pB]);
  const ctxAfter = await getSessionContext();
  fixture.pause = null;
  check(
    "in-flight invalidate: stale result not cached",
    ctxAfter !== ctxA,
    true
  );
  check(
    "in-flight invalidate: new result cached",
    ctxAfter === ctxB2,
    true
  );
  check(
    "in-flight invalidate: no extra read on cache hit",
    client.counts.stores,
    storesAfterA + 1
  );

  // --- 13. permissions map: one rpc serves every hasPermission call ---
  __setSessionClientFactoryForTests(() => client as any);
  setFakeClock();
  const gmpBefore13 = client.counts.rpc["get_my_permissions"] ?? 0;
  const hpBefore13 = client.counts.rpc["has_permission"] ?? 0;
  const perms11 = await Promise.all(
    Array.from({ length: 11 }, () =>
      hasSessionPermission("sleep_trial.manage_concerns")
    )
  );
  check("perms: 11 callers all answered true", perms11.every((v) => v === true), true);
  check(
    "perms: one get_my_permissions rpc",
    client.counts.rpc["get_my_permissions"] - gmpBefore13,
    1
  );
  check(
    "perms: zero has_permission rpcs",
    (client.counts.rpc["has_permission"] ?? 0) - hpBefore13,
    0
  );
  // Cached answers for granted AND denied keys cost nothing.
  check(
    "perms: cached true/false served from map",
    [
      await hasSessionPermission("inventory.inspect_returns"),
      await hasSessionPermission("tax.manage"),
    ],
    [true, false]
  );
  check(
    "perms: still no extra rpc",
    client.counts.rpc["get_my_permissions"] - gmpBefore13,
    1
  );

  // --- 14. a key missing from the map falls back to the single rpc ---
  const missing = await hasSessionPermission("totally.made_up");
  check("perms: unknown key falls back", missing, true);
  check(
    "perms: fallback fired has_permission",
    (client.counts.rpc["has_permission"] ?? 0) - hpBefore13,
    1
  );

  // --- 15. get_my_permissions failure: empty map, callers fall back ---
  fixture.errors = { get_my_permissions: true };
  invalidateSessionContext();
  const failCtx = await getSessionContext();
  check("perms rpc error: empty map", failCtx?.permissions, {});
  const permsRpcBefore = client.counts.rpc["get_my_permissions"];
  const hasPermBefore = client.counts.rpc["has_permission"] ?? 0;
  const fallbackAnswer = await hasSessionPermission("sleep_trial.manage_concerns");
  check("perms rpc error: caller falls back to rpc", fallbackAnswer, true);
  check(
    "perms rpc error: has_permission fired once",
    (client.counts.rpc["has_permission"] ?? 0) - hasPermBefore,
    1
  );
  check(
    "perms rpc error: context not re-resolved per caller",
    client.counts.rpc["get_my_permissions"],
    permsRpcBefore
  );
  // The failed resolution still gets the 3 s TTL, not 5 minutes.
  t += __SESSION_CONTEXT_TTL_ERROR_MS + 1;
  await getSessionContext();
  check(
    "perms rpc error: refetched after 3 s",
    client.counts.rpc["get_my_permissions"],
    permsRpcBefore + 1
  );
  fixture.errors = undefined;

  // --- 16. invalidation after a permission write refetches ---
  invalidateSessionContext(); // what set_employee_permission does now
  const permRpcBeforeWrite = client.counts.rpc["get_my_permissions"];
  await hasSessionPermission("sleep_trial.manage_concerns");
  check(
    "perms: write invalidation refetches",
    client.counts.rpc["get_my_permissions"],
    permRpcBeforeWrite + 1
  );

  // --- 17. column drift guard: EMPLOYEE_COLUMNS must match queries.ts ---
  const queriesSource = readFileSync("lib/journeys/queries.ts", "utf8");
  const m = queriesSource.match(
    /EMPLOYEE_COLUMNS\s*=\s*\n?\s*"([^"]+)"/
  );
  check("drift guard: queries.ts EMPLOYEE_COLUMNS found", typeof m?.[1], "string");
  check("drift guard: column lists identical", EMPLOYEE_COLUMNS, m?.[1]);

  __resetSessionContextForTests();
}

main()
  .catch((e) => {
    failures += 1;
    console.log(`FAIL run: ${e?.message ?? e}`);
  })
  .finally(() => {
    console.log(failures === 0 ? "\nAll tests passed." : `\n${failures} FAILURES`);
    process.exit(failures === 0 ? 0 : 1);
  });
