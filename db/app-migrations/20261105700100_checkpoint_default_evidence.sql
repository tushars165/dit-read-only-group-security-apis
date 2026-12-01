-- Default evidence per checkpoint: tick photo, video, signature and/or written
-- description on the checkpoint, and every scan of it (on any route) comes with
-- a "Checkpoint check" the officer completes with that evidence. Without the
-- evidence they can only report an issue and say why; not applicable isn't allowed.
--
-- The check is an ordinary checkpoint task flagged is_default, kept in step
-- with the checkpoint on every route that includes it, so scanning, uploads,
-- patrol reports and issue alerts work unchanged. It can only be changed from
-- the checkpoint.

alter table public.checkpoints
  add column if not exists scan_requires_photo boolean not null default false,
  add column if not exists scan_requires_video boolean not null default false,
  add column if not exists scan_requires_signature boolean not null default false,
  add column if not exists scan_requires_note boolean not null default false;

alter table public.checkpoint_tasks add column if not exists is_default boolean not null default false;
create unique index if not exists checkpoint_tasks_one_default_uidx
  on public.checkpoint_tasks (route_id, checkpoint_id) where is_default;

-- Creates, updates or retires the default check for one checkpoint, on one route
-- or (p_route null) on every route that includes it. Retired checks are set
-- inactive, not deleted, so results already recorded stay in patrol reports.
create or replace function public.sync_checkpoint_default_task(p_checkpoint uuid, p_route uuid default null)
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  c public.checkpoints%rowtype;
  v_on boolean;
begin
  select * into c from public.checkpoints where id = p_checkpoint;
  if not found then
    return;
  end if;
  v_on := c.deleted_at is null and (c.scan_requires_photo or c.scan_requires_video or c.scan_requires_signature or c.scan_requires_note);
  perform set_config('app.syncing_default_task', 'on', true);

  if v_on then
    insert into public.checkpoint_tasks (
      tenant_id, route_id, checkpoint_id, title, instructions, task_type, priority, sort_order,
      requires_photo, requires_video, requires_signature, requires_note, requires_reading, is_active, is_default
    )
    select c.tenant_id, rc.route_id, c.id, 'Checkpoint check',
      'Required at every scan of this checkpoint.', 'general_inspection', 'high', -1,
      c.scan_requires_photo, c.scan_requires_video, c.scan_requires_signature, c.scan_requires_note, false, true, true
    from public.route_checkpoints rc
    where rc.checkpoint_id = c.id and (p_route is null or rc.route_id = p_route)
    on conflict (route_id, checkpoint_id) where is_default do update set
      requires_photo = excluded.requires_photo, requires_video = excluded.requires_video,
      requires_signature = excluded.requires_signature, requires_note = excluded.requires_note,
      is_active = true;
  else
    update public.checkpoint_tasks set is_active = false
    where checkpoint_id = c.id and is_default and (p_route is null or route_id = p_route);
  end if;

  perform set_config('app.syncing_default_task', 'off', true);
end;
$$;
revoke all on function public.sync_checkpoint_default_task(uuid, uuid) from public, anon, authenticated;

create or replace function public.checkpoints_sync_default_task()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
begin
  perform public.sync_checkpoint_default_task(new.id);
  return new;
end;
$$;
drop trigger if exists checkpoints_sync_default_task on public.checkpoints;
create trigger checkpoints_sync_default_task
  after insert or update of scan_requires_photo, scan_requires_video, scan_requires_signature, scan_requires_note, deleted_at
  on public.checkpoints
  for each row execute function public.checkpoints_sync_default_task();

create or replace function public.route_checkpoints_sync_default_task()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
begin
  perform public.sync_checkpoint_default_task(new.checkpoint_id, new.route_id);
  return new;
end;
$$;
drop trigger if exists route_checkpoints_sync_default_task on public.route_checkpoints;
create trigger route_checkpoints_sync_default_task after insert on public.route_checkpoints
  for each row execute function public.route_checkpoints_sync_default_task();

-- Taking a checkpoint off a route retires its default check there.
create or replace function public.route_checkpoints_retire_default_task()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
begin
  perform set_config('app.syncing_default_task', 'on', true);
  update public.checkpoint_tasks set is_active = false
  where route_id = old.route_id and checkpoint_id = old.checkpoint_id and is_default;
  perform set_config('app.syncing_default_task', 'off', true);
  return old;
end;
$$;
drop trigger if exists route_checkpoints_retire_default_task on public.route_checkpoints;
create trigger route_checkpoints_retire_default_task after delete on public.route_checkpoints
  for each row execute function public.route_checkpoints_retire_default_task();

-- Only the sync above may create or change default checks.
create or replace function public.checkpoint_tasks_default_guard()
returns trigger
language plpgsql
as $$
begin
  -- The sync, and cascades from deleting a route or checkpoint, are allowed.
  if coalesce(current_setting('app.syncing_default_task', true), 'off') = 'on'
     or (tg_op = 'DELETE' and pg_trigger_depth() > 1) then
    return coalesce(new, old);
  end if;
  if (tg_op <> 'INSERT' and old.is_default) or (tg_op <> 'DELETE' and new.is_default) then
    raise exception 'The checkpoint check comes from the checkpoint''s settings. Change it on the checkpoint.' using errcode = '22023';
  end if;
  return coalesce(new, old);
end;
$$;
drop trigger if exists checkpoint_tasks_default_guard on public.checkpoint_tasks;
create trigger checkpoint_tasks_default_guard before insert or update or delete on public.checkpoint_tasks
  for each row execute function public.checkpoint_tasks_default_guard();

-- Completing a task: same as before, plus the default-check rules above.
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

  -- The checkpoint's default check can't be skipped as not applicable; an issue
  -- report (with a note) stands in for the evidence, e.g. when the camera fails.
  if t.is_default and p_outcome = 'not_applicable' then
    raise exception 'The checkpoint check can''t be marked not applicable. Report an issue instead.' using errcode = '22023';
  end if;
  if p_outcome = 'done' or (p_outcome = 'issue' and not t.is_default) then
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

notify pgrst, 'reload schema';
