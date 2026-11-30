// In-process test for the /api/address/* server logic with a mocked
// Google fetch, plus live HTTP checks against the dev server for the
// signed-out 401 and wrong-method 405 cases (those live in the Next
// route wrappers, which cannot run outside a request context).
//
// No real Google calls are made. The key used here is fake. Nothing
// touches the database.
//
// Run: npx tsx scripts/test_address_routes.ts
import {
  autocompleteAddress,
  addressDetails,
  validateAddress,
  mapValidationVerdict,
  resetRateLimits,
  createAddressDeps,
  resetBoundsCache,
  resetAutocompleteCache,
  type AddressDeps,
} from "../lib/address/server";

let failures = 0;
function check(name: string, ok: boolean, detail = "") {
  console.log(`${ok ? "PASS" : "FAIL"} ${name}${detail ? `: ${detail}` : ""}`);
  if (!ok) failures += 1;
}

const FAKE_KEY = "TESTKEY_SECRETxyz123";

// --- fetch mock -------------------------------------------------------------
type RecordedCall = { url: string; init: any };
const calls: RecordedCall[] = [];
let handler: (url: string, init: any) => { status: number; body: any } | Error = () => {
  throw new Error("no handler set");
};

const realFetch = globalThis.fetch;
globalThis.fetch = (async (input: any, init?: any) => {
  const url = typeof input === "string" ? input : input.toString();
  calls.push({ url, init });
  const out = handler(url, init);
  if (out instanceof Error) throw out;
  return new Response(JSON.stringify(out.body), { status: out.status });
}) as any;

function resetCalls() {
  calls.length = 0;
}

// --- live HTTP checks against the dev server --------------------------------
async function liveHttpChecks() {
  const base = "http://localhost:3000";
  let up = false;
  try {
    const r = await fetch(`${base}/login`);
    up = r.status > 0;
  } catch {
    up = false;
  }
  if (!up) {
    console.log("SKIP: dev server not reachable at localhost:3000; 401/405 live checks skipped");
    return;
  }
  const r401 = await realFetch(`${base}/api/address/autocomplete`, {
    method: "POST",
    headers: { "Content-Type": "application/json" },
    body: JSON.stringify({ input: "1600 amp", sessionToken: "t" }),
  });
  check("autocomplete signed out -> 401", r401.status === 401, `got ${r401.status}`);
  const r401d = await realFetch(`${base}/api/address/details`, {
    method: "POST",
    headers: { "Content-Type": "application/json" },
    body: JSON.stringify({ placeId: "p1", sessionToken: "t" }),
  });
  check("details signed out -> 401", r401d.status === 401, `got ${r401d.status}`);
  const r401v = await realFetch(`${base}/api/address/validate`, {
    method: "POST",
    headers: { "Content-Type": "application/json" },
    body: JSON.stringify({ street: "a", line2: "", city: "b", state: "c", zip: "d" }),
  });
  check("validate signed out -> 401", r401v.status === 401, `got ${r401v.status}`);
  const r405 = await realFetch(`${base}/api/address/autocomplete`);
  check("autocomplete GET -> 405", r405.status === 405, `got ${r405.status}`);
  const r405d = await realFetch(`${base}/api/address/details`);
  check("details GET -> 405", r405d.status === 405, `got ${r405d.status}`);
  const r405v = await realFetch(`${base}/api/address/validate`);
  check("validate GET -> 405", r405v.status === 405, `got ${r405v.status}`);
}

async function main() {
  // ---- missing key ----
  delete process.env.GOOGLE_MAPS_SERVER_KEY;
  resetRateLimits();
  resetCalls();
  let r = await autocompleteAddress("u-nokey", "1600 amp", "tok");
  check("missing key autocomplete -> available false", r.status === 200 && r.body.available === false, JSON.stringify(r.body));
  r = await addressDetails("u-nokey", "p1", "tok");
  check("missing key details -> available false", r.status === 200 && r.body.available === false, JSON.stringify(r.body));
  r = await validateAddress("u-nokey", { street: "a", line2: "", city: "b", state: "c", zip: "d" });
  check("missing key validate -> available false", r.status === 200 && r.body.available === false, JSON.stringify(r.body));
  check("missing key -> google never called", calls.length === 0, `${calls.length} calls`);

  // ---- input length cap (defense in depth inside the core) ----
  process.env.GOOGLE_MAPS_SERVER_KEY = FAKE_KEY;
  resetRateLimits();
  const long = "x".repeat(201);
  r = await autocompleteAddress("u-cap", long, "tok");
  check("autocomplete input over 200 -> 400", r.status === 400, `got ${r.status}`);
  r = await addressDetails("u-cap", long, "tok");
  check("details placeId over 200 -> 400", r.status === 400, `got ${r.status}`);
  r = await validateAddress("u-cap", { street: long, line2: "", city: "b", state: "c", zip: "d" });
  check("validate field over 200 -> 400", r.status === 400, `got ${r.status}`);

  // ---- autocomplete happy path + request shape ----
  resetRateLimits();
  resetCalls();
  handler = (url) => {
    if (url.includes("places:autocomplete")) {
      return {
        status: 200,
        body: {
          suggestions: [
            {
              placePrediction: {
                placeId: "p1",
                structuredFormat: {
                  mainText: { text: "1600 Amphitheatre Parkway" },
                  secondaryText: { text: "Mountain View, CA, USA" },
                },
              },
            },
          ],
        },
      };
    }
    return { status: 500, body: {} };
  };
  r = await autocompleteAddress("u-happy", "1600 amp", "tok-1");
  const sug = (r.body as any).suggestions?.[0];
  check(
    "autocomplete maps suggestion",
    r.body.available === true && sug?.placeId === "p1" && sug?.primaryText === "1600 Amphitheatre Parkway" && sug?.secondaryText === "Mountain View, CA, USA",
    JSON.stringify(sug)
  );
  const ac = calls.find((c) => c.url.includes("places:autocomplete"));
  check("autocomplete posts to google endpoint", !!ac && ac.url === "https://places.googleapis.com/v1/places:autocomplete", ac?.url ?? "none");
  const acBody = ac ? JSON.parse(ac.init.body) : {};
  check(
    "autocomplete sends region codes and session token",
    Array.isArray(acBody.includedRegionCodes) && acBody.includedRegionCodes[0] === "us" && acBody.sessionToken === "tok-1",
    JSON.stringify(acBody)
  );
  check(
    "autocomplete sends field mask header",
    typeof ac?.init?.headers?.["X-Goog-FieldMask"] === "string" && ac.init.headers["X-Goog-FieldMask"].includes("placePrediction"),
    ac?.init?.headers?.["X-Goog-FieldMask"] ?? "missing"
  );

  // ---- google failure falls back quietly ----
  resetRateLimits();
  handler = () => ({ status: 500, body: { error: { message: `secret is ${FAKE_KEY}` } } });
  r = await autocompleteAddress("u-fail", "1600 amp", "tok");
  check("google 500 autocomplete -> available false", r.status === 200 && r.body.available === false, JSON.stringify(r.body));
  check("google error body never forwarded", !JSON.stringify(r.body).includes("secret"), JSON.stringify(r.body));
  handler = () => new Error("network down");
  r = await autocompleteAddress("u-fail2", "1600 amp", "tok");
  check("network failure autocomplete -> available false", r.status === 200 && r.body.available === false, JSON.stringify(r.body));

  // ---- details field mapping ----
  resetRateLimits();
  resetCalls();
  handler = (url) => {
    if (url.includes("/v1/places/")) {
      return {
        status: 200,
        body: {
          addressComponents: [
            { longText: "1600", shortText: "1600", types: ["street_number"] },
            { longText: "Amphitheatre Parkway", shortText: "Amphitheatre Pkwy", types: ["route"] },
            { longText: "Mountain View", shortText: "Mountain View", types: ["locality"] },
            { longText: "Santa Clara County", shortText: "Santa Clara County", types: ["administrative_area_level_2"] },
            { longText: "California", shortText: "CA", types: ["administrative_area_level_1"] },
            { longText: "94043", shortText: "94043", types: ["postal_code"] },
          ],
          location: { latitude: 37.422, longitude: -122.084 },
        },
      };
    }
    return { status: 500, body: {} };
  };
  r = await addressDetails("u-det", "p1", "tok-9");
  const d = r.body as any;
  check(
    "details maps components to fields",
    d.available === true &&
      d.street === "1600 Amphitheatre Parkway" &&
      d.city === "Mountain View" &&
      d.state === "CA" &&
      d.zip === "94043" &&
      d.county === "Santa Clara County" &&
      d.lat === 37.422 &&
      d.lng === -122.084 &&
      d.placeId === "p1",
    JSON.stringify(d)
  );
  const dc = calls.find((c) => c.url.includes("/v1/places/"));
  check("details passes session token in query", !!dc && dc.url.includes("sessionToken=tok-9"), dc?.url ?? "none");
  check(
    "details field mask is essentials only",
    dc?.init?.headers?.["X-Goog-FieldMask"] === "addressComponents,location",
    dc?.init?.headers?.["X-Goog-FieldMask"] ?? "missing"
  );

  // details where street_number is missing keeps the route only
  resetRateLimits();
  handler = () => ({
    status: 200,
    body: {
      addressComponents: [
        { longText: "Amphitheatre Parkway", types: ["route"] },
        { longText: "Mountain View", types: ["locality"] },
        { longText: "California", shortText: "CA", types: ["administrative_area_level_1"] },
        { longText: "94043", types: ["postal_code"] },
      ],
      location: { latitude: 1, longitude: 2 },
    },
  });
  r = await addressDetails("u-det2", "p2", null);
  check("details without street number uses route only", (r.body as any).street === "Amphitheatre Parkway", (r.body as any).street);

  // ---- verdict mapping (pure) ----
  check(
    "verdict complete",
    mapValidationVerdict({ verdict: { addressComplete: true, hasUnconfirmedComponents: false }, address: {} }) === "COMPLETE"
  );
  check(
    "verdict missing subpremise",
    mapValidationVerdict({ verdict: { addressComplete: false }, address: { missingComponentTypes: ["subpremise"] } }) === "MISSING_UNIT"
  );
  check(
    "verdict unconfirmed",
    mapValidationVerdict({ verdict: { addressComplete: true, hasUnconfirmedComponents: true }, address: {} }) === "NOT_CONFIRMED"
  );
  check(
    "verdict incomplete without subpremise",
    mapValidationVerdict({ verdict: { addressComplete: false }, address: { missingComponentTypes: [] } }) === "NOT_CONFIRMED"
  );

  // ---- validate happy path ----
  resetRateLimits();
  resetCalls();
  handler = (url) => {
    if (url.includes("validateAddress")) {
      return {
        status: 200,
        body: { result: { verdict: { addressComplete: true, hasUnconfirmedComponents: false }, address: {} } },
      };
    }
    return { status: 500, body: {} };
  };
  r = await validateAddress("u-val", { street: "1600 Amphitheatre Parkway", line2: "", city: "Mountain View", state: "CA", zip: "94043" });
  check(
    "validate returns status and message only",
    r.status === 200 && r.body.status === "COMPLETE" && r.body.message === "Address looks complete" && !("available" in r.body),
    JSON.stringify(r.body)
  );
  const vc = calls.find((c) => c.url.includes("validateAddress"));
  const vcBody = vc ? JSON.parse(vc.init.body) : {};
  check(
    "validate sends US region and address lines",
    vcBody?.address?.regionCode === "US" &&
      Array.isArray(vcBody?.address?.addressLines) &&
      vcBody.address.addressLines.length === 1 &&
      vcBody.address.locality === "Mountain View",
    JSON.stringify(vcBody)
  );

  handler = () => new Error("boom");
  resetRateLimits();
  r = await validateAddress("u-valfail", { street: "a", line2: "", city: "b", state: "c", zip: "d" });
  check("validate google failure -> UNAVAILABLE", r.body.status === "UNAVAILABLE", JSON.stringify(r.body));

  // ---- throttle ----
  resetRateLimits();
  handler = () => ({ status: 200, body: { suggestions: [] } });
  let last = null as any;
  for (let i = 0; i < 60; i++) last = await autocompleteAddress("u-throttle", "abc", null);
  check("60th autocomplete within a minute allowed", last.status === 200, `got ${last.status}`);
  const over = await autocompleteAddress("u-throttle", "abc", null);
  check("61st autocomplete -> 429", over.status === 429, `got ${over.status}`);

  resetRateLimits();
  handler = () => ({ status: 200, body: { addressComponents: [], location: {} } });
  for (let i = 0; i < 20; i++) last = await addressDetails("u-throttle", "p", null);
  check("20th details within a minute allowed", last.status === 200, `got ${last.status}`);
  const overd = await addressDetails("u-throttle", "p", null);
  check("21st details -> 429", overd.status === 429, `got ${overd.status}`);

  resetRateLimits();
  handler = () => ({ status: 200, body: { result: { verdict: {}, address: {} } } });
  for (let i = 0; i < 20; i++) last = await validateAddress("u-throttle", { street: "a", line2: "", city: "b", state: "c", zip: "d" });
  check("20th validate within a minute allowed", last.status === 200, `got ${last.status}`);
  const overv = await validateAddress("u-throttle", { street: "a", line2: "", city: "b", state: "c", zip: "d" });
  check("21st validate -> 429", overv.status === 429, `got ${overv.status}`);

  // throttle is per user: a different user is unaffected
  resetRateLimits();
  for (let i = 0; i < 60; i++) await autocompleteAddress("u-t1", "abc", null);
  const otherUser = await autocompleteAddress("u-t2", "abc", null);
  check("other user not throttled", otherUser.status === 200, `got ${otherUser.status}`);


  // ==========================================================================
  // A2: address memory, usage meter, bounds bias, response cache
  // ==========================================================================

  function makeDeps(overrides: Partial<AddressDeps> = {}): {
    deps: AddressDeps;
    callsLog: string[];
    memoryWrites: any[];
    usageBumps: string[];
  } {
    const callsLog: string[] = [];
    const memoryWrites: any[] = [];
    const usageBumps: string[] = [];
    const deps: AddressDeps = {
      getMemory: async () => {
        callsLog.push("getMemory");
        return null;
      },
      recordMemory: async (row) => {
        callsLog.push("recordMemory");
        memoryWrites.push(row);
      },
      bumpUsage: async (service) => {
        callsLog.push("bumpUsage");
        usageBumps.push(service);
      },
      getBounds: async () => {
        callsLog.push("getBounds");
        return null;
      },
      companyId: "co-test",
      ...overrides,
    };
    return { deps, callsLog, memoryWrites, usageBumps };
  }

  // ---- validate: cache hit skips Google and returns cached true ----
  resetRateLimits();
  resetAutocompleteCache();
  resetCalls();
  {
    const { deps } = makeDeps({
      getMemory: async () => ({ fresh: true, status: "COMPLETE", match_type: "exact" }),
    });
    handler = () => ({ status: 200, body: { result: { verdict: {}, address: {} } } });
    const rr = await validateAddress("u-a2", { street: "1 Main St", line2: "", city: "Denver", state: "CO", zip: "80000" }, deps);
    check(
      "validate memory cache hit returns cached true",
      rr.body.cached === true && rr.body.status === "COMPLETE",
      JSON.stringify(rr.body)
    );
    check("validate cache hit skips google", calls.filter((c) => c.url.includes("validateAddress")).length === 0, `${calls.length} calls`);
  }

  // ---- validate: stale memory calls Google ----
  resetRateLimits();
  resetCalls();
  {
    const { deps } = makeDeps({
      getMemory: async () => ({ fresh: false, status: "COMPLETE", match_type: "exact" }),
    });
    handler = () => ({ status: 200, body: { result: { verdict: { addressComplete: true }, address: {} } } });
    const rr = await validateAddress("u-a2", { street: "1 Main St", line2: "", city: "Denver", state: "CO", zip: "80000" }, deps);
    check("stale memory falls through to google", rr.body.status === "COMPLETE" && !("cached" in rr.body), JSON.stringify(rr.body));
    check("stale memory did call google", calls.some((c) => c.url.includes("validateAddress")));
  }

  // ---- validate: null status memory (line2-blind match) calls Google ----
  resetRateLimits();
  resetCalls();
  {
    const { deps } = makeDeps({
      getMemory: async () => ({ fresh: false, status: null, match_type: "no_line2" }),
    });
    handler = () => ({ status: 200, body: { result: { verdict: { addressComplete: true }, address: {} } } });
    await validateAddress("u-a2", { street: "1 Main St", line2: "Apt 4", city: "Denver", state: "CO", zip: "80000" }, deps);
    check("null-status memory falls through to google", calls.some((c) => c.url.includes("validateAddress")));
  }

  // ---- validate: memory lookup error falls through to Google ----
  resetRateLimits();
  resetCalls();
  {
    const { deps } = makeDeps({
      getMemory: async () => {
        throw new Error("database down");
      },
    });
    handler = () => ({ status: 200, body: { result: { verdict: { addressComplete: true }, address: {} } } });
    const rr = await validateAddress("u-a2", { street: "1 Main St", line2: "", city: "Denver", state: "CO", zip: "80000" }, deps);
    check("memory error falls through to google", rr.body.status === "COMPLETE" && calls.some((c) => c.url.includes("validateAddress")), JSON.stringify(rr.body));
  }

  // ---- validate: success writes memory with status and bumps usage ----
  resetRateLimits();
  resetCalls();
  {
    const { deps, memoryWrites, usageBumps } = makeDeps();
    handler = () => ({
      status: 200,
      body: { result: { verdict: { addressComplete: false }, address: { missingComponentTypes: ["subpremise"] } } },
    });
    await validateAddress("u-a2", { street: "1 Main St", line2: "", city: "Denver", state: "CO", zip: "80000" }, deps);
    const w = memoryWrites[0];
    check(
      "validate writes memory with status",
      !!w && w.status === "MISSING_UNIT" && w.street === "1 Main St" && w.placeId === null && w.lat === null,
      JSON.stringify(w)
    );
    check("validate bumps usage", usageBumps.includes("validate"), usageBumps.join(","));
  }

  // ---- validate: memory write failure never changes the response ----
  resetRateLimits();
  {
    const { deps } = makeDeps({
      recordMemory: async () => {
        throw new Error("write failed");
      },
      bumpUsage: async () => {
        throw new Error("bump failed");
      },
    });
    handler = () => ({ status: 200, body: { result: { verdict: { addressComplete: true }, address: {} } } });
    const rr = await validateAddress("u-a2", { street: "1 Main St", line2: "", city: "Denver", state: "CO", zip: "80000" }, deps);
    check("memory write failure does not change validate response", rr.status === 200 && rr.body.status === "COMPLETE", JSON.stringify(rr.body));
  }

  // ---- details: stores coordinates, county and place id, status null ----
  resetRateLimits();
  {
    const { deps, memoryWrites, usageBumps } = makeDeps();
    handler = () => ({
      status: 200,
      body: {
        addressComponents: [
          { longText: "1600", types: ["street_number"] },
          { longText: "Amphitheatre Parkway", types: ["route"] },
          { longText: "Mountain View", types: ["locality"] },
          { longText: "Santa Clara County", types: ["administrative_area_level_2"] },
          { longText: "California", shortText: "CA", types: ["administrative_area_level_1"] },
          { longText: "94043", types: ["postal_code"] },
        ],
        location: { latitude: 37.422, longitude: -122.084 },
      },
    });
    await addressDetails("u-a2", "p1", "tok", deps);
    const w = memoryWrites[0];
    check(
      "details writes memory with coordinates and county",
      !!w &&
        w.lat === 37.422 &&
        w.lng === -122.084 &&
        w.county === "Santa Clara County" &&
        w.placeId === "p1" &&
        w.status === null &&
        w.street === "1600 Amphitheatre Parkway",
      JSON.stringify(w)
    );
    check("details bumps usage", usageBumps.includes("details"), usageBumps.join(","));
  }

  // ---- details: memory write failure does not change the response ----
  resetRateLimits();
  {
    const { deps } = makeDeps({
      recordMemory: async () => {
        throw new Error("write failed");
      },
    });
    handler = () => ({ status: 200, body: { addressComponents: [], location: { latitude: 1, longitude: 2 } } });
    const rr = await addressDetails("u-a2", "p1", "tok", deps);
    check("details write failure does not change response", rr.status === 200 && rr.body.available === true, JSON.stringify(rr.body));
  }

  // ---- autocomplete: rectangle bias only with 5 or more rows ----
  resetRateLimits();
  resetAutocompleteCache();
  resetCalls();
  {
    const { deps } = makeDeps({
      getBounds: async () => ({ lowLat: 39.6, lowLng: -105.2, highLat: 39.9, highLng: -104.8, rowCount: 5 }),
    });
    handler = () => ({ status: 200, body: { suggestions: [] } });
    await autocompleteAddress("u-a2", "some input", "tok", deps);
    const ac = calls.find((c) => c.url.includes("places:autocomplete"));
    const bias = ac ? JSON.parse(ac.init.body).locationBias : null;
    check(
      "autocomplete sends rectangle bias with 5 rows",
      bias?.rectangle?.low?.latitude === 39.6 &&
        bias?.rectangle?.low?.longitude === -105.2 &&
        bias?.rectangle?.high?.latitude === 39.9 &&
        bias?.rectangle?.high?.longitude === -104.8,
      JSON.stringify(bias)
    );
    check("no circle bias and no restriction", !bias?.circle && !JSON.parse(ac!.init.body).locationRestriction, JSON.stringify(bias));
  }

  resetRateLimits();
  resetAutocompleteCache();
  resetCalls();
  {
    const { deps } = makeDeps({
      getBounds: async () => ({ lowLat: 39.6, lowLng: -105.2, highLat: 39.9, highLng: -104.8, rowCount: 4 }),
    });
    handler = () => ({ status: 200, body: { suggestions: [] } });
    await autocompleteAddress("u-a2", "some input", "tok", deps);
    const ac = calls.find((c) => c.url.includes("places:autocomplete"));
    const bias = ac ? JSON.parse(ac.init.body).locationBias : undefined;
    check("autocomplete sends no bias with 4 rows", bias === undefined || bias === null, JSON.stringify(bias));
  }

  // ---- autocomplete: bounds lookup failure still calls google ----
  resetRateLimits();
  resetAutocompleteCache();
  resetCalls();
  {
    const { deps } = makeDeps({
      getBounds: async () => {
        throw new Error("db down");
      },
    });
    handler = () => ({ status: 200, body: { suggestions: [] } });
    const rr = await autocompleteAddress("u-a2", "some input", "tok", deps);
    check("bounds failure does not block autocomplete", rr.body.available === true && calls.some((c) => c.url.includes("places:autocomplete")));
  }

  // ---- autocomplete: bumps usage ----
  resetRateLimits();
  resetAutocompleteCache();
  {
    const { deps, usageBumps } = makeDeps();
    handler = () => ({ status: 200, body: { suggestions: [] } });
    await autocompleteAddress("u-a2", "usage input", "tok", deps);
    check("autocomplete bumps usage", usageBumps.includes("autocomplete"), usageBumps.join(","));
  }

  // ---- autocomplete: response cache skips google and never bumps again ----
  resetRateLimits();
  resetAutocompleteCache();
  resetCalls();
  {
    const { deps, usageBumps } = makeDeps();
    handler = () => ({ status: 200, body: { suggestions: [{ placePrediction: { placeId: "p1", structuredFormat: { mainText: { text: "A" }, secondaryText: { text: "B" } } } }] } });
    const first = await autocompleteAddress("u-a2", "repeat me", "tok", deps);
    const afterFirst = calls.filter((c) => c.url.includes("places:autocomplete")).length;
    const second = await autocompleteAddress("u-a2", "Repeat Me  ", "tok", deps);
    const afterSecond = calls.filter((c) => c.url.includes("places:autocomplete")).length;
    check("second identical autocomplete skips google", afterFirst === 1 && afterSecond === 1, `${afterFirst}/${afterSecond}`);
    check("cache hit marked cached", second.body.cached === true, JSON.stringify(second.body));
    check("first response not marked cached", !("cached" in first.body), "");
    check(
      "cache hit does not bump usage again",
      usageBumps.filter((s) => s === "autocomplete").length === 1,
      usageBumps.join(",")
    );
  }

  // ---- autocomplete: cache is per company ----
  resetRateLimits();
  resetAutocompleteCache();
  resetCalls();
  {
    const one = makeDeps();
    const two = makeDeps();
    two.deps.companyId = "co-other";
    handler = () => ({ status: 200, body: { suggestions: [] } });
    await autocompleteAddress("u-a2", "shared input", "tok", one.deps);
    await autocompleteAddress("u-a2", "shared input", "tok", two.deps);
    const count = calls.filter((c) => c.url.includes("places:autocomplete")).length;
    check("different company misses the cache", count === 2, `${count} calls`);
  }

  // ==========================================================================
  // A2: createAddressDeps factory wiring
  // ==========================================================================
  {
    resetBoundsCache();
    const rpcCalls: { fn: string; args: any }[] = [];
    const fakeUser = {
      rpc: async (fn: string, args: any) => {
        rpcCalls.push({ fn, args });
        if (fn === "get_address_memory") return { data: { fresh: true, status: "COMPLETE" }, error: null };
        return { data: null, error: null };
      },
    };
    const fakeAdmin = {
      rpc: async (fn: string, args: any) => {
        rpcCalls.push({ fn, args });
        if (fn === "get_company_address_bounds") {
          return { data: { low_lat: 1, low_lng: 2, high_lat: 3, high_lng: 4, row_count: 7 }, error: null };
        }
        return { data: null, error: null };
      },
    };
    const deps = createAddressDeps({ userClient: fakeUser, adminClient: fakeAdmin, companyId: "co-x" });

    const mem = await deps.getMemory!({ street: "s", line2: "l", city: "c", state: "st", zip: "z" });
    const memCall = rpcCalls.find((c) => c.fn === "get_address_memory");
    check(
      "factory getMemory uses the user session rpc",
      mem?.fresh === true && memCall?.args?.p_street === "s" && memCall?.args?.p_zip === "z",
      JSON.stringify(memCall?.args)
    );

    await deps.recordMemory!({ street: "s", line2: "", city: "c", state: "st", zip: "z", placeId: "p", lat: 1, lng: 2, county: "co", status: null });
    const recCall = rpcCalls.find((c) => c.fn === "record_address_memory");
    check(
      "factory recordMemory passes company and fields",
      recCall?.args?.p_company_id === "co-x" && recCall?.args?.p_place_id === "p" && recCall?.args?.p_county === "co",
      JSON.stringify(recCall?.args)
    );

    await deps.bumpUsage!("validate");
    check(
      "factory bumpUsage passes service",
      rpcCalls.find((c) => c.fn === "bump_address_usage")?.args?.p_service === "validate"
    );

    const b1 = await deps.getBounds!();
    const b2 = await deps.getBounds!();
    const boundsRpcCount = rpcCalls.filter((c) => c.fn === "get_company_address_bounds").length;
    check(
      "factory getBounds maps snake case rows",
      b1?.lowLat === 1 && b1?.highLng === 4 && b1?.rowCount === 7,
      JSON.stringify(b1)
    );
    check("factory caches bounds for an hour", boundsRpcCount === 1 && b2?.rowCount === 7, `${boundsRpcCount} rpc`);
    check("factory exposes companyId for the response cache", deps.companyId === "co-x", "");
  }


  // ==========================================================================
  // A2 fix: memory writes and bumps complete before the handler resolves
  // ==========================================================================

  function deferred() {
    let resolve!: () => void;
    const promise = new Promise<void>((r) => {
      resolve = r;
    });
    return { promise, resolve };
  }

  // validate: a slow memory write and bump have COMPLETED by the time the
  // handler promise resolves.
  resetRateLimits();
  {
    const gate = deferred();
    let writeDone = false;
    let bumpDone = false;
    const { deps } = makeDeps({
      recordMemory: async () => {
        await gate.promise;
        writeDone = true;
      },
      bumpUsage: async () => {
        await gate.promise;
        bumpDone = true;
      },
    });
    handler = () => ({ status: 200, body: { result: { verdict: { addressComplete: true }, address: {} } } });
    const pending = validateAddress("u-a2fix", { street: "1 Main St", line2: "", city: "Denver", state: "CO", zip: "80000" }, deps);
    // Let the handler reach the writes, then open the gate late.
    await new Promise((r) => setTimeout(r, 10));
    gate.resolve();
    const rr = await pending;
    check(
      "validate memory write completed before handler resolved",
      writeDone && rr.body.status === "COMPLETE",
      `writeDone=${writeDone}`
    );
    check("validate usage bump completed before handler resolved", bumpDone, `bumpDone=${bumpDone}`);
  }

  // details: same completion guarantee.
  resetRateLimits();
  {
    const gate = deferred();
    let writeDone = false;
    let bumpDone = false;
    const { deps } = makeDeps({
      recordMemory: async () => {
        await gate.promise;
        writeDone = true;
      },
      bumpUsage: async () => {
        await gate.promise;
        bumpDone = true;
      },
    });
    handler = () => ({
      status: 200,
      body: {
        addressComponents: [
          { longText: "1", types: ["street_number"] },
          { longText: "Main St", types: ["route"] },
          { longText: "Denver", types: ["locality"] },
          { longText: "Colorado", shortText: "CO", types: ["administrative_area_level_1"] },
          { longText: "80000", types: ["postal_code"] },
        ],
        location: { latitude: 39.7, longitude: -105 },
      },
    });
    const pending = addressDetails("u-a2fix", "p1", "tok", deps);
    await new Promise((r) => setTimeout(r, 10));
    gate.resolve();
    const rr = await pending;
    check(
      "details memory write completed before handler resolved",
      writeDone && rr.body.available === true,
      `writeDone=${writeDone}`
    );
    check("details usage bump completed before handler resolved", bumpDone, `bumpDone=${bumpDone}`);
  }

  // throwing writes still return the normal response (validate path,
  // now that the writes are awaited).
  resetRateLimits();
  {
    const { deps } = makeDeps({
      recordMemory: async () => {
        throw new Error("write exploded");
      },
      bumpUsage: async () => {
        throw new Error("bump exploded");
      },
    });
    handler = () => ({ status: 200, body: { result: { verdict: { addressComplete: true }, address: {} } } });
    const rr = await validateAddress("u-a2fix2", { street: "1 Main St", line2: "", city: "Denver", state: "CO", zip: "80000" }, deps);
    check("awaited throwing writes still return normal response", rr.status === 200 && rr.body.status === "COMPLETE", JSON.stringify(rr.body));
  }

  // details: throwing awaited writes still return the normal response.
  resetRateLimits();
  {
    const { deps } = makeDeps({
      recordMemory: async () => {
        throw new Error("write exploded");
      },
      bumpUsage: async () => {
        throw new Error("bump exploded");
      },
    });
    handler = () => ({ status: 200, body: { addressComponents: [], location: { latitude: 1, longitude: 2 } } });
    const rr = await addressDetails("u-a2fix2", "p1", "tok", deps);
    check("details throwing writes still return normal response", rr.status === 200 && rr.body.available === true, JSON.stringify(rr.body));
  }

  // ---- key never leaks ----
  resetRateLimits();
  resetCalls();
  handler = (url) => {
    if (url.includes("places:autocomplete")) return { status: 200, body: { suggestions: [] } };
    if (url.includes("validateAddress")) return { status: 200, body: { result: { verdict: { addressComplete: true }, address: {} } } };
    return { status: 200, body: { addressComponents: [], location: { latitude: 1, longitude: 2 } } };
  };
  const bodies: string[] = [];
  for (const res of [
    await autocompleteAddress("u-leak", "1600 amp", "tok"),
    await addressDetails("u-leak", "p1", "tok"),
    await validateAddress("u-leak", { street: "a", line2: "", city: "b", state: "c", zip: "d" }),
  ]) {
    bodies.push(JSON.stringify(res.body));
  }
  check("no response body contains the key", bodies.every((b) => !b.includes(FAKE_KEY)), bodies.join(" "));
  check("key never in a URL query string", calls.every((c) => !c.url.includes(FAKE_KEY)), calls.map((c) => c.url).join(" | "));
  check(
    "key sent in the X-Goog-Api-Key header",
    calls.length > 0 && calls.every((c) => c.init?.headers?.["X-Goog-Api-Key"] === FAKE_KEY),
    `${calls.length} calls`
  );

  // live HTTP checks for the route wrappers last, using the real fetch
  globalThis.fetch = realFetch;
  await liveHttpChecks();
}

main()
  .catch((e) => {
    failures += 1;
    console.log(`FAIL run: ${e?.message ?? e}`);
  })
  .finally(() => {
    globalThis.fetch = realFetch;
    delete process.env.GOOGLE_MAPS_SERVER_KEY;
    console.log(failures === 0 ? "\nAll tests passed." : `\n${failures} FAILURES`);
    process.exit(failures === 0 ? 0 : 1);
  });
