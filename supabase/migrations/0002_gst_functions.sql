-- ARGUS GST & LOGISTICS 2/3: tax engine and every write operation. Additive only.
begin;
-- ==================================================================== helpers
create or replace function public.gst_state_code(p text) returns text language sql immutable set search_path = '' as $$
  select coalesce(substring(p from '\((\d{2})\)'), case when btrim(p) ~ '^\d{2}$' then btrim(p) end,
   (select c from (values ('01','jammu and kashmir'),('02','himachal pradesh'),('03','punjab'),('04','chandigarh'),('05','uttarakhand'),('06','haryana'),('07','delhi'),('08','rajasthan'),('09','uttar pradesh'),('10','bihar'),('11','sikkim'),('12','arunachal pradesh'),('13','nagaland'),('14','manipur'),('15','mizoram'),('16','tripura'),('17','meghalaya'),('18','assam'),('19','west bengal'),('20','jharkhand'),('21','odisha'),('22','chhattisgarh'),('23','madhya pradesh'),('24','gujarat'),('26','dadra and nagar haveli and daman and diu'),('27','maharashtra'),('29','karnataka'),('30','goa'),('31','lakshadweep'),('32','kerala'),('33','tamil nadu'),('33','tamilnadu'),('34','puducherry'),('35','andaman and nicobar islands'),('36','telangana'),('37','andhra pradesh'),('38','ladakh'),('96','other country'),('97','other territory')) s(c,n) where n = lower(btrim(p)) limit 1)) $$;

create or replace function public.gst_gstin_valid(p text) returns boolean language plpgsql immutable set search_path = '' as $$
declare cs text := '0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZ'; s int := 0; v int; i int;
begin
  if p is null or p !~ '^\d{2}[A-Z]{5}\d{4}[A-Z][1-9A-Z][A-Z][0-9A-Z]$' then return false; end if;
  for i in 1..14 loop
    v := (strpos(cs, substr(p,i,1)) - 1) * (case when i % 2 = 0 then 2 else 1 end);
    s := s + v / 36 + v % 36;
  end loop;
  return substr(cs, (36 - s % 36) % 36 + 1, 1) = substr(p,15,1);
end $$;

create or replace function public.gst_fy(d date) returns text language sql immutable set search_path = '' as $$
  select y::text || '-' || lpad(((y+1) % 100)::text,2,'0') from (select extract(year from d)::int - (extract(month from d) < 4)::int y) t $$;

create or replace function public.gst_rule(p_key text, p_date date, p_state text default null) returns jsonb language sql stable security definer set search_path = '' as $$
  select value from public.gst_rules where rule_key = p_key and (state_code is null or state_code = p_state)
    and effective_from <= p_date and (effective_to is null or effective_to >= p_date) order by state_code nulls last, effective_from desc limit 1 $$;

create or replace function public.gst_norm_no(p text) returns text language sql immutable set search_path = '' as $$
  select ltrim(regexp_replace(upper(coalesce(p,'')),'[^A-Z0-9]','','g'),'0') $$;

create or replace function public.gst_next_no(r public.gst_registrations, p_fy text, p_kind text, p_prefix text) returns text
language plpgsql security definer set search_path = '' as $$
declare n int; v text;
begin
  loop
    insert into public.gst_number_series(registration_id,company_id,fy,doc_kind,last_no) values (r.id,r.company_id,p_fy,p_kind,1)
      on conflict (registration_id,fy,doc_kind) do update set last_no = public.gst_number_series.last_no + 1 returning last_no into n;
    v := p_prefix || '/' || substr(p_fy,3) || '/' || lpad(n::text,4,'0');
    if length(v) > 16 then raise exception 'Document number % is longer than 16 characters: shorten the prefix', v; end if;
    exit when not exists (select 1 from public.cnc_invoices where company_id=r.company_id and invoice_no=v)
          and not exists (select 1 from public.cnc_deliveries where company_id=r.company_id and delivery_no=v)
          and not exists (select 1 from public.gst_challans where company_id=r.company_id and dc_no=v);
  end loop;
  return v;
end $$;

create or replace function public.gst_reg(p_id uuid, p_company uuid) returns public.gst_registrations language plpgsql stable security definer set search_path = '' as $$
declare r public.gst_registrations;
begin
  select * into r from public.gst_registrations where id = p_id and company_id = p_company;
  if r.id is null then raise exception 'GST registration not found' using errcode='P0002'; end if;
  return r;
end $$;

create or replace function public.gst_period_filed(p_reg uuid, p_date date) returns boolean language sql stable security definer set search_path = '' as $$
  select exists (select 1 from public.gst_return_periods where registration_id=p_reg and return_type='GSTR1' and status in ('Filed','Submitted','Pending Response') and p_date between period_from and period_to) $$;

-- ==================================================================== tax engine
-- Treatment comes from supply type + supplier state code + place of supply code, never from state names.
create or replace function public.gst_compute(p_supplier_state text, p_supply_type text, p_pos text, p_reverse boolean, p_round boolean, p_items jsonb) returns jsonb
language plpgsql immutable set search_path = '' as $$
declare l jsonb; n int := 0; lines jsonb := '[]'; q numeric; r numeric; d numeric; gr numeric; cr numeric; cls text; tx numeric; g numeric;
  c numeric; s numeric; i numeric; ce numeric; zero boolean := p_supply_type in ('SEZWOP','EXPWOP');
  inter boolean := p_supply_type in ('SEZWP','SEZWOP','EXPWP','EXPWOP') or p_supplier_state <> p_pos;
  t_g numeric := 0; t_x numeric := 0; t_c numeric := 0; t_s numeric := 0; t_i numeric := 0; t_ce numeric := 0; pre numeric; tot numeric;
begin
  for l in select * from jsonb_array_elements(coalesce(p_items,'[]')) loop
    n := n + 1;
    q := coalesce(nullif(l->>'quantity','')::numeric,0); r := coalesce(nullif(l->>'rate','')::numeric,0); d := coalesce(nullif(l->>'discount_pct','')::numeric,0);
    if q < 0 or r < 0 or d < 0 or d > 100 then raise exception 'Line %: quantity, rate or discount is out of range', n using errcode='22023'; end if;
    cls := coalesce(nullif(l->>'supply_class',''),'TAXABLE');
    gr := case when cls='TAXABLE' then coalesce(nullif(l->>'gst_rate','')::numeric,0) else 0 end;
    cr := case when cls='TAXABLE' then coalesce(nullif(l->>'cess_rate','')::numeric,0) else 0 end;
    g := round(q*r,2); tx := round(q*r*(1-d/100),2); c := 0; s := 0; i := 0; ce := 0;
    if not zero then
      if inter then i := round(tx*gr/100,2); else c := round(tx*gr/200,2); s := c; end if;
      ce := round(tx*cr/100,2);
    end if;
    lines := lines || jsonb_build_object('line_no',n,'item_name',coalesce(l->>'item_name',''),'description',coalesce(l->>'description',''),'hsn',nullif(btrim(l->>'hsn'),''),
      'is_service',coalesce((l->>'is_service')::boolean, coalesce(l->>'hsn','') like '99%'),'uqc',upper(coalesce(nullif(l->>'uqc',''),'NOS')),'quantity',q,'rate',r,'discount_pct',d,'supply_class',cls,
      'gst_rate',gr,'cess_rate',cr,'taxable',tx,'cgst',c,'sgst',s,'igst',i,'cess',ce,'total',tx + case when p_reverse then 0 else c+s+i+ce end);
    t_g := t_g+g; t_x := t_x+tx; t_c := t_c+c; t_s := t_s+s; t_i := t_i+i; t_ce := t_ce+ce;
  end loop;
  pre := t_x + case when p_reverse then 0 else t_c+t_s+t_i+t_ce end;      -- reverse charge: tax is shown but not collected
  tot := case when p_round then round(pre) else pre end;
  return jsonb_build_object('items',lines,'totals',jsonb_build_object('gross',t_g,'discount',t_g-t_x,'taxable',t_x,'cgst',t_c,'sgst',t_s,'igst',t_i,'cess',t_ce,'round_off',tot-pre,'total',tot),'inter',inter);
end $$;

create or replace function public.gst_einvoice_applicable(d public.gst_documents) returns boolean language sql stable security definer set search_path = '' as $$
  select r.einvoice_enabled and r.registration_type <> 'SEZ_UNIT' and d.supply_type <> 'B2C'
     and r.aggregate_turnover > coalesce((public.gst_rule('einvoice_turnover', d.doc_date))::text::numeric, 0)
  from public.gst_registrations r where r.id = d.registration_id $$;

-- ==================================================================== documents
create or replace function public.gst_check_document(p_id uuid) returns jsonb language plpgsql stable security definer set search_path = '' as $$
declare d public.gst_documents; r public.gst_registrations; o public.gst_documents; e text[] := '{}'; w text[] := '{}'; it record; rates jsonb; digits int; inv public.cnc_invoices; g text; v numeric; lim jsonb; cfg public.gst_tax_configurations;
begin
  select * into d from public.gst_documents where id=p_id; select * into r from public.gst_registrations where id=d.registration_id;
  g := d.buyer->>'gstin'; rates := public.gst_rule('allowed_rates',d.doc_date);
  digits := (public.gst_rule('hsn_min_digits',d.doc_date)->>case when r.aggregate_turnover > 50000000 then 'above_5cr' else 'upto_5cr' end)::int;
  if not public.gst_gstin_valid(r.gstin) then e := e || 'Your own GSTIN is not valid'::text; end if;
  if r.address = '' then e := e || 'Your registered address is missing (Company & GST Settings)'::text; end if;
  if coalesce(btrim(d.buyer->>'name'),'') = '' then e := e || 'Customer name is missing'::text; end if;
  if d.supply_type in ('B2B','SEZWP','SEZWOP','DEXP') and coalesce(g,'') = '' then e := e || 'Customer GSTIN is required for this supply type'::text; end if;
  if coalesce(g,'') <> '' and not public.gst_gstin_valid(g) then e := e || ('Customer GSTIN '||g||' is not valid')::text; end if;
  if g = r.gstin then e := e || 'Customer GSTIN is the same as your own GSTIN'::text; end if;
  if d.supply_type = 'B2C' and coalesce(g,'') <> '' then w := w || 'Customer has a GSTIN but the supply is marked B2C'::text; end if;
  if coalesce(d.buyer->>'address','') = '' then if d.supply_type='B2C' then w := w || 'Billing address is missing'::text; else e := e || 'Billing address is missing'::text; end if; end if;
  if d.supply_type in ('EXPWP','EXPWOP') and d.pos <> '96' then e := e || 'Place of supply for an export must be 96 (Other country)'::text; end if;
  if d.supply_type in ('EXPWOP','SEZWOP') and (r.lut_no is null or r.lut_valid_to < d.doc_date) then e := e || 'A valid LUT is needed to supply without payment of tax'::text; end if;
  if d.pos <> '96' and public.gst_state_code(d.pos) is null then e := e || 'Place of supply is not valid'::text; end if;
  if d.doc_date > public.erp_today(d.company_id) then e := e || 'Document date is in the future'::text; end if;
  if d.doc_no is not null and d.doc_no !~ '^[A-Za-z1-9][A-Za-z0-9/-]{0,15}$' then e := e || ('Number '||d.doc_no||' must be up to 16 letters, digits, / or - and not start with 0, / or -')::text; end if;
  if public.gst_period_filed(d.registration_id,d.doc_date) then e := e || 'GSTR-1 of this month is already submitted or filed'::text; end if;
  if not exists (select 1 from public.gst_document_items where document_id=d.id) then e := e || 'Add at least one item'::text; end if;
  for it in select * from public.gst_document_items where document_id=d.id order by line_no loop
    if it.hsn is null then e := e || format('Line %s: HSN/SAC is missing',it.line_no);
    elsif it.hsn !~ '^\d{4}(\d{2}){0,2}$' then e := e || format('Line %s: HSN/SAC %s is not valid',it.line_no,it.hsn);
    elsif length(it.hsn) < digits and d.supply_type <> 'B2C' then e := e || format('Line %s: HSN/SAC needs at least %s digits at your turnover',it.line_no,digits); end if;
    if it.quantity = 0 and not it.is_service then e := e || format('Line %s: quantity is zero',it.line_no); end if;
    if it.taxable = 0 then w := w || format('Line %s: taxable value is zero',it.line_no); end if;
    if it.supply_class='TAXABLE' and not rates @> to_jsonb(it.gst_rate::float8) then e := e || format('Line %s: %s%% is not a GST rate in force on %s',it.line_no,it.gst_rate::float8,to_char(d.doc_date,'DD-MM-YYYY')); end if;
    select * into cfg from public.gst_tax_configurations c where c.company_id=d.company_id and c.hsn=it.hsn and c.effective_from<=d.doc_date and (c.effective_to is null or c.effective_to>=d.doc_date) order by effective_from desc limit 1;
    if cfg.id is not null and (cfg.gst_rate<>it.gst_rate or cfg.supply_class<>it.supply_class) then w := w || format('Line %s: HSN %s is set up at %s%%, the line has %s%%',it.line_no,it.hsn,cfg.gst_rate::float8,it.gst_rate::float8); end if;
  end loop;
  if d.cess > 0 then w := w || 'The ERP ledger has no cess account: cess is included in Sales there and needs a journal'::text; end if;
  if d.doc_kind <> 'INV' then
    if d.original_document_id is null and coalesce(d.original_doc_no,'')='' then e := e || 'The original invoice is missing'::text; end if;
    if coalesce(btrim(d.reason),'')='' then e := e || 'A reason is required'::text; end if;
    if d.original_doc_date > d.doc_date then e := e || 'The note is dated before its invoice'::text; end if;
    if d.doc_kind='CRN' and d.original_document_id is not null then
      select * into o from public.gst_documents where id=d.original_document_id;
      select coalesce(sum(total),0) into v from public.gst_documents where original_document_id=o.id and doc_kind='CRN' and status<>'Cancelled' and id<>d.id;
      if o.status='Cancelled' then e := e || 'The original invoice is cancelled'::text; end if;
      if v + d.total > o.total + coalesce((select sum(total) from public.gst_documents where original_document_id=o.id and doc_kind='DBN' and issued_at is not null and status<>'Cancelled'),0) + 1 then e := e || format('Credit notes would exceed the invoice value (already credited %s)',v); end if;
    end if;
  end if;
  if d.erp_invoice_id is not null and d.source='ERP_INVOICE' then
    select * into inv from public.cnc_invoices where id::text=d.erp_invoice_id and company_id=d.company_id;
    if inv.id is null then e := e || 'The ERP invoice no longer exists'::text;
    else
      if inv.cancelled then e := e || 'The ERP invoice is cancelled'::text; end if;
      if abs(coalesce(inv.amount,0)-d.total) > 1 then e := e || format('Total %s differs from the ERP invoice total %s',d.total,inv.amount); end if;
      if abs(coalesce(inv.igst,0)-d.igst) > 1 or abs(coalesce(inv.cgst,0)+coalesce(inv.sgst,0)-d.cgst-d.sgst) > 1 then
        e := e || format('Tax type differs from the ERP invoice (ERP: CGST+SGST %s, IGST %s; correct for this place of supply: CGST+SGST %s, IGST %s)',inv.cgst+inv.sgst,inv.igst,d.cgst+d.sgst,d.igst); end if;
    end if;
  end if;
  if public.gst_einvoice_applicable(d) then
    lim := public.gst_rule('einvoice_report_days',d.doc_date);
    if lim is not null and r.aggregate_turnover >= (lim->>'min_turnover')::numeric and public.erp_today(d.company_id)-d.doc_date > (lim->>'days')::int then w := w || format('Older than %s days: the IRP will reject this e-invoice',lim->>'days'); end if;
    if d.supply_type not like 'EXP%' and coalesce(d.buyer->>'pincode','') !~ '^[1-9]\d{5}$' then w := w || 'E-invoice needs the customer PIN code'::text; end if;
    if coalesce(d.buyer->>'city','')='' then w := w || 'E-invoice needs the customer city'::text; end if;
    if r.pincode is null or coalesce(r.city,'')='' then w := w || 'E-invoice needs your own city and PIN code'::text; end if;
  end if;
  return jsonb_build_object('errors',to_jsonb(e),'warnings',to_jsonb(w));
end $$;

-- internal: writes a draft (no permission check of its own; not callable from the app)
create or replace function public.gst_write_document(p jsonb, p_company uuid) returns uuid language plpgsql security definer set search_path = '' as $$
declare r public.gst_registrations := public.gst_reg((p->>'registration_id')::uuid,p_company); d public.gst_documents; o public.gst_documents; c jsonb; t jsonb; v_id uuid := nullif(p->>'id','')::uuid; v_date date := (p->>'doc_date')::date;
  k text := coalesce(p->>'doc_kind','INV'); st text := coalesce(nullif(p->>'supply_type',''),'B2B'); b jsonb := coalesce(p->'buyer','{}');
begin
  if v_date is null then raise exception 'Document date is required'; end if;
  if v_id is not null then
    select * into d from public.gst_documents where id=v_id and company_id=p_company for update;
    if d.id is null then raise exception 'Document not found' using errcode='P0002'; end if;
    if d.issued_at is not null or d.status='Cancelled' then raise exception 'Only drafts can be edited; raise a credit or debit note for %', d.doc_no; end if;
  end if;
  if k <> 'INV' then
    select * into o from public.gst_documents where id=coalesce(nullif(p->>'original_document_id','')::uuid,d.original_document_id) and company_id=p_company;
    if o.id is null or o.issued_at is null or o.doc_kind<>'INV' then raise exception 'Choose an issued invoice for the credit or debit note'; end if;
    if o.registration_id<>r.id then raise exception 'The note must use the GST registration of the invoice'; end if;
    b := o.buyer; st := o.supply_type;                                  -- a note always follows its invoice
  end if;
  b := b || jsonb_build_object('gstin',nullif(upper(btrim(coalesce(b->>'gstin',''))),''));
  c := public.gst_compute(r.state_code, st, coalesce(o.pos,p->>'pos'), coalesce(o.reverse_charge,(p->>'reverse_charge')::boolean,false), coalesce((p->>'round_off_on')::boolean,true), p->'items'); t := c->'totals';
  if v_id is null then
    insert into public.gst_documents(company_id,registration_id,doc_kind,doc_no,doc_date,fy,source,erp_invoice_id,erp_sales_order_id,erp_sales_order_no,erp_delivery_id,erp_dc_no,erp_customer_id,pos,created_by)
    values (p_company,r.id,k,nullif(p->>'doc_no',''),v_date,public.gst_fy(v_date),case when k<>'INV' and nullif(p->>'erp_invoice_id','') is null then 'NOTE' else coalesce(p->>'source','MANUAL') end,nullif(p->>'erp_invoice_id',''),nullif(p->>'erp_sales_order_id',''),nullif(p->>'erp_sales_order_no',''),
      nullif(p->>'erp_delivery_id',''),nullif(p->>'erp_dc_no',''),coalesce(o.erp_customer_id,nullif(p->>'erp_customer_id','')),coalesce(o.pos,p->>'pos'),public.gst_actor()) returning id into v_id;
    perform public.gst_audit(p_company,'created',k,v_id::text,p->>'doc_no',null,'Draft');
  else
    perform public.gst_audit(p_company,'edited',k,v_id::text,d.doc_no,d.status,'Draft');
  end if;
  update public.gst_documents set registration_id=r.id, doc_date=v_date, fy=public.gst_fy(v_date), status='Draft', supply_type=st, reverse_charge=coalesce(o.reverse_charge,(p->>'reverse_charge')::boolean,false), pos=coalesce(o.pos,p->>'pos'),
    original_document_id=o.id, original_doc_no=coalesce(o.doc_no,nullif(p->>'original_doc_no','')), original_doc_date=coalesce(o.doc_date,nullif(p->>'original_doc_date','')::date), reason=nullif(btrim(p->>'reason'),''),
    buyer=b, ship_to=coalesce(p->'ship_to',o.ship_to,'{}'), export_info=coalesce(p->'export_info','{}'), po_no=nullif(p->>'po_no',''), payment_terms=nullif(p->>'payment_terms',''), due_date=nullif(p->>'due_date','')::date, notes=nullif(p->>'notes',''),
    round_off_on=coalesce((p->>'round_off_on')::boolean,true), gross=(t->>'gross')::numeric, discount=(t->>'discount')::numeric, taxable=(t->>'taxable')::numeric, cgst=(t->>'cgst')::numeric, sgst=(t->>'sgst')::numeric, igst=(t->>'igst')::numeric, cess=(t->>'cess')::numeric,
    round_off=(t->>'round_off')::numeric, total=(t->>'total')::numeric, approved_by=null, approved_at=null, updated_at=now() where id=v_id;
  delete from public.gst_document_items where document_id=v_id;
  insert into public.gst_document_items(document_id,company_id,line_no,item_name,description,hsn,is_service,uqc,quantity,rate,discount_pct,supply_class,gst_rate,cess_rate,taxable,cgst,sgst,igst,cess,total)
    select v_id,p_company,x.line_no,x.item_name,x.description,x.hsn,x.is_service,x.uqc,x.quantity,x.rate,x.discount_pct,x.supply_class,x.gst_rate,x.cess_rate,x.taxable,x.cgst,x.sgst,x.igst,x.cess,x.total
    from jsonb_to_recordset(c->'items') x(line_no int,item_name text,description text,hsn text,is_service boolean,uqc text,quantity numeric,rate numeric,discount_pct numeric,supply_class text,gst_rate numeric,cess_rate numeric,taxable numeric,cgst numeric,sgst numeric,igst numeric,cess numeric,total numeric);
  update public.gst_documents set validation=public.gst_check_document(v_id) where id=v_id;
  return v_id;
end $$;

create or replace function public.gst_save_document(p jsonb) returns uuid language plpgsql security definer set search_path = '' as $$
declare v uuid := public.gst_require('gst-invoices', case when nullif(p->>'id','') is null then 'create' else 'edit' end);
begin
  if nullif(p->>'id','') is null and coalesce(p->>'source','')='ERP_INVOICE' then raise exception 'Use the ERP invoice import for existing invoices'; end if;
  if nullif(p->>'id','') is not null then p := p || (select jsonb_build_object('doc_kind',doc_kind,'doc_no',doc_no,'original_document_id',original_document_id) from public.gst_documents where id=(p->>'id')::uuid and company_id=v); end if;
  return public.gst_write_document(p - 'erp_invoice_id', v);
end $$;

-- Brings existing ERP invoices under GST control. Reads the ERP rows; never changes them.
create or replace function public.gst_import_invoices(p_registration uuid, p_ids text[]) returns jsonb language plpgsql security definer set search_path = '' as $$
declare v uuid := public.gst_require('gst-invoices','create'); r public.gst_registrations := public.gst_reg(p_registration,v); inv public.cnc_invoices; o public.gst_documents; x text; out jsonb := '[]'; v_id uuid; v_pos text; v_k text;
begin
  foreach x in array p_ids loop
    begin
      select * into inv from public.cnc_invoices where id::text=x and company_id=v; o := null;
      if inv.id is null then raise exception 'Invoice not found'; end if;
      if inv.invoice_type in ('Proforma Invoice','Quotation') then raise exception '% is not a tax document', inv.invoice_type; end if;
      if inv.cancelled then raise exception 'The invoice is cancelled in the ERP'; end if;
      if exists (select 1 from public.gst_documents where company_id=v and erp_invoice_id=x) then raise exception 'Already prepared'; end if;
      v_k := case when inv.invoice_type='Credit Note' then 'CRN' else 'INV' end;
      if v_k='CRN' then
        select * into o from public.gst_documents where company_id=v and erp_invoice_id=inv.credit_note_of;
        if o.id is null or o.issued_at is null then raise exception 'Prepare and issue the original invoice first'; end if;
      end if;
      v_pos := coalesce(public.gst_state_code(inv.place_of_supply), case when public.gst_gstin_valid(upper(btrim(inv.customer_gstin))) then substr(btrim(inv.customer_gstin),1,2) end, r.state_code);
      v_id := public.gst_write_document(jsonb_build_object('registration_id',r.id,'doc_kind',v_k,'doc_no',inv.invoice_no,'doc_date',coalesce(inv.invoice_date,inv.created_at::date),'source','ERP_INVOICE','erp_invoice_id',x,
        'original_document_id',o.id,'reason',case when v_k='CRN' then coalesce(inv.notes,'Credit note') end,'erp_sales_order_id',inv.sales_order_id,'erp_delivery_id',case when v_k='INV' then inv.delivery_id end,'erp_dc_no',inv.dc_no,'erp_customer_id',inv.customer_id,'pos',v_pos,
        'supply_type',case when coalesce(btrim(inv.customer_gstin),'')='' then 'B2C' else 'B2B' end,
        'buyer',jsonb_build_object('name',inv.customer_name,'gstin',inv.customer_gstin,'address',inv.billing_address,'state_code',coalesce(case when public.gst_gstin_valid(upper(btrim(inv.customer_gstin))) then substr(btrim(inv.customer_gstin),1,2) end,v_pos),'pincode',substring(inv.billing_address from '([1-9]\d{5})(?!.*\d{6})')),
        'po_no',inv.po_no,'payment_terms',inv.payment_terms,'due_date',inv.due_date,'notes',inv.notes,'round_off_on',coalesce(inv.round_off,0)<>0 or inv.amount=round(inv.amount),
        'items',(select jsonb_agg(jsonb_build_object('item_name',i.description,'description','','hsn',i.hsn,'quantity',i.quantity,'uqc',i.unit,'rate',i.rate,'discount_pct',i.discount_pct,'gst_rate',i.gst_rate) order by i.line_no) from public.cnc_invoice_items i where i.invoice_id=x and i.company_id=v)),v);
      out := out || (select jsonb_build_object('id',x,'document_id',v_id,'ok',true,'errors',validation->'errors') from public.gst_documents where id=v_id);
    exception when others then out := out || jsonb_build_object('id',x,'ok',false,'error',sqlerrm); end;
  end loop;
  return out;
end $$;

-- validate / approve / discard a draft
create or replace function public.gst_document_action(p_id uuid, p_action text, p_reason text default null) returns jsonb language plpgsql security definer set search_path = '' as $$
declare v uuid := public.gst_require('gst-invoices', case p_action when 'validate' then 'edit' when 'discard' then 'edit' else 'approve' end); d public.gst_documents; c jsonb; s text;
begin
  select * into d from public.gst_documents where id=p_id and company_id=v for update;
  if d.id is null then raise exception 'Document not found' using errcode='P0002'; end if;
  if d.issued_at is not null or d.status='Cancelled' then raise exception 'The document is already %', d.status; end if;
  c := public.gst_check_document(p_id);
  if p_action='validate' then s := case when jsonb_array_length(c->'errors')=0 then 'Validated' else 'Draft' end;
  elsif p_action='approve' then
    if d.status not in ('Validated','Error') or jsonb_array_length(c->'errors')>0 then raise exception 'Only a validated document without errors can be approved'; end if; s := 'Approved';
  elsif p_action='discard' then
    if coalesce(btrim(p_reason),'')='' then raise exception 'A reason is required'; end if;
    perform public.gst_audit(v,'draft discarded',d.doc_kind,p_id::text,d.doc_no,d.status,null,p_reason,to_jsonb(d));
    delete from public.gst_documents where id=p_id; return c;
  else raise exception 'Unknown action %', p_action; end if;
  update public.gst_documents set status=s, validation=c, approved_by=case when s='Approved' then public.gst_actor() end, approved_at=case when s='Approved' then now() end, updated_at=now() where id=p_id;
  perform public.gst_audit(v,p_action,d.doc_kind,p_id::text,d.doc_no,d.status,s);
  return c;
end $$;

-- Issue: one transaction creates the single ERP invoice (when it does not exist yet), numbers it and freezes the snapshot.
create or replace function public.gst_issue_document(p_id uuid, p_confirm_repeat boolean default false) returns jsonb language plpgsql security definer set search_path = '' as $$
declare v uuid := public.gst_require('gst-invoices','approve'); d public.gst_documents; r public.gst_registrations; c jsonb; res jsonb; v_no text; v_erp text; s text; prior text; v_items jsonb; notax boolean; orig text;
begin
  select * into d from public.gst_documents where id=p_id and company_id=v for update;
  if d.id is null then raise exception 'Document not found' using errcode='P0002'; end if;
  if d.issued_at is not null then raise exception '% is already issued', d.doc_no; end if;
  if d.status<>'Approved' then raise exception 'Approve the document before issuing it'; end if;
  c := public.gst_check_document(p_id);
  if jsonb_array_length(c->'errors')>0 then raise exception 'Cannot issue: %', c->'errors'->>0; end if;
  select * into r from public.gst_registrations where id=d.registration_id;
  select jsonb_agg(to_jsonb(i)-'id'-'document_id'-'company_id' order by line_no) into v_items from public.gst_document_items i where document_id=p_id;
  v_no := d.doc_no; v_erp := d.erp_invoice_id; notax := d.reverse_charge or d.supply_type in ('SEZWOP','EXPWOP');
  if v_erp is null then
    if public.erp_report_company() is distinct from v then raise exception 'Documents cannot be issued while viewing a demo company'; end if;
    perform pg_advisory_xact_lock(hashtextextended('gst_issue:'||v::text,0));
    if d.doc_kind='INV' then
      select string_agg(invoice_no,', ') into prior from public.cnc_invoices where company_id=v and not cancelled and invoice_type in ('Sales Invoice','Estimated') and (delivery_id=d.erp_delivery_id or (d.erp_dc_no is not null and dc_no=d.erp_dc_no));
      if prior is not null then raise exception 'This delivery challan is already invoiced in the ERP (%). Prepare that invoice instead.', prior; end if;
      select string_agg(invoice_no,', ') into prior from public.cnc_invoices where company_id=v and not cancelled and invoice_type in ('Sales Invoice','Estimated') and sales_order_id=d.erp_sales_order_id;
      if prior is not null and not p_confirm_repeat then raise exception 'REPEAT_BILLING: this sales order already has invoice %. Confirm that this is a further part billing.', prior; end if;
    end if;
    if v_no is null and (d.doc_kind='DBN' or r.invoice_prefix is not null) then v_no := public.gst_next_no(r,d.fy,d.doc_kind,case d.doc_kind when 'INV' then r.invoice_prefix when 'CRN' then 'CN' else 'DN' end); end if;
    select erp_invoice_id into orig from public.gst_documents where id=d.original_document_id;
    res := public.erp_save_invoice(jsonb_build_object('invoice_no',v_no,'invoice_type',case when d.doc_kind='CRN' then 'Credit Note' else 'Sales Invoice' end,'invoice_date',d.doc_date,'due_date',d.due_date,'customer_name',d.buyer->>'name','customer_id',d.erp_customer_id,
      'customer_gstin',d.buyer->>'gstin','billing_address',d.buyer->>'address','place_of_supply',d.pos,'po_no',d.po_no,'dc_no',d.erp_dc_no,'sales_order_id',d.erp_sales_order_id,'delivery_id',d.erp_delivery_id,'part_name',v_items->0->>'item_name',
      'quantity',(select round(sum((x->>'quantity')::numeric)) from jsonb_array_elements(v_items) x),'payment_terms',d.payment_terms,'notes',concat_ws(' ',case when d.doc_kind='DBN' then 'Debit note against '||d.original_doc_no end,d.reason,d.notes),'credit_note_of',case when d.doc_kind='CRN' then orig end),
      (select jsonb_agg(jsonb_build_object('description',concat_ws(' - ',nullif(x->>'item_name',''),nullif(x->>'description','')),'hsn',x->>'hsn','quantity',x->'quantity','unit',x->>'uqc','rate',x->'rate','discount_pct',x->'discount_pct','gst_rate',case when notax then to_jsonb(0) else x->'gst_rate' end)) from jsonb_array_elements(v_items) x));
    v_erp := res->>'id'; v_no := res->>'invoice_no';
    -- erp_save_invoice splits tax from companies.state_code, which is empty for most companies: write the computed split.
    perform public.erp_update_json('cnc_invoices',v_erp,v,jsonb_build_object('basic_value',d.gross,'discount_amount',d.discount,'taxable_value',d.taxable,'cgst',case when d.reverse_charge then 0 else d.cgst end,'sgst',case when d.reverse_charge then 0 else d.sgst end,
      'igst',case when d.reverse_charge then 0 else d.igst end,'round_off',d.round_off,'amount',d.total));
    if d.erp_dc_no is not null and d.doc_kind='INV' then update public.cnc_deliveries set status='Billed' where company_id=v and delivery_no=d.erp_dc_no and coalesce(status,'') not in ('Cancelled','Billed'); end if;
  end if;
  if v_no !~ '^[A-Za-z1-9][A-Za-z0-9/-]{0,15}$' then raise exception 'Number % does not meet the GST numbering rule', v_no; end if;
  d.doc_no := v_no;
  s := case when public.gst_einvoice_applicable(d) then 'E-Invoice Pending' else 'Issued' end;
  update public.gst_documents set doc_no=v_no, erp_invoice_id=v_erp, status=s, validation=c, issued_by=public.gst_actor(), issued_at=now(), updated_at=now(),
    snapshot=jsonb_build_object('seller',to_jsonb(r)-'created_by'-'created_at'-'updated_at','document',(to_jsonb(d)-'snapshot'-'validation'),'items',v_items) where id=p_id;
  perform public.gst_audit(v,'issued',d.doc_kind,p_id::text,v_no,d.status,s);
  return jsonb_build_object('id',p_id,'doc_no',v_no,'status',s);
end $$;

create or replace function public.gst_cancel_document(p_id uuid, p_reason text) returns void language plpgsql security definer set search_path = '' as $$
declare v uuid := public.gst_require('gst-invoices','approve'); d public.gst_documents; inv public.cnc_invoices;
begin
  if coalesce(btrim(p_reason),'')='' then raise exception 'A reason is required'; end if;
  select * into d from public.gst_documents where id=p_id and company_id=v for update;
  if d.id is null or d.issued_at is null then raise exception 'Only an issued document can be cancelled'; end if;
  if d.status='Cancelled' then raise exception 'Already cancelled'; end if;
  if public.gst_period_filed(d.registration_id,d.doc_date) then raise exception 'GSTR-1 of this month is submitted or filed: raise a credit note instead'; end if;
  if exists (select 1 from public.gst_einvoice_records where document_id=p_id and status='Active' and environment<>'MOCK') then raise exception 'Cancel the IRN first'; end if;
  if exists (select 1 from public.gst_eway_bills where document_id=p_id and status='Active' and environment<>'MOCK') then raise exception 'Cancel the e-way bill first'; end if;
  if exists (select 1 from public.gst_api_logs where record_id=p_id and status in ('STARTED','UNKNOWN')) then raise exception 'An e-invoice request is still open for this document'; end if;
  if exists (select 1 from public.gst_documents where original_document_id=p_id and issued_at is not null and status<>'Cancelled') then raise exception 'Credit or debit notes exist against this invoice'; end if;
  select * into inv from public.cnc_invoices where id::text=d.erp_invoice_id and company_id=v;
  if inv.id is not null and not inv.cancelled then
    if public.erp_report_company() is distinct from v then raise exception 'Not available while viewing a demo company'; end if;
    perform public.erp_cancel_invoice(d.erp_invoice_id,p_reason);
    if d.doc_kind='INV' and inv.dc_no is not null then update public.cnc_deliveries set status='Delivered' where company_id=v and delivery_no=inv.dc_no and status='Billed'; end if;
  end if;
  update public.gst_documents set status='Cancelled', cancelled_at=now(), cancel_reason=p_reason, updated_at=now() where id=p_id;
  perform public.gst_audit(v,'cancelled',d.doc_kind,p_id::text,d.doc_no,d.status,'Cancelled',p_reason);
end $$;

-- ==================================================================== delivery challans
create or replace function public.gst_save_challan(p jsonb) returns uuid language plpgsql security definer set search_path = '' as $$
declare v_id uuid := nullif(p->>'id','')::uuid; v uuid := public.gst_require('gst-dc',case when nullif(p->>'id','') is null then 'create' else 'edit' end); r public.gst_registrations := public.gst_reg((p->>'registration_id')::uuid,v); d public.gst_challans; c jsonb; v_date date := (p->>'dc_date')::date; v_no text; v_pos text; v_items jsonb;
begin
  if v_date is null then raise exception 'Challan date is required'; end if;
  if coalesce(btrim(p->'consignee'->>'name'),'')='' then raise exception 'Recipient name is required'; end if;
  if coalesce(p->'consignee'->>'gstin','')<>'' and not public.gst_gstin_valid(p->'consignee'->>'gstin') then raise exception 'Recipient GSTIN is not valid'; end if;
  if jsonb_array_length(coalesce(p->'items','[]'))=0 then raise exception 'Add at least one item'; end if;
  if exists (select 1 from jsonb_array_elements(p->'items') x where coalesce(nullif(x->>'quantity','')::numeric,0)<=0 or coalesce(btrim(x->>'item_name'),'')='') then raise exception 'Every item needs a name and a quantity above zero'; end if;
  if p->>'movement_type'='SUPPLY' and nullif(p->>'erp_sales_order_id','') is null then raise exception 'A sales dispatch must be linked to an ERP sales order'; end if;
  if p->>'movement_type'='STOCK_TRANSFER' and coalesce(substr(p->'consignee'->>'gstin',3,10),'')<>substr(r.gstin,3,10) then raise exception 'A stock transfer goes to another registration of the same PAN'; end if;
  v_pos := coalesce(nullif(p->>'pos',''),nullif(p->'ship_to'->>'state_code',''),nullif(p->'consignee'->>'state_code',''));
  if v_pos is null then raise exception 'Recipient state is required'; end if;
  c := public.gst_compute(r.state_code,'B2B',v_pos,false,false,p->'items');
  select jsonb_agg(ci.x || jsonb_strip_nulls(jsonb_build_object('stock_item_kind',pi.x->'stock_item_kind','stock_item_id',pi.x->'stock_item_id')) order by ci.n) into v_items
    from jsonb_array_elements(c->'items') with ordinality ci(x,n) join jsonb_array_elements(p->'items') with ordinality pi(x,n) using (n);
  if v_id is null then
    v_no := public.gst_next_no(r,public.gst_fy(v_date),'DC',r.dc_prefix);
    insert into public.gst_challans(company_id,registration_id,dc_no,dc_date,fy,source,movement_type,created_by) values (v,r.id,v_no,v_date,public.gst_fy(v_date),case when nullif(p->>'erp_sales_order_id','') is null then 'MANUAL' else 'SALES_ORDER' end,p->>'movement_type',public.gst_actor()) returning id into v_id;
  else
    select * into d from public.gst_challans where id=v_id and company_id=v for update;
    if d.id is null then raise exception 'Challan not found' using errcode='P0002'; end if;
    if d.status<>'Draft' then raise exception 'Only a draft challan can be edited'; end if;
    if d.registration_id<>r.id or d.fy<>public.gst_fy(v_date) then raise exception 'The registration and financial year of a numbered challan cannot change'; end if;
    v_no := d.dc_no;
  end if;
  update public.gst_challans set dc_date=v_date, movement_type=p->>'movement_type', movement_reason=nullif(p->>'movement_reason',''), erp_sales_order_id=nullif(p->>'erp_sales_order_id',''), erp_sales_order_no=nullif(p->>'erp_sales_order_no',''), erp_customer_id=nullif(p->>'erp_customer_id',''), reference_no=nullif(p->>'reference_no',''),
    consignee=p->'consignee', ship_to=coalesce(p->'ship_to','{}'), transport=coalesce(p->'transport','{}'), pos=v_pos, items=v_items, total_qty=(select sum((x->>'quantity')::numeric) from jsonb_array_elements(v_items) x), taxable=(c->'totals'->>'taxable')::numeric,
    tax=(c->'totals'->>'total')::numeric-(c->'totals'->>'taxable')::numeric, total=(c->'totals'->>'total')::numeric, expected_return=nullif(p->>'expected_return','')::date, notes=nullif(p->>'notes',''), updated_at=now() where id=v_id;
  perform public.gst_audit(v,case when d.id is null then 'created' else 'edited' end,'DC',v_id::text,v_no,d.status,'Draft');
  return v_id;
end $$;

-- Links challans that already exist in cnc_deliveries (one challan = every row with that number). ERP rows are not changed.
create or replace function public.gst_import_challan(p_registration uuid, p_delivery_no text) returns uuid language plpgsql security definer set search_path = '' as $$
declare v uuid := public.gst_require('gst-dc','create'); r public.gst_registrations := public.gst_reg(p_registration,v); h public.cnc_deliveries; v_id uuid; v_date date; v_pos text; c jsonb; v_items jsonb; s text; g text;
begin
  select * into h from public.cnc_deliveries where company_id=v and delivery_no=p_delivery_no order by (coalesce(status,'')='Cancelled'),created_at limit 1;
  if h.id is null then raise exception 'Delivery challan not found' using errcode='P0002'; end if;
  v_date := h.delivery_date::date; if v_date is null then v_date := h.created_at::date; end if;
  g := case when public.gst_gstin_valid(upper(btrim(h.customer_gstin))) then upper(btrim(h.customer_gstin)) end;
  if g is null then select upper(btrim(gst)) into g from public.cnc_customers where id::text=h.customer_id::text and company_id=v and public.gst_gstin_valid(upper(btrim(gst))); end if;   -- the challan has none: use the customer record
  v_pos := coalesce(public.gst_state_code(h.place_of_supply),substr(g,1,2),r.state_code);
  select jsonb_agg(jsonb_build_object('item_name',part_name,'description',coalesce(process,''),'hsn',hsn,'uqc',unit,'quantity',coalesce(nullif(dispatch_qty,0),quantity),'rate',coalesce(unit_price,0),'gst_rate',18,'erp_delivery_id',id) order by created_at) into v_items from public.cnc_deliveries where company_id=v and delivery_no=p_delivery_no and (h.status='Cancelled' or coalesce(status,'')<>'Cancelled');
  -- the ERP challan stores no GST rate: use the linked sales order's rate only when it has exactly one, otherwise the company default
  select jsonb_agg(x || jsonb_build_object('gst_rate',coalesce((select case when count(distinct i->>'gst')=1 then min(nullif(i->>'gst','')::numeric) end from public.cnc_sales_orders so, jsonb_array_elements(case when jsonb_typeof(so.items)='array' then so.items else '[]' end) i where so.id::text=h.sales_order_id::text and so.company_id=v),(select default_gst_rate from public.companies where id=v)))) into v_items from jsonb_array_elements(v_items) x;
  c := public.gst_compute(r.state_code,'B2B',v_pos,false,false,v_items);
  select jsonb_agg(ci.x || jsonb_build_object('erp_delivery_id',pi.x->'erp_delivery_id') order by ci.n) into v_items from jsonb_array_elements(c->'items') with ordinality ci(x,n) join jsonb_array_elements(v_items) with ordinality pi(x,n) using (n);
  s := case when h.status='Cancelled' then 'Cancelled' when h.status in ('Delivered','Billed') then 'Delivered' else 'Dispatched' end;
  insert into public.gst_challans(company_id,registration_id,dc_no,dc_date,fy,status,source,movement_type,movement_reason,erp_sales_order_id,erp_sales_order_no,erp_customer_id,reference_no,consignee,ship_to,transport,pos,items,total_qty,taxable,tax,total,created_by)
  values (v,r.id,p_delivery_no,v_date,public.gst_fy(v_date),s,'ERP',case when h.category ~* 'return|service|rework' then 'JOB_WORK' else 'SUPPLY' end,h.category,h.sales_order_id,h.sales_order_no,h.customer_id,h.po_no,
    jsonb_build_object('name',h.customer_name,'gstin',g,'address',coalesce(nullif(h.billing_address,''),h.delivery_address),'state_code',coalesce(substr(g,1,2),v_pos),'pincode',substring(coalesce(nullif(h.billing_address,''),h.delivery_address) from '([1-9]\d{5})(?!.*\d{6})')),
    jsonb_build_object('address',h.delivery_address,'state_code',v_pos,'pincode',substring(h.delivery_address from '([1-9]\d{5})(?!.*\d{6})')),jsonb_build_object('mode','ROAD','transporter_name',h.transport,'vehicle_no',h.vehicle_no),v_pos,v_items,
    (select sum((x->>'quantity')::numeric) from jsonb_array_elements(v_items) x),(c->'totals'->>'taxable')::numeric,(c->'totals'->>'total')::numeric-(c->'totals'->>'taxable')::numeric,(c->'totals'->>'total')::numeric,public.gst_actor()) returning id into v_id;
  perform public.gst_audit(v,'linked from ERP','DC',v_id::text,p_delivery_no,null,s);
  return v_id;
end $$;

create or replace function public.gst_challan_action(p_id uuid, p_action text, p_args jsonb default '{}') returns text language plpgsql security definer set search_path = '' as $$
declare v uuid := public.gst_require('gst-dc',case when p_action in ('approve','cancel') then 'approve' else 'edit' end); d public.gst_challans; s text; x jsonb; n int := 0; v_items jsonb := '[]'; e jsonb; rec numeric; allrec boolean := true; cust public.cnc_customers;
begin
  select * into d from public.gst_challans where id=p_id and company_id=v for update;
  if d.id is null then raise exception 'Challan not found' using errcode='P0002'; end if;
  if p_action='approve' then
    if d.status<>'Draft' then raise exception 'Only a draft can be approved'; end if; s := 'Approved';
    update public.gst_challans set status=s, approved_by=public.gst_actor(), approved_at=now(), updated_at=now(), snapshot=jsonb_build_object('seller',(select to_jsonb(r)-'created_by' from public.gst_registrations r where r.id=d.registration_id),'challan',to_jsonb(d)-'snapshot') where id=p_id;
  elsif p_action='dispatch' then
    if d.status<>'Approved' then raise exception 'Only an approved challan can be dispatched (now: %)', d.status; end if; s := 'Dispatched'; v_items := d.items;
    if d.erp_sales_order_id is not null then       -- the ERP triggers check and reduce stock once, here and nowhere else
      if not public.erp_has_perm('delivery','create') then raise exception 'ERP delivery create permission is required to dispatch against a sales order' using errcode='42501'; end if;
      if public.erp_report_company() is distinct from v then raise exception 'Not available while viewing a demo company'; end if;
      if d.erp_customer_id is null then raise exception 'The sales order has no customer record in the ERP'; end if;
      if exists (select 1 from public.cnc_deliveries where company_id=v and delivery_no=d.dc_no) then raise exception 'Challan % is already in the ERP', d.dc_no; end if;
      v_items := '[]';
      for x in select * from jsonb_array_elements(d.items) loop
        if (x->>'quantity')::numeric<>trunc((x->>'quantity')::numeric) then raise exception 'The ERP accepts whole quantities only (%)', x->>'item_name'; end if;
        n := n+1;
        e := public.erp_insert_json('cnc_deliveries',jsonb_build_object('id',gen_random_uuid()::text,'company_id',v,'delivery_no',d.dc_no,'sales_order_id',d.erp_sales_order_id,'sales_order_no',d.erp_sales_order_no,'customer_id',d.erp_customer_id,'customer_name',d.consignee->>'name','part_name',x->>'item_name','quantity',(x->>'quantity')::numeric::int,'dispatch_qty',(x->>'quantity')::numeric::int,
          'delivery_date',d.dc_date,'delivery_address',coalesce(nullif(d.ship_to->>'address',''),d.consignee->>'address'),'billing_address',d.consignee->>'address','customer_gstin',d.consignee->>'gstin','transport',d.transport->>'transporter_name','vehicle_no',d.transport->>'vehicle_no','po_no',d.reference_no,'place_of_supply',d.pos,'category',coalesce(d.movement_reason,''),'process',x->>'description',
          'hsn',x->>'hsn','unit',x->>'uqc','unit_price',x->'rate','total_amount',x->'taxable','remarks',d.notes,'status','Pending','stock_item_kind',x->>'stock_item_kind','stock_item_id',x->>'stock_item_id'));
        v_items := v_items || (x || jsonb_build_object('erp_delivery_id',e->>'id'));
      end loop;
    end if;
    update public.gst_challans set status=s, items=v_items, dispatched_by=public.gst_actor(), dispatched_at=now(), updated_at=now() where id=p_id;
  elsif p_action='receive' then                    -- p_args.received = [qty per line]
    if d.status not in ('Dispatched','Partially Received') then raise exception 'Only a dispatched challan can be received'; end if;
    for x in select * from jsonb_array_elements(d.items) loop
      rec := coalesce(nullif(p_args->'received'->>n,'')::numeric,(x->>'quantity')::numeric);
      if rec<0 or rec>(x->>'quantity')::numeric then raise exception 'Received quantity of % must be between 0 and %', x->>'item_name', x->>'quantity'; end if;
      if rec<(x->>'quantity')::numeric then allrec := false; end if;
      v_items := v_items || (x || jsonb_build_object('received_qty',rec)); n := n+1;
    end loop;
    s := case when allrec then 'Delivered' else 'Partially Received' end;
    update public.gst_challans set status=s, items=v_items, delivered_at=case when allrec then now() end, updated_at=now() where id=p_id;
    if allrec and d.source<>'ERP' and d.erp_sales_order_id is not null then update public.cnc_deliveries set status='Delivered' where company_id=v and delivery_no=d.dc_no and status='Pending'; end if;
  elsif p_action='cancel' then
    if coalesce(btrim(p_args->>'reason'),'')='' then raise exception 'A reason is required'; end if;
    if d.status in ('Cancelled','Delivered') then raise exception 'A % challan cannot be cancelled', lower(d.status); end if;
    if d.source='ERP' then raise exception 'This challan was made in the ERP: cancel it there'; end if;
    if exists (select 1 from public.gst_eway_bills where challan_id=p_id and status='Active' and environment<>'MOCK') then raise exception 'Cancel the e-way bill first'; end if;
    if exists (select 1 from public.cnc_invoices where company_id=v and not cancelled and dc_no=d.dc_no) then raise exception 'This challan is invoiced'; end if;
    s := 'Cancelled';
    if d.status in ('Dispatched','Partially Received') and d.erp_sales_order_id is not null then update public.cnc_deliveries set status='Cancelled' where company_id=v and delivery_no=d.dc_no; end if;  -- the ERP trigger returns the stock
    update public.gst_challans set status=s, cancelled_at=now(), cancel_reason=p_args->>'reason', updated_at=now() where id=p_id;
  else raise exception 'Unknown action %', p_action; end if;
  perform public.gst_audit(v,p_action,'DC',p_id::text,d.dc_no,d.status,s,p_args->>'reason');
  return s;
end $$;

-- ==================================================================== e-way bills
create or replace function public.gst_eway_check(p_document uuid, p_challan uuid, p_transport jsonb) returns jsonb language plpgsql stable security definer set search_path = '' as $$
declare v uuid := public.gst_require('gst-eway','view'); d public.gst_documents; c public.gst_challans; r public.gst_registrations; e text[] := '{}'; w text[] := '{}'; val numeric; dt date; no text; pos text; mov text := 'SUPPLY'; lim numeric; req boolean; why text; party jsonb; items jsonb; m text := coalesce(p_transport->>'mode','ROAD'); inter boolean; mx int; goods boolean;
begin
  if p_document is not null then
    select * into d from public.gst_documents where id=p_document and company_id=v; if d.id is null then raise exception 'Document not found'; end if;
    select * into r from public.gst_registrations where id=d.registration_id;
    if d.issued_at is null or d.status='Cancelled' then e := e || 'The invoice is not issued'::text; end if;
    val := d.total; dt := d.doc_date; no := d.doc_no; party := d.buyer; pos := coalesce(nullif(d.ship_to->>'state_code',''),nullif(d.buyer->>'state_code',''),d.pos);
    select jsonb_agg(to_jsonb(i)) into items from public.gst_document_items i where document_id=d.id;
    select val-coalesce(sum(i.total),0) into val from public.gst_document_items i where i.document_id=d.id and i.supply_class<>'TAXABLE';   -- exempt goods are left out of the consignment value
  else
    select * into c from public.gst_challans where id=p_challan and company_id=v; if c.id is null then raise exception 'Challan not found'; end if;
    select * into r from public.gst_registrations where id=c.registration_id;
    if c.status not in ('Approved','Dispatched') then e := e || ('The challan is '||lower(c.status))::text; end if;
    val := c.total; dt := c.dc_date; no := c.dc_no; party := c.consignee; pos := c.pos; mov := c.movement_type; items := c.items;
  end if;
  inter := pos<>r.state_code;
  goods := exists (select 1 from jsonb_array_elements(items) x where coalesce(x->>'hsn','') not like '99%');
  lim := coalesce(case when not inter then public.gst_rule('ewb_threshold_intra',dt,r.state_code)::text::numeric end, public.gst_rule('ewb_threshold',dt)::text::numeric, 50000);
  if mov='JOB_WORK' and inter and public.gst_rule('ewb_jobwork_interstate_always',dt)='true' then req := true; why := 'Inter-state job work needs an e-way bill at any value';
  elsif val>lim then req := true; why := format('Consignment value %s is above the limit of %s',val,lim);
  else req := false; why := format('Consignment value %s is within the limit of %s',val,lim); end if;
  if not goods then w := w || 'Every line has a service code (99..): an e-way bill needs the HSN of the goods moved'::text; end if;
  if not public.gst_gstin_valid(r.gstin) then e := e || 'Your GSTIN is not valid'::text; end if;
  if r.pincode is null then e := e || 'Your PIN code is missing (Company & GST Settings)'::text; end if;
  if coalesce(party->>'gstin','')<>'' and not public.gst_gstin_valid(party->>'gstin') then e := e || 'Recipient GSTIN is not valid'::text; end if;
  if coalesce(p_transport->>'to_pincode','') !~ '^[1-9]\d{5}$' then e := e || 'Delivery PIN code is required'::text; end if;
  if no !~ '^[A-Za-z1-9][A-Za-z0-9/-]{0,15}$' then e := e || ('Document number '||no||' is not accepted by the e-way bill system')::text; end if;
  if exists (select 1 from jsonb_array_elements(items) x where coalesce(x->>'hsn','') !~ '^\d{4}(\d{2}){0,2}$') then e := e || 'Every item needs a valid HSN'::text; end if;
  if val<=0 then w := w || 'The consignment value is zero'::text; end if;
  mx := coalesce(public.gst_rule('ewb_doc_max_days',public.erp_today(v))::text::int,180);
  if public.erp_today(v)-dt>mx then e := e || format('The document is older than %s days',mx); end if;
  if coalesce(nullif(p_transport->>'distance','')::int,0) not between 1 and 4000 then e := e || 'Distance must be between 1 and 4000 km'::text; end if;
  if m='ROAD' then
    if coalesce(p_transport->>'vehicle_no','')='' and coalesce(p_transport->>'transporter_id','')='' then e := e || 'Enter the vehicle number or the transporter ID'::text; end if;
    if coalesce(p_transport->>'vehicle_no','')<>'' and regexp_replace(upper(p_transport->>'vehicle_no'),'[^A-Z0-9]','','g') !~ '^([A-Z]{2}\d{1,2}[A-Z]{0,3}\d{1,4}|\d{2}BH\d{4}[A-Z]{1,2}|TR[A-Z0-9]{5,13})$' then e := e || 'Vehicle number is not valid'::text; end if;
  elsif coalesce(p_transport->>'doc_no','')='' then e := e || ('Transport document number is required for '||lower(m))::text; end if;
  if coalesce(p_transport->>'transporter_id','')<>'' and p_transport->>'transporter_id' !~ '^[0-9A-Z]{15}$' then e := e || 'Transporter ID must be 15 characters'::text; end if;
  return jsonb_build_object('required',req,'reason',why,'errors',to_jsonb(e),'warnings',to_jsonb(w),'value',val,'inter_state',inter);
end $$;

create or replace function public.gst_eway_payload(p_document uuid, p_challan uuid, t jsonb) returns jsonb language plpgsql stable security definer set search_path = '' as $$
declare d public.gst_documents; c public.gst_challans; r public.gst_registrations; items jsonb; b jsonb; s jsonb; pos text;
begin
  if p_document is not null then select * into d from public.gst_documents where id=p_document; b := d.buyer; s := d.ship_to; pos := d.pos; select jsonb_agg(to_jsonb(i) order by line_no) into items from public.gst_document_items i where document_id=d.id;
  else select * into c from public.gst_challans where id=p_challan; b := c.consignee; s := c.ship_to; pos := c.pos; items := c.items; end if;
  select * into r from public.gst_registrations where id=coalesce(d.registration_id,c.registration_id);
  return jsonb_strip_nulls(jsonb_build_object('supplyType','O','subSupplyType',case when d.id is not null then case when d.supply_type like 'EXP%' then '3' else '1' end else case c.movement_type when 'SUPPLY' then '1' when 'JOB_WORK' then '4' when 'OUTSIDE_PROCESSING' then '4' when 'STOCK_TRANSFER' then '5' when 'SALES_RETURN' then '7' else '8' end end,
    'subSupplyDesc',case when c.movement_type in ('REPAIR','OTHER') then left(coalesce(c.movement_reason,c.movement_type),20) end,'docType',case when d.id is not null then 'INV' else 'CHL' end,'docNo',coalesce(d.doc_no,c.dc_no),'docDate',to_char(coalesce(d.doc_date,c.dc_date),'DD/MM/YYYY'),
    'fromGstin',r.gstin,'fromTrdName',coalesce(r.trade_name,r.legal_name),'fromAddr1',left(r.address,120),'fromPlace',r.city,'fromPincode',r.pincode::int,'fromStateCode',r.state_code::int,'actFromStateCode',r.state_code::int,
    'toGstin',coalesce(nullif(b->>'gstin',''),'URP'),'toTrdName',b->>'name','toAddr1',left(coalesce(nullif(s->>'address',''),b->>'address'),120),'toPlace',coalesce(nullif(s->>'city',''),b->>'city'),'toPincode',(t->>'to_pincode')::int,'toStateCode',pos::int,'actToStateCode',coalesce(nullif(s->>'state_code',''),nullif(b->>'state_code',''),pos)::int,
    'transactionType',1,'totalValue',coalesce(d.taxable,c.taxable),'cgstValue',(select sum((x->>'cgst')::numeric) from jsonb_array_elements(items) x),'sgstValue',(select sum((x->>'sgst')::numeric) from jsonb_array_elements(items) x),'igstValue',(select sum((x->>'igst')::numeric) from jsonb_array_elements(items) x),'cessValue',(select sum((x->>'cess')::numeric) from jsonb_array_elements(items) x),'totInvValue',coalesce(d.total,c.total),
    'transMode',case coalesce(t->>'mode','ROAD') when 'ROAD' then '1' when 'RAIL' then '2' when 'AIR' then '3' else '4' end,'transDistance',t->>'distance','transporterId',nullif(t->>'transporter_id',''),'transporterName',nullif(t->>'transporter_name',''),'transDocNo',nullif(t->>'doc_no',''),'transDocDate',to_char(nullif(t->>'doc_date','')::date,'DD/MM/YYYY'),
    'vehicleNo',nullif(regexp_replace(upper(coalesce(t->>'vehicle_no','')),'[^A-Z0-9]','','g'),''),'vehicleType',coalesce(nullif(t->>'vehicle_type',''),'R'),
    'itemList',(select jsonb_agg(jsonb_build_object('productName',left(x->>'item_name',100),'productDesc',left(coalesce(nullif(x->>'description',''),x->>'item_name'),100),'hsnCode',(x->>'hsn')::int,'quantity',(x->>'quantity')::numeric,'qtyUnit',x->>'uqc','taxableAmount',(x->>'taxable')::numeric,
      'cgstRate',case when (x->>'cgst')::numeric>0 then (x->>'gst_rate')::numeric/2 else 0 end,'sgstRate',case when (x->>'sgst')::numeric>0 then (x->>'gst_rate')::numeric/2 else 0 end,'igstRate',case when (x->>'igst')::numeric>0 then (x->>'gst_rate')::numeric else 0 end,'cessRate',(x->>'cess_rate')::numeric)) from jsonb_array_elements(items) x)));
end $$;

create or replace function public.gst_prepare_eway(p_document uuid, p_challan uuid, p_transport jsonb) returns uuid language plpgsql security definer set search_path = '' as $$
declare v uuid := public.gst_require('gst-eway','create'); c jsonb := public.gst_eway_check(p_document,p_challan,p_transport); w public.gst_eway_bills; v_id uuid; pl jsonb; reg uuid;
begin
  if (p_document is null) = (p_challan is null) then raise exception 'Choose one invoice or one challan'; end if;
  if jsonb_array_length(c->'errors')>0 then raise exception '%', c->'errors'->>0; end if;
  pl := public.gst_eway_payload(p_document,p_challan,p_transport);
  select * into w from public.gst_eway_bills where company_id=v and (document_id=p_document or challan_id=p_challan) and status<>'Cancelled' for update;
  if w.status='Active' then raise exception 'E-way bill % is already active for this document', w.ewb_no; end if;
  if exists (select 1 from public.gst_api_logs where record_id=w.id and status in ('STARTED','UNKNOWN')) then raise exception 'A request to the e-way bill system is still open: check its status first'; end if;
  reg := coalesce((select registration_id from public.gst_documents where id=p_document),(select registration_id from public.gst_challans where id=p_challan));
  if w.id is null then
    insert into public.gst_eway_bills(company_id,registration_id,document_id,challan_id,doc_no,doc_date,party_name,value,distance_km,transport,payload,validation,created_by)
    values (v,reg,p_document,p_challan,pl->>'docNo',to_date(pl->>'docDate','DD/MM/YYYY'),pl->>'toTrdName',(c->>'value')::numeric,(p_transport->>'distance')::int,p_transport,pl,c,public.gst_actor()) returning id into v_id;
  else v_id := w.id; update public.gst_eway_bills set status='Pending', last_error=null, distance_km=(p_transport->>'distance')::int, value=(c->>'value')::numeric, transport=p_transport, payload=pl, validation=c, updated_at=now() where id=v_id; end if;
  perform public.gst_audit(v,'prepared','EWB',v_id::text,pl->>'docNo',w.status,'Pending');
  return v_id;
end $$;

-- What a person did on the government portal, written down here. Always marked MANUAL.
create or replace function public.gst_eway_manual(p_id uuid, p_action text, a jsonb) returns void language plpgsql security definer set search_path = '' as $$
declare v uuid := public.gst_require('gst-eway',case when p_action='record' then 'create' else 'edit' end); w public.gst_eway_bills; upd jsonb;
begin
  select * into w from public.gst_eway_bills where id=p_id and company_id=v for update;
  if w.id is null then raise exception 'E-way bill not found' using errcode='P0002'; end if;
  if p_action='record' then
    if w.status not in ('Pending','Failed') then raise exception 'Already %', w.status; end if;
    if exists (select 1 from public.gst_api_logs where record_id=p_id and status in ('STARTED','UNKNOWN')) then raise exception 'A request to the e-way bill system is still open: check its status first'; end if;
    if coalesce(a->>'ewb_no','') !~ '^\d{12}$' then raise exception 'The e-way bill number has 12 digits'; end if;
    if nullif(a->>'ewb_date','') is null then raise exception 'The generation date is required'; end if;
    if (a->>'ewb_date')::timestamptz>now()+interval '5 minutes' then raise exception 'The generation date is in the future'; end if;
    if nullif(a->>'valid_upto','')::timestamptz<=(a->>'ewb_date')::timestamptz then raise exception 'Validity must be after generation'; end if;
    update public.gst_eway_bills set status='Active', environment='MANUAL', ewb_no=a->>'ewb_no', ewb_date=(a->>'ewb_date')::timestamptz, valid_upto=nullif(a->>'valid_upto','')::timestamptz, last_error=null, updated_at=now() where id=p_id;
  else
    if w.status<>'Active' or w.environment<>'MANUAL' then raise exception 'Only an active, manually recorded e-way bill can be updated here'; end if;
    if coalesce(btrim(a->>'reason'),'')='' then raise exception 'A reason is required'; end if;
    if p_action='vehicle' then
      if coalesce(a->>'vehicle_no','')='' then raise exception 'Vehicle number is required'; end if;
      upd := jsonb_build_object('vehicle_no',upper(a->>'vehicle_no'));
      update public.gst_eway_bills set transport=transport||upd, valid_upto=coalesce(nullif(a->>'valid_upto','')::timestamptz,valid_upto) where id=p_id;
    elsif p_action='extend' then
      if (a->>'valid_upto')::timestamptz is null or (a->>'valid_upto')::timestamptz<=coalesce(w.valid_upto,w.ewb_date) then raise exception 'The new validity must be later'; end if;
      if (a->>'valid_upto')::timestamptz>w.ewb_date+make_interval(days=>coalesce(public.gst_rule('ewb_max_extension_days',current_date)::text::int,360)) then raise exception 'Beyond the maximum extension period'; end if;
      update public.gst_eway_bills set valid_upto=(a->>'valid_upto')::timestamptz where id=p_id;
    elsif p_action='cancel' then
      if now()>w.ewb_date+make_interval(hours=>coalesce(public.gst_rule('ewb_cancel_hours',current_date)::text::int,24)) then raise exception 'The cancellation window has passed'; end if;
      update public.gst_eway_bills set status='Cancelled', cancel_reason=a->>'reason', cancelled_at=now() where id=p_id;
    else raise exception 'Unknown action %', p_action; end if;
    update public.gst_eway_bills set history=history||jsonb_build_object('at',now(),'by',public.gst_actor(),'action',p_action,'details',a), updated_at=now() where id=p_id;
  end if;
  perform public.gst_audit(v,p_action||' (manual)','EWB',p_id::text,coalesce(a->>'ewb_no',w.ewb_no),w.status,(select status from public.gst_eway_bills where id=p_id),a->>'reason',a);
end $$;

-- ==================================================================== e-invoice payload (INV-01 v1.1), used for the API and for the offline JSON
create or replace function public.gst_einvoice_payload(p_id uuid) returns jsonb language plpgsql stable security definer set search_path = '' as $$
declare v uuid := public.gst_require('gst-invoices','view'); d public.gst_documents; r jsonb; ex boolean; b jsonb; e text[] := '{}';
begin
  select * into d from public.gst_documents where id=p_id and company_id=v;
  if d.issued_at is null or d.status='Cancelled' then raise exception 'Issue the document first'; end if;
  if d.supply_type='B2C' then raise exception 'B2C documents are not registered on the IRP'; end if;
  if d.reverse_charge then raise exception 'E-invoices for reverse-charge supplies must be made on the IRP portal'; end if;
  r := d.snapshot->'seller'; b := d.buyer; ex := d.supply_type like 'EXP%';
  if coalesce(r->>'city','')='' or r->>'pincode' is null then e := e||'your city and PIN code'::text; end if;
  if coalesce(b->>'city','')='' then e := e||'customer city'::text; end if;
  if not ex and coalesce(b->>'pincode','') !~ '^[1-9]\d{5}$' then e := e||'customer PIN code'::text; end if;
  if array_length(e,1)>0 then raise exception 'Missing for the e-invoice: %', array_to_string(e,', '); end if;
  return jsonb_strip_nulls(jsonb_build_object('Version','1.1','TranDtls',jsonb_build_object('TaxSch','GST','SupTyp',d.supply_type,'RegRev','N'),
    'DocDtls',jsonb_build_object('Typ',d.doc_kind,'No',d.doc_no,'Dt',to_char(d.doc_date,'DD/MM/YYYY')),
    'SellerDtls',jsonb_build_object('Gstin',r->>'gstin','LglNm',r->>'legal_name','TrdNm',r->>'trade_name','Addr1',left(r->>'address',100),'Loc',r->>'city','Pin',(r->>'pincode')::int,'Stcd',r->>'state_code'),
    'BuyerDtls',jsonb_build_object('Gstin',case when ex then 'URP' else b->>'gstin' end,'LglNm',b->>'name','Pos',d.pos,'Addr1',left(b->>'address',100),'Loc',b->>'city','Pin',case when ex then 999999 else (b->>'pincode')::int end,'Stcd',case when ex then '96' else substr(b->>'gstin',1,2) end),
    'ItemList',(select jsonb_agg(jsonb_build_object('SlNo',i.line_no::text,'PrdDesc',left(coalesce(nullif(i.item_name,''),i.description),300),'IsServc',case when i.is_service then 'Y' else 'N' end,'HsnCd',i.hsn,'Qty',i.quantity,'Unit',i.uqc,'UnitPrice',round(i.rate,3),'TotAmt',round(i.quantity*i.rate,2),'Discount',round(i.quantity*i.rate,2)-i.taxable,'AssAmt',i.taxable,
       'GstRt',i.gst_rate,'IgstAmt',i.igst,'CgstAmt',i.cgst,'SgstAmt',i.sgst,'CesRt',i.cess_rate,'CesAmt',i.cess,'TotItemVal',i.total) order by i.line_no) from public.gst_document_items i where i.document_id=d.id),
    'ValDtls',jsonb_build_object('AssVal',d.taxable,'CgstVal',d.cgst,'SgstVal',d.sgst,'IgstVal',d.igst,'CesVal',d.cess,'RndOffAmt',d.round_off,'TotInvVal',d.total),
    'RefDtls',case when d.original_doc_no is not null then jsonb_build_object('PrecDocDtls',jsonb_build_array(jsonb_build_object('InvNo',d.original_doc_no,'InvDt',to_char(d.original_doc_date,'DD/MM/YYYY')))) end,
    'ExpDtls',case when ex then jsonb_build_object('ShipBNo',nullif(d.export_info->>'shipping_bill_no',''),'ShipBDt',to_char(nullif(d.export_info->>'shipping_bill_date','')::date,'DD/MM/YYYY'),'Port',nullif(d.export_info->>'port_code',''),'ForCur',nullif(d.export_info->>'currency',''),'CntCode',nullif(d.export_info->>'country','')) end));
end $$;

-- ==================================================================== provider gateway: begin (as the user) -> provider call -> finish (service role only)
create or replace function public.gst_api_begin(p_op text, p_record uuid, p_args jsonb default '{}') returns jsonb language plpgsql security definer set search_path = '' as $$
declare v uuid; d public.gst_documents; w public.gst_eway_bills; rp public.gst_return_periods; pl jsonb; r public.gst_registrations; l public.gst_api_logs; k text; prev public.gst_api_logs; ei public.gst_einvoice_records;
begin
  if p_op like 'einvoice.%' then
    v := public.gst_require('gst-invoices','approve'); select * into d from public.gst_documents where id=p_record and company_id=v for update;
    if d.id is null then raise exception 'Document not found'; end if; select * into r from public.gst_registrations where id=d.registration_id;
    select * into ei from public.gst_einvoice_records where document_id=p_record and status='Active' and environment<>'MOCK';
    if p_op='einvoice.generate' then
      if d.status not in ('E-Invoice Pending','Issued') then raise exception 'The document is %', d.status; end if;
      if ei.id is not null then raise exception 'The document already has an IRN'; end if;
      if exists (select 1 from public.gst_einvoice_records where document_id=p_record and environment<>'MOCK') then raise exception 'The IRN of this number was cancelled; the number cannot be registered again'; end if;
      pl := public.gst_einvoice_payload(p_record);
    elsif p_op='einvoice.cancel' then
      if ei.id is null then raise exception 'There is no active IRN'; end if;
      if coalesce(btrim(p_args->>'reason'),'')='' then raise exception 'A reason is required'; end if;
      if now()>ei.ack_date+make_interval(hours=>public.gst_rule('einvoice_cancel_hours',current_date)::text::int) then raise exception 'The IRN cancellation window has passed: raise a credit note'; end if;
      if exists (select 1 from public.gst_eway_bills where document_id=p_record and status='Active' and environment<>'MOCK') then raise exception 'Cancel the e-way bill first'; end if;
      pl := jsonb_build_object('Irn',ei.irn,'CnlRsn',coalesce(p_args->>'code','2'),'CnlRem',p_args->>'reason');
    elsif p_op='einvoice.lookup' then pl := jsonb_build_object('doctype',d.doc_kind,'docnum',d.doc_no,'docdate',to_char(d.doc_date,'DD/MM/YYYY'));
    else raise exception 'Unknown operation'; end if;
  elsif p_op like 'eway.%' then
    v := public.gst_require('gst-eway',case when p_op='eway.generate' then 'create' else 'edit' end); select * into w from public.gst_eway_bills where id=p_record and company_id=v for update;
    if w.id is null then raise exception 'E-way bill not found'; end if; select * into r from public.gst_registrations where id=w.registration_id;
    if p_op='eway.generate' then
      if w.status not in ('Pending','Failed') then raise exception 'The e-way bill is %', w.status; end if; pl := w.payload;
    elsif p_op='eway.lookup' then pl := jsonb_build_object('docType',w.payload->>'docType','docNo',w.doc_no);
    else
      if w.status<>'Active' or w.environment not in ('SANDBOX','PRODUCTION') then raise exception 'Only an e-way bill made through the provider can be changed there'; end if;
      if coalesce(btrim(p_args->>'reason'),'')='' then raise exception 'A reason is required'; end if;
      if p_op='eway.cancel' and now()>w.ewb_date+make_interval(hours=>public.gst_rule('ewb_cancel_hours',current_date)::text::int) then raise exception 'The cancellation window has passed'; end if;
      if p_op='eway.extend' and abs(extract(epoch from now()-w.valid_upto))>3600*public.gst_rule('ewb_extend_window_hours',current_date)::text::int then raise exception 'Validity can only be extended close to its expiry'; end if;
      if p_op not in ('eway.cancel','eway.extend','eway.vehicle') then raise exception 'Unknown operation'; end if;
      pl := p_args||jsonb_build_object('ewbNo',w.ewb_no);
    end if;
  elsif p_op in ('return.submit','return.status') then
    v := public.gst_require('gst-returns','approve'); select * into rp from public.gst_return_periods where id=p_record and company_id=v for update;
    if rp.id is null then raise exception 'Return not found'; end if; select * into r from public.gst_registrations where id=rp.registration_id;
    if p_op='return.submit' and rp.status not in ('Approved','Submission Failed') then raise exception 'The return must be approved first'; end if;
    if p_op='return.submit' and rp.approved_at is null then raise exception 'The return must be approved first'; end if;
    pl := jsonb_build_object('return_type',rp.return_type,'period',to_char(rp.period_to,'MMYYYY'),'data',rp.data);
  else raise exception 'Unknown operation %', p_op; end if;
  k := p_op||':'||p_record::text;
  if p_op not in ('einvoice.generate','eway.generate','return.submit','einvoice.cancel','eway.cancel') then k := k||':'||gen_random_uuid()::text; end if;
  select * into prev from public.gst_api_logs where idempotency_key=k and status in ('STARTED','UNKNOWN','SUCCESS');
  if prev.status='SUCCESS' and prev.environment='MOCK' then update public.gst_api_logs set status='RELEASED' where id=prev.id;
  elsif prev.id is not null then raise exception 'DUPLICATE_REQUEST: this was already sent (%). Check its status before sending again.', lower(prev.status); end if;
  insert into public.gst_api_logs(company_id,operation,record_id,idempotency_key,request,created_by) values (v,p_op,p_record,k,pl,public.gst_actor()) returning * into l;
  return jsonb_build_object('log_id',l.id,'correlation_id',l.correlation_id,'gstin',r.gstin,'payload',pl);
end $$;

create or replace function public.gst_api_finish(p_log uuid, p_status text, p_env text, p_provider text, p_result jsonb, p_response jsonb, p_code text default null, p_error text default null) returns void language plpgsql security definer set search_path = '' as $$
declare l public.gst_api_logs; d public.gst_documents; w public.gst_eway_bills; gen uuid; s text;
begin
  select * into l from public.gst_api_logs where id=p_log for update;
  if l.id is null or l.status not in ('STARTED','UNKNOWN') then raise exception 'Request is not open'; end if;
  if p_status not in ('SUCCESS','FAILED','UNKNOWN') then raise exception 'Bad status'; end if;
  update public.gst_api_logs set status=p_status, environment=p_env, provider=p_provider, response=p_response, error_code=p_code, error_message=p_error, finished_at=now() where id=p_log;
  -- a lookup settles an unanswered "generate": found -> treated as its success; not found -> it may be sent again
  if l.operation in ('einvoice.lookup','eway.lookup') and p_status='SUCCESS' then
    select id into gen from public.gst_api_logs where record_id=l.record_id and operation=replace(l.operation,'lookup','generate') and status in ('STARTED','UNKNOWN') and started_at<now()-interval '1 minute';
    if gen is null then return; end if;
    if not coalesce((p_result->>'found')::boolean,false) then update public.gst_api_logs set status='RELEASED', finished_at=now() where id=gen; return; end if;
    update public.gst_api_logs set status='SUCCESS', environment=p_env, finished_at=now() where id=gen; l.operation := replace(l.operation,'lookup','generate');
  end if;
  if l.operation like 'einvoice.%' then
    select * into d from public.gst_documents where id=l.record_id for update; s := d.status;
    if l.operation='einvoice.generate' and p_status='SUCCESS' then
      if p_env='MOCK' then update public.gst_einvoice_records set status='Cancelled', cancel_reason='replaced by a new mock' where document_id=d.id and environment='MOCK' and status='Active'; end if;
      insert into public.gst_einvoice_records(company_id,document_id,environment,status,irn,ack_no,ack_date,signed_qr,signed_invoice,response,created_by)
        values (d.company_id,d.id,p_env,'Active',p_result->>'irn',p_result->>'ack_no',(p_result->>'ack_date')::timestamptz,p_result->>'signed_qr',p_result->>'signed_invoice',p_response,l.created_by);
      if p_env='PRODUCTION' then s := 'IRN Generated'; end if;                 -- only a production reply registers the document
    elsif l.operation='einvoice.cancel' and p_status='SUCCESS' then
      update public.gst_einvoice_records set status='Cancelled', cancelled_at=now(), cancel_reason=l.request->>'CnlRem' where document_id=d.id and status='Active' and environment=p_env;
      if p_env='PRODUCTION' then s := 'Issued'; end if;
    elsif l.operation='einvoice.generate' and p_status='FAILED' and d.status='E-Invoice Pending' then s := 'Error'; end if;
    if s='Error' then s := 'E-Invoice Pending'; end if;                          -- stays pending; the failure is kept in the log and the audit history
    update public.gst_documents set status=s, updated_at=now() where id=d.id;
    perform public.gst_audit(d.company_id,l.operation||' '||lower(p_status)||' ['||p_env||']',d.doc_kind,d.id::text,d.doc_no,d.status,s,p_error);
  elsif l.operation like 'eway.%' then
    select * into w from public.gst_eway_bills where id=l.record_id for update;
    if p_status='SUCCESS' then
      if l.operation='eway.generate' then update public.gst_eway_bills set status=case when p_env='PRODUCTION' or p_env='SANDBOX' then 'Active' else 'Pending' end, environment=p_env, ewb_no=p_result->>'ewb_no', ewb_date=(p_result->>'ewb_date')::timestamptz, valid_upto=(p_result->>'valid_upto')::timestamptz, last_error=null, updated_at=now() where id=w.id;
      elsif l.operation='eway.cancel' then update public.gst_eway_bills set status='Cancelled', cancel_reason=l.request->>'reason', cancelled_at=now(), updated_at=now() where id=w.id;
      elsif l.operation='eway.vehicle' then update public.gst_eway_bills set transport=transport||jsonb_build_object('vehicle_no',l.request->>'vehicle_no'), valid_upto=coalesce((p_result->>'valid_upto')::timestamptz,valid_upto), history=history||jsonb_build_object('at',now(),'by',l.created_by,'action','vehicle','details',l.request), updated_at=now() where id=w.id;
      elsif l.operation='eway.extend' then update public.gst_eway_bills set valid_upto=(p_result->>'valid_upto')::timestamptz, history=history||jsonb_build_object('at',now(),'by',l.created_by,'action','extend','details',l.request), updated_at=now() where id=w.id; end if;
    elsif p_status='FAILED' then update public.gst_eway_bills set status=case when l.operation='eway.generate' then 'Failed' else status end, last_error=p_error, updated_at=now() where id=w.id;
    else update public.gst_eway_bills set last_error='No answer from the provider: check the status before sending again', updated_at=now() where id=w.id; end if;
    perform public.gst_audit(w.company_id,l.operation||' '||lower(p_status)||' ['||p_env||']','EWB',w.id::text,coalesce(p_result->>'ewb_no',w.doc_no),w.status,(select status from public.gst_eway_bills where id=w.id),p_error);
  elsif l.operation like 'return.%' then
    select status into s from public.gst_return_periods where id=l.record_id;
    if p_env='PRODUCTION' then
      update public.gst_return_periods set status=case when p_status='SUCCESS' and p_result->>'state'='FILED' and coalesce(p_result->>'arn','')<>'' then 'Filed' when p_status='SUCCESS' and l.operation='return.submit' then 'Submitted' when p_status='UNKNOWN' then 'Pending Response' when p_status='FAILED' and l.operation='return.submit' then 'Submission Failed' else status end,
        arn=coalesce(p_result->>'arn',arn), filed_at=case when p_result->>'state'='FILED' then coalesce((p_result->>'filed_at')::timestamptz,now()) end, filed_via=case when p_result->>'state'='FILED' then 'PRODUCTION' end, filed_by=l.created_by, provider_response=p_response, updated_at=now() where id=l.record_id;
    end if;
    perform public.gst_audit(l.company_id,l.operation||' '||lower(p_status)||' ['||p_env||']','RETURN',l.record_id::text,null,s,(select status from public.gst_return_periods where id=l.record_id),p_error);
  end if;
end $$;

-- ==================================================================== returns
create or replace function public.gst_build_gstr1(p_reg uuid, p_from date, p_to date) returns jsonb language plpgsql stable security definer set search_path = '' as $$
declare r public.gst_registrations; res jsonb;
begin
  select * into r from public.gst_registrations where id=p_reg;
  with d as (
    select x.*, case x.doc_kind when 'CRN' then -1 else 1 end sg, x.pos<>r.state_code inter,
      case when x.supply_type in ('EXPWP','EXPWOP') then 'EXP' when x.supply_type<>'B2C' then 'REG'
           when x.pos<>r.state_code and coalesce(o.total,x.total)>coalesce(public.gst_rule('b2cl_limit',coalesce(x.original_doc_date,x.doc_date))::text::numeric,100000) then 'LARGE' else 'SMALL' end cat
    from public.gst_documents x left join public.gst_documents o on o.id=x.original_document_id
    where x.registration_id=p_reg and x.doc_date between p_from and p_to and x.issued_at is not null and x.status<>'Cancelled'),
  i as (select d.*, t.hsn, t.item_name, t.uqc, t.is_service, t.quantity qty, t.supply_class cls, case when d.supply_type='EXPWOP' then 0 else t.gst_rate end rt, t.taxable tx, t.cgst c, t.sgst s, t.igst ig, t.cess ce, t.total lt from d join public.gst_document_items t on t.document_id=d.id),
  inv as (select id,doc_kind,doc_no,doc_date,pos,supply_type,reverse_charge,cat,total,buyer->>'gstin' gstin,buyer->>'name' party,original_doc_no,original_doc_date,export_info,rt,sum(tx) taxable,sum(c) cgst,sum(s) sgst,sum(ig) igst,sum(ce) cess from i where cls='TAXABLE' group by 1,2,3,4,5,6,7,8,9,10,11,12,13,14,15),
  rows as (select case when doc_kind='INV' then case cat when 'REG' then 'b2b' when 'EXP' then 'exp' when 'LARGE' then 'b2cl' end else case when cat='REG' then 'cdnr' when cat in ('EXP','LARGE') then 'cdnur' end end sec, to_jsonb(inv)-'cat' j, doc_date, doc_no from inv),
  sect as (select sec, jsonb_agg(j order by doc_date,doc_no) a from rows where sec is not null group by sec),
  b2cs as (select pos,rt,inter,sum(sg*tx) taxable,sum(sg*c) cgst,sum(sg*s) sgst,sum(sg*ig) igst,sum(sg*ce) cess from i where cls='TAXABLE' and cat='SMALL' group by 1,2,3),
  nilsum as (select inter,supply_type<>'B2C' registered,sum(sg*tx) filter (where cls='NIL') nil,sum(sg*tx) filter (where cls='EXEMPT') exempt,sum(sg*tx) filter (where cls='NON_GST') non_gst from i where cls<>'TAXABLE' group by 1,2),
  hsnsum as (select (supply_type<>'B2C') b2b,hsn,case when bool_and(is_service) then 'NA' else uqc end uqc,rt,min(item_name) description,sum(sg*qty) quantity,sum(sg*lt) value,sum(sg*tx) taxable,sum(sg*c) cgst,sum(sg*s) sgst,sum(sg*ig) igst,sum(sg*ce) cess from i group by supply_type<>'B2C',hsn,uqc,rt),
  allno as (select doc_kind k, doc_no n, status='Cancelled' x from public.gst_documents where registration_id=p_reg and issued_at is not null and doc_date between p_from and p_to
            union all select case when movement_type in ('JOB_WORK','OUTSIDE_PROCESSING') then 'DC_JOB' else 'DC_OTHER' end,dc_no,status='Cancelled' from public.gst_challans where registration_id=p_reg and status<>'Draft' and movement_type<>'SUPPLY' and dc_date between p_from and p_to),
  docs as (select k,regexp_replace(n,'\d+$','') prefix,(array_agg(n order by coalesce(substring(n from '(\d+)$'),'0')::numeric))[1] first_no,(array_agg(n order by coalesce(substring(n from '(\d+)$'),'0')::numeric desc))[1] last_no,count(*) total,count(*) filter (where x) cancelled from allno group by 1,2)
  select jsonb_build_object('gstin',r.gstin,'from',p_from,'to',p_to)
    || coalesce((select jsonb_object_agg(sec,a) from sect),'{}')
    || jsonb_build_object('b2cs',coalesce((select jsonb_agg(to_jsonb(b2cs) order by pos,rt) from b2cs),'[]'),'nil',coalesce((select jsonb_agg(to_jsonb(nilsum)) from nilsum),'[]'),'hsn',coalesce((select jsonb_agg(to_jsonb(hsnsum) order by b2b desc,hsnsum.hsn,rt) from hsnsum),'[]'),
      'docs',coalesce((select jsonb_agg(to_jsonb(docs) order by k,prefix) from docs),'[]'),
      'amendments',coalesce((select jsonb_agg(jsonb_build_object('doc_no',o.doc_no,'doc_date',o.doc_date,'doc_kind',o.doc_kind,'gstin',o.buyer->>'gstin','revised',a.revised,'reason',a.reason)) from public.gst_amendments a join public.gst_documents o on o.id=a.document_id where a.registration_id=p_reg and a.period_from=p_from),'[]'),
      'rates',coalesce((select jsonb_agg(q) from (select rt rate,sum(sg*tx) taxable,sum(sg*c) cgst,sum(sg*s) sgst,sum(sg*ig) igst,sum(sg*ce) cess from i where cls='TAXABLE' group by rt order by rt) q),'[]'),
      'totals',(select jsonb_build_object('documents',count(*),'value',coalesce(sum(sg*total),0),'taxable',coalesce(sum(sg*taxable),0),'cgst',coalesce(sum(sg*cgst),0),'sgst',coalesce(sum(sg*sgst),0),'igst',coalesce(sum(sg*igst),0),'cess',coalesce(sum(sg*cess),0)) from d)) into res;
  return res;
end $$;

create or replace function public.gst_build_gstr3b(p_reg uuid, p_from date, p_to date, n jsonb) returns jsonb language plpgsql stable security definer set search_path = '' as $$
declare r public.gst_registrations; o jsonb; itc jsonb; h text; heads text[] := array['igst','cgst','sgst','cess']; liab jsonb := '{}'; rcm jsonb; cr jsonb := '{}'; net jsonb := '{}'; used jsonb := '[]'; cash jsonb := '{}'; amt numeric; pr text[]; x numeric; pend jsonb; b1 jsonb := '{}'; b2 jsonb := '{}'; order_pairs text[][] := array[['igst','igst'],['igst','cgst'],['igst','sgst'],['cgst','cgst'],['cgst','igst'],['sgst','sgst'],['sgst','igst'],['cess','cess']]; p int;
begin
  select * into r from public.gst_registrations where id=p_reg;
  with i as (select d.supply_type st,d.reverse_charge rc,d.pos,case d.doc_kind when 'CRN' then -1 else 1 end sg,t.supply_class cls,t.taxable tx,t.igst,t.cgst,t.sgst,t.cess from public.gst_documents d join public.gst_document_items t on t.document_id=d.id
     where d.registration_id=p_reg and d.issued_at is not null and d.status<>'Cancelled' and d.doc_date between p_from and p_to),
  k as (select *,case when cls='NON_GST' then 'e' when cls in ('NIL','EXEMPT') then 'c' when rc then 'rcm_outward' when st in ('SEZWP','SEZWOP','EXPWP','EXPWOP') then 'b' else 'a' end sec from i),
  s as (select sec,jsonb_build_object('taxable',sum(sg*tx),'igst',sum(sg*igst),'cgst',sum(sg*cgst),'sgst',sum(sg*sgst),'cess',sum(sg*cess)) j from k group by sec)
  select coalesce(jsonb_object_agg(sec,j),'{}')||jsonb_build_object('inter_unregistered',coalesce((select jsonb_agg(q) from (select pos,sum(sg*tx) taxable,sum(sg*igst) igst from k where st='B2C' and pos<>r.state_code and cls='TAXABLE' group by pos order by pos) q),'[]')) into o from s;
  -- purchases claimed in this period; ordinary credit counts only when GSTR-2B shows it (Section 16(2)(aa))
  with pu as (select p1.*,case doc_type when 'CRN' then -1 else 1 end sg,
      itc_category in ('RCM','IMPORT_GOODS','IMPORT_SERVICES') or exists (select 1 from public.gst_reconciliation_entries e join public.gst_reconciliation_imports m on m.id=e.import_id and not m.superseded where e.purchase_id=p1.id and e.in_2b and coalesce(e.itc_available,true) and (e.match_status='MATCHED' or e.review='ACCEPTED')) ok
    from public.gst_purchases p1 where registration_id=p_reg and not voided and coalesce(claim_period,date_trunc('month',doc_date)::date) between p_from and p_to),
  g as (select case when not ok then 'not_in_2b' when itc_class='REVIEW' then 'review' when itc_class='INELIGIBLE_OTHER' then 'ineligible_other' when itc_class='INELIGIBLE_17_5' then 'ineligible_17_5' else itc_category end sec,jsonb_build_object('igst',sum(sg*igst),'cgst',sum(sg*cgst),'sgst',sum(sg*sgst),'cess',sum(sg*cess)) j from pu group by 1)
  select coalesce(jsonb_object_agg(sec,j),'{}') into itc from g;
  select jsonb_build_object('taxable',coalesce(sum(s*taxable),0),'igst',coalesce(sum(s*igst),0),'cgst',coalesce(sum(s*cgst),0),'sgst',coalesce(sum(s*sgst),0),'cess',coalesce(sum(s*cess),0)) into rcm
    from (select *,case doc_type when 'CRN' then -1 else 1 end s from public.gst_purchases where registration_id=p_reg and not voided and reverse_charge and doc_date between p_from and p_to) q;
  foreach h in array heads loop
    amt := coalesce((o->'a'->>h)::numeric,0)+coalesce((o->'b'->>h)::numeric,0);
    b1 := b1||jsonb_build_object(h,coalesce((itc->'ineligible_17_5'->>h)::numeric,0)+coalesce((n->'reversal_permanent'->>h)::numeric,0)); b2 := b2||jsonb_build_object(h,coalesce((n->'reversal_temporary'->>h)::numeric,0));
    x := coalesce((itc->'OTHER'->>h)::numeric,0)+coalesce((itc->'IMPORT_GOODS'->>h)::numeric,0)+coalesce((itc->'IMPORT_SERVICES'->>h)::numeric,0)+coalesce((itc->'RCM'->>h)::numeric,0)+coalesce((itc->'ISD'->>h)::numeric,0)+coalesce((itc->'ineligible_17_5'->>h)::numeric,0)+coalesce((n->'reclaim'->>h)::numeric,0)-(b1->>h)::numeric-(b2->>h)::numeric;
    net := net||jsonb_build_object(h,x);
    x := x+coalesce((n->'opening_credit'->>h)::numeric,0);
    if x<0 then amt := amt-x; x := 0; end if;              -- more reversed than available: the shortfall is payable
    if amt<0 then x := x-amt; amt := 0; end if;            -- net credit notes
    liab := liab||jsonb_build_object(h,amt); cr := cr||jsonb_build_object(h,x); cash := cash||jsonb_build_object(h,amt);
  end loop;
  for p in 1..array_length(order_pairs,1) loop              -- statutory order: IGST credit first; CGST and SGST never cross
    x := least((cr->>order_pairs[p][1])::numeric,(cash->>order_pairs[p][2])::numeric);
    if x>0 then cr := cr||jsonb_build_object(order_pairs[p][1],(cr->>order_pairs[p][1])::numeric-x); cash := cash||jsonb_build_object(order_pairs[p][2],(cash->>order_pairs[p][2])::numeric-x); used := used||jsonb_build_object('credit',order_pairs[p][1],'against',order_pairs[p][2],'amount',x); end if;
  end loop;
  return jsonb_build_object('gstin',r.gstin,'from',p_from,'to',p_to,'outward',o,'rcm_inward',rcm,'itc',itc,'reversal_permanent',b1,'reversal_temporary',b2,'net_itc',net,'liability',liab,'credit_used',used,'credit_closing',cr,'cash',cash,
    'reclaim',coalesce(n->'reclaim','{}'),'interest',coalesce(n->'interest','{}'),'late_fee',coalesce(n->'late_fee','{}'),
    'cash_total',(select sum((cash->>q)::numeric+coalesce((rcm->>q)::numeric,0)+coalesce((n->'interest'->>q)::numeric,0)+coalesce((n->'late_fee'->>q)::numeric,0)) from unnest(heads) q));
end $$;

create or replace function public.gst_check_return(p public.gst_return_periods) returns jsonb language plpgsql stable security definer set search_path = '' as $$
declare e text[] := '{}'; w text[] := '{}'; n int; t text; g1 public.gst_return_periods;
begin
  select count(*),string_agg(invoice_no,', ' order by invoice_no) into n,t from public.cnc_invoices i where i.company_id=p.company_id and not i.cancelled and i.invoice_type in ('Sales Invoice','Credit Note') and i.invoice_date between p.period_from and p.period_to and not exists (select 1 from public.gst_documents d where d.company_id=p.company_id and d.erp_invoice_id=i.id::text);
  if n>0 then e := e||format('%s ERP invoices of this period are not prepared for GST: %s',n,left(t,200)); end if;
  select count(*) into n from public.gst_documents where registration_id=p.registration_id and issued_at is null and status<>'Cancelled' and doc_date between p.period_from and p.period_to;
  if n>0 then e := e||format('%s documents of this period are still drafts',n); end if;
  select count(*) into n from public.cnc_invoices where company_id=p.company_id and not cancelled and invoice_type='Estimated' and invoice_date between p.period_from and p.period_to;
  if n>0 then w := w||format('%s "Estimated" ERP invoices are not tax invoices and are left out',n); end if;
  select count(*),string_agg(d.doc_no,', ') into n,t from public.gst_documents d join public.cnc_invoices i on i.id::text=d.erp_invoice_id and i.company_id=d.company_id where d.registration_id=p.registration_id and d.issued_at is not null and d.doc_date between p.period_from and p.period_to and ((i.cancelled and d.status<>'Cancelled') or (d.status<>'Cancelled' and abs(coalesce(i.amount,0)-d.total)>1));
  if n>0 then e := e||format('%s issued documents were changed or cancelled in the ERP afterwards: %s',n,left(t,200)); end if;
  select count(*) into n from public.gst_documents where registration_id=p.registration_id and status='E-Invoice Pending' and doc_date between p.period_from and p.period_to;
  if n>0 then w := w||format('%s documents still wait for an IRN',n); end if;
  if p.period_to>=public.erp_today(p.company_id) then e := e||'The period has not ended yet'::text; end if;
  if p.return_type='GSTR1' then
    if (p.data->'totals'->>'documents')::int=0 then w := w||'No documents: this is a nil return'::text; end if;
    if exists (select 1 from jsonb_array_elements(p.data->'hsn') h where (h->>'quantity')::numeric<0 or (h->>'taxable')::numeric<0) then w := w||'A HSN line is negative because credit notes exceed sales'::text; end if;
  else
    select * into g1 from public.gst_return_periods where registration_id=p.registration_id and return_type='GSTR1' and period_from=p.period_from;
    if g1.id is null or g1.status<>'Filed' then w := w||'GSTR-1 of this period is not recorded as filed'::text; end if;
    if p.data->'itc' ? 'not_in_2b' then w := w||'Some purchase credit is left out because it is not matched in GSTR-2B'::text; end if;
    if p.data->'itc' ? 'review' then w := w||'Some purchases still need an ITC eligibility decision'::text; end if;
    if p.data->'outward' ? 'rcm_outward' then w := w||'Outward supplies under reverse charge are shown separately: confirm their row with your tax adviser'::text; end if;
    if not exists (select 1 from public.gst_reconciliation_imports where registration_id=p.registration_id and period between p.period_from and p.period_to and not superseded) then w := w||'GSTR-2B has not been imported for this period'::text; end if;
  end if;
  return jsonb_build_object('errors',to_jsonb(e),'warnings',to_jsonb(w));
end $$;

create or replace function public.gst_prepare_return(p_registration uuid, p_type text, p_from date, p_inputs jsonb default null) returns uuid language plpgsql security definer set search_path = '' as $$
declare v uuid := public.gst_require('gst-returns','create'); r public.gst_registrations := public.gst_reg(p_registration,v); p public.gst_return_periods; f date; t date; dd jsonb; due int; n jsonb;
begin
  if p_type not in ('GSTR1','GSTR3B') then raise exception 'Unknown return'; end if;
  f := date_trunc('month',p_from)::date; if r.filing_frequency='QUARTERLY' then f := date_trunc('quarter',p_from)::date; end if;
  select * into p from public.gst_return_periods where registration_id=r.id and return_type=p_type and period_from<=p_from and period_to>=p_from for update;
  if p.id is not null then f := p.period_from; t := p.period_to; else t := (f+case when r.filing_frequency='QUARTERLY' then interval '3 months' else interval '1 month' end-interval '1 day')::date; end if;
  if p.status in ('Submitted','Pending Response','Filed') then raise exception 'The return is already %', lower(p.status); end if;
  if p.status in ('Under Review','Approved') then raise exception 'Send the return back before preparing it again'; end if;
  n := coalesce(p_inputs,p.inputs,'{}'); dd := public.gst_rule('due_days',t);
  due := coalesce(case when p_type='GSTR3B' and r.filing_frequency='QUARTERLY' then public.gst_rule('due_days_3b_quarterly',t,r.state_code)::text::int end,(dd->p_type->>r.filing_frequency)::int);
  insert into public.gst_return_periods(company_id,registration_id,return_type,period_from,period_to,frequency,due_date) values (v,r.id,p_type,f,t,r.filing_frequency,t+due) on conflict (registration_id,return_type,period_from) do nothing;
  update public.gst_return_periods set status='Data Prepared', inputs=n, data=case when p_type='GSTR1' then public.gst_build_gstr1(r.id,f,t) else public.gst_build_gstr3b(r.id,f,t,n) end, prepared_by=public.gst_actor(), prepared_at=now(), approved_by=null, approved_at=null, updated_at=now() where registration_id=r.id and return_type=p_type and period_from=f returning * into p;
  update public.gst_return_periods set validation=public.gst_check_return(p) where id=p.id;
  perform public.gst_audit(v,'prepared','RETURN',p.id::text,p_type||' '||to_char(t,'MM/YYYY'),null,'Data Prepared');
  return p.id;
end $$;

create or replace function public.gst_return_action(p_id uuid, p_action text, a jsonb default '{}') returns text language plpgsql security definer set search_path = '' as $$
declare v uuid := public.gst_require('gst-returns',case when p_action in ('approve','record_filed','send_back') then 'approve' else 'edit' end); p public.gst_return_periods; s text; c jsonb; fresh jsonb;
begin
  select * into p from public.gst_return_periods where id=p_id and company_id=v for update;
  if p.id is null then raise exception 'Return not found' using errcode='P0002'; end if;
  c := public.gst_check_return(p);
  if p_action='validate' then
    if p.status not in ('Data Prepared','Validated','Reconciliation Required') then raise exception 'Prepare the data first'; end if;
    s := case when jsonb_array_length(c->'errors')=0 then 'Validated' else 'Reconciliation Required' end;
  elsif p_action='review' then if p.status<>'Validated' then raise exception 'Validate the return first'; end if; s := 'Under Review';
  elsif p_action='approve' then
    if p.status<>'Under Review' then raise exception 'Only a return under review can be approved'; end if;
    if jsonb_array_length(c->'errors')>0 then raise exception 'Cannot approve: %', c->'errors'->>0; end if;
    fresh := case when p.return_type='GSTR1' then public.gst_build_gstr1(p.registration_id,p.period_from,p.period_to) else public.gst_build_gstr3b(p.registration_id,p.period_from,p.period_to,p.inputs) end;
    if fresh is distinct from p.data then raise exception 'Documents changed after the data was prepared: send back and prepare again'; end if;
    s := 'Approved';
  elsif p_action='send_back' then
    if p.status not in ('Under Review','Approved','Submission Failed') then raise exception 'The return is %', lower(p.status); end if;
    if coalesce(btrim(a->>'reason'),'')='' then raise exception 'A reason is required'; end if; s := 'Draft';
  elsif p_action='record_filed' then               -- filed by a person on the GST portal; the ARN is the proof
    if p.status not in ('Approved','Submitted','Pending Response') then raise exception 'Only an approved return can be recorded as filed'; end if;
    if upper(coalesce(a->>'arn','')) !~ '^[A-Z]{2}[0-9]{12}[A-Z0-9]$' then raise exception 'Enter the 15-character ARN from the GST portal'; end if;
    if nullif(a->>'filed_at','') is null or (a->>'filed_at')::date>public.erp_today(v) or (a->>'filed_at')::date<=p.period_from then raise exception 'Enter the date of filing'; end if;
    s := 'Filed';
  else raise exception 'Unknown action %', p_action; end if;
  update public.gst_return_periods set status=s, validation=c, approved_by=case when s='Approved' then public.gst_actor() when s='Filed' then approved_by end, approved_at=case when s='Approved' then now() when s='Filed' then approved_at end,
    arn=case when s='Filed' then upper(a->>'arn') end, filed_at=case when s='Filed' then (a->>'filed_at')::timestamptz end, filed_via=case when s='Filed' then 'MANUAL' end, filed_by=case when s='Filed' then public.gst_actor() end, updated_at=now() where id=p_id;
  perform public.gst_audit(v,replace(p_action,'_',' '),'RETURN',p_id::text,p.return_type||' '||to_char(p.period_to,'MM/YYYY'),p.status,s,a->>'reason',case when s='Filed' then a end);
  return s;
end $$;

-- A correction of a document whose own month is already filed, reported in a later period.
create or replace function public.gst_save_amendment(p_document uuid, p_period date, p_revised jsonb, p_reason text) returns uuid language plpgsql security definer set search_path = '' as $$
declare v uuid := public.gst_require('gst-returns','edit'); d public.gst_documents; r public.gst_registrations; f date; v_id uuid; c jsonb;
begin
  select * into d from public.gst_documents where id=p_document and company_id=v;
  if d.id is null or d.issued_at is null then raise exception 'Choose an issued document'; end if;
  if not exists (select 1 from public.gst_return_periods where registration_id=d.registration_id and return_type='GSTR1' and status='Filed' and d.doc_date between period_from and period_to) then raise exception 'Only a document of a filed period is amended; otherwise correct it directly'; end if;
  if coalesce(btrim(p_reason),'')='' then raise exception 'A reason is required'; end if;
  if coalesce(p_revised->>'gstin','')<>'' and not public.gst_gstin_valid(p_revised->>'gstin') then raise exception 'Revised GSTIN is not valid'; end if;
  select * into r from public.gst_registrations where id=d.registration_id;
  f := case when r.filing_frequency='QUARTERLY' then date_trunc('quarter',p_period) else date_trunc('month',p_period) end::date;
  if f<=d.doc_date then raise exception 'The amendment must be in a later period'; end if;
  if public.gst_period_filed(d.registration_id,f) then raise exception 'That period is already filed'; end if;
  c := public.gst_compute(r.state_code,d.supply_type,coalesce(nullif(p_revised->>'pos',''),d.pos),d.reverse_charge,d.round_off_on,coalesce(p_revised->'items',(select jsonb_agg(to_jsonb(i) order by line_no) from public.gst_document_items i where document_id=d.id)));
  insert into public.gst_amendments(company_id,registration_id,document_id,period_from,revised,reason,created_by) values (v,d.registration_id,d.id,f,(p_revised-'items')||jsonb_build_object('doc_no',d.doc_no,'pos',coalesce(nullif(p_revised->>'pos',''),d.pos),'gstin',coalesce(nullif(p_revised->>'gstin',''),d.buyer->>'gstin'))||c,p_reason,public.gst_actor())
    on conflict (document_id,period_from) do update set revised=excluded.revised, reason=excluded.reason returning id into v_id;
  perform public.gst_audit(v,'amendment recorded',d.doc_kind,d.id::text,d.doc_no,d.status,d.status,p_reason,p_revised);
  return v_id;
end $$;

-- ==================================================================== purchases and GSTR-2B
create or replace function public.gst_save_purchase(p jsonb) returns uuid language plpgsql security definer set search_path = '' as $$
declare v_id uuid := nullif(p->>'id','')::uuid; v uuid := public.gst_require('gst-recon',case when nullif(p->>'id','') is null then 'create' else 'edit' end); r public.gst_registrations := public.gst_reg((p->>'registration_id')::uuid,v); g text := nullif(upper(btrim(p->>'supplier_gstin')),'');
begin
  if g is not null and not public.gst_gstin_valid(g) then raise exception 'Supplier GSTIN is not valid'; end if;
  if coalesce(btrim(p->>'supplier_name'),'')='' or coalesce(btrim(p->>'doc_no'),'')='' or nullif(p->>'doc_date','') is null then raise exception 'Supplier, number and date are required'; end if;
  if v_id is null then insert into public.gst_purchases(company_id,registration_id,supplier_name,doc_no,doc_date,supplier_gstin,doc_type,created_by) values (v,r.id,btrim(p->>'supplier_name'),btrim(p->>'doc_no'),(p->>'doc_date')::date,g,coalesce(nullif(p->>'doc_type',''),'INV'),public.gst_actor()) returning id into v_id;
  elsif not exists (select 1 from public.gst_purchases where id=v_id and company_id=v) then raise exception 'Purchase not found' using errcode='P0002'; end if;
  update public.gst_purchases set registration_id=r.id, supplier_name=btrim(p->>'supplier_name'), supplier_gstin=g, erp_supplier_id=nullif(p->>'erp_supplier_id',''), erp_goods_receipt_id=nullif(p->>'erp_goods_receipt_id',''), doc_type=coalesce(nullif(p->>'doc_type',''),'INV'), doc_no=btrim(p->>'doc_no'), doc_date=(p->>'doc_date')::date, pos=nullif(p->>'pos',''),
    reverse_charge=coalesce((p->>'reverse_charge')::boolean,false), taxable=coalesce(nullif(p->>'taxable','')::numeric,0), igst=coalesce(nullif(p->>'igst','')::numeric,0), cgst=coalesce(nullif(p->>'cgst','')::numeric,0), sgst=coalesce(nullif(p->>'sgst','')::numeric,0), cess=coalesce(nullif(p->>'cess','')::numeric,0),
    itc_class=coalesce(nullif(p->>'itc_class',''),'ELIGIBLE'), itc_category=case when coalesce((p->>'reverse_charge')::boolean,false) then 'RCM' else coalesce(nullif(p->>'itc_category',''),'OTHER') end, claim_period=date_trunc('month',nullif(p->>'claim_period','')::date)::date, notes=nullif(p->>'notes',''), voided=coalesce((p->>'voided')::boolean,false), updated_at=now() where id=v_id;
  perform public.gst_audit(v,'saved','PURCHASE',v_id::text,p->>'doc_no',null,null);
  return v_id;
end $$;

create or replace function public.gst_reconcile(p_import uuid) returns jsonb language plpgsql security definer set search_path = '' as $$
declare v uuid := public.gst_require('gst-recon','edit'); m public.gst_reconciliation_imports; r public.gst_registrations; e record; p public.gst_purchases; tol numeric := coalesce(public.gst_rule('recon_tolerance',current_date)::text::numeric,1); s text; dx numeric; dt numeric; upto date;
begin
  select * into m from public.gst_reconciliation_imports where id=p_import and company_id=v and not superseded for update;
  if m.id is null then raise exception 'Import not found' using errcode='P0002'; end if;
  select * into r from public.gst_registrations where id=m.registration_id;
  delete from public.gst_reconciliation_entries where import_id=m.id and not in_2b;
  update public.gst_reconciliation_entries set purchase_id=null, match_status='PENDING', difference='{}' where import_id=m.id;
  -- duplicates inside the statement
  update public.gst_reconciliation_entries x set match_status='DUPLICATE' where import_id=m.id and exists (select 1 from public.gst_reconciliation_entries y where y.import_id=m.id and y.supplier_gstin=x.supplier_gstin and y.doc_type=x.doc_type and public.gst_norm_no(y.doc_no)=public.gst_norm_no(x.doc_no) and y.id<x.id);
  for i in 1..3 loop       -- strongest key first: GSTIN + number, then GSTIN + values, then number + values
    for e in select * from public.gst_reconciliation_entries where import_id=m.id and match_status='PENDING' order by doc_date,doc_no loop
      select q.* into p from public.gst_purchases q where q.registration_id=m.registration_id and not q.voided and q.doc_type=e.doc_type and public.gst_fy(q.doc_date)=public.gst_fy(e.doc_date)
        and not exists (select 1 from public.gst_reconciliation_entries y join public.gst_reconciliation_imports z on z.id=y.import_id and not z.superseded where y.purchase_id=q.id and y.in_2b)
        and case i when 1 then q.supplier_gstin=e.supplier_gstin and public.gst_norm_no(q.doc_no)=public.gst_norm_no(e.doc_no)
                   when 2 then q.supplier_gstin=e.supplier_gstin and abs(q.taxable-e.taxable)<=tol and abs(q.igst+q.cgst+q.sgst-e.igst-e.cgst-e.sgst)<=tol and abs(q.doc_date-e.doc_date)<=31
                   else public.gst_norm_no(q.doc_no)=public.gst_norm_no(e.doc_no) and abs(q.taxable-e.taxable)<=tol and q.supplier_gstin is distinct from e.supplier_gstin end
        order by abs(q.taxable-e.taxable), abs(q.doc_date-e.doc_date) limit 1;
      if p.id is null then continue; end if;
      dx := e.taxable-p.taxable; dt := (e.igst+e.cgst+e.sgst+e.cess)-(p.igst+p.cgst+p.sgst+p.cess);
      s := case i when 2 then 'NUMBER_MISMATCH' when 3 then 'GSTIN_MISMATCH' else case when abs(dx)>tol then 'VALUE_MISMATCH' when abs(dt)>tol or abs(e.igst-p.igst)>tol then 'TAX_MISMATCH' else 'MATCHED' end end;
      update public.gst_reconciliation_entries set purchase_id=p.id, match_status=s, difference=jsonb_build_object('taxable',dx,'tax',dt,'books_no',p.doc_no,'books_gstin',p.supplier_gstin,'books_taxable',p.taxable,'books_tax',p.igst+p.cgst+p.sgst+p.cess) where id=e.id;
    end loop;
  end loop;
  update public.gst_reconciliation_entries set match_status='MISSING_IN_BOOKS' where import_id=m.id and match_status='PENDING';
  upto := (m.period+case when r.filing_frequency='QUARTERLY' then interval '3 months' else interval '1 month' end-interval '1 day')::date;
  insert into public.gst_reconciliation_entries(import_id,company_id,in_2b,supplier_gstin,supplier_name,doc_type,doc_no,doc_date,taxable,igst,cgst,sgst,cess,purchase_id,match_status)
    select m.id,v,false,q.supplier_gstin,q.supplier_name,q.doc_type,q.doc_no,q.doc_date,q.taxable,q.igst,q.cgst,q.sgst,q.cess,q.id,'MISSING_IN_2B' from public.gst_purchases q where q.registration_id=m.registration_id and not q.voided and q.itc_category='OTHER' and q.supplier_gstin is not null and q.doc_date between m.period and upto
      and not exists (select 1 from public.gst_reconciliation_entries y join public.gst_reconciliation_imports z on z.id=y.import_id and not z.superseded where y.purchase_id=q.id and y.in_2b);
  update public.gst_reconciliation_imports set reconciled_at=now() where id=m.id;
  perform public.gst_audit(v,'reconciled','GSTR2B',m.id::text,to_char(m.period,'MM/YYYY'),null,null);
  return (select jsonb_object_agg(match_status,n) from (select match_status,count(*) n from public.gst_reconciliation_entries where import_id=m.id group by 1) q);
end $$;

create or replace function public.gst_import_2b(p_registration uuid, p_period date, p_file text, p_hash text, p_gstin text, p_entries jsonb) returns uuid language plpgsql security definer set search_path = '' as $$
declare v uuid := public.gst_require('gst-recon','create'); r public.gst_registrations := public.gst_reg(p_registration,v); v_id uuid; f date := date_trunc('month',p_period)::date;
begin
  if nullif(p_gstin,'') is not null and p_gstin<>r.gstin then raise exception 'The file belongs to GSTIN %, not %', p_gstin, r.gstin; end if;
  if jsonb_array_length(coalesce(p_entries,'[]'))=0 then raise exception 'No documents found in the file'; end if;
  if exists (select 1 from public.gst_reconciliation_imports where registration_id=r.id and period=f and file_hash=p_hash and not superseded) then raise exception 'This file is already imported'; end if;
  update public.gst_reconciliation_imports set superseded=true where registration_id=r.id and period=f and not superseded;
  insert into public.gst_reconciliation_imports(company_id,registration_id,period,file_name,file_hash,entry_count,created_by) values (v,r.id,f,p_file,p_hash,jsonb_array_length(p_entries),public.gst_actor()) returning id into v_id;
  insert into public.gst_reconciliation_entries(import_id,company_id,in_2b,supplier_gstin,supplier_name,doc_type,doc_no,doc_date,taxable,igst,cgst,sgst,cess,itc_available,itc_reason,reverse_charge)
    select v_id,v,true,upper(x.supplier_gstin),x.supplier_name,coalesce(x.doc_type,'INV'),x.doc_no,x.doc_date,coalesce(x.taxable,0),coalesce(x.igst,0),coalesce(x.cgst,0),coalesce(x.sgst,0),coalesce(x.cess,0),x.itc_available,x.itc_reason,coalesce(x.reverse_charge,false)
    from jsonb_to_recordset(p_entries) x(supplier_gstin text,supplier_name text,doc_type text,doc_no text,doc_date date,taxable numeric,igst numeric,cgst numeric,sgst numeric,cess numeric,itc_available boolean,itc_reason text,reverse_charge boolean);
  perform public.gst_audit(v,'imported','GSTR2B',v_id::text,to_char(f,'MM/YYYY'),null,null,null,jsonb_build_object('file',p_file,'entries',jsonb_array_length(p_entries)));
  perform public.gst_reconcile(v_id);
  return v_id;
end $$;

create or replace function public.gst_review_entry(p_id uuid, p_review text, p_note text default null) returns void language plpgsql security definer set search_path = '' as $$
declare v uuid := public.gst_require('gst-recon','approve'); e public.gst_reconciliation_entries;
begin
  select * into e from public.gst_reconciliation_entries where id=p_id and company_id=v; if e.id is null then raise exception 'Entry not found'; end if;
  if p_review='ACCEPTED' and e.match_status in ('DUPLICATE','MISSING_IN_2B') then raise exception 'Credit cannot be accepted for this entry'; end if;
  if p_review='ACCEPTED' and e.purchase_id is null then raise exception 'Record the purchase in the books first'; end if;
  update public.gst_reconciliation_entries set review=p_review, review_note=p_note, reviewed_by=public.gst_actor(), reviewed_at=now() where id=p_id;
  perform public.gst_audit(v,'reviewed','GSTR2B',p_id::text,e.doc_no,e.review,p_review,p_note);
end $$;

-- ==================================================================== settings
create or replace function public.gst_save_registration(p jsonb) returns uuid language plpgsql security definer set search_path = '' as $$
declare v uuid := public.gst_require('gst-settings','edit'); v_id uuid := nullif(p->>'id','')::uuid; g text := upper(btrim(p->>'gstin')); o public.gst_registrations; def boolean := coalesce((p->>'is_default')::boolean,false);
begin
  if not public.gst_gstin_valid(g) then raise exception 'GSTIN is not valid (check digit does not match)'; end if;
  if coalesce(btrim(p->>'legal_name'),'')='' then raise exception 'Legal name is required'; end if;
  if not exists (select 1 from public.gst_registrations where company_id=v and id is distinct from v_id) then def := true; end if;
  if def then update public.gst_registrations set is_default=false where company_id=v and id is distinct from v_id; end if;
  if v_id is null then insert into public.gst_registrations(company_id,gstin,legal_name,state_code,created_by) values (v,g,btrim(p->>'legal_name'),substr(g,1,2),public.gst_actor()) returning id into v_id;
  else select * into o from public.gst_registrations where id=v_id and company_id=v; if o.id is null then raise exception 'Registration not found'; end if;
    if o.gstin<>g and (exists (select 1 from public.gst_documents where registration_id=v_id) or exists (select 1 from public.gst_challans where registration_id=v_id)) then raise exception 'The GSTIN has documents and cannot change: add a new registration'; end if; end if;
  update public.gst_registrations set gstin=g, state_code=substr(g,1,2), legal_name=btrim(p->>'legal_name'), trade_name=nullif(p->>'trade_name',''), registration_type=coalesce(nullif(p->>'registration_type',''),'REGULAR'), address=coalesce(p->>'address',''), city=nullif(p->>'city',''), pincode=nullif(p->>'pincode',''), phone=nullif(p->>'phone',''), email=nullif(p->>'email',''),
    aggregate_turnover=coalesce(nullif(p->>'aggregate_turnover','')::numeric,0), filing_frequency=coalesce(nullif(p->>'filing_frequency',''),'MONTHLY'), einvoice_enabled=coalesce((p->>'einvoice_enabled')::boolean,false), lut_no=nullif(p->>'lut_no',''), lut_valid_to=nullif(p->>'lut_valid_to','')::date, bank_details=nullif(p->>'bank_details',''), signatory=nullif(p->>'signatory',''),
    invoice_prefix=nullif(upper(p->>'invoice_prefix'),''), dc_prefix=coalesce(nullif(upper(p->>'dc_prefix'),''),'DC'), is_default=def, active=coalesce((p->>'active')::boolean,true), updated_at=now() where id=v_id;
  perform public.gst_audit(v,'saved','REGISTRATION',v_id::text,g,null,null,null,p);
  return v_id;
end $$;

create or replace function public.gst_save_tax_config(p jsonb) returns uuid language plpgsql security definer set search_path = '' as $$
declare v uuid := public.gst_require('gst-settings','edit'); v_id uuid; f date := (p->>'effective_from')::date;
begin
  update public.gst_tax_configurations set effective_to=f-1 where company_id=v and hsn=p->>'hsn' and effective_from<f and (effective_to is null or effective_to>=f);
  insert into public.gst_tax_configurations(company_id,hsn,description,supply_class,gst_rate,cess_rate,effective_from,effective_to,updated_by) values (v,p->>'hsn',coalesce(p->>'description',''),coalesce(nullif(p->>'supply_class',''),'TAXABLE'),coalesce(nullif(p->>'gst_rate','')::numeric,0),coalesce(nullif(p->>'cess_rate','')::numeric,0),f,nullif(p->>'effective_to','')::date,public.gst_actor())
    on conflict (company_id,hsn,effective_from) do update set description=excluded.description, supply_class=excluded.supply_class, gst_rate=excluded.gst_rate, cess_rate=excluded.cess_rate, effective_to=excluded.effective_to, updated_by=excluded.updated_by, updated_at=now() returning id into v_id;
  perform public.gst_audit(v,'saved','TAX RATE',v_id::text,p->>'hsn',null,null,null,p); return v_id;
end $$;

create or replace function public.gst_save_rule(p jsonb) returns uuid language plpgsql security definer set search_path = '' as $$
declare v_id uuid; f date := (p->>'effective_from')::date; st text := nullif(p->>'state_code','');
begin
  if not public.erp_is_super_admin() then raise exception 'Only a Super Admin can change statutory rules' using errcode='42501'; end if;
  if coalesce(btrim(p->>'source'),'')='' then raise exception 'Enter the notification or source'; end if;
  if not exists (select 1 from public.gst_rules where rule_key=p->>'rule_key') then raise exception 'Unknown rule'; end if;
  update public.gst_rules set effective_to=f-1 where rule_key=p->>'rule_key' and state_code is not distinct from st and effective_from<f and (effective_to is null or effective_to>=f);
  insert into public.gst_rules(rule_key,state_code,value,effective_from,effective_to,source,note,updated_by) values (p->>'rule_key',st,p->'value',f,nullif(p->>'effective_to','')::date,p->>'source',nullif(p->>'note',''),public.gst_actor())
    on conflict (rule_key,coalesce(state_code,''),effective_from) do update set value=excluded.value, effective_to=excluded.effective_to, source=excluded.source, note=excluded.note, updated_by=excluded.updated_by, updated_at=now() returning id into v_id;
  return v_id;
end $$;

create or replace function public.gst_save_user_permissions(p_user uuid, p jsonb) returns void language plpgsql security definer set search_path = '' as $$
declare me public.company_users := public.erp_current_user(); t public.company_users; k text; f jsonb;
begin
  if me.id is null or me.role not in ('SUPER_ADMIN','COMPANY_ADMIN') then raise exception 'Only administrators can manage permissions' using errcode='42501'; end if;
  select * into t from public.company_users where id=p_user;
  if t.id is null or t.role<>'USER' then raise exception 'GST permissions are set for normal users only'; end if;
  if me.role='COMPANY_ADMIN' and t.company_id is distinct from me.company_id then raise exception 'Not authorized to manage this user' using errcode='42501'; end if;
  for k,f in select * from jsonb_each(p) loop
    insert into public.gst_user_permissions(user_id,module_key,can_view,can_create,can_edit,can_approve,can_export,updated_by) values (p_user,k,coalesce((f->>'view')::boolean,false),coalesce((f->>'create')::boolean,false),coalesce((f->>'edit')::boolean,false),coalesce((f->>'approve')::boolean,false),coalesce((f->>'export')::boolean,false),me.id)
      on conflict (user_id,module_key) do update set can_view=excluded.can_view, can_create=excluded.can_create, can_edit=excluded.can_edit, can_approve=excluded.can_approve, can_export=excluded.can_export, updated_by=excluded.updated_by, updated_at=now();
  end loop;
  perform public.gst_audit(t.company_id,'permissions changed','USER',p_user::text,t.email,null,null,null,p);
end $$;

create or replace function public.gst_my_permissions() returns jsonb language sql stable security definer set search_path = '' as $$
  select jsonb_object_agg(m,(select jsonb_object_agg(a,public.gst_can(m,a)) from unnest(array['view','create','edit','approve','export']) a)) from unnest(array['gst-invoices','gst-returns','gst-dc','gst-eway','gst-recon','gst-reports','gst-settings','gst-audit']) m $$;

-- ==================================================================== who may call what
do $$ declare f record; internal text[] := array['gst_write_document','gst_check_document','gst_next_no','gst_audit','gst_reg','gst_period_filed','gst_build_gstr1','gst_build_gstr3b','gst_check_return','gst_eway_payload','gst_api_finish','gst_guard_document','gst_guard_items','gst_guard_row','gst_einvoice_applicable','gst_require'];
begin
  for f in select p.oid::regprocedure sig, p.proname from pg_proc p join pg_namespace n on n.oid=p.pronamespace where n.nspname='public' and p.proname like 'gst\_%' loop
    execute format('revoke all on function %s from public, anon, authenticated', f.sig);
    if not f.proname=any(internal) then execute format('grant execute on function %s to authenticated', f.sig); end if;
  end loop;
end $$;
grant execute on function public.gst_api_finish(uuid,text,text,text,jsonb,jsonb,text,text) to service_role;
notify pgrst, 'reload schema';
commit;
