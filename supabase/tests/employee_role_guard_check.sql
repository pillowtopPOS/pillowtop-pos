-- Regression check for migration 218 (employees_role_guard).
-- Needs the two-company fixture (FX_A / FX_B, owners aaaaaaaa-1111-...-0001 and
-- bbbbbbbb-1111-...-0002). Runs in one transaction and rolls back.
-- Prints one row per check and a final summary row: failed_checks must be 0.
begin;

create temp table r (name text, ok boolean, detail text);
grant all on r to public;

create function pg_temp.try_as(p_uid uuid, p_sql text) returns text
language plpgsql as $$
declare n integer;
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

-- fixture additions (as superuser): admin, second admin, manager in FX_A
insert into auth.users (id,email,raw_app_meta_data,raw_user_meta_data,created_at) values
 ('aaaaaaaa-1111-4000-8000-000000000009','adm@example.com','{}','{}',now()),
 ('aaaaaaaa-1111-4000-8000-000000000008','adm2@example.com','{}','{}',now()),
 ('aaaaaaaa-1111-4000-8000-00000000000a','mgr@example.com','{}','{}',now());
insert into public.employees (id, home_store_id, first_name, role, auth_user_id) values
 ('aaaaaaaa-2222-4000-8000-0000000000e9','aaaaaaaa-0000-4000-8000-0000000000a1','adm','admin','aaaaaaaa-1111-4000-8000-000000000009'),
 ('aaaaaaaa-2222-4000-8000-0000000000e8','aaaaaaaa-0000-4000-8000-0000000000a1','adm2','admin','aaaaaaaa-1111-4000-8000-000000000008'),
 ('aaaaaaaa-2222-4000-8000-0000000000ea','aaaaaaaa-0000-4000-8000-0000000000a1','mgr','manager','aaaaaaaa-1111-4000-8000-00000000000a');

do $t$
declare
  adm  uuid := 'aaaaaaaa-1111-4000-8000-000000000009';
  own  uuid := 'aaaaaaaa-1111-4000-8000-000000000001';
  e_own uuid := 'aaaaaaaa-2222-4000-8000-0000000000e1';
  e_adm uuid := 'aaaaaaaa-2222-4000-8000-0000000000e9';
  e_adm2 uuid := 'aaaaaaaa-2222-4000-8000-0000000000e8';
  e_mgr uuid := 'aaaaaaaa-2222-4000-8000-0000000000ea';
  e_b uuid := 'bbbbbbbb-2222-4000-8000-0000000000e2';
  s_a text := 'aaaaaaaa-0000-4000-8000-0000000000a1';
  res text;
begin
  -- admin blocked cases
  res := pg_temp.try_as(adm, format('update public.employees set role=%L where id=%L','owner',e_adm));
  insert into r values ('admin_self_promote_blocked', res like 'err:Only an owner%', res);
  res := pg_temp.try_as(adm, format('update public.employees set role=%L where id=%L','sales',e_own));
  insert into r values ('admin_demote_owner_blocked', res like 'err:Only an owner%', res);
  res := pg_temp.try_as(adm, format('update public.employees set is_active=false where id=%L',e_own));
  insert into r values ('admin_deactivate_owner_blocked', res like 'err:Only an owner%', res);
  res := pg_temp.try_as(adm, format('update public.employees set is_active=false where id=%L',e_adm2));
  insert into r values ('admin_deactivate_other_admin_blocked', res like 'err:Only an owner%', res);
  res := pg_temp.try_as(adm, format('update public.employees set role=%L where id=%L','admin',e_mgr));
  insert into r values ('admin_promote_manager_to_admin_blocked', res like 'err:Only an owner%', res);
  res := pg_temp.try_as(adm, format('insert into public.employees (home_store_id, first_name, role) values (%L,%L,%L)',s_a,'x','owner'));
  insert into r values ('admin_insert_owner_blocked', res like 'err:Only an owner%', res);
  res := pg_temp.try_as(adm, format('insert into public.employees (home_store_id, first_name, role) values (%L,%L,%L)',s_a,'x','admin'));
  insert into r values ('admin_insert_admin_blocked', res like 'err:Only an owner%', res);

  -- admin allowed cases
  res := pg_temp.try_as(adm, format('insert into public.employees (home_store_id, first_name, role) values (%L,%L,%L)',s_a,'newsales','sales'));
  insert into r values ('admin_insert_sales_allowed', res = 'ok:1', res);
  res := pg_temp.try_as(adm, format('update public.employees set role=%L where id=%L','sales',e_mgr));
  insert into r values ('admin_change_manager_to_sales_allowed', res = 'ok:1', res);
  res := pg_temp.try_as(adm, format('update public.employees set first_name=%L where id=%L','Renamed',e_adm));
  insert into r values ('admin_edit_own_name_allowed', res = 'ok:1', res);
  res := pg_temp.try_as(adm, format('update public.employees set first_name=%L where id=%L','OwnerRen',e_own));
  insert into r values ('admin_edit_owner_name_allowed', res = 'ok:1', res);
  res := pg_temp.try_as(adm, format('update public.employees set is_active=false where id=%L',e_mgr));
  insert into r values ('admin_deactivate_staff_allowed', res = 'ok:1', res);

  -- cross-company untouched
  res := pg_temp.try_as(adm, format('update public.employees set role=%L where id=%L','sales',e_b));
  insert into r values ('admin_cross_company_update_zero_rows', res = 'ok:0', res);

  -- owner allowed
  res := pg_temp.try_as(own, format('update public.employees set role=%L where id=%L','admin',e_mgr));
  insert into r values ('owner_promote_to_admin_allowed', res = 'ok:1', res);
  res := pg_temp.try_as(own, format('insert into public.employees (home_store_id, first_name, role) values (%L,%L,%L)',s_a,'owner2','owner'));
  insert into r values ('owner_insert_owner_allowed', res = 'ok:1', res);
end $t$;

-- last-owner protection: remove the second owner row just created, so e1 is sole owner
delete from public.employees where first_name = 'owner2' and role = 'owner';

do $t$
declare
  own  uuid := 'aaaaaaaa-1111-4000-8000-000000000001';
  e_own uuid := 'aaaaaaaa-2222-4000-8000-0000000000e1';
  s_a text := 'aaaaaaaa-0000-4000-8000-0000000000a1';
  res text;
begin
  res := pg_temp.try_as(own, format('update public.employees set role=%L where id=%L','admin',e_own));
  insert into r values ('last_owner_cannot_demote', res like 'err:A company must keep%', res);
  res := pg_temp.try_as(own, format('update public.employees set is_active=false where id=%L',e_own));
  insert into r values ('last_owner_cannot_deactivate', res like 'err:A company must keep%', res);
end $t$;

-- with a second active owner, the first may step down
insert into public.employees (home_store_id, first_name, role) values
 ('aaaaaaaa-0000-4000-8000-0000000000a1','owner3','owner');
do $t$
declare res text;
begin
  res := pg_temp.try_as('aaaaaaaa-1111-4000-8000-000000000001',
    format('update public.employees set role=%L where id=%L','admin','aaaaaaaa-2222-4000-8000-0000000000e1'));
  insert into r values ('owner_can_step_down_when_another_owner_exists', res = 'ok:1', res);
end $t$;

-- superuser / service path (auth.uid() null) is not restricted
select set_config('request.jwt.claim.sub', '', true), set_config('request.jwt.claims', '', true);
update public.employees set role = 'owner' where id = 'aaaaaaaa-2222-4000-8000-0000000000e9';
insert into r select 'superuser_unrestricted', role = 'owner', role::text
  from public.employees where id = 'aaaaaaaa-2222-4000-8000-0000000000e9';

select name, case when ok then 'PASS' else 'FAIL' end as result, detail from r order by 1;
select count(*) filter (where not ok) as failed_checks, count(*) as total_checks from r;
rollback;
