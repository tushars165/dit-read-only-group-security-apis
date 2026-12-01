-- Phase 5 (Developer B): fleet, drivers, assignments, trips, GPS tracking, fuel, maintenance,
-- inspections, documents and fleet alerts.
-- Depends on: operations foundation, clients/sites, security admin, guard tours (helpers) and workforce employees.
--
-- GPS points are written only through record_gps_batch(); nothing is ever generated or estimated.
-- Distances are reported only when real data exists (odometer readings, or enough GPS points).

-- ------------------------------------------------------------------ vehicles
create table if not exists public.vehicles (
  id uuid primary key default gen_random_uuid(),
  tenant_id uuid not null default public.current_tenant_id() references public.tenants (id),
  registration_number text not null check (length(btrim(registration_number)) > 0),
  vehicle_type text not null default 'car'
    check (vehicle_type in ('car', 'van', 'truck', 'motorcycle', 'bus', 'other')),
  make text,
  model text,
  year integer check (year is null or year between 1950 and 2100),
  vin text,
  fuel_type text not null default 'petrol'
    check (fuel_type in ('petrol', 'diesel', 'electric', 'hybrid', 'lpg', 'other')),
  status text not null default 'active' check (status in ('active', 'maintenance', 'retired')),
  current_mileage numeric(10, 1) not null default 0 check (current_mileage >= 0),
  site_id uuid,
  notes text,
  created_by uuid default auth.uid(),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  deleted_at timestamptz,
  unique (id, tenant_id),
  foreign key (site_id, tenant_id) references public.sites (id, tenant_id)
);
create unique index if not exists vehicles_registration_uidx
  on public.vehicles (tenant_id, lower(registration_number)) where deleted_at is null;
create index if not exists vehicles_tenant_status_idx on public.vehicles (tenant_id, status);

-- Raises the vehicle's mileage; refuses a reading below what is already recorded.
create or replace function public.operations_apply_odometer(p_vehicle uuid, p_value numeric)
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  v_current numeric;
begin
  if p_value is null then
    return;
  end if;
  select current_mileage into v_current from public.vehicles where id = p_vehicle for update;
  if v_current is null then
    raise exception 'Vehicle not found' using errcode = '02000';
  end if;
  if p_value < v_current then
    raise exception 'Odometer reading % is lower than the recorded mileage %', p_value, v_current using errcode = '22023';
  end if;
  update public.vehicles set current_mileage = p_value where id = p_vehicle and current_mileage <> p_value;
end;
$$;
revoke all on function public.operations_apply_odometer(uuid, numeric) from public, anon, authenticated;

-- ------------------------------------------------------------------- drivers
create table if not exists public.drivers (
  id uuid primary key default gen_random_uuid(),
  tenant_id uuid not null default public.current_tenant_id() references public.tenants (id),
  employee_id uuid not null references public.employees (id),
  license_number text,
  license_class text,
  license_expiry date,
  status text not null default 'active' check (status in ('active', 'inactive', 'suspended')),
  notes text,
  created_by uuid default auth.uid(),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  deleted_at timestamptz,
  unique (id, tenant_id)
);
create unique index if not exists drivers_employee_uidx on public.drivers (tenant_id, employee_id) where deleted_at is null;

create or replace function public.drivers_check_employee()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
begin
  if not exists (select 1 from public.employees e where e.id = new.employee_id and e.tenant_id = new.tenant_id) then
    raise exception 'Employee does not belong to this tenant' using errcode = '23503';
  end if;
  return new;
end;
$$;
drop trigger if exists drivers_check_employee on public.drivers;
create trigger drivers_check_employee before insert or update of employee_id, tenant_id on public.drivers
  for each row execute function public.drivers_check_employee();

-- The active driver behind the signed-in user (employees.user_id), if any.
create or replace function public.operations_current_driver_id()
returns uuid
language sql
stable
security definer
set search_path = public
as $$
  select d.id
  from public.drivers d
  join public.employees e on e.id = d.employee_id
  where e.user_id = auth.uid()
    and d.tenant_id = public.current_tenant_id()
    and d.deleted_at is null
    and d.status = 'active'
  limit 1
$$;
revoke all on function public.operations_current_driver_id() from public, anon;
grant execute on function public.operations_current_driver_id() to authenticated;

-- Shared rule: a driver must be active with a recorded, unexpired license on the given date.
create or replace function public.operations_assert_driver_can_drive(p_driver uuid, p_on date)
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  d public.drivers%rowtype;
  e_status text;
begin
  select * into d from public.drivers where id = p_driver and deleted_at is null;
  if not found or d.status <> 'active' then
    raise exception 'Driver must be active' using errcode = '23514';
  end if;
  select employment_status into e_status from public.employees where id = d.employee_id;
  if e_status is distinct from 'active' then
    raise exception 'Driver''s employee record must be active' using errcode = '23514';
  end if;
  if d.license_number is null or d.license_expiry is null then
    raise exception 'Driver license details are missing' using errcode = '23514';
  end if;
  if d.license_expiry < p_on then
    raise exception 'Driver license expired on %', d.license_expiry using errcode = '23514';
  end if;
end;
$$;
revoke all on function public.operations_assert_driver_can_drive(uuid, date) from public, anon, authenticated;

-- ------------------------------------------------------ vehicle_assignments
-- Kept as history: ended or cancelled, never deleted. Handover/return record mileage and condition notes.
create table if not exists public.vehicle_assignments (
  id uuid primary key default gen_random_uuid(),
  tenant_id uuid not null default public.current_tenant_id() references public.tenants (id),
  vehicle_id uuid not null,
  driver_id uuid not null,
  site_id uuid,
  start_at timestamptz not null default now(),
  end_at timestamptz,
  status text not null default 'active' check (status in ('active', 'ended', 'cancelled')),
  handover_mileage numeric(10, 1) check (handover_mileage is null or handover_mileage >= 0),
  handover_notes text,
  return_mileage numeric(10, 1) check (return_mileage is null or return_mileage >= 0),
  return_notes text,
  created_by uuid default auth.uid(),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  unique (id, tenant_id),
  check (end_at is null or end_at > start_at),
  foreign key (vehicle_id, tenant_id) references public.vehicles (id, tenant_id),
  foreign key (driver_id, tenant_id) references public.drivers (id, tenant_id),
  foreign key (site_id, tenant_id) references public.sites (id, tenant_id),
  constraint vehicle_assignments_no_overlap exclude using gist (
    vehicle_id with =,
    tstzrange(start_at, coalesce(end_at, 'infinity'::timestamptz)) with &&
  ) where (status <> 'cancelled')
);
create index if not exists vehicle_assignments_vehicle_idx on public.vehicle_assignments (tenant_id, vehicle_id, start_at desc);
create index if not exists vehicle_assignments_driver_idx on public.vehicle_assignments (tenant_id, driver_id, start_at desc);

create or replace function public.vehicle_assignments_validate()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
declare
  v_status text;
begin
  if new.status <> 'active' then
    return new;
  end if;
  select status into v_status from public.vehicles where id = new.vehicle_id and deleted_at is null;
  if v_status is distinct from 'active' then
    raise exception 'Vehicle is % and cannot be assigned', coalesce(v_status, 'unavailable') using errcode = '23514';
  end if;
  perform public.operations_assert_driver_can_drive(new.driver_id, (new.start_at at time zone 'utc')::date);
  return new;
end;
$$;
drop trigger if exists vehicle_assignments_validate on public.vehicle_assignments;
create trigger vehicle_assignments_validate before insert or update on public.vehicle_assignments
  for each row execute function public.vehicle_assignments_validate();

create or replace function public.vehicle_assignments_handover()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
begin
  perform public.operations_apply_odometer(new.vehicle_id, new.handover_mileage);
  return new;
end;
$$;
drop trigger if exists vehicle_assignments_handover on public.vehicle_assignments;
create trigger vehicle_assignments_handover after insert on public.vehicle_assignments
  for each row execute function public.vehicle_assignments_handover();

-- Returns the vehicle: closes the assignment now and records the final mileage.
create or replace function public.return_vehicle(p_assignment_id uuid, p_mileage numeric, p_notes text default null)
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  a public.vehicle_assignments%rowtype;
begin
  if not public.operations_can_manage() then
    raise exception 'Not allowed' using errcode = '42501';
  end if;
  select * into a from public.vehicle_assignments
   where id = p_assignment_id and tenant_id = public.current_tenant_id() for update;
  if not found then
    raise exception 'Assignment not found' using errcode = '02000';
  end if;
  if a.status <> 'active' then
    raise exception 'Assignment is already %', a.status using errcode = '22023';
  end if;
  if exists (select 1 from public.trips t where t.vehicle_id = a.vehicle_id and t.status = 'in_progress') then
    raise exception 'The vehicle has a trip in progress; end the trip first' using errcode = '22023';
  end if;
  perform public.operations_apply_odometer(a.vehicle_id, p_mileage);
  update public.vehicle_assignments
     set status = 'ended', end_at = greatest(now(), a.start_at + interval '1 second'),
         return_mileage = p_mileage, return_notes = p_notes
   where id = a.id;
end;
$$;

-- -------------------------------------------------------------------- trips
create table if not exists public.trips (
  id uuid primary key default gen_random_uuid(),
  tenant_id uuid not null default public.current_tenant_id() references public.tenants (id),
  vehicle_id uuid not null,
  driver_id uuid not null,
  status text not null default 'planned' check (status in ('planned', 'in_progress', 'completed', 'cancelled')),
  purpose text,
  origin_text text,
  destination_text text,
  planned_start timestamptz not null default now(),
  planned_end timestamptz,
  started_at timestamptz,
  ended_at timestamptz,
  start_mileage numeric(10, 1) check (start_mileage is null or start_mileage >= 0),
  end_mileage numeric(10, 1) check (end_mileage is null or end_mileage >= 0),
  start_latitude double precision,
  start_longitude double precision,
  end_latitude double precision,
  end_longitude double precision,
  distance_gps_km numeric(10, 2),
  notes text,
  created_by uuid default auth.uid(),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  unique (id, tenant_id),
  check (planned_end is null or planned_end > planned_start),
  check (end_mileage is null or start_mileage is null or end_mileage >= start_mileage),
  foreign key (vehicle_id, tenant_id) references public.vehicles (id, tenant_id),
  foreign key (driver_id, tenant_id) references public.drivers (id, tenant_id),
  constraint trips_vehicle_no_overlap exclude using gist (
    vehicle_id with =,
    tstzrange(planned_start, coalesce(planned_end, 'infinity'::timestamptz)) with &&
  ) where (status in ('planned', 'in_progress')),
  constraint trips_driver_no_overlap exclude using gist (
    driver_id with =,
    tstzrange(planned_start, coalesce(planned_end, 'infinity'::timestamptz)) with &&
  ) where (status in ('planned', 'in_progress'))
);
create unique index if not exists trips_one_active_per_vehicle_uidx on public.trips (vehicle_id) where status = 'in_progress';
create unique index if not exists trips_one_active_per_driver_uidx on public.trips (driver_id) where status = 'in_progress';
create index if not exists trips_vehicle_idx on public.trips (tenant_id, vehicle_id, planned_start desc);
create index if not exists trips_driver_idx on public.trips (tenant_id, driver_id, planned_start desc);
create index if not exists trips_status_idx on public.trips (tenant_id, status);

create or replace function public.trips_guard()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
declare
  v_status text;
begin
  if tg_op = 'UPDATE' and new.status is distinct from old.status then
    -- Only start_trip()/end_trip() move a trip along; managers may cancel a planned trip directly.
    if not (old.status = 'planned' and new.status = 'cancelled')
       and current_setting('operations.internal', true) is distinct from '1' then
      raise exception 'Use start trip / end trip to change a trip''s status' using errcode = '23514';
    end if;
  end if;
  if tg_op = 'UPDATE' and old.status in ('completed', 'cancelled') and new.status = old.status
     and current_setting('operations.internal', true) is distinct from '1'
     and (new.vehicle_id, new.driver_id, new.planned_start) is distinct from (old.vehicle_id, old.driver_id, old.planned_start) then
    raise exception 'A finished trip cannot be rescheduled' using errcode = '23514';
  end if;

  if new.status in ('planned', 'in_progress')
     and (tg_op = 'INSERT' or (new.vehicle_id, new.driver_id) is distinct from (old.vehicle_id, old.driver_id)) then
    select status into v_status from public.vehicles where id = new.vehicle_id and deleted_at is null;
    if v_status is distinct from 'active' then
      raise exception 'Vehicle is % and cannot be used for a trip', coalesce(v_status, 'unavailable') using errcode = '23514';
    end if;
    perform public.operations_assert_driver_can_drive(new.driver_id, (new.planned_start at time zone 'utc')::date);
  end if;
  return new;
end;
$$;
drop trigger if exists trips_guard on public.trips;
create trigger trips_guard before insert or update on public.trips
  for each row execute function public.trips_guard();

-- ------------------------------------------------------------ gps_locations
create table if not exists public.gps_locations (
  id bigint generated always as identity primary key,
  tenant_id uuid not null references public.tenants (id),
  vehicle_id uuid not null,
  trip_id uuid,
  latitude double precision not null check (latitude between -90 and 90),
  longitude double precision not null check (longitude between -180 and 180),
  speed_kmh double precision check (speed_kmh is null or speed_kmh >= 0),
  heading double precision check (heading is null or heading between 0 and 360),
  accuracy_m double precision check (accuracy_m is null or accuracy_m >= 0),
  recorded_at timestamptz not null,
  received_at timestamptz not null default now(),
  source text not null default 'driver_app',
  foreign key (vehicle_id, tenant_id) references public.vehicles (id, tenant_id),
  foreign key (trip_id, tenant_id) references public.trips (id, tenant_id),
  unique (vehicle_id, recorded_at)
);
create index if not exists gps_locations_vehicle_time_idx on public.gps_locations (tenant_id, vehicle_id, recorded_at desc);
create index if not exists gps_locations_trip_time_idx on public.gps_locations (tenant_id, trip_id, recorded_at);
create index if not exists gps_locations_received_idx on public.gps_locations (received_at);

create or replace view public.vehicle_latest_location
with (security_invoker = true) as
select distinct on (g.vehicle_id)
  g.vehicle_id, g.tenant_id, g.trip_id, g.latitude, g.longitude, g.speed_kmh, g.heading, g.accuracy_m,
  g.recorded_at, g.received_at
from public.gps_locations g
order by g.vehicle_id, g.recorded_at desc;
grant select on public.vehicle_latest_location to authenticated;

create or replace function public.operations_trip_gps_distance_km(p_trip uuid)
returns numeric
language plpgsql
stable
security definer
set search_path = public
as $$
declare
  r record;
  v_prev_lat double precision;
  v_prev_lng double precision;
  v_prev_at timestamptz;
  v_have_prev boolean := false;
  v_total double precision := 0;
  v_n integer := 0;
  d double precision;
  dt double precision;
begin
  for r in
    select latitude, longitude, recorded_at from public.gps_locations
    where trip_id = p_trip and (accuracy_m is null or accuracy_m <= 100)
    order by recorded_at
  loop
    v_n := v_n + 1;
    if v_have_prev then
      d := public.operations_distance_m(v_prev_lat, v_prev_lng, r.latitude, r.longitude);
      dt := extract(epoch from r.recorded_at - v_prev_at);
      -- Ignore impossible jumps (> 250 km/h) so GPS glitches don't inflate the distance.
      if dt > 0 and (d / dt) * 3.6 <= 250 then
        v_total := v_total + d;
      end if;
    end if;
    v_prev_lat := r.latitude; v_prev_lng := r.longitude; v_prev_at := r.recorded_at; v_have_prev := true;
  end loop;
  if v_n < 2 then
    return null;  -- not enough real data: never estimate
  end if;
  return round((v_total / 1000)::numeric, 2);
end;
$$;
revoke all on function public.operations_trip_gps_distance_km(uuid) from public, anon, authenticated;

create or replace function public.start_trip(
  p_trip_id uuid, p_start_mileage numeric default null,
  p_latitude double precision default null, p_longitude double precision default null
) returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  t public.trips%rowtype;
  v_driver uuid := public.operations_current_driver_id();
begin
  select * into t from public.trips where id = p_trip_id and tenant_id = public.current_tenant_id() for update;
  if not found then
    raise exception 'Trip not found' using errcode = '02000';
  end if;
  if not (public.operations_can_manage() or t.driver_id = v_driver) then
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
$$;

create or replace function public.end_trip(
  p_trip_id uuid, p_end_mileage numeric default null,
  p_latitude double precision default null, p_longitude double precision default null
) returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  t public.trips%rowtype;
  v_driver uuid := public.operations_current_driver_id();
  v_km numeric;
begin
  select * into t from public.trips where id = p_trip_id and tenant_id = public.current_tenant_id() for update;
  if not found then
    raise exception 'Trip not found' using errcode = '02000';
  end if;
  if not (public.operations_can_manage() or t.driver_id = v_driver) then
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
$$;

-- Accepts a batch of GPS fixes for a vehicle. Authorised for the driver of the vehicle's active trip,
-- or a manager. Invalid, future-dated, stale (> 7 days) and duplicate points are counted and skipped.
create or replace function public.record_gps_batch(p_vehicle_id uuid, p_points jsonb)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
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
  if not (public.operations_can_manage() or (v_driver is not null and v_trip_driver = v_driver)) then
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
$$;

-- Retention: raw GPS points older than the given number of days are deleted (default 90).
create or replace function public.operations_purge_gps_locations(p_days integer default 90)
returns integer
language plpgsql
security definer
set search_path = public
as $$
declare
  v_n integer;
begin
  delete from public.gps_locations where recorded_at < now() - make_interval(days => greatest(p_days, 7));
  get diagnostics v_n = row_count;
  return v_n;
end;
$$;
revoke all on function public.operations_purge_gps_locations(integer) from public, anon, authenticated;

-- ---------------------------------------------------------------- fuel_logs
create table if not exists public.fuel_logs (
  id uuid primary key default gen_random_uuid(),
  tenant_id uuid not null default public.current_tenant_id() references public.tenants (id),
  vehicle_id uuid not null,
  driver_id uuid,
  trip_id uuid,
  filled_at timestamptz not null default now(),
  litres numeric(8, 2) not null check (litres > 0),
  total_cost numeric(12, 2) check (total_cost is null or total_cost >= 0),
  currency text check (currency is null or length(currency) = 3),
  odometer numeric(10, 1) check (odometer is null or odometer >= 0),
  full_tank boolean not null default true,
  station text,
  notes text,
  created_by uuid default auth.uid(),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  unique (id, tenant_id),
  foreign key (vehicle_id, tenant_id) references public.vehicles (id, tenant_id),
  foreign key (driver_id, tenant_id) references public.drivers (id, tenant_id),
  foreign key (trip_id, tenant_id) references public.trips (id, tenant_id)
);
create index if not exists fuel_logs_vehicle_idx on public.fuel_logs (tenant_id, vehicle_id, filled_at desc);

-- ------------------------------------------------------- maintenance_records
create table if not exists public.maintenance_records (
  id uuid primary key default gen_random_uuid(),
  tenant_id uuid not null default public.current_tenant_id() references public.tenants (id),
  vehicle_id uuid not null,
  maintenance_type text not null default 'service'
    check (maintenance_type in ('service', 'repair', 'tyres', 'brakes', 'battery', 'inspection', 'other')),
  status text not null default 'scheduled' check (status in ('scheduled', 'in_progress', 'completed', 'cancelled')),
  scheduled_date date,
  completed_date date,
  odometer numeric(10, 1) check (odometer is null or odometer >= 0),
  provider text,
  cost numeric(12, 2) check (cost is null or cost >= 0),
  currency text check (currency is null or length(currency) = 3),
  description text,
  next_due_date date,
  next_due_mileage numeric(10, 1),
  created_by uuid default auth.uid(),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  unique (id, tenant_id),
  foreign key (vehicle_id, tenant_id) references public.vehicles (id, tenant_id),
  check (status <> 'completed' or completed_date is not null)
);
create index if not exists maintenance_vehicle_idx on public.maintenance_records (tenant_id, vehicle_id, scheduled_date desc);

-- A vehicle in maintenance can't be assigned or used; it returns to service when no work is in progress.
create or replace function public.maintenance_sync_vehicle()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
begin
  if new.status = 'in_progress'
     and exists (select 1 from public.trips t where t.vehicle_id = new.vehicle_id and t.status = 'in_progress') then
    raise exception 'The vehicle has a trip in progress' using errcode = '22023';
  end if;
  if new.status = 'completed' then
    perform public.operations_apply_odometer(new.vehicle_id, new.odometer);
  end if;
  update public.vehicles v
     set status = case
       when exists (select 1 from public.maintenance_records m where m.vehicle_id = v.id and m.status = 'in_progress') then 'maintenance'
       when v.status = 'maintenance' then 'active'
       else v.status end
   where v.id = new.vehicle_id and v.status <> 'retired';
  return new;
end;
$$;
drop trigger if exists maintenance_sync_vehicle on public.maintenance_records;
create trigger maintenance_sync_vehicle after insert or update on public.maintenance_records
  for each row execute function public.maintenance_sync_vehicle();

create or replace function public.fuel_logs_apply_odometer()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
begin
  perform public.operations_apply_odometer(new.vehicle_id, new.odometer);
  return new;
end;
$$;
drop trigger if exists fuel_logs_apply_odometer on public.fuel_logs;
create trigger fuel_logs_apply_odometer after insert on public.fuel_logs
  for each row execute function public.fuel_logs_apply_odometer();

-- ------------------------------------------------------- vehicle_inspections
create table if not exists public.vehicle_inspections (
  id uuid primary key default gen_random_uuid(),
  tenant_id uuid not null default public.current_tenant_id() references public.tenants (id),
  vehicle_id uuid not null,
  driver_id uuid,
  inspected_at timestamptz not null default now(),
  odometer numeric(10, 1) check (odometer is null or odometer >= 0),
  result text not null default 'pass' check (result in ('pass', 'needs_attention', 'fail')),
  checklist jsonb not null default '[]'::jsonb,
  notes text,
  next_due_date date,
  created_by uuid default auth.uid(),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  unique (id, tenant_id),
  foreign key (vehicle_id, tenant_id) references public.vehicles (id, tenant_id),
  foreign key (driver_id, tenant_id) references public.drivers (id, tenant_id)
);
create index if not exists vehicle_inspections_vehicle_idx on public.vehicle_inspections (tenant_id, vehicle_id, inspected_at desc);

drop trigger if exists vehicle_inspections_apply_odometer on public.vehicle_inspections;
create trigger vehicle_inspections_apply_odometer after insert on public.vehicle_inspections
  for each row execute function public.fuel_logs_apply_odometer();

-- ---------------------------------------------------------- vehicle_documents
create table if not exists public.vehicle_documents (
  id uuid primary key default gen_random_uuid(),
  tenant_id uuid not null default public.current_tenant_id() references public.tenants (id),
  vehicle_id uuid not null,
  document_type text not null default 'other'
    check (document_type in ('registration', 'insurance', 'permit', 'inspection_certificate', 'other')),
  name text not null check (length(btrim(name)) > 0),
  document_number text,
  issued_on date,
  expires_on date,
  storage_path text,
  mime_type text,
  size_bytes bigint check (size_bytes is null or size_bytes >= 0),
  created_by uuid default auth.uid(),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  unique (id, tenant_id),
  foreign key (vehicle_id, tenant_id) references public.vehicles (id, tenant_id),
  check (issued_on is null or expires_on is null or expires_on >= issued_on)
);
create index if not exists vehicle_documents_vehicle_idx on public.vehicle_documents (tenant_id, vehicle_id);
create index if not exists vehicle_documents_expiry_idx on public.vehicle_documents (tenant_id, expires_on);

-- --------------------------------------------------------------- fleet_alerts
create table if not exists public.fleet_alerts (
  id uuid primary key default gen_random_uuid(),
  tenant_id uuid not null references public.tenants (id),
  alert_type text not null
    check (alert_type in ('document_expiring', 'document_expired', 'maintenance_due', 'inspection_due', 'tracking_inactive', 'license_expiring')),
  severity text not null default 'medium' check (severity in ('low', 'medium', 'high', 'critical')),
  vehicle_id uuid,
  driver_id uuid,
  trip_id uuid,
  message text not null,
  status text not null default 'open' check (status in ('open', 'acknowledged', 'resolved')),
  dedupe_key text not null,
  acknowledged_by uuid,
  acknowledged_at timestamptz,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  unique (id, tenant_id),
  unique (tenant_id, dedupe_key)
);
-- Links (also enforce tenant match) so clients can embed the vehicle on an alert.
do $$
begin
  if not exists (select 1 from pg_constraint where conname = 'fleet_alerts_vehicle_fk') then
    alter table public.fleet_alerts add constraint fleet_alerts_vehicle_fk
      foreign key (vehicle_id, tenant_id) references public.vehicles (id, tenant_id);
  end if;
  if not exists (select 1 from pg_constraint where conname = 'fleet_alerts_driver_fk') then
    alter table public.fleet_alerts add constraint fleet_alerts_driver_fk
      foreign key (driver_id, tenant_id) references public.drivers (id, tenant_id);
  end if;
  if not exists (select 1 from pg_constraint where conname = 'fleet_alerts_trip_fk') then
    alter table public.fleet_alerts add constraint fleet_alerts_trip_fk
      foreign key (trip_id, tenant_id) references public.trips (id, tenant_id);
  end if;
end $$;
create index if not exists fleet_alerts_tenant_status_idx on public.fleet_alerts (tenant_id, status, created_at desc);

drop trigger if exists fleet_alerts_track_ack on public.fleet_alerts;
create trigger fleet_alerts_track_ack before update on public.fleet_alerts
  for each row execute function public.security_alerts_track_ack();

-- Generates document-expiry, maintenance, inspection, licence and tracking alerts.
-- p_tenant null = every tenant (scheduled job).
create or replace function public.operations_evaluate_fleet(p_tenant uuid default null)
returns integer
language plpgsql
security definer
set search_path = public
as $$
declare
  v_before bigint;
  v_after bigint;
begin
  select count(*) into v_before from public.fleet_alerts where p_tenant is null or tenant_id = p_tenant;

  insert into public.fleet_alerts (tenant_id, alert_type, severity, vehicle_id, message, dedupe_key)
  select d.tenant_id,
         case when d.expires_on < current_date then 'document_expired' else 'document_expiring' end,
         case when d.expires_on < current_date then 'high' else 'medium' end,
         d.vehicle_id,
         initcap(replace(d.document_type, '_', ' ')) || ' "' || d.name || '" for ' || v.registration_number
           || case when d.expires_on < current_date then ' expired on ' else ' expires on ' end || d.expires_on,
         'doc:' || d.id || ':' || d.expires_on
  from public.vehicle_documents d
  join public.vehicles v on v.id = d.vehicle_id and v.deleted_at is null and v.status <> 'retired'
  where d.expires_on is not null and d.expires_on <= current_date + 30
    and (p_tenant is null or d.tenant_id = p_tenant)
  on conflict (tenant_id, dedupe_key) do nothing;

  insert into public.fleet_alerts (tenant_id, alert_type, severity, vehicle_id, driver_id, message, dedupe_key)
  select dr.tenant_id, 'license_expiring',
         case when dr.license_expiry < current_date then 'high' else 'medium' end,
         null, dr.id,
         'Driving license of ' || e.full_name || (case when dr.license_expiry < current_date then ' expired on ' else ' expires on ' end) || dr.license_expiry,
         'lic:' || dr.id || ':' || dr.license_expiry
  from public.drivers dr join public.employees e on e.id = dr.employee_id
  where dr.deleted_at is null and dr.status = 'active' and dr.license_expiry is not null
    and dr.license_expiry <= current_date + 30 and (p_tenant is null or dr.tenant_id = p_tenant)
  on conflict (tenant_id, dedupe_key) do nothing;

  insert into public.fleet_alerts (tenant_id, alert_type, severity, vehicle_id, message, dedupe_key)
  select m.tenant_id, 'maintenance_due',
         case when m.scheduled_date < current_date then 'high' else 'medium' end,
         m.vehicle_id,
         initcap(m.maintenance_type) || ' for ' || v.registration_number || ' scheduled ' || m.scheduled_date,
         'maint:' || m.id
  from public.maintenance_records m join public.vehicles v on v.id = m.vehicle_id and v.deleted_at is null
  where m.status = 'scheduled' and m.scheduled_date is not null and m.scheduled_date <= current_date + 7
    and (p_tenant is null or m.tenant_id = p_tenant)
  on conflict (tenant_id, dedupe_key) do nothing;

  -- Next service from the latest completed record per vehicle and type (date, or within 500 km of the mileage).
  insert into public.fleet_alerts (tenant_id, alert_type, severity, vehicle_id, message, dedupe_key)
  select m.tenant_id, 'maintenance_due', 'medium', m.vehicle_id,
         initcap(m.maintenance_type) || ' is due for ' || v.registration_number
           || coalesce(' by ' || m.next_due_date, '') || coalesce(' at ' || m.next_due_mileage || ' km', ''),
         'maint-next:' || m.id
  from public.maintenance_records m join public.vehicles v on v.id = m.vehicle_id and v.deleted_at is null and v.status <> 'retired'
  where m.status = 'completed'
    and m.id = (select m2.id from public.maintenance_records m2
                where m2.vehicle_id = m.vehicle_id and m2.maintenance_type = m.maintenance_type and m2.status = 'completed'
                order by m2.completed_date desc, m2.created_at desc limit 1)
    and ((m.next_due_date is not null and m.next_due_date <= current_date + 7)
         or (m.next_due_mileage is not null and v.current_mileage >= m.next_due_mileage - 500))
    and (p_tenant is null or m.tenant_id = p_tenant)
  on conflict (tenant_id, dedupe_key) do nothing;

  insert into public.fleet_alerts (tenant_id, alert_type, severity, vehicle_id, message, dedupe_key)
  select i.tenant_id, 'inspection_due', 'medium', i.vehicle_id,
         'Inspection due for ' || v.registration_number || ' by ' || i.next_due_date, 'insp:' || i.id
  from public.vehicle_inspections i join public.vehicles v on v.id = i.vehicle_id and v.deleted_at is null and v.status <> 'retired'
  where i.next_due_date is not null and i.next_due_date <= current_date + 7
    and i.id = (select i2.id from public.vehicle_inspections i2 where i2.vehicle_id = i.vehicle_id order by i2.inspected_at desc limit 1)
    and (p_tenant is null or i.tenant_id = p_tenant)
  on conflict (tenant_id, dedupe_key) do nothing;

  -- Active trips that stopped reporting for 15+ minutes (one alert per trip per hour).
  insert into public.fleet_alerts (tenant_id, alert_type, severity, vehicle_id, driver_id, trip_id, message, dedupe_key)
  select t.tenant_id, 'tracking_inactive', 'medium', t.vehicle_id, t.driver_id, t.id,
         'No GPS updates from ' || v.registration_number || ' for over 15 minutes',
         'track:' || t.id || ':' || to_char(now(), 'YYYYMMDDHH24')
  from public.trips t join public.vehicles v on v.id = t.vehicle_id
  where t.status = 'in_progress' and t.started_at < now() - interval '15 minutes'
    and (p_tenant is null or t.tenant_id = p_tenant)
    and not exists (select 1 from public.gps_locations g where g.vehicle_id = t.vehicle_id and g.recorded_at > now() - interval '15 minutes')
  on conflict (tenant_id, dedupe_key) do nothing;

  select count(*) into v_after from public.fleet_alerts where p_tenant is null or tenant_id = p_tenant;
  return (v_after - v_before)::integer;
end;
$$;
revoke all on function public.operations_evaluate_fleet(uuid) from public, anon, authenticated;

create or replace function public.evaluate_my_tenant_fleet()
returns integer
language sql
security definer
set search_path = public
as $$
  select public.operations_evaluate_fleet(public.current_tenant_id()) where public.current_tenant_id() is not null
$$;
revoke all on function public.evaluate_my_tenant_fleet() from public, anon;

grant execute on function public.return_vehicle(uuid, numeric, text) to authenticated;
grant execute on function public.start_trip(uuid, numeric, double precision, double precision) to authenticated;
grant execute on function public.end_trip(uuid, numeric, double precision, double precision) to authenticated;
grant execute on function public.record_gps_batch(uuid, jsonb) to authenticated;
grant execute on function public.evaluate_my_tenant_fleet() to authenticated;

do $$
begin
  create extension if not exists pg_cron;
  perform cron.unschedule(jobid) from cron.job where jobname in ('operations-evaluate-fleet', 'operations-purge-gps');
  perform cron.schedule('operations-evaluate-fleet', '*/15 * * * *', 'select public.operations_evaluate_fleet(null)');
  perform cron.schedule('operations-purge-gps', '30 3 * * *', 'select public.operations_purge_gps_locations(90)');
exception when others then
  raise notice 'pg_cron not scheduled: %', sqlerrm;
end $$;

-- ------------------------------------------- RLS, updated_at and audit triggers
do $$
declare
  t text;
begin
  foreach t in array array[
    'vehicles', 'drivers', 'vehicle_assignments', 'trips', 'fuel_logs',
    'maintenance_records', 'vehicle_inspections', 'vehicle_documents'
  ] loop
    execute format('alter table public.%I enable row level security', t);
    execute format('drop policy if exists %I on public.%I', t || '_select', t);
    execute format('create policy %I on public.%I for select to authenticated using (tenant_id = public.current_tenant_id())', t || '_select', t);
    execute format('drop policy if exists %I on public.%I', t || '_insert', t);
    execute format('create policy %I on public.%I for insert to authenticated with check (tenant_id = public.current_tenant_id() and public.operations_can_manage())', t || '_insert', t);
    execute format('drop policy if exists %I on public.%I', t || '_update', t);
    execute format('create policy %I on public.%I for update to authenticated using (tenant_id = public.current_tenant_id() and public.operations_can_manage()) with check (tenant_id = public.current_tenant_id())', t || '_update', t);
    execute format('drop trigger if exists %I on public.%I', t || '_set_updated_at', t);
    execute format('create trigger %I before update on public.%I for each row execute function public.set_updated_at()', t || '_set_updated_at', t);
    execute format('drop trigger if exists %I on public.%I', t || '_audit', t);
    execute format('create trigger %I after insert or update or delete on public.%I for each row execute function public.operations_audit_trigger()', t || '_audit', t);
  end loop;

  -- Documents may be removed outright; everything else is history.
  drop policy if exists vehicle_documents_delete on public.vehicle_documents;
  create policy vehicle_documents_delete on public.vehicle_documents for delete to authenticated
    using (tenant_id = public.current_tenant_id() and public.operations_can_manage());

  -- GPS points: readable by the tenant, written only by record_gps_batch().
  alter table public.gps_locations enable row level security;
  drop policy if exists gps_locations_select on public.gps_locations;
  create policy gps_locations_select on public.gps_locations for select to authenticated
    using (tenant_id = public.current_tenant_id());

  alter table public.fleet_alerts enable row level security;
  drop policy if exists fleet_alerts_select on public.fleet_alerts;
  create policy fleet_alerts_select on public.fleet_alerts for select to authenticated
    using (tenant_id = public.current_tenant_id());
  drop policy if exists fleet_alerts_update on public.fleet_alerts;
  create policy fleet_alerts_update on public.fleet_alerts for update to authenticated
    using (tenant_id = public.current_tenant_id() and public.operations_can_manage())
    with check (tenant_id = public.current_tenant_id());
  drop trigger if exists fleet_alerts_set_updated_at on public.fleet_alerts;
  create trigger fleet_alerts_set_updated_at before update on public.fleet_alerts
    for each row execute function public.set_updated_at();
end $$;

revoke insert, update, delete on public.gps_locations from authenticated, anon;

-- ------------------------------------------------ storage: vehicle-documents
insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('vehicle-documents', 'vehicle-documents', false, 10485760,
        array['image/jpeg', 'image/png', 'image/webp', 'application/pdf'])
on conflict (id) do nothing;

drop policy if exists vehicle_documents_storage_select on storage.objects;
create policy vehicle_documents_storage_select on storage.objects for select to authenticated
  using (bucket_id = 'vehicle-documents' and (storage.foldername(name))[1] = public.current_tenant_id()::text);
drop policy if exists vehicle_documents_storage_insert on storage.objects;
create policy vehicle_documents_storage_insert on storage.objects for insert to authenticated
  with check (bucket_id = 'vehicle-documents' and (storage.foldername(name))[1] = public.current_tenant_id()::text and public.operations_can_manage());
drop policy if exists vehicle_documents_storage_delete on storage.objects;
create policy vehicle_documents_storage_delete on storage.objects for delete to authenticated
  using (bucket_id = 'vehicle-documents' and (storage.foldername(name))[1] = public.current_tenant_id()::text and public.operations_can_manage());
