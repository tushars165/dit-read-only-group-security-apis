-- Sign-up form now collects the company name; use it for the new workspace
-- (tenant) name, falling back to the email as before.
create or replace function public.handle_new_user()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
declare
  new_tenant_id uuid;
begin
  insert into public.tenants (name)
    values (coalesce(nullif(btrim(new.raw_user_meta_data ->> 'company_name'), ''), new.email, 'New workspace'))
    returning id into new_tenant_id;

  insert into public.profiles (id, tenant_id, full_name, email)
    values (new.id, new_tenant_id, nullif(btrim(new.raw_user_meta_data ->> 'full_name'), ''), new.email);

  insert into public.user_roles (tenant_id, user_id, role)
    values (new_tenant_id, new.id, 'agency_owner');

  perform public.seed_license_types(new_tenant_id);
  update public.tenants set theme_id = public.seed_themes(new_tenant_id) where id = new_tenant_id;

  return new;
end;
$$;
