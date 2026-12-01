-- Phase 7 QA (Developer B): the operations RPC functions are for signed-in users only.
-- Postgres grants EXECUTE to PUBLIC by default, which let anonymous callers reach functions that
-- then rejected them internally. Remove that, keeping `authenticated` as the only caller.
--
-- Not touched: public.current_tenant_id() and public.operations_can_manage(), because row level
-- security policies call them while evaluating requests (including anonymous ones).

do $$
declare
  fn record;
begin
  for fn in
    select p.oid::regprocedure as sig
    from pg_proc p
    join pg_namespace n on n.oid = p.pronamespace
    where n.nspname = 'public'
      and p.proname in (
        'start_patrol_session', 'record_checkpoint_scan', 'sync_offline_scans', 'complete_patrol_session',
        'rotate_checkpoint_qr', 'return_vehicle', 'start_trip', 'end_trip', 'record_gps_batch',
        'complete_inspection', 'record_stock_movement', 'transfer_stock', 'set_notification_preference',
        'evaluate_my_tenant_patrols', 'evaluate_my_tenant_fleet', 'evaluate_my_tenant_facility',
        'operations_current_officer_id', 'operations_current_driver_id', 'operations_has_role',
        'analytics_work_orders', 'analytics_sla', 'analytics_patrols', 'analytics_incidents',
        'analytics_fleet', 'analytics_maintenance', 'analytics_site_performance', 'analytics_wo'
      )
  loop
    execute format('revoke all on function %s from public, anon', fn.sig);
    execute format('grant execute on function %s to authenticated', fn.sig);
  end loop;
end $$;
