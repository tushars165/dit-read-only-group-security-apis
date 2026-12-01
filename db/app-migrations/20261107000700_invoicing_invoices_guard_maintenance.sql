-- System maintenance (no signed-in user: deleting a user who approved an invoice, which nulls
-- approved_by) must be able to update invoices; app users stay locked out of locked invoices.
create or replace function public.invoices_guard()
returns trigger language plpgsql security definer set search_path = public as $$
declare v_internal boolean := coalesce(current_setting('invoicing.internal', true), '') = 'on' or auth.uid() is null;
begin
  if tg_op = 'INSERT' then
    if not v_internal then
      new.status := 'draft';
      new.invoice_number := null;
      new.subtotal := 0;
      new.amount_paid := 0;
      new.approved_at := null; new.approved_by := null; new.sent_at := null; new.voided_at := null; new.void_reason := null;
      new.generated_automatically := false;
    end if;
  elsif not v_internal then
    if old.status <> 'draft' then
      raise exception 'Only draft invoices can be edited' using errcode = '42501';
    end if;
    new.status := old.status;
    new.invoice_number := old.invoice_number;
    new.subtotal := old.subtotal;
    new.amount_paid := old.amount_paid;
    new.approved_at := old.approved_at; new.approved_by := old.approved_by; new.sent_at := old.sent_at;
    new.voided_at := old.voided_at; new.void_reason := old.void_reason;
    new.generated_automatically := old.generated_automatically;
    new.tenant_id := old.tenant_id;
    new.client_id := old.client_id;
  end if;
  new.currency := 'USD';
  new.tax_amount := round(new.subtotal * new.tax_rate / 100, 2);
  new.total := new.subtotal + new.tax_amount;
  return new;
end;
$$;
