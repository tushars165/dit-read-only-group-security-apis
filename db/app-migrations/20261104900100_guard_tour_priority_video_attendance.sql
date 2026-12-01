-- Guard tours, round two:
-- 1. Checkpoint priority (low / medium / high / critical), shown to officers so
--    the important points stand out; tasks keep their own priority.
-- 2. Video as task evidence alongside photo, signature, note and reading.
-- 3. An officer's first accepted checkpoint scan checks them in for attendance
--    (late rules apply through attendance_derive) if they haven't checked in yet.
-- QR codes stay fixed per checkpoint (printed); rotate_checkpoint_qr() remains
-- the way to replace one.

-- ---------------------------------------------------------------------------
-- 1. Checkpoint priority
-- ---------------------------------------------------------------------------

alter table public.checkpoints add column if not exists priority text not null default 'medium';
alter table public.checkpoints drop constraint if exists checkpoints_priority_check;
alter table public.checkpoints add constraint checkpoints_priority_check
  check (priority in ('low', 'medium', 'high', 'critical'));

-- ---------------------------------------------------------------------------
-- 2. Video evidence
-- ---------------------------------------------------------------------------

alter table public.checkpoint_tasks add column if not exists requires_video boolean not null default false;
alter table public.task_completions add column if not exists video_paths text[] not null default '{}';

-- Short clips from a phone: 50 MB per file.
update storage.buckets
set file_size_limit = 52428800,
    allowed_mime_types = array['image/jpeg', 'image/png', 'image/webp', 'video/mp4', 'video/webm', 'video/quicktime']
where id = 'patrol-evidence';

drop function if exists public.complete_patrol_task(uuid, uuid, text, text, text, text[], text, double precision, double precision);

create or replace function public.complete_patrol_task(
  p_session_id uuid,
  p_task_id uuid,
  p_outcome text,
  p_note text default null,
  p_reading text default null,
  p_photo_paths text[] default '{}',
  p_signature_path text default null,
  p_latitude double precision default null,
  p_longitude double precision default null,
  p_video_paths text[] default '{}'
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
    if t.requires_video and coalesce(array_length(p_video_paths, 1), 0) = 0 then
      raise exception 'A video is required for this task' using errcode = '23514';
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
  foreach v_path in array coalesce(p_photo_paths, '{}') || coalesce(p_video_paths, '{}') || coalesce(array[p_signature_path], '{}') loop
    if v_path is not null and left(v_path, length(v_prefix)) <> v_prefix then
      raise exception 'Evidence file is not from this patrol' using errcode = '42501';
    end if;
  end loop;

  insert into public.task_completions (
    tenant_id, session_id, task_id, checkpoint_id, scan_id, officer_id, outcome, note, reading,
    photo_paths, video_paths, signature_path, latitude, longitude
  ) values (
    s.tenant_id, s.id, t.id, t.checkpoint_id, v_scan, v_officer, p_outcome, nullif(btrim(p_note), ''),
    nullif(btrim(p_reading), ''), coalesce(p_photo_paths, '{}'), coalesce(p_video_paths, '{}'),
    p_signature_path, p_latitude, p_longitude
  )
  on conflict (session_id, task_id) do update set
    outcome = excluded.outcome, note = excluded.note, reading = excluded.reading,
    photo_paths = excluded.photo_paths, video_paths = excluded.video_paths,
    signature_path = excluded.signature_path,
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

revoke all on function public.complete_patrol_task(uuid, uuid, text, text, text, text[], text, double precision, double precision, text[]) from public, anon;
grant execute on function public.complete_patrol_task(uuid, uuid, text, text, text, text[], text, double precision, double precision, text[]) to authenticated;

-- ---------------------------------------------------------------------------
-- 3. First scan checks the officer in
-- ---------------------------------------------------------------------------

-- Matches the scan to a published shift the officer is on (from two hours
-- before it starts until it ends); otherwise records an unscheduled day at the
-- patrol's site. Does nothing if that shift/day already has a check-in.
-- Attendance is a side effect: if it fails, the scan is still recorded.
create or replace function public.checkpoint_scans_check_in()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
declare
  v_employee uuid;
  v_site uuid;
  v_at timestamptz := least(new.scanned_at_device, now());
  v_shift uuid;
  v_tz text;
  v_date date;
begin
  if new.result <> 'accepted' then
    return new;
  end if;

  begin

  select so.employee_id, gt.site_id, coalesce(si.timezone, t.timezone, 'UTC')
    into v_employee, v_site, v_tz
  from public.patrol_sessions ps
  join public.security_officers so on so.id = ps.officer_id
  join public.guard_tours gt on gt.id = ps.tour_id
  join public.tenants t on t.id = ps.tenant_id
  left join public.sites si on si.id = gt.site_id
  where ps.id = new.session_id;
  if v_employee is null then
    return new;
  end if;

  select w.shift_id into v_shift
  from public.shift_assignments sa
  join public.shifts s on s.id = sa.shift_id
  join public.shift_windows w on w.shift_id = s.id
  where sa.employee_id = v_employee
    and sa.status <> 'declined'
    and s.status = 'published'
    and v_at between w.starts_at - interval '2 hours' and w.ends_at
  order by w.starts_at
  limit 1;

  if v_shift is not null then
    insert into public.attendance (tenant_id, employee_id, shift_id, work_date, check_in, status, notes)
    select new.tenant_id, v_employee, v_shift, current_date, v_at, 'present', 'Checked in by first patrol scan'
    where not exists (select 1 from public.attendance where shift_id = v_shift and employee_id = v_employee);
    return new;
  end if;

  v_date := (v_at at time zone v_tz)::date;
  insert into public.attendance (tenant_id, employee_id, site_id, work_date, check_in, status, notes)
  select new.tenant_id, v_employee, v_site, v_date, v_at, 'present', 'Checked in by first patrol scan'
  where not exists (
    select 1 from public.attendance
    where employee_id = v_employee and work_date = v_date and check_in is not null
  )
  on conflict do nothing;

  exception when others then
    raise warning 'Patrol scan % recorded, but the attendance check-in failed: %', new.id, sqlerrm;
  end;
  return new;
end;
$$;

drop trigger if exists checkpoint_scans_check_in on public.checkpoint_scans;
create trigger checkpoint_scans_check_in after insert on public.checkpoint_scans
  for each row execute function public.checkpoint_scans_check_in();
