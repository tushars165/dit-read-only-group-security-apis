-- Rostering phase 1-2: roster rules, post requirements, site bans, and checks
-- on every shift assignment (spec "Checks on every drop").
--
-- Decisions made here:
--   * Rules are set for the company, a client or a site; empty fields inherit
--     (site -> client -> company -> built-in default). Defaults: 12 h a day,
--     overtime warning past 40 h a week (US), 60 h a week, 8 h rest, 6 days and
--     5 nights in a row, continuous duty of 24 h or more is blocked.
--   * Blocks (can't be saved): overlap (existing trigger), inactive employee,
--     approved leave, banned at the site or client, a required licence missing,
--     rejected or expired on the shift date, continuous duty at the limit, and
--     short rest when the rule is set to block.
--   * Warnings (saved only with a reason, logged in roster_overrides with the
--     user): pending leave, outside the employee's availability, licence not
--     verified yet, short rest, back-to-back (double) shift, daily and weekly
--     hours, overtime, days and nights in a row.
--   * A night shift crosses midnight, starts at 20:00 or later, or before 04:00.
--     Back-to-back = less than 1 hour between shifts.
--   * Checks run in the database on every assignment and every change to a
--     shift's date, times, site or post, so every screen gets them. Writes
--     without a signed-in user (migrations, service jobs) skip them.

-- ---------------------------------------------------------------------------
-- Demand: posts on shifts, licence requirements
-- ---------------------------------------------------------------------------

alter table public.shifts
  add column if not exists post_id uuid references public.security_posts (id) on delete set null;
create index if not exists shifts_post_idx on public.shifts (post_id) where post_id is not null;

alter table public.security_posts
  add column if not exists required_license_type_ids uuid[] not null default '{}';

-- Which licence types count for an "armed officer" post.
alter table public.license_types
  add column if not exists counts_as_armed boolean not null default false;
update public.license_types set counts_as_armed = true
where name ilike '%weapon%' or name ilike '%firearm%' or name ilike '%armed%';

-- ---------------------------------------------------------------------------
-- Rules and bans
-- ---------------------------------------------------------------------------

create table if not exists public.roster_rules (
  id uuid primary key default gen_random_uuid(),
  tenant_id uuid not null default public.current_tenant_id() references public.tenants (id) on delete cascade,
  client_id uuid references public.clients (id) on delete cascade,
  site_id uuid references public.sites (id) on delete cascade,
  max_hours_day numeric(4, 1) check (max_hours_day > 0 and max_hours_day <= 24),
  weekly_ot_hours numeric(4, 1) check (weekly_ot_hours > 0),
  max_hours_week numeric(4, 1) check (max_hours_week > 0),
  min_rest_hours numeric(4, 1) check (min_rest_hours >= 0),
  short_rest_blocks boolean,
  max_days_in_row int check (max_days_in_row > 0),
  max_nights_in_row int check (max_nights_in_row > 0),
  max_continuous_hours numeric(4, 1) check (max_continuous_hours > 0),
  workweek_start int check (workweek_start between 0 and 6),
  updated_by uuid default auth.uid(),
  updated_at timestamptz not null default now(),
  check (client_id is null or site_id is null)
);
create unique index if not exists roster_rules_scope_uidx
  on public.roster_rules (tenant_id, coalesce(client_id, '00000000-0000-0000-0000-000000000000'::uuid), coalesce(site_id, '00000000-0000-0000-0000-000000000000'::uuid));

create table if not exists public.roster_bans (
  id uuid primary key default gen_random_uuid(),
  tenant_id uuid not null default public.current_tenant_id() references public.tenants (id) on delete cascade,
  employee_id uuid not null references public.employees (id) on delete cascade,
  client_id uuid references public.clients (id) on delete cascade,
  site_id uuid references public.sites (id) on delete cascade,
  reason text not null check (length(btrim(reason)) > 0),
  created_by uuid default auth.uid(),
  created_at timestamptz not null default now(),
  check ((client_id is null) <> (site_id is null))
);
create index if not exists roster_bans_employee_idx on public.roster_bans (employee_id);

create table if not exists public.roster_overrides (
  id uuid primary key default gen_random_uuid(),
  tenant_id uuid not null references public.tenants (id) on delete cascade,
  shift_id uuid references public.shifts (id) on delete cascade,
  employee_id uuid references public.employees (id) on delete cascade,
  rule text not null,
  message text not null,
  reason text not null,
  created_by uuid default auth.uid(),
  created_at timestamptz not null default now()
);
create index if not exists roster_overrides_shift_idx on public.roster_overrides (shift_id);
create index if not exists roster_overrides_tenant_idx on public.roster_overrides (tenant_id, created_at desc);

-- Effective rules for a site: site, then its client, then the company, then defaults.
create or replace function public.roster_rules_for(p_tenant uuid, p_site uuid)
returns jsonb
language sql
stable
security definer
set search_path = public
as $$
  with scoped as (
    select r.*, case when r.site_id is not null then 1 when r.client_id is not null then 2 else 3 end as rank
    from public.roster_rules r
    left join public.sites si on si.id = p_site
    where r.tenant_id = p_tenant
      and (r.site_id = p_site
        or (r.client_id is not null and r.client_id = si.client_id)
        or (r.site_id is null and r.client_id is null))
  )
  select jsonb_build_object(
    'max_hours_day', coalesce((select max_hours_day from scoped where max_hours_day is not null order by rank limit 1), 12),
    'weekly_ot_hours', coalesce((select weekly_ot_hours from scoped where weekly_ot_hours is not null order by rank limit 1), 40),
    'max_hours_week', coalesce((select max_hours_week from scoped where max_hours_week is not null order by rank limit 1), 60),
    'min_rest_hours', coalesce((select min_rest_hours from scoped where min_rest_hours is not null order by rank limit 1), 8),
    'short_rest_blocks', coalesce((select short_rest_blocks from scoped where short_rest_blocks is not null order by rank limit 1), false),
    'max_days_in_row', coalesce((select max_days_in_row from scoped where max_days_in_row is not null order by rank limit 1), 6),
    'max_nights_in_row', coalesce((select max_nights_in_row from scoped where max_nights_in_row is not null order by rank limit 1), 5),
    'max_continuous_hours', coalesce((select max_continuous_hours from scoped where max_continuous_hours is not null order by rank limit 1), 24),
    'workweek_start', coalesce((select workweek_start from scoped where workweek_start is not null order by rank limit 1), 0)
  )
$$;
revoke all on function public.roster_rules_for(uuid, uuid) from public, anon, authenticated;

-- ---------------------------------------------------------------------------
-- The checks
-- ---------------------------------------------------------------------------

create or replace function public.roster_is_night(p_start time, p_end time)
returns boolean
language sql
immutable
as $$
  select p_end <= p_start or p_start >= time '20:00' or p_start < time '04:00'
$$;

-- Returns [{rule, level: "block" | "warn", message}] for putting this employee
-- on this shift. p_shift_id (if the shift exists) is left out of their other shifts.
create or replace function public.roster_check_internal(
  p_tenant uuid, p_employee uuid, p_site uuid, p_post uuid,
  p_date date, p_start time, p_end time, p_shift_id uuid
)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  rules jsonb := public.roster_rules_for(p_tenant, p_site);
  v_tz text;
  v_starts timestamptz;
  v_ends timestamptz;
  v_hours numeric;
  v_name text;
  v_status text;
  v_site_name text;
  v_client uuid;
  v_out jsonb := '[]'::jsonb;
  v_post public.security_posts%rowtype;
  v_text text;
  v_num numeric;
  v_int int;
  v_prev timestamptz;
  v_next timestamptz;
  v_gap numeric;
  v_week date;
  v_chain_start timestamptz;
  v_chain_end timestamptz;
  v_changed boolean;
  v_lo date;
  v_hi date;
  lt record;
  c record;
begin
  select e.full_name, e.employment_status into v_name, v_status from public.employees e where e.id = p_employee;
  select si.name, si.client_id, coalesce(si.timezone, t.timezone, 'UTC') into v_site_name, v_client, v_tz
  from public.tenants t left join public.sites si on si.id = p_site where t.id = p_tenant;
  v_tz := coalesce(v_tz, 'UTC');
  v_starts := (p_date + p_start) at time zone v_tz;
  v_ends := (p_date + p_end + case when p_end <= p_start then interval '1 day' else interval '0' end) at time zone v_tz;
  v_hours := extract(epoch from (v_ends - v_starts)) / 3600;

  -- The employee's other shifts, near enough to matter.
  create temp table if not exists pg_temp.roster_other (shift_id uuid, shift_date date, starts_at timestamptz, ends_at timestamptz, night boolean, site_name text) on commit drop;
  truncate pg_temp.roster_other;
  insert into pg_temp.roster_other
  select s.id, s.shift_date, w.starts_at, w.ends_at, public.roster_is_night(s.start_time, s.end_time), si.name
  from public.shift_assignments a
  join public.shifts s on s.id = a.shift_id and s.status <> 'cancelled'
  join public.shift_windows w on w.shift_id = s.id
  left join public.sites si on si.id = s.site_id
  where a.employee_id = p_employee and a.status <> 'declined'
    and (p_shift_id is null or s.id <> p_shift_id)
    and s.shift_date between p_date - 40 and p_date + 40;

  if v_status is distinct from 'active' then
    v_out := v_out || jsonb_build_object('rule', 'inactive', 'level', 'block',
      'message', format('%s is not active (%s).', coalesce(v_name, 'This employee'), coalesce(v_status, 'unknown')));
  end if;

  select site_name, starts_at into v_text, v_prev from pg_temp.roster_other
  where starts_at < v_ends and v_starts < ends_at order by starts_at limit 1;
  if found then
    v_out := v_out || jsonb_build_object('rule', 'overlap', 'level', 'block',
      'message', format('%s already has a shift at %s that overlaps (%s).', v_name, coalesce(v_text, 'another site'), to_char(v_prev at time zone v_tz, 'DD Mon HH24:MI')));
  end if;

  -- Leave
  for c in
    select lt2.name as leave_name, lr.status, lr.start_date, lr.end_date
    from public.leave_requests lr join public.leave_types lt2 on lt2.id = lr.leave_type_id
    where lr.employee_id = p_employee and lr.status in ('approved', 'pending') and p_date between lr.start_date and lr.end_date
    order by (lr.status = 'approved') desc limit 1
  loop
    v_out := v_out || jsonb_build_object('rule', 'leave', 'level', case when c.status = 'approved' then 'block' else 'warn' end,
      'message', format('%s has %s %s leave from %s to %s.', v_name, case when c.status = 'approved' then 'approved' else 'requested' end,
        c.leave_name, to_char(c.start_date, 'DD Mon'), to_char(c.end_date, 'DD Mon')));
  end loop;

  -- Bans
  select b.reason into v_text from public.roster_bans b
  where b.employee_id = p_employee and (b.site_id = p_site or (b.client_id is not null and b.client_id = v_client)) limit 1;
  if found then
    v_out := v_out || jsonb_build_object('rule', 'banned', 'level', 'block',
      'message', format('%s is not allowed at %s: %s', v_name, coalesce(v_site_name, 'this site'), v_text));
  end if;

  -- Availability (only when the employee has set some)
  if exists (select 1 from public.employee_availability where employee_id = p_employee)
     and not exists (
       select 1 from public.employee_availability av
       where av.employee_id = p_employee and av.day_of_week = extract(dow from p_date)::int
         and p_start >= av.available_from and (p_end <= p_start or p_end <= av.available_to)
         and (p_end > p_start or av.available_to >= time '23:59')
     ) then
    v_out := v_out || jsonb_build_object('rule', 'availability', 'level', 'warn',
      'message', format('%s isn''t available %s %s–%s.', v_name, trim(to_char(p_date, 'Day')), to_char(p_start, 'HH24:MI'), to_char(p_end, 'HH24:MI')));
  end if;

  -- Licences the post needs
  if p_post is not null then
    select * into v_post from public.security_posts where id = p_post;
    for lt in
      select t.id, t.name, false as any_armed from public.license_types t where t.id = any (v_post.required_license_type_ids)
      union all
      select null, 'Armed officer licence', true where v_post.requires_armed
        and not exists (select 1 from public.license_types t where t.id = any (v_post.required_license_type_ids) and t.counts_as_armed)
    loop
      select ec.expires_on, ec.verification_status into c
      from public.employee_certifications ec
      left join public.license_types t on t.id = ec.license_type_id
      where ec.employee_id = p_employee
        and (ec.license_type_id = lt.id or (lt.any_armed and t.counts_as_armed))
      order by (ec.verification_status = 'verified') desc, ec.expires_on desc nulls first
      limit 1;
      if not found then
        v_out := v_out || jsonb_build_object('rule', 'licence', 'level', 'block',
          'message', format('%s needs %s, and %s has none on file.', v_post.name, lt.name, v_name));
      elsif c.verification_status = 'rejected' then
        v_out := v_out || jsonb_build_object('rule', 'licence', 'level', 'block',
          'message', format('%s''s %s was rejected.', v_name, lt.name));
      elsif c.expires_on is not null and c.expires_on < v_ends::date then
        v_out := v_out || jsonb_build_object('rule', 'licence', 'level', 'block',
          'message', format('%s''s %s expires %s, before this shift ends.', v_name, lt.name, to_char(c.expires_on, 'DD Mon YYYY')));
      elsif c.verification_status <> 'verified' then
        v_out := v_out || jsonb_build_object('rule', 'licence_unverified', 'level', 'warn',
          'message', format('%s''s %s hasn''t been verified yet.', v_name, lt.name));
      end if;
    end loop;
  end if;

  -- Rest and back-to-back shifts
  select max(ends_at) into v_prev from pg_temp.roster_other where ends_at <= v_starts;
  select min(starts_at) into v_next from pg_temp.roster_other where starts_at >= v_ends;
  foreach v_gap in array array[
    extract(epoch from (v_starts - v_prev)) / 3600,
    extract(epoch from (v_next - v_ends)) / 3600
  ] loop
    continue when v_gap is null;
    if v_gap < 1 then
      v_out := v_out || jsonb_build_object('rule', 'double_shift', 'level', 'warn',
        'message', format('Back-to-back with another shift for %s (double shift, counts as overtime).', v_name));
    elsif v_gap < (rules ->> 'min_rest_hours')::numeric then
      v_out := v_out || jsonb_build_object('rule', 'short_rest', 'level', case when (rules ->> 'short_rest_blocks')::boolean then 'block' else 'warn' end,
        'message', format('Only %s h rest between shifts for %s (minimum %s h).', round(v_gap, 1), v_name, rules ->> 'min_rest_hours'));
    end if;
  end loop;

  -- Continuous duty: this shift plus shifts joined to it with under 1 hour between.
  v_chain_start := v_starts; v_chain_end := v_ends;
  loop
    v_changed := false;
    select min(starts_at) into v_prev from pg_temp.roster_other where ends_at <= v_chain_start and ends_at > v_chain_start - interval '1 hour';
    if v_prev is not null then v_chain_start := v_prev; v_changed := true; end if;
    select max(ends_at) into v_next from pg_temp.roster_other where starts_at >= v_chain_end and starts_at < v_chain_end + interval '1 hour';
    if v_next is not null then v_chain_end := v_next; v_changed := true; end if;
    exit when not v_changed;
  end loop;
  v_num := extract(epoch from (v_chain_end - v_chain_start)) / 3600;
  if v_num >= (rules ->> 'max_continuous_hours')::numeric then
    v_out := v_out || jsonb_build_object('rule', 'continuous_duty', 'level', 'block',
      'message', format('%s would be on duty %s h without a break (limit %s h).', v_name, round(v_num, 1), rules ->> 'max_continuous_hours'));
  end if;

  -- Hours that day (by shift date)
  select coalesce(sum(extract(epoch from (ends_at - starts_at)) / 3600), 0) + v_hours into v_num
  from pg_temp.roster_other where shift_date = p_date;
  if v_num > (rules ->> 'max_hours_day')::numeric then
    v_out := v_out || jsonb_build_object('rule', 'hours_day', 'level', 'warn',
      'message', format('%s would work %s h on %s (limit %s h).', v_name, round(v_num, 1), to_char(p_date, 'DD Mon'), rules ->> 'max_hours_day'));
  end if;

  -- Hours that workweek
  v_week := p_date - ((extract(dow from p_date)::int - (rules ->> 'workweek_start')::int + 7) % 7);
  select coalesce(sum(extract(epoch from (ends_at - starts_at)) / 3600), 0) + v_hours into v_num
  from pg_temp.roster_other where shift_date between v_week and v_week + 6;
  if v_num > (rules ->> 'max_hours_week')::numeric then
    v_out := v_out || jsonb_build_object('rule', 'hours_week', 'level', 'warn',
      'message', format('%s would work %s h in the week of %s (limit %s h).', v_name, round(v_num, 1), to_char(v_week, 'DD Mon'), rules ->> 'max_hours_week'));
  elsif v_num > (rules ->> 'weekly_ot_hours')::numeric then
    v_out := v_out || jsonb_build_object('rule', 'overtime', 'level', 'warn',
      'message', format('%s would reach %s h in the week of %s: %s h overtime (after %s h).', v_name, round(v_num, 1), to_char(v_week, 'DD Mon'),
        round(v_num - (rules ->> 'weekly_ot_hours')::numeric, 1), rules ->> 'weekly_ot_hours'));
  end if;

  -- Days in a row, counting this one: from the last day off before to the first day off after.
  select coalesce(max(g::date), p_date - 41) into v_lo from generate_series(p_date - 40, p_date - 1, interval '1 day') g
  where not exists (select 1 from pg_temp.roster_other o where o.shift_date = g::date);
  select coalesce(min(g::date), p_date + 41) into v_hi from generate_series(p_date + 1, p_date + 40, interval '1 day') g
  where not exists (select 1 from pg_temp.roster_other o where o.shift_date = g::date);
  v_int := v_hi - v_lo - 1;
  if v_int > (rules ->> 'max_days_in_row')::int then
    v_out := v_out || jsonb_build_object('rule', 'days_in_row', 'level', 'warn',
      'message', format('%s would work %s days in a row with no day off (limit %s).', v_name, v_int, rules ->> 'max_days_in_row'));
  end if;

  -- Nights in a row, when this is a night shift
  if public.roster_is_night(p_start, p_end) then
    select coalesce(max(g::date), p_date - 41) into v_lo from generate_series(p_date - 40, p_date - 1, interval '1 day') g
    where not exists (select 1 from pg_temp.roster_other o where o.shift_date = g::date and o.night);
    select coalesce(min(g::date), p_date + 41) into v_hi from generate_series(p_date + 1, p_date + 40, interval '1 day') g
    where not exists (select 1 from pg_temp.roster_other o where o.shift_date = g::date and o.night);
    v_int := v_hi - v_lo - 1;
    if v_int > (rules ->> 'max_nights_in_row')::int then
      v_out := v_out || jsonb_build_object('rule', 'nights_in_row', 'level', 'warn',
        'message', format('%s would work %s nights in a row (limit %s).', v_name, v_int, rules ->> 'max_nights_in_row'));
    end if;
  end if;

  return v_out;
end;
$$;
revoke all on function public.roster_check_internal(uuid, uuid, uuid, uuid, date, time, time, uuid) from public, anon, authenticated;

-- For the shift form: check before saving.
create or replace function public.roster_check(
  p_employee uuid, p_site uuid, p_post uuid, p_date date, p_start time, p_end time, p_shift_id uuid default null
)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
begin
  if not public.has_permission('scheduling.view') then
    raise exception 'Permission "scheduling.view" is required' using errcode = '42501';
  end if;
  if not exists (select 1 from public.employees where id = p_employee and tenant_id = public.current_tenant_id()) then
    return '[]'::jsonb;
  end if;
  return public.roster_check_internal(public.current_tenant_id(), p_employee, p_site, p_post, p_date, p_start, p_end, p_shift_id);
end;
$$;
revoke all on function public.roster_check(uuid, uuid, uuid, date, time, time, uuid) from public, anon;
grant execute on function public.roster_check(uuid, uuid, uuid, date, time, time, uuid) to authenticated;

-- Enforce: blocks always stop the write; warnings need a reason, which is logged.
create or replace function public.roster_enforce(p_shift uuid, p_employee uuid)
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  s public.shifts%rowtype;
  v_checks jsonb;
  v_blocks text;
  v_warns text;
  v_reason text := nullif(btrim(current_setting('app.roster_override_reason', true)), '');
begin
  if auth.uid() is null then
    return;
  end if;
  select * into s from public.shifts where id = p_shift;
  if not found or s.status = 'cancelled' then
    return;
  end if;
  v_checks := public.roster_check_internal(s.tenant_id, p_employee, s.site_id, s.post_id, s.shift_date, s.start_time, s.end_time, s.id);
  -- Overlap keeps its own error code from the existing trigger.
  select string_agg(c ->> 'message', ' ') into v_blocks from jsonb_array_elements(v_checks) c
  where c ->> 'level' = 'block' and c ->> 'rule' <> 'overlap';
  if v_blocks is not null then
    raise exception '%', v_blocks using errcode = '22023';
  end if;
  select string_agg(c ->> 'message', ' ') into v_warns from jsonb_array_elements(v_checks) c where c ->> 'level' = 'warn';
  if v_warns is null then
    return;
  end if;
  if v_reason is null then
    raise exception 'Needs a reason to save: %', v_warns using errcode = 'RS001';
  end if;
  insert into public.roster_overrides (tenant_id, shift_id, employee_id, rule, message, reason)
  select s.tenant_id, s.id, p_employee, c ->> 'rule', c ->> 'message', v_reason
  from jsonb_array_elements(v_checks) c where c ->> 'level' = 'warn';
end;
$$;
revoke all on function public.roster_enforce(uuid, uuid) from public, anon, authenticated;

create or replace function public.shift_assignments_roster_check()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
begin
  if new.status = 'declined' then
    return null;
  end if;
  if tg_op = 'UPDATE' and old.employee_id = new.employee_id and old.shift_id = new.shift_id and old.status <> 'declined' then
    return null;
  end if;
  perform public.roster_enforce(new.shift_id, new.employee_id);
  return null;
end;
$$;

drop trigger if exists shift_assignments_roster_check on public.shift_assignments;
create trigger shift_assignments_roster_check after insert or update on public.shift_assignments
  for each row execute function public.shift_assignments_roster_check();

create or replace function public.shifts_roster_check()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
declare
  v_emp uuid;
begin
  if new.status = 'cancelled' then
    return null;
  end if;
  if (new.shift_date, new.start_time, new.end_time, new.site_id, new.post_id) is not distinct from
     (old.shift_date, old.start_time, old.end_time, old.site_id, old.post_id)
     and old.status <> 'cancelled' then
    return null;
  end if;
  for v_emp in select employee_id from public.shift_assignments where shift_id = new.id and status <> 'declined' loop
    perform public.roster_enforce(new.id, v_emp);
  end loop;
  return null;
end;
$$;

drop trigger if exists shifts_roster_check on public.shifts;
create trigger shifts_roster_check after update on public.shifts
  for each row execute function public.shifts_roster_check();

-- ---------------------------------------------------------------------------
-- save_shift: post and override reason
-- ---------------------------------------------------------------------------

drop function if exists public.save_shift(uuid, uuid, uuid, date, time, time, uuid, text, text);
create or replace function public.save_shift(
  p_shift_id uuid,
  p_site_id uuid,
  p_employee_id uuid,
  p_shift_date date,
  p_start_time time,
  p_end_time time,
  p_template_id uuid default null,
  p_status text default null,
  p_notes text default null,
  p_post_id uuid default null,
  p_override_reason text default null
)
returns uuid
language plpgsql
security invoker
set search_path = public
as $$
declare
  v_id uuid := p_shift_id;
begin
  if p_post_id is not null and not exists (select 1 from public.security_posts where id = p_post_id and site_id = p_site_id) then
    raise exception 'That post isn''t at this site' using errcode = '22023';
  end if;
  perform set_config('app.roster_override_reason', coalesce(p_override_reason, ''), true);
  if v_id is null then
    insert into public.shifts (tenant_id, site_id, post_id, shift_template_id, shift_date, start_time, end_time, status, notes)
    values (public.current_tenant_id(), p_site_id, p_post_id, p_template_id, p_shift_date, p_start_time, p_end_time, coalesce(p_status, 'draft'), p_notes)
    returning id into v_id;
  else
    -- Drop officers who are coming off the shift first, so only the officer
    -- staying on it is checked against the new date and times.
    delete from public.shift_assignments
    where shift_id = v_id and (p_employee_id is null or employee_id <> p_employee_id);
    update public.shifts
    set site_id = p_site_id, post_id = p_post_id, shift_template_id = p_template_id, shift_date = p_shift_date,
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
  perform set_config('app.roster_override_reason', '', true);
  return v_id;
end;
$$;
revoke all on function public.save_shift(uuid, uuid, uuid, date, time, time, uuid, text, text, uuid, text) from public, anon;
grant execute on function public.save_shift(uuid, uuid, uuid, date, time, time, uuid, text, text, uuid, text) to authenticated;

-- Fill from defaults skips anyone a check blocks or warns about, and says how many.
drop function if exists public.fill_shifts_from_defaults(uuid, date, date, uuid);
create or replace function public.fill_shifts_from_defaults(
  p_site_id uuid,
  p_from date,
  p_to date,
  p_template_id uuid
)
returns jsonb
language plpgsql
security invoker
set search_path = public
as $$
declare
  v_template public.shift_templates%rowtype;
  v_count int := 0;
  v_skipped jsonb := '[]'::jsonb;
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
    select es.employee_id, e.full_name, d::date as day
    from public.employee_sites es
    join public.employees e on e.id = es.employee_id and e.employment_status = 'active'
    cross join generate_series(p_from, p_to, interval '1 day') d
    where es.site_id = p_site_id and es.is_default
      and not exists (
        select 1 from public.shift_assignments a join public.shifts s on s.id = a.shift_id
        where a.employee_id = es.employee_id and s.site_id = p_site_id and s.shift_date = d::date and s.status <> 'cancelled'
      )
    order by d, e.full_name
  loop
    begin
      perform public.save_shift(null, p_site_id, r.employee_id, r.day, v_template.start_time, v_template.end_time, p_template_id);
      v_count := v_count + 1;
    exception when sqlstate '23P01' or sqlstate '22023' or sqlstate 'RS001' then
      -- Busy, blocked or needs a reason: leave it for a manual decision.
      v_skipped := v_skipped || jsonb_build_object('date', r.day, 'name', r.full_name, 'reason', sqlerrm);
    end;
  end loop;
  return jsonb_build_object('created', v_count, 'skipped', v_skipped);
end;
$$;
revoke all on function public.fill_shifts_from_defaults(uuid, date, date, uuid) from public, anon;
grant execute on function public.fill_shifts_from_defaults(uuid, date, date, uuid) to authenticated;

-- ---------------------------------------------------------------------------
-- Access
-- ---------------------------------------------------------------------------

alter table public.roster_rules enable row level security;
alter table public.roster_bans enable row level security;
alter table public.roster_overrides enable row level security;

do $$
declare
  t text;
begin
  foreach t in array array['roster_rules', 'roster_bans'] loop
    execute format('drop policy if exists %I on public.%I', t || '_select', t);
    execute format('drop policy if exists %I on public.%I', t || '_insert', t);
    execute format('drop policy if exists %I on public.%I', t || '_update', t);
    execute format('drop policy if exists %I on public.%I', t || '_delete', t);
    execute format('create policy %I on public.%I for select to authenticated using (tenant_id = public.current_tenant_id() and (select public.has_permission(''scheduling.view'')))', t || '_select', t);
    execute format('create policy %I on public.%I for insert to authenticated with check (tenant_id = public.current_tenant_id() and (select public.has_permission(''scheduling.manage'')))', t || '_insert', t);
    execute format('create policy %I on public.%I for update to authenticated using (tenant_id = public.current_tenant_id() and (select public.has_permission(''scheduling.manage''))) with check (tenant_id = public.current_tenant_id())', t || '_update', t);
    execute format('create policy %I on public.%I for delete to authenticated using (tenant_id = public.current_tenant_id() and (select public.has_permission(''scheduling.manage'')))', t || '_delete', t);
    execute format('drop trigger if exists %I on public.%I', t || '_audit', t);
    execute format('create trigger %I after insert or update or delete on public.%I for each row execute function public.operations_audit_trigger()', t || '_audit', t);
  end loop;
end $$;

-- The override log is written only by the checks and never edited.
drop policy if exists roster_overrides_select on public.roster_overrides;
create policy roster_overrides_select on public.roster_overrides for select to authenticated
  using (tenant_id = public.current_tenant_id() and (select public.has_permission('scheduling.view')));

drop trigger if exists roster_rules_updated_at on public.roster_rules;
create trigger roster_rules_updated_at before update on public.roster_rules
  for each row execute function public.set_updated_at();

grant select, insert, update, delete on public.roster_rules, public.roster_bans to authenticated;
grant select on public.roster_overrides to authenticated;

notify pgrst, 'reload schema';
