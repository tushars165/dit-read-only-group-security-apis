-- Phase 4 (Developer B): QR guard tours, patrol sessions, scans, alerts and incidents.
-- Depends on: operations foundation, clients/sites, security admin (officers, assignments).
--
-- Scan validation runs in SECURITY DEFINER functions so every scan is checked and recorded atomically,
-- and officers can never write sessions/scans directly (those tables have no insert/update policies).
-- QR codes carry only an unguessable token; no credentials are embedded.

-- --------------------------------------------------------------- helpers
create or replace function public.operations_distance_m(
  lat1 double precision, lon1 double precision, lat2 double precision, lon2 double precision
) returns double precision
language sql
immutable
as $$
  select 2 * 6371000 * asin(sqrt(
    power(sin(radians(lat2 - lat1) / 2), 2)
    + cos(radians(lat1)) * cos(radians(lat2)) * power(sin(radians(lon2 - lon1) / 2), 2)
  ))
$$;

-- The active security officer behind the signed-in user (employees.user_id -> auth user), if any.
create or replace function public.operations_current_officer_id()
returns uuid
language sql
stable
security definer
set search_path = public
as $$
  select o.id
  from public.security_officers o
  join public.employees e on e.id = o.employee_id
  where e.user_id = auth.uid()
    and o.tenant_id = public.current_tenant_id()
    and o.deleted_at is null
    and o.status = 'active'
  limit 1
$$;
revoke all on function public.operations_current_officer_id() from public, anon;
grant execute on function public.operations_current_officer_id() to authenticated;

-- --------------------------------------------------------- patrol_routes
create table if not exists public.patrol_routes (
  id uuid primary key default gen_random_uuid(),
  tenant_id uuid not null default public.current_tenant_id() references public.tenants (id),
  site_id uuid not null,
  name text not null check (length(btrim(name)) > 0),
  description text,
  status text not null default 'active' check (status in ('active', 'inactive')),
  enforce_sequence boolean not null default false,
  gps_policy text not null default 'warn' check (gps_policy in ('off', 'warn', 'enforce')),
  gps_radius_m integer not null default 50 check (gps_radius_m > 0),
  expected_duration_minutes integer check (expected_duration_minutes is null or expected_duration_minutes > 0),
  created_by uuid default auth.uid(),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  deleted_at timestamptz,
  unique (id, tenant_id),
  unique (id, site_id, tenant_id),
  foreign key (site_id, tenant_id) references public.sites (id, tenant_id)
);
create unique index if not exists patrol_routes_site_name_uidx
  on public.patrol_routes (tenant_id, site_id, lower(name)) where deleted_at is null;
create index if not exists patrol_routes_site_idx on public.patrol_routes (tenant_id, site_id);

-- ----------------------------------------------------------- checkpoints
create table if not exists public.checkpoints (
  id uuid primary key default gen_random_uuid(),
  tenant_id uuid not null default public.current_tenant_id() references public.tenants (id),
  site_id uuid not null,
  name text not null check (length(btrim(name)) > 0),
  code text,
  description text,
  latitude numeric(9, 6) check (latitude between -90 and 90),
  longitude numeric(9, 6) check (longitude between -180 and 180),
  status text not null default 'active' check (status in ('active', 'inactive')),
  created_by uuid default auth.uid(),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  deleted_at timestamptz,
  unique (id, tenant_id),
  unique (id, site_id, tenant_id),
  foreign key (site_id, tenant_id) references public.sites (id, tenant_id),
  check ((latitude is null) = (longitude is null))
);
create unique index if not exists checkpoints_site_name_uidx
  on public.checkpoints (tenant_id, site_id, lower(name)) where deleted_at is null;
create index if not exists checkpoints_site_idx on public.checkpoints (tenant_id, site_id);

-- Ordered checkpoints on a route (configuration, so rows may be deleted; sessions snapshot the route).
create table if not exists public.route_checkpoints (
  id uuid primary key default gen_random_uuid(),
  tenant_id uuid not null default public.current_tenant_id() references public.tenants (id),
  route_id uuid not null,
  checkpoint_id uuid not null,
  site_id uuid not null,
  sequence integer not null check (sequence > 0),
  created_at timestamptz not null default now(),
  unique (id, tenant_id),
  unique (route_id, checkpoint_id),
  foreign key (route_id, site_id, tenant_id) references public.patrol_routes (id, site_id, tenant_id) on delete cascade,
  foreign key (checkpoint_id, site_id, tenant_id) references public.checkpoints (id, site_id, tenant_id)
);
create index if not exists route_checkpoints_route_idx on public.route_checkpoints (tenant_id, route_id, sequence);

-- ------------------------------------------------------------- qr_codes
create table if not exists public.qr_codes (
  id uuid primary key default gen_random_uuid(),
  tenant_id uuid not null default public.current_tenant_id() references public.tenants (id),
  checkpoint_id uuid not null,
  token text not null unique,
  status text not null default 'active' check (status in ('active', 'revoked')),
  revoked_at timestamptz,
  created_by uuid default auth.uid(),
  created_at timestamptz not null default now(),
  unique (id, tenant_id),
  foreign key (checkpoint_id, tenant_id) references public.checkpoints (id, tenant_id)
);
create unique index if not exists qr_codes_one_active_uidx on public.qr_codes (checkpoint_id) where status = 'active';

-- Tokens are always generated by the database (192 random bits); a client-supplied value is ignored,
-- and a token can never be edited after creation.
create or replace function public.qr_codes_guard()
returns trigger
language plpgsql
as $$
begin
  if tg_op = 'INSERT' then
    new.token := translate(encode(gen_random_bytes(24), 'base64'), '+/=', '-_');
    new.status := 'active';
    new.revoked_at := null;
  else
    new.token := old.token;
    new.checkpoint_id := old.checkpoint_id;
    if old.status = 'revoked' and new.status <> 'revoked' then
      raise exception 'A revoked QR code cannot be reactivated' using errcode = '23514';
    end if;
    if new.status = 'revoked' and old.status <> 'revoked' then
      new.revoked_at := now();
    end if;
  end if;
  return new;
end;
$$;
drop trigger if exists qr_codes_guard on public.qr_codes;
create trigger qr_codes_guard before insert or update on public.qr_codes
  for each row execute function public.qr_codes_guard();

-- Replace a checkpoint's QR: revoke the current one and issue a new one in one transaction.
create or replace function public.rotate_checkpoint_qr(p_checkpoint_id uuid)
returns uuid
language plpgsql
as $$
declare
  v_id uuid;
begin
  update public.qr_codes set status = 'revoked' where checkpoint_id = p_checkpoint_id and status = 'active';
  insert into public.qr_codes (checkpoint_id) values (p_checkpoint_id) returning id into v_id;
  return v_id;
end;
$$;
grant execute on function public.rotate_checkpoint_qr(uuid) to authenticated;

-- ----------------------------------------------------------- guard_tours
create table if not exists public.guard_tours (
  id uuid primary key default gen_random_uuid(),
  tenant_id uuid not null default public.current_tenant_id() references public.tenants (id),
  route_id uuid not null,
  site_id uuid not null,
  officer_id uuid not null,
  scheduled_start timestamptz not null,
  scheduled_end timestamptz not null,
  grace_minutes integer not null default 15 check (grace_minutes >= 0),
  status text not null default 'scheduled'
    check (status in ('scheduled', 'in_progress', 'completed', 'incomplete', 'missed', 'cancelled')),
  notes text,
  created_by uuid default auth.uid(),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  unique (id, tenant_id),
  check (scheduled_end > scheduled_start),
  foreign key (route_id, site_id, tenant_id) references public.patrol_routes (id, site_id, tenant_id),
  foreign key (officer_id, tenant_id) references public.security_officers (id, tenant_id)
);
-- Direct link to the site (also enforces tenant match); lets clients embed the site on a tour.
do $$
begin
  if not exists (select 1 from pg_constraint where conname = 'guard_tours_site_fk') then
    alter table public.guard_tours
      add constraint guard_tours_site_fk foreign key (site_id, tenant_id) references public.sites (id, tenant_id);
  end if;
end $$;
create index if not exists guard_tours_officer_idx on public.guard_tours (tenant_id, officer_id, scheduled_start desc);
create index if not exists guard_tours_route_idx on public.guard_tours (tenant_id, route_id);
create index if not exists guard_tours_status_idx on public.guard_tours (tenant_id, status, scheduled_end);

create or replace function public.guard_tours_validate()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
declare
  v_route_status text;
  v_officer_status text;
begin
  if new.status <> 'scheduled' then
    return new;
  end if;
  select status into v_route_status from public.patrol_routes where id = new.route_id and deleted_at is null;
  if v_route_status is distinct from 'active' then
    raise exception 'Route must be active to schedule a tour' using errcode = '23514';
  end if;
  select status into v_officer_status from public.security_officers where id = new.officer_id and deleted_at is null;
  if v_officer_status is distinct from 'active' then
    raise exception 'Officer must be active to be scheduled' using errcode = '23514';
  end if;
  if not exists (
    select 1 from public.officer_assignments a
    where a.officer_id = new.officer_id
      and a.site_id = new.site_id
      and a.status <> 'cancelled'
      and (new.scheduled_start at time zone 'utc')::date between a.start_date and coalesce(a.end_date, 'infinity'::date)
  ) then
    raise exception 'Officer has no assignment at this site on that date' using errcode = '23514';
  end if;
  return new;
end;
$$;
drop trigger if exists guard_tours_validate on public.guard_tours;
create trigger guard_tours_validate
  before insert or update of officer_id, route_id, scheduled_start on public.guard_tours
  for each row execute function public.guard_tours_validate();

-- -------------------------------------------------------- patrol_sessions
create table if not exists public.patrol_sessions (
  id uuid primary key default gen_random_uuid(),
  tenant_id uuid not null references public.tenants (id),
  tour_id uuid not null,
  officer_id uuid not null,
  status text not null default 'in_progress' check (status in ('in_progress', 'completed', 'incomplete')),
  started_at timestamptz not null default now(),
  device_started_at timestamptz,
  started_latitude double precision,
  started_longitude double precision,
  completed_at timestamptz,
  -- Route rules and checkpoint list frozen at start so later edits never change a past patrol.
  route_snapshot jsonb not null,
  enforce_sequence boolean not null,
  gps_policy text not null,
  gps_radius_m integer not null,
  expected_checkpoints integer not null check (expected_checkpoints > 0),
  scanned_checkpoints integer not null default 0,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  unique (id, tenant_id),
  foreign key (tour_id, tenant_id) references public.guard_tours (id, tenant_id),
  foreign key (officer_id, tenant_id) references public.security_officers (id, tenant_id)
);
create unique index if not exists patrol_sessions_one_open_per_tour_uidx
  on public.patrol_sessions (tour_id) where status = 'in_progress';
create unique index if not exists patrol_sessions_one_open_per_officer_uidx
  on public.patrol_sessions (officer_id) where status = 'in_progress';
create index if not exists patrol_sessions_tenant_started_idx on public.patrol_sessions (tenant_id, started_at desc);

-- ------------------------------------------------------ checkpoint_scans
create table if not exists public.checkpoint_scans (
  id uuid primary key default gen_random_uuid(),
  tenant_id uuid not null references public.tenants (id),
  session_id uuid not null,
  checkpoint_id uuid,
  qr_code_id uuid,
  result text not null check (result in ('accepted', 'rejected')),
  reject_reason text,
  flags text[] not null default '{}',
  scanned_at_device timestamptz not null,
  received_at timestamptz not null default now(),
  latitude double precision,
  longitude double precision,
  accuracy_m double precision,
  distance_m double precision,
  gps_status text,
  is_offline boolean not null default false,
  device_info jsonb,
  client_scan_id text,
  created_at timestamptz not null default now(),
  unique (id, tenant_id),
  foreign key (session_id, tenant_id) references public.patrol_sessions (id, tenant_id),
  foreign key (checkpoint_id, tenant_id) references public.checkpoints (id, tenant_id)
);
create unique index if not exists checkpoint_scans_client_scan_uidx
  on public.checkpoint_scans (session_id, client_scan_id) where client_scan_id is not null;
create unique index if not exists checkpoint_scans_one_accepted_uidx
  on public.checkpoint_scans (session_id, checkpoint_id) where result = 'accepted';
create index if not exists checkpoint_scans_session_idx on public.checkpoint_scans (tenant_id, session_id, scanned_at_device);

-- -------------------------------------------------------------- incidents
create table if not exists public.incidents (
  id uuid primary key default gen_random_uuid(),
  tenant_id uuid not null default public.current_tenant_id() references public.tenants (id),
  site_id uuid not null,
  reported_by uuid default auth.uid(),
  reported_by_officer_id uuid default public.operations_current_officer_id(),
  incident_type text not null default 'other'
    check (incident_type in ('trespass', 'theft', 'vandalism', 'fire', 'medical', 'alarm', 'suspicious_activity', 'equipment_failure', 'other')),
  title text not null check (length(btrim(title)) > 0),
  description text,
  severity text not null default 'medium' check (severity in ('low', 'medium', 'high', 'critical')),
  status text not null default 'open' check (status in ('open', 'investigating', 'resolved', 'closed')),
  occurred_at timestamptz not null default now(),
  location_text text,
  latitude numeric(9, 6) check (latitude between -90 and 90),
  longitude numeric(9, 6) check (longitude between -180 and 180),
  session_id uuid,
  checkpoint_id uuid,
  investigator_employee_id uuid references public.employees (id),
  investigation_notes text,
  resolution text,
  resolved_at timestamptz,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  deleted_at timestamptz,
  unique (id, tenant_id),
  foreign key (site_id, tenant_id) references public.sites (id, tenant_id),
  foreign key (reported_by_officer_id, tenant_id) references public.security_officers (id, tenant_id),
  foreign key (session_id, tenant_id) references public.patrol_sessions (id, tenant_id),
  foreign key (checkpoint_id, tenant_id) references public.checkpoints (id, tenant_id),
  check ((latitude is null) = (longitude is null))
);
create index if not exists incidents_tenant_status_idx on public.incidents (tenant_id, status, occurred_at desc);
create index if not exists incidents_site_idx on public.incidents (tenant_id, site_id);

create or replace function public.incidents_guard()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
declare
  v_allowed boolean;
begin
  if new.investigator_employee_id is not null
     and (tg_op = 'INSERT' or new.investigator_employee_id is distinct from old.investigator_employee_id)
     and not exists (select 1 from public.employees e where e.id = new.investigator_employee_id and e.tenant_id = new.tenant_id) then
    raise exception 'Investigator does not belong to this tenant' using errcode = '23503';
  end if;

  if tg_op = 'UPDATE' and new.status is distinct from old.status then
    v_allowed := (old.status, new.status) in (
      ('open', 'investigating'), ('open', 'resolved'), ('investigating', 'resolved'),
      ('resolved', 'closed'), ('resolved', 'investigating'), ('closed', 'investigating')
    );
    if not v_allowed then
      raise exception 'Incident cannot move from % to %', old.status, new.status using errcode = '23514';
    end if;
  end if;

  if new.status in ('resolved', 'closed') and length(btrim(coalesce(new.resolution, ''))) = 0 then
    raise exception 'A resolution is required to resolve or close an incident' using errcode = '23514';
  end if;

  if new.status = 'resolved' and (tg_op = 'INSERT' or old.status is distinct from 'resolved') then
    new.resolved_at := now();
  elsif new.status in ('open', 'investigating') then
    new.resolved_at := null;
  end if;
  return new;
end;
$$;
drop trigger if exists incidents_guard on public.incidents;
create trigger incidents_guard before insert or update on public.incidents
  for each row execute function public.incidents_guard();

create table if not exists public.incident_attachments (
  id uuid primary key default gen_random_uuid(),
  tenant_id uuid not null default public.current_tenant_id() references public.tenants (id),
  incident_id uuid not null,
  file_name text not null,
  storage_path text not null,
  mime_type text,
  size_bytes bigint check (size_bytes is null or size_bytes >= 0),
  created_by uuid default auth.uid(),
  created_at timestamptz not null default now(),
  unique (id, tenant_id),
  foreign key (incident_id, tenant_id) references public.incidents (id, tenant_id)
);
create index if not exists incident_attachments_incident_idx on public.incident_attachments (tenant_id, incident_id);

-- ---------------------------------------------------------- security_alerts
create table if not exists public.security_alerts (
  id uuid primary key default gen_random_uuid(),
  tenant_id uuid not null references public.tenants (id),
  alert_type text not null
    check (alert_type in ('missed_checkpoint', 'delayed_patrol', 'incomplete_patrol', 'unauthorized_scan', 'suspicious_scan', 'incident_reported')),
  severity text not null default 'medium' check (severity in ('low', 'medium', 'high', 'critical')),
  site_id uuid,
  tour_id uuid,
  session_id uuid,
  checkpoint_id uuid,
  officer_id uuid,
  incident_id uuid,
  message text not null,
  status text not null default 'open' check (status in ('open', 'acknowledged', 'resolved')),
  dedupe_key text not null,
  acknowledged_by uuid,
  acknowledged_at timestamptz,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  unique (id, tenant_id),
  unique (tenant_id, dedupe_key)
);
create index if not exists security_alerts_tenant_status_idx on public.security_alerts (tenant_id, status, created_at desc);

create or replace function public.security_alerts_track_ack()
returns trigger
language plpgsql
as $$
begin
  if new.status <> 'open' and old.status = 'open' then
    new.acknowledged_by := auth.uid();
    new.acknowledged_at := now();
  end if;
  return new;
end;
$$;
drop trigger if exists security_alerts_track_ack on public.security_alerts;
create trigger security_alerts_track_ack before update on public.security_alerts
  for each row execute function public.security_alerts_track_ack();

create or replace function public.operations_raise_alert(
  p_tenant uuid, p_type text, p_severity text, p_message text, p_dedupe text,
  p_site uuid default null, p_tour uuid default null, p_session uuid default null,
  p_checkpoint uuid default null, p_officer uuid default null, p_incident uuid default null
) returns void
language sql
security definer
set search_path = public
as $$
  insert into public.security_alerts
    (tenant_id, alert_type, severity, message, dedupe_key, site_id, tour_id, session_id, checkpoint_id, officer_id, incident_id)
  values (p_tenant, p_type, p_severity, p_message, p_dedupe, p_site, p_tour, p_session, p_checkpoint, p_officer, p_incident)
  on conflict (tenant_id, dedupe_key) do nothing
$$;
revoke all on function public.operations_raise_alert(uuid, text, text, text, text, uuid, uuid, uuid, uuid, uuid, uuid) from public, anon, authenticated;

create or replace function public.incidents_raise_alert()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
begin
  perform public.operations_raise_alert(
    new.tenant_id, 'incident_reported',
    case new.severity when 'critical' then 'critical' when 'high' then 'high' when 'medium' then 'medium' else 'low' end,
    'Incident reported: ' || new.title, 'incident:' || new.id,
    new.site_id, null, new.session_id, new.checkpoint_id, new.reported_by_officer_id, new.id);
  return new;
end;
$$;
drop trigger if exists incidents_raise_alert on public.incidents;
create trigger incidents_raise_alert after insert on public.incidents
  for each row execute function public.incidents_raise_alert();

-- ==================================================================
-- Patrol functions (SECURITY DEFINER; callers are identified by auth.uid())
-- ==================================================================

create or replace function public.start_patrol_session(
  p_tour_id uuid,
  p_device_started_at timestamptz default null,
  p_latitude double precision default null,
  p_longitude double precision default null
) returns uuid
language plpgsql
security definer
set search_path = public
as $$
declare
  v_tenant uuid := public.current_tenant_id();
  v_officer uuid := public.operations_current_officer_id();
  v_tour public.guard_tours%rowtype;
  v_route public.patrol_routes%rowtype;
  v_snapshot jsonb;
  v_id uuid;
begin
  if v_officer is null then
    raise exception 'Only active security officers can start a patrol' using errcode = '42501';
  end if;
  select * into v_tour from public.guard_tours where id = p_tour_id and tenant_id = v_tenant for update;
  if not found then
    raise exception 'Tour not found' using errcode = '02000';
  end if;
  if v_tour.officer_id <> v_officer then
    raise exception 'This tour is assigned to another officer' using errcode = '42501';
  end if;
  if v_tour.status <> 'scheduled' then
    raise exception 'Tour is %, it cannot be started', v_tour.status using errcode = '22023';
  end if;
  if now() < v_tour.scheduled_start - interval '15 minutes'
     or now() > v_tour.scheduled_end + make_interval(mins => v_tour.grace_minutes) then
    raise exception 'Tour can only be started within its scheduled window' using errcode = '22023';
  end if;
  select * into v_route from public.patrol_routes where id = v_tour.route_id and deleted_at is null and status = 'active';
  if not found then
    raise exception 'Route is not active' using errcode = '22023';
  end if;
  select jsonb_agg(jsonb_build_object('checkpoint_id', c.id, 'sequence', rc.sequence, 'name', c.name) order by rc.sequence)
    into v_snapshot
  from public.route_checkpoints rc
  join public.checkpoints c on c.id = rc.checkpoint_id and c.tenant_id = rc.tenant_id
  where rc.route_id = v_route.id and rc.tenant_id = v_tenant and c.deleted_at is null and c.status = 'active';
  if v_snapshot is null then
    raise exception 'Route has no active checkpoints' using errcode = '22023';
  end if;

  insert into public.patrol_sessions
    (tenant_id, tour_id, officer_id, device_started_at, started_latitude, started_longitude, route_snapshot,
     enforce_sequence, gps_policy, gps_radius_m, expected_checkpoints)
  values
    (v_tenant, v_tour.id, v_officer, p_device_started_at, p_latitude, p_longitude, v_snapshot,
     v_route.enforce_sequence, v_route.gps_policy, v_route.gps_radius_m, jsonb_array_length(v_snapshot))
  returning id into v_id;
  update public.guard_tours set status = 'in_progress' where id = v_tour.id;
  return v_id;
end;
$$;

create or replace function public.record_checkpoint_scan(
  p_session_id uuid,
  p_token text,
  p_scanned_at timestamptz,
  p_latitude double precision default null,
  p_longitude double precision default null,
  p_accuracy_m double precision default null,
  p_device_info jsonb default null,
  p_client_scan_id text default null,
  p_is_offline boolean default false
) returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_tenant uuid := public.current_tenant_id();
  v_officer uuid := public.operations_current_officer_id();
  s public.patrol_sessions%rowtype;
  v_qr public.qr_codes%rowtype;
  v_cp public.checkpoints%rowtype;
  v_existing public.checkpoint_scans%rowtype;
  v_site uuid;
  v_flags text[] := '{}';
  v_reason text;
  v_gps text := 'skipped';
  v_dist double precision;
  v_seq int;
  v_next int;
  v_scan_id uuid;
  v_scanned int;
  v_in_route boolean;
begin
  if v_officer is null then
    raise exception 'Only active security officers can scan checkpoints' using errcode = '42501';
  end if;
  select * into s from public.patrol_sessions where id = p_session_id and tenant_id = v_tenant for update;
  if not found then
    raise exception 'Patrol session not found' using errcode = '02000';
  end if;
  select site_id into v_site from public.guard_tours where id = s.tour_id;

  -- Idempotent replay (offline sync retries).
  if p_client_scan_id is not null then
    select * into v_existing from public.checkpoint_scans where session_id = s.id and client_scan_id = p_client_scan_id;
    if found then
      return jsonb_build_object('ok', v_existing.result = 'accepted', 'scan_id', v_existing.id, 'reason', v_existing.reject_reason,
        'flags', to_jsonb(v_existing.flags), 'replayed', true, 'scanned', s.scanned_checkpoints, 'expected', s.expected_checkpoints);
    end if;
  end if;

  if p_scanned_at > now() + interval '5 minutes' then v_flags := array_append(v_flags, 'clock_skew'); end if;
  if p_scanned_at < s.started_at - interval '5 minutes' then v_flags := array_append(v_flags, 'before_session_start'); end if;
  if p_is_offline and now() - p_scanned_at > interval '12 hours' then v_flags := array_append(v_flags, 'delayed_sync'); end if;

  select * into v_qr from public.qr_codes where token = p_token and tenant_id = v_tenant;

  if s.officer_id <> v_officer then
    v_reason := 'not_your_patrol';
  elsif s.status <> 'in_progress' then
    v_reason := 'session_not_active';
  elsif not found then
    v_reason := 'invalid_qr';
  elsif v_qr.status <> 'active' then
    v_reason := 'qr_revoked';
  else
    select * into v_cp from public.checkpoints where id = v_qr.checkpoint_id and tenant_id = v_tenant;
    select exists (select 1 from jsonb_array_elements(s.route_snapshot) e where (e ->> 'checkpoint_id')::uuid = v_cp.id),
           (select (e ->> 'sequence')::int from jsonb_array_elements(s.route_snapshot) e where (e ->> 'checkpoint_id')::uuid = v_cp.id)
      into v_in_route, v_seq;
    if v_cp.deleted_at is not null or v_cp.status <> 'active' then
      v_reason := 'checkpoint_inactive';
    elsif v_cp.site_id <> v_site or not v_in_route then
      v_reason := 'wrong_route';
    elsif exists (select 1 from public.checkpoint_scans x where x.session_id = s.id and x.checkpoint_id = v_cp.id and x.result = 'accepted') then
      v_reason := 'duplicate';
    end if;
  end if;

  if v_reason is null and s.enforce_sequence then
    select min((e ->> 'sequence')::int) into v_next
    from jsonb_array_elements(s.route_snapshot) e
    where not exists (select 1 from public.checkpoint_scans x
                      where x.session_id = s.id and x.result = 'accepted' and x.checkpoint_id = (e ->> 'checkpoint_id')::uuid);
    if v_seq <> v_next then v_reason := 'out_of_sequence'; end if;
  end if;

  if v_reason is null and s.gps_policy <> 'off' then
    if p_latitude is null or p_longitude is null then
      v_gps := 'unavailable';
      if s.gps_policy = 'enforce' then v_reason := 'gps_unavailable'; else v_flags := array_append(v_flags, 'gps_unavailable'); end if;
    elsif v_cp.latitude is null then
      v_gps := 'no_reference';
    else
      v_dist := public.operations_distance_m(p_latitude, p_longitude, v_cp.latitude::double precision, v_cp.longitude::double precision);
      if v_dist > s.gps_radius_m then
        v_gps := 'outside_radius';
        if s.gps_policy = 'enforce' then v_reason := 'outside_radius'; else v_flags := array_append(v_flags, 'gps_outside_radius'); end if;
      else
        v_gps := 'ok';
        if p_accuracy_m is not null and p_accuracy_m > s.gps_radius_m then v_flags := array_append(v_flags, 'poor_gps_accuracy'); end if;
      end if;
    end if;
  end if;

  insert into public.checkpoint_scans
    (tenant_id, session_id, checkpoint_id, qr_code_id, result, reject_reason, flags, scanned_at_device,
     latitude, longitude, accuracy_m, distance_m, gps_status, is_offline, device_info, client_scan_id)
  values
    (v_tenant, s.id, v_cp.id, v_qr.id, case when v_reason is null then 'accepted' else 'rejected' end, v_reason, v_flags,
     p_scanned_at, p_latitude, p_longitude, p_accuracy_m, v_dist, v_gps, coalesce(p_is_offline, false), p_device_info, p_client_scan_id)
  returning id into v_scan_id;

  if v_reason in ('invalid_qr', 'qr_revoked', 'wrong_route', 'not_your_patrol', 'checkpoint_inactive') then
    perform public.operations_raise_alert(v_tenant, 'unauthorized_scan', 'high',
      'Rejected scan (' || v_reason || ')', 'unauth:' || v_scan_id, v_site, s.tour_id, s.id, v_cp.id, v_officer);
  elsif v_reason is null and coalesce(array_length(v_flags, 1), 0) > 0
        and v_flags && array['clock_skew', 'before_session_start', 'delayed_sync', 'gps_outside_radius'] then
    perform public.operations_raise_alert(v_tenant, 'suspicious_scan', 'medium',
      'Suspicious scan flagged: ' || array_to_string(v_flags, ', '), 'susp:' || v_scan_id, v_site, s.tour_id, s.id, v_cp.id, v_officer);
  end if;

  if v_reason is null then
    select count(*) into v_scanned from public.checkpoint_scans where session_id = s.id and result = 'accepted';
    update public.patrol_sessions set scanned_checkpoints = v_scanned where id = s.id;
  else
    v_scanned := s.scanned_checkpoints;
  end if;

  return jsonb_build_object('ok', v_reason is null, 'scan_id', v_scan_id, 'reason', v_reason, 'flags', to_jsonb(v_flags),
    'gps_status', v_gps, 'distance_m', v_dist, 'checkpoint', v_cp.name,
    'scanned', v_scanned, 'expected', s.expected_checkpoints, 'replayed', false);
end;
$$;

create or replace function public.sync_offline_scans(p_scans jsonb)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_item jsonb;
  v_results jsonb := '[]'::jsonb;
  v_res jsonb;
begin
  for v_item in select * from jsonb_array_elements(p_scans) order by (value ->> 'scanned_at')::timestamptz loop
    begin
      v_res := public.record_checkpoint_scan(
        (v_item ->> 'session_id')::uuid, v_item ->> 'token', (v_item ->> 'scanned_at')::timestamptz,
        (v_item ->> 'latitude')::double precision, (v_item ->> 'longitude')::double precision,
        (v_item ->> 'accuracy_m')::double precision, v_item -> 'device_info', v_item ->> 'client_scan_id', true);
    exception when others then
      v_res := jsonb_build_object('ok', false, 'reason', 'error', 'message', sqlerrm);
    end;
    v_results := v_results || jsonb_build_array(v_res || jsonb_build_object('client_scan_id', v_item ->> 'client_scan_id'));
  end loop;
  return v_results;
end;
$$;

create or replace function public.operations_close_session(p_session_id uuid, p_final_status text)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  s public.patrol_sessions%rowtype;
  t public.guard_tours%rowtype;
  v_missed jsonb;
  v_count int;
begin
  select * into s from public.patrol_sessions where id = p_session_id for update;
  select * into t from public.guard_tours where id = s.tour_id;
  select coalesce(jsonb_agg(e ->> 'name' order by (e ->> 'sequence')::int), '[]'::jsonb) into v_missed
  from jsonb_array_elements(s.route_snapshot) e
  where not exists (select 1 from public.checkpoint_scans x
                    where x.session_id = s.id and x.result = 'accepted' and x.checkpoint_id = (e ->> 'checkpoint_id')::uuid);
  v_count := jsonb_array_length(v_missed);

  update public.patrol_sessions
     set status = case when v_count = 0 then 'completed' else 'incomplete' end, completed_at = now()
   where id = s.id;
  update public.guard_tours set status = case when v_count = 0 then 'completed' else 'incomplete' end where id = t.id;

  if v_count > 0 then
    insert into public.security_alerts (tenant_id, alert_type, severity, message, dedupe_key, site_id, tour_id, session_id, checkpoint_id, officer_id)
    select s.tenant_id, 'missed_checkpoint', 'high', 'Missed checkpoint: ' || (e ->> 'name'),
           'missed:' || s.id || ':' || (e ->> 'checkpoint_id'), t.site_id, t.id, s.id, (e ->> 'checkpoint_id')::uuid, s.officer_id
    from jsonb_array_elements(s.route_snapshot) e
    where not exists (select 1 from public.checkpoint_scans x
                      where x.session_id = s.id and x.result = 'accepted' and x.checkpoint_id = (e ->> 'checkpoint_id')::uuid)
    on conflict (tenant_id, dedupe_key) do nothing;
    perform public.operations_raise_alert(s.tenant_id, 'incomplete_patrol', 'high',
      'Patrol ended with ' || v_count || ' missed checkpoint(s)', 'incomplete:' || s.id, t.site_id, t.id, s.id, null, s.officer_id);
  end if;
  if now() > t.scheduled_end + make_interval(mins => t.grace_minutes) then
    perform public.operations_raise_alert(s.tenant_id, 'delayed_patrol', 'medium',
      'Patrol finished after its scheduled end', 'late:' || s.id, t.site_id, t.id, s.id, null, s.officer_id);
  end if;
  return jsonb_build_object('status', case when v_count = 0 then 'completed' else 'incomplete' end,
    'missed', v_missed, 'scanned', s.scanned_checkpoints, 'expected', s.expected_checkpoints);
end;
$$;
revoke all on function public.operations_close_session(uuid, text) from public, anon, authenticated;

create or replace function public.complete_patrol_session(p_session_id uuid)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  s public.patrol_sessions%rowtype;
begin
  select * into s from public.patrol_sessions
   where id = p_session_id and tenant_id = public.current_tenant_id() for update;
  if not found then
    raise exception 'Patrol session not found' using errcode = '02000';
  end if;
  if s.officer_id is distinct from public.operations_current_officer_id() then
    raise exception 'This patrol belongs to another officer' using errcode = '42501';
  end if;
  if s.status <> 'in_progress' then
    raise exception 'Patrol is already %', s.status using errcode = '22023';
  end if;
  return public.operations_close_session(s.id, 'auto');
end;
$$;

-- Marks tours that never started or ran out of time, raising alerts. p_tenant null = all tenants (cron).
create or replace function public.operations_evaluate_patrols(p_tenant uuid default null)
returns integer
language plpgsql
security definer
set search_path = public
as $$
declare
  r record;
  v_n integer := 0;
begin
  for r in
    select t.* from public.guard_tours t
    where t.status = 'scheduled' and (p_tenant is null or t.tenant_id = p_tenant)
      and t.scheduled_end + make_interval(mins => t.grace_minutes) < now()
  loop
    update public.guard_tours set status = 'missed' where id = r.id;
    perform public.operations_raise_alert(r.tenant_id, 'incomplete_patrol', 'high', 'Tour was never started',
      'nostart:' || r.id, r.site_id, r.id, null, null, r.officer_id);
    v_n := v_n + 1;
  end loop;

  for r in
    select t.id as tour_id, t.tenant_id, t.site_id, t.officer_id, t.scheduled_start, t.grace_minutes, t.status
    from public.guard_tours t
    where t.status = 'scheduled' and (p_tenant is null or t.tenant_id = p_tenant)
      and t.scheduled_start + make_interval(mins => t.grace_minutes) < now()
  loop
    perform public.operations_raise_alert(r.tenant_id, 'delayed_patrol', 'medium', 'Tour not started on time',
      'late-start:' || r.tour_id, r.site_id, r.tour_id, null, null, r.officer_id);
  end loop;

  for r in
    select s.id as session_id, t.scheduled_end, t.grace_minutes, t.tenant_id, t.site_id, t.id as tour_id, s.officer_id
    from public.patrol_sessions s join public.guard_tours t on t.id = s.tour_id
    where s.status = 'in_progress' and (p_tenant is null or s.tenant_id = p_tenant)
      and t.scheduled_end < now()
  loop
    if r.scheduled_end + make_interval(mins => r.grace_minutes) < now() then
      perform public.operations_close_session(r.session_id, 'auto');
      v_n := v_n + 1;
    else
      perform public.operations_raise_alert(r.tenant_id, 'delayed_patrol', 'medium', 'Patrol is running past its scheduled end',
        'late:' || r.session_id, r.site_id, r.tour_id, r.session_id, null, r.officer_id);
    end if;
  end loop;
  return v_n;
end;
$$;
revoke all on function public.operations_evaluate_patrols(uuid) from public, anon, authenticated;

-- Tenant-scoped entry point for the monitoring screen.
create or replace function public.evaluate_my_tenant_patrols()
returns integer
language sql
security definer
set search_path = public
as $$
  select public.operations_evaluate_patrols(public.current_tenant_id())
  where public.current_tenant_id() is not null
$$;
revoke all on function public.evaluate_my_tenant_patrols() from public, anon;

grant execute on function public.start_patrol_session(uuid, timestamptz, double precision, double precision) to authenticated;
grant execute on function public.record_checkpoint_scan(uuid, text, timestamptz, double precision, double precision, double precision, jsonb, text, boolean) to authenticated;
grant execute on function public.sync_offline_scans(jsonb) to authenticated;
grant execute on function public.complete_patrol_session(uuid) to authenticated;
grant execute on function public.evaluate_my_tenant_patrols() to authenticated;

-- Background evaluation every 5 minutes, when pg_cron is available.
do $$
begin
  create extension if not exists pg_cron;
  perform cron.unschedule(jobid) from cron.job where jobname = 'operations-evaluate-patrols';
  perform cron.schedule('operations-evaluate-patrols', '*/5 * * * *', 'select public.operations_evaluate_patrols(null)');
exception when others then
  raise notice 'pg_cron not scheduled: %', sqlerrm;
end $$;

-- ------------------------------------------- RLS, updated_at and audit triggers
do $$
declare
  t text;
begin
  -- Full read/write tables
  foreach t in array array['patrol_routes', 'checkpoints', 'route_checkpoints', 'guard_tours', 'incidents', 'incident_attachments'] loop
    execute format('alter table public.%I enable row level security', t);
    execute format('drop policy if exists %I on public.%I', t || '_select', t);
    execute format('create policy %I on public.%I for select to authenticated using (tenant_id = public.current_tenant_id())', t || '_select', t);
    execute format('drop policy if exists %I on public.%I', t || '_insert', t);
    execute format('create policy %I on public.%I for insert to authenticated with check (tenant_id = public.current_tenant_id() and public.operations_can_manage())', t || '_insert', t);
    execute format('drop policy if exists %I on public.%I', t || '_update', t);
    execute format('create policy %I on public.%I for update to authenticated using (tenant_id = public.current_tenant_id() and public.operations_can_manage()) with check (tenant_id = public.current_tenant_id())', t || '_update', t);
  end loop;
  -- Configuration/evidence rows that may be removed outright
  foreach t in array array['route_checkpoints', 'incident_attachments'] loop
    execute format('drop policy if exists %I on public.%I', t || '_delete', t);
    execute format('create policy %I on public.%I for delete to authenticated using (tenant_id = public.current_tenant_id() and public.operations_can_manage())', t || '_delete', t);
  end loop;

  -- QR tokens are only readable by managers, so a token is never exposed to ordinary members.
  alter table public.qr_codes enable row level security;
  drop policy if exists qr_codes_select on public.qr_codes;
  create policy qr_codes_select on public.qr_codes for select to authenticated
    using (tenant_id = public.current_tenant_id() and public.operations_can_manage());
  drop policy if exists qr_codes_insert on public.qr_codes;
  create policy qr_codes_insert on public.qr_codes for insert to authenticated
    with check (tenant_id = public.current_tenant_id() and public.operations_can_manage());
  drop policy if exists qr_codes_update on public.qr_codes;
  create policy qr_codes_update on public.qr_codes for update to authenticated
    using (tenant_id = public.current_tenant_id() and public.operations_can_manage())
    with check (tenant_id = public.current_tenant_id());

  -- Read-only for clients; written only by the patrol functions above.
  foreach t in array array['patrol_sessions', 'checkpoint_scans'] loop
    execute format('alter table public.%I enable row level security', t);
    execute format('drop policy if exists %I on public.%I', t || '_select', t);
    execute format('create policy %I on public.%I for select to authenticated using (tenant_id = public.current_tenant_id())', t || '_select', t);
  end loop;

  -- Alerts: readable by the tenant; managers can acknowledge/resolve.
  alter table public.security_alerts enable row level security;
  drop policy if exists security_alerts_select on public.security_alerts;
  create policy security_alerts_select on public.security_alerts for select to authenticated
    using (tenant_id = public.current_tenant_id());
  drop policy if exists security_alerts_update on public.security_alerts;
  create policy security_alerts_update on public.security_alerts for update to authenticated
    using (tenant_id = public.current_tenant_id() and public.operations_can_manage())
    with check (tenant_id = public.current_tenant_id());

  foreach t in array array['patrol_routes', 'checkpoints', 'guard_tours', 'patrol_sessions', 'incidents', 'security_alerts'] loop
    execute format('drop trigger if exists %I on public.%I', t || '_set_updated_at', t);
    execute format('create trigger %I before update on public.%I for each row execute function public.set_updated_at()', t || '_set_updated_at', t);
  end loop;

  foreach t in array array['patrol_routes', 'checkpoints', 'route_checkpoints', 'qr_codes', 'guard_tours', 'incidents', 'incident_attachments'] loop
    execute format('drop trigger if exists %I on public.%I', t || '_audit', t);
    execute format('create trigger %I after insert or update or delete on public.%I for each row execute function public.operations_audit_trigger()', t || '_audit', t);
  end loop;
end $$;

-- Updates to sessions/scans/alerts by authenticated users are impossible except alerts (policy above).
revoke insert, update, delete on public.patrol_sessions, public.checkpoint_scans from authenticated, anon;

-- ------------------------------------------------ storage: incident-attachments
insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('incident-attachments', 'incident-attachments', false, 10485760,
        array['image/jpeg', 'image/png', 'image/webp', 'image/gif', 'application/pdf'])
on conflict (id) do nothing;

drop policy if exists incident_attachments_storage_select on storage.objects;
create policy incident_attachments_storage_select on storage.objects for select to authenticated
  using (bucket_id = 'incident-attachments' and (storage.foldername(name))[1] = public.current_tenant_id()::text);
drop policy if exists incident_attachments_storage_insert on storage.objects;
create policy incident_attachments_storage_insert on storage.objects for insert to authenticated
  with check (bucket_id = 'incident-attachments' and (storage.foldername(name))[1] = public.current_tenant_id()::text and public.operations_can_manage());
drop policy if exists incident_attachments_storage_delete on storage.objects;
create policy incident_attachments_storage_delete on storage.objects for delete to authenticated
  using (bucket_id = 'incident-attachments' and (storage.foldername(name))[1] = public.current_tenant_id()::text and public.operations_can_manage());
