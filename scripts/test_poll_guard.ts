// Unit tests for lib/session/pollGuard.ts — the shared hidden-pause
// and throttle logic used by every background poller.
// Run: node scripts/test_poll_guard.ts
import {
  createPollGuard,
  POLL_GUARD_MIN_GAP_MS,
} from "../lib/session/pollGuard.ts";

let failures = 0;
function check(name: string, actual: unknown, expected: unknown) {
  const ok = JSON.stringify(actual) === JSON.stringify(expected);
  if (!ok) failures++;
  console.log(
    `${ok ? "PASS" : "FAIL"} ${name}${ok ? "" : ` — got ${JSON.stringify(actual)}, want ${JSON.stringify(expected)}`}`
  );
}

// Fake clock + visibility: tests drive both directly, no real sleeps.
let t = 1_000_000;
let hidden = false;
let runs = 0;
const guard = createPollGuard(() => {
  runs += 1;
  return Promise.resolve();
}, { now: () => t, isHidden: () => hidden });

// --- first run always fires ---
check("first tick runs", guard.tick(), true);
check("first tick counted", runs, 1);

// --- throttle: second tick inside the gap is skipped ---
t += POLL_GUARD_MIN_GAP_MS - 1;
check("tick inside 20 s skipped", guard.tick(), false);
check("still one run", runs, 1);

// --- interval respected: past the gap it runs ---
t += 2;
check("tick after 20 s runs", guard.tick(), true);
check("second run counted", runs, 2);

// --- hidden: everything pauses ---
hidden = true;
t += POLL_GUARD_MIN_GAP_MS + 1;
check("hidden tick skipped", guard.tick(), false);
check("hidden onVisible skipped", guard.onVisible(), false);
check("hidden force skipped", guard.force(), false);
check("no runs while hidden", runs, 2);

// --- becoming visible: runs once, but not if it just ran ---
hidden = false;
t += 1; // last run was >20 s ago
check("visible runs once", guard.onVisible(), true);
check("visible run counted", runs, 3);
check("immediate second onVisible throttled", guard.onVisible(), false);

// --- throttle also binds repeated focus/route ticks ---
t += 5_000;
check("focus tick throttled", guard.tick(), false);
t += POLL_GUARD_MIN_GAP_MS;
check("tick after full gap runs", guard.tick(), true);

// --- force bypasses the throttle (user-action refresh) ---
t += 1_000; // inside the gap
check("force runs inside gap", guard.force(), true);
check("force run counted", runs, 5);
// ...and force re-arms the throttle for the next tick.
check("tick right after force throttled", guard.tick(), false);

// --- custom minGap is honored ---
t += POLL_GUARD_MIN_GAP_MS + 1;
let slowRuns = 0;
const slow = createPollGuard(() => {
  slowRuns += 1;
}, { now: () => t, isHidden: () => hidden, minGapMs: 90_000 });
check("90 s guard first tick", slow.tick(), true);
t += POLL_GUARD_MIN_GAP_MS; // 20 s — inside the 90 s gap
check("90 s guard tick at 20 s skipped", slow.tick(), false);
t += 70_000; // now past 90 s
check("90 s guard tick at 90 s runs", slow.tick(), true);
check("90 s guard run count", slowRuns, 2);

console.log(failures === 0 ? "\nAll tests passed." : `\n${failures} FAILURES`);
process.exit(failures === 0 ? 0 : 1);
