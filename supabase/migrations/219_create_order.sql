-- ============================================================================
-- 219: create_order - atomic order creation (checkout phase 2)
--
-- Before this migration the /journeys/new checkout wrote an order across
-- separate round trips: customer upsert, sleep_journeys insert,
-- journey_line_items bulk insert, then the quote_sent event for quotes. A
-- dropped connection between them left a half-built order behind (the
-- SJ-MS00353/SJ-MS00356 orphans). create_order does the same writes inside
-- ONE database transaction: everything commits or nothing does.
--
-- SECURITY INVOKER on purpose: every insert runs under the caller exactly
-- like today's direct client inserts, so the existing RLS policies and
-- triggers apply unchanged:
--   customers:        insert policy (company_id = caller company, filled by
--                     trg_customers_set_company_id), update policy
--                     (visible-journey + own company), phone formatting and
--                     company-name mirror triggers.
--   sleep_journeys:   insert policy (store in my_store_ids), journey_number
--                     assignment trigger, delivery-address and ship-to
--                     validation triggers.
--   journey_line_items: insert policy (visible journey, no exchange flag,
--                     exchange_child_open_for_lines), fulfillment and
--                     delivery-address guards, cost and charge-type
--                     snapshots, delivered/route locks, then the AFTER
--                     triggers that run the order: sync_journey_price
--                     (price + product_summary + line_item_added events +
--                     reevaluate_journey_balance + evaluate_journey_inventory),
--                     stv_on_line_item_insert and the tax-stale marker.
--   journey_events:   closed to direct authenticated inserts since m183, so
--                     the quote_sent row goes through the existing
--                     record_journey_event definer RPC, the same door the
--                     client uses today. triggered_by = auth.uid() as today.
--
-- Idempotent: p_input.journey.id is minted on the client once per checkout
-- and resent on every retry. If that journey id already exists and is
-- visible, the function returns it and writes nothing - the safe answer to
-- a retry after a lost response.
--
-- Payment (record_payment_event) and the post-order extras (contact person,
-- ship-to) deliberately stay client-side and can never roll back an order.
--
-- p_input shape:
--   customer: { id, is_new, first_name, last_name, is_company,
--               company_name, phone, phone2, email, referral_source,
--               street_address, street_address_line_2, city, state,
--               zip_code }
--   journey:  { id, store_id, assigned_employee_id, product_id,
--               product_summary, fulfillment_type }
--   items:    [ { product_id, item_name, quantity, unit_price,
--                 fulfillment_type_override, pickup_location_id } ]
--   mode:     'quote' | 'purchase'
--   quote_notes: present only for quote mode when the form has a value
-- ============================================================================

-- ----------------------------------------------------------------------------
-- Small definer helpers. The caller's own RLS cannot answer these questions:
-- plain sales employees may not SELECT from products, and the employees list
-- is not guaranteed visible. Each helper answers a yes/no only, and only for
-- the CALLER'S OWN company (it returns false for any other company), so it
-- cannot be used to probe another tenant.
-- ----------------------------------------------------------------------------

create or replace function public.order_product_in_my_company(p_product uuid)
returns boolean
language sql
stable
security definer
set search_path = public
as $$
  select exists (
    select 1 from public.products p
    where p.id = p_product
      and p.company_id = public.current_employee_company_id()
  );
$$;

create or replace function public.order_employee_in_my_company(p_employee uuid)
returns boolean
language sql
stable
security definer
set search_path = public
as $$
  select exists (
    select 1
    from public.employees e
    join public.stores s on s.id = e.home_store_id
    where e.id = p_employee
      and s.company_id = public.current_employee_company_id()
  );
$$;

revoke execute on function public.order_product_in_my_company(uuid) from public, anon;
revoke execute on function public.order_employee_in_my_company(uuid) from public, anon;
grant execute on function public.order_product_in_my_company(uuid) to authenticated, service_role;
grant execute on function public.order_employee_in_my_company(uuid) to authenticated, service_role;

create or replace function public.create_order(p_input jsonb)
returns jsonb
language plpgsql
security invoker
set search_path = public
as $$
declare
  v_customer jsonb;
  v_journey jsonb;
  v_items jsonb;
  v_mode text;
  v_customer_id uuid;
  v_is_new boolean;
  v_journey_id uuid;
  v_store_id uuid;
  v_fulfillment text;
  v_store_company uuid;
  v_existing record;
  v_cust public.customers%rowtype;
  v_reused boolean;
  v_item jsonb;
  v_pid uuid;
  v_journey_number text;
  v_total numeric;
  v_event_data jsonb;
  v_scalars_changed boolean;
  v_address_changed boolean;
  v_n integer;
begin
  -- ------------------------------------------------------------------
  -- Shape checks. Cheap validation before any read or write.
  -- ------------------------------------------------------------------
  if p_input is null
     or p_input -> 'customer' is null
     or p_input -> 'journey' is null then
    raise exception 'create_order: customer and journey are required';
  end if;

  v_customer := p_input -> 'customer';
  v_journey := p_input -> 'journey';
  v_items := p_input -> 'items';
  v_mode := p_input ->> 'mode';

  if coalesce(v_mode, '') not in ('quote', 'purchase') then
    raise exception 'create_order: mode must be quote or purchase';
  end if;

  v_customer_id := nullif(v_customer ->> 'id', '')::uuid;
  v_is_new := coalesce((v_customer ->> 'is_new')::boolean, false);
  v_journey_id := nullif(v_journey ->> 'id', '')::uuid;
  v_store_id := nullif(v_journey ->> 'store_id', '')::uuid;
  v_fulfillment := nullif(v_journey ->> 'fulfillment_type', '');

  if v_customer_id is null or v_journey_id is null or v_store_id is null then
    raise exception 'create_order: customer.id, journey.id and journey.store_id are required';
  end if;
  if coalesce(v_fulfillment, '') not in ('delivery', 'pickup') then
    raise exception 'create_order: journey.fulfillment_type must be delivery or pickup';
  end if;

  -- ------------------------------------------------------------------
  -- Idempotent retry. A visible journey with this id means a previous
  -- call committed; return it and write nothing. Under the invoker's
  -- RLS an invisible journey simply does not appear here.
  -- ------------------------------------------------------------------
  select sj.id, sj.journey_number, sj.customer_id
    into v_existing
  from public.sleep_journeys sj
  where sj.id = v_journey_id;

  if found then
    return jsonb_build_object(
      'journey_id', v_existing.id,
      'journey_number', v_existing.journey_number,
      'customer_id', v_existing.customer_id,
      'already_existed', true
    );
  end if;

  -- ------------------------------------------------------------------
  -- Validate before writing. Same visibility rule the policies use
  -- (is_store_visible / my_store_ids: a store in the caller's company).
  -- ------------------------------------------------------------------
  if not public.is_store_visible(v_store_id) then
    raise exception 'Store not found or not visible';
  end if;
  select s.company_id into v_store_company
  from public.stores s
  where s.id = v_store_id;

  if v_items is null
     or jsonb_typeof(v_items) <> 'array'
     or jsonb_array_length(v_items) = 0 then
    raise exception 'An order needs at least one line item';
  end if;

  for v_item in select * from jsonb_array_elements(v_items) loop
    if (v_item ->> 'quantity') is null
       or (v_item ->> 'quantity') !~ '^\d+$'
       or (v_item ->> 'quantity')::integer <= 0 then
      raise exception 'Every line item needs a positive quantity';
    end if;
    if (v_item ->> 'fulfillment_type_override') is not null
       and (v_item ->> 'fulfillment_type_override')
           not in ('delivery', 'pickup') then
      raise exception 'Line item fulfillment must be delivery or pickup';
    end if;
    v_pid := nullif(v_item ->> 'product_id', '')::uuid;
    if v_pid is not null
       and not public.order_product_in_my_company(v_pid) then
      raise exception 'Product % is not in this store''s catalog', v_pid;
    end if;
    if nullif(v_item ->> 'pickup_location_id', '') is not null
       and not public.is_store_visible(
             (v_item ->> 'pickup_location_id')::uuid) then
      raise exception 'Pickup location not found or not visible';
    end if;
  end loop;

  if nullif(v_journey ->> 'assigned_employee_id', '') is not null
     and not public.order_employee_in_my_company(
           (v_journey ->> 'assigned_employee_id')::uuid) then
    raise exception 'Assigned employee not found';
  end if;

  -- ------------------------------------------------------------------
  -- Customer. New customers insert with the client-minted id; the m142
  -- trigger fills company_id from the caller's company so the insert
  -- policy's company check passes, and the m143 trigger mirrors the
  -- company name for company customers. A conflict on an existing row is
  -- accepted only when that row is visible and in the store's company.
  -- Existing customers must be visible and in the store's company.
  -- ------------------------------------------------------------------
  v_reused := false;

  if v_is_new then
    if exists (
      select 1 from public.customers c where c.id = v_customer_id
    ) then
      v_reused := true;
    else
      insert into public.customers (
        id,
        first_name,
        last_name,
        is_company,
        company_name,
        phone,
        phone2,
        email,
        referral_source,
        street_address,
        street_address_line_2,
        city,
        state,
        zip_code
      ) values (
        v_customer_id,
        v_customer ->> 'first_name',
        coalesce(v_customer ->> 'last_name', ''),
        coalesce((v_customer ->> 'is_company')::boolean, false),
        nullif(v_customer ->> 'company_name', ''),
        v_customer ->> 'phone',
        nullif(btrim(v_customer ->> 'phone2'), ''),
        v_customer ->> 'email',
        nullif(v_customer ->> 'referral_source', ''),
        v_customer ->> 'street_address',
        v_customer ->> 'street_address_line_2',
        v_customer ->> 'city',
        v_customer ->> 'state',
        v_customer ->> 'zip_code'
      )
      on conflict (id) do nothing;
    end if;
  else
    v_reused := true;
  end if;

  select * into v_cust
  from public.customers c
  where c.id = v_customer_id;

  if not found then
    raise exception 'Customer not found';
  end if;
  if v_cust.company_id is distinct from v_store_company then
    raise exception 'Customer belongs to a different company';
  end if;

  -- ------------------------------------------------------------------
  -- Journey. The BEFORE INSERT triggers assign journey_number from the
  -- store's document counter and enforce the delivery-address rule, the
  -- same as the client's direct insert today. journey_number is read
  -- back from the inserted row, never invented here.
  -- ------------------------------------------------------------------
  insert into public.sleep_journeys (
    id,
    customer_id,
    store_id,
    assigned_employee_id,
    product_id,
    product_summary,
    fulfillment_type
  ) values (
    v_journey_id,
    v_customer_id,
    v_store_id,
    nullif(v_journey ->> 'assigned_employee_id', '')::uuid,
    nullif(v_journey ->> 'product_id', '')::uuid,
    v_journey ->> 'product_summary',
    v_fulfillment::public.fulfillment_type
  )
  returning journey_number into v_journey_number;

  -- ------------------------------------------------------------------
  -- Repeat-customer write-back, mirroring the client sync but run AFTER the
  -- journey insert so the update policy (a visible journey for this
  -- customer) is satisfied even for a customer with no earlier orders: only changed
  -- columns are written, scalars trimmed-or-null, address compared
  -- trimmed but written as typed. Zero-row updates mean the update
  -- policy refused the write, same as the client surfacing that error.
  if v_reused then
    v_scalars_changed :=
         nullif(btrim(v_cust.phone), '')
           is distinct from nullif(btrim(v_customer ->> 'phone'), '')
      or nullif(btrim(v_cust.phone2), '')
           is distinct from nullif(btrim(v_customer ->> 'phone2'), '')
      or nullif(btrim(v_cust.email), '')
           is distinct from nullif(btrim(v_customer ->> 'email'), '')
      or nullif(btrim(v_cust.referral_source), '')
           is distinct from nullif(btrim(v_customer ->> 'referral_source'), '');

    if v_scalars_changed then
      update public.customers set
        phone = nullif(btrim(v_customer ->> 'phone'), ''),
        phone2 = nullif(btrim(v_customer ->> 'phone2'), ''),
        email = nullif(btrim(v_customer ->> 'email'), ''),
        referral_source = nullif(btrim(v_customer ->> 'referral_source'), '')
      where id = v_customer_id;
      get diagnostics v_n = row_count;
      if v_n = 0 then
        raise exception 'Could not update this customer';
      end if;
    end if;

    v_address_changed :=
         nullif(btrim(v_cust.street_address), '')
           is distinct from nullif(btrim(v_customer ->> 'street_address'), '')
      or nullif(btrim(v_cust.street_address_line_2), '')
           is distinct from nullif(btrim(v_customer ->> 'street_address_line_2'), '')
      or nullif(btrim(v_cust.city), '')
           is distinct from nullif(btrim(v_customer ->> 'city'), '')
      or nullif(btrim(v_cust.state), '')
           is distinct from nullif(btrim(v_customer ->> 'state'), '')
      or nullif(btrim(v_cust.zip_code), '')
           is distinct from nullif(btrim(v_customer ->> 'zip_code'), '');

    if v_address_changed then
      update public.customers set
        street_address = v_customer ->> 'street_address',
        street_address_line_2 = v_customer ->> 'street_address_line_2',
        city = v_customer ->> 'city',
        state = v_customer ->> 'state',
        zip_code = v_customer ->> 'zip_code'
      where id = v_customer_id;
      get diagnostics v_n = row_count;
      if v_n = 0 then
        raise exception 'Customer address was not updated. You may not have permission to edit this customer.';
      end if;
    end if;
  end if;

  -- ------------------------------------------------------------------
  -- Line items in ONE statement: the same bulk insert the client sends
  -- today, so the per-row BEFORE guards and the AFTER sync_journey_price
  -- hook (price, product_summary, line_item_added events, balance and
  -- inventory evaluation) run exactly as they do now.
  -- ------------------------------------------------------------------
  insert into public.journey_line_items (
    journey_id,
    product_id,
    item_name,
    quantity,
    unit_price,
    fulfillment_type_override,
    pickup_location_id
  )
  select
    v_journey_id,
    nullif(x ->> 'product_id', '')::uuid,
    x ->> 'item_name',
    (x ->> 'quantity')::integer,
    (x ->> 'unit_price')::numeric,
    nullif(x ->> 'fulfillment_type_override', '')::public.fulfillment_type,
    nullif(x ->> 'pickup_location_id', '')::uuid
  from jsonb_array_elements(v_items) x;

  -- ------------------------------------------------------------------
  -- Quote mode writes the same quote_sent event the client records
  -- today: journey_events is closed to direct inserts (m183), so it goes
  -- through record_journey_event, which whitelists the event type and
  -- stamps triggered_by = auth.uid().
  -- ------------------------------------------------------------------
  if v_mode = 'quote' then
    select coalesce(
             sum((x ->> 'quantity')::numeric * (x ->> 'unit_price')::numeric),
             0
           )
      into v_total
    from jsonb_array_elements(v_items) x;

    v_event_data := jsonb_build_object('amount', v_total);
    if p_input ? 'quote_notes' then
      v_event_data := v_event_data
        || jsonb_build_object('notes', p_input ->> 'quote_notes');
    end if;

    perform public.record_journey_event(
      v_journey_id,
      'quote_sent'::public.journey_event_type,
      v_event_data
    );
  end if;

  return jsonb_build_object(
    'journey_id', v_journey_id,
    'journey_number', v_journey_number,
    'customer_id', v_customer_id,
    'already_existed', false
  );
end;
$$;

-- ----------------------------------------------------------------------------
-- Grants: signed-in users and the service role only, nothing for PUBLIC or
-- anon. Same shape as every client-called function in the schema.
-- ----------------------------------------------------------------------------

revoke execute on function public.create_order(jsonb) from public, anon;
grant execute on function public.create_order(jsonb)
  to authenticated, service_role;

-- ----------------------------------------------------------------------------
-- Install check: the function exists, is security invoker, and has the
-- expected grants.
-- ----------------------------------------------------------------------------

do $$
declare
  v_has_anon boolean := exists (
    select 1 from pg_roles where rolname = 'anon');
  v_has_auth boolean := exists (
    select 1 from pg_roles where rolname = 'authenticated');
  v_has_sr boolean := exists (
    select 1 from pg_roles where rolname = 'service_role');
begin
  if to_regprocedure('public.order_product_in_my_company(uuid)') is null
     or to_regprocedure('public.order_employee_in_my_company(uuid)') is null then
    raise exception 'm219: order helper functions missing';
  end if;
  if to_regprocedure('public.create_order(jsonb)') is null then
    raise exception 'm219: create_order(jsonb) missing';
  end if;
  if (select p.prosecdef
        from pg_proc p
       where p.oid = 'public.create_order(jsonb)'::regprocedure) then
    raise exception 'm219: create_order must be security invoker';
  end if;
  if v_has_auth and not has_function_privilege(
       'authenticated', 'public.create_order(jsonb)', 'execute') then
    raise exception 'm219: authenticated lost create_order execute';
  end if;
  if v_has_sr and not has_function_privilege(
       'service_role', 'public.create_order(jsonb)', 'execute') then
    raise exception 'm219: service_role lost create_order execute';
  end if;
  if v_has_anon and has_function_privilege(
       'anon', 'public.create_order(jsonb)', 'execute') then
    raise exception 'm219: anon must not execute create_order';
  end if;
end $$;
