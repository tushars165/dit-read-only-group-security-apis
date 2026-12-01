-- Minimal sign-up provisioning: when a new auth user is created, give them
-- their own tenant and an 'owner' role. This is the simplest possible
-- "sign up creates your workspace" model — good enough to unblock
-- development; a real invite-to-existing-tenant flow is a later,
-- shared (Developer A + B) decision.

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

  insert into public.profiles (id, tenant_id, full_name)
    values (new.id, new_tenant_id, new.raw_user_meta_data ->> 'full_name');

  insert into public.user_roles (tenant_id, user_id, role)
    values (new_tenant_id, new.id, 'owner');

  return new;
end;
$$;

drop trigger if exists on_auth_user_created on auth.users;
create trigger on_auth_user_created
  after insert on auth.users
  for each row execute function public.handle_new_user();
