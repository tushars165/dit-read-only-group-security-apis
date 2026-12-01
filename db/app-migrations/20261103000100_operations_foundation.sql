-- Operations domain foundation (Developer B).
--
-- PREREQUISITE (shared identity contract, owned jointly, not created here):
--   public.tenants(id uuid)
--   public.profiles(id uuid -> auth.users.id, tenant_id uuid -> tenants.id)
--   public.user_roles(user_id uuid, tenant_id uuid, role text)
--   public.current_tenant_id()  -- tenant of auth.uid(), shared helper
--   public.set_updated_at()     -- shared BEFORE UPDATE trigger function
-- This migration must run after those exist.

-- True when the authenticated user holds any of the given roles in their tenant.
create or replace function public.operations_has_role(p_roles text[])
returns boolean
language plpgsql
stable
security definer
set search_path = public
as $$
begin
  return exists (
    select 1
    from public.user_roles ur
    where ur.user_id = auth.uid()
      and ur.tenant_id = public.current_tenant_id()
      and ur.role = any (p_roles)
  );
end;
$$;

revoke all on function public.operations_has_role(text[]) from public, anon;
grant execute on function public.operations_has_role(text[]) to authenticated;

-- Append-only audit trail for operations tables.
create table if not exists public.operations_audit_log (
  id uuid primary key default gen_random_uuid(),
  tenant_id uuid not null references public.tenants (id),
  actor_id uuid default auth.uid(),
  entity_table text not null,
  entity_id uuid,
  action text not null check (action in ('INSERT', 'UPDATE', 'DELETE')),
  changes jsonb,
  created_at timestamptz not null default now()
);

create index if not exists operations_audit_log_tenant_created_idx
  on public.operations_audit_log (tenant_id, created_at desc);
create index if not exists operations_audit_log_entity_idx
  on public.operations_audit_log (entity_table, entity_id);

alter table public.operations_audit_log enable row level security;

-- Rows are written only by operations_audit_trigger() (security definer); users can read, not write.
revoke insert, update, delete on public.operations_audit_log from anon, authenticated;

drop policy if exists operations_audit_log_select on public.operations_audit_log;
create policy operations_audit_log_select on public.operations_audit_log
  for select to authenticated
  using (
    tenant_id = public.current_tenant_id()
    and public.operations_has_role(array['super_admin', 'tenant_admin', 'admin'])
  );

-- Attach to a table with:
--   create trigger <table>_audit after insert or update or delete on public.<table>
--     for each row execute function public.operations_audit_trigger();
create or replace function public.operations_audit_trigger()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
declare
  v_row jsonb := case when tg_op = 'DELETE' then to_jsonb(old) else to_jsonb(new) end;
begin
  insert into public.operations_audit_log (tenant_id, actor_id, entity_table, entity_id, action, changes)
  values (
    (v_row ->> 'tenant_id')::uuid,
    auth.uid(),
    tg_table_name,
    (v_row ->> 'id')::uuid,
    tg_op,
    case when tg_op = 'UPDATE'
      then jsonb_build_object('old', to_jsonb(old), 'new', to_jsonb(new))
      else v_row
    end
  );
  return coalesce(new, old);
end;
$$;
