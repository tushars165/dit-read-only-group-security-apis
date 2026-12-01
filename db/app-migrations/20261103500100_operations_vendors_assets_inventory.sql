-- Phase 6a (Developer B): vendors, contracts, assets and inventory, plus facility alerts.
-- Work orders and inspections follow in 20261103500200 and reference these tables.
--
-- Stock only ever changes through record_stock_movement() / transfer_stock(): each runs in one
-- transaction, locks the stock rows, refuses a negative balance and writes an immutable movement.

-- Generic guard: every listed employee column must belong to the row's tenant.
create or replace function public.operations_check_employee_refs()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
declare
  col text;
  v_emp uuid;
begin
  foreach col in array tg_argv loop
    v_emp := nullif(to_jsonb(new) ->> col, '')::uuid;
    if v_emp is not null and not exists (
      select 1 from public.employees e where e.id = v_emp and e.tenant_id = new.tenant_id
    ) then
      raise exception 'Employee does not belong to this tenant' using errcode = '23503';
    end if;
  end loop;
  return new;
end;
$$;

-- ------------------------------------------------------------------ vendors
create table if not exists public.vendors (
  id uuid primary key default gen_random_uuid(),
  tenant_id uuid not null default public.current_tenant_id() references public.tenants (id),
  name text not null check (length(btrim(name)) > 0),
  code text,
  status text not null default 'active' check (status in ('active', 'inactive', 'blocked')),
  service_categories text[] not null default '{}',
  contact_name text,
  email text,
  phone text,
  address text,
  registration_number text,
  rating smallint check (rating is null or rating between 1 and 5),
  notes text,
  created_by uuid default auth.uid(),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  deleted_at timestamptz,
  unique (id, tenant_id)
);
create unique index if not exists vendors_name_uidx on public.vendors (tenant_id, lower(name)) where deleted_at is null;
create index if not exists vendors_categories_idx on public.vendors using gin (service_categories);

create table if not exists public.vendor_documents (
  id uuid primary key default gen_random_uuid(),
  tenant_id uuid not null default public.current_tenant_id() references public.tenants (id),
  vendor_id uuid not null,
  document_type text not null default 'other'
    check (document_type in ('license', 'insurance', 'certificate', 'contract', 'tax', 'other')),
  name text not null check (length(btrim(name)) > 0),
  document_number text,
  issued_on date,
  expires_on date,
  storage_path text,
  mime_type text,
  size_bytes bigint check (size_bytes is null or size_bytes >= 0),
  created_by uuid default auth.uid(),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  unique (id, tenant_id),
  foreign key (vendor_id, tenant_id) references public.vendors (id, tenant_id),
  check (issued_on is null or expires_on is null or expires_on >= issued_on)
);
create index if not exists vendor_documents_vendor_idx on public.vendor_documents (tenant_id, vendor_id);
create index if not exists vendor_documents_expiry_idx on public.vendor_documents (tenant_id, expires_on);

-- ---------------------------------------------------------------- contracts
-- Vendor contracts (we buy services) and client contracts (we deliver services; used by SLAs later).
create table if not exists public.contracts (
  id uuid primary key default gen_random_uuid(),
  tenant_id uuid not null default public.current_tenant_id() references public.tenants (id),
  contract_type text not null default 'vendor' check (contract_type in ('vendor', 'client')),
  vendor_id uuid,
  client_id uuid,
  site_id uuid,
  title text not null check (length(btrim(title)) > 0),
  reference text,
  status text not null default 'draft' check (status in ('draft', 'active', 'expired', 'terminated')),
  start_date date not null,
  end_date date not null,
  renewal_notice_days integer not null default 30 check (renewal_notice_days >= 0),
  auto_renew boolean not null default false,
  contract_value numeric(14, 2) check (contract_value is null or contract_value >= 0),
  currency text check (currency is null or length(currency) = 3),
  service_scope text,
  notes text,
  created_by uuid default auth.uid(),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  deleted_at timestamptz,
  unique (id, tenant_id),
  check (end_date >= start_date),
  check (
    (contract_type = 'vendor' and vendor_id is not null and client_id is null)
    or (contract_type = 'client' and client_id is not null and vendor_id is null)
  ),
  foreign key (vendor_id, tenant_id) references public.vendors (id, tenant_id),
  foreign key (client_id, tenant_id) references public.clients (id, tenant_id),
  foreign key (site_id, tenant_id) references public.sites (id, tenant_id)
);
create unique index if not exists contracts_reference_uidx
  on public.contracts (tenant_id, lower(reference)) where reference is not null and deleted_at is null;
create index if not exists contracts_end_idx on public.contracts (tenant_id, status, end_date);

-- ------------------------------------------------------------------- assets
create table if not exists public.assets (
  id uuid primary key default gen_random_uuid(),
  tenant_id uuid not null default public.current_tenant_id() references public.tenants (id),
  asset_tag text not null check (length(btrim(asset_tag)) > 0),
  name text not null check (length(btrim(name)) > 0),
  category text,
  make text,
  model text,
  serial_number text,
  status text not null default 'active' check (status in ('active', 'in_repair', 'retired', 'lost')),
  site_id uuid,
  location_text text,
  vendor_id uuid,
  purchase_date date,
  purchase_cost numeric(14, 2) check (purchase_cost is null or purchase_cost >= 0),
  currency text check (currency is null or length(currency) = 3),
  warranty_expires_on date,
  assigned_employee_id uuid references public.employees (id),
  notes text,
  created_by uuid default auth.uid(),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  deleted_at timestamptz,
  unique (id, tenant_id),
  foreign key (site_id, tenant_id) references public.sites (id, tenant_id),
  foreign key (vendor_id, tenant_id) references public.vendors (id, tenant_id)
);
create unique index if not exists assets_tag_uidx on public.assets (tenant_id, lower(asset_tag)) where deleted_at is null;
create index if not exists assets_site_idx on public.assets (tenant_id, site_id);

drop trigger if exists assets_check_employee on public.assets;
create trigger assets_check_employee before insert or update of assigned_employee_id on public.assets
  for each row execute function public.operations_check_employee_refs('assigned_employee_id');

-- Assignment history. One open assignment per asset; returning it sets returned_at (rows are never deleted).
create table if not exists public.asset_assignments (
  id uuid primary key default gen_random_uuid(),
  tenant_id uuid not null default public.current_tenant_id() references public.tenants (id),
  asset_id uuid not null,
  employee_id uuid references public.employees (id),
  site_id uuid,
  assigned_at timestamptz not null default now(),
  returned_at timestamptz,
  notes text,
  created_by uuid default auth.uid(),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  unique (id, tenant_id),
  check (employee_id is not null or site_id is not null),
  check (returned_at is null or returned_at > assigned_at),
  foreign key (asset_id, tenant_id) references public.assets (id, tenant_id),
  foreign key (site_id, tenant_id) references public.sites (id, tenant_id)
);
create unique index if not exists asset_assignments_one_open_uidx on public.asset_assignments (asset_id) where returned_at is null;
create index if not exists asset_assignments_asset_idx on public.asset_assignments (tenant_id, asset_id, assigned_at desc);

drop trigger if exists asset_assignments_check_employee on public.asset_assignments;
create trigger asset_assignments_check_employee before insert or update of employee_id on public.asset_assignments
  for each row execute function public.operations_check_employee_refs('employee_id');

create or replace function public.asset_assignments_validate()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
declare
  v_status text;
  v_emp text;
begin
  if tg_op = 'INSERT' or (new.returned_at is null and old.returned_at is not null) then
    select status into v_status from public.assets where id = new.asset_id and deleted_at is null;
    if v_status is distinct from 'active' then
      raise exception 'Asset is % and cannot be assigned', coalesce(v_status, 'unavailable') using errcode = '23514';
    end if;
    if new.employee_id is not null then
      select employment_status into v_emp from public.employees where id = new.employee_id;
      if v_emp is distinct from 'active' then
        raise exception 'Employee must be active to hold an asset' using errcode = '23514';
      end if;
    end if;
  end if;
  return new;
end;
$$;
drop trigger if exists asset_assignments_validate on public.asset_assignments;
create trigger asset_assignments_validate before insert or update on public.asset_assignments
  for each row execute function public.asset_assignments_validate();

-- Keep the asset's current holder / site in step with its open assignment.
create or replace function public.asset_assignments_sync_asset()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
begin
  if new.returned_at is null then
    update public.assets
       set assigned_employee_id = new.employee_id, site_id = coalesce(new.site_id, site_id)
     where id = new.asset_id;
  else
    update public.assets set assigned_employee_id = null
     where id = new.asset_id and assigned_employee_id is not distinct from new.employee_id;
  end if;
  return new;
end;
$$;
drop trigger if exists asset_assignments_sync_asset on public.asset_assignments;
create trigger asset_assignments_sync_asset after insert or update on public.asset_assignments
  for each row execute function public.asset_assignments_sync_asset();

create table if not exists public.asset_maintenance (
  id uuid primary key default gen_random_uuid(),
  tenant_id uuid not null default public.current_tenant_id() references public.tenants (id),
  asset_id uuid not null,
  maintenance_type text not null default 'service'
    check (maintenance_type in ('inspection', 'service', 'repair', 'calibration', 'other')),
  status text not null default 'scheduled' check (status in ('scheduled', 'in_progress', 'completed', 'cancelled')),
  scheduled_date date,
  completed_date date,
  vendor_id uuid,
  cost numeric(12, 2) check (cost is null or cost >= 0),
  currency text check (currency is null or length(currency) = 3),
  notes text,
  next_due_date date,
  created_by uuid default auth.uid(),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  unique (id, tenant_id),
  check (status <> 'completed' or completed_date is not null),
  foreign key (asset_id, tenant_id) references public.assets (id, tenant_id),
  foreign key (vendor_id, tenant_id) references public.vendors (id, tenant_id)
);
create index if not exists asset_maintenance_asset_idx on public.asset_maintenance (tenant_id, asset_id, scheduled_date desc);

-- An asset with repair work in progress shows as in_repair and can't be assigned.
create or replace function public.asset_maintenance_sync_asset()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
begin
  update public.assets a
     set status = case
       when exists (select 1 from public.asset_maintenance m where m.asset_id = a.id and m.status = 'in_progress') then 'in_repair'
       when a.status = 'in_repair' then 'active'
       else a.status end
   where a.id = new.asset_id and a.status in ('active', 'in_repair');
  return new;
end;
$$;
drop trigger if exists asset_maintenance_sync_asset on public.asset_maintenance;
create trigger asset_maintenance_sync_asset after insert or update on public.asset_maintenance
  for each row execute function public.asset_maintenance_sync_asset();

-- ---------------------------------------------------------------- inventory
create table if not exists public.inventory_items (
  id uuid primary key default gen_random_uuid(),
  tenant_id uuid not null default public.current_tenant_id() references public.tenants (id),
  sku text not null check (length(btrim(sku)) > 0),
  name text not null check (length(btrim(name)) > 0),
  category text,
  unit text not null default 'pcs' check (length(btrim(unit)) > 0),
  reorder_level numeric(14, 2) not null default 0 check (reorder_level >= 0),
  unit_cost numeric(12, 2) check (unit_cost is null or unit_cost >= 0),
  currency text check (currency is null or length(currency) = 3),
  status text not null default 'active' check (status in ('active', 'inactive')),
  notes text,
  created_by uuid default auth.uid(),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  deleted_at timestamptz,
  unique (id, tenant_id)
);
create unique index if not exists inventory_items_sku_uidx on public.inventory_items (tenant_id, lower(sku)) where deleted_at is null;

create table if not exists public.inventory_locations (
  id uuid primary key default gen_random_uuid(),
  tenant_id uuid not null default public.current_tenant_id() references public.tenants (id),
  name text not null check (length(btrim(name)) > 0),
  location_type text not null default 'warehouse' check (location_type in ('warehouse', 'site', 'vehicle', 'other')),
  site_id uuid,
  status text not null default 'active' check (status in ('active', 'inactive')),
  notes text,
  created_by uuid default auth.uid(),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  deleted_at timestamptz,
  unique (id, tenant_id),
  foreign key (site_id, tenant_id) references public.sites (id, tenant_id)
);
create unique index if not exists inventory_locations_name_uidx on public.inventory_locations (tenant_id, lower(name)) where deleted_at is null;

-- Current balance per item and location. Written only by the stock functions below.
create table if not exists public.inventory_stock (
  id uuid primary key default gen_random_uuid(),
  tenant_id uuid not null references public.tenants (id),
  item_id uuid not null,
  location_id uuid not null,
  quantity numeric(14, 2) not null default 0 check (quantity >= 0),
  updated_at timestamptz not null default now(),
  unique (item_id, location_id),
  foreign key (item_id, tenant_id) references public.inventory_items (id, tenant_id),
  foreign key (location_id, tenant_id) references public.inventory_locations (id, tenant_id)
);
create index if not exists inventory_stock_tenant_idx on public.inventory_stock (tenant_id, item_id);

-- Immutable stock ledger: quantity is the signed change, balance_after the resulting balance.
create table if not exists public.stock_movements (
  id uuid primary key default gen_random_uuid(),
  tenant_id uuid not null references public.tenants (id),
  item_id uuid not null,
  location_id uuid not null,
  movement_type text not null check (movement_type in ('receipt', 'issue', 'adjustment', 'transfer_in', 'transfer_out')),
  quantity numeric(14, 2) not null check (quantity <> 0),
  balance_after numeric(14, 2) not null check (balance_after >= 0),
  reason text,
  reference text,
  work_order_id uuid,
  transfer_group uuid,
  created_by uuid default auth.uid(),
  created_at timestamptz not null default now(),
  foreign key (item_id, tenant_id) references public.inventory_items (id, tenant_id),
  foreign key (location_id, tenant_id) references public.inventory_locations (id, tenant_id)
);
create index if not exists stock_movements_item_idx on public.stock_movements (tenant_id, item_id, created_at desc);
create index if not exists stock_movements_location_idx on public.stock_movements (tenant_id, location_id, created_at desc);

-- -------------------------------------------------------------- facility_alerts
create table if not exists public.facility_alerts (
  id uuid primary key default gen_random_uuid(),
  tenant_id uuid not null references public.tenants (id),
  alert_type text not null check (alert_type in (
    'work_order_overdue', 'inspection_due', 'inspection_overdue', 'contract_renewal', 'contract_expired',
    'vendor_document_expiring', 'warranty_expiring', 'asset_maintenance_due', 'low_stock')),
  severity text not null default 'medium' check (severity in ('low', 'medium', 'high', 'critical')),
  entity_type text,
  entity_id uuid,
  site_id uuid,
  message text not null,
  status text not null default 'open' check (status in ('open', 'acknowledged', 'resolved')),
  dedupe_key text not null,
  acknowledged_by uuid,
  acknowledged_at timestamptz,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  unique (id, tenant_id),
  unique (tenant_id, dedupe_key)
);
create index if not exists facility_alerts_tenant_status_idx on public.facility_alerts (tenant_id, status, created_at desc);

drop trigger if exists facility_alerts_track_ack on public.facility_alerts;
create trigger facility_alerts_track_ack before update on public.facility_alerts
  for each row execute function public.security_alerts_track_ack();

create or replace function public.operations_raise_facility_alert(
  p_tenant uuid, p_type text, p_severity text, p_message text, p_dedupe text,
  p_entity_type text default null, p_entity uuid default null, p_site uuid default null
) returns void
language sql
security definer
set search_path = public
as $$
  insert into public.facility_alerts (tenant_id, alert_type, severity, message, dedupe_key, entity_type, entity_id, site_id)
  values (p_tenant, p_type, p_severity, p_message, p_dedupe, p_entity_type, p_entity, p_site)
  on conflict (tenant_id, dedupe_key) do nothing
$$;
revoke all on function public.operations_raise_facility_alert(uuid, text, text, text, text, text, uuid, uuid) from public, anon, authenticated;

-- ============================================================ stock functions
create or replace function public.record_stock_movement(
  p_item uuid, p_location uuid, p_type text, p_quantity numeric,
  p_reason text default null, p_reference text default null, p_work_order uuid default null
) returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_tenant uuid := public.current_tenant_id();
  v_item public.inventory_items%rowtype;
  v_loc_status text;
  v_delta numeric;
  v_balance numeric;
  v_id uuid;
begin
  if v_tenant is null or not public.operations_can_manage() then
    raise exception 'Not allowed' using errcode = '42501';
  end if;
  if p_type not in ('receipt', 'issue', 'adjustment') then
    raise exception 'Unknown movement type %', p_type using errcode = '22023';
  end if;
  if p_quantity is null or p_quantity = 0 or (p_type <> 'adjustment' and p_quantity < 0) then
    raise exception 'Enter a quantity above zero' using errcode = '22023';
  end if;
  if p_type = 'adjustment' and length(btrim(coalesce(p_reason, ''))) = 0 then
    raise exception 'A reason is required for a stock adjustment' using errcode = '22023';
  end if;
  select * into v_item from public.inventory_items where id = p_item and tenant_id = v_tenant and deleted_at is null;
  if not found or v_item.status <> 'active' then
    raise exception 'Item not found or inactive' using errcode = '02000';
  end if;
  select status into v_loc_status from public.inventory_locations where id = p_location and tenant_id = v_tenant and deleted_at is null;
  if v_loc_status is distinct from 'active' then
    raise exception 'Location not found or inactive' using errcode = '02000';
  end if;

  v_delta := case p_type when 'issue' then -p_quantity else p_quantity end;
  insert into public.inventory_stock (tenant_id, item_id, location_id, quantity) values (v_tenant, p_item, p_location, 0)
    on conflict (item_id, location_id) do nothing;
  select quantity into v_balance from public.inventory_stock where item_id = p_item and location_id = p_location for update;
  if v_balance + v_delta < 0 then
    raise exception 'Insufficient stock: % available, % requested', v_balance, abs(v_delta) using errcode = '22023';
  end if;
  v_balance := v_balance + v_delta;
  update public.inventory_stock set quantity = v_balance, updated_at = now() where item_id = p_item and location_id = p_location;
  insert into public.stock_movements (tenant_id, item_id, location_id, movement_type, quantity, balance_after, reason, reference, work_order_id)
    values (v_tenant, p_item, p_location, p_type, v_delta, v_balance, p_reason, p_reference, p_work_order)
    returning id into v_id;

  if v_delta < 0 and v_balance <= v_item.reorder_level then
    perform public.operations_raise_facility_alert(v_tenant, 'low_stock', 'medium',
      v_item.name || ' is low: ' || v_balance || ' ' || v_item.unit || ' left (reorder at ' || v_item.reorder_level || ')',
      'lowstock:' || p_item || ':' || p_location || ':' || current_date, 'inventory_item', p_item);
  end if;
  return jsonb_build_object('movement_id', v_id, 'balance', v_balance);
end;
$$;

create or replace function public.transfer_stock(
  p_item uuid, p_from uuid, p_to uuid, p_quantity numeric, p_reason text default null
) returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_tenant uuid := public.current_tenant_id();
  v_item public.inventory_items%rowtype;
  v_group uuid := gen_random_uuid();
  v_from_bal numeric;
  v_to_bal numeric;
  v_loc uuid;
begin
  if v_tenant is null or not public.operations_can_manage() then
    raise exception 'Not allowed' using errcode = '42501';
  end if;
  if p_from = p_to then
    raise exception 'Choose two different locations' using errcode = '22023';
  end if;
  if p_quantity is null or p_quantity <= 0 then
    raise exception 'Enter a quantity above zero' using errcode = '22023';
  end if;
  select * into v_item from public.inventory_items where id = p_item and tenant_id = v_tenant and deleted_at is null;
  if not found or v_item.status <> 'active' then
    raise exception 'Item not found or inactive' using errcode = '02000';
  end if;
  if (select count(*) from public.inventory_locations
       where id in (p_from, p_to) and tenant_id = v_tenant and deleted_at is null and status = 'active') <> 2 then
    raise exception 'Both locations must exist and be active' using errcode = '02000';
  end if;

  insert into public.inventory_stock (tenant_id, item_id, location_id, quantity)
    values (v_tenant, p_item, p_from, 0), (v_tenant, p_item, p_to, 0) on conflict (item_id, location_id) do nothing;
  -- Lock in a fixed order so two opposite transfers can't deadlock.
  for v_loc in select unnest(case when p_from < p_to then array[p_from, p_to] else array[p_to, p_from] end) loop
    perform 1 from public.inventory_stock where item_id = p_item and location_id = v_loc for update;
  end loop;
  select quantity into v_from_bal from public.inventory_stock where item_id = p_item and location_id = p_from;
  if v_from_bal < p_quantity then
    raise exception 'Insufficient stock: % available, % requested', v_from_bal, p_quantity using errcode = '22023';
  end if;
  v_from_bal := v_from_bal - p_quantity;
  select quantity + p_quantity into v_to_bal from public.inventory_stock where item_id = p_item and location_id = p_to;
  update public.inventory_stock set quantity = v_from_bal, updated_at = now() where item_id = p_item and location_id = p_from;
  update public.inventory_stock set quantity = v_to_bal, updated_at = now() where item_id = p_item and location_id = p_to;
  insert into public.stock_movements (tenant_id, item_id, location_id, movement_type, quantity, balance_after, reason, transfer_group)
    values (v_tenant, p_item, p_from, 'transfer_out', -p_quantity, v_from_bal, p_reason, v_group),
           (v_tenant, p_item, p_to, 'transfer_in', p_quantity, v_to_bal, p_reason, v_group);

  if v_from_bal <= v_item.reorder_level then
    perform public.operations_raise_facility_alert(v_tenant, 'low_stock', 'medium',
      v_item.name || ' is low: ' || v_from_bal || ' ' || v_item.unit || ' left (reorder at ' || v_item.reorder_level || ')',
      'lowstock:' || p_item || ':' || p_from || ':' || current_date, 'inventory_item', p_item);
  end if;
  return jsonb_build_object('transfer_group', v_group, 'from_balance', v_from_bal, 'to_balance', v_to_bal);
end;
$$;
grant execute on function public.record_stock_movement(uuid, uuid, text, numeric, text, text, uuid) to authenticated;
grant execute on function public.transfer_stock(uuid, uuid, uuid, numeric, text) to authenticated;

-- ------------------------------------------- RLS, updated_at and audit triggers
do $$
declare
  t text;
begin
  foreach t in array array[
    'vendors', 'vendor_documents', 'contracts', 'assets', 'asset_assignments', 'asset_maintenance',
    'inventory_items', 'inventory_locations'
  ] loop
    execute format('alter table public.%I enable row level security', t);
    execute format('drop policy if exists %I on public.%I', t || '_select', t);
    execute format('create policy %I on public.%I for select to authenticated using (tenant_id = public.current_tenant_id())', t || '_select', t);
    execute format('drop policy if exists %I on public.%I', t || '_insert', t);
    execute format('create policy %I on public.%I for insert to authenticated with check (tenant_id = public.current_tenant_id() and public.operations_can_manage())', t || '_insert', t);
    execute format('drop policy if exists %I on public.%I', t || '_update', t);
    execute format('create policy %I on public.%I for update to authenticated using (tenant_id = public.current_tenant_id() and public.operations_can_manage()) with check (tenant_id = public.current_tenant_id())', t || '_update', t);
    execute format('drop trigger if exists %I on public.%I', t || '_set_updated_at', t);
    execute format('create trigger %I before update on public.%I for each row execute function public.set_updated_at()', t || '_set_updated_at', t);
    execute format('drop trigger if exists %I on public.%I', t || '_audit', t);
    execute format('create trigger %I after insert or update or delete on public.%I for each row execute function public.operations_audit_trigger()', t || '_audit', t);
  end loop;

  drop policy if exists vendor_documents_delete on public.vendor_documents;
  create policy vendor_documents_delete on public.vendor_documents for delete to authenticated
    using (tenant_id = public.current_tenant_id() and public.operations_can_manage());

  -- Read-only for clients; written by the stock functions.
  foreach t in array array['inventory_stock', 'stock_movements'] loop
    execute format('alter table public.%I enable row level security', t);
    execute format('drop policy if exists %I on public.%I', t || '_select', t);
    execute format('create policy %I on public.%I for select to authenticated using (tenant_id = public.current_tenant_id())', t || '_select', t);
  end loop;

  alter table public.facility_alerts enable row level security;
  drop policy if exists facility_alerts_select on public.facility_alerts;
  create policy facility_alerts_select on public.facility_alerts for select to authenticated using (tenant_id = public.current_tenant_id());
  drop policy if exists facility_alerts_update on public.facility_alerts;
  create policy facility_alerts_update on public.facility_alerts for update to authenticated
    using (tenant_id = public.current_tenant_id() and public.operations_can_manage()) with check (tenant_id = public.current_tenant_id());
  drop trigger if exists facility_alerts_set_updated_at on public.facility_alerts;
  create trigger facility_alerts_set_updated_at before update on public.facility_alerts
    for each row execute function public.set_updated_at();
end $$;

revoke insert, update, delete on public.inventory_stock, public.stock_movements from authenticated, anon;

-- ------------------------------------------------ storage: vendor-documents
insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('vendor-documents', 'vendor-documents', false, 10485760, array['image/jpeg', 'image/png', 'image/webp', 'application/pdf'])
on conflict (id) do nothing;

drop policy if exists vendor_documents_storage_select on storage.objects;
create policy vendor_documents_storage_select on storage.objects for select to authenticated
  using (bucket_id = 'vendor-documents' and (storage.foldername(name))[1] = public.current_tenant_id()::text);
drop policy if exists vendor_documents_storage_insert on storage.objects;
create policy vendor_documents_storage_insert on storage.objects for insert to authenticated
  with check (bucket_id = 'vendor-documents' and (storage.foldername(name))[1] = public.current_tenant_id()::text and public.operations_can_manage());
drop policy if exists vendor_documents_storage_delete on storage.objects;
create policy vendor_documents_storage_delete on storage.objects for delete to authenticated
  using (bucket_id = 'vendor-documents' and (storage.foldername(name))[1] = public.current_tenant_id()::text and public.operations_can_manage());
