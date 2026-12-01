-- Fix: public.invoicing_margin() failed on every call with
--   0A000 "FULL JOIN is only supported with merge-joinable or hash-joinable join conditions"
-- because its FULL JOIN used `is not distinct from` (needed to match invoice
-- lines without a site). Same result, built from the union of site ids instead.
-- (The original lives in db/app-migrations/20261107000200_…; it fails on Supabase too.)

create or replace function public.invoicing_margin(p_from date, p_to date)
returns table (site_id uuid, site_name text, billed numeric, labour_cost numeric, margin numeric, margin_pct numeric)
language plpgsql
stable
set search_path = public
as $$
begin
  if not (public.invoicing_can_view() and public.has_permission('payroll.view')) then
    raise exception 'The margin report needs both invoicing and payroll access' using errcode = '42501';
  end if;
  return query
  with billed as (
    select l.site_id, sum(l.amount) as amount
    from public.invoice_lines l
    join public.invoices i on i.id = l.invoice_id
    where i.status in ('approved', 'sent', 'partially_paid', 'paid') and i.issue_date between p_from and p_to
    group by l.site_id
  ), cost as (
    select r.site_id, sum(r.cost) as amount
    from public.attendance_register r
    where r.work_date between p_from and p_to and r.cost is not null
    group by r.site_id
  ), all_sites as (
    select b.site_id from billed b
    union
    select k.site_id from cost k
  )
  select a.site_id, s.name,
    coalesce(b.amount, 0), coalesce(k.amount, 0),
    coalesce(b.amount, 0) - coalesce(k.amount, 0),
    case when coalesce(b.amount, 0) > 0 then round((coalesce(b.amount, 0) - coalesce(k.amount, 0)) / b.amount * 100, 1) end
  from all_sites a
  left join billed b on b.site_id is not distinct from a.site_id
  left join cost k on k.site_id is not distinct from a.site_id
  left join public.sites s on s.id = a.site_id
  order by 2 nulls last;
end;
$$;
revoke all on function public.invoicing_margin(date, date) from public, anon;
grant execute on function public.invoicing_margin(date, date) to authenticated;
