// ============================================================
// Pure logic for the m217 "needs check" short-receipt flow:
// which lines came in short, the confirm copy the finalize/receive
// modals show, and the per-line status label on the Transfer card.
// No React, no Supabase - unit tested by
// scripts/test_shortfall_alert.ts.
// ============================================================

export type ShortfallStatus =
  | "open"
  | "found"
  | "written_off"
  | "shortage_reconciled";

export type LineShortfall = {
  id: string;
  quantity: number;
  status: ShortfallStatus;
  reason: string | null;
};

export type ShortLine = {
  lineId: string;
  itemName: string;
  shipped: number;
  received: number;
  short: number;
};

/**
 * A line is untracked (quantity-only) when it carries no pick rows at
 * all — unit-tracked lines always ship with transfer_line_units rows.
 */
export function isUntrackedLine(line: {
  picks?: unknown[] | null;
}): boolean {
  return (line.picks ?? []).length === 0;
}

/**
 * Untracked lines whose received count is below the shipped count.
 * `received` maps line id -> the count the receiver entered; a missing
 * entry means the default (full shipped quantity).
 */
export function computeShortLines<
  L extends {
    id: string;
    quantity_shipped: number;
    variant?: { item_name: string } | null;
    picks?: unknown[] | null;
  }
>(lines: L[], received: Record<string, number>): ShortLine[] {
  const out: ShortLine[] = [];
  for (const line of lines) {
    if (!isUntrackedLine(line)) continue;
    const recv = received[line.id] ?? line.quantity_shipped;
    const short = line.quantity_shipped - recv;
    if (short > 0) {
      out.push({
        lineId: line.id,
        itemName: line.variant?.item_name ?? "Unknown",
        shipped: line.quantity_shipped,
        received: recv,
        short,
      });
    }
  }
  return out;
}

/**
 * Convert the receive modal's string inputs into the number map
 * computeShortLines wants. A blank or unparseable input counts as the
 * full shipped quantity — the submit-time validation reports it as an
 * error before finalize runs.
 */
export function receivedCountMap<
  L extends { id: string; quantity_shipped: number }
>(lines: L[], raw: Record<string, string>): Record<string, number> {
  const out: Record<string, number> = {};
  for (const l of lines) {
    const n = parseInt(raw[l.id] ?? "", 10);
    out[l.id] = Number.isNaN(n) ? l.quantity_shipped : n;
  }
  return out;
}

export function totalShort(shortLines: ShortLine[]): number {
  return shortLines.reduce((sum, l) => sum + l.short, 0);
}

/**
 * Stable fingerprint of the short-line set ("lineId:short|lineId:short").
 * The confirm checkbox stores the signature it was checked against —
 * if the user edits any received quantity afterward, the signature
 * changes and the stored confirmation no longer matches, so a stale
 * confirm can never carry over.
 */
export function shortSignature(shortLines: ShortLine[]): string {
  return shortLines
    .map((l) => `${l.lineId}:${l.short}`)
    .sort()
    .join("|");
}

/**
 * Advance the stored confirm signature for the CURRENT short-line set.
 * The stored value survives only while it still matches — any drift,
 * including the set going empty and later coming back to the same
 * signature, clears it to null so a stale confirm can never re-check
 * the box on its own.
 */
export function nextConfirmSig(
  stored: string | null,
  current: string
): string | null {
  return stored === current ? stored : null;
}

/** "N unit(s) will go back to Origin for check" shown above the confirm. */
export function shortfallWarningText(
  shortLines: ShortLine[],
  originName: string | null | undefined
): string {
  const n = totalShort(shortLines);
  const origin = originName ?? "the origin";
  return `${n} ${n === 1 ? "unit" : "units"} will go back to ${origin} for check`;
}

/** Checkbox label: the explicit confirmation the server requires. */
export function shortfallConfirmLabel(
  shortLines: ShortLine[],
  originName: string | null | undefined
): string {
  const n = totalShort(shortLines);
  const origin = originName ?? "the origin";
  return `Send the missing ${n === 1 ? "unit" : `${n} units`} back to ${origin} for check`;
}

/**
 * Per-line status shown on the Transfer card, mirroring how the
 * reported_* line already renders. An open hold shows "returned for
 * check" — the origin is still looking.
 */
export function shortfallStatusLabel(sf: LineShortfall): string {
  switch (sf.status) {
    case "open":
      return `${sf.quantity} returned for check`;
    case "found":
      return `${sf.quantity} found at origin`;
    case "written_off":
      return `${sf.quantity} written off${
        sf.reason ? ` (${sf.reason})` : ""
      }`;
    case "shortage_reconciled":
      return `${sf.quantity} written off by count`;
  }
}
