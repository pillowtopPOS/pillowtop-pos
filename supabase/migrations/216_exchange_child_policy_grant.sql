-- 216: give signed-in users execute on exchange_child_open_for_lines(uuid) again.
--
-- Migration 215 revoked it as one of 14 "internal" functions. That was a mistake:
-- the INSERT, UPDATE and DELETE row-level-security policies on journey_line_items
-- call it, and policy expressions run as the signed-in user, so every line-item
-- write failed with "permission denied for function exchange_child_open_for_lines"
-- (found by the live sanity batch after 215: Create Purchase failed).
--
-- The function only returns a boolean, and in the policies it is ANDed with
-- journey_id IN (select my_journey_ids()). The other 13 revokes in 215 stay.
-- Idempotent.

revoke execute on function public.exchange_child_open_for_lines(uuid) from public, anon;
grant execute on function public.exchange_child_open_for_lines(uuid) to authenticated, service_role;

do $$
begin
  if not has_function_privilege('authenticated', 'public.exchange_child_open_for_lines(uuid)', 'execute') then
    raise exception '216 failed: authenticated cannot execute exchange_child_open_for_lines';
  end if;
  if has_function_privilege('anon', 'public.exchange_child_open_for_lines(uuid)', 'execute') then
    raise exception '216 failed: anon can execute exchange_child_open_for_lines';
  end if;
  if not has_function_privilege('service_role', 'public.exchange_child_open_for_lines(uuid)', 'execute') then
    raise exception '216 failed: service_role cannot execute exchange_child_open_for_lines';
  end if;
end $$;
