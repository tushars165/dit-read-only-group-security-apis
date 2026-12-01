-- Logins created by an admin for an employee (create-employee-login Edge
-- Function) join the employee's company. The function puts the company in
-- the account's app metadata, which only the service role can set; ordinary
-- sign-ups can't, so they keep the rules from 20261104700100.

create or replace function public.handle_new_user()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
declare
  signup_tenant uuid;
  new_tenant_id uuid;
begin
  select id into signup_tenant from public.tenants
  where id::text = new.raw_app_meta_data ->> 'tenant_id';

  if signup_tenant is null then
    select id into signup_tenant from public.tenants where accepts_signups limit 1;
  end if;

  if signup_tenant is not null then
    insert into public.profiles (id, tenant_id, full_name, email)
      values (new.id, signup_tenant, nullif(btrim(new.raw_user_meta_data ->> 'full_name'), ''), new.email);
    insert into public.user_roles (tenant_id, user_id, role)
      values (signup_tenant, new.id, 'member');
    return new;
  end if;

  -- No company takes sign-ups: the person starts their own workspace as owner.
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
