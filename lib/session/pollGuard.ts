// ============================================================
// Shared poll guard — one place for "don't fetch while the tab is
// hidden" and "don't run twice inside the throttle window".
//
// Rules (one instance per poller):
//   * tick() — interval ticks, route changes, focus events: skipped
//     while the document is hidden, and skipped when the last run was
//     less than minGapMs ago (default 20 s — the visibility-refresh
//     cooldown and the My Work badge floor).
//   * onVisible() — same as tick(); named for the visibilitychange
//     call site: on becoming visible, one run unless it ran <20 s ago.
//   * force() — user-action refreshes (e.g. a "...-changed" event a
//     click just fired): bypasses the throttle but still skips while
//     hidden — the visible-refresh on return covers it.
//
// now() and isHidden() are injectable so scripts/test_poll_guard.ts
// can drive a fake clock — nothing here sleeps in real time.
// ============================================================

export const POLL_GUARD_MIN_GAP_MS = 20_000;

export type PollGuardOptions = {
  minGapMs?: number;
  now?: () => number;
  isHidden?: () => boolean;
};

export type PollGuard = {
  tick(): boolean;
  onVisible(): boolean;
  force(): boolean;
};

export function createPollGuard(
  run: () => void | Promise<unknown>,
  opts: PollGuardOptions = {}
): PollGuard {
  const minGap = opts.minGapMs ?? POLL_GUARD_MIN_GAP_MS;
  const now = opts.now ?? (() => Date.now());
  const isHidden =
    opts.isHidden ??
    (() =>
      typeof document !== "undefined" &&
      document.visibilityState === "hidden");
  let last = Number.NEGATIVE_INFINITY;

  const tryRun = (force: boolean): boolean => {
    if (isHidden()) return false;
    const t = now();
    if (!force && t - last < minGap) return false;
    last = t;
    void run();
    return true;
  };

  return {
    tick: () => tryRun(false),
    onVisible: () => tryRun(false),
    force: () => tryRun(true),
  };
}
