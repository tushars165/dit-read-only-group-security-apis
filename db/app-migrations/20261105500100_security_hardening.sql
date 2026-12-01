-- Security hardening from the 2026-11-05 audit.
--
-- 1. Stored files (incident, site, vendor, vehicle and work-order files) were
--    readable by anyone signed in to the company, including Members with no
--    access and external client users, and writable with any operations
--    ".manage" permission. They now follow the same rules as their table rows:
--    read with internal access, write with the module's permission (officers
--    can still attach files to incidents they report).
-- 2. Linking a login to an employee who already has a role granted that role
--    with only "admin.users"; it now also needs the right to grant that role.
-- 3. Changing the email of an unlinked employee with a role let someone sign up
--    with that address and receive the role. Editing it now needs the same
--    rights as granting the role.
-- 4. Any company owner could turn on "new sign-ups join this company" and
--    capture every future sign-up. Only platform administrators can now.

-- ------------------------------------------------------------ 1. storage
do $$
declare
  b record;
begin
  for b in
    select * from (values
      ('incident-attachments', 'incident_attachments', 'incidents.report', 'incidents.manage'),
      ('site-documents', 'site_documents', 'sites.manage', 'sites.manage'),
      ('vendor-documents', 'vendor_documents', 'vendors.manage', 'vendors.manage'),
      ('vehicle-documents', 'vehicle_documents', 'fleet.manage', 'fleet.manage'),
      ('work-order-attachments', 'wo_attachments', 'facility.manage', 'facility.manage')
    ) as v (bucket, prefix, insert_perm, delete_perm)
  loop
    execute format('drop policy if exists %I on storage.objects', b.prefix || '_storage_select');
    execute format(
      'create policy %I on storage.objects for select to authenticated using (bucket_id = %L and (storage.foldername(name))[1] = public.current_tenant_id()::text and (select public.has_internal_access()))',
      b.prefix || '_storage_select', b.bucket);

    execute format('drop policy if exists %I on storage.objects', b.prefix || '_storage_insert');
    execute format(
      'create policy %I on storage.objects for insert to authenticated with check (bucket_id = %L and (storage.foldername(name))[1] = public.current_tenant_id()::text and (select public.has_permission(%L)))',
      b.prefix || '_storage_insert', b.bucket, b.insert_perm);

    execute format('drop policy if exists %I on storage.objects', b.prefix || '_storage_delete');
    execute format(
      'create policy %I on storage.objects for delete to authenticated using (bucket_id = %L and (storage.foldername(name))[1] = public.current_tenant_id()::text and (select public.has_permission(%L)))',
      b.prefix || '_storage_delete', b.bucket, b.delete_perm);
  end loop;
end $$;

-- ------------------------------------------------- 2 & 3. employee access guard
create or replace function public.employees_access_guard()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
begin
  if new.role_key is not null
     and not exists (
       select 1 from public.roles
       where key = new.role_key and (tenant_id is null or tenant_id = new.tenant_id)
     ) then
    raise exception 'Unknown role "%"', new.role_key using errcode = '23503';
  end if;

  if new.user_id is not null
     and (tg_op = 'INSERT' or new.user_id is distinct from old.user_id)
     and not exists (select 1 from public.profiles where id = new.user_id and tenant_id = new.tenant_id) then
    raise exception 'That login doesn''t belong to this company' using errcode = '23503';
  end if;

  -- Checks apply to people using the app; scripts run without a user (auth.uid() null).
  if auth.uid() is not null then
    if new.user_id is not null
       and (tg_op = 'INSERT' or new.user_id is distinct from old.user_id)
       and not public.has_permission('admin.users') then
      raise exception 'Permission "admin.users" is required to link a login to an employee' using errcode = '42501';
    end if;
    -- Whoever ends up holding the role: a changed role, a newly linked login,
    -- or a changed email that a sign-up will be linked by.
    if new.role_key is not null
       and (tg_op = 'INSERT'
            or new.role_key is distinct from old.role_key
            or (new.user_id is not null and new.user_id is distinct from old.user_id)
            or (new.user_id is null and lower(coalesce(new.email, '')) is distinct from lower(coalesce(old.email, ''))))
       and not (public.has_permission('admin.users') and public.can_grant_role(new.role_key)) then
      raise exception 'You can''t assign the role "%"', new.role_key using errcode = '42501';
    end if;
  end if;
  return new;
end;
$$;

drop trigger if exists employees_access_guard on public.employees;
create trigger employees_access_guard before insert or update of user_id, role_key, email on public.employees
  for each row execute function public.employees_access_guard();

-- ------------------------------------------------------ 4. sign-up company
create or replace function public.tenants_signup_guard()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
begin
  if auth.uid() is not null
     and new.accepts_signups is distinct from old.accepts_signups
     and not public.has_permission('platform.companies') then
    raise exception 'Only platform administrators can choose which company new sign-ups join' using errcode = '42501';
  end if;
  return new;
end;
$$;

drop trigger if exists tenants_signup_guard on public.tenants;
create trigger tenants_signup_guard before update of accepts_signups on public.tenants
  for each row execute function public.tenants_signup_guard();

notify pgrst, 'reload schema';
