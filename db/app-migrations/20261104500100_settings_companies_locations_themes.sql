-- Settings: company profile (formats, time zone, domain, logo, contact,
-- default location, theme), company locations, themes, and multiple
-- companies for super admins.

-- ---------------------------------------------------------------------------
-- Permissions. platform.* is never implied by '*': an agency owner holds '*'
-- within their company but must not be able to create companies or hand out
-- super admin.
-- ---------------------------------------------------------------------------

insert into public.permissions (key, module, description) values
  ('settings.manage', 'settings', 'Edit company settings, locations and themes'),
  ('platform.companies', 'platform', 'Create companies and switch between them (super admin)')
on conflict (key) do update set module = excluded.module, description = excluded.description;

create or replace function public.has_permission(p_permission text)
returns boolean
language sql
stable
security definer
set search_path = public
as $$
  select exists (
    select 1 from public.my_permissions() g (permission)
    where g.permission in (
        p_permission,
        split_part(p_permission, '.', 1) || '.*',
        '*.' || split_part(p_permission, '.', 2)
      )
      or (g.permission = '*' and p_permission not like 'platform.%')
  )
$$;

insert into public.role_permissions (role_id, permission)
select id, 'platform.*' from public.roles where tenant_id is null and key = 'super_admin'
on conflict do nothing;

-- ---------------------------------------------------------------------------
-- Themes
-- ---------------------------------------------------------------------------

create table if not exists public.themes (
  id uuid primary key default gen_random_uuid(),
  tenant_id uuid not null default public.current_tenant_id() references public.tenants (id) on delete cascade,
  name text not null check (length(btrim(name)) > 0),
  primary_color text not null check (primary_color ~ '^#[0-9a-fA-F]{6}$'),
  radius_rem numeric(3, 2) not null default 0.375 check (radius_rem between 0 and 1.5),
  default_mode text not null default 'system' check (default_mode in ('light', 'dark', 'system')),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  unique (tenant_id, name)
);

create or replace function public.seed_themes(p_tenant uuid)
returns uuid
language plpgsql
security definer
set search_path = public
as $$
declare
  v_id uuid;
begin
  insert into public.themes (tenant_id, name, primary_color, default_mode)
  values (p_tenant, 'Phoenix Blue', '#3874ff', 'system'), (p_tenant, 'DITS Amber', '#f2a83b', 'dark')
  on conflict (tenant_id, name) do nothing;
  select id into v_id from public.themes where tenant_id = p_tenant and name = 'Phoenix Blue';
  return v_id;
end;
$$;

revoke all on function public.seed_themes(uuid) from public, anon, authenticated;

-- ---------------------------------------------------------------------------
-- Locations: the existing (unused) branches table becomes company locations
-- (head office, branches, control rooms…). sites.branch_id already points here.
-- ---------------------------------------------------------------------------

alter table public.branches
  add column if not exists location_type text not null default 'branch',
  add column if not exists address_line1 text,
  add column if not exists address_line2 text,
  add column if not exists city text,
  add column if not exists state text,
  add column if not exists postal_code text,
  add column if not exists country text,
  add column if not exists latitude numeric(9, 6),
  add column if not exists longitude numeric(9, 6),
  add column if not exists phone text,
  add column if not exists is_active boolean not null default true,
  add column if not exists updated_at timestamptz not null default now(),
  add column if not exists deleted_at timestamptz;
alter table public.branches alter column tenant_id set default public.current_tenant_id();
alter table public.branches drop constraint if exists branches_location_type_check;
alter table public.branches add constraint branches_location_type_check
  check (location_type in ('head_office', 'branch', 'regional_office', 'control_room', 'warehouse', 'training_centre', 'other'));
alter table public.branches drop constraint if exists branches_coords_check;
alter table public.branches add constraint branches_coords_check check (
  (latitude is null) = (longitude is null)
  and (latitude is null or latitude between -90 and 90)
  and (longitude is null or longitude between -180 and 180)
);
alter table public.branches drop constraint if exists branches_name_check;
alter table public.branches add constraint branches_name_check check (length(btrim(name)) > 0);

-- ---------------------------------------------------------------------------
-- Company profile on tenants
-- ---------------------------------------------------------------------------

alter table public.tenants
  add column if not exists domain text,
  add column if not exists logo_path text,
  add column if not exists date_format text not null default 'DD/MM/YYYY',
  add column if not exists time_format text not null default '24h',
  add column if not exists default_location_id uuid references public.branches (id) on delete set null,
  add column if not exists theme_id uuid references public.themes (id) on delete set null,
  add column if not exists address_line1 text,
  add column if not exists address_line2 text,
  add column if not exists city text,
  add column if not exists state text,
  add column if not exists postal_code text,
  add column if not exists country text,
  add column if not exists owner_name text,
  add column if not exists owner_phone text,
  add column if not exists owner_email text,
  add column if not exists updated_at timestamptz not null default now();

alter table public.tenants drop constraint if exists tenants_date_format_check;
alter table public.tenants add constraint tenants_date_format_check
  check (date_format in ('DD/MM/YYYY', 'MM/DD/YYYY', 'YYYY-MM-DD', 'DD-MM-YYYY', 'DD MMM YYYY', 'MMM D, YYYY'));
alter table public.tenants drop constraint if exists tenants_time_format_check;
alter table public.tenants add constraint tenants_time_format_check check (time_format in ('24h', '12h'));
alter table public.tenants drop constraint if exists tenants_domain_check;
alter table public.tenants add constraint tenants_domain_check
  check (domain is null or domain ~ '^([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z]{2,}$');
alter table public.tenants drop constraint if exists tenants_name_check;
alter table public.tenants add constraint tenants_name_check check (length(btrim(name)) > 0);
create unique index if not exists tenants_domain_idx on public.tenants (domain) where domain is not null;

-- The default location and theme must belong to the same company.
create or replace function public.tenants_validate_refs()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
begin
  if new.default_location_id is not null
     and not exists (select 1 from public.branches where id = new.default_location_id and tenant_id = new.id and deleted_at is null) then
    raise exception 'Default location must be one of this company''s locations' using errcode = '23514';
  end if;
  if new.theme_id is not null and not exists (select 1 from public.themes where id = new.theme_id and tenant_id = new.id) then
    raise exception 'Theme must belong to this company' using errcode = '23514';
  end if;
  return new;
end;
$$;

drop trigger if exists tenants_validate_refs on public.tenants;
create trigger tenants_validate_refs before insert or update of default_location_id, theme_id on public.tenants
  for each row execute function public.tenants_validate_refs();
drop trigger if exists tenants_updated_at on public.tenants;
create trigger tenants_updated_at before update on public.tenants
  for each row execute function public.set_updated_at();

-- Existing companies get the two starter themes; Phoenix Blue is the current look.
do $$
declare
  t record;
  v_theme uuid;
begin
  for t in select id from public.tenants loop
    v_theme := public.seed_themes(t.id);
    update public.tenants set theme_id = coalesce(theme_id, v_theme) where id = t.id;
  end loop;
end $$;

-- ---------------------------------------------------------------------------
-- Companies (super admin)
-- ---------------------------------------------------------------------------

-- Companies the caller has an active role in.
create or replace function public.my_companies()
returns table (id uuid, name text, logo_path text, is_current boolean, roles text[])
language sql
stable
security definer
set search_path = public
as $$
  select t.id, t.name, t.logo_path, t.id = public.current_tenant_id(), array_agg(ur.role order by ur.role)
  from public.user_roles ur
  join public.tenants t on t.id = ur.tenant_id
  where ur.user_id = auth.uid()
    and (ur.valid_from is null or ur.valid_from <= now())
    and (ur.valid_until is null or ur.valid_until > now())
  group by t.id
  order by t.name
$$;

create or replace function public.create_company(p_name text, p_timezone text default 'UTC')
returns uuid
language plpgsql
security definer
set search_path = public
as $$
declare
  v_tenant uuid;
  v_theme uuid;
begin
  if not public.has_permission('platform.companies') then
    raise exception 'Only a super admin can create companies' using errcode = '42501';
  end if;
  if coalesce(btrim(p_name), '') = '' then
    raise exception 'Company name is required' using errcode = '23514';
  end if;
  insert into public.tenants (name, timezone) values (btrim(p_name), coalesce(nullif(p_timezone, ''), 'UTC'))
    returning id into v_tenant;
  perform public.seed_license_types(v_tenant);
  v_theme := public.seed_themes(v_tenant);
  update public.tenants set theme_id = v_theme where id = v_tenant;
  -- The creator administers the new company as its super admin.
  insert into public.user_roles (tenant_id, user_id, role, granted_by) values (v_tenant, auth.uid(), 'super_admin', auth.uid());
  return v_tenant;
end;
$$;

-- Make another company the active one (all data access follows it).
create or replace function public.switch_company(p_tenant uuid)
returns void
language plpgsql
security definer
set search_path = public
as $$
begin
  if not exists (
    select 1 from public.user_roles ur
    where ur.user_id = auth.uid() and ur.tenant_id = p_tenant
      and (ur.valid_from is null or ur.valid_from <= now())
      and (ur.valid_until is null or ur.valid_until > now())
  ) then
    raise exception 'You don''t have access to that company' using errcode = '42501';
  end if;
  update public.profiles set tenant_id = p_tenant where id = auth.uid();
end;
$$;

revoke all on function public.my_companies() from public, anon;
revoke all on function public.create_company(text, text) from public, anon;
revoke all on function public.switch_company(uuid) from public, anon;
grant execute on function public.my_companies() to authenticated;
grant execute on function public.create_company(text, text) to authenticated;
grant execute on function public.switch_company(uuid) to authenticated;

-- New sign-ups get starter themes as well.
create or replace function public.handle_new_user()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
declare
  new_tenant_id uuid;
begin
  insert into public.tenants (name) values (coalesce(new.email, 'New workspace'))
    returning id into new_tenant_id;

  insert into public.profiles (id, tenant_id, full_name, email)
    values (new.id, new_tenant_id, new.raw_user_meta_data ->> 'full_name', new.email);

  insert into public.user_roles (tenant_id, user_id, role)
    values (new_tenant_id, new.id, 'agency_owner');

  perform public.seed_license_types(new_tenant_id);
  update public.tenants set theme_id = public.seed_themes(new_tenant_id) where id = new_tenant_id;

  return new;
end;
$$;

-- ---------------------------------------------------------------------------
-- RLS
-- ---------------------------------------------------------------------------

drop policy if exists "tenant admins update their tenant" on public.tenants;
create policy "tenant admins update their tenant" on public.tenants for update to authenticated
  using (id = public.current_tenant_id() and (select public.has_permission('settings.manage')))
  with check (id = public.current_tenant_id());

alter table public.themes enable row level security;
drop policy if exists themes_select on public.themes;
create policy themes_select on public.themes for select to authenticated
  using (tenant_id = public.current_tenant_id());
drop policy if exists themes_write on public.themes;
create policy themes_write on public.themes for all to authenticated
  using (tenant_id = public.current_tenant_id() and (select public.has_permission('settings.manage')))
  with check (tenant_id = public.current_tenant_id() and (select public.has_permission('settings.manage')));

drop policy if exists "tenant members can read their branches" on public.branches;
drop policy if exists branches_select on public.branches;
create policy branches_select on public.branches for select to authenticated
  using (tenant_id = public.current_tenant_id() and (select public.has_internal_access()));
drop policy if exists branches_write on public.branches;
create policy branches_write on public.branches for all to authenticated
  using (tenant_id = public.current_tenant_id() and (select public.has_permission('settings.manage')))
  with check (tenant_id = public.current_tenant_id() and (select public.has_permission('settings.manage')));

do $$
declare
  t text;
begin
  foreach t in array array['themes', 'branches'] loop
    execute format('drop trigger if exists %I on public.%I', t || '_audit', t);
    execute format('create trigger %I after insert or update or delete on public.%I for each row execute function public.operations_audit_trigger()', t || '_audit', t);
    execute format('drop trigger if exists %I on public.%I', t || '_updated_at', t);
    execute format('create trigger %I before update on public.%I for each row execute function public.set_updated_at()', t || '_updated_at', t);
  end loop;
end $$;

-- Logos: private bucket, <tenant>/<file>; any member can view, settings managers upload.
insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('company-assets', 'company-assets', false, 2097152, array['image/png', 'image/jpeg', 'image/webp'])
on conflict (id) do nothing;

drop policy if exists company_assets_select on storage.objects;
create policy company_assets_select on storage.objects for select to authenticated
  using (bucket_id = 'company-assets' and (storage.foldername(name))[1] = public.current_tenant_id()::text);
drop policy if exists company_assets_insert on storage.objects;
create policy company_assets_insert on storage.objects for insert to authenticated
  with check (bucket_id = 'company-assets' and (storage.foldername(name))[1] = public.current_tenant_id()::text
    and public.has_permission('settings.manage'));
drop policy if exists company_assets_delete on storage.objects;
create policy company_assets_delete on storage.objects for delete to authenticated
  using (bucket_id = 'company-assets' and (storage.foldername(name))[1] = public.current_tenant_id()::text
    and public.has_permission('settings.manage'));
