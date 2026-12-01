-- Site setup wizard: owners with ownership share, weekly work timings, and
-- photos / typed documents with expiry on the existing site_documents table.

alter table public.sites add column if not exists setup_step int not null default 1;

-- ---------------------------------------------------------------------------
-- Owners (an owner can be a person or an organisation; shares can't exceed 100%)
-- ---------------------------------------------------------------------------

create table if not exists public.site_owners (
  id uuid primary key default gen_random_uuid(),
  tenant_id uuid not null default public.current_tenant_id() references public.tenants (id),
  site_id uuid not null,
  owner_name text not null check (length(btrim(owner_name)) > 0),
  owner_type text not null default 'individual'
    check (owner_type in ('individual', 'company', 'partnership', 'trust', 'government', 'other')),
  ownership_percent numeric(5, 2) not null check (ownership_percent > 0 and ownership_percent <= 100),
  contact_phone text,
  contact_email text,
  notes text,
  created_by uuid default auth.uid(),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  foreign key (site_id, tenant_id) references public.sites (id, tenant_id) on delete cascade
);

create index if not exists site_owners_site_idx on public.site_owners (site_id);

create or replace function public.site_owners_total_check()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
declare
  v_total numeric;
begin
  select coalesce(sum(ownership_percent), 0) into v_total
  from public.site_owners where site_id = new.site_id and id <> new.id;
  if v_total + new.ownership_percent > 100 then
    raise exception 'Ownership would total % percent. Shares for a site can''t exceed 100 percent.', v_total + new.ownership_percent
      using errcode = '23514';
  end if;
  return new;
end;
$$;

drop trigger if exists site_owners_total_check on public.site_owners;
create trigger site_owners_total_check before insert or update of ownership_percent, site_id on public.site_owners
  for each row execute function public.site_owners_total_check();

-- ---------------------------------------------------------------------------
-- Work timings: one row per weekday (1 = Monday … 7 = Sunday, ISO)
-- ---------------------------------------------------------------------------

create table if not exists public.site_operating_hours (
  id uuid primary key default gen_random_uuid(),
  tenant_id uuid not null default public.current_tenant_id() references public.tenants (id),
  site_id uuid not null,
  day_of_week int not null check (day_of_week between 1 and 7),
  is_closed boolean not null default false,
  is_24h boolean not null default false,
  opens_at time,
  closes_at time,
  updated_at timestamptz not null default now(),
  unique (site_id, day_of_week),
  foreign key (site_id, tenant_id) references public.sites (id, tenant_id) on delete cascade,
  check (not (is_closed and is_24h)),
  -- Closed / 24h days have no times; other days need both (closing before opening = overnight).
  check ((is_closed or is_24h) = (opens_at is null and closes_at is null)),
  check ((opens_at is null) = (closes_at is null)),
  check (opens_at is null or opens_at <> closes_at)
);

-- ---------------------------------------------------------------------------
-- Photos and typed documents on site_documents
-- ---------------------------------------------------------------------------

alter table public.site_documents
  add column if not exists category text not null default 'document',
  add column if not exists caption text,
  add column if not exists issue_date date,
  add column if not exists expiry_date date;
alter table public.site_documents drop constraint if exists site_documents_category_check;
alter table public.site_documents add constraint site_documents_category_check check (category in ('document', 'photo'));
alter table public.site_documents drop constraint if exists site_documents_dates_check;
alter table public.site_documents add constraint site_documents_dates_check
  check (expiry_date is null or issue_date is null or expiry_date >= issue_date);

-- ---------------------------------------------------------------------------
-- RLS, audit, timestamps (same rules as other site data: sites.manage writes)
-- ---------------------------------------------------------------------------

alter table public.site_owners enable row level security;
alter table public.site_operating_hours enable row level security;

do $$
declare
  t text;
begin
  foreach t in array array['site_owners', 'site_operating_hours'] loop
    execute format('drop policy if exists %I on public.%I', t || '_select', t);
    execute format('drop policy if exists %I on public.%I', t || '_insert', t);
    execute format('drop policy if exists %I on public.%I', t || '_update', t);
    execute format('drop policy if exists %I on public.%I', t || '_delete', t);
    execute format('create policy %I on public.%I for select to authenticated using (tenant_id = public.current_tenant_id() and (select public.has_internal_access()))', t || '_select', t);
    execute format('create policy %I on public.%I for insert to authenticated with check (tenant_id = public.current_tenant_id() and (select public.has_permission(''sites.manage'')))', t || '_insert', t);
    execute format('create policy %I on public.%I for update to authenticated using (tenant_id = public.current_tenant_id() and (select public.has_permission(''sites.manage''))) with check (tenant_id = public.current_tenant_id())', t || '_update', t);
    execute format('create policy %I on public.%I for delete to authenticated using (tenant_id = public.current_tenant_id() and (select public.has_permission(''sites.manage'')))', t || '_delete', t);
    execute format('drop trigger if exists %I on public.%I', t || '_audit', t);
    execute format('create trigger %I after insert or update or delete on public.%I for each row execute function public.operations_audit_trigger()', t || '_audit', t);
    execute format('drop trigger if exists %I on public.%I', t || '_updated_at', t);
    execute format('create trigger %I before update on public.%I for each row execute function public.set_updated_at()', t || '_updated_at', t);
  end loop;
end $$;
