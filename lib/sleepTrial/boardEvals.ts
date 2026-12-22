// ============================================================
// P2: reuse of the Board's sleep-trial evaluations in the order panel.
// Pure module (no supabase) so scripts/test_panel_signals.ts can
// exercise it directly.
// ============================================================
import type { SleepTrialEvaluation } from "../journeys/sleepTrial.ts";

// The Board ran evaluate_sleep_trial_items for every journey it
// rendered; panel opens within this window can reuse that result.
export const BOARD_EVALS_REUSE_MS = 60_000;

// True only when the Board's evals exist for this journey
// (initialEvals !== undefined means the Board's map covered it — an
// empty list is still a covered, evaluated journey), are fresh, and
// the once-per-mount slot has not already been consumed. Every load()
// after the first — post-action refresh(), a journey.delivered_at
// re-run — must evaluate live, so callers mark the journey consumed
// on the first call regardless of the answer.
export function shouldReuseBoardEvals(
  initialEvals: SleepTrialEvaluation[] | undefined,
  initialEvalsAt: number | null | undefined,
  now: number,
  alreadyConsumed: boolean
): boolean {
  if (alreadyConsumed) return false;
  if (initialEvals === undefined || initialEvalsAt == null) return false;
  return now - initialEvalsAt < BOARD_EVALS_REUSE_MS;
}
