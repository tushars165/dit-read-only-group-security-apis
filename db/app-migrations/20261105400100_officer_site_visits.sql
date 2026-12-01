-- Officer map view: site check-in / check-out.
-- 1. Each site gets one fixed check-in QR code (separate from patrol
--    checkpoint codes). Scanning it is how an officer checks in at a site.
-- 2. Site visits: check-in time and position, distance from the site and a
--    flag when outside the geofence (allowed, for supervisors to review),
--    check-out time and notes.
-- 3. "My sites": the officer's active assignments plus sites they have a
--    shift at today, with today's visit state and tasks.
-- 4. Attendance follows visits: the first check-in of a shift / day starts
--    attendance (as the first patrol scan already does); checking out with no
--    other visit open ends it, and a later check-in that day reopens it.
-- 5. Office overview for the map, in-app feedback, and visit analytics.

-- ---------------------------------------------------------------------------
-- 1. Site check-in codes
-- ---------------------------------------------------------------------------

create table if not exists public.site_checkin_codes (
  id uuid primary key default gen_random_uuid(),
  tenant_id uuid not null default public.current_tenant_id() references public.tenants (id),
  site_id uuid not null,
  token text not null unique,
  status text not null default 'active' check (status in ('active', 'revoked')),
  revoked_at timestamptz,
  created_by uuid default auth.uid(),
  created_at timestamptz not null default now(),
  unique (id, tenant_id),
  foreign key (site_id, tenant_id) references public.sites (id, tenant_id)
);
create unique index if not exists site_checkin_codes_one_active_uidx on public.site_checkin_codes (site_id) where status = 'active';

-- Tokens are generated here (192 random bits) and never change, as for checkpoint codes.
create or replace function public.site_checkin_codes_guard()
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
    new.site_id := old.site_id;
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
drop trigger if exists site_checkin_codes_guard on public.site_checkin_codes;
create trigger site_checkin_codes_guard before insert or update on public.site_checkin_codes
  for each row execute function public.site_checkin_codes_guard();

alter table public.site_checkin_codes enable row level security;
drop policy if exists site_checkin_codes_select on public.site_checkin_codes;
create policy site_checkin_codes_select on public.site_checkin_codes for select to authenticated
  using (tenant_id = public.current_tenant_id()
    and ((select public.has_permission('sites.manage')) or (select public.has_permission('patrols.manage'))));
drop policy if exists site_checkin_codes_insert on public.site_checkin_codes;
create policy site_checkin_codes_insert on public.site_checkin_codes for insert to authenticated
  with check (tenant_id = public.current_tenant_id()
    and ((select public.has_permission('sites.manage')) or (select public.has_permission('patrols.manage'))));
drop policy if exists site_checkin_codes_update on public.site_checkin_codes;
create policy site_checkin_codes_update on public.site_checkin_codes for update to authenticated
  using (tenant_id = public.current_tenant_id()
    and ((select public.has_permission('sites.manage')) or (select public.has_permission('patrols.manage'))))
  with check (tenant_id = public.current_tenant_id());
revoke all on public.site_checkin_codes from anon;
grant select, insert, update (status) on public.site_checkin_codes to authenticated;

-- ---------------------------------------------------------------------------
-- 2. Site visits
-- ---------------------------------------------------------------------------

create table if not exists public.site_visits (
  id uuid primary key default gen_random_uuid(),
  tenant_id uuid not null references public.tenants (id),
  site_id uuid not null,
  officer_id uuid not null,
  employee_id uuid not null references public.employees (id),
  checked_in_at timestamptz not null default now(),
  check_in_latitude double precision,
  check_in_longitude double precision,
  check_in_accuracy_m double precision,
  check_in_distance_m double precision,
  -- GPS put the officer outside the site radius, or GPS was unavailable.
  outside_geofence boolean not null default false,
  gps_unavailable boolean not null default false,
  -- Not one of the officer's sites (no assignment or shift there today).
  unassigned_site boolean not null default false,
  checked_out_at timestamptz,
  check_out_latitude double precision,
  check_out_longitude double precision,
  check_out_notes text,
  attendance_id uuid references public.attendance (id) on delete set null,
  created_at timestamptz not null default now(),
  unique (id, tenant_id),
  foreign key (site_id, tenant_id) references public.sites (id, tenant_id),
  foreign key (officer_id, tenant_id) references public.security_officers (id, tenant_id),
  check (checked_out_at is null or checked_out_at >= checked_in_at)
);
create index if not exists site_visits_site_idx on public.site_visits (tenant_id, site_id, checked_in_at desc);
create index if not exists site_visits_officer_idx on public.site_visits (tenant_id, officer_id, checked_in_at desc);
-- One open visit per officer at a time.
create unique index if not exists site_visits_one_open_uidx on public.site_visits (officer_id) where checked_out_at is null;

alter table public.site_visits enable row level security;
drop policy if exists site_visits_select on public.site_visits;
create policy site_visits_select on public.site_visits for select to authenticated
  using (
    tenant_id = public.current_tenant_id()
    and ((select public.has_permission('security.view')) or (select public.has_permission('patrols.view'))
      or officer_id = (select public.operations_current_officer_id()))
  );
revoke all on public.site_visits from anon, authenticated;
grant select on public.site_visits to authenticated;

-- ---------------------------------------------------------------------------
-- 3. My sites
-- ---------------------------------------------------------------------------

-- Sites the signed-in officer works at today: active assignments, plus sites
-- of shifts that are on now or within the next 12 hours / ended in the last 12.
create or replace function public.my_sites()
returns table (
  site_id uuid, name text, code text, address text, latitude double precision, longitude double precision,
  geofence_radius_m integer, assigned boolean, shift_starts_at timestamptz, shift_ends_at timestamptz,
  post_name text, post_instructions text, open_visit_id uuid, open_visit_since timestamptz,
  visits_today integer, last_checked_out_at timestamptz, tours_today integer, tours_done integer
)
language plpgsql
stable
security definer
set search_path = public
as $$
#variable_conflict use_column
declare
  v_officer uuid := public.operations_current_officer_id();
  v_employee uuid;
  v_tenant uuid := public.current_tenant_id();
begin
  if v_officer is null then
    return;
  end if;
  select employee_id into v_employee from public.security_officers where id = v_officer;

  return query
  with assigned as (
    select oa.site_id, sp.name as post_name, sp.instructions
    from public.officer_assignments oa
    left join public.security_posts sp on sp.id = oa.post_id
    where oa.officer_id = v_officer and oa.tenant_id = v_tenant and oa.status = 'active'
      and oa.start_date <= current_date and (oa.end_date is null or oa.end_date >= current_date)
  ),
  shifted as (
    select s.site_id, min(w.starts_at) as starts_at, max(w.ends_at) as ends_at
    from public.shift_assignments sa
    join public.shifts s on s.id = sa.shift_id
    join public.shift_windows w on w.shift_id = s.id
    where sa.employee_id = v_employee and sa.status <> 'declined' and s.status = 'published'
      and s.site_id is not null
      and w.ends_at > now() - interval '12 hours' and w.starts_at < now() + interval '12 hours'
    group by s.site_id
  ),
  mine as (
    select a.site_id from assigned a union select sh.site_id from shifted sh
  )
  select si.id, si.name, si.code,
    concat_ws(', ', si.address_line1, si.city, si.state),
    si.latitude::double precision, si.longitude::double precision, si.geofence_radius_m,
    exists (select 1 from assigned a where a.site_id = si.id),
    sh.starts_at, sh.ends_at,
    (select a.post_name from assigned a where a.site_id = si.id and a.post_name is not null limit 1),
    (select a.instructions from assigned a where a.site_id = si.id and a.instructions is not null limit 1),
    ov.id, ov.checked_in_at,
    (select count(*)::integer from public.site_visits v
      where v.officer_id = v_officer and v.site_id = si.id and v.checked_in_at > date_trunc('day', now())),
    (select max(v.checked_out_at) from public.site_visits v
      where v.officer_id = v_officer and v.site_id = si.id and v.checked_out_at > date_trunc('day', now())),
    (select count(*)::integer from public.guard_tours g
      where g.officer_id = v_officer and g.site_id = si.id and g.status <> 'cancelled'
        and g.scheduled_start < now() + interval '12 hours' and g.scheduled_end > now() - interval '12 hours'),
    (select count(*)::integer from public.guard_tours g
      where g.officer_id = v_officer and g.site_id = si.id and g.status = 'completed'
        and g.scheduled_start < now() + interval '12 hours' and g.scheduled_end > now() - interval '12 hours')
  from mine m
  join public.sites si on si.id = m.site_id and si.deleted_at is null
  left join shifted sh on sh.site_id = si.id
  left join public.site_visits ov on ov.officer_id = v_officer and ov.site_id = si.id and ov.checked_out_at is null
  order by (ov.id is not null) desc, sh.starts_at nulls last, si.name;
end;
$$;
revoke all on function public.my_sites() from public, anon;
grant execute on function public.my_sites() to authenticated;

-- ---------------------------------------------------------------------------
-- 4. Check in / check out
-- ---------------------------------------------------------------------------

-- Starts (or reopens) attendance for a check-in; returns the attendance row.
create or replace function public.site_visit_attendance(
  p_tenant uuid, p_employee uuid, p_site uuid, p_at timestamptz
) returns uuid
language plpgsql
security definer
set search_path = public
as $$
declare
  v_shift uuid;
  v_tz text;
  v_date date;
  v_id uuid;
begin
  select w.shift_id into v_shift
  from public.shift_assignments sa
  join public.shifts s on s.id = sa.shift_id
  join public.shift_windows w on w.shift_id = s.id
  where sa.employee_id = p_employee and sa.status <> 'declined' and s.status = 'published'
    and p_at between w.starts_at - interval '2 hours' and w.ends_at
  order by w.starts_at
  limit 1;

  if v_shift is not null then
    select id into v_id from public.attendance where shift_id = v_shift and employee_id = p_employee;
    if v_id is null then
      insert into public.attendance (tenant_id, employee_id, shift_id, site_id, work_date, check_in, status, notes)
      values (p_tenant, p_employee, v_shift, p_site, current_date, p_at, 'present', 'Checked in at site check-in')
      returning id into v_id;
    end if;
  else
    select coalesce(si.timezone, t.timezone, 'UTC') into v_tz
    from public.tenants t left join public.sites si on si.id = p_site
    where t.id = p_tenant;
    v_date := (p_at at time zone v_tz)::date;
    select id into v_id from public.attendance where employee_id = p_employee and work_date = v_date and shift_id is null;
    if v_id is null then
      insert into public.attendance (tenant_id, employee_id, site_id, work_date, check_in, status, notes)
      values (p_tenant, p_employee, p_site, v_date, p_at, 'present', 'Checked in at site check-in')
      returning id into v_id;
    end if;
  end if;

  -- Reopen only if a site check-out closed it (never a supervisor's check-out).
  update public.attendance a set check_out = null
  where a.id = v_id and a.check_out is not null
    and exists (select 1 from public.site_visits v where v.attendance_id = a.id and v.checked_out_at = a.check_out);
  update public.attendance set check_in = p_at where id = v_id and check_in is null;
  return v_id;
end;
$$;
revoke all on function public.site_visit_attendance(uuid, uuid, uuid, timestamptz) from public, anon, authenticated;

create or replace function public.site_check_in(
  p_token text, p_latitude double precision default null, p_longitude double precision default null,
  p_accuracy_m double precision default null
) returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_tenant uuid := public.current_tenant_id();
  v_officer uuid := public.operations_current_officer_id();
  v_employee uuid;
  c public.site_checkin_codes%rowtype;
  si public.sites%rowtype;
  v_open public.site_visits%rowtype;
  v_distance double precision;
  v_radius integer;
  v_outside boolean;
  v_assigned boolean;
  v_attendance uuid;
  v_id uuid;
begin
  if v_officer is null then
    raise exception 'Only active security officers can check in at sites' using errcode = '42501';
  end if;
  select employee_id into v_employee from public.security_officers where id = v_officer;

  select * into c from public.site_checkin_codes
  where token = btrim(p_token) and tenant_id = v_tenant and status = 'active';
  if not found then
    raise exception 'This isn''t an active site check-in code for your company' using errcode = '02000';
  end if;
  select * into si from public.sites where id = c.site_id;
  if si.deleted_at is not null or si.status in ('inactive', 'closed') then
    raise exception 'Site "%" is not active', si.name using errcode = '22023';
  end if;

  select * into v_open from public.site_visits where officer_id = v_officer and checked_out_at is null;
  if found then
    if v_open.site_id = si.id then
      return jsonb_build_object('visit_id', v_open.id, 'site_id', si.id, 'site_name', si.name, 'already_checked_in', true);
    end if;
    raise exception 'You''re still checked in at %. Check out there first.',
      (select name from public.sites where id = v_open.site_id) using errcode = '23505';
  end if;

  v_radius := coalesce(si.geofence_radius_m, 150);
  v_distance := public.distance_m(p_latitude, p_longitude, si.latitude::double precision, si.longitude::double precision);
  v_outside := v_distance is not null and v_distance > v_radius;
  v_assigned := exists (select 1 from public.my_sites() m where m.site_id = si.id);

  begin
    v_attendance := public.site_visit_attendance(v_tenant, v_employee, si.id, now());
  exception when others then
    -- Attendance is a side effect; the check-in still counts.
    raise warning 'Site check-in recorded, but attendance failed: %', sqlerrm;
    v_attendance := null;
  end;

  insert into public.site_visits (
    tenant_id, site_id, officer_id, employee_id, check_in_latitude, check_in_longitude, check_in_accuracy_m,
    check_in_distance_m, outside_geofence, gps_unavailable, unassigned_site, attendance_id
  ) values (
    v_tenant, si.id, v_officer, v_employee, p_latitude, p_longitude, p_accuracy_m,
    v_distance, v_outside, p_latitude is null, not v_assigned, v_attendance
  ) returning id into v_id;

  return jsonb_build_object(
    'visit_id', v_id, 'site_id', si.id, 'site_name', si.name, 'already_checked_in', false,
    'distance_m', round(v_distance::numeric), 'radius_m', v_radius,
    'outside_geofence', v_outside, 'gps_unavailable', p_latitude is null, 'unassigned_site', not v_assigned,
    'attendance_started', v_attendance is not null
  );
end;
$$;
revoke all on function public.site_check_in(text, double precision, double precision, double precision) from public, anon;
grant execute on function public.site_check_in(text, double precision, double precision, double precision) to authenticated;

create or replace function public.site_check_out(
  p_visit uuid, p_notes text default null,
  p_latitude double precision default null, p_longitude double precision default null
) returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  v_officer uuid := public.operations_current_officer_id();
  v public.site_visits%rowtype;
  v_now timestamptz := now();
begin
  select * into v from public.site_visits
  where id = p_visit and tenant_id = public.current_tenant_id() for update;
  if not found or v.officer_id is distinct from v_officer then
    raise exception 'Visit not found' using errcode = '02000';
  end if;
  if v.checked_out_at is not null then
    raise exception 'You''ve already checked out of this visit' using errcode = '22023';
  end if;

  update public.site_visits set
    checked_out_at = v_now, check_out_latitude = p_latitude, check_out_longitude = p_longitude,
    check_out_notes = nullif(btrim(p_notes), '')
  where id = p_visit;

  -- Ends attendance when nothing else is open (one open visit per officer, so this was it).
  if v.attendance_id is not null then
    update public.attendance set check_out = v_now
    where id = v.attendance_id and check_out is null and check_in <= v_now;
  end if;
end;
$$;
revoke all on function public.site_check_out(uuid, text, double precision, double precision) from public, anon;
grant execute on function public.site_check_out(uuid, text, double precision, double precision) to authenticated;

-- ---------------------------------------------------------------------------
-- 5. Office overview, feedback and analytics
-- ---------------------------------------------------------------------------

-- Every active site for the office map, with who is checked in now.
create or replace function public.site_map_overview()
returns table (
  site_id uuid, name text, address text, latitude double precision, longitude double precision,
  geofence_radius_m integer, officers_on_site jsonb, visits_today integer, flagged_today integer
)
language plpgsql
stable
security definer
set search_path = public
as $$
#variable_conflict use_column
declare
  v_tenant uuid := public.current_tenant_id();
begin
  if not (public.has_permission('security.view') or public.has_permission('patrols.view')) then
    raise exception 'Permission "security.view" is required' using errcode = '42501';
  end if;
  return query
  select si.id, si.name, concat_ws(', ', si.address_line1, si.city, si.state),
    si.latitude::double precision, si.longitude::double precision, si.geofence_radius_m,
    coalesce((select jsonb_agg(jsonb_build_object(
        'visit_id', v.id, 'name', e.full_name, 'since', v.checked_in_at,
        'outside_geofence', v.outside_geofence, 'gps_unavailable', v.gps_unavailable) order by v.checked_in_at)
      from public.site_visits v join public.employees e on e.id = v.employee_id
      where v.site_id = si.id and v.checked_out_at is null), '[]'::jsonb),
    (select count(*)::integer from public.site_visits v where v.site_id = si.id and v.checked_in_at > date_trunc('day', now())),
    (select count(*)::integer from public.site_visits v where v.site_id = si.id and v.checked_in_at > date_trunc('day', now())
      and (v.outside_geofence or v.gps_unavailable or v.unassigned_site))
  from public.sites si
  where si.tenant_id = v_tenant and si.deleted_at is null and si.status = 'active'
  order by si.name;
end;
$$;
revoke all on function public.site_map_overview() from public, anon;
grant execute on function public.site_map_overview() to authenticated;

create table if not exists public.app_feedback (
  id uuid primary key default gen_random_uuid(),
  tenant_id uuid not null default public.current_tenant_id() references public.tenants (id),
  user_id uuid not null default auth.uid() references auth.users (id) on delete cascade,
  page text,
  category text not null default 'issue' check (category in ('issue', 'idea', 'question')),
  message text not null check (length(btrim(message)) between 1 and 4000),
  status text not null default 'new' check (status in ('new', 'reviewed')),
  created_at timestamptz not null default now()
);
create index if not exists app_feedback_tenant_idx on public.app_feedback (tenant_id, created_at desc);

alter table public.app_feedback enable row level security;
drop policy if exists app_feedback_insert on public.app_feedback;
create policy app_feedback_insert on public.app_feedback for insert to authenticated
  with check (tenant_id = public.current_tenant_id() and user_id = auth.uid());
drop policy if exists app_feedback_select on public.app_feedback;
create policy app_feedback_select on public.app_feedback for select to authenticated
  using (tenant_id = public.current_tenant_id()
    and (user_id = auth.uid() or (select public.has_permission('settings.manage'))));
drop policy if exists app_feedback_update on public.app_feedback;
create policy app_feedback_update on public.app_feedback for update to authenticated
  using (tenant_id = public.current_tenant_id() and (select public.has_permission('settings.manage')))
  with check (tenant_id = public.current_tenant_id());
revoke all on public.app_feedback from anon;
grant select, insert (page, category, message), update (status) on public.app_feedback to authenticated;

create or replace function public.analytics_site_visits(p_from date, p_to date, p_site uuid default null)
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
  if not public.has_permission('reports.view') then
    raise exception 'Permission "reports.view" is required' using errcode = '42501';
  end if;
  perform public.analytics_check_range(p_from, p_to);

  with v as (
    select sv.*, extract(epoch from sv.checked_out_at - sv.checked_in_at) / 60 as minutes
    from public.site_visits sv
    where sv.tenant_id = v_tenant and sv.checked_in_at >= p_from and sv.checked_in_at < p_to + 1
      and (p_site is null or sv.site_id = p_site)
  )
  select jsonb_build_object(
    'visits', (select count(*) from v),
    'officers', (select count(distinct officer_id) from v),
    'avg_visit_min', (select round(avg(minutes)::numeric, 0) from v where minutes is not null),
    'still_open', (select count(*) from v where checked_out_at is null),
    'flagged', (select count(*) from v where outside_geofence or gps_unavailable or unassigned_site),
    'by_site', (select coalesce(jsonb_agg(jsonb_build_object('name', name, 'visits', n, 'avg_visit_min', avg_min, 'flagged', flagged) order by n desc), '[]')
      from (select s.name, count(*) n, round(avg(v.minutes)::numeric, 0) avg_min,
              count(*) filter (where v.outside_geofence or v.gps_unavailable or v.unassigned_site) flagged
            from v join public.sites s on s.id = v.site_id group by s.name) x),
    'by_officer', (select coalesce(jsonb_agg(jsonb_build_object('name', name, 'visits', n, 'avg_visit_min', avg_min, 'flagged', flagged) order by n desc), '[]')
      from (select e.full_name as name, count(*) n, round(avg(v.minutes)::numeric, 0) avg_min,
              count(*) filter (where v.outside_geofence or v.gps_unavailable or v.unassigned_site) flagged
            from v join public.employees e on e.id = v.employee_id group by e.full_name) y)
  ) into r;
  return r;
end;
$$;
revoke all on function public.analytics_site_visits(date, date, uuid) from public, anon;
grant execute on function public.analytics_site_visits(date, date, uuid) to authenticated;

do $$
begin
  if exists (select 1 from pg_publication where pubname = 'supabase_realtime')
     and not exists (select 1 from pg_publication_tables where pubname = 'supabase_realtime' and schemaname = 'public' and tablename = 'site_visits') then
    alter publication supabase_realtime add table public.site_visits;
  end if;
exception when others then
  raise notice 'realtime publication not updated: %', sqlerrm;
end $$;

notify pgrst, 'reload schema';
