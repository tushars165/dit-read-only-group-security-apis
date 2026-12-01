-- Workforce: onboarding wizard data, shift-linked attendance with pay cost,
-- and per-shift scheduling status (SOMS spec §4, §5, §8).
--
-- Decisions made here (documented for review, all configurable later):
--   * "late"   = checked in more than tenants.late_grace_minutes after the
--                shift's start (in the site's time zone, else the tenant's).
--   * "missed" = an assigned shift ended with no attendance record. It is
--                computed in attendance_register, never stored.
--   * "absent" = explicitly marked absent by a supervisor.
--   * Cost per attendance: hourly = worked hours x rate (+ overtime hours past
--     standard_hours_per_day at overtime_rate); daily = rate (x0.5 for a half
--     day); monthly = rate / days in that month per day worked. Per-shift and
--     per-day allowances are added to each attended shift. Absent, missed,
--     on-leave and holiday rows cost 0 here.
--   * Pay data lives in employee_compensation, readable only with
--     payroll.view or employees.manage, so cost is null for everyone else.

-- ---------------------------------------------------------------------------
-- Onboarding
-- ---------------------------------------------------------------------------

alter table public.employees
  add column if not exists date_of_birth date,
  add column if not exists address text,
  add column if not exists emergency_contact_name text,
  add column if not exists emergency_contact_relation text,
  add column if not exists emergency_contact_phone text,
  add column if not exists photo_path text,
  add column if not exists photo_status text not null default 'missing',
  add column if not exists photo_reviewed_by uuid references auth.users (id) on delete set null,
  add column if not exists photo_reviewed_at timestamptz,
  add column if not exists photo_rejection_reason text,
  add column if not exists standard_hours_per_day numeric(4, 2),
  add column if not exists default_shift_template_id uuid references public.shift_templates (id) on delete set null,
  add column if not exists work_location_type text,
  add column if not exists work_location_notes text,
  add column if not exists onboarding_step int not null default 1,
  add column if not exists submitted_at timestamptz;

alter table public.employees drop constraint if exists employees_employment_status_check;
alter table public.employees add constraint employees_employment_status_check
  check (employment_status in ('onboarding', 'pending_approval', 'active', 'on_leave', 'suspended', 'terminated', 'archived'));
alter table public.employees drop constraint if exists employees_photo_status_check;
alter table public.employees add constraint employees_photo_status_check
  check (photo_status in ('missing', 'pending', 'verified', 'rejected'));
alter table public.employees drop constraint if exists employees_work_location_type_check;
alter table public.employees add constraint employees_work_location_type_check
  check (work_location_type is null or work_location_type in ('office', 'site', 'field'));
alter table public.employees drop constraint if exists employees_standard_hours_check;
alter table public.employees add constraint employees_standard_hours_check
  check (standard_hours_per_day is null or (standard_hours_per_day > 0 and standard_hours_per_day <= 24));

insert into public.permissions (key, module, description) values
  ('employees.approve', 'employees', 'Approve onboarding (activate employees) and verify photos and documents')
on conflict (key) do update set module = excluded.module, description = excluded.description;

-- Activating an onboarded employee and reviewing their photo are approvals.
create or replace function public.employees_approval_guard()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
begin
  if auth.uid() is null or public.has_permission('employees.approve') then
    return new;
  end if;
  if new.employment_status = 'active'
     and (tg_op = 'INSERT' or old.employment_status in ('onboarding', 'pending_approval')) then
    raise exception 'Permission "employees.approve" is required to activate an employee' using errcode = '42501';
  end if;
  if new.photo_status in ('verified', 'rejected')
     and (tg_op = 'INSERT' or new.photo_status is distinct from old.photo_status) then
    raise exception 'Permission "employees.approve" is required to verify photos' using errcode = '42501';
  end if;
  return new;
end;
$$;

drop trigger if exists employees_approval_guard on public.employees;
create trigger employees_approval_guard before insert or update on public.employees
  for each row execute function public.employees_approval_guard();

-- Pay data, separate from employees so ordinary staff can't read salaries.
create table if not exists public.employee_compensation (
  employee_id uuid primary key references public.employees (id) on delete cascade,
  tenant_id uuid not null default public.current_tenant_id() references public.tenants (id) on delete cascade,
  pay_type text not null check (pay_type in ('hourly', 'daily', 'monthly')),
  pay_rate numeric(12, 2) not null check (pay_rate >= 0),
  overtime_rate numeric(12, 2) check (overtime_rate is null or overtime_rate >= 0),
  updated_at timestamptz not null default now()
);

create table if not exists public.employee_allowances (
  id uuid primary key default gen_random_uuid(),
  tenant_id uuid not null default public.current_tenant_id() references public.tenants (id) on delete cascade,
  employee_id uuid not null references public.employees (id) on delete cascade,
  name text not null check (length(btrim(name)) > 0),
  amount numeric(12, 2) not null check (amount >= 0),
  basis text not null check (basis in ('per_shift', 'per_day', 'per_month')),
  created_at timestamptz not null default now()
);

create index if not exists employee_allowances_employee_idx on public.employee_allowances (employee_id);

-- Licence types are configurable per agency; defaults follow spec §8.1 step 3.
create table if not exists public.license_types (
  id uuid primary key default gen_random_uuid(),
  tenant_id uuid not null default public.current_tenant_id() references public.tenants (id) on delete cascade,
  name text not null check (length(btrim(name)) > 0),
  requires_expiry boolean not null default true,
  is_active boolean not null default true,
  created_at timestamptz not null default now(),
  unique (tenant_id, name)
);

create or replace function public.seed_license_types(p_tenant uuid)
returns void
language sql
security definer
set search_path = public
as $$
  insert into public.license_types (tenant_id, name, requires_expiry)
  select p_tenant, n, true
  from unnest(array[
    'Security guard licence', 'Fire safety certification', 'First aid certification',
    'CCTV operator certification', 'Driving licence', 'Weapon authorisation'
  ]) as n
  on conflict (tenant_id, name) do nothing
$$;

revoke all on function public.seed_license_types(uuid) from public, anon, authenticated;

select public.seed_license_types(id) from public.tenants;

-- Licences and certifications share one table (spec treats them as one step).
alter table public.employee_certifications
  add column if not exists license_type_id uuid references public.license_types (id) on delete set null,
  add column if not exists license_number text,
  add column if not exists verification_status text not null default 'pending',
  add column if not exists document_path text,
  add column if not exists updated_at timestamptz not null default now();
alter table public.employee_certifications drop constraint if exists employee_certifications_verification_check;
alter table public.employee_certifications add constraint employee_certifications_verification_check
  check (verification_status in ('pending', 'verified', 'rejected'));
alter table public.employee_certifications drop constraint if exists employee_certifications_dates_check;
alter table public.employee_certifications add constraint employee_certifications_dates_check
  check (expires_on is null or issued_on is null or expires_on >= issued_on);

alter table public.employee_documents
  add column if not exists issue_date date,
  add column if not exists expiry_date date,
  add column if not exists verification_status text not null default 'pending';
alter table public.employee_documents drop constraint if exists employee_documents_verification_check;
alter table public.employee_documents add constraint employee_documents_verification_check
  check (verification_status in ('pending', 'verified', 'rejected'));
alter table public.employee_documents drop constraint if exists employee_documents_dates_check;
alter table public.employee_documents add constraint employee_documents_dates_check
  check (expiry_date is null or issue_date is null or expiry_date >= issue_date);

-- Sites an employee can work at; is_default marks their primary site, which
-- also makes them a default officer for that site in scheduling.
create table if not exists public.employee_sites (
  id uuid primary key default gen_random_uuid(),
  tenant_id uuid not null default public.current_tenant_id() references public.tenants (id) on delete cascade,
  employee_id uuid not null references public.employees (id) on delete cascade,
  site_id uuid not null references public.sites (id) on delete cascade,
  is_default boolean not null default false,
  created_at timestamptz not null default now(),
  unique (employee_id, site_id)
);

create unique index if not exists employee_sites_one_default_idx on public.employee_sites (employee_id) where is_default;
create index if not exists employee_sites_site_idx on public.employee_sites (site_id);

-- ---------------------------------------------------------------------------
-- Scheduling: per-shift status
-- ---------------------------------------------------------------------------

alter table public.shifts
  add column if not exists status text not null default 'draft',
  add column if not exists notes text,
  add column if not exists created_by uuid default auth.uid(),
  add column if not exists published_at timestamptz,
  add column if not exists published_by uuid references auth.users (id) on delete set null,
  add column if not exists updated_at timestamptz not null default now();
alter table public.shifts drop constraint if exists shifts_status_check;
alter table public.shifts add constraint shifts_status_check check (status in ('draft', 'published', 'cancelled'));
alter table public.shifts drop constraint if exists shifts_site_id_fkey;
alter table public.shifts add constraint shifts_site_id_fkey foreign key (site_id) references public.sites (id) on delete cascade;

create index if not exists shifts_tenant_date_idx on public.shifts (tenant_id, shift_date);
create index if not exists shift_assignments_employee_idx on public.shift_assignments (employee_id);

drop trigger if exists shifts_updated_at on public.shifts;
create trigger shifts_updated_at before update on public.shifts
  for each row execute function public.set_updated_at();

drop trigger if exists shifts_require_publish on public.shifts;
create trigger shifts_require_publish before insert or update on public.shifts
  for each row execute function public.require_permission_for_status('scheduling.publish', 'published');

create or replace function public.shifts_stamp_publish()
returns trigger
language plpgsql
as $$
begin
  if new.status = 'published' and (tg_op = 'INSERT' or old.status is distinct from 'published') then
    new.published_at := now();
    new.published_by := auth.uid();
  elsif new.status <> 'published' then
    new.published_at := null;
    new.published_by := null;
  end if;
  return new;
end;
$$;

drop trigger if exists shifts_stamp_publish on public.shifts;
create trigger shifts_stamp_publish before insert or update of status on public.shifts
  for each row execute function public.shifts_stamp_publish();

-- Shift start/end as instants. Overnight shifts (end <= start) end next day.
create or replace view public.shift_windows
with (security_invoker = on) as
select
  s.id as shift_id,
  s.tenant_id,
  coalesce(si.timezone, t.timezone, 'UTC') as timezone,
  (s.shift_date + s.start_time) at time zone coalesce(si.timezone, t.timezone, 'UTC') as starts_at,
  (s.shift_date + s.end_time + case when s.end_time <= s.start_time then interval '1 day' else interval '0' end)
    at time zone coalesce(si.timezone, t.timezone, 'UTC') as ends_at
from public.shifts s
join public.tenants t on t.id = s.tenant_id
left join public.sites si on si.id = s.site_id;

-- One person can't be on two overlapping (non-cancelled) shifts.
create or replace function public.shift_assignments_no_overlap()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
declare
  v_clash date;
begin
  if tg_table_name = 'shift_assignments' then
    if new.status = 'declined' then
      return new;
    end if;
    select s2.shift_date into v_clash
    from public.shift_windows w1
    join public.shifts s1 on s1.id = w1.shift_id
    join public.shift_assignments a2 on a2.employee_id = new.employee_id and a2.shift_id <> new.shift_id and a2.status <> 'declined'
    join public.shifts s2 on s2.id = a2.shift_id and s2.status <> 'cancelled'
    join public.shift_windows w2 on w2.shift_id = s2.id
    where w1.shift_id = new.shift_id and s1.status <> 'cancelled'
      and w1.starts_at < w2.ends_at and w2.starts_at < w1.ends_at
    limit 1;
  else
    if new.status = 'cancelled' then
      return new;
    end if;
    select s2.shift_date into v_clash
    from public.shift_assignments a1
    join public.shift_windows w1 on w1.shift_id = new.id
    join public.shift_assignments a2 on a2.employee_id = a1.employee_id and a2.shift_id <> new.id and a2.status <> 'declined'
    join public.shifts s2 on s2.id = a2.shift_id and s2.status <> 'cancelled'
    join public.shift_windows w2 on w2.shift_id = s2.id
    where a1.shift_id = new.id and a1.status <> 'declined'
      and w1.starts_at < w2.ends_at and w2.starts_at < w1.ends_at
    limit 1;
  end if;
  if v_clash is not null then
    raise exception 'Officer already has an overlapping shift on %', v_clash using errcode = '23P01';
  end if;
  return new;
end;
$$;

drop trigger if exists shift_assignments_no_overlap on public.shift_assignments;
create constraint trigger shift_assignments_no_overlap after insert or update on public.shift_assignments
  for each row execute function public.shift_assignments_no_overlap();
drop trigger if exists shifts_no_overlap on public.shifts;
create constraint trigger shifts_no_overlap after update of shift_date, start_time, end_time, status, site_id on public.shifts
  for each row execute function public.shift_assignments_no_overlap();

-- Create or update a shift with (at most) one officer, in one transaction.
-- Runs as the caller, so RLS (scheduling.manage / .publish) applies.
create or replace function public.save_shift(
  p_shift_id uuid,
  p_site_id uuid,
  p_employee_id uuid,
  p_shift_date date,
  p_start_time time,
  p_end_time time,
  p_template_id uuid default null,
  p_status text default null,
  p_notes text default null
)
returns uuid
language plpgsql
security invoker
set search_path = public
as $$
declare
  v_id uuid := p_shift_id;
begin
  if v_id is null then
    insert into public.shifts (tenant_id, site_id, shift_template_id, shift_date, start_time, end_time, status, notes)
    values (public.current_tenant_id(), p_site_id, p_template_id, p_shift_date, p_start_time, p_end_time, coalesce(p_status, 'draft'), p_notes)
    returning id into v_id;
  else
    update public.shifts
    set site_id = p_site_id, shift_template_id = p_template_id, shift_date = p_shift_date,
        start_time = p_start_time, end_time = p_end_time, status = coalesce(p_status, status), notes = p_notes
    where id = v_id;
    if not found then
      raise exception 'Shift not found' using errcode = 'P0002';
    end if;
  end if;

  delete from public.shift_assignments
  where shift_id = v_id and (p_employee_id is null or employee_id <> p_employee_id);
  if p_employee_id is not null then
    insert into public.shift_assignments (tenant_id, shift_id, employee_id)
    values (public.current_tenant_id(), v_id, p_employee_id)
    on conflict (shift_id, employee_id) do nothing;
  end if;
  return v_id;
end;
$$;

-- Publish draft shifts and log the publication.
create or replace function public.publish_shifts(p_shift_ids uuid[])
returns int
language plpgsql
security invoker
set search_path = public
as $$
declare
  v_count int;
  v_from date;
  v_to date;
begin
  with done as (
    update public.shifts set status = 'published'
    where id = any (p_shift_ids) and status = 'draft'
    returning shift_date
  )
  select count(*), min(shift_date), max(shift_date) into v_count, v_from, v_to from done;
  if v_count > 0 then
    insert into public.schedule_publications (tenant_id, published_by, period_start, period_end)
    values (public.current_tenant_id(), auth.uid(), v_from, v_to);
  end if;
  return v_count;
end;
$$;

-- Draft shifts for every default officer of a site, for each day in a range
-- where they don't already have a shift at that site.
create or replace function public.fill_shifts_from_defaults(
  p_site_id uuid,
  p_from date,
  p_to date,
  p_template_id uuid
)
returns int
language plpgsql
security invoker
set search_path = public
as $$
declare
  v_template public.shift_templates%rowtype;
  v_count int := 0;
  r record;
begin
  if p_to < p_from or p_to - p_from > 62 then
    raise exception 'Choose a range of at most 62 days' using errcode = '22023';
  end if;
  select * into v_template from public.shift_templates where id = p_template_id;
  if not found then
    raise exception 'Shift template not found' using errcode = 'P0002';
  end if;
  for r in
    select es.employee_id, d::date as day
    from public.employee_sites es
    join public.employees e on e.id = es.employee_id and e.employment_status = 'active'
    cross join generate_series(p_from, p_to, interval '1 day') d
    where es.site_id = p_site_id and es.is_default
      and not exists (
        select 1 from public.shift_assignments a join public.shifts s on s.id = a.shift_id
        where a.employee_id = es.employee_id and s.site_id = p_site_id and s.shift_date = d::date and s.status <> 'cancelled'
      )
  loop
    begin
      perform public.save_shift(null, p_site_id, r.employee_id, r.day, v_template.start_time, v_template.end_time, p_template_id);
      v_count := v_count + 1;
    exception when sqlstate '23P01' then
      null; -- officer busy elsewhere that day; leave it for a manual decision
    end;
  end loop;
  return v_count;
end;
$$;

revoke all on function public.save_shift(uuid, uuid, uuid, date, time, time, uuid, text, text) from public, anon;
revoke all on function public.publish_shifts(uuid[]) from public, anon;
revoke all on function public.fill_shifts_from_defaults(uuid, date, date, uuid) from public, anon;
grant execute on function public.save_shift(uuid, uuid, uuid, date, time, time, uuid, text, text) to authenticated;
grant execute on function public.publish_shifts(uuid[]) to authenticated;
grant execute on function public.fill_shifts_from_defaults(uuid, date, date, uuid) to authenticated;

-- ---------------------------------------------------------------------------
-- Attendance linked to shifts
-- ---------------------------------------------------------------------------

alter table public.tenants
  add column if not exists late_grace_minutes int not null default 0;
alter table public.tenants drop constraint if exists tenants_late_grace_check;
alter table public.tenants add constraint tenants_late_grace_check check (late_grace_minutes between 0 and 240);

alter table public.attendance
  add column if not exists shift_id uuid references public.shifts (id) on delete set null,
  add column if not exists site_id uuid references public.sites (id) on delete set null,
  add column if not exists minutes_late int,
  add column if not exists notes text,
  add column if not exists verified_by uuid references auth.users (id) on delete set null,
  add column if not exists verified_at timestamptz,
  add column if not exists updated_at timestamptz not null default now();

alter table public.attendance drop constraint if exists attendance_status_check;
alter table public.attendance add constraint attendance_status_check
  check (status in ('present', 'late', 'absent', 'half_day', 'on_leave', 'holiday'));
alter table public.attendance drop constraint if exists attendance_times_check;
alter table public.attendance add constraint attendance_times_check
  check (check_out is null or check_in is null or check_out > check_in);

-- Several shifts a day are allowed; one record per officer per shift, and one
-- unscheduled record per officer per day.
alter table public.attendance drop constraint if exists attendance_employee_id_work_date_key;
create unique index if not exists attendance_shift_employee_idx on public.attendance (shift_id, employee_id) where shift_id is not null;
create unique index if not exists attendance_unscheduled_day_idx on public.attendance (employee_id, work_date) where shift_id is null;
create index if not exists attendance_tenant_date_idx on public.attendance (tenant_id, work_date);

create or replace function public.attendance_derive()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
declare
  v_starts timestamptz;
  v_grace int;
begin
  if new.shift_id is not null then
    select s.site_id, s.shift_date, w.starts_at into new.site_id, new.work_date, v_starts
    from public.shifts s join public.shift_windows w on w.shift_id = s.id
    where s.id = new.shift_id;
  end if;

  if new.check_in is not null and new.status in ('present', 'late') then
    if v_starts is not null then
      select late_grace_minutes into v_grace from public.tenants where id = new.tenant_id;
      new.minutes_late := greatest(0, floor(extract(epoch from (new.check_in - v_starts)) / 60)::int);
      new.status := case when new.minutes_late > coalesce(v_grace, 0) then 'late' else 'present' end;
    else
      new.minutes_late := null;
    end if;
  elsif new.status not in ('present', 'late') then
    new.minutes_late := null;
  end if;

  -- Verifying is an approval; any later edit to times or status clears it.
  if tg_op = 'UPDATE' and new.verified_at is not distinct from old.verified_at
     and (new.check_in, new.check_out, new.status) is distinct from (old.check_in, old.check_out, old.status) then
    new.verified_at := null;
    new.verified_by := null;
  end if;
  if new.verified_at is not null and (tg_op = 'INSERT' or old.verified_at is null) then
    if auth.uid() is not null and not public.has_permission('attendance.approve') then
      raise exception 'Permission "attendance.approve" is required to verify attendance' using errcode = '42501';
    end if;
    new.verified_by := auth.uid();
  end if;
  return new;
end;
$$;

drop trigger if exists attendance_derive on public.attendance;
create trigger attendance_derive before insert or update on public.attendance
  for each row execute function public.attendance_derive();
drop trigger if exists attendance_updated_at on public.attendance;
create trigger attendance_updated_at before update on public.attendance
  for each row execute function public.set_updated_at();

-- The attendance register: every assigned shift (with or without a record)
-- plus unscheduled attendance, with live status and cost.
create or replace view public.attendance_register
with (security_invoker = on) as
with base as (
  select
    s.tenant_id, a.employee_id, s.site_id, s.id as shift_id, s.status as shift_status,
    s.shift_date as work_date, w.starts_at as scheduled_start, w.ends_at as scheduled_end,
    att.id as attendance_id, att.check_in, att.check_out, att.status as recorded_status,
    att.minutes_late, att.verified_at, att.notes
  from public.shift_assignments a
  join public.shifts s on s.id = a.shift_id and s.status <> 'cancelled'
  join public.shift_windows w on w.shift_id = s.id
  left join public.attendance att on att.shift_id = s.id and att.employee_id = a.employee_id
  where a.status <> 'declined'
  union all
  select
    att.tenant_id, att.employee_id, att.site_id, null, null,
    att.work_date, null, null,
    att.id, att.check_in, att.check_out, att.status,
    att.minutes_late, att.verified_at, att.notes
  from public.attendance att
  where att.shift_id is null
),
timed as (
  select
    b.*,
    case
      when b.recorded_status is not null then b.recorded_status
      when b.scheduled_end < now() then 'missed'
      when b.scheduled_start + make_interval(mins => t.late_grace_minutes) < now() then 'not_reported'
      else 'scheduled'
    end as status,
    case when b.check_in is not null and b.check_out is not null then
      greatest(0, extract(epoch from (b.check_out - b.check_in)) / 60
        - coalesce((
            select sum(extract(epoch from (least(coalesce(br.break_end, b.check_out), b.check_out) - br.break_start)) / 60)
            from public.attendance_breaks br where br.attendance_id = b.attendance_id
          ), 0))
    end as worked_minutes
  from base b
  join public.tenants t on t.id = b.tenant_id
)
select
  x.tenant_id, x.employee_id, e.full_name as employee_name, e.employee_code,
  x.site_id, si.name as site_name, x.shift_id, x.shift_status, x.work_date,
  x.scheduled_start, x.scheduled_end, x.attendance_id, x.check_in, x.check_out,
  x.status, x.minutes_late, round(x.worked_minutes)::int as worked_minutes, x.verified_at, x.notes,
  c.pay_type,
  case
    when c.employee_id is null then null
    when x.status not in ('present', 'late', 'half_day') then 0
    else round((
      case c.pay_type
        when 'hourly' then
          case when x.worked_minutes is null then null else
            least(x.worked_minutes, coalesce(e.standard_hours_per_day * 60, x.worked_minutes)) / 60 * c.pay_rate
            + greatest(0, x.worked_minutes - coalesce(e.standard_hours_per_day * 60, x.worked_minutes)) / 60
              * coalesce(c.overtime_rate, c.pay_rate)
          end
        when 'daily' then
          c.pay_rate * case when x.status = 'half_day' then 0.5 else 1 end
          + case when x.worked_minutes is not null and e.standard_hours_per_day is not null and c.overtime_rate is not null
              then greatest(0, x.worked_minutes - e.standard_hours_per_day * 60) / 60 * c.overtime_rate else 0 end
        when 'monthly' then
          c.pay_rate / extract(day from (date_trunc('month', x.work_date) + interval '1 month - 1 day'))
            * case when x.status = 'half_day' then 0.5 else 1 end
      end
      + coalesce((
          select sum(al.amount) from public.employee_allowances al
          where al.employee_id = x.employee_id and al.basis in ('per_shift', 'per_day')
        ), 0)
    )::numeric, 2)
  end as cost
from timed x
join public.employees e on e.id = x.employee_id
left join public.sites si on si.id = x.site_id
left join public.employee_compensation c on c.employee_id = x.employee_id;

-- Payroll from verified attendance only (spec §4.5). Gross = verified
-- attendance cost + monthly allowances; deductions are kept; net recomputed.
alter table public.payroll_records
  add column if not exists attendance_cost numeric(12, 2),
  add column if not exists allowance_amount numeric(12, 2),
  add column if not exists verified_shifts int,
  add column if not exists unverified_shifts int,
  add column if not exists calculation_version text,
  add column if not exists generated_at timestamptz;

create or replace function public.generate_payroll_from_attendance(p_run_id uuid)
returns int
language plpgsql
security invoker
set search_path = public
as $$
declare
  v_run public.payroll_runs%rowtype;
  v_count int;
begin
  select * into v_run from public.payroll_runs where id = p_run_id;
  if not found then
    raise exception 'Payroll run not found' using errcode = 'P0002';
  end if;

  with totals as (
    select
      r.employee_id,
      coalesce(sum(r.cost) filter (where r.verified_at is not null), 0) as attendance_cost,
      count(*) filter (where r.verified_at is not null and r.status in ('present', 'late', 'half_day')) as verified_shifts,
      count(*) filter (where r.verified_at is null and r.status in ('present', 'late', 'half_day')) as unverified_shifts
    from public.attendance_register r
    where r.tenant_id = v_run.tenant_id and r.work_date between v_run.period_start and v_run.period_end
    group by r.employee_id
  ),
  monthly as (
    select al.employee_id, sum(al.amount) as amount
    from public.employee_allowances al where al.basis = 'per_month' group by al.employee_id
  ),
  upserted as (
    insert into public.payroll_records as pr (
      tenant_id, payroll_run_id, employee_id, gross_pay, deductions, net_pay,
      attendance_cost, allowance_amount, verified_shifts, unverified_shifts, calculation_version, generated_at
    )
    select
      v_run.tenant_id, v_run.id, t.employee_id,
      t.attendance_cost + case when t.verified_shifts > 0 then coalesce(m.amount, 0) else 0 end,
      0,
      t.attendance_cost + case when t.verified_shifts > 0 then coalesce(m.amount, 0) else 0 end,
      t.attendance_cost, case when t.verified_shifts > 0 then coalesce(m.amount, 0) else 0 end,
      t.verified_shifts, t.unverified_shifts, 'attendance-v1', now()
    from totals t left join monthly m on m.employee_id = t.employee_id
    on conflict (payroll_run_id, employee_id) do update set
      gross_pay = excluded.gross_pay,
      net_pay = excluded.gross_pay - pr.deductions,
      attendance_cost = excluded.attendance_cost,
      allowance_amount = excluded.allowance_amount,
      verified_shifts = excluded.verified_shifts,
      unverified_shifts = excluded.unverified_shifts,
      calculation_version = excluded.calculation_version,
      generated_at = excluded.generated_at
    returning 1
  )
  select count(*) into v_count from upserted;
  return v_count;
end;
$$;

revoke all on function public.generate_payroll_from_attendance(uuid) from public, anon;
grant execute on function public.generate_payroll_from_attendance(uuid) to authenticated;

-- ---------------------------------------------------------------------------
-- RLS, audit and provisioning for the new tables
-- ---------------------------------------------------------------------------

alter table public.employee_compensation enable row level security;
alter table public.employee_allowances enable row level security;
alter table public.license_types enable row level security;
alter table public.employee_sites enable row level security;

do $$
declare
  t text;
  pay_read text := '((select public.has_permission(''payroll.view'')) or (select public.has_permission(''employees.manage'')))';
begin
  foreach t in array array['employee_compensation', 'employee_allowances'] loop
    execute format('drop policy if exists %I on public.%I', t || '_select', t);
    execute format('create policy %I on public.%I for select to authenticated using (tenant_id = public.current_tenant_id() and (%s or employee_id = (select public.current_employee_id())))', t || '_select', t, pay_read);
  end loop;
  foreach t in array array['employee_compensation', 'employee_allowances', 'license_types', 'employee_sites'] loop
    execute format('drop policy if exists %I on public.%I', t || '_insert', t);
    execute format('drop policy if exists %I on public.%I', t || '_update', t);
    execute format('drop policy if exists %I on public.%I', t || '_delete', t);
    execute format('create policy %I on public.%I for insert to authenticated with check (tenant_id = public.current_tenant_id() and (select public.has_permission(''employees.manage'')))', t || '_insert', t);
    execute format('create policy %I on public.%I for update to authenticated using (tenant_id = public.current_tenant_id() and (select public.has_permission(''employees.manage''))) with check (tenant_id = public.current_tenant_id())', t || '_update', t);
    execute format('create policy %I on public.%I for delete to authenticated using (tenant_id = public.current_tenant_id() and (select public.has_permission(''employees.manage'')))', t || '_delete', t);
  end loop;
  foreach t in array array['license_types', 'employee_sites'] loop
    execute format('drop policy if exists %I on public.%I', t || '_select', t);
    execute format('create policy %I on public.%I for select to authenticated using (tenant_id = public.current_tenant_id() and (select public.has_internal_access()))', t || '_select', t);
  end loop;
  foreach t in array array['employee_compensation', 'employee_allowances', 'license_types', 'employee_sites'] loop
    execute format('drop trigger if exists %I on public.%I', t || '_audit', t);
    execute format('create trigger %I after insert or update or delete on public.%I for each row execute function public.operations_audit_trigger()', t || '_audit', t);
  end loop;
end $$;

-- employee_compensation has no id column; audit it by employee.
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
    coalesce(v_row ->> 'id', v_row ->> 'employee_id')::uuid,
    tg_op,
    case when tg_op = 'UPDATE'
      then jsonb_build_object('old', to_jsonb(old), 'new', to_jsonb(new))
      else v_row
    end
  );
  return coalesce(new, old);
end;
$$;

drop trigger if exists employee_compensation_updated_at on public.employee_compensation;
create trigger employee_compensation_updated_at before update on public.employee_compensation
  for each row execute function public.set_updated_at();

grant select on public.shift_windows, public.attendance_register to authenticated;

-- New workspaces get the default licence types too.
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

  perform public.seed_license_types(new_tenant_id);

  return new;
end;
$$;
