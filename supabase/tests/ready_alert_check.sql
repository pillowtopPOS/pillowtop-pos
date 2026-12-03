-- Ready-to-schedule alert check. This is not a migration.
--
-- Run in a Postgres harness AFTER installing migrations through 199.
-- It creates throwaway companies, stores, auth.users, employees,
-- journeys, lines and interactions inside a transaction, asserts the
-- RPC's eligibility, store scope, ready definition, call exclusion,
-- cap and company isolation, and rolls back. Every assertion raises
-- on failure; completing the DO block means everything passed.

begin;

-- ---- privilege check row ----
select
  'privileges' as section,
  has_function_privilege(
    'anon', 'public.get_ready_to_schedule_alert(uuid)', 'execute'
  ) as alert_exec_anon,
  has_function_privilege(
    'public', 'public.get_ready_to_schedule_alert(uuid)', 'execute'
  ) as alert_exec_public,
  has_function_privilege(
    'authenticated', 'public.get_ready_to_schedule_alert(uuid)', 'execute'
  ) as alert_exec_auth;
-- Expected: false, false, true.

-- ---- fixtures ----
insert into public.companies (name, business_timezone)
values ('__rts_test__', 'America/Denver'), ('__rts_other__', 'America/Denver');

insert into public.customers (
  first_name, last_name, phone, email,
  street_address, city, state, zip_code
) values
  ('RTS', 'One', '1', 'rts1@example.com', '1 Co St', 'Denver', 'CO', '80202'),
  ('RTS', 'Two', '2', 'rts2@example.com', '2 Co St', 'Denver', 'CO', '80202');

do $$
declare
  v_company uuid;
  v_other uuid;
  v_store uuid;
  v_other_store uuid;
  v_owner uuid;
  v_sales uuid;
  v_other_user uuid;
  v_cust uuid;
  v_other_cust uuid;
  v_product uuid;
  v_res jsonb;
  v_err text;
  v_ids uuid[] := '{}';
  v_i int;
  v_j uuid;
begin
  select id into v_company from public.companies where name = '__rts_test__';
  select id into v_other from public.companies where name = '__rts_other__';
  select id into v_cust from public.customers where email = 'rts1@example.com';
  select id into v_other_cust from public.customers where email = 'rts2@example.com';

  insert into public.stores (company_id, name)
  values (v_company, '__rts_store__') returning id into v_store;
  insert into public.stores (company_id, name)
  values (v_other, '__rts_other_store__') returning id into v_other_store;

  v_owner := gen_random_uuid();
  v_sales := gen_random_uuid();
  v_other_user := gen_random_uuid();
  insert into auth.users (
    id, email, raw_app_meta_data, raw_user_meta_data, created_at
  ) values
    (v_owner, '__rts_owner__@example.com', '{}'::jsonb, '{}'::jsonb, now()),
    (v_sales, '__rts_sales__@example.com', '{}'::jsonb, '{}'::jsonb, now()),
    (v_other_user, '__rts_other__@example.com', '{}'::jsonb, '{}'::jsonb, now());
  -- employees.name is GENERATED from first_name + last_name (010), so
  -- the insert writes first_name directly.
  insert into public.employees (home_store_id, first_name, role, auth_user_id)
  values
    (v_store, '__rts_owner_emp__', 'owner', v_owner),
    (v_store, '__rts_sales_emp__', 'sales', v_sales),
    (v_other_store, '__rts_other_emp__', 'owner', v_other_user);

  insert into public.products (company_id, sku, item_name, charge_type)
  values (v_company, 'RTS-1', '__rts_goods__', 'GOODS')
  returning id into v_product;

  -- Journeys at the test store. Every one gets one GOODS line with no
  -- fulfillment override except j7 (all lines overridden to pickup).
  for v_i in 1..8 loop
    insert into public.sleep_journeys (
      customer_id, store_id, fulfillment_type
    ) values (v_cust, v_store, 'delivery')
    returning id into v_j;
    v_ids := v_ids || v_j;
    insert into public.journey_line_items (
      journey_id, product_id, item_name, quantity, unit_price
    ) values (v_j, v_product, 'Goods', 1, 100.00);
  end loop;
  -- j1: plain ready delivery -> shows.
  -- j2: pickup journey -> excluded.
  update public.sleep_journeys set fulfillment_type = 'pickup'
  where id = v_ids[2];
  -- j7: delivery journey whose only line is pickup-overridden -> out.
  update public.journey_line_items
  set fulfillment_type_override = 'pickup'
  where journey_id = v_ids[7];
  -- j8: ready but cancelled -> excluded.
  update public.sleep_journeys set cancelled_at = now()
  where id = v_ids[8];

  -- The state trigger derives current_state from payments and reverts
  -- direct writes; force the test states with triggers off, then put
  -- them back.
  set local session_replication_role = replica;
  -- j3: delivery but not Ready to Schedule -> excluded.
  update public.sleep_journeys set current_state = 'Sold'
  where id = v_ids[3];
  update public.sleep_journeys
  set current_state = 'Ready to Schedule'::public.journey_state
  where id in (v_ids[1], v_ids[2], v_ids[4], v_ids[5], v_ids[6], v_ids[7], v_ids[8]);
  set local session_replication_role = origin;

  -- Verify the forced states stuck before asserting anything on them.
  if (select count(*) from public.sleep_journeys
      where id = any(v_ids)
        and current_state = 'Ready to Schedule'::public.journey_state
     ) <> 7
     or (select current_state::text from public.sleep_journeys
         where id = v_ids[3]) <> 'Sold' then
    raise exception 'fixture: forced journey states did not stick';
  end if;

  insert into public.journey_interactions (
    journey_id, customer_id, company_id, interaction_type, channel,
    direction, summary, purpose, contact_outcome, occurred_at
  ) values
    (v_ids[4], v_cust, v_company, 'called_customer', 'phone_outbound',
     'outbound', 'tried now', 'SCHEDULING', 'no_answer', now()),
    (v_ids[5], v_cust, v_company, 'called_customer', 'phone_outbound',
     'outbound', 'tried a day ago', 'SCHEDULING', 'voicemail',
     now() - interval '25 hours'),
    (v_ids[6], v_cust, v_company, 'called_customer', 'phone_outbound',
     'outbound', 'non-scheduling call', 'GENERAL', null, now());

  -- A ready delivery order at the OTHER company's store. Insert it
  -- and its line normally (triggers on, so journey_number etc. fire),
  -- then force the state with triggers off.
  insert into public.sleep_journeys (
    customer_id, store_id, fulfillment_type
  ) values (v_other_cust, v_other_store, 'delivery')
  returning id into v_j;
  insert into public.journey_line_items (
    journey_id, product_id, item_name, quantity, unit_price
  ) values (v_j, v_product, 'Goods', 1, 50.00);
  set local session_replication_role = replica;
  update public.sleep_journeys
  set current_state = 'Ready to Schedule'::public.journey_state
  where id = v_j;
  set local session_replication_role = origin;
  if (select current_state::text from public.sleep_journeys
      where id = v_j) <> 'Ready to Schedule' then
    raise exception 'fixture: other-company state did not stick';
  end if;

  -- ---- a. eligibility + item content ----
  perform set_config('request.jwt.claim.sub', v_owner::text, true);
  perform set_config(
    'request.jwt.claims',
    json_build_object('sub', v_owner::text)::text,
    true
  );
  v_res := public.get_ready_to_schedule_alert(null);
  if v_res ->> 'eligible' is distinct from 'true'
     or v_res ->> 'store_id' is distinct from v_store::text
     or v_res ->> 'store_name' is distinct from '__rts_store__' then
    raise exception 'a: eligibility or store resolution wrong: %', v_res;
  end if;
  -- Only j1, j5, j6 qualify: j2 pickup, j3 not ready, j4 recent
  -- SCHEDULING call, j7 all-pickup lines, j8 cancelled. j6's
  -- non-SCHEDULING call does not exclude the order.
  if (v_res ->> 'count')::int <> 3 then
    raise exception 'a: expected count 3, got %', v_res;
  end if;
  if not exists (
    select 1 from jsonb_array_elements(v_res -> 'items') i
    where i ->> 'journey_id' = v_ids[1]::text
      and i ->> 'customer_name' = 'RTS One'
      and i ->> 'ready_since' is not null
      and i ->> 'po_number' is null
  ) or not exists (
    select 1 from jsonb_array_elements(v_res -> 'items') i
    where i ->> 'journey_id' = v_ids[5]::text
  ) or not exists (
    select 1 from jsonb_array_elements(v_res -> 'items') i
    where i ->> 'journey_id' = v_ids[6]::text
  ) then
    raise exception 'a: wrong item set: %', v_res;
  end if;

  -- ---- b. same result for a store-scoped sales caller ----
  perform set_config('request.jwt.claim.sub', v_sales::text, true);
  perform set_config(
    'request.jwt.claims',
    json_build_object('sub', v_sales::text)::text,
    true
  );
  v_res := public.get_ready_to_schedule_alert(v_store);
  if (v_res ->> 'count')::int <> 3 then
    raise exception 'b: sales at the same store must see count 3: %', v_res;
  end if;

  -- ---- c. store scope: another company's store raises ----
  begin
    perform public.get_ready_to_schedule_alert(v_other_store);
    raise exception 'c: cross-company store must raise';
  exception
    when others then
      v_err := sqlerrm;
  end;
  if v_err not like '%That store is not in your company%' then
    raise exception 'c: wrong error: %', v_err;
  end if;

  -- ---- d. company isolation: the other company sees only its own ----
  perform set_config('request.jwt.claim.sub', v_other_user::text, true);
  perform set_config(
    'request.jwt.claims',
    json_build_object('sub', v_other_user::text)::text,
    true
  );
  v_res := public.get_ready_to_schedule_alert(null);
  if (v_res ->> 'count')::int <> 1
     or v_res ->> 'store_id' is distinct from v_other_store::text then
    raise exception 'd: other company must see exactly its own order: %', v_res;
  end if;

  -- ---- e. cap: 50 items, count is the true total ----
  perform set_config('request.jwt.claim.sub', v_owner::text, true);
  perform set_config(
    'request.jwt.claims',
    json_build_object('sub', v_owner::text)::text,
    true
  );
  for v_i in 1..55 loop
    insert into public.sleep_journeys (
      customer_id, store_id, fulfillment_type
    ) values (v_cust, v_store, 'delivery')
    returning id into v_j;
    v_ids := v_ids || v_j;
    insert into public.journey_line_items (
      journey_id, product_id, item_name, quantity, unit_price
    ) values (v_j, v_product, 'Goods', 1, 10.00);
  end loop;
  set local session_replication_role = replica;
  update public.sleep_journeys
  set current_state = 'Ready to Schedule'::public.journey_state
  where id = any(v_ids[9:]);
  set local session_replication_role = origin;
  if (select count(*) from public.sleep_journeys
      where store_id = v_store
        and current_state = 'Ready to Schedule'::public.journey_state
     ) <> 62 then
    raise exception 'e: 62 ready journeys expected after the bulk insert';
  end if;
  v_res := public.get_ready_to_schedule_alert(null);
  if (v_res ->> 'count')::int <> 58 then
    raise exception 'e: count must be the true total 58: %', v_res ->> 'count';
  end if;
  if jsonb_array_length(v_res -> 'items') <> 50 then
    raise exception 'e: items must cap at 50: %',
      jsonb_array_length(v_res -> 'items');
  end if;
end;
$$;

rollback;
