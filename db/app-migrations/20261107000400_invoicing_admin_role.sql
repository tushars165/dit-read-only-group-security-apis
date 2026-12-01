-- Company "admin" roles list their permissions explicitly (unlike Agency Owner's '*'),
-- so they need the invoicing permissions added or the Invoicing app stays hidden.
insert into public.role_permissions (role_id, permission)
select r.id, p.permission
from public.roles r
cross join (values ('invoicing.view'), ('invoicing.manage'), ('invoicing.approve')) as p (permission)
where r.key = 'admin'
on conflict do nothing;
