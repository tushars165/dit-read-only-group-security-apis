-- Phase 3 (Developer B): security officers, posts, site security settings and assignments.
-- Depends on: operations foundation, clients/sites migration and the workforce `employees` table.
--
-- Officers are linked to Developer A's employees by employee_id (no duplicate employee records).
-- Employees are not modified; a trigger checks the employee belongs to the same tenant.

create extension if not exists btree_gist;

-- Roles seeded by auth provisioning include 'owner'; allow it to read the audit log.
drop policy if exists operations_audit_log_select on public.operations_audit_log;
create policy operations_audit_log_select on public.operations_audit_log
  for select to authenticated
  using (
    tenant_id = public.current_tenant_id()
    and public.operations_has_role(array['owner', 'super_admin', 'tenant_admin', 'admin'])
  );

-- -------------------------------------------------------- security_officers
create table if not exists public.security_officers (
  id uuid primary key default gen_random_uuid(),
  tenant_id uuid not null default public.current_tenant_id() references public.tenants (id),
  employee_id uuid not null references public.employees (id),
  status text not null default 'active' check (status in ('active', 'inactive', 'suspended')),
  license_number text,
  license_type text,
  license_expiry date,
  is_armed boolean not null default false,
  notes text,
  created_by uuid default auth.uid(),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  deleted_at timestamptz,
  unique (id, tenant_id)
);
create unique index if not exists security_officers_employee_uidx
  on public.security_officers (tenant_id, employee_id) where deleted_at is null;
create index if not exists security_officers_license_expiry_idx
  on public.security_officers (tenant_id, license_expiry) where deleted_at is null;

create or replace function public.security_officers_check_employee()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
begin
  if not exists (
    select 1 from public.employees e where e.id = new.employee_id and e.tenant_id = new.tenant_id
  ) then
    raise exception 'Employee does not belong to this tenant' using errcode = '23503';
  end if;
  return new;
end;
$$;
drop trigger if exists security_officers_check_employee on public.security_officers;
create trigger security_officers_check_employee
  before insert or update of employee_id, tenant_id on public.security_officers
  for each row execute function public.security_officers_check_employee();

-- ----------------------------------------------------------- security_posts
create table if not exists public.security_posts (
  id uuid primary key default gen_random_uuid(),
  tenant_id uuid not null default public.current_tenant_id() references public.tenants (id),
  site_id uuid not null,
  name text not null check (length(btrim(name)) > 0),
  code text,
  post_type text not null default 'static'
    check (post_type in ('static', 'gate', 'reception', 'patrol', 'control_room', 'other')),
  requires_armed boolean not null default false,
  min_officers integer not null default 1 check (min_officers >= 0),
  status text not null default 'active' check (status in ('active', 'inactive')),
  instructions text,
  created_by uuid default auth.uid(),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  deleted_at timestamptz,
  unique (id, tenant_id),
  unique (id, site_id, tenant_id),
  foreign key (site_id, tenant_id) references public.sites (id, tenant_id)
);
create unique index if not exists security_posts_site_name_uidx
  on public.security_posts (tenant_id, site_id, lower(name)) where deleted_at is null;
create index if not exists security_posts_site_idx on public.security_posts (tenant_id, site_id);

-- ------------------------------------------------------ site_security_config
create table if not exists public.site_security_config (
  id uuid primary key default gen_random_uuid(),
  tenant_id uuid not null default public.current_tenant_id() references public.tenants (id),
  site_id uuid not null,
  risk_level text not null default 'low' check (risk_level in ('low', 'medium', 'high', 'critical')),
  patrol_required boolean not null default false,
  armed_required boolean not null default false,
  min_officers_per_shift integer not null default 1 check (min_officers_per_shift >= 0),
  emergency_contact_name text,
  emergency_contact_phone text,
  access_instructions text,
  notes text,
  created_by uuid default auth.uid(),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  unique (id, tenant_id),
  unique (site_id),
  foreign key (site_id, tenant_id) references public.sites (id, tenant_id)
);

-- ------------------------------------------------------ officer_assignments
-- Rows are history: they are ended or cancelled, never deleted.
create table if not exists public.officer_assignments (
  id uuid primary key default gen_random_uuid(),
  tenant_id uuid not null default public.current_tenant_id() references public.tenants (id),
  officer_id uuid not null,
  site_id uuid not null,
  post_id uuid,
  start_date date not null,
  end_date date,
  status text not null default 'active' check (status in ('active', 'ended', 'cancelled')),
  notes text,
  created_by uuid default auth.uid(),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  unique (id, tenant_id),
  check (end_date is null or end_date >= start_date),
  foreign key (officer_id, tenant_id) references public.security_officers (id, tenant_id),
  foreign key (site_id, tenant_id) references public.sites (id, tenant_id),
  foreign key (post_id, site_id, tenant_id) references public.security_posts (id, site_id, tenant_id),
  -- An officer holds one assignment at a time: no overlapping date ranges.
  constraint officer_assignments_no_overlap exclude using gist (
    officer_id with =,
    daterange(start_date, coalesce(end_date, 'infinity'::date), '[]') with &&
  ) where (status <> 'cancelled')
);
create index if not exists officer_assignments_officer_idx on public.officer_assignments (tenant_id, officer_id, start_date desc);
create index if not exists officer_assignments_site_idx on public.officer_assignments (tenant_id, site_id);
create index if not exists officer_assignments_post_idx on public.officer_assignments (tenant_id, post_id);

-- New assignments need an active officer whose employee is active, at an active site.
create or replace function public.officer_assignments_validate()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
declare
  v_officer_status text;
  v_employment text;
  v_site_status text;
begin
  if tg_op = 'UPDATE' and new.status <> 'active' then
    return new; -- ending/cancelling an old assignment must always be possible
  end if;
  select o.status, e.employment_status into v_officer_status, v_employment
    from public.security_officers o join public.employees e on e.id = o.employee_id
    where o.id = new.officer_id and o.deleted_at is null;
  if v_officer_status is distinct from 'active' then
    raise exception 'Officer must be active to be assigned' using errcode = '23514';
  end if;
  if v_employment is distinct from 'active' then
    raise exception 'Officer''s employee record must be active to be assigned' using errcode = '23514';
  end if;
  select s.status into v_site_status from public.sites s where s.id = new.site_id and s.deleted_at is null;
  if v_site_status is null or v_site_status in ('inactive', 'closed') then
    raise exception 'Site must be open to receive assignments' using errcode = '23514';
  end if;
  return new;
end;
$$;
drop trigger if exists officer_assignments_validate on public.officer_assignments;
create trigger officer_assignments_validate
  before insert or update on public.officer_assignments
  for each row execute function public.officer_assignments_validate();

-- ------------------------------------------------- coverage view (RLS-aware)
create or replace view public.security_post_coverage
with (security_invoker = true) as
select
  p.id as post_id,
  p.tenant_id,
  p.site_id,
  p.name,
  p.min_officers,
  count(a.id) as assigned_officers
from public.security_posts p
left join public.officer_assignments a
  on a.post_id = p.id
 and a.tenant_id = p.tenant_id
 and a.status = 'active'
 and current_date between a.start_date and coalesce(a.end_date, 'infinity'::date)
where p.deleted_at is null and p.status = 'active'
group by p.id;
grant select on public.security_post_coverage to authenticated;

-- ------------------------------------- RLS, updated_at and audit triggers
do $$
declare
  t text;
begin
  foreach t in array array[
    'security_officers', 'security_posts', 'site_security_config', 'officer_assignments'
  ] loop
    execute format('alter table public.%I enable row level security', t);

    execute format('drop policy if exists %I on public.%I', t || '_select', t);
    execute format(
      'create policy %I on public.%I for select to authenticated using (tenant_id = public.current_tenant_id())',
      t || '_select', t);

    execute format('drop policy if exists %I on public.%I', t || '_insert', t);
    execute format(
      'create policy %I on public.%I for insert to authenticated with check (tenant_id = public.current_tenant_id() and public.operations_can_manage())',
      t || '_insert', t);

    execute format('drop policy if exists %I on public.%I', t || '_update', t);
    execute format(
      'create policy %I on public.%I for update to authenticated using (tenant_id = public.current_tenant_id() and public.operations_can_manage()) with check (tenant_id = public.current_tenant_id())',
      t || '_update', t);

    execute format('drop trigger if exists %I on public.%I', t || '_set_updated_at', t);
    execute format(
      'create trigger %I before update on public.%I for each row execute function public.set_updated_at()',
      t || '_set_updated_at', t);

    execute format('drop trigger if exists %I on public.%I', t || '_audit', t);
    execute format(
      'create trigger %I after insert or update or delete on public.%I for each row execute function public.operations_audit_trigger()',
      t || '_audit', t);
  end loop;
end $$;
-- No delete policy on officer_assignments or officers/posts: history is kept; removal is a soft delete (update).
-- site_security_config has no delete policy either; it is edited in place.
