-- Shared access-control foundation for workforce + operations (SOMS spec §3, §26).
--
-- 1. Permission-based RBAC: a permission catalogue, the 13 built-in roles,
--    tenant custom roles, and temporary role grants. Every policy now asks
--    public.has_permission('<module>.<action>') instead of "is a tenant member".
-- 2. One audit trail: operations_audit_log + operations_audit_trigger() (already
--    generic) now also cover workforce and access-control tables.
-- 3. Time zones: tenants and sites carry an IANA time zone.
--
-- Permission keys are '<module>.<action>'. Grants may use the patterns '*',
-- '<module>.*' and '*.<action>'. Reads of operational tables stay tenant-wide
-- for internal staff; per-site/per-client data scoping is a later phase.

-- ---------------------------------------------------------------------------
-- Catalogue
-- ---------------------------------------------------------------------------

create table if not exists public.permissions (
  key text primary key check (key ~ '^[a-z_]+\.[a-z_]+$'),
  module text not null,
  description text not null
);

insert into public.permissions (key, module, description) values
  ('employees.view', 'employees', 'View employee documents, certifications and availability'),
  ('employees.manage', 'employees', 'Create and edit employees, departments, designations and documents'),
  ('attendance.view', 'attendance', 'View everyone''s attendance'),
  ('attendance.manage', 'attendance', 'Record and edit attendance'),
  ('attendance.approve', 'attendance', 'Approve or reject attendance corrections'),
  ('leave.view', 'leave', 'View everyone''s leave requests and balances'),
  ('leave.manage', 'leave', 'Manage leave types, balances and requests'),
  ('leave.approve', 'leave', 'Approve or reject leave requests'),
  ('scheduling.manage', 'scheduling', 'Create and edit shifts and templates'),
  ('scheduling.publish', 'scheduling', 'Publish schedules'),
  ('payroll.view', 'payroll', 'View payroll runs and records'),
  ('payroll.manage', 'payroll', 'Prepare payroll runs'),
  ('payroll.approve', 'payroll', 'Finalize (lock) payroll runs'),
  ('clients.manage', 'clients', 'Manage clients and client contacts'),
  ('sites.manage', 'sites', 'Manage sites, buildings, floors and zones'),
  ('security.manage', 'security', 'Manage security officers, posts and assignments'),
  ('patrols.manage', 'patrols', 'Manage guard tours, routes, checkpoints and QR codes'),
  ('incidents.report', 'incidents', 'Report incidents and attach evidence'),
  ('incidents.manage', 'incidents', 'Investigate, edit and close incidents'),
  ('fleet.manage', 'fleet', 'Manage vehicles, drivers, trips, fuel and maintenance'),
  ('vendors.manage', 'vendors', 'Manage vendors and contracts'),
  ('assets.manage', 'assets', 'Manage assets and inventory'),
  ('facility.manage', 'facility', 'Manage work orders and inspections'),
  ('sla.manage', 'sla', 'Manage SLA policies'),
  ('reports.view', 'reports', 'View reports and analytics'),
  ('audit.view', 'audit', 'View the audit log'),
  ('admin.users', 'admin', 'Assign and remove user roles'),
  ('admin.roles', 'admin', 'Create and edit custom roles')
on conflict (key) do update set module = excluded.module, description = excluded.description;

-- tenant_id null = built-in role, shared by every tenant and not editable.
create table if not exists public.roles (
  id uuid primary key default gen_random_uuid(),
  tenant_id uuid references public.tenants (id) on delete cascade,
  key text not null check (key ~ '^[a-z][a-z0-9_]*$'),
  name text not null check (length(btrim(name)) > 0),
  description text,
  is_external boolean not null default false,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);

create unique index if not exists roles_builtin_key_idx on public.roles (key) where tenant_id is null;
create unique index if not exists roles_tenant_key_idx on public.roles (tenant_id, key) where tenant_id is not null;

create table if not exists public.role_permissions (
  role_id uuid not null references public.roles (id) on delete cascade,
  permission text not null check (permission ~ '^(\*|[a-z_]+\.\*|\*\.[a-z_]+|[a-z_]+\.[a-z_]+)$'),
  tenant_id uuid references public.tenants (id) on delete cascade,
  primary key (role_id, permission)
);

alter table public.user_roles
  add column if not exists valid_from timestamptz,
  add column if not exists valid_until timestamptz,
  add column if not exists granted_by uuid default auth.uid();

alter table public.user_roles drop constraint if exists user_roles_validity_check;
alter table public.user_roles
  add constraint user_roles_validity_check check (valid_until is null or valid_from is null or valid_until > valid_from);

-- Email is copied onto profiles so user administration can identify people
-- without reading auth.users from the browser.
alter table public.profiles add column if not exists email text;
update public.profiles p set email = u.email from auth.users u where u.id = p.id and p.email is null;

-- ---------------------------------------------------------------------------
-- Built-in roles (default grants; agencies can add custom roles on top)
-- ---------------------------------------------------------------------------

insert into public.roles (tenant_id, key, name, description, is_external) values
  (null, 'super_admin', 'Super Admin', 'Full access', false),
  (null, 'agency_owner', 'Agency Owner', 'Full access to the agency', false),
  (null, 'operations_manager', 'Operations Manager', 'Clients, sites, security, patrols, incidents, facility and scheduling', false),
  (null, 'hr_manager', 'HR Manager', 'Employees, leave and attendance oversight', false),
  (null, 'payroll_manager', 'Payroll Manager', 'Prepare and finalize payroll', false),
  (null, 'scheduling_manager', 'Scheduling Manager', 'Shifts, templates and publishing', false),
  (null, 'site_manager', 'Site Manager', 'Site operations, attendance and patrols', false),
  (null, 'security_supervisor', 'Security Supervisor', 'Patrols, incidents and attendance verification', false),
  (null, 'security_officer', 'Security Officer / Guard', 'Self-service: own attendance, leave and payslips; report incidents', false),
  (null, 'fleet_manager', 'Fleet Manager', 'Vehicles, drivers, trips, fuel and maintenance', false),
  (null, 'client', 'Client / Customer', 'External client user (client portal, not yet available)', true),
  (null, 'finance_manager', 'Finance Manager', 'Payroll view, vendors and financial reports', false),
  (null, 'auditor', 'Auditor / Compliance Officer', 'Read-only access to everything, including the audit log', false)
on conflict (key) where tenant_id is null do update
  set name = excluded.name, description = excluded.description, is_external = excluded.is_external;

insert into public.role_permissions (role_id, permission)
select r.id, g.permission
from (values
  ('super_admin', '*'),
  ('agency_owner', '*'),
  ('operations_manager', 'clients.*'), ('operations_manager', 'sites.*'), ('operations_manager', 'security.*'),
  ('operations_manager', 'patrols.*'), ('operations_manager', 'incidents.*'), ('operations_manager', 'facility.*'),
  ('operations_manager', 'sla.*'), ('operations_manager', 'scheduling.*'), ('operations_manager', 'attendance.*'),
  ('operations_manager', 'leave.view'), ('operations_manager', 'employees.view'), ('operations_manager', 'reports.view'),
  ('hr_manager', 'employees.*'), ('hr_manager', 'leave.*'), ('hr_manager', 'attendance.view'),
  ('hr_manager', 'attendance.approve'), ('hr_manager', 'reports.view'),
  ('payroll_manager', 'payroll.*'), ('payroll_manager', 'attendance.view'), ('payroll_manager', 'employees.view'),
  ('payroll_manager', 'leave.view'), ('payroll_manager', 'reports.view'),
  ('scheduling_manager', 'scheduling.*'), ('scheduling_manager', 'attendance.view'), ('scheduling_manager', 'leave.view'),
  ('scheduling_manager', 'employees.view'), ('scheduling_manager', 'reports.view'),
  ('site_manager', 'sites.*'), ('site_manager', 'security.*'), ('site_manager', 'patrols.*'),
  ('site_manager', 'incidents.*'), ('site_manager', 'facility.*'), ('site_manager', 'attendance.*'),
  ('site_manager', 'leave.view'), ('site_manager', 'reports.view'),
  ('security_supervisor', 'patrols.*'), ('security_supervisor', 'incidents.*'), ('security_supervisor', 'attendance.view'),
  ('security_supervisor', 'attendance.manage'), ('security_supervisor', 'attendance.approve'), ('security_supervisor', 'leave.view'),
  ('security_officer', 'incidents.report'),
  ('fleet_manager', 'fleet.*'), ('fleet_manager', 'vendors.manage'), ('fleet_manager', 'reports.view'),
  ('finance_manager', 'payroll.view'), ('finance_manager', 'vendors.*'), ('finance_manager', 'reports.view'),
  ('auditor', '*.view'), ('auditor', 'audit.view')
) as g (role_key, permission)
join public.roles r on r.key = g.role_key and r.tenant_id is null
on conflict do nothing;

-- Earlier role names: 'owner' (workforce sign-up) and the operations module's
-- admin names become agency_owner; 'member' becomes security_officer.
update public.user_roles ur set role = 'agency_owner'
where ur.role in ('owner', 'tenant_admin', 'admin')
  and not exists (select 1 from public.user_roles x where x.tenant_id = ur.tenant_id and x.user_id = ur.user_id and x.role = 'agency_owner');
delete from public.user_roles where role in ('owner', 'tenant_admin', 'admin');
update public.user_roles ur set role = 'security_officer'
where ur.role = 'member'
  and not exists (select 1 from public.user_roles x where x.tenant_id = ur.tenant_id and x.user_id = ur.user_id and x.role = 'security_officer');
delete from public.user_roles where role = 'member';

-- ---------------------------------------------------------------------------
-- Permission checks
-- ---------------------------------------------------------------------------

-- Permission patterns granted to the current user through their active roles.
create or replace function public.my_permissions()
returns setof text
language sql
stable
security definer
set search_path = public
as $$
  select distinct rp.permission
  from public.user_roles ur
  join public.roles r on r.key = ur.role and (r.tenant_id is null or r.tenant_id = ur.tenant_id)
  join public.role_permissions rp on rp.role_id = r.id
  where ur.user_id = auth.uid()
    and ur.tenant_id = public.current_tenant_id()
    and (ur.valid_from is null or ur.valid_from <= now())
    and (ur.valid_until is null or ur.valid_until > now())
$$;

create or replace function public.has_permission(p_permission text)
returns boolean
language sql
stable
security definer
set search_path = public
as $$
  select exists (
    select 1 from public.my_permissions() g (permission)
    where g.permission in (
      p_permission,
      '*',
      split_part(p_permission, '.', 1) || '.*',
      '*.' || split_part(p_permission, '.', 2)
    )
  )
$$;

-- Internal staff: holds at least one active non-external role. External
-- (client) users see nothing until the client portal adds scoped policies.
create or replace function public.has_internal_access()
returns boolean
language sql
stable
security definer
set search_path = public
as $$
  select exists (
    select 1
    from public.user_roles ur
    join public.roles r on r.key = ur.role and (r.tenant_id is null or r.tenant_id = ur.tenant_id)
    where ur.user_id = auth.uid()
      and ur.tenant_id = public.current_tenant_id()
      and not r.is_external
      and (ur.valid_from is null or ur.valid_from <= now())
      and (ur.valid_until is null or ur.valid_until > now())
  )
$$;

-- The employee record linked to the signed-in user, if any.
create or replace function public.current_employee_id()
returns uuid
language sql
stable
security definer
set search_path = public
as $$
  select id from public.employees
  where user_id = auth.uid() and tenant_id = public.current_tenant_id()
  limit 1
$$;

-- A user may grant (or revoke) a role only if they hold every permission in it.
create or replace function public.can_grant_role(p_role text)
returns boolean
language sql
stable
security definer
set search_path = public
as $$
  select exists (
    select 1 from public.roles r
    where r.key = p_role and (r.tenant_id is null or r.tenant_id = public.current_tenant_id())
  )
  and not exists (
    select 1
    from public.roles r
    join public.role_permissions rp on rp.role_id = r.id
    where r.key = p_role
      and (r.tenant_id is null or r.tenant_id = public.current_tenant_id())
      and not public.has_permission(rp.permission)
  )
$$;

-- Operations RPCs (start_trip, record_stock_movement, ...) call this; it now
-- means "holds a manage permission for some operations module".
create or replace function public.operations_can_manage()
returns boolean
language sql
stable
security definer
set search_path = public
as $$
  select public.current_tenant_id() is not null
    and exists (
      select 1 from public.my_permissions() g (permission)
      where g.permission = '*'
         or g.permission = '*.manage'
         or g.permission ~ '^(clients|sites|security|patrols|incidents|fleet|vendors|assets|facility|sla)\.(\*|manage)$'
    )
$$;

-- Kept for callers written against the old role names.
create or replace function public.operations_has_role(p_roles text[])
returns boolean
language sql
stable
security definer
set search_path = public
as $$
  select exists (
    select 1 from public.user_roles ur
    where ur.user_id = auth.uid()
      and ur.tenant_id = public.current_tenant_id()
      and (ur.valid_from is null or ur.valid_from <= now())
      and (ur.valid_until is null or ur.valid_until > now())
      and (ur.role = any (p_roles)
        or (ur.role = 'agency_owner' and p_roles && array['owner', 'super_admin', 'tenant_admin', 'admin']))
  )
$$;

revoke all on function public.my_permissions() from public, anon;
revoke all on function public.can_grant_role(text) from public, anon;
grant execute on function public.my_permissions() to authenticated;
grant execute on function public.can_grant_role(text) to authenticated;
-- has_permission / has_internal_access / current_employee_id are evaluated by
-- RLS policies (including for anonymous requests), so they stay executable.

-- ---------------------------------------------------------------------------
-- Guards on roles and grants
-- ---------------------------------------------------------------------------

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
  return new;
end;
$$;

drop trigger if exists roles_guard on public.roles;
create trigger roles_guard before insert or update on public.roles
  for each row execute function public.roles_guard();

drop trigger if exists roles_updated_at on public.roles;
create trigger roles_updated_at before update on public.roles
  for each row execute function public.set_updated_at();

create or replace function public.role_permissions_set_tenant()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
begin
  select tenant_id into new.tenant_id from public.roles where id = new.role_id;
  return new;
end;
$$;

drop trigger if exists role_permissions_set_tenant on public.role_permissions;
create trigger role_permissions_set_tenant before insert or update on public.role_permissions
  for each row execute function public.role_permissions_set_tenant();

-- A tenant must always keep one active agency owner.
create or replace function public.user_roles_keep_owner()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
begin
  if old.role = 'agency_owner'
     and (tg_op = 'DELETE' or new.role <> 'agency_owner' or new.valid_until is not null)
     and not exists (
       select 1 from public.user_roles x
       where x.tenant_id = old.tenant_id and x.role = 'agency_owner' and x.id <> old.id
         and (x.valid_until is null or x.valid_until > now())
     ) then
    raise exception 'A workspace must keep at least one agency owner' using errcode = '23514';
  end if;
  return coalesce(new, old);
end;
$$;

drop trigger if exists user_roles_keep_owner on public.user_roles;
create trigger user_roles_keep_owner before update or delete on public.user_roles
  for each row execute function public.user_roles_keep_owner();

-- Approval-type status changes need their own permission, on top of the
-- table's manage permission. Args: permission, then the guarded statuses.
create or replace function public.require_permission_for_status()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
begin
  if auth.uid() is not null
     and new.status = any (tg_argv[1:])
     and (tg_op = 'INSERT' or new.status is distinct from old.status)
     and not public.has_permission(tg_argv[0]) then
    raise exception 'Permission "%" is required to set status "%"', tg_argv[0], new.status using errcode = '42501';
  end if;
  return new;
end;
$$;

drop trigger if exists payroll_runs_require_approve on public.payroll_runs;
create trigger payroll_runs_require_approve before insert or update on public.payroll_runs
  for each row execute function public.require_permission_for_status('payroll.approve', 'finalized');

drop trigger if exists leave_requests_require_approve on public.leave_requests;
create trigger leave_requests_require_approve before insert or update on public.leave_requests
  for each row execute function public.require_permission_for_status('leave.approve', 'approved', 'rejected');

drop trigger if exists attendance_corrections_require_approve on public.attendance_corrections;
create trigger attendance_corrections_require_approve before insert or update on public.attendance_corrections
  for each row execute function public.require_permission_for_status('attendance.approve', 'approved', 'rejected');

-- ---------------------------------------------------------------------------
-- Row level security
-- ---------------------------------------------------------------------------

alter table public.permissions enable row level security;
alter table public.roles enable row level security;
alter table public.role_permissions enable row level security;

drop policy if exists permissions_select on public.permissions;
create policy permissions_select on public.permissions for select to authenticated using (true);

drop policy if exists roles_select on public.roles;
create policy roles_select on public.roles for select to authenticated
  using (tenant_id is null or tenant_id = public.current_tenant_id());
drop policy if exists roles_insert on public.roles;
create policy roles_insert on public.roles for insert to authenticated
  with check (tenant_id = public.current_tenant_id() and (select public.has_permission('admin.roles')));
drop policy if exists roles_update on public.roles;
create policy roles_update on public.roles for update to authenticated
  using (tenant_id = public.current_tenant_id() and (select public.has_permission('admin.roles')))
  with check (tenant_id = public.current_tenant_id());
-- Deleting a custom role that is still assigned is blocked by the app; grants
-- referencing a deleted key simply stop resolving.
drop policy if exists roles_delete on public.roles;
create policy roles_delete on public.roles for delete to authenticated
  using (tenant_id = public.current_tenant_id() and (select public.has_permission('admin.roles')));

drop policy if exists role_permissions_select on public.role_permissions;
create policy role_permissions_select on public.role_permissions for select to authenticated
  using (tenant_id is null or tenant_id = public.current_tenant_id());
drop policy if exists role_permissions_insert on public.role_permissions;
create policy role_permissions_insert on public.role_permissions for insert to authenticated
  with check (
    exists (select 1 from public.roles r where r.id = role_id and r.tenant_id = public.current_tenant_id())
    and (select public.has_permission('admin.roles'))
    and public.has_permission(permission)
  );
drop policy if exists role_permissions_delete on public.role_permissions;
create policy role_permissions_delete on public.role_permissions for delete to authenticated
  using (
    tenant_id = public.current_tenant_id()
    and (select public.has_permission('admin.roles'))
    and public.has_permission(permission)
  );

drop policy if exists user_roles_insert on public.user_roles;
create policy user_roles_insert on public.user_roles for insert to authenticated
  with check (
    tenant_id = public.current_tenant_id()
    and (select public.has_permission('admin.users'))
    and public.can_grant_role(role)
    and exists (select 1 from public.profiles p where p.id = user_id and p.tenant_id = public.current_tenant_id())
  );
drop policy if exists user_roles_update on public.user_roles;
create policy user_roles_update on public.user_roles for update to authenticated
  using (tenant_id = public.current_tenant_id() and (select public.has_permission('admin.users')) and public.can_grant_role(role))
  with check (tenant_id = public.current_tenant_id() and public.can_grant_role(role));
drop policy if exists user_roles_delete on public.user_roles;
create policy user_roles_delete on public.user_roles for delete to authenticated
  using (tenant_id = public.current_tenant_id() and (select public.has_permission('admin.users')) and public.can_grant_role(role));

drop policy if exists "tenant admins read tenant profiles" on public.profiles;
create policy "tenant admins read tenant profiles" on public.profiles for select to authenticated
  using (tenant_id = public.current_tenant_id() and (select public.has_permission('admin.users')));

drop policy if exists operations_audit_log_select on public.operations_audit_log;
create policy operations_audit_log_select on public.operations_audit_log for select to authenticated
  using (tenant_id = public.current_tenant_id() and (select public.has_permission('audit.view')));

-- Feature tables. Each existing policy is rewritten in place, keeping the set
-- of commands each table allowed (e.g. append-only tables keep no DELETE):
--   * "tenant member" reads  -> internal staff, or <module>.view for personal
--                               and financial data (own rows added below);
--   * operations_can_manage() -> has_permission('<module>.manage');
--   * the workforce FOR ALL policies -> split into read + gated writes.
do $$
declare
  map jsonb := '{
    "clients": ["clients", "client_contacts"],
    "sites": ["sites", "buildings", "floors", "zones", "site_contacts", "site_documents"],
    "security": ["security_officers", "security_posts", "officer_assignments", "site_security_config"],
    "patrols": ["guard_tours", "patrol_routes", "route_checkpoints", "checkpoints", "qr_codes", "patrol_sessions", "checkpoint_scans"],
    "incidents": ["incidents", "incident_attachments", "security_alerts"],
    "fleet": ["vehicles", "vehicle_assignments", "vehicle_documents", "vehicle_inspections", "drivers", "trips", "fuel_logs", "gps_locations", "maintenance_records", "fleet_alerts"],
    "vendors": ["vendors", "vendor_documents", "contracts"],
    "assets": ["assets", "asset_assignments", "asset_maintenance", "inventory_items", "inventory_locations", "inventory_stock", "stock_movements"],
    "facility": ["work_orders", "work_order_assignments", "work_order_attachments", "work_order_comments", "inspections", "inspection_results", "inspection_templates", "inspection_template_items", "facility_alerts"],
    "sla": ["sla_policies"],
    "employees": ["employees", "departments", "designations", "employee_documents", "employee_certifications", "employee_availability"],
    "attendance": ["attendance", "attendance_breaks", "attendance_corrections"],
    "leave": ["leave_types", "leave_requests", "leave_balances", "leave_approvals"],
    "scheduling": ["shifts", "shift_templates", "shift_assignments", "schedule_publications", "schedule_change_history"],
    "payroll": ["payroll_runs", "payroll_records"]
  }';
  -- Personal or financial data: readable with <module>.view (plus own rows).
  restricted text[] := array[
    'employee_documents', 'employee_certifications', 'employee_availability',
    'attendance', 'attendance_breaks', 'attendance_corrections',
    'leave_requests', 'leave_balances', 'leave_approvals',
    'payroll_runs', 'payroll_records'
  ];
  m text;
  t text;
  p record;
  read_expr text;
  write_expr text;
begin
  for m, t in select key, jsonb_array_elements_text(value) from jsonb_each(map) loop
    read_expr := case when t = any (restricted)
      then format('(select public.has_permission(%L))', m || '.view')
      else '(select public.has_internal_access())' end;
    write_expr := format('(select public.has_permission(%L))', m || '.manage');

    for p in select * from pg_policies where schemaname = 'public' and tablename = t loop
      if p.cmd = 'ALL' then
        execute format('drop policy %I on public.%I', p.policyname, t);
        execute format('create policy %I on public.%I for select to authenticated using (tenant_id = public.current_tenant_id() and %s)', t || '_select', t, read_expr);
        execute format('create policy %I on public.%I for insert to authenticated with check (tenant_id = public.current_tenant_id() and %s)', t || '_insert', t, write_expr);
        execute format('create policy %I on public.%I for update to authenticated using (tenant_id = public.current_tenant_id() and %s) with check (tenant_id = public.current_tenant_id())', t || '_update', t, write_expr);
        execute format('create policy %I on public.%I for delete to authenticated using (tenant_id = public.current_tenant_id() and %s)', t || '_delete', t, write_expr);
      elsif p.cmd = 'SELECT' and p.qual = '(tenant_id = current_tenant_id())' then
        execute format('alter policy %I on public.%I using (tenant_id = public.current_tenant_id() and %s)', p.policyname, t, read_expr);
      elsif coalesce(p.qual, '') like '%operations_can_manage()%' or coalesce(p.with_check, '') like '%operations_can_manage()%' then
        -- Officers report incidents without being able to edit them.
        if p.cmd = 'INSERT' and t in ('incidents', 'incident_attachments') then
          write_expr := '(select public.has_permission(''incidents.report''))';
        else
          write_expr := format('(select public.has_permission(%L))', m || '.manage');
        end if;
        if p.qual is not null then
          execute format('alter policy %I on public.%I using (%s)', p.policyname, t, replace(p.qual, 'operations_can_manage()', write_expr));
        end if;
        if p.with_check is not null then
          execute format('alter policy %I on public.%I with check (%s)', p.policyname, t, replace(p.with_check, 'operations_can_manage()', write_expr));
        end if;
      end if;
    end loop;
  end loop;
end $$;

-- Publishing a schedule and recording a leave decision are approval actions.
alter policy schedule_publications_insert on public.schedule_publications
  with check (tenant_id = public.current_tenant_id() and (select public.has_permission('scheduling.publish')));
alter policy leave_approvals_insert on public.leave_approvals
  with check (tenant_id = public.current_tenant_id() and (select public.has_permission('leave.approve')));

-- Self-service: employees see their own records and can request leave.
drop policy if exists attendance_select_own on public.attendance;
create policy attendance_select_own on public.attendance for select to authenticated
  using (tenant_id = public.current_tenant_id() and employee_id = (select public.current_employee_id()));

drop policy if exists attendance_breaks_select_own on public.attendance_breaks;
create policy attendance_breaks_select_own on public.attendance_breaks for select to authenticated
  using (tenant_id = public.current_tenant_id()
    and attendance_id in (select a.id from public.attendance a where a.employee_id = (select public.current_employee_id())));

drop policy if exists attendance_corrections_own on public.attendance_corrections;
create policy attendance_corrections_own on public.attendance_corrections for select to authenticated
  using (tenant_id = public.current_tenant_id() and requested_by = auth.uid());
drop policy if exists attendance_corrections_request_own on public.attendance_corrections;
create policy attendance_corrections_request_own on public.attendance_corrections for insert to authenticated
  with check (
    tenant_id = public.current_tenant_id()
    and requested_by = auth.uid()
    and status = 'pending'
    and attendance_id in (select a.id from public.attendance a where a.employee_id = (select public.current_employee_id()))
  );

drop policy if exists leave_requests_select_own on public.leave_requests;
create policy leave_requests_select_own on public.leave_requests for select to authenticated
  using (tenant_id = public.current_tenant_id() and employee_id = (select public.current_employee_id()));
drop policy if exists leave_requests_insert_own on public.leave_requests;
create policy leave_requests_insert_own on public.leave_requests for insert to authenticated
  with check (tenant_id = public.current_tenant_id() and employee_id = (select public.current_employee_id()) and status = 'pending');

drop policy if exists leave_balances_select_own on public.leave_balances;
create policy leave_balances_select_own on public.leave_balances for select to authenticated
  using (tenant_id = public.current_tenant_id() and employee_id = (select public.current_employee_id()));

drop policy if exists leave_approvals_select_own on public.leave_approvals;
create policy leave_approvals_select_own on public.leave_approvals for select to authenticated
  using (tenant_id = public.current_tenant_id()
    and leave_request_id in (select lr.id from public.leave_requests lr where lr.employee_id = (select public.current_employee_id())));

drop policy if exists employee_certifications_select_own on public.employee_certifications;
create policy employee_certifications_select_own on public.employee_certifications for select to authenticated
  using (tenant_id = public.current_tenant_id() and employee_id = (select public.current_employee_id()));

drop policy if exists employee_documents_select_own on public.employee_documents;
create policy employee_documents_select_own on public.employee_documents for select to authenticated
  using (tenant_id = public.current_tenant_id() and employee_id = (select public.current_employee_id()));

drop policy if exists employee_availability_select_own on public.employee_availability;
create policy employee_availability_select_own on public.employee_availability for select to authenticated
  using (tenant_id = public.current_tenant_id() and employee_id = (select public.current_employee_id()));

-- Payslips: own records once the run is finalized.
drop policy if exists payroll_records_select_own on public.payroll_records;
create policy payroll_records_select_own on public.payroll_records for select to authenticated
  using (
    tenant_id = public.current_tenant_id()
    and employee_id = (select public.current_employee_id())
    and payroll_run_id in (select pr.id from public.payroll_runs pr where pr.status = 'finalized')
  );
-- security definer lookup so the runs policy doesn't recurse through payroll_records.
create or replace function public.my_finalized_payroll_run_ids()
returns setof uuid
language sql
stable
security definer
set search_path = public
as $$
  select r.payroll_run_id
  from public.payroll_records r
  join public.payroll_runs pr on pr.id = r.payroll_run_id and pr.status = 'finalized'
  where r.employee_id = public.current_employee_id()
$$;
drop policy if exists payroll_runs_select_own on public.payroll_runs;
create policy payroll_runs_select_own on public.payroll_runs for select to authenticated
  using (tenant_id = public.current_tenant_id() and id in (select public.my_finalized_payroll_run_ids()));

-- Employee documents in Storage follow the same permissions as their rows.
drop policy if exists "tenant members read their employee documents" on storage.objects;
drop policy if exists "tenant members upload their employee documents" on storage.objects;
drop policy if exists "tenant members delete their employee documents" on storage.objects;

create policy "employee documents read" on storage.objects for select to authenticated
  using (
    bucket_id = 'employee-documents'
    and (storage.foldername(name))[1] = public.current_tenant_id()::text
    and (public.has_permission('employees.view') or (storage.foldername(name))[2] = public.current_employee_id()::text)
  );
create policy "employee documents upload" on storage.objects for insert to authenticated
  with check (
    bucket_id = 'employee-documents'
    and (storage.foldername(name))[1] = public.current_tenant_id()::text
    and public.has_permission('employees.manage')
  );
create policy "employee documents delete" on storage.objects for delete to authenticated
  using (
    bucket_id = 'employee-documents'
    and (storage.foldername(name))[1] = public.current_tenant_id()::text
    and public.has_permission('employees.manage')
  );

-- ---------------------------------------------------------------------------
-- Sign-up provisioning: the first user of a new workspace is its agency owner.
-- ---------------------------------------------------------------------------

create or replace function public.handle_new_user()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
declare
  new_tenant_id uuid;
begin
  insert into public.tenants (name) values (coalesce(new.email, 'New workspace'))
    returning id into new_tenant_id;

  insert into public.profiles (id, tenant_id, full_name, email)
    values (new.id, new_tenant_id, new.raw_user_meta_data ->> 'full_name', new.email);

  insert into public.user_roles (tenant_id, user_id, role)
    values (new_tenant_id, new.id, 'agency_owner');

  return new;
end;
$$;

-- ---------------------------------------------------------------------------
-- Audit: one log for every module
-- ---------------------------------------------------------------------------

-- Rows without a tenant (built-in roles) are platform data, not audited per tenant.
create or replace function public.operations_audit_trigger()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
declare
  v_row jsonb := case when tg_op = 'DELETE' then to_jsonb(old) else to_jsonb(new) end;
begin
  if v_row ->> 'tenant_id' is null then
    return coalesce(new, old);
  end if;
  insert into public.operations_audit_log (tenant_id, actor_id, entity_table, entity_id, action, changes)
  values (
    (v_row ->> 'tenant_id')::uuid,
    auth.uid(),
    tg_table_name,
    (v_row ->> 'id')::uuid,
    tg_op,
    case when tg_op = 'UPDATE'
      then jsonb_build_object('old', to_jsonb(old), 'new', to_jsonb(new))
      else v_row
    end
  );
  return coalesce(new, old);
end;
$$;

do $$
declare
  t text;
begin
  foreach t in array array[
    'employees', 'departments', 'designations', 'employee_documents', 'employee_certifications', 'employee_availability',
    'attendance', 'attendance_corrections', 'leave_types', 'leave_requests', 'leave_balances', 'leave_approvals',
    'shifts', 'shift_templates', 'shift_assignments', 'schedule_publications', 'payroll_runs', 'payroll_records',
    'user_roles', 'roles', 'role_permissions'
  ] loop
    execute format('drop trigger if exists %I on public.%I', t || '_audit', t);
    execute format('create trigger %I after insert or update or delete on public.%I for each row execute function public.operations_audit_trigger()', t || '_audit', t);
  end loop;
end $$;

-- ---------------------------------------------------------------------------
-- Time zones (IANA names). Sites without one use their tenant's.
-- ---------------------------------------------------------------------------

alter table public.tenants add column if not exists timezone text not null default 'UTC';
alter table public.sites add column if not exists timezone text;

create or replace function public.validate_timezone()
returns trigger
language plpgsql
set search_path = public
as $$
begin
  if new.timezone is not null and not exists (select 1 from pg_timezone_names where name = new.timezone) then
    raise exception 'Unknown time zone "%"', new.timezone using errcode = '22023';
  end if;
  return new;
end;
$$;

drop trigger if exists tenants_validate_timezone on public.tenants;
create trigger tenants_validate_timezone before insert or update of timezone on public.tenants
  for each row execute function public.validate_timezone();
drop trigger if exists sites_validate_timezone on public.sites;
create trigger sites_validate_timezone before insert or update of timezone on public.sites
  for each row execute function public.validate_timezone();

create or replace function public.site_timezone(p_site uuid)
returns text
language sql
stable
security definer
set search_path = public
as $$
  select coalesce(s.timezone, t.timezone, 'UTC')
  from public.sites s join public.tenants t on t.id = s.tenant_id
  where s.id = p_site and s.tenant_id = public.current_tenant_id()
$$;

revoke all on function public.site_timezone(uuid) from public, anon;
grant execute on function public.site_timezone(uuid) to authenticated;

-- Owners can rename their workspace and set its default time zone.
drop policy if exists "tenant admins update their tenant" on public.tenants;
create policy "tenant admins update their tenant" on public.tenants for update to authenticated
  using (id = public.current_tenant_id() and (select public.has_permission('admin.roles')))
  with check (id = public.current_tenant_id());

grant select on public.permissions, public.roles, public.role_permissions to authenticated;
grant insert, update, delete on public.roles, public.role_permissions to authenticated;
