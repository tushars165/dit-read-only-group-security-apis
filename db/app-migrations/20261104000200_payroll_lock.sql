-- SOMS spec §4.5: a finalized payroll run is locked. Its records cannot be
-- added, edited or removed, and the run itself cannot be reopened or deleted.
-- Corrections go through a new run (controlled adjustments come later).

create or replace function public.payroll_lock_guard()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
declare
  v_run uuid;
begin
  if tg_table_name = 'payroll_runs' then
    if old.status = 'finalized' then
      raise exception 'Payroll run is finalized and locked' using errcode = '42501';
    end if;
    return coalesce(new, old);
  end if;

  -- payroll_records: check the run of both the old and the new row.
  for v_run in select unnest(array[case when tg_op <> 'INSERT' then old.payroll_run_id end,
                                   case when tg_op <> 'DELETE' then new.payroll_run_id end]) loop
    if v_run is not null and exists (select 1 from public.payroll_runs where id = v_run and status = 'finalized') then
      raise exception 'Payroll run is finalized and locked' using errcode = '42501';
    end if;
  end loop;
  return coalesce(new, old);
end;
$$;

drop trigger if exists payroll_runs_lock on public.payroll_runs;
create trigger payroll_runs_lock before update or delete on public.payroll_runs
  for each row execute function public.payroll_lock_guard();

drop trigger if exists payroll_records_lock on public.payroll_records;
create trigger payroll_records_lock before insert or update or delete on public.payroll_records
  for each row execute function public.payroll_lock_guard();
