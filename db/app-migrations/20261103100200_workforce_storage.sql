-- Storage bucket + RLS for employee documents (see employeeDocuments.service.js).
-- Object paths are "<tenant_id>/<employee_id>/<timestamp>-<filename>", so the
-- first path segment is checked against the caller's tenant.

insert into storage.buckets (id, name, public)
values ('employee-documents', 'employee-documents', false)
on conflict (id) do nothing;

create policy "tenant members read their employee documents"
  on storage.objects for select
  using (
    bucket_id = 'employee-documents'
    and (storage.foldername(name))[1] = public.current_tenant_id()::text
  );

create policy "tenant members upload their employee documents"
  on storage.objects for insert
  with check (
    bucket_id = 'employee-documents'
    and (storage.foldername(name))[1] = public.current_tenant_id()::text
  );

create policy "tenant members delete their employee documents"
  on storage.objects for delete
  using (
    bucket_id = 'employee-documents'
    and (storage.foldername(name))[1] = public.current_tenant_id()::text
  );
