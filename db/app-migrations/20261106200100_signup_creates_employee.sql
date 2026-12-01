-- Sign-ups get an employee record automatically, so an admin only completes the
-- major details (role, designation, department, pay...) instead of creating the
-- employee from scratch and then linking the login.
--
-- When a login confirms its email (same moment the existing email link runs):
--   1. one matching employee without a login  -> link it (as before);
--   2. several matches                        -> do nothing, an admin decides;
--   3. no match, and the login joined the company by signing up (holds the
--      placeholder "member" role)             -> create a draft employee:
--        status "onboarding", code EMP-0001, EMP-0002..., name and email from
--        the sign-up. The admin finishes it in the onboarding wizard and
--        approves it (employees.approve), exactly like any new hire.
-- Logins an admin created (company in app metadata) already have their employee,
-- and people who started their own workspace aren't employees of someone else's
-- company, so neither gets a draft.
--
-- Draft employees get no role and no access: the login stays a "member" until an
-- admin grants a role, as before.

create or replace function public.employee_for_login(p_user uuid, p_include_staff boolean default false)
returns uuid
language plpgsql
security definer
set search_path = public
as $$
declare
  v_login record;
  v_tenant uuid;
  v_name text;
  v_existing uuid;
  match_id uuid;
  match_count integer;
  v_next integer;
  v_id uuid;
begin
  select u.email, u.email_confirmed_at, u.raw_app_meta_data into v_login from auth.users u where u.id = p_user;
  if not found or v_login.email is null or v_login.email_confirmed_at is null then
    return null;
  end if;

  select id into v_existing from public.employees where user_id = p_user limit 1;
  if v_existing is not null then
    return v_existing;
  end if;

  select tenant_id, nullif(btrim(full_name), '') into v_tenant, v_name from public.profiles where id = p_user;
  if v_tenant is null then
    return null;
  end if;

  select min(id::text)::uuid, count(*) into match_id, match_count
  from public.employees
  where tenant_id = v_tenant
    and user_id is null
    and employment_status not in ('terminated', 'archived')
    and lower(btrim(email)) = lower(btrim(v_login.email));

  if match_count = 1 then
    update public.employees set user_id = p_user where id = match_id;
    return match_id;
  end if;
  if match_count > 1 then
    return null;
  end if;

  if v_login.raw_app_meta_data ->> 'tenant_id' is not null then
    return null;
  end if;
  -- New sign-ups still hold the placeholder "member" role. The one-time catch-up
  -- below also covers older logins whose admin already swapped it for a real
  -- internal role (but not owners, platform admins or external client logins).
  if not exists (select 1 from public.user_roles where user_id = p_user and tenant_id = v_tenant and role = 'member')
     and not (
       p_include_staff
       and exists (
         select 1 from public.user_roles ur
         join public.roles r on r.key = ur.role and (r.tenant_id is null or r.tenant_id = ur.tenant_id)
         where ur.user_id = p_user and ur.tenant_id = v_tenant
           and not r.is_external and ur.role not in ('agency_owner', 'super_admin')
       )
     ) then
    return null;
  end if;

  -- One code sequence per company; the lock keeps two sign-ups from taking the same number.
  perform pg_advisory_xact_lock(hashtextextended('employee_code:' || v_tenant::text, 0));
  select coalesce(max((substring(employee_code from '^EMP-(\d+)$'))::integer), 0) + 1
  into v_next
  from public.employees
  where tenant_id = v_tenant;

  insert into public.employees (tenant_id, user_id, employee_code, full_name, email, employment_status)
  values (v_tenant, p_user, 'EMP-' || lpad(v_next::text, 4, '0'),
    coalesce(v_name, initcap(replace(split_part(v_login.email, '@', 1), '.', ' '))),
    v_login.email, 'onboarding')
  returning id into v_id;
  return v_id;
end;
$$;
revoke all on function public.employee_for_login(uuid, boolean) from public, anon, authenticated;

create or replace function public.link_signup_to_employee()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
begin
  if new.email_confirmed_at is null or new.email is null then
    return new;
  end if;
  if tg_op = 'UPDATE' and old.email_confirmed_at is not null then
    return new;
  end if;

  perform public.employee_for_login(new.id);
  return new;
exception when others then
  -- Linking is a convenience; never block a sign-up or confirmation over it.
  raise warning 'link_signup_to_employee: %', sqlerrm;
  return new;
end;
$$;

-- One-time catch-up for existing logins that never got an employee record
-- (one bad row never stops the rest).
do $$
declare
  r record;
begin
  for r in
    select u.id from auth.users u
    where u.email_confirmed_at is not null
      and not exists (select 1 from public.employees e where e.user_id = u.id)
  loop
    begin
      perform public.employee_for_login(r.id, true);
    exception when others then
      raise warning 'employee_for_login(%): %', r.id, sqlerrm;
    end;
  end loop;
end $$;
