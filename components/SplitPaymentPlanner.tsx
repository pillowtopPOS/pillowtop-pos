"use client";

// Small "Split payment" planner for the register: choose 2-4 payments,
// split by Equal, Percent or Dollars, give each part its own method and
// optional reference. Emits a validated plan to the parent, which
// records the parts one at a time through the existing payment path.
import { useEffect, useMemo, useRef, useState } from "react";
import {
  centsSum,
  equalSplitCents,
  parseDollarsToCents,
  percentSplitCents,
  type SplitMode,
  type SplitPart,
  splitPlanKey,
  validateSplitPlan,
} from "@/lib/payments/split";

export type SplitPlan = {
  totalCents: number;
  parts: SplitPart[];
};

export default function SplitPaymentPlanner({
  defaultTotalCents,
  methods,
  onPlan,
  maxTotalCents,
  maxLabel,
}: {
  defaultTotalCents: number;
  methods: string[];
  onPlan: (plan: SplitPlan | null) => void;
  // Cap on the amount being split: remaining balance due on the order
  // panel, order total at checkout. Typing past it shows the problem
  // line and blocks Confirm.
  maxTotalCents?: number;
  maxLabel?: string;
}) {
  const [totalRaw, setTotalRaw] = useState(
    (defaultTotalCents / 100).toFixed(2)
  );
  const [count, setCount] = useState(2);
  const [mode, setMode] = useState<SplitMode>("equal");
  const [percents, setPercents] = useState<string[]>(["50", "50"]);
  const [amounts, setAmounts] = useState<string[]>(["", ""]);
  const [partMethods, setPartMethods] = useState<string[]>(["", ""]);
  const [partRefs, setPartRefs] = useState<string[]>(["", ""]);

  const totalCents = parseDollarsToCents(totalRaw) ?? 0;

  function resize<T>(arr: T[], n: number, fill: () => T): T[] {
    return Array.from({ length: n }, (_, i) => arr[i] ?? fill());
  }

  function changeCount(n: number) {
    setCount(n);
    setPercents((p) => {
      const next = resize(p, n, () => "");
      if (n === 2 && p.join(",") === "50,50") return ["50", "50"];
      return next;
    });
    setAmounts((a) => resize(a, n, () => ""));
    setPartMethods((m) => resize(m, n, () => ""));
    setPartRefs((r) => resize(r, n, () => ""));
  }

  const percentNums = percents.map((p) => parseFloat(p) || 0);
  const dollarCents = amounts.map(parseDollarsToCents);

  const { parts: partCents, problem } = validateSplitPlan({
    totalCents,
    count,
    mode,
    percents: percentNums,
    dollarCents,
    maxCents: maxTotalCents,
    maxLabel,
  });

  const shownCents =
    mode === "equal"
      ? equalSplitCents(totalCents, count)
      : mode === "percent"
      ? percentSplitCents(totalCents, percentNums)
      : dollarCents.map((c) => c ?? 0);
  const shownSum = centsSum(shownCents);
  const remaining = totalCents - shownSum;
  const methodsMissing = partMethods.slice(0, count).some((m) => !m);

  const plan = useMemo<SplitPlan | null>(() => {
    if (!partCents || methodsMissing) return null;
    return {
      totalCents,
      parts: partCents.map((amountCents, i) => ({
        amountCents,
        method: partMethods[i],
        reference: partRefs[i] ?? "",
      })),
    };
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [totalCents, count, mode, partCents, methodsMissing, partMethods.join(","), partRefs.join(",")]);

  // Emit to the parent ONLY when the plan's inputs actually change.
  // partCents/plan are fresh objects on every render, so keying the
  // effect on them made onPlan -> parent setState -> re-render loop
  // forever (the checkout "Saving..." hang). The key is a string of the
  // values, so identical inputs short-circuit here.
  const planKey = splitPlanKey({
    totalCents,
    count,
    mode,
    partCents,
    methods: partMethods.slice(0, count),
    refs: partRefs.slice(0, count),
  });
  const lastPlanKey = useRef<string | null>(null);
  useEffect(() => {
    if (planKey === lastPlanKey.current) return;
    lastPlanKey.current = planKey;
    onPlan(plan);
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [planKey, onPlan]);

  const inputCls =
    "mt-1 w-full rounded-md border border-slate-300 px-2 py-1.5 text-sm focus:border-brand-500 focus:outline-none focus:ring-1 focus:ring-brand-500";
  const tabCls = (active: boolean) =>
    `rounded-md border px-2 py-1 text-xs font-medium ${
      active
        ? "border-brand-600 bg-brand-50 text-brand-700"
        : "border-slate-300 bg-white text-slate-600 hover:bg-slate-50"
    }`;

  return (
    <div className="mt-3 rounded-md border border-slate-200 p-3 space-y-3">
      <div className="flex items-center gap-2">
        <label className="text-xs font-medium text-slate-600 whitespace-nowrap">
          Split total
        </label>
        <input
          type="number"
          min={0}
          step="0.01"
          value={totalRaw}
          onChange={(e) => setTotalRaw(e.target.value)}
          className={inputCls}
        />
        <div className="flex gap-1">
          {[2, 3, 4].map((n) => (
            <button
              key={n}
              type="button"
              onClick={() => changeCount(n)}
              className={tabCls(count === n)}
            >
              {n}
            </button>
          ))}
        </div>
      </div>

      <div className="flex gap-1">
        {(["equal", "percent", "dollars"] as const).map((m) => (
          <button
            key={m}
            type="button"
            onClick={() => setMode(m)}
            className={tabCls(mode === m)}
          >
            {m === "equal" ? "Equal" : m === "percent" ? "Percent" : "Dollars"}
          </button>
        ))}
      </div>

      {Array.from({ length: count }, (_, i) => (
        <div
          key={i}
          className="rounded-md border border-slate-200 bg-slate-50 p-3 space-y-2"
        >
          <div className="flex items-baseline justify-between">
            <span className="text-xs font-semibold text-slate-700">
              Part {i + 1} of {count}
            </span>
            <span className="text-sm font-medium text-slate-900">
              ${((shownCents[i] ?? 0) / 100).toFixed(2)}
            </span>
          </div>
          {mode === "percent" ? (
            <div>
              <label className="block text-xs font-medium text-slate-600">
                Percent
              </label>
              <input
                type="number"
                min={0}
                step="0.01"
                value={percents[i] ?? ""}
                onChange={(e) =>
                  setPercents((p) =>
                    p.map((v, j) => (j === i ? e.target.value : v))
                  )
                }
                className={inputCls}
              />
            </div>
          ) : mode === "dollars" ? (
            <div>
              <label className="block text-xs font-medium text-slate-600">
                Amount
              </label>
              <input
                type="number"
                min={0}
                step="0.01"
                value={amounts[i] ?? ""}
                onChange={(e) =>
                  setAmounts((a) =>
                    a.map((v, j) => (j === i ? e.target.value : v))
                  )
                }
                className={inputCls}
              />
            </div>
          ) : null}
          <div>
            <label className="block text-xs font-medium text-slate-600">
              Method
            </label>
            <select
              value={partMethods[i] ?? ""}
              onChange={(e) =>
                setPartMethods((m) =>
                  m.map((v, j) => (j === i ? e.target.value : v))
                )
              }
              className={`${inputCls} w-full bg-white`}
            >
              <option value="">Select…</option>
              {methods.map((m) => (
                <option key={m} value={m}>
                  {m}
                </option>
              ))}
            </select>
          </div>
          <div>
            <label className="block text-xs font-medium text-slate-600">
              Reference (optional)
            </label>
            <input
              type="text"
              value={partRefs[i] ?? ""}
              onChange={(e) =>
                setPartRefs((r) =>
                  r.map((v, j) => (j === i ? e.target.value : v))
                )
              }
              className={inputCls}
            />
          </div>
        </div>
      ))}

      <div className="text-xs">
        {plan && !problem ? (
          <span className="font-medium text-emerald-700">
            Parts total: ${(shownSum / 100).toFixed(2)} matches the amount
          </span>
        ) : (
          <span className="font-medium text-slate-700">
            Parts total: ${(shownSum / 100).toFixed(2)}
          </span>
        )}
        {remaining !== 0 && (
          <span className="ml-2 text-amber-700">
            {remaining > 0
              ? `$${(remaining / 100).toFixed(2)} left to split`
              : `$${(-remaining / 100).toFixed(2)} over`}
          </span>
        )}
        {(problem || methodsMissing) && (
          <p className="mt-1 text-amber-700">
            {problem ?? "Choose a payment method for each part."}
          </p>
        )}
      </div>
    </div>
  );
}
