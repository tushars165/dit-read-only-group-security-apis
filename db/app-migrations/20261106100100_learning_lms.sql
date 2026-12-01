-- Learning (LMS): short video courses with a quiz at the end.
--
-- * HR (learning.manage) builds courses: lessons (uploaded video up to 50 MB,
--   PDF, or a YouTube/Vimeo link) and a single-choice / true-false quiz.
-- * Every internal user can browse the published catalog, enroll themselves,
--   watch, take the quiz and get a certificate. No supervisor or site binding.
-- * Performance rules assign courses automatically (late arrivals, absences,
--   missed patrols, failed quizzes) from a nightly job.
-- * Certificates never expire. English only.
--
-- Quiz answers never reach the browser: questions come from learning_get_quiz()
-- without the answer key and grading happens in learning_submit_quiz().

-- ---------------------------------------------------------------------------
-- 1. Permission
-- ---------------------------------------------------------------------------

insert into public.permissions (key, module, description) values
  ('learning.manage', 'learning', 'Create courses and quizzes, set auto-assign rules, assign courses and see everyone''s learning progress')
on conflict (key) do update set module = excluded.module, description = excluded.description;

insert into public.role_permissions (role_id, permission)
select r.id, g.permission
from (values ('hr_manager', 'learning.*')) as g (role_key, permission)
join public.roles r on r.key = g.role_key and r.tenant_id is null
on conflict do nothing;

-- ---------------------------------------------------------------------------
-- 2. Tables
-- ---------------------------------------------------------------------------

create table if not exists public.learning_courses (
  id uuid primary key default gen_random_uuid(),
  tenant_id uuid not null default public.current_tenant_id() references public.tenants (id),
  title text not null check (length(btrim(title)) > 0),
  description text,
  category text,
  thumbnail_path text,
  status text not null default 'draft' check (status in ('draft', 'published', 'archived')),
  pass_mark integer not null default 70 check (pass_mark between 1 and 100),
  max_attempts integer not null default 3 check (max_attempts between 1 and 10),
  created_by uuid default auth.uid(),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  unique (id, tenant_id)
);
create index if not exists learning_courses_status_idx on public.learning_courses (tenant_id, status);

create table if not exists public.learning_lessons (
  id uuid primary key default gen_random_uuid(),
  tenant_id uuid not null default public.current_tenant_id() references public.tenants (id),
  course_id uuid not null,
  title text not null check (length(btrim(title)) > 0),
  lesson_type text not null check (lesson_type in ('video_upload', 'video_link', 'pdf')),
  storage_path text,
  external_url text,
  file_name text,
  size_bytes bigint check (size_bytes is null or size_bytes between 0 and 52428800),
  position integer not null default 0,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  unique (id, tenant_id),
  foreign key (course_id, tenant_id) references public.learning_courses (id, tenant_id) on delete cascade,
  check (
    (lesson_type = 'video_link' and external_url is not null and storage_path is null
      and external_url ~* '^https://((www|m)\.)?(youtube\.com|youtube-nocookie\.com|youtu\.be|vimeo\.com|player\.vimeo\.com)/')
    or (lesson_type in ('video_upload', 'pdf') and storage_path is not null and external_url is null)
  )
);
create index if not exists learning_lessons_course_idx on public.learning_lessons (tenant_id, course_id, position);

create table if not exists public.learning_questions (
  id uuid primary key default gen_random_uuid(),
  tenant_id uuid not null default public.current_tenant_id() references public.tenants (id),
  course_id uuid not null,
  question_text text not null check (length(btrim(question_text)) > 0),
  question_type text not null default 'single_choice' check (question_type in ('single_choice', 'true_false')),
  explanation text,
  position integer not null default 0,
  created_at timestamptz not null default now(),
  unique (id, tenant_id),
  foreign key (course_id, tenant_id) references public.learning_courses (id, tenant_id) on delete cascade
);
create index if not exists learning_questions_course_idx on public.learning_questions (tenant_id, course_id, position);

create table if not exists public.learning_options (
  id uuid primary key default gen_random_uuid(),
  tenant_id uuid not null default public.current_tenant_id() references public.tenants (id),
  question_id uuid not null,
  option_text text not null check (length(btrim(option_text)) > 0),
  is_correct boolean not null default false,
  position integer not null default 0,
  foreign key (question_id, tenant_id) references public.learning_questions (id, tenant_id) on delete cascade
);
create index if not exists learning_options_question_idx on public.learning_options (question_id);

create table if not exists public.learning_rules (
  id uuid primary key default gen_random_uuid(),
  tenant_id uuid not null default public.current_tenant_id() references public.tenants (id),
  name text not null check (length(btrim(name)) > 0),
  metric text not null check (metric in ('late_arrivals', 'absences', 'missed_patrols', 'failed_quizzes')),
  threshold integer not null check (threshold >= 1),
  window_days integer not null default 30 check (window_days between 1 and 365),
  course_id uuid not null,
  due_in_days integer not null default 14 check (due_in_days between 1 and 365),
  is_active boolean not null default true,
  last_run_at timestamptz,
  last_assigned integer,
  created_by uuid default auth.uid(),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  unique (id, tenant_id),
  foreign key (course_id, tenant_id) references public.learning_courses (id, tenant_id)
);

create table if not exists public.learning_enrollments (
  id uuid primary key default gen_random_uuid(),
  tenant_id uuid not null default public.current_tenant_id() references public.tenants (id),
  course_id uuid not null,
  employee_id uuid not null references public.employees (id) on delete cascade,
  source text not null default 'self' check (source in ('self', 'manual', 'auto')),
  rule_id uuid references public.learning_rules (id) on delete set null,
  trigger_note text,
  assigned_by uuid default auth.uid(),
  due_date date,
  status text not null default 'enrolled' check (status in ('enrolled', 'in_progress', 'completed')),
  enrolled_at timestamptz not null default now(),
  completed_at timestamptz,
  unique (id, tenant_id),
  unique (course_id, employee_id),
  foreign key (course_id, tenant_id) references public.learning_courses (id, tenant_id)
);
create index if not exists learning_enrollments_employee_idx on public.learning_enrollments (tenant_id, employee_id);

create table if not exists public.learning_lesson_progress (
  id uuid primary key default gen_random_uuid(),
  tenant_id uuid not null default public.current_tenant_id() references public.tenants (id),
  enrollment_id uuid not null references public.learning_enrollments (id) on delete cascade,
  lesson_id uuid not null references public.learning_lessons (id) on delete cascade,
  completed_at timestamptz not null default now(),
  unique (enrollment_id, lesson_id)
);

create table if not exists public.learning_attempts (
  id uuid primary key default gen_random_uuid(),
  tenant_id uuid not null default public.current_tenant_id() references public.tenants (id),
  enrollment_id uuid not null references public.learning_enrollments (id) on delete cascade,
  score integer not null check (score between 0 and 100),
  passed boolean not null,
  answers jsonb not null default '{}'::jsonb,
  attempted_at timestamptz not null default now()
);
create index if not exists learning_attempts_enrollment_idx on public.learning_attempts (enrollment_id, attempted_at);

create table if not exists public.learning_certificates (
  id uuid primary key default gen_random_uuid(),
  tenant_id uuid not null default public.current_tenant_id() references public.tenants (id),
  enrollment_id uuid not null unique references public.learning_enrollments (id) on delete cascade,
  certificate_no text not null,
  score integer,
  issued_at timestamptz not null default now(),
  unique (tenant_id, certificate_no)
);

do $$
declare
  t text;
begin
  foreach t in array array['learning_courses', 'learning_lessons', 'learning_rules'] loop
    execute format('drop trigger if exists %I on public.%I', t || '_updated_at', t);
    execute format('create trigger %I before update on public.%I for each row execute function public.set_updated_at()', t || '_updated_at', t);
  end loop;
end $$;

-- A course can only be published when learners can actually finish it: at
-- least one lesson, and every question has 2+ options with exactly one correct.
create or replace function public.learning_courses_publish_guard()
returns trigger
language plpgsql
set search_path = public
as $$
begin
  if new.status = 'published' and (tg_op = 'INSERT' or old.status is distinct from 'published') then
    if not exists (select 1 from public.learning_lessons where course_id = new.id) then
      raise exception 'Add at least one lesson before publishing' using errcode = '23514';
    end if;
    if exists (
      select 1 from public.learning_questions q
      where q.course_id = new.id
        and ((select count(*) from public.learning_options o where o.question_id = q.id) < 2
          or (select count(*) from public.learning_options o where o.question_id = q.id and o.is_correct) <> 1)
    ) then
      raise exception 'Every quiz question needs at least two options and exactly one correct answer' using errcode = '23514';
    end if;
  end if;
  return new;
end;
$$;
drop trigger if exists learning_courses_publish_guard on public.learning_courses;
create trigger learning_courses_publish_guard before insert or update on public.learning_courses
  for each row execute function public.learning_courses_publish_guard();

-- ---------------------------------------------------------------------------
-- 3. RLS
-- ---------------------------------------------------------------------------

alter table public.learning_courses enable row level security;
alter table public.learning_lessons enable row level security;
alter table public.learning_questions enable row level security;
alter table public.learning_options enable row level security;
alter table public.learning_rules enable row level security;
alter table public.learning_enrollments enable row level security;
alter table public.learning_lesson_progress enable row level security;
alter table public.learning_attempts enable row level security;
alter table public.learning_certificates enable row level security;

revoke all on public.learning_courses, public.learning_lessons, public.learning_questions, public.learning_options,
  public.learning_rules, public.learning_enrollments, public.learning_lesson_progress, public.learning_attempts,
  public.learning_certificates from anon, authenticated;

-- Content and rules: HR writes. Courses and lessons are readable by every
-- internal user once out of draft; the quiz tables (answer key!) only by HR.
grant select, insert, update, delete on public.learning_courses, public.learning_lessons,
  public.learning_questions, public.learning_options, public.learning_rules to authenticated;
-- Enrollments, progress, attempts and certificates change only through the RPCs below.
grant select on public.learning_lesson_progress, public.learning_attempts, public.learning_certificates to authenticated;
grant select, delete on public.learning_enrollments to authenticated;

do $$
declare
  t text;
begin
  foreach t in array array['learning_courses', 'learning_lessons', 'learning_questions', 'learning_options', 'learning_rules'] loop
    execute format('drop policy if exists %I on public.%I', t || '_insert', t);
    execute format('create policy %I on public.%I for insert to authenticated with check (tenant_id = public.current_tenant_id() and (select public.has_permission(''learning.manage'')))', t || '_insert', t);
    execute format('drop policy if exists %I on public.%I', t || '_update', t);
    execute format('create policy %I on public.%I for update to authenticated using (tenant_id = public.current_tenant_id() and (select public.has_permission(''learning.manage''))) with check (tenant_id = public.current_tenant_id())', t || '_update', t);
    execute format('drop policy if exists %I on public.%I', t || '_delete', t);
    execute format('create policy %I on public.%I for delete to authenticated using (tenant_id = public.current_tenant_id() and (select public.has_permission(''learning.manage'')))', t || '_delete', t);
  end loop;
end $$;

drop policy if exists learning_courses_select on public.learning_courses;
create policy learning_courses_select on public.learning_courses for select to authenticated
  using (tenant_id = public.current_tenant_id() and (select public.has_internal_access())
    and (status <> 'draft' or (select public.has_permission('learning.manage'))));

drop policy if exists learning_lessons_select on public.learning_lessons;
create policy learning_lessons_select on public.learning_lessons for select to authenticated
  using (tenant_id = public.current_tenant_id() and (select public.has_internal_access())
    and ((select public.has_permission('learning.manage'))
      or exists (select 1 from public.learning_courses c where c.id = course_id and c.status <> 'draft')));

drop policy if exists learning_questions_select on public.learning_questions;
create policy learning_questions_select on public.learning_questions for select to authenticated
  using (tenant_id = public.current_tenant_id() and (select public.has_permission('learning.manage')));

drop policy if exists learning_options_select on public.learning_options;
create policy learning_options_select on public.learning_options for select to authenticated
  using (tenant_id = public.current_tenant_id() and (select public.has_permission('learning.manage')));

drop policy if exists learning_rules_select on public.learning_rules;
create policy learning_rules_select on public.learning_rules for select to authenticated
  using (tenant_id = public.current_tenant_id() and (select public.has_permission('learning.manage')));

drop policy if exists learning_enrollments_select on public.learning_enrollments;
create policy learning_enrollments_select on public.learning_enrollments for select to authenticated
  using (tenant_id = public.current_tenant_id() and (select public.has_internal_access())
    and (employee_id = (select public.current_employee_id()) or (select public.has_permission('learning.manage'))));

drop policy if exists learning_enrollments_delete on public.learning_enrollments;
create policy learning_enrollments_delete on public.learning_enrollments for delete to authenticated
  using (tenant_id = public.current_tenant_id() and (select public.has_permission('learning.manage')));

do $$
declare
  t text;
begin
  foreach t in array array['learning_lesson_progress', 'learning_attempts', 'learning_certificates'] loop
    execute format('drop policy if exists %I on public.%I', t || '_select', t);
    execute format($p$create policy %I on public.%I for select to authenticated
      using (tenant_id = public.current_tenant_id() and (select public.has_internal_access())
        and ((select public.has_permission('learning.manage'))
          or exists (select 1 from public.learning_enrollments e
            where e.id = enrollment_id and e.employee_id = (select public.current_employee_id()))))$p$, t || '_select', t);
  end loop;
end $$;

-- Audit trail (same log as the other modules).
do $$
declare
  t text;
begin
  foreach t in array array['learning_courses', 'learning_lessons', 'learning_questions', 'learning_options',
    'learning_rules', 'learning_enrollments', 'learning_certificates'] loop
    execute format('drop trigger if exists %I on public.%I', t || '_audit', t);
    execute format('create trigger %I after insert or update or delete on public.%I for each row execute function public.operations_audit_trigger()', t || '_audit', t);
  end loop;
end $$;

-- ---------------------------------------------------------------------------
-- 4. Storage: private bucket, 50 MB per file (testing phase; matches the Supabase
--    free plan), tenant folders (<tenant_id>/<course_id>/<file>). To allow
--    larger files later, raise this, the size_bytes check above, MAX_UPLOAD_MB in
--    the app and Supabase's project-wide upload limit together.
-- ---------------------------------------------------------------------------

insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('learning-content', 'learning-content', false, 52428800,
  array['video/mp4', 'video/webm', 'application/pdf', 'image/jpeg', 'image/png', 'image/webp'])
on conflict (id) do update
  set file_size_limit = excluded.file_size_limit, allowed_mime_types = excluded.allowed_mime_types;

drop policy if exists learning_content_storage_select on storage.objects;
create policy learning_content_storage_select on storage.objects for select to authenticated
  using (bucket_id = 'learning-content' and (storage.foldername(name))[1] = public.current_tenant_id()::text
    and (select public.has_internal_access()));

drop policy if exists learning_content_storage_insert on storage.objects;
create policy learning_content_storage_insert on storage.objects for insert to authenticated
  with check (bucket_id = 'learning-content' and (storage.foldername(name))[1] = public.current_tenant_id()::text
    and (select public.has_permission('learning.manage')));

drop policy if exists learning_content_storage_update on storage.objects;
create policy learning_content_storage_update on storage.objects for update to authenticated
  using (bucket_id = 'learning-content' and (storage.foldername(name))[1] = public.current_tenant_id()::text
    and (select public.has_permission('learning.manage')));

drop policy if exists learning_content_storage_delete on storage.objects;
create policy learning_content_storage_delete on storage.objects for delete to authenticated
  using (bucket_id = 'learning-content' and (storage.foldername(name))[1] = public.current_tenant_id()::text
    and (select public.has_permission('learning.manage')));

-- ---------------------------------------------------------------------------
-- 5. Notifications
-- ---------------------------------------------------------------------------

alter table public.notifications drop constraint if exists notifications_source_check;
alter table public.notifications add constraint notifications_source_check
  check (source in ('security', 'fleet', 'facility', 'learning'));

create or replace function public.learning_notify(p_employee uuid, p_title text, p_body text)
returns void
language plpgsql
security definer
set search_path = public
as $$
begin
  insert into public.notifications (tenant_id, user_id, category, alert_type, severity, title, body, link_path, source)
  select e.tenant_id, e.user_id, 'learning', 'course_assigned', 'low', p_title, p_body, '/workforce/learning', 'learning'
  from public.employees e
  where e.id = p_employee and e.user_id is not null
    and coalesce((select np.in_app from public.notification_preferences np
      where np.user_id = e.user_id and np.category = 'learning'), true);
end;
$$;
revoke all on function public.learning_notify(uuid, text, text) from public, anon, authenticated;

-- ---------------------------------------------------------------------------
-- 6. Learner RPCs
-- ---------------------------------------------------------------------------

-- Marks the enrollment completed and issues the certificate (once).
create or replace function public.learning_finalize_enrollment(p_enrollment uuid, p_score integer)
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  v_tenant uuid;
begin
  update public.learning_enrollments
  set status = 'completed', completed_at = now()
  where id = p_enrollment and status <> 'completed'
  returning tenant_id into v_tenant;

  if found then
    insert into public.learning_certificates (tenant_id, enrollment_id, certificate_no, score)
    values (v_tenant, p_enrollment,
      'CERT-' || to_char(now(), 'YYYYMMDD') || '-' || upper(substr(replace(gen_random_uuid()::text, '-', ''), 1, 6)),
      p_score)
    on conflict (enrollment_id) do nothing;
  end if;
end;
$$;
revoke all on function public.learning_finalize_enrollment(uuid, integer) from public, anon, authenticated;

create or replace function public.learning_enroll_self(p_course uuid)
returns uuid
language plpgsql
security definer
set search_path = public
as $$
declare
  v_employee uuid := public.current_employee_id();
  v_tenant uuid := public.current_tenant_id();
  v_id uuid;
begin
  if v_employee is null or not public.has_internal_access() then
    raise exception 'Your login is not linked to an employee record' using errcode = '42501';
  end if;
  if not exists (select 1 from public.learning_courses where id = p_course and tenant_id = v_tenant and status = 'published') then
    raise exception 'Course not available' using errcode = 'P0002';
  end if;

  insert into public.learning_enrollments (tenant_id, course_id, employee_id, source)
  values (v_tenant, p_course, v_employee, 'self')
  on conflict (course_id, employee_id) do nothing
  returning id into v_id;

  if v_id is null then
    select id into v_id from public.learning_enrollments where course_id = p_course and employee_id = v_employee;
  end if;
  return v_id;
end;
$$;

create or replace function public.learning_complete_lesson(p_enrollment uuid, p_lesson uuid)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_enr record;
  v_total integer;
  v_done integer;
  v_questions integer;
begin
  select * into v_enr from public.learning_enrollments
  where id = p_enrollment and employee_id = public.current_employee_id() and tenant_id = public.current_tenant_id();
  if not found then
    raise exception 'Enrollment not found' using errcode = 'P0002';
  end if;
  if not exists (select 1 from public.learning_lessons where id = p_lesson and course_id = v_enr.course_id) then
    raise exception 'Lesson not in this course' using errcode = 'P0002';
  end if;

  insert into public.learning_lesson_progress (tenant_id, enrollment_id, lesson_id)
  values (v_enr.tenant_id, p_enrollment, p_lesson)
  on conflict (enrollment_id, lesson_id) do nothing;

  update public.learning_enrollments set status = 'in_progress' where id = p_enrollment and status = 'enrolled';

  select count(*) into v_total from public.learning_lessons where course_id = v_enr.course_id;
  select count(*) into v_done from public.learning_lesson_progress where enrollment_id = p_enrollment;
  select count(*) into v_questions from public.learning_questions where course_id = v_enr.course_id;

  -- No quiz on this course: finishing the lessons completes it.
  if v_done >= v_total and v_questions = 0 then
    perform public.learning_finalize_enrollment(p_enrollment, null);
  end if;

  return jsonb_build_object('lessons_total', v_total, 'lessons_done', v_done,
    'all_done', v_done >= v_total, 'has_quiz', v_questions > 0);
end;
$$;

-- The quiz for an enrollment, without the answer key. Questions and options
-- come back shuffled. Only returned once every lesson is done.
create or replace function public.learning_get_quiz(p_enrollment uuid)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_enr record;
  v_course record;
  v_total integer;
  v_done integer;
  v_used integer;
  v_passed boolean;
  v_unlocked boolean;
  v_open boolean;
  v_questions jsonb := '[]'::jsonb;
begin
  select * into v_enr from public.learning_enrollments
  where id = p_enrollment and employee_id = public.current_employee_id() and tenant_id = public.current_tenant_id();
  if not found then
    raise exception 'Enrollment not found' using errcode = 'P0002';
  end if;
  select * into v_course from public.learning_courses where id = v_enr.course_id;

  select count(*) into v_total from public.learning_lessons where course_id = v_enr.course_id;
  select count(*) into v_done from public.learning_lesson_progress where enrollment_id = p_enrollment;
  select count(*), coalesce(bool_or(passed), false) into v_used, v_passed
  from public.learning_attempts where enrollment_id = p_enrollment;

  v_unlocked := v_done >= v_total;
  v_open := v_unlocked and not v_passed and v_enr.status <> 'completed' and v_used < v_course.max_attempts;

  if v_open then
    select coalesce(jsonb_agg(q.obj order by q.r), '[]'::jsonb) into v_questions
    from (
      select jsonb_build_object(
        'id', qu.id,
        'text', qu.question_text,
        'type', qu.question_type,
        'options', (select coalesce(jsonb_agg(jsonb_build_object('id', o.id, 'text', o.option_text) order by random()), '[]'::jsonb)
          from public.learning_options o where o.question_id = qu.id)
      ) as obj, random() as r
      from public.learning_questions qu
      where qu.course_id = v_enr.course_id
    ) q;
  end if;

  return jsonb_build_object(
    'enrollment_id', p_enrollment,
    'course_title', v_course.title,
    'pass_mark', v_course.pass_mark,
    'max_attempts', v_course.max_attempts,
    'attempts_used', v_used,
    'lessons_total', v_total,
    'lessons_done', v_done,
    'unlocked', v_unlocked,
    'completed', v_enr.status = 'completed',
    'passed', v_passed,
    'exhausted', v_unlocked and not v_passed and v_used >= v_course.max_attempts,
    'questions', v_questions
  );
end;
$$;

-- Grades server-side. p_answers = { "<question id>": "<option id>", ... }.
-- The correct answers are revealed only after a pass or the last attempt.
create or replace function public.learning_submit_quiz(p_enrollment uuid, p_answers jsonb)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_enr record;
  v_course record;
  v_total_lessons integer;
  v_done integer;
  v_used integer;
  v_questions integer;
  v_correct integer;
  v_score integer;
  v_passed boolean;
  v_reveal boolean;
  v_review jsonb := null;
begin
  if p_answers is null or jsonb_typeof(p_answers) <> 'object' then
    raise exception 'Answers must be an object' using errcode = '22023';
  end if;

  select * into v_enr from public.learning_enrollments
  where id = p_enrollment and employee_id = public.current_employee_id() and tenant_id = public.current_tenant_id()
  for update;
  if not found then
    raise exception 'Enrollment not found' using errcode = 'P0002';
  end if;
  if v_enr.status = 'completed' then
    raise exception 'Course already completed' using errcode = '22023';
  end if;
  select * into v_course from public.learning_courses where id = v_enr.course_id;

  select count(*) into v_total_lessons from public.learning_lessons where course_id = v_enr.course_id;
  select count(*) into v_done from public.learning_lesson_progress where enrollment_id = p_enrollment;
  if v_done < v_total_lessons then
    raise exception 'Finish all lessons first' using errcode = '22023';
  end if;

  select count(*) into v_used from public.learning_attempts where enrollment_id = p_enrollment;
  if v_used >= v_course.max_attempts then
    raise exception 'No attempts left' using errcode = '22023';
  end if;

  select count(*) into v_questions from public.learning_questions where course_id = v_enr.course_id;
  if v_questions = 0 then
    raise exception 'This course has no quiz' using errcode = '22023';
  end if;

  select count(*) into v_correct
  from public.learning_questions q
  where q.course_id = v_enr.course_id
    and exists (select 1 from public.learning_options o
      where o.question_id = q.id and o.is_correct and o.id::text = p_answers ->> q.id::text);

  v_score := round(100.0 * v_correct / v_questions);
  v_passed := v_score >= v_course.pass_mark;

  insert into public.learning_attempts (tenant_id, enrollment_id, score, passed, answers)
  values (v_enr.tenant_id, p_enrollment, v_score, v_passed, p_answers);
  v_used := v_used + 1;

  update public.learning_enrollments set status = 'in_progress' where id = p_enrollment and status = 'enrolled';
  if v_passed then
    perform public.learning_finalize_enrollment(p_enrollment, v_score);
  end if;

  v_reveal := v_passed or v_used >= v_course.max_attempts;
  if v_reveal then
    select jsonb_agg(jsonb_build_object(
      'question_id', q.id,
      'question', q.question_text,
      'selected_option_id', p_answers ->> q.id::text,
      'correct_option_id', (select o.id from public.learning_options o where o.question_id = q.id and o.is_correct limit 1),
      'explanation', q.explanation
    ) order by q.position) into v_review
    from public.learning_questions q where q.course_id = v_enr.course_id;
  end if;

  return jsonb_build_object(
    'score', v_score,
    'passed', v_passed,
    'pass_mark', v_course.pass_mark,
    'correct', v_correct,
    'total', v_questions,
    'attempts_used', v_used,
    'attempts_remaining', greatest(v_course.max_attempts - v_used, 0),
    'review', v_review
  );
end;
$$;

-- ---------------------------------------------------------------------------
-- 7. HR: manual assignment
-- ---------------------------------------------------------------------------

create or replace function public.learning_assign_course(p_course uuid, p_employee_ids uuid[], p_due_date date default null)
returns integer
language plpgsql
security definer
set search_path = public
as $$
declare
  v_tenant uuid := public.current_tenant_id();
  v_title text;
  v_emp uuid;
  v_count integer := 0;
begin
  if not public.has_permission('learning.manage') then
    raise exception 'Not allowed' using errcode = '42501';
  end if;
  select title into v_title from public.learning_courses
  where id = p_course and tenant_id = v_tenant and status = 'published';
  if not found then
    raise exception 'Course not available' using errcode = 'P0002';
  end if;

  foreach v_emp in array coalesce(p_employee_ids, '{}'::uuid[]) loop
    if exists (select 1 from public.employees where id = v_emp and tenant_id = v_tenant and employment_status = 'active') then
      insert into public.learning_enrollments (tenant_id, course_id, employee_id, source, due_date)
      values (v_tenant, p_course, v_emp, 'manual', p_due_date)
      on conflict (course_id, employee_id) do nothing;
      if found then
        v_count := v_count + 1;
        perform public.learning_notify(v_emp, 'New course assigned: ' || v_title,
          case when p_due_date is null then 'Open Learning to start the course.'
            else 'Please complete it by ' || to_char(p_due_date, 'DD Mon YYYY') || '.' end);
      end if;
    end if;
  end loop;
  return v_count;
end;
$$;

-- ---------------------------------------------------------------------------
-- 8. Performance rules
-- ---------------------------------------------------------------------------

-- Employees whose metric reaches the threshold in the window (active staff only).
create or replace function public.learning_metric_matches(p_tenant uuid, p_metric text, p_threshold integer, p_window integer)
returns table (employee_id uuid, metric_value integer)
language plpgsql
stable
security definer
set search_path = public
as $$
begin
  if p_metric in ('late_arrivals', 'absences') then
    return query
    select a.employee_id, count(*)::integer
    from public.attendance a
    join public.employees e on e.id = a.employee_id and e.employment_status = 'active'
    where a.tenant_id = p_tenant
      and a.status = case p_metric when 'late_arrivals' then 'late' else 'absent' end
      and a.work_date >= current_date - p_window
    group by a.employee_id
    having count(*) >= p_threshold;
  elsif p_metric = 'missed_patrols' then
    return query
    select so.employee_id, count(*)::integer
    from public.guard_tours gt
    join public.security_officers so on so.id = gt.officer_id
    join public.employees e on e.id = so.employee_id and e.employment_status = 'active'
    where gt.tenant_id = p_tenant
      and gt.status in ('missed', 'incomplete')
      and gt.scheduled_start >= now() - make_interval(days => p_window)
    group by so.employee_id
    having count(*) >= p_threshold;
  elsif p_metric = 'failed_quizzes' then
    return query
    select en.employee_id, count(*)::integer
    from public.learning_attempts la
    join public.learning_enrollments en on en.id = la.enrollment_id
    join public.employees e on e.id = en.employee_id and e.employment_status = 'active'
    where la.tenant_id = p_tenant and not la.passed
      and la.attempted_at >= now() - make_interval(days => p_window)
    group by en.employee_id
    having count(*) >= p_threshold;
  end if;
end;
$$;
revoke all on function public.learning_metric_matches(uuid, text, integer, integer) from public, anon, authenticated;

-- Dry run for the rule editor: who would be assigned right now.
create or replace function public.learning_preview_rule(p_metric text, p_threshold integer, p_window_days integer, p_course uuid)
returns table (employee_id uuid, full_name text, metric_value integer, already_enrolled boolean)
language plpgsql
stable
security definer
set search_path = public
as $$
begin
  if not public.has_permission('learning.manage') then
    raise exception 'Not allowed' using errcode = '42501';
  end if;
  return query
  select m.employee_id, e.full_name, m.metric_value,
    exists (select 1 from public.learning_enrollments en where en.course_id = p_course and en.employee_id = m.employee_id)
  from public.learning_metric_matches(public.current_tenant_id(), p_metric, p_threshold, p_window_days) m
  join public.employees e on e.id = m.employee_id
  order by m.metric_value desc, e.full_name;
end;
$$;

-- Nightly: assigns each active rule's course to everyone it matches who is not
-- already enrolled (so nobody is assigned the same course twice).
create or replace function public.learning_evaluate_rules(p_tenant uuid default null)
returns integer
language plpgsql
security definer
set search_path = public
as $$
declare
  r record;
  m record;
  v_total integer := 0;
  v_assigned integer;
  v_label text;
begin
  for r in
    select lr.*, c.title as course_title
    from public.learning_rules lr
    join public.learning_courses c on c.id = lr.course_id and c.status = 'published'
    where lr.is_active and (p_tenant is null or lr.tenant_id = p_tenant)
  loop
    v_assigned := 0;
    v_label := case r.metric
      when 'late_arrivals' then 'late arrival(s)'
      when 'absences' then 'absence(s)'
      when 'missed_patrols' then 'missed or incomplete patrol(s)'
      else 'failed quiz attempt(s)' end;

    for m in select * from public.learning_metric_matches(r.tenant_id, r.metric, r.threshold, r.window_days) loop
      insert into public.learning_enrollments (tenant_id, course_id, employee_id, source, rule_id, trigger_note, assigned_by, due_date)
      values (r.tenant_id, r.course_id, m.employee_id, 'auto', r.id,
        m.metric_value || ' ' || v_label || ' in the last ' || r.window_days || ' days',
        null, current_date + r.due_in_days)
      on conflict (course_id, employee_id) do nothing;
      if found then
        v_assigned := v_assigned + 1;
        perform public.learning_notify(m.employee_id, 'Course assigned: ' || r.course_title,
          'Based on recent performance (' || m.metric_value || ' ' || v_label || '). Please complete it by '
            || to_char(current_date + r.due_in_days, 'DD Mon YYYY') || '.');
      end if;
    end loop;

    update public.learning_rules set last_run_at = now(), last_assigned = v_assigned where id = r.id;
    v_total := v_total + v_assigned;
  end loop;
  return v_total;
end;
$$;
revoke all on function public.learning_evaluate_rules(uuid) from public, anon, authenticated;

-- HR can run the rules for their own company on demand.
create or replace function public.learning_run_rules_now()
returns integer
language plpgsql
security definer
set search_path = public
as $$
begin
  if not public.has_permission('learning.manage') then
    raise exception 'Not allowed' using errcode = '42501';
  end if;
  return public.learning_evaluate_rules(public.current_tenant_id());
end;
$$;

revoke all on function public.learning_enroll_self(uuid), public.learning_complete_lesson(uuid, uuid),
  public.learning_get_quiz(uuid), public.learning_submit_quiz(uuid, jsonb),
  public.learning_assign_course(uuid, uuid[], date),
  public.learning_preview_rule(text, integer, integer, uuid), public.learning_run_rules_now() from public, anon;
grant execute on function public.learning_enroll_self(uuid), public.learning_complete_lesson(uuid, uuid),
  public.learning_get_quiz(uuid), public.learning_submit_quiz(uuid, jsonb),
  public.learning_assign_course(uuid, uuid[], date),
  public.learning_preview_rule(text, integer, integer, uuid), public.learning_run_rules_now() to authenticated;

do $$
begin
  create extension if not exists pg_cron;
  perform cron.unschedule(jobid) from cron.job where jobname = 'learning-evaluate-rules';
  perform cron.schedule('learning-evaluate-rules', '30 2 * * *', 'select public.learning_evaluate_rules(null)');
exception when others then
  raise notice 'pg_cron not scheduled for learning rules: %', sqlerrm;
end $$;
