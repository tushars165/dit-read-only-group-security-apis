-- Checkpoint QR codes as links: an officer scans with the phone's camera, the
-- link opens the app, and the visit is recorded with the checkpoint's form.
--
-- During a patrol the app records an ordinary patrol scan. With no patrol
-- running, the visit is recorded here as an unscheduled checkpoint visit,
-- flagged for supervisors, with the checkpoint's default evidence (photo,
-- video, signature, written description) as its form.
--
-- tenants.app_url is the address printed in the codes, so codes printed from a
-- test or local copy still point at the live app.

alter table public.tenants add column if not exists app_url text;
alter table public.tenants drop constraint if exists tenants_app_url_check;
alter table public.tenants add constraint tenants_app_url_check
  check (app_url is null or app_url ~ '^https?://[^/\s]+(/[^\s]*)?$');

-- ---------------------------------------------------------------------------
-- Unscheduled checkpoint visits
-- ---------------------------------------------------------------------------
create table if not exists public.checkpoint_visits (
  id uuid primary key default gen_random_uuid(),
  tenant_id uuid not null references public.tenants (id),
  checkpoint_id uuid not null,
  site_id uuid not null,
  officer_id uuid not null,
  visited_at timestamptz not null default now(),
  latitude double precision,
  longitude double precision,
  accuracy_m double precision,
  distance_m double precision,
  outside_radius boolean not null default false,
  gps_unavailable boolean not null default false,
  outcome text check (outcome in ('done', 'issue')),
  note text,
  photo_paths text[] not null default '{}',
  video_paths text[] not null default '{}',
  signature_path text,
  completed_at timestamptz,
  unique (id, tenant_id),
  foreign key (checkpoint_id, tenant_id) references public.checkpoints (id, tenant_id),
  foreign key (site_id, tenant_id) references public.sites (id, tenant_id),
  foreign key (officer_id, tenant_id) references public.security_officers (id, tenant_id)
);
create index if not exists checkpoint_visits_tenant_idx on public.checkpoint_visits (tenant_id, visited_at desc);
create index if not exists checkpoint_visits_officer_idx on public.checkpoint_visits (officer_id, visited_at desc);

alter table public.checkpoint_visits enable row level security;
drop policy if exists checkpoint_visits_select on public.checkpoint_visits;
create policy checkpoint_visits_select on public.checkpoint_visits for select to authenticated
  using (
    tenant_id = public.current_tenant_id()
    and ((select public.has_permission('patrols.view')) or officer_id = (select public.operations_current_officer_id()))
  );
revoke all on public.checkpoint_visits from anon, authenticated;
grant select on public.checkpoint_visits to authenticated;

-- Evidence for a visit lives at <tenant>/<visit>/<file>, like a patrol's. The
-- officer may upload to their own visit for two hours, and read it afterwards.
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
  ) or exists (
    select 1 from public.checkpoint_visits v
    where v.id::text = p_session
      and v.officer_id = public.operations_current_officer_id()
      and (not p_in_progress or v.visited_at > now() - interval '2 hours')
  )
$$;

-- ---------------------------------------------------------------------------
-- Checkpoint by code (what the link page shows before recording anything)
-- ---------------------------------------------------------------------------
create or replace function public.checkpoint_by_code(p_token text)
returns jsonb
language plpgsql
stable
security definer
set search_path = public
as $$
declare
  c public.checkpoints%rowtype;
begin
  select cp.* into c from public.qr_codes q join public.checkpoints cp on cp.id = q.checkpoint_id
  where q.token = btrim(p_token) and q.status = 'active' and q.tenant_id = public.current_tenant_id()
    and cp.deleted_at is null;
  if not found then
    raise exception 'This isn''t an active checkpoint code for your company. It may have been replaced; ask your supervisor.' using errcode = '02000';
  end if;
  return jsonb_build_object(
    'checkpoint_id', c.id, 'name', c.name, 'site_id', c.site_id,
    'site_name', (select name from public.sites where id = c.site_id),
    'active', c.status = 'active',
    'requires_photo', c.scan_requires_photo, 'requires_video', c.scan_requires_video,
    'requires_signature', c.scan_requires_signature, 'requires_note', c.scan_requires_note
  );
end;
$$;
revoke all on function public.checkpoint_by_code(text) from public, anon;
grant execute on function public.checkpoint_by_code(text) to authenticated;

-- ---------------------------------------------------------------------------
-- Record an unscheduled visit
-- ---------------------------------------------------------------------------
create or replace function public.checkpoint_visit_start(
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
  c public.checkpoints%rowtype;
  v_distance double precision;
  v_radius integer := 100;
  v_id uuid;
begin
  if v_officer is null then
    raise exception 'Only active security officers can record checkpoint visits' using errcode = '42501';
  end if;
  select cp.* into c from public.qr_codes q join public.checkpoints cp on cp.id = q.checkpoint_id
  where q.token = btrim(p_token) and q.status = 'active' and q.tenant_id = v_tenant and cp.deleted_at is null;
  if not found then
    raise exception 'This isn''t an active checkpoint code for your company. It may have been replaced; ask your supervisor.' using errcode = '02000';
  end if;
  if c.status <> 'active' then
    raise exception 'Checkpoint "%" is inactive', c.name using errcode = '22023';
  end if;

  v_distance := public.distance_m(p_latitude, p_longitude, c.latitude::double precision, c.longitude::double precision);
  insert into public.checkpoint_visits (
    tenant_id, checkpoint_id, site_id, officer_id, latitude, longitude, accuracy_m,
    distance_m, outside_radius, gps_unavailable
  ) values (
    v_tenant, c.id, c.site_id, v_officer, p_latitude, p_longitude, p_accuracy_m,
    v_distance, coalesce(v_distance > v_radius, false), p_latitude is null or p_longitude is null
  ) returning id into v_id;

  return public.checkpoint_by_code(p_token) || jsonb_build_object(
    'visit_id', v_id, 'distance_m', round(v_distance::numeric), 'radius_m', v_radius,
    'outside_radius', coalesce(v_distance > v_radius, false), 'gps_unavailable', p_latitude is null or p_longitude is null
  );
end;
$$;
revoke all on function public.checkpoint_visit_start(text, double precision, double precision, double precision) from public, anon;
grant execute on function public.checkpoint_visit_start(text, double precision, double precision, double precision) to authenticated;

-- ---------------------------------------------------------------------------
-- Complete its form (same rules as the checkpoint check during a patrol)
-- ---------------------------------------------------------------------------
create or replace function public.checkpoint_visit_complete(
  p_visit uuid, p_outcome text, p_note text default null,
  p_photo_paths text[] default '{}', p_video_paths text[] default '{}', p_signature_path text default null
) returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  v public.checkpoint_visits%rowtype;
  c public.checkpoints%rowtype;
  v_prefix text;
  v_path text;
begin
  select * into v from public.checkpoint_visits
  where id = p_visit and tenant_id = public.current_tenant_id() for update;
  if not found or v.officer_id is distinct from public.operations_current_officer_id() then
    raise exception 'Visit not found' using errcode = '02000';
  end if;
  if v.visited_at < now() - interval '2 hours' then
    raise exception 'This visit is more than 2 hours old. Scan the checkpoint again.' using errcode = '22023';
  end if;
  if p_outcome not in ('done', 'issue') then
    raise exception 'Choose Done or Report issue' using errcode = '22023';
  end if;
  select * into c from public.checkpoints where id = v.checkpoint_id;

  if p_outcome = 'done' then
    if c.scan_requires_photo and coalesce(array_length(p_photo_paths, 1), 0) = 0 then
      raise exception 'A photo is required for this checkpoint' using errcode = '22023';
    end if;
    if c.scan_requires_video and coalesce(array_length(p_video_paths, 1), 0) = 0 then
      raise exception 'A video is required for this checkpoint' using errcode = '22023';
    end if;
    if c.scan_requires_signature and p_signature_path is null then
      raise exception 'A signature is required for this checkpoint' using errcode = '22023';
    end if;
  end if;
  if (c.scan_requires_note or p_outcome = 'issue') and coalesce(btrim(p_note), '') = '' then
    raise exception 'Add a note for this checkpoint' using errcode = '22023';
  end if;

  v_prefix := v.tenant_id::text || '/' || v.id::text || '/';
  foreach v_path in array coalesce(p_photo_paths, '{}') || coalesce(p_video_paths, '{}') || coalesce(array[p_signature_path], '{}') loop
    if v_path is not null and left(v_path, length(v_prefix)) <> v_prefix then
      raise exception 'Evidence file is not from this visit' using errcode = '42501';
    end if;
  end loop;

  update public.checkpoint_visits set
    outcome = p_outcome, note = nullif(btrim(p_note), ''),
    photo_paths = coalesce(p_photo_paths, '{}'), video_paths = coalesce(p_video_paths, '{}'),
    signature_path = p_signature_path, completed_at = now()
  where id = v.id;

  if p_outcome = 'issue' then
    perform public.operations_raise_alert(
      v.tenant_id, 'task_issue', 'medium',
      format('Issue reported at checkpoint "%s" (outside a patrol): %s', c.name, left(btrim(p_note), 200)),
      'checkpoint_visit_issue:' || v.id, v.site_id, null, null, v.checkpoint_id, v.officer_id, null);
  end if;
end;
$$;
revoke all on function public.checkpoint_visit_complete(uuid, text, text, text[], text[], text) from public, anon;
grant execute on function public.checkpoint_visit_complete(uuid, text, text, text[], text[], text) to authenticated;

notify pgrst, 'reload schema';
