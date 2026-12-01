-- Invoicing, phases 2-5 (builds on 20261107000100_automated_invoicing.sql).
--
--   * Overtime: an hourly rate can bill hours past a daily threshold at a multiple of the rate.
--   * More billables: per-incident and per-completed-work-order rates, plus manual "extra
--     charges" (billable_items) that are swept into the next invoice for that client.
--   * SLA credits: a contract can credit a fixed amount for each breached work order.
--     Credit lines have a negative unit price.
--   * Reminders: a daily job notifies invoicing staff (in-app) about invoices due soon and overdue.
--   * Reports: aging by client, and margin by site (billed vs labour cost).
--   * Settings: payment instructions printed on every invoice.
--   * Client portal: client users can be given read-only access to their own invoices.
--
-- Online card payments need a payment-provider account and keys, so they are not part of this
-- migration; invoices carry bank / payment instructions instead.

-- ---------------------------------------------------------------------------
-- 1. Columns and constraints
-- ---------------------------------------------------------------------------

alter table public.invoice_lines drop constraint if exists invoice_lines_unit_price_check;
alter table public.invoice_lines
  add column if not exists line_type text not null default 'service'
    check (line_type in ('service', 'overtime', 'incident', 'work_order', 'extra', 'sla_credit'));

-- Credits can make a draft total negative; an invoice can't be approved that way.
alter table public.invoices drop constraint if exists invoices_approved_total_check;
alter table public.invoices add constraint invoices_approved_total_check check (status = 'draft' or total >= 0);

alter table public.invoices
  add column if not exists due_soon_notified_at timestamptz,
  add column if not exists overdue_notified_at timestamptz;

alter table public.billing_contracts
  add column if not exists sla_credit_per_breach numeric(12, 2) not null default 0 check (sla_credit_per_breach >= 0);

alter table public.billing_rates drop constraint if exists billing_rates_rate_type_check;
alter table public.billing_rates add constraint billing_rates_rate_type_check
  check (rate_type in ('hourly', 'fixed', 'per_incident', 'per_work_order'));
alter table public.billing_rates
  add column if not exists overtime_after_hours numeric(4, 2) check (overtime_after_hours is null or (overtime_after_hours > 0 and overtime_after_hours <= 24)),
  add column if not exists overtime_multiplier numeric(4, 2) not null default 1.5 check (overtime_multiplier >= 1 and overtime_multiplier <= 10);

-- Hourly contracts can't hold fixed fees and fixed contracts can't hold hourly rates;
-- incident / work-order charges are allowed on any contract.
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
    new.overtime_after_hours := null;
  end if;
  return new;
end;
$$;

-- Notifications can come from invoicing.
alter table public.notifications drop constraint if exists notifications_source_check;
alter table public.notifications add constraint notifications_source_check
  check (source in ('security', 'fleet', 'facility', 'learning', 'assessments', 'invoicing'));

-- ---------------------------------------------------------------------------
-- 2. Extra charges, settings, portal access
-- ---------------------------------------------------------------------------

create table if not exists public.billable_items (
  id uuid primary key default gen_random_uuid(),
  tenant_id uuid not null default public.current_tenant_id() references public.tenants (id),
  client_id uuid not null,
  site_id uuid,
  description text not null check (length(btrim(description)) > 0),
  service_date date not null default current_date,
  quantity numeric(12, 2) not null default 1 check (quantity > 0),
  unit_price numeric(12, 2) not null check (unit_price >= 0),
  -- Set when an invoice picks the item up; freed again if that draft is deleted.
  invoice_line_id uuid references public.invoice_lines (id) on delete set null,
  created_by uuid default auth.uid(),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  foreign key (client_id, tenant_id) references public.clients (id, tenant_id),
  foreign key (site_id, tenant_id) references public.sites (id, tenant_id)
);
create index if not exists billable_items_client_idx on public.billable_items (tenant_id, client_id, service_date);

create table if not exists public.invoicing_settings (
  tenant_id uuid primary key default public.current_tenant_id() references public.tenants (id),
  payment_instructions text,
  footer_note text,
  updated_at timestamptz not null default now()
);

create table if not exists public.client_portal_users (
  id uuid primary key default gen_random_uuid(),
  tenant_id uuid not null default public.current_tenant_id() references public.tenants (id),
  client_id uuid not null,
  user_id uuid not null references auth.users (id) on delete cascade,
  email text,
  created_at timestamptz not null default now(),
  unique (client_id, user_id),
  foreign key (client_id, tenant_id) references public.clients (id, tenant_id)
);

alter table public.billable_items enable row level security;
alter table public.invoicing_settings enable row level security;
alter table public.client_portal_users enable row level security;
revoke insert, update, delete on public.client_portal_users from anon, authenticated;

drop policy if exists billable_items_select on public.billable_items;
create policy billable_items_select on public.billable_items for select to authenticated
  using (tenant_id = public.current_tenant_id() and public.invoicing_can_view());
drop policy if exists billable_items_insert on public.billable_items;
create policy billable_items_insert on public.billable_items for insert to authenticated
  with check (tenant_id = public.current_tenant_id() and public.invoicing_can_manage() and invoice_line_id is null);
drop policy if exists billable_items_update on public.billable_items;
create policy billable_items_update on public.billable_items for update to authenticated
  using (tenant_id = public.current_tenant_id() and public.invoicing_can_manage() and invoice_line_id is null)
  with check (tenant_id = public.current_tenant_id() and invoice_line_id is null);
drop policy if exists billable_items_delete on public.billable_items;
create policy billable_items_delete on public.billable_items for delete to authenticated
  using (tenant_id = public.current_tenant_id() and public.invoicing_can_manage() and invoice_line_id is null);
drop trigger if exists billable_items_updated_at on public.billable_items;
create trigger billable_items_updated_at before update on public.billable_items for each row execute function public.set_updated_at();

drop policy if exists invoicing_settings_select on public.invoicing_settings;
create policy invoicing_settings_select on public.invoicing_settings for select to authenticated
  using (tenant_id = public.current_tenant_id() and public.invoicing_can_view());
drop policy if exists invoicing_settings_insert on public.invoicing_settings;
create policy invoicing_settings_insert on public.invoicing_settings for insert to authenticated
  with check (tenant_id = public.current_tenant_id() and public.invoicing_can_manage());
drop policy if exists invoicing_settings_update on public.invoicing_settings;
create policy invoicing_settings_update on public.invoicing_settings for update to authenticated
  using (tenant_id = public.current_tenant_id() and public.invoicing_can_manage())
  with check (tenant_id = public.current_tenant_id());
drop trigger if exists invoicing_settings_updated_at on public.invoicing_settings;
create trigger invoicing_settings_updated_at before update on public.invoicing_settings for each row execute function public.set_updated_at();

drop policy if exists client_portal_users_select on public.client_portal_users;
create policy client_portal_users_select on public.client_portal_users for select to authenticated
  using (tenant_id = public.current_tenant_id() and public.invoicing_can_view());

-- ---------------------------------------------------------------------------
-- 3. Generation with overtime, incidents, work orders, extras and SLA credits
-- ---------------------------------------------------------------------------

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
  insert into public.invoices (tenant_id, client_id, contract_id, status, period_start, period_end, tax_rate, generated_automatically, created_by)
  values (c.tenant_id, c.client_id, c.id, 'draft', p_from, p_to, c.tax_rate, p_auto, auth.uid())
  returning id into v_invoice;

  for r in select * from public.billing_rates where contract_id = c.id and active order by created_at loop
    if r.rate_type = 'hourly' then
      select coalesce(round(sum(least(h, coalesce(r.overtime_after_hours, 1000)))::numeric, 2), 0),
             coalesce(round(sum(greatest(h - coalesce(r.overtime_after_hours, 1000), 0))::numeric, 2), 0)
        into v_regular, v_overtime
      from (
        select extract(epoch from (a.check_out - a.check_in)) / 3600 as h
        from public.attendance a
        where a.tenant_id = c.tenant_id
          and a.work_date between p_from and p_to
          and a.check_in is not null and a.check_out is not null
          and a.status in ('present', 'late', 'half_day')
          and (
            (r.site_id is not null and a.site_id = r.site_id)
            or (r.site_id is null and a.site_id in (select id from public.sites where client_id = c.client_id and tenant_id = c.tenant_id))
          )
      ) q;
      if v_regular > 0 then
        insert into public.invoice_lines (tenant_id, invoice_id, site_id, description, quantity, unit_price, position, line_type)
        values (c.tenant_id, v_invoice, r.site_id, r.description || ' (guard hours)', v_regular, r.unit_price, v_lines, 'service');
        v_lines := v_lines + 1;
      end if;
      if v_overtime > 0 then
        insert into public.invoice_lines (tenant_id, invoice_id, site_id, description, quantity, unit_price, position, line_type)
        values (c.tenant_id, v_invoice, r.site_id,
                r.description || ' (overtime over ' || r.overtime_after_hours || ' h/day, ×' || r.overtime_multiplier || ')',
                v_overtime, round(r.unit_price * r.overtime_multiplier, 2), v_lines, 'overtime');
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

-- ---------------------------------------------------------------------------
-- 4. Reminders (in-app)
-- ---------------------------------------------------------------------------

create or replace function public.invoicing_notify_staff(p_tenant uuid, p_title text, p_body text, p_link text, p_severity text)
returns void
language sql
security definer
set search_path = public
as $$
  insert into public.notifications (tenant_id, user_id, category, alert_type, severity, title, body, link_path, source)
  select p_tenant, g.user_id, 'invoicing', 'invoice_reminder', p_severity, p_title, p_body, p_link, 'invoicing'
  from (
    select distinct ur.user_id
    from public.user_roles ur
    join public.roles r on r.key = ur.role and (r.tenant_id is null or r.tenant_id = ur.tenant_id)
    join public.role_permissions rp on rp.role_id = r.id
    where ur.tenant_id = p_tenant and not r.is_external
      and (ur.valid_from is null or ur.valid_from <= now())
      and (ur.valid_until is null or ur.valid_until > now())
      and rp.permission in ('invoicing.manage', 'invoicing.approve', 'invoicing.*', '*.manage', '*.approve', '*')
  ) g
  where coalesce((select np.in_app from public.notification_preferences np
    where np.user_id = g.user_id and np.category = 'invoicing'), true)
$$;
revoke all on function public.invoicing_notify_staff(uuid, text, text, text, text) from public, anon, authenticated;

-- Once when an invoice is due within 3 days; then again each week while it stays overdue.
create or replace function public.invoicing_run_reminders(p_today date default current_date)
returns integer
language plpgsql
security definer
set search_path = public
as $$
declare
  i record;
  v_sent integer := 0;
begin
  perform set_config('invoicing.internal', 'on', true);
  for i in
    select inv.*, c.name as client_name
    from public.invoices inv join public.clients c on c.id = inv.client_id and c.tenant_id = inv.tenant_id
    where inv.status in ('sent', 'partially_paid') and inv.due_date is not null
  loop
    if i.due_date < p_today and (i.overdue_notified_at is null or i.overdue_notified_at < now() - interval '7 days') then
      perform public.invoicing_notify_staff(i.tenant_id, 'Invoice overdue: ' || coalesce(i.invoice_number, ''),
        i.client_name || ' owes ' || to_char(i.total - i.amount_paid, 'FM999,999,990.00') || ' USD, due ' || to_char(i.due_date, 'Mon DD, YYYY') || '.',
        '/invoicing/invoices/' || i.id, 'high');
      update public.invoices set overdue_notified_at = now() where id = i.id;
      v_sent := v_sent + 1;
    elsif i.due_date >= p_today and i.due_date <= p_today + 3 and i.due_soon_notified_at is null then
      perform public.invoicing_notify_staff(i.tenant_id, 'Invoice due soon: ' || coalesce(i.invoice_number, ''),
        i.client_name || ' — ' || to_char(i.total - i.amount_paid, 'FM999,999,990.00') || ' USD due ' || to_char(i.due_date, 'Mon DD, YYYY') || '.',
        '/invoicing/invoices/' || i.id, 'medium');
      update public.invoices set due_soon_notified_at = now() where id = i.id;
      v_sent := v_sent + 1;
    end if;
  end loop;
  perform set_config('invoicing.internal', '', true);
  return v_sent;
end;
$$;
revoke all on function public.invoicing_run_reminders(date) from public, anon, authenticated;

do $$
begin
  create extension if not exists pg_cron;
  perform cron.unschedule(jobid) from cron.job where jobname = 'invoicing-reminders';
  perform cron.schedule('invoicing-reminders', '0 7 * * *', 'select public.invoicing_run_reminders()');
exception when others then
  raise notice 'pg_cron not scheduled: %', sqlerrm;
end $$;

-- ---------------------------------------------------------------------------
-- 5. Reports
-- ---------------------------------------------------------------------------

-- Open balances by client, bucketed by how late they are.
create or replace function public.invoicing_aging(p_as_of date default current_date)
returns table (client_id uuid, client_name text, not_due numeric, d1_30 numeric, d31_60 numeric, d61_90 numeric, d90_plus numeric, total numeric)
language sql
stable
set search_path = public
as $$
  select i.client_id, c.name,
    coalesce(sum(i.total - i.amount_paid) filter (where i.due_date is null or i.due_date >= p_as_of), 0),
    coalesce(sum(i.total - i.amount_paid) filter (where p_as_of - i.due_date between 1 and 30), 0),
    coalesce(sum(i.total - i.amount_paid) filter (where p_as_of - i.due_date between 31 and 60), 0),
    coalesce(sum(i.total - i.amount_paid) filter (where p_as_of - i.due_date between 61 and 90), 0),
    coalesce(sum(i.total - i.amount_paid) filter (where p_as_of - i.due_date > 90), 0),
    sum(i.total - i.amount_paid)
  from public.invoices i
  join public.clients c on c.id = i.client_id and c.tenant_id = i.tenant_id
  where i.status in ('approved', 'sent', 'partially_paid') and public.invoicing_can_view()
  group by i.client_id, c.name
  having sum(i.total - i.amount_paid) <> 0
  order by sum(i.total - i.amount_paid) desc
$$;
revoke all on function public.invoicing_aging(date) from public, anon;
grant execute on function public.invoicing_aging(date) to authenticated;

-- Billed amount vs labour cost per site. Labour cost is pay data, so this needs payroll access too.
create or replace function public.invoicing_margin(p_from date, p_to date)
returns table (site_id uuid, site_name text, billed numeric, labour_cost numeric, margin numeric, margin_pct numeric)
language plpgsql
stable
set search_path = public
as $$
begin
  if not (public.invoicing_can_view() and public.has_permission('payroll.view')) then
    raise exception 'The margin report needs both invoicing and payroll access' using errcode = '42501';
  end if;
  return query
  with billed as (
    select l.site_id, sum(l.amount) as amount
    from public.invoice_lines l
    join public.invoices i on i.id = l.invoice_id
    where i.status in ('approved', 'sent', 'partially_paid', 'paid') and i.issue_date between p_from and p_to
    group by l.site_id
  ), cost as (
    select r.site_id, sum(r.cost) as amount
    from public.attendance_register r
    where r.work_date between p_from and p_to and r.cost is not null
    group by r.site_id
  )
  select coalesce(b.site_id, k.site_id), s.name,
    coalesce(b.amount, 0), coalesce(k.amount, 0),
    coalesce(b.amount, 0) - coalesce(k.amount, 0),
    case when coalesce(b.amount, 0) > 0 then round((coalesce(b.amount, 0) - coalesce(k.amount, 0)) / b.amount * 100, 1) end
  from billed b
  full join cost k on k.site_id is not distinct from b.site_id
  left join public.sites s on s.id = coalesce(b.site_id, k.site_id)
  order by 2 nulls last;
end;
$$;
revoke all on function public.invoicing_margin(date, date) from public, anon;
grant execute on function public.invoicing_margin(date, date) to authenticated;

-- ---------------------------------------------------------------------------
-- 6. Client portal
-- ---------------------------------------------------------------------------

create or replace function public.invoicing_portal_grant(p_client uuid, p_email text)
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  v_tenant uuid := public.current_tenant_id();
  v_user uuid;
begin
  if not public.invoicing_can_manage() then
    raise exception 'You do not have permission to manage portal access' using errcode = '42501';
  end if;
  if not exists (select 1 from public.clients where id = p_client and tenant_id = v_tenant) then
    raise exception 'Client not found' using errcode = 'P0002';
  end if;
  select u.id into v_user
  from auth.users u join public.profiles p on p.id = u.id
  where lower(u.email) = lower(btrim(p_email)) and p.tenant_id = v_tenant;
  if v_user is null then
    raise exception 'No user with that email in your company. Create their login first, then grant access.' using errcode = 'P0002';
  end if;
  if exists (
    select 1 from public.user_roles ur join public.roles r on r.key = ur.role and (r.tenant_id is null or r.tenant_id = ur.tenant_id)
    where ur.user_id = v_user and ur.tenant_id = v_tenant and not r.is_external
  ) then
    raise exception 'That person is a staff member. Portal access is for client users only.' using errcode = '23514';
  end if;
  insert into public.user_roles (tenant_id, user_id, role) values (v_tenant, v_user, 'client') on conflict do nothing;
  insert into public.client_portal_users (tenant_id, client_id, user_id, email)
  values (v_tenant, p_client, v_user, lower(btrim(p_email)))
  on conflict (client_id, user_id) do nothing;
end;
$$;
revoke all on function public.invoicing_portal_grant(uuid, text) from public, anon;
grant execute on function public.invoicing_portal_grant(uuid, text) to authenticated;

create or replace function public.invoicing_portal_revoke(p_access uuid)
returns void
language plpgsql
security definer
set search_path = public
as $$
begin
  if not public.invoicing_can_manage() then
    raise exception 'You do not have permission to manage portal access' using errcode = '42501';
  end if;
  delete from public.client_portal_users where id = p_access and tenant_id = public.current_tenant_id();
end;
$$;
revoke all on function public.invoicing_portal_revoke(uuid) from public, anon;
grant execute on function public.invoicing_portal_revoke(uuid) to authenticated;

-- A client user sees only issued invoices (not drafts) for the clients they were given.
create or replace function public.invoicing_portal_list()
returns jsonb
language sql
stable
security definer
set search_path = public
as $$
  select coalesce(jsonb_agg(jsonb_build_object(
    'id', i.id, 'invoice_number', i.invoice_number, 'status', i.status, 'client_name', c.name,
    'issue_date', i.issue_date, 'due_date', i.due_date, 'total', i.total, 'amount_paid', i.amount_paid
  ) order by i.issue_date desc, i.created_at desc), '[]'::jsonb)
  from public.invoices i
  join public.clients c on c.id = i.client_id and c.tenant_id = i.tenant_id
  where i.status in ('approved', 'sent', 'partially_paid', 'paid')
    and exists (select 1 from public.client_portal_users u where u.user_id = auth.uid() and u.client_id = i.client_id)
$$;
revoke all on function public.invoicing_portal_list() from public, anon;
grant execute on function public.invoicing_portal_list() to authenticated;

create or replace function public.invoicing_portal_get(p_invoice uuid)
returns jsonb
language plpgsql
stable
security definer
set search_path = public
as $$
declare
  i public.invoices%rowtype;
  v jsonb;
begin
  select inv.* into i from public.invoices inv
  where inv.id = p_invoice and inv.status in ('approved', 'sent', 'partially_paid', 'paid')
    and exists (select 1 from public.client_portal_users u where u.user_id = auth.uid() and u.client_id = inv.client_id);
  if not found then return null; end if;
  select to_jsonb(i)
    - 'created_by' - 'approved_by' - 'tenant_id'
    || jsonb_build_object(
      'client', (select jsonb_build_object('id', c.id, 'name', c.name, 'email', c.email, 'address_line1', c.address_line1,
                   'address_line2', c.address_line2, 'city', c.city, 'state', c.state, 'postal_code', c.postal_code, 'country', c.country)
                 from public.clients c where c.id = i.client_id),
      'contract', (select jsonb_build_object('name', k.name, 'contract_no', k.contract_no) from public.billing_contracts k where k.id = i.contract_id),
      'lines', coalesce((select jsonb_agg(jsonb_build_object('id', l.id, 'description', l.description, 'quantity', l.quantity,
                   'unit_price', l.unit_price, 'amount', l.amount, 'site', case when s.id is null then null else jsonb_build_object('name', s.name) end)
                 order by l.created_at) from public.invoice_lines l left join public.sites s on s.id = l.site_id where l.invoice_id = i.id), '[]'::jsonb),
      'payments', coalesce((select jsonb_agg(jsonb_build_object('id', p.id, 'amount', p.amount, 'paid_on', p.paid_on, 'method', p.method)
                 order by p.paid_on) from public.invoice_payments p where p.invoice_id = i.id), '[]'::jsonb),
      'payment_instructions', (select st.payment_instructions from public.invoicing_settings st where st.tenant_id = i.tenant_id),
      'footer_note', (select st.footer_note from public.invoicing_settings st where st.tenant_id = i.tenant_id),
      'company_name', (select t.name from public.tenants t where t.id = i.tenant_id)
    ) into v;
  return v;
end;
$$;
revoke all on function public.invoicing_portal_get(uuid) from public, anon;
grant execute on function public.invoicing_portal_get(uuid) to authenticated;
