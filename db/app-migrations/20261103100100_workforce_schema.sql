-- Workforce & HRM module schema (Developer A ownership).
-- Depends on 20261103100000_shared_identity_foundation.sql.
--
-- RLS note: these policies are a Phase 1 baseline (tenant-member read/write).
-- Finer-grained role checks (e.g. only managers approve leave, only payroll
-- admins see payroll_records) should be layered on in the phase that builds
-- that feature, via public.user_roles.

create table if not exists public.departments (
  id uuid primary key default gen_random_uuid(),
  tenant_id uuid not null references public.tenants(id) on delete cascade,
  name text not null,
  description text,
  created_at timestamptz not null default now()
);

create table if not exists public.designations (
  id uuid primary key default gen_random_uuid(),
  tenant_id uuid not null references public.tenants(id) on delete cascade,
  department_id uuid references public.departments(id) on delete set null,
  title text not null,
  created_at timestamptz not null default now()
);

create table if not exists public.employees (
  id uuid primary key default gen_random_uuid(),
  tenant_id uuid not null references public.tenants(id) on delete cascade,
  user_id uuid references auth.users(id) on delete set null,
  department_id uuid references public.departments(id) on delete set null,
  designation_id uuid references public.designations(id) on delete set null,
  employee_code text not null,
  full_name text not null,
  email text,
  phone text,
  date_of_joining date,
  employment_status text not null default 'active'
    check (employment_status in ('active', 'on_leave', 'suspended', 'terminated', 'archived')),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  unique (tenant_id, employee_code)
);

create table if not exists public.employee_documents (
  id uuid primary key default gen_random_uuid(),
  tenant_id uuid not null references public.tenants(id) on delete cascade,
  employee_id uuid not null references public.employees(id) on delete cascade,
  document_type text not null,
  storage_path text not null,
  uploaded_at timestamptz not null default now()
);

create table if not exists public.employee_certifications (
  id uuid primary key default gen_random_uuid(),
  tenant_id uuid not null references public.tenants(id) on delete cascade,
  employee_id uuid not null references public.employees(id) on delete cascade,
  name text not null,
  issued_by text,
  issued_on date,
  expires_on date,
  created_at timestamptz not null default now()
);

create table if not exists public.attendance (
  id uuid primary key default gen_random_uuid(),
  tenant_id uuid not null references public.tenants(id) on delete cascade,
  employee_id uuid not null references public.employees(id) on delete cascade,
  work_date date not null,
  check_in timestamptz,
  check_out timestamptz,
  status text not null default 'present'
    check (status in ('present', 'absent', 'half_day', 'on_leave')),
  created_at timestamptz not null default now(),
  unique (employee_id, work_date)
);

create table if not exists public.attendance_breaks (
  id uuid primary key default gen_random_uuid(),
  tenant_id uuid not null references public.tenants(id) on delete cascade,
  attendance_id uuid not null references public.attendance(id) on delete cascade,
  break_start timestamptz not null,
  break_end timestamptz
);

create table if not exists public.attendance_corrections (
  id uuid primary key default gen_random_uuid(),
  tenant_id uuid not null references public.tenants(id) on delete cascade,
  attendance_id uuid not null references public.attendance(id) on delete cascade,
  requested_by uuid references auth.users(id) on delete set null,
  reason text not null,
  status text not null default 'pending' check (status in ('pending', 'approved', 'rejected')),
  created_at timestamptz not null default now()
);

create table if not exists public.leave_types (
  id uuid primary key default gen_random_uuid(),
  tenant_id uuid not null references public.tenants(id) on delete cascade,
  name text not null,
  is_paid boolean not null default true,
  default_annual_days numeric(5, 1) not null default 0,
  created_at timestamptz not null default now(),
  unique (tenant_id, name)
);

create table if not exists public.leave_requests (
  id uuid primary key default gen_random_uuid(),
  tenant_id uuid not null references public.tenants(id) on delete cascade,
  employee_id uuid not null references public.employees(id) on delete cascade,
  leave_type_id uuid not null references public.leave_types(id),
  start_date date not null,
  end_date date not null,
  reason text,
  status text not null default 'pending' check (status in ('pending', 'approved', 'rejected', 'cancelled')),
  created_at timestamptz not null default now(),
  check (end_date >= start_date)
);

create table if not exists public.leave_approvals (
  id uuid primary key default gen_random_uuid(),
  tenant_id uuid not null references public.tenants(id) on delete cascade,
  leave_request_id uuid not null references public.leave_requests(id) on delete cascade,
  approver_id uuid references auth.users(id) on delete set null,
  decision text not null check (decision in ('approved', 'rejected')),
  comment text,
  decided_at timestamptz not null default now()
);

create table if not exists public.leave_balances (
  id uuid primary key default gen_random_uuid(),
  tenant_id uuid not null references public.tenants(id) on delete cascade,
  employee_id uuid not null references public.employees(id) on delete cascade,
  leave_type_id uuid not null references public.leave_types(id),
  year int not null,
  allocated_days numeric(5, 1) not null default 0,
  used_days numeric(5, 1) not null default 0,
  unique (employee_id, leave_type_id, year)
);

create table if not exists public.payroll_runs (
  id uuid primary key default gen_random_uuid(),
  tenant_id uuid not null references public.tenants(id) on delete cascade,
  period_start date not null,
  period_end date not null,
  status text not null default 'draft' check (status in ('draft', 'processing', 'finalized')),
  created_at timestamptz not null default now(),
  check (period_end >= period_start)
);

create table if not exists public.payroll_records (
  id uuid primary key default gen_random_uuid(),
  tenant_id uuid not null references public.tenants(id) on delete cascade,
  payroll_run_id uuid not null references public.payroll_runs(id) on delete cascade,
  employee_id uuid not null references public.employees(id) on delete cascade,
  gross_pay numeric(12, 2) not null default 0,
  deductions numeric(12, 2) not null default 0,
  net_pay numeric(12, 2) not null default 0,
  created_at timestamptz not null default now(),
  unique (payroll_run_id, employee_id)
);

create table if not exists public.shift_templates (
  id uuid primary key default gen_random_uuid(),
  tenant_id uuid not null references public.tenants(id) on delete cascade,
  name text not null,
  start_time time not null,
  end_time time not null,
  created_at timestamptz not null default now()
);

create table if not exists public.shifts (
  id uuid primary key default gen_random_uuid(),
  tenant_id uuid not null references public.tenants(id) on delete cascade,
  -- References the operations module's `sites` table (Developer B owns its
  -- migration). No FK constraint across module boundaries yet; this column
  -- should become a real foreign key once that table exists and the two
  -- modules agree on the id contract.
  site_id uuid,
  shift_template_id uuid references public.shift_templates(id) on delete set null,
  shift_date date not null,
  start_time time not null,
  end_time time not null,
  created_at timestamptz not null default now()
);

create table if not exists public.shift_assignments (
  id uuid primary key default gen_random_uuid(),
  tenant_id uuid not null references public.tenants(id) on delete cascade,
  shift_id uuid not null references public.shifts(id) on delete cascade,
  employee_id uuid not null references public.employees(id) on delete cascade,
  status text not null default 'assigned' check (status in ('assigned', 'confirmed', 'declined', 'completed')),
  created_at timestamptz not null default now(),
  unique (shift_id, employee_id)
);

create table if not exists public.employee_availability (
  id uuid primary key default gen_random_uuid(),
  tenant_id uuid not null references public.tenants(id) on delete cascade,
  employee_id uuid not null references public.employees(id) on delete cascade,
  day_of_week int not null check (day_of_week between 0 and 6),
  available_from time not null,
  available_to time not null,
  check (available_to > available_from)
);

create table if not exists public.schedule_publications (
  id uuid primary key default gen_random_uuid(),
  tenant_id uuid not null references public.tenants(id) on delete cascade,
  published_by uuid references auth.users(id) on delete set null,
  period_start date not null,
  period_end date not null,
  published_at timestamptz not null default now(),
  check (period_end >= period_start)
);

create table if not exists public.schedule_change_history (
  id uuid primary key default gen_random_uuid(),
  tenant_id uuid not null references public.tenants(id) on delete cascade,
  shift_assignment_id uuid references public.shift_assignments(id) on delete cascade,
  changed_by uuid references auth.users(id) on delete set null,
  change_type text not null,
  previous_value jsonb,
  new_value jsonb,
  created_at timestamptz not null default now()
);

-- public.set_updated_at() is defined in the shared identity foundation
-- migration (it's a cross-module utility, also used by the operations schema).
create trigger set_updated_at before update on public.employees
  for each row execute function public.set_updated_at();

-- Row Level Security: every table is tenant-scoped.
do $$
declare
  t text;
begin
  for t in
    select unnest(array[
      'departments', 'designations', 'employees', 'employee_documents',
      'employee_certifications', 'attendance', 'attendance_breaks',
      'attendance_corrections', 'leave_types', 'leave_requests',
      'leave_approvals', 'leave_balances', 'payroll_runs', 'payroll_records',
      'shift_templates', 'shifts', 'shift_assignments',
      'employee_availability', 'schedule_publications',
      'schedule_change_history'
    ])
  loop
    execute format('alter table public.%I enable row level security', t);
    execute format(
      'create policy "tenant members access %1$s" on public.%1$s for all using (tenant_id = public.current_tenant_id()) with check (tenant_id = public.current_tenant_id())',
      t
    );
  end loop;
end $$;
