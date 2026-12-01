-- Fleet management suite (Developer B): vehicle lifecycle, telematics, preventive maintenance,
-- driver safety, and hours-of-service / ELD compliance, on top of the Phase 5 fleet tables.
--
-- Same rules as the rest of the module: every table has tenant_id + RLS, child rows use composite
-- (id, tenant_id) foreign keys, and state that must not be forged by the browser (telemetry, derived
-- driver events, duty-status changes) is written only by SECURITY DEFINER functions.
-- Read = internal staff (has_internal_access); write = fleet.manage.

-- ===================================================================== settings
-- One row per tenant; created on first use with these defaults.
create table if not exists public.fleet_settings (
  tenant_id uuid primary key default public.current_tenant_id() references public.tenants (id),
  speed_limit_kmh integer not null default 100 check (speed_limit_kmh between 20 and 250),
  harsh_brake_kmh_per_s numeric(5, 1) not null default 12 check (harsh_brake_kmh_per_s > 0),
  harsh_accel_kmh_per_s numeric(5, 1) not null default 10 check (harsh_accel_kmh_per_s > 0),
  idle_alert_minutes integer not null default 10 check (idle_alert_minutes between 1 and 240),
  -- Hours of service (defaults follow US FMCSA property-carrying rules; edit for your jurisdiction).
  hos_max_driving_minutes integer not null default 660 check (hos_max_driving_minutes > 0),
  hos_window_minutes integer not null default 840 check (hos_window_minutes > 0),
  hos_break_after_minutes integer not null default 480 check (hos_break_after_minutes > 0),
  hos_break_minutes integer not null default 30 check (hos_break_minutes > 0),
  hos_rest_minutes integer not null default 600 check (hos_rest_minutes > 0),
  hos_cycle_minutes integer not null default 4200 check (hos_cycle_minutes > 0),
  hos_cycle_days integer not null default 8 check (hos_cycle_days between 1 and 14),
  hos_restart_minutes integer not null default 2040 check (hos_restart_minutes > 0),
  service_warning_km integer not null default 500 check (service_warning_km >= 0),
  service_warning_days integer not null default 14 check (service_warning_days >= 0),
  updated_at timestamptz not null default now()
);

create or replace function public.fleet_cfg(p_tenant uuid)
returns public.fleet_settings
language plpgsql
security definer
set search_path = public
as $$
declare
  r public.fleet_settings;
begin
  select * into r from public.fleet_settings where tenant_id = p_tenant;
  if not found then
    insert into public.fleet_settings (tenant_id) values (p_tenant) on conflict do nothing;
    select * into r from public.fleet_settings where tenant_id = p_tenant;
  end if;
  return r;
end;
$$;
revoke all on function public.fleet_cfg(uuid) from public, anon, authenticated;

-- Extra alert types for the new features (keeps every earlier type).
alter table public.fleet_alerts drop constraint if exists fleet_alerts_alert_type_check;
alter table public.fleet_alerts add constraint fleet_alerts_alert_type_check check (alert_type in (
  'document_expiring', 'document_expired', 'maintenance_due', 'inspection_due', 'tracking_inactive',
  'license_expiring', 'inspection_failed', 'vehicle_damage',
  'preventive_maintenance', 'registration_expiring', 'insurance_expiring', 'warranty_expiring',
  'engine_fault', 'excessive_idle', 'driver_risk', 'collision', 'hos_violation', 'hos_warning'));

-- ===================================================================== lifecycle
-- Procurement -> in service -> disposal, with titling, registration and insurance, one row per vehicle.
create table if not exists public.vehicle_lifecycle (
  id uuid primary key default gen_random_uuid(),
  tenant_id uuid not null default public.current_tenant_id() references public.tenants (id),
  vehicle_id uuid not null,
  stage text not null default 'in_service' check (stage in ('procurement', 'in_service', 'pending_disposal', 'disposed')),
  -- procurement
  acquisition_type text check (acquisition_type in ('purchase', 'lease', 'rental', 'donation')),
  vendor_id uuid,
  purchase_order_number text,
  purchase_date date,
  purchase_price numeric(12, 2) check (purchase_price is null or purchase_price >= 0),
  currency text check (currency is null or length(currency) = 3),
  odometer_at_purchase numeric(10, 1) check (odometer_at_purchase is null or odometer_at_purchase >= 0),
  in_service_date date,
  warranty_expires_on date,
  lease_end_date date,
  useful_life_years integer not null default 5 check (useful_life_years between 1 and 40),
  salvage_value numeric(12, 2) not null default 0 check (salvage_value >= 0),
  -- titling
  title_number text,
  title_status text check (title_status in ('pending', 'held', 'lienholder', 'transferred')),
  title_holder text,
  lienholder text,
  -- registration
  registration_state text,
  registration_issued_on date,
  registration_expires_on date,
  -- insurance
  insurer text,
  policy_number text,
  coverage_type text,
  insurance_premium numeric(12, 2) check (insurance_premium is null or insurance_premium >= 0),
  insurance_expires_on date,
  -- disposal / remarketing
  disposal_method text check (disposal_method in ('sold', 'auction', 'trade_in', 'scrapped', 'returned_to_lessor', 'donated', 'written_off')),
  disposal_date date,
  disposal_price numeric(12, 2) check (disposal_price is null or disposal_price >= 0),
  disposal_odometer numeric(10, 1) check (disposal_odometer is null or disposal_odometer >= 0),
  buyer text,
  disposal_notes text,
  created_by uuid default auth.uid(),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  unique (id, tenant_id),
  foreign key (vehicle_id, tenant_id) references public.vehicles (id, tenant_id),
  foreign key (vendor_id, tenant_id) references public.vendors (id, tenant_id),
  check (stage <> 'disposed' or (disposal_date is not null and disposal_method is not null))
);
create unique index if not exists vehicle_lifecycle_vehicle_uidx on public.vehicle_lifecycle (tenant_id, vehicle_id);
create index if not exists vehicle_lifecycle_expiry_idx on public.vehicle_lifecycle (tenant_id, registration_expires_on, insurance_expires_on);

create or replace function public.vehicle_lifecycle_guard()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
begin
  if tg_op = 'UPDATE' and old.stage = 'disposed' and new.stage <> 'disposed' then
    raise exception 'A disposed vehicle can not be put back into service' using errcode = '22023';
  end if;
  if new.stage in ('pending_disposal', 'disposed') then
    if exists (select 1 from public.trips t where t.vehicle_id = new.vehicle_id and t.status in ('planned', 'in_progress')) then
      raise exception 'The vehicle still has planned or active trips' using errcode = '23514';
    end if;
    if exists (select 1 from public.vehicle_assignments a where a.vehicle_id = new.vehicle_id and a.status = 'active') then
      raise exception 'The vehicle is still assigned to a driver' using errcode = '23514';
    end if;
  end if;
  return new;
end;
$$;
drop trigger if exists vehicle_lifecycle_guard on public.vehicle_lifecycle;
create trigger vehicle_lifecycle_guard before insert or update on public.vehicle_lifecycle
  for each row execute function public.vehicle_lifecycle_guard();

-- Disposal retires the vehicle; the odometer at disposal is recorded.
create or replace function public.vehicle_lifecycle_apply()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
begin
  if new.stage = 'disposed' then
    update public.vehicles set status = 'retired' where id = new.vehicle_id and status <> 'retired';
    if new.disposal_odometer is not null then
      begin
        perform public.operations_apply_odometer(new.vehicle_id, new.disposal_odometer);
      exception when others then
        null;
      end;
    end if;
  end if;
  return new;
end;
$$;
drop trigger if exists vehicle_lifecycle_apply on public.vehicle_lifecycle;
create trigger vehicle_lifecycle_apply after insert or update on public.vehicle_lifecycle
  for each row execute function public.vehicle_lifecycle_apply();

-- Total cost of ownership: purchase + fuel + maintenance, and straight-line book value.
create or replace view public.fleet_vehicle_costs with (security_invoker = true) as
select
  v.id as vehicle_id, v.tenant_id, v.registration_number, v.current_mileage,
  l.stage, l.purchase_price, l.salvage_value, l.useful_life_years, l.purchase_date, l.disposal_price,
  coalesce(f.fuel_cost, 0) as fuel_cost,
  coalesce(m.maintenance_cost, 0) as maintenance_cost,
  coalesce(l.insurance_premium, 0) as insurance_premium,
  coalesce(l.purchase_price, 0) + coalesce(f.fuel_cost, 0) + coalesce(m.maintenance_cost, 0) as total_cost,
  case when l.purchase_price is not null and l.purchase_date is not null then
    round(greatest(
      l.salvage_value,
      l.purchase_price - (l.purchase_price - l.salvage_value)
        * least(1, greatest(0, (current_date - l.purchase_date)::numeric / (l.useful_life_years * 365.25)))
    ), 2) end as book_value,
  case when l.odometer_at_purchase is not null and v.current_mileage > l.odometer_at_purchase
    then round((coalesce(l.purchase_price, 0) + coalesce(f.fuel_cost, 0) + coalesce(m.maintenance_cost, 0))
         / (v.current_mileage - l.odometer_at_purchase), 3) end as cost_per_km
from public.vehicles v
left join public.vehicle_lifecycle l on l.vehicle_id = v.id and l.tenant_id = v.tenant_id
left join (select vehicle_id, sum(total_cost) as fuel_cost from public.fuel_logs group by vehicle_id) f on f.vehicle_id = v.id
left join (select vehicle_id, sum(cost) as maintenance_cost from public.maintenance_records where status = 'completed' group by vehicle_id) m on m.vehicle_id = v.id
where v.deleted_at is null;
grant select on public.fleet_vehicle_costs to authenticated;

-- ==================================================================== telematics
create table if not exists public.vehicle_telemetry (
  id bigint generated always as identity primary key,
  tenant_id uuid not null references public.tenants (id),
  vehicle_id uuid not null,
  recorded_at timestamptz not null,
  ignition_on boolean,
  speed_kmh double precision check (speed_kmh is null or speed_kmh >= 0),
  engine_rpm integer check (engine_rpm is null or engine_rpm >= 0),
  coolant_temp_c numeric(5, 1),
  battery_voltage numeric(4, 1) check (battery_voltage is null or battery_voltage >= 0),
  fuel_level_pct numeric(5, 1) check (fuel_level_pct is null or fuel_level_pct between 0 and 100),
  odometer_km numeric(10, 1) check (odometer_km is null or odometer_km >= 0),
  engine_hours numeric(10, 1) check (engine_hours is null or engine_hours >= 0),
  dtc_codes text[] not null default '{}',
  source text not null default 'device',
  received_at timestamptz not null default now(),
  foreign key (vehicle_id, tenant_id) references public.vehicles (id, tenant_id),
  unique (vehicle_id, recorded_at)
);
create index if not exists vehicle_telemetry_vehicle_time_idx on public.vehicle_telemetry (tenant_id, vehicle_id, recorded_at desc);

create or replace view public.vehicle_latest_telemetry with (security_invoker = true) as
select distinct on (t.vehicle_id)
  t.vehicle_id, t.tenant_id, t.recorded_at, t.ignition_on, t.speed_kmh, t.engine_rpm, t.coolant_temp_c,
  t.battery_voltage, t.fuel_level_pct, t.odometer_km, t.engine_hours, t.dtc_codes
from public.vehicle_telemetry t
order by t.vehicle_id, t.recorded_at desc;
grant select on public.vehicle_latest_telemetry to authenticated;

-- Idle time per vehicle per day: ignition on and not moving (gaps capped at 5 minutes between readings).
create or replace view public.vehicle_idle_daily with (security_invoker = true) as
select tenant_id, vehicle_id, (recorded_at at time zone 'UTC')::date as day,
       round((sum(least(gap, 300)) / 60.0)::numeric, 1) as idle_minutes
from (
  select t.*, extract(epoch from (lead(t.recorded_at) over (partition by t.vehicle_id order by t.recorded_at) - t.recorded_at)) as gap
  from public.vehicle_telemetry t
) x
where ignition_on and coalesce(speed_kmh, 0) = 0 and gap is not null
group by tenant_id, vehicle_id, (recorded_at at time zone 'UTC')::date;
grant select on public.vehicle_idle_daily to authenticated;

-- Readings come from the device gateway, the driver app, or a manager entering them; never from a table write.
create or replace function public.record_telemetry_batch(p_vehicle_id uuid, p_readings jsonb)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_tenant uuid := public.current_tenant_id();
  v_driver uuid := public.operations_current_driver_id();
  v_trip_driver uuid;
  v_reg text;
  r jsonb;
  v_at timestamptz;
  v_acc integer := 0;
  v_rej integer := 0;
  v_rows integer;
  v_dtc text[];
  v_code text;
  v_coolant numeric;
  v_batt numeric;
  v_odo numeric;
begin
  if v_tenant is null then
    raise exception 'Not signed in to a tenant' using errcode = '42501';
  end if;
  select registration_number into v_reg from public.vehicles where id = p_vehicle_id and tenant_id = v_tenant and deleted_at is null;
  if v_reg is null then
    raise exception 'Vehicle not found' using errcode = '02000';
  end if;
  select driver_id into v_trip_driver from public.trips where vehicle_id = p_vehicle_id and status = 'in_progress' limit 1;
  if not (public.operations_can_manage() or coalesce(v_driver is not null and v_trip_driver = v_driver, false)) then
    raise exception 'Not authorised to report telematics for this vehicle' using errcode = '42501';
  end if;

  for r in select * from jsonb_array_elements(coalesce(p_readings, '[]'::jsonb)) loop
    begin
      v_at := (r ->> 'recorded_at')::timestamptz;
      if v_at is null or v_at > now() + interval '5 minutes' or v_at < now() - interval '7 days' then
        v_rej := v_rej + 1;
        continue;
      end if;
      v_dtc := coalesce(array(select upper(btrim(x)) from jsonb_array_elements_text(coalesce(r -> 'dtc_codes', '[]'::jsonb)) x where btrim(x) <> ''), '{}');
      v_coolant := (r ->> 'coolant_temp_c')::numeric;
      v_batt := (r ->> 'battery_voltage')::numeric;
      v_odo := (r ->> 'odometer_km')::numeric;

      insert into public.vehicle_telemetry (tenant_id, vehicle_id, recorded_at, ignition_on, speed_kmh, engine_rpm, coolant_temp_c,
                                            battery_voltage, fuel_level_pct, odometer_km, engine_hours, dtc_codes, source)
      values (v_tenant, p_vehicle_id, v_at, (r ->> 'ignition_on')::boolean, (r ->> 'speed_kmh')::double precision,
              (r ->> 'engine_rpm')::integer, v_coolant, v_batt, (r ->> 'fuel_level_pct')::numeric, v_odo,
              (r ->> 'engine_hours')::numeric, v_dtc, coalesce(nullif(r ->> 'source', ''), 'device'))
      on conflict (vehicle_id, recorded_at) do nothing;
      get diagnostics v_rows = row_count;
      if v_rows = 0 then
        v_rej := v_rej + 1;
        continue;
      end if;
      v_acc := v_acc + 1;

      -- Engine diagnostics become alerts (one per code / condition per day).
      foreach v_code in array v_dtc loop
        insert into public.fleet_alerts (tenant_id, alert_type, severity, vehicle_id, message, dedupe_key)
        values (v_tenant, 'engine_fault', 'high', p_vehicle_id,
                'Diagnostic code ' || v_code || ' reported by ' || v_reg,
                'dtc:' || p_vehicle_id || ':' || v_code || ':' || to_char(v_at, 'YYYYMMDD'))
        on conflict (tenant_id, dedupe_key) do nothing;
      end loop;
      if v_coolant is not null and v_coolant >= 110 then
        insert into public.fleet_alerts (tenant_id, alert_type, severity, vehicle_id, message, dedupe_key)
        values (v_tenant, 'engine_fault', 'critical', p_vehicle_id,
                v_reg || ' engine is overheating (' || v_coolant || ' °C)', 'coolant:' || p_vehicle_id || ':' || to_char(v_at, 'YYYYMMDD'))
        on conflict (tenant_id, dedupe_key) do nothing;
      end if;
      if v_batt is not null and v_batt < 11.5 then
        insert into public.fleet_alerts (tenant_id, alert_type, severity, vehicle_id, message, dedupe_key)
        values (v_tenant, 'engine_fault', 'medium', p_vehicle_id,
                v_reg || ' battery voltage is low (' || v_batt || ' V)', 'battery:' || p_vehicle_id || ':' || to_char(v_at, 'YYYYMMDD'))
        on conflict (tenant_id, dedupe_key) do nothing;
      end if;
      if v_odo is not null then
        begin
          perform public.operations_apply_odometer(p_vehicle_id, v_odo);
        exception when others then
          null; -- a lower or stale odometer reading never blocks the telemetry itself
        end;
      end if;
    exception when others then
      v_rej := v_rej + 1;
    end;
  end loop;
  return jsonb_build_object('accepted', v_acc, 'rejected', v_rej);
end;
$$;

create or replace function public.operations_purge_telemetry(p_days integer default 90)
returns integer
language plpgsql
security definer
set search_path = public
as $$
declare
  v_n integer;
begin
  delete from public.vehicle_telemetry where recorded_at < now() - make_interval(days => greatest(p_days, 7));
  get diagnostics v_n = row_count;
  return v_n;
end;
$$;
revoke all on function public.operations_purge_telemetry(integer) from public, anon, authenticated;

-- ============================================================ preventive maintenance
create table if not exists public.maintenance_schedules (
  id uuid primary key default gen_random_uuid(),
  tenant_id uuid not null default public.current_tenant_id() references public.tenants (id),
  vehicle_id uuid not null,
  name text not null check (length(btrim(name)) > 0),
  maintenance_type text not null default 'service'
    check (maintenance_type in ('service', 'repair', 'tyres', 'brakes', 'battery', 'inspection', 'other')),
  interval_km numeric(10, 1) check (interval_km is null or interval_km > 0),
  interval_days integer check (interval_days is null or interval_days > 0),
  last_service_date date,
  last_service_km numeric(10, 1) check (last_service_km is null or last_service_km >= 0),
  next_due_km numeric(10, 1) generated always as (
    case when interval_km is not null and last_service_km is not null then last_service_km + interval_km end) stored,
  next_due_date date generated always as (
    case when interval_days is not null and last_service_date is not null then last_service_date + interval_days end) stored,
  active boolean not null default true,
  notes text,
  created_by uuid default auth.uid(),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  unique (id, tenant_id),
  foreign key (vehicle_id, tenant_id) references public.vehicles (id, tenant_id),
  check (interval_km is not null or interval_days is not null)
);
create index if not exists maintenance_schedules_vehicle_idx on public.maintenance_schedules (tenant_id, vehicle_id);

alter table public.maintenance_records add column if not exists schedule_id uuid;
do $$
begin
  if not exists (select 1 from pg_constraint where conname = 'maintenance_records_schedule_fk') then
    alter table public.maintenance_records add constraint maintenance_records_schedule_fk
      foreign key (schedule_id, tenant_id) references public.maintenance_schedules (id, tenant_id);
  end if;
end $$;

-- Completing the work resets the schedule's baseline.
create or replace function public.maintenance_schedule_sync()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
begin
  if new.schedule_id is not null and new.status = 'completed' and new.completed_date is not null then
    update public.maintenance_schedules s
       set last_service_date = new.completed_date,
           last_service_km = coalesce(new.odometer, (select current_mileage from public.vehicles where id = new.vehicle_id))
     where s.id = new.schedule_id and s.tenant_id = new.tenant_id
       and (s.last_service_date is null or s.last_service_date <= new.completed_date);
  end if;
  return new;
end;
$$;
drop trigger if exists maintenance_schedule_sync on public.maintenance_records;
create trigger maintenance_schedule_sync after insert or update of status, completed_date, odometer, schedule_id on public.maintenance_records
  for each row execute function public.maintenance_schedule_sync();

-- Forecast: when each schedule falls due, from distance AND time, using the vehicle's recent daily mileage.
create or replace view public.fleet_maintenance_forecast with (security_invoker = true) as
with usage as (
  select vehicle_id, sum(coalesce(end_mileage - start_mileage, distance_gps_km)) / 30.0 as avg_daily_km
  from public.trips
  where status = 'completed' and ended_at > now() - interval '30 days'
  group by vehicle_id
), base as (
  select s.id as schedule_id, s.tenant_id, s.vehicle_id, v.registration_number, s.name, s.maintenance_type,
         s.interval_km, s.interval_days, s.last_service_date, s.last_service_km, s.next_due_km, s.next_due_date,
         v.current_mileage, round(u.avg_daily_km::numeric, 1) as avg_daily_km,
         case when s.next_due_km is not null then s.next_due_km - v.current_mileage end as km_remaining,
         coalesce(c.service_warning_km, 500) as warn_km, coalesce(c.service_warning_days, 14) as warn_days
  from public.maintenance_schedules s
  join public.vehicles v on v.id = s.vehicle_id and v.deleted_at is null and v.status <> 'retired'
  left join usage u on u.vehicle_id = s.vehicle_id
  left join public.fleet_settings c on c.tenant_id = s.tenant_id
  where s.active
), predicted as (
  select b.*,
         case when b.km_remaining is not null and b.avg_daily_km > 0 then ceil(greatest(b.km_remaining, 0) / b.avg_daily_km)::integer end as days_by_km
  from base b
)
select p.schedule_id, p.tenant_id, p.vehicle_id, p.registration_number, p.name, p.maintenance_type,
       p.interval_km, p.interval_days, p.last_service_date, p.last_service_km, p.next_due_km, p.next_due_date,
       p.current_mileage, p.avg_daily_km, p.km_remaining,
       least(p.next_due_date, case when p.days_by_km is not null then current_date + p.days_by_km end) as predicted_due_date,
       case
         when p.next_due_km is null and p.next_due_date is null then 'no_baseline'
         when coalesce(p.km_remaining, 1) <= 0 or coalesce(p.next_due_date, current_date + 1) < current_date then 'overdue'
         when coalesce(p.km_remaining, p.warn_km + 1) <= p.warn_km
           or coalesce(p.next_due_date, current_date + p.warn_days + 1) <= current_date + p.warn_days
           or coalesce(case when p.days_by_km is not null then current_date + p.days_by_km end, current_date + p.warn_days + 1) <= current_date + p.warn_days
           then 'due_soon'
         else 'ok'
       end as state
from predicted p;
grant select on public.fleet_maintenance_forecast to authenticated;

-- ================================================================== driver safety
create table if not exists public.driver_events (
  id uuid primary key default gen_random_uuid(),
  tenant_id uuid not null default public.current_tenant_id() references public.tenants (id),
  driver_id uuid not null,
  vehicle_id uuid,
  trip_id uuid,
  event_type text not null check (event_type in (
    'harsh_braking', 'harsh_acceleration', 'harsh_cornering', 'overspeed', 'excessive_idling',
    'phone_use', 'seatbelt', 'fatigue', 'collision', 'near_miss', 'other')),
  severity text not null default 'medium' check (severity in ('low', 'medium', 'high')),
  occurred_at timestamptz not null default now(),
  speed_kmh numeric(6, 1),
  g_force numeric(4, 2),
  latitude double precision,
  longitude double precision,
  source text not null default 'manual' check (source in ('derived', 'device', 'manual')),
  notes text,
  created_by uuid default auth.uid(),
  created_at timestamptz not null default now(),
  unique (id, tenant_id),
  foreign key (driver_id, tenant_id) references public.drivers (id, tenant_id),
  foreign key (vehicle_id, tenant_id) references public.vehicles (id, tenant_id),
  foreign key (trip_id, tenant_id) references public.trips (id, tenant_id)
);
create index if not exists driver_events_driver_idx on public.driver_events (tenant_id, driver_id, occurred_at desc);
create index if not exists driver_events_time_idx on public.driver_events (tenant_id, occurred_at desc);

create table if not exists public.driver_coaching (
  id uuid primary key default gen_random_uuid(),
  tenant_id uuid not null default public.current_tenant_id() references public.tenants (id),
  driver_id uuid not null,
  event_id uuid,
  topic text not null check (length(btrim(topic)) > 0),
  status text not null default 'planned' check (status in ('planned', 'completed', 'cancelled')),
  due_date date,
  completed_at timestamptz,
  notes text,
  outcome text,
  coach_id uuid default auth.uid(),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  unique (id, tenant_id),
  foreign key (driver_id, tenant_id) references public.drivers (id, tenant_id),
  foreign key (event_id, tenant_id) references public.driver_events (id, tenant_id)
);
create index if not exists driver_coaching_driver_idx on public.driver_coaching (tenant_id, driver_id, created_at desc);

create or replace function public.driver_coaching_stamp()
returns trigger
language plpgsql
as $$
begin
  if new.status = 'completed' and new.completed_at is null then
    new.completed_at := now();
  elsif new.status <> 'completed' then
    new.completed_at := null;
  end if;
  return new;
end;
$$;
drop trigger if exists driver_coaching_stamp on public.driver_coaching;
create trigger driver_coaching_stamp before insert or update on public.driver_coaching
  for each row execute function public.driver_coaching_stamp();

-- A collision raises an alert immediately.
create or replace function public.driver_events_alert()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
declare
  v_name text;
begin
  if new.event_type = 'collision' then
    select e.full_name into v_name from public.drivers d join public.employees e on e.id = d.employee_id where d.id = new.driver_id;
    insert into public.fleet_alerts (tenant_id, alert_type, severity, vehicle_id, driver_id, trip_id, message, dedupe_key)
    values (new.tenant_id, 'collision', 'critical', new.vehicle_id, new.driver_id, new.trip_id,
            'Collision reported for ' || coalesce(v_name, 'a driver') || ' at ' || to_char(new.occurred_at, 'YYYY-MM-DD HH24:MI'),
            'collision:' || new.id)
    on conflict (tenant_id, dedupe_key) do nothing;
  end if;
  return new;
end;
$$;
drop trigger if exists driver_events_alert on public.driver_events;
create trigger driver_events_alert after insert on public.driver_events
  for each row execute function public.driver_events_alert();

-- Harsh braking / acceleration and sustained overspeed are derived from consecutive GPS speed readings
-- of an active trip. Phone GPS is noisy, so only fixes taken 1-15 s apart with decent accuracy are compared,
-- and the thresholds live in fleet_settings. A failure here never blocks location reporting.
create or replace function public.gps_derive_driver_events()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
declare
  prev record;
  cfg public.fleet_settings;
  v_driver uuid;
  dt double precision;
  rate double precision;
begin
  if new.trip_id is null or new.speed_kmh is null or (new.accuracy_m is not null and new.accuracy_m > 30) then
    return new;
  end if;
  select g.speed_kmh, g.recorded_at, g.accuracy_m into prev
    from public.gps_locations g
   where g.vehicle_id = new.vehicle_id and g.trip_id = new.trip_id and g.recorded_at < new.recorded_at and g.speed_kmh is not null
   order by g.recorded_at desc limit 1;
  if not found then
    return new;
  end if;
  select driver_id into v_driver from public.trips where id = new.trip_id;
  if v_driver is null then
    return new;
  end if;
  cfg := public.fleet_cfg(new.tenant_id);
  dt := extract(epoch from (new.recorded_at - prev.recorded_at));

  if dt between 1 and 15 and (prev.accuracy_m is null or prev.accuracy_m <= 30) then
    rate := (new.speed_kmh - prev.speed_kmh) / dt;
    if rate <= -cfg.harsh_brake_kmh_per_s then
      insert into public.driver_events (tenant_id, driver_id, vehicle_id, trip_id, event_type, severity, occurred_at, speed_kmh, g_force, latitude, longitude, source)
      values (new.tenant_id, v_driver, new.vehicle_id, new.trip_id, 'harsh_braking',
              case when -rate >= cfg.harsh_brake_kmh_per_s * 1.5 then 'high' else 'medium' end,
              new.recorded_at, new.speed_kmh, round((-rate / 3.6 / 9.81)::numeric, 2), new.latitude, new.longitude, 'derived');
    elsif rate >= cfg.harsh_accel_kmh_per_s then
      insert into public.driver_events (tenant_id, driver_id, vehicle_id, trip_id, event_type, severity, occurred_at, speed_kmh, g_force, latitude, longitude, source)
      values (new.tenant_id, v_driver, new.vehicle_id, new.trip_id, 'harsh_acceleration',
              case when rate >= cfg.harsh_accel_kmh_per_s * 1.5 then 'high' else 'medium' end,
              new.recorded_at, new.speed_kmh, round((rate / 3.6 / 9.81)::numeric, 2), new.latitude, new.longitude, 'derived');
    end if;
  end if;

  -- Sustained overspeed: this and the previous fix both above the limit; one event per trip per 2 minutes.
  if new.speed_kmh > cfg.speed_limit_kmh and prev.speed_kmh > cfg.speed_limit_kmh
     and not exists (select 1 from public.driver_events x
                      where x.trip_id = new.trip_id and x.event_type = 'overspeed' and x.occurred_at > new.recorded_at - interval '2 minutes') then
    insert into public.driver_events (tenant_id, driver_id, vehicle_id, trip_id, event_type, severity, occurred_at, speed_kmh, latitude, longitude, source, notes)
    values (new.tenant_id, v_driver, new.vehicle_id, new.trip_id, 'overspeed',
            case when new.speed_kmh > cfg.speed_limit_kmh * 1.2 then 'high' else 'medium' end,
            new.recorded_at, new.speed_kmh, new.latitude, new.longitude, 'derived', 'Limit ' || cfg.speed_limit_kmh || ' km/h');
  end if;
  return new;
exception when others then
  return new;
end;
$$;
drop trigger if exists gps_derive_driver_events on public.gps_locations;
create trigger gps_derive_driver_events after insert on public.gps_locations
  for each row execute function public.gps_derive_driver_events();

-- Safety score, last 30 days: 100 minus weighted events per 100 km (distance floored at 50 km so a
-- short trip with one event does not read as a disaster).
create or replace view public.driver_safety_scores with (security_invoker = true) as
with ev as (
  select driver_id,
    count(*) filter (where event_type = 'harsh_braking') as harsh_braking,
    count(*) filter (where event_type = 'harsh_acceleration') as harsh_acceleration,
    count(*) filter (where event_type = 'harsh_cornering') as harsh_cornering,
    count(*) filter (where event_type = 'overspeed') as overspeed,
    count(*) filter (where event_type in ('phone_use', 'seatbelt', 'fatigue')) as distraction,
    count(*) filter (where event_type in ('collision', 'near_miss')) as incidents,
    count(*) as total_events,
    sum(case event_type
      when 'harsh_braking' then 3 when 'harsh_acceleration' then 2 when 'harsh_cornering' then 2
      when 'overspeed' then 4 when 'phone_use' then 5 when 'seatbelt' then 4 when 'fatigue' then 4
      when 'collision' then 10 when 'near_miss' then 3 when 'excessive_idling' then 1 else 1 end
      * case severity when 'high' then 1.5 when 'low' then 0.5 else 1 end) as weighted
  from public.driver_events
  where occurred_at > now() - interval '30 days'
  group by driver_id
), km as (
  select driver_id, sum(coalesce(end_mileage - start_mileage, distance_gps_km)) as km
  from public.trips where status = 'completed' and ended_at > now() - interval '30 days'
  group by driver_id
)
select d.id as driver_id, d.tenant_id, e.full_name,
  coalesce(km.km, 0) as km_driven,
  coalesce(ev.total_events, 0) as total_events,
  coalesce(ev.harsh_braking, 0) as harsh_braking, coalesce(ev.harsh_acceleration, 0) as harsh_acceleration,
  coalesce(ev.harsh_cornering, 0) as harsh_cornering, coalesce(ev.overspeed, 0) as overspeed,
  coalesce(ev.distraction, 0) as distraction, coalesce(ev.incidents, 0) as incidents,
  greatest(0, round(100 - coalesce(ev.weighted, 0) / greatest(coalesce(km.km, 0), 50) * 100))::integer as score
from public.drivers d
join public.employees e on e.id = d.employee_id
left join ev on ev.driver_id = d.id
left join km on km.driver_id = d.id
where d.deleted_at is null and d.status = 'active';
grant select on public.driver_safety_scores to authenticated;

-- ============================================================ hours of service / ELD
create table if not exists public.duty_status_logs (
  id uuid primary key default gen_random_uuid(),
  tenant_id uuid not null default public.current_tenant_id() references public.tenants (id),
  driver_id uuid not null,
  vehicle_id uuid,
  status text not null check (status in ('off_duty', 'sleeper', 'driving', 'on_duty')),
  start_at timestamptz not null default now(),
  end_at timestamptz,
  location_text text,
  source text not null default 'manual' check (source in ('eld', 'trip', 'manual')),
  remarks text,
  certified_at timestamptz,
  certified_by uuid,
  created_by uuid default auth.uid(),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  unique (id, tenant_id),
  foreign key (driver_id, tenant_id) references public.drivers (id, tenant_id),
  foreign key (vehicle_id, tenant_id) references public.vehicles (id, tenant_id),
  check (end_at is null or end_at > start_at),
  constraint duty_status_logs_no_overlap exclude using gist (
    driver_id with =, tstzrange(start_at, coalesce(end_at, 'infinity'::timestamptz)) with &&)
);
create unique index if not exists duty_status_logs_one_open_uidx on public.duty_status_logs (driver_id) where end_at is null;
create index if not exists duty_status_logs_driver_idx on public.duty_status_logs (tenant_id, driver_id, start_at desc);

-- Certified logs are the driver's signed record: only the certification itself may change afterwards.
create or replace function public.duty_status_logs_protect()
returns trigger
language plpgsql
as $$
begin
  if old.certified_at is not null
     and (new.status, new.start_at, new.end_at, new.driver_id) is distinct from (old.status, old.start_at, old.end_at, old.driver_id) then
    raise exception 'This log day is certified and can not be edited' using errcode = '23514';
  end if;
  return new;
end;
$$;
drop trigger if exists duty_status_logs_protect on public.duty_status_logs;
create trigger duty_status_logs_protect before update on public.duty_status_logs
  for each row execute function public.duty_status_logs_protect();

-- Closes the driver's open log and opens a new one (no-op when the status is unchanged).
create or replace function public.fleet_set_duty(p_driver uuid, p_status text, p_vehicle uuid, p_source text, p_location text default null, p_remarks text default null)
returns uuid
language plpgsql
security definer
set search_path = public
as $$
declare
  v_tenant uuid;
  v_open public.duty_status_logs;
  v_id uuid;
begin
  select tenant_id into v_tenant from public.drivers where id = p_driver;
  if v_tenant is null then
    raise exception 'Driver not found' using errcode = '02000';
  end if;
  select * into v_open from public.duty_status_logs where driver_id = p_driver and end_at is null for update;
  if found then
    if v_open.status = p_status then
      return v_open.id;
    end if;
    if v_open.start_at >= now() then
      raise exception 'Duty status changed too quickly' using errcode = '23514';
    end if;
    update public.duty_status_logs set end_at = now() where id = v_open.id;
  end if;
  insert into public.duty_status_logs (tenant_id, driver_id, vehicle_id, status, start_at, location_text, source, remarks)
  values (v_tenant, p_driver, p_vehicle, p_status, now(), p_location, p_source, p_remarks)
  returning id into v_id;
  return v_id;
end;
$$;
revoke all on function public.fleet_set_duty(uuid, text, uuid, text, text, text) from public, anon, authenticated;

-- A driver (or a manager, for any driver) changes duty status.
create or replace function public.set_duty_status(p_status text, p_vehicle_id uuid default null, p_location text default null, p_remarks text default null, p_driver_id uuid default null)
returns uuid
language plpgsql
security definer
set search_path = public
as $$
declare
  v_me uuid := public.operations_current_driver_id();
  v_driver uuid;
begin
  if public.current_tenant_id() is null then
    raise exception 'Not signed in to a tenant' using errcode = '42501';
  end if;
  if p_status not in ('off_duty', 'sleeper', 'driving', 'on_duty') then
    raise exception 'Unknown duty status' using errcode = '22023';
  end if;
  v_driver := coalesce(p_driver_id, v_me);
  if v_driver is null then
    raise exception 'You are not registered as a driver' using errcode = '42501';
  end if;
  if v_driver is distinct from v_me and not public.has_permission('fleet.manage') then
    raise exception 'Not authorised to change another driver''s duty status' using errcode = '42501';
  end if;
  if not exists (select 1 from public.drivers where id = v_driver and tenant_id = public.current_tenant_id() and deleted_at is null) then
    raise exception 'Driver not found' using errcode = '02000';
  end if;
  return public.fleet_set_duty(v_driver, p_status, p_vehicle_id, case when v_driver = v_me then 'eld' else 'manual' end, p_location, p_remarks);
end;
$$;

-- Trips drive the duty log: starting a trip is "driving", finishing it goes back to "on duty".
create or replace function public.trips_duty_sync()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
begin
  if new.status = 'in_progress' and old.status is distinct from 'in_progress' then
    perform public.fleet_set_duty(new.driver_id, 'driving', new.vehicle_id, 'trip');
  elsif old.status = 'in_progress' and new.status in ('completed', 'cancelled') then
    perform public.fleet_set_duty(new.driver_id, 'on_duty', new.vehicle_id, 'trip');
  end if;
  return new;
exception when others then
  return new; -- never block a trip because of the duty log
end;
$$;
drop trigger if exists trips_duty_sync on public.trips;
create trigger trips_duty_sync after update of status on public.trips
  for each row execute function public.trips_duty_sync();

-- Driver (or manager) certifies a finished day of logs.
create or replace function public.certify_duty_day(p_date date, p_driver_id uuid default null)
returns integer
language plpgsql
security definer
set search_path = public
as $$
declare
  v_me uuid := public.operations_current_driver_id();
  v_driver uuid := coalesce(p_driver_id, public.operations_current_driver_id());
  v_n integer;
begin
  if v_driver is null then
    raise exception 'You are not registered as a driver' using errcode = '42501';
  end if;
  if v_driver is distinct from v_me and not public.has_permission('fleet.manage') then
    raise exception 'Not authorised to certify another driver''s logs' using errcode = '42501';
  end if;
  if p_date >= current_date then
    raise exception 'Only finished days can be certified' using errcode = '22023';
  end if;
  update public.duty_status_logs
     set certified_at = now(), certified_by = auth.uid()
   where driver_id = v_driver and tenant_id = public.current_tenant_id()
     and (start_at at time zone 'UTC')::date = p_date and end_at is not null and certified_at is null;
  get diagnostics v_n = row_count;
  return v_n;
end;
$$;

-- Where a driver stands against the hours-of-service limits right now. Everything is in minutes.
-- Simplified from the FMCSA property-carrying rules: driving limit, 14h window, break after 8h driving,
-- 70h/8-day cycle, 10h reset and 34h restart (no split-sleeper or adverse-driving exceptions).
create or replace function public.fleet_hos_status(p_driver uuid, p_at timestamptz default now())
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_tenant uuid;
  cfg public.fleet_settings;
  lg record;
  s timestamptz;
  e timestamptz;
  m numeric;
  v_driving numeric := 0;
  v_since_break numeric := 0;
  v_nd_run numeric := 0;
  v_off_run numeric := 0;
  v_window_start timestamptz;
  v_cycle numeric := 0;
  v_cycle_from timestamptz;
  v_status text;
  v_viol text[] := '{}';
begin
  select tenant_id into v_tenant from public.drivers where id = p_driver;
  if v_tenant is null then
    return null;
  end if;
  cfg := public.fleet_cfg(v_tenant);
  v_cycle_from := p_at - make_interval(days => cfg.hos_cycle_days);

  for lg in
    select status, start_at, end_at from public.duty_status_logs
     where driver_id = p_driver and start_at < p_at and coalesce(end_at, p_at) > v_cycle_from
     order by start_at
  loop
    s := greatest(lg.start_at, v_cycle_from);
    e := least(coalesce(lg.end_at, p_at), p_at);
    m := greatest(extract(epoch from (e - s)) / 60.0, 0);
    v_status := lg.status;

    if lg.status in ('driving', 'on_duty') then
      if v_off_run >= cfg.hos_restart_minutes then
        v_cycle := 0;
      end if;
      if v_off_run >= cfg.hos_rest_minutes then
        v_driving := 0; v_since_break := 0; v_window_start := null;
      end if;
      if v_window_start is null then
        v_window_start := s;
      end if;
      if v_nd_run >= cfg.hos_break_minutes then
        v_since_break := 0;
      end if;
      v_cycle := v_cycle + m;
      if lg.status = 'driving' then
        v_driving := v_driving + m;
        v_since_break := v_since_break + m;
        v_nd_run := 0;
      else
        v_nd_run := v_nd_run + m;
      end if;
      v_off_run := 0;
    else
      v_nd_run := v_nd_run + m;
      v_off_run := v_off_run + m;
    end if;
  end loop;

  -- A long enough off-duty run that is still going on counts as a reset right now.
  if v_off_run >= cfg.hos_rest_minutes then
    v_driving := 0; v_since_break := 0; v_window_start := null;
  end if;
  if v_off_run >= cfg.hos_restart_minutes then
    v_cycle := 0;
  end if;

  if v_driving > cfg.hos_max_driving_minutes then
    v_viol := v_viol || format('Driving limit exceeded by %s min', round(v_driving - cfg.hos_max_driving_minutes));
  end if;
  if v_window_start is not null and v_status in ('driving') and extract(epoch from (p_at - v_window_start)) / 60.0 > cfg.hos_window_minutes then
    v_viol := v_viol || 'Driving after the duty window ended';
  end if;
  if v_since_break > cfg.hos_break_after_minutes then
    v_viol := v_viol || format('Break overdue by %s min', round(v_since_break - cfg.hos_break_after_minutes));
  end if;
  if v_cycle > cfg.hos_cycle_minutes then
    v_viol := v_viol || format('Cycle limit exceeded by %s min', round(v_cycle - cfg.hos_cycle_minutes));
  end if;

  return jsonb_build_object(
    'driver_id', p_driver,
    'current_status', v_status,
    'driving_used', round(v_driving), 'driving_remaining', round(cfg.hos_max_driving_minutes - v_driving),
    'window_remaining', case when v_window_start is null then cfg.hos_window_minutes
                             else round(cfg.hos_window_minutes - extract(epoch from (p_at - v_window_start)) / 60.0) end,
    'break_remaining', round(cfg.hos_break_after_minutes - v_since_break),
    'cycle_used', round(v_cycle), 'cycle_remaining', round(cfg.hos_cycle_minutes - v_cycle),
    'violations', to_jsonb(v_viol));
end;
$$;
revoke all on function public.fleet_hos_status(uuid, timestamptz) from public, anon, authenticated;

-- Tenant-scoped wrapper for the UI.
create or replace function public.my_tenant_hos_status()
returns setof jsonb
language sql
security definer
set search_path = public
as $$
  select public.fleet_hos_status(d.id)
  from public.drivers d
  where d.tenant_id = public.current_tenant_id() and d.deleted_at is null and d.status = 'active'
    and public.has_internal_access()
$$;

-- ================================================================ alert generation
create or replace function public.operations_evaluate_fleet_suite(p_tenant uuid default null)
returns integer
language plpgsql
security definer
set search_path = public
as $$
declare
  v_before bigint;
  v_after bigint;
  t uuid;
  cfg public.fleet_settings;
  d record;
  h jsonb;
  viol text;
begin
  select count(*) into v_before from public.fleet_alerts where p_tenant is null or tenant_id = p_tenant;

  for t in select id from public.tenants where p_tenant is null or id = p_tenant loop
    cfg := public.fleet_cfg(t);

    -- Registration, insurance and warranty
    insert into public.fleet_alerts (tenant_id, alert_type, severity, vehicle_id, message, dedupe_key)
    select l.tenant_id, x.kind, case when x.on_date < current_date then 'high' else 'medium' end, l.vehicle_id,
           x.label || ' for ' || v.registration_number || (case when x.on_date < current_date then ' expired on ' else ' expires on ' end) || x.on_date,
           x.kind || ':' || l.id || ':' || x.on_date
    from public.vehicle_lifecycle l
    join public.vehicles v on v.id = l.vehicle_id and v.deleted_at is null and v.status <> 'retired'
    cross join lateral (values
      ('registration_expiring', 'Registration', l.registration_expires_on),
      ('insurance_expiring', 'Insurance', l.insurance_expires_on),
      ('warranty_expiring', 'Warranty', l.warranty_expires_on)) as x(kind, label, on_date)
    where l.tenant_id = t and l.stage in ('in_service', 'pending_disposal') and x.on_date is not null and x.on_date <= current_date + 30
    on conflict (tenant_id, dedupe_key) do nothing;

    -- Preventive maintenance
    insert into public.fleet_alerts (tenant_id, alert_type, severity, vehicle_id, message, dedupe_key)
    select f.tenant_id, 'preventive_maintenance', case when f.state = 'overdue' then 'high' else 'medium' end, f.vehicle_id,
           f.name || ' for ' || f.registration_number || (case when f.state = 'overdue' then ' is overdue' else ' is due soon' end)
             || coalesce(' (' || f.next_due_date || ')', '') || coalesce(' (' || f.next_due_km || ' km)', ''),
           'sched:' || f.schedule_id || ':' || f.state || ':' || coalesce(f.next_due_date::text, '') || ':' || coalesce(f.next_due_km::text, '')
    from public.fleet_maintenance_forecast f
    where f.tenant_id = t and f.state in ('overdue', 'due_soon')
    on conflict (tenant_id, dedupe_key) do nothing;

    -- Engines left idling
    insert into public.fleet_alerts (tenant_id, alert_type, severity, vehicle_id, message, dedupe_key)
    select tm.tenant_id, 'excessive_idle', 'low', tm.vehicle_id,
           v.registration_number || ' has been idling for over ' || cfg.idle_alert_minutes || ' minutes',
           'idle:' || tm.vehicle_id || ':' || to_char(now(), 'YYYYMMDDHH24')
    from public.vehicle_telemetry tm
    join public.vehicles v on v.id = tm.vehicle_id
    where tm.tenant_id = t and tm.recorded_at > now() - make_interval(mins => cfg.idle_alert_minutes)
    group by tm.tenant_id, tm.vehicle_id, v.registration_number
    having count(*) >= 2
       and bool_and(coalesce(tm.ignition_on, false) and coalesce(tm.speed_kmh, 0) = 0)
       and min(tm.recorded_at) <= now() - make_interval(mins => greatest(cfg.idle_alert_minutes - 3, 1))
    on conflict (tenant_id, dedupe_key) do nothing;

    -- Drivers with a run of risky events in the last 24 hours
    insert into public.fleet_alerts (tenant_id, alert_type, severity, driver_id, message, dedupe_key)
    select ev.tenant_id, 'driver_risk', 'medium', ev.driver_id,
           e.full_name || ' had ' || count(*) || ' risky driving events in the last 24 hours',
           'risk:' || ev.driver_id || ':' || to_char(now(), 'YYYYMMDD')
    from public.driver_events ev
    join public.drivers dr on dr.id = ev.driver_id
    join public.employees e on e.id = dr.employee_id
    where ev.tenant_id = t and ev.occurred_at > now() - interval '24 hours'
      and ev.event_type in ('harsh_braking', 'harsh_acceleration', 'harsh_cornering', 'overspeed', 'phone_use', 'seatbelt')
    group by ev.tenant_id, ev.driver_id, e.full_name
    having count(*) >= 3
    on conflict (tenant_id, dedupe_key) do nothing;

    -- Hours of service
    for d in
      select dr.id, e.full_name from public.drivers dr join public.employees e on e.id = dr.employee_id
      where dr.tenant_id = t and dr.deleted_at is null and dr.status = 'active'
        and exists (select 1 from public.duty_status_logs l where l.driver_id = dr.id and (l.end_at is null or l.end_at > now() - interval '2 days'))
    loop
      h := public.fleet_hos_status(d.id);
      if h is null then continue; end if;
      for viol in select jsonb_array_elements_text(h -> 'violations') loop
        insert into public.fleet_alerts (tenant_id, alert_type, severity, driver_id, message, dedupe_key)
        values (t, 'hos_violation', 'high', d.id, d.full_name || ': ' || viol,
                'hos:' || d.id || ':' || md5(viol) || ':' || to_char(now(), 'YYYYMMDDHH24'))
        on conflict (tenant_id, dedupe_key) do nothing;
      end loop;
      if (h ->> 'current_status') in ('driving', 'on_duty')
         and jsonb_array_length(h -> 'violations') = 0
         and least((h ->> 'driving_remaining')::numeric, (h ->> 'window_remaining')::numeric, (h ->> 'break_remaining')::numeric) between 0 and 60 then
        insert into public.fleet_alerts (tenant_id, alert_type, severity, driver_id, message, dedupe_key)
        values (t, 'hos_warning', 'medium', d.id, d.full_name || ' is within an hour of an hours-of-service limit',
                'hosw:' || d.id || ':' || to_char(now(), 'YYYYMMDDHH24'))
        on conflict (tenant_id, dedupe_key) do nothing;
      end if;
    end loop;
  end loop;

  select count(*) into v_after from public.fleet_alerts where p_tenant is null or tenant_id = p_tenant;
  return (v_after - v_before)::integer;
end;
$$;
revoke all on function public.operations_evaluate_fleet_suite(uuid) from public, anon, authenticated;

-- The UI's "check now" runs both the original and the new checks.
create or replace function public.evaluate_my_tenant_fleet()
returns integer
language sql
security definer
set search_path = public
as $$
  select public.operations_evaluate_fleet(public.current_tenant_id())
       + public.operations_evaluate_fleet_suite(public.current_tenant_id())
  where public.current_tenant_id() is not null
$$;
revoke all on function public.evaluate_my_tenant_fleet() from public, anon;
grant execute on function public.evaluate_my_tenant_fleet() to authenticated;

-- ===================================================================== insights
-- Per-vehicle cost, fuel and usage figures for a date range (SECURITY INVOKER: RLS limits it to the tenant).
create or replace function public.analytics_fleet_insights(p_from date, p_to date)
returns jsonb
language plpgsql
stable
set search_path = public
as $$
declare
  v_result jsonb;
begin
  if p_from is null or p_to is null or p_to < p_from or p_to - p_from > 366 then
    raise exception 'Choose a date range of up to one year' using errcode = '22023';
  end if;
  with
  fuel as (
    select vehicle_id, sum(litres) as litres, sum(total_cost) as cost
    from public.fuel_logs where filled_at >= p_from and filled_at < p_to + 1 group by vehicle_id),
  trip as (
    select vehicle_id, sum(coalesce(end_mileage - start_mileage, distance_gps_km)) as km,
           count(*) as trips, count(distinct (ended_at at time zone 'UTC')::date) as active_days
    from public.trips where status = 'completed' and ended_at >= p_from and ended_at < p_to + 1 group by vehicle_id),
  maint as (
    select vehicle_id, sum(cost) as cost from public.maintenance_records
    where status = 'completed' and completed_date between p_from and p_to group by vehicle_id),
  idle as (
    select vehicle_id, round(sum(least(gap, 300)) / 60.0) as minutes from (
      select t.vehicle_id, t.ignition_on, t.speed_kmh,
             extract(epoch from (lead(t.recorded_at) over (partition by t.vehicle_id order by t.recorded_at) - t.recorded_at)) as gap
      from public.vehicle_telemetry t where t.recorded_at >= p_from and t.recorded_at < p_to + 1) x
    where ignition_on and coalesce(speed_kmh, 0) = 0 and gap is not null group by vehicle_id),
  events as (
    select vehicle_id, count(*) as n from public.driver_events
    where occurred_at >= p_from and occurred_at < p_to + 1 and vehicle_id is not null group by vehicle_id),
  per_vehicle as (
    select v.id, v.registration_number, coalesce(t.km, 0) as km, coalesce(f.litres, 0) as litres, coalesce(f.cost, 0) as fuel_cost,
           coalesce(m.cost, 0) as maintenance_cost, coalesce(i.minutes, 0) as idle_minutes, coalesce(e.n, 0) as risky_events,
           coalesce(t.trips, 0) as trips,
           round(100.0 * coalesce(t.active_days, 0) / greatest(p_to - p_from + 1, 1)) as utilization_pct
    from public.vehicles v
    left join fuel f on f.vehicle_id = v.id left join trip t on t.vehicle_id = v.id
    left join maint m on m.vehicle_id = v.id left join idle i on i.vehicle_id = v.id left join events e on e.vehicle_id = v.id
    where v.deleted_at is null and v.status <> 'retired')
  select jsonb_build_object(
    'from', p_from, 'to', p_to,
    'totals', jsonb_build_object(
      'km', coalesce(sum(km), 0), 'litres', coalesce(sum(litres), 0), 'fuel_cost', coalesce(sum(fuel_cost), 0),
      'maintenance_cost', coalesce(sum(maintenance_cost), 0), 'idle_minutes', coalesce(sum(idle_minutes), 0),
      'risky_events', coalesce(sum(risky_events), 0)),
    'vehicles', coalesce(jsonb_agg(jsonb_build_object(
      'vehicle_id', id, 'registration_number', registration_number, 'km', km, 'litres', litres, 'fuel_cost', fuel_cost,
      'maintenance_cost', maintenance_cost, 'idle_minutes', idle_minutes, 'risky_events', risky_events, 'trips', trips,
      'utilization_pct', utilization_pct,
      'km_per_litre', case when litres > 0 and km > 0 then round(km / litres, 2) end,
      'cost_per_km', case when km > 0 then round((fuel_cost + maintenance_cost) / km, 3) end) order by registration_number), '[]'::jsonb))
  into v_result from per_vehicle;

  v_result := v_result || jsonb_build_object('fuel_by_month', coalesce((
    select jsonb_agg(jsonb_build_object('month', mth, 'cost', cost, 'litres', litres) order by mth) from (
      select to_char(date_trunc('month', filled_at), 'YYYY-MM') as mth, sum(total_cost) as cost, sum(litres) as litres
      from public.fuel_logs where filled_at >= p_from and filled_at < p_to + 1 group by 1) q), '[]'::jsonb));
  return v_result;
end;
$$;

-- ============================================== RLS, updated_at, audit, schedules
do $$
declare
  t text;
begin
  foreach t in array array[
    'fleet_settings', 'vehicle_lifecycle', 'maintenance_schedules', 'driver_events', 'driver_coaching', 'duty_status_logs'
  ] loop
    execute format('alter table public.%I enable row level security', t);
    execute format('drop policy if exists %I on public.%I', t || '_select', t);
    execute format('create policy %I on public.%I for select to authenticated using (tenant_id = public.current_tenant_id() and (select public.has_internal_access()))', t || '_select', t);
    execute format('drop policy if exists %I on public.%I', t || '_insert', t);
    execute format('create policy %I on public.%I for insert to authenticated with check (tenant_id = public.current_tenant_id() and (select public.has_permission(''fleet.manage'')))', t || '_insert', t);
    execute format('drop policy if exists %I on public.%I', t || '_update', t);
    execute format('create policy %I on public.%I for update to authenticated using (tenant_id = public.current_tenant_id() and (select public.has_permission(''fleet.manage''))) with check (tenant_id = public.current_tenant_id())', t || '_update', t);
    execute format('drop trigger if exists %I on public.%I', t || '_audit', t);
    execute format('create trigger %I after insert or update or delete on public.%I for each row execute function public.operations_audit_trigger()', t || '_audit', t);
  end loop;

  foreach t in array array['fleet_settings', 'vehicle_lifecycle', 'maintenance_schedules', 'driver_coaching', 'duty_status_logs'] loop
    execute format('drop trigger if exists %I on public.%I', t || '_set_updated_at', t);
    execute format('create trigger %I before update on public.%I for each row execute function public.set_updated_at()', t || '_set_updated_at', t);
  end loop;

  -- Schedules, coaching and manual events can be removed; lifecycle, settings and duty logs are history.
  foreach t in array array['maintenance_schedules', 'driver_coaching'] loop
    execute format('drop policy if exists %I on public.%I', t || '_delete', t);
    execute format('create policy %I on public.%I for delete to authenticated using (tenant_id = public.current_tenant_id() and (select public.has_permission(''fleet.manage'')))', t || '_delete', t);
  end loop;

  -- Telemetry: readable by staff, written only by record_telemetry_batch().
  alter table public.vehicle_telemetry enable row level security;
  drop policy if exists vehicle_telemetry_select on public.vehicle_telemetry;
  create policy vehicle_telemetry_select on public.vehicle_telemetry for select to authenticated
    using (tenant_id = public.current_tenant_id() and (select public.has_internal_access()));
end $$;

-- Derived driver events and telemetry are not client-writable; manual events need fleet.manage and are
-- stamped 'manual' by the policy (clients cannot pretend a record came from a device).
revoke insert, update, delete on public.vehicle_telemetry from authenticated, anon;
drop policy if exists driver_events_insert on public.driver_events;
create policy driver_events_insert on public.driver_events for insert to authenticated
  with check (tenant_id = public.current_tenant_id() and source = 'manual' and (select public.has_permission('fleet.manage')));
drop policy if exists driver_events_update on public.driver_events;
create policy driver_events_update on public.driver_events for update to authenticated
  using (tenant_id = public.current_tenant_id() and source = 'manual' and (select public.has_permission('fleet.manage')))
  with check (tenant_id = public.current_tenant_id() and source = 'manual');

-- ----------------------------------------------------------------- grants
grant execute on function public.record_telemetry_batch(uuid, jsonb) to authenticated;
grant execute on function public.set_duty_status(text, uuid, text, text, uuid) to authenticated;
grant execute on function public.certify_duty_day(date, uuid) to authenticated;
grant execute on function public.my_tenant_hos_status() to authenticated;
grant execute on function public.analytics_fleet_insights(date, date) to authenticated;
revoke all on function public.record_telemetry_batch(uuid, jsonb) from public, anon;
revoke all on function public.set_duty_status(text, uuid, text, text, uuid) from public, anon;
revoke all on function public.certify_duty_day(date, uuid) from public, anon;
revoke all on function public.my_tenant_hos_status() from public, anon;
revoke all on function public.analytics_fleet_insights(date, date) from public, anon;

do $$
begin
  create extension if not exists pg_cron;
  perform cron.unschedule(jobid) from cron.job where jobname in ('operations-evaluate-fleet-suite', 'operations-purge-telemetry');
  perform cron.schedule('operations-evaluate-fleet-suite', '*/15 * * * *', 'select public.operations_evaluate_fleet_suite(null)');
  perform cron.schedule('operations-purge-telemetry', '45 3 * * *', 'select public.operations_purge_telemetry(90)');
exception when others then
  raise notice 'pg_cron not scheduled: %', sqlerrm;
end $$;
