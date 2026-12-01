-- Phase 6b (Developer B): work orders, inspections and facility alert evaluation.
-- Depends on 20261103500100 (vendors, contracts, assets, inventory, facility_alerts).
--
-- Work order status moves only along the allowed transitions below; completing one needs the work
-- performed (and a passed inspection when required). A failed inspection item raises a corrective
-- work order automatically when the inspection is completed.

-- ------------------------------------------------------------ work_orders
create table if not exists public.work_order_counters (
  tenant_id uuid primary key references public.tenants (id),
  last_number integer not null default 0
);
alter table public.work_order_counters enable row level security;  -- internal: no policies

create or replace function public.work_orders_next_number(p_tenant uuid)
returns text
language plpgsql
security definer
set search_path = public
as $$
declare
  v_n integer;
begin
  insert into public.work_order_counters (tenant_id, last_number) values (p_tenant, 1)
    on conflict (tenant_id) do update set last_number = public.work_order_counters.last_number + 1
    returning last_number into v_n;
  return 'WO-' || lpad(v_n::text, 6, '0');
end;
$$;
revoke all on function public.work_orders_next_number(uuid) from public, anon, authenticated;

create table if not exists public.work_orders (
  id uuid primary key default gen_random_uuid(),
  tenant_id uuid not null default public.current_tenant_id() references public.tenants (id),
  number text not null default '',
  site_id uuid not null,
  asset_id uuid,
  contract_id uuid,
  title text not null check (length(btrim(title)) > 0),
  description text,
  category text not null default 'maintenance'
    check (category in ('maintenance', 'repair', 'cleaning', 'electrical', 'plumbing', 'hvac', 'security', 'other')),
  priority text not null default 'medium' check (priority in ('low', 'medium', 'high', 'urgent')),
  status text not null default 'open'
    check (status in ('open', 'assigned', 'in_progress', 'on_hold', 'completed', 'closed', 'cancelled')),
  due_at timestamptz,
  location_text text,
  requested_by uuid default auth.uid(),
  assigned_employee_id uuid references public.employees (id),
  assigned_vendor_id uuid,
  source_result_id uuid,
  requires_inspection boolean not null default false,
  work_performed text,
  closure_notes text,
  estimated_cost numeric(14, 2) check (estimated_cost is null or estimated_cost >= 0),
  actual_cost numeric(14, 2) check (actual_cost is null or actual_cost >= 0),
  currency text check (currency is null or length(currency) = 3),
  started_at timestamptz,
  completed_at timestamptz,
  closed_at timestamptz,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  deleted_at timestamptz,
  unique (id, tenant_id),
  check (not (assigned_employee_id is not null and assigned_vendor_id is not null)),
  foreign key (site_id, tenant_id) references public.sites (id, tenant_id),
  foreign key (asset_id, tenant_id) references public.assets (id, tenant_id),
  foreign key (contract_id, tenant_id) references public.contracts (id, tenant_id),
  foreign key (assigned_vendor_id, tenant_id) references public.vendors (id, tenant_id)
);
create unique index if not exists work_orders_number_uidx on public.work_orders (tenant_id, number);
create unique index if not exists work_orders_source_result_uidx on public.work_orders (source_result_id) where source_result_id is not null;
create index if not exists work_orders_status_idx on public.work_orders (tenant_id, status, due_at);
create index if not exists work_orders_site_idx on public.work_orders (tenant_id, site_id);
create index if not exists work_orders_employee_idx on public.work_orders (tenant_id, assigned_employee_id);
create index if not exists work_orders_vendor_idx on public.work_orders (tenant_id, assigned_vendor_id);

drop trigger if exists work_orders_check_employee on public.work_orders;
create trigger work_orders_check_employee before insert or update of assigned_employee_id on public.work_orders
  for each row execute function public.operations_check_employee_refs('assigned_employee_id');

create or replace function public.work_orders_guard()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
declare
  v_status text;
begin
  if tg_op = 'INSERT' then
    new.number := public.work_orders_next_number(new.tenant_id);
    new.status := case when new.assigned_employee_id is not null or new.assigned_vendor_id is not null then 'assigned' else 'open' end;
    new.started_at := null; new.completed_at := null; new.closed_at := null;
  else
    if old.status in ('closed', 'cancelled') then
      raise exception 'A % work order can''t be changed', old.status using errcode = '23514';
    end if;
    new.number := old.number;
    -- Assigning moves open -> assigned, removing the assignee moves assigned -> open.
    if new.status = old.status then
      if old.status = 'open' and (new.assigned_employee_id is not null or new.assigned_vendor_id is not null) then
        new.status := 'assigned';
      elsif old.status = 'assigned' and new.assigned_employee_id is null and new.assigned_vendor_id is null then
        new.status := 'open';
      end if;
    end if;
    if new.status is distinct from old.status
       and (old.status, new.status) not in (
         ('open', 'assigned'), ('open', 'in_progress'), ('open', 'on_hold'), ('open', 'cancelled'),
         ('assigned', 'open'), ('assigned', 'in_progress'), ('assigned', 'on_hold'), ('assigned', 'cancelled'),
         ('in_progress', 'on_hold'), ('in_progress', 'completed'),
         ('on_hold', 'in_progress'), ('on_hold', 'cancelled'),
         ('completed', 'closed'), ('completed', 'in_progress')) then
      raise exception 'A work order can''t move from % to %', old.status, new.status using errcode = '23514';
    end if;
  end if;

  if (tg_op = 'INSERT' or new.assigned_employee_id is distinct from old.assigned_employee_id) and new.assigned_employee_id is not null then
    select employment_status into v_status from public.employees where id = new.assigned_employee_id;
    if v_status is distinct from 'active' then
      raise exception 'The assigned employee must be active' using errcode = '23514';
    end if;
  end if;
  if (tg_op = 'INSERT' or new.assigned_vendor_id is distinct from old.assigned_vendor_id) and new.assigned_vendor_id is not null then
    select status into v_status from public.vendors where id = new.assigned_vendor_id and deleted_at is null;
    if v_status is distinct from 'active' then
      raise exception 'The vendor is % and can''t be assigned work', coalesce(v_status, 'unavailable') using errcode = '23514';
    end if;
  end if;

  if new.status in ('in_progress', 'completed', 'closed')
     and new.assigned_employee_id is null and new.assigned_vendor_id is null then
    raise exception 'Assign a technician or vendor before starting work' using errcode = '23514';
  end if;
  if tg_op = 'UPDATE' and new.status is distinct from old.status then
    if new.status = 'in_progress' and new.started_at is null then new.started_at := now(); end if;
    if new.status = 'in_progress' and old.status = 'completed' then new.completed_at := null; end if;
    if new.status = 'completed' then
      if length(btrim(coalesce(new.work_performed, ''))) = 0 then
        raise exception 'Record the work performed before completing' using errcode = '23514';
      end if;
      if new.requires_inspection and not exists (
        select 1 from public.inspections i
        where i.work_order_id = new.id and i.status = 'completed' and i.overall_result = 'pass') then
        raise exception 'A passed inspection is required before this work order can be completed' using errcode = '23514';
      end if;
      new.completed_at := now();
    end if;
    if new.status = 'closed' then new.closed_at := now(); end if;
  end if;
  return new;
end;
$$;
drop trigger if exists work_orders_guard on public.work_orders;
create trigger work_orders_guard before insert or update on public.work_orders
  for each row execute function public.work_orders_guard();

create table if not exists public.work_order_assignments (
  id uuid primary key default gen_random_uuid(),
  tenant_id uuid not null references public.tenants (id),
  work_order_id uuid not null,
  employee_id uuid references public.employees (id),
  vendor_id uuid,
  assigned_by uuid default auth.uid(),
  assigned_at timestamptz not null default now(),
  unassigned_at timestamptz,
  foreign key (work_order_id, tenant_id) references public.work_orders (id, tenant_id),
  foreign key (vendor_id, tenant_id) references public.vendors (id, tenant_id)
);
create index if not exists work_order_assignments_wo_idx on public.work_order_assignments (tenant_id, work_order_id, assigned_at desc);

create or replace function public.work_orders_track_assignment()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
begin
  if tg_op = 'INSERT' or (new.assigned_employee_id, new.assigned_vendor_id) is distinct from (old.assigned_employee_id, old.assigned_vendor_id) then
    update public.work_order_assignments set unassigned_at = now() where work_order_id = new.id and unassigned_at is null;
    if new.assigned_employee_id is not null or new.assigned_vendor_id is not null then
      insert into public.work_order_assignments (tenant_id, work_order_id, employee_id, vendor_id)
      values (new.tenant_id, new.id, new.assigned_employee_id, new.assigned_vendor_id);
    end if;
  end if;
  return new;
end;
$$;
drop trigger if exists work_orders_track_assignment on public.work_orders;
create trigger work_orders_track_assignment after insert or update on public.work_orders
  for each row execute function public.work_orders_track_assignment();

create table if not exists public.work_order_comments (
  id uuid primary key default gen_random_uuid(),
  tenant_id uuid not null default public.current_tenant_id() references public.tenants (id),
  work_order_id uuid not null,
  body text not null check (length(btrim(body)) > 0),
  author_id uuid default auth.uid(),
  author_name text,
  created_at timestamptz not null default now(),
  foreign key (work_order_id, tenant_id) references public.work_orders (id, tenant_id)
);
create index if not exists work_order_comments_wo_idx on public.work_order_comments (tenant_id, work_order_id, created_at);

create or replace function public.work_order_comments_author()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
begin
  new.author_id := auth.uid();
  select coalesce(nullif(btrim(p.full_name), ''), u.email, 'User') into new.author_name
    from auth.users u left join public.profiles p on p.id = u.id where u.id = auth.uid();
  return new;
end;
$$;
drop trigger if exists work_order_comments_author on public.work_order_comments;
create trigger work_order_comments_author before insert on public.work_order_comments
  for each row execute function public.work_order_comments_author();

create table if not exists public.work_order_attachments (
  id uuid primary key default gen_random_uuid(),
  tenant_id uuid not null default public.current_tenant_id() references public.tenants (id),
  work_order_id uuid not null,
  file_name text not null,
  storage_path text not null,
  mime_type text,
  size_bytes bigint check (size_bytes is null or size_bytes >= 0),
  created_by uuid default auth.uid(),
  created_at timestamptz not null default now(),
  foreign key (work_order_id, tenant_id) references public.work_orders (id, tenant_id)
);
create index if not exists work_order_attachments_wo_idx on public.work_order_attachments (tenant_id, work_order_id);

-- Stock issued against a work order (materials used) is recorded on the stock ledger.
do $$
begin
  if not exists (select 1 from pg_constraint where conname = 'stock_movements_work_order_fk') then
    alter table public.stock_movements add constraint stock_movements_work_order_fk
      foreign key (work_order_id, tenant_id) references public.work_orders (id, tenant_id);
  end if;
end $$;

-- ------------------------------------------------------------- inspections
create table if not exists public.inspection_templates (
  id uuid primary key default gen_random_uuid(),
  tenant_id uuid not null default public.current_tenant_id() references public.tenants (id),
  name text not null check (length(btrim(name)) > 0),
  category text,
  description text,
  frequency_days integer check (frequency_days is null or frequency_days > 0),
  site_id uuid,
  status text not null default 'active' check (status in ('active', 'inactive')),
  created_by uuid default auth.uid(),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  deleted_at timestamptz,
  unique (id, tenant_id),
  foreign key (site_id, tenant_id) references public.sites (id, tenant_id)
);
create unique index if not exists inspection_templates_name_uidx on public.inspection_templates (tenant_id, lower(name)) where deleted_at is null;

create table if not exists public.inspection_template_items (
  id uuid primary key default gen_random_uuid(),
  tenant_id uuid not null default public.current_tenant_id() references public.tenants (id),
  template_id uuid not null,
  sequence integer not null check (sequence > 0),
  label text not null check (length(btrim(label)) > 0),
  is_critical boolean not null default false,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  unique (id, tenant_id),
  unique (template_id, sequence),
  foreign key (template_id, tenant_id) references public.inspection_templates (id, tenant_id) on delete cascade
);

create table if not exists public.inspections (
  id uuid primary key default gen_random_uuid(),
  tenant_id uuid not null default public.current_tenant_id() references public.tenants (id),
  template_id uuid not null,
  site_id uuid not null,
  asset_id uuid,
  work_order_id uuid,
  scheduled_for date not null default current_date,
  status text not null default 'scheduled' check (status in ('scheduled', 'in_progress', 'completed', 'cancelled')),
  inspector_employee_id uuid references public.employees (id),
  started_at timestamptz,
  completed_at timestamptz,
  overall_result text check (overall_result is null or overall_result in ('pass', 'fail')),
  notes text,
  created_by uuid default auth.uid(),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  unique (id, tenant_id),
  foreign key (template_id, tenant_id) references public.inspection_templates (id, tenant_id),
  foreign key (site_id, tenant_id) references public.sites (id, tenant_id),
  foreign key (asset_id, tenant_id) references public.assets (id, tenant_id),
  foreign key (work_order_id, tenant_id) references public.work_orders (id, tenant_id)
);
create index if not exists inspections_status_idx on public.inspections (tenant_id, status, scheduled_for);
create index if not exists inspections_site_idx on public.inspections (tenant_id, site_id);

drop trigger if exists inspections_check_employee on public.inspections;
create trigger inspections_check_employee before insert or update of inspector_employee_id on public.inspections
  for each row execute function public.operations_check_employee_refs('inspector_employee_id');

create table if not exists public.inspection_results (
  id uuid primary key default gen_random_uuid(),
  tenant_id uuid not null references public.tenants (id),
  inspection_id uuid not null,
  sequence integer not null,
  label text not null,
  is_critical boolean not null default false,
  result text not null default 'pending' check (result in ('pending', 'pass', 'fail', 'na')),
  notes text,
  work_order_id uuid,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  unique (id, tenant_id),
  unique (inspection_id, sequence),
  foreign key (inspection_id, tenant_id) references public.inspections (id, tenant_id) on delete cascade,
  foreign key (work_order_id, tenant_id) references public.work_orders (id, tenant_id)
);
create index if not exists inspection_results_inspection_idx on public.inspection_results (tenant_id, inspection_id, sequence);

do $$
begin
  if not exists (select 1 from pg_constraint where conname = 'work_orders_source_result_fk') then
    alter table public.work_orders add constraint work_orders_source_result_fk
      foreign key (source_result_id) references public.inspection_results (id);
  end if;
end $$;

-- A new inspection snapshots the template's checklist into its own result rows.
create or replace function public.inspections_after_insert()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
declare
  v_status text;
  v_n integer;
begin
  select status into v_status from public.inspection_templates where id = new.template_id and deleted_at is null;
  if v_status is distinct from 'active' then
    raise exception 'The inspection template is not active' using errcode = '23514';
  end if;
  insert into public.inspection_results (tenant_id, inspection_id, sequence, label, is_critical)
  select new.tenant_id, new.id, i.sequence, i.label, i.is_critical
  from public.inspection_template_items i where i.template_id = new.template_id order by i.sequence;
  get diagnostics v_n = row_count;
  if v_n = 0 then
    raise exception 'The template has no checklist items' using errcode = '23514';
  end if;
  return new;
end;
$$;
drop trigger if exists inspections_after_insert on public.inspections;
create trigger inspections_after_insert after insert on public.inspections
  for each row execute function public.inspections_after_insert();

create or replace function public.inspections_guard()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
begin
  if tg_op = 'INSERT' then
    new.status := 'scheduled'; new.started_at := null; new.completed_at := null; new.overall_result := null;
    return new;
  end if;
  if old.status in ('completed', 'cancelled') and current_setting('operations.internal', true) is distinct from '1' then
    raise exception 'A % inspection can''t be changed', old.status using errcode = '23514';
  end if;
  new.template_id := old.template_id;
  if new.status is distinct from old.status then
    if new.status = 'completed' and current_setting('operations.internal', true) is distinct from '1' then
      raise exception 'Use complete inspection to finish an inspection' using errcode = '23514';
    end if;
    if (old.status, new.status) not in (('scheduled', 'in_progress'), ('scheduled', 'cancelled'), ('in_progress', 'cancelled'), ('in_progress', 'completed'), ('scheduled', 'completed')) then
      raise exception 'An inspection can''t move from % to %', old.status, new.status using errcode = '23514';
    end if;
    if new.status = 'in_progress' then new.started_at := coalesce(new.started_at, now()); end if;
  end if;
  return new;
end;
$$;
drop trigger if exists inspections_guard on public.inspections;
create trigger inspections_guard before insert or update on public.inspections
  for each row execute function public.inspections_guard();

-- Results are only filled in, never re-labelled; the parent must still be open.
create or replace function public.inspection_results_guard()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
declare
  v_status text;
begin
  if (new.sequence, new.label, new.is_critical, new.inspection_id) is distinct from (old.sequence, old.label, old.is_critical, old.inspection_id) then
    raise exception 'Checklist items can''t be edited on an inspection' using errcode = '23514';
  end if;
  if new.work_order_id is distinct from old.work_order_id and current_setting('operations.internal', true) is distinct from '1' then
    raise exception 'The corrective work order is set automatically' using errcode = '23514';
  end if;
  select status into v_status from public.inspections where id = new.inspection_id;
  if v_status in ('completed', 'cancelled') and current_setting('operations.internal', true) is distinct from '1' then
    raise exception 'This inspection is already %', v_status using errcode = '23514';
  end if;
  if new.result is distinct from old.result and v_status = 'scheduled' then
    update public.inspections set status = 'in_progress', started_at = now() where id = new.inspection_id;
  end if;
  return new;
end;
$$;
drop trigger if exists inspection_results_guard on public.inspection_results;
create trigger inspection_results_guard before update on public.inspection_results
  for each row execute function public.inspection_results_guard();

create or replace function public.complete_inspection(p_inspection_id uuid)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_tenant uuid := public.current_tenant_id();
  i public.inspections%rowtype;
  tpl public.inspection_templates%rowtype;
  r record;
  v_pending integer;
  v_failed integer;
  v_overall text;
  v_wo uuid;
  v_created integer := 0;
begin
  if v_tenant is null or not public.operations_can_manage() then
    raise exception 'Not allowed' using errcode = '42501';
  end if;
  select * into i from public.inspections where id = p_inspection_id and tenant_id = v_tenant for update;
  if not found then
    raise exception 'Inspection not found' using errcode = '02000';
  end if;
  if i.status not in ('scheduled', 'in_progress') then
    raise exception 'Inspection is already %', i.status using errcode = '22023';
  end if;
  select count(*) filter (where result = 'pending'), count(*) filter (where result = 'fail')
    into v_pending, v_failed from public.inspection_results where inspection_id = i.id;
  if v_pending > 0 then
    raise exception '% checklist item(s) still need a result', v_pending using errcode = '22023';
  end if;
  v_overall := case when v_failed > 0 then 'fail' else 'pass' end;
  select * into tpl from public.inspection_templates where id = i.template_id;

  perform set_config('operations.internal', '1', true);
  for r in select * from public.inspection_results where inspection_id = i.id and result = 'fail' and work_order_id is null order by sequence loop
    insert into public.work_orders (tenant_id, site_id, asset_id, title, description, category, priority, due_at, source_result_id)
    values (v_tenant, i.site_id, i.asset_id,
            'Defect: ' || r.label || ' (' || tpl.name || ')',
            coalesce(r.notes, 'Failed during inspection of ' || tpl.name || ' on ' || current_date),
            'repair', case when r.is_critical then 'high' else 'medium' end,
            now() + case when r.is_critical then interval '2 days' else interval '7 days' end, r.id)
    returning id into v_wo;
    update public.inspection_results set work_order_id = v_wo where id = r.id;
    v_created := v_created + 1;
  end loop;
  update public.inspections
     set status = 'completed', completed_at = now(), overall_result = v_overall, started_at = coalesce(started_at, now())
   where id = i.id;

  -- Recurring templates schedule the next inspection automatically.
  if tpl.frequency_days is not null and tpl.status = 'active' and tpl.deleted_at is null and not exists (
    select 1 from public.inspections n
    where n.template_id = i.template_id and n.site_id = i.site_id and n.asset_id is not distinct from i.asset_id and n.status = 'scheduled') then
    insert into public.inspections (tenant_id, template_id, site_id, asset_id, scheduled_for, inspector_employee_id)
    values (v_tenant, i.template_id, i.site_id, i.asset_id, current_date + tpl.frequency_days, i.inspector_employee_id);
  end if;
  perform set_config('operations.internal', '0', true);
  return jsonb_build_object('overall_result', v_overall, 'failed_items', v_failed, 'work_orders_created', v_created);
end;
$$;
grant execute on function public.complete_inspection(uuid) to authenticated;

-- ============================================================ facility alerts
create or replace function public.operations_evaluate_facility(p_tenant uuid default null)
returns integer
language plpgsql
security definer
set search_path = public
as $$
declare
  v_before bigint;
  v_after bigint;
begin
  select count(*) into v_before from public.facility_alerts where p_tenant is null or tenant_id = p_tenant;

  update public.contracts set status = 'expired'
   where status = 'active' and end_date < current_date and deleted_at is null and (p_tenant is null or tenant_id = p_tenant);

  insert into public.facility_alerts (tenant_id, alert_type, severity, entity_type, entity_id, site_id, message, dedupe_key)
  select w.tenant_id, 'work_order_overdue', case when w.priority in ('high', 'urgent') then 'high' else 'medium' end,
         'work_order', w.id, w.site_id, w.number || ' "' || w.title || '" was due ' || to_char(w.due_at, 'YYYY-MM-DD'), 'wo-overdue:' || w.id
  from public.work_orders w
  where w.deleted_at is null and w.status in ('open', 'assigned', 'in_progress', 'on_hold') and w.due_at < now()
    and (p_tenant is null or w.tenant_id = p_tenant)
  on conflict (tenant_id, dedupe_key) do nothing;

  insert into public.facility_alerts (tenant_id, alert_type, severity, entity_type, entity_id, site_id, message, dedupe_key)
  select i.tenant_id, case when i.scheduled_for < current_date then 'inspection_overdue' else 'inspection_due' end,
         case when i.scheduled_for < current_date then 'high' else 'medium' end,
         'inspection', i.id, i.site_id, t.name || ' inspection ' || case when i.scheduled_for < current_date then 'was due ' else 'is due ' end || i.scheduled_for,
         'insp:' || i.id || ':' || case when i.scheduled_for < current_date then 'late' else 'due' end
  from public.inspections i join public.inspection_templates t on t.id = i.template_id
  where i.status in ('scheduled', 'in_progress') and i.scheduled_for <= current_date + 3
    and (p_tenant is null or i.tenant_id = p_tenant)
  on conflict (tenant_id, dedupe_key) do nothing;

  insert into public.facility_alerts (tenant_id, alert_type, severity, entity_type, entity_id, site_id, message, dedupe_key)
  select c.tenant_id, 'contract_renewal', 'medium', 'contract', c.id, c.site_id,
         'Contract "' || c.title || '" ends ' || c.end_date || case when c.auto_renew then ' (auto-renews)' else ' – renewal needed' end,
         'contract-renew:' || c.id || ':' || c.end_date
  from public.contracts c
  where c.deleted_at is null and c.status = 'active' and c.end_date >= current_date
    and c.end_date <= current_date + c.renewal_notice_days and (p_tenant is null or c.tenant_id = p_tenant)
  on conflict (tenant_id, dedupe_key) do nothing;

  insert into public.facility_alerts (tenant_id, alert_type, severity, entity_type, entity_id, site_id, message, dedupe_key)
  select c.tenant_id, 'contract_expired', 'high', 'contract', c.id, c.site_id,
         'Contract "' || c.title || '" expired on ' || c.end_date, 'contract-expired:' || c.id || ':' || c.end_date
  from public.contracts c
  where c.deleted_at is null and c.status = 'expired' and c.end_date >= current_date - 90 and (p_tenant is null or c.tenant_id = p_tenant)
  on conflict (tenant_id, dedupe_key) do nothing;

  insert into public.facility_alerts (tenant_id, alert_type, severity, entity_type, entity_id, message, dedupe_key)
  select d.tenant_id, 'vendor_document_expiring', case when d.expires_on < current_date then 'high' else 'medium' end,
         'vendor', d.vendor_id,
         initcap(d.document_type) || ' "' || d.name || '" for ' || v.name || case when d.expires_on < current_date then ' expired ' else ' expires ' end || d.expires_on,
         'vdoc:' || d.id || ':' || d.expires_on
  from public.vendor_documents d join public.vendors v on v.id = d.vendor_id and v.deleted_at is null and v.status <> 'inactive'
  where d.expires_on is not null and d.expires_on <= current_date + 30 and (p_tenant is null or d.tenant_id = p_tenant)
  on conflict (tenant_id, dedupe_key) do nothing;

  insert into public.facility_alerts (tenant_id, alert_type, severity, entity_type, entity_id, site_id, message, dedupe_key)
  select a.tenant_id, 'warranty_expiring', 'low', 'asset', a.id, a.site_id,
         'Warranty for ' || a.name || ' (' || a.asset_tag || ') ' || case when a.warranty_expires_on < current_date then 'expired ' else 'expires ' end || a.warranty_expires_on,
         'warranty:' || a.id || ':' || a.warranty_expires_on
  from public.assets a
  where a.deleted_at is null and a.status <> 'retired' and a.warranty_expires_on is not null
    and a.warranty_expires_on <= current_date + 30 and a.warranty_expires_on >= current_date - 30
    and (p_tenant is null or a.tenant_id = p_tenant)
  on conflict (tenant_id, dedupe_key) do nothing;

  insert into public.facility_alerts (tenant_id, alert_type, severity, entity_type, entity_id, site_id, message, dedupe_key)
  select m.tenant_id, 'asset_maintenance_due', case when coalesce(m.scheduled_date, m.next_due_date) < current_date then 'high' else 'medium' end,
         'asset', m.asset_id, a.site_id,
         initcap(m.maintenance_type) || ' for ' || a.name || ' (' || a.asset_tag || ') due ' || coalesce(m.scheduled_date, m.next_due_date),
         'asset-maint:' || m.id
  from public.asset_maintenance m join public.assets a on a.id = m.asset_id and a.deleted_at is null and a.status <> 'retired'
  where ((m.status = 'scheduled' and m.scheduled_date <= current_date + 7)
         or (m.status = 'completed' and m.next_due_date is not null and m.next_due_date <= current_date + 7
             and m.id = (select m2.id from public.asset_maintenance m2 where m2.asset_id = m.asset_id and m2.status = 'completed'
                         order by m2.completed_date desc, m2.created_at desc limit 1)))
    and (p_tenant is null or m.tenant_id = p_tenant)
  on conflict (tenant_id, dedupe_key) do nothing;

  select count(*) into v_after from public.facility_alerts where p_tenant is null or tenant_id = p_tenant;
  return (v_after - v_before)::integer;
end;
$$;
revoke all on function public.operations_evaluate_facility(uuid) from public, anon, authenticated;

create or replace function public.evaluate_my_tenant_facility()
returns integer
language sql
security definer
set search_path = public
as $$
  select public.operations_evaluate_facility(public.current_tenant_id()) where public.current_tenant_id() is not null
$$;
revoke all on function public.evaluate_my_tenant_facility() from public, anon;
grant execute on function public.evaluate_my_tenant_facility() to authenticated;

do $$
begin
  create extension if not exists pg_cron;
  perform cron.unschedule(jobid) from cron.job where jobname = 'operations-evaluate-facility';
  perform cron.schedule('operations-evaluate-facility', '*/15 * * * *', 'select public.operations_evaluate_facility(null)');
exception when others then
  raise notice 'pg_cron not scheduled: %', sqlerrm;
end $$;

-- ------------------------------------------- RLS, updated_at and audit triggers
do $$
declare
  t text;
begin
  foreach t in array array['work_orders', 'inspection_templates', 'inspection_template_items', 'inspections'] loop
    execute format('alter table public.%I enable row level security', t);
    execute format('drop policy if exists %I on public.%I', t || '_select', t);
    execute format('create policy %I on public.%I for select to authenticated using (tenant_id = public.current_tenant_id())', t || '_select', t);
    execute format('drop policy if exists %I on public.%I', t || '_insert', t);
    execute format('create policy %I on public.%I for insert to authenticated with check (tenant_id = public.current_tenant_id() and public.operations_can_manage())', t || '_insert', t);
    execute format('drop policy if exists %I on public.%I', t || '_update', t);
    execute format('create policy %I on public.%I for update to authenticated using (tenant_id = public.current_tenant_id() and public.operations_can_manage()) with check (tenant_id = public.current_tenant_id())', t || '_update', t);
  end loop;
  foreach t in array array['inspection_template_items', 'work_order_attachments'] loop
    execute format('drop policy if exists %I on public.%I', t || '_delete', t);
    execute format('create policy %I on public.%I for delete to authenticated using (tenant_id = public.current_tenant_id() and public.operations_can_manage())', t || '_delete', t);
  end loop;

  -- comments and attachments: add and read
  foreach t in array array['work_order_comments', 'work_order_attachments'] loop
    execute format('alter table public.%I enable row level security', t);
    execute format('drop policy if exists %I on public.%I', t || '_select', t);
    execute format('create policy %I on public.%I for select to authenticated using (tenant_id = public.current_tenant_id())', t || '_select', t);
    execute format('drop policy if exists %I on public.%I', t || '_insert', t);
    execute format('create policy %I on public.%I for insert to authenticated with check (tenant_id = public.current_tenant_id() and public.operations_can_manage())', t || '_insert', t);
  end loop;

  -- history / results: read-only (or fill-in only) for clients
  alter table public.work_order_assignments enable row level security;
  drop policy if exists work_order_assignments_select on public.work_order_assignments;
  create policy work_order_assignments_select on public.work_order_assignments for select to authenticated using (tenant_id = public.current_tenant_id());

  alter table public.inspection_results enable row level security;
  drop policy if exists inspection_results_select on public.inspection_results;
  create policy inspection_results_select on public.inspection_results for select to authenticated using (tenant_id = public.current_tenant_id());
  drop policy if exists inspection_results_update on public.inspection_results;
  create policy inspection_results_update on public.inspection_results for update to authenticated
    using (tenant_id = public.current_tenant_id() and public.operations_can_manage()) with check (tenant_id = public.current_tenant_id());

  foreach t in array array['work_orders', 'inspection_templates', 'inspection_template_items', 'inspections', 'inspection_results'] loop
    execute format('drop trigger if exists %I on public.%I', t || '_set_updated_at', t);
    execute format('create trigger %I before update on public.%I for each row execute function public.set_updated_at()', t || '_set_updated_at', t);
  end loop;
  foreach t in array array['work_orders', 'work_order_attachments', 'inspection_templates', 'inspection_template_items', 'inspections', 'inspection_results'] loop
    execute format('drop trigger if exists %I on public.%I', t || '_audit', t);
    execute format('create trigger %I after insert or update or delete on public.%I for each row execute function public.operations_audit_trigger()', t || '_audit', t);
  end loop;
end $$;

revoke insert, delete on public.inspection_results from authenticated, anon;
revoke insert, update, delete on public.work_order_assignments from authenticated, anon;

-- ------------------------------------------ storage: work-order-attachments
insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('work-order-attachments', 'work-order-attachments', false, 10485760,
        array['image/jpeg', 'image/png', 'image/webp', 'image/gif', 'application/pdf'])
on conflict (id) do nothing;

drop policy if exists wo_attachments_storage_select on storage.objects;
create policy wo_attachments_storage_select on storage.objects for select to authenticated
  using (bucket_id = 'work-order-attachments' and (storage.foldername(name))[1] = public.current_tenant_id()::text);
drop policy if exists wo_attachments_storage_insert on storage.objects;
create policy wo_attachments_storage_insert on storage.objects for insert to authenticated
  with check (bucket_id = 'work-order-attachments' and (storage.foldername(name))[1] = public.current_tenant_id()::text and public.operations_can_manage());
drop policy if exists wo_attachments_storage_delete on storage.objects;
create policy wo_attachments_storage_delete on storage.objects for delete to authenticated
  using (bucket_id = 'work-order-attachments' and (storage.foldername(name))[1] = public.current_tenant_id()::text and public.operations_can_manage());
