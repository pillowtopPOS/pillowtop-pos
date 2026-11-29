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
