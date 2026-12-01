-- Courses no longer have their own quiz: a course can instead have one linked
-- "final assessment" from the Assessments module.
--
-- A course is complete when ALL of these hold:
--   1. every lesson is done;
--   2. the linked assessment is passed, if one is linked, marked required and
--      currently published. "Passed" = a graded attempt that passed, or any graded
--      attempt when the assessment has no pass mark.
-- Assessments that wait for a grader keep the course "in progress" until graded;
-- grading re-checks every enrolled learner automatically.
-- Courses completed before a link was added stay completed.
--
-- This migration also REMOVES the old course quizzes for good: questions, options,
-- attempts, the quiz functions, each course's pass mark / attempt limit, and the
-- "failed quiz attempts" auto-assign rule metric (rules using it are deleted).
-- Certificates already issued are kept.

alter table public.learning_courses
  add column if not exists assessment_id uuid references public.assessments (id) on delete set null,
  add column if not exists assessment_required boolean not null default true;

create index if not exists learning_courses_assessment_idx on public.learning_courses (assessment_id)
  where assessment_id is not null;

-- The assessment must belong to the same company.
create or replace function public.learning_courses_assessment_guard()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
begin
  if new.assessment_id is not null
     and not exists (select 1 from public.assessments where id = new.assessment_id and tenant_id = new.tenant_id) then
    raise exception 'That assessment belongs to another company' using errcode = '23514';
  end if;
  return new;
end;
$$;
drop trigger if exists learning_courses_assessment_guard on public.learning_courses;
create trigger learning_courses_assessment_guard before insert or update of assessment_id on public.learning_courses
  for each row execute function public.learning_courses_assessment_guard();

-- True when the person has a graded attempt that satisfies the assessment.
create or replace function public.assessment_satisfied(p_assessment uuid, p_employee uuid)
returns boolean
language sql
stable
security definer
set search_path = public
as $$
  select exists (
    select 1
    from public.assessment_submissions s
    join public.assessments a on a.id = s.assessment_id
    where s.assessment_id = p_assessment and s.employee_id = p_employee and s.status = 'graded'
      and (a.pass_mark is null or s.passed is true)
  )
$$;
revoke all on function public.assessment_satisfied(uuid, uuid) from public, anon, authenticated;

-- Completes the enrollment if every requirement is met. Safe to call any time.
create or replace function public.learning_try_complete(p_enrollment uuid)
returns boolean
language plpgsql
security definer
set search_path = public
as $$
declare
  e record;
  c record;
  a record;
  v_total integer;
  v_done integer;
  v_assessment_score numeric;
begin
  select * into e from public.learning_enrollments where id = p_enrollment;
  if not found then
    return false;
  end if;
  if e.status = 'completed' then
    return true;
  end if;
  select * into c from public.learning_courses where id = e.course_id;

  select count(*) into v_total from public.learning_lessons where course_id = e.course_id;
  select count(*) into v_done from public.learning_lesson_progress where enrollment_id = p_enrollment;
  if v_total = 0 or v_done < v_total then
    return false;
  end if;

  if c.assessment_id is not null and c.assessment_required then
    select status, pass_mark into a from public.assessments where id = c.assessment_id;
    if a.status = 'published' then
      if not public.assessment_satisfied(c.assessment_id, e.employee_id) then
        return false;
      end if;
      select max(score_percent) into v_assessment_score from public.assessment_submissions
      where assessment_id = c.assessment_id and employee_id = e.employee_id and status = 'graded';
    end if;
  end if;

  perform public.learning_finalize_enrollment(p_enrollment, round(v_assessment_score)::integer);
  return true;
end;
$$;
revoke all on function public.learning_try_complete(uuid) from public, anon, authenticated;

-- Lessons: finishing the last one completes the course unless a required assessment is still outstanding.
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

  if v_done >= v_total then
    perform public.learning_try_complete(p_enrollment);
  end if;

  return jsonb_build_object('lessons_total', v_total, 'lessons_done', v_done,
    'all_done', v_done >= v_total,
    'completed', (select status = 'completed' from public.learning_enrollments where id = p_enrollment));
end;
$$;

-- Grading finished: any course waiting on this assessment may now complete.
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
  en record;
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

  for en in
    select e.id from public.learning_enrollments e
    join public.learning_courses c on c.id = e.course_id
    where e.employee_id = s.employee_id and e.status <> 'completed' and c.assessment_id = s.assessment_id
  loop
    perform public.learning_try_complete(en.id);
  end loop;

  if p_grader is not null then
    perform public.assessment_notify(s.employee_id, 'Assessment graded: ' || v_title,
      case when v_score is null then 'Your answers have been reviewed.' else 'You scored ' || v_score || '%.' end);
  end if;
end;
$$;
revoke all on function public.assessment_finalize(uuid, uuid) from public, anon, authenticated;

-- What the course player needs to show the final assessment.
create or replace function public.learning_course_assessment(p_enrollment uuid)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  e record;
  c record;
  a record;
  v_total integer;
  v_done integer;
  v_used integer;
  v_open uuid;
  v_last record;
  v_best numeric;
begin
  select * into e from public.learning_enrollments
  where id = p_enrollment and employee_id = public.current_employee_id() and tenant_id = public.current_tenant_id();
  if not found then
    raise exception 'Enrollment not found' using errcode = 'P0002';
  end if;
  select * into c from public.learning_courses where id = e.course_id;
  if c.assessment_id is null then
    return jsonb_build_object('linked', false);
  end if;
  select * into a from public.assessments where id = c.assessment_id;
  if not found or a.status <> 'published' then
    return jsonb_build_object('linked', false);
  end if;

  -- Catch up if the course finished waiting on something that has since happened.
  perform public.learning_try_complete(p_enrollment);

  select count(*) into v_total from public.learning_lessons where course_id = e.course_id;
  select count(*) into v_done from public.learning_lesson_progress where enrollment_id = p_enrollment;
  select count(*) into v_used from public.assessment_submissions where assessment_id = a.id and employee_id = e.employee_id;
  select id into v_open from public.assessment_submissions
  where assessment_id = a.id and employee_id = e.employee_id and status = 'in_progress' limit 1;
  select id, status, score_percent, passed into v_last from public.assessment_submissions
  where assessment_id = a.id and employee_id = e.employee_id and status <> 'in_progress'
  order by attempt_no desc limit 1;
  select max(score_percent) into v_best from public.assessment_submissions
  where assessment_id = a.id and employee_id = e.employee_id and status = 'graded';

  return jsonb_build_object(
    'linked', true,
    'required', c.assessment_required,
    'assessment_id', a.id,
    'title', a.title,
    'description', a.description,
    'pass_mark', a.pass_mark,
    'time_limit_minutes', a.time_limit_minutes,
    'max_attempts', a.max_attempts,
    'attempts_used', v_used,
    'unlocked', v_done >= v_total,
    'in_progress_id', v_open,
    'last_submission_id', v_last.id,
    'last_status', v_last.status,
    'best_score', v_best,
    'satisfied', public.assessment_satisfied(a.id, e.employee_id),
    'open_now', (a.available_from is null or a.available_from <= now()) and (a.available_until is null or a.available_until >= now()),
    'completed', (select status = 'completed' from public.learning_enrollments where id = p_enrollment)
  );
end;
$$;

revoke all on function public.learning_complete_lesson(uuid, uuid), public.learning_course_assessment(uuid) from public, anon;
grant execute on function public.learning_complete_lesson(uuid, uuid), public.learning_course_assessment(uuid) to authenticated;

-- ---------------------------------------------------------------------------
-- Remove the course quizzes
-- ---------------------------------------------------------------------------

-- Publishing only needs a lesson now.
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
  end if;
  return new;
end;
$$;

-- Rules can no longer react to failed quizzes.
delete from public.learning_rules where metric = 'failed_quizzes';
alter table public.learning_rules drop constraint if exists learning_rules_metric_check;
alter table public.learning_rules add constraint learning_rules_metric_check
  check (metric in ('late_arrivals', 'absences', 'missed_patrols'));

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
  end if;
end;
$$;

revoke all on function public.learning_metric_matches(uuid, text, integer, integer) from public, anon, authenticated;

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
      else 'missed or incomplete patrol(s)' end;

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

drop function if exists public.learning_get_quiz(uuid);
drop function if exists public.learning_submit_quiz(uuid, jsonb);

drop table if exists public.learning_attempts;
drop table if exists public.learning_options;
drop table if exists public.learning_questions;

alter table public.learning_courses drop column if exists pass_mark;
alter table public.learning_courses drop column if exists max_attempts;
