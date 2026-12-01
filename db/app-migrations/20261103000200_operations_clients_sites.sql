-- Phase 2 (Developer B): clients, sites and facility hierarchy.
-- Depends on: 20261103000100_operations_foundation.sql and the shared identity tables.
--
-- Tenant integrity: every child references its parent with a composite (id, tenant_id) key, so a row
-- can never point at a parent from another tenant even if the client sends the wrong ids.

-- Single place that decides who may create/edit/delete operations data.
-- Currently any tenant member; tighten here once role names are agreed with Developer A.
create or replace function public.operations_can_manage()
returns boolean
language plpgsql
stable
security definer
set search_path = public
as $$
begin
  return public.current_tenant_id() is not null;
end;
$$;
revoke all on function public.operations_can_manage() from public, anon;
grant execute on function public.operations_can_manage() to authenticated;

-- ---------------------------------------------------------------- clients
create table if not exists public.clients (
  id uuid primary key default gen_random_uuid(),
  tenant_id uuid not null default public.current_tenant_id() references public.tenants (id),
  name text not null check (length(btrim(name)) > 0),
  code text,
  industry text,
  status text not null default 'active' check (status in ('prospect', 'active', 'inactive')),
  email text,
  phone text,
  website text,
  address_line1 text,
  address_line2 text,
  city text,
  state text,
  postal_code text,
  country text,
  notes text,
  created_by uuid default auth.uid(),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  deleted_at timestamptz,
  unique (id, tenant_id)
);
create unique index if not exists clients_tenant_code_uidx
  on public.clients (tenant_id, lower(code)) where code is not null and deleted_at is null;
create index if not exists clients_tenant_name_idx on public.clients (tenant_id, lower(name));

create table if not exists public.client_contacts (
  id uuid primary key default gen_random_uuid(),
  tenant_id uuid not null default public.current_tenant_id() references public.tenants (id),
  client_id uuid not null,
  name text not null check (length(btrim(name)) > 0),
  job_title text,
  email text,
  phone text,
  is_primary boolean not null default false,
  created_by uuid default auth.uid(),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  deleted_at timestamptz,
  unique (id, tenant_id),
  foreign key (client_id, tenant_id) references public.clients (id, tenant_id)
);
create index if not exists client_contacts_client_idx on public.client_contacts (tenant_id, client_id);

-- ------------------------------------------------------------------ sites
create table if not exists public.sites (
  id uuid primary key default gen_random_uuid(),
  tenant_id uuid not null default public.current_tenant_id() references public.tenants (id),
  client_id uuid not null,
  branch_id uuid references public.branches (id),
  name text not null check (length(btrim(name)) > 0),
  code text,
  facility_type text,
  status text not null default 'active' check (status in ('setup', 'active', 'inactive', 'closed')),
  address_line1 text,
  address_line2 text,
  city text,
  state text,
  postal_code text,
  country text,
  latitude numeric(9, 6) check (latitude between -90 and 90),
  longitude numeric(9, 6) check (longitude between -180 and 180),
  geofence_radius_m integer check (geofence_radius_m is null or geofence_radius_m > 0),
  operating_hours text,
  security_requirements text,
  notes text,
  created_by uuid default auth.uid(),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  deleted_at timestamptz,
  unique (id, tenant_id),
  foreign key (client_id, tenant_id) references public.clients (id, tenant_id),
  check ((latitude is null) = (longitude is null))
);
create unique index if not exists sites_tenant_code_uidx
  on public.sites (tenant_id, lower(code)) where code is not null and deleted_at is null;
create index if not exists sites_tenant_client_idx on public.sites (tenant_id, client_id);
create index if not exists sites_tenant_name_idx on public.sites (tenant_id, lower(name));

create table if not exists public.site_contacts (
  id uuid primary key default gen_random_uuid(),
  tenant_id uuid not null default public.current_tenant_id() references public.tenants (id),
  site_id uuid not null,
  name text not null check (length(btrim(name)) > 0),
  job_title text,
  email text,
  phone text,
  is_primary boolean not null default false,
  created_by uuid default auth.uid(),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  deleted_at timestamptz,
  unique (id, tenant_id),
  foreign key (site_id, tenant_id) references public.sites (id, tenant_id)
);
create index if not exists site_contacts_site_idx on public.site_contacts (tenant_id, site_id);

-- ------------------------------------------- buildings > floors > zones
create table if not exists public.buildings (
  id uuid primary key default gen_random_uuid(),
  tenant_id uuid not null default public.current_tenant_id() references public.tenants (id),
  site_id uuid not null,
  name text not null check (length(btrim(name)) > 0),
  code text,
  notes text,
  created_by uuid default auth.uid(),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  deleted_at timestamptz,
  unique (id, tenant_id),
  foreign key (site_id, tenant_id) references public.sites (id, tenant_id)
);
create index if not exists buildings_site_idx on public.buildings (tenant_id, site_id);

create table if not exists public.floors (
  id uuid primary key default gen_random_uuid(),
  tenant_id uuid not null default public.current_tenant_id() references public.tenants (id),
  building_id uuid not null,
  name text not null check (length(btrim(name)) > 0),
  level integer,
  notes text,
  created_by uuid default auth.uid(),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  deleted_at timestamptz,
  unique (id, tenant_id),
  foreign key (building_id, tenant_id) references public.buildings (id, tenant_id)
);
create index if not exists floors_building_idx on public.floors (tenant_id, building_id);

create table if not exists public.zones (
  id uuid primary key default gen_random_uuid(),
  tenant_id uuid not null default public.current_tenant_id() references public.tenants (id),
  floor_id uuid not null,
  name text not null check (length(btrim(name)) > 0),
  zone_type text,
  notes text,
  created_by uuid default auth.uid(),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  deleted_at timestamptz,
  unique (id, tenant_id),
  foreign key (floor_id, tenant_id) references public.floors (id, tenant_id)
);
create index if not exists zones_floor_idx on public.zones (tenant_id, floor_id);

-- -------------------------------------------------------- site documents
create table if not exists public.site_documents (
  id uuid primary key default gen_random_uuid(),
  tenant_id uuid not null default public.current_tenant_id() references public.tenants (id),
  site_id uuid not null,
  name text not null check (length(btrim(name)) > 0),
  document_type text,
  storage_path text not null,
  mime_type text,
  size_bytes bigint check (size_bytes is null or size_bytes >= 0),
  created_by uuid default auth.uid(),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  deleted_at timestamptz,
  unique (id, tenant_id),
  foreign key (site_id, tenant_id) references public.sites (id, tenant_id)
);
create index if not exists site_documents_site_idx on public.site_documents (tenant_id, site_id);

-- ------------------------------------- RLS, updated_at and audit triggers
do $$
declare
  t text;
begin
  foreach t in array array[
    'clients', 'client_contacts', 'sites', 'site_contacts',
    'buildings', 'floors', 'zones', 'site_documents'
  ] loop
    execute format('alter table public.%I enable row level security', t);

    execute format('drop policy if exists %I on public.%I', t || '_select', t);
    execute format(
      'create policy %I on public.%I for select to authenticated using (tenant_id = public.current_tenant_id())',
      t || '_select', t);

    execute format('drop policy if exists %I on public.%I', t || '_insert', t);
    execute format(
      'create policy %I on public.%I for insert to authenticated with check (tenant_id = public.current_tenant_id() and public.operations_can_manage())',
      t || '_insert', t);

    execute format('drop policy if exists %I on public.%I', t || '_update', t);
    execute format(
      'create policy %I on public.%I for update to authenticated using (tenant_id = public.current_tenant_id() and public.operations_can_manage()) with check (tenant_id = public.current_tenant_id())',
      t || '_update', t);

    execute format('drop policy if exists %I on public.%I', t || '_delete', t);
    execute format(
      'create policy %I on public.%I for delete to authenticated using (tenant_id = public.current_tenant_id() and public.operations_can_manage())',
      t || '_delete', t);

    execute format('drop trigger if exists %I on public.%I', t || '_set_updated_at', t);
    execute format(
      'create trigger %I before update on public.%I for each row execute function public.set_updated_at()',
      t || '_set_updated_at', t);

    execute format('drop trigger if exists %I on public.%I', t || '_audit', t);
    execute format(
      'create trigger %I after insert or update or delete on public.%I for each row execute function public.operations_audit_trigger()',
      t || '_audit', t);
  end loop;
end $$;

-- ------------------------------------------------ storage: site-documents
-- Private bucket; objects live under "<tenant_id>/<site_id>/<file>".
insert into storage.buckets (id, name, public)
values ('site-documents', 'site-documents', false)
on conflict (id) do nothing;

drop policy if exists site_documents_storage_select on storage.objects;
create policy site_documents_storage_select on storage.objects
  for select to authenticated
  using (bucket_id = 'site-documents' and (storage.foldername(name))[1] = public.current_tenant_id()::text);

drop policy if exists site_documents_storage_insert on storage.objects;
create policy site_documents_storage_insert on storage.objects
  for insert to authenticated
  with check (bucket_id = 'site-documents' and (storage.foldername(name))[1] = public.current_tenant_id()::text and public.operations_can_manage());

drop policy if exists site_documents_storage_delete on storage.objects;
create policy site_documents_storage_delete on storage.objects
  for delete to authenticated
  using (bucket_id = 'site-documents' and (storage.foldername(name))[1] = public.current_tenant_id()::text and public.operations_can_manage());
