"use client";

// ============================================================
// Settings > Tax (T4d). tax.manage only (owner and admin by
// default): the gate is has_permission, and every write goes
// through the 190-193 RPCs which enforce it again server-side.
// Lists load once on mount and refresh after a save; nothing
// polls.
// ============================================================

import { useCallback, useEffect, useState, type ReactNode } from "react";
import Link from "next/link";
import ConfirmModal from "@/components/ConfirmModal";
import { hasPermission } from "@/lib/inventory/queries";
import {
  acceptTaxAttestation,
  applyDeliveryFeePreset,
  applyExemptReasonsPreset,
  applyTaxPreset,
  DELIVERY_FEE_BASIS_OPTIONS,
  fetchChargeTypeRules,
  fetchCompanyTaxSettings,
  fetchDeliveryFeeRules,
  fetchExemptionCertificates,
  fetchExemptReasons,
  fetchManualRates,
  fetchTaxAttestation,
  REFUNDS_TAX_READY,
  saveCompanyTaxSettings,
  saveDeliveryFeeRule,
  saveExemptReason,
  saveExemptionCertificate,
  saveManualRate,
  TAX_ATTESTATION_TEXT,
  TAX_ATTESTATION_VERSION,
  taxAttestationRequired,
  type ChargeTypeRule,
  type CompanyTaxSettings,
  type DeliveryFeeRule,
  type ExemptReason,
  type ExemptionCertificate,
  type ManualTaxRate,
  type TaxAttestation,
  type TaxProvider,
} from "@/lib/journeys/tax";
import {
  bpToPercentString,
  formatCents,
  percentStringToBp,
  validateManualRate,
} from "@/lib/journeys/taxTotals";
import { localTodayISO } from "@/lib/dates";

function Section({
  title,
  children,
}: {
  title: string;
  children: ReactNode;
}) {
  return (
    <section className="mt-6 rounded-lg border border-slate-200 bg-white p-5 shadow-sm">
      <h2 className="text-base font-semibold text-slate-900">{title}</h2>
      {children}
    </section>
  );
}

function ErrorNote({ text }: { text: string | null }) {
  if (!text) return null;
  return (
    <p className="mt-2 rounded-md border border-red-200 bg-red-50 px-3 py-2 text-sm text-red-700">
      {text}
    </p>
  );
}

function SavedFlash({ k, flash }: { k: string; flash: string | null }) {
  if (flash !== k) return null;
  return <span className="ml-2 text-xs font-medium text-green-700">Saved</span>;
}

export default function TaxSettings() {
  const [allowed, setAllowed] = useState<boolean | null>(null);
  const [settings, setSettings] = useState<CompanyTaxSettings | null>(null);
  const [rules, setRules] = useState<ChargeTypeRule[]>([]);
  const [rates, setRates] = useState<ManualTaxRate[]>([]);
  const [fees, setFees] = useState<DeliveryFeeRule[]>([]);
  const [reasons, setReasons] = useState<ExemptReason[]>([]);
  const [certs, setCerts] = useState<ExemptionCertificate[]>([]);
  const [attestation, setAttestation] = useState<TaxAttestation | null>(null);
  const [loadError, setLoadError] = useState<string | null>(null);
  const [flash, setFlash] = useState<string | null>(null);

  const load = useCallback(async () => {
    try {
      const [s, r, m, f, rs, c, a] = await Promise.all([
        fetchCompanyTaxSettings(),
        fetchChargeTypeRules(),
        fetchManualRates(),
        fetchDeliveryFeeRules(),
        fetchExemptReasons(),
        fetchExemptionCertificates(),
        fetchTaxAttestation(),
      ]);
      setSettings(s);
      setRules(r);
      setRates(m);
      setFees(f);
      setReasons(rs);
      setCerts(c);
      setAttestation(a);
      setLoadError(null);
    } catch (e) {
      setLoadError(e instanceof Error ? e.message : "Failed to load tax settings");
    }
  }, []);

  useEffect(() => {
    hasPermission("tax.manage").then((ok) => {
      setAllowed(ok);
      if (ok) void load();
    });
  }, [load]);

  const flashSaved = useCallback((k: string) => {
    setFlash(k);
    setTimeout(() => setFlash((cur) => (cur === k ? null : cur)), 2500);
  }, []);

  if (allowed === null) {
    return <p className="p-8 text-sm text-slate-500">Loading...</p>;
  }
  if (!allowed) {
    return (
      <main className="min-h-screen bg-slate-50 p-8">
        <p className="text-sm text-slate-700">You do not have access to this page.</p>
      </main>
    );
  }

  const provider = settings?.default_provider ?? "NONE";
  const hasGoodsRule = rules.some((r) => r.charge_type === "GOODS");

  return (
    <main className="min-h-screen bg-slate-50 p-8">
      <div className="mx-auto max-w-3xl">
        <Link
          href="/settings"
          className="text-sm text-brand-600 hover:underline"
        >
          Back to Settings
        </Link>
        <h1 className="mt-1 text-2xl font-semibold text-slate-900">Tax</h1>

        <div className="mt-3 flex flex-wrap gap-x-6 gap-y-1 text-sm">
          <span
            className={
              provider === "NONE"
                ? "font-medium text-slate-500"
                : "font-medium text-green-700"
            }
          >
            {provider === "NONE" ? "Tax is OFF" : "Tax is ON"}
          </span>
          <span className={rates.length > 0 ? "text-green-700" : "text-amber-700"}>
            {rates.length > 0 ? "rates found" : "no rates found"}
          </span>
          <span className={hasGoodsRule ? "text-green-700" : "text-amber-700"}>
            {hasGoodsRule ? "GOODS rule found" : "no GOODS rule"}
          </span>
        </div>
        <ErrorNote text={loadError} />

        <ProviderSection
          settings={settings}
          attestation={attestation}
          onSaved={async () => {
            await load();
            flashSaved("provider");
          }}
        />

        {rules.length === 0 && (
          <PresetSection
            onSaved={async () => {
              await load();
              flashSaved("preset");
            }}
          />
        )}

        <RatesSection
          rates={rates}
          rulesExist={rules.length > 0}
          onSaved={load}
        />
        <FeesSection
          fees={fees}
          flash={flash}
          flashSaved={flashSaved}
          onSaved={load}
        />
        <ReasonsSection
          reasons={reasons}
          certs={certs}
          flash={flash}
          flashSaved={flashSaved}
          onSaved={load}
        />
      </div>
    </main>
  );
}

// ----------------------------------------------------------
// 1. Provider + origin state
// ----------------------------------------------------------

function ProviderSection({
  settings,
  attestation,
  onSaved,
}: {
  settings: CompanyTaxSettings | null;
  attestation: TaxAttestation | null;
  onSaved: () => Promise<void>;
}) {
  const [originState, setOriginState] = useState<string | null>(null);
  const [confirmOn, setConfirmOn] = useState(false);
  const [attestOpen, setAttestOpen] = useState(false);
  const [attestChecked, setAttestChecked] = useState(false);
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState<string | null>(null);
  const [savedNote, setSavedNote] = useState(false);

  const provider = settings?.default_provider ?? "NONE";
  const shownOrigin = originState ?? settings?.origin_state ?? "";

  async function saveProvider(next: TaxProvider, origin: string) {
    setBusy(true);
    setError(null);
    try {
      await saveCompanyTaxSettings({
        tax_ids: settings?.tax_ids ?? [],
        default_provider: next,
        origin_state: origin.trim() === "" ? null : origin.trim().toUpperCase(),
      });
      setSavedNote(true);
      setTimeout(() => setSavedNote(false), 2500);
      await onSaved();
    } catch (e) {
      setError(e instanceof Error ? e.message : "Save failed");
    } finally {
      setBusy(false);
    }
  }

  return (
    <Section title="Provider">
      <div className="mt-2 space-y-1.5 text-sm">
        <label className="flex items-center gap-2">
          <input
            type="radio"
            name="tax-provider"
            checked={provider === "MANUAL"}
            disabled={busy}
            onChange={() => {
              // 198: the first flip off NONE needs the responsibility
              // statement accepted; after that the plain confirm shows.
              if (
                taxAttestationRequired({
                  currentProvider: provider,
                  nextProvider: "MANUAL",
                  hasAttestation: attestation != null,
                })
              ) {
                setAttestChecked(false);
                setAttestOpen(true);
              } else {
                setConfirmOn(true);
              }
            }}
          />
          Manual rates
        </label>
        <label className="flex items-center gap-2 text-slate-400">
          <input type="radio" name="tax-provider" disabled />
          Tax provider (coming soon)
        </label>
        <label className="flex items-center gap-2">
          <input
            type="radio"
            name="tax-provider"
            checked={provider === "NONE"}
            disabled={busy}
            onChange={() => void saveProvider("NONE", shownOrigin)}
          />
          Off
        </label>
      </div>
      {REFUNDS_TAX_READY && (
        <p className="mt-3 text-sm text-slate-500">
          Refunds on taxed orders include the tax share. The app records
          refunds; it never remits tax.
        </p>
      )}
      <div className="mt-3 flex items-center gap-2 text-sm">
        <label className="text-slate-600">Origin state</label>
        <input
          value={shownOrigin}
          maxLength={2}
          onChange={(e) => setOriginState(e.target.value.toUpperCase())}
          className="w-16 rounded-md border border-slate-300 px-2 py-1 uppercase"
          placeholder="CO"
        />
        <button
          disabled={busy}
          onClick={() => void saveProvider(provider, shownOrigin)}
          className="rounded-md border border-slate-300 bg-white px-3 py-1 text-sm font-medium text-slate-700 hover:bg-slate-50 disabled:opacity-50"
        >
          Save
        </button>
        {savedNote && (
          <span className="text-xs font-medium text-green-700">Saved</span>
        )}
      </div>
      <ErrorNote text={error} />
      {attestation && (
        <p className="mt-3 text-xs text-slate-500">
          Tax responsibility statement confirmed by{" "}
          {attestation.accepted_by_name ?? "an employee"} on{" "}
          {new Date(attestation.accepted_at).toLocaleDateString()}.
        </p>
      )}
      {confirmOn && (
        <ConfirmModal
          title="Turn on tax?"
          message="Turning on tax changes what customers owe on new and edited orders. Orders already sold are not changed."
          actionLabel="Turn on tax"
          danger={false}
          busy={busy}
          onConfirm={() => {
            setConfirmOn(false);
            void saveProvider("MANUAL", shownOrigin);
          }}
          onCancel={() => setConfirmOn(false)}
        />
      )}
      {attestOpen && (
        <div className="fixed inset-0 z-50 flex items-center justify-center bg-black/40 p-4">
          <div className="w-full max-w-md rounded-lg bg-white p-5 shadow-xl">
            <h3 className="text-sm font-semibold text-slate-900">
              Turn on tax
            </h3>
            <p className="mt-2 text-sm text-slate-600">
              Turning on tax changes what customers owe on new and edited
              orders. Orders already sold are not changed.
            </p>
            <p className="mt-3 rounded-md border border-slate-200 bg-slate-50 px-3 py-2 text-sm text-slate-700">
              {TAX_ATTESTATION_TEXT}
            </p>
            <label className="mt-3 flex items-start gap-2 text-sm text-slate-700">
              <input
                type="checkbox"
                className="mt-0.5"
                checked={attestChecked}
                onChange={(e) => setAttestChecked(e.target.checked)}
              />
              I confirm this statement (version {TAX_ATTESTATION_VERSION})
            </label>
            <div className="mt-4 flex justify-end gap-2">
              <button
                type="button"
                disabled={busy}
                onClick={() => setAttestOpen(false)}
                className="rounded-md border border-slate-300 bg-white px-3 py-1.5 text-sm font-medium text-slate-700 hover:bg-slate-50 disabled:opacity-50"
              >
                Cancel
              </button>
              <button
                type="button"
                disabled={busy || !attestChecked}
                onClick={() => {
                  void (async () => {
                    setBusy(true);
                    setError(null);
                    try {
                      await acceptTaxAttestation();
                      setAttestOpen(false);
                      await saveProvider("MANUAL", shownOrigin);
                    } catch (e) {
                      setError(
                        e instanceof Error ? e.message : "Confirm failed"
                      );
                    } finally {
                      setBusy(false);
                    }
                  })();
                }}
                className="rounded-md bg-brand-600 px-3 py-1.5 text-sm font-medium text-white hover:bg-brand-700 disabled:cursor-not-allowed disabled:opacity-50"
              >
                Turn on tax
              </button>
            </div>
          </div>
        </div>
      )}
    </Section>
  );
}

// ----------------------------------------------------------
// 2. Quick start preset (only while no charge-type rules exist)
// ----------------------------------------------------------

function PresetSection({ onSaved }: { onSaved: () => Promise<void> }) {
  const [confirm, setConfirm] = useState(false);
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState<string | null>(null);

  return (
    <Section title="Quick start">
      <p className="mt-1 text-sm text-slate-600">
        Loads the Colorado charge-type rules (goods taxable, delivery and
        most services not taxable). It does not load tax rates. Add your
        rates below.
      </p>
      <button
        disabled={busy}
        onClick={() => setConfirm(true)}
        className="mt-3 rounded-md bg-brand-600 px-3 py-1.5 text-sm font-medium text-white hover:bg-brand-700 disabled:opacity-50"
      >
        Apply Colorado preset
      </button>
      <ErrorNote text={error} />
      {confirm && (
        <ConfirmModal
          title="Apply Colorado preset?"
          message="This writes the Colorado charge-type rules (goods taxable, delivery and most services not taxable). It does not load tax rates; add your rates below."
          actionLabel="Apply preset"
          danger={false}
          busy={busy}
          onConfirm={() => {
            setConfirm(false);
            setBusy(true);
            applyTaxPreset("COLORADO_RETAILER")
              .then(() => onSaved())
              .catch((e) =>
                setError(e instanceof Error ? e.message : "Apply failed")
              )
              .finally(() => setBusy(false));
          }}
          onCancel={() => setConfirm(false)}
        />
      )}
    </Section>
  );
}

// ----------------------------------------------------------
// 3. Manual rates
// ----------------------------------------------------------

const EMPTY_RATE_FORM = {
  id: null as string | null,
  state: "",
  jurisdiction: "",
  ratePct: "",
  effectiveFrom: "",
  effectiveTo: "",
};

function RatesSection({
  rates,
  rulesExist,
  onSaved,
}: {
  rates: ManualTaxRate[];
  rulesExist: boolean;
  onSaved: () => Promise<void>;
}) {
  const [form, setForm] = useState(EMPTY_RATE_FORM);
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState<string | null>(null);
  const today = localTodayISO();

  const rateBp = percentStringToBp(form.ratePct);
  const validation = validateManualRate({
    state: form.state,
    rateBp,
    effectiveFrom: form.effectiveFrom,
    effectiveTo: form.effectiveTo || null,
  });

  async function save() {
    setError(validation);
    if (validation) return;
    setBusy(true);
    try {
      await saveManualRate({
        id: form.id,
        region: form.state.trim().toUpperCase(),
        jurisdiction: form.jurisdiction.trim(),
        rate_bp: rateBp!,
        effective_from: form.effectiveFrom,
        effective_to: form.effectiveTo || null,
        notes: null,
      });
      setForm(EMPTY_RATE_FORM);
      await onSaved();
    } catch (e) {
      setError(e instanceof Error ? e.message : "Save failed");
    } finally {
      setBusy(false);
    }
  }

  async function endDate(r: ManualTaxRate) {
    setBusy(true);
    setError(null);
    try {
      await saveManualRate({
        id: r.id,
        region: r.region,
        jurisdiction: r.jurisdiction,
        rate_bp: r.rate_bp,
        effective_from: r.effective_from,
        effective_to: localTodayISO(),
        notes: r.notes,
      });
      await onSaved();
    } catch (e) {
      setError(e instanceof Error ? e.message : "Save failed");
    } finally {
      setBusy(false);
    }
  }

  return (
    <Section title="Manual rates">
      <p className="mt-1 text-xs text-slate-500">
        Manual rates apply to every address in the state. For delivery to
        many cities use a tax provider (coming soon).
      </p>
      {rulesExist && rates.length === 0 && (
        <p className="mt-2 rounded-md border border-amber-200 bg-amber-50 px-3 py-2 text-sm font-medium text-amber-800">
          No rates yet. Tax will show as not set up until you add rates.
        </p>
      )}
      <table className="mt-3 w-full text-sm">
        <thead>
          <tr className="text-left text-xs uppercase tracking-wide text-slate-500">
            <th className="pb-1">State</th>
            <th className="pb-1">Jurisdiction</th>
            <th className="pb-1">Rate %</th>
            <th className="pb-1">From</th>
            <th className="pb-1">To</th>
            <th className="pb-1" />
          </tr>
        </thead>
        <tbody>
          {rates.map((r) => (
            <tr key={r.id} className="border-t border-slate-100">
              <td className="py-1.5">{r.region}</td>
              <td className="py-1.5">{r.jurisdiction || "State rate"}</td>
              <td className="py-1.5">{bpToPercentString(r.rate_bp)}%</td>
              <td className="py-1.5">{r.effective_from}</td>
              <td className="py-1.5">
                {r.effective_to === null ? (
                  "open"
                ) : r.effective_to < today ? (
                  <span className="text-slate-400">Ended</span>
                ) : (
                  `Ends ${r.effective_to}`
                )}
              </td>
              <td className="py-1.5 text-right">
                <button
                  className="text-xs text-brand-600 hover:underline"
                  disabled={busy}
                  onClick={() =>
                    setForm({
                      id: r.id,
                      state: r.region,
                      jurisdiction: r.jurisdiction,
                      ratePct: bpToPercentString(r.rate_bp),
                      effectiveFrom: r.effective_from,
                      effectiveTo: r.effective_to ?? "",
                    })
                  }
                >
                  Edit
                </button>
                {r.effective_to === null && (
                  <button
                    className="ml-2 text-xs text-slate-500 hover:underline"
                    disabled={busy}
                    onClick={() => void endDate(r)}
                  >
                    End date
                  </button>
                )}
              </td>
            </tr>
          ))}
          {rates.length === 0 && (
            <tr>
              <td colSpan={6} className="py-2 text-sm text-slate-500">
                No rates yet.
              </td>
            </tr>
          )}
        </tbody>
      </table>

      <div className="mt-3 flex flex-wrap items-end gap-2 rounded-md border border-slate-200 bg-slate-50 p-3 text-sm">
        <label className="text-xs text-slate-500">
          State
          <input
            value={form.state}
            maxLength={2}
            onChange={(e) =>
              setForm({ ...form, state: e.target.value.toUpperCase() })
            }
            className="mt-0.5 block w-16 rounded-md border border-slate-300 px-2 py-1 uppercase"
          />
        </label>
        <label className="text-xs text-slate-500">
          Jurisdiction (blank = state rate)
          <input
            value={form.jurisdiction}
            onChange={(e) => setForm({ ...form, jurisdiction: e.target.value })}
            className="mt-0.5 block w-32 rounded-md border border-slate-300 px-2 py-1"
            placeholder="CITY"
          />
        </label>
        <label className="text-xs text-slate-500">
          Rate %
          <input
            value={form.ratePct}
            onChange={(e) => setForm({ ...form, ratePct: e.target.value })}
            className="mt-0.5 block w-24 rounded-md border border-slate-300 px-2 py-1"
            placeholder="2.900"
          />
        </label>
        <label className="text-xs text-slate-500">
          From
          <input
            type="date"
            value={form.effectiveFrom}
            onChange={(e) =>
              setForm({ ...form, effectiveFrom: e.target.value })
            }
            className="mt-0.5 block rounded-md border border-slate-300 px-2 py-1"
          />
        </label>
        <label className="text-xs text-slate-500">
          To (blank = open)
          <input
            type="date"
            value={form.effectiveTo}
            onChange={(e) => setForm({ ...form, effectiveTo: e.target.value })}
            className="mt-0.5 block rounded-md border border-slate-300 px-2 py-1"
          />
        </label>
        <button
          disabled={busy}
          onClick={() => void save()}
          className="rounded-md bg-brand-600 px-3 py-1.5 text-sm font-medium text-white hover:bg-brand-700 disabled:opacity-50"
        >
          {form.id ? "Save rate" : "Add rate"}
        </button>
        {form.id && (
          <button
            disabled={busy}
            onClick={() => setForm(EMPTY_RATE_FORM)}
            className="rounded-md border border-slate-300 bg-white px-3 py-1.5 text-sm text-slate-700"
          >
            Cancel edit
          </button>
        )}
      </div>
      <ErrorNote text={error} />
    </Section>
  );
}

// ----------------------------------------------------------
// 4. Delivery fees
// ----------------------------------------------------------

function FeesSection({
  fees,
  flash,
  flashSaved,
  onSaved,
}: {
  fees: DeliveryFeeRule[];
  flash: string | null;
  flashSaved: (k: string) => void;
  onSaved: () => Promise<void>;
}) {
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState<string | null>(null);

  // keepFlag sends null for the exempt flag so edits to other fields
  // cannot clobber it with stale UI state (server: null = keep).
  async function toggle(
    rule: DeliveryFeeRule,
    patch: Partial<DeliveryFeeRule>,
    keepFlag = false
  ) {
    setBusy(true);
    setError(null);
    try {
      await saveDeliveryFeeRule({ ...rule, ...patch }, keepFlag ? null : undefined);
      await onSaved();
      flashSaved(`fee-${rule.id}`);
    } catch (e) {
      setError(e instanceof Error ? e.message : "Save failed");
    } finally {
      setBusy(false);
    }
  }

  async function applyPreset() {
    setBusy(true);
    setError(null);
    try {
      await applyDeliveryFeePreset({
        preset: "CO_RDF",
        active: false,
        // The preset always writes false for the exempt flag now that
        // the rule editor owns it; Colorado's default is not to charge
        // exempt orders. Re-applying resets the flag to false.
        appliesToExempt: false,
      });
      await onSaved();
    } catch (e) {
      setError(e instanceof Error ? e.message : "Apply failed");
    } finally {
      setBusy(false);
    }
  }

  return (
    <Section title="Delivery fees">
      {fees.map((f) => (
        <div key={f.id} className="mt-3 rounded-md border border-slate-200 p-3 text-sm">
          <div className="flex flex-wrap items-center gap-x-4 gap-y-1">
            <span className="font-medium text-slate-900">
              {f.state} {f.legal_label}
            </span>
            <select
              value={f.basis}
              disabled={busy}
              onChange={(e) =>
                void toggle(
                  f,
                  { basis: e.target.value as DeliveryFeeRule["basis"] },
                  true
                )
              }
              className="rounded-md border border-slate-300 bg-white px-2 py-0.5 text-sm text-slate-700 disabled:opacity-50"
            >
              {DELIVERY_FEE_BASIS_OPTIONS.map((o) => (
                <option key={o.value} value={o.value}>
                  {o.label}
                </option>
              ))}
            </select>
            {f.min_taxable_goods_cents > 0 && (
              <span className="text-slate-500">
                min goods {formatCents(f.min_taxable_goods_cents)}
              </span>
            )}
            <span className="text-slate-400">
              {f.preset_key ? `preset ${f.preset_key}` : "custom"}
            </span>
            <SavedFlash k={`fee-${f.id}`} flash={flash} />
          </div>
          <p className="mt-1 text-xs text-slate-400">
            Colorado charges the fee once per retail delivery. Other
            states may differ. Check your state&apos;s rules.
          </p>
          <div className="mt-2 flex flex-wrap gap-x-5 gap-y-1 text-sm">
            <label className="flex items-center gap-1.5">
              <input
                type="checkbox"
                checked={f.active}
                disabled={busy}
                onChange={(e) => void toggle(f, { active: e.target.checked }, true)}
              />
              Active
            </label>
            <label className="flex items-center gap-1.5">
              <input
                type="checkbox"
                checked={f.absorbed}
                disabled={busy}
                onChange={(e) => void toggle(f, { absorbed: e.target.checked }, true)}
              />
              Absorbed by store
            </label>
            <label className="flex items-center gap-1.5">
              <input
                type="checkbox"
                checked={f.fee_applies_to_exempt_orders}
                disabled={busy}
                onChange={(e) =>
                  void toggle(f, {
                    fee_applies_to_exempt_orders: e.target.checked,
                  })
                }
              />
              Charge this fee on tax-exempt orders
            </label>
          </div>
          <p className="mt-1 text-xs text-slate-400">
            Most states do not charge the fee when the buyer is tax
            exempt. Check your state&apos;s rules.
          </p>
          <div className="mt-2 text-xs text-slate-500">
            {f.schedules.length === 0 ? (
              <p>No scheduled amounts.</p>
            ) : (
              f.schedules.map((s) => (
                <p key={s.id}>
                  {formatCents(s.amount_cents)} from {s.effective_from}
                  {s.effective_to ? ` to ${s.effective_to}` : " (open)"}
                </p>
              ))
            )}
          </div>
        </div>
      ))}
      {fees.length === 0 && (
        <p className="mt-2 text-sm text-slate-500">No delivery fee rules.</p>
      )}
      <div className="mt-3 flex items-center gap-3 rounded-md border border-slate-200 bg-slate-50 p-3 text-sm">
        <button
          disabled={busy}
          onClick={() => void applyPreset()}
          className="rounded-md border border-slate-300 bg-white px-3 py-1.5 text-sm font-medium text-slate-700 hover:bg-slate-50 disabled:opacity-50"
        >
          Apply Colorado delivery fee preset
        </button>
        <span className="text-xs text-slate-500">
          The rule is created inactive; turn it on above.
        </span>
      </div>
      <ErrorNote text={error} />
    </Section>
  );
}

// ----------------------------------------------------------
// 5. Exempt reasons + partner certificates
// ----------------------------------------------------------

function ReasonsSection({
  reasons,
  certs,
  flash,
  flashSaved,
  onSaved,
}: {
  reasons: ExemptReason[];
  certs: ExemptionCertificate[];
  flash: string | null;
  flashSaved: (k: string) => void;
  onSaved: () => Promise<void>;
}) {
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState<string | null>(null);
  const [certForm, setCertForm] = useState({
    partnerName: "",
    certNumber: "",
    state: "",
    expiresOn: "",
  });
  const [certFormOpen, setCertFormOpen] = useState(false);

  async function toggle(r: ExemptReason, patch: Partial<ExemptReason>) {
    setBusy(true);
    setError(null);
    try {
      await saveExemptReason({ ...r, ...patch });
      await onSaved();
      flashSaved(`reason-${r.id}`);
    } catch (e) {
      setError(e instanceof Error ? e.message : "Save failed");
    } finally {
      setBusy(false);
    }
  }

  async function loadPreset() {
    setBusy(true);
    setError(null);
    try {
      await applyExemptReasonsPreset();
      await onSaved();
    } catch (e) {
      setError(e instanceof Error ? e.message : "Load failed");
    } finally {
      setBusy(false);
    }
  }

  async function saveCert() {
    if (certForm.partnerName.trim() === "") {
      setError("Partner name is required");
      return;
    }
    setBusy(true);
    setError(null);
    try {
      await saveExemptionCertificate({
        id: null,
        customer_id: null,
        cert_type: "RESALE",
        cert_number: certForm.certNumber.trim() || null,
        state: certForm.state.trim() === "" ? null : certForm.state.trim().toUpperCase(),
        expires_on: certForm.expiresOn || null,
        scope: "ALL",
        document_path: null,
        partner_name: certForm.partnerName.trim(),
      });
      setCertForm({ partnerName: "", certNumber: "", state: "", expiresOn: "" });
      setCertFormOpen(false);
      await onSaved();
    } catch (e) {
      setError(e instanceof Error ? e.message : "Save failed");
    } finally {
      setBusy(false);
    }
  }

  function partnerCertOnFile(r: ExemptReason): boolean {
    if (r.partner_certificate_on_file) return true;
    return certs.some(
      (c) => c.partner_name != null && c.partner_name === r.partner_name
    );
  }

  return (
    <Section title="Exempt reasons">
      <button
        disabled={busy}
        onClick={() => void loadPreset()}
        className="mt-2 rounded-md border border-slate-300 bg-white px-3 py-1.5 text-sm font-medium text-slate-700 hover:bg-slate-50 disabled:opacity-50"
      >
        Load standard reasons
      </button>
      <table className="mt-3 w-full text-sm">
        <thead>
          <tr className="text-left text-xs uppercase tracking-wide text-slate-500">
            <th className="pb-1">Reason</th>
            <th className="pb-1">Kind</th>
            <th className="pb-1">Cert #</th>
            <th className="pb-1">Note</th>
            <th className="pb-1">Manager</th>
            <th className="pb-1">Enabled</th>
          </tr>
        </thead>
        <tbody>
          {reasons.map((r) => (
            <tr key={r.id} className="border-t border-slate-100">
              <td className="py-1.5">
                <input
                  key={r.label}
                  defaultValue={r.label}
                  disabled={busy}
                  onBlur={(e) => {
                    if (e.target.value.trim() && e.target.value !== r.label) {
                      void toggle(r, { label: e.target.value.trim() });
                    }
                  }}
                  className="w-full rounded border border-transparent px-1 py-0.5 hover:border-slate-300 focus:border-brand-500"
                />
                {r.kind === "PARTNER_RESALE" && (
                  <p
                    className={`mt-0.5 text-xs ${
                      partnerCertOnFile(r) ? "text-green-700" : "text-amber-700"
                    }`}
                  >
                    {partnerCertOnFile(r)
                      ? `partner certificate on file${r.partner_name ? ` (${r.partner_name})` : ""}`
                      : `no ${r.partner_name ?? "partner"} certificate on file`}
                  </p>
                )}
                <SavedFlash k={`reason-${r.id}`} flash={flash} />
              </td>
              <td className="py-1.5 text-slate-500">{r.kind}</td>
              {(
                [
                  ["requires_certificate_number", "cert#"],
                  ["requires_note", "note"],
                  ["requires_manager", "manager"],
                  ["active", "enabled"],
                ] as const
              ).map(([key]) => (
                <td key={key} className="py-1.5">
                  <input
                    type="checkbox"
                    checked={r[key]}
                    disabled={busy}
                    onChange={(e) => void toggle(r, { [key]: e.target.checked })}
                  />
                </td>
              ))}
            </tr>
          ))}
          {reasons.length === 0 && (
            <tr>
              <td colSpan={6} className="py-2 text-sm text-slate-500">
                No exempt reasons. Load the standard set to start.
              </td>
            </tr>
          )}
        </tbody>
      </table>

      <div className="mt-3">
        <button
          className="text-sm text-brand-600 hover:underline"
          onClick={() => setCertFormOpen((v) => !v)}
        >
          {certFormOpen ? "Close certificate form" : "Add a partner certificate"}
        </button>
        {certFormOpen && (
          <div className="mt-2 flex flex-wrap items-end gap-2 rounded-md border border-slate-200 bg-slate-50 p-3 text-sm">
            <label className="text-xs text-slate-500">
              Partner name
              <input
                value={certForm.partnerName}
                onChange={(e) =>
                  setCertForm({ ...certForm, partnerName: e.target.value })
                }
                className="mt-0.5 block w-36 rounded-md border border-slate-300 px-2 py-1"
                placeholder="Acima"
              />
            </label>
            <label className="text-xs text-slate-500">
              Certificate number
              <input
                value={certForm.certNumber}
                onChange={(e) =>
                  setCertForm({ ...certForm, certNumber: e.target.value })
                }
                className="mt-0.5 block w-40 rounded-md border border-slate-300 px-2 py-1"
              />
            </label>
            <label className="text-xs text-slate-500">
              State (optional)
              <input
                value={certForm.state}
                maxLength={2}
                onChange={(e) =>
                  setCertForm({ ...certForm, state: e.target.value.toUpperCase() })
                }
                className="mt-0.5 block w-16 rounded-md border border-slate-300 px-2 py-1 uppercase"
              />
            </label>
            <label className="text-xs text-slate-500">
              Expiration date (optional)
              <input
                type="date"
                value={certForm.expiresOn}
                onChange={(e) =>
                  setCertForm({ ...certForm, expiresOn: e.target.value })
                }
                className="mt-0.5 block rounded-md border border-slate-300 px-2 py-1"
              />
            </label>
            <button
              disabled={busy}
              onClick={() => void saveCert()}
              className="rounded-md bg-brand-600 px-3 py-1.5 text-sm font-medium text-white hover:bg-brand-700 disabled:opacity-50"
            >
              Save certificate
            </button>
          </div>
        )}
      </div>
      <ErrorNote text={error} />
    </Section>
  );
}
