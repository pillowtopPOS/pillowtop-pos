// ============================================================
// Pure decision logic + suppression storage for the "stock came
// back for check" pop-up (m217). No React, no Supabase - unit
// tested by scripts/test_shortfall_alert.ts.
//
// Same suppression model as readyAlert: the snooze stores the
// expiry AND the shortfall ids seen at snooze time, so a brand new
// shortfall always pops immediately, even mid-snooze.
// ============================================================

export const SHORTFALL_ALERT_CHANGED_EVENT = "transfer-shortfall-changed";

export type ShortfallAlertItem = {
  shortfall_id: string;
  item_name: string | null;
  quantity: number;
  reference_code: string | null;
  destination_name: string | null;
  created_at: string | null;
};

export type ShortfallAlertState = {
  eligible: boolean;
  store_id?: string | null;
  store_name?: string | null;
  count?: number;
  items?: ShortfallAlertItem[];
  /**
   * Server-computed write-off gate (same rule as adjust_inventory_position):
   * owner/admin, or manager when the company allows manager adjustments.
   * 'found' is always allowed — this only controls the Not found action.
   */
  can_write_off?: boolean;
};

// One suppression per user+store: `until` is the epoch ms the snooze
// ends; `ids` are the shortfall ids visible when the snooze was set.
export type ShortfallAlertSuppression = {
  until: number;
  ids: string[];
};

/**
 * Show / hidden for the needs-check pop-up. Shows when the snooze has
 * passed OR any current shortfall id is missing from the stored ids
 * (a brand new shortfall always pops, mid-snooze). No permanent
 * dismiss — resolving the shortfall is the only way it leaves.
 */
export function decideShortfallAlert(
  state: ShortfallAlertState | null | undefined,
  now: number,
  suppression: ShortfallAlertSuppression | null | undefined
): "show" | "hidden" {
  if (!state?.eligible || (state.count ?? 0) <= 0) return "hidden";
  const ids = (state.items ?? []).map((i) => i.shortfall_id);
  if (ids.length === 0) return "hidden";
  const s = suppression ?? null;
  if (!s) return "show";
  if (ids.some((id) => !s.ids.includes(id))) return "show";
  if (now >= s.until) return "show";
  return "hidden";
}

// Routes where the pop-up never renders at all — same exclusions as
// the ready-to-schedule alert: auth screens, store-select, print
// views, the confirmation-call list, and the new-order wizard.
export const SHORTFALL_ALERT_HIDDEN_PATHS: readonly string[] = [
  "/",
  "/login",
  "/logout",
  "/store-select",
  "/journeys/new",
];

export function isShortfallAlertHiddenPath(
  pathname: string | null | undefined
): boolean {
  if (pathname == null) return true;
  if ((SHORTFALL_ALERT_HIDDEN_PATHS as readonly string[]).includes(pathname)) {
    return true;
  }
  if (pathname.startsWith("/journeys/new")) return true;
  if (pathname.endsWith("/print")) return true;
  if (pathname === "/delivery/calls" || pathname.startsWith("/delivery/calls/")) {
    return true;
  }
  return false;
}

/**
 * Whether a check that decided "show" may actually open the pop-up
 * right now. A hidden route, another open dialog or an active text
 * field all defer it — the snooze record is untouched, so the next
 * scheduled check re-pops the alert instead of restarting it.
 */
export function shouldShowShortfallPopup(opts: {
  pathname: string | null;
  anotherDialogOpen: boolean;
  typingActive: boolean;
  decision: "show" | "hidden";
}): boolean {
  if (isShortfallAlertHiddenPath(opts.pathname)) return false;
  if (opts.anotherDialogOpen || opts.typingActive) return false;
  return opts.decision === "show";
}

export function shortfallAlertTitle(count: number): string {
  const c = Math.max(count, 0);
  return c === 1
    ? "1 item came back for check"
    : `${c} items came back for check`;
}

export function shortfallAlertSupport(storeName?: string | null): string {
  return storeName ? `Check the stock at ${storeName}.` : "Check the stock.";
}

/** Whether the alert may offer the Not found (write-off) action. */
export function shortfallCanWriteOff(
  state: ShortfallAlertState | null | undefined
): boolean {
  return state?.can_write_off === true;
}

export const SHORTFALL_VISIBLE_LIMIT = 5;

export function shortfallAlertStorageKey(
  userId: string,
  storeId: string | null
): string {
  return `shortfall-alert:${userId}:${storeId ?? "none"}`;
}

// localStorage is the durable copy; a module-level Map keeps
// suppression working when storage is unavailable or throws.
const memoryStore = new Map<string, ShortfallAlertSuppression>();

export function readShortfallAlertSuppression(
  key: string
): ShortfallAlertSuppression | null {
  try {
    const raw = window.localStorage.getItem(key);
    if (raw) {
      const parsed = JSON.parse(raw) as ShortfallAlertSuppression;
      if (
        parsed &&
        typeof parsed === "object" &&
        typeof parsed.until === "number" &&
        Array.isArray(parsed.ids)
      ) {
        return parsed;
      }
    }
  } catch {
    // storage unavailable or corrupt value - fall through to memory
  }
  return memoryStore.get(key) ?? null;
}

export function writeShortfallAlertSuppression(
  key: string,
  value: ShortfallAlertSuppression
): void {
  memoryStore.set(key, value);
  try {
    window.localStorage.setItem(key, JSON.stringify(value));
  } catch {
    // storage unavailable - the memory copy still applies
  }
}
