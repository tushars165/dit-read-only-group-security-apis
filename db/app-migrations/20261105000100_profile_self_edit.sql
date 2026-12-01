-- Profile page: a few more personal fields, and a safe way for a user to edit their own profile.
-- profiles has no client UPDATE policy on purpose (tenant_id must never be user-editable), so edits go
-- through this function, which can only touch the caller's own row and only these columns.

alter table public.profiles add column if not exists phone text;
alter table public.profiles add column if not exists job_title text;

alter table public.profiles drop constraint if exists profiles_profile_fields_check;
alter table public.profiles add constraint profiles_profile_fields_check check (
  char_length(coalesce(full_name, '')) <= 120
  and char_length(coalesce(phone, '')) <= 40
  and char_length(coalesce(job_title, '')) <= 120
);

create or replace function public.update_my_profile(p_full_name text, p_phone text, p_job_title text)
returns public.profiles
language plpgsql
security definer
set search_path = public
as $$
declare
  result public.profiles;
begin
  if auth.uid() is null then
    raise exception 'Not signed in' using errcode = '28000';
  end if;
  if nullif(btrim(p_full_name), '') is null then
    raise exception 'Full name is required' using errcode = '22023';
  end if;

  update public.profiles
     set full_name = btrim(p_full_name),
         phone = nullif(btrim(p_phone), ''),
         job_title = nullif(btrim(p_job_title), '')
   where id = auth.uid()
   returning * into result;

  if not found then
    raise exception 'Profile not found' using errcode = 'P0002';
  end if;
  return result;
end;
$$;

revoke all on function public.update_my_profile(text, text, text) from public, anon;
grant execute on function public.update_my_profile(text, text, text) to authenticated;
