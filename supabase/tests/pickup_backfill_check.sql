-- Pickup backfill check (migration 207). This is not a migration.
--
-- Run in a Postgres harness AFTER installing migration 207. It builds a
-- throwaway company, store, owner employee, customer and a stocked
-- product inside a transaction that rolls back. Every assertion raises
-- on failure; completing the DO block means everything passed.
--
-- The UPDATE below must stay verbatim-identical to the statement in
-- supabase/migrations/207_pickup_backfill.sql — the test exercises the
-- exact predicate the migration ships.

begin;

insert into public.companies (name, business_timezone)
values ('__pbc__', 'America/Denver');
insert into public.stores (company_id, name, street_address, city, state, zip_code)
select id, '__pbc_store__', '100 Store St', 'Denver', 'CO', '80202'
from public.companies where name = '__pbc__';
insert into public.customers (
  first_name, last_name, phone, email,
  street_address, city, state, zip_code
) values
  ('PB', 'Co', '1', 'pbc-co@example.com', '1 Co St', 'Denver', 'CO', '80202');

do $$
declare
  v_company uuid;
  v_store uuid;
  v_c uuid;
  v_prod uuid;
  v_owner uuid := gen_random_uuid();
  v_owner_id uuid;

  v_d1 date := current_date + 1;

  v_jMatch uuid;
  v_jMix uuid;
  v_jDel uuid;
  v_jStop uuid;
  v_jCancel uuid;
  v_jFulf uuid;
  v_line uuid;
  v_type text;
  v_count integer;
begin
  select id into v_company from public.companies where name = '__pbc__';
  select id into v_store from public.stores where name = '__pbc_store__';
  select id into v_c from public.customers where email = 'pbc-co@example.com';

  insert into auth.users (
    id, email, raw_app_meta_data, raw_user_meta_data, created_at
  ) values
    (v_owner, '__pbc_owner__@example.com', '{}'::jsonb, '{}'::jsonb, now());

  insert into public.employees (home_store_id, first_name, role, auth_user_id)
  values (v_store, '__pbc_owner__', 'owner', v_owner);
  select id into v_owner_id from public.employees
    where auth_user_id = v_owner;

  insert into public.products (company_id, sku, item_name, price)
  values (v_company, 'PBC-STOCK', 'Stocked Pillow', 60.00);
  select id into v_prod from public.products where sku = 'PBC-STOCK';

  insert into public.inventory_positions (
    variant_id, location_id, sublocation_id, disposition,
    on_hand_quantity, committed_quantity
  ) values (v_prod, v_store, null, 'Prime', 10, 0);

  perform set_config('request.jwt.claim.sub', v_owner::text, true);
  perform set_config('request.jwt.claims',
    json_build_object('sub', v_owner::text)::text, true);

  insert into public.reservation_policies (company_id, trigger_type)
  values (v_company, 'order_creation')
  on conflict (company_id) do update set trigger_type = 'order_creation';

  -- ======================================================================
  -- Fixtures.
  -- ======================================================================

  -- MATCH: order-level 'delivery', every line pickup override.
  insert into public.sleep_journeys (customer_id, store_id, fulfillment_type)
  values (v_c, v_store, 'delivery') returning id into v_jMatch;
  insert into public.journey_line_items (journey_id, item_name, quantity, unit_price, product_id, fulfillment_type_override, pickup_location_id)
  values
    (v_jMatch, 'Pillow', 1, 60.00, v_prod, 'pickup', v_store),
    (v_jMatch, 'Sheets', 1, 40.00, v_prod, 'pickup', v_store);

  -- MIXED: one pickup override, one delivery-effective line.
  insert into public.sleep_journeys (customer_id, store_id, fulfillment_type)
  values (v_c, v_store, 'delivery') returning id into v_jMix;
  insert into public.journey_line_items (journey_id, item_name, quantity, unit_price, product_id, fulfillment_type_override, pickup_location_id)
  values
    (v_jMix, 'Pillow', 1, 60.00, v_prod, 'pickup', v_store),
    (v_jMix, 'Mattress', 1, 137.00, v_prod, null, null);

  -- DELIVERY: order-level 'delivery', no overrides.
  insert into public.sleep_journeys (customer_id, store_id, fulfillment_type)
  values (v_c, v_store, 'delivery') returning id into v_jDel;
  insert into public.journey_line_items (journey_id, item_name, quantity, unit_price, product_id)
  values (v_jDel, 'Mattress', 1, 137.00, v_prod);

  -- BOOKED STOP: all-pickup lines but a truck is already booked.
  insert into public.sleep_journeys (customer_id, store_id, fulfillment_type)
  values (v_c, v_store, 'delivery') returning id into v_jStop;
  insert into public.journey_line_items (journey_id, item_name, quantity, unit_price, product_id, fulfillment_type_override, pickup_location_id)
  values (v_jStop, 'Pillow', 1, 60.00, v_prod, 'pickup', v_store);
  insert into public.delivery_stops (company_id, store_id, journey_id, delivery_date, status, booked_by)
  values (v_company, v_store, v_jStop, v_d1, 'BOOKED', v_owner_id);

  -- CANCELLED: all-pickup lines, cancelled.
  insert into public.sleep_journeys (customer_id, store_id, fulfillment_type, cancelled_at)
  values (v_c, v_store, 'delivery', now()) returning id into v_jCancel;
  insert into public.journey_line_items (journey_id, item_name, quantity, unit_price, product_id, fulfillment_type_override, pickup_location_id)
  values (v_jCancel, 'Pillow', 1, 60.00, v_prod, 'pickup', v_store);

  -- HANDED OVER: all-pickup lines, paid, one fulfillment recorded — the
  -- guard_journey_fulfillment_method trigger would refuse the flip, so
  -- the predicate must exclude it first.
  insert into public.sleep_journeys (customer_id, store_id, fulfillment_type)
  values (v_c, v_store, 'delivery') returning id into v_jFulf;
  insert into public.journey_line_items (journey_id, item_name, quantity, unit_price, product_id, fulfillment_type_override, pickup_location_id)
  values (v_jFulf, 'Pillow', 1, 60.00, v_prod, 'pickup', v_store)
  returning id into v_line;
  perform public.record_payment_event(
    v_jFulf, jsonb_build_object('amount', 60, 'method', 'CARD'),
    'pbc-pay', 'SUCCEEDED', 'system', null);
  perform public.record_journey_fulfillment(
    v_jFulf, jsonb_build_array(
      jsonb_build_object('line_item_id', v_line, 'quantity', 1)));

  -- ======================================================================
  -- The verbatim backfill UPDATE from migration 207.
  -- ======================================================================
  update public.sleep_journeys sj
  set fulfillment_type = 'pickup'
  where sj.cancelled_at is null
    and sj.fulfillment_type = 'delivery'
    and sj.current_state in (
          'Quoted',
          'Sold',
          'Ready to Schedule',
          'Waiting for Inventory'
        )
    and exists (
      select 1
      from public.journey_line_items li
      where li.journey_id = sj.id
    )
    and not exists (
      select 1
      from public.journey_line_items li
      where li.journey_id = sj.id
        and coalesce(li.fulfillment_type_override, 'delivery') <> 'pickup'
    )
    and not exists (
      select 1
      from public.delivery_stops ds
      where ds.journey_id = sj.id
        and ds.status = 'BOOKED'
    )
    and not exists (
      select 1
      from public.journey_fulfillments jf
      where jf.journey_id = sj.id
    );

  -- ======================================================================
  -- Assertions.
  -- ======================================================================
  select fulfillment_type into v_type
    from public.sleep_journeys where id = v_jMatch;
  if v_type <> 'pickup' then
    raise exception 'matching order is %, expected pickup after backfill', v_type;
  end if;

  select fulfillment_type into v_type
    from public.sleep_journeys where id = v_jMix;
  if v_type <> 'delivery' then
    raise exception 'mixed order flipped to %, expected delivery', v_type;
  end if;

  select fulfillment_type into v_type
    from public.sleep_journeys where id = v_jDel;
  if v_type <> 'delivery' then
    raise exception 'delivery order flipped to %, expected delivery', v_type;
  end if;

  select fulfillment_type into v_type
    from public.sleep_journeys where id = v_jStop;
  if v_type <> 'delivery' then
    raise exception 'BOOKED-stop order flipped to %, expected delivery', v_type;
  end if;

  select fulfillment_type into v_type
    from public.sleep_journeys where id = v_jCancel;
  if v_type <> 'delivery' then
    raise exception 'cancelled order flipped to %, expected delivery', v_type;
  end if;

  select fulfillment_type into v_type
    from public.sleep_journeys where id = v_jFulf;
  if v_type <> 'delivery' then
    raise exception 'handed-over order flipped to %, expected delivery', v_type;
  end if;

  -- No candidates remain.
  select count(*) into v_count
  from public.sleep_journeys sj
  where sj.cancelled_at is null
    and sj.fulfillment_type = 'delivery'
    and sj.current_state in (
          'Quoted',
          'Sold',
          'Ready to Schedule',
          'Waiting for Inventory'
        )
    and exists (
      select 1
      from public.journey_line_items li
      where li.journey_id = sj.id
    )
    and not exists (
      select 1
      from public.journey_line_items li
      where li.journey_id = sj.id
        and coalesce(li.fulfillment_type_override, 'delivery') <> 'pickup'
    )
    and not exists (
      select 1
      from public.delivery_stops ds
      where ds.journey_id = sj.id
        and ds.status = 'BOOKED'
    )
    and not exists (
      select 1
      from public.journey_fulfillments jf
      where jf.journey_id = sj.id
    );
  if v_count <> 0 then
    raise exception 'backfill left % matching rows', v_count;
  end if;

  -- Re-run: idempotent, nothing changes.
  update public.sleep_journeys sj
  set fulfillment_type = 'pickup'
  where sj.cancelled_at is null
    and sj.fulfillment_type = 'delivery'
    and sj.current_state in (
          'Quoted',
          'Sold',
          'Ready to Schedule',
          'Waiting for Inventory'
        )
    and exists (
      select 1
      from public.journey_line_items li
      where li.journey_id = sj.id
    )
    and not exists (
      select 1
      from public.journey_line_items li
      where li.journey_id = sj.id
        and coalesce(li.fulfillment_type_override, 'delivery') <> 'pickup'
    )
    and not exists (
      select 1
      from public.delivery_stops ds
      where ds.journey_id = sj.id
        and ds.status = 'BOOKED'
    )
    and not exists (
      select 1
      from public.journey_fulfillments jf
      where jf.journey_id = sj.id
    );

  select fulfillment_type into v_type
    from public.sleep_journeys where id = v_jMatch;
  if v_type <> 'pickup' then
    raise exception 're-run changed matching order to %', v_type;
  end if;
  select count(*) into v_count
  from public.sleep_journeys
  where id in (v_jMix, v_jDel, v_jStop, v_jCancel, v_jFulf)
    and fulfillment_type <> 'delivery';
  if v_count <> 0 then
    raise exception 're-run flipped % excluded orders', v_count;
  end if;

  raise notice 'pickup_backfill_check: PASS';
end $$;

rollback;
