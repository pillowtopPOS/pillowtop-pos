// Server-side helpers for the Google address finder routes.
//
// The Google key is server only. It is read from GOOGLE_MAPS_SERVER_KEY,
// sent to Google in the X-Goog-Api-Key header, and must never appear in a
// URL, a response body, a log line or the browser.
//
// Every function here degrades quietly: a missing key or any Google
// failure returns a response that tells the client to behave exactly
// like manual entry. Google error bodies are never forwarded.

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

type RouteResult = { status: number; body: Record<string, unknown> };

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

export async function autocompleteAddress(
  userId: string,
  input: string,
  sessionToken: string | null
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
      }),
    });
    if (!res.ok) {
      console.error(`address autocomplete failed: google status ${res.status}`);
      return { status: 200, body: { available: false } };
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
    return { status: 200, body: { available: true, suggestions } };
  } catch {
    console.error("address autocomplete error: request failed");
    return { status: 200, body: { available: false } };
  }
}

function componentText(components: any[], type: string, preferShort = false): string {
  const c = components.find((x) => Array.isArray(x?.types) && x.types.includes(type));
  if (!c) return "";
  if (preferShort) return c.shortText ?? c.longText ?? "";
  return c.longText ?? c.shortText ?? "";
}

export async function addressDetails(
  userId: string,
  placeId: string,
  sessionToken: string | null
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
  fields: { street: string; line2: string; city: string; state: string; zip: string }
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
