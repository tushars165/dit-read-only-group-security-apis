-- Local development fixtures only. Lookup/config and demo client/site data — no employee,
-- attendance or payroll rows are seeded here: that data is either real
-- tenant data or must be entered through the app.
-- Exception: demo data loaded on purpose for demos/testing. It must be obviously
-- fictional ("Demo Officer 01", demo-…@example.com, DEMO- codes, no real-looking
-- ID/phone/bank numbers, no health data) and fully removable by its cleanup script.

insert into public.tenants (id, name)
values ('00000000-0000-0000-0000-000000000001', 'Local Dev Tenant')
on conflict (id) do nothing;

insert into public.leave_types (tenant_id, name, is_paid, default_annual_days)
values
  ('00000000-0000-0000-0000-000000000001', 'Annual Leave', true, 18),
  ('00000000-0000-0000-0000-000000000001', 'Sick Leave', true, 10),
  ('00000000-0000-0000-0000-000000000001', 'Unpaid Leave', false, 0)
on conflict (tenant_id, name) do nothing;

insert into public.shift_templates (tenant_id, name, start_time, end_time)
values
  ('00000000-0000-0000-0000-000000000001', 'Day Shift', '08:00', '16:00'),
  ('00000000-0000-0000-0000-000000000001', 'Night Shift', '20:00', '04:00')
on conflict do nothing;

-- Demo client and sites (fictional names and addresses) so the operations
-- screens have something to show. One site is left mid-setup for the wizard.
insert into public.clients (id, tenant_id, name, code, industry, status)
values ('00000000-0000-0000-0000-0000000000c1', '00000000-0000-0000-0000-000000000001', 'Demo Client', 'DEMO', 'Facilities', 'active')
on conflict (id) do nothing;

insert into public.sites (
  id, tenant_id, client_id, name, code, facility_type, status, setup_step,
  address_line1, city, state, postal_code, country,
  latitude, longitude, geofence_radius_m, timezone, operating_hours
)
values
  ('00000000-0000-0000-0000-0000000005a1', '00000000-0000-0000-0000-000000000001', '00000000-0000-0000-0000-0000000000c1',
   'Demo Site A', 'DEMO-A', 'Office', 'active', 7,
   '100 Example Street', 'Springfield', 'IL', '62701', 'US',
   39.781700, -89.650100, 150, 'America/Chicago', '24/7'),
  ('00000000-0000-0000-0000-0000000005a2', '00000000-0000-0000-0000-000000000001', '00000000-0000-0000-0000-0000000000c1',
   'Demo Site B', 'DEMO-B', 'Warehouse', 'active', 7,
   '200 Sample Avenue', 'Springfield', 'IL', '62702', 'US',
   39.801700, -89.643600, 300, 'America/Chicago', 'Mon-Fri 06:00-22:00'),
  ('00000000-0000-0000-0000-0000000005a3', '00000000-0000-0000-0000-000000000001', '00000000-0000-0000-0000-0000000000c1',
   'Demo Site C', 'DEMO-C', 'Retail', 'setup', 2,
   '300 Placeholder Road', 'Springfield', 'IL', '62703', 'US',
   null, null, null, null, null)
on conflict (id) do nothing;
