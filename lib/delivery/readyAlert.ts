// ============================================================
// Pure decision logic + suppression storage for the "orders are
// ready to schedule" pop-up (m199). No React, no Supabase - unit
// tested by scripts/test_ready_alert.ts.
//
// Deliberately different from the CallAlert count rule: suppression
// stores the snooze expiry AND the item ids seen at snooze time. A
// ready order not in the stored ids always pops immediately, even
// mid-snooze.
// ============================================================

export const READY_TO_SCHEDULE_CHANGED_EVENT = "ready-to-schedule-changed";

export type ReadyAlertItem = {
  journey_id: string;
  journey_number: string | null;
  customer_name: string | null;
  ready_since: string | null;
  waiting_days: number | null;
  po_number: string | null;
};

export type ReadyAlertState = {
  eligible: boolean;
  store_id?: string | null;
  store_name?: string | null;
  count?: number;
  items?: ReadyAlertItem[];
};

// One suppression per user+store: `until` is the epoch ms the snooze
// ends; `ids` are the journey ids visible when the snooze was set.
export type ReadyAlertSuppression = {
  until: number;
  ids: string[];
};

/**
 * Show / hidden for the ready-to-schedule pop-up. Shows when the
 * snooze has passed OR any current item id is missing from the
 * stored ids (a brand new ready order always pops, mid-snooze).
 * No permanent dismiss and no count high-water rule.
 */
export function decideReadyAlert(
  state: ReadyAlertState | null | undefined,
  now: number,
  suppression: ReadyAlertSuppression | null | undefined
): "show" | "hidden" {
  if (!state?.eligible || (state.count ?? 0) <= 0) return "hidden";
  const ids = (state.items ?? []).map((i) => i.journey_id);
  if (ids.length === 0) return "hidden";
  const s = suppression ?? null;
  if (!s) return "show";
  if (ids.some((id) => !s.ids.includes(id))) return "show";
  if (now >= s.until) return "show";
  return "hidden";
}

// Routes where the pop-up never renders at all: auth screens,
// store-select, print views, the confirmation-call list (its own
// workflow) and — S2c — the whole new-order wizard, where a sale is
// in progress from the first item onward.
export const READY_ALERT_HIDDEN_PATHS: readonly string[] = [
  "/",
  "/login",
  "/logout",
  "/store-select",
  "/journeys/new",
];

export function isReadyAlertHiddenPath(
  pathname: string | null | undefined
): boolean {
  if (pathname == null) return true;
  if ((READY_ALERT_HIDDEN_PATHS as readonly string[]).includes(pathname)) {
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
export function shouldShowReadyPopup(opts: {
  pathname: string | null;
  anotherDialogOpen: boolean;
  typingActive: boolean;
  decision: "show" | "hidden";
}): boolean {
  if (isReadyAlertHiddenPath(opts.pathname)) return false;
  if (opts.anotherDialogOpen || opts.typingActive) return false;
  return opts.decision === "show";
}

export function readyAlertTitle(count: number): string {
  const c = Math.max(count, 0);
  return c === 1
    ? "1 order is ready to schedule"
    : `${c} orders are ready to schedule`;
}

export function readyAlertSupport(storeName?: string | null): string {
  return storeName ? `From ${storeName}.` : "From your store.";
}

// ------------------------------------------------------------
// Display grouping. When the server can name the purchase order the
// group renders under "From PO-...". po_number is always null today
// (no reliable journey -> PO join), so items group by the minute of
// ready_since - orders freed by the same receive share a timestamp -
// and render with no header.
// ------------------------------------------------------------

export type ReadyItemGroup = {
  key: string;
  poNumber: string | null;
  items: ReadyAlertItem[];
};

function readyMinute(readySince: string | null): string {
  if (!readySince) return "unknown";
  const ms = Date.parse(readySince);
  if (Number.isNaN(ms)) return "unknown";
  return new Date(Math.floor(ms / 60_000) * 60_000).toISOString();
}

export function groupReadyItems(items: ReadyAlertItem[]): ReadyItemGroup[] {
  const groups: ReadyItemGroup[] = [];
  const byKey = new Map<string, ReadyItemGroup>();
  for (const item of items) {
    const key = item.po_number
      ? `po:${item.po_number}`
      : `min:${readyMinute(item.ready_since)}`;
    let g = byKey.get(key);
    if (!g) {
      g = { key, poNumber: item.po_number, items: [] };
      byKey.set(key, g);
      groups.push(g);
    }
    g.items.push(item);
  }
  return groups;
}

// "Waiting N days" tag is amber from 2 days up; under 2 shows
// nothing (the item just became ready).
export function waitingDaysTag(days: number | null): string | null {
  if (days === null || days < 2) return null;
  return `Waiting ${days} days`;
}

export const READY_VISIBLE_LIMIT = 5;

export function readyAlertStorageKey(
  userId: string,
  storeId: string | null
): string {
  return `ready-alert:${userId}:${storeId ?? "none"}`;
}

// localStorage is the durable copy; a module-level Map keeps
// suppression working when storage is unavailable or throws.
const memoryStore = new Map<string, ReadyAlertSuppression>();

export function readReadyAlertSuppression(
  key: string
): ReadyAlertSuppression | null {
  try {
    const raw = window.localStorage.getItem(key);
    if (raw) {
      const parsed = JSON.parse(raw) as ReadyAlertSuppression;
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

export function writeReadyAlertSuppression(
  key: string,
  value: ReadyAlertSuppression
): void {
  memoryStore.set(key, value);
  try {
    window.localStorage.setItem(key, JSON.stringify(value));
  } catch {
    // storage unavailable - the memory copy still applies
  }
}
