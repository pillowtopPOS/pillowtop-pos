"use client";

import { useEffect, useMemo, useState } from "react";
import { usePathname, useRouter } from "next/navigation";
import Link from "next/link";
import {
  LayoutGrid,
  Calendar,
  Package,
  Lightbulb,
  Truck,
  Users,
  ChevronDown,
  ChevronLeft,
  ChevronRight,
  Store as StoreIcon,
  Settings as SettingsIcon,
  Briefcase,
  LogOut,
} from "lucide-react";
import CelebrationBanner from "@/components/CelebrationBanner";
import Modal from "@/components/Modal";
import { createClient, signOut } from "@/lib/supabase/client";
import { isStoreConfirmedToday, storeSelectUrl } from "@/lib/journeys/storeConfirm";
import {
  fetchCurrentEmployee,
  fetchStores,
  fetchMyWorkCount,
  type Employee,
  type Store,
} from "@/lib/journeys/queries";
import { createPollGuard } from "@/lib/session/pollGuard";
import { useConfirmationCallCount } from "@/lib/delivery/useConfirmationCallCount";
import { useOverdueFulfillments } from "@/lib/pickup/useOverdueFulfillments";
import { hasPermission } from "@/lib/inventory/queries";

const HIDDEN_PATHS = ["/", "/login", "/logout", "/store-select"];

// Routes inside the Back Office group; also drives the auto-open on
// navigation and the active-child highlight on the group button.
const BACK_OFFICE_ROUTES = [
  "/my-earnings",
  "/commission",
  "/payouts",
  "/spiffs",
];

const NAV = [
  { href: "/board", label: "Board", icon: LayoutGrid },
  { href: "/my-work", label: "My Work", icon: Calendar },
  { href: "/inventory", label: "Inventory", icon: Package },
  { href: "/opportunities", label: "Opportunities", icon: Lightbulb },
  { href: "/delivery", label: "Delivery", icon: Truck },
  { href: "/customers", label: "Customers", icon: Users },
];

export default function Sidebar({
  children,
}: {
  children: React.ReactNode;
}) {
  const pathname = usePathname();
  const router = useRouter();
  const [collapsed, setCollapsed] = useState(false);
  const [employee, setEmployee] = useState<Employee | null>(null);
  const [stores, setStores] = useState<Store[]>([]);
  const [workCount, setWorkCount] = useState(0);
  const callCount = useConfirmationCallCount();
  const overdue = useOverdueFulfillments();
  const myWorkBadge = workCount + overdue.count;
  const [activeStoreId, setActiveStoreId] = useState<string | null>(null);
  const [canSeeCommission, setCanSeeCommission] = useState(false);
  const [canSeePayouts, setCanSeePayouts] = useState(false);
  const [canLogSpiffs, setCanLogSpiffs] = useState(false);
  const [canManageSpiffs, setCanManageSpiffs] = useState(false);
  const [backOfficeOpen, setBackOfficeOpen] = useState(false);
  // null until get_spiff_settings answers so gated Back Office children
  // never flash in and out while it loads.
  const [spiffSettings, setSpiffSettings] = useState<{
    spiffs_enabled: boolean;
    google_reviews_enabled: boolean;
  } | null>(null);
  const [confirmingSignOut, setConfirmingSignOut] = useState(false);
  const [signingOut, setSigningOut] = useState(false);
  const [loading, setLoading] = useState(true);

  if (pathname == null) {
    return (
      <div className="flex min-h-screen items-center justify-center">
        <p className="text-sm text-slate-500">Loading…</p>
      </div>
    );
  }

  // Print routes render bare — no sidebar/chrome in the print output.
  const hide =
    HIDDEN_PATHS.includes(pathname) || pathname.endsWith("/print");

  useEffect(() => {
    if (hide) {
      setLoading(false);
      return;
    }

    setLoading(true);

    const supabase = createClient();
    let cronInterval: ReturnType<typeof setInterval> | null = null;
    supabase.auth.getSession().then(({ data: { session } }) => {
      if (!session?.user || !isStoreConfirmedToday(session.user)) {
        router.push(storeSelectUrl(pathname ?? "/board"));
        return;
      }

      // Poll the company-scoped automation tick from any logged-in
      // page, not just the Board — the daily jobs stay alive as long
      // as anyone is signed in. POST keeps the session cookie flow.
      const tick = () =>
        fetch("/api/automation/tick", { method: "POST" }).catch(console.error);
      tick();
      cronInterval = setInterval(tick, 60000);

      setActiveStoreId(session.user.user_metadata?.active_store_id ?? null);
      Promise.all([
        fetchCurrentEmployee(),
        fetchStores(),
        hasPermission("commission.manage"),
        hasPermission("commission.payouts_view"),
        hasPermission("commission.spiffs_log_review"),
        hasPermission("commission.spiffs_manage"),
        supabase.rpc("get_spiff_settings"),
      ]).then(([e, s, canCommission, canPayouts, canLogSpiff, canManageSpiff, spiffRes]) => {
        setEmployee(e);
        setStores(s);
        setCanSeeCommission(canCommission === true);
        setCanSeePayouts(canPayouts === true);
        setCanLogSpiffs(canLogSpiff === true);
        setCanManageSpiffs(canManageSpiff === true);
        if (!spiffRes.error) {
          setSpiffSettings(
            (spiffRes.data as {
              spiffs_enabled: boolean;
              google_reviews_enabled: boolean;
            } | null) ?? null
          );
        }
        setLoading(false);
      });
    });

    return () => {
      if (cronInterval) clearInterval(cronInterval);
    };
  }, [hide, router]);

  // Badge freshness: refetch on route change, on window focus / return
  // to a visible tab, and every 90s while the tab is visible. Every
  // trigger goes through one poll guard — runs are skipped while the
  // tab is hidden and at most one fetch fires per 20s no matter how
  // many route changes or focus events stack up (the guard instance
  // outlives this effect's pathname re-runs). The My Work page reports
  // its rendered count via the "my-work-count" event so the badge
  // always equals the list there.
  const workCountGuard = useMemo(
    () =>
      createPollGuard(() =>
        fetchMyWorkCount()
          .then(setWorkCount)
          .catch((e) => console.error("fetchMyWorkCount error", e))
      ),
    []
  );
  useEffect(() => {
    if (hide) return;

    let interval: ReturnType<typeof setInterval> | null = null;

    const startTimer = () => {
      if (interval == null)
        interval = setInterval(workCountGuard.tick, 90_000);
    };
    const stopTimer = () => {
      if (interval != null) {
        clearInterval(interval);
        interval = null;
      }
    };
    const onVisibilityChange = () => {
      if (document.visibilityState === "visible") {
        workCountGuard.onVisible();
        startTimer();
      } else {
        stopTimer();
      }
    };
    const onMyWorkCount = (e: Event) => {
      const n = (e as CustomEvent<number>).detail;
      if (typeof n === "number") setWorkCount(n);
    };
    const onFocus = () => workCountGuard.tick();

    workCountGuard.tick();
    if (document.visibilityState === "visible") startTimer();
    window.addEventListener("focus", onFocus);
    document.addEventListener("visibilitychange", onVisibilityChange);
    window.addEventListener("my-work-count", onMyWorkCount);

    return () => {
      stopTimer();
      window.removeEventListener("focus", onFocus);
      document.removeEventListener("visibilitychange", onVisibilityChange);
      window.removeEventListener("my-work-count", onMyWorkCount);
    };
  }, [hide, pathname]);

  // One open/closed state, owned by the user: landing on or navigating
  // into a Back Office route opens the group once; after that the
  // toggle always wins and is never re-forced by the active page.
  useEffect(() => {
    if (
      BACK_OFFICE_ROUTES.some(
        (p) => pathname === p || pathname.startsWith(`${p}/`)
      )
    ) {
      setBackOfficeOpen(true);
    }
  }, [pathname]);

  if (hide) {
    return <>{children}</>;
  }

  if (loading) {
    return (
      <div className="flex min-h-screen items-center justify-center">
        <p className="text-sm text-slate-500">Loading…</p>
      </div>
    );
  }

  const activeStore = stores.find((s) => s.id === activeStoreId);
  const isAdmin = employee?.role === "owner" || employee?.role === "admin";

  const navItemClass = (isActive: boolean) =>
    `relative flex items-center gap-3 rounded-md px-3 py-2.5 text-sm font-medium transition-colors ${
      isActive
        ? "bg-brand-50 text-brand-700"
        : "text-slate-600 hover:bg-slate-100"
    }`;

  // The Back Office group holds every commission-facing route behind one
  // collapsed-by-default disclosure. My Earnings comes first and is
  // visible to every signed-in employee, so the group always shows.
  // The rest are gated individually so nobody sees a money word their
  // permission does not cover; Reviews is the spiffs page under its
  // rep-facing name for log-only users.
  const backOfficeChildren = [
    { href: "/my-earnings", label: "My Earnings" },
    ...(canSeeCommission ? [{ href: "/commission", label: "Commission" }] : []),
    ...(canSeePayouts ? [{ href: "/payouts", label: "Payouts" }] : []),
    // The Spiffs children additionally wait on the company switches so a
    // turned-off feature never shows a money word in the menu.
    ...(canManageSpiffs &&
    spiffSettings !== null &&
    (spiffSettings.spiffs_enabled || spiffSettings.google_reviews_enabled)
      ? [{ href: "/spiffs", label: "Spiffs" }]
      : []),
    ...(canLogSpiffs &&
    !canManageSpiffs &&
    spiffSettings?.google_reviews_enabled === true
      ? [{ href: "/spiffs", label: "Reviews" }]
      : []),
  ];
  const backOfficeActive = BACK_OFFICE_ROUTES.some(
    (p) => pathname === p || pathname.startsWith(`${p}/`)
  );
  const backOfficeExpanded = backOfficeOpen;

  // Full navigation (not router.push) so every in-memory cache — employee,
  // store list, mounted page state — is dropped with the session.
  async function handleSignOut() {
    setSigningOut(true);
    try {
      await signOut();
    } finally {
      // Navigate no matter what — a failed sign-out must not trap the
      // user on a page that still looks signed in.
      window.location.href = "/login";
    }
  }

  return (
    <div className="flex h-screen overflow-hidden">
      <aside
        className={`flex h-full shrink-0 flex-col border-r border-slate-200 bg-white transition-all duration-200 ${
          collapsed ? "w-16" : "w-56"
        }`}
      >
        <div className="flex h-14 items-center justify-between border-b border-slate-200 px-3">
          {!collapsed && (
            <span className="text-lg font-semibold text-slate-900">
              PillowTop
            </span>
          )}
          <button
            onClick={() => setCollapsed((c) => !c)}
            className="rounded p-1 text-slate-500 hover:bg-slate-100"
            aria-label={collapsed ? "Expand sidebar" : "Collapse sidebar"}
          >
            {collapsed ? (
              <ChevronRight className="h-5 w-5" />
            ) : (
              <ChevronLeft className="h-5 w-5" />
            )}
          </button>
        </div>

        <nav className="flex-1 space-y-1 overflow-y-auto p-2">
          {[...NAV].map((item) => {
            const Icon = item.icon;
            const isActive =
              item.href === "/inventory"
                ? ["/inventory", "/units", "/purchase-orders", "/transfers", "/counts"].some(
                    (p) => pathname === p || pathname.startsWith(`${p}/`)
                  )
                : pathname === item.href || pathname.startsWith(`${item.href}/`);
            return (
              <Link
                key={item.href}
                href={item.href}
                className={`relative flex items-center gap-3 rounded-md px-3 py-2.5 text-sm font-medium transition-colors ${
                  isActive
                    ? "bg-brand-50 text-brand-700"
                    : "text-slate-600 hover:bg-slate-100"
                }`}
              >
                <Icon className="h-5 w-5 shrink-0" />
                {!collapsed && <span>{item.label}</span>}
                {item.href === "/my-work" && myWorkBadge > 0 &&
                  (collapsed ? (
                    <span className="absolute right-1.5 top-1.5 h-2 w-2 rounded-full bg-brand-600" />
                  ) : (
                    <span className="ml-auto rounded-full bg-brand-600 px-2 py-0.5 text-xs font-semibold text-white">
                      {myWorkBadge}
                    </span>
                  ))}
                {item.href === "/delivery" && callCount.count > 0 &&
                  (collapsed ? (
                    <span className="absolute right-1.5 top-1.5 h-2 w-2 rounded-full bg-amber-500" />
                  ) : (
                    <span className="ml-auto rounded-full bg-amber-100 px-2 py-0.5 text-xs font-semibold text-amber-800">
                      {callCount.count > 99 ? "99+" : callCount.count}
                    </span>
                  ))}
              </Link>
            );
          })}

          {backOfficeChildren.length > 0 && (
            <div>
              <button
                onClick={() => {
                  // In icon-collapsed mode the group has nowhere to
                  // expand, so clicking it widens the sidebar and opens
                  // the group in one step.
                  if (collapsed) {
                    setCollapsed(false);
                    setBackOfficeOpen(true);
                  } else {
                    setBackOfficeOpen((o) => !o);
                  }
                }}
                className={`w-full ${navItemClass(backOfficeActive)}`}
              >
                <Briefcase className="h-5 w-5 shrink-0" />
                {!collapsed && (
                  <>
                    <span>Back Office</span>
                    {backOfficeExpanded ? (
                      <ChevronDown className="ml-auto h-4 w-4" />
                    ) : (
                      <ChevronRight className="ml-auto h-4 w-4" />
                    )}
                  </>
                )}
              </button>
              {!collapsed && backOfficeExpanded && (
                <div className="mt-0.5 space-y-0.5">
                  {backOfficeChildren.map((c) => {
                    const childActive =
                      pathname === c.href ||
                      pathname.startsWith(`${c.href}/`);
                    return (
                      <Link
                        key={c.label}
                        href={c.href}
                        className={`block rounded-md py-2 pl-11 pr-3 text-sm font-medium transition-colors ${
                          childActive
                            ? "bg-brand-50 text-brand-700"
                            : "text-slate-600 hover:bg-slate-100"
                        }`}
                      >
                        {c.label}
                      </Link>
                    );
                  })}
                </div>
              )}
            </div>
          )}

          {isAdmin && (
            <Link
              href="/settings"
              className={navItemClass(
                pathname === "/settings" ||
                  pathname.startsWith("/settings/")
              )}
            >
              <SettingsIcon className="h-5 w-5 shrink-0" />
              {!collapsed && <span>Settings</span>}
            </Link>
          )}
        </nav>

        <div className="border-t border-slate-200 p-3">
          {collapsed ? (
            <div className="flex flex-col items-center gap-1">
              <Link
                href="/store-select"
                className="flex justify-center rounded p-1 text-slate-500 hover:bg-slate-100"
                aria-label="Change store"
              >
                <StoreIcon className="h-5 w-5" />
              </Link>
              <button
                onClick={() => setConfirmingSignOut(true)}
                className="flex justify-center rounded p-1 text-slate-500 hover:bg-slate-100"
                aria-label="Sign out"
              >
                <LogOut className="h-5 w-5" />
              </button>
            </div>
          ) : (
            <div className="space-y-1.5">
              <p className="text-xs font-medium uppercase text-slate-400">
                Active store
              </p>
              <p className="text-sm font-medium text-slate-800">
                {activeStore?.name ?? (loading ? "Loading…" : "-")}
              </p>
              {employee && (
                <p className="text-xs text-slate-500">
                  Logged in as: {employee.name}
                </p>
              )}
              <div className="flex items-center gap-3">
                <Link
                  href="/store-select"
                  className="text-xs text-brand-600 hover:text-brand-700"
                >
                  Change
                </Link>
                <button
                  onClick={() => setConfirmingSignOut(true)}
                  className="text-xs text-slate-500 hover:text-slate-700"
                >
                  Sign out
                </button>
              </div>
            </div>
          )}
        </div>
      </aside>

      <div className="min-w-0 flex-1 overflow-y-auto bg-slate-50">
        <CelebrationBanner />
        {children}
      </div>

      {confirmingSignOut && (
        <Modal
          onClose={() => setConfirmingSignOut(false)}
          saving={signingOut}
        >
          <div className="w-full max-w-sm rounded-lg border border-slate-200 bg-white p-6 shadow-lg">
            <h2 className="mb-2 text-lg font-semibold text-slate-900">
              Sign out?
            </h2>
            <p className="mb-3 text-sm text-slate-600">
              You&apos;ll need to sign back in to keep working.
            </p>
            <div className="mt-4 flex gap-2">
              <button
                onClick={handleSignOut}
                disabled={signingOut}
                className="flex-1 rounded-md bg-brand-600 px-3 py-2 text-sm font-medium text-white hover:bg-brand-700 disabled:opacity-50"
              >
                {signingOut ? "Signing out…" : "Sign out"}
              </button>
              <button
                onClick={() => setConfirmingSignOut(false)}
                className="flex-1 rounded-md border border-slate-300 bg-white px-3 py-2 text-sm font-medium text-slate-700 hover:bg-slate-50"
              >
                Cancel
              </button>
            </div>
          </div>
        </Modal>
      )}
    </div>
  );
}
