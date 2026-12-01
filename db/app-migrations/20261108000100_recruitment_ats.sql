-- Applicant tracking system (recruitment), in-app only. HR enters every applicant.
--
--   job_openings        a position to fill: draft -> pending_approval -> open -> on_hold / filled / closed
--   candidates          one person, one profile (duplicate email / phone is refused)
--   applications        a candidate applying to an opening, moving through the pipeline
--   application_stage_history, application_notes
--   interviews + interview_interviewers + interview_scorecards (1-5 ratings per criterion)
--   application_assessments  test results entered by HR (the Assessments app is for employees)
--   application_checks  compliance checklist (ID, background, references, drug test, licence)
--   offers              draft -> pending_approval -> approved -> sent -> accepted / declined / expired
--
-- Rules enforced here, not in the browser:
--   * Stages, opening and offer status only change through functions that log who / when / why.
--   * "Hired" only through recruitment_hire(): needs an accepted offer and every required check
--     cleared; it creates the employee record (status "onboarding") and starts onboarding.
--   * Offers (pay) are visible only to people with recruitment.manage or recruitment.approve.
--
-- Permissions:
--   recruitment.view       see openings, candidates, pipeline, interviews, reports
--   recruitment.manage     everything day to day: openings, candidates, stages, interviews, checks, offers
--   recruitment.interview  see candidates and submit interview scorecards (interviewers)
--   recruitment.approve    approve openings and offers; anonymize candidate data

insert into public.permissions (key, module, description, risk) values
  ('recruitment.view', 'recruitment', 'See openings, candidates, the pipeline, interviews and reports', 'medium'),
  ('recruitment.manage', 'recruitment', 'Manage openings, candidates, pipeline stages, interviews, checks and offers', 'high'),
  ('recruitment.interview', 'recruitment', 'See candidates and submit interview scorecards', 'low'),
  ('recruitment.approve', 'recruitment', 'Approve openings and offers; anonymize candidate data', 'high')
on conflict (key) do update set module = excluded.module, description = excluded.description, risk = excluded.risk;

insert into public.role_permissions (role_id, permission)
select r.id, g.permission
from (values
  ('hr_manager', 'recruitment.*'),
  ('operations_manager', 'recruitment.view'),
  ('operations_manager', 'recruitment.interview'),
  ('site_manager', 'recruitment.interview'),
  ('security_supervisor', 'recruitment.interview')
) as g (role_key, permission)
join public.roles r on r.key = g.role_key and r.tenant_id is null
on conflict do nothing;

-- Company "admin" roles list permissions one by one.
insert into public.role_permissions (role_id, permission)
select r.id, p.permission
from public.roles r
cross join (values ('recruitment.view'), ('recruitment.manage'), ('recruitment.interview'), ('recruitment.approve')) as p (permission)
where r.key = 'admin'
on conflict do nothing;

alter table public.notifications drop constraint if exists notifications_source_check;
alter table public.notifications add constraint notifications_source_check
  check (source in ('security', 'fleet', 'facility', 'learning', 'assessments', 'invoicing', 'recruitment'));

-- ---------------------------------------------------------------------------
-- Access helpers
-- ---------------------------------------------------------------------------

create or replace function public.recruitment_can_view()
returns boolean language sql stable security definer set search_path = public as $$
  select public.has_permission('recruitment.view') or public.has_permission('recruitment.manage')
    or public.has_permission('recruitment.approve') or public.has_permission('recruitment.interview')
$$;
create or replace function public.recruitment_can_manage()
returns boolean language sql stable security definer set search_path = public as $$
  select public.has_permission('recruitment.manage')
$$;
-- Pay data (offers) is restricted.
create or replace function public.recruitment_can_money()
returns boolean language sql stable security definer set search_path = public as $$
  select public.has_permission('recruitment.manage') or public.has_permission('recruitment.approve')
$$;
revoke all on function public.recruitment_can_view(), public.recruitment_can_manage(), public.recruitment_can_money() from public, anon;
grant execute on function public.recruitment_can_view(), public.recruitment_can_manage(), public.recruitment_can_money() to authenticated;

-- App users are checked; maintenance (no signed-in user) and our own functions are not.
create or replace function public.recruitment_internal()
returns boolean language sql stable as $$
  select coalesce(current_setting('recruitment.internal', true), '') = 'on' or auth.uid() is null
$$;

-- ---------------------------------------------------------------------------
-- Tables
-- ---------------------------------------------------------------------------

create table if not exists public.job_openings (
  id uuid primary key default gen_random_uuid(),
  tenant_id uuid not null default public.current_tenant_id() references public.tenants (id),
  title text not null check (length(btrim(title)) > 0),
  department_id uuid references public.departments (id) on delete set null,
  designation_id uuid references public.designations (id) on delete set null,
  site_id uuid,
  positions integer not null default 1 check (positions between 1 and 500),
  employment_type text not null default 'full_time' check (employment_type in ('full_time', 'part_time', 'contract')),
  shift_type text,
  location text,
  pay_min numeric(12, 2) check (pay_min is null or pay_min >= 0),
  pay_max numeric(12, 2) check (pay_max is null or pay_max >= 0),
  description text,
  requirements text,
  requires_license boolean not null default false,
  license_notes text,
  min_age integer check (min_age is null or min_age between 16 and 80),
  requires_background_check boolean not null default true,
  closing_date date,
  status text not null default 'draft' check (status in ('draft', 'pending_approval', 'open', 'on_hold', 'filled', 'closed')),
  requested_by uuid default auth.uid(),
  approved_by uuid references auth.users (id) on delete set null,
  approved_at timestamptz,
  closed_reason text,
  created_by uuid default auth.uid(),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  unique (id, tenant_id),
  foreign key (site_id, tenant_id) references public.sites (id, tenant_id),
  check (pay_max is null or pay_min is null or pay_max >= pay_min)
);
create index if not exists job_openings_status_idx on public.job_openings (tenant_id, status);

create table if not exists public.candidates (
  id uuid primary key default gen_random_uuid(),
  tenant_id uuid not null default public.current_tenant_id() references public.tenants (id),
  full_name text not null check (length(btrim(full_name)) > 0),
  email text,
  phone text,
  date_of_birth date,
  address text,
  city text,
  experience_years numeric(4, 1) check (experience_years is null or experience_years >= 0),
  summary text,
  certifications text,
  source text not null default 'other' check (source in ('job_board', 'referral', 'walk_in', 'agency', 'other')),
  source_detail text,
  tags text[] not null default '{}',
  resume_path text,
  email_key text generated always as (nullif(lower(btrim(email)), '')) stored,
  phone_key text generated always as (nullif(regexp_replace(coalesce(phone, ''), '\D', '', 'g'), '')) stored,
  anonymized_at timestamptz,
  created_by uuid default auth.uid(),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  unique (id, tenant_id)
);
create unique index if not exists candidates_email_uidx on public.candidates (tenant_id, email_key) where email_key is not null;
create unique index if not exists candidates_phone_uidx on public.candidates (tenant_id, phone_key) where phone_key is not null;
create index if not exists candidates_name_idx on public.candidates (tenant_id, lower(full_name));

create table if not exists public.applications (
  id uuid primary key default gen_random_uuid(),
  tenant_id uuid not null default public.current_tenant_id() references public.tenants (id),
  candidate_id uuid not null,
  opening_id uuid not null,
  stage text not null default 'applied'
    check (stage in ('applied', 'screening', 'interview', 'assessment', 'background_check', 'offer', 'hired', 'rejected', 'withdrawn')),
  stage_changed_at timestamptz not null default now(),
  rejection_reason text,
  hired_at timestamptz,
  employee_id uuid references public.employees (id) on delete set null,
  created_by uuid default auth.uid(),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  unique (id, tenant_id),
  unique (candidate_id, opening_id),
  foreign key (candidate_id, tenant_id) references public.candidates (id, tenant_id),
  foreign key (opening_id, tenant_id) references public.job_openings (id, tenant_id)
);
create index if not exists applications_opening_idx on public.applications (tenant_id, opening_id, stage);

create table if not exists public.application_stage_history (
  id uuid primary key default gen_random_uuid(),
  tenant_id uuid not null,
  application_id uuid not null,
  from_stage text,
  to_stage text not null,
  note text,
  changed_by uuid default auth.uid(),
  changed_at timestamptz not null default now(),
  foreign key (application_id, tenant_id) references public.applications (id, tenant_id) on delete cascade
);
create index if not exists stage_history_app_idx on public.application_stage_history (application_id, changed_at);

create table if not exists public.application_notes (
  id uuid primary key default gen_random_uuid(),
  tenant_id uuid not null default public.current_tenant_id() references public.tenants (id),
  application_id uuid not null,
  body text not null check (length(btrim(body)) > 0),
  created_by uuid default auth.uid(),
  created_at timestamptz not null default now(),
  foreign key (application_id, tenant_id) references public.applications (id, tenant_id) on delete cascade
);
create index if not exists application_notes_app_idx on public.application_notes (application_id, created_at);

create table if not exists public.interviews (
  id uuid primary key default gen_random_uuid(),
  tenant_id uuid not null default public.current_tenant_id() references public.tenants (id),
  application_id uuid not null,
  interview_type text not null default 'in_person' check (interview_type in ('phone', 'video', 'in_person', 'panel')),
  scheduled_at timestamptz not null,
  duration_minutes integer not null default 30 check (duration_minutes between 5 and 480),
  location text,
  status text not null default 'scheduled' check (status in ('scheduled', 'completed', 'cancelled', 'no_show')),
  reminded_at timestamptz,
  created_by uuid default auth.uid(),
  created_at timestamptz not null default now(),
  unique (id, tenant_id),
  foreign key (application_id, tenant_id) references public.applications (id, tenant_id) on delete cascade
);
create index if not exists interviews_time_idx on public.interviews (tenant_id, scheduled_at);

create table if not exists public.interview_interviewers (
  interview_id uuid not null,
  employee_id uuid not null references public.employees (id) on delete cascade,
  tenant_id uuid not null,
  primary key (interview_id, employee_id),
  foreign key (interview_id, tenant_id) references public.interviews (id, tenant_id) on delete cascade
);

create table if not exists public.interview_scorecards (
  id uuid primary key default gen_random_uuid(),
  tenant_id uuid not null,
  interview_id uuid not null,
  interviewer_employee_id uuid not null references public.employees (id) on delete cascade,
  ratings jsonb not null,
  overall numeric(3, 2) not null,
  recommendation text not null check (recommendation in ('strong_yes', 'yes', 'no', 'strong_no')),
  comments text,
  submitted_at timestamptz not null default now(),
  unique (interview_id, interviewer_employee_id),
  foreign key (interview_id, tenant_id) references public.interviews (id, tenant_id) on delete cascade
);

create table if not exists public.application_assessments (
  id uuid primary key default gen_random_uuid(),
  tenant_id uuid not null default public.current_tenant_id() references public.tenants (id),
  application_id uuid not null,
  name text not null check (length(btrim(name)) > 0),
  score numeric(7, 2) check (score is null or score >= 0),
  max_score numeric(7, 2) not null default 100 check (max_score > 0),
  passed boolean,
  taken_on date not null default current_date,
  notes text,
  created_by uuid default auth.uid(),
  created_at timestamptz not null default now(),
  foreign key (application_id, tenant_id) references public.applications (id, tenant_id) on delete cascade,
  check (score is null or score <= max_score)
);
create index if not exists application_assessments_app_idx on public.application_assessments (application_id);

create table if not exists public.application_checks (
  id uuid primary key default gen_random_uuid(),
  tenant_id uuid not null,
  application_id uuid not null,
  check_type text not null check (check_type in ('id_verification', 'background_clearance', 'reference_check', 'drug_test', 'licence_verification')),
  status text not null default 'pending' check (status in ('pending', 'cleared', 'failed', 'not_required')),
  checked_on date,
  checked_by uuid,
  notes text,
  evidence_path text,
  updated_at timestamptz not null default now(),
  unique (application_id, check_type),
  foreign key (application_id, tenant_id) references public.applications (id, tenant_id) on delete cascade
);

create table if not exists public.offers (
  id uuid primary key default gen_random_uuid(),
  tenant_id uuid not null default public.current_tenant_id() references public.tenants (id),
  application_id uuid not null,
  position_title text not null check (length(btrim(position_title)) > 0),
  pay_amount numeric(12, 2) not null check (pay_amount >= 0),
  pay_period text not null default 'month' check (pay_period in ('hour', 'month', 'year')),
  start_date date not null,
  expiry_date date,
  terms text,
  status text not null default 'draft' check (status in ('draft', 'pending_approval', 'approved', 'sent', 'accepted', 'declined', 'expired', 'withdrawn')),
  approved_by uuid references auth.users (id) on delete set null,
  approved_at timestamptz,
  sent_at timestamptz,
  responded_at timestamptz,
  decline_reason text,
  created_by uuid default auth.uid(),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  unique (id, tenant_id),
  foreign key (application_id, tenant_id) references public.applications (id, tenant_id)
);
create unique index if not exists offers_one_active_uidx on public.offers (application_id)
  where status in ('draft', 'pending_approval', 'approved', 'sent', 'accepted');

-- ---------------------------------------------------------------------------
-- RLS
-- ---------------------------------------------------------------------------

alter table public.job_openings enable row level security;
alter table public.candidates enable row level security;
alter table public.applications enable row level security;
alter table public.application_stage_history enable row level security;
alter table public.application_notes enable row level security;
alter table public.interviews enable row level security;
alter table public.interview_interviewers enable row level security;
alter table public.interview_scorecards enable row level security;
alter table public.application_assessments enable row level security;
alter table public.application_checks enable row level security;
alter table public.offers enable row level security;

revoke insert, update, delete on public.applications, public.application_stage_history, public.interviews,
  public.interview_interviewers, public.interview_scorecards from anon, authenticated;
revoke delete on public.candidates, public.job_openings, public.offers, public.application_checks from anon, authenticated;
revoke insert on public.application_checks from anon, authenticated;

do $$
declare t text;
begin
  foreach t in array array['job_openings', 'candidates', 'applications', 'application_stage_history', 'application_notes',
    'interviews', 'interview_interviewers', 'interview_scorecards', 'application_assessments', 'application_checks'] loop
    execute format('drop policy if exists %I on public.%I', t || '_select', t);
    execute format('create policy %I on public.%I for select to authenticated using (tenant_id = public.current_tenant_id() and public.recruitment_can_view())', t || '_select', t);
  end loop;
end $$;

drop policy if exists offers_select on public.offers;
create policy offers_select on public.offers for select to authenticated
  using (tenant_id = public.current_tenant_id() and public.recruitment_can_money());

-- Direct edits by HR: openings, candidates, assessments, checks, notes, draft offers.
drop policy if exists job_openings_insert on public.job_openings;
create policy job_openings_insert on public.job_openings for insert to authenticated
  with check (tenant_id = public.current_tenant_id() and public.recruitment_can_manage());
drop policy if exists job_openings_update on public.job_openings;
create policy job_openings_update on public.job_openings for update to authenticated
  using (tenant_id = public.current_tenant_id() and public.recruitment_can_manage())
  with check (tenant_id = public.current_tenant_id());

drop policy if exists candidates_insert on public.candidates;
create policy candidates_insert on public.candidates for insert to authenticated
  with check (tenant_id = public.current_tenant_id() and public.recruitment_can_manage());
drop policy if exists candidates_update on public.candidates;
create policy candidates_update on public.candidates for update to authenticated
  using (tenant_id = public.current_tenant_id() and public.recruitment_can_manage() and anonymized_at is null)
  with check (tenant_id = public.current_tenant_id());

drop policy if exists application_notes_insert on public.application_notes;
create policy application_notes_insert on public.application_notes for insert to authenticated
  with check (tenant_id = public.current_tenant_id() and (public.recruitment_can_manage() or public.has_permission('recruitment.interview')));

drop policy if exists application_assessments_insert on public.application_assessments;
create policy application_assessments_insert on public.application_assessments for insert to authenticated
  with check (tenant_id = public.current_tenant_id() and public.recruitment_can_manage());
drop policy if exists application_assessments_update on public.application_assessments;
create policy application_assessments_update on public.application_assessments for update to authenticated
  using (tenant_id = public.current_tenant_id() and public.recruitment_can_manage())
  with check (tenant_id = public.current_tenant_id());
drop policy if exists application_assessments_delete on public.application_assessments;
create policy application_assessments_delete on public.application_assessments for delete to authenticated
  using (tenant_id = public.current_tenant_id() and public.recruitment_can_manage());

drop policy if exists application_checks_update on public.application_checks;
create policy application_checks_update on public.application_checks for update to authenticated
  using (tenant_id = public.current_tenant_id() and public.recruitment_can_manage())
  with check (tenant_id = public.current_tenant_id());

drop policy if exists offers_insert on public.offers;
create policy offers_insert on public.offers for insert to authenticated
  with check (tenant_id = public.current_tenant_id() and public.recruitment_can_manage());
drop policy if exists offers_update on public.offers;
create policy offers_update on public.offers for update to authenticated
  using (tenant_id = public.current_tenant_id() and public.recruitment_can_manage() and status = 'draft')
  with check (tenant_id = public.current_tenant_id());

-- ---------------------------------------------------------------------------
-- Guards (server-owned columns)
-- ---------------------------------------------------------------------------

create or replace function public.job_openings_guard()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if not public.recruitment_internal() then
    if tg_op = 'INSERT' then
      new.status := 'draft'; new.approved_by := null; new.approved_at := null; new.closed_reason := null;
    else
      new.status := old.status; new.approved_by := old.approved_by; new.approved_at := old.approved_at; new.closed_reason := old.closed_reason;
      new.tenant_id := old.tenant_id;
    end if;
  end if;
  new.updated_at := now();
  return new;
end;
$$;
drop trigger if exists job_openings_guard on public.job_openings;
create trigger job_openings_guard before insert or update on public.job_openings
  for each row execute function public.job_openings_guard();

create or replace function public.candidates_guard()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if not public.recruitment_internal() then
    if tg_op = 'INSERT' then new.anonymized_at := null; else new.anonymized_at := old.anonymized_at; new.tenant_id := old.tenant_id; end if;
  end if;
  new.updated_at := now();
  return new;
end;
$$;
drop trigger if exists candidates_guard on public.candidates;
create trigger candidates_guard before insert or update on public.candidates
  for each row execute function public.candidates_guard();

create or replace function public.application_checks_guard()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if not public.recruitment_internal() then
    new.application_id := old.application_id; new.check_type := old.check_type; new.tenant_id := old.tenant_id;
  end if;
  if new.status is distinct from old.status then
    new.checked_by := auth.uid();
    new.checked_on := coalesce(new.checked_on, current_date);
    if new.status = 'pending' then new.checked_by := null; new.checked_on := null; end if;
  end if;
  new.updated_at := now();
  return new;
end;
$$;
drop trigger if exists application_checks_guard on public.application_checks;
create trigger application_checks_guard before update on public.application_checks
  for each row execute function public.application_checks_guard();

create or replace function public.offers_guard()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if not public.recruitment_internal() then
    if tg_op = 'INSERT' then
      new.status := 'draft'; new.approved_by := null; new.approved_at := null; new.sent_at := null;
      new.responded_at := null; new.decline_reason := null;
    else
      new.status := old.status; new.approved_by := old.approved_by; new.approved_at := old.approved_at;
      new.sent_at := old.sent_at; new.responded_at := old.responded_at; new.decline_reason := old.decline_reason;
      new.application_id := old.application_id; new.tenant_id := old.tenant_id;
    end if;
  end if;
  new.updated_at := now();
  return new;
end;
$$;
drop trigger if exists offers_guard on public.offers;
create trigger offers_guard before insert or update on public.offers
  for each row execute function public.offers_guard();

drop trigger if exists job_openings_audit on public.job_openings;
create trigger job_openings_audit after insert or update or delete on public.job_openings
  for each row execute function public.operations_audit_trigger();
drop trigger if exists offers_audit on public.offers;
create trigger offers_audit after insert or update or delete on public.offers
  for each row execute function public.operations_audit_trigger();

-- ---------------------------------------------------------------------------
-- Notifications
-- ---------------------------------------------------------------------------

create or replace function public.recruitment_notify_user(p_tenant uuid, p_user uuid, p_title text, p_body text, p_link text)
returns void language sql security definer set search_path = public as $$
  insert into public.notifications (tenant_id, user_id, category, alert_type, severity, title, body, link_path, source)
  select p_tenant, p_user, 'recruitment', 'recruitment', 'low', p_title, p_body, p_link, 'recruitment'
  where p_user is not null
    and coalesce((select np.in_app from public.notification_preferences np where np.user_id = p_user and np.category = 'recruitment'), true)
$$;
revoke all on function public.recruitment_notify_user(uuid, uuid, text, text, text) from public, anon, authenticated;

-- Everyone holding "recruitment.<action>" (directly or via recruitment.* / * ), except the actor.
create or replace function public.recruitment_notify_holders(p_tenant uuid, p_action text, p_title text, p_body text, p_link text)
returns void language plpgsql security definer set search_path = public as $$
declare v_user uuid;
begin
  for v_user in
    select distinct ur.user_id
    from public.user_roles ur
    join public.roles r on r.key = ur.role and (r.tenant_id is null or r.tenant_id = ur.tenant_id)
    join public.role_permissions rp on rp.role_id = r.id
    where ur.tenant_id = p_tenant and not r.is_external
      and (ur.valid_from is null or ur.valid_from <= now())
      and (ur.valid_until is null or ur.valid_until > now())
      and rp.permission in ('recruitment.' || p_action, 'recruitment.*', '*.' || p_action, '*')
      and ur.user_id is distinct from auth.uid()
  loop
    perform public.recruitment_notify_user(p_tenant, v_user, p_title, p_body, p_link);
  end loop;
end;
$$;
revoke all on function public.recruitment_notify_holders(uuid, text, text, text, text) from public, anon, authenticated;

-- ---------------------------------------------------------------------------
-- Openings
-- ---------------------------------------------------------------------------

create or replace function public.recruitment_opening_status(p_opening uuid, p_action text, p_reason text default null)
returns public.job_openings
language plpgsql
security definer
set search_path = public
as $$
declare
  o public.job_openings%rowtype;
  v_filled integer;
begin
  select * into o from public.job_openings where id = p_opening and tenant_id = public.current_tenant_id() for update;
  if not found then raise exception 'Opening not found' using errcode = 'P0002'; end if;

  if p_action in ('approve', 'return') then
    if not public.has_permission('recruitment.approve') then
      raise exception 'You do not have permission to approve openings' using errcode = '42501';
    end if;
  elsif not public.recruitment_can_manage() then
    raise exception 'You do not have permission to change openings' using errcode = '42501';
  end if;

  perform set_config('recruitment.internal', 'on', true);
  if p_action = 'submit' then
    if o.status <> 'draft' then raise exception 'Only a draft can be submitted for approval' using errcode = '23514'; end if;
    update public.job_openings set status = 'pending_approval' where id = o.id returning * into o;
    perform public.recruitment_notify_holders(o.tenant_id, 'approve', 'Opening needs approval', o.title || ' is waiting for your approval.', '/recruitment/openings/' || o.id);
  elsif p_action = 'approve' then
    if o.status <> 'pending_approval' then raise exception 'That opening isn''t waiting for approval' using errcode = '23514'; end if;
    update public.job_openings set status = 'open', approved_by = auth.uid(), approved_at = now() where id = o.id returning * into o;
  elsif p_action = 'return' then
    if o.status <> 'pending_approval' then raise exception 'That opening isn''t waiting for approval' using errcode = '23514'; end if;
    update public.job_openings set status = 'draft', closed_reason = nullif(btrim(p_reason), '') where id = o.id returning * into o;
  elsif p_action = 'hold' then
    if o.status <> 'open' then raise exception 'Only an open opening can be put on hold' using errcode = '23514'; end if;
    update public.job_openings set status = 'on_hold' where id = o.id returning * into o;
  elsif p_action = 'reopen' then
    if o.status not in ('on_hold', 'closed', 'filled') then raise exception 'That opening is already open or not yet approved' using errcode = '23514'; end if;
    if o.approved_at is null then raise exception 'An opening must be approved before it can open' using errcode = '23514'; end if;
    select count(*) into v_filled from public.applications where opening_id = o.id and stage = 'hired';
    if v_filled >= o.positions then raise exception 'All positions are filled. Raise the number of positions first.' using errcode = '23514'; end if;
    update public.job_openings set status = 'open', closed_reason = null where id = o.id returning * into o;
  elsif p_action = 'close' then
    if o.status in ('closed', 'filled') then raise exception 'That opening is already closed' using errcode = '23514'; end if;
    update public.job_openings set status = 'closed', closed_reason = nullif(btrim(p_reason), '') where id = o.id returning * into o;
  else
    perform set_config('recruitment.internal', '', true);
    raise exception 'Unknown action' using errcode = '22023';
  end if;
  perform set_config('recruitment.internal', '', true);
  return o;
end;
$$;
revoke all on function public.recruitment_opening_status(uuid, text, text) from public, anon;
grant execute on function public.recruitment_opening_status(uuid, text, text) to authenticated;

-- ---------------------------------------------------------------------------
-- Candidates and applications
-- ---------------------------------------------------------------------------

create or replace function public.recruitment_find_candidate(p_email text, p_phone text)
returns table (id uuid, full_name text, email text, phone text)
language sql stable set search_path = public as $$
  select c.id, c.full_name, c.email, c.phone
  from public.candidates c
  where public.recruitment_can_view() and c.anonymized_at is null
    and ((nullif(lower(btrim(p_email)), '') is not null and c.email_key = lower(btrim(p_email)))
      or (nullif(regexp_replace(coalesce(p_phone, ''), '\D', '', 'g'), '') is not null
          and c.phone_key = regexp_replace(p_phone, '\D', '', 'g')))
$$;
revoke all on function public.recruitment_find_candidate(text, text) from public, anon;
grant execute on function public.recruitment_find_candidate(text, text) to authenticated;

-- Creates the application for an existing candidate; new applications start with the compliance checklist.
create or replace function public.recruitment_apply(p_candidate uuid, p_opening uuid)
returns uuid
language plpgsql
security definer
set search_path = public
as $$
declare
  v_tenant uuid := public.current_tenant_id();
  c public.candidates%rowtype;
  o public.job_openings%rowtype;
  v_app uuid;
begin
  if not public.recruitment_can_manage() then
    raise exception 'You do not have permission to add applicants' using errcode = '42501';
  end if;
  select * into c from public.candidates where id = p_candidate and tenant_id = v_tenant;
  if not found or c.anonymized_at is not null then raise exception 'Candidate not found' using errcode = 'P0002'; end if;
  select * into o from public.job_openings where id = p_opening and tenant_id = v_tenant;
  if not found then raise exception 'Opening not found' using errcode = 'P0002'; end if;
  if o.status <> 'open' then raise exception 'That opening isn''t open for applications (status: %)', o.status using errcode = '23514'; end if;
  if o.closing_date is not null and o.closing_date < current_date then
    raise exception 'The closing date for that opening has passed' using errcode = '23514';
  end if;
  if o.min_age is not null and c.date_of_birth is not null
     and extract(year from age(current_date, c.date_of_birth)) < o.min_age then
    raise exception 'The candidate is below the minimum age (%) for this opening', o.min_age using errcode = '23514';
  end if;
  if exists (select 1 from public.applications where candidate_id = c.id and opening_id = o.id) then
    raise exception '% has already applied to this opening', c.full_name using errcode = '23505';
  end if;

  perform set_config('recruitment.internal', 'on', true);
  insert into public.applications (tenant_id, candidate_id, opening_id) values (v_tenant, c.id, o.id) returning id into v_app;
  insert into public.application_stage_history (tenant_id, application_id, from_stage, to_stage, note)
    values (v_tenant, v_app, null, 'applied', 'Application added');
  insert into public.application_checks (tenant_id, application_id, check_type, status)
  select v_tenant, v_app, t.check_type,
    case when (t.check_type = 'background_clearance' and not o.requires_background_check)
           or (t.check_type = 'licence_verification' and not o.requires_license)
         then 'not_required' else 'pending' end
  from (values ('id_verification'), ('background_clearance'), ('reference_check'), ('drug_test'), ('licence_verification')) as t (check_type);
  perform set_config('recruitment.internal', '', true);
  return v_app;
end;
$$;
revoke all on function public.recruitment_apply(uuid, uuid) from public, anon;
grant execute on function public.recruitment_apply(uuid, uuid) to authenticated;

-- New applicant: creates the candidate (refusing duplicates) and the application in one step.
create or replace function public.recruitment_add_applicant(p_candidate jsonb, p_opening uuid)
returns uuid
language plpgsql
security definer
set search_path = public
as $$
declare
  v_tenant uuid := public.current_tenant_id();
  v_cand uuid;
  v_dupe record;
begin
  if not public.recruitment_can_manage() then
    raise exception 'You do not have permission to add applicants' using errcode = '42501';
  end if;
  select * into v_dupe from public.recruitment_find_candidate(p_candidate ->> 'email', p_candidate ->> 'phone') limit 1;
  if found then
    raise exception 'A candidate with that email or phone already exists: %. Open their profile and apply them to the opening instead.', v_dupe.full_name
      using errcode = '23505';
  end if;
  insert into public.candidates (tenant_id, full_name, email, phone, date_of_birth, address, city, experience_years,
    summary, certifications, source, source_detail, tags)
  values (v_tenant, btrim(p_candidate ->> 'full_name'), nullif(btrim(p_candidate ->> 'email'), ''), nullif(btrim(p_candidate ->> 'phone'), ''),
    nullif(p_candidate ->> 'date_of_birth', '')::date, nullif(btrim(p_candidate ->> 'address'), ''), nullif(btrim(p_candidate ->> 'city'), ''),
    nullif(p_candidate ->> 'experience_years', '')::numeric, nullif(btrim(p_candidate ->> 'summary'), ''),
    nullif(btrim(p_candidate ->> 'certifications'), ''), coalesce(nullif(p_candidate ->> 'source', ''), 'other'),
    nullif(btrim(p_candidate ->> 'source_detail'), ''), '{}')
  returning id into v_cand;
  if p_opening is null then
    return v_cand;
  end if;
  return public.recruitment_apply(v_cand, p_opening);
end;
$$;
revoke all on function public.recruitment_add_applicant(jsonb, uuid) from public, anon;
grant execute on function public.recruitment_add_applicant(jsonb, uuid) to authenticated;

create or replace function public.recruitment_move_stage(p_application uuid, p_stage text, p_note text default null, p_reason text default null)
returns public.applications
language plpgsql
security definer
set search_path = public
as $$
declare
  a public.applications%rowtype;
  v_prev text;
begin
  if not public.recruitment_can_manage() then
    raise exception 'You do not have permission to move applicants' using errcode = '42501';
  end if;
  if p_stage not in ('applied', 'screening', 'interview', 'assessment', 'background_check', 'offer', 'rejected', 'withdrawn') then
    raise exception 'Candidates are marked hired with the Hire button, once an offer is accepted' using errcode = '23514';
  end if;
  select * into a from public.applications where id = p_application and tenant_id = public.current_tenant_id() for update;
  if not found then raise exception 'Application not found' using errcode = 'P0002'; end if;
  if a.stage = 'hired' then raise exception 'This candidate has already been hired' using errcode = '23514'; end if;
  if a.stage = p_stage then return a; end if;
  if p_stage = 'rejected' and nullif(btrim(p_reason), '') is null then
    raise exception 'Give a reason for rejecting this candidate' using errcode = '23514';
  end if;

  perform set_config('recruitment.internal', 'on', true);
  v_prev := a.stage;
  update public.applications
     set stage = p_stage, stage_changed_at = now(),
         rejection_reason = case when p_stage = 'rejected' then btrim(p_reason) else null end
   where id = a.id returning * into a;
  insert into public.application_stage_history (tenant_id, application_id, from_stage, to_stage, note)
    values (a.tenant_id, a.id, v_prev, p_stage, coalesce(nullif(btrim(p_note), ''), nullif(btrim(p_reason), '')));
  if p_stage in ('rejected', 'withdrawn') then
    update public.offers set status = 'withdrawn'
     where application_id = a.id and status in ('draft', 'pending_approval', 'approved', 'sent');
  end if;
  perform set_config('recruitment.internal', '', true);
  return a;
end;
$$;
revoke all on function public.recruitment_move_stage(uuid, text, text, text) from public, anon;
grant execute on function public.recruitment_move_stage(uuid, text, text, text) to authenticated;

-- ---------------------------------------------------------------------------
-- Interviews and scorecards
-- ---------------------------------------------------------------------------

create or replace function public.recruitment_schedule_interview(
  p_application uuid, p_type text, p_at timestamptz, p_duration integer, p_location text, p_interviewers uuid[])
returns uuid
language plpgsql
security definer
set search_path = public
as $$
declare
  a public.applications%rowtype;
  v_id uuid;
  v_name text;
  v_title text;
  e record;
begin
  if not public.recruitment_can_manage() then
    raise exception 'You do not have permission to schedule interviews' using errcode = '42501';
  end if;
  select * into a from public.applications where id = p_application and tenant_id = public.current_tenant_id();
  if not found then raise exception 'Application not found' using errcode = 'P0002'; end if;
  if a.stage in ('hired', 'rejected', 'withdrawn') then raise exception 'That application is closed' using errcode = '23514'; end if;
  if p_at < now() - interval '1 hour' then raise exception 'Choose a time in the future' using errcode = '23514'; end if;
  if coalesce(array_length(p_interviewers, 1), 0) = 0 then raise exception 'Choose at least one interviewer' using errcode = '23514'; end if;
  if exists (select 1 from unnest(p_interviewers) x
             where not exists (select 1 from public.employees where id = x and tenant_id = a.tenant_id and employment_status = 'active')) then
    raise exception 'Interviewers must be active employees of this company' using errcode = '23514';
  end if;

  perform set_config('recruitment.internal', 'on', true);
  insert into public.interviews (tenant_id, application_id, interview_type, scheduled_at, duration_minutes, location)
    values (a.tenant_id, a.id, p_type, p_at, coalesce(p_duration, 30), nullif(btrim(p_location), ''))
    returning id into v_id;
  insert into public.interview_interviewers (interview_id, employee_id, tenant_id)
    select v_id, x, a.tenant_id from unnest(p_interviewers) x;
  if a.stage in ('applied', 'screening') then
    update public.applications set stage = 'interview', stage_changed_at = now() where id = a.id;
    insert into public.application_stage_history (tenant_id, application_id, from_stage, to_stage, note)
      values (a.tenant_id, a.id, a.stage, 'interview', 'Interview scheduled');
  end if;
  perform set_config('recruitment.internal', '', true);

  select c.full_name, o.title into v_name, v_title
    from public.candidates c, public.job_openings o where c.id = a.candidate_id and o.id = a.opening_id;
  for e in select user_id from public.employees where id = any (p_interviewers) and user_id is not null loop
    perform public.recruitment_notify_user(a.tenant_id, e.user_id, 'Interview scheduled',
      'You are interviewing ' || v_name || ' for ' || v_title || ' on ' || to_char(p_at at time zone 'utc', 'Mon DD, HH24:MI') || ' UTC.',
      '/recruitment/applications/' || a.id);
  end loop;
  return v_id;
end;
$$;
revoke all on function public.recruitment_schedule_interview(uuid, text, timestamptz, integer, text, uuid[]) from public, anon;
grant execute on function public.recruitment_schedule_interview(uuid, text, timestamptz, integer, text, uuid[]) to authenticated;

create or replace function public.recruitment_interview_status(p_interview uuid, p_status text)
returns void
language plpgsql
security definer
set search_path = public
as $$
declare i public.interviews%rowtype;
begin
  select * into i from public.interviews where id = p_interview and tenant_id = public.current_tenant_id();
  if not found then raise exception 'Interview not found' using errcode = 'P0002'; end if;
  if p_status not in ('completed', 'cancelled', 'no_show') then raise exception 'Unknown status' using errcode = '22023'; end if;
  if not (public.recruitment_can_manage()
          or (p_status = 'completed' and exists (select 1 from public.interview_interviewers ii
                where ii.interview_id = i.id and ii.employee_id = public.current_employee_id()))) then
    raise exception 'You do not have permission to change this interview' using errcode = '42501';
  end if;
  if i.status <> 'scheduled' then raise exception 'That interview is already %', i.status using errcode = '23514'; end if;
  perform set_config('recruitment.internal', 'on', true);
  update public.interviews set status = p_status where id = i.id;
  perform set_config('recruitment.internal', '', true);
end;
$$;
revoke all on function public.recruitment_interview_status(uuid, text) from public, anon;
grant execute on function public.recruitment_interview_status(uuid, text) to authenticated;

create or replace function public.recruitment_submit_scorecard(p_interview uuid, p_ratings jsonb, p_recommendation text, p_comments text)
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  i public.interviews%rowtype;
  v_emp uuid := public.current_employee_id();
  k text;
  v numeric;
  v_sum numeric := 0;
  v_n integer := 0;
begin
  select * into i from public.interviews where id = p_interview and tenant_id = public.current_tenant_id();
  if not found then raise exception 'Interview not found' using errcode = 'P0002'; end if;
  if not (public.has_permission('recruitment.interview') or public.recruitment_can_manage()) then
    raise exception 'You do not have permission to submit scorecards' using errcode = '42501';
  end if;
  if v_emp is null or not exists (select 1 from public.interview_interviewers where interview_id = i.id and employee_id = v_emp) then
    raise exception 'Only an interviewer listed on this interview can submit its scorecard' using errcode = '42501';
  end if;
  if i.status not in ('scheduled', 'completed') then raise exception 'That interview was cancelled' using errcode = '23514'; end if;
  for k, v in select key, value::text::numeric from jsonb_each(p_ratings) loop
    if k not in ('communication', 'reliability', 'physical_fitness', 'professionalism', 'experience') then
      raise exception 'Unknown criterion "%"', k using errcode = '22023';
    end if;
    if v < 1 or v > 5 or v <> trunc(v) then raise exception 'Ratings are whole numbers from 1 to 5' using errcode = '23514'; end if;
    v_sum := v_sum + v; v_n := v_n + 1;
  end loop;
  if v_n < 5 then raise exception 'Rate all five criteria' using errcode = '23514'; end if;
  if p_recommendation not in ('strong_yes', 'yes', 'no', 'strong_no') then raise exception 'Choose a recommendation' using errcode = '23514'; end if;

  insert into public.interview_scorecards (tenant_id, interview_id, interviewer_employee_id, ratings, overall, recommendation, comments)
  values (i.tenant_id, i.id, v_emp, p_ratings, round(v_sum / v_n, 2), p_recommendation, nullif(btrim(p_comments), ''))
  on conflict (interview_id, interviewer_employee_id) do update
    set ratings = excluded.ratings, overall = excluded.overall, recommendation = excluded.recommendation,
        comments = excluded.comments, submitted_at = now();
  perform set_config('recruitment.internal', 'on', true);
  update public.interviews set status = 'completed' where id = i.id and status = 'scheduled';
  perform set_config('recruitment.internal', '', true);
end;
$$;
revoke all on function public.recruitment_submit_scorecard(uuid, jsonb, text, text) from public, anon;
grant execute on function public.recruitment_submit_scorecard(uuid, jsonb, text, text) to authenticated;

-- Average interview score per application, for shortlisting and ranking.
create or replace view public.recruitment_application_scores with (security_invoker = on) as
select a.id as application_id, a.tenant_id,
  round(avg(s.overall), 2) as avg_score,
  count(s.id)::int as scorecards,
  (select count(*) from public.interviews i where i.application_id = a.id and i.status = 'scheduled')::int as upcoming_interviews,
  (select count(*) from public.application_checks c where c.application_id = a.id and c.status not in ('cleared', 'not_required'))::int as open_checks
from public.applications a
left join public.interviews i on i.application_id = a.id
left join public.interview_scorecards s on s.interview_id = i.id
group by a.id, a.tenant_id;
grant select on public.recruitment_application_scores to authenticated;

-- ---------------------------------------------------------------------------
-- Offers
-- ---------------------------------------------------------------------------

create or replace function public.recruitment_offer_status(p_offer uuid, p_action text, p_reason text default null)
returns public.offers
language plpgsql
security definer
set search_path = public
as $$
declare
  o public.offers%rowtype;
  v_name text;
begin
  select * into o from public.offers where id = p_offer and tenant_id = public.current_tenant_id() for update;
  if not found then raise exception 'Offer not found' using errcode = 'P0002'; end if;
  if p_action in ('approve', 'return') then
    if not public.has_permission('recruitment.approve') then
      raise exception 'You do not have permission to approve offers' using errcode = '42501';
    end if;
  elsif not public.recruitment_can_manage() then
    raise exception 'You do not have permission to change offers' using errcode = '42501';
  end if;
  select c.full_name into v_name from public.applications a join public.candidates c on c.id = a.candidate_id where a.id = o.application_id;

  perform set_config('recruitment.internal', 'on', true);
  if p_action = 'submit' then
    if o.status <> 'draft' then raise exception 'Only a draft offer can be submitted' using errcode = '23514'; end if;
    update public.offers set status = 'pending_approval' where id = o.id returning * into o;
    perform public.recruitment_notify_holders(o.tenant_id, 'approve', 'Offer needs approval', 'Offer for ' || v_name || ' is waiting for your approval.', '/recruitment/offers/' || o.id);
  elsif p_action = 'approve' then
    if o.status <> 'pending_approval' then raise exception 'That offer isn''t waiting for approval' using errcode = '23514'; end if;
    update public.offers set status = 'approved', approved_by = auth.uid(), approved_at = now() where id = o.id returning * into o;
    perform public.recruitment_notify_user(o.tenant_id, o.created_by, 'Offer approved', 'The offer for ' || v_name || ' was approved. You can send it now.', '/recruitment/offers/' || o.id);
  elsif p_action = 'return' then
    if o.status <> 'pending_approval' then raise exception 'That offer isn''t waiting for approval' using errcode = '23514'; end if;
    update public.offers set status = 'draft' where id = o.id returning * into o;
    perform public.recruitment_notify_user(o.tenant_id, o.created_by, 'Offer returned', 'The offer for ' || v_name || ' was sent back for changes.', '/recruitment/offers/' || o.id);
  elsif p_action = 'send' then
    if o.status <> 'approved' then raise exception 'Only an approved offer can be sent' using errcode = '23514'; end if;
    update public.offers set status = 'sent', sent_at = now() where id = o.id returning * into o;
    update public.applications set stage = 'offer', stage_changed_at = now()
      where id = o.application_id and stage in ('applied', 'screening', 'interview', 'assessment', 'background_check');
    if found then
      insert into public.application_stage_history (tenant_id, application_id, from_stage, to_stage, note)
        values (o.tenant_id, o.application_id, null, 'offer', 'Offer sent');
    end if;
  elsif p_action = 'accept' then
    if o.status <> 'sent' then raise exception 'Only a sent offer can be accepted' using errcode = '23514'; end if;
    update public.offers set status = 'accepted', responded_at = now() where id = o.id returning * into o;
  elsif p_action = 'decline' then
    if o.status <> 'sent' then raise exception 'Only a sent offer can be declined' using errcode = '23514'; end if;
    update public.offers set status = 'declined', responded_at = now(), decline_reason = nullif(btrim(p_reason), '') where id = o.id returning * into o;
  elsif p_action = 'withdraw' then
    if o.status not in ('draft', 'pending_approval', 'approved', 'sent') then raise exception 'That offer can''t be withdrawn' using errcode = '23514'; end if;
    update public.offers set status = 'withdrawn' where id = o.id returning * into o;
  else
    perform set_config('recruitment.internal', '', true);
    raise exception 'Unknown action' using errcode = '22023';
  end if;
  perform set_config('recruitment.internal', '', true);
  return o;
end;
$$;
revoke all on function public.recruitment_offer_status(uuid, text, text) from public, anon;
grant execute on function public.recruitment_offer_status(uuid, text, text) to authenticated;

-- ---------------------------------------------------------------------------
-- Hire: accepted offer + cleared checks -> employee record, onboarding starts
-- ---------------------------------------------------------------------------

create or replace function public.recruitment_hire(p_application uuid, p_employee_code text, p_start_date date default null)
returns uuid
language plpgsql
security definer
set search_path = public
as $$
declare
  a public.applications%rowtype;
  c public.candidates%rowtype;
  o public.job_openings%rowtype;
  f public.offers%rowtype;
  v_emp uuid;
  v_open integer;
  v_hired integer;
begin
  if not (public.recruitment_can_manage() and public.has_permission('employees.manage')) then
    raise exception 'Hiring needs both recruitment.manage and employees.manage' using errcode = '42501';
  end if;
  if nullif(btrim(p_employee_code), '') is null then raise exception 'Enter an employee code' using errcode = '23514'; end if;
  select * into a from public.applications where id = p_application and tenant_id = public.current_tenant_id() for update;
  if not found then raise exception 'Application not found' using errcode = 'P0002'; end if;
  if a.stage = 'hired' then raise exception 'This candidate has already been hired' using errcode = '23514'; end if;
  if a.stage in ('rejected', 'withdrawn') then raise exception 'Reopen the application before hiring' using errcode = '23514'; end if;
  select * into f from public.offers where application_id = a.id and status = 'accepted';
  if not found then raise exception 'There is no accepted offer for this candidate' using errcode = '23514'; end if;
  select count(*) into v_open from public.application_checks where application_id = a.id and status not in ('cleared', 'not_required');
  if v_open > 0 then
    raise exception '% compliance check(s) are not cleared yet', v_open using errcode = '23514';
  end if;
  select * into c from public.candidates where id = a.candidate_id;
  select * into o from public.job_openings where id = a.opening_id;
  if exists (select 1 from public.employees where tenant_id = a.tenant_id and lower(employee_code) = lower(btrim(p_employee_code))) then
    raise exception 'The employee code "%" is already used', btrim(p_employee_code) using errcode = '23505';
  end if;

  insert into public.employees (tenant_id, employee_code, full_name, email, phone, date_of_birth, address,
    department_id, designation_id, date_of_joining, employment_status)
  values (a.tenant_id, btrim(p_employee_code), c.full_name, c.email, c.phone, c.date_of_birth, c.address,
    o.department_id, o.designation_id, coalesce(p_start_date, f.start_date), 'onboarding')
  returning id into v_emp;

  perform set_config('recruitment.internal', 'on', true);
  update public.applications set stage = 'hired', stage_changed_at = now(), hired_at = now(), employee_id = v_emp where id = a.id;
  insert into public.application_stage_history (tenant_id, application_id, from_stage, to_stage, note)
    values (a.tenant_id, a.id, a.stage, 'hired', 'Hired; employee record created, onboarding started');
  select count(*) into v_hired from public.applications where opening_id = o.id and stage = 'hired';
  if v_hired >= o.positions and o.status = 'open' then
    update public.job_openings set status = 'filled' where id = o.id;
  end if;
  perform set_config('recruitment.internal', '', true);
  return v_emp;
end;
$$;
revoke all on function public.recruitment_hire(uuid, text, date) from public, anon;
grant execute on function public.recruitment_hire(uuid, text, date) to authenticated;

-- ---------------------------------------------------------------------------
-- Privacy: anonymize candidate data (returns the resume path so the app can delete the file)
-- ---------------------------------------------------------------------------

create or replace function public.recruitment_anonymize_candidate(p_candidate uuid)
returns text
language plpgsql
security definer
set search_path = public
as $$
declare c public.candidates%rowtype;
begin
  if not public.has_permission('recruitment.approve') then
    raise exception 'You do not have permission to anonymize candidates' using errcode = '42501';
  end if;
  select * into c from public.candidates where id = p_candidate and tenant_id = public.current_tenant_id() for update;
  if not found then raise exception 'Candidate not found' using errcode = 'P0002'; end if;
  if exists (select 1 from public.applications where candidate_id = c.id and stage not in ('hired', 'rejected', 'withdrawn')) then
    raise exception 'That candidate still has an active application' using errcode = '23514';
  end if;
  perform set_config('recruitment.internal', 'on', true);
  update public.candidates set full_name = 'Removed candidate', email = null, phone = null, date_of_birth = null, address = null,
    city = null, summary = null, certifications = null, source_detail = null, tags = '{}', resume_path = null, anonymized_at = now()
   where id = c.id;
  update public.application_notes set body = '[removed]' where application_id in (select id from public.applications where candidate_id = c.id);
  update public.application_checks set notes = null, evidence_path = null where application_id in (select id from public.applications where candidate_id = c.id);
  perform set_config('recruitment.internal', '', true);
  return c.resume_path;
end;
$$;
revoke all on function public.recruitment_anonymize_candidate(uuid) from public, anon;
grant execute on function public.recruitment_anonymize_candidate(uuid) to authenticated;

-- Candidates whose every application ended more than p_months ago. dry_run only counts.
create or replace function public.recruitment_purge_old(p_months integer, p_dry_run boolean default true)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_ids uuid[];
  v_paths text[];
  v_tenant uuid := public.current_tenant_id();
  v_one uuid;
begin
  if not public.has_permission('recruitment.approve') then
    raise exception 'You do not have permission to remove old candidate data' using errcode = '42501';
  end if;
  if p_months is null or p_months < 1 then raise exception 'Choose at least one month' using errcode = '23514'; end if;
  select coalesce(array_agg(c.id), '{}') into v_ids
  from public.candidates c
  where c.tenant_id = v_tenant and c.anonymized_at is null
    and not exists (select 1 from public.applications a where a.candidate_id = c.id and a.stage not in ('hired', 'rejected', 'withdrawn'))
    and greatest(c.created_at, coalesce((select max(a.stage_changed_at) from public.applications a where a.candidate_id = c.id), c.created_at))
        < now() - make_interval(months => p_months);
  select coalesce(array_agg(resume_path) filter (where resume_path is not null), '{}') into v_paths
    from public.candidates where id = any (v_ids);
  if not p_dry_run then
    foreach v_one in array v_ids loop
      perform public.recruitment_anonymize_candidate(v_one);
    end loop;
  end if;
  return jsonb_build_object('count', coalesce(array_length(v_ids, 1), 0), 'resume_paths', to_jsonb(v_paths), 'dry_run', p_dry_run);
end;
$$;
revoke all on function public.recruitment_purge_old(integer, boolean) from public, anon;
grant execute on function public.recruitment_purge_old(integer, boolean) to authenticated;

-- ---------------------------------------------------------------------------
-- Dashboard and reports
-- ---------------------------------------------------------------------------

create or replace function public.recruitment_summary()
returns jsonb
language plpgsql
stable
set search_path = public
as $$
declare v_emp uuid := public.current_employee_id();
begin
  if not public.recruitment_can_view() then
    raise exception 'You do not have access to recruitment' using errcode = '42501';
  end if;
  return jsonb_build_object(
    'open_openings', (select count(*) from public.job_openings where status = 'open'),
    'open_positions', (select coalesce(sum(o.positions - (select count(*) from public.applications a where a.opening_id = o.id and a.stage = 'hired')), 0)
                       from public.job_openings o where o.status = 'open'),
    'pending_openings', (select count(*) from public.job_openings where status = 'pending_approval'),
    'active_applications', (select count(*) from public.applications where stage not in ('hired', 'rejected', 'withdrawn')),
    'interviews_next_7_days', (select count(*) from public.interviews where status = 'scheduled' and scheduled_at between now() and now() + interval '7 days'),
    'offers_pending_approval', case when public.recruitment_can_money() then (select count(*) from public.offers where status = 'pending_approval') end,
    'hired_this_month', (select count(*) from public.applications where stage = 'hired' and date_trunc('month', hired_at) = date_trunc('month', now())),
    'my_interviews', coalesce((
      select jsonb_agg(jsonb_build_object('id', i.id, 'scheduled_at', i.scheduled_at, 'interview_type', i.interview_type,
               'application_id', a.id, 'candidate_name', c.full_name, 'opening_title', o.title,
               'scorecard_done', exists (select 1 from public.interview_scorecards s where s.interview_id = i.id and s.interviewer_employee_id = v_emp))
             order by i.scheduled_at)
      from public.interviews i
      join public.interview_interviewers ii on ii.interview_id = i.id and ii.employee_id = v_emp
      join public.applications a on a.id = i.application_id
      join public.candidates c on c.id = a.candidate_id
      join public.job_openings o on o.id = a.opening_id
      where i.status in ('scheduled', 'completed') and i.scheduled_at > now() - interval '2 days'
    ), '[]'::jsonb)
  );
end;
$$;
revoke all on function public.recruitment_summary() from public, anon;
grant execute on function public.recruitment_summary() to authenticated;

create or replace function public.recruitment_report(p_from date, p_to date, p_opening uuid default null)
returns jsonb
language plpgsql
stable
set search_path = public
as $$
begin
  if not public.recruitment_can_view() then
    raise exception 'You do not have access to recruitment' using errcode = '42501';
  end if;
  return jsonb_build_object(
    'funnel', coalesce((
      select jsonb_agg(jsonb_build_object('stage', s.stage, 'count', (
        select count(distinct a.id) from public.applications a
        where a.created_at::date between p_from and p_to and (p_opening is null or a.opening_id = p_opening)
          and exists (select 1 from public.application_stage_history h where h.application_id = a.id and h.to_stage = s.stage))) order by s.ord)
      from (values ('applied', 1), ('screening', 2), ('interview', 3), ('assessment', 4), ('background_check', 5), ('offer', 6), ('hired', 7)) as s (stage, ord)
    ), '[]'::jsonb),
    'by_source', coalesce((
      select jsonb_agg(jsonb_build_object('source', x.source, 'applications', x.apps, 'hired', x.hired) order by x.apps desc)
      from (select c.source, count(*) as apps, count(*) filter (where a.stage = 'hired') as hired
            from public.applications a join public.candidates c on c.id = a.candidate_id
            where a.created_at::date between p_from and p_to and (p_opening is null or a.opening_id = p_opening)
            group by c.source) x
    ), '[]'::jsonb),
    'rejection_reasons', coalesce((
      select jsonb_agg(jsonb_build_object('reason', x.reason, 'count', x.n) order by x.n desc)
      from (select lower(btrim(a.rejection_reason)) as reason, count(*) as n
            from public.applications a
            where a.stage = 'rejected' and a.stage_changed_at::date between p_from and p_to and (p_opening is null or a.opening_id = p_opening)
            group by 1) x
    ), '[]'::jsonb),
    'time_to_hire_days', (
      select round(avg(extract(epoch from (a.hired_at - a.created_at)) / 86400)::numeric, 1)
      from public.applications a
      where a.stage = 'hired' and a.hired_at::date between p_from and p_to and (p_opening is null or a.opening_id = p_opening)),
    'offers', case when public.recruitment_can_money() then (
      select jsonb_build_object(
        'sent', count(*) filter (where o.sent_at is not null),
        'accepted', count(*) filter (where o.status = 'accepted'),
        'declined', count(*) filter (where o.status = 'declined'),
        'expired', count(*) filter (where o.status = 'expired'),
        'acceptance_rate', case when count(*) filter (where o.status in ('accepted', 'declined')) > 0
          then round(100.0 * count(*) filter (where o.status = 'accepted') / count(*) filter (where o.status in ('accepted', 'declined')), 1) end)
      from public.offers o join public.applications a on a.id = o.application_id
      where o.created_at::date between p_from and p_to and (p_opening is null or a.opening_id = p_opening)) end
  );
end;
$$;
revoke all on function public.recruitment_report(date, date, uuid) from public, anon;
grant execute on function public.recruitment_report(date, date, uuid) to authenticated;

-- ---------------------------------------------------------------------------
-- Storage: resumes and check evidence (private; <tenant>/<candidate or application>/<file>)
-- ---------------------------------------------------------------------------

insert into storage.buckets (id, name, public) values ('recruitment-files', 'recruitment-files', false)
on conflict (id) do nothing;

drop policy if exists "recruitment files read" on storage.objects;
create policy "recruitment files read" on storage.objects for select
  using (bucket_id = 'recruitment-files' and (storage.foldername(name))[1] = public.current_tenant_id()::text and public.recruitment_can_view());
drop policy if exists "recruitment files upload" on storage.objects;
create policy "recruitment files upload" on storage.objects for insert
  with check (bucket_id = 'recruitment-files' and (storage.foldername(name))[1] = public.current_tenant_id()::text and public.recruitment_can_manage());
drop policy if exists "recruitment files delete" on storage.objects;
create policy "recruitment files delete" on storage.objects for delete
  using (bucket_id = 'recruitment-files' and (storage.foldername(name))[1] = public.current_tenant_id()::text and public.recruitment_can_money());

-- ---------------------------------------------------------------------------
-- Hourly job: interview reminders (next 24 h) and offer expiry
-- ---------------------------------------------------------------------------

create or replace function public.recruitment_run_hourly()
returns integer
language plpgsql
security definer
set search_path = public
as $$
declare
  i record;
  e record;
  v_n integer := 0;
begin
  perform set_config('recruitment.internal', 'on', true);
  for i in
    select iv.id, iv.tenant_id, iv.scheduled_at, iv.application_id, c.full_name, o.title
    from public.interviews iv
    join public.applications a on a.id = iv.application_id
    join public.candidates c on c.id = a.candidate_id
    join public.job_openings o on o.id = a.opening_id
    where iv.status = 'scheduled' and iv.reminded_at is null
      and iv.scheduled_at between now() and now() + interval '24 hours'
  loop
    for e in select em.user_id from public.interview_interviewers ii join public.employees em on em.id = ii.employee_id
             where ii.interview_id = i.id and em.user_id is not null loop
      perform public.recruitment_notify_user(i.tenant_id, e.user_id, 'Interview coming up',
        'Interview with ' || i.full_name || ' for ' || i.title || ' on ' || to_char(i.scheduled_at at time zone 'utc', 'Mon DD, HH24:MI') || ' UTC.',
        '/recruitment/applications/' || i.application_id);
    end loop;
    update public.interviews set reminded_at = now() where id = i.id;
    v_n := v_n + 1;
  end loop;

  update public.offers set status = 'expired' where status = 'sent' and expiry_date is not null and expiry_date < current_date;
  perform set_config('recruitment.internal', '', true);
  return v_n;
end;
$$;
revoke all on function public.recruitment_run_hourly() from public, anon, authenticated;

do $$
begin
  create extension if not exists pg_cron;
  perform cron.unschedule(jobid) from cron.job where jobname = 'recruitment-hourly';
  perform cron.schedule('recruitment-hourly', '15 * * * *', 'select public.recruitment_run_hourly()');
exception when others then
  raise notice 'pg_cron not scheduled: %', sqlerrm;
end $$;
