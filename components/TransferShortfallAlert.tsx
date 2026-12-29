"use client";

import { useCallback, useEffect, useMemo, useRef, useState } from "react";
import { usePathname } from "next/navigation";
import Modal, {
  isAnyModalOpen,
  MODAL_LAYERS_CHANGED_EVENT,
  openModalCount,
} from "@/components/Modal";
import { PackageSearch } from "lucide-react";
import { createClient } from "@/lib/supabase/client";
import { fetchConfirmationStoreId } from "@/lib/delivery/queries";
import {
  fetchOriginShortfallAlert,
  resolveTransferShortfall,
} from "@/lib/transfers/queries";
import { createPollGuard } from "@/lib/session/pollGuard";
import {
  decideShortfallAlert,
  isShortfallAlertHiddenPath,
  readShortfallAlertSuppression,
  shouldShowShortfallPopup,
  shortfallAlertStorageKey,
  shortfallAlertSupport,
  shortfallAlertTitle,
  shortfallCanWriteOff,
  SHORTFALL_ALERT_CHANGED_EVENT,
  SHORTFALL_VISIBLE_LIMIT,
  writeShortfallAlertSuppression,
  type ShortfallAlertItem,
  type ShortfallAlertState,
} from "@/lib/transfers/shortfallAlert";
import { describeError } from "@/lib/utils";

const POLL_MS = 60_000;
const SNOOZE_MS = 15 * 60_000;

// `alertOpen` = this pop-up's own Modal is mounted. While it is NOT
// open, any shared Modal (including the other alerts) counts as busy —
// the alerts never stack; while it IS open, only layers beyond its own
// count, so the alert can still re-evaluate and auto-close.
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
 * App-level pop-up: "N items came back for check" after a short
 * receive returns stock to the origin on hold (m217). Mounted once in
 * the root layout next to ReadyToScheduleAlert; invisible unless the
 * get_origin_shortfall_alert RPC returns items. Per item: "Found"
 * releases the hold, "Not found" writes it off with a required
 * reason. Snooze 15 minutes = the only dismiss; a NEW shortfall pops
 * through a snooze.
 */
export default function TransferShortfallAlert() {
  const pathname = usePathname();
  const [open, setOpen] = useState(false);
  const [state, setState] = useState<ShortfallAlertState | null>(null);
  const [resolvingId, setResolvingId] = useState<string | null>(null);
  const [writeOffId, setWriteOffId] = useState<string | null>(null);
  const [writeOffReason, setWriteOffReason] = useState("");
  const [resolveError, setResolveError] = useState<string | null>(null);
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

  const hiddenPath = isShortfallAlertHiddenPath(pathname);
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
      // Never interrupt typing or talk over another modal; the next
      // scheduled check retries once they are gone. If a dialog opened
      // on top of an already-open alert, drop the alert without writing
      // a snooze so it re-pops when the screen is free again.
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
        const storeId = await fetchConfirmationStoreId();
        storeIdRef.current = storeId;
        if (bailIfHidden()) return;
        const s = await fetchOriginShortfallAlert(storeId);
        if (bailIfHidden()) return;
        setState(s);
        const uid = userIdRef.current;
        const decision = decideShortfallAlert(
          s,
          now,
          uid
            ? readShortfallAlertSuppression(
                shortfallAlertStorageKey(uid, storeId)
              )
            : null
        );
        if (bailIfHidden()) return;
        // A sale screen or dialog may have opened while the fetch was
        // in flight; re-verify right before opening rather than only
        // at the top of the check.
        setOpen(
          shouldShowShortfallPopup({
            pathname: pathnameRef.current,
            anotherDialogOpen: modalBusyUi(openRef.current),
            typingActive: typingActiveUi(),
            decision,
          })
        );
      } catch (e) {
        // m217 not installed yet or RPC error: stay silent, one log
        // line per page load, nothing else breaks.
        if (!missingLoggedRef.current) {
          missingLoggedRef.current = true;
          console.info(`Shortfall alert unavailable: ${describeError(e)}`);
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
    window.addEventListener(SHORTFALL_ALERT_CHANGED_EVENT, onChanged);
    window.addEventListener(MODAL_LAYERS_CHANGED_EVENT, onLayersChanged);
    return () => {
      clearInterval(interval);
      window.removeEventListener("focus", checkGuard.tick);
      document.removeEventListener("visibilitychange", onVisibility);
      window.removeEventListener(SHORTFALL_ALERT_CHANGED_EVENT, onChanged);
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

  const firstActionRef = useRef<HTMLButtonElement>(null);
  const dialogRef = useRef<HTMLDivElement>(null);

  // When the pop-up opens, focus lands on the first "Found" button and
  // Tab cycles inside the dialog.
  useEffect(() => {
    if (!open) return;
    firstActionRef.current?.focus();
    const el = dialogRef.current;
    if (!el) return;
    function onKeyDown(e: KeyboardEvent) {
      if (e.key !== "Tab" || !el) return;
      const items = Array.from(
        el.querySelectorAll<HTMLElement>(
          'a[href], button:not([disabled]), input:not([disabled])'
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
  // shortfall ids were showing. A new shortfall pops through anyway.
  function remind() {
    const uid = userIdRef.current;
    if (uid) {
      writeShortfallAlertSuppression(
        shortfallAlertStorageKey(uid, storeIdRef.current),
        {
          until: Date.now() + SNOOZE_MS,
          ids: (state?.items ?? []).map((i) => i.shortfall_id),
        }
      );
    }
    setWriteOffId(null);
    setWriteOffReason("");
    setResolveError(null);
    setOpen(false);
  }

  // Optimistic remove on success — the row is resolved server-side so
  // the next poll drops it too.
  function removeItem(id: string) {
    setState((s) => {
      if (!s) return s;
      const items = (s.items ?? []).filter((i) => i.shortfall_id !== id);
      return { ...s, items, count: items.length };
    });
    if ((state?.items?.length ?? 0) <= 1) setOpen(false);
  }

  async function resolve(item: ShortfallAlertItem, outcome: "found" | "not_found") {
    setResolvingId(item.shortfall_id);
    setResolveError(null);
    try {
      await resolveTransferShortfall(
        item.shortfall_id,
        outcome,
        outcome === "not_found" ? writeOffReason : undefined
      );
      removeItem(item.shortfall_id);
      setWriteOffId(null);
      setWriteOffReason("");
      window.dispatchEvent(new Event(SHORTFALL_ALERT_CHANGED_EVENT));
    } catch (e: any) {
      setResolveError(e?.message ?? "Could not resolve the shortfall");
    } finally {
      setResolvingId(null);
    }
  }

  if (!open || !state?.items?.length) return null;

  const items = state.items;
  const visible = items.slice(0, SHORTFALL_VISIBLE_LIMIT);
  const count = state.count ?? items.length;
  const overflow = Math.max(count - visible.length, 0);

  return (
    <Modal onClose={remind} closeOnBackdrop={false}>
      <div
        ref={dialogRef}
        role="dialog"
        aria-modal="true"
        aria-labelledby="shortfall-alert-title"
        aria-describedby="shortfall-alert-support"
        data-testid="transfer-shortfall-alert"
        className="w-full max-w-sm rounded-xl border border-slate-200 bg-white p-6 shadow-lg"
      >
        <div className="flex justify-center" aria-hidden="true">
          <span className="flex h-12 w-12 items-center justify-center rounded-full bg-amber-50">
            <PackageSearch className="h-5 w-5 text-amber-600" />
          </span>
        </div>
        <h2
          id="shortfall-alert-title"
          className="mt-4 text-center text-lg font-semibold text-slate-900"
        >
          {shortfallAlertTitle(count)}
        </h2>
        <p
          id="shortfall-alert-support"
          className="mt-2 text-center text-sm text-slate-600"
        >
          {shortfallAlertSupport(state.store_name)}
        </p>
        {resolveError && (
          <p
            role="alert"
            className="mt-3 rounded-md border border-red-200 bg-red-50 px-3 py-2 text-sm text-red-700"
          >
            {resolveError}
          </p>
        )}
        <ul className="mt-4 space-y-2 text-left">
          {visible.map((it, idx) => (
            <li
              key={it.shortfall_id}
              className="rounded-md border border-slate-200 p-3"
            >
              <div className="flex items-start justify-between gap-2 text-sm">
                <span
                  className="line-clamp-2 min-w-0 flex-1 text-slate-800"
                  title={it.item_name ?? "Item"}
                >
                  {it.item_name ?? "Item"}
                </span>
                <span className="shrink-0 text-slate-400">
                  ×{it.quantity}
                </span>
                {it.reference_code && (
                  <span className="shrink-0 rounded-full bg-slate-100 px-2 py-0.5 text-xs text-slate-600">
                    {it.reference_code}
                  </span>
                )}
              </div>
              {it.destination_name && (
                <p className="mt-0.5 text-xs text-slate-500">
                  From {it.destination_name}
                </p>
              )}
              {writeOffId === it.shortfall_id ? (
                <div className="mt-2 space-y-2">
                  <input
                    type="text"
                    value={writeOffReason}
                    onChange={(e) => setWriteOffReason(e.target.value)}
                    placeholder="Reason (required)"
                    aria-label="Write-off reason"
                    className="w-full rounded-md border border-slate-300 px-2 py-1.5 text-sm"
                  />
                  <div className="flex gap-2">
                    <button
                      type="button"
                      disabled={
                        resolvingId === it.shortfall_id ||
                        writeOffReason.trim() === ""
                      }
                      onClick={() => resolve(it, "not_found")}
                      className="flex-1 rounded-md bg-red-600 px-2 py-1.5 text-xs font-medium text-white hover:bg-red-700 disabled:opacity-50"
                    >
                      Write it off
                    </button>
                    <button
                      type="button"
                      disabled={resolvingId === it.shortfall_id}
                      onClick={() => {
                        setWriteOffId(null);
                        setWriteOffReason("");
                        setResolveError(null);
                      }}
                      className="flex-1 rounded-md border border-slate-300 bg-white px-2 py-1.5 text-xs font-medium text-slate-700 hover:bg-slate-50 disabled:opacity-50"
                    >
                      Back
                    </button>
                  </div>
                </div>
              ) : (
                <div className="mt-2 flex items-center gap-2">
                  <button
                    type="button"
                    ref={idx === 0 ? firstActionRef : undefined}
                    disabled={resolvingId === it.shortfall_id}
                    onClick={() => resolve(it, "found")}
                    className="flex-1 rounded-md bg-emerald-600 px-2 py-1.5 text-xs font-medium text-white hover:bg-emerald-700 disabled:opacity-50"
                  >
                    Found
                  </button>
                  {shortfallCanWriteOff(state) ? (
                    <button
                      type="button"
                      disabled={resolvingId === it.shortfall_id}
                      onClick={() => {
                        setWriteOffId(it.shortfall_id);
                        setWriteOffReason("");
                        setResolveError(null);
                      }}
                      className="flex-1 rounded-md border border-slate-300 bg-white px-2 py-1.5 text-xs font-medium text-slate-700 hover:bg-slate-50 disabled:opacity-50"
                    >
                      Not found
                    </button>
                  ) : (
                    <span className="flex-1 text-center text-xs text-slate-400">
                      Ask a manager to write this off
                    </span>
                  )}
                </div>
              )}
            </li>
          ))}
        </ul>
        {overflow > 0 && (
          <p className="mt-2 text-center text-xs text-slate-400">
            and {overflow} more
          </p>
        )}
        <div className="mt-5">
          <button
            type="button"
            onClick={remind}
            aria-label="Remind me in 15 minutes"
            className="flex min-h-[44px] w-full items-center justify-center rounded-md border border-slate-300 bg-white px-3 py-2 text-sm font-medium text-slate-700 hover:bg-slate-50 focus:outline-none focus:ring-2 focus:ring-slate-400 focus:ring-offset-2"
          >
            Remind me in 15 minutes
          </button>
        </div>
        <p className="mt-4 text-center text-xs text-slate-400">
          Found returns it to sellable stock. Not found writes it off —
          a reason is required.
        </p>
      </div>
    </Modal>
  );
}
