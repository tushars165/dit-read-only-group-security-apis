-- Automated invoicing (USD, in-app).
--
-- * A billing contract ties a client to a billing model and a price list:
--     hourly  guard hours at a rate per hour (per site, or for all the client's sites)
--     fixed   a fixed fee per invoice (e.g. a monthly retainer)
--     mixed   both
--   plus a cycle (weekly / monthly), payment terms and a tax rate.
-- * Invoices are generated from recorded attendance hours and fixed fees, either on
--   demand (invoicing_generate) or by a daily scheduled job (invoicing_run_scheduled) for
--   contracts with auto-generation on. Generated invoices are always DRAFTS for review.
-- * Lifecycle: draft -> approved (gets its sequential number, locks the content) -> sent
--   -> partially_paid / paid; void for mistakes while nothing has been paid.
--   "Overdue" is not stored: it is a sent / partially paid invoice past its due date.
-- * Status, numbers, totals and paid amounts only change through the functions / triggers
--   below, never from the browser. Approved invoices can't be edited.
--
-- Permissions:
--   invoicing.view     see contracts, invoices and payments
--   invoicing.manage   edit contracts, build drafts, generate, record payments
--   invoicing.approve  approve, send and void invoices

insert into public.permissions (key, module, description, risk) values
  ('invoicing.view', 'invoicing', 'See billing contracts, invoices and payments', 'medium'),
  ('invoicing.manage', 'invoicing', 'Edit billing contracts and draft invoices, generate invoices, record payments', 'high'),
  ('invoicing.approve', 'invoicing', 'Approve, send and void invoices', 'high')
on conflict (key) do update set module = excluded.module, description = excluded.description, risk = excluded.risk;

insert into public.role_permissions (role_id, permission)
select r.id, g.permission
from (values
  ('finance_manager', 'invoicing.*'),
  ('operations_manager', 'invoicing.view')
) as g (role_key, permission)
join public.roles r on r.key = g.role_key and r.tenant_id is null
on conflict do nothing;

-- ---------------------------------------------------------------------------
-- Tables
-- ---------------------------------------------------------------------------

create table if not exists public.billing_contracts (
  id uuid primary key default gen_random_uuid(),
  tenant_id uuid not null default public.current_tenant_id() references public.tenants (id),
  client_id uuid not null,
  name text not null check (length(btrim(name)) > 0),
  contract_no text,
  status text not null default 'active' check (status in ('draft', 'active', 'ended')),
  billing_model text not null default 'hourly' check (billing_model in ('hourly', 'fixed', 'mixed')),
  billing_cycle text not null default 'monthly' check (billing_cycle in ('weekly', 'monthly')),
  payment_terms_days integer not null default 30 check (payment_terms_days between 0 and 365),
  tax_rate numeric(5, 2) not null default 0 check (tax_rate between 0 and 100),
  start_date date not null default current_date,
  end_date date,
  auto_generate boolean not null default false,
  notes text,
  created_by uuid default auth.uid(),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  unique (id, tenant_id),
  foreign key (client_id, tenant_id) references public.clients (id, tenant_id),
  check (end_date is null or end_date >= start_date)
);
create index if not exists billing_contracts_client_idx on public.billing_contracts (tenant_id, client_id);

create table if not exists public.billing_rates (
  id uuid primary key default gen_random_uuid(),
  tenant_id uuid not null default public.current_tenant_id() references public.tenants (id),
  contract_id uuid not null,
  site_id uuid,
  rate_type text not null check (rate_type in ('hourly', 'fixed')),
  description text not null check (length(btrim(description)) > 0),
  unit_price numeric(12, 2) not null check (unit_price >= 0),
  active boolean not null default true,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  unique (id, tenant_id),
  foreign key (contract_id, tenant_id) references public.billing_contracts (id, tenant_id) on delete cascade,
  foreign key (site_id, tenant_id) references public.sites (id, tenant_id)
);
create index if not exists billing_rates_contract_idx on public.billing_rates (contract_id);

create table if not exists public.invoices (
  id uuid primary key default gen_random_uuid(),
  tenant_id uuid not null default public.current_tenant_id() references public.tenants (id),
  invoice_number text,
  client_id uuid not null,
  contract_id uuid,
  status text not null default 'draft' check (status in ('draft', 'approved', 'sent', 'partially_paid', 'paid', 'void')),
  period_start date,
  period_end date,
  issue_date date,
  due_date date,
  currency text not null default 'USD' check (currency = 'USD'),
  subtotal numeric(12, 2) not null default 0,
  tax_rate numeric(5, 2) not null default 0 check (tax_rate between 0 and 100),
  tax_amount numeric(12, 2) not null default 0,
  total numeric(12, 2) not null default 0,
  amount_paid numeric(12, 2) not null default 0,
  generated_automatically boolean not null default false,
  notes text,
  approved_at timestamptz,
  approved_by uuid references auth.users (id) on delete set null,
  sent_at timestamptz,
  voided_at timestamptz,
  void_reason text,
  created_by uuid default auth.uid(),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  unique (id, tenant_id),
  foreign key (client_id, tenant_id) references public.clients (id, tenant_id),
  foreign key (contract_id, tenant_id) references public.billing_contracts (id, tenant_id),
  check (period_end is null or period_start is null or period_end >= period_start),
  check (due_date is null or issue_date is null or due_date >= issue_date)
);
create unique index if not exists invoices_number_uidx on public.invoices (tenant_id, invoice_number) where invoice_number is not null;
create index if not exists invoices_client_idx on public.invoices (tenant_id, client_id);
create index if not exists invoices_status_idx on public.invoices (tenant_id, status);
create index if not exists invoices_contract_period_idx on public.invoices (contract_id, period_start, period_end);

create table if not exists public.invoice_lines (
  id uuid primary key default gen_random_uuid(),
  tenant_id uuid not null default public.current_tenant_id() references public.tenants (id),
  invoice_id uuid not null,
  site_id uuid,
  description text not null check (length(btrim(description)) > 0),
  quantity numeric(12, 2) not null default 1 check (quantity >= 0),
  unit_price numeric(12, 2) not null default 0 check (unit_price >= 0),
  amount numeric(12, 2) not null default 0,
  position integer not null default 0,
  created_at timestamptz not null default now(),
  foreign key (invoice_id, tenant_id) references public.invoices (id, tenant_id) on delete cascade,
  foreign key (site_id, tenant_id) references public.sites (id, tenant_id)
);
create index if not exists invoice_lines_invoice_idx on public.invoice_lines (invoice_id, position);

create table if not exists public.invoice_payments (
  id uuid primary key default gen_random_uuid(),
  tenant_id uuid not null default public.current_tenant_id() references public.tenants (id),
  invoice_id uuid not null,
  amount numeric(12, 2) not null check (amount > 0),
  paid_on date not null default current_date,
  method text not null default 'bank_transfer' check (method in ('bank_transfer', 'card', 'cash', 'cheque', 'other')),
  reference text,
  notes text,
  created_by uuid default auth.uid(),
  created_at timestamptz not null default now(),
  foreign key (invoice_id, tenant_id) references public.invoices (id, tenant_id)
);
create index if not exists invoice_payments_invoice_idx on public.invoice_payments (invoice_id);

create table if not exists public.invoice_counters (
  tenant_id uuid not null references public.tenants (id),
  year integer not null,
  last_number integer not null default 0,
  primary key (tenant_id, year)
);

-- ---------------------------------------------------------------------------
-- Access
-- ---------------------------------------------------------------------------

create or replace function public.invoicing_can_view()
returns boolean language sql stable security definer set search_path = public as $$
  select public.has_permission('invoicing.view') or public.has_permission('invoicing.manage')
    or public.has_permission('invoicing.approve')
$$;
create or replace function public.invoicing_can_manage()
returns boolean language sql stable security definer set search_path = public as $$
  select public.has_permission('invoicing.manage')
$$;
revoke all on function public.invoicing_can_view(), public.invoicing_can_manage() from public, anon;
grant execute on function public.invoicing_can_view(), public.invoicing_can_manage() to authenticated;

alter table public.billing_contracts enable row level security;
alter table public.billing_rates enable row level security;
alter table public.invoices enable row level security;
alter table public.invoice_lines enable row level security;
alter table public.invoice_payments enable row level security;
alter table public.invoice_counters enable row level security;

revoke all on public.invoice_counters from anon, authenticated;
revoke insert, update, delete on public.invoice_payments from anon, authenticated;
revoke delete on public.invoices from anon, authenticated;

do $$
declare t text;
begin
  foreach t in array array['billing_contracts', 'billing_rates', 'invoices', 'invoice_lines', 'invoice_payments'] loop
    execute format('drop policy if exists %I on public.%I', t || '_select', t);
    execute format('create policy %I on public.%I for select to authenticated using (tenant_id = public.current_tenant_id() and public.invoicing_can_view())', t || '_select', t);
  end loop;

  foreach t in array array['billing_contracts', 'billing_rates'] loop
    execute format('drop policy if exists %I on public.%I', t || '_insert', t);
    execute format('create policy %I on public.%I for insert to authenticated with check (tenant_id = public.current_tenant_id() and public.invoicing_can_manage())', t || '_insert', t);
    execute format('drop policy if exists %I on public.%I', t || '_update', t);
    execute format('create policy %I on public.%I for update to authenticated using (tenant_id = public.current_tenant_id() and public.invoicing_can_manage()) with check (tenant_id = public.current_tenant_id())', t || '_update', t);
    execute format('drop policy if exists %I on public.%I', t || '_delete', t);
    execute format('create policy %I on public.%I for delete to authenticated using (tenant_id = public.current_tenant_id() and public.invoicing_can_manage())', t || '_delete', t);
    execute format('drop trigger if exists %I on public.%I', t || '_updated_at', t);
    execute format('create trigger %I before update on public.%I for each row execute function public.set_updated_at()', t || '_updated_at', t);
  end loop;
end $$;

-- Drafts only: invoices and their lines can be created and edited directly while draft.
drop policy if exists invoices_insert on public.invoices;
create policy invoices_insert on public.invoices for insert to authenticated
  with check (tenant_id = public.current_tenant_id() and public.invoicing_can_manage());
drop policy if exists invoices_update on public.invoices;
create policy invoices_update on public.invoices for update to authenticated
  using (tenant_id = public.current_tenant_id() and public.invoicing_can_manage() and status = 'draft')
  with check (tenant_id = public.current_tenant_id());

drop policy if exists invoice_lines_insert on public.invoice_lines;
create policy invoice_lines_insert on public.invoice_lines for insert to authenticated
  with check (tenant_id = public.current_tenant_id() and public.invoicing_can_manage());
drop policy if exists invoice_lines_update on public.invoice_lines;
create policy invoice_lines_update on public.invoice_lines for update to authenticated
  using (tenant_id = public.current_tenant_id() and public.invoicing_can_manage())
  with check (tenant_id = public.current_tenant_id());
drop policy if exists invoice_lines_delete on public.invoice_lines;
create policy invoice_lines_delete on public.invoice_lines for delete to authenticated
  using (tenant_id = public.current_tenant_id() and public.invoicing_can_manage());

drop trigger if exists invoices_updated_at on public.invoices;
create trigger invoices_updated_at before update on public.invoices for each row execute function public.set_updated_at();

-- ---------------------------------------------------------------------------
-- Integrity triggers
-- ---------------------------------------------------------------------------

-- A fixed-fee contract can't hold hourly rates (and vice versa); mixed holds both.
create or replace function public.billing_rates_guard()
returns trigger language plpgsql security definer set search_path = public as $$
declare v_model text;
begin
  select billing_model into v_model from public.billing_contracts where id = new.contract_id and tenant_id = new.tenant_id;
  if v_model = 'hourly' and new.rate_type <> 'hourly' then
    raise exception 'An hourly contract can only have hourly rates' using errcode = '23514';
  elsif v_model = 'fixed' and new.rate_type <> 'fixed' then
    raise exception 'A fixed-fee contract can only have fixed fees' using errcode = '23514';
  end if;
  return new;
end;
$$;
drop trigger if exists billing_rates_guard on public.billing_rates;
create trigger billing_rates_guard before insert or update on public.billing_rates
  for each row execute function public.billing_rates_guard();

-- Server-owned invoice columns. Functions below set invoicing.internal for their own writes.
create or replace function public.invoices_guard()
returns trigger language plpgsql security definer set search_path = public as $$
declare v_internal boolean := coalesce(current_setting('invoicing.internal', true), '') = 'on';
begin
  if tg_op = 'INSERT' then
    if not v_internal then
      new.status := 'draft';
      new.invoice_number := null;
      new.subtotal := 0;
      new.amount_paid := 0;
      new.approved_at := null; new.approved_by := null; new.sent_at := null; new.voided_at := null; new.void_reason := null;
      new.generated_automatically := false;
    end if;
  elsif not v_internal then
    if old.status <> 'draft' then
      raise exception 'Only draft invoices can be edited' using errcode = '42501';
    end if;
    new.status := old.status;
    new.invoice_number := old.invoice_number;
    new.subtotal := old.subtotal;
    new.amount_paid := old.amount_paid;
    new.approved_at := old.approved_at; new.approved_by := old.approved_by; new.sent_at := old.sent_at;
    new.voided_at := old.voided_at; new.void_reason := old.void_reason;
    new.generated_automatically := old.generated_automatically;
    new.tenant_id := old.tenant_id;
    new.client_id := old.client_id;
  end if;
  new.currency := 'USD';
  new.tax_amount := round(new.subtotal * new.tax_rate / 100, 2);
  new.total := new.subtotal + new.tax_amount;
  return new;
end;
$$;
drop trigger if exists invoices_guard on public.invoices;
create trigger invoices_guard before insert or update on public.invoices
  for each row execute function public.invoices_guard();

-- Lines: only on drafts; amount is computed; the invoice subtotal follows.
create or replace function public.invoice_lines_guard()
returns trigger language plpgsql security definer set search_path = public as $$
declare v_status text; v_invoice uuid := coalesce(new.invoice_id, old.invoice_id);
begin
  select status into v_status from public.invoices where id = v_invoice;
  if v_status is distinct from 'draft' then
    raise exception 'Only draft invoices can be edited' using errcode = '42501';
  end if;
  if tg_op = 'DELETE' then return old; end if;
  new.amount := round(new.quantity * new.unit_price, 2);
  if tg_op = 'UPDATE' then new.invoice_id := old.invoice_id; new.tenant_id := old.tenant_id; end if;
  return new;
end;
$$;
drop trigger if exists invoice_lines_guard on public.invoice_lines;
create trigger invoice_lines_guard before insert or update or delete on public.invoice_lines
  for each row execute function public.invoice_lines_guard();

create or replace function public.invoice_lines_totals()
returns trigger language plpgsql security definer set search_path = public as $$
declare v_invoice uuid := coalesce(new.invoice_id, old.invoice_id);
begin
  perform set_config('invoicing.internal', 'on', true);
  update public.invoices i
     set subtotal = coalesce((select sum(amount) from public.invoice_lines where invoice_id = v_invoice), 0)
   where i.id = v_invoice;
  perform set_config('invoicing.internal', '', true);
  return null;
end;
$$;
drop trigger if exists invoice_lines_totals on public.invoice_lines;
create trigger invoice_lines_totals after insert or update or delete on public.invoice_lines
  for each row execute function public.invoice_lines_totals();

-- ---------------------------------------------------------------------------
-- Generation
-- ---------------------------------------------------------------------------

-- Builds a draft invoice for one contract and period. No permission check: callers are the
-- public wrapper below and the scheduled job; execution is not granted to API roles.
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
  v_hours numeric;
  v_lines integer := 0;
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
      select coalesce(round(sum(extract(epoch from (a.check_out - a.check_in)) / 3600)::numeric, 2), 0) into v_hours
      from public.attendance a
      where a.tenant_id = c.tenant_id
        and a.work_date between p_from and p_to
        and a.check_in is not null and a.check_out is not null
        and a.status in ('present', 'late', 'half_day')
        and (
          (r.site_id is not null and a.site_id = r.site_id)
          or (r.site_id is null and a.site_id in (select id from public.sites where client_id = c.client_id and tenant_id = c.tenant_id))
        );
      if v_hours > 0 then
        insert into public.invoice_lines (tenant_id, invoice_id, site_id, description, quantity, unit_price, position)
        values (c.tenant_id, v_invoice, r.site_id, r.description || ' (guard hours)', v_hours, r.unit_price, v_lines);
        v_lines := v_lines + 1;
      end if;
    else
      insert into public.invoice_lines (tenant_id, invoice_id, site_id, description, quantity, unit_price, position)
      values (c.tenant_id, v_invoice, r.site_id, r.description, 1, r.unit_price, v_lines);
      v_lines := v_lines + 1;
    end if;
  end loop;

  if v_lines = 0 then
    perform set_config('invoicing.internal', '', true);
    raise exception 'Nothing to bill for that period (no recorded guard hours or fixed fees)' using errcode = '23514';
  end if;
  perform set_config('invoicing.internal', '', true);
  return v_invoice;
end;
$$;
revoke all on function public.invoicing_generate_core(uuid, date, date, boolean) from public, anon, authenticated;

create or replace function public.invoicing_generate(p_contract uuid, p_from date, p_to date)
returns uuid
language plpgsql
security definer
set search_path = public
as $$
begin
  if not public.invoicing_can_manage() then
    raise exception 'You do not have permission to generate invoices' using errcode = '42501';
  end if;
  if not exists (select 1 from public.billing_contracts where id = p_contract and tenant_id = public.current_tenant_id()) then
    raise exception 'Contract not found' using errcode = 'P0002';
  end if;
  return public.invoicing_generate_core(p_contract, p_from, p_to, false);
end;
$$;
revoke all on function public.invoicing_generate(uuid, date, date) from public, anon;
grant execute on function public.invoicing_generate(uuid, date, date) to authenticated;

-- Daily job: for auto-generating active contracts, bill the last finished cycle
-- (previous calendar month, or previous Monday-Sunday week) as a draft.
create or replace function public.invoicing_run_scheduled(p_today date default current_date)
returns integer
language plpgsql
security definer
set search_path = public
as $$
declare
  c record;
  v_from date;
  v_to date;
  v_made integer := 0;
begin
  for c in select * from public.billing_contracts where status = 'active' and auto_generate loop
    if c.billing_cycle = 'monthly' then
      v_from := (date_trunc('month', p_today) - interval '1 month')::date;
      v_to := (date_trunc('month', p_today) - interval '1 day')::date;
    else
      v_from := (date_trunc('week', p_today) - interval '7 days')::date;
      v_to := v_from + 6;
    end if;
    if c.start_date > v_to or (c.end_date is not null and c.end_date < v_from) then continue; end if;
    begin
      perform public.invoicing_generate_core(c.id, v_from, v_to, true);
      v_made := v_made + 1;
    exception when others then
      -- already invoiced, or nothing to bill: skip quietly, try again tomorrow
      null;
    end;
  end loop;
  return v_made;
end;
$$;
revoke all on function public.invoicing_run_scheduled(date) from public, anon, authenticated;

-- ---------------------------------------------------------------------------
-- Lifecycle
-- ---------------------------------------------------------------------------

create or replace function public.invoicing_set_status(p_invoice uuid, p_status text, p_reason text default null)
returns public.invoices
language plpgsql
security definer
set search_path = public
as $$
declare
  i public.invoices%rowtype;
  v_year integer;
  v_next integer;
begin
  if not public.has_permission('invoicing.approve') then
    raise exception 'You do not have permission to approve, send or void invoices' using errcode = '42501';
  end if;
  select * into i from public.invoices where id = p_invoice and tenant_id = public.current_tenant_id() for update;
  if not found then raise exception 'Invoice not found' using errcode = 'P0002'; end if;

  perform set_config('invoicing.internal', 'on', true);

  if p_status = 'approved' then
    if i.status <> 'draft' then raise exception 'Only a draft invoice can be approved' using errcode = '23514'; end if;
    if not exists (select 1 from public.invoice_lines where invoice_id = i.id) then
      raise exception 'Add at least one line before approving' using errcode = '23514';
    end if;
    v_year := extract(year from coalesce(i.issue_date, current_date));
    insert into public.invoice_counters (tenant_id, year, last_number) values (i.tenant_id, v_year, 1)
    on conflict (tenant_id, year) do update set last_number = public.invoice_counters.last_number + 1
    returning last_number into v_next;
    update public.invoices set
      status = 'approved',
      invoice_number = 'INV-' || v_year || '-' || lpad(v_next::text, 4, '0'),
      issue_date = coalesce(issue_date, current_date),
      due_date = coalesce(due_date, coalesce(issue_date, current_date) + coalesce(
        (select payment_terms_days from public.billing_contracts where id = i.contract_id), 30)),
      approved_at = now(), approved_by = auth.uid()
    where id = i.id returning * into i;

  elsif p_status = 'sent' then
    if i.status <> 'approved' then raise exception 'Only an approved invoice can be marked as sent' using errcode = '23514'; end if;
    update public.invoices set status = 'sent', sent_at = now() where id = i.id returning * into i;

  elsif p_status = 'void' then
    if i.status in ('void', 'paid', 'partially_paid') or i.amount_paid > 0 then
      raise exception 'An invoice with payments, or one already void, can''t be voided' using errcode = '23514';
    end if;
    if i.status = 'draft' then raise exception 'Delete a draft instead of voiding it' using errcode = '23514'; end if;
    update public.invoices set status = 'void', voided_at = now(), void_reason = nullif(btrim(p_reason), '')
    where id = i.id returning * into i;
  else
    perform set_config('invoicing.internal', '', true);
    raise exception 'Unknown status' using errcode = '22023';
  end if;

  perform set_config('invoicing.internal', '', true);
  return i;
end;
$$;
revoke all on function public.invoicing_set_status(uuid, text, text) from public, anon;
grant execute on function public.invoicing_set_status(uuid, text, text) to authenticated;

create or replace function public.invoicing_delete_draft(p_invoice uuid)
returns void
language plpgsql
security definer
set search_path = public
as $$
begin
  if not public.invoicing_can_manage() then
    raise exception 'You do not have permission to delete invoices' using errcode = '42501';
  end if;
  if not exists (select 1 from public.invoices where id = p_invoice and tenant_id = public.current_tenant_id() and status = 'draft') then
    raise exception 'Only a draft invoice can be deleted' using errcode = '23514';
  end if;
  perform set_config('invoicing.internal', 'on', true);
  delete from public.invoice_lines where invoice_id = p_invoice;
  delete from public.invoices where id = p_invoice;
  perform set_config('invoicing.internal', '', true);
end;
$$;
revoke all on function public.invoicing_delete_draft(uuid) from public, anon;
grant execute on function public.invoicing_delete_draft(uuid) to authenticated;

create or replace function public.invoicing_record_payment(
  p_invoice uuid, p_amount numeric, p_paid_on date default current_date,
  p_method text default 'bank_transfer', p_reference text default null, p_notes text default null)
returns public.invoices
language plpgsql
security definer
set search_path = public
as $$
declare i public.invoices%rowtype;
begin
  if not public.invoicing_can_manage() then
    raise exception 'You do not have permission to record payments' using errcode = '42501';
  end if;
  select * into i from public.invoices where id = p_invoice and tenant_id = public.current_tenant_id() for update;
  if not found then raise exception 'Invoice not found' using errcode = 'P0002'; end if;
  if i.status not in ('approved', 'sent', 'partially_paid') then
    raise exception 'Payments can only be recorded on an approved or sent invoice' using errcode = '23514';
  end if;
  if p_amount is null or p_amount <= 0 then raise exception 'Enter an amount above zero' using errcode = '23514'; end if;
  if p_amount > i.total - i.amount_paid then
    raise exception 'The payment is more than the balance due (%)', (i.total - i.amount_paid) using errcode = '23514';
  end if;

  insert into public.invoice_payments (tenant_id, invoice_id, amount, paid_on, method, reference, notes)
  values (i.tenant_id, i.id, round(p_amount, 2), coalesce(p_paid_on, current_date), coalesce(p_method, 'bank_transfer'),
          nullif(btrim(p_reference), ''), nullif(btrim(p_notes), ''));

  perform set_config('invoicing.internal', 'on', true);
  update public.invoices set
    amount_paid = amount_paid + round(p_amount, 2),
    status = case when amount_paid + round(p_amount, 2) >= total then 'paid' else 'partially_paid' end
  where id = i.id returning * into i;
  perform set_config('invoicing.internal', '', true);
  return i;
end;
$$;
revoke all on function public.invoicing_record_payment(uuid, numeric, date, text, text, text) from public, anon;
grant execute on function public.invoicing_record_payment(uuid, numeric, date, text, text, text) to authenticated;

-- Headline figures for the invoicing dashboard, computed under the caller's RLS.
create or replace function public.invoicing_summary()
returns jsonb
language sql
stable
set search_path = public
as $$
  select jsonb_build_object(
    'outstanding', coalesce(sum(total - amount_paid) filter (where status in ('approved', 'sent', 'partially_paid')), 0),
    'overdue', coalesce(sum(total - amount_paid) filter (where status in ('sent', 'partially_paid') and due_date < current_date), 0),
    'overdue_count', count(*) filter (where status in ('sent', 'partially_paid') and due_date < current_date),
    'drafts', count(*) filter (where status = 'draft'),
    'to_send', count(*) filter (where status = 'approved'),
    'billed_this_month', coalesce(sum(total) filter (where status <> 'void' and status <> 'draft'
      and date_trunc('month', issue_date) = date_trunc('month', current_date)), 0),
    'collected_this_month', (select coalesce(sum(amount), 0) from public.invoice_payments
      where date_trunc('month', paid_on) = date_trunc('month', current_date))
  )
  from public.invoices
$$;
revoke all on function public.invoicing_summary() from public, anon;
grant execute on function public.invoicing_summary() to authenticated;

do $$
begin
  create extension if not exists pg_cron;
  perform cron.unschedule(jobid) from cron.job where jobname = 'invoicing-generate-drafts';
  perform cron.schedule('invoicing-generate-drafts', '0 2 * * *', 'select public.invoicing_run_scheduled()');
exception when others then
  raise notice 'pg_cron not scheduled: %', sqlerrm;
end $$;
