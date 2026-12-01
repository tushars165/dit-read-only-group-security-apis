-- Officers check in and out of their own shifts from the Attendance page.
--
-- Flow: Site map (confirm you're inside the site's check-in area, or continue
-- anyway with a reason) → Attendance (this week's shifts; check in from 30
-- minutes before a shift starts until it ends, then check out).
--
-- The location is checked again here when checking in: outside the area or with
-- location off, a reason is required and the check-in is flagged. Each check-in
-- also opens a site visit, so the office live map and the site check-in
-- analytics keep working; checking out closes it.

alter table public.site_visits
  add column if not exists shift_id uuid references public.shifts (id) on delete set null,
  add column if not exists bypass_reason text;

-- ---------------------------------------------------------------------------
-- My shifts (calendar)
-- ---------------------------------------------------------------------------
create or replace function public.my_shifts(p_from date, p_to date)
returns table (
  shift_id uuid, shift_date date, starts_at timestamptz, ends_at timestamptz, timezone text,
  site_id uuid, site_name text, site_latitude double precision, site_longitude double precision,
  geofence_radius_m integer, notes text,
  attendance_id uuid, check_in timestamptz, check_out timestamptz, attendance_status text,
  minutes_late integer, flagged boolean, can_check_in boolean, can_check_out boolean
)
language plpgsql
stable
security definer
set search_path = public
as $$
#variable_conflict use_column
declare
  v_employee uuid := public.current_employee_id();
begin
  if v_employee is null or p_to < p_from or p_to - p_from > 62 then
    return;
  end if;

  return query
  select s.id, s.shift_date, w.starts_at, w.ends_at, w.timezone,
    s.site_id, si.name, si.latitude::double precision, si.longitude::double precision,
    coalesce(si.geofence_radius_m, 150), s.notes,
    a.id, a.check_in, a.check_out, a.status, a.minutes_late,
    coalesce(v.outside_geofence or v.gps_unavailable, false),
    a.check_in is null and coalesce(a.status, 'present') in ('present', 'late')
      and now() between w.starts_at - interval '30 minutes' and w.ends_at,
    a.check_in is not null and a.check_out is null
  from public.shift_assignments sa
  join public.shifts s on s.id = sa.shift_id
  join public.shift_windows w on w.shift_id = s.id
  left join public.sites si on si.id = s.site_id
  left join public.attendance a on a.shift_id = s.id and a.employee_id = v_employee
  left join lateral (
    select sv.outside_geofence, sv.gps_unavailable from public.site_visits sv
    where sv.attendance_id = a.id order by sv.checked_in_at desc limit 1
  ) v on true
  where sa.employee_id = v_employee and sa.status <> 'declined' and s.status = 'published'
    and s.shift_date between p_from and p_to
  order by w.starts_at;
end;
$$;
revoke all on function public.my_shifts(date, date) from public, anon;
grant execute on function public.my_shifts(date, date) to authenticated;

-- ---------------------------------------------------------------------------
-- Check in
-- ---------------------------------------------------------------------------
create or replace function public.shift_check_in(
  p_shift uuid,
  p_latitude double precision default null, p_longitude double precision default null,
  p_accuracy_m double precision default null, p_bypass_reason text default null
) returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_tenant uuid := public.current_tenant_id();
  v_employee uuid := public.current_employee_id();
  v_officer uuid := public.operations_current_officer_id();
  v_reason text := nullif(btrim(p_bypass_reason), '');
  s public.shifts%rowtype;
  w record;
  si public.sites%rowtype;
  a public.attendance%rowtype;
  v_other text;
  v_radius integer;
  v_distance double precision;
  v_outside boolean := false;
  v_no_gps boolean := p_latitude is null or p_longitude is null;
  v_open public.site_visits%rowtype;
  v_attendance uuid;
begin
  if v_employee is null then
    raise exception 'Your login isn''t linked to an employee record. Ask your administrator.' using errcode = '42501';
  end if;

  select sh.* into s from public.shifts sh
  join public.shift_assignments sa on sa.shift_id = sh.id
  where sh.id = p_shift and sh.tenant_id = v_tenant and sa.employee_id = v_employee
    and sa.status <> 'declined' and sh.status = 'published';
  if not found then
    raise exception 'That shift isn''t one of yours' using errcode = '02000';
  end if;
  select * into w from public.shift_windows where shift_id = s.id;
  if now() < w.starts_at - interval '30 minutes' then
    raise exception 'Check-in opens 30 minutes before the shift starts' using errcode = '22023';
  end if;
  if now() > w.ends_at then
    raise exception 'This shift has ended' using errcode = '22023';
  end if;

  select * into a from public.attendance where shift_id = s.id and employee_id = v_employee for update;
  if found and a.check_in is not null then
    raise exception 'You''re already checked in to this shift' using errcode = '22023';
  end if;
  if found and a.status not in ('present', 'late') then
    raise exception 'Your supervisor has marked this shift as %. Ask them to change it.', replace(a.status, '_', ' ') using errcode = '22023';
  end if;

  -- One shift at a time.
  select coalesce(osi.name, 'another shift') into v_other
  from public.attendance oa left join public.sites osi on osi.id = oa.site_id
  where oa.employee_id = v_employee and oa.check_in is not null and oa.check_out is null
    and oa.shift_id is distinct from s.id
  limit 1;
  if v_other is not null then
    raise exception 'You''re still checked in at %. Check out there first.', v_other using errcode = '22023';
  end if;

  -- Location: inside the site's check-in area, or a reason to continue anyway.
  if s.site_id is not null then
    select * into si from public.sites where id = s.site_id;
    v_radius := coalesce(si.geofence_radius_m, 150);
    v_distance := public.distance_m(p_latitude, p_longitude, si.latitude::double precision, si.longitude::double precision);
    v_outside := v_distance is not null and v_distance > v_radius;
    if (v_outside or (v_no_gps and si.latitude is not null)) and v_reason is null then
      raise exception '%', case when v_no_gps
        then 'Your location isn''t available. Give a reason to check in anyway.'
        else format('You''re %s m from %s (check-in area %s m). Give a reason to check in anyway.', round(v_distance), si.name, v_radius) end
        using errcode = '22023';
    end if;
  end if;

  if a.id is null then
    insert into public.attendance (tenant_id, employee_id, shift_id, site_id, work_date, check_in, status, notes)
    values (v_tenant, v_employee, s.id, s.site_id, s.shift_date, now(), 'present',
      case when v_reason is not null then 'Checked in outside the site area: ' || v_reason end)
    returning id into v_attendance;
  else
    update public.attendance set check_in = now(),
      notes = case when v_reason is not null then concat_ws(E'\n', notes, 'Checked in outside the site area: ' || v_reason) else notes end
    where id = a.id returning id into v_attendance;
  end if;

  -- Site visit for the office live map (officers only; one open visit at a time).
  if v_officer is not null and s.site_id is not null then
    select * into v_open from public.site_visits where officer_id = v_officer and checked_out_at is null;
    if found then
      update public.site_visits set checked_out_at = now(), check_out_notes = 'Closed by a shift check-in'
      where id = v_open.id;
    end if;
    insert into public.site_visits (
      tenant_id, site_id, officer_id, employee_id, check_in_latitude, check_in_longitude, check_in_accuracy_m,
      check_in_distance_m, outside_geofence, gps_unavailable, unassigned_site, attendance_id, shift_id, bypass_reason
    ) values (
      v_tenant, s.site_id, v_officer, v_employee, p_latitude, p_longitude, p_accuracy_m,
      v_distance, v_outside, v_no_gps, false, v_attendance, s.id, v_reason
    );
  end if;

  return jsonb_build_object(
    'attendance_id', v_attendance, 'site_name', si.name,
    'distance_m', round(v_distance::numeric), 'radius_m', v_radius,
    'outside_geofence', v_outside, 'gps_unavailable', v_no_gps, 'flagged', v_outside or v_no_gps
  );
end;
$$;
revoke all on function public.shift_check_in(uuid, double precision, double precision, double precision, text) from public, anon;
grant execute on function public.shift_check_in(uuid, double precision, double precision, double precision, text) to authenticated;

-- ---------------------------------------------------------------------------
-- Check out
-- ---------------------------------------------------------------------------
create or replace function public.shift_check_out(
  p_attendance uuid, p_latitude double precision default null, p_longitude double precision default null
) returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  v_employee uuid := public.current_employee_id();
  a public.attendance%rowtype;
  v_now timestamptz := now();
begin
  select * into a from public.attendance
  where id = p_attendance and tenant_id = public.current_tenant_id() for update;
  if not found or a.employee_id is distinct from v_employee then
    raise exception 'Attendance record not found' using errcode = '02000';
  end if;
  if a.check_in is null then
    raise exception 'You haven''t checked in to this shift' using errcode = '22023';
  end if;
  if a.check_out is not null then
    raise exception 'You''ve already checked out of this shift' using errcode = '22023';
  end if;

  update public.attendance set check_out = greatest(v_now, a.check_in + interval '1 second') where id = a.id;
  update public.site_visits set checked_out_at = v_now, check_out_latitude = p_latitude, check_out_longitude = p_longitude
  where attendance_id = a.id and checked_out_at is null;
end;
$$;
revoke all on function public.shift_check_out(uuid, double precision, double precision) from public, anon;
grant execute on function public.shift_check_out(uuid, double precision, double precision) to authenticated;

notify pgrst, 'reload schema';
