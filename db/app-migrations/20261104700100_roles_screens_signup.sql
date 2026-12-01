-- Roles & permissions, round two:
-- 1. A view permission for every screen, so a role decides which screens a
--    person sees (the app hides menus/pages; writes stay enforced by RLS).
--    Database reads stay tenant-wide for internal staff, as before.
-- 2. Built-in "member" role: what self sign-ups get. External (like client
--    users), so has_internal_access() is false and they can read nothing until
--    an admin gives them a real role.
-- 3. One company can accept sign-ups; new accounts join it as members instead
--    of creating their own workspace. With no such company, sign-up creates a
--    workspace as before (needed to bootstrap the first owner).
-- 4. Role hygiene: names unique per company, keys fixed after creation, and a
--    role that is still assigned (to a user or an employee) can't be deleted.
-- 5. A role on the employee record, granted to the employee's linked login.
--    Linking a login and choosing a role both need admin.users, and the role
--    must be one the editor could grant themselves (no escalation).

-- ---------------------------------------------------------------------------
-- 1. Screen permissions
-- ---------------------------------------------------------------------------

insert into public.permissions (key, module, description) values
  ('clients.view', 'clients', 'Open the Clients screens'),
  ('sites.view', 'sites', 'Open the Sites screens'),
  ('security.view', 'security', 'Open security posts, officers and assignments'),
  ('patrols.view', 'patrols', 'Open guard tours and view patrol evidence and monitoring'),
  ('incidents.view', 'incidents', 'Open the Incidents screens'),
  ('fleet.view', 'fleet', 'Open the Fleet screens and fleet analytics'),
  ('vendors.view', 'vendors', 'Open vendors and contracts'),
  ('assets.view', 'assets', 'Open assets and inventory'),
  ('facility.view', 'facility', 'Open work orders, inspections and facility alerts'),
  ('sla.view', 'sla', 'Open SLA policies'),
  ('scheduling.view', 'scheduling', 'Open the schedule')
on conflict (key) do update set module = excluded.module, description = excluded.description;

-- Built-in roles keep the screens their job needs. '<module>.*' and '*.view'
-- grants already cover the matching view keys; these fill the gaps.
insert into public.role_permissions (role_id, permission)
select r.id, g.permission
from (values
  ('operations_manager', 'vendors.view'), ('operations_manager', 'assets.view'),
  ('site_manager', 'clients.view'), ('site_manager', 'scheduling.view'), ('site_manager', 'sla.view'),
  ('security_supervisor', 'sites.view'), ('security_supervisor', 'security.view'),
  ('security_supervisor', 'scheduling.view'),
  ('hr_manager', 'scheduling.view'),
  ('scheduling_manager', 'sites.view'), ('scheduling_manager', 'security.view'),
  ('fleet_manager', 'vendors.view'), ('fleet_manager', 'sites.view'),
  ('finance_manager', 'assets.view')
) as g (role_key, permission)
join public.roles r on r.key = g.role_key and r.tenant_id is null
on conflict do nothing;

-- ---------------------------------------------------------------------------
-- 2. Member role
-- ---------------------------------------------------------------------------

insert into public.roles (tenant_id, key, name, description, is_external) values
  (null, 'member', 'Member (no access)', 'Signed up and waiting for an administrator to assign a role', true)
on conflict (key) where tenant_id is null do update
  set name = excluded.name, description = excluded.description, is_external = excluded.is_external;

-- ---------------------------------------------------------------------------
-- 3. Sign-ups join one company
-- ---------------------------------------------------------------------------

alter table public.tenants add column if not exists accepts_signups boolean not null default false;
create unique index if not exists tenants_single_signup_idx on public.tenants ((true)) where accepts_signups;

-- Lets the sign-up form word itself correctly before anyone is signed in.
create or replace function public.signups_join_existing_company()
returns boolean
language sql
stable
security definer
set search_path = public
as $$
  select exists (select 1 from public.tenants where accepts_signups)
$$;
grant execute on function public.signups_join_existing_company() to anon, authenticated;

create or replace function public.handle_new_user()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
declare
  signup_tenant uuid;
  new_tenant_id uuid;
begin
  select id into signup_tenant from public.tenants where accepts_signups limit 1;

  if signup_tenant is not null then
    insert into public.profiles (id, tenant_id, full_name, email)
      values (new.id, signup_tenant, nullif(btrim(new.raw_user_meta_data ->> 'full_name'), ''), new.email);
    insert into public.user_roles (tenant_id, user_id, role)
      values (signup_tenant, new.id, 'member');
    return new;
  end if;

  -- No company takes sign-ups: the person starts their own workspace as owner.
  insert into public.tenants (name)
    values (coalesce(nullif(btrim(new.raw_user_meta_data ->> 'company_name'), ''), new.email, 'New workspace'))
    returning id into new_tenant_id;

  insert into public.profiles (id, tenant_id, full_name, email)
    values (new.id, new_tenant_id, nullif(btrim(new.raw_user_meta_data ->> 'full_name'), ''), new.email);

  insert into public.user_roles (tenant_id, user_id, role)
    values (new_tenant_id, new.id, 'agency_owner');

  perform public.seed_license_types(new_tenant_id);
  update public.tenants set theme_id = public.seed_themes(new_tenant_id) where id = new_tenant_id;

  return new;
end;
$$;

-- ---------------------------------------------------------------------------
-- 4. Role hygiene
-- ---------------------------------------------------------------------------

create unique index if not exists roles_tenant_name_idx
  on public.roles (tenant_id, lower(btrim(name))) where tenant_id is not null;

create or replace function public.roles_guard()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
begin
  if new.tenant_id is not null and exists (select 1 from public.roles where tenant_id is null and key = new.key) then
    raise exception 'Role key "%" is reserved for a built-in role', new.key using errcode = '23505';
  end if;
  if new.tenant_id is not null
     and exists (select 1 from public.roles where tenant_id is null and lower(name) = lower(btrim(new.name))) then
    raise exception 'A built-in role is already called "%"', btrim(new.name) using errcode = '23505';
  end if;
  -- Grants refer to roles by key, so a key can't change once created.
  if tg_op = 'UPDATE' and new.key is distinct from old.key then
    raise exception 'A role''s key can''t be changed' using errcode = '23514';
  end if;
  return new;
end;
$$;

create or replace function public.roles_block_assigned_delete()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
declare
  users_count integer;
  employees_count integer;
begin
  if old.tenant_id is null then
    return old;
  end if;
  select count(*) into users_count from public.user_roles where tenant_id = old.tenant_id and role = old.key;
  select count(*) into employees_count from public.employees where tenant_id = old.tenant_id and role_key = old.key;
  if users_count > 0 or employees_count > 0 then
    raise exception 'Role "%" is still assigned to % user(s) and % employee(s); remove it from them first',
      old.name, users_count, employees_count using errcode = '23503';
  end if;
  return old;
end;
$$;

-- ---------------------------------------------------------------------------
-- 5. Role on the employee record
-- ---------------------------------------------------------------------------

alter table public.employees add column if not exists role_key text;

drop trigger if exists roles_block_assigned_delete on public.roles;
create trigger roles_block_assigned_delete before delete on public.roles
  for each row execute function public.roles_block_assigned_delete();

create or replace function public.employees_access_guard()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
begin
  if new.role_key is not null
     and not exists (
       select 1 from public.roles
       where key = new.role_key and (tenant_id is null or tenant_id = new.tenant_id)
     ) then
    raise exception 'Unknown role "%"', new.role_key using errcode = '23503';
  end if;

  if new.user_id is not null
     and (tg_op = 'INSERT' or new.user_id is distinct from old.user_id)
     and not exists (select 1 from public.profiles where id = new.user_id and tenant_id = new.tenant_id) then
    raise exception 'That login doesn''t belong to this company' using errcode = '23503';
  end if;

  -- Checks apply to people using the app; scripts run without a user (auth.uid() null).
  if auth.uid() is not null then
    if new.user_id is not null
       and (tg_op = 'INSERT' or new.user_id is distinct from old.user_id)
       and not public.has_permission('admin.users') then
      raise exception 'Permission "admin.users" is required to link a login to an employee' using errcode = '42501';
    end if;
    if new.role_key is not null
       and (tg_op = 'INSERT' or new.role_key is distinct from old.role_key)
       and not (public.has_permission('admin.users') and public.can_grant_role(new.role_key)) then
      raise exception 'You can''t assign the role "%"', new.role_key using errcode = '42501';
    end if;
  end if;
  return new;
end;
$$;

drop trigger if exists employees_access_guard on public.employees;
create trigger employees_access_guard before insert or update of user_id, role_key on public.employees
  for each row execute function public.employees_access_guard();

-- Grants the employee's role to their linked login. Changing the role swaps
-- the grant (an agency_owner grant is never removed here); the placeholder
-- member role is dropped once a real role is in place.
create or replace function public.employees_apply_role()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
begin
  if new.user_id is null or new.role_key is null then
    return new;
  end if;
  if tg_op = 'UPDATE'
     and new.user_id is not distinct from old.user_id
     and new.role_key is not distinct from old.role_key then
    return new;
  end if;

  if tg_op = 'UPDATE' and old.role_key is not null and old.role_key <> new.role_key
     and old.user_id is not distinct from new.user_id and old.role_key <> 'agency_owner' then
    delete from public.user_roles
    where tenant_id = new.tenant_id and user_id = new.user_id and role = old.role_key;
  end if;

  insert into public.user_roles (tenant_id, user_id, role)
  select new.tenant_id, new.user_id, new.role_key
  where not exists (
    select 1 from public.user_roles
    where tenant_id = new.tenant_id and user_id = new.user_id and role = new.role_key
  );

  if new.role_key <> 'member' then
    delete from public.user_roles
    where tenant_id = new.tenant_id and user_id = new.user_id and role = 'member';
  end if;
  return new;
end;
$$;

drop trigger if exists employees_apply_role on public.employees;
create trigger employees_apply_role after insert or update of user_id, role_key on public.employees
  for each row execute function public.employees_apply_role();
