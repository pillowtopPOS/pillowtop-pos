import { createClient } from "@/lib/supabase/client";
import { fetchCurrentEmployee, type Employee, type Store } from "@/lib/journeys/queries";
import type { Product } from "@/lib/inventory/queries";
import type { ShortfallAlertState } from "@/lib/transfers/shortfallAlert";

export type TransferRequestWithDetails = {
  id: string;
  origin_location_id: string;
  destination_location_id: string;
  variant_id: string;
  quantity: number;
  source_type: string;
  source_reference_id: string | null;
  request_group_id: string | null;
  status: string;
  requested_by: string | null;
  approved_by: string | null;
  approved_at: string | null;
  transfer_id: string | null;
  created_at: string;
  origin: { id: string; name: string } | null;
  destination: { id: string; name: string; transfer_schedule_day?: number | null } | null;
  variant: { id: string; item_name: string } | null;
  requester: { id: string; name: string } | null;
  approver: { id: string; name: string } | null;
  // journey_mismatch requests: the order this request sources for.
  journey_number?: string | null;
};

export type TransferWithDetails = {
  id: string;
  reference_code: string | null;
  origin_location_id: string;
  destination_location_id: string;
  status: string;
  scheduled_date: string;
  created_at: string;
  in_transit_at: string | null;
  finalized_at: string | null;
  finalized_by: string | null;
  cancelled_at?: string | null;
  cancelled_by_name?: string | null;
  cancel_reason?: string | null;
  origin: { id: string; name: string } | null;
  destination: { id: string; name: string; transfer_schedule_day?: number | null } | null;
  line_items: TransferLineItem[];
};

export type TransferLineItem = {
  id: string;
  transfer_id: string;
  variant_id: string;
  quantity_requested: number;
  quantity_shipped: number;
  quantity_received: number;
  reported_quantity_received: number | null;
  reported_reason: string | null;
  reported_note: string | null;
  reported_by: string | null;
  reported_at: string | null;
  reporter: { id: string; name: string } | null;
  variant: { id: string; item_name: string } | null;
  picks?: { unit_id: string; unit_number: number; picked_requirement_id: string | null; received_at: string | null; missing_at: string | null }[];
  shortfalls?: {
    id: string;
    quantity: number;
    status: "open" | "found" | "written_off" | "shortage_reconciled";
    reason: string | null;
  }[];
};

export type OverstockSuggestion = {
  store_id: string;
  store_name: string;
  variant_id: string;
  item_name: string;
  ats: number;
  target_quantity: number;
  excess: number;
};

export type RestockCandidate = {
  store_id: string;
  store_name: string;
  variant_id: string;
  item_name: string;
  sku: string | null;
  par_level_id: string;
  reorder_point: number;
  target_quantity: number;
  ats: number;
  suggested: number;
};

export type RestockGenerationMode = "automatic" | "manual";

export async function fetchTransferRequests(
  status?: string
): Promise<TransferRequestWithDetails[]> {
  const supabase = createClient();
  let query = (supabase as any)
    .from("transfer_requests")
    .select(
      `*,
      origin:stores!origin_location_id ( id, name ),
      destination:stores!destination_location_id ( id, name, transfer_schedule_day ),
      variant:products!variant_id ( id, item_name ),
      requester:employees!requested_by ( id, name ),
      approver:employees!approved_by ( id, name )`
    )
    .order("created_at", { ascending: false });
  if (status) query = query.eq("status", status);
  const { data, error } = await query;
  if (error) {
    console.error("fetchTransferRequests error", error);
    return [];
  }
  const rows = (data as unknown as TransferRequestWithDetails[]) ?? [];

  // The products embed is null for roles that cannot read products directly
  // (sales). Backfill names through products_public, the read path those
  // roles already use, without granting new access.
  const missingVariantIds = Array.from(
    new Set(
      rows
        .filter((r) => r.variant_id && !r.variant)
        .map((r) => r.variant_id as string)
    )
  );
  if (missingVariantIds.length > 0) {
    const { data: publicProducts, error: publicError } = await (
      supabase as any
    )
      .from("products_public")
      .select("id, item_name")
      .in("id", missingVariantIds);
    if (publicError) {
      console.error("fetchTransferRequests product names error", publicError);
    } else {
      const nameById = new Map<string, string>(
        ((publicProducts as any[]) ?? []).map((p) => [p.id, p.item_name])
      );
      for (const r of rows) {
        if (r.variant_id && !r.variant) {
          const itemName = nameById.get(r.variant_id);
          if (itemName) r.variant = { id: r.variant_id, item_name: itemName };
        }
      }
    }
  }

  // journey_mismatch requests point at a sleep_journeys row via
  // source_reference_id (no FK — the column is polymorphic), so pull the
  // order numbers in a second batched read.
  const journeyIds = Array.from(
    new Set(
      rows
        .filter((r) => r.source_type === "journey_mismatch" && r.source_reference_id)
        .map((r) => r.source_reference_id as string)
    )
  );
  if (journeyIds.length === 0) return rows;

  const { data: journeys, error: journeyError } = await (supabase as any)
    .from("sleep_journeys")
    .select("id, journey_number")
    .in("id", journeyIds);
  if (journeyError) {
    console.error("fetchTransferRequests journey numbers error", journeyError);
    return rows;
  }
  const numberById = new Map<string, string | null>(
    ((journeys as any[]) ?? []).map((j) => [j.id, j.journey_number ?? null])
  );
  return rows.map((r) =>
    r.source_type === "journey_mismatch" && r.source_reference_id
      ? { ...r, journey_number: numberById.get(r.source_reference_id) ?? null }
      : r
  );
}

export async function fetchTransfers(
  status?: string
): Promise<TransferWithDetails[]> {
  const supabase = createClient();
  let query = (supabase as any)
    .from("transfers")
    .select(
      `*,
      origin:stores!origin_location_id ( id, name ),
      destination:stores!destination_location_id ( id, name, transfer_schedule_day ),
      line_items:transfer_line_items!transfer_id (
        id, transfer_id, variant_id, quantity_requested, quantity_shipped, quantity_received,
        reported_quantity_received, reported_reason, reported_note, reported_by, reported_at,
        reporter:employees!reported_by ( id, name ),
        variant:products!variant_id ( id, item_name ),
        picks:transfer_line_units ( unit_id, unit_number, picked_requirement_id, received_at, missing_at ),
        shortfalls:transfer_shortfalls ( id, quantity, status, reason )
      )`
    )
    .order("created_at", { ascending: false });
  if (status) query = query.eq("status", status);
  const { data, error } = await query;
  if (error) {
    console.error("fetchTransfers error", error);
    return [];
  }
  const rows = (data as unknown as TransferWithDetails[]) ?? [];

  // Cancellation reason/actor live only in audit_events (migration 118);
  // pull them for cancelled rows so the list can show who cancelled and why.
  const cancelledIds = rows
    .filter((t) => t.status === "cancelled")
    .map((t) => t.id);
  if (cancelledIds.length === 0) return rows;

  const { data: events, error: auditError } = await (supabase as any)
    .from("audit_events")
    .select(
      "entity_id, occurred_at, after, actor:employees!actor_employee_id ( id, name )"
    )
    .eq("event_type", "TRANSFER_CANCELLED")
    .in("entity_id", cancelledIds)
    .order("occurred_at", { ascending: false });
  if (auditError) {
    console.error("fetchTransfers audit_events error", auditError);
    return rows;
  }

  const byTransfer = new Map<
    string,
    { at: string; by: string | null; reason: string | null }
  >();
  for (const ev of (events as any[]) ?? []) {
    if (byTransfer.has(ev.entity_id)) continue;
    byTransfer.set(ev.entity_id, {
      at: ev.occurred_at,
      by: ev.actor?.name ?? null,
      reason: ev.after?.reason ?? null,
    });
  }
  return rows.map((t) => {
    const c = byTransfer.get(t.id);
    return c
      ? {
          ...t,
          cancelled_at: c.at,
          cancelled_by_name: c.by,
          cancel_reason: c.reason,
        }
      : t;
  });
}

async function insertTransferRequest(payload: {
  origin_location_id: string;
  destination_location_id: string;
  variant_id: string;
  quantity: number;
  source_type: "manual" | "manager_requested";
  source_reference_id?: string | null;
  request_group_id?: string | null;
}) {
  const supabase = createClient();
  const {
    data: { session },
  } = await supabase.auth.getSession();
  if (!session?.user) throw new Error("Not authenticated");

  const employee = await fetchCurrentEmployee();
  if (!employee) throw new Error("Employee record not found");

  // Validate origin has enough available Prime stock before creating the request.
  const [
    { data: position },
    { data: store },
    { data: product },
  ] = await Promise.all([
    (supabase as any)
      .from("inventory_positions_public")
      .select("ats")
      .eq("variant_id", payload.variant_id)
      .eq("location_id", payload.origin_location_id)
      .eq("disposition", "Prime")
      .is("sublocation_id", null)
      .maybeSingle(),
    (supabase as any)
      .from("stores")
      .select("name")
      .eq("id", payload.origin_location_id)
      .maybeSingle(),
    (supabase as any)
      .from("products")
      .select("item_name")
      .eq("id", payload.variant_id)
      .maybeSingle(),
  ]);

  const available = position?.ats ?? 0;
  if (payload.quantity > available) {
    throw new Error(
      `Origin "${store?.name ?? payload.origin_location_id}" only has ${available} units of "${
        product?.item_name ?? payload.variant_id
      }" available; requested ${payload.quantity}.`
    );
  }

  const { error } = await (supabase as any).from("transfer_requests").insert({
    origin_location_id: payload.origin_location_id,
    destination_location_id: payload.destination_location_id,
    variant_id: payload.variant_id,
    quantity: payload.quantity,
    source_type: payload.source_type,
    source_reference_id: payload.source_reference_id ?? null,
    status: "pending_approval",
    requested_by: employee.id,
    approved_by: null,
    approved_at: null,
    transfer_id: null,
    request_group_id: payload.request_group_id ?? null,
  });

  if (error) throw new Error(error.message);
}

export async function createManualTransferRequest(payload: {
  origin_location_id: string;
  destination_location_id: string;
  variant_id: string;
  quantity: number;
  request_group_id?: string | null;
}) {
  await insertTransferRequest({ ...payload, source_type: "manual" });
}

export async function createRestockTransferRequest(payload: {
  origin_location_id: string;
  destination_location_id: string;
  variant_id: string;
  quantity: number;
  source_reference_id?: string | null;
}) {
  await insertTransferRequest({ ...payload, source_type: "manager_requested" });
}

export async function approveTransferRequest(requestId: string) {
  const supabase = createClient();
  const employee = await fetchCurrentEmployee();
  if (!employee) throw new Error("Employee record not found");

  const { error } = await (supabase as any).rpc("approve_transfer_request", {
    p_request_id: requestId,
    p_employee_id: employee.id,
  });
  if (error) throw new Error(error.message);
}

export async function rejectTransferRequest(requestId: string) {
  const supabase = createClient();
  const employee = await fetchCurrentEmployee();
  if (!employee) throw new Error("Employee record not found");

  const { error } = await (supabase as any).rpc("reject_transfer_request", {
    p_request_id: requestId,
    p_employee_id: employee.id,
  });
  if (error) throw new Error(error.message);
}

export async function cancelTransferRequest(requestId: string) {
  const supabase = createClient();
  const employee = await fetchCurrentEmployee();
  if (!employee) throw new Error("Employee record not found");

  const { error } = await (supabase as any).rpc("cancel_transfer_request", {
    p_request_id: requestId,
    p_employee_id: employee.id,
  });
  if (error) throw new Error(error.message);
}

// Manual, on-demand consolidation run (owner/admin only, enforced server-side).
// Runs the same logic as the daily cron but bypasses the once-per-day guard.
export async function runTransferConsolidationNow() {
  const supabase = createClient();
  const employee = await fetchCurrentEmployee();
  if (!employee) throw new Error("Employee record not found");

  const { error } = await (supabase as any).rpc("run_transfer_consolidation_now", {
    p_employee_id: employee.id,
  });
  if (error) throw new Error(error.message);
}

// When consolidation last actually ran — cron_state.updated_at for the
// 'transfers' task (stamped by both the daily job and manual runs).
export async function fetchTransferConsolidationLastRun(): Promise<string | null> {
  const supabase = createClient();
  const { data, error } = await supabase
    .from("cron_state")
    .select("updated_at")
    .eq("task_name", "transfers")
    .maybeSingle();
  if (error) throw new Error(error.message);
  return (data as { updated_at: string } | null)?.updated_at ?? null;
}

// Expedite: convert one approved, unconsolidated request into a real transfer
// for a chosen scheduled date, ignoring the destination store's schedule day.
// The store's local business date (stores.timezone -> companies.
// business_timezone), used to prefill/bound the Expedite date picker so
// the browser's own timezone can't disagree with the server's check.
export async function fetchBusinessToday(
  locationId: string | null
): Promise<string | null> {
  if (!locationId) return null;
  const supabase = createClient();
  const { data, error } = await (supabase as any).rpc("business_today", {
    p_store_id: locationId,
  });
  if (error) return null;
  return (data as string | null) ?? null;
}

export async function expediteTransferRequest(requestId: string, scheduledDate: string) {
  const supabase = createClient();
  const employee = await fetchCurrentEmployee();
  if (!employee) throw new Error("Employee record not found");

  const { error } = await (supabase as any).rpc("expedite_transfer_request", {
    p_request_id: requestId,
    p_employee_id: employee.id,
    p_scheduled_date: scheduledDate,
  });
  if (error) throw new Error(error.message);
}

// Edit a pending request's quantity (warehouse/owner/admin only, enforced
// server-side; re-validated against real origin availability).
export async function updateTransferRequestQuantity(requestId: string, quantity: number) {
  const supabase = createClient();
  const employee = await fetchCurrentEmployee();
  if (!employee) throw new Error("Employee record not found");

  const { error } = await (supabase as any).rpc("update_transfer_request_quantity", {
    p_request_id: requestId,
    p_employee_id: employee.id,
    p_new_quantity: quantity,
  });
  if (error) throw new Error(error.message);
}

// Expedite a whole request group: one transfer with all members as line
// items, atomically, for a chosen scheduled date.
export async function expediteTransferRequestGroup(groupId: string, scheduledDate: string) {
  const supabase = createClient();
  const employee = await fetchCurrentEmployee();
  if (!employee) throw new Error("Employee record not found");

  const { error } = await (supabase as any).rpc("expedite_transfer_request_group", {
    p_group_id: groupId,
    p_employee_id: employee.id,
    p_scheduled_date: scheduledDate,
  });
  if (error) throw new Error(error.message);
}

export async function markTransferInTransit(
  transferId: string,
  shipped?: Record<string, number>,
  unitPicks?: { line_item_id: string; unit_ids: string[] }[]
) {
  const supabase = createClient();
  const employee = await fetchCurrentEmployee();
  if (!employee) throw new Error("Employee record not found");

  const { error } = await (supabase as any).rpc("mark_transfer_in_transit", {
    p_transfer_id: transferId,
    p_employee_id: employee.id,
    p_shipped: shipped ?? null,
    p_unit_picks: unitPicks ?? null,
  });
  if (error) throw new Error(error.message);
}

// ---- S4b-1: unit picking for the ship screen -------------------------------

export type ShipUnitCandidate = {
  unit_id: string;
  unit_number: number;
  status: string;
  is_order_bound: boolean;
  journey_id: string | null;
};

export type ShipLinePreview = {
  line_item_id: string;
  variant_id: string;
  quantity_requested: number;
  candidates: ShipUnitCandidate[];
  auto_pick: string[];
  shortfall: number;
};

export type ShipPreview = {
  transfer_id: string;
  status: string;
  lines: ShipLinePreview[];
};

export type ShipPick = {
  line_item_id: string;
  unit_ids: string[];
};

export async function previewTransferUnits(
  transferId: string
): Promise<ShipPreview> {
  const supabase = createClient();
  const { data, error } = await (supabase as any).rpc(
    "preview_transfer_units",
    { p_transfer_id: transferId }
  );
  if (error) throw new Error(error.message);
  return data as ShipPreview;
}

export async function pickTransferUnits(
  transferId: string,
  picks: ShipPick[]
) {
  const supabase = createClient();
  const employee = await fetchCurrentEmployee();
  if (!employee) throw new Error("Employee record not found");

  const { error } = await (supabase as any).rpc("pick_transfer_units", {
    p_transfer_id: transferId,
    p_picks: picks,
    p_employee_id: employee.id,
  });
  if (error) throw new Error(error.message);
}

export type ScannedUnit = {
  id: string;
  unit_number: number;
  product_id: string;
  location_id: string | null;
  status: string;
  disposition: string | null;
};

// Scan-time lookup: the unit row plus the id of any transfer it is already
// picked onto (unresolved pick rows only). openTransferId is best-effort —
// a failed secondary read does not block the scan.
export async function lookupScannableUnit(
  unitNumber: number
): Promise<{ unit: ScannedUnit | null; openTransferId: string | null }> {
  const supabase = createClient();
  const [unitRes, openRes] = await Promise.all([
    (supabase as any)
      .from("units")
      .select("id, unit_number, product_id, location_id, status, disposition")
      .eq("unit_number", unitNumber)
      .maybeSingle(),
    (supabase as any)
      .from("transfer_line_units")
      .select("transfer_id")
      .eq("unit_number", unitNumber)
      .is("received_at", null)
      .is("missing_at", null)
      .limit(1)
      .maybeSingle(),
  ]);
  if (unitRes.error) throw new Error(unitRes.error.message);
  return {
    unit: (unitRes.data as ScannedUnit | null) ?? null,
    openTransferId: openRes.error
      ? null
      : ((openRes.data as { transfer_id: string } | null)?.transfer_id ?? null),
  };
}

export type FinalizeTransferResult = {
  received_unit_ids: string[];
  unit_numbers: number[];
  assignments: {
    unit_id: string;
    unit_number: number;
    journey_id: string;
    journey_number: string | null;
    customer_name: string | null;
    requirement_id: string;
  }[];
  missing_units: {
    unit_id: string;
    unit_number: number;
    transfer_line_item_id: string;
    variant_id: string;
    reason?: string | null;
  }[];
  assign_failed: boolean;
};

export type UnitReceiptEntry = {
  line_item_id: string;
  received_unit_ids?: string[];
  missing_unit_ids?: string[];
  received_unit_numbers?: number[];
  missing_unit_numbers?: number[];
  missing_reason?: string | null;
};

export async function finalizeTransfer(
  transferId: string,
  received: Record<string, number>,
  unitReceipts?: UnitReceiptEntry[],
  confirmShort?: boolean
): Promise<FinalizeTransferResult> {
  const supabase = createClient();
  const employee = await fetchCurrentEmployee();
  if (!employee) throw new Error("Employee record not found");

  const { data, error } = await (supabase as any).rpc("finalize_transfer", {
    p_transfer_id: transferId,
    p_received: received,
    p_employee_id: employee.id,
    p_unit_receipts: unitReceipts ?? null,
    p_confirm_short: confirmShort ?? false,
  });
  if (error) throw new Error(error.message);
  return (data ?? {
    received_unit_ids: [],
    unit_numbers: [],
    assignments: [],
    missing_units: [],
    assign_failed: false,
  }) as FinalizeTransferResult;
}

/**
 * Open "needs check" shortfalls at the origin stores the caller can
 * see (m217). Powers the TransferShortfallAlert pop-up.
 */
export async function fetchOriginShortfallAlert(
  storeId: string | null
): Promise<ShortfallAlertState> {
  const supabase = createClient();
  const { data, error } = await (supabase as any).rpc(
    "get_origin_shortfall_alert",
    { p_store_id: storeId }
  );
  if (error) throw new Error(error.message);
  return (data ?? {
    eligible: false,
    store_id: storeId,
    items: [],
    count: 0,
  }) as ShortfallAlertState;
}

/**
 * Resolve an open shortfall: 'found' releases the hold back to
 * sellable stock; 'not_found' writes it off (reason required).
 */
export async function resolveTransferShortfall(
  shortfallId: string,
  outcome: "found" | "not_found",
  reason?: string
): Promise<{ shortfall_id: string; status: string; written_off_quantity: number }> {
  const supabase = createClient();
  const employee = await fetchCurrentEmployee();
  if (!employee) throw new Error("Employee record not found");
  const { data, error } = await (supabase as any).rpc(
    "resolve_transfer_shortfall",
    {
      p_shortfall_id: shortfallId,
      p_outcome: outcome,
      p_reason: reason ?? null,
      p_employee_id: employee.id,
    }
  );
  if (error) throw new Error(error.message);
  return data as {
    shortfall_id: string;
    status: string;
    written_off_quantity: number;
  };
}

export type ReceiptLineReport = {
  line_item_id: string;
  quantity_received: number;
  reason: "missing" | "damaged" | "wrong_item" | "other" | null;
  note: string | null;
};

export async function confirmTransferReceipt(
  transferId: string,
  reports: ReceiptLineReport[]
) {
  const supabase = createClient();
  const employee = await fetchCurrentEmployee();
  if (!employee) throw new Error("Employee record not found");

  const { error } = await (supabase as any).rpc("confirm_transfer_receipt", {
    p_transfer_id: transferId,
    p_employee_id: employee.id,
    p_line_reports: reports,
  });
  if (error) throw new Error(error.message);
}

// Net unclaimed units still on the truck, per variant per destination, for
// transfers currently in_transit. Read-only, batched for all variants once.
//
// Claim rule: units already promised to customer orders do not count as
// freely arriving. For lines WITH transfer_line_units pick rows, a pick is
// claimed when picked_requirement_id is not null. For lines with NO pick
// rows, claimed units are the summed quantity of journey_mismatch
// transfer_requests (matched by variant) linked to the same transfer.
// Net arriving = max(0, arriving - claimed).
export async function fetchInTransitArrivals(
  productIds: string[]
): Promise<Record<string, Record<string, number>>> {
  const result: Record<string, Record<string, number>> = {};
  if (productIds.length === 0) return result;

  const supabase = createClient();
  const { data: transfers, error: transferError } = await (supabase as any)
    .from("transfers")
    .select("id, destination_location_id")
    .eq("status", "in_transit");
  if (transferError) {
    console.error("fetchInTransitArrivals transfers error", transferError);
    return result;
  }
  const transferList = (transfers as any[]) ?? [];
  if (transferList.length === 0) return result;
  const transferIds = transferList.map((t) => t.id);
  const destById = new Map<string, string>(
    transferList.map((t) => [t.id, t.destination_location_id])
  );

  const [linesRes, claimsRes] = await Promise.all([
    (supabase as any)
      .from("transfer_line_items")
      .select(
        "id, transfer_id, variant_id, quantity_shipped, quantity_received, transfer_line_units(received_at, missing_at, picked_requirement_id)"
      )
      .in("transfer_id", transferIds)
      .in("variant_id", productIds),
    (supabase as any)
      .from("transfer_requests")
      .select("transfer_id, variant_id, quantity")
      .in("transfer_id", transferIds)
      .eq("source_type", "journey_mismatch"),
  ]);
  if (linesRes.error) {
    console.error("fetchInTransitArrivals lines error", linesRes.error);
    return result;
  }
  if (claimsRes.error) {
    console.error("fetchInTransitArrivals claims error", claimsRes.error);
  }

  // Claimed quantity per (transfer_id, variant_id) for pick-less lines.
  const claimedQty = new Map<string, number>();
  for (const req of (claimsRes.data as any[]) ?? []) {
    const key = `${req.transfer_id}:${req.variant_id}`;
    claimedQty.set(key, (claimedQty.get(key) ?? 0) + (req.quantity ?? 0));
  }

  for (const line of (linesRes.data as any[]) ?? []) {
    const picks = (line.transfer_line_units as any[]) ?? [];
    const unresolved = picks.filter(
      (p) => p.received_at == null && p.missing_at == null
    );
    let arriving: number;
    let claimed: number;
    if (picks.length > 0) {
      arriving = unresolved.length;
      claimed = unresolved.filter((p) => p.picked_requirement_id != null)
        .length;
    } else {
      arriving = Math.max(
        0,
        (line.quantity_shipped ?? 0) - (line.quantity_received ?? 0)
      );
      claimed =
        claimedQty.get(`${line.transfer_id}:${line.variant_id}`) ?? 0;
    }
    const net = Math.max(0, arriving - claimed);
    if (net <= 0) continue;
    const dest = destById.get(line.transfer_id);
    if (!dest) continue;
    const byLocation = (result[line.variant_id] ??= {});
    byLocation[dest] = (byLocation[dest] ?? 0) + net;
  }
  return result;
}

export type CancelTransferResult = {
  transfer_id: string;
  status: string;
  committed_released: number;
  units_unpicked: number;
  requests_reset: number;
  committed_reheld: number;
};

export async function cancelTransfer(
  transferId: string,
  reason?: string | null
): Promise<CancelTransferResult> {
  const supabase = createClient();
  const employee = await fetchCurrentEmployee();
  if (!employee) throw new Error("Employee record not found");

  const { data, error } = await (supabase as any).rpc("cancel_transfer", {
    p_transfer_id: transferId,
    p_employee_id: employee.id,
    p_reason: reason?.trim() ? reason.trim() : null,
  });
  if (error) throw new Error(error.message);
  return data as CancelTransferResult;
}

export async function fetchOverstockSuggestions(
  stores: Store[]
): Promise<OverstockSuggestion[]> {
  const warehouses = stores.filter(
    (s) => s.location_type === "WAREHOUSE" || s.location_type === "WAREHOUSE_QUARANTINE"
  );
  if (warehouses.length === 0) return [];

  const warehouseIds = warehouses.map((s) => s.id);

  const supabase = createClient();
  const [{ data: parLevels }, { data: positions }] = await Promise.all([
    (supabase as any)
      .from("par_levels")
      .select("store_id, variant_id, target_quantity, variant:products!variant_id(id,item_name)")
      .in("store_id", warehouseIds),
    (supabase as any)
      .from("inventory_positions_public")
      .select("variant_id, location_id, ats")
      .in("location_id", warehouseIds)
      .eq("disposition", "Prime")
      .is("sublocation_id", null),
  ]);

  const suggestions: OverstockSuggestion[] = [];
  const levelMap = new Map<string, { target: number; name: string }>();
  for (const pl of (parLevels as any[]) ?? []) {
    const key = `${pl.store_id}:${pl.variant_id}`;
    levelMap.set(key, {
      target: pl.target_quantity,
      name: pl.variant?.item_name ?? "Unknown",
    });
  }

  for (const pos of (positions as any[]) ?? []) {
    const key = `${pos.location_id}:${pos.variant_id}`;
    const level = levelMap.get(key);
    if (!level) continue;
    const ats = pos.ats ?? 0;
    if (ats > level.target) {
      suggestions.push({
        store_id: pos.location_id,
        store_name:
          warehouses.find((w) => w.id === pos.location_id)?.name ?? "Unknown",
        variant_id: pos.variant_id,
        item_name: level.name,
        ats,
        target_quantity: level.target,
        excess: ats - level.target,
      });
    }
  }

  return suggestions;
}

// ---- Restock mode + candidates ----
//
// fetchRestockCandidates implements the exact same comparison the
// threshold_auto cron performs in run_transfer_cron_for_date():
//   ats <= reorder_point AND target_quantity - ats > 0
// The two must not drift apart — if the cron check changes, change this too.

export async function fetchRestockGenerationMode(
  companyId: string
): Promise<RestockGenerationMode> {
  const supabase = createClient();
  const { data, error } = await (supabase as any)
    .from("companies")
    .select("restock_generation_mode")
    .eq("id", companyId)
    .maybeSingle();
  if (error) {
    console.error("fetchRestockGenerationMode error", error);
    return "automatic";
  }
  return (data?.restock_generation_mode as RestockGenerationMode) ?? "automatic";
}

export async function fetchRestockCandidates(
  stores: Store[],
  employee: Employee | null
): Promise<RestockCandidate[]> {
  // Managers see only their home store; owner/admin see every store.
  // Warehouses are never candidates — they are the restock origin, not a
  // destination; warehouse replenishment goes through Purchase Orders.
  const scoped = (
    employee?.role === "manager" && employee.home_store_id
      ? stores.filter((s) => s.id === employee.home_store_id)
      : stores
  ).filter((s) => s.location_type === "STORE");
  const storeIds = scoped.map((s) => s.id);
  if (storeIds.length === 0) return [];

  const supabase = createClient();
  const [{ data: parLevels }, { data: positions }, { data: prods }] =
    await Promise.all([
      (supabase as any)
        .from("par_levels")
        .select("id, store_id, variant_id, reorder_point, target_quantity")
        .in("store_id", storeIds),
      (supabase as any)
        .from("inventory_positions_public")
        .select("variant_id, location_id, ats")
        .in("location_id", storeIds)
        .eq("disposition", "Prime")
        .is("sublocation_id", null),
      (supabase as any)
        .from("products_public")
        .select("id, item_name, sku"),
    ]);

  const atsMap = new Map<string, number>();
  for (const pos of (positions as any[]) ?? []) {
    atsMap.set(`${pos.location_id}:${pos.variant_id}`, pos.ats ?? 0);
  }
  const prodMap = new Map<string, { item_name: string; sku: string | null }>();
  for (const p of (prods as any[]) ?? []) {
    prodMap.set(p.id, { item_name: p.item_name, sku: p.sku ?? null });
  }
  const storeName = new Map(scoped.map((s) => [s.id, s.name]));

  const candidates: RestockCandidate[] = [];
  for (const pl of (parLevels as any[]) ?? []) {
    const ats = atsMap.get(`${pl.store_id}:${pl.variant_id}`) ?? 0;
    if (ats > pl.reorder_point) continue;
    const suggested = pl.target_quantity - ats;
    if (suggested <= 0) continue;
    const prod = prodMap.get(pl.variant_id);
    candidates.push({
      store_id: pl.store_id,
      store_name: storeName.get(pl.store_id) ?? "Unknown",
      variant_id: pl.variant_id,
      item_name: prod?.item_name ?? "Unknown",
      sku: prod?.sku ?? null,
      par_level_id: pl.id,
      reorder_point: pl.reorder_point,
      target_quantity: pl.target_quantity,
      ats,
      suggested,
    });
  }

  return candidates;
}
