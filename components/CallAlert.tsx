"use client";

import { useCallback, useEffect, useMemo, useRef, useState } from "react";
import Link from "next/link";
import { usePathname } from "next/navigation";
import Modal, { isAnyModalOpen, openModalCount } from "@/components/Modal";
import { Phone } from "lucide-react";
import { createClient } from "@/lib/supabase/client";
import {
  fetchConfirmationStoreId,
  fetchDeliveryCallAlert,
  fetchDeliveryCutoffContext,
  fetchDeliveryLastCallTime,
} from "@/lib/delivery/queries";
import { confirmationDayLabel } from "@/lib/delivery/calls";
import { createPollGuard } from "@/lib/session/pollGuard";
import {
  cutoffMinutes,
  zonedNow,
  zonedTimeToUtcMs,
} from "@/lib/delivery/availability";
import {
  alertStorageKey,
  callAlertCopy,
  decideCallAlert,
  readCallAlertSuppression,
  shouldReuseCachedContext,
  writeCallAlertSuppression,
  type CallAlertState,
  type CallAlertSuppression,
} from "@/lib/delivery/alert";
import { CONFIRMATION_CALLS_CHANGED_EVENT } from "@/lib/delivery/useConfirmationCallCount";
import { describeError } from "@/lib/utils";

const HIDE_PATHS = ["/", "/login", "/logout", "/store-select"];
const POLL_MS = 60_000;
const SNOOZE_MS = 15 * 60_000;
const LAST_CALL_TTL_MS = 5 * 60_000;

// `alertOpen` = this pop-up's own Modal is mounted. While it is NOT
// open, any shared Modal counts as busy; while it IS open, only
// layers beyond its own count, so the alert can still re-evaluate
// and auto-close.
function isBusyUi(alertOpen: boolean): boolean {
  if (typeof document === "undefined") return false;
  const modalBusy = alertOpen ? openModalCount() > 1 : isAnyModalOpen();
  if (modalBusy) return true;
  const el = document.activeElement;
  if (el instanceof HTMLElement && el.isContentEditable) return true;
  return (
    el instanceof HTMLInputElement ||
    el instanceof HTMLTextAreaElement ||
    el instanceof HTMLSelectElement
  );
}

/**
 * App-level pop-up: "customers need confirmation calls" once the
 * route is closed and calls remain. Mounted once in the root layout;
 * invisible unless the m139 RPC says show. Never navigates on its
 * own and never touches the page underneath.
 */
export default function CallAlert() {
  const pathname = usePathname();
  const [open, setOpen] = useState(false);
  const [state, setState] = useState<CallAlertState | null>(null);
  // True when the pop-up is showing because the daily last-call
  // checkpoint overrode an older suppression ("second call" text).
  const [reminder, setReminder] = useState(false);
  const userIdRef = useRef<string | null>(null);
  const sessionRef = useRef<Promise<string | null> | null>(null);
  const missingLoggedRef = useRef(false);
  // Company timezone + last-call time with a short TTL, so a sign-in
  // or a settings change is picked up without a page reload. Results
  // without a timezone (signed out, unresolved employee) are never
  // cached; a valid result with last_call_time null (feature off) is.
  const lastCallRef = useRef<{
    at: number;
    storeId: string | null;
    value: { timezone: string | null; last_call_time: string | null };
  } | null>(null);
  const getLastCallContext = useCallback(async (storeId: string | null) => {
    const cached = lastCallRef.current;
    if (
      cached &&
      cached.storeId === storeId &&
      shouldReuseCachedContext(
        cached.at,
        Date.now(),
        LAST_CALL_TTL_MS,
        cached.value.timezone != null
      )
    ) {
      return cached.value;
    }
    const [ctx, lc] = await Promise.all([
      fetchDeliveryCutoffContext().catch(() => null),
      fetchDeliveryLastCallTime().catch(() => null),
    ]);
    const value = {
      timezone: ctx?.timezone ?? null,
      last_call_time: lc?.last_call_time ?? null,
    };
    lastCallRef.current =
      value.timezone !== null ? { at: Date.now(), storeId, value } : null;
    return value;
  }, []);
  // The alert's own open state, readable inside runCheck without a
  // stale closure (runCheck is created once).
  const openRef = useRef(false);
  openRef.current = open;
  // Same for the hidden-path check — keeps runCheck's identity stable
  // so effects subscribe once instead of on every navigation.
  const hiddenPathRef = useRef(false);

  const hiddenPath =
    pathname == null ||
    HIDE_PATHS.includes(pathname) ||
    pathname.endsWith("/print") ||
    pathname === "/delivery/calls" ||
    pathname.startsWith("/delivery/calls/");
  hiddenPathRef.current = hiddenPath;

  // Resolved store for the current check, readable by suppress()
  // without a stale closure.
  const storeIdRef = useRef<string | null>(null);

  const suppressionFor = useCallback(
    (date: string, storeId: string | null): CallAlertSuppression | null => {
      const uid = userIdRef.current;
      if (!uid) return null;
      return readCallAlertSuppression(alertStorageKey(uid, date, storeId));
    },
    []
  );

  const persistSuppression = useCallback(
    (
      date: string,
      storeId: string | null,
      value: CallAlertSuppression
    ) => {
      const uid = userIdRef.current;
      if (uid)
        writeCallAlertSuppression(alertStorageKey(uid, date, storeId), value);
    },
    []
  );

  // Session user id, fetched once and shared — runCheck awaits it so
  // suppression is never read without the user it belongs to. A null
  // result (signed out, session still loading) is NOT cached: the ref
  // resets so the next check retries the lookup.
  const getUserId = useCallback(() => {
    if (!sessionRef.current) {
      sessionRef.current = createClient()
        .auth.getSession()
        .then(({ data: { session } }) => {
          const id = session?.user?.id ?? null;
          if (id === null) sessionRef.current = null;
          return id;
        });
    }
    return sessionRef.current;
  }, []);

  // Timing lives in the shared poll guard (hidden-tab pause, 20s min
  // gap) — runCheck itself always performs the check when invoked.
  const runCheck = useCallback(
    async () => {
      const now = Date.now();
      if (hiddenPathRef.current) {
        setOpen(false);
        return;
      }
      // Never interrupt typing or talk over another modal; the next
      // scheduled check retries once they are gone.
      if (isBusyUi(openRef.current)) return;
      // A check started on one page can finish after navigation; the
      // path is re-verified after every await and right before the
      // pop-up is opened so it can never appear on a hidden route.
      const bailIfHidden = () => {
        if (!hiddenPathRef.current) return false;
        setOpen(false);
        setReminder(false);
        return true;
      };
      try {
        userIdRef.current = await getUserId();
        // Signed out (or session not resolved yet): never call the
        // RPC — it would just log a permission error.
        if (!userIdRef.current) return;
        if (bailIfHidden()) return;
        // Active store from the session (fresh read every check, so a
        // /store-select switch is picked up without a reload); the RPC
        // falls back to home_store_id when this is null.
        const storeId = await fetchConfirmationStoreId();
        storeIdRef.current = storeId;
        if (bailIfHidden()) return;
        const s = await fetchDeliveryCallAlert(storeId);
        if (bailIfHidden()) return;
        setState(s);
        // Today's last-call moment in the company timezone, when the
        // m140 setting exists. Evaluated fresh on every check so a tab
        // left open across the checkpoint still fires once.
        const lc = await getLastCallContext(storeId);
        if (bailIfHidden()) return;
        let lastCallAt: number | null = null;
        if (lc?.last_call_time && lc.timezone) {
          const z = zonedNow(new Date(now), lc.timezone);
          const mins = cutoffMinutes(lc.last_call_time);
          if (z && mins !== null) {
            lastCallAt = zonedTimeToUtcMs(z.dateIso, mins, lc.timezone);
          }
        }
        const decision =
          s.date && s.eligible
            ? decideCallAlert(
                s,
                now,
                suppressionFor(s.date, storeId),
                lastCallAt
              )
            : "hidden";
        if (bailIfHidden()) return;
        setReminder(decision === "reminder");
        setOpen(decision !== "hidden");
      } catch (e) {
        // m139 not installed yet or RPC error: stay silent, one log
        // line per page load, nothing else breaks.
        if (!missingLoggedRef.current) {
          missingLoggedRef.current = true;
          console.info(`Call alert unavailable: ${describeError(e)}`);
        }
      }
    },
    [suppressionFor, getUserId, getLastCallContext]
  );

  // One shared guard: interval/focus/visibility triggers are skipped
  // while the tab is hidden and at most one check runs per 20s; the
  // CHANGED event and route/mount checks bypass the gap (force).
  const runCheckRef = useRef(runCheck);
  runCheckRef.current = runCheck;
  const checkGuard = useMemo(
    () => createPollGuard(() => runCheckRef.current()),
    []
  );

  useEffect(() => {
    void getUserId();
    checkGuard.force();

    const onVisibility = () => {
      if (document.visibilityState === "visible") checkGuard.onVisible();
    };
    const interval = setInterval(checkGuard.tick, POLL_MS);
    const onChanged = () => checkGuard.force();

    window.addEventListener("focus", checkGuard.tick);
    document.addEventListener("visibilitychange", onVisibility);
    window.addEventListener(CONFIRMATION_CALLS_CHANGED_EVENT, onChanged);
    return () => {
      clearInterval(interval);
      window.removeEventListener("focus", checkGuard.tick);
      document.removeEventListener("visibilitychange", onVisibility);
      window.removeEventListener(CONFIRMATION_CALLS_CHANGED_EVENT, onChanged);
    };
  }, [runCheck, getUserId, getLastCallContext, checkGuard]);

  // Path changes re-evaluate immediately (e.g. navigating away from
  // /delivery/calls or onto a hidden route). The mount effect already
  // ran the first check, so skip this effect's initial run.
  const pathnameInitRef = useRef(true);
  useEffect(() => {
    if (pathnameInitRef.current) {
      pathnameInitRef.current = false;
      return;
    }
    checkGuard.force();
  }, [pathname, checkGuard]);

  const openCallRef = useRef<HTMLAnchorElement>(null);
  const dialogRef = useRef<HTMLDivElement>(null);

  // When the pop-up opens, focus lands on "Open call list" and Tab
  // cycles inside the dialog (the shared Modal handles Escape and
  // the layer stack but does not trap focus itself).
  useEffect(() => {
    if (!open) return;
    openCallRef.current?.focus();
    const el = dialogRef.current;
    if (!el) return;
    function onKeyDown(e: KeyboardEvent) {
      if (e.key !== "Tab" || !el) return;
      const items = Array.from(
        el.querySelectorAll<HTMLElement>(
          'a[href], button:not([disabled])'
        )
      );
      if (items.length === 0) return;
      const first = items[0];
      const last = items[items.length - 1];
      const active = document.activeElement;
      if (e.shiftKey) {
        if (active === first || !el.contains(active)) {
          last.focus();
          e.preventDefault();
        }
      } else if (active === last || !el.contains(active)) {
        first.focus();
        e.preventDefault();
      }
    }
    document.addEventListener("keydown", onKeyDown);
    return () => document.removeEventListener("keydown", onKeyDown);
  }, [open]);

  function suppress(kind: CallAlertSuppression["kind"], until?: number) {
    if (!state?.date) return;
    persistSuppression(state.date, storeIdRef.current, {
      kind,
      count: state.store_open,
      until,
      createdAt: Date.now(),
    });
    setOpen(false);
  }

  if (!open || !state?.date) return null;

  const team = state.store_open;
  const dayLabel = confirmationDayLabel(state.date);
  const copy = callAlertCopy(team, reminder, state.store_name);

  return (
    <Modal onClose={() => suppress("dismissed")} closeOnBackdrop={false}>
      <div
        ref={dialogRef}
        role="dialog"
        aria-modal="true"
        aria-labelledby="call-alert-title"
        aria-describedby="call-alert-support"
        data-testid="call-alert"
        className="w-full max-w-sm rounded-xl border border-slate-200 bg-white p-6 shadow-lg"
      >
        <div className="flex justify-center" aria-hidden="true">
          <span className="flex h-12 w-12 items-center justify-center rounded-full bg-blue-50">
            <Phone className="h-5 w-5 text-blue-600" />
          </span>
        </div>
        <h2
          id="call-alert-title"
          className="mt-4 text-center text-lg font-semibold text-slate-900"
        >
          {copy.title}
        </h2>
        <p
          id="call-alert-support"
          className="mt-2 text-center text-sm text-slate-600"
        >
          {copy.support}
        </p>
        <p className="mt-1 text-center text-xs text-slate-400">
          For {dayLabel}
        </p>
        <div className="mt-5 flex flex-col gap-2">
          <Link
            ref={openCallRef}
            href="/delivery/calls"
            onClick={() => suppress("dismissed")}
            className="flex min-h-[44px] items-center justify-center rounded-md bg-brand-600 px-3 py-2 text-center text-sm font-medium text-white hover:bg-brand-700 focus:outline-none focus:ring-2 focus:ring-brand-500 focus:ring-offset-2"
          >
            Open call list
          </Link>
          <button
            type="button"
            onClick={() => suppress("snoozed", Date.now() + SNOOZE_MS)}
            className="flex min-h-[44px] items-center justify-center rounded-md border border-slate-300 bg-white px-3 py-2 text-sm font-medium text-slate-700 hover:bg-slate-50 focus:outline-none focus:ring-2 focus:ring-slate-400 focus:ring-offset-2"
          >
            Remind me in 15 minutes
          </button>
          <button
            type="button"
            onClick={() => suppress("dismissed")}
            className="flex min-h-[44px] items-center justify-center rounded-md px-3 py-2 text-sm font-medium text-slate-500 hover:bg-slate-50 hover:text-slate-700 focus:outline-none focus:ring-2 focus:ring-slate-400 focus:ring-offset-2"
          >
            Dismiss for now
          </button>
        </div>
        <p className="mt-4 text-center text-xs text-slate-400">
          {copy.reassurance}
        </p>
      </div>
    </Modal>
  );
}
