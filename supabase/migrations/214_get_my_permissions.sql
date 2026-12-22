-- PillowTop POS: migration 214 -- one permissions RPC for the Board.
--
-- A Board hard load fires ~11 separate rpc/has_permission calls (Board
-- 4, Sidebar 4, fetchMyWorkCount 2, confirmation gate 1). Each is its
-- own network round trip + its own employees->stores caller lookup.
-- get_my_permissions() returns the caller's whole permission set in
-- ONE call so the client can answer every key from a cached map.
--
-- Zero logic drift by construction: this function only CALLS
-- public.has_permission(key) once per catalog key. Owner shortcut,
-- employee_permission_overrides, role_permission_grants and the
-- inactive-employee false all come from there -- nothing is
-- re-implemented here or duplicated to the client.
--
-- The catalog is the is_valid_permission_key whitelist verbatim
-- (latest definition: migration 190). Every key the app can pass is
-- whitelist-gated at write time (set_role_permission /
-- set_employee_permission), so this list covers every key that can
-- ever be granted, overridden, or queried. IMPORTANT: when a future
-- migration adds keys to is_valid_permission_key it must also add
-- them here -- same copy-the-whole-list discipline the whitelist
-- itself already follows.
--
-- Caller is always auth.uid() (same as has_permission); there is no
-- employee or company argument. A signed-in user with no employee row
-- gets every key back false, matching has_permission's false.
--
-- Idempotent. No table, policy, or other function is touched.

create or replace function public.get_my_permissions()
returns table(permission_key text, allowed boolean)
language plpgsql
stable
security definer
set search_path = public
as $$
declare
  v_key text;
begin
  foreach v_key in array array[
    'sleep_trial.manage_concerns',
    'sleep_trial.start_exchange',
    'sleep_trial.start_return',
    'sleep_trial.request_exceptions',
    'sleep_trial.approve_exceptions',
    'sleep_trial.approve_own_exceptions',
    'sleep_trial.approve_return_exceptions',
    'sleep_trial.override_protector',
    'sleep_trial.correct_dates',
    'sleep_trial.manage_policy',
    'sleep_trial.view_policy_details',
    'inventory.reduce_below_committed',
    'sleep_trial.complete_exchange',
    'inventory.inspect_returns',
    'inventory.manage_inspection_checklist',
    'sleep_trial.void_refund',
    'sleep_trial.reopen_action',
    'units.assign',
    'units.unassign',
    'units.override_set',
    'units.swap',
    'units.void',
    'units.manage_settings',
    'inventory.receive_po',
    'delivery.manage_trucks',
    'delivery.manage_calendar',
    'delivery.book_inside_cutoff',
    'delivery.log_confirmation_calls',
    'delivery.set_windows',
    'orders.mark_fulfilled',
    'orders.backdate_fulfillment',
    'delivery.finalize',
    'orders.pickup_any_location',
    'payments.record_refund',
    'payments.adjust_refund_amount',
    'commission.manage',
    'commission.view_own',
    'commission.payouts_view',
    'commission.payouts_manage',
    'commission.spiffs_manage',
    'commission.spiffs_log_review',
    'tax.manage',
    'tax.exempt',
    'tax.waive_fee'
  ]
  loop
    permission_key := v_key;
    allowed := public.has_permission(v_key);
    return next;
  end loop;
end;
$$;

revoke all on function public.get_my_permissions() from public;
revoke all on function public.get_my_permissions() from anon;
grant execute on function public.get_my_permissions() to authenticated;
grant execute on function public.get_my_permissions() to service_role;
