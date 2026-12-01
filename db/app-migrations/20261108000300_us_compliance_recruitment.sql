-- Recruitment: US hiring compliance (software support, not legal advice; state and local rules vary).
--
--   * EEOC / ADEA: no date of birth is collected at application. A minimum age is met by a
--     self-attested "meets the minimum age" flag; the date of birth is collected during onboarding.
--   * ADA: the scorecard rates "ability to perform essential job functions (with or without reasonable
--     accommodation)" instead of "physical fitness".
--   * Fair-chance / ban-the-box and ADA sequencing: background and drug checks can only be recorded
--     once a conditional offer has been sent; identity / Form I-9 verification only after the offer is
--     accepted. The "Background check" stage can only be entered after an offer.
--   * FCRA: a background check needs the written disclosure and authorization recorded first. Rejecting
--     on a failed background check needs the pre-adverse action notice, a wait of at least 5 days, and
--     the final adverse action notice recorded.
--   * EEO-1 voluntary self-identification is stored apart from the application, readable only by people
--     with recruitment.approve (compliance), and used for aggregate reporting only.
--   * Recordkeeping (EEOC 29 CFR 1602.14): applicant records are kept at least 12 months after the
--     decision (24 for federal contractors); hired people's records are never purged here.

alter table public.candidates add column if not exists age_confirmed boolean not null default false;
alter table public.applications
  add column if not exists fcra_authorization_on date,
  add column if not exists fcra_pre_adverse_on date,
  add column if not exists fcra_final_adverse_on date;

create or replace function public.application_checks_guard()
returns trigger language plpgsql security definer set search_path = public as $$
declare
  v_offer text;
  v_auth date;
begin
  if not public.recruitment_internal() then
    new.application_id := old.application_id; new.check_type := old.check_type; new.tenant_id := old.tenant_id;
    if new.status is distinct from old.status and new.status in ('cleared', 'failed') then
      select o.status into v_offer from public.offers o
       where o.application_id = new.application_id and o.status in ('sent', 'accepted')
       order by (o.status = 'accepted') desc limit 1;
      if new.check_type in ('background_clearance', 'drug_test') and v_offer is null then
        raise exception 'Do this check only after a conditional offer has been sent (fair-chance hiring and ADA rules)' using errcode = '23514';
      end if;
      if new.check_type = 'id_verification' and v_offer is distinct from 'accepted' then
        raise exception 'Verify identity and work authorization (Form I-9) only after the offer is accepted' using errcode = '23514';
      end if;
      if new.check_type = 'background_clearance' then
        select fcra_authorization_on into v_auth from public.applications where id = new.application_id;
        if v_auth is null then
          raise exception 'Record the candidate''s written FCRA disclosure and authorization before a background check' using errcode = '23514';
        end if;
      end if;
    end if;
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
  if o.min_age is not null and not c.age_confirmed and c.date_of_birth is null then
    raise exception 'Confirm the candidate meets the opening''s minimum age of % (self-attested; don''t ask for a date of birth before an offer)', o.min_age
      using errcode = '23514';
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
    summary, certifications, source, source_detail, tags, age_confirmed)
  values (v_tenant, btrim(p_candidate ->> 'full_name'), nullif(btrim(p_candidate ->> 'email'), ''), nullif(btrim(p_candidate ->> 'phone'), ''),
    null, nullif(btrim(p_candidate ->> 'address'), ''), nullif(btrim(p_candidate ->> 'city'), ''),
    nullif(p_candidate ->> 'experience_years', '')::numeric, nullif(btrim(p_candidate ->> 'summary'), ''),
    nullif(btrim(p_candidate ->> 'certifications'), ''), coalesce(nullif(p_candidate ->> 'source', ''), 'other'),
    nullif(btrim(p_candidate ->> 'source_detail'), ''), '{}', coalesce((p_candidate ->> 'age_confirmed')::boolean, false))
  returning id into v_cand;
  if p_opening is null then
    return v_cand;
  end if;
  return public.recruitment_apply(v_cand, p_opening);
end;
$$;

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
  if p_stage = 'background_check'
     and not exists (select 1 from public.offers where application_id = a.id and status in ('sent', 'accepted')) then
    raise exception 'Background checks come after a conditional offer has been sent (fair-chance hiring rules)' using errcode = '23514';
  end if;
  -- FCRA: a rejection based on a failed background check needs a pre-adverse action notice, a waiting
  -- period of at least 5 days, and then the final adverse action notice.
  if p_stage = 'rejected' and exists (select 1 from public.application_checks
       where application_id = a.id and check_type = 'background_clearance' and status = 'failed') then
    if a.fcra_pre_adverse_on is null or a.fcra_pre_adverse_on > current_date - 5 or a.fcra_final_adverse_on is null then
      raise exception 'FCRA: send the pre-adverse action notice (with the report and the summary of rights), wait at least 5 days, then record the final adverse action notice before rejecting on a background check'
        using errcode = '23514';
    end if;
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
    if k not in ('communication', 'reliability', 'essential_functions', 'professionalism', 'experience') then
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
  if exists (select 1 from public.applications where candidate_id = c.id and stage = 'hired') then
    raise exception 'This person was hired. Their records are kept as part of the employment record.' using errcode = '23514';
  end if;
  if c.created_at > now() - interval '12 months'
     or exists (select 1 from public.applications where candidate_id = c.id and stage_changed_at > now() - interval '12 months') then
    raise exception 'US recordkeeping rules (EEOC, 29 CFR 1602.14) require keeping applicant records for 1 year after the hiring decision (2 years for federal contractors)' using errcode = '23514';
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
  if p_months is null or p_months < 12 then raise exception 'Keep applicant records for at least 12 months (24 months for federal contractors)' using errcode = '23514'; end if;
  select coalesce(array_agg(c.id), '{}') into v_ids
  from public.candidates c
  where c.tenant_id = v_tenant and c.anonymized_at is null
    and not exists (select 1 from public.applications a where a.candidate_id = c.id and a.stage not in ('rejected', 'withdrawn'))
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
      from (values ('applied', 1), ('screening', 2), ('interview', 3), ('assessment', 4), ('offer', 5), ('background_check', 6), ('hired', 7)) as s (stage, ord)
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


create or replace function public.recruitment_set_fcra(p_application uuid, p_authorization_on date, p_pre_adverse_on date, p_final_adverse_on date)
returns public.applications
language plpgsql
security definer
set search_path = public
as $$
declare a public.applications%rowtype;
begin
  if not public.recruitment_can_manage() then
    raise exception 'You do not have permission to record FCRA steps' using errcode = '42501';
  end if;
  select * into a from public.applications where id = p_application and tenant_id = public.current_tenant_id() for update;
  if not found then raise exception 'Application not found' using errcode = 'P0002'; end if;
  if greatest(coalesce(p_authorization_on, current_date), coalesce(p_pre_adverse_on, current_date), coalesce(p_final_adverse_on, current_date)) > current_date then
    raise exception 'Dates can''t be in the future' using errcode = '23514';
  end if;
  if p_pre_adverse_on is not null and p_authorization_on is null then
    raise exception 'Record the FCRA disclosure and authorization first' using errcode = '23514';
  end if;
  if p_pre_adverse_on is not null and p_pre_adverse_on < p_authorization_on then
    raise exception 'The pre-adverse notice can''t be before the authorization' using errcode = '23514';
  end if;
  if p_final_adverse_on is not null and p_pre_adverse_on is null then
    raise exception 'Record the pre-adverse action notice first' using errcode = '23514';
  end if;
  if p_final_adverse_on is not null and p_final_adverse_on < p_pre_adverse_on + 5 then
    raise exception 'The final adverse action notice must be at least 5 days after the pre-adverse notice' using errcode = '23514';
  end if;
  update public.applications
     set fcra_authorization_on = p_authorization_on, fcra_pre_adverse_on = p_pre_adverse_on, fcra_final_adverse_on = p_final_adverse_on
   where id = a.id returning * into a;
  return a;
end;
$$;
revoke all on function public.recruitment_set_fcra(uuid, date, date, date) from public, anon;
grant execute on function public.recruitment_set_fcra(uuid, date, date, date) to authenticated;

-- ---------------------------------------------------------------------------
-- EEO-1 voluntary self-identification (kept apart; compliance-only access)
-- ---------------------------------------------------------------------------

create table if not exists public.recruitment_eeo (
  id uuid primary key default gen_random_uuid(),
  tenant_id uuid not null default public.current_tenant_id() references public.tenants (id),
  application_id uuid not null,
  gender text not null check (gender in ('male', 'female', 'non_binary', 'declined')),
  race_ethnicity text not null check (race_ethnicity in ('hispanic_latino', 'white', 'black_african_american', 'asian',
    'native_hawaiian_pacific_islander', 'american_indian_alaska_native', 'two_or_more', 'declined')),
  veteran_status text not null check (veteran_status in ('protected_veteran', 'not_veteran', 'declined')),
  disability_status text not null check (disability_status in ('yes', 'no', 'declined')),
  recorded_by uuid default auth.uid(),
  recorded_at timestamptz not null default now(),
  unique (application_id),
  foreign key (application_id, tenant_id) references public.applications (id, tenant_id) on delete cascade
);
alter table public.recruitment_eeo enable row level security;
revoke insert, update, delete on public.recruitment_eeo from anon, authenticated;
drop policy if exists recruitment_eeo_select on public.recruitment_eeo;
create policy recruitment_eeo_select on public.recruitment_eeo for select to authenticated
  using (tenant_id = public.current_tenant_id() and public.has_permission('recruitment.approve'));

create or replace function public.recruitment_record_eeo(p_application uuid, p_gender text, p_race text, p_veteran text, p_disability text)
returns void
language plpgsql
security definer
set search_path = public
as $$
declare v_tenant uuid := public.current_tenant_id();
begin
  if not public.recruitment_can_manage() then
    raise exception 'You do not have permission to record self-identification' using errcode = '42501';
  end if;
  if not exists (select 1 from public.applications where id = p_application and tenant_id = v_tenant) then
    raise exception 'Application not found' using errcode = 'P0002';
  end if;
  insert into public.recruitment_eeo (tenant_id, application_id, gender, race_ethnicity, veteran_status, disability_status)
  values (v_tenant, p_application, p_gender, p_race, p_veteran, p_disability)
  on conflict (application_id) do update
    set gender = excluded.gender, race_ethnicity = excluded.race_ethnicity, veteran_status = excluded.veteran_status,
        disability_status = excluded.disability_status, recorded_by = auth.uid(), recorded_at = now();
end;
$$;
revoke all on function public.recruitment_record_eeo(uuid, text, text, text, text) from public, anon;
grant execute on function public.recruitment_record_eeo(uuid, text, text, text, text) to authenticated;

-- Whether a self-identification form was recorded (never what it says).
create or replace function public.recruitment_eeo_recorded(p_application uuid)
returns boolean language sql stable security definer set search_path = public as $$
  select public.recruitment_can_view() and exists (
    select 1 from public.recruitment_eeo where application_id = p_application and tenant_id = public.current_tenant_id())
$$;
revoke all on function public.recruitment_eeo_recorded(uuid) from public, anon;
grant execute on function public.recruitment_eeo_recorded(uuid) to authenticated;

-- Aggregate counts only, for compliance reviewers.
create or replace function public.recruitment_eeo_summary(p_from date, p_to date)
returns jsonb
language plpgsql
stable
security definer
set search_path = public
as $$
declare
  v_tenant uuid := public.current_tenant_id();
  v_out jsonb := '{}'::jsonb;
  v_col text;
begin
  if not public.has_permission('recruitment.approve') then
    raise exception 'Self-identification data is limited to compliance reviewers' using errcode = '42501';
  end if;
  foreach v_col in array array['gender', 'race_ethnicity', 'veteran_status', 'disability_status'] loop
    v_out := v_out || jsonb_build_object(v_col, coalesce((
      select jsonb_agg(jsonb_build_object('value', x.v, 'applicants', x.n, 'hired', x.h) order by x.n desc)
      from (
        select to_jsonb(e) ->> v_col as v, count(*) as n, count(*) filter (where a.stage = 'hired') as h
        from public.recruitment_eeo e join public.applications a on a.id = e.application_id
        where e.tenant_id = v_tenant and a.created_at::date between p_from and p_to
        group by 1
      ) x), '[]'::jsonb));
  end loop;
  return v_out;
end;
$$;
revoke all on function public.recruitment_eeo_summary(date, date) from public, anon;
grant execute on function public.recruitment_eeo_summary(date, date) to authenticated;

-- The notification sources are redefined by several migrations (learning, assessments, invoicing,
-- recruitment); re-running an older one would drop the others. Restore the full list here, last.
alter table public.notifications drop constraint if exists notifications_source_check;
alter table public.notifications add constraint notifications_source_check
  check (source in ('security', 'fleet', 'facility', 'learning', 'assessments', 'invoicing', 'recruitment'));
