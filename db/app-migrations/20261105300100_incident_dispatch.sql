-- Incident intake and dispatch (extends the incidents module):
-- 1. Reports taken by call, email or text: channel, reference number (FIR /
--    police report), extra notes and an incident number (INC-2026-000123).
--    The site becomes optional, since callers report any address.
-- 2. Caller details in their own table, readable only with incidents.dispatch
--    or incidents.manage (personal data about members of the public).
-- 3. Dispatches: an officer is assigned, notified in-app, and logs
--    acknowledgement, en route, arrival, actions taken and a report.
--    Changes go through the functions below so the workflow and timeline
--    can't be skipped.
-- 4. A timeline of everything that happened, in order (append-only). The app
--    only soft-deletes incidents; a hard delete (scripts) takes these rows too.
-- 5. Officer suggestions (on duty, then nearest by last patrol scan) and
--    dispatch analytics (response times, officer performance).

-- ---------------------------------------------------------------------------
-- Permission and role
-- ---------------------------------------------------------------------------

insert into public.permissions (key, module, description, risk) values
  ('incidents.dispatch', 'incidents', 'Log call, email and text reports, see caller details and dispatch officers', 'high')
on conflict (key) do update set module = excluded.module, description = excluded.description, risk = excluded.risk;

insert into public.roles (tenant_id, key, name, description, is_external) values
  (null, 'dispatch_agent', 'Dispatch Agent', 'Logs reports from calls, email and texts and dispatches officers', false)
on conflict (key) where tenant_id is null do update
  set name = excluded.name, description = excluded.description, is_external = excluded.is_external;

insert into public.role_permissions (role_id, permission)
select r.id, g.permission
from (values
  ('dispatch_agent', 'incidents.view'), ('dispatch_agent', 'incidents.report'),
  ('dispatch_agent', 'incidents.dispatch'), ('dispatch_agent', 'sites.view'),
  ('dispatch_agent', 'clients.view'), ('dispatch_agent', 'security.view')
) as g (role_key, permission)
join public.roles r on r.key = g.role_key and r.tenant_id is null
on conflict do nothing;

create or replace function public.can_dispatch()
returns boolean
language sql
stable
security definer
set search_path = public
as $$
  select public.has_permission('incidents.dispatch') or public.has_permission('incidents.manage')
$$;
revoke all on function public.can_dispatch() from public, anon;
grant execute on function public.can_dispatch() to authenticated;

-- ---------------------------------------------------------------------------
-- 1. Incident intake fields and number
-- ---------------------------------------------------------------------------

alter table public.incidents alter column site_id drop not null;
alter table public.incidents add column if not exists report_channel text not null default 'field';
alter table public.incidents drop constraint if exists incidents_report_channel_check;
alter table public.incidents add constraint incidents_report_channel_check
  check (report_channel in ('field', 'call', 'email', 'text'));
alter table public.incidents add column if not exists external_reference text;
alter table public.incidents add column if not exists additional_notes text;
alter table public.incidents add column if not exists incident_number text;

create table if not exists public.incident_counters (
  tenant_id uuid not null references public.tenants (id) on delete cascade,
  year integer not null,
  last_value integer not null default 0,
  primary key (tenant_id, year)
);
alter table public.incident_counters enable row level security;
revoke all on public.incident_counters from anon, authenticated;

create or replace function public.next_incident_number(p_tenant uuid, p_at timestamptz)
returns text
language plpgsql
security definer
set search_path = public
as $$
declare
  v_year integer := extract(year from coalesce(p_at, now()))::integer;
  v_value integer;
begin
  insert into public.incident_counters as c (tenant_id, year, last_value)
  values (p_tenant, v_year, 1)
  on conflict (tenant_id, year) do update set last_value = c.last_value + 1
  returning last_value into v_value;
  return format('INC-%s-%s', v_year, lpad(v_value::text, 6, '0'));
end;
$$;
revoke all on function public.next_incident_number(uuid, timestamptz) from public, anon, authenticated;

-- Existing incidents get numbers in the order they were created.
do $$
declare
  r record;
begin
  for r in select id, tenant_id, created_at from public.incidents where incident_number is null order by created_at, id loop
    update public.incidents set incident_number = public.next_incident_number(r.tenant_id, r.created_at) where id = r.id;
  end loop;
end $$;

create unique index if not exists incidents_number_uidx on public.incidents (tenant_id, incident_number);

create or replace function public.incidents_number()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
begin
  if tg_op = 'INSERT' then
    new.incident_number := public.next_incident_number(new.tenant_id, new.created_at);
  else
    new.incident_number := old.incident_number;
  end if;
  return new;
end;
$$;
drop trigger if exists incidents_number on public.incidents;
create trigger incidents_number before insert or update on public.incidents
  for each row execute function public.incidents_number();

-- ---------------------------------------------------------------------------
-- 2. Caller / reporter details
-- ---------------------------------------------------------------------------

create table if not exists public.incident_reporters (
  id uuid primary key default gen_random_uuid(),
  tenant_id uuid not null default public.current_tenant_id() references public.tenants (id),
  incident_id uuid not null,
  reporter_name text,
  contact_phone text,
  email text,
  share_phone_with_officer boolean not null default false,
  created_by uuid default auth.uid(),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  unique (incident_id),
  foreign key (incident_id, tenant_id) references public.incidents (id, tenant_id) on delete cascade
);

alter table public.incident_reporters enable row level security;
drop policy if exists incident_reporters_select on public.incident_reporters;
create policy incident_reporters_select on public.incident_reporters for select to authenticated
  using (tenant_id = public.current_tenant_id() and (select public.can_dispatch()));
drop policy if exists incident_reporters_update on public.incident_reporters;
create policy incident_reporters_update on public.incident_reporters for update to authenticated
  using (tenant_id = public.current_tenant_id() and (select public.can_dispatch()))
  with check (tenant_id = public.current_tenant_id());
revoke all on public.incident_reporters from anon;
grant select, update (reporter_name, contact_phone, email, share_phone_with_officer, updated_at)
  on public.incident_reporters to authenticated;

-- ---------------------------------------------------------------------------
-- 3. Dispatches
-- ---------------------------------------------------------------------------

create table if not exists public.incident_dispatches (
  id uuid primary key default gen_random_uuid(),
  tenant_id uuid not null references public.tenants (id),
  incident_id uuid not null,
  officer_id uuid not null,
  status text not null default 'assigned'
    check (status in ('assigned', 'acknowledged', 'en_route', 'on_scene', 'completed', 'cancelled')),
  instructions text,
  -- Copied from the caller details only when the agent chose to share it.
  callback_phone text,
  distance_m double precision,
  assigned_by uuid default auth.uid(),
  assigned_at timestamptz not null default now(),
  acknowledged_at timestamptz,
  en_route_at timestamptz,
  arrived_at timestamptz,
  arrival_latitude double precision,
  arrival_longitude double precision,
  completed_at timestamptz,
  cancelled_at timestamptz,
  cancel_reason text,
  actions_taken text,
  report text,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  unique (id, tenant_id),
  foreign key (incident_id, tenant_id) references public.incidents (id, tenant_id) on delete cascade,
  foreign key (officer_id, tenant_id) references public.security_officers (id, tenant_id)
);
create index if not exists incident_dispatches_incident_idx on public.incident_dispatches (tenant_id, incident_id, assigned_at);
create index if not exists incident_dispatches_officer_idx on public.incident_dispatches (tenant_id, officer_id, status);
create unique index if not exists incident_dispatches_active_uidx
  on public.incident_dispatches (incident_id, officer_id) where status not in ('completed', 'cancelled');

alter table public.incident_dispatches enable row level security;
drop policy if exists incident_dispatches_select on public.incident_dispatches;
create policy incident_dispatches_select on public.incident_dispatches for select to authenticated
  using (
    tenant_id = public.current_tenant_id()
    and ((select public.can_dispatch()) or officer_id = (select public.operations_current_officer_id()))
  );
revoke all on public.incident_dispatches from anon, authenticated;
grant select on public.incident_dispatches to authenticated;

-- ---------------------------------------------------------------------------
-- 4. Timeline (never holds caller details: everyone who can see the incident sees it)
-- ---------------------------------------------------------------------------

create table if not exists public.incident_events (
  id bigint generated always as identity primary key,
  tenant_id uuid not null references public.tenants (id),
  incident_id uuid not null,
  dispatch_id uuid,
  event_type text not null,
  message text not null,
  actor_id uuid default auth.uid(),
  created_at timestamptz not null default now(),
  foreign key (incident_id, tenant_id) references public.incidents (id, tenant_id) on delete cascade
);
create index if not exists incident_events_incident_idx on public.incident_events (tenant_id, incident_id, created_at);

alter table public.incident_events enable row level security;
drop policy if exists incident_events_select on public.incident_events;
create policy incident_events_select on public.incident_events for select to authenticated
  using (tenant_id = public.current_tenant_id() and (select public.has_internal_access()));
revoke all on public.incident_events from anon, authenticated;
grant select on public.incident_events to authenticated;

create or replace function public.incident_status_label(p_status text)
returns text
language sql
immutable
as $$
  select case p_status when 'open' then 'Pending' when 'investigating' then 'In progress'
    when 'resolved' then 'Completed' when 'closed' then 'Closed' else p_status end
$$;

create or replace function public.log_incident_event(
  p_tenant uuid, p_incident uuid, p_type text, p_message text, p_dispatch uuid default null
) returns void
language sql
security definer
set search_path = public
as $$
  insert into public.incident_events (tenant_id, incident_id, dispatch_id, event_type, message)
  values (p_tenant, p_incident, p_dispatch, p_type, p_message)
$$;
revoke all on function public.log_incident_event(uuid, uuid, text, text, uuid) from public, anon, authenticated;

create or replace function public.incidents_timeline()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
begin
  if tg_op = 'INSERT' then
    perform public.log_incident_event(new.tenant_id, new.id, 'reported',
      case new.report_channel
        when 'call' then 'Reported by phone call'
        when 'email' then 'Reported by email'
        when 'text' then 'Reported by text message'
        else 'Reported from the field' end);
    return new;
  end if;
  if new.status is distinct from old.status then
    perform public.log_incident_event(new.tenant_id, new.id, 'status_changed',
      format('Status: %s → %s', public.incident_status_label(old.status), public.incident_status_label(new.status)));
  end if;
  if new.severity is distinct from old.severity then
    perform public.log_incident_event(new.tenant_id, new.id, 'updated',
      format('Urgency: %s → %s', initcap(old.severity), initcap(new.severity)));
  end if;
  if new.deleted_at is not null and old.deleted_at is null then
    perform public.log_incident_event(new.tenant_id, new.id, 'deleted', 'Incident deleted');
  end if;
  return new;
end;
$$;
drop trigger if exists incidents_timeline on public.incidents;
create trigger incidents_timeline after insert or update on public.incidents
  for each row execute function public.incidents_timeline();

-- ---------------------------------------------------------------------------
-- Functions used by the app
-- ---------------------------------------------------------------------------

-- Logs a report taken by call, email or text, with the caller's details.
create or replace function public.log_incident_report(p_incident jsonb, p_reporter jsonb default '{}')
returns uuid
language plpgsql
security definer
set search_path = public
as $$
declare
  v_tenant uuid := public.current_tenant_id();
  v_id uuid;
  v_channel text := p_incident ->> 'report_channel';
  v_type text := coalesce(nullif(p_incident ->> 'incident_type', ''), 'other');
  v_location text := nullif(btrim(p_incident ->> 'location_text'), '');
  v_title text := nullif(btrim(p_incident ->> 'title'), '');
begin
  if not public.can_dispatch() then
    raise exception 'Permission "incidents.dispatch" is required to log reports' using errcode = '42501';
  end if;
  if v_channel not in ('call', 'email', 'text') then
    raise exception 'Choose how the report came in (call, email or text)' using errcode = '22023';
  end if;
  if v_title is null then
    v_title := initcap(replace(v_type, '_', ' ')) || coalesce(' at ' || v_location, '');
  end if;

  insert into public.incidents (
    tenant_id, site_id, report_channel, incident_type, title, description, severity, occurred_at,
    location_text, latitude, longitude, external_reference, additional_notes, reported_by_officer_id
  ) values (
    v_tenant,
    nullif(p_incident ->> 'site_id', '')::uuid,
    v_channel,
    v_type,
    v_title,
    nullif(btrim(p_incident ->> 'description'), ''),
    coalesce(nullif(p_incident ->> 'severity', ''), 'medium'),
    coalesce(nullif(p_incident ->> 'occurred_at', '')::timestamptz, now()),
    v_location,
    nullif(p_incident ->> 'latitude', '')::numeric,
    nullif(p_incident ->> 'longitude', '')::numeric,
    nullif(btrim(p_incident ->> 'external_reference'), ''),
    nullif(btrim(p_incident ->> 'additional_notes'), ''),
    null
  ) returning id into v_id;

  if coalesce(nullif(btrim(p_reporter ->> 'reporter_name'), ''), nullif(btrim(p_reporter ->> 'contact_phone'), ''),
              nullif(btrim(p_reporter ->> 'email'), '')) is not null then
    insert into public.incident_reporters (tenant_id, incident_id, reporter_name, contact_phone, email, share_phone_with_officer)
    values (v_tenant, v_id,
      nullif(btrim(p_reporter ->> 'reporter_name'), ''),
      nullif(btrim(p_reporter ->> 'contact_phone'), ''),
      nullif(btrim(p_reporter ->> 'email'), ''),
      coalesce((p_reporter ->> 'share_phone_with_officer')::boolean, false));
  end if;
  return v_id;
end;
$$;
revoke all on function public.log_incident_report(jsonb, jsonb) from public, anon;
grant execute on function public.log_incident_report(jsonb, jsonb) to authenticated;

-- Officer's latest known position: last patrol scan or patrol start in the past 12 hours.
create or replace function public.officer_last_location(p_officer uuid)
returns table (latitude double precision, longitude double precision, seen_at timestamptz)
language sql
stable
security definer
set search_path = public
as $$
  select x.latitude, x.longitude, x.seen_at
  from (
    select cs.latitude, cs.longitude, cs.received_at as seen_at
    from public.checkpoint_scans cs
    join public.patrol_sessions ps on ps.id = cs.session_id
    where ps.officer_id = p_officer and cs.latitude is not null and cs.received_at > now() - interval '12 hours'
    union all
    select ps.started_latitude, ps.started_longitude, ps.started_at
    from public.patrol_sessions ps
    where ps.officer_id = p_officer and ps.started_latitude is not null and ps.started_at > now() - interval '12 hours'
  ) x
  order by x.seen_at desc
  limit 1
$$;
revoke all on function public.officer_last_location(uuid) from public, anon, authenticated;

create or replace function public.distance_m(lat1 double precision, lon1 double precision, lat2 double precision, lon2 double precision)
returns double precision
language sql
immutable
as $$
  select case when lat1 is null or lon1 is null or lat2 is null or lon2 is null then null else
    2 * 6371000 * asin(sqrt(
      power(sin(radians(lat2 - lat1) / 2), 2)
      + cos(radians(lat1)) * cos(radians(lat2)) * power(sin(radians(lon2 - lon1) / 2), 2))) end
$$;

-- Where the incident is: its own coordinates, else its site's.
create or replace function public.incident_position(p_incident uuid)
returns table (latitude double precision, longitude double precision)
language sql
stable
security definer
set search_path = public
as $$
  select coalesce(i.latitude, s.latitude)::double precision, coalesce(i.longitude, s.longitude)::double precision
  from public.incidents i
  left join public.sites s on s.id = i.site_id
  where i.id = p_incident
$$;
revoke all on function public.incident_position(uuid) from public, anon, authenticated;

-- Officers to suggest for an incident: on duty first, then nearest.
create or replace function public.dispatch_candidates(p_incident uuid)
returns table (
  officer_id uuid, full_name text, employee_code text, on_duty boolean, checked_in_at timestamptz,
  last_seen_at timestamptz, distance_m double precision, active_dispatches integer, has_login boolean
)
language plpgsql
stable
security definer
set search_path = public
as $$
declare
  v_tenant uuid := public.current_tenant_id();
  v_lat double precision;
  v_lng double precision;
begin
  if not public.can_dispatch() then
    raise exception 'Permission "incidents.dispatch" is required' using errcode = '42501';
  end if;
  if not exists (select 1 from public.incidents where id = p_incident and tenant_id = v_tenant and deleted_at is null) then
    raise exception 'Incident not found' using errcode = '02000';
  end if;
  select p.latitude, p.longitude into v_lat, v_lng from public.incident_position(p_incident) p;

  return query
  select so.id, e.full_name, e.employee_code,
    a.check_in is not null,
    a.check_in,
    loc.seen_at,
    public.distance_m(v_lat, v_lng, loc.latitude, loc.longitude),
    (select count(*)::integer from public.incident_dispatches d
      where d.officer_id = so.id and d.status not in ('completed', 'cancelled')),
    e.user_id is not null
  from public.security_officers so
  join public.employees e on e.id = so.employee_id
  left join lateral (
    select at.check_in from public.attendance at
    where at.employee_id = e.id and at.check_in is not null and at.check_out is null
      and at.check_in > now() - interval '16 hours'
    order by at.check_in desc limit 1
  ) a on true
  left join lateral public.officer_last_location(so.id) loc on true
  where so.tenant_id = v_tenant and so.deleted_at is null and so.status = 'active'
    and e.employment_status not in ('terminated', 'archived')
  order by (a.check_in is not null) desc,
    public.distance_m(v_lat, v_lng, loc.latitude, loc.longitude) asc nulls last,
    e.full_name;
end;
$$;
revoke all on function public.dispatch_candidates(uuid) from public, anon;
grant execute on function public.dispatch_candidates(uuid) to authenticated;

create or replace function public.notify_user(
  p_tenant uuid, p_user uuid, p_type text, p_severity text, p_title text, p_body text, p_link text
) returns void
language sql
security definer
set search_path = public
as $$
  insert into public.notifications (tenant_id, user_id, category, alert_type, severity, title, body, link_path, source)
  select p_tenant, p_user, 'security', p_type,
    case when p_severity in ('low', 'medium', 'high', 'critical') then p_severity else 'medium' end,
    p_title, p_body, p_link, 'security'
  where p_user is not null
$$;
revoke all on function public.notify_user(uuid, uuid, text, text, text, text, text) from public, anon, authenticated;

create or replace function public.officer_name(p_officer uuid)
returns text
language sql
stable
security definer
set search_path = public
as $$
  select e.full_name from public.security_officers so join public.employees e on e.id = so.employee_id where so.id = p_officer
$$;
revoke all on function public.officer_name(uuid) from public, anon, authenticated;

-- Assigns an officer and notifies them in the app.
create or replace function public.dispatch_incident(
  p_incident uuid, p_officer uuid, p_instructions text default null, p_share_phone boolean default false
) returns uuid
language plpgsql
security definer
set search_path = public
as $$
declare
  v_tenant uuid := public.current_tenant_id();
  i public.incidents%rowtype;
  v_user uuid;
  v_phone text;
  v_lat double precision;
  v_lng double precision;
  v_distance double precision;
  v_id uuid;
begin
  if not public.can_dispatch() then
    raise exception 'Permission "incidents.dispatch" is required to dispatch officers' using errcode = '42501';
  end if;
  select * into i from public.incidents where id = p_incident and tenant_id = v_tenant and deleted_at is null;
  if not found then
    raise exception 'Incident not found' using errcode = '02000';
  end if;
  if i.status in ('resolved', 'closed') then
    raise exception 'This incident is already completed; reopen it before dispatching' using errcode = '22023';
  end if;
  select e.user_id into v_user
  from public.security_officers so join public.employees e on e.id = so.employee_id
  where so.id = p_officer and so.tenant_id = v_tenant and so.deleted_at is null and so.status = 'active';
  if not found then
    raise exception 'Officer not found or not active' using errcode = '02000';
  end if;
  if exists (select 1 from public.incident_dispatches where incident_id = p_incident and officer_id = p_officer
             and status not in ('completed', 'cancelled')) then
    raise exception 'This officer is already dispatched to this incident' using errcode = '23505';
  end if;

  if p_share_phone then
    select contact_phone into v_phone from public.incident_reporters where incident_id = p_incident;
  end if;
  select p.latitude, p.longitude into v_lat, v_lng from public.incident_position(p_incident) p;
  select public.distance_m(v_lat, v_lng, l.latitude, l.longitude) into v_distance from public.officer_last_location(p_officer) l;

  insert into public.incident_dispatches (tenant_id, incident_id, officer_id, instructions, callback_phone, distance_m)
  values (v_tenant, p_incident, p_officer, nullif(btrim(p_instructions), ''), v_phone, v_distance)
  returning id into v_id;

  perform public.log_incident_event(v_tenant, p_incident, 'dispatched',
    'Dispatched to ' || coalesce(public.officer_name(p_officer), 'an officer'), v_id);

  if i.status = 'open' then
    update public.incidents set status = 'investigating', updated_at = now() where id = p_incident;
  end if;
  perform public.notify_user(v_tenant, v_user, 'dispatch_assigned', i.severity,
    'New dispatch: ' || i.incident_number,
    i.title || coalesce(' · ' || i.location_text, ''),
    '/workforce/dispatches/' || v_id);
  return v_id;
end;
$$;
revoke all on function public.dispatch_incident(uuid, uuid, text, boolean) from public, anon;
grant execute on function public.dispatch_incident(uuid, uuid, text, boolean) to authenticated;

-- Moves a dispatch along. The assigned officer (or a dispatcher relaying by
-- radio) can: acknowledge, go en route, arrive, then complete with a report.
create or replace function public.update_dispatch(
  p_dispatch uuid, p_status text, p_actions text default null, p_report text default null,
  p_latitude double precision default null, p_longitude double precision default null
) returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  v_tenant uuid := public.current_tenant_id();
  d public.incident_dispatches%rowtype;
  v_number text;
  v_name text;
  v_order constant text[] := array['assigned', 'acknowledged', 'en_route', 'on_scene', 'completed'];
begin
  select * into d from public.incident_dispatches where id = p_dispatch and tenant_id = v_tenant for update;
  if not found then
    raise exception 'Dispatch not found' using errcode = '02000';
  end if;
  if d.officer_id is distinct from public.operations_current_officer_id() and not public.can_dispatch() then
    raise exception 'Only the assigned officer or a dispatcher can update this dispatch' using errcode = '42501';
  end if;
  if d.status in ('completed', 'cancelled') then
    raise exception 'This dispatch is already %', d.status using errcode = '22023';
  end if;
  if p_status is distinct from d.status
     and (array_position(v_order, p_status) is null or array_position(v_order, p_status) < array_position(v_order, d.status)) then
    raise exception 'A dispatch can''t move from % to %', d.status, p_status using errcode = '23514';
  end if;
  if p_status = 'completed' and length(btrim(coalesce(p_report, d.report, ''))) = 0 then
    raise exception 'Write the report before completing the dispatch' using errcode = '23514';
  end if;

  update public.incident_dispatches set
    status = p_status,
    acknowledged_at = case when p_status <> 'assigned' then coalesce(acknowledged_at, now()) else acknowledged_at end,
    en_route_at = case when p_status = 'en_route' then coalesce(en_route_at, now()) else en_route_at end,
    arrived_at = case when p_status in ('on_scene', 'completed') then coalesce(arrived_at, now()) else arrived_at end,
    arrival_latitude = case when p_status = 'on_scene' and arrived_at is null then p_latitude else arrival_latitude end,
    arrival_longitude = case when p_status = 'on_scene' and arrived_at is null then p_longitude else arrival_longitude end,
    completed_at = case when p_status = 'completed' then now() else completed_at end,
    actions_taken = coalesce(nullif(btrim(p_actions), ''), actions_taken),
    report = coalesce(nullif(btrim(p_report), ''), report),
    updated_at = now()
  where id = p_dispatch;

  v_name := coalesce(public.officer_name(d.officer_id), 'Officer');
  if p_status is distinct from d.status then
    perform public.log_incident_event(v_tenant, d.incident_id, p_status,
      case p_status
        when 'acknowledged' then v_name || ' acknowledged the dispatch'
        when 'en_route' then v_name || ' is on the way'
        when 'on_scene' then v_name || ' arrived on scene'
        when 'completed' then v_name || ' submitted the report and completed the dispatch'
      end, p_dispatch);
  elsif nullif(btrim(coalesce(p_actions, p_report, '')), '') is not null then
    perform public.log_incident_event(v_tenant, d.incident_id, 'report_updated', v_name || ' updated the actions and report', p_dispatch);
  end if;

  if p_status = 'completed' then
    select incident_number into v_number from public.incidents where id = d.incident_id;
    perform public.notify_user(v_tenant, d.assigned_by, 'dispatch_completed', 'medium',
      'Dispatch report: ' || v_number, v_name || ' completed the dispatch and submitted a report.',
      '/operations/incidents/' || d.incident_id);
  end if;
end;
$$;
revoke all on function public.update_dispatch(uuid, text, text, text, double precision, double precision) from public, anon;
grant execute on function public.update_dispatch(uuid, text, text, text, double precision, double precision) to authenticated;

create or replace function public.cancel_dispatch(p_dispatch uuid, p_reason text)
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  v_tenant uuid := public.current_tenant_id();
  d public.incident_dispatches%rowtype;
  v_user uuid;
  v_number text;
begin
  if not public.can_dispatch() then
    raise exception 'Permission "incidents.dispatch" is required to cancel dispatches' using errcode = '42501';
  end if;
  select * into d from public.incident_dispatches where id = p_dispatch and tenant_id = v_tenant for update;
  if not found then
    raise exception 'Dispatch not found' using errcode = '02000';
  end if;
  if d.status in ('completed', 'cancelled') then
    raise exception 'This dispatch is already %', d.status using errcode = '22023';
  end if;
  if length(btrim(coalesce(p_reason, ''))) = 0 then
    raise exception 'Give a reason for cancelling' using errcode = '23514';
  end if;

  update public.incident_dispatches
  set status = 'cancelled', cancelled_at = now(), cancel_reason = btrim(p_reason), updated_at = now()
  where id = p_dispatch;

  perform public.log_incident_event(v_tenant, d.incident_id, 'cancelled',
    'Dispatch to ' || coalesce(public.officer_name(d.officer_id), 'officer') || ' cancelled: ' || btrim(p_reason), p_dispatch);
  select e.user_id into v_user from public.security_officers so join public.employees e on e.id = so.employee_id where so.id = d.officer_id;
  select incident_number into v_number from public.incidents where id = d.incident_id;
  perform public.notify_user(v_tenant, v_user, 'dispatch_cancelled', 'medium',
    'Dispatch cancelled: ' || v_number, btrim(p_reason), '/workforce/dispatches/' || p_dispatch);
end;
$$;
revoke all on function public.cancel_dispatch(uuid, text) from public, anon;
grant execute on function public.cancel_dispatch(uuid, text) to authenticated;

create or replace function public.add_incident_note(p_incident uuid, p_note text)
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  v_tenant uuid := public.current_tenant_id();
begin
  if not exists (select 1 from public.incidents where id = p_incident and tenant_id = v_tenant and deleted_at is null) then
    raise exception 'Incident not found' using errcode = '02000';
  end if;
  if not (public.can_dispatch() or exists (
    select 1 from public.incident_dispatches
    where incident_id = p_incident and officer_id = public.operations_current_officer_id())) then
    raise exception 'Only dispatchers and officers on this incident can add notes' using errcode = '42501';
  end if;
  if length(btrim(coalesce(p_note, ''))) = 0 then
    raise exception 'Write a note first' using errcode = '23514';
  end if;
  perform public.log_incident_event(v_tenant, p_incident, 'note', btrim(p_note));
end;
$$;
revoke all on function public.add_incident_note(uuid, text) from public, anon;
grant execute on function public.add_incident_note(uuid, text) to authenticated;

-- ---------------------------------------------------------------------------
-- 5. Dispatch analytics
-- ---------------------------------------------------------------------------

create or replace function public.analytics_dispatch(p_from date, p_to date, p_site uuid default null)
returns jsonb
language plpgsql
stable
security definer
set search_path = public
as $$
declare
  v_tenant uuid := public.current_tenant_id();
  r jsonb;
begin
  if not (public.has_permission('reports.view') or public.can_dispatch()) then
    raise exception 'Permission "reports.view" is required' using errcode = '42501';
  end if;
  perform public.analytics_check_range(p_from, p_to);

  with inc as (
    select i.* from public.incidents i
    where i.tenant_id = v_tenant and i.deleted_at is null
      and i.occurred_at >= p_from and i.occurred_at < p_to + 1
      and (p_site is null or i.site_id = p_site)
  ),
  disp as (
    select d.*, inc.created_at as reported_at from public.incident_dispatches d join inc on inc.id = d.incident_id
  ),
  first_dispatch as (
    select incident_id, min(assigned_at) as first_at, min(reported_at) as reported_at from disp group by incident_id
  )
  select jsonb_build_object(
    'dispatched_incidents', (select count(*) from first_dispatch),
    'dispatches', (select count(*) from disp),
    'completed', (select count(*) from disp where status = 'completed'),
    'cancelled', (select count(*) from disp where status = 'cancelled'),
    'avg_min_to_dispatch', (select round((avg(extract(epoch from first_at - reported_at)) / 60)::numeric, 1) from first_dispatch),
    'avg_min_to_arrive', (select round((avg(extract(epoch from arrived_at - assigned_at)) / 60)::numeric, 1) from disp where arrived_at is not null),
    'avg_min_on_scene', (select round((avg(extract(epoch from completed_at - arrived_at)) / 60)::numeric, 1) from disp where completed_at is not null and arrived_at is not null),
    'by_channel', (select coalesce(jsonb_agg(jsonb_build_object('key', k, 'count', c) order by c desc), '[]')
      from (select report_channel k, count(*) c from inc group by 1) x),
    'by_officer', (select coalesce(jsonb_agg(jsonb_build_object(
        'name', name, 'dispatches', n, 'completed', done, 'avg_min_to_arrive', arrive) order by n desc, name), '[]')
      from (
        select coalesce(public.officer_name(officer_id), 'Unknown') as name, count(*) n,
          count(*) filter (where status = 'completed') done,
          round((avg(extract(epoch from arrived_at - assigned_at)) / 60)::numeric, 1) arrive
        from disp group by officer_id
      ) y)
  ) into r;
  return r;
end;
$$;
revoke all on function public.analytics_dispatch(date, date, uuid) from public, anon;
grant execute on function public.analytics_dispatch(date, date, uuid) to authenticated;

-- Live updates for the dispatch board and officers (RLS decides who receives each change).
do $$
declare
  t text;
begin
  if exists (select 1 from pg_publication where pubname = 'supabase_realtime') then
    foreach t in array array['incident_dispatches', 'incident_events'] loop
      if not exists (select 1 from pg_publication_tables where pubname = 'supabase_realtime' and schemaname = 'public' and tablename = t) then
        execute format('alter publication supabase_realtime add table public.%I', t);
      end if;
    end loop;
  end if;
exception when others then
  raise notice 'realtime publication not updated: %', sqlerrm;
end $$;

notify pgrst, 'reload schema';
