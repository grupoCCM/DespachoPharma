begin;

create function public.rpc_dispatch_reconcile_partial(
  p_session_token text, p_delivery_no bigint, p_external_sale_no integer,
  p_voucher_no text, p_sale_date date, p_barcode text, p_invoiced_qty integer,
  p_physical_lot text, p_expiry_month date
) returns jsonb
language plpgsql security definer
set search_path = public, pg_temp
as $$
declare
  v_user uuid;
  v_role public.user_role;
  v_original public.dispatch_header%rowtype;
  v_medicine public.medicines%rowtype;
  v_voucher text := upper(trim(coalesce(p_voucher_no, '')));
  v_lot text := upper(trim(coalesce(p_physical_lot, '')));
  v_recorded bigint;
  v_pending integer;
  v_id uuid;
  v_no bigint;
  v_at timestamptz;
  v_details jsonb;
  v_existing jsonb;
  v_existing_status public.dispatch_status;
  v_imported_qty numeric;
begin
  select user_id, role into v_user, v_role from public.app_require_session(p_session_token);
  if v_user is null or v_role is distinct from 'admin' then
    raise exception 'Solo un administrador con sesion vigente puede conciliar';
  end if;
  if p_external_sale_no is null or p_external_sale_no <= 0
    or v_voucher = '' or length(v_voucher) > 120 or p_sale_date is null
    or p_invoiced_qty is null or p_invoiced_qty <= 0
    or v_lot = '' or length(v_lot) > 80
    or p_expiry_month is null or extract(day from p_expiry_month) <> 1
    or p_expiry_month <= date_trunc('month', p_sale_date)::date then
    raise exception 'Datos de conciliacion incompletos o invalidos';
  end if;

  -- Share the lock used by the full-document reconciliation.
  perform pg_advisory_xact_lock(hashtext('dispatch_external_sale_register'));
  select * into v_original from public.dispatch_header where delivery_no = p_delivery_no for update;
  if not found or v_original.status is distinct from 'validated'
    or v_original.source_kind is distinct from 'internal_dispatch'
    or v_original.inventory_effect is distinct from 'cashier_validation'
    or (v_original.confirmed_at at time zone 'America/El_Salvador')::date is distinct from p_sale_date then
    raise exception 'La entrega original no es una entrega interna validada de esa fecha';
  end if;
  select * into strict v_medicine from public.medicines where barcode = trim(p_barcode) and active;
  select coalesce(sum(qty), 0) into v_recorded from public.dispatch_items
  where dispatch_id = v_original.id and barcode = v_medicine.barcode;
  if v_recorded <= 0 or v_recorded >= p_invoiced_qty then
    raise exception 'No hay una diferencia positiva respecto de la entrega original';
  end if;
  v_pending := p_invoiced_qty - v_recorded;
  select sum(si.qty) into v_imported_qty
  from public.sales_documents sd left join public.sales_items si
    on si.sales_document_id = sd.id and si.external_code = v_medicine.external_code
  where sd.external_sale_no = p_external_sale_no and upper(trim(sd.voucher_no)) = v_voucher
    and sd.sale_date = p_sale_date
  group by sd.id;
  if found and v_imported_qty is distinct from p_invoiced_qty::numeric then
    raise exception 'La cantidad no coincide con la factura importada';
  end if;
  v_details := jsonb_build_object(
    'kind', 'partial_dispatch_reconciliation', 'original_delivery_no', p_delivery_no,
    'external_sale_no', p_external_sale_no, 'voucher_no', v_voucher, 'sale_date', p_sale_date,
    'external_code', v_medicine.external_code, 'barcode', v_medicine.barcode,
    'medicine_name', v_medicine.name, 'invoiced_qty', p_invoiced_qty,
    'delivered_qty', v_pending, 'physical_lot', v_lot, 'expiry_month', p_expiry_month,
    'inventory_effect', 'none',
    'original_recorded_lots', coalesce((
      select jsonb_agg(distinct l.lot_no)
      from public.inventory_movements im
      join public.inventory_lot_movements lm on lm.inventory_movement_id = im.id
      join public.inventory_lots l on l.id = lm.lot_id
      where im.source_id = v_original.id and im.external_code = v_medicine.external_code
        and lm.qty_delta < 0
    ), '[]'::jsonb)
  );

  select h.delivery_no, a.metadata, h.status into v_no, v_existing, v_existing_status
  from public.dispatch_header h left join public.audit_log a
    on a.dispatch_id = h.id and a.event_type = 'EXTERNAL_SALE_RECONCILED'
  where h.source_kind = 'external_sale' and (
    h.external_sale_no = p_external_sale_no or upper(trim(h.external_voucher_no)) = v_voucher
  ) order by h.delivery_no limit 1;
  if found then
    if v_existing = v_details and v_existing_status = 'validated' then
      return jsonb_build_object('delivery_no', v_no, 'already_registered', true, 'qty', v_pending);
    end if;
    raise exception 'El comprobante ya tiene una conciliacion; revise el historial';
  end if;

  -- Use the normal delivery sequence, but do not reserve or post stock.
  v_no := nextval('public.delivery_no_seq');
  v_at := p_sale_date::timestamp at time zone 'America/El_Salvador';
  insert into public.dispatch_header(
    delivery_no, expediente, status, created_by, confirmed_at, validated_by, validated_at,
    source_kind, inventory_effect, sales_document_id, external_sale_no, external_voucher_no, external_sale_date
  ) values (
    v_no, v_original.expediente, 'validated', v_user, v_at, v_user, now(),
    'external_sale', 'already_reconciled',
    (select id from public.sales_documents where external_sale_no = p_external_sale_no
       and upper(trim(voucher_no)) = v_voucher and sale_date = p_sale_date limit 1),
    p_external_sale_no, v_voucher, p_sale_date
  ) returning id into v_id;
  insert into public.dispatch_items(dispatch_id, barcode, product_name_snapshot, qty, original_qty)
  values (v_id, v_medicine.barcode, v_medicine.name, v_pending, v_pending);
  insert into public.audit_log(event_type, user_id, dispatch_id, metadata)
  values ('EXTERNAL_SALE_RECONCILED', v_user, v_id, v_details);
  return jsonb_build_object('delivery_no', v_no, 'already_registered', false, 'qty', v_pending);
end;
$$;

revoke all on function public.rpc_dispatch_reconcile_partial(text,bigint,integer,text,date,text,integer,text,date) from public;
grant execute on function public.rpc_dispatch_reconcile_partial(text,bigint,integer,text,date,text,integer,text,date) to anon, authenticated;

create function public.rpc_inventory_partial_reconciliations(
  p_session_token text, p_query text default '', p_limit integer default 80
) returns jsonb
language plpgsql security definer
set search_path = public, pg_temp
as $$
declare
  v_role public.user_role;
  v_query text := trim(coalesce(p_query, ''));
begin
  select role into v_role from public.app_require_session(p_session_token);
  if v_role is distinct from 'admin' then raise exception 'Permiso denegado'; end if;
  return (
    select coalesce(jsonb_agg(to_jsonb(r) order by r.created_at desc, r.delivery_no desc), '[]'::jsonb)
    from (
      select h.confirmed_at as created_at, h.delivery_no, h.status, h.external_voucher_no as voucher_no,
        a.metadata->>'external_code' as external_code,
        a.metadata->>'medicine_name' as medicine_name,
        a.metadata, 0 as qty_delta, true as resolved,
        'partial_dispatch_reconciliation' as movement_type
      from public.audit_log a join public.dispatch_header h on h.id = a.dispatch_id
      where a.event_type = 'EXTERNAL_SALE_RECONCILED'
        and a.metadata->>'kind' = 'partial_dispatch_reconciliation'
        and (v_query = '' or a.metadata->>'external_code' = v_query
          or a.metadata->>'barcode' = v_query or h.delivery_no::text = v_query
          or a.metadata->>'original_delivery_no' = v_query
          or a.metadata->>'external_sale_no' = v_query
          or a.metadata->>'physical_lot' ilike v_query
          or h.external_voucher_no ilike '%' || v_query || '%'
          or a.metadata->>'medicine_name' ilike '%' || v_query || '%')
      order by h.confirmed_at desc, h.delivery_no desc
      limit greatest(10, least(coalesce(p_limit, 80), 200))
    ) r
  );
end;
$$;

revoke all on function public.rpc_inventory_partial_reconciliations(text,text,integer) from public;
grant execute on function public.rpc_inventory_partial_reconciliations(text,text,integer) to anon, authenticated;

-- A later import does not populate the historical header's sales_document_id.
-- Guard the full-document path by fiscal references, not just that foreign key.
create function public.guard_partial_dispatch_reconciliation() returns trigger
language plpgsql set search_path = public, pg_temp as $$
begin
  if new.source_kind = 'external_sale' then
    perform pg_advisory_xact_lock(hashtext('dispatch_external_sale_register'));
    if exists (
      select 1 from public.dispatch_header h
      join public.audit_log a on a.dispatch_id = h.id and a.event_type = 'EXTERNAL_SALE_RECONCILED'
      where h.id <> new.id and h.source_kind = 'external_sale'
        and a.metadata->>'kind' = 'partial_dispatch_reconciliation'
        and (h.external_sale_no = new.external_sale_no
          or upper(trim(h.external_voucher_no)) = upper(trim(new.external_voucher_no)))
    ) then
      raise exception 'El comprobante ya tiene una conciliacion parcial';
    end if;
  end if;
  return new;
end;
$$;
create trigger trg_guard_partial_dispatch_reconciliation
before insert or update of source_kind, external_sale_no, external_voucher_no on public.dispatch_header
for each row execute function public.guard_partial_dispatch_reconciliation();

commit;
