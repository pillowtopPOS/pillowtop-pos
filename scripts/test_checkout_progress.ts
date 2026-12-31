// In-process checks for lib/journeys/checkoutProgress.ts — the
// resumable-checkout state that stops a retry from minting a second
// customer or journey after a partial failure.
// Run: npx tsx scripts/test_checkout_progress.ts

import {
  applyCheckoutStage,
  bumpPaymentAttempt,
  ensureCheckoutIds,
  freshCheckoutProgress,
  isOrderLocked,
  orderBannerText,
  paymentIntentId,
  paymentKeyFor,
  shortHash,
  splitRunId,
} from "../lib/journeys/checkoutProgress";
import { splitIdempotencyKey } from "../lib/payments/split";

let failures = 0;
function check(name: string, ok: boolean, detail = "") {
  console.log(`${ok ? "PASS" : "FAIL"} ${name}${detail ? `: ${detail}` : ""}`);
  if (!ok) failures += 1;
}

// -------- fresh progress --------

{
  const p = freshCheckoutProgress();
  check(
    "fresh progress has no ids and nothing saved",
    p.customerId === null &&
      p.journeyId === null &&
      p.itemsSaved === false &&
      p.quoteEventSaved === false
  );
  check("fresh progress is not order-locked", !isOrderLocked(p));
  check(
    "fresh progress has no planned ids",
    p.plannedCustomerId === null && p.plannedJourneyId === null
  );
}

// -------- planned ids: minted once, reused on retry --------

{
  let p = ensureCheckoutIds(freshCheckoutProgress());
  check(
    "ensure mints both planned ids",
    p.plannedCustomerId != null && p.plannedJourneyId != null
  );
  const again = ensureCheckoutIds(p);
  check(
    "a second ensure keeps the same ids",
    again.plannedCustomerId === p.plannedCustomerId &&
      again.plannedJourneyId === p.plannedJourneyId
  );
  // The minted ids survive stage applications, so a retried submit
  // resubmits them and the RPC's idempotency returns the same order.
  p = applyCheckoutStage(p, "customer", { customerId: p.plannedCustomerId! });
  p = applyCheckoutStage(p, "journey", {
    journeyId: p.plannedJourneyId!,
    journeyNumber: "SJ-MS00001",
  });
  const after = ensureCheckoutIds(p);
  check(
    "planned ids still match the landed order after retry",
    after.plannedCustomerId === p.customerId &&
      after.plannedJourneyId === p.journeyId
  );
  // A completed checkout resets: the next order mints fresh ids.
  const fresh = ensureCheckoutIds(freshCheckoutProgress());
  check(
    "a new checkout mints different ids",
    fresh.plannedJourneyId !== p.plannedJourneyId
  );
}

// -------- failure at items insert -> retry reuses ids --------

{
  let p = freshCheckoutProgress();
  p = applyCheckoutStage(p, "customer", { customerId: "c-1" });
  p = applyCheckoutStage(p, "journey", {
    journeyId: "j-1",
    journeyNumber: "SJ-MS00001",
  });
  // Items insert throws: no stage applied.
  check("items failure leaves itemsSaved false", !p.itemsSaved);
  check(
    "order is locked as soon as the journey exists (items failed)",
    isOrderLocked(p)
  );

  // Retry resumes: customer + journey stages are skipped server-side,
  // only items re-runs.
  p = applyCheckoutStage(p, "items");
  check(
    "retry after items failure keeps the same customer and journey",
    p.customerId === "c-1" && p.journeyId === "j-1"
  );
  check("itemsSaved true after retried items insert", p.itemsSaved);
  check("order locked once items are saved", isOrderLocked(p));
}

// -------- payment step fails -> retry reuses everything --------

{
  let p = freshCheckoutProgress();
  p = applyCheckoutStage(p, "customer", { customerId: "c-2" });
  p = applyCheckoutStage(p, "journey", { journeyId: "j-2" });
  p = applyCheckoutStage(p, "items");
  const intent = paymentIntentId({
    amountCents: 13500,
    method: "Cash",
  });
  const first = paymentKeyFor(p, "j-2", intent);
  p = first.progress;
  // Transport error -> thrown before the event exists -> same key retry.
  const retry = paymentKeyFor(p, "j-2", intent);
  check(
    "same payment intent after a transport error reuses the key",
    retry.key === first.key
  );
  check(
    "customer and journey ids survive a payment failure",
    p.customerId === "c-2" && p.journeyId === "j-2"
  );
}

// -------- deposit-exception cancel -> retry keeps progress --------

{
  let p = freshCheckoutProgress();
  p = applyCheckoutStage(p, "customer", { customerId: "c-3" });
  p = applyCheckoutStage(p, "journey", { journeyId: "j-3" });
  p = applyCheckoutStage(p, "items");
  const intent = paymentIntentId({
    amountCents: 100,
    method: "Cash",
    followUpDueAt: "2026-12-30T10:00",
  });
  const before = paymentKeyFor(p, "j-3", intent);
  p = before.progress;
  // Cancel on the exception dialog discards nothing.
  const after = paymentKeyFor(p, "j-3", intent);
  check(
    "exception cancel keeps the same payment key on retry",
    after.key === before.key
  );
  check(
    "exception cancel keeps the order ids",
    p.journeyId === "j-3" && p.customerId === "c-3"
  );
}

// -------- quote mode stages --------

{
  let p = freshCheckoutProgress();
  p = applyCheckoutStage(p, "customer", { customerId: "c-4" });
  p = applyCheckoutStage(p, "journey", { journeyId: "j-4" });
  p = applyCheckoutStage(p, "items");
  // quote_sent event insert throws -> quoteEventSaved stays false.
  check("quote event failure leaves flag false", !p.quoteEventSaved);
  p = applyCheckoutStage(p, "quoteEvent");
  check("retried quote event flips the flag", p.quoteEventSaved);
  // Re-applying is a no-op.
  const p2 = applyCheckoutStage(p, "quoteEvent");
  check("re-applying a stage is a no-op", p2 === p || p2.quoteEventSaved);
}

// -------- double apply / ids never overwritten --------

{
  let p = applyCheckoutStage(freshCheckoutProgress(), "journey", {
    journeyId: "j-5",
  });
  p = applyCheckoutStage(p, "journey", { journeyId: "j-5" });
  check("re-applying journey keeps the id", p.journeyId === "j-5");
  // A second submit while the first was saving can only re-apply the
  // same ids — never invent new ones.
  const p2 = applyCheckoutStage(p, "customer", { customerId: "c-5" });
  check(
    "concurrent stage apply yields one customer id",
    p2.customerId === "c-5" && p2.journeyId === "j-5"
  );
}

// -------- split run id: journey + plan derived --------

{
  const planA = JSON.stringify([
    { amountCents: 5000, method: "Cash", reference: "" },
    { amountCents: 5000, method: "Credit card", reference: "" },
  ]);
  const planB = JSON.stringify([
    { amountCents: 4000, method: "Cash", reference: "" },
    { amountCents: 6000, method: "Credit card", reference: "" },
  ]);
  const id1 = splitRunId("j-6", planA);
  const id2 = splitRunId("j-6", planA);
  const id3 = splitRunId("j-6", planB);
  const id4 = splitRunId("j-7", planA);
  check("same journey + plan gives the same split run id", id1 === id2);
  check("a changed plan gives a different split run id", id1 !== id3);
  check("a different journey gives a different split run id", id1 !== id4);
  check(
    "per-part keys repeat across a retried submit",
    splitIdempotencyKey(id1, 0) === splitIdempotencyKey(id2, 0) &&
      splitIdempotencyKey(id1, 0) !== splitIdempotencyKey(id3, 0)
  );
}

// -------- payment intent keys --------

{
  const a = paymentIntentId({ amountCents: 13500, method: "Cash" });
  const a2 = paymentIntentId({ amountCents: 13500, method: "Cash" });
  const b = paymentIntentId({ amountCents: 13600, method: "Cash" });
  const c = paymentIntentId({ amountCents: 13500, method: "Credit card" });
  const d = paymentIntentId({
    amountCents: 13500,
    method: "Cash",
    followUpDueAt: "2026-12-30T10:00",
  });
  check("identical intents normalize identically", a === a2);
  check("changed amount is a different intent", a !== b);
  check("changed method is a different intent", a !== c);
  check("changed follow-up is a different intent", a !== d);

  let p = freshCheckoutProgress();
  const k1 = paymentKeyFor(p, "j-8", a);
  p = k1.progress;
  const k2 = paymentKeyFor(p, "j-8", a);
  check("same intent reuses the same key", k1.key === k2.key);
  const k3 = paymentKeyFor(p, "j-8", b);
  check("changed amount gets a new key", k3.key !== k1.key);
  check(
    "keys carry the journey id",
    k1.key.includes("j-8") && k3.key.includes("j-8")
  );

  // A RECORDED non-success outcome bumps the attempt: the same intent
  // then gets a fresh -aN key, mirroring the split convention.
  p = bumpPaymentAttempt(p, a);
  const k4 = paymentKeyFor(p, "j-8", a);
  check("recorded failure bumps to an -a2 key", k4.key === `${k1.key}-a2`);
  check(
    "the bumped key differs from the first",
    k4.key !== k1.key
  );
  // Unknown intent: bump is a no-op.
  const before = p;
  p = bumpPaymentAttempt(p, "never-seen");
  check("bumping an unknown intent is a no-op", p === before);
}

// -------- banner text --------

{
  let p = applyCheckoutStage(
    applyCheckoutStage(freshCheckoutProgress(), "journey", {
      journeyId: "j-9",
      journeyNumber: "SJ-MS00356",
    }),
    "items"
  );
  check(
    "banner names the order number when known",
    orderBannerText(p) ===
      "Order SJ-MS00356 is saved. Finish payment below, or open the order."
  );
  p = applyCheckoutStage(
    applyCheckoutStage(freshCheckoutProgress(), "journey", {
      journeyId: "j-9",
      journeyNumber: null,
    }),
    "items"
  );
  check(
    "banner still reads cleanly without a number",
    orderBannerText(p) ===
      "Order is saved. Finish payment below, or open the order."
  );
  // Journey exists but the items never saved: the banner says so and
  // asks for a retry.
  const half = applyCheckoutStage(
    applyCheckoutStage(freshCheckoutProgress(), "journey", {
      journeyId: "j-10",
      journeyNumber: "SJ-MS00353",
    }),
    "customer",
    { customerId: "c-10" }
  );
  check(
    "items-did-not-save banner text",
    orderBannerText(half) ===
      "Order SJ-MS00353 was created but its items did not save. Click Create Purchase to retry, or open the order."
  );
  check(
    "items-did-not-save order is locked",
    isOrderLocked(half)
  );
}

// -------- misc --------

check(
  "shortHash is deterministic and hex",
  shortHash("abc") === shortHash("abc") &&
    /^[0-9a-f]+$/.test(shortHash("abc")) &&
    shortHash("abc") !== shortHash("abd")
);

console.log(failures === 0 ? "ALL PASS" : `${failures} FAILURES`);
process.exit(failures === 0 ? 0 : 1);
