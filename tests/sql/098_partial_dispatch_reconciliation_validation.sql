-- Run with psql against a disposable, empty PostgreSQL database only.
\set ON_ERROR_STOP on
create role anon;
create role authenticated;
create type public.user_role as enum ('admin','dispatch');
create type public.dispatch_status as enum ('confirmed','validated');
create sequence public.delivery_no_seq start 10;
create function public.app_require_session(text)
returns table(user_id uuid, role public.user_role) language sql as $$
 select gen_random_uuid(), $1::public.user_role where $1 in ('admin','dispatch')
$$;
create table public.dispatch_header (
 id uuid primary key default gen_random_uuid(), delivery_no bigint unique,
 expediente text, status public.dispatch_status, created_by uuid, confirmed_at timestamptz,
 validated_by uuid, validated_at timestamptz, source_kind text, inventory_effect text,
 sales_document_id uuid, external_sale_no integer, external_voucher_no text, external_sale_date date
);
create table public.medicines (id uuid default gen_random_uuid(), external_code integer, barcode text, name text, active boolean);
create table public.dispatch_items (
 dispatch_id uuid references public.dispatch_header, barcode text, product_name_snapshot text, qty integer, original_qty integer
);
create table public.inventory_movements (id uuid primary key, source_id uuid, external_code integer, qty_delta integer check (qty_delta <> 0));
create table public.inventory_lots (id uuid primary key, lot_no text);
create table public.inventory_lot_movements (inventory_movement_id uuid references public.inventory_movements, lot_id uuid references public.inventory_lots, qty_delta integer);
create table public.sales_documents (id uuid primary key default gen_random_uuid(), external_sale_no integer, voucher_no text, sale_date date);
create table public.sales_items (sales_document_id uuid references public.sales_documents, external_code integer, qty numeric);
create table public.audit_log (dispatch_id uuid references public.dispatch_header, user_id uuid, event_type text, metadata jsonb);

\ir ../../supabase/sql/098_partial_dispatch_reconciliation.sql

insert into public.medicines(external_code,barcode,name,active) values (901,'test-barcode','Producto sintetico',true);
insert into public.dispatch_header(delivery_no,expediente,status,confirmed_at,source_kind,inventory_effect)
values (1,'test','validated','2026-01-01 12:00-06','internal_dispatch','cashier_validation');
insert into public.dispatch_items select id,'test-barcode','Producto sintetico',1,1 from public.dispatch_header;
insert into public.inventory_movements select gen_random_uuid(),id,901,-1 from public.dispatch_header;
insert into public.inventory_lots values ('00000000-0000-0000-0000-000000000001','LOTE-VIRTUAL');
insert into public.inventory_lot_movements select id,'00000000-0000-0000-0000-000000000001',-1 from public.inventory_movements;

do $$
declare first_result jsonb; retry_result jsonb; kardex jsonb;
begin
  begin
    perform public.rpc_dispatch_reconcile_partial('dispatch',1,10,'TEST-10','2026-01-01','test-barcode',2,'LOTE-FISICO','2027-03-01');
    raise exception 'Permiso no bloqueado';
  exception when raise_exception then
    if sqlerrm <> 'Solo un administrador con sesion vigente puede conciliar' then raise; end if;
  end;
  first_result := public.rpc_dispatch_reconcile_partial('admin',1,10,'TEST-10','2026-01-01','test-barcode',2,'LOTE-FISICO','2027-03-01');
  retry_result := public.rpc_dispatch_reconcile_partial('admin',1,10,'TEST-10','2026-01-01','test-barcode',2,'LOTE-FISICO','2027-03-01');
  kardex := public.rpc_inventory_partial_reconciliations('admin','901',80);
  assert first_result->>'qty' = '1' and first_result->>'already_registered' = 'false';
  assert retry_result->>'already_registered' = 'true' and retry_result->>'delivery_no' = first_result->>'delivery_no';
  assert (select count(*) from public.dispatch_header) = 2;
  assert (select sum(qty) from public.dispatch_items) = 2;
  assert (select qty from public.dispatch_items join public.dispatch_header on id=dispatch_id where delivery_no=1) = 1;
  assert (select count(*) from public.inventory_movements) = 1;
  assert (select sum(qty_delta) from public.inventory_movements) = -1;
  assert (select count(*) from public.inventory_lot_movements) = 1;
  assert (select count(*) from public.sales_documents) = 0;
  assert jsonb_array_length(kardex) = 1 and kardex->0->>'qty_delta' = '0';
  assert kardex->0->'metadata'->>'physical_lot' = 'LOTE-FISICO';
  assert kardex->0->'metadata'->'original_recorded_lots' = '["LOTE-VIRTUAL"]'::jsonb;
  assert public.rpc_inventory_partial_reconciliations('admin','otro',80) = '[]'::jsonb;
  insert into public.sales_documents(external_sale_no,voucher_no,sale_date) values (10,'TEST-10','2026-01-01');
  begin
    insert into public.dispatch_header(delivery_no,source_kind,external_sale_no,external_voucher_no)
    values (11,'external_sale',10,'TEST-10');
    raise exception 'No se bloqueo la conciliacion completa posterior';
  exception when raise_exception then
    if sqlerrm <> 'El comprobante ya tiene una conciliacion parcial' then raise; end if;
  end;
end
$$;
