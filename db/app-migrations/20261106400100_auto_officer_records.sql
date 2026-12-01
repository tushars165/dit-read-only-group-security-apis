-- Patrol screens (My Patrol, checkpoint links, site map, shift check-in) find
-- the officer through security_officers. Until now only "Create a new login"
-- made that record, so an employee whose login was linked any other way (by
-- signing up with their email, or linked by an admin) got "isn't linked to an
-- active security officer".
--
-- Now an officer record is made automatically for every active employee with a
-- login whose role includes the new permission "Patrol as a security officer"
-- (patrols.perform), whether the role is set on the employee or granted to the
-- login. Only roles that tick it explicitly count: wildcards like patrols.* or *
-- don't, so managers and owners aren't turned into officers. Existing records
-- are never removed or reactivated here; officers an admin made inactive or
-- deleted stay that way.

insert into public.permissions (key, module, description, risk) values
  ('patrols.perform', 'patrols', 'Patrol as a security officer: My Patrol, checkpoint scans and shift check-in', 'low')
on conflict (key) do update set description = excluded.description, risk = excluded.risk;

-- Built-in guard and supervisor roles patrol; so do company roles named for it.
insert into public.role_permissions (role_id, permission)
select r.id, 'patrols.perform' from public.roles r
where (r.tenant_id is null and r.key in ('security_officer', 'security_supervisor'))
   or (r.tenant_id is not null and (r.key ~* '(patrol|guard|officer)' or r.name ~* '(patrol|guard|officer)'))
on conflict do nothing;

-- Does this employee hold a role that explicitly includes patrols.perform?
create or replace function public.employee_patrols(e public.employees)
returns boolean
language sql
stable
security definer
set search_path = public
as $$
  select exists (
    select 1
    from public.roles r
    join public.role_permissions rp on rp.role_id = r.id and rp.permission = 'patrols.perform'
    where (r.tenant_id is null or r.tenant_id = e.tenant_id)
      and (r.key = e.role_key
           or r.key in (select ur.role from public.user_roles ur where ur.tenant_id = e.tenant_id and ur.user_id = e.user_id))
  )
$$;
revoke all on function public.employee_patrols(public.employees) from public, anon, authenticated;

create or replace function public.ensure_officer_record(p_employee uuid)
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  e public.employees%rowtype;
begin
  select * into e from public.employees where id = p_employee;
  if not found or e.user_id is null or e.employment_status <> 'active' or not public.employee_patrols(e) then
    return;
  end if;
  -- Any record, even inactive or deleted, means an admin has decided already.
  if exists (select 1 from public.security_officers o where o.tenant_id = e.tenant_id and o.employee_id = e.id) then
    return;
  end if;
  insert into public.security_officers (tenant_id, employee_id, status)
  values (e.tenant_id, e.id, 'active');
end;
$$;
revoke all on function public.ensure_officer_record(uuid) from public, anon, authenticated;

create or replace function public.employees_ensure_officer()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
begin
  perform public.ensure_officer_record(new.id);
  return new;
end;
$$;
drop trigger if exists employees_ensure_officer on public.employees;
create trigger employees_ensure_officer
  after insert or update of user_id, role_key, employment_status on public.employees
  for each row execute function public.employees_ensure_officer();

create or replace function public.user_roles_ensure_officer()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
declare
  v_employee uuid;
begin
  for v_employee in
    select id from public.employees where tenant_id = new.tenant_id and user_id = new.user_id
  loop
    perform public.ensure_officer_record(v_employee);
  end loop;
  return new;
end;
$$;
drop trigger if exists user_roles_ensure_officer on public.user_roles;
create trigger user_roles_ensure_officer after insert on public.user_roles
  for each row execute function public.user_roles_ensure_officer();

-- Ticking "Patrol as a security officer" on a role covers everyone who has it.
create or replace function public.role_permissions_ensure_officer()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
declare
  r public.roles%rowtype;
  v_employee uuid;
begin
  if new.permission <> 'patrols.perform' then
    return new;
  end if;
  select * into r from public.roles where id = new.role_id;
  for v_employee in
    select distinct e.id from public.employees e
    where (r.tenant_id is null or e.tenant_id = r.tenant_id)
      and (e.role_key = r.key
           or exists (select 1 from public.user_roles ur where ur.tenant_id = e.tenant_id and ur.user_id = e.user_id and ur.role = r.key))
  loop
    perform public.ensure_officer_record(v_employee);
  end loop;
  return new;
end;
$$;
drop trigger if exists role_permissions_ensure_officer on public.role_permissions;
create trigger role_permissions_ensure_officer after insert on public.role_permissions
  for each row execute function public.role_permissions_ensure_officer();

-- Fill in everyone who already qualifies.
do $$
declare
  v_employee uuid;
begin
  for v_employee in select id from public.employees where user_id is not null and employment_status = 'active' loop
    perform public.ensure_officer_record(v_employee);
  end loop;
end $$;

-- Why the signed-in user isn't an officer, so the app can say exactly what to fix.
-- Returns 'officer' when they are one.
create or replace function public.my_officer_setup()
returns text
language plpgsql
stable
security definer
set search_path = public
as $$
declare
  e public.employees%rowtype;
  o public.security_officers%rowtype;
begin
  if public.operations_current_officer_id() is not null then
    return 'officer';
  end if;
  select * into e from public.employees
  where user_id = auth.uid() and tenant_id = public.current_tenant_id()
  limit 1;
  if not found then
    return 'no_employee';
  end if;
  if e.employment_status <> 'active' then
    return 'employee_not_active';
  end if;
  select * into o from public.security_officers
  where employee_id = e.id and tenant_id = e.tenant_id
  order by (deleted_at is null) desc, created_at desc
  limit 1;
  if found then
    return case when o.deleted_at is not null then 'officer_removed' else 'officer_inactive' end;
  end if;
  return 'no_patrol_role';
end;
$$;
revoke all on function public.my_officer_setup() from public, anon;
grant execute on function public.my_officer_setup() to authenticated;
