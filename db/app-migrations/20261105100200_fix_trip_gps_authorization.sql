-- Fix: a user who is neither a manager nor the trip's driver was let through by the permission check.
-- `not (can_manage or driver_id = my_driver_id)` evaluates to NULL (not true) when the caller is not a
-- driver or the vehicle has no active trip, and an IF on NULL does not raise. The checks now treat NULL as 'no'.

CREATE OR REPLACE FUNCTION public.start_trip(p_trip_id uuid, p_start_mileage numeric DEFAULT NULL::numeric, p_latitude double precision DEFAULT NULL::double precision, p_longitude double precision DEFAULT NULL::double precision)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare
  t public.trips%rowtype;
  v_driver uuid := public.operations_current_driver_id();
begin
  select * into t from public.trips where id = p_trip_id and tenant_id = public.current_tenant_id() for update;
  if not found then
    raise exception 'Trip not found' using errcode = '02000';
  end if;
  if not (public.operations_can_manage() or coalesce(t.driver_id = v_driver, false)) then
    raise exception 'Only the assigned driver or a manager can start this trip' using errcode = '42501';
  end if;
  if t.status <> 'planned' then
    raise exception 'Trip is %, it cannot be started', t.status using errcode = '22023';
  end if;
  perform public.operations_assert_driver_can_drive(t.driver_id, current_date);
  if not exists (select 1 from public.vehicles where id = t.vehicle_id and status = 'active' and deleted_at is null) then
    raise exception 'Vehicle is not available' using errcode = '23514';
  end if;
  perform public.operations_apply_odometer(t.vehicle_id, p_start_mileage);
  perform set_config('operations.internal', '1', true);
  update public.trips
     set status = 'in_progress', started_at = now(),
         start_mileage = coalesce(p_start_mileage, (select current_mileage from public.vehicles where id = t.vehicle_id)),
         start_latitude = p_latitude, start_longitude = p_longitude
   where id = t.id;
  perform set_config('operations.internal', '0', true);
end;
$function$;

CREATE OR REPLACE FUNCTION public.end_trip(p_trip_id uuid, p_end_mileage numeric DEFAULT NULL::numeric, p_latitude double precision DEFAULT NULL::double precision, p_longitude double precision DEFAULT NULL::double precision)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare
  t public.trips%rowtype;
  v_driver uuid := public.operations_current_driver_id();
  v_km numeric;
begin
  select * into t from public.trips where id = p_trip_id and tenant_id = public.current_tenant_id() for update;
  if not found then
    raise exception 'Trip not found' using errcode = '02000';
  end if;
  if not (public.operations_can_manage() or coalesce(t.driver_id = v_driver, false)) then
    raise exception 'Only the assigned driver or a manager can end this trip' using errcode = '42501';
  end if;
  if t.status <> 'in_progress' then
    raise exception 'Trip is %, it cannot be ended', t.status using errcode = '22023';
  end if;
  if p_end_mileage is not null and t.start_mileage is not null and p_end_mileage < t.start_mileage then
    raise exception 'End mileage can''t be lower than the start mileage (%)', t.start_mileage using errcode = '22023';
  end if;
  perform public.operations_apply_odometer(t.vehicle_id, p_end_mileage);
  v_km := public.operations_trip_gps_distance_km(t.id);
  perform set_config('operations.internal', '1', true);
  update public.trips
     set status = 'completed', ended_at = now(),
         planned_end = greatest(now(), planned_start + interval '1 second'),
         end_mileage = p_end_mileage, end_latitude = p_latitude, end_longitude = p_longitude,
         distance_gps_km = v_km
   where id = t.id;
  perform set_config('operations.internal', '0', true);
  return jsonb_build_object(
    'distance_odometer_km', case when p_end_mileage is not null and t.start_mileage is not null then p_end_mileage - t.start_mileage end,
    'distance_gps_km', v_km);
end;
$function$;

CREATE OR REPLACE FUNCTION public.record_gps_batch(p_vehicle_id uuid, p_points jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare
  v_tenant uuid := public.current_tenant_id();
  v_driver uuid := public.operations_current_driver_id();
  v_trip uuid;
  v_trip_started timestamptz;
  v_trip_driver uuid;
  pt jsonb;
  v_lat double precision;
  v_lng double precision;
  v_at timestamptz;
  v_acc integer := 0;
  v_rej integer := 0;
  v_rows integer;
begin
  if v_tenant is null then
    raise exception 'Not signed in to a tenant' using errcode = '42501';
  end if;
  if not exists (select 1 from public.vehicles where id = p_vehicle_id and tenant_id = v_tenant and deleted_at is null) then
    raise exception 'Vehicle not found' using errcode = '02000';
  end if;
  select id, started_at, driver_id into v_trip, v_trip_started, v_trip_driver
    from public.trips where vehicle_id = p_vehicle_id and status = 'in_progress' limit 1;
  if not (public.operations_can_manage() or coalesce(v_driver is not null and v_trip_driver = v_driver, false)) then
    raise exception 'Not authorised to report location for this vehicle' using errcode = '42501';
  end if;

  for pt in select * from jsonb_array_elements(coalesce(p_points, '[]'::jsonb)) loop
    begin
      v_lat := (pt ->> 'latitude')::double precision;
      v_lng := (pt ->> 'longitude')::double precision;
      v_at := (pt ->> 'recorded_at')::timestamptz;
      if v_lat is null or v_lng is null or v_at is null
         or v_lat not between -90 and 90 or v_lng not between -180 and 180
         or v_at > now() + interval '5 minutes' or v_at < now() - interval '7 days' then
        v_rej := v_rej + 1;
        continue;
      end if;
      insert into public.gps_locations (tenant_id, vehicle_id, trip_id, latitude, longitude, speed_kmh, heading, accuracy_m, recorded_at)
      values (v_tenant, p_vehicle_id,
              case when v_trip is not null and v_at >= v_trip_started - interval '1 minute' then v_trip end,
              v_lat, v_lng,
              (pt ->> 'speed_kmh')::double precision, (pt ->> 'heading')::double precision,
              (pt ->> 'accuracy_m')::double precision, v_at)
      on conflict (vehicle_id, recorded_at) do nothing;
      get diagnostics v_rows = row_count;
      if v_rows = 1 then v_acc := v_acc + 1; else v_rej := v_rej + 1; end if;
    exception when others then
      v_rej := v_rej + 1;
    end;
  end loop;
  return jsonb_build_object('accepted', v_acc, 'rejected', v_rej, 'trip_id', v_trip);
end;
$function$;
