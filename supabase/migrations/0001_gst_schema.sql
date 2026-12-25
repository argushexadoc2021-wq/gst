-- ARGUS GST & LOGISTICS 1/3: tables, access control, immutability.
-- ADDITIVE ONLY: creates gst_* objects. No CNCFORGE table, column, policy, trigger or function is altered.
-- Run in the Supabase SQL editor (NOT `supabase db push`: the migration history belongs to the CNCFORGE repo).
begin;

do $$ begin
  if to_regprocedure('public.erp_visible_company_ids()') is null or to_regprocedure('public.erp_save_invoice(jsonb,jsonb)') is null then
    raise exception 'CNCFORGE ERP functions not found: this must run on the existing CNCFORGE database';
  end if;
end $$;

-- ------------------------------------------------------------------ permissions
-- A table of its own: erp_save_permissions() deletes and rewrites all of a user's rows in user_module_permissions,
-- so GST rights stored there would vanish the next time an administrator saved ERP access.
create table if not exists public.gst_user_permissions (
  user_id     uuid not null references public.company_users(id) on delete cascade,
  module_key  text not null check (module_key in ('gst-invoices','gst-returns','gst-dc','gst-eway','gst-recon','gst-reports','gst-settings','gst-audit')),
  can_view    boolean not null default false,
  can_create  boolean not null default false,
  can_edit    boolean not null default false,
  can_approve boolean not null default false,
  can_export  boolean not null default false,
  updated_by  uuid, updated_at timestamptz not null default now(),
  primary key (user_id, module_key)
);

create or replace function public.gst_can(p_module text, p_action text) returns boolean
language plpgsql stable security definer set search_path = '' as $$
declare u public.company_users := public.erp_current_user(); v boolean;
begin
  if u.id is null then return false; end if;
  if u.role = 'SUPER_ADMIN' then return true; end if;
  if u.role = 'SUPPORT' then return p_action = 'view'; end if;          -- support staff never act on statutory records
  if public.erp_demo_active() is not null and u.demo_read_only and p_action not in ('view','export') then return false; end if;
  if u.role = 'COMPANY_ADMIN' then return true; end if;
  select case p_action when 'view' then can_view when 'create' then can_create when 'edit' then can_edit
              when 'approve' then can_approve when 'export' then can_export else false end
    into v from public.gst_user_permissions where user_id = u.id and module_key = p_module;
  return coalesce(v, false);
end $$;

-- The one company being worked on; same visibility rule as the ERP's row level security.
create or replace function public.gst_company() returns uuid
language plpgsql stable security definer set search_path = '' as $$
declare ids uuid[] := public.erp_visible_company_ids();
begin
  if auth.uid() is null or coalesce(array_length(ids,1),0) = 0 then raise exception 'Not authorized' using errcode='42501'; end if;
  if array_length(ids,1) > 1 then raise exception 'Select a company first' using errcode='22023'; end if;
  return ids[1];
end $$;

create or replace function public.gst_require(p_module text, p_action text) returns uuid
language plpgsql stable security definer set search_path = '' as $$
begin
  if not public.gst_can(p_module, p_action) then
    raise exception 'You do not have % permission for %', p_action, replace(p_module,'gst-','GST ') using errcode='42501';
  end if;
  return public.gst_company();
end $$;

create or replace function public.gst_actor() returns text
language sql stable security definer set search_path = '' as $$
  select coalesce(nullif((public.erp_current_user()).full_name,''), (public.erp_current_user()).email, 'system') $$;

-- ------------------------------------------------------------------ configuration
create table if not exists public.gst_registrations (
  id uuid primary key default gen_random_uuid(),
  company_id uuid not null references public.companies(id),
  gstin text not null, legal_name text not null, trade_name text,
  state_code text not null check (state_code ~ '^\d{2}$'),
  registration_type text not null default 'REGULAR' check (registration_type in ('REGULAR','COMPOSITION','SEZ_UNIT','SEZ_DEVELOPER','CASUAL')),
  address text not null default '', city text, pincode text check (pincode is null or pincode ~ '^[1-9]\d{5}$'), phone text, email text,
  aggregate_turnover numeric not null default 0 check (aggregate_turnover >= 0),
  filing_frequency text not null default 'MONTHLY' check (filing_frequency in ('MONTHLY','QUARTERLY')),
  einvoice_enabled boolean not null default false, lut_no text, lut_valid_to date,
  bank_details text, signatory text,
  invoice_prefix text, dc_prefix text not null default 'DC',
  is_default boolean not null default false, active boolean not null default true,
  created_by text, created_at timestamptz not null default now(), updated_at timestamptz not null default now(),
  unique (company_id, gstin), check (substr(gstin,1,2) = state_code)
);
create unique index if not exists gst_registrations_one_default on public.gst_registrations(company_id) where is_default;

-- Statutory rules with effective dates. Shared reference data: everyone reads, only a Super Admin writes.
create table if not exists public.gst_rules (
  id uuid primary key default gen_random_uuid(),
  rule_key text not null, state_code text, value jsonb not null,
  effective_from date not null, effective_to date, source text not null, note text,
  updated_by text, updated_at timestamptz not null default now(),
  check (effective_to is null or effective_to >= effective_from)
);
create unique index if not exists gst_rules_key on public.gst_rules(rule_key, coalesce(state_code,''), effective_from);

create table if not exists public.gst_tax_configurations (
  id uuid primary key default gen_random_uuid(), company_id uuid not null references public.companies(id),
  hsn text not null check (hsn ~ '^\d{4}(\d{2}){0,2}$'), description text not null default '',
  supply_class text not null default 'TAXABLE' check (supply_class in ('TAXABLE','NIL','EXEMPT','NON_GST')),
  gst_rate numeric(6,3) not null default 0 check (gst_rate between 0 and 100),
  cess_rate numeric(6,3) not null default 0 check (cess_rate >= 0),
  effective_from date not null, effective_to date,
  updated_by text, updated_at timestamptz not null default now(),
  unique (company_id, hsn, effective_from), check (effective_to is null or effective_to >= effective_from)
);

create table if not exists public.gst_number_series (
  registration_id uuid not null references public.gst_registrations(id), company_id uuid not null references public.companies(id),
  fy text not null, doc_kind text not null, last_no int not null default 0, primary key (registration_id, fy, doc_kind)
);

-- ------------------------------------------------------------------ GST documents (invoice / credit note / debit note)
create table if not exists public.gst_documents (
  id uuid primary key default gen_random_uuid(), company_id uuid not null references public.companies(id),
  registration_id uuid not null references public.gst_registrations(id),
  doc_kind text not null check (doc_kind in ('INV','CRN','DBN')),
  doc_no text, doc_date date not null, fy text not null,
  status text not null default 'Draft' check (status in ('Draft','Validated','Approved','Issued','E-Invoice Pending','IRN Generated','Cancelled','Error')),
  source text not null check (source in ('ERP_INVOICE','SALES_ORDER','DELIVERY','MANUAL','NOTE')),
  -- ERP ids are kept as text, the ERP's own convention (cnc_bank_transactions.invoice_id); company checked by trigger
  erp_invoice_id text, erp_sales_order_id text, erp_sales_order_no text, erp_delivery_id text, erp_dc_no text, erp_customer_id text,
  original_document_id uuid references public.gst_documents(id), original_doc_no text, original_doc_date date, reason text,
  supply_type text not null default 'B2B' check (supply_type in ('B2B','B2C','SEZWP','SEZWOP','EXPWP','EXPWOP','DEXP')),
  reverse_charge boolean not null default false, pos text not null check (pos ~ '^\d{2}$'),
  buyer jsonb not null default '{}', ship_to jsonb not null default '{}', export_info jsonb not null default '{}',
  po_no text, payment_terms text, due_date date, notes text, round_off_on boolean not null default true,
  gross numeric(16,2) not null default 0, discount numeric(16,2) not null default 0, taxable numeric(16,2) not null default 0,
  cgst numeric(16,2) not null default 0, sgst numeric(16,2) not null default 0, igst numeric(16,2) not null default 0, cess numeric(16,2) not null default 0,
  round_off numeric(16,2) not null default 0, total numeric(16,2) not null default 0,
  validation jsonb not null default '{"errors":[],"warnings":[]}', snapshot jsonb,
  approved_by text, approved_at timestamptz, issued_by text, issued_at timestamptz, cancelled_at timestamptz, cancel_reason text,
  created_by text, created_at timestamptz not null default now(), updated_at timestamptz not null default now()
);
create unique index if not exists gst_documents_number on public.gst_documents(registration_id, fy, doc_kind, upper(doc_no)) where doc_no is not null;
create unique index if not exists gst_documents_erp_invoice on public.gst_documents(company_id, erp_invoice_id) where erp_invoice_id is not null;
create unique index if not exists gst_documents_erp_delivery on public.gst_documents(company_id, erp_delivery_id) where erp_delivery_id is not null and doc_kind='INV' and status <> 'Cancelled';
create index if not exists gst_documents_period on public.gst_documents(company_id, registration_id, doc_date);

create table if not exists public.gst_document_items (
  id uuid primary key default gen_random_uuid(), document_id uuid not null references public.gst_documents(id) on delete cascade,
  company_id uuid not null references public.companies(id), line_no int not null,
  item_name text not null default '', description text not null default '', hsn text, is_service boolean not null default false, uqc text not null default 'NOS',
  quantity numeric(16,3) not null check (quantity >= 0), rate numeric(16,4) not null check (rate >= 0), discount_pct numeric(7,4) not null default 0 check (discount_pct between 0 and 100),
  supply_class text not null default 'TAXABLE' check (supply_class in ('TAXABLE','NIL','EXEMPT','NON_GST')),
  gst_rate numeric(6,3) not null default 0, cess_rate numeric(6,3) not null default 0,
  taxable numeric(16,2) not null, cgst numeric(16,2) not null, sgst numeric(16,2) not null, igst numeric(16,2) not null, cess numeric(16,2) not null, total numeric(16,2) not null,
  unique (document_id, line_no)
);

create table if not exists public.gst_einvoice_records (
  id uuid primary key default gen_random_uuid(), company_id uuid not null references public.companies(id),
  document_id uuid not null references public.gst_documents(id),
  environment text not null check (environment in ('MOCK','SANDBOX','PRODUCTION')),
  status text not null check (status in ('Active','Cancelled')),
  irn text not null, ack_no text, ack_date timestamptz, signed_qr text, signed_invoice text,
  cancelled_at timestamptz, cancel_reason text, response jsonb, created_by text, created_at timestamptz not null default now(),
  check (environment <> 'MOCK' or irn like 'MOCK-%')          -- a mock can never look like a registered IRN
);
create unique index if not exists gst_einvoice_one_live on public.gst_einvoice_records(document_id, environment) where status = 'Active';

-- ------------------------------------------------------------------ delivery challans
create table if not exists public.gst_challans (
  id uuid primary key default gen_random_uuid(), company_id uuid not null references public.companies(id),
  registration_id uuid not null references public.gst_registrations(id),
  dc_no text not null, dc_date date not null, fy text not null,
  status text not null default 'Draft' check (status in ('Draft','Approved','Dispatched','Partially Received','Delivered','Cancelled')),
  source text not null check (source in ('ERP','SALES_ORDER','MANUAL')),   -- ERP: linked to challans that already exist in cnc_deliveries
  movement_type text not null check (movement_type in ('SUPPLY','JOB_WORK','REPAIR','OUTSIDE_PROCESSING','STOCK_TRANSFER','SALES_RETURN','OTHER')),
  movement_reason text, erp_sales_order_id text, erp_sales_order_no text, erp_customer_id text, reference_no text,
  consignee jsonb not null default '{}', ship_to jsonb not null default '{}', transport jsonb not null default '{}',
  pos text, items jsonb not null default '[]', total_qty numeric(16,3) not null default 0, taxable numeric(16,2) not null default 0,
  tax numeric(16,2) not null default 0, total numeric(16,2) not null default 0, expected_return date, notes text, snapshot jsonb,
  approved_by text, approved_at timestamptz, dispatched_by text, dispatched_at timestamptz, delivered_at timestamptz, cancelled_at timestamptz, cancel_reason text,
  created_by text, created_at timestamptz not null default now(), updated_at timestamptz not null default now(),
  unique (company_id, registration_id, fy, dc_no)
);

-- ------------------------------------------------------------------ e-way bills
create table if not exists public.gst_eway_bills (
  id uuid primary key default gen_random_uuid(), company_id uuid not null references public.companies(id),
  registration_id uuid not null references public.gst_registrations(id),
  document_id uuid references public.gst_documents(id), challan_id uuid references public.gst_challans(id),
  doc_no text not null, doc_date date not null, party_name text, value numeric(16,2) not null,
  status text not null default 'Pending' check (status in ('Pending','Active','Cancelled','Failed')),
  environment text check (environment in ('MANUAL','MOCK','SANDBOX','PRODUCTION')),
  ewb_no text, ewb_date timestamptz, valid_upto timestamptz, distance_km int not null default 0 check (distance_km between 0 and 4000),
  transport jsonb not null default '{}', payload jsonb not null default '{}', validation jsonb not null default '{}', history jsonb not null default '[]',
  last_error text, cancel_reason text, cancelled_at timestamptz,
  created_by text, created_at timestamptz not null default now(), updated_at timestamptz not null default now(),
  check ((document_id is null) <> (challan_id is null)),
  check (ewb_no is null or (environment = 'MOCK' and ewb_no like 'MOCK-%') or (environment <> 'MOCK' and ewb_no ~ '^\d{12}$'))
);
create unique index if not exists gst_eway_one_doc on public.gst_eway_bills(document_id) where document_id is not null and status <> 'Cancelled';
create unique index if not exists gst_eway_one_dc on public.gst_eway_bills(challan_id) where challan_id is not null and status <> 'Cancelled';
create unique index if not exists gst_eway_no on public.gst_eway_bills(ewb_no) where ewb_no is not null;

-- ------------------------------------------------------------------ purchases, GSTR-2B, returns
-- The ERP has goods receipts and purchase orders but no purchase invoice with GST values, which reconciliation needs.
create table if not exists public.gst_purchases (
  id uuid primary key default gen_random_uuid(), company_id uuid not null references public.companies(id),
  registration_id uuid not null references public.gst_registrations(id), erp_supplier_id text, erp_goods_receipt_id text,
  supplier_name text not null, supplier_gstin text, doc_type text not null default 'INV' check (doc_type in ('INV','CRN','DBN')),
  doc_no text not null, doc_date date not null, pos text, reverse_charge boolean not null default false,
  taxable numeric(16,2) not null default 0, igst numeric(16,2) not null default 0, cgst numeric(16,2) not null default 0, sgst numeric(16,2) not null default 0, cess numeric(16,2) not null default 0,
  itc_class text not null default 'ELIGIBLE' check (itc_class in ('ELIGIBLE','INELIGIBLE_17_5','INELIGIBLE_OTHER','REVIEW')),
  itc_category text not null default 'OTHER' check (itc_category in ('IMPORT_GOODS','IMPORT_SERVICES','RCM','ISD','OTHER')),
  claim_period date, notes text, voided boolean not null default false,
  created_by text, created_at timestamptz not null default now(), updated_at timestamptz not null default now()
);
create unique index if not exists gst_purchases_key on public.gst_purchases(registration_id, coalesce(supplier_gstin,upper(supplier_name)), doc_type, upper(doc_no), doc_date) where not voided;

create table if not exists public.gst_reconciliation_imports (
  id uuid primary key default gen_random_uuid(), company_id uuid not null references public.companies(id),
  registration_id uuid not null references public.gst_registrations(id), period date not null, file_name text, file_hash text not null,
  source text not null default 'FILE' check (source in ('FILE','PROVIDER')), entry_count int not null default 0, reconciled_at timestamptz,
  superseded boolean not null default false, created_by text, created_at timestamptz not null default now()
);
create unique index if not exists gst_recon_file on public.gst_reconciliation_imports(registration_id, period, file_hash) where not superseded;
create unique index if not exists gst_recon_live on public.gst_reconciliation_imports(registration_id, period) where not superseded;

create table if not exists public.gst_reconciliation_entries (
  id uuid primary key default gen_random_uuid(), import_id uuid not null references public.gst_reconciliation_imports(id) on delete cascade,
  company_id uuid not null references public.companies(id), in_2b boolean not null,
  supplier_gstin text, supplier_name text, doc_type text, doc_no text, doc_date date,
  taxable numeric(16,2) not null default 0, igst numeric(16,2) not null default 0, cgst numeric(16,2) not null default 0, sgst numeric(16,2) not null default 0, cess numeric(16,2) not null default 0,
  itc_available boolean, itc_reason text, reverse_charge boolean not null default false, purchase_id uuid references public.gst_purchases(id),
  match_status text not null default 'PENDING' check (match_status in ('PENDING','MATCHED','MISSING_IN_BOOKS','MISSING_IN_2B','GSTIN_MISMATCH','NUMBER_MISMATCH','VALUE_MISMATCH','TAX_MISMATCH','DUPLICATE')),
  difference jsonb not null default '{}', review text not null default 'OPEN' check (review in ('OPEN','ACCEPTED','REJECTED','FOLLOW_UP')), review_note text, reviewed_by text, reviewed_at timestamptz
);
create index if not exists gst_recon_entries_import on public.gst_reconciliation_entries(import_id);

create table if not exists public.gst_return_periods (
  id uuid primary key default gen_random_uuid(), company_id uuid not null references public.companies(id),
  registration_id uuid not null references public.gst_registrations(id), return_type text not null check (return_type in ('GSTR1','GSTR3B')),
  period_from date not null, period_to date not null, frequency text not null check (frequency in ('MONTHLY','QUARTERLY')), due_date date,
  status text not null default 'Draft' check (status in ('Draft','Data Prepared','Validated','Under Review','Approved','Submitted','Pending Response','Submission Failed','Reconciliation Required','Filed')),
  data jsonb not null default '{}', inputs jsonb not null default '{}', validation jsonb not null default '{"errors":[],"warnings":[]}',
  prepared_by text, prepared_at timestamptz, approved_by text, approved_at timestamptz,
  arn text, filed_at timestamptz, filed_via text check (filed_via in ('MANUAL','PRODUCTION')), filed_by text, provider_response jsonb,
  created_at timestamptz not null default now(), updated_at timestamptz not null default now(),
  unique (registration_id, return_type, period_from),
  check (status <> 'Filed' or (arn is not null and filed_at is not null and filed_via is not null))   -- "Filed" needs an acknowledgement
);

create table if not exists public.gst_amendments (
  id uuid primary key default gen_random_uuid(), company_id uuid not null references public.companies(id),
  registration_id uuid not null references public.gst_registrations(id), document_id uuid not null references public.gst_documents(id),
  period_from date not null, revised jsonb not null, reason text not null, created_by text, created_at timestamptz not null default now(),
  unique (document_id, period_from)
);

-- ------------------------------------------------------------------ logs
create table if not exists public.gst_api_logs (
  id uuid primary key default gen_random_uuid(), company_id uuid not null references public.companies(id),
  correlation_id uuid not null default gen_random_uuid(), operation text not null, record_id uuid not null, idempotency_key text not null,
  provider text, environment text, status text not null default 'STARTED' check (status in ('STARTED','SUCCESS','FAILED','UNKNOWN','RELEASED')),
  request jsonb, response jsonb, error_code text, error_message text, created_by text, started_at timestamptz not null default now(), finished_at timestamptz
);
-- one live or successful attempt per idempotency key: a second click cannot submit twice
create unique index if not exists gst_api_idempotent on public.gst_api_logs(idempotency_key) where status in ('STARTED','SUCCESS','UNKNOWN');

create table if not exists public.gst_audit_logs (
  id bigint generated always as identity primary key, company_id uuid not null references public.companies(id), user_id uuid, user_name text,
  action text not null, document_type text not null, document_id text not null, document_no text,
  previous_status text, new_status text, reason text, details jsonb, created_at timestamptz not null default now()
);
create index if not exists gst_audit_company on public.gst_audit_logs(company_id, created_at desc);

create or replace function public.gst_audit(p_company uuid, p_action text, p_type text, p_id text, p_no text, p_prev text, p_new text, p_reason text default null, p_details jsonb default null)
returns void language sql security definer set search_path = '' as $$
  insert into public.gst_audit_logs(company_id,user_id,user_name,action,document_type,document_id,document_no,previous_status,new_status,reason,details)
  values (p_company,(public.erp_current_user()).id,public.gst_actor(),p_action,p_type,p_id,p_no,p_prev,p_new,p_reason,p_details) $$;

-- ------------------------------------------------------------------ immutability (applies to every role, service key included)
create or replace function public.gst_guard_document() returns trigger language plpgsql set search_path = '' as $$
declare k text; o jsonb; n jsonb;
begin
  if tg_op = 'DELETE' then
    if old.issued_at is not null then raise exception 'Issued documents cannot be deleted' using errcode='42501'; end if;
    return old;
  end if;
  if old.issued_at is not null then
    o := to_jsonb(old); n := to_jsonb(new);
    for k in select jsonb_object_keys(o) loop
      if k not in ('status','cancelled_at','cancel_reason','updated_at') and o->k is distinct from n->k then
        raise exception 'Issued document % is locked (%): raise a credit or debit note', old.doc_no, k using errcode='42501';
      end if;
    end loop;
    if old.status = 'Cancelled' and new.status <> 'Cancelled' then raise exception 'A cancelled document cannot be reopened'; end if;
    if new.status in ('Draft','Validated','Approved') then raise exception 'An issued document cannot go back to %', new.status; end if;
  end if;
  return new;
end $$;
drop trigger if exists gst_guard on public.gst_documents;
create trigger gst_guard before update or delete on public.gst_documents for each row execute function public.gst_guard_document();

create or replace function public.gst_guard_items() returns trigger language plpgsql set search_path = '' as $$
begin
  if exists (select 1 from public.gst_documents d where d.id = coalesce(old.document_id,new.document_id) and d.issued_at is not null) then
    raise exception 'Lines of an issued document are locked' using errcode='42501'; end if;
  return coalesce(new,old);
end $$;
drop trigger if exists gst_guard on public.gst_document_items;
create trigger gst_guard before insert or update or delete on public.gst_document_items for each row execute function public.gst_guard_items();

create or replace function public.gst_guard_row() returns trigger language plpgsql set search_path = '' as $$
begin
  if tg_table_name = 'gst_audit_logs' then raise exception 'The audit history cannot be changed' using errcode='42501'; end if;
  if tg_op = 'DELETE' then raise exception 'Statutory records cannot be deleted' using errcode='42501'; end if;
  if tg_table_name = 'gst_return_periods' and to_jsonb(old)->>'status' = 'Filed' then raise exception 'A filed return is locked: correct it through an amendment in a later period' using errcode='42501'; end if;
  return new;
end $$;
do $$ declare t text; begin
  foreach t in array array['gst_audit_logs','gst_return_periods','gst_einvoice_records','gst_eway_bills','gst_challans','gst_api_logs'] loop
    execute format('drop trigger if exists gst_guard on public.%I', t);
    execute format('create trigger gst_guard before update or delete on public.%I for each row execute function public.gst_guard_row()', t);
  end loop;
end $$;

-- ------------------------------------------------------------------ linked ERP rows must be of the same company (the ERP's own check)
do $$ declare r record; begin
  for r in select * from (values ('gst_documents','erp_invoice_id','cnc_invoices'),('gst_documents','erp_sales_order_id','cnc_sales_orders'),
      ('gst_documents','erp_delivery_id','cnc_deliveries'),('gst_documents','erp_customer_id','cnc_customers'),('gst_challans','erp_sales_order_id','cnc_sales_orders'),
      ('gst_challans','erp_customer_id','cnc_customers'),('gst_purchases','erp_supplier_id','cnc_suppliers'),('gst_purchases','erp_goods_receipt_id','cnc_goods_receipts')) v(t,c,ref) loop
    execute format('drop trigger if exists %I on public.%I', 'zz_same_'||r.c, r.t);
    execute format('create trigger %I before insert or update on public.%I for each row execute function public.erp_check_same_company(%L,%L)', 'zz_same_'||r.c, r.t, r.c, r.ref);
  end loop;
end $$;

-- ------------------------------------------------------------------ row level security: read own company; every write goes through a checked function
do $$ declare r record; begin
  for r in select * from (values ('gst_registrations',null),('gst_tax_configurations',null),('gst_number_series','gst-settings'),('gst_documents','gst-invoices'),('gst_document_items','gst-invoices'),
      ('gst_einvoice_records','gst-invoices'),('gst_challans','gst-dc'),('gst_eway_bills','gst-eway'),('gst_purchases','gst-recon'),('gst_reconciliation_imports','gst-recon'),
      ('gst_reconciliation_entries','gst-recon'),('gst_return_periods','gst-returns'),('gst_amendments','gst-returns'),('gst_api_logs','gst-settings'),('gst_audit_logs','gst-audit')) v(t,m) loop
    execute format('alter table public.%I enable row level security', r.t);
    execute format('drop policy if exists gst_read on public.%I', r.t);
    execute format('create policy gst_read on public.%I for select to authenticated using (company_id = any ((select public.erp_visible_company_ids())::uuid[]) %s)',
      r.t, case when r.m is null then '' else format('and (select public.gst_can(%L,''view''))', r.m) end);
    execute format('revoke all on public.%I from anon, authenticated', r.t);
    execute format('grant select on public.%I to authenticated', r.t);
  end loop;
end $$;
alter table public.gst_rules enable row level security;
drop policy if exists gst_read on public.gst_rules;
create policy gst_read on public.gst_rules for select to authenticated using ((select (public.erp_current_user()).id) is not null);
revoke all on public.gst_rules from anon, authenticated; grant select on public.gst_rules to authenticated;
alter table public.gst_user_permissions enable row level security;
drop policy if exists gst_read on public.gst_user_permissions;
create policy gst_read on public.gst_user_permissions for select to authenticated using (exists (select 1 from public.company_users cu where cu.id = user_id and public.erp_can_see_user(cu.company_id, cu.id)));
revoke all on public.gst_user_permissions from anon, authenticated; grant select on public.gst_user_permissions to authenticated;

commit;
