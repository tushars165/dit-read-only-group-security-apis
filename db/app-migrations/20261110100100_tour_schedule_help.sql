-- Scheduling guard tours: say why a tour can't be scheduled and what would work.
--
-- 1. The check that the officer is assigned to the site now uses the site's own
--    date (it used UTC, so evening tours could be refused or let through by a day)
--    and its messages name the officer, site, date and their assignment dates.
--    Code 22023 so the app shows the message as written.
-- 2. tour_schedule_options(route): for the route's site, every active officer with
--    their assignment dates there and their published shifts there over the next
--    two weeks, so the form can list assigned officers first and offer times.

create or replace function public.guard_tours_validate()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
declare
  v_route public.patrol_routes%rowtype;
  v_officer_status text;
  v_officer_name text;
  v_site_name text;
  v_tz text;
  v_date date;
  v_ranges text;
begin
  if new.status <> 'scheduled' then
    return new;
  end if;
  select * into v_route from public.patrol_routes where id = new.route_id and deleted_at is null;
  if not found then
    raise exception 'That route no longer exists' using errcode = '22023';
  end if;
  if v_route.status <> 'active' then
    raise exception 'Route "%" is inactive. Activate it before scheduling tours.', v_route.name using errcode = '22023';
  end if;

  select o.status, e.full_name into v_officer_status, v_officer_name
  from public.security_officers o join public.employees e on e.id = o.employee_id
  where o.id = new.officer_id and o.deleted_at is null;
  if v_officer_status is distinct from 'active' then
    raise exception '% is not an active officer, so they can''t be scheduled.', coalesce(v_officer_name, 'This officer') using errcode = '22023';
  end if;

  select si.name, coalesce(si.timezone, t.timezone, 'UTC') into v_site_name, v_tz
  from public.sites si join public.tenants t on t.id = si.tenant_id
  where si.id = new.site_id;
  v_date := (new.scheduled_start at time zone coalesce(v_tz, 'UTC'))::date;

  if not exists (
    select 1 from public.officer_assignments a
    where a.officer_id = new.officer_id
      and a.site_id = new.site_id
      and a.status <> 'cancelled'
      and v_date between a.start_date and coalesce(a.end_date, 'infinity'::date)
  ) then
    select string_agg(
      to_char(a.start_date, 'DD Mon YYYY') || ' to ' || coalesce(to_char(a.end_date, 'DD Mon YYYY'), 'open-ended'),
      '; ' order by a.start_date)
    into v_ranges
    from public.officer_assignments a
    where a.officer_id = new.officer_id and a.site_id = new.site_id and a.status <> 'cancelled';
    if v_ranges is null then
      raise exception '% isn''t assigned to % at all. Assign them in Security → Assignments, or pick an officer who is.',
        v_officer_name, v_site_name using errcode = '22023';
    end if;
    raise exception '% isn''t assigned to % on %. Their assignments there: %.',
      v_officer_name, v_site_name, to_char(v_date, 'DD Mon YYYY'), v_ranges using errcode = '22023';
  end if;
  return new;
end;
$$;

create or replace function public.tour_schedule_options(p_route uuid)
returns jsonb
language plpgsql
stable
security definer
set search_path = public
as $$
declare
  v_tenant uuid := public.current_tenant_id();
  r public.patrol_routes%rowtype;
  v_site public.sites%rowtype;
  v_tz text;
begin
  if not (public.has_permission('patrols.manage') or public.has_permission('patrols.view')) then
    raise exception 'Permission "patrols.manage" is required to schedule tours' using errcode = '42501';
  end if;
  select * into r from public.patrol_routes where id = p_route and tenant_id = v_tenant and deleted_at is null;
  if not found then
    return null;
  end if;
  select * into v_site from public.sites where id = r.site_id;
  select coalesce(v_site.timezone, t.timezone, 'UTC') into v_tz from public.tenants t where t.id = v_tenant;

  return jsonb_build_object(
    'site_id', v_site.id,
    'site_name', v_site.name,
    'timezone', v_tz,
    'today', (now() at time zone v_tz)::date,
    'officers', coalesce((
      select jsonb_agg(jsonb_build_object(
        'officer_id', o.id,
        'name', e.full_name,
        'assignments', coalesce((
          select jsonb_agg(jsonb_build_object('start_date', a.start_date, 'end_date', a.end_date) order by a.start_date)
          from public.officer_assignments a
          where a.officer_id = o.id and a.site_id = v_site.id and a.status <> 'cancelled'
            and coalesce(a.end_date, 'infinity'::date) >= (now() at time zone v_tz)::date
        ), '[]'::jsonb),
        'shifts', coalesce((
          select jsonb_agg(jsonb_build_object('starts_at', w.starts_at, 'ends_at', w.ends_at) order by w.starts_at)
          from public.shift_assignments sa
          join public.shifts s on s.id = sa.shift_id
          join public.shift_windows w on w.shift_id = s.id
          where sa.employee_id = o.employee_id and sa.status <> 'declined' and s.status = 'published'
            and s.site_id = v_site.id
            and w.ends_at > now() and w.starts_at < now() + interval '14 days'
        ), '[]'::jsonb)
      ) order by e.full_name)
      from public.security_officers o
      join public.employees e on e.id = o.employee_id
      where o.tenant_id = v_tenant and o.deleted_at is null and o.status = 'active'
    ), '[]'::jsonb)
  );
end;
$$;
revoke all on function public.tour_schedule_options(uuid) from public, anon;
grant execute on function public.tour_schedule_options(uuid) to authenticated;

notify pgrst, 'reload schema';
