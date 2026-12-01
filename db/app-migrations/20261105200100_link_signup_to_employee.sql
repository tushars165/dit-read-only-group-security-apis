-- A new login is linked to its employee record by email, so someone an admin
-- has already added as an employee gets that employee's role on sign-up
-- (employees_apply_role grants it and drops the placeholder member role).
-- Only once the email is confirmed: linking on an unconfirmed address would let
-- anyone claim an employee's access by signing up with their email.
-- Only an unambiguous match: one active employee in the login's company with
-- that email and no login yet. Anything else is left for an admin to link.

create or replace function public.link_signup_to_employee()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
declare
  login_tenant uuid;
  match_id uuid;
  match_count integer;
begin
  if new.email_confirmed_at is null or new.email is null then
    return new;
  end if;
  if tg_op = 'UPDATE' and old.email_confirmed_at is not null then
    return new;
  end if;
  if exists (select 1 from public.employees where user_id = new.id) then
    return new;
  end if;

  select tenant_id into login_tenant from public.profiles where id = new.id;
  if login_tenant is null then
    return new;
  end if;

  select min(id::text)::uuid, count(*) into match_id, match_count
  from public.employees
  where tenant_id = login_tenant
    and user_id is null
    and employment_status not in ('terminated', 'archived')
    and lower(btrim(email)) = lower(btrim(new.email));

  if match_count = 1 then
    update public.employees set user_id = new.id where id = match_id;
  end if;
  return new;
exception when others then
  -- Linking is a convenience; never block a sign-up or confirmation over it.
  raise warning 'link_signup_to_employee: %', sqlerrm;
  return new;
end;
$$;

-- Named to sort after on_auth_user_created, which creates the profile first.
drop trigger if exists on_auth_user_link_employee on auth.users;
create trigger on_auth_user_link_employee
  after insert or update of email_confirmed_at on auth.users
  for each row execute function public.link_signup_to_employee();
