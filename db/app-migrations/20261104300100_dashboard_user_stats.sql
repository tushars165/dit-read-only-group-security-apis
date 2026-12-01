-- Aggregate sign-in activity for the dashboard. auth.users isn't readable
-- from the browser, so this returns counts only (no emails or ids), and only
-- to people who can manage users.
create or replace function public.workspace_user_stats()
returns jsonb
language plpgsql
stable
security definer
set search_path = public
as $$
declare
  v_result jsonb;
begin
  if not public.has_permission('admin.users') then
    raise exception 'Permission "admin.users" is required' using errcode = '42501';
  end if;
  select jsonb_build_object(
    'total', count(*),
    'signed_in_7d', count(*) filter (where u.last_sign_in_at > now() - interval '7 days'),
    'signed_in_30d', count(*) filter (where u.last_sign_in_at > now() - interval '30 days'),
    'never_signed_in', count(*) filter (where u.last_sign_in_at is null)
  ) into v_result
  from public.profiles p
  join auth.users u on u.id = p.id
  where p.tenant_id = public.current_tenant_id();
  return v_result;
end;
$$;

revoke all on function public.workspace_user_stats() from public, anon;
grant execute on function public.workspace_user_stats() to authenticated;
