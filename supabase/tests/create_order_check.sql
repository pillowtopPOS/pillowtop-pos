-- Regression check for migration 219 (create_order).
-- Needs the two-company fixture (FX_A / FX_B). One transaction, rolls back.
-- Prints one row per check and a summary row: failed_checks must be 0.
begin;

create temp table r (name text, ok boolean, detail text);
grant all on r to public;

-- run a query as an authenticated user; return its single value, or err:<msg>
create function pg_temp.q(p_uid uuid, p_sql text) returns text
language plpgsql as $$
declare v text;
begin
  perform set_config('request.jwt.claim.sub', p_uid::text, true);
  perform set_config('request.jwt.claims',
    json_build_object('sub', p_uid, 'role', 'authenticated')::text, true);
  set local role authenticated;
  execute p_sql into v;
  reset role;
  return v;
exception when others then
  reset role;
  return 'err:' || sqlerrm;
end $$;

create function pg_temp.payload(p_cust uuid, p_new boolean, p_journey uuid,
  p_store uuid, p_mode text, p_items jsonb, p_phone text default '5550000001')
returns text language sql as $$
  select jsonb_build_object(
    'customer', jsonb_build_object('id', p_cust, 'is_new', p_new,
      'first_name','Co','last_name','Test','is_company',false,
      'phone', p_phone,'phone2','','email','co@example.com','referral_source','',
      'street_address','1 Main','street_address_line_2','','city','Denver','state','CO','zip_code','80202'),
    'journey', jsonb_build_object('id', p_journey,'store_id', p_store,
      'fulfillment_type','pickup','product_summary','x'),
    'items', p_items,
    'mode', p_mode
  )::text
$$;

-- fixture additions as superuser
insert into auth.users (id,email,raw_app_meta_data,raw_user_meta_data,created_at) values
 ('aaaaaaaa-1111-4000-8000-00000000000b','sales@example.com','{}','{}',now());
insert into public.employees (id, home_store_id, first_name, role, auth_user_id) values
 ('aaaaaaaa-2222-4000-8000-0000000000eb','aaaaaaaa-0000-4000-8000-0000000000a1','sales','sales','aaaaaaaa-1111-4000-8000-00000000000b');
insert into public.products (id, company_id, sku, item_name, price, cost) values
 ('aaaaaaaa-4444-4000-8000-0000000000d1','aaaaaaaa-0000-4000-8000-00000000000a','FXA1','FX A Mattress',200,100);
insert into public.customers (id, first_name,last_name,phone,email,street_address,city,state,zip_code,company_id) values
 ('aaaaaaaa-3333-4000-8000-0000000000c1','Exist','Cust','5551110000','old@example.com','9 Old','Denver','CO','80202','aaaaaaaa-0000-4000-8000-00000000000a');

do $t$
declare
  own uuid := 'aaaaaaaa-1111-4000-8000-000000000001';
  sal uuid := 'aaaaaaaa-1111-4000-8000-00000000000b';
  s_a uuid := 'aaaaaaaa-0000-4000-8000-0000000000a1';
  s_b uuid := 'bbbbbbbb-0000-4000-8000-0000000000b1';
  p_a text := 'aaaaaaaa-4444-4000-8000-0000000000d1';
  p_b text := 'bbbbbbbb-4444-4000-8000-0000000000d1';
  items jsonb;
  res text; j jsonb; n int; n2 int; n3 int;
  c1 uuid := 'c0000001-0000-4000-8000-000000000001';
  j1 uuid := 'f0000001-0000-4000-8000-000000000001';
  c2 uuid := 'c0000002-0000-4000-8000-000000000002';
  j2 uuid := 'f0000002-0000-4000-8000-000000000002';
  c3 uuid := 'c0000003-0000-4000-8000-000000000003';
  j3 uuid := 'f0000003-0000-4000-8000-000000000003';
  j4 uuid := 'f0000004-0000-4000-8000-000000000004';
  c5 uuid := 'c0000005-0000-4000-8000-000000000005';
  j5 uuid := 'f0000005-0000-4000-8000-000000000005';
  j6 uuid := 'f0000006-0000-4000-8000-000000000006';
  j7 uuid := 'f0000007-0000-4000-8000-000000000007';
  j8 uuid := 'f0000008-0000-4000-8000-000000000008';
  j9 uuid := 'f0000009-0000-4000-8000-000000000009';
  jA uuid := 'f000000a-0000-4000-8000-00000000000a';
  jB uuid := 'f000000b-0000-4000-8000-00000000000b';
  jC uuid := 'f000000c-0000-4000-8000-00000000000c';
  cA uuid := 'aaaaaaaa-3333-4000-8000-0000000000c1';
  cB uuid := 'bbbbbbbb-3333-4000-8000-0000000000c1';
  jBfx uuid := 'bbbbbbbb-5555-4000-8000-0000000000f1';
begin
  items := jsonb_build_array(jsonb_build_object('product_id',p_a,'item_name','FX A Mattress','quantity',2,'unit_price',200));

  -- 1 purchase, new customer
  res := pg_temp.q(own, format('select public.create_order(%L::jsonb)::text', pg_temp.payload(c1,true,j1,s_a,'purchase',items)));
  j := case when res like 'err:%' then null else res::jsonb end;
  insert into r values ('purchase_new_customer_returns_fresh', j is not null and (j->>'already_existed')='false' and j->>'journey_number' is not null, res);
  select count(*) into n from public.customers where id=c1 and company_id='aaaaaaaa-0000-4000-8000-00000000000a';
  insert into r values ('purchase_customer_row_in_company_a', n=1, n::text);
  select count(*) into n from public.sleep_journeys where id=j1 and current_state='Quoted' and price=400;
  insert into r values ('purchase_journey_quoted_price_synced', n=1, n::text);
  select count(*) into n from public.journey_line_items where journey_id=j1;
  insert into r values ('purchase_one_line_item', n=1, n::text);
  select count(*) into n from public.journey_events where journey_id=j1 and event_type='quote_sent';
  insert into r values ('purchase_has_no_quote_event', n=0, n::text);
  select count(*) into n from public.journey_events where journey_id=j1 and event_type='line_item_added';
  insert into r values ('purchase_line_item_added_event_fired', n>=1, n::text);

  -- 2 quote mode with notes
  res := pg_temp.q(own, format('select public.create_order((%L::jsonb || jsonb_build_object(''quote_notes'',''hello''))::text::jsonb)::text', pg_temp.payload(c2,true,j2,s_a,'quote',items)));
  insert into r values ('quote_returns_ok', res not like 'err:%', res);
  select count(*) into n from public.journey_events where journey_id=j2 and event_type='quote_sent'
    and (event_data->>'amount')::numeric=400 and event_data->>'notes'='hello'
    and triggered_by is not null;
  insert into r values ('quote_event_amount_notes_triggered_by', n=1, n::text);

  -- 3 idempotent retry (same payload, same ids)
  res := pg_temp.q(own, format('select public.create_order(%L::jsonb)::text', pg_temp.payload(c1,true,j1,s_a,'purchase',items)));
  insert into r values ('retry_returns_already_existed', res not like 'err:%' and (res::jsonb->>'already_existed')='true', res);
  select count(*) into n from public.sleep_journeys where id=j1;
  select count(*) into n2 from public.journey_line_items where journey_id=j1;
  select count(*) into n3 from public.customers where id=c1;
  insert into r values ('retry_writes_nothing', n=1 and n2=1 and n3=1, n||'/'||n2||'/'||n3);
  res := pg_temp.q(own, format('select public.create_order(%L::jsonb)::text', pg_temp.payload(c2,true,j2,s_a,'quote',items)));
  select count(*) into n from public.journey_events where journey_id=j2 and event_type='quote_sent';
  insert into r values ('quote_retry_does_not_duplicate_event', n=1, n::text);

  -- 4 existing customer: reused, phone written back, no new customer
  select count(*) into n from public.customers;
  res := pg_temp.q(own, format('select public.create_order(%L::jsonb)::text', pg_temp.payload(cA,false,j3,s_a,'purchase',items,'5559998888')));
  select count(*) into n2 from public.customers;
  insert into r values ('existing_customer_no_new_row', res not like 'err:%' and n=n2, res);
  select count(*) into n from public.customers where id=cA and regexp_replace(coalesce(phone,''),'\D','','g') like '%9998888';
  insert into r values ('existing_customer_phone_written_back', n=1, n::text);

  -- 5 atomic rollback: failure AFTER customer and journey insert (missing unit_price)
  res := pg_temp.q(own, format('select public.create_order(%L::jsonb)::text',
    pg_temp.payload(c5,true,j5,s_a,'purchase',jsonb_build_array(jsonb_build_object('product_id',p_a,'item_name','x','quantity',1)))));
  select count(*) into n from public.customers where id=c5;
  select count(*) into n2 from public.sleep_journeys where id=j5;
  insert into r values ('late_failure_rolls_back_customer_and_journey', res like 'err:%' and n=0 and n2=0, res||' c='||n||' j='||n2);

  -- 6 product from another company
  res := pg_temp.q(own, format('select public.create_order(%L::jsonb)::text',
    pg_temp.payload(gen_random_uuid(),true,j6,s_a,'purchase',jsonb_build_array(jsonb_build_object('product_id',p_b,'item_name','x','quantity',1,'unit_price',1)))));
  select count(*) into n from public.sleep_journeys where id=j6;
  insert into r values ('other_company_product_rejected', res like 'err:%catalog%' and n=0, res);

  -- 7 other company's store
  res := pg_temp.q(own, format('select public.create_order(%L::jsonb)::text', pg_temp.payload(gen_random_uuid(),true,j7,s_b,'purchase',items)));
  select count(*) into n from public.sleep_journeys where id=j7;
  insert into r values ('other_company_store_rejected', res like 'err:Store not found%' and n=0, res);

  -- 8 other company's customer (existing and claimed-new)
  res := pg_temp.q(own, format('select public.create_order(%L::jsonb)::text', pg_temp.payload(cB,false,j8,s_a,'purchase',items,'5557776666')));
  select count(*) into n from public.sleep_journeys where id=j8;
  select count(*) into n2 from public.customers where id=cB and phone like '%7776666%';
  insert into r values ('other_company_customer_rejected', res like 'err:Customer not found%' and n=0 and n2=0, res);
  res := pg_temp.q(own, format('select public.create_order(%L::jsonb)::text', pg_temp.payload(cB,true,j8,s_a,'purchase',items,'5557776666')));
  select count(*) into n from public.sleep_journeys where id=j8;
  select count(*) into n2 from public.customers where id=cB and phone like '%7776666%';
  insert into r values ('other_company_customer_claimed_new_rejected', res like 'err:%' and n=0 and n2=0, res);

  -- 9 journey id collision with other company's journey
  res := pg_temp.q(own, format('select public.create_order(%L::jsonb)::text', pg_temp.payload(gen_random_uuid(),true,jBfx,s_a,'purchase',items)));
  select count(*) into n from public.sleep_journeys where id=jBfx and store_id=s_b;
  select count(*) into n2 from public.journey_line_items where journey_id=jBfx;
  insert into r values ('other_company_journey_id_untouched', res like 'err:%' and n=1 and n2=1, res);

  -- 10 bad input
  res := pg_temp.q(own, format('select public.create_order(%L::jsonb)::text', pg_temp.payload(gen_random_uuid(),true,j9,s_a,'purchase','[]'::jsonb)));
  insert into r values ('empty_cart_rejected', res like 'err:An order needs%', res);
  res := pg_temp.q(own, format('select public.create_order(%L::jsonb)::text', pg_temp.payload(gen_random_uuid(),true,j9,s_a,'purchase',jsonb_build_array(jsonb_build_object('product_id',p_a,'item_name','x','quantity',0,'unit_price',1)))));
  insert into r values ('zero_quantity_rejected', res like 'err:Every line item%', res);
  res := pg_temp.q(own, format('select public.create_order((%L::jsonb - ''mode'')::text::jsonb)::text', pg_temp.payload(gen_random_uuid(),true,jA,s_a,'purchase',items)));
  select count(*) into n from public.sleep_journeys where id=jA;
  insert into r values ('missing_mode_rejected', res like 'err:%' and n=0, res);
  res := pg_temp.q(own, format('select public.create_order((%L::jsonb #- ''{journey,fulfillment_type}'')::text::jsonb)::text', pg_temp.payload(gen_random_uuid(),true,jB,s_a,'purchase',items)));
  select count(*) into n from public.sleep_journeys where id=jB;
  insert into r values ('missing_fulfillment_rejected', res like 'err:%' and n=0, res);

  -- 11 plain sales employee can create an order (same as direct inserts today)
  res := pg_temp.q(sal, format('select public.create_order(%L::jsonb)::text', pg_temp.payload(gen_random_uuid(),true,jC,s_a,'purchase',items)));
  insert into r values ('sales_employee_can_create_order', res not like 'err:%', res);

  -- 12 assigned employee: other company rejected, own company allowed (as sales, self)
  res := pg_temp.q(own, format('select public.create_order((%L::jsonb || jsonb_build_object(''journey'', (%L::jsonb->''journey'') || jsonb_build_object(''assigned_employee_id'',''bbbbbbbb-2222-4000-8000-0000000000e2'')))::text::jsonb)::text',
     pg_temp.payload(gen_random_uuid(),true,'f000000d-0000-4000-8000-00000000000d',s_a,'purchase',items), pg_temp.payload(gen_random_uuid(),true,gen_random_uuid(),s_a,'purchase',items)));
  select count(*) into n from public.sleep_journeys where id='f000000d-0000-4000-8000-00000000000d';
  insert into r values ('other_company_assignee_rejected', res like 'err:Assigned employee%' and n=0, res);
  res := pg_temp.q(sal, format('select public.create_order((%L::jsonb || jsonb_build_object(''journey'', (%L::jsonb->''journey'') || jsonb_build_object(''assigned_employee_id'',''aaaaaaaa-2222-4000-8000-0000000000eb'')))::text::jsonb)::text',
     pg_temp.payload(gen_random_uuid(),true,'f000000e-0000-4000-8000-00000000000e',s_a,'purchase',items), pg_temp.payload(gen_random_uuid(),true,gen_random_uuid(),s_a,'purchase',items)));
  insert into r values ('sales_assigns_own_company_employee', res not like 'err:%', res);

  -- 13 pickup location of another company rejected
  res := pg_temp.q(own, format('select public.create_order(%L::jsonb)::text',
    pg_temp.payload(gen_random_uuid(),true,'f000000f-0000-4000-8000-00000000000f',s_a,'purchase',
      jsonb_build_array(jsonb_build_object('product_id',p_a,'item_name','x','quantity',1,'unit_price',1,'pickup_location_id','bbbbbbbb-0000-4000-8000-0000000000b2')))));
  select count(*) into n from public.sleep_journeys where id='f000000f-0000-4000-8000-00000000000f';
  insert into r values ('other_company_pickup_location_rejected', res like 'err:Pickup location%' and n=0, res);
end $t$;

-- grants
insert into r values ('anon_cannot_execute', not has_function_privilege('anon','public.create_order(jsonb)','execute'), '');
insert into r values ('authenticated_can_execute', has_function_privilege('authenticated','public.create_order(jsonb)','execute'), '');
insert into r values ('helpers_not_callable_by_anon', not has_function_privilege('anon','public.order_product_in_my_company(uuid)','execute') and not has_function_privilege('anon','public.order_employee_in_my_company(uuid)','execute'), '');
insert into r values ('function_is_security_invoker', not (select prosecdef from pg_proc where oid='public.create_order(jsonb)'::regprocedure), '');

select name, case when ok then 'PASS' else 'FAIL' end as result, detail from r order by 1;
select count(*) filter (where not ok) as failed_checks, count(*) as total_checks from r;
rollback;
