-- Locked (approved / sent / paid / void) invoices can't have their lines removed by app users, but
-- system maintenance (no signed-in user: removing a company, cascading deletes) must still work.
create or replace function public.invoice_lines_guard()
returns trigger language plpgsql security definer set search_path = public as $$
declare v_status text; v_invoice uuid := coalesce(new.invoice_id, old.invoice_id);
begin
  if tg_op = 'DELETE' and auth.uid() is null then
    return old;
  end if;
  select status into v_status from public.invoices where id = v_invoice;
  if v_status is distinct from 'draft' then
    raise exception 'Only draft invoices can be edited' using errcode = '42501';
  end if;
  if tg_op = 'DELETE' then return old; end if;
  new.amount := round(new.quantity * new.unit_price, 2);
  if tg_op = 'UPDATE' then new.invoice_id := old.invoice_id; new.tenant_id := old.tenant_id; end if;
  return new;
end;
$$;
