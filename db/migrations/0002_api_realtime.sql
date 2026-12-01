-- Change feed for the API's Server-Sent Events stream (/api/v1/realtime/stream).
-- Only identifiers travel through NOTIFY; subscribers re-read rows through the
-- REST API, so row level security still decides what each user can see.

create schema if not exists api_realtime;

create or replace function api_realtime.notify_change()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
declare
  rec jsonb := to_jsonb(coalesce(new, old));
begin
  perform pg_notify('api_realtime', jsonb_build_object(
    'table', tg_table_name,
    'event', tg_op,
    'id', rec ->> 'id',
    'tenant_id', rec ->> 'tenant_id',
    'user_id', rec ->> 'user_id',
    'at', now()
  )::text);
  return null;
end
$$;

revoke all on function api_realtime.notify_change() from public, anon, authenticated;

do $$
declare
  t text;
begin
  foreach t in array array[
    'notifications', 'incidents', 'incident_dispatches', 'incident_events', 'site_visits',
    'security_alerts', 'facility_alerts', 'fleet_alerts', 'patrol_sessions', 'work_orders'
  ] loop
    if to_regclass('public.' || t) is not null then
      execute format('drop trigger if exists api_realtime_notify on public.%I', t);
      execute format(
        'create trigger api_realtime_notify after insert or update or delete on public.%I
           for each row execute function api_realtime.notify_change()', t);
    end if;
  end loop;
end $$;
