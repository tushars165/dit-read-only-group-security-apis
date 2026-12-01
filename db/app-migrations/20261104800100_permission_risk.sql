-- Risk level for each permission, shown when building roles so admins can see
-- what they're handing out. Defined here with the catalogue (not editable in
-- the app): low = open screens / report, medium = day-to-day editing and
-- approvals, high = personal or pay data, payroll, access control, settings.

alter table public.permissions add column if not exists risk text not null default 'medium';
alter table public.permissions drop constraint if exists permissions_risk_check;
alter table public.permissions add constraint permissions_risk_check check (risk in ('low', 'medium', 'high'));

update public.permissions set risk = 'low'
where key in (
  'clients.view', 'sites.view', 'security.view', 'patrols.view', 'incidents.view', 'incidents.report',
  'fleet.view', 'vendors.view', 'assets.view', 'facility.view', 'sla.view', 'scheduling.view',
  'reports.view', 'attendance.view', 'leave.view'
);

update public.permissions set risk = 'medium'
where key in (
  'clients.manage', 'sites.manage', 'security.manage', 'patrols.manage', 'incidents.manage',
  'fleet.manage', 'vendors.manage', 'assets.manage', 'facility.manage', 'sla.manage',
  'scheduling.manage', 'scheduling.publish', 'attendance.manage', 'attendance.approve',
  'leave.manage', 'leave.approve', 'audit.view'
);

update public.permissions set risk = 'high'
where key in (
  'employees.view', 'employees.manage', 'employees.approve',
  'payroll.view', 'payroll.manage', 'payroll.approve',
  'admin.users', 'admin.roles', 'settings.manage', 'platform.companies'
);
