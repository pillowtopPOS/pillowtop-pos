"use client";

import { useEffect, useRef, useState } from "react";
import { useRouter } from "next/navigation";
import Link from "next/link";
import { createClient } from "@/lib/supabase/client";
import { fetchMyWork, completeFollowUp, fetchCurrentEmployee, fetchStores, FOLLOW_UP_METHOD_LABELS, type MyWorkItem, type ReadyJourney } from "@/lib/journeys/queries";
import { hasPermission } from "@/lib/inventory/queries";
import {
  fetchOpenTrialActions,
  partitionWork,
  visibleWorkCount,
  workStepLabel,
  workReceiveCustodyLabel,
  type OpenTrialAction,
  type TrialActionStep,
} from "@/lib/journeys/exchange";
import { exceptionTypeLabel } from "@/lib/journeys/sleepTrial";
import { READY_SCHEDULING_STALE_DAYS } from "@/lib/constants";
import DeliveryContactModal from "@/components/delivery/DeliveryContactModal";
import CopyButton from "@/components/CopyButton";
import { Mail, Phone } from "lucide-react";
import { formatPhoneDashed } from "@/lib/delivery/calls";
import { formatPhone } from "@/lib/format/phone";
import { confirmationDayLabel } from "@/lib/delivery/calls";
import { useConfirmationCallCount } from "@/lib/delivery/useConfirmationCallCount";
import {
  useOverdueFulfillments,
} from "@/lib/pickup/useOverdueFulfillments";
import {
  clearReadyHold,
  getCompanyTimezoneCached,
  holdTagOutcome,
  holdUntilDayLabel,
  myWorkContactLine,
  readyHoldTag,
} from "@/lib/delivery/contacts";

// "Mon Nov 24" - date-only values parse as local midnight so the day
// can't slip back a timezone.
function overdueDueLabel(iso: string): string {
  const d = new Date(`${iso}T00:00:00`);
  return d.toLocaleDateString(undefined, {
    weekday: "short",
    month: "short",
    day: "numeric",
  });
}

export default function MyWorkPage() {
  const router = useRouter();
  const [items, setItems] = useState<MyWorkItem[]>([]);
  const [showAllStores, setShowAllStores] = useState(false);
  const [contactJourney, setContactJourney] = useState<ReadyJourney | null>(null);
  const lastLoadAt = useRef(0);
  const loadRef = useRef<(allStores?: boolean, quiet?: boolean) => Promise<void>>(async () => {});

  const [pageError, setPageError] = useState<string | null>(null);
  // Company business timezone for the hold pill's day count; null
  // falls back to the browser zone inside holdUntilDayLabel.
  const [companyTz, setCompanyTz] = useState<string | null>(null);
  const [loading, setLoading] = useState(true);
  const callCount = useConfirmationCallCount();
  // Independent of the call-list gate: the overdue nag shows all day to
  // everyone at the active store.
  const overdue = useOverdueFulfillments();
  const [showAllOverdue, setShowAllOverdue] = useState(false);
  // 163: the committed-action worklist split into what the caller can
  // act on now vs the open actions they merely own or watch.
  const [workPartition, setWorkPartition] = useState<{
    needsYou: { action: OpenTrialAction; step: TrialActionStep }[];
    waiting: OpenTrialAction[];
  }>({ needsYou: [], waiting: [] });
  // null = follow the auto rule (expanded when any waiting row is
  // stalled); a click pins the user's choice until the next load.
  const [waitingOpen, setWaitingOpen] = useState<boolean | null>(null);
  // Active store for the "caller's store" half of the waiting filter.
  const activeStoreIdRef = useRef<string | null>(null);

  useEffect(() => {
    const supabase = createClient();
    supabase.auth.getSession().then(({ data: { session } }) => {
      if (!session?.user) {
        router.push("/login");
        return;
      }
      activeStoreIdRef.current =
        session.user.user_metadata?.active_store_id ?? null;
      // Read the saved "Show all stores" choice BEFORE the first fetch so
      // the initial load already uses it — no fetch-then-swap jump.
      // Storage may be blocked; every access is wrapped.
      let allStores = false;
      try {
        allStores =
          window.localStorage.getItem("my-work-show-all-stores") === "1";
      } catch {
        // storage unavailable — keep the default
      }
      setShowAllStores(allStores);
      getCompanyTimezoneCached().then((tz) => {
        if (tz) setCompanyTz(tz);
      });
      load(allStores);
    });
  }, [router]);

  // quiet=true swaps the data in without the loading spinner, for
  // background refreshes (tab focus, post-save) where blanking the
  // list would be jarring.
  async function load(allStores = showAllStores, quiet = false) {
    if (!quiet) setLoading(true);
    const [data, actions, emp, storeList, canInspectPerm, canRefund] =
      await Promise.all([
        fetchMyWork({ allStores }),
        fetchOpenTrialActions().catch(() => [] as OpenTrialAction[]),
        fetchCurrentEmployee(),
        fetchStores(),
        hasPermission("inventory.inspect_returns"),
        hasPermission("payments.record_refund"),
      ]);
    const homeType = storeList.find(
      (s) => s.id === emp?.home_store_id
    )?.location_type;
    const partition = partitionWork(actions, {
      employeeId: emp?.id ?? null,
      storeId: activeStoreIdRef.current ?? emp?.home_store_id ?? null,
      canInspect: canInspectPerm || homeType === "WAREHOUSE",
      canRecordRefund: canRefund,
    });
    setWorkPartition(partition);
    lastLoadAt.current = Date.now();
    setItems(data);
    if (!quiet) setLoading(false);
    // Keep the sidebar badge equal to what this page renders: the kept
    // sections plus Needs you. Waiting-on-others does not count.
    window.dispatchEvent(
      new CustomEvent<number>("my-work-count", {
        detail: visibleWorkCount(data, partition.needsYou.length),
      })
    );
  }
  loadRef.current = load;

  // Refetch when the tab regains focus and the data is over a minute old,
  // so a call logged elsewhere shows up without a manual reload.
  useEffect(() => {
    function onFocus() {
      if (Date.now() - lastLoadAt.current > 60_000) {
        loadRef.current(undefined, true);
      }
    }
    window.addEventListener("focus", onFocus);
    return () => window.removeEventListener("focus", onFocus);
  }, []);

  async function handleComplete(id: string) {
    try {
      setPageError(null);
      await completeFollowUp(id);
      load();
    } catch (e: any) {
      setPageError(e.message ?? "Failed to complete follow-up");
    }
  }

  function isOverdue(dueAt: string) {
    return new Date(dueAt) < new Date();
  }

  const FOLLOW_UP_LABELS: Record<string, string> = {
    quote: "Quote",
    deposit: "Deposit",
    interaction: "Follow-up",
    sleep_concern: "Sleep Concern",
    inventory_shortage: "Inventory shortage",
  };


  type WorkSection = "ready" | "follow_ups" | "approvals" | "opportunities";
  const SECTION_DEFS: { key: WorkSection; title: string }[] = [
    { key: "ready", title: "Ready to schedule" },
    { key: "follow_ups", title: "Follow-ups" },
    { key: "approvals", title: "Approvals" },
    { key: "opportunities", title: "Opportunities" },
  ];
  const ACTION_CLS = "font-semibold underline";

  function sectionOf(item: MyWorkItem): WorkSection {
    switch (item.kind) {
      case "ready_for_scheduling": return "ready";
      case "follow_up": return "follow_ups";
      case "approval": return "approvals";
      default: return "opportunities";
    }
  }

  function renderItem(item: MyWorkItem) {

            if (item.kind === "follow_up") {
              const f = item.data;
              const customer = f.journey?.customer;
              const overdue = isOverdue(f.due_at);
              return (
                <div
                  key={f.id}
                  className={`flex flex-wrap items-center justify-between gap-3 rounded-lg border p-4 ${
                    overdue
                      ? "border-red-200 bg-red-50"
                      : "border-amber-200 bg-amber-50"
                  }`}
                >
                  <div>
                    <p className="text-sm font-medium text-slate-900">
                      <span className={ACTION_CLS}>
                        {FOLLOW_UP_LABELS[f.type] ?? f.type}:
                      </span>{" "}
                      {customer
                        ? `${customer.first_name} ${customer.last_name}`
                        : "Unknown"}
                      <span className="ml-2 rounded-full bg-white px-2 py-0.5 text-xs font-normal text-slate-600">
                        {FOLLOW_UP_LABELS[f.type] ?? f.type}
                      </span>
                      {f.type === "sleep_concern" && f.sleep_concerns?.status && (
                        <span className="ml-2 rounded-full bg-teal-100 px-2 py-0.5 text-xs font-normal text-teal-700">
                          concern: {f.sleep_concerns.status.replace(/_/g, " ")}
                        </span>
                      )}
                    </p>
                    <p className="text-xs text-slate-600">{f.notes}</p>
                    <p className={`text-xs ${overdue ? "text-red-600" : "text-slate-500"}`}>
                      {overdue ? "Overdue" : "Due"} {new Date(f.due_at).toLocaleString()}
                      {f.method ? ` · via ${FOLLOW_UP_METHOD_LABELS[f.method] ?? f.method}` : ""}
                    </p>
                  </div>
                  <div className="flex items-center gap-2">
                    <Link
                      href={`/board?journey=${f.journey_id}`}
                      className="rounded-md border border-slate-300 bg-white px-3 py-1.5 text-xs font-medium text-slate-700 hover:bg-slate-50"
                    >
                      View Journey
                    </Link>
                    <button
                      onClick={() => handleComplete(f.id)}
                      className="rounded-md bg-brand-600 px-3 py-1.5 text-xs font-medium text-white hover:bg-brand-700"
                    >
                      Mark Done
                    </button>
                  </div>
                </div>
              );
            }

            if (item.kind === "ready_for_scheduling") {
              const r = item.data;
              // One day count feeds BOTH the "Ready … ago" text and the
              // "Waiting N days" tag so the two numbers can never disagree.
              const readyMs = r.ready_at
                ? Date.now() - new Date(r.ready_at).getTime()
                : null;
              const readyDays =
                readyMs === null ? null : Math.floor(readyMs / 86400000);
              const readyText = !r.ready_at
                ? "Ready"
                : readyDays !== null && readyDays >= 1
                  ? `Ready ${readyDays} day${readyDays === 1 ? "" : "s"} ago`
                  : readyMs !== null && readyMs >= 3600000
                    ? `Ready about ${Math.floor(readyMs / 3600000)} hour${
                        Math.floor(readyMs / 3600000) === 1 ? "" : "s"
                      } ago`
                    : readyMs !== null && readyMs >= 60000
                      ? `Ready ${Math.floor(readyMs / 60000)} minute${
                          Math.floor(readyMs / 60000) === 1 ? "" : "s"
                        } ago`
                      : "Ready just now";
              return (
                <div
                  key={r.journey_id}
                  className="flex flex-wrap items-center justify-between gap-3 rounded-lg border border-emerald-200 bg-emerald-50 p-4"
                >
                  <div className="min-w-0">
                    <p className="text-sm font-medium break-words text-slate-900">
                      <span className={ACTION_CLS}>Ready to schedule:</span>{" "}
                      {r.customer_name ?? "Unknown customer"}
                      {r.held && (
                        <span
                          data-testid={`my-work-pill-held-${r.journey_id}`}
                          title={r.hold_note ?? undefined}
                          className="ml-2 inline-block max-w-full whitespace-normal break-words rounded-full border border-indigo-300 bg-indigo-100 px-2 py-0.5 text-xs font-medium text-indigo-900"
                        >
                          {readyHoldTag(
                            holdTagOutcome(
                              r.order_held,
                              r.last_contact?.contact_outcome
                            ),
                            r.hold_until
                              ? holdUntilDayLabel(r.hold_until, companyTz)
                              : ""
                          )}
                        </span>
                      )}
                      {r.journey_number && (
                        <span className="ml-2 inline-block max-w-full whitespace-normal break-words rounded-full bg-white px-2 py-0.5 text-xs font-normal text-slate-600">
                          {r.journey_number}
                        </span>
                      )}
                      {r.ready_after_wait_at && (
                        <span className="ml-2 inline-block max-w-full whitespace-normal break-words rounded-full bg-white px-2 py-0.5 text-xs font-normal text-emerald-700">
                          Stock ready
                        </span>
                      )}
                      {readyDays !== null &&
                        readyDays >= READY_SCHEDULING_STALE_DAYS && (
                          <span className="ml-2 inline-block max-w-full whitespace-normal break-words rounded-full bg-amber-100 px-2 py-0.5 text-xs font-normal text-amber-800">
                            Waiting {readyDays} day
                            {readyDays === 1 ? "" : "s"}
                          </span>
                        )}
                      {r.callback_due && (
                        <span
                          data-testid={`my-work-pill-callback-${r.journey_id}`}
                          className="ml-2 inline-block max-w-full whitespace-normal break-words rounded-full bg-teal-100 px-2 py-0.5 text-xs font-normal text-teal-800"
                        >
                          Time to check back
                        </span>
                      )}
                      {r.bad_number && (
                        <span
                          data-testid={`my-work-pill-badnumber-${r.journey_id}`}
                          className="ml-2 inline-block max-w-full whitespace-normal break-words rounded-full bg-red-100 px-2 py-0.5 text-xs font-normal text-red-800"
                        >
                          Bad number, needs new contact info
                        </span>
                      )}
                    </p>
                    {myWorkContactLine(
                      r.last_contact ?? null,
                      r.journey_id,
                      r.customer_name
                    ) && (
                      <p
                        className="mt-0.5 break-words text-xs font-medium text-slate-800"
                        data-testid={`my-work-contact-line-${r.journey_id}`}
                      >
                        {myWorkContactLine(
                          r.last_contact ?? null,
                          r.journey_id,
                          r.customer_name
                        )}
                      </p>
                    )}
                    {(r.customer_phone?.trim() ||
                      r.customer_email?.includes("@")) && (
                      <p className="mt-0.5 flex flex-wrap items-center gap-x-3 gap-y-1 text-xs text-slate-600">
                        {r.customer_phone?.trim() && (
                          <span className="inline-flex items-center gap-1">
                            <Phone className="h-3.5 w-3.5 shrink-0 text-slate-400" />
                            <span
                              data-testid={`my-work-phone-${r.journey_id}`}
                              className="font-medium text-slate-700"
                            >
                              {formatPhoneDashed(r.customer_phone)}
                            </span>
                          </span>
                        )}
                        {r.customer_email?.includes("@") && (
                          <span className="inline-flex flex-wrap items-center gap-1.5">
                            <span className="inline-flex items-center gap-1">
                              <Mail className="h-3.5 w-3.5 shrink-0 text-slate-400" />
                              <span
                                data-testid={`my-work-email-${r.journey_id}`}
                                className="break-all font-medium text-slate-700"
                              >
                                {r.customer_email.trim()}
                              </span>
                            </span>
                            <CopyButton
                              value={r.customer_email.trim()}
                              testId={`my-work-email-copy-${r.journey_id}`}
                              label="Copy email"
                              compact
                            />
                          </span>
                        )}
                      </p>
                    )}
                    <p className="mt-1 text-xs text-slate-600">
                      {readyText}
                      {r.store_name ? ` at ${r.store_name}` : ""}
                      {r.item_summary ? ` · ${r.item_summary}` : ""}
                      {r.assigned_employee_name
                        ? ` · assigned to ${r.assigned_employee_name}`
                        : ""}
                    </p>
                  </div>
                  <div className="flex flex-wrap items-center gap-2">
                    <button
                      type="button"
                      data-testid={`my-work-contact-btn-${r.journey_id}`}
                      onClick={() => setContactJourney(r)}
                      className="min-h-[40px] rounded-md border border-slate-300 bg-white px-3 py-1.5 text-xs font-medium text-slate-700 hover:bg-slate-50"
                    >
                      Customer Contacted
                    </button>
                    {r.held && (
                      <button
                        type="button"
                        data-testid={`my-work-clear-hold-${r.journey_id}`}
                        onClick={async () => {
                          try {
                            setPageError(null);
                            await clearReadyHold(r.journey_id);
                            load(undefined, true);
                          } catch (e: any) {
                            setPageError(
                              e.message ?? "Failed to clear the hold"
                            );
                          }
                        }}
                        className="min-h-[40px] rounded-md border border-slate-300 bg-white px-3 py-1.5 text-xs font-medium text-slate-700 hover:bg-slate-50"
                      >
                        Clear hold
                      </button>
                    )}
                    <Link
                      href={`/board?journey=${r.journey_id}&book=1`}
                      className="rounded-md border border-slate-300 bg-white px-3 py-1.5 text-xs font-medium text-slate-700 hover:bg-slate-50"
                    >
                      View Journey
                    </Link>
                  </div>
                </div>
              );
            }

            if (item.kind === "approval") {
              const a = item.data;
              return (
                <div
                  key={a.id}
                  className="flex flex-wrap items-center justify-between gap-3 rounded-lg border border-indigo-200 bg-indigo-50 p-4"
                >
                  <div>
                    <p className="text-sm font-medium text-slate-900">
                      <span className={ACTION_CLS}>Approval:</span>{" "}
                      {a.customer_name ?? "Unknown customer"}
                      <span className="ml-2 rounded-full bg-white px-2 py-0.5 text-xs font-normal text-indigo-700">
                        Approval needed
                      </span>
                    </p>
                    <p className="text-xs text-slate-600">
                      {exceptionTypeLabel(a.exception_type)} exception
                      {a.requester_name
                        ? ` · requested by ${a.requester_name}`
                        : ""}
                    </p>
                    <p className="text-xs text-slate-500">
                      {a.reason_label ?? "No reason"}
                      {a.reason_note ? ` - ${a.reason_note}` : ""}
                    </p>
                  </div>
                  <Link
                    href={`/board?journey=${a.journey_id}`}
                    className="rounded-md border border-slate-300 bg-white px-3 py-1.5 text-xs font-medium text-slate-700 hover:bg-slate-50"
                  >
                    View Journey
                  </Link>
                </div>
              );
            }

            const o = item.data;
            return (
              <div
                key={o.id}
                className="flex flex-wrap items-center justify-between gap-3 rounded-lg border border-slate-200 bg-white p-4"
              >
                <div>
                  <p className="text-sm font-medium text-slate-900">
                    <span className={ACTION_CLS}>Opportunity:</span>{" "}
                    {o.first_name} {o.last_name}
                    <span className="ml-2 rounded-full bg-slate-100 px-2 py-0.5 text-xs font-normal text-slate-600">
                      {o.status}
                    </span>
                  </p>
                  <p className="text-xs text-slate-500">{o.product_summary ?? "-"}</p>
                </div>
                <div className="text-right text-xs text-slate-500">
                  {formatPhone(o.phone)}
                </div>
              </div>
            );

    return null;
  }

  return (
    <main className="min-h-screen bg-slate-50 p-6">
      {pageError && (
        <p key="page-error" role="alert" className="mb-3 rounded-md border border-red-200 bg-red-50 px-3 py-2 text-sm text-red-700">{pageError}</p>
      )}
      <header className="mb-4 flex flex-wrap items-center justify-between gap-4">
        <h1 className="text-2xl font-semibold text-slate-900">My Work</h1>
        <div className="flex items-center gap-4">
          <label className="flex items-center gap-2 text-sm text-slate-600">
            <input
              type="checkbox"
              checked={showAllStores}
              onChange={(e) => {
                const v = e.target.checked;
                setShowAllStores(v);
                try {
                  window.localStorage.setItem(
                    "my-work-show-all-stores",
                    v ? "1" : "0"
                  );
                } catch {
                  // storage unavailable — choice just won't persist
                }
                load(v);
              }}
              className="h-4 w-4 rounded border-slate-300 text-brand-600 focus:ring-brand-500"
            />
            Show all stores
          </label>
          <Link
            href="/board"
            className="rounded-md border border-slate-300 bg-white px-3 py-2 text-sm font-medium text-slate-700 hover:bg-slate-50"
          >
            Back to Board
          </Link>
        </div>
      </header>

      {callCount.count > 0 && (
        <div
          data-testid="my-work-call-banner"
          className="mb-4 flex flex-wrap items-center justify-between gap-3 rounded-lg border border-amber-300 bg-amber-50 px-4 py-3"
        >
          <p className="text-sm font-medium text-amber-900">
            {callCount.count === 1
              ? "1 customer to call"
              : `${callCount.count} customers to call`}
            {callCount.date ? ` for ${confirmationDayLabel(callCount.date)}` : ""}
          </p>
          <Link
            href="/delivery/calls"
            className="rounded-md border border-amber-300 bg-white px-3 py-1.5 text-sm font-medium text-amber-900 hover:bg-amber-100"
          >
            Open call list
          </Link>
        </div>
      )}

      {overdue.count > 0 && (
        <div
          data-testid="my-work-overdue-banner"
          className="mb-4 rounded-lg border border-amber-300 bg-amber-50 px-4 py-3"
        >
          <p className="mb-2 text-sm font-medium text-amber-900">
            Overdue pickups and deliveries ({overdue.count})
          </p>
          <div className="space-y-1.5">
            {(showAllOverdue
              ? overdue.items
              : overdue.items.slice(0, 10)
            ).map((o) => (
              <Link
                key={`${o.kind}-${o.journey_id}`}
                href={`/board?journey=${o.journey_id}`}
                className="flex flex-wrap items-center gap-x-3 gap-y-0.5 rounded-md border border-amber-200 bg-white px-3 py-2 text-sm text-amber-900 hover:bg-amber-100"
              >
                <span className="font-medium">
                  {o.customer_name ?? "Unknown customer"}
                </span>
                {o.journey_number && (
                  <span className="text-xs text-amber-700">
                    {o.journey_number}
                  </span>
                )}
                <span className="rounded-full bg-amber-100 px-2 py-0.5 text-xs font-medium text-amber-800">
                  {o.kind === "PICKUP" ? "Pickup" : "Delivery"}
                </span>
                <span className="text-xs text-amber-700">
                  {overdueDueLabel(o.due_date)}
                </span>
                <span className="ml-auto text-xs font-semibold text-amber-800">
                  {o.days_overdue === 1
                    ? "1 day overdue"
                    : `${o.days_overdue} days overdue`}
                </span>
              </Link>
            ))}
            {overdue.count > 10 && (
              <button
                type="button"
                onClick={() => setShowAllOverdue((v) => !v)}
                className="pt-1 text-xs font-medium text-amber-800 underline hover:text-amber-900"
              >
                {showAllOverdue
                  ? "Show fewer"
                  : `Show all ${overdue.count}`}
              </button>
            )}
          </div>
        </div>
      )}

      {loading && <p className="text-sm text-slate-500">Loading…</p>}

      {!loading && items.length === 0 && (
        <p className="text-sm text-slate-500">Nothing needs attention right now.</p>
      )}

      {!loading && (
        <div className="space-y-6">
          {workPartition.needsYou.length > 0 && (
            <section>
              <h2 className="mb-2 text-sm font-semibold text-slate-700">
                Needs you ({workPartition.needsYou.length})
              </h2>
              <div className="space-y-2">
                {workPartition.needsYou.map(({ action: a, step }) => (
                  <div
                    key={a.action_id}
                    className={`flex flex-wrap items-center justify-between gap-3 rounded-lg border p-4 ${
                      a.is_stalled
                        ? "border-red-200 bg-red-50"
                        : "border-teal-200 bg-teal-50"
                    }`}
                  >
                    <div>
                      <p className="text-sm font-medium text-slate-900">
                        <span className={ACTION_CLS}>
                          {a.action === "RETURN" ? "Return" : "Exchange"}
                          {a.is_stalled
                            ? ` stalled ${a.days_committed} day${
                                a.days_committed === 1 ? "" : "s"
                              }:`
                            : " in progress:"}
                        </span>{" "}
                        {a.customer_name ?? "Unknown customer"}
                        <span
                          className={`ml-2 rounded-full bg-white px-2 py-0.5 text-xs font-normal ${
                            a.is_stalled ? "text-red-700" : "text-teal-700"
                          }`}
                        >
                          {step === "receive"
                            ? workReceiveCustodyLabel(a) ??
                              workStepLabel(step)
                            : workStepLabel(step)}
                        </span>
                      </p>
                      <p className="mt-0.5 text-xs text-slate-600">
                        {a.product_name ?? "Unknown product"}
                        {a.store_name ? ` · ${a.store_name}` : ""}
                        {` · waiting ${a.days_committed} day${
                          a.days_committed === 1 ? "" : "s"
                        }`}
                      </p>
                    </div>
                    <Link
                      href={`/board?journey=${a.journey_id}`}
                      className="rounded-md border border-slate-300 bg-white px-3 py-1.5 text-xs font-medium text-slate-700 hover:bg-slate-50"
                    >
                      View Journey
                    </Link>
                  </div>
                ))}
              </div>
            </section>
          )}
          {SECTION_DEFS.map((def) => {
            const sectionItems = items.filter((i) => sectionOf(i) === def.key);
            if (sectionItems.length === 0) return null;
            return (
              <section key={def.key}>
                <h2 className="mb-2 text-sm font-semibold text-slate-700">
                  {def.title} ({sectionItems.length})
                </h2>
                <div className="space-y-2">
                  {sectionItems.map((item) => renderItem(item))}
                </div>
              </section>
            );
          })}
          {workPartition.waiting.length > 0 && (
            <section>
              {(() => {
                const stalledCount = workPartition.waiting.filter(
                  (a) => a.is_stalled
                ).length;
                const open = waitingOpen ?? stalledCount > 0;
                return (
                  <>
              <button
                type="button"
                onClick={() => setWaitingOpen(!open)}
                className="mb-2 text-sm font-semibold text-slate-500 hover:text-slate-700"
              >
                Waiting on others ({workPartition.waiting.length}){" "}
                {stalledCount > 0 && (
                  <span className="font-medium text-red-600">
                    · {stalledCount} stalled{" "}
                  </span>
                )}
                {open ? "▾" : "▸"}
              </button>
              {open && (
                <div className="space-y-2">
                  {workPartition.waiting.map((a) => (
                    <div
                      key={a.action_id}
                      className={`flex flex-wrap items-center justify-between gap-3 rounded-lg border p-4 ${
                        a.is_stalled
                          ? "border-red-200 bg-red-50"
                          : "border-slate-200 bg-white"
                      }`}
                    >
                      <div>
                        <p className="text-sm font-medium text-slate-900">
                          <span className={ACTION_CLS}>
                            {a.action === "RETURN" ? "Return" : "Exchange"}
                            {a.is_stalled
                              ? ` stalled ${a.days_committed} day${
                                  a.days_committed === 1 ? "" : "s"
                                }:`
                              : " in progress:"}
                          </span>{" "}
                          {a.customer_name ?? "Unknown customer"}
                        </p>
                        <p className="mt-0.5 text-xs text-slate-600">
                          {a.product_name ?? "Unknown product"}
                          {a.store_name ? ` · ${a.store_name}` : ""}
                          {a.started_by_name
                            ? ` · started by ${a.started_by_name}`
                            : ""}
                          {` · waiting ${a.days_committed} day${
                            a.days_committed === 1 ? "" : "s"
                          }`}
                          {workReceiveCustodyLabel(a)
                            ? ` · ${workReceiveCustodyLabel(a)}`
                            : ""}
                        </p>
                      </div>
                      <Link
                        href={`/board?journey=${a.journey_id}`}
                        className="rounded-md border border-slate-300 bg-white px-3 py-1.5 text-xs font-medium text-slate-700 hover:bg-slate-50"
                      >
                        View Journey
                      </Link>
                    </div>
                  ))}
                </div>
              )}
                  </>
                );
              })()}
            </section>
          )}
        </div>
      )}

      {contactJourney && (
        <DeliveryContactModal
          journeyId={contactJourney.journey_id}
          customerName={contactJourney.customer_name}
          customerPhone={contactJourney.customer_phone}
          onClose={() => setContactJourney(null)}
          onSaved={() => load(showAllStores, true)}
        />
      )}
    </main>
  );
}
