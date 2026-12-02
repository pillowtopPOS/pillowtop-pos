"use client";

import { useEffect, useId, useMemo, useState } from "react";
import { Pin, PinOff, Flag, Plus, MessageSquarePlus, CalendarPlus } from "lucide-react";
import {
  fetchJourneyInteractions,
  fetchCustomerContacts,
  createCustomerContact,
  recordJourneyInteraction,
  markInteractionEnteredInError,
  setInteractionImportance,
  scheduleInteractionFollowUp,
  quickTopicsForState,
  INTERACTION_TYPE_OPTIONS,
  INTERACTION_TYPE_LABELS,
  TOPIC_OPTIONS,
  TOPIC_LABELS,
  OUTCOME_OPTIONS,
  OUTCOME_LABELS,
  WAITING_ON_OPTIONS,
  WAITING_ON_LABELS,
  CUSTOMER_REQUEST_CATEGORIES,
  CALL_ATTEMPT_OUTCOMES,
  type CustomerContact,
  type JourneyInteraction,
  type InteractionType,
  type InteractionTopic,
  type InteractionOutcome,
  type WaitingOn,
} from "@/lib/journeys/interactions";
import { localTodayISO } from "@/lib/dates";
import { createClient } from "@/lib/supabase/client";
import { logDeliveryContact } from "@/lib/delivery/contacts";
import {
  activityEventAuthor,
  activityEventDetail,
  activityEventTitle,
  activityShortDate,
  transferStageLines,
  unitActivitySentence,
  interactionBadgeLabel,
  interactionSummaryText,
  orderTaxEventLabel,
} from "@/lib/journeys/activityLabels";
import {
  fetchOrderTaxEvents,
  fetchTaxProvider,
  type TaxProvider,
} from "@/lib/journeys/tax";
import {
  FOLLOW_UP_METHOD_LABELS,
  FOLLOW_UP_TYPE_LABELS,
  voidPaymentRefund,
} from "@/lib/journeys/queries";
import { refundableCentsOnPayment } from "@/lib/journeys/paid";
import { fetchJourneyCompletedActions } from "@/lib/journeys/exchange";
import type { ExchangeActionRead } from "@/lib/journeys/exchange";
import type { PendingReturnAction } from "@/lib/journeys/returns";
import type { RefundCapsReturn } from "@/lib/journeys/refundCaps";
import Modal from "@/components/Modal";
import RecordRefundModal from "@/components/RecordRefundModal";
import type {
  Employee,
  FollowUp,
  JourneyEvent,
  JourneyWithDetails,
} from "@/lib/journeys/queries";

// ============================================================
// Feed model: one chronological list merging system/domain events,
// employee-entered interactions, and follow-ups.
// ============================================================

type FeedItem =
  | { kind: "line"; at: string; text: string; actor: string }
  | { kind: "event"; at: string; event: JourneyEvent }
  | { kind: "interaction"; at: string; interaction: JourneyInteraction }
  | { kind: "follow_up"; at: string; followUp: FollowUp };

type FeedFilter =
  | "all"
  | "interactions"
  | "notes"
  | "orders"
  | "payments"
  | "fulfillment"
  | "sleep_trial"
  | "follow_ups";

const FILTERS: { value: FeedFilter; label: string }[] = [
  { value: "all", label: "All" },
  { value: "interactions", label: "Interactions" },
  { value: "notes", label: "Notes" },
  { value: "orders", label: "Orders" },
  { value: "payments", label: "Payments" },
  { value: "fulfillment", label: "Fulfillment" },
  { value: "sleep_trial", label: "Sleep Trial" },
  { value: "follow_ups", label: "Follow-Ups" },
];

function eventCategory(e: JourneyEvent): FeedFilter {
  switch (e.event_type) {
    case "deposit_received":
    case "payment_completed":
    case "payment_refunded":
      return "payments";
    case "delivery_scheduled":
    case "delivery_unscheduled":
    case "delivery_completed":
      return "fulfillment";
    case "trial_completed":
    case "sleep_trial_action_reopened":
      return "sleep_trial";
    default:
      return "orders";
  }
}

function interactionCategory(i: JourneyInteraction): FeedFilter {
  if (
    i.source_domain === "sleep_concern" ||
    i.source_domain === "sleep_trial" ||
    i.source_domain === "sleep_trial_exception" ||
    i.source_domain === "sleep_trial_protector_override"
  ) {
    return "sleep_trial";
  }
  return i.is_internal ? "notes" : "interactions";
}

// A pin is live only while important, not entered in error, and either
// permanent or unexpired (local date). Anything else behaves as unpinned.
function isActivelyPinned(i: JourneyInteraction): boolean {
  return (
    i.importance === "important" &&
    !i.entered_in_error_at &&
    (!i.pinned_until || i.pinned_until >= localTodayISO())
  );
}

// Shared pin-expiry choice — used by the feed's pin panel and the Log
// Interaction modal so the two can't drift apart. until=null means
// permanent. Past dates are blocked by min plus the caller's guard.
function PinExpiryOptions({
  until,
  onChange,
}: {
  until: string | null;
  onChange: (until: string | null) => void;
}) {
  const groupName = useId();
  const today = localTodayISO();
  return (
    <div className="flex flex-wrap items-center gap-2">
      <label className="flex items-center gap-1 text-[11px] text-slate-700">
        <input
          type="radio"
          name={groupName}
          checked={until === null}
          onChange={() => onChange(null)}
        />
        Permanently
      </label>
      <label className="flex items-center gap-1 text-[11px] text-slate-700">
        <input
          type="radio"
          name={groupName}
          checked={until !== null}
          onChange={() => onChange(today)}
        />
        Until
      </label>
      {until !== null && (
        <input
          type="date"
          value={until}
          min={today}
          onChange={(e) => onChange(e.target.value)}
          className="rounded border border-slate-300 bg-white px-1.5 py-0.5 text-[11px] text-slate-700"
        />
      )}
    </div>
  );
}

export default function JourneyActivity({
  journey,
  events,
  followUps,
  employees,
  currentEmployee,
  canModerate,
  canRecordRefund = false,
  refundLockedCents = null,
  onChanged,
  refreshKey = 0,
  onDirtyChange,
  stores = [],
  pendingReturnRefund,
  pendingReturnProductName,
  pendingReturnLinkReady = false,
  pendingReturnBreakdown = null,
  allowedCreditCents = 0,
  refundServerCapCents = null,
  refundCapsUnavailable = false,
  refundNothingDue = false,
}: {
  journey: JourneyWithDetails;
  stores?: { id: string; name: string }[];
  events: JourneyEvent[];
  followUps: FollowUp[];
  employees: Employee[];
  currentEmployee: Employee | null;
  // Reconcile/void stays gated here; refund buttons gate on
  // canRecordRefund (payments.record_refund, 162).
  canModerate: boolean;
  canRecordRefund?: boolean;
  // Locked refund amount for callers without
  // payments.adjust_refund_amount; null means free entry.
  refundLockedCents?: number | null;
  onChanged: () => void;
  refreshKey?: number;
  onDirtyChange?: (state: { dirty: boolean; saving: boolean }) => void;
  // A committed return still waiting on its refund: once the original is
  // received the payment-row refund links to it (p_action_id) or the
  // return never completes. Before that the row refunds only the free
  // credit (allowedCreditCents) and stays disabled when that is zero.
  pendingReturnRefund?: PendingReturnAction | null;
  pendingReturnProductName?: string;
  pendingReturnLinkReady?: boolean;
  // 197: the pending return's caps entry (merchandise + tax share).
  // Its total_cents is the required linked refund amount; the
  // breakdown renders the Tax row in the dialog.
  pendingReturnBreakdown?: RefundCapsReturn | null;
  // Credit due minus held return money: the server's exact amount for an
  // unlinked refund from a non-adjust caller.
  allowedCreditCents?: number;
  // Net paid minus all held action money: the server's editable ceiling
  // for an unlinked refund (adjust callers included).
  refundServerCapCents?: number | null;
  // T3b-3c: the caps read failed or is still in flight on a snapshotted
  // order. Refund entry points hide entirely - the client cannot quote
  // a correct amount and the rail already reads "Balance unavailable".
  refundCapsUnavailable?: boolean;
  // T3b-3d: nothing this caller can refund (no free credit for
  // non-adjust callers, no room under the cap for adjust callers, no
  // pending return to link). The button hides instead of opening a
  // dialog locked to $0.
  refundNothingDue?: boolean;
}) {
  const [interactions, setInteractions] = useState<JourneyInteraction[]>([]);
  const [extraLines, setExtraLines] = useState<
    { at: string; text: string; actor: string }[]
  >([]);
  const [contacts, setContacts] = useState<CustomerContact[]>([]);
  const [filter, setFilter] = useState<FeedFilter>("all");
  const [showAddUpdate, setShowAddUpdate] = useState(false);
  const [correcting, setCorrecting] = useState<JourneyInteraction | null>(null);
  const [pinTarget, setPinTarget] = useState<JourneyInteraction | null>(null);
  const [pinUntil, setPinUntil] = useState<string | null>(null);
  const [pageError, setPageError] = useState<string | null>(null);
  const [scheduleTarget, setScheduleTarget] = useState<JourneyInteraction | null>(null);
  const [scheduleDays, setScheduleDays] = useState("7");
  const [scheduleMethod, setScheduleMethod] = useState("call");
  const [scheduleNote, setScheduleNote] = useState("");
  const [scheduleKey, setScheduleKey] = useState("");
  const [scheduleSaving, setScheduleSaving] = useState(false);
  const [errorReason, setErrorReason] = useState<{
    interaction: JourneyInteraction;
    reason: string;
  } | null>(null);
  const [errorSaving, setErrorSaving] = useState(false);
  const [refundTarget, setRefundTarget] = useState<JourneyEvent | null>(null);
  const [voidTarget, setVoidTarget] = useState<JourneyEvent | null>(null);
  const [voidReason, setVoidReason] = useState("");
  const [voidSaving, setVoidSaving] = useState(false);
  const [voidError, setVoidError] = useState<string | null>(null);
  // 164: a refund event's action_id pointing at a COMPLETED action turns
  // its Void button into "Void refund and reopen" (server delegates to
  // reopen). Completed actions are discovered via their interaction/
  // event trail; callers need sleep_trial.reopen_action for that path.
  const [completedActions, setCompletedActions] = useState<
    ExchangeActionRead[]
  >([]);
  const [canReopenAction, setCanReopenAction] = useState(false);

  const customerId = journey.customer?.id ?? null;

  // Tell the parent panel when an inline form (pin, schedule
  // follow-up) holds unsaved input so the panel can guard closing.
  const inlineDirty =
    (pinTarget !== null && pinUntil !== null) ||
    (scheduleTarget !== null &&
      (scheduleNote.trim() !== "" ||
        scheduleDays !== "7" ||
        scheduleMethod !== "call"));

  useEffect(() => {
    onDirtyChange?.({ dirty: inlineDirty, saving: scheduleSaving });
  }, [inlineDirty, scheduleSaving, onDirtyChange]);

  useEffect(() => {
    fetchJourneyInteractions(journey.id).then(setInteractions);
    if (customerId) {
      fetchCustomerContacts(customerId).then(setContacts);
    }
  }, [journey.id, customerId, refreshKey]);

  useEffect(() => {
    let alive = true;
    const supabase = createClient();
    supabase
      .rpc("has_permission", { p_key: "sleep_trial.reopen_action" })
      .then(({ data }) => {
        if (alive) setCanReopenAction(!!data);
      });
    fetchJourneyCompletedActions(journey.id)
      .then((a) => {
        if (alive) setCompletedActions(a);
      })
      .catch(() => {});
    return () => {
      alive = false;
    };
  }, [journey.id, refreshKey]);

  const completedActionById = useMemo(() => {
    const m = new Map<string, ExchangeActionRead>();
    for (const a of completedActions) m.set(a.action_id, a);
    return m;
  }, [completedActions]);

  // Unit + transfer events for this journey, written in the same plain
  // language as the unit page (shared formatter, activityLabels.ts).
  useEffect(() => {
    let cancelled = false;
    const supabase = createClient();
    const locName = (id: string | null) =>
      stores.find((s) => s.id === id)?.name ?? "another location";
    const empName = (id: string | null) =>
      employees.find((e) => e.id === id)?.name ?? "System";
    (async () => {
      const lines: { at: string; text: string; actor: string }[] = [];
      // unit_events.journey_id is only stamped when the caller passes it —
      // RECEIVED/RESERVED writes leave it null. Find the journey's units
      // first, then pull their events by unit_id. Per unit: UNIT_CREATED
      // plus events from its most recent transition to RESERVED onward, so
      // a reused unit never leaks another order's history.
      const { data: ju } = await supabase.rpc("get_journey_units", {
        p_journey_id: journey.id,
      });
      const unitIds = ((ju ?? []) as any[]).map((u) => u.unit_id);
      if (unitIds.length > 0) {
        const { data: uev } = await supabase
          .from("unit_events")
          .select(
            "id, unit_id, event_type, actor_id, from_status, to_status, from_location_id, to_location_id, created_at, units!unit_id ( unit_number )"
          )
          .in("unit_id", unitIds)
          .order("created_at", { ascending: true });
        const byUnit = new Map<string, any[]>();
        for (const e of (uev ?? []) as any[]) {
          byUnit.set(e.unit_id, [...(byUnit.get(e.unit_id) ?? []), e]);
        }
        for (const evs of Array.from(byUnit.values())) {
          let start = -1;
          for (let i = evs.length - 1; i >= 0; i--) {
            if (evs[i].to_status === "RESERVED" && evs[i].from_status !== "RESERVED") {
              start = i;
              break;
            }
          }
          for (let idx = 0; idx < evs.length; idx++) {
            const e = evs[idx];
            if (e.event_type !== "UNIT_CREATED" && (start < 0 || idx < start))
              continue;
            lines.push({
              at: e.created_at,
              text: unitActivitySentence(e, {
                unitNumber: e.units?.unit_number ?? null,
                locName,
                forJourney: true,
              }),
              actor: e.actor_id ? empName(e.actor_id) : "System",
            });
          }
        }
      }
      const { data: reqs } = await supabase
        .from("transfer_requests")
        .select(
          "id, created_at, requested_by, origin_location_id, destination_location_id, transfers!transfer_id ( created_at, scheduled_date, in_transit_at, finalized_at )"
        )
        .eq("source_type", "journey_mismatch")
        .eq("source_reference_id", journey.id);
      for (const r of (reqs ?? []) as any[]) {
        lines.push(
          ...transferStageLines(
            {
              created_at: r.created_at,
              originName: locName(r.origin_location_id),
              destName: locName(r.destination_location_id),
              requestedByName: r.requested_by ? empName(r.requested_by) : null,
              transfer: Array.isArray(r.transfers)
                ? r.transfers[0]
                : r.transfers,
            },
            activityShortDate
          )
        );
      }
      // T4a: tax audit actions as feed lines, only for companies that
      // run a tax provider. The table read is best-effort (no client
      // grant yet) and returns [] until it exists.
      const taxProvider = await fetchTaxProvider().catch(
        () => "NONE" as TaxProvider
      );
      if (taxProvider !== "NONE") {
        const taxEvents = await fetchOrderTaxEvents(journey.id);
        for (const e of taxEvents) {
          lines.push({
            at: e.created_at,
            text: orderTaxEventLabel(e.action, e.detail),
            actor: e.actor_id ? empName(e.actor_id) : "System",
          });
        }
      }
      if (!cancelled) setExtraLines(lines);
    })();
    return () => {
      cancelled = true;
    };
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [journey.id, refreshKey, events.length]);

  const items = useMemo<FeedItem[]>(() => {
    const merged: FeedItem[] = [
      ...extraLines.map((l) => ({
        kind: "line" as const,
        at: l.at,
        text: l.text,
        actor: l.actor,
      })),
      ...events.map((e) => ({ kind: "event" as const, at: e.created_at, event: e })),
      ...interactions.map((i) => ({
        kind: "interaction" as const,
        at: i.occurred_at,
        interaction: i,
      })),
      ...followUps.map((f) => ({
        kind: "follow_up" as const,
        at: f.due_at,
        followUp: f,
      })),
    ];
    merged.sort((a, b) => new Date(b.at).getTime() - new Date(a.at).getTime());
    return merged;
  }, [events, interactions, followUps, extraLines]);

  const filtered = useMemo(() => {
    if (filter === "all") return items;
    return items.filter((item) => {
      if (item.kind === "line") return filter === "fulfillment" || filter === "orders";
      if (item.kind === "event") return eventCategory(item.event) === filter;
      if (item.kind === "interaction")
        return interactionCategory(item.interaction) === filter;
      return filter === "follow_ups";
    });
  }, [items, filter]);

  const pinned = useMemo(
    () => interactions.filter(isActivelyPinned),
    [interactions]
  );

  const lastCustomerContact = useMemo(
    () =>
      interactions.find(
        (i) => !i.is_internal && !i.entered_in_error_at && i.source_domain === "manual"
      ),
    [interactions]
  );

  async function refresh() {
    const [fresh, freshContacts] = await Promise.all([
      fetchJourneyInteractions(journey.id),
      customerId ? fetchCustomerContacts(customerId) : Promise.resolve([]),
    ]);
    setInteractions(fresh);
    setContacts(freshContacts);
    onChanged();
  }

  async function pinInteraction(i: JourneyInteraction, until: string | null) {
    try {
      setPageError(null);
      await setInteractionImportance(i.id, true, until);
      setPinTarget(null);
      setPinUntil(null);
      refresh();
    } catch (e: any) {
      setPageError(e.message ?? "Failed to pin");
    }
  }

  async function unpinInteraction(i: JourneyInteraction) {
    try {
      setPageError(null);
      await setInteractionImportance(i.id, false, null);
      refresh();
    } catch (e: any) {
      setPageError(e.message ?? "Failed to unpin");
    }
  }

  function openSchedule(i: JourneyInteraction) {
    setScheduleTarget(i);
    setScheduleDays("7");
    setScheduleMethod("call");
    setScheduleNote("");
    // One key per open so a double-click or retry cannot create two
    // follow-ups.
    setScheduleKey(crypto.randomUUID());
  }

  async function saveSchedule() {
    if (!scheduleTarget) return;
    const days = parseInt(scheduleDays, 10);
    if (!(days > 0)) return;
    setScheduleSaving(true);
    try {
      setPageError(null);
      await scheduleInteractionFollowUp({
        interaction_id: scheduleTarget.id,
        due_at: new Date(Date.now() + days * 86400000).toISOString(),
        method: scheduleMethod,
        notes: scheduleNote.trim() || null,
        idempotency_key: scheduleKey,
      });
      setScheduleTarget(null);
      refresh();
    } catch (e: any) {
      setPageError(e.message ?? "Failed to schedule follow-up");
    } finally {
      setScheduleSaving(false);
    }
  }

  async function submitEnteredInError() {
    if (!errorReason) return;
    setErrorSaving(true);
    try {
      setPageError(null);
      await markInteractionEnteredInError(errorReason.interaction.id, errorReason.reason);
      setErrorReason(null);
      refresh();
    } catch (e: any) {
      setPageError(e.message ?? "Failed to mark entered in error");
    } finally {
      setErrorSaving(false);
    }
  }

  async function submitVoidRefund() {
    if (!voidTarget) return;
    if (!voidReason.trim()) {
      setVoidError("A reason is required to void a refund.");
      return;
    }
    setVoidSaving(true);
    setVoidError(null);
    try {
      await voidPaymentRefund(voidTarget.id, voidReason.trim());
      setVoidTarget(null);
      refresh();
    } catch (e: any) {
      setVoidError(e.message ?? "Failed to void the refund");
    } finally {
      setVoidSaving(false);
    }
  }

  const quickTopics = quickTopicsForState(journey.current_state);

  return (
    <div className="mt-6">
      {pageError && (
        <p key="page-error" role="alert" className="mb-3 rounded-md border border-red-200 bg-red-50 px-3 py-2 text-sm text-red-700">{pageError}</p>
      )}
      <div className="mb-2 flex items-center justify-between">
        <h3 className="text-sm font-semibold text-slate-900">Journey Activity</h3>
        <button
          onClick={() => setShowAddUpdate(true)}
          className="inline-flex items-center gap-1 rounded-md bg-brand-600 px-2.5 py-1.5 text-xs font-medium text-white hover:bg-brand-700"
        >
          <Plus className="h-3 w-3" /> Add Update
        </button>
      </div>

      {lastCustomerContact && (
        <p className="mb-2 text-xs text-slate-500">
          Last customer contact:{" "}
          {new Date(lastCustomerContact.occurred_at).toLocaleDateString()} -{" "}
          {INTERACTION_TYPE_LABELS[lastCustomerContact.interaction_type] ??
            lastCustomerContact.interaction_type}
          {lastCustomerContact.topic_label
            ? ` · ${lastCustomerContact.topic_label}`
            : lastCustomerContact.topic
            ? ` · ${TOPIC_LABELS[lastCustomerContact.topic] ?? lastCustomerContact.topic}`
            : ""}
        </p>
      )}

      {pinned.length > 0 && (
        <div className="mb-3 space-y-1">
          {pinned.map((i) => (
            <div
              key={i.id}
              className="rounded-md border border-amber-300 bg-amber-50 px-3 py-2 text-xs text-amber-900"
            >
              <span className="font-semibold uppercase">Important</span> -{" "}
              {interactionSummaryText(i)}
              {i.pinned_until && (
                <span className="ml-1 font-normal">
                  (pinned until {new Date(`${i.pinned_until}T00:00:00`).toLocaleDateString()})
                </span>
              )}
            </div>
          ))}
        </div>
      )}

      <div className="mb-3 flex flex-wrap gap-1">
        {FILTERS.map((f) => (
          <button
            key={f.value}
            onClick={() => setFilter(f.value)}
            className={`rounded-full px-2.5 py-1 text-xs font-medium ${
              filter === f.value
                ? "bg-brand-600 text-white"
                : "bg-slate-100 text-slate-600 hover:bg-slate-200"
            }`}
          >
            {f.label}
          </button>
        ))}
      </div>

      <div className="space-y-2">
        {filtered.length === 0 && (
          <p className="text-sm text-slate-500">No activity yet.</p>
        )}

        {filtered.map((item) => {
          if (item.kind === "line") {
            return (
              <div key={`l-${item.at}-${item.text}`} className="px-1 py-1">
                <p className="text-sm text-slate-500">{item.text}</p>
                <p className="text-xs text-slate-400">
                  {item.actor} · {new Date(item.at).toLocaleString()}
                </p>
              </div>
            );
          }
          if (item.kind === "event") {
            const e = item.event;
            const detail = activityEventDetail(e);
            const isPayment =
              e.event_type === "deposit_received" ||
              e.event_type === "payment_completed" ||
              e.event_type === "payment_refunded";
            const refundableCents =
              (e.event_type === "deposit_received" ||
                e.event_type === "payment_completed") &&
              e.outcome === "SUCCEEDED"
                ? refundableCentsOnPayment(e, events)
                : 0;
            // 164: a refund linked to a COMPLETED action can only be
            // voided by reopening the action, which needs the reopen
            // permission rather than the plain void gate.
            const linkedCompletedAction =
              e.event_type === "payment_refunded"
                ? completedActionById.get(
                    String(
                      (e.event_data as { action_id?: unknown } | null)
                        ?.action_id ?? ""
                    )
                  ) ?? null
                : null;
            const showVoidButton =
              e.event_type === "payment_refunded" &&
              e.outcome === "SUCCEEDED" &&
              (linkedCompletedAction ? canReopenAction : canModerate);
            return (
              <div key={`e-${e.id}`} className="px-1 py-1">
                <p
                  className={`text-sm ${
                    isPayment
                      ? "font-medium text-slate-700"
                      : "text-slate-500"
                  }`}
                >
                  {activityEventTitle(e, journey.store?.name)}
                  {e.event_type === "payment_refunded" &&
                    e.outcome === "VOIDED" && (
                      <span className="ml-1.5 rounded bg-slate-100 px-1 py-0.5 align-middle text-[10px] font-semibold uppercase tracking-wide text-slate-500">
                        Voided
                      </span>
                    )}
                </p>
                {detail && <p className="text-xs text-slate-500">{detail}</p>}
                <p className="text-xs text-slate-400">
                  {activityEventAuthor(e.triggered_by, employees)} ·{" "}
                  {new Date(e.created_at).toLocaleString()}
                </p>
                {canRecordRefund &&
                  refundableCents > 0 &&
                  !refundCapsUnavailable &&
                  !refundNothingDue && (
                  <button
                    onClick={() => setRefundTarget(e)}
                    disabled={
                      pendingReturnRefund != null &&
                      !pendingReturnLinkReady &&
                      allowedCreditCents <= 0
                    }
                    title={
                      pendingReturnRefund != null &&
                      !pendingReturnLinkReady &&
                      allowedCreditCents <= 0
                        ? "The original mattress has not been received yet."
                        : undefined
                    }
                    className="mt-1 rounded border border-slate-200 bg-white px-1.5 py-0.5 text-[11px] text-slate-600 hover:bg-slate-50 disabled:cursor-not-allowed disabled:border-slate-200 disabled:bg-slate-100 disabled:text-slate-400"
                  >
                    Record refund
                  </button>
                )}
                {showVoidButton && (
                  <button
                    onClick={() => {
                      setVoidTarget(e);
                      setVoidReason("");
                      setVoidError(null);
                    }}
                    className="mt-1 rounded border border-slate-200 bg-white px-1.5 py-0.5 text-[11px] text-slate-600 hover:bg-slate-50"
                  >
                    {linkedCompletedAction
                      ? "Void refund and reopen"
                      : "Void refund"}
                  </button>
                )}
              </div>
            );
          }

          if (item.kind === "follow_up") {
            const f = item.followUp;
            const overdue = !f.completed_at && new Date(f.due_at) < new Date();
            return (
              <div
                key={`f-${f.id}`}
                className={`rounded-md border p-2 text-sm ${
                  f.completed_at
                    ? "border-slate-200 bg-slate-50 text-slate-500"
                    : overdue
                    ? "border-red-200 bg-red-50"
                    : "border-amber-200 bg-amber-50"
                }`}
              >
                <p className="font-medium">
                  {f.type === "interaction"
                    ? "Follow-up"
                    : `${FOLLOW_UP_TYPE_LABELS[f.type] ?? f.type} follow-up`}
                  {f.completed_at
                    ? " - completed"
                    : overdue
                    ? " - overdue"
                    : " - due"}
                </p>
                {f.notes && <p className="text-xs">{f.notes}</p>}
                <p className="text-xs text-slate-500">
                  Due {new Date(f.due_at).toLocaleString()}
                  {f.method
                    ? ` · ${FOLLOW_UP_METHOD_LABELS[f.method] ?? f.method}`
                    : ""}
                  {f.completed_at
                    ? ` · Completed ${new Date(f.completed_at).toLocaleString()}`
                    : ""}
                </p>
              </div>
            );
          }

          const i = item.interaction;
          const isError = !!i.entered_in_error_at;
          const isConcern = i.source_domain === "sleep_concern";
          const isSystemSourced = i.source_domain !== "manual";
          const isSleepSourced =
            i.source_domain === "sleep_trial" ||
            i.source_domain === "sleep_trial_exception" ||
            i.source_domain === "sleep_trial_protector_override";
          // The prominent customer-interaction look is reserved for
          // manually-logged, customer-facing entries. Anything from
          // another source_domain renders as a quiet line.
          const isCustomerInteraction =
            !isError &&
            !isConcern &&
            i.source_domain === "manual" &&
            !i.is_internal;
          return (
            <div
              key={`i-${i.id}`}
              className={`text-sm ${
                isError
                  ? "rounded-md border border-slate-200 bg-slate-50 p-2 opacity-60"
                  : isConcern
                  ? "rounded-md border border-teal-200 bg-teal-50 p-2"
                  : isSystemSourced
                  ? "px-1 py-1"
                  : i.is_internal
                  ? "border-l-2 border-slate-300 py-1.5 pl-3"
                  : "border-l-2 border-brand-600 py-1.5 pl-3"
              }`}
            >
              <div className="flex items-start justify-between gap-2">
                <p
                  className={`font-semibold uppercase tracking-wide ${
                    isSleepSourced
                      ? "text-[10px] text-slate-400"
                      : "text-[10px] text-slate-500"
                  }`}
                >
                  {isSleepSourced ? "Sleep Trial" : interactionBadgeLabel(i)}
                  {i.topic_label ?? i.topic ? (
                    <span className="ml-1 font-medium normal-case text-slate-400">
                      · {i.topic_label ?? TOPIC_LABELS[i.topic!] ?? i.topic}
                    </span>
                  ) : null}
                </p>
                {isActivelyPinned(i) && (
                  <Pin className="h-3.5 w-3.5 shrink-0 text-amber-600" />
                )}
              </div>

              <p
                className={`mt-0.5 ${
                  isError
                    ? "line-through"
                    : isCustomerInteraction
                    ? "font-medium text-slate-900"
                    : isSystemSourced && !isConcern
                    ? "text-slate-500"
                    : "text-slate-700"
                }`}
              >
                {interactionSummaryText(i)}
              </p>

              {i.contact_name_snapshot && (
                <p className="text-xs text-slate-500">Spoke with: {i.contact_name_snapshot}</p>
              )}
              {i.request_category && (
                <p className="text-xs text-slate-500">Request: {i.request_category}</p>
              )}
              {i.commitment_made && (
                <p className="mt-0.5 text-xs font-medium text-amber-700">
                  Promised: {i.commitment_made}
                </p>
              )}
              <div className="mt-0.5 flex flex-wrap gap-x-3 text-xs text-slate-500">
                {i.outcome && <span>Outcome: {OUTCOME_LABELS[i.outcome] ?? i.outcome}</span>}
                {i.waiting_on && i.waiting_on !== "nothing" && (
                  <span>Waiting on: {WAITING_ON_LABELS[i.waiting_on] ?? i.waiting_on}</span>
                )}
                {i.correction_parent_id && <span>Correction of earlier entry</span>}
              </div>

              <p className="mt-1 text-xs text-slate-400">
                {i.created_by?.name ?? (isSystemSourced ? "System" : "Unknown")} ·{" "}
                {new Date(i.occurred_at).toLocaleString()}
                {isError &&
                  ` · Entered in error${
                    i.entered_in_error_reason ? `: ${i.entered_in_error_reason}` : ""
                  }`}
              </p>

              {!isError && i.source_domain === "manual" && (
                <div className="mt-1.5 flex flex-wrap gap-2">
                  {isActivelyPinned(i) ? (
                    <button
                      onClick={() => unpinInteraction(i)}
                      className="inline-flex items-center gap-1 whitespace-nowrap rounded border border-slate-200 bg-white px-1.5 py-0.5 text-[11px] text-slate-600 hover:bg-slate-50"
                    >
                      <PinOff className="h-3 w-3" /> Unpin
                    </button>
                  ) : (
                    <button
                      onClick={() => {
                        setPinTarget(i);
                        setPinUntil(null);
                      }}
                      className="inline-flex items-center gap-1 whitespace-nowrap rounded border border-slate-200 bg-white px-1.5 py-0.5 text-[11px] text-slate-600 hover:bg-slate-50"
                    >
                      <Pin className="h-3 w-3" /> Pin
                    </button>
                  )}
                  <button
                    onClick={() => setCorrecting(i)}
                    className="inline-flex items-center gap-1 whitespace-nowrap rounded border border-slate-200 bg-white px-1.5 py-0.5 text-[11px] text-slate-600 hover:bg-slate-50"
                  >
                    <MessageSquarePlus className="h-3 w-3" /> Correct
                  </button>
                  <button
                    onClick={() => openSchedule(i)}
                    className="inline-flex items-center gap-1 whitespace-nowrap rounded border border-slate-200 bg-white px-1.5 py-0.5 text-[11px] text-slate-600 hover:bg-slate-50"
                  >
                    <CalendarPlus className="h-3 w-3" /> Schedule follow-up
                  </button>
                  {(canModerate || i.created_by_employee_id === currentEmployee?.id) && (
                    <button
                      onClick={() => setErrorReason({ interaction: i, reason: "" })}
                      className="inline-flex items-center gap-1 whitespace-nowrap rounded border border-slate-200 bg-white px-1.5 py-0.5 text-[11px] text-slate-600 hover:bg-slate-50"
                    >
                      <Flag className="h-3 w-3" /> Entered in error
                    </button>
                  )}
                </div>
              )}

              {pinTarget?.id === i.id && (
                <div className="mt-1.5 flex flex-wrap items-center gap-2 rounded border border-amber-200 bg-amber-50 px-2 py-1.5">
                  <PinExpiryOptions until={pinUntil} onChange={setPinUntil} />
                  <button
                    onClick={() => pinInteraction(i, pinUntil)}
                    disabled={pinUntil !== null && pinUntil < localTodayISO()}
                    className="rounded bg-amber-600 px-2 py-0.5 text-[11px] font-medium text-white hover:bg-amber-700 disabled:opacity-50"
                  >
                    Pin
                  </button>
                  <button
                    onClick={() => setPinTarget(null)}
                    className="text-[11px] text-slate-500 hover:text-slate-700"
                  >
                    Cancel
                  </button>
                </div>
              )}

              {scheduleTarget?.id === i.id && (
                <div className="mt-1.5 rounded border border-amber-200 bg-amber-50 px-2 py-1.5">
                  <div className="flex flex-wrap items-center gap-2">
                    <span className="text-[11px] text-slate-600">In</span>
                    <input
                      type="number"
                      min={1}
                      value={scheduleDays}
                      onChange={(e) => setScheduleDays(e.target.value)}
                      className="w-14 rounded border border-slate-300 bg-white px-1.5 py-0.5 text-[11px]"
                    />
                    <span className="text-[11px] text-slate-600">days via</span>
                    <select
                      value={scheduleMethod}
                      onChange={(e) => setScheduleMethod(e.target.value)}
                      className="rounded border border-slate-300 bg-white px-1.5 py-0.5 text-[11px]"
                    >
                      <option value="call">Call</option>
                      <option value="text">Text</option>
                      <option value="email">Email</option>
                      <option value="in_person">In person</option>
                    </select>
                  </div>
                  <input
                    value={scheduleNote}
                    onChange={(e) => setScheduleNote(e.target.value)}
                    placeholder="Note (optional)"
                    className="mt-1.5 w-full rounded border border-slate-300 bg-white px-1.5 py-0.5 text-[11px]"
                  />
                  <div className="mt-1.5 flex gap-2">
                    <button
                      onClick={saveSchedule}
                      disabled={scheduleSaving || !(parseInt(scheduleDays, 10) > 0)}
                      className="rounded bg-amber-600 px-2 py-0.5 text-[11px] font-medium text-white hover:bg-amber-700 disabled:opacity-50"
                    >
                      {scheduleSaving ? "Saving…" : "Save"}
                    </button>
                    <button
                      onClick={() => setScheduleTarget(null)}
                      className="text-[11px] text-slate-500 hover:text-slate-700"
                    >
                      Cancel
                    </button>
                  </div>
                </div>
              )}
            </div>
          );
        })}
      </div>

      {showAddUpdate && (
        <AddUpdateModal
          journey={journey}
          contacts={contacts}
          quickTopics={quickTopics}
          onClose={() => setShowAddUpdate(false)}
          onSaved={() => {
            setShowAddUpdate(false);
            refresh();
          }}
        />
      )}

      {correcting && (
        <CorrectionModal
          journey={journey}
          original={correcting}
          onClose={() => setCorrecting(null)}
          onSaved={() => {
            setCorrecting(null);
            refresh();
          }}
        />
      )}

      {errorReason && (
        <Modal
          onClose={() => setErrorReason(null)}
          dirty={errorReason.reason.trim() !== ""}
          saving={errorSaving}
        >
          <div className="w-full max-w-sm rounded-lg border border-slate-200 bg-white p-6 shadow-lg">
            <h2 className="mb-2 text-lg font-semibold text-slate-900">
              Mark entered in error
            </h2>
            <p className="mb-3 text-sm text-slate-600">
              The entry stays in history but is flagged and no longer treated as accurate.
            </p>
            <textarea
              value={errorReason.reason}
              onChange={(e) =>
                setErrorReason((prev) =>
                  prev ? { ...prev, reason: e.target.value } : null
                )
              }
              placeholder="Reason (optional)"
              rows={2}
              className="w-full rounded-md border border-slate-300 px-3 py-2 text-sm focus:border-brand-500 focus:outline-none focus:ring-1 focus:ring-brand-500"
            />
            <div className="mt-4 flex gap-2">
              <button
                onClick={submitEnteredInError}
                className="flex-1 rounded-md bg-red-600 px-3 py-2 text-sm font-medium text-white hover:bg-red-700"
              >
                Mark entered in error
              </button>
              <button
                onClick={() => setErrorReason(null)}
                className="flex-1 rounded-md border border-slate-300 bg-white px-3 py-2 text-sm font-medium text-slate-700 hover:bg-slate-50"
              >
                Cancel
              </button>
            </div>
          </div>
        </Modal>
      )}

      {refundTarget && (
        <RecordRefundModal
          payments={[refundTarget]}
          events={events}
          // A received return links its refund to the action (the amount
          // defaults to what the return owes, merchandise + tax share
          // from the 197 caps entry). Before the original is received
          // the refund is unlinked and can only take the free credit,
          // capped by what this payment can still refund.
          defaultAmountCents={
            pendingReturnLinkReady
              ? pendingReturnBreakdown?.total_cents ??
                pendingReturnRefund!.refund_owed_cents ??
                refundableCentsOnPayment(refundTarget, events)
              : Math.min(
                  Math.max(0, allowedCreditCents),
                  refundableCentsOnPayment(refundTarget, events)
                )
          }
          actionId={
            pendingReturnLinkReady
              ? pendingReturnRefund?.action_id
              : undefined
          }
          returnProductName={
            pendingReturnLinkReady ? pendingReturnProductName : undefined
          }
          lockedAmountCents={refundLockedCents}
          completesAction={pendingReturnLinkReady ? "RETURN" : null}
          serverCapCents={
            pendingReturnLinkReady ? null : refundServerCapCents
          }
          linkedBreakdown={
            pendingReturnLinkReady ? pendingReturnBreakdown : undefined
          }
          onClose={() => setRefundTarget(null)}
          onRecorded={refresh}
        />
      )}

      {voidTarget && (() => {
        const linkedAction = completedActionById.get(
          String(
            (voidTarget.event_data as { action_id?: unknown } | null)
              ?.action_id ?? ""
          )
        );
        return (
        <Modal
          onClose={() => setVoidTarget(null)}
          saving={voidSaving}
          dirty={voidReason.trim() !== ""}
        >
          <div className="w-full max-w-sm rounded-lg border border-slate-200 bg-white p-6 shadow-lg">
            <h2 className="mb-2 text-lg font-semibold text-slate-900">
              {linkedAction ? "Void refund and reopen" : "Void refund"}
            </h2>
            <p className="mb-3 text-sm text-slate-600">
              The refund stays in history as voided and the payment counts
              again. A reason is required.
            </p>
            {linkedAction && (
              <p className="mb-3 rounded-md border border-amber-200 bg-amber-50 px-3 py-2 text-xs text-amber-900">
                This refund completed the {linkedAction.action === "RETURN" ? "return" : "exchange"}.
                Voiding it reopens the {linkedAction.action === "RETURN" ? "return" : "exchange"} so
                the correct refund can be recorded.
              </p>
            )}
            <input
              value={voidReason}
              onChange={(e) => setVoidReason(e.target.value)}
              placeholder="Why is this refund being voided?"
              className="w-full rounded-md border border-slate-300 px-3 py-2 text-sm focus:border-brand-500 focus:outline-none focus:ring-1 focus:ring-brand-500"
            />
            {voidError && (
              <p className="mt-3 text-sm text-red-600">{voidError}</p>
            )}
            <div className="mt-4 flex gap-2">
              <button
                onClick={submitVoidRefund}
                disabled={voidSaving}
                className="flex-1 rounded-md bg-red-600 px-3 py-2 text-sm font-medium text-white hover:bg-red-700 disabled:opacity-50"
              >
                {voidSaving
                  ? "Voiding…"
                  : linkedAction
                    ? "Void and reopen"
                    : "Void refund"}
              </button>
              <button
                onClick={() => setVoidTarget(null)}
                className="flex-1 rounded-md border border-slate-300 bg-white px-3 py-2 text-sm font-medium text-slate-700 hover:bg-slate-50"
              >
                Cancel
              </button>
            </div>
          </div>
        </Modal>
        );
      })()}
    </div>
  );
}

// ============================================================
// Add Update modal (source doc §12): seconds, not minutes.
// Add Update call-attempt label -> delivery contact_outcome (m134).
// "No voicemail" logs as no_answer: the customer was not reached.
const CALL_RESULT_TO_CONTACT_OUTCOME: Record<string, string> = {
  "Spoke with customer": "spoke",
  "No answer": "no_answer",
  "Left voicemail": "voicemail",
  "No voicemail": "no_answer",
  "Wrong number": "wrong_number",
};

// Communication → topic → what happened → what happens next.
// ============================================================

function AddUpdateModal({
  journey,
  contacts,
  quickTopics,
  onClose,
  onSaved,
}: {
  journey: JourneyWithDetails;
  contacts: CustomerContact[];
  quickTopics: { label: string; topic: InteractionTopic }[];
  onClose: () => void;
  onSaved: () => void;
}) {
  // Stable per-modal-open keys so a retry after a failure cannot
  // duplicate the interaction or its follow-up.
  const [keys] = useState(() => ({
    interaction: crypto.randomUUID(),
    followUp: crypto.randomUUID(),
  }));

  const [type, setType] = useState<InteractionType | null>(null);
  const [topic, setTopic] = useState<InteractionTopic | null>(null);
  const [topicLabel, setTopicLabel] = useState<string | null>(null);
  const [showAllTopics, setShowAllTopics] = useState(false);
  const [summary, setSummary] = useState("");
  const [outcome, setOutcome] = useState<InteractionOutcome | null>(null);
  const [callResult, setCallResult] = useState<
    (typeof CALL_ATTEMPT_OUTCOMES)[number] | null
  >(null);
  const [waitingOn, setWaitingOn] = useState<WaitingOn | null>(null);
  const [contactId, setContactId] = useState<string>("");
  const [requestCategory, setRequestCategory] = useState("");
  const [commitment, setCommitment] = useState("");
  const [nextAction, setNextAction] = useState<
    "nothing" | "follow_up" | "customer_will_contact" | "waiting_inventory" | "waiting_customer" | "manager_action"
  >("nothing");
  const [followUpDays, setFollowUpDays] = useState("7");
  const [followUpMethod, setFollowUpMethod] = useState("call");
  const [pin, setPin] = useState(false);
  const [pinUntilDate, setPinUntilDate] = useState<string | null>(null);
  const [addingContact, setAddingContact] = useState(false);
  const [newContact, setNewContact] = useState({ name: "", role: "", phone: "" });
  const [localContacts, setLocalContacts] = useState(contacts);
  const [saving, setSaving] = useState(false);
  const [error, setError] = useState<string | null>(null);

  const customerId = journey.customer?.id;

  function applyCallAttempt(o: (typeof CALL_ATTEMPT_OUTCOMES)[number]) {
    if (callResult?.label === o.label) {
      setCallResult(null);
      if (outcome === o.outcome) setOutcome(null);
      if (o.summaryPrefix) {
        setSummary((s) =>
          s.startsWith(o.summaryPrefix)
            ? s.slice(o.summaryPrefix.length).trimStart()
            : s
        );
      }
      return;
    }
    setCallResult(o);
    setOutcome(o.outcome);
    setSummary((s) => {
      const prev = callResult?.summaryPrefix;
      const rest =
        prev && s.startsWith(prev) ? s.slice(prev.length).trimStart() : s;
      if (!o.summaryPrefix) return rest;
      return rest ? `${o.summaryPrefix} ${rest}` : o.summaryPrefix;
    });
  }

  function applyNextAction(v: typeof nextAction) {
    setNextAction(v);
    // "Follow-Up Needed" and the "Follow up" next action are linked:
    // moving away clears the outcome so the two can't disagree.
    if (v !== "follow_up" && outcome === "follow_up_needed") {
      setOutcome(null);
    }
    if (v === "customer_will_contact") {
      setOutcome("waiting_on_customer");
      setWaitingOn("customer");
    } else if (v === "waiting_inventory") {
      setOutcome("waiting_on_retailer");
      setWaitingOn("inventory");
    } else if (v === "waiting_customer") {
      setOutcome("waiting_on_customer");
      setWaitingOn("customer");
    } else if (v === "manager_action") {
      setOutcome("escalated");
      setWaitingOn("manager");
    } else if (v === "follow_up") {
      setOutcome("follow_up_needed");
    }
  }

  async function saveContact() {
    if (!customerId || !newContact.name.trim()) return;
    try {
      setError(null);
      const created = await createCustomerContact({
        customer_id: customerId,
        name: newContact.name,
        role_label: newContact.role || null,
        phone: newContact.phone || null,
        is_delivery_contact: /delivery/i.test(newContact.role),
      });
      setLocalContacts((c) => [...c, created]);
      setContactId(created.id);
      setAddingContact(false);
      setNewContact({ name: "", role: "", phone: "" });
    } catch (e: any) {
      setError(e.message ?? "Failed to add contact");
    }
  }

  async function save() {
    setError(null);
    if (!type || !summary.trim()) return;
    setSaving(true);
    try {
      const days = parseInt(followUpDays, 10);
      const followUp =
        nextAction === "follow_up" && days > 0
          ? {
              due_at: new Date(Date.now() + days * 86400000).toISOString(),
              method: followUpMethod,
              notes: commitment.trim()
                ? `Promised: ${commitment.trim()}`
                : undefined,
              idempotency_key: keys.followUp,
            }
          : null;

      // Delivery scheduling/delivery call attempts go through the one
      // delivery contact write path (m134) so My Work holds, history,
      // and "last contact" all see them. The follow-up, when asked for,
      // is still created against the returned interaction id. A pinned
      // note or a chosen contact falls back to the normal path so no
      // field is dropped.
      const isDeliveryCall =
        type === "called_customer" &&
        callResult !== null &&
        (topic === "scheduling" || topic === "delivery") &&
        !pin &&
        !contactId;

      if (isDeliveryCall && callResult) {
        const contactOutcome =
          CALL_RESULT_TO_CONTACT_OUTCOME[callResult.label] ?? "no_answer";
        const prefix = callResult.summaryPrefix;
        let note =
          prefix && summary.trim().startsWith(prefix)
            ? summary.trim().slice(prefix.length).trim()
            : summary.trim();
        if (commitment.trim()) {
          note = note
            ? `${note} Promised: ${commitment.trim()}`
            : `Promised: ${commitment.trim()}`;
        }
        const interactionId = await logDeliveryContact({
          journey_id: journey.id,
          purpose: "SCHEDULING",
          outcome: contactOutcome,
          note: note || null,
          idempotency_key: keys.interaction,
        });
        if (followUp) {
          await scheduleInteractionFollowUp({
            interaction_id: interactionId,
            due_at: followUp.due_at,
            method: followUp.method ?? null,
            notes: followUp.notes ?? null,
            idempotency_key: keys.followUp,
          });
        }
      } else {
        await recordJourneyInteraction({
          journey_id: journey.id,
          interaction_type: type,
          summary: summary.trim(),
          idempotency_key: keys.interaction,
          topic,
          topic_label: topic ? topicLabel : null,
          contact_id: contactId || null,
          outcome,
          waiting_on: waitingOn,
          commitment_made: commitment.trim() || null,
          request_category: type === "customer_request" ? requestCategory || null : null,
          is_internal: type === "internal_note",
          importance: pin ? "important" : "normal",
          pinned_until: pin ? pinUntilDate : null,
          follow_up: followUp,
        });
      }
      onSaved();
    } catch (e: any) {
      setError(e.message ?? "Failed to save interaction");
    } finally {
      setSaving(false);
    }
  }

  const isInternal = type === "internal_note";

  const formDirty =
    type !== null ||
    topic !== null ||
    summary.trim() !== "" ||
    outcome !== null ||
    waitingOn !== null ||
    contactId !== "" ||
    requestCategory !== "" ||
    commitment.trim() !== "" ||
    nextAction !== "nothing" ||
    followUpDays !== "7" ||
    followUpMethod !== "call" ||
    pin ||
    addingContact;

  return (
    <Modal onClose={onClose} dirty={formDirty} saving={saving}>
      <div className="max-h-[90vh] w-full max-w-md overflow-y-auto rounded-lg border border-slate-200 bg-white p-6 shadow-lg">
        <h2 className="mb-4 text-lg font-semibold text-slate-900">Log Interaction</h2>

        <p className="mb-1 text-xs font-medium uppercase text-slate-500">
          How did you communicate?
        </p>
        <div className="mb-4 flex flex-wrap gap-1.5">
          {INTERACTION_TYPE_OPTIONS.map((o) => (
            <button
              key={o.value}
              onClick={() => setType(o.value)}
              className={`rounded-full px-3 py-1.5 text-xs font-medium ${
                type === o.value
                  ? "bg-brand-600 text-white"
                  : "bg-slate-100 text-slate-700 hover:bg-slate-200"
              }`}
            >
              {o.label}
            </button>
          ))}
        </div>

        {type === "called_customer" && (
          <>
            <p className="mb-1 text-xs font-medium uppercase text-slate-500">
              Result
            </p>
            <div className="mb-4 flex flex-wrap gap-1.5">
              {CALL_ATTEMPT_OUTCOMES.map((o) => (
                <button
                  key={o.label}
                  onClick={() => applyCallAttempt(o)}
                  className={`rounded-full px-3 py-1.5 text-xs font-medium ${
                    callResult?.label === o.label
                      ? "bg-brand-600 text-white"
                      : "bg-slate-100 text-slate-700 hover:bg-slate-200"
                  }`}
                >
                  {o.label}
                </button>
              ))}
            </div>
          </>
        )}

        <p className="mb-1 text-xs font-medium uppercase text-slate-500">
          What was this about?
        </p>
        <div className="mb-2 flex flex-wrap gap-1.5">
          {quickTopics.map((o) => (
            <button
              key={o.label}
              onClick={() => {
                if (topic === o.topic && topicLabel === o.label) {
                  setTopic(null);
                  setTopicLabel(null);
                } else {
                  setTopic(o.topic);
                  setTopicLabel(o.label);
                }
              }}
              className={`rounded-full px-3 py-1.5 text-xs font-medium ${
                topic === o.topic && topicLabel === o.label
                  ? "bg-brand-600 text-white"
                  : "bg-slate-100 text-slate-700 hover:bg-slate-200"
              }`}
            >
              {o.label}
            </button>
          ))}
        </div>
        {!showAllTopics ? (
          <button
            onClick={() => setShowAllTopics(true)}
            className="mb-4 text-xs text-brand-600 hover:text-brand-700"
          >
            More topics…
          </button>
        ) : (
          <div className="mb-4 flex flex-wrap gap-1.5">
            {TOPIC_OPTIONS.map((o) => (
              <button
                key={o.value}
                onClick={() => {
                  if (topic === o.value && topicLabel === o.label) {
                    setTopic(null);
                    setTopicLabel(null);
                  } else {
                    setTopic(o.value);
                    setTopicLabel(o.label);
                  }
                }}
                className={`rounded-full px-3 py-1.5 text-xs font-medium ${
                  topic === o.value && topicLabel === o.label
                    ? "bg-brand-600 text-white"
                    : "bg-slate-100 text-slate-700 hover:bg-slate-200"
                }`}
              >
                {o.label}
              </button>
            ))}
          </div>
        )}

        {type === "customer_request" && (
          <div className="mb-4">
            <p className="mb-1 text-xs font-medium uppercase text-slate-500">
              Request category
            </p>
            <select
              value={requestCategory}
              onChange={(e) => setRequestCategory(e.target.value)}
              className="w-full rounded-md border border-slate-300 bg-white px-3 py-2 text-sm"
            >
              <option value="">Select…</option>
              {CUSTOMER_REQUEST_CATEGORIES.map((c) => (
                <option key={c} value={c}>
                  {c}
                </option>
              ))}
            </select>
            <p className="mt-1 text-xs text-slate-500">
              Record what the customer asked for here - then make the actual
              change through the delivery, address, or order actions.
            </p>
          </div>
        )}

        {!isInternal && (
          <div className="mb-4">
            <p className="mb-1 text-xs font-medium uppercase text-slate-500">
              Spoke with
            </p>
            <div className="flex gap-2">
              <select
                value={contactId}
                onChange={(e) => setContactId(e.target.value)}
                className="flex-1 rounded-md border border-slate-300 bg-white px-3 py-2 text-sm"
              >
                <option value="">
                  {journey.customer
                    ? `${journey.customer.first_name} ${journey.customer.last_name} (primary)`
                    : "Primary customer"}
                </option>
                {localContacts.map((c) => (
                  <option key={c.id} value={c.id}>
                    {c.name}
                    {c.role_label ? ` - ${c.role_label}` : ""}
                  </option>
                ))}
              </select>
              <button
                onClick={() => setAddingContact((v) => !v)}
                className="rounded-md border border-slate-300 px-2 text-xs text-slate-600 hover:bg-slate-50"
              >
                + New
              </button>
            </div>
            {addingContact && (
              <div className="mt-2 space-y-2 rounded-md border border-slate-200 bg-slate-50 p-2">
                <input
                  value={newContact.name}
                  onChange={(e) => setNewContact((c) => ({ ...c, name: e.target.value }))}
                  placeholder="Contact name"
                  className="w-full rounded-md border border-slate-300 px-2 py-1.5 text-sm"
                />
                <div className="flex gap-2">
                  <input
                    value={newContact.role}
                    onChange={(e) => setNewContact((c) => ({ ...c, role: e.target.value }))}
                    placeholder="Role (e.g. Delivery Contact)"
                    className="flex-1 rounded-md border border-slate-300 px-2 py-1.5 text-sm"
                  />
                  <input
                    value={newContact.phone}
                    onChange={(e) => setNewContact((c) => ({ ...c, phone: e.target.value }))}
                    placeholder="Phone"
                    className="w-28 rounded-md border border-slate-300 px-2 py-1.5 text-sm"
                  />
                </div>
                <button
                  onClick={saveContact}
                  disabled={!newContact.name.trim()}
                  className="rounded-md bg-brand-600 px-3 py-1.5 text-xs font-medium text-white disabled:opacity-50"
                >
                  Add contact
                </button>
              </div>
            )}
          </div>
        )}

        <p className="mb-1 text-xs font-medium uppercase text-slate-500">
          {isInternal ? "Note" : "What happened?"}
        </p>
        <textarea
          value={summary}
          onChange={(e) => setSummary(e.target.value)}
          rows={3}
          placeholder={
            isInternal
              ? "Record factual information relevant to serving the customer."
              : "What did the customer say? What were they told?"
          }
          className="mb-4 w-full rounded-md border border-slate-300 px-3 py-2 text-sm focus:border-brand-500 focus:outline-none focus:ring-1 focus:ring-brand-500"
        />

        {!isInternal && (
          <div className="mb-4">
            <p className="mb-1 text-xs font-medium uppercase text-slate-500">
              Commitment made to customer? <span className="font-normal">(optional)</span>
            </p>
            <input
              value={commitment}
              onChange={(e) => setCommitment(e.target.value)}
              placeholder="e.g. Call when product arrives"
              className="w-full rounded-md border border-slate-300 px-3 py-2 text-sm"
            />
          </div>
        )}

        <p className="mb-1 text-xs font-medium uppercase text-slate-500">
          What happens next?
        </p>
        <div className="mb-3 space-y-1">
          {(
            [
              ["nothing", "Nothing"],
              ["follow_up", "Follow up"],
              ["customer_will_contact", "Customer will contact us"],
              ["waiting_inventory", "Waiting on inventory"],
              ["waiting_customer", "Waiting on customer"],
              ["manager_action", "Manager action needed"],
            ] as const
          ).map(([v, label]) => (
            <label key={v} className="flex items-center gap-2 text-sm text-slate-700">
              <input
                type="radio"
                name="next_action"
                checked={nextAction === v}
                onChange={() => applyNextAction(v)}
              />
              {label}
            </label>
          ))}
        </div>

        {nextAction === "follow_up" && (
          <div className="mb-4 flex items-center gap-2 rounded-md border border-slate-200 bg-slate-50 p-2 text-sm">
            <span className="text-slate-600">In</span>
            <input
              type="number"
              min={1}
              value={followUpDays}
              onChange={(e) => setFollowUpDays(e.target.value)}
              className="w-16 rounded-md border border-slate-300 px-2 py-1 text-sm"
            />
            <span className="text-slate-600">days via</span>
            <select
              value={followUpMethod}
              onChange={(e) => setFollowUpMethod(e.target.value)}
              className="rounded-md border border-slate-300 bg-white px-2 py-1 text-sm"
            >
              <option value="call">Call</option>
              <option value="text">Text</option>
              <option value="email">Email</option>
              <option value="in_person">In person</option>
            </select>
          </div>
        )}

        <div className="mb-4 grid grid-cols-2 gap-2">
          <div>
            <p className="mb-1 text-xs font-medium uppercase text-slate-500">Outcome</p>
            <select
              value={outcome ?? ""}
              onChange={(e) => {
                const v = (e.target.value || null) as InteractionOutcome | null;
                setOutcome(v);
                if (v === "follow_up_needed") setNextAction("follow_up");
              }}
              className="w-full rounded-md border border-slate-300 bg-white px-2 py-1.5 text-sm"
            >
              <option value="">-</option>
              {OUTCOME_OPTIONS.map((o) => (
                <option key={o.value} value={o.value}>
                  {o.label}
                </option>
              ))}
            </select>
          </div>
          <div>
            <p className="mb-1 text-xs font-medium uppercase text-slate-500">Waiting on</p>
            <select
              value={waitingOn ?? ""}
              onChange={(e) =>
                setWaitingOn((e.target.value || null) as WaitingOn | null)
              }
              className="w-full rounded-md border border-slate-300 bg-white px-2 py-1.5 text-sm"
            >
              <option value="">-</option>
              {WAITING_ON_OPTIONS.map((o) => (
                <option key={o.value} value={o.value}>
                  {o.label}
                </option>
              ))}
            </select>
          </div>
        </div>

        <label className="mb-2 flex items-center gap-2 text-sm text-slate-700">
          <input type="checkbox" checked={pin} onChange={(e) => setPin(e.target.checked)} />
          Pin as important for this journey
        </label>
        {pin && (
          <div className="mb-4 ml-6">
            <PinExpiryOptions until={pinUntilDate} onChange={setPinUntilDate} />
          </div>
        )}

        {error && (
          <p className="mb-3 rounded-md border border-red-200 bg-red-50 p-2 text-sm text-red-700">
            {error}
          </p>
        )}

        <div className="flex gap-2">
          <button
            onClick={save}
            disabled={
              !type ||
              !summary.trim() ||
              saving ||
              (pin && pinUntilDate !== null && pinUntilDate < localTodayISO())
            }
            className="flex-1 rounded-md bg-brand-600 px-3 py-2 text-sm font-medium text-white hover:bg-brand-700 disabled:opacity-50"
          >
            {saving ? "Saving…" : "Save Interaction"}
          </button>
          <button
            onClick={onClose}
            className="flex-1 rounded-md border border-slate-300 bg-white px-3 py-2 text-sm font-medium text-slate-700 hover:bg-slate-50"
          >
            Cancel
          </button>
        </div>
      </div>
    </Modal>
  );
}

// ============================================================
// Correction: a new entry linked to the original (source doc §40).
// The original stays; the correction clarifies it.
// ============================================================

function CorrectionModal({
  journey,
  original,
  onClose,
  onSaved,
}: {
  journey: JourneyWithDetails;
  original: JourneyInteraction;
  onClose: () => void;
  onSaved: () => void;
}) {
  const [text, setText] = useState("");
  const [saving, setSaving] = useState(false);
  const [error, setError] = useState<string | null>(null);

  async function save() {
    if (!text.trim()) return;
    setSaving(true);
    try {
      setError(null);
      await recordJourneyInteraction({
        journey_id: journey.id,
        interaction_type: "correction",
        summary: `Correction: ${text.trim()}`,
        idempotency_key: crypto.randomUUID(),
        topic: original.topic,
        topic_label: original.topic_label,
        correction_parent_id: original.id,
        is_internal: original.is_internal,
      });
      onSaved();
    } catch (e: any) {
      setError(e.message ?? "Failed to save correction");
    } finally {
      setSaving(false);
    }
  }

  return (
    <Modal onClose={onClose} dirty={text.trim() !== ""} saving={saving}>
      <div className="w-full max-w-sm rounded-lg border border-slate-200 bg-white p-6 shadow-lg">
        <h2 className="mb-2 text-lg font-semibold text-slate-900">Add correction</h2>
        <p className="mb-3 rounded-md bg-slate-50 p-2 text-xs text-slate-600">
          Original: {interactionSummaryText(original)}
        </p>
        <textarea
          value={text}
          onChange={(e) => setText(e.target.value)}
          placeholder="e.g. Customer said Thursday, not Tuesday."
          rows={3}
          className="w-full rounded-md border border-slate-300 px-3 py-2 text-sm"
        />
        {error && <p className="mt-3 text-sm text-red-600">{error}</p>}
              <div className="mt-4 flex gap-2">
          <button
            onClick={save}
            disabled={!text.trim() || saving}
            className="flex-1 rounded-md bg-brand-600 px-3 py-2 text-sm font-medium text-white disabled:opacity-50"
          >
            {saving ? "Saving…" : "Save correction"}
          </button>
          <button
            onClick={onClose}
            className="flex-1 rounded-md border border-slate-300 bg-white px-3 py-2 text-sm font-medium text-slate-700"
          >
            Cancel
          </button>
        </div>
      </div>
    </Modal>
  );
}
