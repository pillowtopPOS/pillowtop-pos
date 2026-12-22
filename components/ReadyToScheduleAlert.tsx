"use client";

import { useCallback, useEffect, useMemo, useRef, useState } from "react";
import Link from "next/link";
import { usePathname } from "next/navigation";
import Modal, {
  isAnyModalOpen,
  MODAL_LAYERS_CHANGED_EVENT,
  openModalCount,
} from "@/components/Modal";
import { Truck } from "lucide-react";
import { createClient } from "@/lib/supabase/client";
import {
  fetchConfirmationStoreId,
  fetchReadyToScheduleAlert,
} from "@/lib/delivery/queries";
import { createPollGuard } from "@/lib/session/pollGuard";
import {
  decideReadyAlert,
  groupReadyItems,
  isReadyAlertHiddenPath,
  readyAlertStorageKey,
  readyAlertSupport,
  readyAlertTitle,
  readReadyAlertSuppression,
  READY_TO_SCHEDULE_CHANGED_EVENT,
  READY_VISIBLE_LIMIT,
  shouldShowReadyPopup,
  waitingDaysTag,
  writeReadyAlertSuppression,
  type ReadyAlertState,
} from "@/lib/delivery/readyAlert";
import { describeError } from "@/lib/utils";

const POLL_MS = 60_000;
const SNOOZE_MS = 15 * 60_000;

// `alertOpen` = this pop-up's own Modal is mounted. While it is NOT
// open, any shared Modal (including CallAlert) counts as busy - the
// two alerts never stack; while it IS open, only layers beyond its
// own count, so the alert can still re-evaluate and auto-close.
function modalBusyUi(alertOpen: boolean): boolean {
  if (typeof document === "undefined") return false;
  return alertOpen ? openModalCount() > 1 : isAnyModalOpen();
}

function typingActiveUi(): boolean {
  if (typeof document === "undefined") return false;
  const el = document.activeElement;
  if (el instanceof HTMLElement && el.isContentEditable) return true;
  return (
    el instanceof HTMLInputElement ||
    el instanceof HTMLTextAreaElement ||
    el instanceof HTMLSelectElement
  );
}

function isBusyUi(alertOpen: boolean): boolean {
  return modalBusyUi(alertOpen) || typingActiveUi();
}

/**
 * App-level pop-up: "N orders are ready to schedule" after a receive
 * frees delivery orders. Mounted once in the root layout next to
 * CallAlert; invisible unless the m199 RPC returns items. Annoying
 * on purpose: the only actions are "Open ready to schedule" and
 * "Remind me in 15 minutes" (Escape = remind). No dismiss.
 */
export default function ReadyToScheduleAlert() {
  const pathname = usePathname();
  const [open, setOpen] = useState(false);
  const [state, setState] = useState<ReadyAlertState | null>(null);
  const userIdRef = useRef<string | null>(null);
  const sessionRef = useRef<Promise<string | null> | null>(null);
  const missingLoggedRef = useRef(false);
  // The alert's own open state, readable inside runCheck without a
  // stale closure (runCheck is created once).
  const openRef = useRef(false);
  openRef.current = open;
  // Same for the hidden-path check - keeps runCheck's identity stable
  // so effects subscribe once instead of on every navigation.
  const hiddenPathRef = useRef(false);
  const storeIdRef = useRef<string | null>(null);
  const pathnameRef = useRef<string | null>(null);

  const hiddenPath = isReadyAlertHiddenPath(pathname);
  hiddenPathRef.current = hiddenPath;
  pathnameRef.current = pathname;

  // Session user id, fetched once and shared - runCheck awaits it so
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
      // Never interrupt typing or talk over another modal (CallAlert
      // included); the next scheduled check retries once they are gone.
      // If a dialog opened on top of an already-open alert, drop the
      // alert without writing a snooze so it re-pops when the screen
      // is free again.
      if (isBusyUi(openRef.current)) {
        if (openRef.current && openModalCount() > 1) setOpen(false);
        return;
      }
      // A check started on one page can finish after navigation; the
      // path is re-verified after every await and right before the
      // pop-up is opened so it can never appear on a hidden route.
      const bailIfHidden = () => {
        if (!hiddenPathRef.current) return false;
        setOpen(false);
        return true;
      };
      try {
        userIdRef.current = await getUserId();
        // Signed out (or session not resolved yet): never call the
        // RPC - it would just log a permission error.
        if (!userIdRef.current) return;
        if (bailIfHidden()) return;
        // Active store from the session (fresh read every check, so a
        // /store-select switch is picked up without a reload); the RPC
        // falls back to home_store_id when this is null.
        const storeId = await fetchConfirmationStoreId();
        storeIdRef.current = storeId;
        if (bailIfHidden()) return;
        const s = await fetchReadyToScheduleAlert(storeId);
        if (bailIfHidden()) return;
        setState(s);
        const uid = userIdRef.current;
        const decision = decideReadyAlert(
          s,
          now,
          uid
            ? readReadyAlertSuppression(readyAlertStorageKey(uid, storeId))
            : null
        );
        if (bailIfHidden()) return;
        // A sale screen or dialog may have opened while the fetch was
        // in flight; re-verify right before opening rather than only
        // at the top of the check.
        setOpen(
          shouldShowReadyPopup({
            pathname: pathnameRef.current,
            anotherDialogOpen: modalBusyUi(openRef.current),
            typingActive: typingActiveUi(),
            decision,
          })
        );
      } catch (e) {
        // m199 not installed yet or RPC error: stay silent, one log
        // line per page load, nothing else breaks.
        if (!missingLoggedRef.current) {
          missingLoggedRef.current = true;
          console.info(`Ready alert unavailable: ${describeError(e)}`);
        }
      }
    },
    [getUserId]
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
    // A dialog opened over the alert or a blocked screen just freed
    // up — react now rather than at the next 60s poll.
    const onLayersChanged = () => {
      if (openRef.current && openModalCount() > 1) {
        setOpen(false);
        return;
      }
      if (!openRef.current && openModalCount() === 0) {
        checkGuard.tick();
      }
    };

    window.addEventListener("focus", checkGuard.tick);
    document.addEventListener("visibilitychange", onVisibility);
    window.addEventListener(READY_TO_SCHEDULE_CHANGED_EVENT, onChanged);
    window.addEventListener(MODAL_LAYERS_CHANGED_EVENT, onLayersChanged);
    return () => {
      clearInterval(interval);
      window.removeEventListener("focus", checkGuard.tick);
      document.removeEventListener("visibilitychange", onVisibility);
      window.removeEventListener(READY_TO_SCHEDULE_CHANGED_EVENT, onChanged);
      window.removeEventListener(MODAL_LAYERS_CHANGED_EVENT, onLayersChanged);
    };
  }, [runCheck, getUserId, checkGuard]);

  // Path changes re-evaluate immediately. The mount effect already
  // ran the first check, so skip this effect's initial run.
  const pathnameInitRef = useRef(true);
  useEffect(() => {
    if (pathnameInitRef.current) {
      pathnameInitRef.current = false;
      return;
    }
    checkGuard.force();
  }, [pathname, checkGuard]);

  const openListRef = useRef<HTMLAnchorElement>(null);
  const dialogRef = useRef<HTMLDivElement>(null);

  // When the pop-up opens, focus lands on "Open ready to schedule"
  // and Tab cycles inside the dialog (the shared Modal handles
  // Escape and the layer stack but does not trap focus itself).
  useEffect(() => {
    if (!open) return;
    openListRef.current?.focus();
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

  // The only suppression path: snooze 15 minutes and remember which
  // order ids were showing. A new ready order pops through anyway.
  // Both buttons land here - "Open" snoozes too so the alert does
  // not instantly re-pop over the My Work page it just sent you to.
  function remind() {
    const uid = userIdRef.current;
    if (uid) {
      writeReadyAlertSuppression(
        readyAlertStorageKey(uid, storeIdRef.current),
        {
          until: Date.now() + SNOOZE_MS,
          ids: (state?.items ?? []).map((i) => i.journey_id),
        }
      );
    }
    setOpen(false);
  }

  if (!open || !state?.items?.length) return null;

  const items = state.items;
  const visible = items.slice(0, READY_VISIBLE_LIMIT);
  const groups = groupReadyItems(visible);
  const count = state.count ?? items.length;
  const overflow = Math.max(count - visible.length, 0);

  return (
    <Modal onClose={remind} closeOnBackdrop={false}>
      <div
        ref={dialogRef}
        role="dialog"
        aria-modal="true"
        aria-labelledby="ready-alert-title"
        aria-describedby="ready-alert-support"
        data-testid="ready-to-schedule-alert"
        className="w-full max-w-sm rounded-xl border border-slate-200 bg-white p-6 shadow-lg"
      >
        <div className="flex justify-center" aria-hidden="true">
          <span className="flex h-12 w-12 items-center justify-center rounded-full bg-blue-50">
            <Truck className="h-5 w-5 text-blue-600" />
          </span>
        </div>
        <h2
          id="ready-alert-title"
          className="mt-4 text-center text-lg font-semibold text-slate-900"
        >
          {readyAlertTitle(count)}
        </h2>
        <p
          id="ready-alert-support"
          className="mt-2 text-center text-sm text-slate-600"
        >
          {readyAlertSupport(state.store_name)}
        </p>
        <div className="mt-4 text-left">
          {groups.map((g) => (
            <div key={g.key} className="mt-2 first:mt-0">
              {g.poNumber && (
                <p className="text-xs font-medium uppercase tracking-wide text-slate-400">
                  From {g.poNumber}
                </p>
              )}
              <ul className="mt-1 space-y-1">
                {g.items.map((it) => {
                  const tag = waitingDaysTag(it.waiting_days);
                  return (
                    <li
                      key={it.journey_id}
                      className="flex items-center justify-between gap-2 text-sm"
                    >
                      <span className="truncate text-slate-800">
                        {it.customer_name ?? "Customer"}
                        {it.journey_number ? (
                          <span className="ml-1 text-slate-400">
                            {it.journey_number}
                          </span>
                        ) : null}
                      </span>
                      {tag && (
                        <span className="shrink-0 rounded-full bg-amber-100 px-2 py-0.5 text-xs font-medium text-amber-800">
                          {tag}
                        </span>
                      )}
                    </li>
                  );
                })}
              </ul>
            </div>
          ))}
          {overflow > 0 && (
            <p className="mt-2 text-center text-xs text-slate-400">
              and {overflow} more
            </p>
          )}
        </div>
        <div className="mt-5 flex flex-col gap-2">
          <Link
            ref={openListRef}
            href="/my-work"
            onClick={remind}
            aria-label="Open ready to schedule orders in My Work"
            className="flex min-h-[44px] items-center justify-center rounded-md bg-brand-600 px-3 py-2 text-center text-sm font-medium text-white hover:bg-brand-700 focus:outline-none focus:ring-2 focus:ring-brand-500 focus:ring-offset-2"
          >
            Open ready to schedule
          </Link>
          <button
            type="button"
            onClick={remind}
            aria-label="Remind me in 15 minutes"
            className="flex min-h-[44px] items-center justify-center rounded-md border border-slate-300 bg-white px-3 py-2 text-sm font-medium text-slate-700 hover:bg-slate-50 focus:outline-none focus:ring-2 focus:ring-slate-400 focus:ring-offset-2"
          >
            Remind me in 15 minutes
          </button>
        </div>
        <p className="mt-4 text-center text-xs text-slate-400">
          Call the customer to schedule their delivery. This pops back
          up until the orders are scheduled.
        </p>
      </div>
    </Modal>
  );
}
