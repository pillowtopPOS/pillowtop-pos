-- Regression check for migration 220 (company reference guards).
-- Needs the two-company fixture (FX_A / FX_B) and migration 219. One
-- transaction, rolls back. failed_checks must be 0.
begin;

create temp table r (name text, ok boolean, detail text);
grant all on r to public;

create function pg_temp.q(p_uid uuid, p_sql text) returns text
language plpgsql as $$
declare n int;
begin
  perform set_config('request.jwt.claim.sub', p_uid::text, true);
  perform set_config('request.jwt.claims',
    json_build_object('sub', p_uid, 'role', 'authenticated')::text, true);
  set local role authenticated;
  execute p_sql;
  get diagnostics n = row_count;
  reset role;
  return 'ok:' || n;
exception when others then
  reset role;
  return 'err:' || sqlerrm;
end $$;

insert into auth.users (id,email,raw_app_meta_data,raw_user_meta_data,created_at) values
 ('aaaaaaaa-1111-4000-8000-00000000000b','sales@example.com','{}','{}',now());
insert into public.employees (id, home_store_id, first_name, role, auth_user_id) values
 ('aaaaaaaa-2222-4000-8000-0000000000eb','aaaaaaaa-0000-4000-8000-0000000000a1','sales','sales','aaaaaaaa-1111-4000-8000-00000000000b');
insert into public.products (id, company_id, sku, item_name, price, cost) values
 ('aaaaaaaa-4444-4000-8000-0000000000d1','aaaaaaaa-0000-4000-8000-00000000000a','FXA1','FX A Mattress',200,100);
insert into public.customers (id, first_name,last_name,phone,email,street_address,city,state,zip_code,company_id) values
 ('aaaaaaaa-3333-4000-8000-0000000000c1','Exist','Cust','5551110000','old@example.com','9 Old','Denver','CO','80202','aaaaaaaa-0000-4000-8000-00000000000a');
-- a legacy A journey (superuser) that already points at a B customer, to prove
-- unrelated updates on old rows are not blocked
insert into public.sleep_journeys (id, customer_id, store_id, fulfillment_type, journey_number) values
 ('aaaaaaaa-5555-4000-8000-0000000000f9','bbbbbbbb-3333-4000-8000-0000000000c1','aaaaaaaa-0000-4000-8000-0000000000a1','pickup','SJ-LEGACY1');
insert into public.sleep_journeys (id, customer_id, store_id, fulfillment_type, journey_number) values
 ('aaaaaaaa-5555-4000-8000-0000000000f1','aaaaaaaa-3333-4000-8000-0000000000c1','aaaaaaaa-0000-4000-8000-0000000000a1','pickup','SJ-OWN0001');

do $t$
declare
  own uuid := 'aaaaaaaa-1111-4000-8000-000000000001';
  sal uuid := 'aaaaaaaa-1111-4000-8000-00000000000b';
  s_a text := 'aaaaaaaa-0000-4000-8000-0000000000a1';
  own_j text := 'aaaaaaaa-5555-4000-8000-0000000000f1';
  leg_j text := 'aaaaaaaa-5555-4000-8000-0000000000f9';
  cA text := 'aaaaaaaa-3333-4000-8000-0000000000c1';
  cB text := 'bbbbbbbb-3333-4000-8000-0000000000c1';
  pA text := 'aaaaaaaa-4444-4000-8000-0000000000d1';
  pB text := 'bbbbbbbb-4444-4000-8000-0000000000d1';
  res text; n int;
begin
  res := pg_temp.q(sal, format('update public.sleep_journeys set customer_id=%L where id=%L', cB, own_j));
  insert into r values ('update_journey_to_other_company_customer_blocked', res like 'err:Customer belongs%', res);
  res := pg_temp.q(sal, format('insert into public.sleep_journeys (customer_id, store_id, fulfillment_type) values (%L,%L,%L)', cB, s_a, 'pickup'));
  insert into r values ('insert_journey_with_other_company_customer_blocked', res like 'err:Customer belongs%', res);
  res := pg_temp.q(sal, format('update public.sleep_journeys set assigned_employee_id=%L where id=%L','bbbbbbbb-2222-4000-8000-0000000000e2', own_j));
  insert into r values ('assign_other_company_employee_blocked', res like 'err:Assigned employee%', res);
  res := pg_temp.q(sal, format('update public.sleep_journeys set store_id=%L where id=%L','bbbbbbbb-0000-4000-8000-0000000000b1', own_j));
  insert into r values ('move_to_other_company_store_blocked', res like 'err:%', res);
  res := pg_temp.q(sal, format('update public.sleep_journeys set product_id=%L where id=%L', pB, own_j));
  insert into r values ('journey_product_other_company_blocked', res like 'err:Product belongs%', res);

  -- allowed
  res := pg_temp.q(sal, format('update public.sleep_journeys set assigned_employee_id=%L where id=%L','aaaaaaaa-2222-4000-8000-0000000000eb', own_j));
  insert into r values ('assign_own_company_employee_allowed', res = 'ok:1', res);
  res := pg_temp.q(sal, format('update public.sleep_journeys set customer_id=%L, product_id=%L where id=%L', cA, pA, own_j));
  insert into r values ('own_company_customer_and_product_allowed', res = 'ok:1', res);
  res := pg_temp.q(sal, format('insert into public.sleep_journeys (customer_id, store_id, fulfillment_type) values (%L,%L,%L)', cA, s_a, 'pickup'));
  insert into r values ('insert_journey_own_company_allowed', res = 'ok:1', res);

  -- legacy row with bad reference: unrelated update not blocked
  res := pg_temp.q(own, format('update public.sleep_journeys set price=5 where id=%L', leg_j));
  insert into r values ('legacy_bad_ref_row_unrelated_update_allowed', res like 'ok:%', res);

  -- line items
  res := pg_temp.q(sal, format('insert into public.journey_line_items (journey_id, product_id, item_name, quantity, unit_price) values (%L,%L,%L,1,5)', own_j, pB, 'x'));
  insert into r values ('line_item_other_company_product_blocked', res like 'err:Product belongs%', res);
  res := pg_temp.q(sal, format('insert into public.journey_line_items (journey_id, product_id, item_name, quantity, unit_price, pickup_location_id) values (%L,%L,%L,1,5,%L)', own_j, pA, 'x', 'bbbbbbbb-0000-4000-8000-0000000000b2'));
  insert into r values ('line_item_other_company_pickup_location_blocked', res like 'err:Pickup location%', res);
  res := pg_temp.q(sal, format('insert into public.journey_line_items (journey_id, product_id, item_name, quantity, unit_price) values (%L,%L,%L,1,5)', own_j, pA, 'x'));
  insert into r values ('line_item_own_company_product_allowed_for_sales', res = 'ok:1', res);
  res := pg_temp.q(sal, format('insert into public.journey_line_items (journey_id, product_id, item_name, quantity, unit_price) values (%L,%L,%L,1,5)', 'bbbbbbbb-5555-4000-8000-0000000000f1', pA, 'x'));
  insert into r values ('line_item_on_other_company_journey_blocked', res like 'err:%', res);

  -- create_order still works for a plain sales employee
  res := pg_temp.q(sal, format($f$select public.create_order(%L::jsonb)$f$, jsonb_build_object(
    'customer', jsonb_build_object('id','c0000001-0000-4000-8000-000000000001','is_new',true,'first_name','S','last_name','T','phone','5550001','email','a@b.c'),
    'journey', jsonb_build_object('id','f0000001-0000-4000-8000-000000000001','store_id',s_a,'fulfillment_type','pickup','assigned_employee_id','aaaaaaaa-2222-4000-8000-0000000000eb'),
    'items', jsonb_build_array(jsonb_build_object('product_id',pA,'item_name','FX','quantity',1,'unit_price',200)),
    'mode','purchase')::text));
  insert into r values ('create_order_still_works_for_sales', res like 'ok:%', res);
end $t$;

-- service path (auth.uid() null) is not restricted
select set_config('request.jwt.claim.sub', '', true), set_config('request.jwt.claims', '', true);
do $t$
begin
  insert into public.sleep_journeys (customer_id, store_id, fulfillment_type, journey_number)
  values ('bbbbbbbb-3333-4000-8000-0000000000c1','aaaaaaaa-0000-4000-8000-0000000000a1','pickup','SJ-SVC0001');
  insert into r values ('service_path_unrestricted', true, '');
exception when others then
  insert into r values ('service_path_unrestricted', false, sqlerrm);
end $t$;

insert into r values ('helpers_not_callable_by_anon',
  not has_function_privilege('anon','public.journey_company_ref_problem(uuid,uuid,uuid,uuid)','execute')
  and not has_function_privilege('anon','public.line_item_company_ref_problem(uuid,uuid,uuid)','execute'), '');

select name, case when ok then 'PASS' else 'FAIL' end as result, detail from r order by 1;
select count(*) filter (where not ok) as failed_checks, count(*) as total_checks from r;
rollback;
