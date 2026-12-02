"use client";

// ============================================================
// Shared order totals block (T4a): Subtotal, delivery fee rows,
// Tax (expandable to jurisdictions), Total, Paid, Balance. All
// props arrive in whole cents; nothing here converts dollars.
//
// Provider gate: pass providerEnabled=false (company provider NONE)
// and the block renders Subtotal/Total/Paid/Balance only, exactly
// the numbers the screens showed before tax existed.
// ============================================================

import { useState } from "react";
import {
  computePricingTotals,
  formatCents,
  taxChip,
  taxRowsEnabled,
  type PricingFee,
  type PricingJurisdiction,
} from "@/lib/journeys/taxTotals";

function Row({
  label,
  children,
  strong = false,
  indent = false,
  dense = false,
}: {
  label: React.ReactNode;
  children: React.ReactNode;
  strong?: boolean;
  indent?: boolean;
  dense?: boolean;
}) {
  return (
    <div
      className={`flex items-start justify-between gap-3 ${
        dense ? "py-px text-xs" : "py-0.5 text-sm"
      }`}
    >
      <span
        className={`shrink-0 ${
          strong ? "font-semibold text-slate-900" : "text-slate-500"
        } ${indent ? "pl-4" : ""}`}
      >
        {label}
      </span>
      <span
        className={`text-right ${
          strong ? "font-semibold text-slate-900" : "text-slate-800"
        }`}
      >
        {children}
      </span>
    </div>
  );
}

export default function PricingTotals({
  subtotalCents,
  paidCents,
  returnedCents = 0,
  returnedSplit = null,
  balanceCents,
  providerEnabled,
  hasSnapshot,
  soldState,
  taxCents = null,
  taxLines = [],
  fees = [],
  status = null,
  isStale = false,
  frozen = false,
  exempt = false,
  exemptLabel = null,
  exemptedByName = null,
  onRecalculate,
  calculating = false,
  dense = false,
}: {
  subtotalCents: number;
  paidCents: number;
  // Committed/completed returns lower what is owed (returns.ts stays
  // price-based server-side; this is display only). T3b-3d: from
  // server caps this is the refund TOTAL including tax shares, so the
  // block foots (Total - Returned = Effective total).
  returnedCents?: number;
  // Merchandise vs tax split of the returned amount (from caps.returns);
  // shown as a sub-line under Returned when tax is part of it.
  returnedSplit?: { merch_cents: number; tax_cents: number } | null;
  // null hides the Balance due / Credit due rows (cancelled orders).
  balanceCents?: number | null;
  providerEnabled: boolean;
  hasSnapshot: boolean;
  soldState: boolean;
  taxCents?: number | null;
  taxLines?: PricingJurisdiction[];
  fees?: PricingFee[];
  status?: string | null;
  isStale?: boolean;
  frozen?: boolean;
  exempt?: boolean;
  exemptLabel?: string | null;
  exemptedByName?: string | null;
  // Shown on the stale chip when set; payment is never blocked on it.
  onRecalculate?: () => void;
  // T4d-2: replaces "Not calculated" while the silent first
  // calculation is in flight.
  calculating?: boolean;
  dense?: boolean;
}) {
  const [expanded, setExpanded] = useState(false);

  // Rows show for a configured provider OR an order that already has
  // a snapshot, so switching tax off later still explains amount due.
  const showTax = taxRowsEnabled(providerEnabled, hasSnapshot);
  const totals = computePricingTotals({
    subtotalCents,
    taxCents: showTax ? taxCents : 0,
    fees: showTax ? fees : [],
    paidCents,
  });
  const effectiveTotalCents = totals.totalCents - returnedCents;
  const balance =
    balanceCents === undefined
      ? effectiveTotalCents - paidCents
      : balanceCents;

  const chip =
    calculating && !hasSnapshot && !soldState
      ? ({ text: "Calculating tax...", tone: "info" } as const)
      : taxChip({
          providerEnabled: showTax,
          hasSnapshot,
          status,
          isStale,
          frozen,
          soldState,
        });

  const visibleFees = showTax ? fees : [];
  const visibleLines = showTax ? taxLines : [];
  const groups = Array.from(new Set(visibleLines.map((l) => l.group)));
  const multiGroup = groups.length > 1;

  return (
    <div>
      <Row label="Subtotal" dense={dense}>
        {formatCents(subtotalCents)}
      </Row>

      {visibleFees.map((f, i) => (
        <div key={i}>
          <Row label={f.label} dense={dense}>
            {f.chargedCents > 0 ? (
              formatCents(f.chargedCents)
            ) : (
              <span className="text-slate-500">$0.00</span>
            )}
          </Row>
          <div className={`pl-4 text-slate-500 ${dense ? "text-[11px]" : "text-xs"}`}>
            {f.waived && <p>Delivery fee waived</p>}
            {f.absorbed && <p>Delivery fee absorbed by store</p>}
            {exempt && f.chargedCents > 0 && (
              <p>(applies to exempt orders)</p>
            )}
          </div>
        </div>
      ))}

      {showTax && (
        <>
          <Row
            label={
              visibleLines.length > 0 ? (
                <button
                  type="button"
                  onClick={() => setExpanded((v) => !v)}
                  className="flex items-center gap-1 text-slate-500 hover:text-slate-700"
                >
                  <span aria-hidden>{expanded ? "▾" : "▸"}</span>
                  <span>Tax</span>
                </button>
              ) : (
                "Tax"
              )
            }
            dense={dense}
          >
            {!hasSnapshot && soldState ? (
              <span className="text-slate-400">-</span>
            ) : !hasSnapshot ? (
              <span className="text-slate-500">Not calculated</span>
            ) : (
              formatCents(totals.taxShownCents)
            )}
          </Row>

          {exempt && (
            <div className={`pl-4 text-slate-500 ${dense ? "text-[11px]" : "text-xs"}`}>
              <p>
                Tax exempt{exemptLabel ? ` (${exemptLabel})` : ""}
                {exemptedByName ? ` by ${exemptedByName}` : ""}
              </p>
            </div>
          )}

          {expanded &&
            visibleLines.map((l, i) => (
              <Row
                key={i}
                label={
                  multiGroup
                    ? `${l.name} (${l.group})`
                    : l.name
                }
                indent
                dense={dense}
              >
                <span className={dense ? "text-[11px]" : "text-xs"}>
                  {formatCents(l.cents)}
                </span>
              </Row>
            ))}

          {chip && (
            <div className={`mt-0.5 ${dense ? "text-[11px]" : "text-xs"}`}>
              <span
                className={
                  chip.tone === "warn"
                    ? "text-amber-700"
                    : chip.tone === "ok"
                      ? "text-green-700"
                      : "text-slate-500"
                }
              >
                {chip.text}
              </span>
              {(isStale || status === "NEEDS_RECALC") &&
                onRecalculate &&
                // A sold-or-later order with no snapshot predates tax
                // tracking; recalculating would write tax onto an
                // already-sold order, so only the chip shows.
                !(soldState && !hasSnapshot) && (
                <button
                  type="button"
                  onClick={onRecalculate}
                  className="ml-2 rounded border border-amber-300 bg-amber-50 px-1.5 py-0.5 font-medium text-amber-800 hover:bg-amber-100"
                >
                  Recalculate
                </button>
              )}
            </div>
          )}
        </>
      )}

      <div className={`${dense ? "my-1" : "my-1.5"} border-t border-slate-200`} />

      <Row label="Total" strong dense={dense}>
        {formatCents(totals.totalCents)}
      </Row>

      {returnedCents > 0 && (
        <>
          <Row label="Returned" dense={dense}>
            <span className="text-violet-700">
              -{formatCents(returnedCents)}
            </span>
          </Row>
          {returnedSplit && returnedSplit.tax_cents > 0 && (
            <div
              className={`pl-4 text-slate-500 ${
                dense ? "text-[11px]" : "text-xs"
              }`}
            >
              Merchandise {formatCents(returnedSplit.merch_cents)}, Tax{" "}
              {formatCents(returnedSplit.tax_cents)}
            </div>
          )}
          <Row label="Effective total" dense={dense}>
            {formatCents(effectiveTotalCents)}
          </Row>
        </>
      )}

      <Row label="Paid" dense={dense}>
        {formatCents(paidCents)}
      </Row>

      {balance !== null && balance >= 0 && (
        <Row label="Balance due" dense={dense}>
          <span className={balance > 0 ? "text-amber-600" : "text-green-600"}>
            {formatCents(balance)}
          </span>
        </Row>
      )}
      {balance !== null && balance < 0 && (
        <Row label="Credit due" dense={dense}>
          <span className="text-blue-600">{formatCents(-balance)}</span>
        </Row>
      )}
    </div>
  );
}
