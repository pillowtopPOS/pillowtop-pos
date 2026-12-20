"use client";

import { useCallback, useEffect, useRef, useState } from "react";
import { useRouter } from "next/navigation";
import Modal from "@/components/Modal";
import DeliveryBookingModal from "@/components/delivery/DeliveryBookingModal";
import DeliveryContactPanel from "@/components/delivery/DeliveryContactPanel";
import ConfirmationCallModal from "@/components/delivery/ConfirmationCallModal";
import {
  CONFIRMATION_STATUS_META,
  CONFIRMATION_TONE_TEXT,
  confirmationWindowText,
  type ConfirmationCallStatus,
} from "@/lib/delivery/calls";
import {
  cancelDeliveryStop,
  fetchDeliveryConfirmationList,
  fetchDeliveryLogConfirmationCalls,
  fetchJourneyDelivery,
  type ConfirmationCallListItem,
  type JourneyDelivery,
  type JourneyDeliveryEvent,
} from "@/lib/delivery/queries";
import { confirmedStamp } from "@/lib/delivery/availability";
import { CONFIRMATION_CALLS_CHANGED_EVENT } from "@/lib/delivery/useConfirmationCallCount";
import { timeStrToMinutes, windowLabel } from "@/lib/delivery/windows";
import { deliveryRailMode } from "@/lib/journeys/fulfillmentGroups";
import type { JourneyWithDetails } from "@/lib/journeys/queries";
import { effectiveShipTo, formatShipToLine } from "@/lib/customers/shipTo";

const WEEKDAYS = ["Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat"];
const MONTHS = [
  "Jan", "Feb", "Mar", "Apr", "May", "Jun",
  "Jul", "Aug", "Sep", "Oct", "Nov", "Dec",
];

function parseDay(iso: string): Date {
  return iso.includes("T") ? new Date(iso) : new Date(`${iso}T00:00:00`);
}
function dayLabel(iso: string): string {
  const d = parseDay(iso);
  return `${WEEKDAYS[d.getDay()]} ${MONTHS[d.getMonth()]} ${d.getDate()}`;
}
function shortStamp(iso: string): string {
  return parseDay(iso).toLocaleDateString(undefined, {
    month: "short",
    day: "numeric",
  });
}
function actorLabel(name: string | null): string {
  return name ?? "System";
}

// One plain-English line per stop-history row.
function historyLine(e: JourneyDeliveryEvent): string {
  const who = `by ${actorLabel(e.actor_name)}, ${shortStamp(e.created_at)}`;
  const overrideNote =
    (e.action === "BOOKED" || e.action === "RESCHEDULED") &&
    e.override &&
    e.reason
      ? `. Inside cutoff: ${e.reason}`
      : "";
  switch (e.action) {
    case "BOOKED":
      return (
        (e.to_date
          ? `Booked for ${dayLabel(e.to_date)} ${who}`
          : `Booked ${who}`) + overrideNote
      );
    case "RESCHEDULED":
      return (
        `Moved from ${e.from_date ? dayLabel(e.from_date) : "?"} to ${
          e.to_date ? dayLabel(e.to_date) : "?"
        } ${who}` + overrideNote
      );
    case "CANCELLED":
      if (!e.actor_name && e.reason === "Order is no longer scheduled") {
        return "Released by the system: order is no longer scheduled";
      }
      return `Cancelled${e.reason ? `: ${e.reason}` : ""}`;
    case "COMPLETED":
      return "Completed";
    default:
      return "Updated";
  }
}

export default function JourneyDelivery({
  journey,
  onChanged,
  openBookingSignal = false,
  deliveryUnitsTotal = 0,
  deliveryUnitsOut = 0,
  deliveredOn = null,
}: {
  journey: JourneyWithDetails;
  onChanged: () => void | Promise<void>;
  // True when the board URL carried ?book=1 (My Work handoff). Opens the
  // picker once, then clears the param so a refresh doesn't reopen it.
  openBookingSignal?: boolean;
  // Delivery-effective group unit counts from the fulfillment summary.
  // Once every unit is out the card shows "Delivered <date>" and offers
  // no booking, reschedule, cancel or call actions.
  deliveryUnitsTotal?: number;
  deliveryUnitsOut?: number;
  deliveredOn?: string | null;
}) {
  const router = useRouter();
  const [delivery, setDelivery] = useState<JourneyDelivery | null>(null);
  const [loading, setLoading] = useState(true);
  const [error, setError] = useState<string | null>(null);
  const [booking, setBooking] = useState<"book" | "reschedule" | null>(null);
  const [cancelling, setCancelling] = useState(false);
  const [cancelReason, setCancelReason] = useState("");
  const [cancelBusy, setCancelBusy] = useState(false);
  const [notice, setNotice] = useState<string | null>(null);
  const noticeTimer = useRef<ReturnType<typeof setTimeout> | null>(null);
  // Confirmation-call state for the active stop (window + status
  // line). Only fetched for users with delivery.log_confirmation_calls.
  const [canLogCalls, setCanLogCalls] = useState(false);
  const [confRow, setConfRow] = useState<ConfirmationCallListItem | null>(null);
  const [confDayMode, setConfDayMode] = useState("window");
  const [logCallOpen, setLogCallOpen] = useState(false);

  const isDelivery = journey.fulfillment_type === "delivery";
  const show =
    isDelivery &&
    !journey.cancelled_at &&
    (journey.current_state === "Ready to Schedule" ||
      journey.current_state === "Scheduled");
  // A fully handed-over delivery group ends the card's button lifecycle;
  // only a static "Delivered" line remains.
  const deliveryDone =
    deliveryUnitsTotal > 0 && deliveryUnitsOut >= deliveryUnitsTotal;

  const refresh = useCallback(async () => {
    try {
      const d = await fetchJourneyDelivery(journey.id);
      setDelivery(d);
    } catch {
      // Keep any previously loaded data on screen; a cold-load failure
      // leaves delivery null and the section shows its retry state.
    }
  }, [journey.id]);

  useEffect(() => {
    if (!show) {
      setDelivery(null);
      return;
    }
    setLoading(true);
    refresh().finally(() => setLoading(false));
  }, [show, refresh, journey.current_state]);

  // Permission probe for the confirmation lines — once per panel.
  useEffect(() => {
    if (!show) return;
    let alive = true;
    fetchDeliveryLogConfirmationCalls()
      .then((ok) => {
        if (alive) setCanLogCalls(ok);
      })
      .catch(() => {});
    return () => {
      alive = false;
    };
  }, [show]);

  const activeStopId = delivery?.active_stop?.id ?? null;
  const activeStopDate = delivery?.active_stop?.delivery_date ?? null;

  // Window + confirmation state come from the same RPC the call list
  // uses, scoped to the stop's own date. Refetches when a call is
  // logged elsewhere (shared window event) or the stop changes.
  useEffect(() => {
    if (!show || !activeStopId || !activeStopDate || !canLogCalls) {
      setConfRow(null);
      return;
    }
    let alive = true;
    const loadConf = () => {
      fetchDeliveryConfirmationList(activeStopDate, "all")
        .then((list) => {
          if (!alive) return;
          setConfDayMode(list.day_mode);
          setConfRow(
            list.items.find((i) => i.stop_id === activeStopId) ?? null
          );
        })
        .catch(() => {});
    };
    loadConf();
    window.addEventListener(CONFIRMATION_CALLS_CHANGED_EVENT, loadConf);
    return () => {
      alive = false;
      window.removeEventListener(
        CONFIRMATION_CALLS_CHANGED_EVENT,
        loadConf
      );
    };
  }, [show, activeStopId, activeStopDate, canLogCalls]);

  function flashNotice(text: string) {
    setNotice(text);
    if (noticeTimer.current) clearTimeout(noticeTimer.current);
    noticeTimer.current = setTimeout(() => setNotice(null), 5000);
  }

  async function handleBookingDone() {
    flashNotice(
      booking === "reschedule"
        ? "Delivery rescheduled."
        : "Delivery booked."
    );
    try {
      await refresh();
      await onChanged();
    } catch {
      flashNotice(
        "Delivery booked, but the page didn't refresh. Reload to see it."
      );
    }
  }

  async function submitCancel() {
    const stop = delivery?.active_stop;
    if (!stop || !cancelReason.trim() || cancelBusy) return;
    setCancelBusy(true);
    setError(null);
    try {
      await cancelDeliveryStop(stop.id, cancelReason.trim());
      setCancelling(false);
      setCancelReason("");
      flashNotice("Delivery cancelled. The order is back in Needs scheduling.");
      await refresh();
      await onChanged();
    } catch (e: any) {
      setError(e?.message ?? "Couldn't cancel the delivery. Please try again.");
    } finally {
      setCancelBusy(false);
    }
  }

  // My Work handoff: ?book=1 opens the picker once, then the param is
  // stripped so closing/reopening the panel doesn't relaunch it.
  const signalHandled = useRef(false);
  useEffect(() => {
    // Re-arm whenever the param is absent so a later ?book=1 (even for
    // the same mounted panel) opens the picker again.
    if (!openBookingSignal) {
      signalHandled.current = false;
      return;
    }
    if (signalHandled.current || !show || loading) {
      return;
    }
    signalHandled.current = true;
    const canBook =
      !deliveryDone &&
      (journey.current_state === "Ready to Schedule" ||
        (journey.current_state === "Scheduled" && !delivery?.active_stop));
    if (canBook) setBooking("book");
    router.replace(`/board?journey=${journey.id}`);
  }, [openBookingSignal, show, loading, journey, delivery, deliveryDone, router]);

  if (!show) return null;

  const stop = delivery?.active_stop ?? null;
  const latest = delivery?.history?.[0] ?? null;
  const railMode = deliveryRailMode({
    currentState: journey.current_state,
    deliveryUnitsTotal,
    deliveryUnitsOut,
    hasBookedStop: !!stop,
  });
  const confStamp = confirmedStamp(confRow?.last_call?.occurred_at);
  // Status line: Confirmed and the window-changed notice keep their
  // wording; every other logged outcome shows its real label plus the
  // last-call time in the call list's tone. "Not confirmed yet" is
  // reserved for no call logged at all.
  const confStatus = confRow?.status as ConfirmationCallStatus | null;
  const confMeta = confStatus
    ? CONFIRMATION_STATUS_META[confStatus]
    : undefined;
  const confLineText =
    confStatus === "confirmed"
      ? `Confirmed${confStamp ? ` ${confStamp}` : ""}`
      : confStatus === "confirmed_window_changed"
        ? "Window changed since confirmed"
        : !confStatus || confStatus === "not_called"
          ? "Not confirmed yet"
          : `${confMeta?.label ?? confRow?.status ?? ""}${
              confStamp ? ` ${confStamp}` : ""
            }`;
  const confLineClass =
    confStatus === "confirmed_window_changed"
      ? "text-amber-700"
      : confStatus === "confirmed"
        ? "text-emerald-700"
        : !confStatus || confStatus === "not_called"
          ? "text-slate-500"
          : CONFIRMATION_TONE_TEXT[confMeta?.tone ?? "grey"];
  const releasedBySystem =
    latest !== null &&
    latest.action === "CANCELLED" &&
    latest.actor_name === null &&
    latest.reason === "Order is no longer scheduled";
  const customerName = journey.customer
    ? `${journey.customer.first_name} ${journey.customer.last_name}`
    : "Customer";
  const deliveryAddress = formatShipToLine(
    effectiveShipTo(journey, journey.customer)
  );

  return (
    <div className="mt-3 border-t border-slate-100 pt-3" data-testid="journey-delivery">
      {railMode === "delivered" ? (
        <>
          {/* The delivery group is fully out: a static line only — no
              booking, reschedule, cancel or call buttons. */}
          <p
            className="text-sm font-semibold text-slate-900"
            data-testid="delivery-done"
          >
            Delivered{deliveredOn ? `: ${dayLabel(deliveredOn)}` : ""}
          </p>
          <div className="mt-3">
            <DeliveryContactPanel
              journeyId={journey.id}
              customerName={customerName}
              customerPhone={journey.customer?.phone ?? null}
              journeyNumber={journey.journey_number ?? null}
              showLogButton={false}
            />
          </div>
        </>
      ) : !delivery ? (
        loading ? (
          <p className="text-xs text-slate-400">Loading delivery…</p>
        ) : (
          <div data-testid="delivery-load-error">
            <p className="text-xs text-slate-600">
              We couldn't load the delivery details. Try again.
            </p>
            <button
              type="button"
              data-testid="delivery-retry"
              onClick={() => {
                setLoading(true);
                refresh().finally(() => setLoading(false));
              }}
              className="mt-2 rounded-md border border-slate-300 bg-white px-3 py-1.5 text-xs font-medium text-slate-700 hover:bg-slate-50"
            >
              Retry
            </button>
          </div>
        )
      ) : (
        <>
          {railMode === "stop" && stop && (
            <div data-testid="delivery-active-stop">
              <p className="text-sm font-semibold text-slate-900">
                Delivery: {dayLabel(stop.delivery_date)}
              </p>
              <p className="mt-0.5 text-xs text-slate-500">
                Booked by {stop.booked_by_name ?? "System"},{" "}
                {shortStamp(stop.booked_at)}
                {stop.inside_cutoff && " · Inside cutoff"}
              </p>
              {stop.inside_cutoff && stop.override_reason && (
                <p className="mt-0.5 text-xs text-amber-700">
                  Reason: {stop.override_reason}
                </p>
              )}
              {canLogCalls && confRow && (
                <>
                  {confDayMode !== "day_only" &&
                    confRow.window_start &&
                    confRow.window_end && (
                      <p
                        className="mt-0.5 text-xs text-slate-600"
                        data-testid="delivery-window-line"
                      >
                        Window{" "}
                        {windowLabel(
                          timeStrToMinutes(confRow.window_start),
                          timeStrToMinutes(confRow.window_end)
                        )}
                      </p>
                    )}
                  <p
                    className={`mt-0.5 text-xs ${confLineClass}`}
                    data-testid="delivery-confirmation-line"
                  >
                    {confLineText}
                  </p>
                </>
              )}
              {canLogCalls && stop && (
                <button
                  type="button"
                  data-testid="delivery-log-call-open"
                  onClick={() => setLogCallOpen(true)}
                  className="mt-2 w-full rounded-md border border-slate-300 bg-white px-3 py-1.5 text-sm font-medium text-slate-700 hover:bg-slate-50"
                >
                  Log confirmation call
                </button>
              )}
              <div className="mt-2 flex gap-2">
                <button
                  type="button"
                  data-testid="delivery-reschedule-open"
                  onClick={() => setBooking("reschedule")}
                  className="flex-1 rounded-md border border-slate-300 bg-white px-3 py-1.5 text-sm font-medium text-slate-700 hover:bg-slate-50"
                >
                  Reschedule
                </button>
                <button
                  type="button"
                  data-testid="delivery-cancel-open"
                  onClick={() => {
                    setCancelReason("");
                    setError(null);
                    setCancelling(true);
                  }}
                  className="flex-1 rounded-md border border-slate-300 bg-white px-3 py-1.5 text-sm font-medium text-red-700 hover:bg-red-50"
                >
                  Cancel delivery
                </button>
              </div>
            </div>
          )}

          {railMode === "unbooked" && (
            <div data-testid="delivery-no-stop">
              <p className="text-sm font-semibold text-slate-900">
                Not on the calendar
              </p>
              <button
                type="button"
                data-testid="book-delivery-open"
                onClick={() => setBooking("book")}
                className="mt-2 w-full rounded-md bg-brand-600 px-3 py-2 text-sm font-medium text-white hover:bg-brand-700"
              >
                Book delivery
              </button>
            </div>
          )}

          {railMode === "book" && (
            <button
              type="button"
              data-testid="book-delivery-open"
              onClick={() => setBooking("book")}
              className="w-full rounded-md bg-brand-600 px-3 py-2 text-sm font-medium text-white hover:bg-brand-700"
            >
              Book delivery
            </button>
          )}

          {/* Call log: Ready to Schedule gets the Log a call button;
              Scheduled shows history only until the confirmation slice. */}
          <div className="mt-3">
            <DeliveryContactPanel
              journeyId={journey.id}
              customerName={customerName}
              customerPhone={journey.customer?.phone ?? null}
              journeyNumber={journey.journey_number ?? null}
              showLogButton={railMode === "book"}
            />
          </div>

          {releasedBySystem && (
            <p
              className="mt-2 rounded-md bg-amber-50 px-3 py-2 text-xs text-amber-800"
              data-testid="delivery-release-notice"
            >
              This order's delivery day was released because the order
              changed. Book a new day.
            </p>
          )}

          {error && !cancelling && (
            <p className="mt-2 text-xs text-red-600" data-testid="delivery-error">
              {error}
            </p>
          )}
          {notice && (
            <p
              className="mt-2 rounded-md bg-emerald-50 px-3 py-2 text-xs text-emerald-800"
              data-testid="delivery-notice"
            >
              {notice}
            </p>
          )}

          {delivery && delivery.history.length > 0 && (
            <div className="mt-3" data-testid="delivery-history">
              <p className="text-xs font-semibold uppercase tracking-wide text-slate-400">
                Delivery history
              </p>
              <ul className="mt-1 space-y-1">
                {delivery.history.slice(0, 8).map((h, i) => (
                  <li key={i} className="text-xs text-slate-600">
                    {historyLine(h)}
                  </li>
                ))}
              </ul>
            </div>
          )}
        </>
      )}

      {booking && (
        <DeliveryBookingModal
          journeyId={journey.id}
          customerName={customerName}
          customerPhone={journey.customer?.phone ?? null}
          journeyNumber={journey.journey_number ?? null}
          deliveryAddress={deliveryAddress || null}
          mode={booking}
          stopId={stop?.id}
          currentDate={stop?.delivery_date}
          onClose={() => setBooking(null)}
          onDone={handleBookingDone}
        />
      )}

      {logCallOpen && stop && activeStopDate && (
        <ConfirmationCallModal
          journeyId={journey.id}
          stopId={stop.id}
          customerName={customerName}
          customerPhone={journey.customer?.phone ?? null}
          windowText={
            confRow
              ? confirmationWindowText(
                  confDayMode,
                  confRow.window_start,
                  confRow.window_end,
                  activeStopDate
                )
              : dayLabel(activeStopDate)
          }
          onClose={() => setLogCallOpen(false)}
          onSaved={async (msg) => {
            setLogCallOpen(false);
            // The shared event refetches the status line above and
            // every badge (My Work, sidebar pill, pop-up).
            window.dispatchEvent(new Event(CONFIRMATION_CALLS_CHANGED_EVENT));
            flashNotice(msg ?? "Confirmation call logged.");
            // Refresh the journey so the activity feed shows the new
            // interaction. A reload failure must not break the flow.
            try {
              await onChanged();
            } catch {
              // Keep the notice; the timeline catches up on reopen.
            }
          }}
          onPickNewDay={async () => {
            // Call already saved; refresh badges/status line, then
            // hand off to the reschedule window like the call list.
            window.dispatchEvent(new Event(CONFIRMATION_CALLS_CHANGED_EVENT));
            setLogCallOpen(false);
            // onChanged cannot unmount this component (the workspace
            // is keyed by journey.id), so awaiting it here cannot lose
            // the reschedule window opened next.
            try {
              await onChanged();
            } catch {
              // Still open the reschedule window below.
            }
            setBooking("reschedule");
          }}
        />
      )}

      {cancelling && (
        <Modal onClose={() => setCancelling(false)} saving={cancelBusy}>
          <div
            className="w-full max-w-sm rounded-lg border border-slate-200 bg-white p-5 shadow-lg"
            data-testid="delivery-cancel-modal"
          >
            <h2 className="text-lg font-semibold text-slate-900">
              Cancel delivery
            </h2>
            <p className="mt-1 text-sm text-slate-600">
              {customerName}
              {journey.journey_number ? ` · ${journey.journey_number}` : ""}
              {stop ? ` · ${dayLabel(stop.delivery_date)}` : ""}
            </p>
            <label
              htmlFor="delivery-cancel-reason"
              className="mt-3 block text-sm font-medium text-slate-700"
            >
              Reason for cancelling
            </label>
            <textarea
              id="delivery-cancel-reason"
              data-testid="delivery-cancel-reason"
              value={cancelReason}
              onChange={(e) => setCancelReason(e.target.value)}
              rows={3}
              className="mt-1 w-full rounded-md border border-slate-300 px-3 py-2 text-sm focus:border-brand-500 focus:outline-none focus:ring-1 focus:ring-brand-500"
              placeholder="Why is this delivery being cancelled?"
            />
            {error && (
              <p className="mt-2 text-sm text-red-600">{error}</p>
            )}
            <div className="mt-4 flex gap-2">
              <button
                type="button"
                data-testid="delivery-cancel-dismiss"
                onClick={() => setCancelling(false)}
                disabled={cancelBusy}
                className="flex-1 rounded-md border border-slate-300 bg-white px-3 py-2 text-sm font-medium text-slate-700 hover:bg-slate-50 disabled:opacity-50"
              >
                Keep delivery
              </button>
              <button
                type="button"
                data-testid="delivery-cancel-confirm"
                onClick={submitCancel}
                disabled={!cancelReason.trim() || cancelBusy}
                className="flex-1 rounded-md bg-red-600 px-3 py-2 text-sm font-medium text-white hover:bg-red-700 disabled:opacity-50"
              >
                {cancelBusy ? "Cancelling…" : "Cancel delivery"}
              </button>
            </div>
          </div>
        </Modal>
      )}
    </div>
  );
}
