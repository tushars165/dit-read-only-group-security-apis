-- Assessments: standalone, form-builder style tests (separate from the short
-- quiz at the end of a Learning course).
--
-- * Admins build an assessment out of fields: single choice, multiple choice,
--   true/false, dropdown, short text, long text (rich text editor), number,
--   date, rating scale, file upload, plus section headings.
-- * Objective fields are auto-graded; long text, file uploads and open short
--   text/number/date fields (no answer key) wait for a grader.
-- * Everyone with internal access can take published assessments (open to all,
--   like Learning). Who can build / view / grade is a permission:
--     assessments.manage  create, edit, publish, delete assessments
--     assessments.view    see all assessments, results and answers
--     assessments.grade   mark manually graded answers
-- * Answer keys never reach the browser: takers get the form from
--   assessment_start() and results from assessment_get_result().
-- * Questions are written only through assessment_save_definition(), which
--   refuses once someone has submitted (duplicate the assessment instead), so
--   past results can never change.

-- ---------------------------------------------------------------------------
-- 1. Permissions
-- ---------------------------------------------------------------------------

insert into public.permissions (key, module, description) values
  ('assessments.view', 'assessments', 'See all assessments, results and submitted answers'),
  ('assessments.manage', 'assessments', 'Create, edit, publish and delete assessments'),
  ('assessments.grade', 'assessments', 'Mark answers that need manual grading')
on conflict (key) do update set module = excluded.module, description = excluded.description;

update public.permissions set risk = 'low' where key = 'assessments.view';
update public.permissions set risk = 'medium' where key in ('assessments.manage', 'assessments.grade');

insert into public.role_permissions (role_id, permission)
select r.id, g.permission
from (values
  ('hr_manager', 'assessments.*'),
  ('security_supervisor', 'assessments.view'),
  ('security_supervisor', 'assessments.grade')
) as g (role_key, permission)
join public.roles r on r.key = g.role_key and r.tenant_id is null
on conflict do nothing;

create or replace function public.assessment_staff()
returns boolean
language sql
stable
security definer
set search_path = public
as $$
  select public.has_permission('assessments.manage') or public.has_permission('assessments.view')
    or public.has_permission('assessments.grade')
$$;
revoke all on function public.assessment_staff() from public, anon;
grant execute on function public.assessment_staff() to authenticated;

-- ---------------------------------------------------------------------------
-- 2. Tables
-- ---------------------------------------------------------------------------

create table if not exists public.assessments (
  id uuid primary key default gen_random_uuid(),
  tenant_id uuid not null default public.current_tenant_id() references public.tenants (id),
  title text not null check (length(btrim(title)) > 0),
  description text,
  instructions text,
  status text not null default 'draft' check (status in ('draft', 'published', 'archived')),
  pass_mark integer check (pass_mark is null or pass_mark between 1 and 100),
  time_limit_minutes integer check (time_limit_minutes is null or time_limit_minutes between 1 and 600),
  max_attempts integer not null default 1 check (max_attempts between 1 and 20),
  shuffle_questions boolean not null default false,
  shuffle_options boolean not null default false,
  result_visibility text not null default 'score_only' check (result_visibility in ('score_only', 'score_and_answers')),
  available_from timestamptz,
  available_until timestamptz,
  created_by uuid default auth.uid(),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  unique (id, tenant_id),
  check (available_until is null or available_from is null or available_until > available_from)
);
create index if not exists assessments_status_idx on public.assessments (tenant_id, status);

create table if not exists public.assessment_questions (
  id uuid primary key default gen_random_uuid(),
  tenant_id uuid not null default public.current_tenant_id() references public.tenants (id),
  assessment_id uuid not null,
  position integer not null default 0,
  qtype text not null check (qtype in (
    'section', 'single_choice', 'multiple_choice', 'true_false', 'dropdown',
    'short_text', 'long_text', 'number', 'date', 'rating', 'file_upload')),
  label text not null check (length(btrim(label)) > 0),
  help_text text,
  required boolean not null default false,
  points numeric(6, 2) not null default 0 check (points >= 0 and points <= 1000),
  -- Non-secret settings (placeholder, min/max, scale labels, scoring mode...).
  config jsonb not null default '{}'::jsonb,
  created_at timestamptz not null default now(),
  unique (id, tenant_id),
  foreign key (assessment_id, tenant_id) references public.assessments (id, tenant_id) on delete cascade
);
create index if not exists assessment_questions_idx on public.assessment_questions (assessment_id, position);

create table if not exists public.assessment_options (
  id uuid primary key default gen_random_uuid(),
  tenant_id uuid not null default public.current_tenant_id() references public.tenants (id),
  question_id uuid not null,
  label text not null check (length(btrim(label)) > 0),
  is_correct boolean not null default false,
  position integer not null default 0,
  foreign key (question_id, tenant_id) references public.assessment_questions (id, tenant_id) on delete cascade
);
create index if not exists assessment_options_question_idx on public.assessment_options (question_id);

-- Answer keys for non-option fields: {"accepted": [...], "case_sensitive": false},
-- {"answer": 12, "tolerance": 0.5}, {"answer": "2026-01-31"}.
create table if not exists public.assessment_answer_keys (
  question_id uuid primary key,
  tenant_id uuid not null default public.current_tenant_id() references public.tenants (id),
  answer_key jsonb not null,
  foreign key (question_id, tenant_id) references public.assessment_questions (id, tenant_id) on delete cascade
);

create table if not exists public.assessment_submissions (
  id uuid primary key default gen_random_uuid(),
  tenant_id uuid not null default public.current_tenant_id() references public.tenants (id),
  assessment_id uuid not null,
  employee_id uuid not null references public.employees (id) on delete cascade,
  attempt_no integer not null check (attempt_no >= 1),
  status text not null default 'in_progress' check (status in ('in_progress', 'submitted', 'graded', 'expired')),
  started_at timestamptz not null default now(),
  deadline timestamptz,
  submitted_at timestamptz,
  graded_at timestamptz,
  graded_by uuid,
  points_earned numeric(8, 2),
  points_possible numeric(8, 2),
  score_percent numeric(5, 2),
  passed boolean,
  -- Answers typed so far, saved as the person goes so a closed tab doesn't lose them.
  draft_answers jsonb,
  unique (id, tenant_id),
  unique (assessment_id, employee_id, attempt_no),
  foreign key (assessment_id, tenant_id) references public.assessments (id, tenant_id)
);
create index if not exists assessment_submissions_employee_idx on public.assessment_submissions (tenant_id, employee_id);
create index if not exists assessment_submissions_status_idx on public.assessment_submissions (tenant_id, status);

create table if not exists public.assessment_answers (
  id uuid primary key default gen_random_uuid(),
  tenant_id uuid not null default public.current_tenant_id() references public.tenants (id),
  submission_id uuid not null references public.assessment_submissions (id) on delete cascade,
  question_id uuid not null references public.assessment_questions (id) on delete cascade,
  value jsonb,
  points_awarded numeric(6, 2),
  needs_grading boolean not null default false,
  manually_graded boolean not null default false,
  grader_comment text,
  unique (submission_id, question_id)
);

do $$
begin
  drop trigger if exists assessments_updated_at on public.assessments;
  create trigger assessments_updated_at before update on public.assessments
    for each row execute function public.set_updated_at();
end $$;

-- Publishing needs at least one real question.
create or replace function public.assessments_publish_guard()
returns trigger
language plpgsql
set search_path = public
as $$
begin
  if new.status = 'published' and (tg_op = 'INSERT' or old.status is distinct from 'published') then
    if not exists (select 1 from public.assessment_questions where assessment_id = new.id and qtype <> 'section') then
      raise exception 'Add at least one question before publishing' using errcode = '23514';
    end if;
  end if;
  return new;
end;
$$;
drop trigger if exists assessments_publish_guard on public.assessments;
create trigger assessments_publish_guard before insert or update on public.assessments
  for each row execute function public.assessments_publish_guard();

-- ---------------------------------------------------------------------------
-- 3. RLS
-- ---------------------------------------------------------------------------

alter table public.assessments enable row level security;
alter table public.assessment_questions enable row level security;
alter table public.assessment_options enable row level security;
alter table public.assessment_answer_keys enable row level security;
alter table public.assessment_submissions enable row level security;
alter table public.assessment_answers enable row level security;

revoke all on public.assessments, public.assessment_questions, public.assessment_options,
  public.assessment_answer_keys, public.assessment_submissions, public.assessment_answers from anon, authenticated;

-- Assessment settings are edited directly; everything else is read-only here.
grant select, insert, update, delete on public.assessments to authenticated;
grant select on public.assessment_questions, public.assessment_options, public.assessment_answer_keys,
  public.assessment_submissions, public.assessment_answers to authenticated;

drop policy if exists assessments_select on public.assessments;
create policy assessments_select on public.assessments for select to authenticated
  using (tenant_id = public.current_tenant_id() and (select public.has_internal_access())
    and (status <> 'draft' or (select public.assessment_staff())));

drop policy if exists assessments_insert on public.assessments;
create policy assessments_insert on public.assessments for insert to authenticated
  with check (tenant_id = public.current_tenant_id() and (select public.has_permission('assessments.manage')));

drop policy if exists assessments_update on public.assessments;
create policy assessments_update on public.assessments for update to authenticated
  using (tenant_id = public.current_tenant_id() and (select public.has_permission('assessments.manage')))
  with check (tenant_id = public.current_tenant_id());

drop policy if exists assessments_delete on public.assessments;
create policy assessments_delete on public.assessments for delete to authenticated
  using (tenant_id = public.current_tenant_id() and (select public.has_permission('assessments.manage')));

do $$
declare
  t text;
begin
  foreach t in array array['assessment_questions', 'assessment_options', 'assessment_answer_keys'] loop
    execute format('drop policy if exists %I on public.%I', t || '_select', t);
    execute format('create policy %I on public.%I for select to authenticated using (tenant_id = public.current_tenant_id() and (select public.assessment_staff()))', t || '_select', t);
  end loop;
end $$;

drop policy if exists assessment_submissions_select on public.assessment_submissions;
create policy assessment_submissions_select on public.assessment_submissions for select to authenticated
  using (tenant_id = public.current_tenant_id() and (select public.has_internal_access())
    and (employee_id = (select public.current_employee_id()) or (select public.assessment_staff())));

-- Taking staff only: a taker reads their own answers through assessment_get_result(),
-- which honours the "show answers" setting.
drop policy if exists assessment_answers_select on public.assessment_answers;
create policy assessment_answers_select on public.assessment_answers for select to authenticated
  using (tenant_id = public.current_tenant_id() and (select public.assessment_staff()));

do $$
declare
  t text;
begin
  foreach t in array array['assessments', 'assessment_submissions'] loop
    execute format('drop trigger if exists %I on public.%I', t || '_audit', t);
    execute format('create trigger %I after insert or update or delete on public.%I for each row execute function public.operations_audit_trigger()', t || '_audit', t);
  end loop;
end $$;

-- ---------------------------------------------------------------------------
-- 4. Storage for file-upload answers (<tenant>/<submission>/<file>, 10 MB)
-- ---------------------------------------------------------------------------

insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('assessment-uploads', 'assessment-uploads', false, 10485760,
  array['application/pdf', 'image/jpeg', 'image/png', 'image/webp', 'text/plain',
        'application/vnd.openxmlformats-officedocument.wordprocessingml.document'])
on conflict (id) do update
  set file_size_limit = excluded.file_size_limit, allowed_mime_types = excluded.allowed_mime_types;

drop policy if exists assessment_uploads_select on storage.objects;
create policy assessment_uploads_select on storage.objects for select to authenticated
  using (bucket_id = 'assessment-uploads' and (storage.foldername(name))[1] = public.current_tenant_id()::text
    and (select public.has_internal_access())
    and ((select public.assessment_staff())
      or exists (select 1 from public.assessment_submissions s
        where s.id::text = (storage.foldername(name))[2] and s.employee_id = (select public.current_employee_id()))));

drop policy if exists assessment_uploads_insert on storage.objects;
create policy assessment_uploads_insert on storage.objects for insert to authenticated
  with check (bucket_id = 'assessment-uploads' and (storage.foldername(name))[1] = public.current_tenant_id()::text
    and exists (select 1 from public.assessment_submissions s
      where s.id::text = (storage.foldername(name))[2] and s.status = 'in_progress'
        and s.employee_id = (select public.current_employee_id())));

drop policy if exists assessment_uploads_delete on storage.objects;
create policy assessment_uploads_delete on storage.objects for delete to authenticated
  using (bucket_id = 'assessment-uploads' and (storage.foldername(name))[1] = public.current_tenant_id()::text
    and exists (select 1 from public.assessment_submissions s
      where s.id::text = (storage.foldername(name))[2] and s.status = 'in_progress'
        and s.employee_id = (select public.current_employee_id())));

-- ---------------------------------------------------------------------------
-- 5. Notifications
-- ---------------------------------------------------------------------------

alter table public.notifications drop constraint if exists notifications_source_check;
alter table public.notifications add constraint notifications_source_check
  check (source in ('security', 'fleet', 'facility', 'learning', 'assessments'));

create or replace function public.assessment_notify(p_employee uuid, p_title text, p_body text)
returns void
language plpgsql
security definer
set search_path = public
as $$
begin
  insert into public.notifications (tenant_id, user_id, category, alert_type, severity, title, body, link_path, source)
  select e.tenant_id, e.user_id, 'assessments', 'assessment_graded', 'low', p_title, p_body, '/workforce/assessments', 'assessments'
  from public.employees e
  where e.id = p_employee and e.user_id is not null
    and coalesce((select np.in_app from public.notification_preferences np
      where np.user_id = e.user_id and np.category = 'assessments'), true);
end;
$$;
revoke all on function public.assessment_notify(uuid, text, text) from public, anon, authenticated;

-- ---------------------------------------------------------------------------
-- 6. Builder: save and duplicate
-- ---------------------------------------------------------------------------

-- Replaces every question of an assessment in one transaction.
-- p_questions: [{ type, label, help_text, required, points, config,
--                 options: [{label, is_correct}], answer_key: {...} }]
create or replace function public.assessment_save_definition(p_assessment uuid, p_questions jsonb)
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  v_tenant uuid := public.current_tenant_id();
  q jsonb;
  o jsonb;
  v_pos integer := 0;
  v_qid uuid;
  v_type text;
  v_points numeric;
  v_correct integer;
  v_options integer;
  v_key jsonb;
begin
  if not public.has_permission('assessments.manage') then
    raise exception 'Not allowed' using errcode = '42501';
  end if;
  if not exists (select 1 from public.assessments where id = p_assessment and tenant_id = v_tenant) then
    raise exception 'Assessment not found' using errcode = 'P0002';
  end if;
  if exists (select 1 from public.assessment_submissions where assessment_id = p_assessment) then
    raise exception 'This assessment already has submissions. Duplicate it to change the questions.' using errcode = '22023';
  end if;
  if p_questions is null or jsonb_typeof(p_questions) <> 'array' then
    raise exception 'Questions must be a list' using errcode = '22023';
  end if;
  if jsonb_array_length(p_questions) > 200 then
    raise exception 'An assessment can have at most 200 fields' using errcode = '22023';
  end if;

  delete from public.assessment_questions where assessment_id = p_assessment;

  for q in select * from jsonb_array_elements(p_questions) loop
    v_type := q ->> 'type';
    v_points := case when v_type = 'section' then 0 else coalesce((q ->> 'points')::numeric, 0) end;
    if coalesce(btrim(q ->> 'label'), '') = '' then
      raise exception 'Every field needs a label' using errcode = '22023';
    end if;

    v_options := coalesce(jsonb_array_length(q -> 'options'), 0);
    select count(*) into v_correct from jsonb_array_elements(coalesce(q -> 'options', '[]'::jsonb)) x
      where coalesce((x ->> 'is_correct')::boolean, false);

    if v_type in ('single_choice', 'multiple_choice', 'dropdown') and (v_options < 2 or v_options > 20) then
      raise exception '"%" needs between 2 and 20 options', q ->> 'label' using errcode = '22023';
    end if;
    if v_type = 'true_false' and v_options <> 2 then
      raise exception '"%" needs exactly True and False', q ->> 'label' using errcode = '22023';
    end if;
    if v_points > 0 then
      if v_type in ('single_choice', 'dropdown', 'true_false') and v_correct <> 1 then
        raise exception '"%" needs exactly one correct option', q ->> 'label' using errcode = '22023';
      end if;
      if v_type = 'multiple_choice' and v_correct < 1 then
        raise exception '"%" needs at least one correct option', q ->> 'label' using errcode = '22023';
      end if;
    end if;
    if v_type = 'rating' and coalesce((q -> 'config' ->> 'min')::integer, 1) >= coalesce((q -> 'config' ->> 'max')::integer, 5) then
      raise exception '"%": the rating maximum must be above the minimum', q ->> 'label' using errcode = '22023';
    end if;

    insert into public.assessment_questions (id, tenant_id, assessment_id, position, qtype, label, help_text, required, points, config)
    values (coalesce(nullif(q ->> 'id', '')::uuid, gen_random_uuid()), v_tenant, p_assessment, v_pos, v_type,
      btrim(q ->> 'label'), nullif(btrim(coalesce(q ->> 'help_text', '')), ''),
      coalesce((q ->> 'required')::boolean, false) and v_type <> 'section', v_points,
      coalesce(q -> 'config', '{}'::jsonb))
    returning id into v_qid;
    v_pos := v_pos + 1;

    if v_type in ('single_choice', 'multiple_choice', 'dropdown', 'true_false') then
      insert into public.assessment_options (tenant_id, question_id, label, is_correct, position)
      select v_tenant, v_qid, btrim(x.value ->> 'label'), coalesce((x.value ->> 'is_correct')::boolean, false), x.ordinality - 1
      from jsonb_array_elements(q -> 'options') with ordinality as x (value, ordinality);
    end if;

    v_key := q -> 'answer_key';
    if v_type in ('short_text', 'number', 'date') and v_key is not null and v_key <> 'null'::jsonb and v_key <> '{}'::jsonb then
      insert into public.assessment_answer_keys (question_id, tenant_id, answer_key) values (v_qid, v_tenant, v_key);
    end if;
  end loop;
end;
$$;

create or replace function public.assessment_duplicate(p_assessment uuid)
returns uuid
language plpgsql
security definer
set search_path = public
as $$
declare
  v_tenant uuid := public.current_tenant_id();
  v_new uuid;
  q record;
  v_q uuid;
begin
  if not public.has_permission('assessments.manage') then
    raise exception 'Not allowed' using errcode = '42501';
  end if;

  insert into public.assessments (tenant_id, title, description, instructions, status, pass_mark, time_limit_minutes,
    max_attempts, shuffle_questions, shuffle_options, result_visibility, available_from, available_until)
  select tenant_id, left(title, 190) || ' (copy)', description, instructions, 'draft', pass_mark, time_limit_minutes,
    max_attempts, shuffle_questions, shuffle_options, result_visibility, available_from, available_until
  from public.assessments where id = p_assessment and tenant_id = v_tenant
  returning id into v_new;
  if v_new is null then
    raise exception 'Assessment not found' using errcode = 'P0002';
  end if;

  for q in select * from public.assessment_questions where assessment_id = p_assessment order by position loop
    insert into public.assessment_questions (tenant_id, assessment_id, position, qtype, label, help_text, required, points, config)
    values (v_tenant, v_new, q.position, q.qtype, q.label, q.help_text, q.required, q.points, q.config)
    returning id into v_q;
    insert into public.assessment_options (tenant_id, question_id, label, is_correct, position)
      select v_tenant, v_q, label, is_correct, position from public.assessment_options where question_id = q.id;
    insert into public.assessment_answer_keys (question_id, tenant_id, answer_key)
      select v_q, v_tenant, answer_key from public.assessment_answer_keys where question_id = q.id;
  end loop;
  return v_new;
end;
$$;

-- ---------------------------------------------------------------------------
-- 7. Taking: list, start, submit
-- ---------------------------------------------------------------------------

-- Timed-out attempts that were never submitted count as used with no score.
create or replace function public.assessment_expire_stale()
returns void
language sql
security definer
set search_path = public
as $$
  update public.assessment_submissions
  set status = 'expired', points_earned = 0, score_percent = 0, passed = false
  where status = 'in_progress' and deadline is not null and deadline < now() - interval '2 minutes'
$$;
revoke all on function public.assessment_expire_stale() from public, anon, authenticated;

create or replace function public.assessment_my_list()
returns table (
  id uuid, title text, description text, time_limit_minutes integer, max_attempts integer,
  question_count integer, points_total numeric, pass_mark integer, available_until timestamptz,
  attempts_used integer, best_score numeric, in_progress_id uuid, last_submission_id uuid,
  last_status text, passed boolean)
language plpgsql
security definer
set search_path = public
as $$
declare
  v_employee uuid := public.current_employee_id();
begin
  if v_employee is null or not public.has_internal_access() then
    return;
  end if;
  perform public.assessment_expire_stale();

  return query
  select a.id, a.title, a.description, a.time_limit_minutes, a.max_attempts,
    (select count(*)::integer from public.assessment_questions q where q.assessment_id = a.id and q.qtype <> 'section'),
    (select coalesce(sum(q.points), 0) from public.assessment_questions q where q.assessment_id = a.id),
    a.pass_mark, a.available_until,
    (select count(*)::integer from public.assessment_submissions s where s.assessment_id = a.id and s.employee_id = v_employee),
    (select max(s.score_percent) from public.assessment_submissions s where s.assessment_id = a.id and s.employee_id = v_employee and s.status = 'graded'),
    (select s.id from public.assessment_submissions s where s.assessment_id = a.id and s.employee_id = v_employee and s.status = 'in_progress' limit 1),
    (select s.id from public.assessment_submissions s where s.assessment_id = a.id and s.employee_id = v_employee order by s.attempt_no desc limit 1),
    (select s.status from public.assessment_submissions s where s.assessment_id = a.id and s.employee_id = v_employee order by s.attempt_no desc limit 1),
    (select bool_or(s.passed) from public.assessment_submissions s where s.assessment_id = a.id and s.employee_id = v_employee)
  from public.assessments a
  where a.tenant_id = public.current_tenant_id() and a.status = 'published'
    and (a.available_from is null or a.available_from <= now())
    and (a.available_until is null or a.available_until >= now())
  order by a.title;
end;
$$;

-- The form as a taker sees it: no answer keys, no is_correct.
create or replace function public.assessment_form(p_assessment uuid)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  a record;
begin
  select * into a from public.assessments where id = p_assessment;
  return jsonb_build_object(
    'id', a.id, 'title', a.title, 'description', a.description, 'instructions', a.instructions,
    'time_limit_minutes', a.time_limit_minutes, 'max_attempts', a.max_attempts,
    'questions', coalesce((
      select jsonb_agg(x.obj order by x.sort_key)
      from (
        select jsonb_build_object(
          'id', q.id, 'type', q.qtype, 'label', q.label, 'help_text', q.help_text,
          'required', q.required, 'points', q.points, 'config', q.config,
          'options', coalesce((
            select jsonb_agg(jsonb_build_object('id', o.id, 'label', o.label)
              order by case when a.shuffle_options then random() else o.position end)
            from public.assessment_options o where o.question_id = q.id), '[]'::jsonb)
        ) as obj,
        case when a.shuffle_questions then random() else q.position end as sort_key
        from public.assessment_questions q
        where q.assessment_id = p_assessment
          and not (a.shuffle_questions and q.qtype = 'section')
      ) x), '[]'::jsonb)
  );
end;
$$;
revoke all on function public.assessment_form(uuid) from public, anon, authenticated;

create or replace function public.assessment_start(p_assessment uuid)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_employee uuid := public.current_employee_id();
  v_tenant uuid := public.current_tenant_id();
  a record;
  s record;
  v_used integer;
begin
  if v_employee is null or not public.has_internal_access() then
    raise exception 'Your login is not linked to an employee record' using errcode = '42501';
  end if;
  select * into a from public.assessments
  where id = p_assessment and tenant_id = v_tenant and status = 'published';
  if not found
     or (a.available_from is not null and a.available_from > now())
     or (a.available_until is not null and a.available_until < now()) then
    raise exception 'This assessment is not available' using errcode = 'P0002';
  end if;

  perform public.assessment_expire_stale();

  select * into s from public.assessment_submissions
  where assessment_id = p_assessment and employee_id = v_employee and status = 'in_progress';
  if not found then
    select count(*) into v_used from public.assessment_submissions
    where assessment_id = p_assessment and employee_id = v_employee;
    if v_used >= a.max_attempts then
      raise exception 'You have used all attempts for this assessment' using errcode = '22023';
    end if;
    insert into public.assessment_submissions (tenant_id, assessment_id, employee_id, attempt_no, deadline)
    values (v_tenant, p_assessment, v_employee, v_used + 1,
      case when a.time_limit_minutes is null then null else now() + make_interval(mins => a.time_limit_minutes) end)
    returning * into s;
  end if;

  return jsonb_build_object('submission_id', s.id, 'attempt_no', s.attempt_no,
    'started_at', s.started_at, 'deadline', s.deadline, 'draft_answers', coalesce(s.draft_answers, '{}'::jsonb),
    'form', public.assessment_form(p_assessment));
end;
$$;

-- Checks one answer's shape and scores it. Returns the cleaned value to store.
create or replace function public.assessment_grade_answer(p_q public.assessment_questions, p_val jsonb, p_submission uuid)
returns table (o_points numeric, o_manual boolean, o_clean jsonb)
language plpgsql
stable
security definer
set search_path = public
as $$
declare
  v_key jsonb := coalesce((select k.answer_key from public.assessment_answer_keys k where k.question_id = p_q.id), '{}'::jsonb);
  v_text text;
  v_n numeric;
  v_sel uuid;
  v_ids uuid[];
  v_correct uuid[];
  v_hit integer;
  v_wrong integer;
  v_cs boolean;
begin
  o_points := 0;
  o_manual := false;
  o_clean := null;

  -- Empty answers (including an empty rich-text editor) are just "not answered".
  if p_val is null or p_val = 'null'::jsonb or p_val = '[]'::jsonb or p_val = '{}'::jsonb then
    return next; return;
  end if;
  if jsonb_typeof(p_val) = 'string' then
    v_text := p_val #>> '{}';
    if p_q.qtype = 'long_text' then
      v_text := regexp_replace(regexp_replace(v_text, '<[^>]*>', '', 'g'), '&nbsp;|\s', '', 'g');
    end if;
    if btrim(v_text) = '' then
      return next; return;
    end if;
  end if;

  if p_q.qtype in ('single_choice', 'dropdown', 'true_false') then
    begin
      v_sel := (p_val #>> '{}')::uuid;
    exception when others then
      raise exception 'Invalid answer for "%"', p_q.label using errcode = '22023';
    end;
    if not exists (select 1 from public.assessment_options where id = v_sel and question_id = p_q.id) then
      raise exception 'Invalid answer for "%"', p_q.label using errcode = '22023';
    end if;
    if exists (select 1 from public.assessment_options where id = v_sel and question_id = p_q.id and is_correct) then
      o_points := p_q.points;
    end if;
    o_clean := to_jsonb(v_sel::text);

  elsif p_q.qtype = 'multiple_choice' then
    if jsonb_typeof(p_val) <> 'array' then
      raise exception 'Invalid answer for "%"', p_q.label using errcode = '22023';
    end if;
    begin
      select array_agg(distinct x::uuid) into v_ids from jsonb_array_elements_text(p_val) x;
    exception when others then
      raise exception 'Invalid answer for "%"', p_q.label using errcode = '22023';
    end;
    if (select count(*) from public.assessment_options where question_id = p_q.id and id = any (v_ids)) <> cardinality(v_ids) then
      raise exception 'Invalid answer for "%"', p_q.label using errcode = '22023';
    end if;
    v_correct := array(select id from public.assessment_options where question_id = p_q.id and is_correct);
    v_hit := (select count(*) from unnest(v_ids) i where i = any (v_correct));
    v_wrong := cardinality(v_ids) - v_hit;
    if cardinality(v_correct) > 0 then
      if p_q.config ->> 'scoring' = 'partial' then
        o_points := round(p_q.points * greatest(0, v_hit - v_wrong)::numeric / cardinality(v_correct), 2);
      elsif v_wrong = 0 and v_hit = cardinality(v_correct) then
        o_points := p_q.points;
      end if;
    end if;
    o_clean := to_jsonb(array(select i::text from unnest(v_ids) i));

  elsif p_q.qtype = 'short_text' then
    v_text := btrim(p_val #>> '{}');
    if length(v_text) > 1000 then
      raise exception '"%" is too long (1000 characters at most)', p_q.label using errcode = '22023';
    end if;
    if jsonb_typeof(v_key -> 'accepted') = 'array' and jsonb_array_length(v_key -> 'accepted') > 0 then
      v_cs := coalesce((v_key ->> 'case_sensitive')::boolean, false);
      if exists (select 1 from jsonb_array_elements_text(v_key -> 'accepted') as acc (val)
        where case when v_cs then btrim(acc.val) = v_text else lower(btrim(acc.val)) = lower(v_text) end) then
        o_points := p_q.points;
      end if;
    elsif p_q.points > 0 then
      o_manual := true;
    end if;
    o_clean := to_jsonb(v_text);

  elsif p_q.qtype = 'long_text' then
    v_text := p_val #>> '{}';
    if length(v_text) > 20000 then
      raise exception '"%" is too long (20000 characters at most)', p_q.label using errcode = '22023';
    end if;
    o_manual := p_q.points > 0;
    o_clean := to_jsonb(v_text);

  elsif p_q.qtype = 'number' then
    begin
      v_n := (p_val #>> '{}')::numeric;
    exception when others then
      raise exception '"%" must be a number', p_q.label using errcode = '22023';
    end;
    if (p_q.config ->> 'min') is not null and v_n < (p_q.config ->> 'min')::numeric
       or (p_q.config ->> 'max') is not null and v_n > (p_q.config ->> 'max')::numeric then
      raise exception '"%" is outside the allowed range', p_q.label using errcode = '22023';
    end if;
    if v_key ->> 'answer' is not null then
      if abs(v_n - (v_key ->> 'answer')::numeric) <= coalesce((v_key ->> 'tolerance')::numeric, 0) then
        o_points := p_q.points;
      end if;
    elsif p_q.points > 0 then
      o_manual := true;
    end if;
    o_clean := to_jsonb(v_n);

  elsif p_q.qtype = 'date' then
    begin
      v_text := ((p_val #>> '{}')::date)::text;
    exception when others then
      raise exception '"%" must be a date', p_q.label using errcode = '22023';
    end;
    if v_key ->> 'answer' is not null then
      if v_text = ((v_key ->> 'answer')::date)::text then
        o_points := p_q.points;
      end if;
    elsif p_q.points > 0 then
      o_manual := true;
    end if;
    o_clean := to_jsonb(v_text);

  elsif p_q.qtype = 'rating' then
    begin
      v_n := (p_val #>> '{}')::integer;
    exception when others then
      raise exception '"%" must be a whole number', p_q.label using errcode = '22023';
    end;
    if v_n < coalesce((p_q.config ->> 'min')::integer, 1) or v_n > coalesce((p_q.config ->> 'max')::integer, 5) then
      raise exception '"%" is outside the scale', p_q.label using errcode = '22023';
    end if;
    o_clean := to_jsonb(v_n);

  elsif p_q.qtype = 'file_upload' then
    if jsonb_typeof(p_val) <> 'object' or coalesce(p_val ->> 'path', '') = '' then
      raise exception 'Invalid file for "%"', p_q.label using errcode = '22023';
    end if;
    if (p_val ->> 'path') not like p_q.tenant_id::text || '/' || p_submission::text || '/%' then
      raise exception 'Invalid file for "%"', p_q.label using errcode = '22023';
    end if;
    o_manual := p_q.points > 0;
    o_clean := jsonb_build_object('path', p_val ->> 'path', 'name', left(coalesce(p_val ->> 'name', 'file'), 200));
  end if;

  return next;
end;
$$;
revoke all on function public.assessment_grade_answer(public.assessment_questions, jsonb, uuid) from public, anon, authenticated;

-- Totals and status once nothing is waiting for a grader.
create or replace function public.assessment_finalize(p_submission uuid, p_grader uuid default null)
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  s record;
  v_pass integer;
  v_earned numeric;
  v_score numeric;
  v_title text;
begin
  select * into s from public.assessment_submissions where id = p_submission;
  select pass_mark, title into v_pass, v_title from public.assessments where id = s.assessment_id;

  if exists (select 1 from public.assessment_answers where submission_id = p_submission and needs_grading) then
    update public.assessment_submissions set status = 'submitted' where id = p_submission;
    return;
  end if;

  select coalesce(sum(points_awarded), 0) into v_earned from public.assessment_answers where submission_id = p_submission;
  v_score := case when coalesce(s.points_possible, 0) > 0 then round(100 * v_earned / s.points_possible, 2) end;

  update public.assessment_submissions
  set status = 'graded', points_earned = v_earned, score_percent = v_score,
      passed = case when v_pass is null or v_score is null then null else v_score >= v_pass end,
      graded_at = now(), graded_by = p_grader
  where id = p_submission;

  if p_grader is not null then
    perform public.assessment_notify(s.employee_id, 'Assessment graded: ' || v_title,
      case when v_score is null then 'Your answers have been reviewed.' else 'You scored ' || v_score || '%.' end);
  end if;
end;
$$;
revoke all on function public.assessment_finalize(uuid, uuid) from public, anon, authenticated;

create or replace function public.assessment_get_result(p_submission uuid)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  s record;
  a record;
  v_staff boolean := public.assessment_staff();
  v_used integer;
  v_reveal boolean;
  v_answers jsonb := null;
begin
  select * into s from public.assessment_submissions
  where id = p_submission and tenant_id = public.current_tenant_id()
    and (employee_id = public.current_employee_id() or v_staff);
  if not found then
    raise exception 'Result not found' using errcode = 'P0002';
  end if;
  select * into a from public.assessments where id = s.assessment_id;
  select count(*) into v_used from public.assessment_submissions
  where assessment_id = s.assessment_id and employee_id = s.employee_id;

  v_reveal := v_staff or (s.status = 'graded' and a.result_visibility = 'score_and_answers'
    and (s.passed is true or v_used >= a.max_attempts));

  if v_reveal then
    select coalesce(jsonb_agg(jsonb_build_object(
      'question_id', q.id, 'type', q.qtype, 'label', q.label, 'help_text', q.help_text,
      'max_points', q.points, 'config', q.config,
      'value', ans.value, 'points_awarded', ans.points_awarded, 'comment', ans.grader_comment,
      'needs_grading', coalesce(ans.needs_grading, false), 'manually_graded', coalesce(ans.manually_graded, false),
      'options', coalesce((select jsonb_agg(jsonb_build_object('id', o.id, 'label', o.label, 'is_correct', o.is_correct) order by o.position)
        from public.assessment_options o where o.question_id = q.id), '[]'::jsonb),
      'answer_key', (select k.answer_key from public.assessment_answer_keys k where k.question_id = q.id)
    ) order by q.position), '[]'::jsonb) into v_answers
    from public.assessment_questions q
    left join public.assessment_answers ans on ans.submission_id = s.id and ans.question_id = q.id
    where q.assessment_id = s.assessment_id and q.qtype <> 'section';
  end if;

  return jsonb_build_object(
    'submission', jsonb_build_object('id', s.id, 'status', s.status, 'attempt_no', s.attempt_no,
      'started_at', s.started_at, 'submitted_at', s.submitted_at, 'graded_at', s.graded_at,
      'points_earned', s.points_earned, 'points_possible', s.points_possible,
      'score_percent', s.score_percent, 'passed', s.passed, 'employee_id', s.employee_id,
      'employee_name', case when v_staff then (select e.full_name from public.employees e where e.id = s.employee_id) end),
    'assessment', jsonb_build_object('id', a.id, 'title', a.title, 'pass_mark', a.pass_mark,
      'max_attempts', a.max_attempts, 'result_visibility', a.result_visibility),
    'attempts_used', v_used,
    'attempts_remaining', greatest(a.max_attempts - v_used, 0),
    'pending_grading', s.status = 'submitted',
    'answers_visible', v_reveal,
    'answers', v_answers
  );
end;
$$;

create or replace function public.assessment_submit(p_submission uuid, p_answers jsonb)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  s record;
  q public.assessment_questions;
  r record;
  v_total numeric := 0;
begin
  if p_answers is null or jsonb_typeof(p_answers) <> 'object' then
    raise exception 'Answers must be an object' using errcode = '22023';
  end if;

  select * into s from public.assessment_submissions
  where id = p_submission and employee_id = public.current_employee_id() and tenant_id = public.current_tenant_id()
  for update;
  if not found then
    raise exception 'Attempt not found' using errcode = 'P0002';
  end if;
  if s.status <> 'in_progress' then
    raise exception 'This attempt was already submitted' using errcode = '22023';
  end if;
  -- The attempt itself is marked expired by assessment_expire_stale() the next time the list or start runs.
  if s.deadline is not null and now() > s.deadline + interval '90 seconds' then
    raise exception 'Time is up for this attempt' using errcode = '22023';
  end if;

  for q in select * from public.assessment_questions
    where assessment_id = s.assessment_id and qtype <> 'section' order by position loop
    select * into r from public.assessment_grade_answer(q, p_answers -> q.id::text, p_submission);
    if r.o_clean is null and q.required then
      raise exception 'Please answer: %', q.label using errcode = '22023';
    end if;
    insert into public.assessment_answers (tenant_id, submission_id, question_id, value, points_awarded, needs_grading)
    values (s.tenant_id, p_submission, q.id, r.o_clean,
      case when r.o_manual then null else r.o_points end, r.o_manual);
    v_total := v_total + q.points;
  end loop;

  update public.assessment_submissions
  set submitted_at = now(), status = 'submitted', points_possible = v_total, draft_answers = null
  where id = p_submission;
  perform public.assessment_finalize(p_submission, null);
  if exists (select 1 from public.assessment_submissions where id = p_submission and status = 'submitted') then
    perform public.assessment_notify_graders(p_submission);
  end if;

  return public.assessment_get_result(p_submission);
end;
$$;

-- Tells everyone who can grade (except the person who submitted) that an attempt is waiting.
create or replace function public.assessment_notify_graders(p_submission uuid)
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  s record;
  v_title text;
  v_name text;
  v_submitter uuid;
begin
  select * into s from public.assessment_submissions where id = p_submission;
  select title into v_title from public.assessments where id = s.assessment_id;
  select full_name, user_id into v_name, v_submitter from public.employees where id = s.employee_id;

  insert into public.notifications (tenant_id, user_id, category, alert_type, severity, title, body, link_path, source)
  select s.tenant_id, g.user_id, 'assessments', 'grading_needed', 'low',
    'Assessment waiting to be graded', coalesce(v_name, 'Someone') || ' submitted "' || v_title || '".',
    '/workforce/assessments/admin/grade/' || p_submission, 'assessments'
  from (
    select distinct ur.user_id
    from public.user_roles ur
    join public.roles r on r.key = ur.role and (r.tenant_id is null or r.tenant_id = ur.tenant_id)
    join public.role_permissions rp on rp.role_id = r.id
    where ur.tenant_id = s.tenant_id and not r.is_external
      and (ur.valid_from is null or ur.valid_from <= now())
      and (ur.valid_until is null or ur.valid_until > now())
      and rp.permission in ('assessments.grade', 'assessments.manage', 'assessments.*', '*.grade', '*.manage', '*')
  ) g
  where g.user_id is distinct from v_submitter
    and coalesce((select np.in_app from public.notification_preferences np
      where np.user_id = g.user_id and np.category = 'assessments'), true);
end;
$$;
revoke all on function public.assessment_notify_graders(uuid) from public, anon, authenticated;

-- Saves what's typed so far (the final grading only ever uses assessment_submit's answers).
create or replace function public.assessment_save_draft(p_submission uuid, p_answers jsonb)
returns void
language plpgsql
security definer
set search_path = public
as $$
begin
  if p_answers is null or jsonb_typeof(p_answers) <> 'object' or length(p_answers::text) > 300000 then
    raise exception 'Invalid draft' using errcode = '22023';
  end if;
  update public.assessment_submissions
  set draft_answers = p_answers
  where id = p_submission and employee_id = public.current_employee_id()
    and tenant_id = public.current_tenant_id() and status = 'in_progress';
end;
$$;

-- ---------------------------------------------------------------------------
-- 8. Grading and admin lists
-- ---------------------------------------------------------------------------

-- p_grades: [{ question_id, points, comment }]
create or replace function public.assessment_grade(p_submission uuid, p_grades jsonb)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  s record;
  g jsonb;
  q record;
  v_points numeric;
begin
  if not (public.has_permission('assessments.grade') or public.has_permission('assessments.manage')) then
    raise exception 'Not allowed' using errcode = '42501';
  end if;
  if p_grades is null or jsonb_typeof(p_grades) <> 'array' then
    raise exception 'Grades must be a list' using errcode = '22023';
  end if;
  select * into s from public.assessment_submissions
  where id = p_submission and tenant_id = public.current_tenant_id() and status in ('submitted', 'graded')
  for update;
  if not found then
    raise exception 'Submission not found' using errcode = 'P0002';
  end if;
  if s.employee_id = public.current_employee_id() then
    raise exception 'You can''t grade your own attempt' using errcode = '42501';
  end if;

  for g in select * from jsonb_array_elements(p_grades) loop
    select qu.id, qu.points, ans.id as answer_id, ans.needs_grading, ans.manually_graded
    into q
    from public.assessment_answers ans
    join public.assessment_questions qu on qu.id = ans.question_id
    where ans.submission_id = p_submission and ans.question_id = (g ->> 'question_id')::uuid;
    if not found or not (q.needs_grading or q.manually_graded) then
      raise exception 'That answer can''t be graded manually' using errcode = '22023';
    end if;
    v_points := (g ->> 'points')::numeric;
    if v_points is null or v_points < 0 or v_points > q.points then
      raise exception 'Points must be between 0 and %', q.points using errcode = '22023';
    end if;
    update public.assessment_answers
    set points_awarded = v_points, needs_grading = false, manually_graded = true,
        grader_comment = nullif(btrim(coalesce(g ->> 'comment', '')), '')
    where id = q.answer_id;
  end loop;

  perform public.assessment_finalize(p_submission, auth.uid());
  return public.assessment_get_result(p_submission);
end;
$$;

create or replace function public.assessment_admin_list()
returns table (
  id uuid, title text, status text, pass_mark integer, time_limit_minutes integer, max_attempts integer,
  question_count integer, points_total numeric, submissions integer, pending_grading integer,
  avg_score numeric, updated_at timestamptz)
language plpgsql
security definer
set search_path = public
as $$
begin
  if not public.assessment_staff() then
    raise exception 'Not allowed' using errcode = '42501';
  end if;
  perform public.assessment_expire_stale();
  return query
  select a.id, a.title, a.status, a.pass_mark, a.time_limit_minutes, a.max_attempts,
    (select count(*)::integer from public.assessment_questions q where q.assessment_id = a.id and q.qtype <> 'section'),
    (select coalesce(sum(q.points), 0) from public.assessment_questions q where q.assessment_id = a.id),
    (select count(*)::integer from public.assessment_submissions s where s.assessment_id = a.id and s.status <> 'in_progress'),
    (select count(*)::integer from public.assessment_submissions s where s.assessment_id = a.id and s.status = 'submitted'),
    (select round(avg(s.score_percent), 1) from public.assessment_submissions s where s.assessment_id = a.id and s.status = 'graded'),
    a.updated_at
  from public.assessments a
  where a.tenant_id = public.current_tenant_id()
  order by a.updated_at desc;
end;
$$;

-- The full definition including answer keys, for the builder.
create or replace function public.assessment_definition(p_assessment uuid)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
begin
  if not public.assessment_staff() then
    raise exception 'Not allowed' using errcode = '42501';
  end if;
  return jsonb_build_object(
    'locked', exists (select 1 from public.assessment_submissions where assessment_id = p_assessment),
    'questions', coalesce((
      select jsonb_agg(jsonb_build_object(
        'id', q.id, 'type', q.qtype, 'label', q.label, 'help_text', q.help_text, 'required', q.required,
        'points', q.points, 'config', q.config,
        'options', coalesce((select jsonb_agg(jsonb_build_object('label', o.label, 'is_correct', o.is_correct) order by o.position)
          from public.assessment_options o where o.question_id = q.id), '[]'::jsonb),
        'answer_key', (select k.answer_key from public.assessment_answer_keys k where k.question_id = q.id)
      ) order by q.position)
      from public.assessment_questions q
      where q.assessment_id = p_assessment and q.tenant_id = public.current_tenant_id()), '[]'::jsonb));
end;
$$;

revoke all on function public.assessment_save_definition(uuid, jsonb), public.assessment_duplicate(uuid),
  public.assessment_my_list(), public.assessment_start(uuid), public.assessment_get_result(uuid),
  public.assessment_submit(uuid, jsonb), public.assessment_grade(uuid, jsonb),
  public.assessment_admin_list(), public.assessment_definition(uuid), public.assessment_save_draft(uuid, jsonb) from public, anon;
grant execute on function public.assessment_save_definition(uuid, jsonb), public.assessment_duplicate(uuid),
  public.assessment_my_list(), public.assessment_start(uuid), public.assessment_get_result(uuid),
  public.assessment_submit(uuid, jsonb), public.assessment_grade(uuid, jsonb),
  public.assessment_admin_list(), public.assessment_definition(uuid), public.assessment_save_draft(uuid, jsonb) to authenticated;
