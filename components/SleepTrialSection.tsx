"use client";

import { useEffect, useMemo, useRef, useState } from "react";
import { useRouter } from "next/navigation";
import {
  evaluateSleepTrialItems,
  fetchTrialStartCorrections,
  correctTrialStart,
  sortEvaluationsByUrgency,
  headlineAction,
  trialStatusLabel,
  trialStatusTone,
  TRIAL_STATUS_DOT,
  formatMoney,
  trialDate,
  overrideSleepTrialProtector,
  fetchTrialItemExceptions,
  fetchExceptionApprovers,
  fetchExceptionReasons,
  fetchMySleepTrialPermissions,
  requestTrialItemException,
  decideTrialItemException,
  exceptionTypeLabel,
  EXCEPTION_EDITABLE_TERMS,
  type SleepTrialEvaluation,
  type TrialStartCorrection,
  type TrialItemException,
  type ExceptionApprover,
  type ExceptionReason,
} from "@/lib/journeys/sleepTrial";
import {
  explainSleepTrialReason,
  sleepTrialReasonLabel,
} from "@/lib/sleepTrial/reasons";
import {
  fetchSleepConcernConfig,
  fetchSleepConcerns,
  fetchSleepConcernIssues,
  fetchSleepConcernEntries,
  fetchSleepConcernDiagnostics,
  fetchSleepTrialExceptions,
  openSleepConcern,
  addSleepConcernEntry,
  requestConcernExchange,
  decideSleepTrialException,
  CONCERN_STATUS_LABELS,
  OPEN_CONCERN_STATUSES,
  type SleepConcern,
  type SleepConcernIssue,
  type SleepConcernEntry,
  type SleepConcernDiagnostic,
  type SleepConcernType,
  type SleepConcernQuestion,
  type SleepTrialExceptionRequest,
  type IssueInput,
  type DiagnosticInput,
} from "@/lib/journeys/concerns";
import {
  fetchCustomerContacts,
  recordJourneyInteraction,
  type CustomerContact,
} from "@/lib/journeys/interactions";
import type {
  Employee,
  FollowUp,
  JourneyWithDetails,
} from "@/lib/journeys/queries";
import { shouldReuseBoardEvals } from "@/lib/sleepTrial/boardEvals";
import { activityShortDate } from "@/lib/journeys/activityLabels";
import { localTodayISO } from "@/lib/dates";
import {
  fetchJourneyCompletedActions,
  getExchangeAction,
  getJourneyExchangeActions,
  type ExchangeActionRead,
  type JourneyExchangeInfo,
} from "@/lib/journeys/exchange";
import Modal from "@/components/Modal";
import ExchangeBuilderModal from "@/components/ExchangeBuilderModal";
import ExchangeMilestoneCard from "@/components/ExchangeMilestoneCard";
import ReturnStartModal from "@/components/ReturnStartModal";

// Some EXCEPTION_TYPE_LABELS already end in "exception" (e.g. "Return
// exception") — appending the word again would print "Return exception
// exception denied". Add the suffix only when the label lacks it.
function exceptionPhrase(type: string | null | undefined): string {
  const label = exceptionTypeLabel(type);
  return label.endsWith("exception") ? label : `${label} exception`;
}

// 169: one-line summary of an approver-entered restocking fee, for the
// exception history card.
function exceptionFeeSummary(
  terms: Record<string, unknown> | null | undefined
): string | null {
  if (!terms) return null;
  if (terms.fee_amount_cents != null)
    return `restocking fee $${(Number(terms.fee_amount_cents) / 100).toFixed(2)}`;
  if (terms.fee_flat_cents != null)
    return `restocking fee $${(Number(terms.fee_flat_cents) / 100).toFixed(2)}`;
  if (terms.fee_percent_bp != null)
    return `restocking fee ${Number(terms.fee_percent_bp) / 100}%`;
  return null;
}

// ============================================================
// Next Action bar (spec 19.3 / 20). The evaluator returns
// allowed_ui_actions already filtered by policy AND the caller's
// permissions; this list only decides display order — the first
// present entry is the primary button.
// ============================================================

const ACTION_LABELS: Record<string, string> = {
  START_EXCHANGE: "Start Exchange",
  START_RETURN: "Start Return",
  OVERRIDE_PROTECTOR_REQUIREMENT: "Override Protector",
  VIEW_EXCHANGE: "View Exchange",
  VIEW_RETURN: "View Return",
  VIEW_EXCEPTION_REQUEST: "View Pending Request",
  REQUEST_EXPIRED_TRIAL_EXCEPTION: "Request Expired Exception",
  REQUEST_EXPIRED_RETURN_EXCEPTION: "Request Expired Return",
  ADD_SLEEP_CONCERN: "Add Sleep Concern",
  REQUEST_EARLY_EXCHANGE_EXCEPTION: "Request Early Exchange",
  REQUEST_EXTRA_EXCHANGE_EXCEPTION: "Request Extra Exchange",
  REQUEST_RETURN_EXCEPTION: "Request Return Exception",
  REQUEST_RETURN_APPROVAL: "Request Return Approval",
  REQUEST_PROTECTOR_EXCEPTION: "Request Protector Approval",
  REQUEST_FEE_WAIVER: "Request Fee Waiver",
  EXTEND_TRIAL_REQUEST: "Request Extension",
  SCHEDULE_FOLLOW_UP: "Schedule Follow-Up",
  ADD_NOTE: "Add Note",
  VIEW_HISTORY: "View History",
};

const ACTION_PRIORITY = [
  "START_EXCHANGE",
  "START_RETURN",
  "OVERRIDE_PROTECTOR_REQUIREMENT",
  "VIEW_EXCHANGE",
  "VIEW_RETURN",
  "VIEW_EXCEPTION_REQUEST",
  "REQUEST_EXPIRED_TRIAL_EXCEPTION",
  "REQUEST_EXPIRED_RETURN_EXCEPTION",
  "ADD_SLEEP_CONCERN",
  "REQUEST_EARLY_EXCHANGE_EXCEPTION",
  "REQUEST_EXTRA_EXCHANGE_EXCEPTION",
  "REQUEST_RETURN_EXCEPTION",
  "REQUEST_RETURN_APPROVAL",
  "REQUEST_PROTECTOR_EXCEPTION",
  "REQUEST_FEE_WAIVER",
  "EXTEND_TRIAL_REQUEST",
  "SCHEDULE_FOLLOW_UP",
  "ADD_NOTE",
  "VIEW_HISTORY",
];

// Actions with no backing RPC yet (ST-6/7/9). They render visibly
// disabled with a "Coming soon" tooltip so the bar is honest about
// what exists today.
const COMING_SOON_ACTIONS = new Set([
  // START_RETURN and VIEW_RETURN are backed since slice 2b (161).
  // REQUEST_PROTECTOR_EXCEPTION stays unbacked: PROTECTOR_OVERRIDE is
  // deliberately rejected by request_trial_item_exception (074). The
  // override is a direct action and an APPROVAL_REQUIRED protector
  // request has no path yet.
  "REQUEST_PROTECTOR_EXCEPTION",
  "SCHEDULE_FOLLOW_UP",
  "VIEW_HISTORY",
]);

// Actions that create an approval request (spec 15.5). When nobody can
// approve — empty approver set and the caller can't self-authorize —
// these render disabled with the misconfiguration message instead of
// queueing a request no one could ever decide.
const REQUEST_ACTIONS = new Set([
  "REQUEST_EARLY_EXCHANGE_EXCEPTION",
  "REQUEST_EXTRA_EXCHANGE_EXCEPTION",
  "REQUEST_EXPIRED_TRIAL_EXCEPTION",
  "REQUEST_EXPIRED_RETURN_EXCEPTION",
  "REQUEST_RETURN_EXCEPTION",
  "REQUEST_RETURN_APPROVAL",
  "REQUEST_PROTECTOR_EXCEPTION",
  "REQUEST_FEE_WAIVER",
  "EXTEND_TRIAL_REQUEST",
]);

const NO_APPROVER_MESSAGE =
  "No one in your company can approve this. Ask an admin to update Sleep Trial approvals.";

// 168: one RETURN_EXCEPTION covers every return blocker. The evaluator
// still emits the older return request actions by reason_code, so the bar
// normalizes all of them to the single new request.
const RETURN_REQUEST_ACTIONS = new Set([
  "REQUEST_RETURN_EXCEPTION",
  "REQUEST_EXPIRED_RETURN_EXCEPTION",
  "REQUEST_RETURN_APPROVAL",
]);

// Which action result a REQUEST_* action reads its offered exception_type
// from (spec 15.1: the evaluator names the type, the UI never picks one).
// FEE reads whichever action carries a fee; TRIAL is the fixed EXTEND_TRIAL.
const REQUEST_ACTION_SOURCE: Record<
  string,
  "EXCHANGE" | "RETURN" | "FEE" | "TRIAL"
> = {
  REQUEST_EARLY_EXCHANGE_EXCEPTION: "EXCHANGE",
  REQUEST_EXTRA_EXCHANGE_EXCEPTION: "EXCHANGE",
  REQUEST_EXPIRED_TRIAL_EXCEPTION: "EXCHANGE",
  REQUEST_EXPIRED_RETURN_EXCEPTION: "RETURN",
  REQUEST_RETURN_EXCEPTION: "RETURN",
  REQUEST_RETURN_APPROVAL: "RETURN",
  REQUEST_FEE_WAIVER: "FEE",
  EXTEND_TRIAL_REQUEST: "TRIAL",
};

export default function SleepTrialSection({
  journey,
  currentEmployee,
  canModerate,
  onChanged,
  followUps,
  refreshKey = 0,
  orderHasTax = false,
  initialEvals,
  initialEvalsAt,
}: {
  journey: JourneyWithDetails;
  currentEmployee: Employee | null;
  canModerate: boolean;
  // May return a promise; refresh() awaits it so refund dialogs only
  // close once the parent has re-read the journey and its actions.
  onChanged: () => void | Promise<void>;
  followUps: FollowUp[];
  // Bumped by the parent after money events (refund recorded/voided
  // anywhere on the order) so the milestone card re-reads its actions
  // without a full section reload.
  refreshKey?: number;
  // The order has a frozen tax snapshot with tax collected (journey
  // tax view, 193): refund quotes show merchandise only, so the return
  // start modal and the refund-owed line add a note that tax comes
  // back with the payout.
  orderHasTax?: boolean;
  // The Board's evaluate_sleep_trial_items result for this journey and
  // when it ran. Reused in load() when <=60s old so opening the panel
  // does not re-run the RPC; undefined (Board never covered this
  // journey) or stale both fall through to a fresh call.
  initialEvals?: SleepTrialEvaluation[];
  initialEvalsAt?: number | null;
}) {
  const [concerns, setConcerns] = useState<SleepConcern[]>([]);
  const [issues, setIssues] = useState<SleepConcernIssue[]>([]);
  const [entriesByConcern, setEntriesByConcern] = useState<
    Record<string, SleepConcernEntry[]>
  >({});
  const [exceptions, setExceptions] = useState<SleepTrialExceptionRequest[]>([]);
  const [corrections, setCorrections] = useState<TrialStartCorrection[]>([]);
  const [contacts, setContacts] = useState<CustomerContact[]>([]);
  const [pageError, setPageError] = useState<string | null>(null);
  // null until the first evaluateSleepTrialItems call lands (empty list
  // and swallowed RPC errors both count as a loaded result). The loading
  // window after a handover shows a neutral line instead of the "no trial
  // items" message that used to flash before the evaluation returned.
  const [evals, setEvals] = useState<SleepTrialEvaluation[] | null>(null);
  // Journey ids whose once-per-mount Board-evals slot is spent.
  const initialEvalsConsumedRef = useRef(new Set<string>());
  const [expandedConcern, setExpandedConcern] = useState<string | null>(null);
  const [showConcernForm, setShowConcernForm] = useState(false);
  const [showEntryForm, setShowEntryForm] = useState<string | null>(null);
  const [correctionEval, setCorrectionEval] =
    useState<SleepTrialEvaluation | null>(null);
  const [requestDraft, setRequestDraft] = useState<{
    evaluation: SleepTrialEvaluation;
    exceptionType: string;
    action: "EXCHANGE" | "RETURN" | null;
  } | null>(null);
  const [overrideEval, setOverrideEval] =
    useState<SleepTrialEvaluation | null>(null);
  const [itemExceptions, setItemExceptions] = useState<TrialItemException[]>([]);
  const [approvers, setApprovers] = useState<ExceptionApprover[]>([]);
  const [returnApprovers, setReturnApprovers] = useState<
    ExceptionApprover[]
  >([]);
  const [permKeys, setPermKeys] = useState<Set<string>>(new Set());
  const [decideException, setDecideException] =
    useState<TrialItemException | null>(null);
  const [showNote, setShowNote] = useState(false);
  const [showAllTrials, setShowAllTrials] = useState(false);
  const [showExceptionHistory, setShowExceptionHistory] = useState(false);
  // EB-3a: live (DRAFT/COMMITTED) exchange actions per trial item, from
  // get_journey_exchange_actions — sleep_trial_actions is not
  // client-readable directly.
  const [exchangeInfo, setExchangeInfo] = useState<JourneyExchangeInfo | null>(null);
  // Refund owed per trial item (committed actions only) — read through
  // get_exchange_action, not recomputed here.
  const [actionByItem, setActionByItem] = useState<
    Record<string, ExchangeActionRead>
  >({});
  // 164: COMPLETED actions get no trial-item slot (their item is CLOSED)
  // but still need a card so a wrong refund can be reopened.
  const [completedActions, setCompletedActions] = useState<
    ExchangeActionRead[]
  >([]);
  const [builderEval, setBuilderEval] = useState<SleepTrialEvaluation | null>(null);
  const [returnEval, setReturnEval] = useState<SleepTrialEvaluation | null>(null);
  const exceptionRef = useRef<HTMLDivElement>(null);
  const router = useRouter();

  // The evaluator is the single source of trial truth (ST-4). Heroes render
  // most-urgent-first (spec 19.1); "+N more" expands the rest.
  const orderedEvals = useMemo(
    () => sortEvaluationsByUrgency(evals ?? []),
    [evals]
  );

  const hasTrial = journey.delivered_at != null || (evals?.length ?? 0) > 0;

  const load = async () => {
    // Reuse the Board's evaluation ONLY on the first load for this
    // journey.id — the once-per-mount slot is consumed immediately so
    // every later call (refresh() after an action, a delivered_at
    // re-run) evaluates live exactly as before.
    const alreadyConsumed = initialEvalsConsumedRef.current.has(journey.id);
    initialEvalsConsumedRef.current.add(journey.id);
    if (
      shouldReuseBoardEvals(
        initialEvals,
        initialEvalsAt,
        Date.now(),
        alreadyConsumed
      )
    ) {
      setEvals(initialEvals ?? []);
    } else {
      const evalMap = await evaluateSleepTrialItems([journey.id]);
      setEvals(evalMap.get(journey.id) ?? []);
    }
    const [c, ex, corr, ct, iex, appr, pk, rappr, xinfo] = await Promise.all([
      fetchSleepConcerns(journey.id),
      fetchSleepTrialExceptions(journey.id),
      fetchTrialStartCorrections(journey.id),
      journey.customer ? fetchCustomerContacts(journey.customer.id) : Promise.resolve([]),
      fetchTrialItemExceptions(journey.id),
      fetchExceptionApprovers(journey.id),
      fetchMySleepTrialPermissions(currentEmployee?.role),
      fetchExceptionApprovers(journey.id, "RETURN_EXCEPTION"),
      getJourneyExchangeActions(journey.id).catch(() => null),
    ]);
    setConcerns(c);
    setExceptions(ex);
    setCorrections(corr);
    setContacts(ct);
    setItemExceptions(iex);
    setApprovers(appr);
    setPermKeys(pk);
    setReturnApprovers(rappr);
    await reloadActions(xinfo);
    setIssues(await fetchSleepConcernIssues(c.map((x) => x.id)));
    // Entries load upfront (one fetch per concern) so the collapsed
    // card summary and the expanded history share the same data.
    const entryLists = await Promise.all(
      c.map((x) => fetchSleepConcernEntries(x.id))
    );
    setEntriesByConcern(
      Object.fromEntries(c.map((x, idx) => [x.id, entryLists[idx]]))
    );
  };

  // Full action read per COMMITTED action (091's get_exchange_action
  // carries the milestones, flags and refund data the milestone card
  // renders; a pre-091 database returns the 089 shape and the card
  // falls back to the plain refund line). When xinfo is null it is
  // fetched first, so refreshKey bumps only redo this slice of load().
  async function reloadActions(xinfo?: JourneyExchangeInfo | null) {
    const info =
      xinfo !== undefined
        ? xinfo
        : await getJourneyExchangeActions(journey.id).catch(() => null);
    setExchangeInfo(info);
    const actionPairs = await Promise.all(
      (info?.actions ?? [])
        .filter((a) => a.status === "COMMITTED")
        .map(async (a) => {
          const full = await getExchangeAction(a.action_id).catch(() => null);
          return [a.trial_item_id, full] as const;
        })
    );
    setActionByItem(
      Object.fromEntries(
        actionPairs.filter(
          (pair): pair is readonly [string, ExchangeActionRead] =>
            pair[1]?.status === "COMMITTED"
        )
      )
    );
    setCompletedActions(
      await fetchJourneyCompletedActions(journey.id).catch(() => [])
    );
  }

  useEffect(() => {
    load();
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [journey.id, journey.delivered_at]);

  useEffect(() => {
    if (refreshKey === 0) return;
    // A refund recorded from the rail or a payment row lands here as a
    // bump - re-read the actions AND the item evaluations so the
    // milestone card, the headline and the More menu all catch a
    // just-closed item without a full section reload.
    reloadActions();
    evaluateSleepTrialItems([journey.id]).then((m) =>
      setEvals(m.get(journey.id) ?? [])
    );
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [refreshKey]);

  async function refresh() {
    await load();
    await onChanged();
  }

  if (!hasTrial) {
    return (
      <div className="rounded-md border border-slate-300 bg-slate-50 px-3 py-2">
        <p className="text-sm font-medium text-slate-700">
          Eligibility Unknown
        </p>
        <p className="mt-0.5 text-xs text-slate-500">
          No sleep trial items are bound to this journey and no delivery has
          been recorded. Trial items are created automatically when the sale is
          completed.
        </p>
      </div>
    );
  }

  const openConcerns = concerns.filter((c) => OPEN_CONCERN_STATUSES.includes(c.status));
  const closedConcerns = concerns.filter((c) => !OPEN_CONCERN_STATUSES.includes(c.status));
  // Effective expiry on read: a 'pending' request whose window passed
  // is treated as expired even before a write path persists it.
  const isEffectivelyPending = (e: SleepTrialExceptionRequest) =>
    e.status === "pending" &&
    (!e.expires_at || new Date(e.expires_at) > new Date());
  const pendingException = exceptions.find(isEffectivelyPending);
  const approvedException = exceptions.find((e) => e.status === "approved");
  const decidedExceptions = exceptions.filter(
    (e) => !isEffectivelyPending(e) && e.status !== "approved"
  );

  // Exceptions v2 (sleep_trial_exceptions): pending/decided panels below.
  // A legacy request that was migrated (073 set legacy_request_id) is
  // suppressed so it doesn't render twice.
  const migratedIds = new Set(
    itemExceptions.map((e) => e.legacy_request_id).filter(Boolean)
  );
  const pendingItemExceptions = itemExceptions.filter(
    (e) => e.status === "PENDING"
  );
  const decidedItemExceptions = itemExceptions.filter(
    (e) => e.status !== "PENDING"
  );
  const showLegacyPending =
    pendingException && !migratedIds.has(pendingException.id);

  // Spec 15.5: the request button is replaced when nobody can approve —
  // empty approver set AND the caller can't self-authorize (self-auth
  // never touches the queue).
  const canSelfAuthorize =
    permKeys.has("sleep_trial.approve_exceptions") &&
    permKeys.has("sleep_trial.approve_own_exceptions");
  // 168: RETURN_EXCEPTION self-approval and its approver set use the new
  // approve_return_exceptions key (owner, admin; not manager).
  const canSelfAuthorizeReturn =
    permKeys.has("sleep_trial.approve_return_exceptions") &&
    permKeys.has("sleep_trial.approve_own_exceptions");
  const noApproverForRequest =
    !canSelfAuthorize &&
    !approvers.some((a) => a.employee_id !== currentEmployee?.id);
  const noApproverForReturnRequest =
    !canSelfAuthorizeReturn &&
    !returnApprovers.some((a) => a.employee_id !== currentEmployee?.id);
  // "Customer wants an exchange" is enabled when any live item's exchange
  // action evaluates ELIGIBLE (an approved exception already folds into
  // ELIGIBLE inside the evaluator).
  const canExchange = (evals ?? []).some(
    (e) => e.actions?.EXCHANGE?.status === "ELIGIBLE"
  );
  const isManager = canModerate;

  function issuesFor(concernId: string) {
    return issues.filter((i) => i.sleep_concern_id === concernId);
  }

  // Single dispatch point for the Next Action bar. Only actions with real
  // backing reach here — unbacked entries render disabled (Coming soon).
  function handleAction(e: SleepTrialEvaluation, action: string) {
    setPageError(null);
    switch (action) {
      case "START_EXCHANGE":
        // The builder itself decides create-vs-continue: an open DRAFT on
        // this item (from exchangeInfo) renders the resume screen instead
        // of failing on create_exchange_draft.
        setBuilderEval(e);
        break;
      case "VIEW_EXCHANGE": {
        // Item is EXCHANGE_IN_PROGRESS: jump to the replacement journey.
        // A paired item also emits VIEW_EXCHANGE; its action lives on the
        // sibling, so fall back to any committed action's child link.
        const childId =
          exchangeInfo?.actions.find(
            (a) => a.trial_item_id === e.trial_item_id && a.child_journey_id
          )?.child_journey_id ??
          exchangeInfo?.actions.find((a) => a.child_journey_id)
            ?.child_journey_id;
        if (childId) router.push(`/board?journey=${childId}`);
        break;
      }
      case "START_RETURN":
        // The modal quotes the return first (sale price, restocking fee,
        // refund) and only then drafts + commits.
        setReturnEval(e);
        break;
      case "VIEW_RETURN": {
        // A return lives on this item: the milestone card renders inline.
        // Make sure collapsed extra mattresses are visible, then scroll to
        // the item card.
        setShowAllTrials(true);
        setTimeout(() => {
          document
            .getElementById(`trial-item-${e.trial_item_id}`)
            ?.scrollIntoView({ behavior: "smooth", block: "center" });
        }, 50);
        break;
      }
      case "ADD_SLEEP_CONCERN":
        setShowConcernForm(true);
        break;
      case "OVERRIDE_PROTECTOR_REQUIREMENT":
        setOverrideEval(e);
        break;
      case "VIEW_EXCEPTION_REQUEST":
        exceptionRef.current?.scrollIntoView({
          behavior: "smooth",
          block: "center",
        });
        break;
      case "ADD_NOTE":
        setShowNote(true);
        break;
      default:
        // Request actions: the exception type comes from the action
        // result's offered exception_type, never a UI-side choice.
        if (REQUEST_ACTIONS.has(action)) {
          const src = REQUEST_ACTION_SOURCE[action];
          let type: string | null = null;
          let act: "EXCHANGE" | "RETURN" | null = null;
          if (src === "TRIAL") {
            type = "EXTEND_TRIAL";
          } else if (src === "FEE") {
            type = "FEE_WAIVER";
            act =
              (e.actions?.EXCHANGE?.fee?.amount_cents ?? 0) > 0
                ? "EXCHANGE"
                : "RETURN";
          } else {
            const res = e.actions?.[src];
            if (res?.exception_available && res.exception_type) {
              type = res.exception_type;
              act = src;
            }
          }
          if (type) {
            setRequestDraft({
              evaluation: e,
              exceptionType: type,
              action: act,
            });
          } else {
            // e.g. FEE_WINDOW_NEEDS_APPROVAL offers exception_type null —
            // there is no requestable type for that blocker yet.
            setPageError(
              "This blocker can't be requested as an exception yet."
            );
          }
        }
        break;
    }
  }

  return (
    <div>
      {pageError && (
        <p key="page-error" role="alert" className="mb-3 rounded-md border border-red-200 bg-red-50 px-3 py-2 text-sm text-red-700">{pageError}</p>
      )}
      <div className="rounded-md border border-teal-200 bg-teal-50 px-3 py-2">
      {/* Trial hero — one card per mattress, most urgent first (spec 19.1).
          Every number/word is the evaluator's output, not recomputed here. */}
      {orderedEvals.length > 0 ? (
        <>
          <TrialHeroCard
            key={orderedEvals[0].trial_item_id}
            evaluation={orderedEvals[0]}
            onAction={(a) => handleAction(orderedEvals[0], a)}
            noApproverRequests={noApproverForRequest}
            noApproverReturnRequests={noApproverForReturnRequest}
            corrections={corrections.filter(
              (c) =>
                c.trial_item_id === orderedEvals[0].trial_item_id ||
                c.trial_item_id == null
            )}
            canCorrectStart={isManager}
            onCorrectStart={() => setCorrectionEval(orderedEvals[0])}
            exchangeAction={
              actionByItem[orderedEvals[0].trial_item_id] ?? null
            }
            onExchangeChanged={refresh}
            canStartReturn={permKeys.has("sleep_trial.start_return")}
            orderHasTax={orderHasTax}
          />
          {orderedEvals.length > 1 &&
            (showAllTrials ? (
              orderedEvals.slice(1).map((e) => (
                <div key={e.trial_item_id} className="mt-2">
                  <TrialHeroCard
                    evaluation={e}
                    onAction={(a) => handleAction(e, a)}
                    noApproverRequests={noApproverForRequest}
                    noApproverReturnRequests={noApproverForReturnRequest}
                    // Corrections are item-scoped (086); legacy
                    // journey-level rows (trial_item_id null) show only on
                    // the first card — repeating them per mattress is noise.
                    corrections={corrections.filter(
                      (c) => c.trial_item_id === e.trial_item_id
                    )}
                    canCorrectStart={isManager}
                    onCorrectStart={() => setCorrectionEval(e)}
                    exchangeAction={actionByItem[e.trial_item_id] ?? null}
                    onExchangeChanged={refresh}
                    canStartReturn={permKeys.has("sleep_trial.start_return")}
                    orderHasTax={orderHasTax}
                  />
                </div>
              ))
            ) : (
              <button
                onClick={() => setShowAllTrials(true)}
                className="mt-1.5 text-xs font-medium text-teal-700 underline"
              >
                +{orderedEvals.length - 1} more mattress
                {orderedEvals.length - 1 === 1 ? "" : "es"}
              </button>
            ))}
        </>
      ) : evals === null ? (
        <p className="text-sm text-slate-500">
          Checking trial eligibility
        </p>
      ) : (
        <p className="text-sm font-medium text-teal-800">
          Can&apos;t determine eligibility - no trial items on this order
        </p>
      )}

      {/* 164: completed returns/exchanges keep a card so a mistake can
          be reopened (their trial item is CLOSED, so nothing above
          renders them). */}
      {completedActions.map((a) => (
        <ExchangeMilestoneCard
          key={a.action_id}
          action={a}
          onChanged={refresh}
        />
      ))}

      {/* Sleep concerns */}
      <div className="mt-3 border-t border-teal-200 pt-2">
        <div className="flex items-center justify-between">
          <h4 className="text-xs font-semibold uppercase text-teal-800">
            Sleep Concerns
          </h4>
          <button
            onClick={() => setShowConcernForm(true)}
            className="rounded-md bg-teal-700 px-2 py-1 text-xs font-medium text-white hover:bg-teal-800"
          >
            + Add Sleep Concern
          </button>
        </div>

        {concerns.length === 0 && (
          <p className="mt-1 text-xs text-teal-700">No sleep concerns reported.</p>
        )}

        {[...openConcerns, ...closedConcerns].map((c) => (
          <ConcernCard
            key={c.id}
            concern={c}
            issues={issuesFor(c.id)}
            entries={entriesByConcern[c.id] ?? []}
            // Earliest open follow-up linked to this concern —
            // follow_ups.sleep_concern_id is written directly by the
            // concern RPCs (058).
            nextFollowUp={
              followUps
                .filter(
                  (f) => f.sleep_concern_id === c.id && !f.completed_at
                )
                .sort(
                  (a, b) =>
                    new Date(a.due_at).getTime() -
                    new Date(b.due_at).getTime()
                )[0] ?? null
            }
            expanded={expandedConcern === c.id}
            onToggle={() =>
              setExpandedConcern(expandedConcern === c.id ? null : c.id)
            }
            onAddUpdate={() => setShowEntryForm(c.id)}
            onChanged={refresh}
            canExchange={canExchange && OPEN_CONCERN_STATUSES.includes(c.status)}
          />
        ))}

        {openConcerns.length === 0 && closedConcerns.length > 0 && null}
      </div>

      {/* Exception requests — VIEW_EXCEPTION_REQUEST scrolls here */}
      <div ref={exceptionRef}>
      {pendingItemExceptions.map((ex) => {
        // 168: RETURN_EXCEPTION rows are decided only by holders of
        // sleep_trial.approve_return_exceptions (the typed approver set);
        // every other type uses the generic list.
        const typeApprovers =
          ex.exception_type === "RETURN_EXCEPTION"
            ? returnApprovers
            : approvers;
        const eligible = typeApprovers.filter(
          (a) => a.employee_id !== ex.requester_employee_id
        );
        const canDecide =
          eligible.some((a) => a.employee_id === currentEmployee?.id) &&
          (ex.exception_type === "RETURN_EXCEPTION"
            ? permKeys.has("sleep_trial.approve_return_exceptions")
            : permKeys.has("sleep_trial.approve_exceptions"));
        return (
          <div
            key={ex.id}
            className="mt-2 rounded-md border border-amber-300 bg-amber-50 p-2 text-xs"
          >
            <p className="font-medium text-amber-800">
              {exceptionPhrase(ex.exception_type)} - waiting for
              approval
            </p>
            <p className="text-amber-700">
              Requested by {ex.requester?.name ?? "Unknown"} on{" "}
              {new Date(ex.requested_at).toLocaleDateString()}
              {ex.reason?.label ? ` · ${ex.reason.label}` : ""}
            </p>
            {ex.reason_note && (
              <p className="mt-0.5 text-amber-700">{ex.reason_note}</p>
            )}
            <p className="mt-0.5 text-amber-700">
              {eligible.length > 0
                ? `Can be approved by: ${eligible
                    .map((a) => a.employee_name)
                    .join(", ")}`
                : NO_APPROVER_MESSAGE}
            </p>
            {canDecide && (
              <button
                onClick={() => setDecideException(ex)}
                className="mt-1.5 rounded bg-amber-600 px-2 py-1 text-xs font-medium text-white hover:bg-amber-700"
              >
                Decide
              </button>
            )}
          </div>
        );
      })}
      {showLegacyPending && pendingException && (
        <div className="mt-2 rounded-md border border-amber-300 bg-amber-50 p-2 text-xs">
          <p className="font-medium text-amber-800">
            Early exchange exception pending
          </p>
          <p className="text-amber-700">
            Requested by {pendingException.requester?.name ?? "Unknown"} on{" "}
            {new Date(pendingException.requested_at).toLocaleDateString()} · night{" "}
            {pendingException.current_trial_night ?? "?"} · normal eligibility{" "}
            {pendingException.normal_eligibility_date ?? "-"}
          </p>
          <p className="mt-0.5 text-amber-700">{pendingException.reason}</p>
          {isManager &&
            pendingException.requester_employee_id !== currentEmployee?.id && (
              <div className="mt-1.5 flex gap-2">
                <button
                  onClick={async () => {
                    setPageError(null);
                    try {
                      const result = await decideSleepTrialException(
                        pendingException.id,
                        "approved"
                      );
                      if (result === "expired") {
                        setPageError(
                          "This request had already expired - the trial reached normal eligibility."
                        );
                      }
                      refresh();
                    } catch (e: any) {
                      setPageError(e.message ?? "Failed to approve");
                    }
                  }}
                  className="rounded bg-green-600 px-2 py-1 text-xs font-medium text-white"
                >
                  Approve
                </button>
                <button
                  onClick={async () => {
                    setPageError(null);
                    try {
                      const result = await decideSleepTrialException(
                        pendingException.id,
                        "denied"
                      );
                      if (result === "expired") {
                        setPageError(
                          "This request had already expired - the trial reached normal eligibility."
                        );
                      }
                      refresh();
                    } catch (e: any) {
                      setPageError(e.message ?? "Failed to deny");
                    }
                  }}
                  className="rounded bg-red-600 px-2 py-1 text-xs font-medium text-white"
                >
                  Deny
                </button>
              </div>
            )}
        </div>
      )}
      {approvedException && (
        <p className="mt-2 rounded-md border border-green-300 bg-green-50 p-2 text-xs font-medium text-green-800">
          Early exchange exception approved by{" "}
          {approvedException.approver?.name ?? "a manager"}
          {approvedException.decided_at
            ? ` on ${new Date(approvedException.decided_at).toLocaleDateString()}`
            : ""}
          . Approval grants authority only - it does not start an exchange.
        </p>
      )}
      {decidedExceptions.length + decidedItemExceptions.length > 0 && (
        <div>
          <button
            onClick={() => setShowExceptionHistory((v) => !v)}
            aria-expanded={showExceptionHistory}
            className="mt-1 text-xs text-slate-500 underline"
          >
            Exception history (
            {decidedExceptions.length + decidedItemExceptions.length})
          </button>
          {showExceptionHistory && (
            <>
              {decidedExceptions.map((e) => (
                <p key={e.id} className="mt-1 text-xs text-slate-500">
                  Early exchange exception{" "}
                  {e.status === "pending" ? "expired" : e.status}
                  {e.approver ? ` by ${e.approver.name}` : ""}
                  {e.decided_at
                    ? ` on ${new Date(e.decided_at).toLocaleDateString()}`
                    : ""}
                  .
                </p>
              ))}
              {decidedItemExceptions.map((ex) => (
                <p key={ex.id} className="mt-1 text-xs text-slate-500">
                  {exceptionPhrase(ex.exception_type)}{" "}
                  {ex.status === "APPROVED"
                    ? `approved by ${ex.approver?.name ?? "unknown"}${
                        ex.self_authorized ? " (self-authorized)" : ""
                      }${
                        ex.decided_at
                          ? ` on ${new Date(ex.decided_at).toLocaleDateString()}`
                          : ""
                      }${
                        ex.valid_until
                          ? ` · valid until ${new Date(ex.valid_until).toLocaleDateString()}`
                          : ""
                      }`
                    : ex.status === "CONSUMED"
                    ? `applied${
                        ex.consumed_at
                          ? ` on ${new Date(ex.consumed_at).toLocaleDateString()}`
                          : ""
                      }`
                    : `${ex.status.toLowerCase()}${
                        ex.approver ? ` by ${ex.approver.name}` : ""
                      }${
                        ex.decided_at
                          ? ` on ${new Date(ex.decided_at).toLocaleDateString()}`
                          : ""
                      }`}
                  {exceptionFeeSummary(ex.approved_terms)
                    ? ` · ${exceptionFeeSummary(ex.approved_terms)}`
                    : ""}
                  .
                  {ex.status === "DENIED" && ex.decision_note
                    ? ` ${ex.decision_note}`
                    : ""}
                </p>
              ))}
            </>
          )}
        </div>
      )}
      </div>

      {showConcernForm && (
        <ConcernFormModal
          journey={journey}
          contacts={contacts}
          existingOpen={openConcerns[0] ?? null}
          onClose={() => setShowConcernForm(false)}
          onSaved={() => {
            setShowConcernForm(false);
            refresh();
          }}
        />
      )}

      {showEntryForm && (
        <ConcernEntryModal
          concernId={showEntryForm}
          journey={journey}
          contacts={contacts}
          onClose={() => setShowEntryForm(null)}
          onSaved={() => {
            setShowEntryForm(null);
            refresh();
          }}
        />
      )}

      {correctionEval && (
        <TrialStartCorrectionModal
          journey={journey}
          evaluation={correctionEval}
          onClose={() => setCorrectionEval(null)}
          onSaved={() => {
            setCorrectionEval(null);
            refresh();
          }}
        />
      )}

      {requestDraft && (
        <ExceptionRequestModal
          evaluation={requestDraft.evaluation}
          exceptionType={requestDraft.exceptionType}
          action={requestDraft.action}
          canSelfAuth={
            requestDraft.exceptionType === "RETURN_EXCEPTION"
              ? canSelfAuthorizeReturn
              : canSelfAuthorize
          }
          onClose={() => setRequestDraft(null)}
          onSaved={() => {
            setRequestDraft(null);
            refresh();
          }}
        />
      )}

      {overrideEval && (
        <ProtectorOverrideModal
          evaluation={overrideEval}
          onClose={() => setOverrideEval(null)}
          onSaved={() => {
            setOverrideEval(null);
            refresh();
          }}
        />
      )}

      {decideException && (
        <ExceptionDecisionModal
          exception={decideException}
          evaluation={
            evals?.find(
              (e) => e.trial_item_id === decideException.trial_item_id
            ) ?? null
          }
          onClose={() => setDecideException(null)}
          onSaved={() => {
            setDecideException(null);
            refresh();
          }}
        />
      )}

      {showNote && (
        <TrialNoteModal
          journey={journey}
          onClose={() => setShowNote(false)}
          onSaved={() => {
            setShowNote(false);
            refresh();
          }}
        />
      )}

      {builderEval && (
        <ExchangeBuilderModal
          journey={journey}
          evaluation={builderEval}
          existingAction={
            exchangeInfo?.actions.find(
              (a) =>
                a.trial_item_id === builderEval.trial_item_id &&
                a.status === "DRAFT"
            ) ?? null
          }
          currentEmployee={currentEmployee}
          canCompleteExchange={permKeys.has("sleep_trial.complete_exchange")}
          onClose={() => setBuilderEval(null)}
          onChanged={refresh}
          onCommitted={(childId) => {
            setBuilderEval(null);
            // Board's ?journey= param opens the workspace for the child:
            // the salesperson lands on the replacement sale. A commit
            // can return null (returns have no child); refresh instead.
            if (childId) {
              router.push(`/board?journey=${childId}`);
            } else {
              refresh();
            }
          }}
        />
      )}
      {returnEval && (
        <ReturnStartModal
          evaluation={returnEval}
          orderHasTax={orderHasTax}
          onClose={() => setReturnEval(null)}
          onCommitted={refresh}
        />
      )}
      </div>
    </div>
  );
}

// ============================================================
// Trial Hero (spec 19.1) — one card per mattress. Shows product,
// night counter, status dot, and fee line; hosts the eligibility
// checklist, the Next Action bar, and the policy "Why?" panel.
// Everything below is a render of the evaluator's JSON — no trial
// math in this file.
// ============================================================

function TrialHeroCard({
  evaluation: e,
  onAction,
  noApproverRequests = false,
  noApproverReturnRequests = false,
  corrections,
  canCorrectStart,
  onCorrectStart,
  exchangeAction = null,
  onExchangeChanged,
  canStartReturn = false,
  orderHasTax = false,
}: {
  evaluation: SleepTrialEvaluation;
  onAction: (action: string) => void;
  noApproverRequests?: boolean;
  noApproverReturnRequests?: boolean;
  corrections: TrialStartCorrection[];
  canCorrectStart: boolean;
  onCorrectStart: () => void;
  exchangeAction?: ExchangeActionRead | null;
  onExchangeChanged?: () => void | Promise<void>;
  canStartReturn?: boolean;
  orderHasTax?: boolean;
}) {
  const status = e.headline?.status ?? "UNKNOWN";
  const actionKey = headlineAction(e);
  const res = e.actions?.[actionKey];
  const fee = res?.fee ?? null;
  const endingSoon = e.display?.ending_soon ?? false;
  const tone = trialStatusTone(status, endingSoon);
  const d = e.display;
  const actionNoun = actionKey === "RETURN" ? "return" : "exchange";
  // Details fold-out is always collapsed on mount.
  const [detailsOpen, setDetailsOpen] = useState(false);
  const [corrHistoryOpen, setCorrHistoryOpen] = useState(false);

  const isMinNightWait = status === "NOT_YET_ELIGIBLE";
  const isEligible = status === "ELIGIBLE";
  // eligible_on in the future while ELIGIBLE means eligibility came
  // from an approved exception (or another early path) — eligible_on
  // then reads as the *normal* date, not a "since" date. Local-date
  // string compare is safe: both sides are YYYY-MM-DD.
  const eligibleViaException =
    isEligible &&
    (!!res?.applied_exception_id ||
      (d?.eligible_on != null && d.eligible_on > localTodayISO()));
  // Headline label for every status other than the minimum-night wait
  // and eligible — never hides a blocker explanation.
  const statusLabel = trialStatusLabel(e);

  const title =
    [e.item?.size, e.item?.product_name].filter(Boolean).join(" · ") ||
    "Mattress";

  const nightPct =
    d?.night != null && d.length_nights != null && d.length_nights > 0
      ? Math.min(100, (d.night / d.length_nights) * 100)
      : null;
  // Tick at the minimum-night threshold — a marker, not math.
  const minNightPct =
    nightPct != null &&
    d?.minimum_nights != null &&
    d.minimum_nights > 0 &&
    d.length_nights != null &&
    d.minimum_nights <= d.length_nights
      ? Math.min(100, (d.minimum_nights / d.length_nights) * 100)
      : null;

  // Same blocker set the checklist matches on: the headline action's
  // reason_code plus additional_blockers and warnings.
  const blockerCodes = [
    ...(res && res.status !== "ELIGIBLE" && res.reason_code
      ? [res.reason_code]
      : []),
    ...(res?.additional_blockers ?? []).map((b) => b.reason_code),
    ...(res?.warnings ?? []),
  ];
  const protectorMissing =
    blockerCodes.includes("PROTECTOR_MISSING") ||
    blockerCodes.includes("PROTECTOR_RETURNED");
  const summaryParts: string[] = [];
  if (res) {
    summaryParts.push(protectorMissing ? "Protector missing" : "Protector met");
  }
  if (d?.exchanges_used != null && d?.exchanges_allowed != null) {
    summaryParts.push(
      `${d.exchanges_used} of ${d.exchanges_allowed} exchanges used`
    );
  }

  const hasPolicy =
    Object.keys(e.policy?.term_sources ?? {}).length > 0 ||
    !!e.policy?.version_label;
  const hasDetails =
    d?.night != null || corrections.length > 0 || hasPolicy;

  return (
    <div
      id={`trial-item-${e.trial_item_id}`}
      className="rounded-md border border-teal-200 bg-white p-2.5"
    >
      <div className="flex items-start justify-between gap-2">
        <p className="min-w-0 truncate text-sm font-semibold text-slate-900">
          {title}
          {e.item?.unit_index != null && e.item.unit_index > 1 && (
            <span className="font-normal text-slate-500">
              {" "}
              · unit {e.item.unit_index}
            </span>
          )}
        </p>
        <div className="shrink-0 text-right">
          {d?.end_date && (
            <p className="text-xs text-slate-600">
              Trial ends {activityShortDate(d.end_date)}
            </p>
          )}
          {endingSoon && (
            <p className="mt-1 inline-block rounded-full border border-amber-300 bg-amber-50 px-2 py-0.5 text-[10px] font-medium text-amber-800">
              Ends in {d?.nights_remaining} day
              {d?.nights_remaining === 1 ? "" : "s"}
            </p>
          )}
          {fee != null && (fee.amount_cents ?? 0) > 0 && (
            <>
              <p className="mt-0.5 text-xs text-slate-700">
                Fee now: {feeSummary(fee)}
              </p>
              {fee.next_change && (
                <p className="text-xs text-slate-500">
                  drops to{" "}
                  {(fee.next_change.to_percent_bp ?? 0) === 0 &&
                  (fee.next_change.to_flat_cents ?? 0) === 0
                    ? "no fee"
                    : `${(fee.next_change.to_percent_bp ?? 0) / 100}%${
                        (fee.next_change.to_flat_cents ?? 0) > 0
                          ? ` + ${formatMoney(fee.next_change.to_flat_cents)}`
                          : ""
                      }`}
                  {fee.next_change.on
                    ? ` on ${activityShortDate(fee.next_change.on)}`
                    : ""}
                </p>
              )}
            </>
          )}
        </div>
      </div>

      {d?.night != null && (
        <div className="mt-1.5">
          <p className="text-xs text-slate-600">
            Night {d.night} of {d.length_nights}
            {(d.extension_nights ?? 0) > 0 && ` +${d.extension_nights} ext`}
          </p>
          {nightPct != null && (
            <div className="relative mt-1 h-1.5 rounded-full bg-slate-200">
              <div
                className="h-full rounded-full bg-slate-400"
                style={{ width: `${nightPct}%` }}
              />
              {minNightPct != null && (
                <div
                  className="absolute -bottom-0.5 -top-0.5 w-px bg-slate-500"
                  style={{ left: `${minNightPct}%` }}
                />
              )}
            </div>
          )}
        </div>
      )}

      {/* One eligibility line — the evaluator's headline label plus its
          explanation for any non-minimum-night status, and a fixed
          two-line form for the minimum-nights wait and eligible states. */}
      <div className="mt-1.5 flex items-start gap-1.5">
        <span
          className={`mt-1 inline-block h-2 w-2 shrink-0 rounded-full ${TRIAL_STATUS_DOT[tone]}`}
        />
        <div className="min-w-0">
          <p
            className={`text-xs font-medium ${
              e.item?.status === "EXCHANGE_IN_PROGRESS" ||
              e.item?.status === "RETURN_IN_PROGRESS"
                ? "text-teal-700"
                : tone === "red"
                ? "text-red-700"
                : tone === "amber"
                ? "text-amber-700"
                : tone === "green"
                ? "text-green-700"
                : "text-slate-600"
            }`}
          >
            {e.item?.status === "EXCHANGE_IN_PROGRESS"
              ? "Exchange in progress"
              : e.item?.status === "RETURN_IN_PROGRESS"
              ? "Return in progress"
              : isMinNightWait
              ? `Not yet ${actionNoun} eligible`
              : isEligible
              ? eligibleViaException
                ? "Eligible by approved exception"
                : `✓ ${actionKey === "RETURN" ? "Return" : "Exchange"} eligible`
              : statusLabel}
          </p>
          {isMinNightWait && (
            <p className="text-xs text-slate-500">
              {[
                d?.eligible_on
                  ? `Eligible ${activityShortDate(d.eligible_on)}`
                  : null,
                d?.days_until_eligible != null
                  ? `${d.days_until_eligible} nights to go`
                  : null,
              ]
                .filter(Boolean)
                .join(" · ")}
            </p>
          )}
          {isEligible && eligibleViaException && d?.eligible_on && (
            <p className="text-xs text-slate-500">
              Normal date {activityShortDate(d.eligible_on)}
            </p>
          )}
          {isEligible && !eligibleViaException && d?.eligible_on && (
            <p className="text-xs text-slate-500">
              Eligible since {activityShortDate(d.eligible_on)}
            </p>
          )}
          {!isMinNightWait && !isEligible && e.headline?.explanation && (
            <p className="text-xs text-slate-600">
              {e.headline.reason_code === "ACTION_IN_PROGRESS" &&
              exchangeAction?.action === "RETURN"
                ? "A return is already in progress for this mattress."
                : e.headline.explanation}
            </p>
          )}
          {(e.item?.status === "EXCHANGE_IN_PROGRESS" ||
            e.item?.status === "RETURN_IN_PROGRESS") &&
            (exchangeAction?.milestones ? (
              <ExchangeMilestoneCard
                action={exchangeAction}
                productName={e.item?.product_name}
                onChanged={() => onExchangeChanged?.()}
              />
            ) : (exchangeAction?.refund_owed_cents ?? 0) > 0 &&
              exchangeAction?.refund_recorded_at == null ? (
              // Pre-091 fallback: get_exchange_action has no milestones
              // yet, so only the plain refund line is knowable. The
              // amount is merchandise only; a taxed order refunds its
              // tax share with the payout.
              <>
                <p className="mt-1 text-xs font-medium text-amber-800">
                  Refund owed to customer: $
                  {((exchangeAction?.refund_owed_cents ?? 0) / 100).toFixed(2)}.
                  Issue it in your payment system. PillowTop will record it in a
                  later update.
                </p>
                {orderHasTax && (
                  <p className="mt-0.5 text-xs text-amber-800">
                    Tax on this item is refunded with the payout.
                  </p>
                )}
              </>
            ) : null)}
        </div>
      </div>

      {summaryParts.length > 0 && (
        <p className="mt-1 text-xs text-slate-500">{summaryParts.join(" · ")}</p>
      )}

      {d?.started_on && (
        <p className="mt-0.5 text-xs text-slate-500">
          Trial started {activityShortDate(d.started_on)}
          {canCorrectStart && e.item?.status === "ACTIVE" && (
            <>
              {" · "}
              <button
                onClick={onCorrectStart}
                className="text-brand-700 underline"
              >
                Edit
              </button>
            </>
          )}
        </p>
      )}

      {hasDetails && (
        <>
          <button
            onClick={() => setDetailsOpen((v) => !v)}
            aria-expanded={detailsOpen}
            className="mt-2 flex items-center gap-1 text-xs font-medium text-teal-700"
          >
            <span>{detailsOpen ? "▾" : "▸"}</span> View eligibility details
          </button>
          {detailsOpen && (
            <div className="mt-2 space-y-2 border-t border-slate-100 pt-2">
              {d?.night != null && <EligibilityChecklist evaluation={e} />}
              {corrections.length > 0 && (
                <div>
                  <p className="text-xs text-slate-500">
                    Start date corrected {corrections.length} time
                    {corrections.length === 1 ? "" : "s"} ·{" "}
                    <button
                      onClick={() => setCorrHistoryOpen((v) => !v)}
                      aria-expanded={corrHistoryOpen}
                      className="text-brand-700 underline"
                    >
                      View history
                    </button>
                  </p>
                  {corrHistoryOpen &&
                    corrections.map((c) => {
                      // Item-scoped rows name their mattress; pre-086
                      // journey-level rows (trial_item_id null) have no
                      // item and render without one.
                      const itemName = c.item
                        ? [c.item.size_snapshot, c.item.product_name_snapshot]
                            .filter(Boolean)
                            .join(" · ") || "Mattress"
                        : null;
                      return (
                        <p key={c.id} className="mt-1 text-xs text-slate-500">
                          {itemName && (
                            <span className="font-medium text-slate-600">
                              {itemName}:{" "}
                            </span>
                          )}
                          {c.previous_started_at ?? "unset"} →{" "}
                          {c.new_started_at} by{" "}
                          {c.corrected_by?.name ?? "Unknown"} on{" "}
                          {new Date(c.created_at).toLocaleDateString()} -{" "}
                          {c.reason}
                        </p>
                      );
                    })}
                </div>
              )}
              <PolicyWhyPanel evaluation={e} />
            </div>
          )}
        </>
      )}

      <NextActionBar
        evaluation={e}
        onAction={onAction}
        noApprovers={noApproverRequests}
        noApproversForReturn={noApproverReturnRequests}
        canStartReturn={canStartReturn}
      />
    </div>
  );
}

/** "20% + $25.00 ($359.80)" / "20% ($359.80)" / "$359.80" — display only. */
function feeSummary(fee: NonNullable<SleepTrialEvaluation["actions"]["EXCHANGE"]["fee"]>): string {
  const parts: string[] = [];
  if ((fee.percent_bp ?? 0) > 0) parts.push(`${fee.percent_bp / 100}%`);
  if ((fee.flat_cents ?? 0) > 0) parts.push(formatMoney(fee.flat_cents));
  const head = parts.length > 0 ? `${parts.join(" + ")} ` : "";
  return `${head}(${formatMoney(fee.amount_cents)})`;
}

// ============================================================
// Eligibility checklist (spec 19.2) — one line per evaluator check.
// A check shows ✗ when its reason code appears in the headline or
// additional_blockers, and ✓ otherwise. Any blocker outside the five
// named checks (fee window, approvals, missing facts, ...) is listed
// verbatim so nothing the evaluator reported is hidden.
// ============================================================

type ChecklistRow = {
  label: string;
  state: "pass" | "fail" | "warn";
  detail: string;
};

function EligibilityChecklist({ evaluation: e }: { evaluation: SleepTrialEvaluation }) {
  const res = e.actions?.[headlineAction(e)];
  const blockers = [
    ...(res && res.status !== "ELIGIBLE" && res.reason_code
      ? [
          {
            status: res.status,
            reason_code: res.reason_code,
            explanation: res.explanation,
          },
        ]
      : []),
    ...(res?.additional_blockers ?? []),
  ];
  const blockerFor = (codes: string[]) =>
    blockers.find((b) => codes.includes(b.reason_code));

  const d = e.display;
  const metOn = d?.eligible_on
    ? trialDate(d.eligible_on)
    : null;
  if (metOn) metOn.setDate(metOn.getDate() - 1);

  const rows: ChecklistRow[] = [
    {
      label: "Trial window",
      state: blockerFor(["TRIAL_EXPIRED"]) ? "fail" : "pass",
      detail:
        blockerFor(["TRIAL_EXPIRED"])?.explanation ??
        `Active (Night ${d?.night} of ${d?.length_nights})`,
    },
    {
      label: "Minimum nights",
      state: blockerFor(["MINIMUM_NIGHTS_NOT_MET"]) ? "fail" : "pass",
      detail:
        blockerFor(["MINIMUM_NIGHTS_NOT_MET"])?.explanation ??
        `Met${metOn ? ` ${metOn.toLocaleDateString()}` : ""}`,
    },
    {
      label: "Protector",
      state: blockerFor(["PROTECTOR_MISSING", "PROTECTOR_RETURNED"])
        ? "fail"
        : (res?.warnings ?? []).includes("PROTECTOR_MISSING")
        ? "warn"
        : "pass",
      detail:
        blockerFor(["PROTECTOR_MISSING", "PROTECTOR_RETURNED"])
          ?.explanation ??
        ((res?.warnings ?? []).includes("PROTECTOR_MISSING")
          ? explainSleepTrialReason("PROTECTOR_MISSING")
          : "Met"),
    },
    {
      label: "Exchanges",
      state: blockerFor(["EXCHANGE_LIMIT_REACHED"]) ? "fail" : "pass",
      detail:
        blockerFor(["EXCHANGE_LIMIT_REACHED"])?.explanation ??
        `${d?.exchanges_used ?? 0} of ${d?.exchanges_allowed ?? "?"} used`,
    },
    {
      label: "Sleep concern",
      state: blockerFor(["SLEEP_CONCERN_REQUIRED"]) ? "fail" : "pass",
      detail:
        blockerFor(["SLEEP_CONCERN_REQUIRED"])?.explanation ??
        (e.item?.has_open_concern ? "Documented" : "Met"),
    },
  ];

  // Any blocker outside the five named checks gets its own line — the
  // checklist is a straight render of headline + additional_blockers.
  const covered = new Set([
    "TRIAL_EXPIRED",
    "MINIMUM_NIGHTS_NOT_MET",
    "PROTECTOR_MISSING",
    "PROTECTOR_RETURNED",
    "EXCHANGE_LIMIT_REACHED",
    "SLEEP_CONCERN_REQUIRED",
  ]);
  for (const b of blockers) {
    if (covered.has(b.reason_code)) continue;
    covered.add(b.reason_code);
    rows.push({
      label: sleepTrialReasonLabel(b.reason_code),
      state: "fail",
      detail: b.explanation,
    });
  }

  return (
    <ul className="mt-1 space-y-0.5">
      {rows.map((r) => (
        <li key={r.label} className="flex items-start gap-2 text-xs">
          <span className="w-24 shrink-0 truncate text-slate-500">
            {r.label}
          </span>
          <span
            className={
              r.state === "pass"
                ? "text-green-600"
                : r.state === "warn"
                ? "text-amber-600"
                : "text-red-600"
            }
          >
            {r.state === "pass" ? "✓" : r.state === "warn" ? "!" : "✗"}
          </span>
          <span className="min-w-0 text-slate-700">{r.detail}</span>
        </li>
      ))}
    </ul>
  );
}

// ============================================================
// Next Action bar (spec 19.3) — primary = most relevant allowed
// action, secondaries in a row, the rest under "More". Actions with
// no backing RPC render disabled with a "Coming soon" tooltip.
// ============================================================

function NextActionBar({
  evaluation: e,
  onAction,
  noApprovers = false,
  noApproversForReturn = false,
  canStartReturn = false,
}: {
  evaluation: SleepTrialEvaluation;
  onAction: (action: string) => void;
  noApprovers?: boolean;
  noApproversForReturn?: boolean;
  canStartReturn?: boolean;
}) {
  const [moreOpen, setMoreOpen] = useState(false);
  // ADD_SLEEP_CONCERN has its own home in the Sleep Concerns header —
  // never render it in the action bar. 168: when the return result offers
  // RETURN_EXCEPTION, every older per-blocker return request action folds
  // into the single REQUEST_RETURN_EXCEPTION button.
  const returnOffersNewType =
    e.actions?.RETURN?.exception_type === "RETURN_EXCEPTION";
  const allowed = (e.allowed_ui_actions ?? [])
    .filter((a) => a !== "ADD_SLEEP_CONCERN")
    .map((a) =>
      returnOffersNewType && RETURN_REQUEST_ACTIONS.has(a)
        ? "REQUEST_RETURN_EXCEPTION"
        : a
    );
  const ordered = ACTION_PRIORITY.filter((a) => allowed.includes(a)).concat(
    allowed.filter((a) => !ACTION_PRIORITY.includes(a))
  );
  if (ordered.length === 0 && e.item?.status !== "ACTIVE") return null;

  // Spec 15.5: request actions are replaced (disabled + message) when
  // nobody can approve and the caller can't self-authorize.
  const requestBlocked = (a: string) =>
    (RETURN_REQUEST_ACTIONS.has(a) ? noApproversForReturn : noApprovers) &&
    REQUEST_ACTIONS.has(a);
  const actionTitle = (a: string, comingSoon: boolean) =>
    comingSoon
      ? "Coming soon"
      : requestBlocked(a)
      ? NO_APPROVER_MESSAGE
      : undefined;

  // Spec 20 rule: a blocked action is shown disabled with its reason when
  // the user would reasonably expect it (e.g. Start Exchange while blocked).
  const showBlockedExchange =
    e.item?.status === "ACTIVE" &&
    e.actions?.EXCHANGE?.status !== "ELIGIBLE" &&
    !ordered.includes("START_EXCHANGE");
  const showBlockedReturn =
    canStartReturn &&
    e.item?.status === "ACTIVE" &&
    e.actions?.RETURN?.status !== "ELIGIBLE" &&
    !ordered.includes("START_RETURN");

  // One allowed action renders as a plain button; otherwise everything
  // (plus the blocked action placeholders) lives under "More".
  const singleAction =
    ordered.length === 1 && !showBlockedExchange && !showBlockedReturn;
  const menuCount =
    ordered.length +
    (showBlockedExchange ? 1 : 0) +
    (showBlockedReturn ? 1 : 0);

  const btnBase =
    "rounded-md px-2.5 py-1.5 text-xs font-medium disabled:cursor-not-allowed disabled:opacity-50";

  const renderAction = (a: string, isPrimary = false) => {
    const comingSoon = COMING_SOON_ACTIONS.has(a);
    const blocked = requestBlocked(a);
    return (
      <button
        key={a}
        disabled={comingSoon || blocked}
        title={actionTitle(a, comingSoon)}
        onClick={() => {
          setMoreOpen(false);
          onAction(a);
        }}
        className={
          isPrimary
            ? `${btnBase} bg-teal-700 text-white hover:bg-teal-800`
            : `${btnBase} border border-slate-300 bg-white text-slate-700 hover:bg-slate-50`
        }
      >
        {ACTION_LABELS[a] ?? a}
      </button>
    );
  };

  return (
    <div className="mt-2 flex flex-wrap items-center gap-1.5">
      {singleAction ? (
        renderAction(ordered[0], true)
      ) : (
        menuCount > 0 && (
          <div className="relative">
            <button
              onClick={() => setMoreOpen((v) => !v)}
              aria-expanded={moreOpen}
              className={`${btnBase} border border-slate-300 bg-white text-slate-700 hover:bg-slate-50`}
            >
              More ▾
            </button>
            {moreOpen && (
              <>
                <div
                  className="fixed inset-0 z-10"
                  onClick={() => setMoreOpen(false)}
                />
                <div className="absolute left-0 z-20 mt-1 min-w-[190px] rounded-md border border-slate-200 bg-white py-1 shadow-lg">
                  {showBlockedExchange && (
                    <button
                      disabled
                      className="block w-full cursor-not-allowed px-3 py-1.5 text-left text-xs text-slate-500"
                    >
                      Start Exchange
                      <span className="block font-normal text-slate-400">
                        {e.actions?.EXCHANGE?.explanation ?? "Blocked"}
                      </span>
                    </button>
                  )}
                  {showBlockedReturn && (
                    <button
                      disabled
                      className="block w-full cursor-not-allowed px-3 py-1.5 text-left text-xs text-slate-500"
                    >
                      Start Return
                      <span className="block font-normal text-slate-400">
                        {e.actions?.RETURN?.explanation ?? "Blocked"}
                      </span>
                    </button>
                  )}
                  {ordered.map((a) => {
                    const comingSoon = COMING_SOON_ACTIONS.has(a);
                    const blocked = requestBlocked(a);
                    return (
                      <button
                        key={a}
                        disabled={comingSoon || blocked}
                        title={actionTitle(a, comingSoon)}
                        onClick={() => {
                          setMoreOpen(false);
                          onAction(a);
                        }}
                        className="block w-full px-3 py-1.5 text-left text-xs text-slate-700 hover:bg-slate-50 disabled:cursor-not-allowed disabled:opacity-50"
                      >
                        {ACTION_LABELS[a] ?? a}
                        {comingSoon && (
                          <span className="ml-1 text-slate-400">
                            - coming soon
                          </span>
                        )}
                        {blocked && (
                          <span className="block font-normal text-slate-400">
                            {NO_APPROVER_MESSAGE}
                          </span>
                        )}
                      </button>
                    );
                  })}
                </div>
              </>
            )}
          </div>
        )
      )}
    </div>
  );
}

// ============================================================
// Policy "Why?" panel (spec 19.4, collapsed by default) — each bound
// term with its source label, straight from policy.term_sources.
// ============================================================

const TERM_SECTION_LABELS: Record<string, string> = {
  trial: "Trial",
  exchange: "Exchange",
  return: "Return",
  fees: "Fees",
  protector: "Protector",
  split_king: "Split king",
  extensions: "Extensions",
  replacement: "Replacement",
  notifications: "Notifications",
};

function humanizeTermKey(key: string): string {
  const [section, ...rest] = key.split(".");
  const sectionLabel =
    TERM_SECTION_LABELS[section] ??
    section.charAt(0).toUpperCase() + section.slice(1).replace(/_/g, " ");
  const field = rest.join(" ").replace(/_/g, " ");
  return field
    ? `${sectionLabel} - ${field.charAt(0).toUpperCase()}${field.slice(1)}`
    : sectionLabel;
}

// "SAME_AS_POLICY" -> "Same as policy" — for enum-valued terms.
function humanizeToken(token: string): string {
  return token.charAt(0) + token.slice(1).toLowerCase().replace(/_/g, " ");
}

// Resolved value display for the "Why?" panel — formatting only; the value
// comes verbatim from the evaluator's policy.resolved_terms.
function termValue(terms: Record<string, unknown>, key: string): unknown {
  return key
    .split(".")
    .reduce<unknown>(
      (acc, part) =>
        acc != null && typeof acc === "object"
          ? (acc as Record<string, unknown>)[part]
          : undefined,
      terms
    );
}

function formatTermValue(key: string, value: unknown): string {
  if (value == null) return "-";
  if (typeof value === "boolean") return value ? "On" : "Off";
  if (typeof value === "number") {
    if (key.endsWith("_nights")) return `${value} nights`;
    if (key.endsWith("_days")) return `${value} days`;
    if (key.endsWith("_cents")) return formatMoney(value);
    if (key.endsWith("_bp")) return `${value / 100}%`;
    return String(value);
  }
  if (Array.isArray(value)) {
    // e.g. inspection checklist -> "Clean, no stains, No damage, ..."
    return value.map((v) => formatTermValue(key, v)).join(", ");
  }
  if (typeof value === "object") {
    // e.g. {"rule":"SAME_AS_POLICY"} -> "Same as policy"; otherwise join the
    // values rather than dumping raw JSON.
    const rec = value as Record<string, unknown>;
    if (typeof rec.rule === "string") return humanizeToken(rec.rule);
    return Object.values(rec)
      .map((v) => (typeof v === "string" ? humanizeToken(v) : String(v)))
      .join(", ");
  }
  if (typeof value === "string" && /^[A-Z0-9_]+$/.test(value)) {
    return humanizeToken(value);
  }
  return String(value);
}

function PolicyWhyPanel({ evaluation: e }: { evaluation: SleepTrialEvaluation }) {
  const [open, setOpen] = useState(false);
  const sources = e.policy?.term_sources ?? {};
  const terms = e.policy?.resolved_terms ?? {};
  const keys = Object.keys(sources).sort();
  if (keys.length === 0 && !e.policy?.version_label) return null;

  return (
    <div>
      <p className="text-xs text-slate-500">
        Policy details
        {e.policy?.version_label ? ` - ${e.policy.version_label}` : ""}
        {keys.length > 0 && (
          <>
            {" · "}
            <button
              onClick={() => setOpen((v) => !v)}
              aria-expanded={open}
              className="text-brand-700 underline"
            >
              View trial terms
            </button>
          </>
        )}
      </p>
      {open && (
        <ul className="mt-1 space-y-1.5 rounded-md bg-slate-50 p-2">
          {keys.map((k) => {
            const src = sources[k];
            const label =
              typeof src === "string"
                ? "Company policy"
                : src?.label ??
                  (src?.scope ? `${src.scope} rule` : "Override");
            return (
              <li key={k} className="text-xs">
                <div className="text-slate-600">
                  {humanizeTermKey(k)}
                </div>
                <div className="pl-3 text-slate-400">
                  {formatTermValue(k, termValue(terms, k))}: {label}
                </div>
              </li>
            );
          })}
        </ul>
      )}
    </div>
  );
}

// ============================================================
// Protector override (072) — direct owner/admin action with a
// required reason. Permanent for this item; audited server-side.
// ============================================================

function ProtectorOverrideModal({
  evaluation: e,
  onClose,
  onSaved,
}: {
  evaluation: SleepTrialEvaluation;
  onClose: () => void;
  onSaved: () => void;
}) {
  const [reason, setReason] = useState("");
  const [saving, setSaving] = useState(false);
  const [error, setError] = useState<string | null>(null);

  async function save() {
    setError(null);
    if (!reason.trim()) return;
    setSaving(true);
    try {
      await overrideSleepTrialProtector(e.trial_item_id, reason.trim());
      onSaved();
    } catch (err: any) {
      setError(err.message ?? "Failed to record override");
    } finally {
      setSaving(false);
    }
  }

  return (
    <Modal onClose={onClose} dirty={reason.trim() !== ""} saving={saving}>
      <div className="w-full max-w-sm rounded-lg border border-slate-200 bg-white p-6 shadow-lg">
        <h2 className="mb-2 text-lg font-semibold text-slate-900">
          Override protector requirement
        </h2>
        <p className="mb-3 text-sm text-slate-600">
          No qualifying mattress protector is on this order. Overriding treats
          the protector requirement as satisfied for{" "}
          {e.item?.product_name ?? "this mattress"} going forward - permanent,
          and recorded with your name and reason.
        </p>
        <textarea
          value={reason}
          onChange={(ev) => setReason(ev.target.value)}
          placeholder="Reason for the override (required) - e.g. protector purchased on a different order"
          rows={3}
          className="w-full rounded-md border border-slate-300 px-3 py-2 text-sm"
        />
        {error && (
          <p className="mt-2 rounded-md border border-red-200 bg-red-50 p-2 text-sm text-red-700">
            {error}
          </p>
        )}
        <div className="mt-4 flex gap-2">
          <button
            onClick={save}
            disabled={!reason.trim() || saving}
            className="flex-1 rounded-md bg-teal-700 px-3 py-2 text-sm font-medium text-white hover:bg-teal-800 disabled:opacity-50"
          >
            {saving ? "Saving…" : "Override requirement"}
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

// ============================================================
// ADD_NOTE — internal note on the journey (existing
// record_journey_interaction backing, sleep-trial topic).
// ============================================================

function TrialNoteModal({
  journey,
  onClose,
  onSaved,
}: {
  journey: JourneyWithDetails;
  onClose: () => void;
  onSaved: () => void;
}) {
  const [note, setNote] = useState("");
  const [saving, setSaving] = useState(false);
  const [error, setError] = useState<string | null>(null);

  async function save() {
    setError(null);
    if (!note.trim()) return;
    setSaving(true);
    try {
      await recordJourneyInteraction({
        journey_id: journey.id,
        interaction_type: "internal_note",
        summary: note.trim(),
        idempotency_key: crypto.randomUUID(),
        topic: "return_exchange",
        channel: "internal",
        direction: "internal",
        is_internal: true,
      });
      onSaved();
    } catch (err: any) {
      setError(err.message ?? "Failed to save note");
    } finally {
      setSaving(false);
    }
  }

  return (
    <Modal onClose={onClose} dirty={note.trim() !== ""} saving={saving}>
      <div className="w-full max-w-sm rounded-lg border border-slate-200 bg-white p-6 shadow-lg">
        <h2 className="mb-2 text-lg font-semibold text-slate-900">Add note</h2>
        <textarea
          value={note}
          onChange={(e) => setNote(e.target.value)}
          placeholder="Internal note about this sleep trial"
          rows={3}
          className="w-full rounded-md border border-slate-300 px-3 py-2 text-sm"
        />
        {error && (
          <p className="mt-2 rounded-md border border-red-200 bg-red-50 p-2 text-sm text-red-700">
            {error}
          </p>
        )}
        <div className="mt-4 flex gap-2">
          <button
            onClick={save}
            disabled={!note.trim() || saving}
            className="flex-1 rounded-md bg-teal-700 px-3 py-2 text-sm font-medium text-white hover:bg-teal-800 disabled:opacity-50"
          >
            {saving ? "Saving…" : "Save note"}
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

// ============================================================
// Concern card + history (source doc §76, §94)
// ============================================================

function ConcernCard({
  concern,
  issues,
  entries,
  nextFollowUp,
  expanded,
  onToggle,
  onAddUpdate,
  onChanged,
  canExchange,
}: {
  concern: SleepConcern;
  issues: SleepConcernIssue[];
  entries: SleepConcernEntry[];
  nextFollowUp: FollowUp | null;
  expanded: boolean;
  onToggle: () => void;
  onAddUpdate: () => void;
  onChanged: () => void;
  canExchange: boolean;
}) {
  const [diagnostics, setDiagnostics] = useState<SleepConcernDiagnostic[]>([]);
  const [exchangeError, setExchangeError] = useState<string | null>(null);

  // Entries arrive from the parent; diagnostics stay lazy (expanded only).
  useEffect(() => {
    if (expanded) {
      fetchSleepConcernDiagnostics(concern.id).then(setDiagnostics);
    }
  }, [expanded, concern.id, concern.updated_at]);

  const open = OPEN_CONCERN_STATUSES.includes(concern.status);
  const lastRecommendation = entries.find((e) => e.recommendation_summary);

  return (
    <div
      className={`mt-2 rounded-md border p-2 text-sm ${
        concern.status === "resolved"
          ? "border-slate-200 bg-slate-50"
          : concern.status === "exchange_requested"
          ? "border-purple-300 bg-purple-50"
          : "border-teal-300 bg-white"
      }`}
    >
      <div className="flex items-start justify-between gap-2">
        <div>
          <p className="text-xs font-semibold uppercase text-slate-600">
            {CONCERN_STATUS_LABELS[concern.status]} Sleep Concern
          </p>
          <p className="mt-0.5 text-sm font-medium text-slate-800">
            {issues.map((i) => i.issue_name).join(" · ") || "-"}
          </p>
          <p className="text-xs text-slate-500">
            Opened {activityShortDate(concern.opened_at)}
            {concern.opened_by ? ` by ${concern.opened_by.name}` : ""}
            {concern.resolved_at &&
              ` · Resolved ${activityShortDate(concern.resolved_at)}`}
          </p>
          {/* Collapsed summary block — open concerns only, and every
              line renders only when real data exists. */}
          {open && entries[0] && (
            <p className="mt-0.5 text-xs text-slate-500">
              Last update: {activityShortDate(entries[0].occurred_at)} ·{" "}
              {entries[0].created_by?.name ?? "Unknown"}
            </p>
          )}
          {lastRecommendation && (
            <p className="mt-0.5 text-xs text-slate-600">
              Last recommendation: {lastRecommendation.recommendation_summary}
            </p>
          )}
          {open && nextFollowUp && (
            <p className="mt-0.5 text-xs text-slate-500">
              Next follow-up:{" "}
              {new Date(nextFollowUp.due_at) < new Date() ? (
                <span className="text-red-600">
                  {activityShortDate(nextFollowUp.due_at)}
                </span>
              ) : (
                activityShortDate(nextFollowUp.due_at)
              )}
            </p>
          )}
          {concern.status === "resolved" && concern.resolution_summary && (
            <p className="mt-0.5 text-xs text-slate-600">
              Resolution: {concern.resolution_summary}
            </p>
          )}
          {concern.status === "exchange_requested" && (
            <p className="mt-0.5 text-xs font-medium text-purple-700">
              Customer wants an exchange. No exchange workflow exists yet -
              process it through your normal exchange procedure.
            </p>
          )}
        </div>
        <button
          onClick={onToggle}
          className="shrink-0 text-xs text-brand-600 hover:text-brand-700"
        >
          {expanded ? "Hide" : "View history"}
        </button>
      </div>

      {expanded && (
        <div className="mt-2 space-y-2 border-t border-slate-200 pt-2">
          {diagnostics.length > 0 && (
            <div className="rounded bg-slate-50 p-2">
              <p className="text-xs font-semibold uppercase text-slate-500">
                Diagnostics
              </p>
              {diagnostics.map((d) => (
                <p key={d.id} className="mt-0.5 text-xs text-slate-600">
                  {d.question_snapshot?.text ?? "Question"}:{" "}
                  <span className="font-medium">{d.response}</span>
                </p>
              ))}
            </div>
          )}
          {entries.map((e) => (
            <div key={e.id} className="rounded bg-slate-50 p-2 text-xs">
              <p className="text-slate-400">
                {new Date(e.occurred_at).toLocaleString()} ·{" "}
                {e.created_by?.name ?? "Unknown"}
                {e.entry_type === "status_change" ? " · status change" : ""}
              </p>
              {e.customer_report && (
                <p className="mt-0.5 text-slate-700">
                  Customer: {e.customer_report}
                </p>
              )}
              {e.recommendation_summary && (
                <p className="mt-0.5 text-slate-700">
                  Recommended: {e.recommendation_summary}
                </p>
              )}
              {e.employee_notes && (
                <p className="mt-0.5 text-slate-500">Note: {e.employee_notes}</p>
              )}
            </div>
          ))}
          {entries.length === 0 && (
            <p className="text-xs text-slate-500">No updates yet.</p>
          )}
        </div>
      )}

      {open && (
        <div className="mt-2 flex flex-wrap gap-2">
          <button
            onClick={onAddUpdate}
            className="rounded-md bg-teal-700 px-2 py-1 text-xs font-medium text-white hover:bg-teal-800"
          >
            Add Update
          </button>
          {canExchange && concern.status !== "exchange_requested" && (
            <button
              onClick={async () => {
                setExchangeError(null);
                try {
                  await requestConcernExchange(concern.id);
                  onChanged();
                } catch (e: any) {
                  setExchangeError(e.message ?? "Failed to request exchange");
                }
              }}
              className="rounded-md border border-purple-300 bg-white px-2 py-1 text-xs font-medium text-purple-700 hover:bg-purple-50"
            >
              Customer wants an exchange
            </button>
          )}
        </div>
      )}
      {exchangeError && (
        <p className="mt-1 text-xs text-red-600">{exchangeError}</p>
      )}
    </div>
  );
}

// ============================================================
// Start Sleep Concern modal (source doc §95)
// ============================================================

function ConcernFormModal({
  journey,
  contacts,
  existingOpen,
  onClose,
  onSaved,
}: {
  journey: JourneyWithDetails;
  contacts: CustomerContact[];
  existingOpen: SleepConcern | null;
  onClose: () => void;
  onSaved: () => void;
}) {
  const [keys] = useState(() => ({
    concern: crypto.randomUUID(),
    followUp: crypto.randomUUID(),
  }));
  const [types, setTypes] = useState<SleepConcernType[]>([]);
  const [questions, setQuestions] = useState<SleepConcernQuestion[]>([]);
  const [selected, setSelected] = useState<Map<string, string>>(new Map()); // typeId -> name
  const [answers, setAnswers] = useState<Record<string, string>>({});
  const [customerReport, setCustomerReport] = useState("");
  const [recommendation, setRecommendation] = useState("");
  const [employeeNotes, setEmployeeNotes] = useState("");
  const [contactId, setContactId] = useState("");
  const [followUpDays, setFollowUpDays] = useState("");
  const [followUpMethod, setFollowUpMethod] = useState("call");
  const [allowDuplicate, setAllowDuplicate] = useState(false);
  const [saving, setSaving] = useState(false);
  const [error, setError] = useState<string | null>(null);

  useEffect(() => {
    fetchSleepConcernConfig().then(({ types, questions }) => {
      setTypes(types);
      setQuestions(questions);
    });
  }, []);

  // Questions are seeded per concern type, so the same question can
  // exist under several selected issues. Group by identical text +
  // options and show each group once; the saved diagnostic uses the
  // first question's id and lists every sharing issue in the snapshot.
  const questionGroups = useMemo(() => {
    const ids = new Set(selected.keys());
    const relevant = questions.filter(
      (q) => q.concern_type_id === null || ids.has(q.concern_type_id)
    );
    const groups = new Map<string, SleepConcernQuestion[]>();
    for (const q of relevant) {
      const key = `${q.question_text}${JSON.stringify(q.options ?? null)}`;
      const g = groups.get(key);
      if (g) g.push(q);
      else groups.set(key, [q]);
    }
    return Array.from(groups.values());
  }, [questions, selected]);

  function toggleIssue(t: SleepConcernType) {
    setSelected((prev) => {
      const next = new Map(prev);
      if (next.has(t.id)) next.delete(t.id);
      else next.set(t.id, t.name);
      return next;
    });
  }

  async function save() {
    setError(null);
    if (selected.size === 0) return;
    setSaving(true);

    const issues: IssueInput[] = Array.from(selected.entries()).map(
      ([concern_type_id, name]) => ({ concern_type_id, name })
    );
    const diagnostics: DiagnosticInput[] = questionGroups
      .filter((g) => (answers[g[0].id] ?? "").trim() !== "")
      .map((g) => {
        const q = g[0];
        const sharedNames = g
          .map((x) =>
            x.concern_type_id
              ? selected.get(x.concern_type_id) ??
                types.find((t) => t.id === x.concern_type_id)?.name
              : undefined
          )
          .filter((n): n is string => !!n);
        return {
          question_id: q.id,
          question_snapshot: {
            text: q.question_text,
            options: q.options,
            concern_type_name: sharedNames.length
              ? sharedNames.join(", ")
              : undefined,
          },
          response: answers[q.id].trim(),
        };
      });

    const days = parseInt(followUpDays, 10);
    try {
      setError(null);
      await openSleepConcern({
        journey_id: journey.id,
        issues,
        idempotency_key: keys.concern,
        customer_report: customerReport.trim() || null,
        employee_notes: employeeNotes.trim() || null,
        recommendation: recommendation.trim() || null,
        diagnostics,
        follow_up:
          days > 0
            ? {
                due_at: new Date(Date.now() + days * 86400000).toISOString(),
                method: followUpMethod,
                idempotency_key: keys.followUp,
              }
            : null,
        contact_id: contactId || null,
        allow_duplicate: allowDuplicate,
      });
      onSaved();
    } catch (e: any) {
      const msg = e.message ?? "";
      if (msg.startsWith("existing_open_concern")) {
        setError(
          "A sleep concern is already open for this journey. Continue the existing concern, or confirm below to start a separate episode."
        );
        setAllowDuplicate(true);
      } else {
        setError(msg || "Failed to save concern");
      }
    } finally {
      setSaving(false);
    }
  }

  const formDirty =
    selected.size > 0 ||
    Object.values(answers).some((v) => v.trim() !== "") ||
    customerReport.trim() !== "" ||
    recommendation.trim() !== "" ||
    employeeNotes.trim() !== "" ||
    contactId !== "" ||
    followUpDays !== "" ||
    followUpMethod !== "call";

  return (
    <Modal onClose={onClose} dirty={formDirty} saving={saving}>
      <div className="max-h-[90vh] w-full max-w-md overflow-y-auto rounded-lg border border-slate-200 bg-white p-6 shadow-lg">
        <h2 className="mb-3 text-lg font-semibold text-slate-900">
          Start Sleep Concern
        </h2>

        {existingOpen && !allowDuplicate && (
          <p className="mb-3 rounded-md border border-amber-300 bg-amber-50 p-2 text-xs text-amber-800">
            A concern is already open for this journey - consider adding an
            update to it instead of starting a new episode.
          </p>
        )}
        {allowDuplicate && (
          <p className="mb-3 rounded-md border border-amber-300 bg-amber-50 p-2 text-xs text-amber-800">
            Saving will create a new, separate concern episode.
          </p>
        )}

        <p className="mb-1 text-xs font-medium uppercase text-slate-500">
          Issues <span className="font-normal">(select all that apply)</span>
        </p>
        <div className="mb-4 flex flex-wrap gap-1.5">
          {types.map((t) => (
            <button
              key={t.id}
              onClick={() => toggleIssue(t)}
              className={`rounded-full px-3 py-1.5 text-xs font-medium ${
                selected.has(t.id)
                  ? "bg-teal-700 text-white"
                  : "bg-slate-100 text-slate-700 hover:bg-slate-200"
              }`}
            >
              {t.name}
            </button>
          ))}
        </div>

        {questionGroups.length > 0 && (
          <div className="mb-4 space-y-3">
            <p className="text-xs font-medium uppercase text-slate-500">
              Guided questions
            </p>
            {questionGroups.map((g) => {
              const q = g[0];
              return (
              <div key={q.id}>
                <p className="text-sm text-slate-700">{q.question_text}</p>
                {q.options ? (
                  <div className="mt-1 flex flex-wrap gap-1.5">
                    {q.options.map((o) => (
                      <button
                        key={o}
                        onClick={() =>
                          setAnswers((a) => ({ ...a, [q.id]: o }))
                        }
                        className={`rounded-full px-2.5 py-1 text-xs font-medium ${
                          answers[q.id] === o
                            ? "bg-brand-600 text-white"
                            : "bg-slate-100 text-slate-700 hover:bg-slate-200"
                        }`}
                      >
                        {o}
                      </button>
                    ))}
                  </div>
                ) : (
                  <input
                    value={answers[q.id] ?? ""}
                    onChange={(e) =>
                      setAnswers((a) => ({ ...a, [q.id]: e.target.value }))
                    }
                    className="mt-1 w-full rounded-md border border-slate-300 px-2 py-1.5 text-sm"
                  />
                )}
              </div>
              );
            })}
          </div>
        )}

        <p className="mb-1 text-xs font-medium uppercase text-slate-500">
          Customer report
        </p>
        <textarea
          value={customerReport}
          onChange={(e) => setCustomerReport(e.target.value)}
          rows={2}
          placeholder="What the customer said, in their words"
          className="mb-3 w-full rounded-md border border-slate-300 px-3 py-2 text-sm"
        />

        <p className="mb-1 text-xs font-medium uppercase text-slate-500">
          Recommendation
        </p>
        <textarea
          value={recommendation}
          onChange={(e) => setRecommendation(e.target.value)}
          rows={2}
          placeholder="e.g. Rotate mattress 180°, try 7 more nights, lower-profile pillow"
          className="mb-3 w-full rounded-md border border-slate-300 px-3 py-2 text-sm"
        />

        <p className="mb-1 text-xs font-medium uppercase text-slate-500">
          Internal note <span className="font-normal">(optional)</span>
        </p>
        <textarea
          value={employeeNotes}
          onChange={(e) => setEmployeeNotes(e.target.value)}
          rows={2}
          className="mb-3 w-full rounded-md border border-slate-300 px-3 py-2 text-sm"
        />

        <div className="mb-3 grid grid-cols-2 gap-2">
          <div>
            <p className="mb-1 text-xs font-medium uppercase text-slate-500">
              Spoke with
            </p>
            <select
              value={contactId}
              onChange={(e) => setContactId(e.target.value)}
              className="w-full rounded-md border border-slate-300 bg-white px-2 py-1.5 text-sm"
            >
              <option value="">
                {journey.customer
                  ? `${journey.customer.first_name} ${journey.customer.last_name} (primary)`
                  : "Primary customer"}
              </option>
              {contacts.map((c) => (
                <option key={c.id} value={c.id}>
                  {c.name}
                  {c.role_label ? ` - ${c.role_label}` : ""}
                </option>
              ))}
            </select>
          </div>
          <div>
            <p className="mb-1 text-xs font-medium uppercase text-slate-500">
              Follow up in days
            </p>
            <div className="flex gap-1">
              <input
                type="number"
                min={0}
                value={followUpDays}
                onChange={(e) => setFollowUpDays(e.target.value)}
                placeholder="None"
                className="w-full rounded-md border border-slate-300 px-2 py-1.5 text-sm"
              />
              <select
                value={followUpMethod}
                onChange={(e) => setFollowUpMethod(e.target.value)}
                className="rounded-md border border-slate-300 bg-white px-1 py-1.5 text-sm"
              >
                <option value="call">Call</option>
                <option value="text">Text</option>
                <option value="email">Email</option>
              </select>
            </div>
          </div>
        </div>

        {error && (
          <p className="mb-3 rounded-md border border-red-200 bg-red-50 p-2 text-sm text-red-700">
            {error}
          </p>
        )}

        <div className="flex gap-2">
          <button
            onClick={save}
            disabled={selected.size === 0 || saving}
            className="flex-1 rounded-md bg-teal-700 px-3 py-2 text-sm font-medium text-white hover:bg-teal-800 disabled:opacity-50"
          >
            {saving ? "Saving…" : "Save Concern"}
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
// Add concern update (source doc §96)
// ============================================================

function ConcernEntryModal({
  concernId,
  journey,
  contacts,
  onClose,
  onSaved,
}: {
  concernId: string;
  journey: JourneyWithDetails;
  contacts: CustomerContact[];
  onClose: () => void;
  onSaved: () => void;
}) {
  const [keys] = useState(() => ({
    entry: crypto.randomUUID(),
    followUp: crypto.randomUUID(),
  }));
  const [customerReport, setCustomerReport] = useState("");
  const [recommendation, setRecommendation] = useState("");
  const [employeeNotes, setEmployeeNotes] = useState("");
  const [newStatus, setNewStatus] = useState<string>("");
  const [resolutionSummary, setResolutionSummary] = useState("");
  const [contactId, setContactId] = useState("");
  const [followUpDays, setFollowUpDays] = useState("");
  const [followUpMethod, setFollowUpMethod] = useState("call");
  const [saving, setSaving] = useState(false);
  const [error, setError] = useState<string | null>(null);

  async function save() {
    setError(null);
    if (!customerReport.trim() && !recommendation.trim() && !employeeNotes.trim() && !newStatus) return;
    setSaving(true);
    const days = parseInt(followUpDays, 10);
    try {
      await addSleepConcernEntry({
        concern_id: concernId,
        idempotency_key: keys.entry,
        customer_report: customerReport.trim() || null,
        employee_notes: employeeNotes.trim() || null,
        recommendation: recommendation.trim() || null,
        new_status: (newStatus || null) as any,
        resolution_summary:
          newStatus === "resolved" ? resolutionSummary.trim() || null : null,
        follow_up:
          days > 0
            ? {
                due_at: new Date(Date.now() + days * 86400000).toISOString(),
                method: followUpMethod,
                idempotency_key: keys.followUp,
              }
            : null,
        contact_id: contactId || null,
      });
      onSaved();
    } catch (e: any) {
      setError(e.message ?? "Failed to save update");
    } finally {
      setSaving(false);
    }
  }

  const formDirty =
    customerReport.trim() !== "" ||
    recommendation.trim() !== "" ||
    employeeNotes.trim() !== "" ||
    newStatus !== "" ||
    resolutionSummary.trim() !== "" ||
    contactId !== "" ||
    followUpDays !== "" ||
    followUpMethod !== "call";

  return (
    <Modal onClose={onClose} dirty={formDirty} saving={saving}>
      <div className="max-h-[90vh] w-full max-w-md overflow-y-auto rounded-lg border border-slate-200 bg-white p-6 shadow-lg">
        <h2 className="mb-3 text-lg font-semibold text-slate-900">
          Concern Update
        </h2>

        <p className="mb-1 text-xs font-medium uppercase text-slate-500">
          Customer report
        </p>
        <textarea
          value={customerReport}
          onChange={(e) => setCustomerReport(e.target.value)}
          rows={2}
          placeholder="What changed since the last update?"
          className="mb-3 w-full rounded-md border border-slate-300 px-3 py-2 text-sm"
        />

        <p className="mb-1 text-xs font-medium uppercase text-slate-500">
          New recommendation
        </p>
        <textarea
          value={recommendation}
          onChange={(e) => setRecommendation(e.target.value)}
          rows={2}
          placeholder="Leave blank to keep prior recommendations"
          className="mb-3 w-full rounded-md border border-slate-300 px-3 py-2 text-sm"
        />

        <p className="mb-1 text-xs font-medium uppercase text-slate-500">
          Internal note <span className="font-normal">(optional)</span>
        </p>
        <textarea
          value={employeeNotes}
          onChange={(e) => setEmployeeNotes(e.target.value)}
          rows={2}
          className="mb-3 w-full rounded-md border border-slate-300 px-3 py-2 text-sm"
        />

        <div className="mb-3 grid grid-cols-2 gap-2">
          <div>
            <p className="mb-1 text-xs font-medium uppercase text-slate-500">
              Concern status
            </p>
            <select
              value={newStatus}
              onChange={(e) => setNewStatus(e.target.value)}
              className="w-full rounded-md border border-slate-300 bg-white px-2 py-1.5 text-sm"
            >
              <option value="">No change</option>
              <option value="monitoring">Monitoring</option>
              <option value="resolved">Resolved</option>
              <option value="escalated">Escalated</option>
            </select>
          </div>
          <div>
            <p className="mb-1 text-xs font-medium uppercase text-slate-500">
              Spoke with
            </p>
            <select
              value={contactId}
              onChange={(e) => setContactId(e.target.value)}
              className="w-full rounded-md border border-slate-300 bg-white px-2 py-1.5 text-sm"
            >
              <option value="">
                {journey.customer
                  ? `${journey.customer.first_name} ${journey.customer.last_name} (primary)`
                  : "Primary customer"}
              </option>
              {contacts.map((c) => (
                <option key={c.id} value={c.id}>
                  {c.name}
                  {c.role_label ? ` - ${c.role_label}` : ""}
                </option>
              ))}
            </select>
          </div>
        </div>

        {newStatus === "resolved" && (
          <div className="mb-3">
            <p className="mb-1 text-xs font-medium uppercase text-slate-500">
              Resolution summary
            </p>
            <input
              value={resolutionSummary}
              onChange={(e) => setResolutionSummary(e.target.value)}
              placeholder="e.g. Customer reports comfort has improved"
              className="w-full rounded-md border border-slate-300 px-3 py-2 text-sm"
            />
          </div>
        )}

        <div className="mb-3 flex items-center gap-2 text-sm">
          <span className="text-slate-600">Next follow-up in</span>
          <input
            type="number"
            min={0}
            value={followUpDays}
            onChange={(e) => setFollowUpDays(e.target.value)}
            placeholder="None"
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
          </select>
        </div>

        {error && (
          <p className="mb-3 rounded-md border border-red-200 bg-red-50 p-2 text-sm text-red-700">
            {error}
          </p>
        )}

        <div className="flex gap-2">
          <button
            onClick={save}
            disabled={saving}
            className="flex-1 rounded-md bg-teal-700 px-3 py-2 text-sm font-medium text-white hover:bg-teal-800 disabled:opacity-50"
          >
            {saving ? "Saving…" : "Save Update"}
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
// Trial-start correction (source doc §65)
// ============================================================

function TrialStartCorrectionModal({
  journey,
  evaluation,
  onClose,
  onSaved,
}: {
  journey: JourneyWithDetails;
  evaluation: SleepTrialEvaluation;
  onClose: () => void;
  onSaved: () => void;
}) {
  // The entered date is this mattress's new Night 1 — the evaluator's
  // display.started_on — not the journey's delivery date.
  const currentStart = evaluation.display?.started_on ?? "";
  const title =
    [evaluation.item?.size, evaluation.item?.product_name]
      .filter(Boolean)
      .join(" · ") || "Mattress";
  const [date, setDate] = useState(currentStart);
  const [reason, setReason] = useState("");
  const [saving, setSaving] = useState(false);
  const [error, setError] = useState<string | null>(null);

  async function save() {
    setError(null);
    if (!date || !reason.trim()) return;
    setSaving(true);
    try {
      await correctTrialStart(
        journey.id,
        evaluation.trial_item_id,
        date,
        reason.trim()
      );
      onSaved();
    } catch (e: any) {
      setError(e.message ?? "Failed to correct trial start");
    } finally {
      setSaving(false);
    }
  }

  const formDirty = date !== currentStart || reason.trim() !== "";

  return (
    <Modal onClose={onClose} dirty={formDirty} saving={saving}>
      <div className="w-full max-w-sm rounded-lg border border-slate-200 bg-white p-6 shadow-lg">
        <h2 className="mb-2 text-lg font-semibold text-slate-900">
          Correct trial start date
        </h2>
        <p className="mb-3 text-sm text-slate-600">
          {title} - current start: {currentStart || "-"}. The date you enter
          is this mattress&rsquo;s New Night 1 (first night of the trial).
          The correction applies to this mattress only; it is preserved in
          history and recalculates its trial dates.
        </p>
        <input
          type="date"
          value={date}
          onChange={(e) => setDate(e.target.value)}
          className="mb-3 w-full rounded-md border border-slate-300 px-3 py-2 text-sm"
        />
        <textarea
          value={reason}
          onChange={(e) => setReason(e.target.value)}
          placeholder="Reason for correction (required)"
          rows={2}
          className="w-full rounded-md border border-slate-300 px-3 py-2 text-sm"
        />
        {error && (
          <p className="mt-2 rounded-md border border-red-200 bg-red-50 p-2 text-sm text-red-700">
            {error}
          </p>
        )}
        <div className="mt-4 flex gap-2">
          <button
            onClick={save}
            disabled={!date || !reason.trim() || saving}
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

// ============================================================
// Exception request (074). Files against the NEW exceptions table —
// the evaluator's offered exception_type decides which type is
// requested; employees never pick one. PENDING rows route to My Work
// approvers; self-authorized callers land APPROVED immediately.
// ============================================================

function ExceptionRequestModal({
  evaluation,
  exceptionType,
  action,
  canSelfAuth,
  onClose,
  onSaved,
}: {
  evaluation: SleepTrialEvaluation;
  exceptionType: string;
  action: "EXCHANGE" | "RETURN" | null;
  canSelfAuth: boolean;
  onClose: () => void;
  onSaved: () => void;
}) {
  const [reasons, setReasons] = useState<ExceptionReason[]>([]);
  const [reasonId, setReasonId] = useState("");
  const [reasonNote, setReasonNote] = useState("");
  const [nights, setNights] = useState("");
  const [feePct, setFeePct] = useState("0");
  const [saving, setSaving] = useState(false);
  const [error, setError] = useState<string | null>(null);
  // Generated once per open so a retry reuses the key (060 pattern).
  const [idempotencyKey] = useState(() => crypto.randomUUID());

  useEffect(() => {
    fetchExceptionReasons().then((r) => {
      setReasons(r);
      if (r.length > 0) setReasonId((prev) => prev || r[0].id);
    });
  }, []);

  const reason = reasons.find((r) => r.id === reasonId) ?? null;
  const noteRequired = !!reason?.requires_note || canSelfAuth;
  const res = action ? evaluation.actions?.[action] : null;

  async function save() {
    setError(null);
    if (!reasonId) {
      setError("Pick a reason");
      return;
    }
    if (noteRequired && !reasonNote.trim()) {
      setError(
        canSelfAuth && !reason?.requires_note
          ? "Self-authorized exceptions require a written note"
          : "A note is required for this reason"
      );
      return;
    }
    const requestedTerms: Record<string, unknown> = {};
    if (exceptionType === "EXTEND_TRIAL") {
      const n = Math.round(Number(nights));
      if (!Number.isFinite(n) || n <= 0) {
        setError("Enter the number of nights to extend");
        return;
      }
      requestedTerms.extension_nights = n;
    }
    if (exceptionType === "FEE_WAIVER") {
      const pct = Number(feePct || "0");
      if (!Number.isFinite(pct) || pct < 0 || pct > 100) {
        setError("Fee percent must be 0–100");
        return;
      }
      requestedTerms.fee_percent_bp = Math.round(pct * 100);
    }
    setSaving(true);
    setError(null);
    try {
      await requestTrialItemException({
        trialItemId: evaluation.trial_item_id,
        exceptionType,
        action,
        reasonCodeId: reasonId,
        reasonNote: reasonNote.trim() || null,
        requestedTerms,
        idempotencyKey,
      });
      onSaved();
    } catch (e: any) {
      setError(e.message ?? "Failed to submit request");
    } finally {
      setSaving(false);
    }
  }

  return (
    <Modal onClose={onClose} dirty={reasonNote.trim() !== ""} saving={saving}>
      <div className="w-full max-w-sm rounded-lg border border-slate-200 bg-white p-6 shadow-lg">
        <h2 className="mb-2 text-lg font-semibold text-slate-900">
          Request {exceptionPhrase(exceptionType)}
        </h2>
        <p className="mb-3 text-sm text-slate-600">
          {exceptionType === "RETURN_EXCEPTION"
            ? "Owner or admin approval is needed for this return."
            : res?.explanation ??
              (exceptionType === "EXTEND_TRIAL"
                ? `Extends the trial while it's active - currently night ${
                    evaluation.display?.night ?? "-"
                  } of ${(evaluation.display?.length_nights ?? 0) +
                    (evaluation.display?.extension_nights ?? 0)}.`
                : "")}{" "}
          {canSelfAuth
            ? "You can self-authorize - this is approved immediately and audited."
            : "An approver must approve this. Approval grants authority to proceed but does not start anything."}
        </p>

        {exceptionType === "EXTEND_TRIAL" && (
          <label className="mb-3 block text-xs text-slate-600">
            Nights to extend
            <input
              type="number"
              min={1}
              value={nights}
              onChange={(e) => setNights(e.target.value)}
              className="mt-0.5 w-full rounded-md border border-slate-300 px-2 py-1.5 text-sm"
            />
          </label>
        )}
        {exceptionType === "FEE_WAIVER" && (
          <label className="mb-3 block text-xs text-slate-600">
            Requested fee % (0 = full waiver)
            <input
              type="number"
              min={0}
              max={100}
              step="0.01"
              value={feePct}
              onChange={(e) => setFeePct(e.target.value)}
              className="mt-0.5 w-full rounded-md border border-slate-300 px-2 py-1.5 text-sm"
            />
          </label>
        )}

        <label className="block text-xs text-slate-600">
          Reason
          <select
            value={reasonId}
            onChange={(e) => setReasonId(e.target.value)}
            className="mt-0.5 w-full rounded-md border border-slate-300 px-2 py-1.5 text-sm"
          >
            {reasons.length === 0 && <option value="">Loading…</option>}
            {reasons.map((r) => (
              <option key={r.id} value={r.id}>
                {r.label}
              </option>
            ))}
          </select>
        </label>

        <textarea
          value={reasonNote}
          onChange={(e) => setReasonNote(e.target.value)}
          placeholder={
            noteRequired
              ? "Note (required)"
              : "Note (optional)"
          }
          rows={3}
          className="mt-3 w-full rounded-md border border-slate-300 px-3 py-2 text-sm"
        />
        {error && (
          <p className="mt-2 rounded-md border border-red-200 bg-red-50 p-2 text-sm text-red-700">
            {error}
          </p>
        )}
        <div className="mt-4 flex gap-2">
          <button
            onClick={save}
            disabled={!reasonId || saving}
            className="flex-1 rounded-md bg-amber-600 px-3 py-2 text-sm font-medium text-white hover:bg-amber-700 disabled:opacity-50"
          >
            {saving ? "Submitting…" : "Request approval"}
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

// ============================================================
// Exception decision (075 / spec 15.6-15.8) — approver picks
// Approve as requested / Approve with changes (whitelisted fields
// per type) / Deny (reason required). The server enforces the same
// whitelist and rejects self-decisions.
// ============================================================

type DecisionMode = "APPROVED_AS_REQUESTED" | "APPROVED_MODIFIED" | "DENIED";

function ExceptionDecisionModal({
  exception,
  evaluation,
  onClose,
  onSaved,
}: {
  exception: TrialItemException;
  evaluation: SleepTrialEvaluation | null;
  onClose: () => void;
  onSaved: () => void;
}) {
  const editable = EXCEPTION_EDITABLE_TERMS[exception.exception_type] ?? [];
  const hasEditable = editable.length > 0;
  // 169: a return exception exposes exactly two fee inputs - a percent
  // (prefilled from the policy fee) or a flat amount - instead of the
  // generic editable list. Typing one saves APPROVED_MODIFIED; leaving
  // both blank approves as requested and the policy fee applies.
  const isReturnException = exception.exception_type === "RETURN_EXCEPTION";
  const returnPolicyFee = evaluation?.actions?.RETURN?.fee ?? null;
  const returnPolicyPct =
    returnPolicyFee && returnPolicyFee.percent_bp > 0
      ? String(returnPolicyFee.percent_bp / 100)
      : "";
  const [mode, setMode] = useState<DecisionMode>("APPROVED_AS_REQUESTED");
  const [terms, setTerms] = useState<Record<string, string | boolean>>({});
  const [denialReason, setDenialReason] = useState("");
  const [note, setNote] = useState("");
  const [saving, setSaving] = useState(false);
  const [error, setError] = useState<string | null>(null);
  const [result, setResult] = useState<string | null>(null);

  function buildApprovedTerms(): Record<string, unknown> {
    const out: Record<string, unknown> = {};
    if (isReturnException) {
      const pct = (terms.return_fee_pct as string) ?? "";
      const flat = (terms.return_fee_flat as string) ?? "";
      if (pct !== "")
        out.fee_percent_bp = Math.round(Number(pct) * 100);
      if (flat !== "")
        out.fee_flat_cents = Math.round(Number(flat) * 100);
      return out;
    }
    if (editable.includes("fee_percent_bp") && terms.fee_percent_bp !== "" && terms.fee_percent_bp != null)
      out.fee_percent_bp = Math.round(Number(terms.fee_percent_bp) * 100);
    if (editable.includes("fee_flat_cents") && terms.fee_flat_cents !== "" && terms.fee_flat_cents != null)
      out.fee_flat_cents = Math.round(Number(terms.fee_flat_cents) * 100);
    if (editable.includes("fee_amount_cents") && terms.fee_amount_cents !== "" && terms.fee_amount_cents != null)
      out.fee_amount_cents = Math.round(Number(terms.fee_amount_cents) * 100);
    if (editable.includes("extension_nights") && terms.extension_nights !== "" && terms.extension_nights != null)
      out.extension_nights = Math.round(Number(terms.extension_nights));
    if (editable.includes("refund_method") && terms.refund_method)
      out.refund_method = terms.refund_method;
    if (editable.includes("exchange_only") && terms.exchange_only)
      out.exchange_only = true;
    if (editable.includes("deadline_date") && terms.deadline_date)
      out.deadline_date = terms.deadline_date;
    return out;
  }

  async function submit() {
    setError(null);
    setSaving(true);
    try {
      let decision: DecisionMode = mode;
      const approvedTerms =
        mode === "APPROVED_MODIFIED" ? buildApprovedTerms() : null;
      if (mode === "APPROVED_MODIFIED" && isReturnException) {
        const pct = (terms.return_fee_pct as string) ?? "";
        const flat = (terms.return_fee_flat as string) ?? "";
        if (pct !== "" && flat !== "") {
          setError("Enter either a percent or a flat amount, not both.");
          return;
        }
      }
      if (mode === "APPROVED_MODIFIED" && Object.keys(approvedTerms ?? {}).length === 0) {
        if (isReturnException) {
          // No fee typed: same as Approve as requested - the policy fee
          // applies and no fee terms are stored on the approval.
          decision = "APPROVED_AS_REQUESTED";
        } else {
          setError("Enter at least one changed term, or choose Approve as requested");
          return;
        }
      }
      if (mode === "DENIED" && !denialReason.trim()) {
        setError("A reason is required to deny");
        return;
      }
      const r = await decideTrialItemException({
        exceptionId: exception.id,
        decision,
        approvedTerms:
          decision === "APPROVED_MODIFIED" ? approvedTerms : null,
        denialReason: mode === "DENIED" ? denialReason.trim() : null,
        note: note.trim() || null,
      });
      if (r.status === "CONSUMED") {
        setResult("Approved and applied - the trial was extended.");
      } else if (r.status === "APPROVED") {
        setResult(
          `Approved by ${r.approver_name ?? "you"}${
            r.valid_until
              ? ` · valid until ${new Date(r.valid_until).toLocaleDateString()}`
              : ""
          }.`
        );
      } else {
        setResult("Denied.");
      }
      // Let the approver read the outcome, then refresh the workspace.
      setTimeout(onSaved, 900);
    } catch (e: any) {
      setError(e.message ?? "Failed to save the decision");
    } finally {
      setSaving(false);
    }
  }

  const requestedSummary =
    exception.exception_type === "EXTEND_TRIAL"
      ? `${(exception.requested_terms as any)?.extension_nights ?? "?"} nights`
      : null;

  return (
    <Modal onClose={onClose} dirty saving={saving}>
      <div className="w-full max-w-sm rounded-lg border border-slate-200 bg-white p-6 shadow-lg">
        <h2 className="mb-2 text-lg font-semibold text-slate-900">
          Decide: {exceptionTypeLabel(exception.exception_type)}
        </h2>
        <p className="mb-1 text-sm text-slate-600">
          Requested by {exception.requester?.name ?? "Unknown"} on{" "}
          {new Date(exception.requested_at).toLocaleDateString()}
          {exception.reason?.label ? ` · ${exception.reason.label}` : ""}
          {requestedSummary ? ` · ${requestedSummary}` : ""}
        </p>
        {exception.reason_note && (
          <p className="mb-3 text-sm text-slate-500">
            {exception.reason_note}
          </p>
        )}

        <div className="space-y-1.5 text-sm">
          <label className="flex items-center gap-2">
            <input
              type="radio"
              checked={mode === "APPROVED_AS_REQUESTED"}
              onChange={() => setMode("APPROVED_AS_REQUESTED")}
            />
            Approve as requested
          </label>
          {hasEditable && (
            <label className="flex items-center gap-2">
              <input
                type="radio"
                checked={mode === "APPROVED_MODIFIED"}
                onChange={() => setMode("APPROVED_MODIFIED")}
              />
              Approve with changes
            </label>
          )}
          <label className="flex items-center gap-2">
            <input
              type="radio"
              checked={mode === "DENIED"}
              onChange={() => setMode("DENIED")}
            />
            Deny
          </label>
        </div>

        {mode === "APPROVED_MODIFIED" && (
          <div className="mt-3 space-y-2">
            {isReturnException && (
              <>
                <label className="block text-xs text-slate-600">
                  Restocking fee %
                  <input
                    type="number"
                    min={0}
                    step="0.01"
                    value={
                      (terms.return_fee_pct as string) ??
                      (terms.return_fee_flat ? "" : returnPolicyPct)
                    }
                    onChange={(e) =>
                      setTerms({ ...terms, return_fee_pct: e.target.value })
                    }
                    className="mt-0.5 w-full rounded-md border border-slate-300 px-2 py-1.5 text-sm"
                  />
                </label>
                <label className="block text-xs text-slate-600">
                  or flat amount ($)
                  <input
                    type="number"
                    min={0}
                    step="0.01"
                    value={(terms.return_fee_flat as string) ?? ""}
                    onChange={(e) =>
                      setTerms({ ...terms, return_fee_flat: e.target.value })
                    }
                    className="mt-0.5 w-full rounded-md border border-slate-300 px-2 py-1.5 text-sm"
                  />
                </label>
              </>
            )}
            {!isReturnException && editable.includes("extension_nights") && (
              <label className="block text-xs text-slate-600">
                Extension nights
                <input
                  type="number"
                  min={1}
                  value={(terms.extension_nights as string) ?? ""}
                  onChange={(e) =>
                    setTerms({ ...terms, extension_nights: e.target.value })
                  }
                  className="mt-0.5 w-full rounded-md border border-slate-300 px-2 py-1.5 text-sm"
                />
              </label>
            )}
            {!isReturnException && editable.includes("fee_percent_bp") && (
              <label className="block text-xs text-slate-600">
                Fee % (e.g. 10 = 10%)
                <input
                  type="number"
                  min={0}
                  step="0.01"
                  value={(terms.fee_percent_bp as string) ?? ""}
                  onChange={(e) =>
                    setTerms({ ...terms, fee_percent_bp: e.target.value })
                  }
                  className="mt-0.5 w-full rounded-md border border-slate-300 px-2 py-1.5 text-sm"
                />
              </label>
            )}
            {!isReturnException && editable.includes("fee_flat_cents") && (
              <label className="block text-xs text-slate-600">
                Flat fee ($)
                <input
                  type="number"
                  min={0}
                  step="0.01"
                  value={(terms.fee_flat_cents as string) ?? ""}
                  onChange={(e) =>
                    setTerms({ ...terms, fee_flat_cents: e.target.value })
                  }
                  className="mt-0.5 w-full rounded-md border border-slate-300 px-2 py-1.5 text-sm"
                />
              </label>
            )}
            {!isReturnException && editable.includes("fee_amount_cents") && (
              <label className="block text-xs text-slate-600">
                Exact fee ($)
                <input
                  type="number"
                  min={0}
                  step="0.01"
                  value={(terms.fee_amount_cents as string) ?? ""}
                  onChange={(e) =>
                    setTerms({ ...terms, fee_amount_cents: e.target.value })
                  }
                  className="mt-0.5 w-full rounded-md border border-slate-300 px-2 py-1.5 text-sm"
                />
              </label>
            )}
            {!isReturnException && editable.includes("refund_method") && (
              <label className="block text-xs text-slate-600">
                Refund method
                <select
                  value={(terms.refund_method as string) ?? ""}
                  onChange={(e) =>
                    setTerms({ ...terms, refund_method: e.target.value })
                  }
                  className="mt-0.5 w-full rounded-md border border-slate-300 px-2 py-1.5 text-sm"
                >
                  <option value="">- unchanged -</option>
                  <option value="ORIGINAL_TENDER">Original tender</option>
                  <option value="STORE_CREDIT">Store credit</option>
                  <option value="OTHER">Other</option>
                </select>
              </label>
            )}
            {!isReturnException && editable.includes("exchange_only") && (
              <label className="flex items-center gap-2 text-xs text-slate-600">
                <input
                  type="checkbox"
                  checked={!!terms.exchange_only}
                  onChange={(e) =>
                    setTerms({ ...terms, exchange_only: e.target.checked })
                  }
                />
                Convert to exchange only (return denied)
              </label>
            )}
            {!isReturnException && editable.includes("deadline_date") && (
              <label className="block text-xs text-slate-600">
                Must complete by
                <input
                  type="date"
                  value={(terms.deadline_date as string) ?? ""}
                  onChange={(e) =>
                    setTerms({ ...terms, deadline_date: e.target.value })
                  }
                  className="mt-0.5 w-full rounded-md border border-slate-300 px-2 py-1.5 text-sm"
                />
              </label>
            )}
          </div>
        )}

        {mode === "DENIED" && (
          <textarea
            value={denialReason}
            onChange={(e) => setDenialReason(e.target.value)}
            placeholder="Reason for denying (required)"
            rows={2}
            className="mt-3 w-full rounded-md border border-slate-300 px-3 py-2 text-sm"
          />
        )}

        <textarea
          value={note}
          onChange={(e) => setNote(e.target.value)}
          placeholder="Approver note (optional)"
          rows={2}
          className="mt-3 w-full rounded-md border border-slate-300 px-3 py-2 text-sm"
        />

        {error && (
          <p className="mt-2 rounded-md border border-red-200 bg-red-50 p-2 text-sm text-red-700">
            {error}
          </p>
        )}
        {result && (
          <p className="mt-2 rounded-md border border-green-200 bg-green-50 p-2 text-sm text-green-700">
            {result}
          </p>
        )}

        <div className="mt-4 flex gap-2">
          <button
            onClick={submit}
            disabled={saving || !!result}
            className={`flex-1 rounded-md px-3 py-2 text-sm font-medium text-white disabled:opacity-50 ${
              mode === "DENIED"
                ? "bg-red-600 hover:bg-red-700"
                : "bg-teal-700 hover:bg-teal-800"
            }`}
          >
            {saving
              ? "Saving…"
              : mode === "DENIED"
              ? "Deny request"
              : "Approve"}
          </button>
          <button
            onClick={onClose}
            className="flex-1 rounded-md border border-slate-300 bg-white px-3 py-2 text-sm font-medium text-slate-700"
          >
            {result ? "Close" : "Cancel"}
          </button>
        </div>
      </div>
    </Modal>
  );
}
