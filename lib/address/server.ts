// Server-side helpers for the Google address finder routes.
//
// The Google key is server only. It is read from GOOGLE_MAPS_SERVER_KEY,
// sent to Google in the X-Goog-Api-Key header, and must never appear in a
// URL, a response body, a log line or the browser.
//
// Every function here degrades quietly: a missing key or any Google
// failure returns a response that tells the client to behave exactly
// like manual entry. Google error bodies are never forwarded.
//
// Address memory and usage (migration 188) are best effort everywhere:
// a cache miss, a database error or a failed write never changes the
// response to the user and never blocks a Google call.

export const ADDRESS_COUNTRIES = ["us"];

const AUTOCOMPLETE_URL = "https://places.googleapis.com/v1/places:autocomplete";
const DETAILS_BASE_URL = "https://places.googleapis.com/v1/places/";
const VALIDATE_URL = "https://addressvalidation.googleapis.com/v1:validateAddress";

// Cheapest field masks that carry what the UI needs. Both details fields
// are in the Place Details Essentials pricing tier.
const AUTOCOMPLETE_FIELD_MASK =
  "suggestions.placePrediction.placeId,suggestions.placePrediction.structuredFormat.mainText,suggestions.placePrediction.structuredFormat.secondaryText";
const DETAILS_FIELD_MASK = "addressComponents,location";

export const ADDRESS_INPUT_MAX = 200;

const AUTOCOMPLETE_LIMIT = 60;
const DETAILS_LIMIT = 20;
const VALIDATE_LIMIT = 20;
const WINDOW_MS = 60_000;

const BOUNDS_CACHE_MS = 60 * 60 * 1000;
const BOUNDS_MIN_ROWS = 5;
const AUTOCOMPLETE_CACHE_MS = 5 * 60 * 1000;
const AUTOCOMPLETE_CACHE_MAX = 1000;

type RouteResult = { status: number; body: Record<string, unknown> };

// Optional database-backed behavior. The route handlers build these from
// the caller's session client (reads) and the service role client
// (writes); tests inject mocks. Every use is wrapped so a failure here
// can never change the user-facing response.
export type AddressDeps = {
  getMemory?: (input: {
    street: string;
    line2: string;
    city: string;
    state: string;
    zip: string;
    placeId?: string | null;
  }) => Promise<any>;
  recordMemory?: (row: {
    street: string;
    line2: string;
    city: string;
    state: string;
    zip: string;
    placeId: string | null;
    lat: number | null;
    lng: number | null;
    county: string | null;
    status: string | null;
  }) => Promise<void>;
  bumpUsage?: (service: "autocomplete" | "details" | "validate") => Promise<void>;
  getBounds?: () => Promise<{
    lowLat: number | null;
    lowLng: number | null;
    highLat: number | null;
    highLng: number | null;
    rowCount: number;
  } | null>;
  // Present when the route resolved the caller's company. Used only as
  // the autocomplete response cache key.
  companyId?: string | null;
};

async function bestEffort(fn: () => Promise<unknown>, label: string): Promise<void> {
  try {
    await fn();
  } catch {
    console.error(`address memory ${label} failed`);
  }
}

async function bestEffortValue<T>(fn: () => Promise<T>, label: string): Promise<T | null> {
  try {
    return await fn();
  } catch {
    console.error(`address memory ${label} failed`);
    return null;
  }
}

// Runs memory writes to completion before the handler returns. Failures
// are logged and swallowed: they never change the user-facing response.
async function bestEffortAll(tasks: (() => Promise<unknown>)[], label: string): Promise<void> {
  const results = await Promise.allSettled(tasks.map((t) => t()));
  for (const r of results) {
    if (r.status === "rejected") {
      console.error(`address memory ${label} failed`);
    }
  }
}

// Resolved once at module load. On Vercel this carries waitUntil, which
// extends the function lifetime so the bump is not dropped when the
// response freezes the isolate. Anywhere the package cannot load (tests,
// local dev), the caller falls back to awaiting the bump directly.
const vercelFunctions = import("@vercel/functions").catch(() => null);

async function scheduleUsageBump(task: () => Promise<unknown>): Promise<void> {
  const p = bestEffort(task, "usage bump");
  try {
    const mod = await vercelFunctions;
    if (mod && typeof mod.waitUntil === "function") {
      mod.waitUntil(p);
      return;
    }
  } catch {
    // fall through to awaiting
  }
  await p;
}

// Per-user, per-route sliding window throttle. In-memory on purpose: it
// is a cost guardrail, not a security boundary, and a cold start simply
// resets the window.
const buckets = new Map<string, number[]>();

export function rateLimited(userId: string, kind: string, limit: number): boolean {
  const now = Date.now();
  const key = `${userId}:${kind}`;
  const recent = (buckets.get(key) ?? []).filter((t) => now - t < WINDOW_MS);
  if (recent.length >= limit) {
    buckets.set(key, recent);
    return true;
  }
  recent.push(now);
  buckets.set(key, recent);
  return false;
}

// Test hook: clears all throttle windows.
export function resetRateLimits() {
  buckets.clear();
}

function apiKey(): string | null {
  const key = process.env.GOOGLE_MAPS_SERVER_KEY;
  return key && key.trim() ? key.trim() : null;
}

// ----------------------------------------------------------------------------
// Dependency factory: wires the rpc functions from migration 188.
// ----------------------------------------------------------------------------

// The company address bounds are cached per company for one hour so a
// keystroke storm never becomes a database storm.
type BoundsValue = {
  lowLat: number | null;
  lowLng: number | null;
  highLat: number | null;
  highLng: number | null;
  rowCount: number;
} | null;
const boundsCache = new Map<string, { at: number; value: BoundsValue }>();

// Test hook: clears cached company bounds.
export function resetBoundsCache() {
  boundsCache.clear();
}

export function createAddressDeps(opts: {
  userClient: any;
  adminClient: any;
  companyId: string | null;
}): AddressDeps {
  const { userClient, adminClient, companyId } = opts;

  return {
    // Read path: the caller's own session. get_address_memory derives the
    // company from the authenticated user inside the database.
    async getMemory(input) {
      const { data, error } = await userClient.rpc("get_address_memory", {
        p_street: input.street,
        p_line2: input.line2,
        p_city: input.city,
        p_state: input.state,
        p_zip: input.zip,
        p_place_id: input.placeId ?? null,
      });
      if (error) throw new Error("get_address_memory failed");
      return data ?? null;
    },

    async recordMemory(row) {
      if (!companyId || !adminClient) return;
      const { error } = await adminClient.rpc("record_address_memory", {
        p_company_id: companyId,
        p_street: row.street,
        p_line2: row.line2,
        p_city: row.city,
        p_state: row.state,
        p_zip: row.zip,
        p_place_id: row.placeId,
        p_lat: row.lat,
        p_lng: row.lng,
        p_county: row.county,
        p_status: row.status,
      });
      if (error) throw new Error("record_address_memory failed");
    },

    async bumpUsage(service) {
      if (!companyId || !adminClient) return;
      const { error } = await adminClient.rpc("bump_address_usage", {
        p_company_id: companyId,
        p_service: service,
      });
      if (error) throw new Error("bump_address_usage failed");
    },

    async getBounds() {
      if (!companyId || !adminClient) return null;
      const cached = boundsCache.get(companyId);
      if (cached && Date.now() - cached.at < BOUNDS_CACHE_MS) {
        return cached.value;
      }
      const { data, error } = await adminClient.rpc("get_company_address_bounds", {
        p_company_id: companyId,
      });
      if (error) throw new Error("get_company_address_bounds failed");
      const value: BoundsValue =
        data && typeof data === "object"
          ? {
              lowLat: typeof data.low_lat === "number" ? data.low_lat : null,
              lowLng: typeof data.low_lng === "number" ? data.low_lng : null,
              highLat: typeof data.high_lat === "number" ? data.high_lat : null,
              highLng: typeof data.high_lng === "number" ? data.high_lng : null,
              rowCount: typeof data.row_count === "number" ? data.row_count : 0,
            }
          : null;
      boundsCache.set(companyId, { at: Date.now(), value });
      return value;
    },

    companyId,
  };
}

// Same-company, same-input autocomplete responses, cached for five
// minutes so repeated typing of one address does not pay Google twice.
// A hit skips Google entirely and never bumps the usage counter.
const autocompleteCache = new Map<string, { at: number; body: Record<string, unknown> }>();

// Test hook: clears cached autocomplete responses.
export function resetAutocompleteCache() {
  autocompleteCache.clear();
}

function autocompleteCacheGet(key: string): Record<string, unknown> | null {
  const hit = autocompleteCache.get(key);
  if (!hit) return null;
  if (Date.now() - hit.at > AUTOCOMPLETE_CACHE_MS) {
    autocompleteCache.delete(key);
    return null;
  }
  return hit.body;
}

function autocompleteCacheSet(key: string, body: Record<string, unknown>) {
  if (autocompleteCache.size >= AUTOCOMPLETE_CACHE_MAX) {
    autocompleteCache.clear();
  }
  autocompleteCache.set(key, { at: Date.now(), body });
}


// The caller's company, from their employee record through the service
// role client. Never taken from the request body. Returns null when the
// lookup is impossible; every memory feature degrades quietly in that
// case.
export async function lookupCallerCompany(
  adminClient: any,
  userId: string
): Promise<string | null> {
  if (!adminClient) return null;
  const { data, error } = await adminClient
    .from("employees")
    .select("stores!inner(company_id)")
    .eq("auth_user_id", userId)
    .eq("is_active", true)
    .limit(1);
  if (error || !data || data.length === 0) return null;
  const row = data[0] as any;
  const stores = row.stores;
  const companyId = Array.isArray(stores) ? stores[0]?.company_id : stores?.company_id;
  return typeof companyId === "string" ? companyId : null;
}

// ----------------------------------------------------------------------------
// autocomplete
// ----------------------------------------------------------------------------

export async function autocompleteAddress(
  userId: string,
  input: string,
  sessionToken: string | null,
  deps?: AddressDeps
): Promise<RouteResult> {
  if (input.length > ADDRESS_INPUT_MAX) {
    return { status: 400, body: { error: "Input too long" } };
  }
  if (rateLimited(userId, "autocomplete", AUTOCOMPLETE_LIMIT)) {
    return { status: 429, body: { error: "Too many requests" } };
  }
  const key = apiKey();
  if (!key) {
    return { status: 200, body: { available: false } };
  }

  // Response cache first: same company, same input, within five minutes.
  const normalizedInput = input.trim().toLowerCase();
  const cacheKey = deps?.companyId ? `${deps.companyId}:${normalizedInput}` : null;
  if (cacheKey) {
    const hit = autocompleteCacheGet(cacheKey);
    if (hit) {
      return { status: 200, body: { ...hit, cached: true } };
    }
  }

  // Bias suggestions toward the company's own region once enough verified
  // addresses exist. Never a restriction: staff may enter addresses
  // anywhere.
  let locationBias: unknown = undefined;
  if (deps?.getBounds) {
    const bounds = await bestEffortValue(() => deps.getBounds!(), "bounds lookup");
    if (
      bounds &&
      bounds.rowCount >= BOUNDS_MIN_ROWS &&
      typeof bounds.lowLat === "number" &&
      typeof bounds.lowLng === "number" &&
      typeof bounds.highLat === "number" &&
      typeof bounds.highLng === "number"
    ) {
      locationBias = {
        rectangle: {
          low: { latitude: bounds.lowLat, longitude: bounds.lowLng },
          high: { latitude: bounds.highLat, longitude: bounds.highLng },
        },
      };
    }
  }

  try {
    const res = await fetch(AUTOCOMPLETE_URL, {
      method: "POST",
      headers: {
        "Content-Type": "application/json",
        "X-Goog-Api-Key": key,
        "X-Goog-FieldMask": AUTOCOMPLETE_FIELD_MASK,
      },
      body: JSON.stringify({
        input,
        ...(sessionToken ? { sessionToken } : {}),
        includedRegionCodes: ADDRESS_COUNTRIES,
        ...(locationBias ? { locationBias } : {}),
      }),
    });
    if (!res.ok) {
      console.error(`address autocomplete failed: google status ${res.status}`);
      return { status: 200, body: { available: false } };
    }
    if (deps?.bumpUsage) {
      await scheduleUsageBump(() => deps.bumpUsage!("autocomplete"));
    }
    const data = await res.json();
    const suggestions = ((data?.suggestions ?? []) as any[])
      .slice(0, 5)
      .map((s) => {
        const p = s?.placePrediction;
        return {
          placeId: p?.placeId ?? null,
          primaryText: p?.structuredFormat?.mainText?.text ?? p?.text?.text ?? "",
          secondaryText: p?.structuredFormat?.secondaryText?.text ?? "",
        };
      })
      .filter((s) => s.placeId && s.primaryText);
    const body = { available: true, suggestions };
    if (cacheKey) {
      autocompleteCacheSet(cacheKey, body);
    }
    return { status: 200, body };
  } catch {
    console.error("address autocomplete error: request failed");
    return { status: 200, body: { available: false } };
  }
}

// ----------------------------------------------------------------------------
// details
// ----------------------------------------------------------------------------

function componentText(components: any[], type: string, preferShort = false): string {
  const c = components.find((x) => Array.isArray(x?.types) && x.types.includes(type));
  if (!c) return "";
  if (preferShort) return c.shortText ?? c.longText ?? "";
  return c.longText ?? c.shortText ?? "";
}

export async function addressDetails(
  userId: string,
  placeId: string,
  sessionToken: string | null,
  deps?: AddressDeps
): Promise<RouteResult> {
  if (placeId.length > ADDRESS_INPUT_MAX) {
    return { status: 400, body: { error: "Input too long" } };
  }
  if (rateLimited(userId, "details", DETAILS_LIMIT)) {
    return { status: 429, body: { error: "Too many requests" } };
  }
  const key = apiKey();
  if (!key) {
    return { status: 200, body: { available: false } };
  }
  try {
    const url = new URL(`${DETAILS_BASE_URL}${encodeURIComponent(placeId)}`);
    if (sessionToken) url.searchParams.set("sessionToken", sessionToken);
    const res = await fetch(url.toString(), {
      method: "GET",
      headers: {
        "X-Goog-Api-Key": key,
        "X-Goog-FieldMask": DETAILS_FIELD_MASK,
      },
    });
    if (!res.ok) {
      console.error(`address details failed: google status ${res.status}`);
      return { status: 200, body: { available: false } };
    }
    const data = await res.json();
    const components = (data?.addressComponents ?? []) as any[];
    const streetNumber = componentText(components, "street_number");
    const route = componentText(components, "route");
    const street = [streetNumber, route].filter(Boolean).join(" ").trim();
    const city =
      componentText(components, "locality") ||
      componentText(components, "sublocality_level_1") ||
      componentText(components, "postal_town");
    const state = componentText(components, "administrative_area_level_1", true);
    const zip = componentText(components, "postal_code");
    const county = componentText(components, "administrative_area_level_2") || null;
    const lat = typeof data?.location?.latitude === "number" ? data.location.latitude : null;
    const lng = typeof data?.location?.longitude === "number" ? data.location.longitude : null;
    // Awaited before returning: on serverless the isolate can freeze
    // once the response goes out, so fire-and-forget writes would be
    // silently dropped. Best effort still: failures never change the
    // response. No status here: coordinates and place id only. The
    // validate call writes the status against the same normalized key,
    // and the upsert never erases what this write stored.
    const detailTasks: (() => Promise<unknown>)[] = [];
    if (deps?.bumpUsage) {
      detailTasks.push(() => deps.bumpUsage!("details"));
    }
    if (deps?.recordMemory && street) {
      detailTasks.push(() =>
        deps.recordMemory!({
          street,
          line2: "",
          city,
          state,
          zip,
          placeId,
          lat,
          lng,
          county,
          status: null,
        })
      );
    }
    if (detailTasks.length > 0) {
      await bestEffortAll(detailTasks, "write");
    }
    return {
      status: 200,
      body: {
        available: true,
        street,
        city,
        state,
        zip,
        county,
        lat,
        lng,
        placeId,
      },
    };
  } catch {
    console.error("address details error: request failed");
    return { status: 200, body: { available: false } };
  }
}

// ----------------------------------------------------------------------------
// validate
// ----------------------------------------------------------------------------

export type ValidateStatus = "COMPLETE" | "MISSING_UNIT" | "NOT_CONFIRMED" | "UNAVAILABLE";

const VALIDATE_MESSAGES: Record<ValidateStatus, string> = {
  COMPLETE: "Address looks complete",
  MISSING_UNIT: "This address may need an apartment or unit number",
  NOT_CONFIRMED: "We could not confirm this address. You can keep it.",
  UNAVAILABLE: "",
};

export function mapValidationVerdict(result: any): ValidateStatus {
  const verdict = result?.verdict;
  if (!verdict || typeof verdict !== "object") return "NOT_CONFIRMED";
  const missing: string[] = result?.address?.missingComponentTypes ?? [];
  // A missing unit is the most actionable signal, so it wins even when
  // the rest of the address validates cleanly.
  if (missing.includes("subpremise")) return "MISSING_UNIT";
  if (verdict.addressComplete === true && verdict.hasUnconfirmedComponents !== true) {
    return "COMPLETE";
  }
  return "NOT_CONFIRMED";
}

export async function validateAddress(
  userId: string,
  fields: { street: string; line2: string; city: string; state: string; zip: string },
  deps?: AddressDeps
): Promise<RouteResult> {
  if (Object.values(fields).some((v) => v.length > ADDRESS_INPUT_MAX)) {
    return { status: 400, body: { error: "Input too long" } };
  }
  if (rateLimited(userId, "validate", VALIDATE_LIMIT)) {
    return { status: 429, body: { error: "Too many requests" } };
  }
  const key = apiKey();
  if (!key) {
    return { status: 200, body: { available: false } };
  }

  // Memory first: a fresh verified status means we already paid Google
  // for this exact address inside the reuse window.
  if (deps?.getMemory) {
    const memory = await bestEffortValue(
      () =>
        deps.getMemory!({
          street: fields.street,
          line2: fields.line2,
          city: fields.city,
          state: fields.state,
          zip: fields.zip,
        }),
      "lookup"
    );
    if (
      memory &&
      memory.fresh === true &&
      typeof memory.status === "string" &&
      memory.status in VALIDATE_MESSAGES
    ) {
      const status = memory.status as ValidateStatus;
      return { status: 200, body: { status, message: VALIDATE_MESSAGES[status], cached: true } };
    }
  }

  try {
    const res = await fetch(VALIDATE_URL, {
      method: "POST",
      headers: {
        "Content-Type": "application/json",
        "X-Goog-Api-Key": key,
      },
      body: JSON.stringify({
        address: {
          regionCode: "US",
          addressLines: [fields.street, ...(fields.line2 ? [fields.line2] : [])],
          locality: fields.city,
          administrativeArea: fields.state,
          postalCode: fields.zip,
        },
      }),
    });
    if (!res.ok) {
      console.error(`address validate failed: google status ${res.status}`);
      return unavailableResult();
    }
    const data = await res.json();
    const status = mapValidationVerdict(data?.result);
    // Awaited before returning, same serverless freeze reason as details.
    const validateTasks: (() => Promise<unknown>)[] = [];
    if (deps?.bumpUsage) {
      validateTasks.push(() => deps.bumpUsage!("validate"));
    }
    if (deps?.recordMemory) {
      validateTasks.push(() =>
        deps.recordMemory!({
          street: fields.street,
          line2: fields.line2,
          city: fields.city,
          state: fields.state,
          zip: fields.zip,
          placeId: null,
          lat: null,
          lng: null,
          county: null,
          status,
        })
      );
    }
    if (validateTasks.length > 0) {
      await bestEffortAll(validateTasks, "write");
    }
    return { status: 200, body: { status, message: VALIDATE_MESSAGES[status] } };
  } catch {
    console.error("address validate error: request failed");
    return unavailableResult();
  }
}

function unavailableResult(): RouteResult {
  return {
    status: 200,
    body: { status: "UNAVAILABLE", message: VALIDATE_MESSAGES.UNAVAILABLE },
  };
}
