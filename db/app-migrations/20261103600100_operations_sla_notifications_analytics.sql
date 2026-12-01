-- Phase 7 (Developer B): SLA tracking, in-app notifications and operations analytics.
-- Depends on the security, fleet and facility migrations (alerts, work orders, trips, incidents...).
--
-- Analytics functions are SECURITY INVOKER, so row level security still limits every number to the
-- caller's tenant. Notifications are fanned out from the three alert tables and delivered live
-- through Supabase Realtime. No email is sent: that needs a provider and credentials.

-- ===================================================================== SLA
create table if not exists public.sla_policies (
  id uuid primary key default gen_random_uuid(),
  tenant_id uuid not null default public.current_tenant_id() references public.tenants (id),
  name text not null check (length(btrim(name)) > 0),
  client_id uuid,
  site_id uuid,
  contract_id uuid,
  priority text not null check (priority in ('low', 'medium', 'high', 'urgent')),
  response_minutes integer not null check (response_minutes > 0),
  resolution_minutes integer not null check (resolution_minutes > 0),
  status text not null default 'active' check (status in ('active', 'inactive')),
  notes text,
  created_by uuid default auth.uid(),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  deleted_at timestamptz,
  unique (id, tenant_id),
  check (resolution_minutes >= response_minutes),
  foreign key (client_id, tenant_id) references public.clients (id, tenant_id),
  foreign key (site_id, tenant_id) references public.sites (id, tenant_id),
  foreign key (contract_id, tenant_id) references public.contracts (id, tenant_id)
);
-- One active policy per scope (site / client / tenant default) and priority.
create unique index if not exists sla_policies_scope_uidx on public.sla_policies (
  tenant_id, coalesce(site_id, '00000000-0000-0000-0000-000000000000'::uuid),
  coalesce(client_id, '00000000-0000-0000-0000-000000000000'::uuid), priority
) where status = 'active' and deleted_at is null;

alter table public.work_orders
  add column if not exists sla_policy_id uuid,
  add column if not exists sla_response_due_at timestamptz,
  add column if not exists sla_resolution_due_at timestamptz,
  add column if not exists first_response_at timestamptz,
  add column if not exists sla_response_breached boolean not null default false,
  add column if not exists sla_resolution_breached boolean not null default false;

do $$
begin
  if not exists (select 1 from pg_constraint where conname = 'work_orders_sla_policy_fk') then
    alter table public.work_orders add constraint work_orders_sla_policy_fk
      foreign key (sla_policy_id, tenant_id) references public.sla_policies (id, tenant_id);
  end if;
end $$;
create index if not exists work_orders_sla_idx on public.work_orders (tenant_id, sla_resolution_due_at)
  where status in ('open', 'assigned', 'in_progress', 'on_hold');

-- Most specific active policy wins: site, then client, then the tenant default.
create or replace function public.operations_find_sla_id(p_tenant uuid, p_site uuid, p_priority text)
returns uuid
language sql
stable
security definer
set search_path = public
as $$
  select p.id
  from public.sla_policies p
  where p.tenant_id = p_tenant and p.priority = p_priority and p.status = 'active' and p.deleted_at is null
    and (p.site_id is null or p.site_id = p_site)
    and (p.client_id is null or p.client_id = (select s.client_id from public.sites s where s.id = p_site))
  order by (p.site_id is not null) desc, (p.client_id is not null) desc
  limit 1
$$;
revoke all on function public.operations_find_sla_id(uuid, uuid, text) from public, anon, authenticated;

-- Runs after work_orders_guard (triggers fire alphabetically), so status and completed_at are final.
create or replace function public.work_orders_sla()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
declare
  p public.sla_policies%rowtype;
  v_policy uuid;
  v_base timestamptz;
begin
  if new.first_response_at is null and new.status not in ('open', 'cancelled') then
    new.first_response_at := now();
    if new.sla_response_due_at is not null and new.first_response_at > new.sla_response_due_at then
      new.sla_response_breached := true;
    end if;
  end if;

  if tg_op = 'INSERT' or new.priority is distinct from old.priority or new.site_id is distinct from old.site_id then
    v_base := case when tg_op = 'INSERT' then now() else old.created_at end;
    v_policy := public.operations_find_sla_id(new.tenant_id, new.site_id, new.priority);
    if v_policy is not null then
      select * into p from public.sla_policies where id = v_policy;
      new.sla_policy_id := p.id;
      new.sla_response_due_at := v_base + make_interval(mins => p.response_minutes);
      new.sla_resolution_due_at := v_base + make_interval(mins => p.resolution_minutes);
      new.sla_response_breached := coalesce(new.first_response_at, now()) > new.sla_response_due_at;
      new.sla_resolution_breached := coalesce(new.completed_at, now()) > new.sla_resolution_due_at;
    else
      new.sla_policy_id := null; new.sla_response_due_at := null; new.sla_resolution_due_at := null;
      new.sla_response_breached := false; new.sla_resolution_breached := false;
    end if;
  end if;

  if new.completed_at is not null and new.sla_resolution_due_at is not null
     and (tg_op = 'INSERT' or old.completed_at is distinct from new.completed_at)
     and new.completed_at > new.sla_resolution_due_at then
    new.sla_resolution_breached := true;
  end if;
  return new;
end;
$$;
drop trigger if exists work_orders_sla on public.work_orders;
create trigger work_orders_sla before insert or update on public.work_orders
  for each row execute function public.work_orders_sla();

alter table public.facility_alerts drop constraint if exists facility_alerts_alert_type_check;
alter table public.facility_alerts add constraint facility_alerts_alert_type_check check (alert_type in (
  'work_order_overdue', 'inspection_due', 'inspection_overdue', 'contract_renewal', 'contract_expired',
  'vendor_document_expiring', 'warranty_expiring', 'asset_maintenance_due', 'low_stock', 'sla_breach'));

-- Flags work orders whose response or resolution deadline has passed, and raises one alert per breach.
create or replace function public.operations_evaluate_sla(p_tenant uuid default null)
returns integer
language plpgsql
security definer
set search_path = public
as $$
declare
  v_before bigint;
  v_after bigint;
begin
  select count(*) into v_before from public.facility_alerts where p_tenant is null or tenant_id = p_tenant;

  update public.work_orders
     set sla_response_breached = true
   where status = 'open' and first_response_at is null and not sla_response_breached and deleted_at is null
     and sla_response_due_at < now() and (p_tenant is null or tenant_id = p_tenant);

  update public.work_orders
     set sla_resolution_breached = true
   where status in ('open', 'assigned', 'in_progress', 'on_hold') and not sla_resolution_breached and deleted_at is null
     and sla_resolution_due_at < now() and (p_tenant is null or tenant_id = p_tenant);

  insert into public.facility_alerts (tenant_id, alert_type, severity, entity_type, entity_id, site_id, message, dedupe_key)
  select w.tenant_id, 'sla_breach', case when w.priority in ('high', 'urgent') then 'high' else 'medium' end,
         'work_order', w.id, w.site_id,
         w.number || ' "' || w.title || '" missed its SLA ' || case when k.kind = 'response' then 'response' else 'resolution' end || ' target',
         'sla:' || w.id || ':' || k.kind
  from public.work_orders w
  cross join lateral (values ('response', w.sla_response_breached), ('resolution', w.sla_resolution_breached)) as k(kind, breached)
  where k.breached and w.deleted_at is null and w.status <> 'cancelled' and w.created_at > now() - interval '90 days'
    and (p_tenant is null or w.tenant_id = p_tenant)
  on conflict (tenant_id, dedupe_key) do nothing;

  select count(*) into v_after from public.facility_alerts where p_tenant is null or tenant_id = p_tenant;
  return (v_after - v_before)::integer;
end;
$$;
revoke all on function public.operations_evaluate_sla(uuid) from public, anon, authenticated;

-- The tenant-scoped entry point now checks facility items and SLAs together.
create or replace function public.evaluate_my_tenant_facility()
returns integer
language sql
security definer
set search_path = public
as $$
  select public.operations_evaluate_facility(public.current_tenant_id()) + public.operations_evaluate_sla(public.current_tenant_id())
  where public.current_tenant_id() is not null
$$;
revoke all on function public.evaluate_my_tenant_facility() from public, anon;
grant execute on function public.evaluate_my_tenant_facility() to authenticated;

-- ============================================================= notifications
create table if not exists public.notifications (
  id uuid primary key default gen_random_uuid(),
  tenant_id uuid not null references public.tenants (id),
  user_id uuid not null references auth.users (id) on delete cascade,
  category text not null,
  alert_type text not null,
  severity text not null default 'medium' check (severity in ('low', 'medium', 'high', 'critical')),
  title text not null,
  body text,
  link_path text,
  source text not null check (source in ('security', 'fleet', 'facility')),
  source_alert_id uuid,
  read_at timestamptz,
  created_at timestamptz not null default now()
);
create index if not exists notifications_user_idx on public.notifications (user_id, created_at desc);
create index if not exists notifications_unread_idx on public.notifications (user_id) where read_at is null;

create table if not exists public.notification_preferences (
  tenant_id uuid not null references public.tenants (id),
  user_id uuid not null references auth.users (id) on delete cascade,
  category text not null,
  in_app boolean not null default true,
  updated_at timestamptz not null default now(),
  primary key (user_id, category)
);

create or replace function public.operations_alert_category(p_source text, p_type text)
returns text
language sql
immutable
as $$
  select case
    when p_source = 'security' then 'security'
    when p_type in ('document_expiring', 'document_expired', 'license_expiring', 'maintenance_due', 'inspection_due', 'tracking_inactive') and p_source = 'fleet' then 'fleet'
    when p_type in ('work_order_overdue', 'sla_breach') then 'work_orders'
    when p_type in ('inspection_due', 'inspection_overdue') then 'inspections'
    when p_type in ('contract_renewal', 'contract_expired', 'vendor_document_expiring') then 'contracts'
    when p_type = 'low_stock' then 'inventory'
    when p_type in ('warranty_expiring', 'asset_maintenance_due') then 'assets'
    else 'general' end
$$;

create or replace function public.operations_notify(
  p_tenant uuid, p_source text, p_alert_id uuid, p_type text, p_severity text,
  p_title text, p_body text, p_link text
) returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  v_category text := public.operations_alert_category(p_source, p_type);
begin
  insert into public.notifications (tenant_id, user_id, category, alert_type, severity, title, body, link_path, source, source_alert_id)
  select p_tenant, pr.id, v_category, p_type, p_severity, p_title, p_body, p_link, p_source, p_alert_id
  from public.profiles pr
  where pr.tenant_id = p_tenant
    and coalesce((select np.in_app from public.notification_preferences np where np.user_id = pr.id and np.category = v_category), true);
end;
$$;
revoke all on function public.operations_notify(uuid, text, uuid, text, text, text, text, text) from public, anon, authenticated;

create or replace function public.security_alerts_notify()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
begin
  perform public.operations_notify(new.tenant_id, 'security', new.id, new.alert_type, new.severity,
    initcap(replace(new.alert_type, '_', ' ')), new.message,
    case when new.incident_id is not null then '/operations/incidents/' || new.incident_id else '/operations/guard-tours/alerts' end);
  return new;
end;
$$;
drop trigger if exists security_alerts_notify on public.security_alerts;
create trigger security_alerts_notify after insert on public.security_alerts
  for each row execute function public.security_alerts_notify();

create or replace function public.fleet_alerts_notify()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
begin
  perform public.operations_notify(new.tenant_id, 'fleet', new.id, new.alert_type, new.severity,
    initcap(replace(new.alert_type, '_', ' ')), new.message,
    case when new.trip_id is not null then '/operations/fleet/trips/' || new.trip_id
         when new.vehicle_id is not null then '/operations/fleet/vehicles/' || new.vehicle_id
         else '/operations/fleet/alerts' end);
  return new;
end;
$$;
drop trigger if exists fleet_alerts_notify on public.fleet_alerts;
create trigger fleet_alerts_notify after insert on public.fleet_alerts
  for each row execute function public.fleet_alerts_notify();

create or replace function public.facility_alerts_notify()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
begin
  perform public.operations_notify(new.tenant_id, 'facility', new.id, new.alert_type, new.severity,
    initcap(replace(new.alert_type, '_', ' ')), new.message,
    case new.entity_type
      when 'work_order' then '/operations/work-orders/' || new.entity_id
      when 'inspection' then '/operations/inspections/' || new.entity_id
      when 'asset' then '/operations/inventory/assets/' || new.entity_id
      when 'vendor' then '/operations/vendors/' || new.entity_id
      when 'contract' then '/operations/vendors/contracts'
      when 'inventory_item' then '/operations/inventory'
      else '/operations/alerts' end);
  return new;
end;
$$;
drop trigger if exists facility_alerts_notify on public.facility_alerts;
create trigger facility_alerts_notify after insert on public.facility_alerts
  for each row execute function public.facility_alerts_notify();

-- Saves the caller's own preference; tenant and user come from the session, never from the client.
create or replace function public.set_notification_preference(p_category text, p_in_app boolean)
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  v_tenant uuid := public.current_tenant_id();
begin
  if auth.uid() is null or v_tenant is null then
    raise exception 'Not allowed' using errcode = '42501';
  end if;
  if p_category not in ('security', 'fleet', 'work_orders', 'inspections', 'contracts', 'inventory', 'assets', 'general') then
    raise exception 'Unknown notification category' using errcode = '22023';
  end if;
  insert into public.notification_preferences (tenant_id, user_id, category, in_app)
  values (v_tenant, auth.uid(), p_category, coalesce(p_in_app, true))
  on conflict (user_id, category) do update set in_app = excluded.in_app, updated_at = now();
end;
$$;
revoke all on function public.set_notification_preference(text, boolean) from public, anon;
grant execute on function public.set_notification_preference(text, boolean) to authenticated;

create or replace function public.operations_purge_notifications(p_days integer default 90)
returns integer
language plpgsql
security definer
set search_path = public
as $$
declare
  v_n integer;
begin
  delete from public.notifications where created_at < now() - make_interval(days => greatest(p_days, 7));
  get diagnostics v_n = row_count;
  return v_n;
end;
$$;
revoke all on function public.operations_purge_notifications(integer) from public, anon, authenticated;

-- ============================================================= analytics
-- Base row sets (security invoker: RLS applies). Ranges are inclusive dates, limited to a year.
create or replace function public.analytics_check_range(p_from date, p_to date)
returns void
language plpgsql
immutable
as $$
begin
  if p_from is null or p_to is null or p_to < p_from then
    raise exception 'Choose a valid date range' using errcode = '22023';
  end if;
  if p_to - p_from > 366 then
    raise exception 'The date range can be at most one year' using errcode = '22023';
  end if;
end;
$$;

create or replace function public.analytics_wo(p_from date, p_to date, p_site uuid)
returns setof public.work_orders
language sql
stable
as $$
  select * from public.work_orders
  where tenant_id = public.current_tenant_id() and deleted_at is null
    and created_at >= p_from and created_at < (p_to + 1) and (p_site is null or site_id = p_site)
$$;

create or replace function public.analytics_work_orders(p_from date, p_to date, p_site uuid default null)
returns jsonb
language plpgsql
stable
as $$
declare
  r jsonb;
begin
  perform public.analytics_check_range(p_from, p_to);
  select jsonb_build_object(
    'total', count(*),
    'open', count(*) filter (where status in ('open', 'assigned', 'in_progress', 'on_hold')),
    'completed', count(*) filter (where status in ('completed', 'closed')),
    'cancelled', count(*) filter (where status = 'cancelled'),
    'overdue', count(*) filter (where status in ('open', 'assigned', 'in_progress', 'on_hold') and due_at < now()),
    'avg_hours_to_complete', round((avg(extract(epoch from completed_at - created_at) / 3600) filter (where completed_at is not null))::numeric, 1)
  ) into r from public.analytics_wo(p_from, p_to, p_site);

  r := r || jsonb_build_object(
    'by_status', (select coalesce(jsonb_agg(jsonb_build_object('key', k, 'count', c) order by c desc), '[]') from (select status k, count(*) c from public.analytics_wo(p_from, p_to, p_site) group by 1) x),
    'by_priority', (select coalesce(jsonb_agg(jsonb_build_object('key', k, 'count', c) order by c desc), '[]') from (select priority k, count(*) c from public.analytics_wo(p_from, p_to, p_site) group by 1) x),
    'by_category', (select coalesce(jsonb_agg(jsonb_build_object('key', k, 'count', c) order by c desc), '[]') from (select category k, count(*) c from public.analytics_wo(p_from, p_to, p_site) group by 1) x),
    'daily', (
      select coalesce(jsonb_agg(jsonb_build_object('day', d::date, 'opened', coalesce(o.c, 0), 'completed', coalesce(m.c, 0)) order by d), '[]')
      from generate_series(p_from::timestamp, p_to::timestamp, interval '1 day') d
      left join (select created_at::date as day, count(*) c from public.analytics_wo(p_from, p_to, p_site) group by 1) o on o.day = d::date
      left join (select completed_at::date as day, count(*) c from public.work_orders
                  where tenant_id = public.current_tenant_id() and deleted_at is null and completed_at >= p_from and completed_at < p_to + 1
                    and (p_site is null or site_id = p_site) group by 1) m on m.day = d::date));
  return r;
end;
$$;

create or replace function public.analytics_sla(p_from date, p_to date, p_site uuid default null)
returns jsonb
language plpgsql
stable
as $$
declare
  r jsonb;
begin
  perform public.analytics_check_range(p_from, p_to);
  select jsonb_build_object(
    'tracked', count(*),
    'response_met', count(*) filter (where first_response_at is not null and not sla_response_breached),
    'response_breached', count(*) filter (where sla_response_breached),
    'resolution_met', count(*) filter (where completed_at is not null and not sla_resolution_breached),
    'resolution_breached', count(*) filter (where sla_resolution_breached),
    'response_compliance_pct', round(100.0 * count(*) filter (where first_response_at is not null and not sla_response_breached)
        / nullif(count(*) filter (where first_response_at is not null or sla_response_breached), 0), 1),
    'resolution_compliance_pct', round(100.0 * count(*) filter (where completed_at is not null and not sla_resolution_breached)
        / nullif(count(*) filter (where completed_at is not null or sla_resolution_breached), 0), 1)
  ) into r from public.analytics_wo(p_from, p_to, p_site) where sla_policy_id is not null;

  r := r || jsonb_build_object(
    'untracked', (select count(*) from public.analytics_wo(p_from, p_to, p_site) where sla_policy_id is null),
    'by_priority', (select coalesce(jsonb_agg(jsonb_build_object('priority', priority, 'tracked', t, 'response_breached', rb, 'resolution_breached', sb) order by case priority when 'urgent' then 1 when 'high' then 2 when 'medium' then 3 else 4 end), '[]')
      from (select priority, count(*) t, count(*) filter (where sla_response_breached) rb, count(*) filter (where sla_resolution_breached) sb
            from public.analytics_wo(p_from, p_to, p_site) where sla_policy_id is not null group by priority) x),
    'at_risk', (select coalesce(jsonb_agg(jsonb_build_object('id', id, 'number', number, 'title', title, 'due', sla_resolution_due_at, 'breached', sla_resolution_breached) order by sla_resolution_due_at), '[]')
      from (select * from public.work_orders
             where tenant_id = public.current_tenant_id() and deleted_at is null and status in ('open', 'assigned', 'in_progress', 'on_hold')
               and sla_resolution_due_at < now() + interval '24 hours' and (p_site is null or site_id = p_site)
             order by sla_resolution_due_at limit 10) y));
  return r;
end;
$$;

create or replace function public.analytics_patrols(p_from date, p_to date, p_site uuid default null)
returns jsonb
language plpgsql
stable
as $$
declare
  r jsonb;
  v_tenant uuid := public.current_tenant_id();
begin
  perform public.analytics_check_range(p_from, p_to);
  select jsonb_build_object(
    'tours', count(*),
    'completed', count(*) filter (where status = 'completed'),
    'incomplete', count(*) filter (where status = 'incomplete'),
    'missed', count(*) filter (where status = 'missed'),
    'cancelled', count(*) filter (where status = 'cancelled'),
    'pending', count(*) filter (where status in ('scheduled', 'in_progress')),
    'completion_rate_pct', round(100.0 * count(*) filter (where status = 'completed')
        / nullif(count(*) filter (where status in ('completed', 'incomplete', 'missed')), 0), 1)
  ) into r
  from public.guard_tours where tenant_id = v_tenant and scheduled_start >= p_from and scheduled_start < p_to + 1 and (p_site is null or site_id = p_site);

  r := r || jsonb_build_object(
    'missed_checkpoints', (select count(*) from public.security_alerts where tenant_id = v_tenant and alert_type = 'missed_checkpoint'
                            and created_at >= p_from and created_at < p_to + 1 and (p_site is null or site_id = p_site)),
    'by_route', (select coalesce(jsonb_agg(jsonb_build_object('name', name, 'tours', t, 'completed', c) order by t desc), '[]')
      from (select pr.name, count(*) t, count(*) filter (where g.status = 'completed') c
            from public.guard_tours g join public.patrol_routes pr on pr.id = g.route_id
            where g.tenant_id = v_tenant and g.scheduled_start >= p_from and g.scheduled_start < p_to + 1 and (p_site is null or g.site_id = p_site)
            group by pr.name) x),
    'by_officer', (select coalesce(jsonb_agg(jsonb_build_object('name', name, 'tours', t, 'completed', c) order by t desc), '[]')
      from (select e.full_name as name, count(*) t, count(*) filter (where g.status = 'completed') c
            from public.guard_tours g join public.security_officers o on o.id = g.officer_id join public.employees e on e.id = o.employee_id
            where g.tenant_id = v_tenant and g.scheduled_start >= p_from and g.scheduled_start < p_to + 1 and (p_site is null or g.site_id = p_site)
            group by e.full_name) x),
    'top_missed', (select coalesce(jsonb_agg(jsonb_build_object('name', name, 'count', c) order by c desc), '[]')
      from (select cp.name, count(*) c from public.security_alerts a join public.checkpoints cp on cp.id = a.checkpoint_id
            where a.tenant_id = v_tenant and a.alert_type = 'missed_checkpoint' and a.created_at >= p_from and a.created_at < p_to + 1
              and (p_site is null or a.site_id = p_site) group by cp.name order by c desc limit 10) x),
    'daily', (select coalesce(jsonb_agg(jsonb_build_object('day', d::date, 'tours', coalesce(x.t, 0), 'completed', coalesce(x.c, 0)) order by d), '[]')
      from generate_series(p_from::timestamp, p_to::timestamp, interval '1 day') d
      left join (select scheduled_start::date as day, count(*) t, count(*) filter (where status = 'completed') c from public.guard_tours
                  where tenant_id = v_tenant and scheduled_start >= p_from and scheduled_start < p_to + 1 and (p_site is null or site_id = p_site) group by 1) x on x.day = d::date));
  return r;
end;
$$;

create or replace function public.analytics_incidents(p_from date, p_to date, p_site uuid default null)
returns jsonb
language plpgsql
stable
as $$
declare
  r jsonb;
  v_tenant uuid := public.current_tenant_id();
begin
  perform public.analytics_check_range(p_from, p_to);
  select jsonb_build_object(
    'total', count(*),
    'open', count(*) filter (where status in ('open', 'investigating')),
    'resolved', count(*) filter (where status in ('resolved', 'closed')),
    'critical_high', count(*) filter (where severity in ('critical', 'high')),
    'avg_hours_to_resolve', round((avg(extract(epoch from resolved_at - created_at) / 3600) filter (where resolved_at is not null))::numeric, 1)
  ) into r from public.incidents
  where tenant_id = v_tenant and deleted_at is null and occurred_at >= p_from and occurred_at < p_to + 1 and (p_site is null or site_id = p_site);

  r := r || jsonb_build_object(
    'by_type', (select coalesce(jsonb_agg(jsonb_build_object('key', k, 'count', c) order by c desc), '[]') from (select incident_type k, count(*) c from public.incidents where tenant_id = v_tenant and deleted_at is null and occurred_at >= p_from and occurred_at < p_to + 1 and (p_site is null or site_id = p_site) group by 1) x),
    'by_severity', (select coalesce(jsonb_agg(jsonb_build_object('key', k, 'count', c) order by case k when 'critical' then 1 when 'high' then 2 when 'medium' then 3 else 4 end), '[]') from (select severity k, count(*) c from public.incidents where tenant_id = v_tenant and deleted_at is null and occurred_at >= p_from and occurred_at < p_to + 1 and (p_site is null or site_id = p_site) group by 1) x),
    'by_status', (select coalesce(jsonb_agg(jsonb_build_object('key', k, 'count', c) order by c desc), '[]') from (select status k, count(*) c from public.incidents where tenant_id = v_tenant and deleted_at is null and occurred_at >= p_from and occurred_at < p_to + 1 and (p_site is null or site_id = p_site) group by 1) x),
    'daily', (select coalesce(jsonb_agg(jsonb_build_object('day', d::date, 'incidents', coalesce(x.c, 0)) order by d), '[]')
      from generate_series(p_from::timestamp, p_to::timestamp, interval '1 day') d
      left join (select occurred_at::date as day, count(*) c from public.incidents where tenant_id = v_tenant and deleted_at is null and occurred_at >= p_from and occurred_at < p_to + 1 and (p_site is null or site_id = p_site) group by 1) x on x.day = d::date));
  return r;
end;
$$;

create or replace function public.analytics_fleet(p_from date, p_to date)
returns jsonb
language plpgsql
stable
as $$
declare
  v_tenant uuid := public.current_tenant_id();
  v_hours numeric := greatest((p_to - p_from + 1) * 24, 1);
  r jsonb;
begin
  perform public.analytics_check_range(p_from, p_to);
  select coalesce(jsonb_agg(jsonb_build_object(
      'vehicle_id', v.id, 'registration', v.registration_number, 'status', v.status,
      'trips', coalesce(t.trips, 0), 'odometer_km', t.odometer_km, 'gps_km', t.gps_km,
      'hours_driven', round(coalesce(t.hours, 0)::numeric, 1),
      'utilization_pct', round(100 * coalesce(t.hours, 0)::numeric / v_hours, 1),
      'fuel_litres', f.litres,
      'fuel_cost', coalesce(f.cost, '{}'::jsonb),
      'km_per_litre', case when f.litres > 0 and t.odometer_km > 0 then round((t.odometer_km / f.litres)::numeric, 2) end
    ) order by v.registration_number), '[]'::jsonb)
  into r
  from public.vehicles v
  left join (
    select vehicle_id, count(*) trips,
           sum(end_mileage - start_mileage) filter (where end_mileage is not null and start_mileage is not null) odometer_km,
           sum(distance_gps_km) gps_km, sum(extract(epoch from ended_at - started_at) / 3600) hours
    from public.trips where tenant_id = v_tenant and status = 'completed' and started_at >= p_from and started_at < p_to + 1 group by vehicle_id
  ) t on t.vehicle_id = v.id
  left join lateral (
    select sum(l.litres) litres,
           (select jsonb_object_agg(coalesce(c.currency, 'n/a'), c.s) from (select currency, sum(total_cost) s from public.fuel_logs
             where vehicle_id = v.id and filled_at >= p_from and filled_at < p_to + 1 and total_cost is not null group by currency) c) cost
    from public.fuel_logs l where l.vehicle_id = v.id and l.filled_at >= p_from and l.filled_at < p_to + 1
  ) f on true
  where v.tenant_id = v_tenant and v.deleted_at is null and v.status <> 'retired';

  return jsonb_build_object(
    'vehicles', r,
    'summary', jsonb_build_object(
      'total_vehicles', (select count(*) from public.vehicles where tenant_id = v_tenant and deleted_at is null and status <> 'retired'),
      'active_trips', (select count(*) from public.trips where tenant_id = v_tenant and status = 'in_progress'),
      'completed_trips', (select count(*) from public.trips where tenant_id = v_tenant and status = 'completed' and started_at >= p_from and started_at < p_to + 1),
      'idle_vehicles', (select count(*) from public.vehicles v where v.tenant_id = v_tenant and v.deleted_at is null and v.status = 'active'
                         and not exists (select 1 from public.trips t where t.vehicle_id = v.id and t.status in ('completed', 'in_progress') and t.started_at >= p_from and t.started_at < p_to + 1))));
end;
$$;

create or replace function public.analytics_maintenance(p_from date, p_to date)
returns jsonb
language plpgsql
stable
as $$
declare
  v_tenant uuid := public.current_tenant_id();
begin
  perform public.analytics_check_range(p_from, p_to);
  return jsonb_build_object(
    'vehicle', jsonb_build_object(
      'records', (select count(*) from public.maintenance_records where tenant_id = v_tenant and coalesce(completed_date, scheduled_date) between p_from and p_to),
      'completed', (select count(*) from public.maintenance_records where tenant_id = v_tenant and status = 'completed' and completed_date between p_from and p_to),
      'overdue', (select count(*) from public.maintenance_records where tenant_id = v_tenant and status = 'scheduled' and scheduled_date < current_date),
      'by_type', (select coalesce(jsonb_agg(jsonb_build_object('key', k, 'count', c) order by c desc), '[]') from (select maintenance_type k, count(*) c from public.maintenance_records where tenant_id = v_tenant and coalesce(completed_date, scheduled_date) between p_from and p_to group by 1) x),
      'cost_by_currency', (select coalesce(jsonb_agg(jsonb_build_object('currency', cur, 'total', s)), '[]') from (select coalesce(currency, 'n/a') cur, sum(cost) s from public.maintenance_records where tenant_id = v_tenant and status = 'completed' and completed_date between p_from and p_to and cost is not null group by 1) x),
      'upcoming', (select coalesce(jsonb_agg(jsonb_build_object('registration', registration_number, 'type', maintenance_type, 'date', scheduled_date) order by scheduled_date), '[]')
                    from (select v.registration_number, m.maintenance_type, m.scheduled_date from public.maintenance_records m join public.vehicles v on v.id = m.vehicle_id
                           where m.tenant_id = v_tenant and m.status = 'scheduled' and m.scheduled_date between current_date and current_date + 30 order by m.scheduled_date limit 15) x)),
    'assets', jsonb_build_object(
      'records', (select count(*) from public.asset_maintenance where tenant_id = v_tenant and coalesce(completed_date, scheduled_date) between p_from and p_to),
      'completed', (select count(*) from public.asset_maintenance where tenant_id = v_tenant and status = 'completed' and completed_date between p_from and p_to),
      'overdue', (select count(*) from public.asset_maintenance where tenant_id = v_tenant and status = 'scheduled' and scheduled_date < current_date),
      'cost_by_currency', (select coalesce(jsonb_agg(jsonb_build_object('currency', cur, 'total', s)), '[]') from (select coalesce(currency, 'n/a') cur, sum(cost) s from public.asset_maintenance where tenant_id = v_tenant and status = 'completed' and completed_date between p_from and p_to and cost is not null group by 1) x)));
end;
$$;

create or replace function public.analytics_site_performance(p_from date, p_to date)
returns jsonb
language plpgsql
stable
as $$
declare
  v_tenant uuid := public.current_tenant_id();
begin
  perform public.analytics_check_range(p_from, p_to);
  return coalesce((
    select jsonb_agg(jsonb_build_object(
      'site_id', s.id, 'name', s.name,
      'work_orders', coalesce(w.total, 0), 'wo_completed', coalesce(w.done, 0), 'wo_overdue', coalesce(w.overdue, 0), 'sla_breaches', coalesce(w.breaches, 0),
      'incidents', coalesce(i.c, 0),
      'tours', coalesce(g.tours, 0), 'patrol_completion_pct', round(100.0 * g.done / nullif(g.finished, 0), 1),
      'inspections', coalesce(n.done, 0), 'inspection_pass_pct', round(100.0 * n.passed / nullif(n.done, 0), 1)
    ) order by s.name)
    from public.sites s
    left join (select site_id, count(*) total, count(*) filter (where status in ('completed', 'closed')) done,
                      count(*) filter (where status in ('open', 'assigned', 'in_progress', 'on_hold') and due_at < now()) overdue,
                      count(*) filter (where sla_response_breached or sla_resolution_breached) breaches
               from public.work_orders where tenant_id = v_tenant and deleted_at is null and created_at >= p_from and created_at < p_to + 1 group by site_id) w on w.site_id = s.id
    left join (select site_id, count(*) c from public.incidents where tenant_id = v_tenant and deleted_at is null and occurred_at >= p_from and occurred_at < p_to + 1 group by site_id) i on i.site_id = s.id
    left join (select site_id, count(*) tours, count(*) filter (where status = 'completed') done, count(*) filter (where status in ('completed', 'incomplete', 'missed')) finished
               from public.guard_tours where tenant_id = v_tenant and scheduled_start >= p_from and scheduled_start < p_to + 1 group by site_id) g on g.site_id = s.id
    left join (select site_id, count(*) filter (where status = 'completed') done, count(*) filter (where overall_result = 'pass') passed
               from public.inspections where tenant_id = v_tenant and completed_at >= p_from and completed_at < p_to + 1 group by site_id) n on n.site_id = s.id
    where s.tenant_id = v_tenant and s.deleted_at is null and s.status <> 'closed'), '[]'::jsonb);
end;
$$;

grant execute on function public.analytics_work_orders(date, date, uuid) to authenticated;
grant execute on function public.analytics_sla(date, date, uuid) to authenticated;
grant execute on function public.analytics_patrols(date, date, uuid) to authenticated;
grant execute on function public.analytics_incidents(date, date, uuid) to authenticated;
grant execute on function public.analytics_fleet(date, date) to authenticated;
grant execute on function public.analytics_maintenance(date, date) to authenticated;
grant execute on function public.analytics_site_performance(date, date) to authenticated;
revoke all on function public.analytics_wo(date, date, uuid) from public, anon;
grant execute on function public.analytics_wo(date, date, uuid) to authenticated;

-- ------------------------------------------------ scheduling, RLS and triggers
do $$
begin
  create extension if not exists pg_cron;
  perform cron.unschedule(jobid) from cron.job where jobname in ('operations-evaluate-sla', 'operations-purge-notifications');
  perform cron.schedule('operations-evaluate-sla', '*/5 * * * *', 'select public.operations_evaluate_sla(null)');
  perform cron.schedule('operations-purge-notifications', '45 3 * * *', 'select public.operations_purge_notifications(90)');
exception when others then
  raise notice 'pg_cron not scheduled: %', sqlerrm;
end $$;

do $$
begin
  alter table public.sla_policies enable row level security;
  drop policy if exists sla_policies_select on public.sla_policies;
  create policy sla_policies_select on public.sla_policies for select to authenticated using (tenant_id = public.current_tenant_id());
  drop policy if exists sla_policies_insert on public.sla_policies;
  create policy sla_policies_insert on public.sla_policies for insert to authenticated with check (tenant_id = public.current_tenant_id() and public.operations_can_manage());
  drop policy if exists sla_policies_update on public.sla_policies;
  create policy sla_policies_update on public.sla_policies for update to authenticated
    using (tenant_id = public.current_tenant_id() and public.operations_can_manage()) with check (tenant_id = public.current_tenant_id());
  drop trigger if exists sla_policies_set_updated_at on public.sla_policies;
  create trigger sla_policies_set_updated_at before update on public.sla_policies for each row execute function public.set_updated_at();
  drop trigger if exists sla_policies_audit on public.sla_policies;
  create trigger sla_policies_audit after insert or update or delete on public.sla_policies for each row execute function public.operations_audit_trigger();

  -- Notifications belong to their recipient: read them, and mark them read. Nothing else.
  alter table public.notifications enable row level security;
  drop policy if exists notifications_select on public.notifications;
  create policy notifications_select on public.notifications for select to authenticated using (user_id = auth.uid());
  drop policy if exists notifications_update on public.notifications;
  create policy notifications_update on public.notifications for update to authenticated using (user_id = auth.uid()) with check (user_id = auth.uid());

  alter table public.notification_preferences enable row level security;
  drop policy if exists notification_preferences_select on public.notification_preferences;
  create policy notification_preferences_select on public.notification_preferences for select to authenticated using (user_id = auth.uid());
  drop policy if exists notification_preferences_insert on public.notification_preferences;
  create policy notification_preferences_insert on public.notification_preferences for insert to authenticated
    with check (user_id = auth.uid() and tenant_id = public.current_tenant_id());
  drop policy if exists notification_preferences_update on public.notification_preferences;
  create policy notification_preferences_update on public.notification_preferences for update to authenticated
    using (user_id = auth.uid()) with check (user_id = auth.uid() and tenant_id = public.current_tenant_id());
end $$;

revoke all on public.notifications from authenticated, anon;
grant select on public.notifications to authenticated;
grant update (read_at) on public.notifications to authenticated;
revoke update on public.notification_preferences from authenticated, anon;
grant update (in_app, updated_at) on public.notification_preferences to authenticated;

-- Live delivery: clients subscribe to their own rows (RLS decides who receives each change).
do $$
begin
  if exists (select 1 from pg_publication where pubname = 'supabase_realtime')
     and not exists (select 1 from pg_publication_tables where pubname = 'supabase_realtime' and schemaname = 'public' and tablename = 'notifications') then
    alter publication supabase_realtime add table public.notifications;
  end if;
exception when others then
  raise notice 'realtime publication not updated: %', sqlerrm;
end $$;
