-- Operations: operational areas, guard-tour tasks with evidence, and fleet
-- routes / tour & shift allocation / damage-aware inspections (SOMS spec §7, §9, §20.5).

-- ---------------------------------------------------------------------------
-- Operational areas (shared by guard tours and fleet)
-- ---------------------------------------------------------------------------

create table if not exists public.operational_areas (
  id uuid primary key default gen_random_uuid(),
  tenant_id uuid not null default public.current_tenant_id() references public.tenants (id),
  site_id uuid references public.sites (id) on delete set null,
  name text not null check (length(btrim(name)) > 0),
  description text,
  area_type text not null default 'patrol'
    check (area_type in ('patrol', 'restricted', 'emergency_response', 'fleet_zone', 'general')),
  priority text not null default 'medium' check (priority in ('low', 'medium', 'high', 'critical')),
  center_latitude numeric(9, 6) check (center_latitude between -90 and 90),
  center_longitude numeric(9, 6) check (center_longitude between -180 and 180),
  radius_m integer check (radius_m is null or radius_m > 0),
  status text not null default 'active' check (status in ('active', 'inactive')),
  created_by uuid default auth.uid(),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  deleted_at timestamptz,
  check ((center_latitude is null) = (center_longitude is null))
);

create index if not exists operational_areas_tenant_idx on public.operational_areas (tenant_id) where deleted_at is null;

alter table public.checkpoints add column if not exists area_id uuid references public.operational_areas (id) on delete set null;
alter table public.patrol_routes add column if not exists area_id uuid references public.operational_areas (id) on delete set null;

-- ---------------------------------------------------------------------------
-- Guard-tour tasks, shown to the officer when they scan the checkpoint
-- ---------------------------------------------------------------------------

create table if not exists public.checkpoint_tasks (
  id uuid primary key default gen_random_uuid(),
  tenant_id uuid not null default public.current_tenant_id() references public.tenants (id),
  route_id uuid not null references public.patrol_routes (id) on delete cascade,
  checkpoint_id uuid not null references public.checkpoints (id) on delete cascade,
  title text not null check (length(btrim(title)) > 0),
  instructions text,
  task_type text not null default 'general_inspection' check (task_type in (
    'general_inspection', 'perimeter_inspection', 'door_gate_check', 'fire_equipment', 'cctv_check',
    'safety_inspection', 'visitor_verification', 'equipment_check', 'meter_reading', 'custom')),
  priority text not null default 'medium' check (priority in ('low', 'medium', 'high', 'critical')),
  sort_order int not null default 0,
  requires_photo boolean not null default false,
  requires_signature boolean not null default false,
  requires_note boolean not null default false,
  requires_reading boolean not null default false,
  reading_label text,
  is_active boolean not null default true,
  created_by uuid default auth.uid(),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);

create index if not exists checkpoint_tasks_route_idx on public.checkpoint_tasks (route_id, checkpoint_id);

-- A task belongs to a checkpoint that is on its route.
create or replace function public.checkpoint_tasks_validate()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
begin
  if not exists (
    select 1 from public.route_checkpoints rc where rc.route_id = new.route_id and rc.checkpoint_id = new.checkpoint_id
  ) then
    raise exception 'That checkpoint is not on this route' using errcode = '23514';
  end if;
  return new;
end;
$$;

drop trigger if exists checkpoint_tasks_validate on public.checkpoint_tasks;
create trigger checkpoint_tasks_validate before insert or update of route_id, checkpoint_id on public.checkpoint_tasks
  for each row execute function public.checkpoint_tasks_validate();

create table if not exists public.task_completions (
  id uuid primary key default gen_random_uuid(),
  tenant_id uuid not null references public.tenants (id),
  session_id uuid not null references public.patrol_sessions (id) on delete cascade,
  task_id uuid not null references public.checkpoint_tasks (id) on delete cascade,
  checkpoint_id uuid not null references public.checkpoints (id),
  scan_id uuid references public.checkpoint_scans (id) on delete set null,
  officer_id uuid not null references public.security_officers (id),
  outcome text not null check (outcome in ('done', 'issue', 'not_applicable')),
  note text,
  reading text,
  photo_paths text[] not null default '{}',
  signature_path text,
  latitude double precision,
  longitude double precision,
  completed_at timestamptz not null default now(),
  unique (session_id, task_id)
);

create index if not exists task_completions_session_idx on public.task_completions (session_id);

alter table public.security_alerts drop constraint if exists security_alerts_alert_type_check;
alter table public.security_alerts add constraint security_alerts_alert_type_check check (alert_type in (
  'missed_checkpoint', 'delayed_patrol', 'incomplete_patrol', 'unauthorized_scan', 'suspicious_scan',
  'incident_reported', 'task_issue'));

-- Officers complete tasks only through this function: it checks the session
-- is theirs and in progress, the checkpoint was scanned in it, and the
-- task's evidence requirements are met. Issues alert supervisors.
create or replace function public.complete_patrol_task(
  p_session_id uuid,
  p_task_id uuid,
  p_outcome text,
  p_note text default null,
  p_reading text default null,
  p_photo_paths text[] default '{}',
  p_signature_path text default null,
  p_latitude double precision default null,
  p_longitude double precision default null
)
returns uuid
language plpgsql
security definer
set search_path = public
as $$
declare
  v_officer uuid := public.operations_current_officer_id();
  s public.patrol_sessions%rowtype;
  t public.checkpoint_tasks%rowtype;
  v_route uuid;
  v_site uuid;
  v_scan uuid;
  v_id uuid;
  v_prefix text;
  v_path text;
begin
  select * into s from public.patrol_sessions where id = p_session_id and tenant_id = public.current_tenant_id();
  if not found or s.officer_id is distinct from v_officer then
    raise exception 'This patrol is not yours' using errcode = '42501';
  end if;
  if s.status <> 'in_progress' then
    raise exception 'This patrol has ended' using errcode = '23514';
  end if;
  select gt.route_id, gt.site_id into v_route, v_site from public.guard_tours gt where gt.id = s.tour_id;
  select * into t from public.checkpoint_tasks where id = p_task_id and route_id = v_route and is_active;
  if not found then
    raise exception 'Task not found on this patrol' using errcode = 'P0002';
  end if;
  select cs.id into v_scan from public.checkpoint_scans cs
  where cs.session_id = s.id and cs.checkpoint_id = t.checkpoint_id and cs.result = 'accepted'
  order by cs.scanned_at_device desc limit 1;
  if v_scan is null then
    raise exception 'Scan this checkpoint before completing its tasks' using errcode = '23514';
  end if;

  if p_outcome = 'done' or p_outcome = 'issue' then
    if t.requires_photo and coalesce(array_length(p_photo_paths, 1), 0) = 0 then
      raise exception 'A photo is required for this task' using errcode = '23514';
    end if;
    if t.requires_signature and p_signature_path is null then
      raise exception 'A signature is required for this task' using errcode = '23514';
    end if;
    if t.requires_reading and coalesce(btrim(p_reading), '') = '' then
      raise exception 'Enter the reading for this task' using errcode = '23514';
    end if;
  end if;
  if (t.requires_note or p_outcome in ('issue', 'not_applicable')) and coalesce(btrim(p_note), '') = '' then
    raise exception 'Add a note for this task' using errcode = '23514';
  end if;

  -- Evidence must be files this session uploaded.
  v_prefix := s.tenant_id::text || '/' || s.id::text || '/';
  foreach v_path in array coalesce(p_photo_paths, '{}') || coalesce(array[p_signature_path], '{}') loop
    if v_path is not null and left(v_path, length(v_prefix)) <> v_prefix then
      raise exception 'Evidence file is not from this patrol' using errcode = '42501';
    end if;
  end loop;

  insert into public.task_completions (
    tenant_id, session_id, task_id, checkpoint_id, scan_id, officer_id, outcome, note, reading,
    photo_paths, signature_path, latitude, longitude
  ) values (
    s.tenant_id, s.id, t.id, t.checkpoint_id, v_scan, v_officer, p_outcome, nullif(btrim(p_note), ''),
    nullif(btrim(p_reading), ''), coalesce(p_photo_paths, '{}'), p_signature_path, p_latitude, p_longitude
  )
  on conflict (session_id, task_id) do update set
    outcome = excluded.outcome, note = excluded.note, reading = excluded.reading,
    photo_paths = excluded.photo_paths, signature_path = excluded.signature_path,
    latitude = excluded.latitude, longitude = excluded.longitude, completed_at = now()
  returning id into v_id;

  if p_outcome = 'issue' then
    perform public.operations_raise_alert(
      s.tenant_id, 'task_issue',
      case t.priority when 'critical' then 'critical' when 'high' then 'high' else 'medium' end,
      format('Issue reported on "%s": %s', t.title, left(btrim(p_note), 200)),
      'task_issue:' || s.id || ':' || t.id,
      v_site, s.tour_id, s.id, t.checkpoint_id, v_officer, null);
  end if;
  return v_id;
end;
$$;

revoke all on function public.complete_patrol_task(uuid, uuid, text, text, text, text[], text, double precision, double precision) from public, anon;
grant execute on function public.complete_patrol_task(uuid, uuid, text, text, text, text[], text, double precision, double precision) to authenticated;

-- Evidence bucket: <tenant>/<session>/<file>. Officers upload to their own
-- in-progress sessions; patrol managers and the officer can view.
insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('patrol-evidence', 'patrol-evidence', false, 10485760, array['image/jpeg', 'image/png', 'image/webp'])
on conflict (id) do nothing;

create or replace function public.is_my_patrol_session(p_session text, p_in_progress boolean)
returns boolean
language sql
stable
security definer
set search_path = public
as $$
  select exists (
    select 1 from public.patrol_sessions ps
    where ps.id::text = p_session
      and ps.officer_id = public.operations_current_officer_id()
      and (not p_in_progress or ps.status = 'in_progress')
  )
$$;

drop policy if exists patrol_evidence_insert on storage.objects;
create policy patrol_evidence_insert on storage.objects for insert to authenticated
  with check (
    bucket_id = 'patrol-evidence'
    and (storage.foldername(name))[1] = public.current_tenant_id()::text
    and public.is_my_patrol_session((storage.foldername(name))[2], true)
  );
drop policy if exists patrol_evidence_select on storage.objects;
create policy patrol_evidence_select on storage.objects for select to authenticated
  using (
    bucket_id = 'patrol-evidence'
    and (storage.foldername(name))[1] = public.current_tenant_id()::text
    and (public.has_permission('patrols.view') or public.has_permission('patrols.manage')
      or public.is_my_patrol_session((storage.foldername(name))[2], false))
  );

-- ---------------------------------------------------------------------------
-- Fleet: planned routes, vehicle on tours and shifts, damage and fuel
-- ---------------------------------------------------------------------------

create table if not exists public.fleet_routes (
  id uuid primary key default gen_random_uuid(),
  tenant_id uuid not null default public.current_tenant_id() references public.tenants (id),
  name text not null check (length(btrim(name)) > 0),
  description text,
  area_id uuid references public.operational_areas (id) on delete set null,
  default_vehicle_id uuid references public.vehicles (id) on delete set null,
  -- Ordered stops: [{ "name": text, "latitude": num, "longitude": num, "site_id"?: uuid }]
  stops jsonb not null default '[]' check (jsonb_typeof(stops) = 'array'),
  planned_distance_km numeric(8, 2) check (planned_distance_km is null or planned_distance_km >= 0),
  planned_duration_minutes int check (planned_duration_minutes is null or planned_duration_minutes > 0),
  recurrence text not null default 'none' check (recurrence in ('none', 'daily', 'weekdays', 'weekly')),
  status text not null default 'active' check (status in ('active', 'inactive')),
  created_by uuid default auth.uid(),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  deleted_at timestamptz
);

alter table public.trips
  add column if not exists route_id uuid references public.fleet_routes (id) on delete set null,
  add column if not exists guard_tour_id uuid references public.guard_tours (id) on delete set null,
  add column if not exists shift_id uuid references public.shifts (id) on delete set null;
alter table public.guard_tours add column if not exists vehicle_id uuid references public.vehicles (id) on delete set null;
alter table public.shifts add column if not exists vehicle_id uuid references public.vehicles (id) on delete set null;

alter table public.vehicle_assignments
  add column if not exists handover_fuel_percent int check (handover_fuel_percent between 0 and 100),
  add column if not exists return_fuel_percent int check (return_fuel_percent between 0 and 100);

alter table public.vehicle_inspections
  add column if not exists damage_found boolean not null default false,
  add column if not exists damage_severity text check (damage_severity in ('minor', 'major', 'critical')),
  add column if not exists damage_notes text,
  add column if not exists error_codes text,
  add column if not exists fuel_percent int check (fuel_percent between 0 and 100),
  add column if not exists photo_paths text[] not null default '{}';

-- A vehicle can't be on two overlapping shifts or guard tours.
create or replace function public.vehicle_no_double_booking()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
declare
  v_start timestamptz;
  v_end timestamptz;
  v_clash text;
begin
  if new.vehicle_id is null then
    return new;
  end if;
  if tg_table_name = 'shifts' then
    if new.status = 'cancelled' then return new; end if;
    select w.starts_at, w.ends_at into v_start, v_end from public.shift_windows w where w.shift_id = new.id;
  else
    if new.status in ('cancelled', 'completed', 'incomplete', 'missed') then return new; end if;
    v_start := new.scheduled_start;
    v_end := new.scheduled_end;
  end if;

  select 'shift on ' || s.shift_date into v_clash
  from public.shifts s join public.shift_windows w on w.shift_id = s.id
  where s.vehicle_id = new.vehicle_id and s.status <> 'cancelled'
    and not (tg_table_name = 'shifts' and s.id = new.id)
    and w.starts_at < v_end and v_start < w.ends_at
  limit 1;
  if v_clash is null then
    select 'guard tour at ' || to_char(gt.scheduled_start, 'YYYY-MM-DD HH24:MI') into v_clash
    from public.guard_tours gt
    where gt.vehicle_id = new.vehicle_id and gt.status not in ('cancelled', 'completed', 'incomplete', 'missed')
      and not (tg_table_name = 'guard_tours' and gt.id = new.id)
      and gt.scheduled_start < v_end and v_start < gt.scheduled_end
    limit 1;
  end if;
  if v_clash is not null then
    raise exception 'Vehicle is already allocated to a %', v_clash using errcode = '23P01';
  end if;
  return new;
end;
$$;

drop trigger if exists shifts_vehicle_no_double_booking on public.shifts;
create constraint trigger shifts_vehicle_no_double_booking after insert or update of vehicle_id, shift_date, start_time, end_time, status
  on public.shifts for each row execute function public.vehicle_no_double_booking();
drop trigger if exists guard_tours_vehicle_no_double_booking on public.guard_tours;
create constraint trigger guard_tours_vehicle_no_double_booking after insert or update of vehicle_id, scheduled_start, scheduled_end, status
  on public.guard_tours for each row execute function public.vehicle_no_double_booking();

alter table public.fleet_alerts drop constraint if exists fleet_alerts_alert_type_check;
alter table public.fleet_alerts add constraint fleet_alerts_alert_type_check check (alert_type in (
  'document_expiring', 'document_expired', 'maintenance_due', 'inspection_due', 'tracking_inactive',
  'license_expiring', 'inspection_failed', 'vehicle_damage'));

-- Failed inspections and reported damage raise a fleet alert straight away.
create or replace function public.vehicle_inspections_alert()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
declare
  v_reg text;
begin
  select registration_number into v_reg from public.vehicles where id = new.vehicle_id;
  if new.damage_found then
    insert into public.fleet_alerts (tenant_id, alert_type, severity, vehicle_id, driver_id, message, dedupe_key)
    values (new.tenant_id, 'vehicle_damage',
      case new.damage_severity when 'critical' then 'critical' when 'major' then 'high' else 'medium' end,
      new.vehicle_id, new.driver_id,
      format('Damage reported on %s: %s', v_reg, coalesce(left(new.damage_notes, 200), 'see inspection')),
      'damage:' || new.id)
    on conflict (tenant_id, dedupe_key) do nothing;
  end if;
  if new.result = 'fail' then
    insert into public.fleet_alerts (tenant_id, alert_type, severity, vehicle_id, driver_id, message, dedupe_key)
    values (new.tenant_id, 'inspection_failed', 'high', new.vehicle_id, new.driver_id,
      format('%s failed inspection%s', v_reg, coalesce(': ' || nullif(new.error_codes, ''), '')),
      'inspection_failed:' || new.id)
    on conflict (tenant_id, dedupe_key) do nothing;
  end if;
  return new;
end;
$$;

drop trigger if exists vehicle_inspections_alert on public.vehicle_inspections;
create trigger vehicle_inspections_alert after insert or update of damage_found, result on public.vehicle_inspections
  for each row execute function public.vehicle_inspections_alert();

-- Drivers record inspections of their own vehicle (with photos); fleet
-- managers keep full control through the existing policies.
drop policy if exists vehicle_inspections_driver_insert on public.vehicle_inspections;
create policy vehicle_inspections_driver_insert on public.vehicle_inspections for insert to authenticated
  with check (
    tenant_id = public.current_tenant_id()
    and driver_id = public.operations_current_driver_id()
    and driver_id is not null
  );

drop policy if exists vehicle_inspection_photos_driver_insert on storage.objects;
create policy vehicle_inspection_photos_driver_insert on storage.objects for insert to authenticated
  with check (
    bucket_id = 'vehicle-documents'
    and (storage.foldername(name))[1] = public.current_tenant_id()::text
    and (storage.foldername(name))[2] = 'inspections'
    and (storage.foldername(name))[3] = public.operations_current_driver_id()::text
  );

-- Fuel efficiency per full-tank fill: distance since the previous full tank
-- divided by all litres added since then (partial top-ups included).
create or replace view public.fleet_fuel_efficiency
with (security_invoker = on) as
with grouped as (
  select fl.*,
    -- fills after a full tank, up to and including the next full tank, share a segment
    count(*) filter (where fl.full_tank) over (
      partition by fl.vehicle_id order by fl.filled_at, fl.id rows between unbounded preceding and 1 preceding
    ) as segment
  from public.fuel_logs fl
),
seg as (
  select g.*,
    sum(g.litres) over (partition by g.vehicle_id, g.segment) as segment_litres,
    sum(g.total_cost) over (partition by g.vehicle_id, g.segment) as segment_cost,
    lag(g.odometer) over (partition by g.vehicle_id, g.full_tank order by g.filled_at, g.id) as prev_full_odometer
  from grouped g
)
select
  s.id as fuel_log_id, s.tenant_id, s.vehicle_id, v.registration_number, s.filled_at, s.litres, s.total_cost,
  s.odometer, s.full_tank,
  case when s.full_tank and s.odometer > s.prev_full_odometer then s.odometer - s.prev_full_odometer end as distance_km,
  case when s.full_tank and s.odometer > s.prev_full_odometer and s.segment_litres > 0
    then round(((s.odometer - s.prev_full_odometer) / s.segment_litres)::numeric, 2) end as km_per_litre,
  case when s.full_tank and s.odometer > s.prev_full_odometer and s.segment_cost is not null
    then round((s.segment_cost / (s.odometer - s.prev_full_odometer))::numeric, 2) end as cost_per_km
from seg s
join public.vehicles v on v.id = s.vehicle_id;

grant select on public.fleet_fuel_efficiency to authenticated;

-- ---------------------------------------------------------------------------
-- RLS, permissions and audit
-- ---------------------------------------------------------------------------

insert into public.permissions (key, module, description) values
  ('patrols.view', 'patrols', 'View patrol evidence, task results and monitoring'),
  ('fleet.view', 'fleet', 'View fleet analytics')
on conflict (key) do update set module = excluded.module, description = excluded.description;

alter table public.operational_areas enable row level security;
alter table public.checkpoint_tasks enable row level security;
alter table public.task_completions enable row level security;
alter table public.fleet_routes enable row level security;

do $$
declare
  t text;
  m text;
begin
  for t, m in select * from (values
    ('operational_areas', 'patrols'), ('checkpoint_tasks', 'patrols'), ('fleet_routes', 'fleet')
  ) as x (t, m) loop
    execute format('drop policy if exists %I on public.%I', t || '_select', t);
    execute format('drop policy if exists %I on public.%I', t || '_insert', t);
    execute format('drop policy if exists %I on public.%I', t || '_update', t);
    execute format('drop policy if exists %I on public.%I', t || '_delete', t);
    execute format('create policy %I on public.%I for select to authenticated using (tenant_id = public.current_tenant_id() and (select public.has_internal_access()))', t || '_select', t);
    execute format('create policy %I on public.%I for insert to authenticated with check (tenant_id = public.current_tenant_id() and (select public.has_permission(%L)))', t || '_insert', t, m || '.manage');
    execute format('create policy %I on public.%I for update to authenticated using (tenant_id = public.current_tenant_id() and (select public.has_permission(%L))) with check (tenant_id = public.current_tenant_id())', t || '_update', t, m || '.manage');
    execute format('create policy %I on public.%I for delete to authenticated using (tenant_id = public.current_tenant_id() and (select public.has_permission(%L)))', t || '_delete', t, m || '.manage');
    execute format('drop trigger if exists %I on public.%I', t || '_audit', t);
    execute format('create trigger %I after insert or update or delete on public.%I for each row execute function public.operations_audit_trigger()', t || '_audit', t);
    execute format('drop trigger if exists %I on public.%I', t || '_updated_at', t);
    execute format('create trigger %I before update on public.%I for each row execute function public.set_updated_at()', t || '_updated_at', t);
  end loop;
end $$;

-- Task results: the officer who did them, or patrol supervisors. Writes go
-- through complete_patrol_task() only.
drop policy if exists task_completions_select on public.task_completions;
create policy task_completions_select on public.task_completions for select to authenticated
  using (
    tenant_id = public.current_tenant_id()
    and (
      (select public.has_permission('patrols.view')) or (select public.has_permission('patrols.manage'))
      or officer_id = (select public.operations_current_officer_id())
    )
  );
revoke insert, update, delete on public.task_completions from anon, authenticated;

drop trigger if exists task_completions_audit on public.task_completions;
create trigger task_completions_audit after insert or update or delete on public.task_completions
  for each row execute function public.operations_audit_trigger();

-- Supervisors and auditors can see patrol evidence; drivers' own inspections.
insert into public.role_permissions (role_id, permission)
select r.id, p from public.roles r
cross join (values ('patrols.view')) as x (p)
where r.tenant_id is null and r.key in ('operations_manager', 'site_manager', 'security_supervisor')
on conflict do nothing;
