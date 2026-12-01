-- Payroll: US overtime rules for hourly-paid employees (opt-in per company).
--
-- When a company turns the rules on (payroll_overtime_rules.enabled), "Generate from attendance"
-- prices each hourly employee's VERIFIED hours like this, per employee:
--   * daily overtime   hours past the employee's standard hours per day (employees.standard_hours_per_day)
--   * double time      hours past a second daily threshold (e.g. 12, as in California)
--   * weekly overtime  regular hours past a weekly threshold (FLSA: 40); weeks run Monday to Sunday.
--                      Days earlier in the same week that fall outside the payroll period still count
--                      toward the weekly total, so a period that starts mid-week is paid correctly.
-- Rates: the employee's overtime_rate / double_time_rate if set, otherwise pay_rate x the company
-- multiplier (default 1.5 and 2). Day-rate and monthly staff keep the existing calculation, and with
-- the rules off nothing changes at all.
--
-- Not modelled: the California seventh-consecutive-day rule, meal / rest premiums, and the FLSA
-- "regular rate" adjustment for non-discretionary bonuses.

alter table public.employee_compensation
  add column if not exists double_time_rate numeric(12, 2) check (double_time_rate is null or double_time_rate >= 0);

alter table public.payroll_records
  add column if not exists regular_hours numeric(8, 2),
  add column if not exists overtime_hours numeric(8, 2),
  add column if not exists double_time_hours numeric(8, 2),
  add column if not exists overtime_pay numeric(12, 2),
  add column if not exists double_time_pay numeric(12, 2);

create table if not exists public.payroll_overtime_rules (
  tenant_id uuid primary key default public.current_tenant_id() references public.tenants (id) on delete cascade,
  enabled boolean not null default false,
  overtime_multiplier numeric(4, 2) not null default 1.5 check (overtime_multiplier >= 1 and overtime_multiplier <= 10),
  double_time_after_hours numeric(4, 2) check (double_time_after_hours is null or (double_time_after_hours > 0 and double_time_after_hours <= 24)),
  double_time_multiplier numeric(4, 2) not null default 2 check (double_time_multiplier >= 1 and double_time_multiplier <= 10),
  weekly_overtime_after_hours numeric(5, 2) default 40 check (weekly_overtime_after_hours is null or (weekly_overtime_after_hours > 0 and weekly_overtime_after_hours <= 168)),
  updated_by uuid default auth.uid(),
  updated_at timestamptz not null default now()
);
alter table public.payroll_overtime_rules enable row level security;

drop policy if exists payroll_overtime_rules_select on public.payroll_overtime_rules;
create policy payroll_overtime_rules_select on public.payroll_overtime_rules for select to authenticated
  using (tenant_id = public.current_tenant_id() and (public.has_permission('payroll.view') or public.has_permission('payroll.manage')));
drop policy if exists payroll_overtime_rules_insert on public.payroll_overtime_rules;
create policy payroll_overtime_rules_insert on public.payroll_overtime_rules for insert to authenticated
  with check (tenant_id = public.current_tenant_id() and public.has_permission('payroll.manage'));
drop policy if exists payroll_overtime_rules_update on public.payroll_overtime_rules;
create policy payroll_overtime_rules_update on public.payroll_overtime_rules for update to authenticated
  using (tenant_id = public.current_tenant_id() and public.has_permission('payroll.manage'))
  with check (tenant_id = public.current_tenant_id());
revoke delete on public.payroll_overtime_rules from anon, authenticated;

drop trigger if exists payroll_overtime_rules_updated_at on public.payroll_overtime_rules;
create trigger payroll_overtime_rules_updated_at before update on public.payroll_overtime_rules
  for each row execute function public.set_updated_at();

create or replace function public.generate_payroll_from_attendance(p_run_id uuid)
returns int
language plpgsql
security invoker
set search_path = public
as $$
declare
  v_run public.payroll_runs%rowtype;
  v_rules public.payroll_overtime_rules%rowtype;
  v_count int;
begin
  select * into v_run from public.payroll_runs where id = p_run_id;
  if not found then
    raise exception 'Payroll run not found' using errcode = 'P0002';
  end if;

  select * into v_rules from public.payroll_overtime_rules where tenant_id = v_run.tenant_id and enabled;

  if not found then
    -- Existing calculation (unchanged): cost per verified attendance row plus allowances.
    with totals as (
      select
        r.employee_id,
        coalesce(sum(r.cost) filter (where r.verified_at is not null), 0) as attendance_cost,
        count(*) filter (where r.verified_at is not null and r.status in ('present', 'late', 'half_day')) as verified_shifts,
        count(*) filter (where r.verified_at is null and r.status in ('present', 'late', 'half_day')) as unverified_shifts
      from public.attendance_register r
      where r.tenant_id = v_run.tenant_id and r.work_date between v_run.period_start and v_run.period_end
      group by r.employee_id
    ),
    monthly as (
      select al.employee_id, sum(al.amount) as amount
      from public.employee_allowances al where al.basis = 'per_month' group by al.employee_id
    ),
    upserted as (
      insert into public.payroll_records as pr (
        tenant_id, payroll_run_id, employee_id, gross_pay, deductions, net_pay,
        attendance_cost, allowance_amount, verified_shifts, unverified_shifts, calculation_version, generated_at,
        regular_hours, overtime_hours, double_time_hours, overtime_pay, double_time_pay
      )
      select
        v_run.tenant_id, v_run.id, t.employee_id,
        t.attendance_cost + case when t.verified_shifts > 0 then coalesce(m.amount, 0) else 0 end,
        0,
        t.attendance_cost + case when t.verified_shifts > 0 then coalesce(m.amount, 0) else 0 end,
        t.attendance_cost, case when t.verified_shifts > 0 then coalesce(m.amount, 0) else 0 end,
        t.verified_shifts, t.unverified_shifts, 'attendance-v1', now(),
        null, null, null, null, null
      from totals t left join monthly m on m.employee_id = t.employee_id
      on conflict (payroll_run_id, employee_id) do update set
        gross_pay = excluded.gross_pay,
        net_pay = excluded.gross_pay - pr.deductions,
        attendance_cost = excluded.attendance_cost,
        allowance_amount = excluded.allowance_amount,
        verified_shifts = excluded.verified_shifts,
        unverified_shifts = excluded.unverified_shifts,
        calculation_version = excluded.calculation_version,
        generated_at = excluded.generated_at,
        regular_hours = null, overtime_hours = null, double_time_hours = null, overtime_pay = null, double_time_pay = null
      returning 1
    )
    select count(*) into v_count from upserted;
    return v_count;
  end if;

  -- US overtime rules.
  with totals as (
    select
      r.employee_id,
      coalesce(sum(r.cost) filter (where r.verified_at is not null), 0) as v1_cost,
      count(*) filter (where r.verified_at is not null and r.status in ('present', 'late', 'half_day')) as verified_shifts,
      count(*) filter (where r.verified_at is null and r.status in ('present', 'late', 'half_day')) as unverified_shifts
    from public.attendance_register r
    where r.tenant_id = v_run.tenant_id and r.work_date between v_run.period_start and v_run.period_end
    group by r.employee_id
  ),
  days as (
    -- From the Monday of the period's first week, so earlier days that week count toward the weekly total.
    select r.employee_id, r.work_date, sum(r.worked_minutes) / 60.0 as h
    from public.attendance_register r
    join public.employee_compensation c on c.employee_id = r.employee_id and c.pay_type = 'hourly'
    where r.tenant_id = v_run.tenant_id
      and r.work_date between date_trunc('week', v_run.period_start)::date and v_run.period_end
      and r.verified_at is not null and r.status in ('present', 'late', 'half_day') and r.worked_minutes is not null
    group by r.employee_id, r.work_date
  ),
  split as (
    select d.employee_id, d.work_date,
      least(d.h, x.thr) as reg_d,
      greatest(least(d.h, x.dt_thr) - x.thr, 0) as ot_d,
      greatest(d.h - x.dt_thr, 0) as dt_d
    from days d
    join public.employees e on e.id = d.employee_id
    cross join lateral (
      select coalesce(e.standard_hours_per_day, 1000) as thr,
             greatest(coalesce(v_rules.double_time_after_hours, 1000), coalesce(e.standard_hours_per_day, 1000)) as dt_thr
    ) x
  ),
  weekly as (
    select s.*,
      case when v_rules.weekly_overtime_after_hours is null then 0
           else greatest(0, least(s.reg_d, coalesce(sum(s.reg_d) over (
                  partition by s.employee_id, date_trunc('week', s.work_date)
                  order by s.work_date rows between unbounded preceding and 1 preceding), 0)
                + s.reg_d - v_rules.weekly_overtime_after_hours)) end as wk_ot
    from split s
  ),
  hours as (
    select w.employee_id,
      round(sum(w.reg_d - w.wk_ot)::numeric, 2) as reg_h,
      round(sum(w.ot_d + w.wk_ot)::numeric, 2) as ot_h,
      round(sum(w.dt_d)::numeric, 2) as dt_h
    from weekly w
    where w.work_date >= v_run.period_start
    group by w.employee_id
  ),
  allow as (
    select al.employee_id,
      coalesce(sum(al.amount) filter (where al.basis in ('per_shift', 'per_day')), 0) as per_row,
      coalesce(sum(al.amount) filter (where al.basis = 'per_month'), 0) as monthly
    from public.employee_allowances al
    group by al.employee_id
  ),
  priced as (
    select t.employee_id, t.verified_shifts, t.unverified_shifts, t.v1_cost,
      c.pay_type, c.pay_rate,
      coalesce(c.overtime_rate, round(c.pay_rate * v_rules.overtime_multiplier, 2)) as ot_rate,
      coalesce(c.double_time_rate, round(c.pay_rate * v_rules.double_time_multiplier, 2)) as dt_rate,
      h.reg_h, h.ot_h, h.dt_h,
      coalesce(a.per_row, 0) as per_row, coalesce(a.monthly, 0) as monthly
    from totals t
    left join public.employee_compensation c on c.employee_id = t.employee_id
    left join hours h on h.employee_id = t.employee_id
    left join allow a on a.employee_id = t.employee_id
  ),
  final as (
    select p.*,
      case when p.pay_type = 'hourly' and p.reg_h is not null
        then round(p.reg_h * p.pay_rate + p.ot_h * p.ot_rate + p.dt_h * p.dt_rate + p.verified_shifts * p.per_row, 2)
        else p.v1_cost end as attendance_cost
    from priced p
  ),
  upserted as (
    insert into public.payroll_records as pr (
      tenant_id, payroll_run_id, employee_id, gross_pay, deductions, net_pay,
      attendance_cost, allowance_amount, verified_shifts, unverified_shifts, calculation_version, generated_at,
      regular_hours, overtime_hours, double_time_hours, overtime_pay, double_time_pay
    )
    select
      v_run.tenant_id, v_run.id, f.employee_id,
      f.attendance_cost + case when f.verified_shifts > 0 then f.monthly else 0 end,
      0,
      f.attendance_cost + case when f.verified_shifts > 0 then f.monthly else 0 end,
      f.attendance_cost, case when f.verified_shifts > 0 then f.monthly else 0 end,
      f.verified_shifts, f.unverified_shifts, 'attendance-v2-us', now(),
      f.reg_h, f.ot_h, f.dt_h,
      case when f.reg_h is not null then round(f.ot_h * f.ot_rate, 2) end,
      case when f.reg_h is not null then round(f.dt_h * f.dt_rate, 2) end
    from final f
    on conflict (payroll_run_id, employee_id) do update set
      gross_pay = excluded.gross_pay,
      net_pay = excluded.gross_pay - pr.deductions,
      attendance_cost = excluded.attendance_cost,
      allowance_amount = excluded.allowance_amount,
      verified_shifts = excluded.verified_shifts,
      unverified_shifts = excluded.unverified_shifts,
      calculation_version = excluded.calculation_version,
      generated_at = excluded.generated_at,
      regular_hours = excluded.regular_hours,
      overtime_hours = excluded.overtime_hours,
      double_time_hours = excluded.double_time_hours,
      overtime_pay = excluded.overtime_pay,
      double_time_pay = excluded.double_time_pay
    returning 1
  )
  select count(*) into v_count from upserted;
  return v_count;
end;
$$;

revoke all on function public.generate_payroll_from_attendance(uuid) from public, anon;
grant execute on function public.generate_payroll_from_attendance(uuid) to authenticated;
