-- Payroll is sensitive: restrict it to tenant owners rather than the
-- blanket "any tenant member" policy every other workforce table got.
-- (Role vocabulary note: this uses 'owner', matching this module's
-- auth-provisioning trigger. The operations module uses a different
-- role vocabulary ('super_admin'/'tenant_admin'/'admin') — reconciling
-- the two is a cross-module decision, not made here.)

drop policy if exists "tenant members access payroll_runs" on public.payroll_runs;
drop policy if exists "tenant members access payroll_records" on public.payroll_records;

create policy "owners manage payroll_runs" on public.payroll_runs
  for all
  using (
    tenant_id = public.current_tenant_id()
    and exists (
      select 1 from public.user_roles ur
      where ur.user_id = auth.uid() and ur.tenant_id = public.current_tenant_id() and ur.role = 'owner'
    )
  )
  with check (
    tenant_id = public.current_tenant_id()
    and exists (
      select 1 from public.user_roles ur
      where ur.user_id = auth.uid() and ur.tenant_id = public.current_tenant_id() and ur.role = 'owner'
    )
  );

create policy "owners manage payroll_records" on public.payroll_records
  for all
  using (
    tenant_id = public.current_tenant_id()
    and exists (
      select 1 from public.user_roles ur
      where ur.user_id = auth.uid() and ur.tenant_id = public.current_tenant_id() and ur.role = 'owner'
    )
  )
  with check (
    tenant_id = public.current_tenant_id()
    and exists (
      select 1 from public.user_roles ur
      where ur.user_id = auth.uid() and ur.tenant_id = public.current_tenant_id() and ur.role = 'owner'
    )
  );
