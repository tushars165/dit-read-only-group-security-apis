-- Shared identity & tenancy foundation.
--
-- This file is a SHARED contract between the workforce and operations
-- modules (see src/modules/workforce and src/modules/operations). It is
-- proposed here as a starting point so the workforce module has something
-- to build against; ratify/adjust it together before relying on it for
-- anything beyond local development.
--
-- Every tenant-owned table created by either module must have a
-- `tenant_id uuid references public.tenants(id)` column and a Row Level
-- Security policy that checks it via public.current_tenant_id().

create extension if not exists pgcrypto;

create table if not exists public.tenants (
  id uuid primary key default gen_random_uuid(),
  name text not null,
  created_at timestamptz not null default now()
);

create table if not exists public.organizations (
  id uuid primary key default gen_random_uuid(),
  tenant_id uuid not null references public.tenants(id) on delete cascade,
  name text not null,
  created_at timestamptz not null default now()
);

create table if not exists public.branches (
  id uuid primary key default gen_random_uuid(),
  tenant_id uuid not null references public.tenants(id) on delete cascade,
  organization_id uuid references public.organizations(id) on delete set null,
  name text not null,
  created_at timestamptz not null default now()
);

-- One row per authenticated user, mirroring auth.users.
create table if not exists public.profiles (
  id uuid primary key references auth.users(id) on delete cascade,
  tenant_id uuid not null references public.tenants(id) on delete cascade,
  full_name text,
  created_at timestamptz not null default now()
);

create table if not exists public.user_roles (
  id uuid primary key default gen_random_uuid(),
  tenant_id uuid not null references public.tenants(id) on delete cascade,
  user_id uuid not null references auth.users(id) on delete cascade,
  role text not null,
  created_at timestamptz not null default now(),
  unique (tenant_id, user_id, role)
);

-- Returns the tenant of the currently authenticated user. Used by every
-- feature-table RLS policy instead of trusting a client-supplied tenant_id.
create or replace function public.current_tenant_id()
returns uuid
language sql
stable
security definer
set search_path = public
as $$
  select tenant_id from public.profiles where id = auth.uid()
$$;

-- Shared BEFORE UPDATE trigger function — both the workforce and operations
-- schemas attach this to their own tables' `updated_at` columns.
create or replace function public.set_updated_at()
returns trigger
language plpgsql
as $$
begin
  new.updated_at = now();
  return new;
end;
$$;

alter table public.tenants enable row level security;
alter table public.organizations enable row level security;
alter table public.branches enable row level security;
alter table public.profiles enable row level security;
alter table public.user_roles enable row level security;

create policy "tenant members can read their tenant" on public.tenants
  for select using (id = public.current_tenant_id());

create policy "tenant members can read their organizations" on public.organizations
  for select using (tenant_id = public.current_tenant_id());

create policy "tenant members can read their branches" on public.branches
  for select using (tenant_id = public.current_tenant_id());

create policy "users can read their own profile" on public.profiles
  for select using (id = auth.uid());

create policy "tenant members can read tenant roles" on public.user_roles
  for select using (tenant_id = public.current_tenant_id());
