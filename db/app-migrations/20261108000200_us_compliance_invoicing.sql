-- Invoicing: US overtime rules and sales-tax exemption.
--
--   * Overtime: hours past a daily threshold (e.g. 8) bill at the overtime multiple (default 1.5x).
--   * Double time: hours past a second daily threshold (e.g. 12, as in California) bill at the
--     double-time multiple (default 2x).
--   * Weekly overtime: regular hours past a weekly threshold (FLSA: 40) bill as overtime. Weeks run
--     Monday to Sunday. Daily and weekly rules are combined without double counting.
--   * Sales tax: a contract can be tax exempt (non-profit, government, resale) with the exemption
--     certificate number, which is printed on the invoice. Taxability of security services differs by
--     state, so the rate stays a per-contract setting.
-- Not modelled: the California "seventh consecutive day" rule and state-specific meal / rest premiums.

alter table public.billing_rates
  add column if not exists double_time_after_hours numeric(4, 2),
  add column if not exists double_time_multiplier numeric(4, 2) not null default 2,
  add column if not exists weekly_overtime_after_hours numeric(5, 2);
alter table public.billing_rates drop constraint if exists billing_rates_double_time_check;
alter table public.billing_rates add constraint billing_rates_double_time_check
  check (double_time_after_hours is null
         or (overtime_after_hours is not null and double_time_after_hours > overtime_after_hours and double_time_after_hours <= 24));
alter table public.billing_rates drop constraint if exists billing_rates_double_time_multiplier_check;
alter table public.billing_rates add constraint billing_rates_double_time_multiplier_check
  check (double_time_multiplier >= 1 and double_time_multiplier <= 10);
alter table public.billing_rates drop constraint if exists billing_rates_weekly_overtime_check;
alter table public.billing_rates add constraint billing_rates_weekly_overtime_check
  check (weekly_overtime_after_hours is null or (weekly_overtime_after_hours > 0 and weekly_overtime_after_hours <= 168));

alter table public.invoice_lines drop constraint if exists invoice_lines_line_type_check;
alter table public.invoice_lines add constraint invoice_lines_line_type_check
  check (line_type in ('service', 'overtime', 'double_time', 'incident', 'work_order', 'extra', 'sla_credit', 'trip'));

alter table public.billing_contracts
  add column if not exists tax_exempt boolean not null default false,
  add column if not exists tax_exemption_certificate text;
alter table public.billing_contracts drop constraint if exists billing_contracts_tax_exempt_check;
alter table public.billing_contracts add constraint billing_contracts_tax_exempt_check
  check (not tax_exempt or length(btrim(coalesce(tax_exemption_certificate, ''))) > 0);

alter table public.invoices
  add column if not exists tax_exempt boolean not null default false,
  add column if not exists tax_exemption_certificate text;

-- Non-hourly rates carry no overtime settings.
create or replace function public.billing_rates_guard()
returns trigger language plpgsql security definer set search_path = public as $$
declare v_model text;
begin
  select billing_model into v_model from public.billing_contracts where id = new.contract_id and tenant_id = new.tenant_id;
  if v_model = 'hourly' and new.rate_type = 'fixed' then
    raise exception 'An hourly contract can''t have a fixed fee' using errcode = '23514';
  elsif v_model = 'fixed' and new.rate_type = 'hourly' then
    raise exception 'A fixed-fee contract can''t have an hourly rate' using errcode = '23514';
  end if;
  if new.rate_type <> 'hourly' then
    new.overtime_after_hours := null; new.double_time_after_hours := null; new.weekly_overtime_after_hours := null;
  end if;
  if new.rate_type in ('per_trip', 'per_km') then
    new.site_id := null;
  end if;
  return new;
end;
$$;

create or replace function public.invoicing_generate_core(p_contract uuid, p_from date, p_to date, p_auto boolean)
returns uuid
language plpgsql
security definer
set search_path = public
as $$
declare
  c public.billing_contracts%rowtype;
  v_invoice uuid;
  r record;
  b record;
  v_regular numeric;
  v_overtime numeric;
  v_count integer;
  v_line uuid;
  v_lines integer := 0;
  v_breaches integer;
  v_km numeric;
  v_double numeric;
begin
  select * into c from public.billing_contracts where id = p_contract;
  if not found then raise exception 'Contract not found' using errcode = 'P0002'; end if;
  if c.status <> 'active' then raise exception 'The contract is not active' using errcode = '23514'; end if;
  if p_to < p_from then raise exception 'The period end is before its start' using errcode = '23514'; end if;
  p_from := greatest(p_from, c.start_date);
  p_to := least(p_to, coalesce(c.end_date, p_to));
  if p_to < p_from then raise exception 'The period is outside the contract dates' using errcode = '23514'; end if;

  if exists (
    select 1 from public.invoices
    where contract_id = c.id and status <> 'void' and period_start <= p_to and period_end >= p_from
  ) then
    raise exception 'An invoice already covers part of that period' using errcode = '23505';
  end if;

  perform set_config('invoicing.internal', 'on', true);
  insert into public.invoices (tenant_id, client_id, contract_id, status, period_start, period_end, tax_rate, tax_exempt, tax_exemption_certificate, generated_automatically, created_by)
  values (c.tenant_id, c.client_id, c.id, 'draft', p_from, p_to, case when c.tax_exempt then 0 else c.tax_rate end, c.tax_exempt, c.tax_exemption_certificate, p_auto, auth.uid())
  returning id into v_invoice;

  for r in select * from public.billing_rates where contract_id = c.id and active order by created_at loop
    if r.rate_type = 'hourly' then
      -- Per employee and day, then per week (Monday-Sunday): hours past the daily overtime threshold are
      -- overtime, past the daily double-time threshold are double time, and regular hours beyond the
      -- weekly threshold (FLSA: 40) become overtime.
      select coalesce(round(sum(reg_d - wk_ot)::numeric, 2), 0),
             coalesce(round(sum(ot_d + wk_ot)::numeric, 2), 0),
             coalesce(round(sum(dt_d)::numeric, 2), 0)
        into v_regular, v_overtime, v_double
      from (
        select d.reg_d, d.ot_d, d.dt_d,
          case when r.weekly_overtime_after_hours is null then 0
               else greatest(0, least(d.reg_d, coalesce(sum(d.reg_d) over (
                      partition by d.employee_id, date_trunc('week', d.work_date)
                      order by d.work_date rows between unbounded preceding and 1 preceding), 0)
                    + d.reg_d - r.weekly_overtime_after_hours)) end as wk_ot
        from (
          select e.employee_id, e.work_date,
            least(e.h, coalesce(r.overtime_after_hours, 1000)) as reg_d,
            greatest(least(e.h, coalesce(r.double_time_after_hours, 1000)) - coalesce(r.overtime_after_hours, 1000), 0) as ot_d,
            greatest(e.h - coalesce(r.double_time_after_hours, 1000), 0) as dt_d
          from (
            select a.employee_id, a.work_date, sum(extract(epoch from (a.check_out - a.check_in)) / 3600) as h
            from public.attendance a
            where a.tenant_id = c.tenant_id
              and a.work_date between p_from and p_to
              and a.check_in is not null and a.check_out is not null
              and a.status in ('present', 'late', 'half_day')
              and (
                (r.site_id is not null and a.site_id = r.site_id)
                or (r.site_id is null and a.site_id in (select id from public.sites where client_id = c.client_id and tenant_id = c.tenant_id))
              )
            group by a.employee_id, a.work_date
          ) e
        ) d
      ) w;
      if v_regular > 0 then
        insert into public.invoice_lines (tenant_id, invoice_id, site_id, description, quantity, unit_price, position, line_type)
        values (c.tenant_id, v_invoice, r.site_id, r.description || ' (guard hours)', v_regular, r.unit_price, v_lines, 'service');
        v_lines := v_lines + 1;
      end if;
      if v_overtime > 0 then
        insert into public.invoice_lines (tenant_id, invoice_id, site_id, description, quantity, unit_price, position, line_type)
        values (c.tenant_id, v_invoice, r.site_id,
                r.description || ' (overtime ×' || trim_scale(r.overtime_multiplier) || ': over '
                  || array_to_string(array_remove(array[
                       case when r.overtime_after_hours is not null then trim_scale(r.overtime_after_hours) || ' h/day' end,
                       case when r.weekly_overtime_after_hours is not null then trim_scale(r.weekly_overtime_after_hours) || ' h/week' end], null), ' or ') || ')',
                v_overtime, round(r.unit_price * r.overtime_multiplier, 2), v_lines, 'overtime');
        v_lines := v_lines + 1;
      end if;
      if v_double > 0 then
        insert into public.invoice_lines (tenant_id, invoice_id, site_id, description, quantity, unit_price, position, line_type)
        values (c.tenant_id, v_invoice, r.site_id,
                r.description || ' (double time ×' || trim_scale(r.double_time_multiplier) || ': over ' || trim_scale(r.double_time_after_hours) || ' h/day)',
                v_double, round(r.unit_price * r.double_time_multiplier, 2), v_lines, 'double_time');
        v_lines := v_lines + 1;
      end if;

    elsif r.rate_type = 'fixed' then
      insert into public.invoice_lines (tenant_id, invoice_id, site_id, description, quantity, unit_price, position, line_type)
      values (c.tenant_id, v_invoice, r.site_id, r.description, 1, r.unit_price, v_lines, 'service');
      v_lines := v_lines + 1;

    elsif r.rate_type = 'per_incident' then
      select count(*) into v_count
      from public.incidents i
      where i.tenant_id = c.tenant_id and i.deleted_at is null
        and i.occurred_at::date between p_from and p_to
        and (
          (r.site_id is not null and i.site_id = r.site_id)
          or (r.site_id is null and i.site_id in (select id from public.sites where client_id = c.client_id and tenant_id = c.tenant_id))
        );
      if v_count > 0 then
        insert into public.invoice_lines (tenant_id, invoice_id, site_id, description, quantity, unit_price, position, line_type)
        values (c.tenant_id, v_invoice, r.site_id, r.description || ' (incident callouts)', v_count, r.unit_price, v_lines, 'incident');
        v_lines := v_lines + 1;
      end if;

    elsif r.rate_type = 'per_work_order' then
      select count(*) into v_count
      from public.work_orders w
      where w.tenant_id = c.tenant_id and w.deleted_at is null
        and w.status in ('completed', 'closed') and w.completed_at is not null
        and w.completed_at::date between p_from and p_to
        and (
          (r.site_id is not null and w.site_id = r.site_id)
          or (r.site_id is null and w.site_id in (select id from public.sites where client_id = c.client_id and tenant_id = c.tenant_id))
        );
      if v_count > 0 then
        insert into public.invoice_lines (tenant_id, invoice_id, site_id, description, quantity, unit_price, position, line_type)
        values (c.tenant_id, v_invoice, r.site_id, r.description || ' (completed work orders)', v_count, r.unit_price, v_lines, 'work_order');
        v_lines := v_lines + 1;
      end if;

    elsif r.rate_type in ('per_trip', 'per_km') then
      -- Completed fleet trips for this client: the trip's own client, else the client of its shift's site.
      select count(*), coalesce(round(sum(t.km)::numeric, 2), 0) into v_count, v_km
      from (
        select coalesce(t.distance_gps_km, t.end_mileage - t.start_mileage, 0) as km
        from public.trips t
        left join public.shifts sh on sh.id = t.shift_id
        left join public.sites ss on ss.id = sh.site_id
        where t.tenant_id = c.tenant_id and t.status = 'completed' and t.ended_at is not null
          and t.ended_at::date between p_from and p_to
          and coalesce(t.client_id, ss.client_id) = c.client_id
      ) t;
      if r.rate_type = 'per_trip' and v_count > 0 then
        insert into public.invoice_lines (tenant_id, invoice_id, description, quantity, unit_price, position, line_type)
        values (c.tenant_id, v_invoice, r.description || ' (completed trips)', v_count, r.unit_price, v_lines, 'trip');
        v_lines := v_lines + 1;
      elsif r.rate_type = 'per_km' and v_km > 0 then
        insert into public.invoice_lines (tenant_id, invoice_id, description, quantity, unit_price, position, line_type)
        values (c.tenant_id, v_invoice, r.description || ' (km driven, ' || v_count || ' trip(s))', v_km, r.unit_price, v_lines, 'trip');
        v_lines := v_lines + 1;
      end if;
    end if;
  end loop;

  -- Extra charges recorded for this client in the period and not yet invoiced.
  for b in
    select * from public.billable_items
    where tenant_id = c.tenant_id and client_id = c.client_id and invoice_line_id is null
      and service_date between p_from and p_to
    order by service_date, created_at
    for update
  loop
    insert into public.invoice_lines (tenant_id, invoice_id, site_id, description, quantity, unit_price, position, line_type)
    values (c.tenant_id, v_invoice, b.site_id, b.description, b.quantity, b.unit_price, v_lines, 'extra')
    returning id into v_line;
    update public.billable_items set invoice_line_id = v_line where id = b.id;
    v_lines := v_lines + 1;
  end loop;

  if v_lines = 0 then
    perform set_config('invoicing.internal', '', true);
    raise exception 'Nothing to bill for that period (no recorded guard hours, fixed fees, callouts or extra charges)' using errcode = '23514';
  end if;

  -- SLA credit: breached work orders at the client's sites in the period.
  if c.sla_credit_per_breach > 0 then
    select count(*) into v_breaches
    from public.work_orders w
    where w.tenant_id = c.tenant_id and w.deleted_at is null
      and (w.sla_response_breached or w.sla_resolution_breached)
      and w.created_at::date between p_from and p_to
      and w.site_id in (select id from public.sites where client_id = c.client_id and tenant_id = c.tenant_id);
    if v_breaches > 0 then
      insert into public.invoice_lines (tenant_id, invoice_id, description, quantity, unit_price, position, line_type)
      values (c.tenant_id, v_invoice, 'SLA credit: ' || v_breaches || ' work order(s) missed their target', v_breaches, -c.sla_credit_per_breach, v_lines, 'sla_credit');
    end if;
  end if;

  perform set_config('invoicing.internal', '', true);
  return v_invoice;
end;
$$;
revoke all on function public.invoicing_generate_core(uuid, date, date, boolean) from public, anon, authenticated;
