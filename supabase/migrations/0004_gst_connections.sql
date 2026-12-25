-- ARGUS GST & LOGISTICS 4: provider connections per GSTIN, access per GSTIN, places of business, filing with OTP, recovery.
-- ADDITIVE: run after 0001-0003. Only gst_* objects are created or changed; no CNCFORGE object is altered.
-- Run in the Supabase SQL editor. Nothing is sent to any government system by this file.
begin;

do $$ begin
  if to_regprocedure('public.gst_my_permissions()') is null or to_regclass('public.gst_api_logs') is null then raise exception 'Run 0001, 0002 and 0003 first'; end if;
end $$;

-- ==================================================================== tables
-- Which GSTINs a normal user may work with. No rows = every GSTIN of the company, as before this file.
create table if not exists public.gst_user_registrations (
  user_id uuid not null references public.company_users(id) on delete cascade,
  registration_id uuid not null references public.gst_registrations(id) on delete cascade,
  updated_by text, updated_at timestamptz not null default now(), primary key (user_id, registration_id)
);

create table if not exists public.gst_places (
  id uuid primary key default gen_random_uuid(), company_id uuid not null references public.companies(id),
  registration_id uuid not null references public.gst_registrations(id), name text not null,
  address text not null, city text not null, pincode text not null check (pincode ~ '^[1-9]\d{5}$'),
  active boolean not null default true, updated_by text, updated_at timestamptz not null default now(), unique (registration_id, name)
);

-- Addresses and formats of a provider. No secrets. Only a Super Admin writes here, so a company cannot point its
-- connection at a server of its own that answers with invented numbers.
create table if not exists public.gst_api_providers (
  id uuid primary key default gen_random_uuid(), name text not null,
  service text not null check (service in ('EINVOICE','EWAY','RETURNS')), environment text not null check (environment in ('SANDBOX','PRODUCTION')),
  base_url text not null check (base_url ~ '^https://[A-Za-z0-9.-]+(:\d+)?(/[^?#@]*)?$'),
  paths jsonb not null default '{}' check (jsonb_typeof(paths) = 'object'), auth jsonb not null default '{}' check (jsonb_typeof(auth) = 'object'),
  active boolean not null default true, updated_by text, updated_at timestamptz not null default now(), unique (name, service, environment)
);

create table if not exists public.gst_api_connections (
  id uuid primary key default gen_random_uuid(), company_id uuid not null references public.companies(id),
  registration_id uuid not null references public.gst_registrations(id), provider_id uuid not null references public.gst_api_providers(id),
  service text not null check (service in ('EINVOICE','EWAY','RETURNS')), environment text not null check (environment in ('SANDBOX','PRODUCTION')),
  status text not null default 'NOT_TESTED' check (status in ('NOT_TESTED','CONNECTED','OTP_NEEDED','FAILED')),
  active boolean not null default false, saved_fields text[] not null default '{}', tested_at timestamptz, last_error text, token_expires_at timestamptz,
  updated_by text, updated_at timestamptz not null default now(), unique (registration_id, service, environment)
);
create unique index if not exists gst_api_connections_one_active on public.gst_api_connections(registration_id, service) where active;

-- Encrypted by the gateway with a key the database never sees. No user can read this table.
create table if not exists public.gst_api_secrets (
  connection_id uuid primary key references public.gst_api_connections(id) on delete cascade,
  credentials text not null check (credentials like 'v1.%'), token text check (token like 'v1.%'), updated_at timestamptz not null default now()
);

alter table public.gst_api_logs add column if not exists registration_id uuid references public.gst_registrations(id);
alter table public.gst_api_logs add column if not exists connection_id uuid references public.gst_api_connections(id);
alter table public.gst_api_logs add column if not exists document_no text;
alter table public.gst_api_logs add column if not exists reference_no text;
create index if not exists gst_api_logs_record on public.gst_api_logs(record_id, started_at desc);
create index if not exists gst_api_logs_company on public.gst_api_logs(company_id, started_at desc);
alter table public.gst_audit_logs add column if not exists registration_id uuid references public.gst_registrations(id);

alter table public.gst_return_periods drop constraint if exists gst_return_periods_status_check;
alter table public.gst_return_periods add constraint gst_return_periods_status_check check (status in ('Draft','Data Prepared','Validated','Under Review','Approved',
  'Submitted','Processing','Awaiting Authentication','Pending Response','Submission Failed','Reconciliation Required','Filed'));

-- ==================================================================== access per GSTIN
-- null = no restriction. Administrators, support and the server are not restricted here; company isolation applies to all.
create or replace function public.gst_reg_scope() returns uuid[] language sql stable security definer set search_path = '' as $$
  select case when u.role = 'USER' and not coalesce(u.in_demo,false) then (select array_agg(g.registration_id) from public.gst_user_registrations g where g.user_id = u.id) end
  from public.erp_current_user() u $$;

create or replace function public.gst_check_scope(p_reg uuid) returns void language plpgsql stable security definer set search_path = '' as $$
declare s uuid[] := public.gst_reg_scope();
begin
  if s is not null and p_reg is not null and not (p_reg = any (s)) then raise exception 'You do not have access to this GSTIN' using errcode='42501'; end if;
end $$;

-- Every write is checked in the table itself, so no function can be forgotten.
create or replace function public.gst_guard_scope() returns trigger language plpgsql security definer set search_path = '' as $$
declare k text := case when tg_table_name='gst_registrations' then 'id' else 'registration_id' end;
begin
  if tg_op<>'INSERT' then perform public.gst_check_scope((to_jsonb(old)->>k)::uuid); end if;
  if tg_op<>'DELETE' then perform public.gst_check_scope((to_jsonb(new)->>k)::uuid); return new; end if;
  return old;
end $$;

do $$ declare t text; begin
  foreach t in array array['gst_registrations','gst_documents','gst_challans','gst_eway_bills','gst_purchases','gst_reconciliation_imports','gst_return_periods','gst_amendments','gst_places','gst_api_connections','gst_api_logs'] loop
    execute format('drop trigger if exists aa_gst_scope on public.%I', t);
    execute format('create trigger aa_gst_scope before insert or update or delete on public.%I for each row execute function public.gst_guard_scope()', t);
  end loop;
  -- "restrictive": these narrow the existing company policies and can never widen them
  foreach t in array array['gst_registrations','gst_number_series','gst_documents','gst_challans','gst_eway_bills','gst_purchases','gst_reconciliation_imports','gst_return_periods','gst_amendments','gst_places','gst_api_connections','gst_api_logs','gst_audit_logs'] loop
    execute format('drop policy if exists gst_scope on public.%I', t);
    execute format('alter table public.%I enable row level security', t);
    execute format('create policy gst_scope on public.%I as restrictive for select to authenticated using ((select public.gst_reg_scope()) is null or %2$s = any ((select public.gst_reg_scope())::uuid[]) %3$s)',
      t, case when t='gst_registrations' then 'id' else 'registration_id' end, case when t in ('gst_api_logs','gst_audit_logs') then 'or registration_id is null' else '' end);
  end loop;
end $$;
drop policy if exists gst_scope on public.gst_document_items;
create policy gst_scope on public.gst_document_items as restrictive for select to authenticated using ((select public.gst_reg_scope()) is null or exists (select 1 from public.gst_documents d where d.id = document_id));
drop policy if exists gst_scope on public.gst_einvoice_records;
create policy gst_scope on public.gst_einvoice_records as restrictive for select to authenticated using ((select public.gst_reg_scope()) is null or exists (select 1 from public.gst_documents d where d.id = document_id));
drop policy if exists gst_scope on public.gst_reconciliation_entries;
create policy gst_scope on public.gst_reconciliation_entries as restrictive for select to authenticated using ((select public.gst_reg_scope()) is null or exists (select 1 from public.gst_reconciliation_imports i where i.id = import_id));

do $$ declare r record; begin
  for r in select * from (values ('gst_places',''),('gst_api_connections','and (select public.gst_can(''gst-settings'',''view''))')) v(t,x) loop
    execute format('drop policy if exists gst_read on public.%I', r.t);
    execute format('create policy gst_read on public.%I for select to authenticated using (company_id = any ((select public.erp_visible_company_ids())::uuid[]) %s)', r.t, r.x);
  end loop;
end $$;
alter table public.gst_api_providers enable row level security; alter table public.gst_api_secrets enable row level security; alter table public.gst_user_registrations enable row level security;
drop policy if exists gst_read on public.gst_api_providers;
create policy gst_read on public.gst_api_providers for select to authenticated using ((select (public.erp_current_user()).role) in ('SUPER_ADMIN','COMPANY_ADMIN'));
drop policy if exists gst_read on public.gst_user_registrations;
create policy gst_read on public.gst_user_registrations for select to authenticated using (exists (select 1 from public.company_users cu where cu.id = user_id and public.erp_can_see_user(cu.company_id, cu.id)));
revoke all on public.gst_places, public.gst_api_connections, public.gst_api_providers, public.gst_api_secrets, public.gst_user_registrations from anon, authenticated;
grant select on public.gst_places, public.gst_api_connections, public.gst_api_providers, public.gst_user_registrations to authenticated;

-- The two functions that return a record's content by its id also check the GSTIN. The originals stay as they are, under a new name.
do $$ begin
  if to_regprocedure('public.gst_einvoice_payload_core(uuid)') is null then alter function public.gst_einvoice_payload(uuid) rename to gst_einvoice_payload_core; end if;
  if to_regprocedure('public.gst_eway_check_core(uuid,uuid,jsonb)') is null then alter function public.gst_eway_check(uuid,uuid,jsonb) rename to gst_eway_check_core; end if;
  if to_regprocedure('public.gst_eway_payload_core(uuid,uuid,jsonb)') is null then alter function public.gst_eway_payload(uuid,uuid,jsonb) rename to gst_eway_payload_core; end if;
end $$;
create or replace function public.gst_einvoice_payload(p_id uuid) returns jsonb language plpgsql stable security definer set search_path = '' as $$
begin
  perform public.gst_check_scope((select registration_id from public.gst_documents where id=p_id)); return public.gst_einvoice_payload_core(p_id);
end $$;
create or replace function public.gst_eway_check(p_document uuid, p_challan uuid, p_transport jsonb) returns jsonb language plpgsql stable security definer set search_path = '' as $$
declare reg uuid := coalesce((select registration_id from public.gst_documents where id=p_document),(select registration_id from public.gst_challans where id=p_challan)); c jsonb;
begin
  perform public.gst_check_scope(reg); c := public.gst_eway_check_core(p_document,p_challan,p_transport);
  if coalesce(p_transport->>'place_id','')<>'' and not exists (select 1 from public.gst_places where id=(p_transport->>'place_id')::uuid and registration_id=reg and active) then
    c := jsonb_set(c,'{errors}',(c->'errors')||'"The dispatch place does not belong to this GSTIN"'::jsonb); end if;
  return c;
end $$;
-- Goods that leave from another place of business of the same GSTIN
create or replace function public.gst_eway_payload(p_document uuid, p_challan uuid, t jsonb) returns jsonb language plpgsql stable security definer set search_path = '' as $$
declare pl jsonb := public.gst_eway_payload_core(p_document,p_challan,t); s public.gst_places;
begin
  if coalesce(t->>'place_id','')<>'' then
    select * into s from public.gst_places where id=(t->>'place_id')::uuid;
    if s.id is not null then pl := pl||jsonb_build_object('fromAddr1',left(s.address,120),'fromPlace',s.city,'fromPincode',s.pincode::int,'transactionType',3); end if;
  end if;
  return pl;
end $$;

-- ==================================================================== audit: which GSTIN each entry belongs to
create or replace function public.gst_audit_stamp() returns trigger language plpgsql security definer set search_path = '' as $$
declare i uuid;
begin
  if new.registration_id is null and new.document_id ~ '^[0-9a-f]{8}-[0-9a-f-]{27}$' then
    i := new.document_id::uuid;
    new.registration_id := coalesce((select registration_id from public.gst_documents where id=i),(select registration_id from public.gst_challans where id=i),(select registration_id from public.gst_eway_bills where id=i),
      (select registration_id from public.gst_return_periods where id=i),(select registration_id from public.gst_purchases where id=i),(select registration_id from public.gst_reconciliation_imports where id=i),
      (select registration_id from public.gst_api_connections where id=i),(select registration_id from public.gst_places where id=i),(select id from public.gst_registrations where id=i));
  end if;
  return new;
end $$;
drop trigger if exists gst_stamp on public.gst_audit_logs;
create trigger gst_stamp before insert on public.gst_audit_logs for each row execute function public.gst_audit_stamp();

-- ==================================================================== settings
create or replace function public.gst_save_user_registrations(p_user uuid, p_registrations uuid[]) returns void language plpgsql security definer set search_path = '' as $$
declare me public.company_users := public.erp_current_user(); t public.company_users;
begin
  if me.id is null or me.role not in ('SUPER_ADMIN','COMPANY_ADMIN') then raise exception 'Only administrators can manage permissions' using errcode='42501'; end if;
  select * into t from public.company_users where id=p_user;
  if t.id is null or t.role<>'USER' then raise exception 'GSTIN access is set for normal users only'; end if;
  if me.role='COMPANY_ADMIN' and t.company_id is distinct from me.company_id then raise exception 'Not authorized to manage this user' using errcode='42501'; end if;
  -- An empty list must not turn into "all".
  if p_registrations is not null and coalesce(array_length(p_registrations,1),0)=0 then raise exception 'Choose at least one GSTIN, or all of them'; end if;
  if exists (select 1 from unnest(p_registrations) x where not exists (select 1 from public.gst_registrations r where r.id=x and r.company_id=t.company_id)) then raise exception 'A GSTIN does not belong to the company of this user'; end if;
  delete from public.gst_user_registrations where user_id=p_user;
  insert into public.gst_user_registrations(user_id,registration_id,updated_by) select distinct p_user,x,public.gst_actor() from unnest(p_registrations) x;
  perform public.gst_audit(t.company_id,'GSTIN access changed','USER',p_user::text,t.email,null,null,null,jsonb_build_object('registrations',coalesce(to_jsonb(p_registrations),'"all"'::jsonb)));
end $$;

create or replace function public.gst_save_place(p jsonb) returns uuid language plpgsql security definer set search_path = '' as $$
declare v uuid := public.gst_require('gst-settings','edit'); r public.gst_registrations := public.gst_reg((p->>'registration_id')::uuid,v); v_id uuid := nullif(p->>'id','')::uuid;
begin
  if coalesce(btrim(p->>'name'),'')='' or coalesce(btrim(p->>'address'),'')='' or coalesce(btrim(p->>'city'),'')='' then raise exception 'Name, address and city are required'; end if;
  if coalesce(p->>'pincode','') !~ '^[1-9]\d{5}$' then raise exception 'PIN code is not valid'; end if;
  if v_id is null then insert into public.gst_places(company_id,registration_id,name,address,city,pincode,updated_by) values (v,r.id,btrim(p->>'name'),btrim(p->>'address'),btrim(p->>'city'),p->>'pincode',public.gst_actor()) returning id into v_id;
  else update public.gst_places set name=btrim(p->>'name'), address=btrim(p->>'address'), city=btrim(p->>'city'), pincode=p->>'pincode', active=coalesce((p->>'active')::boolean,true), updated_by=public.gst_actor(), updated_at=now() where id=v_id and registration_id=r.id;
    if not found then raise exception 'Place not found'; end if; end if;
  perform public.gst_audit(v,'saved','PLACE',v_id::text,p->>'name',null,null,null,p); return v_id;
end $$;

create or replace function public.gst_save_provider(p jsonb) returns uuid language plpgsql security definer set search_path = '' as $$
declare v_id uuid := nullif(p->>'id','')::uuid; o public.gst_api_providers;
begin
  if not public.erp_is_super_admin() then raise exception 'Only a Super Admin can change provider profiles' using errcode='42501'; end if;
  if coalesce(btrim(p->>'name'),'')='' then raise exception 'Provider name is required'; end if;
  if v_id is null then
    insert into public.gst_api_providers(name,service,environment,base_url,paths,auth,updated_by) values (btrim(p->>'name'),p->>'service',p->>'environment',btrim(p->>'base_url'),coalesce(p->'paths','{}'),coalesce(p->'auth','{}'),public.gst_actor()) returning id into v_id;
  else
    select * into o from public.gst_api_providers where id=v_id for update; if o.id is null then raise exception 'Provider not found'; end if;
    update public.gst_api_providers set name=btrim(p->>'name'), base_url=btrim(p->>'base_url'), paths=coalesce(p->'paths','{}'), auth=coalesce(p->'auth','{}'), active=coalesce((p->>'active')::boolean,true), updated_by=public.gst_actor(), updated_at=now() where id=v_id;
    -- Another address or login means that the earlier tests prove nothing.
    if (o.base_url,o.paths,o.auth,o.active) is distinct from (btrim(p->>'base_url'),coalesce(p->'paths','{}'),coalesce(p->'auth','{}'),coalesce((p->>'active')::boolean,true)) then
      update public.gst_api_secrets set token=null where connection_id in (select id from public.gst_api_connections where provider_id=v_id);
      update public.gst_api_connections set status='NOT_TESTED', active=false, token_expires_at=null, last_error='The provider profile changed: test again', updated_at=now() where provider_id=v_id; end if;
  end if;
  return v_id;
end $$;

create or replace function public.gst_require_admin() returns uuid language plpgsql stable security definer set search_path = '' as $$
begin
  if coalesce((public.erp_current_user()).role,'') not in ('SUPER_ADMIN','COMPANY_ADMIN') then raise exception 'Only administrators can manage provider connections' using errcode='42501'; end if;
  return public.gst_require('gst-settings','edit');
end $$;

-- p_secret is already encrypted by the gateway; a readable password is refused by the table.
create or replace function public.gst_save_connection(p_registration uuid, p_provider uuid, p_secret text, p_fields text[]) returns uuid language plpgsql security definer set search_path = '' as $$
declare v uuid := public.gst_require_admin(); r public.gst_registrations := public.gst_reg(p_registration,v); pr public.gst_api_providers; c public.gst_api_connections;
begin
  select * into pr from public.gst_api_providers where id=p_provider and active; if pr.id is null then raise exception 'Provider not found'; end if;
  select * into c from public.gst_api_connections where registration_id=r.id and service=pr.service and environment=pr.environment for update;
  if p_secret is null and (c.id is null or c.provider_id<>pr.id) then raise exception 'Enter the credentials'; end if;
  if c.id is null then insert into public.gst_api_connections(company_id,registration_id,provider_id,service,environment,saved_fields,updated_by) values (v,r.id,pr.id,pr.service,pr.environment,p_fields,public.gst_actor()) returning * into c;
  else update public.gst_api_connections set provider_id=pr.id, status='NOT_TESTED', active=false, last_error=null, tested_at=null, token_expires_at=null, saved_fields=case when p_secret is null then saved_fields else p_fields end, updated_by=public.gst_actor(), updated_at=now() where id=c.id; end if;
  if p_secret is not null then insert into public.gst_api_secrets(connection_id,credentials) values (c.id,p_secret) on conflict (connection_id) do update set credentials=excluded.credentials, token=null, updated_at=now(); end if;
  perform public.gst_audit(v,'credentials saved','CONNECTION',c.id::text,pr.service||' '||pr.environment,c.status,'NOT_TESTED',null,jsonb_build_object('provider',pr.name,'fields',p_fields));
  return c.id;
end $$;

create or replace function public.gst_switch_connection(p_id uuid, p_active boolean) returns void language plpgsql security definer set search_path = '' as $$
declare v uuid := public.gst_require_admin(); c public.gst_api_connections;
begin
  select * into c from public.gst_api_connections where id=p_id and company_id=v for update; if c.id is null then raise exception 'Connection not found'; end if;
  if p_active and c.status<>'CONNECTED' then raise exception 'Test the connection first: only a connection the provider has accepted can be used'; end if;
  if p_active then update public.gst_api_connections set active=false, updated_at=now() where registration_id=c.registration_id and service=c.service and active and id<>c.id; end if;
  update public.gst_api_connections set active=p_active, updated_by=public.gst_actor(), updated_at=now() where id=c.id;
  perform public.gst_audit(v,case when p_active then 'switched on' else 'switched off' end,'CONNECTION',c.id::text,c.service||' '||c.environment,null,null);
end $$;

-- Which service of a GSTIN is connected, for everyone who may see that GSTIN. No provider name, address or credential.
create or replace function public.gst_connection_status(p_registration uuid) returns jsonb language plpgsql stable security definer set search_path = '' as $$
begin
  if not exists (select 1 from public.gst_registrations where id=p_registration and company_id = any (public.erp_visible_company_ids())) then raise exception 'GST registration not found' using errcode='P0002'; end if;
  perform public.gst_check_scope(p_registration);
  return (select coalesce(jsonb_object_agg(service,environment),'{}') from public.gst_api_connections where registration_id=p_registration and active);
end $$;

-- A sandbox number is a test. It must not stop a real cancellation or the entry of the real e-way bill number.
do $$ declare d text; n text; x record; begin
  for x in select * from (values
    ('public.gst_cancel_document(uuid,text)','environment<>''MOCK''','environment not in (''MOCK'',''SANDBOX'')'),
    ('public.gst_challan_action(uuid,text,jsonb)','environment<>''MOCK''','environment not in (''MOCK'',''SANDBOX'')'),
    ('public.gst_eway_manual(uuid,text,jsonb)','if w.status not in (''Pending'',''Failed'') then','if w.status not in (''Pending'',''Failed'') and not (w.status=''Active'' and w.environment=''SANDBOX'') then')) v(f,a,b) loop
    d := pg_get_functiondef(x.f::regprocedure); if position(x.b in d)>0 then continue; end if;
    n := replace(d,x.a,x.b); if n=d then raise exception '% is not the version of 0002', x.f; end if; execute n;
  end loop;
end $$;

-- ==================================================================== for the gateway only (server key)
create or replace function public.gst_connection_secret(p_id uuid) returns jsonb language sql stable security definer set search_path = '' as $$
  select jsonb_build_object('credentials',s.credentials,'token',s.token,'token_expires_at',c.token_expires_at) from public.gst_api_secrets s join public.gst_api_connections c on c.id=s.connection_id where s.connection_id=p_id $$;

create or replace function public.gst_connection_token(p_id uuid, p_token text, p_expires timestamptz) returns void language plpgsql security definer set search_path = '' as $$
begin
  update public.gst_api_secrets set token=p_token, updated_at=now() where connection_id=p_id;
  -- a session that needs a person's OTP and has ended must not look connected
  update public.gst_api_connections c set token_expires_at=p_expires, status=case when p_token is null and p.auth->>'mode'='otp' then 'OTP_NEEDED' else c.status end from public.gst_api_providers p where c.id=p_id and p.id=c.provider_id;
end $$;

-- ==================================================================== provider gateway: begin (as the user) -> provider call -> finish (server key)
drop function if exists public.gst_api_begin(text,uuid,jsonb);
create or replace function public.gst_api_begin(p_op text, p_record uuid, p_args jsonb default '{}', p_mock boolean default false) returns jsonb language plpgsql security definer set search_path = '' as $$
declare v uuid; d public.gst_documents; w public.gst_eway_bills; rp public.gst_return_periods; pl jsonb; r public.gst_registrations; l public.gst_api_logs; k text; prev public.gst_api_logs; ei public.gst_einvoice_records;
  c public.gst_api_connections; pr public.gst_api_providers; env text; svc text; no text; irn text;
begin
  p_args := p_args - 'otp' - 'pan';                                              -- never stored, whoever sends them
  svc := case split_part(p_op,'.',1) when 'einvoice' then 'EINVOICE' when 'eway' then 'EWAY' when 'return' then 'RETURNS' when 'gstr2b' then 'RETURNS' end;
  -- 1. the record, the permission and the GSTIN
  if p_op like 'einvoice.%' then
    v := public.gst_require('gst-invoices','approve'); select * into d from public.gst_documents where id=p_record and company_id=v for update;
    if d.id is null then raise exception 'Document not found'; end if; select * into r from public.gst_registrations where id=d.registration_id; no := d.doc_no;
  elsif p_op like 'eway.%' then
    v := public.gst_require('gst-eway',case when p_op='eway.generate' then 'create' else 'edit' end); select * into w from public.gst_eway_bills where id=p_record and company_id=v for update;
    if w.id is null then raise exception 'E-way bill not found'; end if; select * into r from public.gst_registrations where id=w.registration_id; no := w.doc_no;
  elsif p_op like 'return.%' then
    v := public.gst_require('gst-returns','approve'); select * into rp from public.gst_return_periods where id=p_record and company_id=v for update;
    if rp.id is null then raise exception 'Return not found'; end if; select * into r from public.gst_registrations where id=rp.registration_id; no := rp.return_type||' '||to_char(rp.period_to,'MM/YYYY');
  elsif p_op='gstr2b.fetch' then
    v := public.gst_require('gst-recon','create'); r := public.gst_reg(p_record,v);
    if coalesce(p_args->>'period','') !~ '^\d{4}-\d{2}-01$' then raise exception 'Choose the month'; end if; no := 'GSTR-2B '||to_char((p_args->>'period')::date,'MM/YYYY');
  elsif p_op in ('connection.test','connection.otp','connection.verify') then
    v := public.gst_require_admin(); select * into c from public.gst_api_connections where id=p_record and company_id=v for update;
    if c.id is null then raise exception 'Connection not found'; end if; select * into r from public.gst_registrations where id=c.registration_id; svc := c.service; no := c.service||' '||c.environment;
  else raise exception 'Unknown operation %', p_op; end if;
  perform public.gst_check_scope(r.id);

  -- 2. the connection of this GSTIN
  if p_mock then env := 'MOCK';
  else
    if c.id is null then select * into c from public.gst_api_connections where registration_id=r.id and service=svc and active; end if;
    if c.id is null then raise exception 'NOT_CONNECTED: % is not connected for %. Export the JSON, use the government portal, and enter the result here.', case svc when 'EINVOICE' then 'E-invoicing' when 'EWAY' then 'The e-way bill service' else 'The GST returns service' end, r.gstin using errcode='P0002'; end if;
    select * into pr from public.gst_api_providers where id=c.provider_id; env := c.environment;
  end if;

  -- 3. is the action allowed now, and what is sent
  if p_op like 'einvoice.%' then
    select * into ei from public.gst_einvoice_records where document_id=p_record and status='Active' and environment=env and env<>'MOCK';
    if p_op='einvoice.generate' then
      if d.status not in ('E-Invoice Pending','Issued') then raise exception 'The document is %', d.status; end if;
      if ei.id is not null then raise exception 'The document already has an IRN'; end if;
      if env<>'MOCK' and exists (select 1 from public.gst_einvoice_records where document_id=p_record and environment=env) then raise exception 'The IRN of this number was cancelled; the number cannot be registered again'; end if;
      pl := public.gst_einvoice_payload(p_record);
    elsif p_op='einvoice.cancel' then
      if ei.id is null then raise exception 'There is no active IRN'; end if;
      if coalesce(btrim(p_args->>'reason'),'')='' then raise exception 'A reason is required'; end if;
      if now()>ei.ack_date+make_interval(hours=>public.gst_rule('einvoice_cancel_hours',current_date)::text::int) then raise exception 'The IRN cancellation window has passed: raise a credit note'; end if;
      if exists (select 1 from public.gst_eway_bills where document_id=p_record and status='Active' and environment in (env,'MANUAL')) then raise exception 'Cancel the e-way bill first'; end if;
      pl := jsonb_build_object('Irn',ei.irn,'CnlRsn',coalesce(p_args->>'code','2'),'CnlRem',p_args->>'reason');
    elsif p_op='einvoice.lookup' then pl := jsonb_build_object('doctype',d.doc_kind,'docnum',d.doc_no,'docdate',to_char(d.doc_date,'DD/MM/YYYY'));
    else raise exception 'Unknown operation'; end if;
  elsif p_op like 'eway.%' then
    if p_op='eway.generate' then
      -- a sandbox number is only a test: it does not stop the real one
      if w.status not in ('Pending','Failed') and not (w.status='Active' and w.environment='SANDBOX' and env='PRODUCTION') then raise exception 'The e-way bill is %', w.status; end if; pl := w.payload;
      select e.irn into irn from public.gst_einvoice_records e where e.document_id=w.document_id and e.status='Active' and e.environment=env and env<>'MOCK';
    elsif p_op='eway.lookup' then pl := jsonb_build_object('docType',w.payload->>'docType','docNo',w.doc_no);
    else
      if w.status<>'Active' or w.environment not in ('SANDBOX','PRODUCTION') then raise exception 'Only an e-way bill made through the provider can be changed there'; end if;
      if w.environment<>env then raise exception 'This e-way bill was made in % mode, but the connection is now in % mode', lower(w.environment), lower(env); end if;
      if coalesce(btrim(p_args->>'reason'),'')='' then raise exception 'A reason is required'; end if;
      if p_op='eway.cancel' and now()>w.ewb_date+make_interval(hours=>public.gst_rule('ewb_cancel_hours',current_date)::text::int) then raise exception 'The cancellation window has passed'; end if;
      if p_op='eway.extend' and abs(extract(epoch from now()-w.valid_upto))>3600*public.gst_rule('ewb_extend_window_hours',current_date)::text::int then raise exception 'Validity can only be extended close to its expiry'; end if;
      if p_op='eway.transporter' and coalesce(p_args->>'transporter_id','') !~ '^[0-9A-Z]{15}$' then raise exception 'Transporter ID must be 15 characters'; end if;
      if p_op not in ('eway.cancel','eway.extend','eway.vehicle','eway.transporter') then raise exception 'Unknown operation'; end if;
      pl := p_args||jsonb_build_object('ewbNo',w.ewb_no);
    end if;
  elsif p_op like 'return.%' then
    if rp.status='Filed' then raise exception 'The return is already filed'; end if;
    if p_op='return.submit' then
      if rp.status not in ('Approved','Submission Failed') or rp.approved_at is null then raise exception 'The return must be approved first'; end if;
      pl := jsonb_build_object('return_type',rp.return_type,'period',to_char(rp.period_to,'MMYYYY'),'data',rp.data);
    elsif p_op in ('return.status','return.otp','return.file') then
      -- in sandbox the return itself never moves on, so the filing steps can be practised from Approved
      if p_op<>'return.status' and rp.status<>'Awaiting Authentication' and not (env='SANDBOX' and rp.status='Approved') then raise exception 'The return is %: it can be filed when the GST system has accepted the data', lower(rp.status); end if;
      pl := jsonb_build_object('return_type',rp.return_type,'period',to_char(rp.period_to,'MMYYYY'));
      if p_op='return.file' then pl := pl||jsonb_build_object('data',rp.data); end if;
    else raise exception 'Unknown operation'; end if;
  elsif p_op='gstr2b.fetch' then pl := jsonb_build_object('gstin',r.gstin,'rtnprd',to_char((p_args->>'period')::date,'MMYYYY'));
  else pl := '{}'; end if;

  -- 4. one open request at a time. A question can be asked again; a registration or filing cannot.
  update public.gst_api_logs set status='FAILED', error_message='No answer was recorded', finished_at=now() where record_id=p_record and status='STARTED' and started_at<now()-interval '2 minutes' and operation in ('einvoice.lookup','eway.lookup','return.status','gstr2b.fetch','return.otp','connection.test','connection.otp','connection.verify');
  k := p_op||':'||env||':'||p_record::text;
  if p_op not in ('einvoice.generate','eway.generate','return.submit','return.file','einvoice.cancel','eway.cancel') then k := k||':'||gen_random_uuid()::text; end if;
  select * into prev from public.gst_api_logs where idempotency_key=k and status in ('STARTED','UNKNOWN','SUCCESS');
  if prev.id is not null then
    if (prev.status='SUCCESS' and env='MOCK')
      or (prev.status='SUCCESS' and p_op in ('return.submit','eway.generate','einvoice.cancel','eway.cancel'))                -- the record's own state, checked above, allows it
      or (p_op in ('einvoice.cancel','eway.cancel') and prev.started_at<now()-interval '2 minutes')                             -- cancelling twice changes nothing at the government system
      or (p_op='return.file' and env='SANDBOX' and prev.status='SUCCESS') then
      update public.gst_api_logs set status='RELEASED' where id=prev.id;
    else raise exception 'DUPLICATE_REQUEST: this was already sent (%). Check its status before sending again.', lower(prev.status); end if;
  end if;
  insert into public.gst_api_logs(company_id,registration_id,connection_id,operation,record_id,document_no,idempotency_key,request,environment,provider,created_by) values (v,r.id,c.id,p_op,p_record,no,k,pl,env,coalesce(pr.name,'mock'),public.gst_actor()) returning * into l;
  return jsonb_build_object('log_id',l.id,'correlation_id',l.correlation_id,'gstin',r.gstin,'payload',pl,'irn',irn,'environment',env,
    'connection',case when c.id is not null then jsonb_build_object('id',c.id,'registration_id',c.registration_id,'service',c.service,'environment',c.environment,'name',pr.name,'base_url',pr.base_url,'paths',pr.paths,'auth',pr.auth) end);
end $$;

create or replace function public.gst_api_finish(p_log uuid, p_status text, p_env text, p_provider text, p_result jsonb, p_response jsonb, p_code text default null, p_error text default null) returns void language plpgsql security definer set search_path = '' as $$
declare l public.gst_api_logs; d public.gst_documents; w public.gst_eway_bills; rp public.gst_return_periods; gen uuid; s text; st text := p_status; state text := p_result->>'state';
begin
  select * into l from public.gst_api_logs where id=p_log for update;
  if l.id is null or l.status not in ('STARTED','UNKNOWN') then raise exception 'Request is not open'; end if;
  if p_status not in ('SUCCESS','FAILED','UNKNOWN') then raise exception 'Bad status'; end if;
  if l.environment is not null and l.environment<>p_env then raise exception 'The answer is for another environment'; end if;
  -- A question without an answer is simply not answered: it must not hold the record.
  if p_status='UNKNOWN' and l.operation not in ('einvoice.generate','eway.generate','return.submit','return.file','einvoice.cancel','eway.cancel','eway.vehicle','eway.extend','eway.transporter') then st := 'FAILED'; end if;
  if l.operation='return.submit' and state='REJECTED' then st := 'FAILED'; end if;
  update public.gst_api_logs set status=st, environment=p_env, provider=p_provider, response=p_response, error_code=p_code, error_message=p_error, reference_no=coalesce(p_result->>'irn',p_result->>'ewb_no',p_result->>'arn',p_result->>'reference'), finished_at=now() where id=p_log;

  if l.operation like 'connection.%' then
    -- "Connected" only when the provider itself accepted the login
    update public.gst_api_connections set status=case when p_status='SUCCESS' and coalesce((p_result->>'authenticated')::boolean,false) then 'CONNECTED' when p_status='SUCCESS' then 'OTP_NEEDED' when l.operation='connection.verify' then 'OTP_NEEDED' else 'FAILED' end,
      tested_at=now(), last_error=case when p_status='SUCCESS' then null else coalesce(p_error,'No answer from the provider') end, updated_at=now() where id=l.record_id;
    -- switched off only when the login was refused; a short outage must not disconnect a working service
    if p_status='FAILED' and l.operation='connection.test' then update public.gst_api_connections set active=false where id=l.record_id; end if;
    perform public.gst_audit(l.company_id,l.operation||' '||lower(st),'CONNECTION',l.record_id::text,l.document_no,null,(select status from public.gst_api_connections where id=l.record_id),p_error); return;
  end if;
  if l.operation='gstr2b.fetch' then return; end if;

  -- a lookup settles an unanswered "generate": found -> treated as its success; not found -> it may be sent again
  if l.operation in ('einvoice.lookup','eway.lookup') and p_status='SUCCESS' then
    select id into gen from public.gst_api_logs where record_id=l.record_id and operation=replace(l.operation,'lookup','generate') and environment=p_env and status in ('STARTED','UNKNOWN') and started_at<now()-interval '1 minute';
    if gen is null then return; end if;
    if not coalesce((p_result->>'found')::boolean,false) then update public.gst_api_logs set status='RELEASED', finished_at=now() where id=gen; return; end if;
    update public.gst_api_logs set status='SUCCESS', reference_no=coalesce(p_result->>'irn',p_result->>'ewb_no'), finished_at=now() where id=gen; l.operation := replace(l.operation,'lookup','generate');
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
    end if;                                                                      -- a failure stays in the log and the audit history; the document stays pending
    update public.gst_documents set status=s, updated_at=now() where id=d.id;
    perform public.gst_audit(d.company_id,l.operation||' '||lower(p_status)||' ['||p_env||']',d.doc_kind,d.id::text,d.doc_no,d.status,s,p_error);
  elsif l.operation like 'eway.%' then
    select * into w from public.gst_eway_bills where id=l.record_id for update;
    if p_status='SUCCESS' then
      if l.operation='eway.generate' then update public.gst_eway_bills set status=case when p_env in ('PRODUCTION','SANDBOX') then 'Active' else 'Pending' end, environment=p_env, ewb_no=p_result->>'ewb_no', ewb_date=(p_result->>'ewb_date')::timestamptz, valid_upto=(p_result->>'valid_upto')::timestamptz, last_error=null, updated_at=now() where id=w.id;
      elsif l.operation='eway.cancel' then update public.gst_eway_bills set status='Cancelled', cancel_reason=l.request->>'reason', cancelled_at=now(), updated_at=now() where id=w.id;
      elsif l.operation='eway.vehicle' then update public.gst_eway_bills set transport=transport||jsonb_build_object('vehicle_no',l.request->>'vehicle_no'), valid_upto=coalesce((p_result->>'valid_upto')::timestamptz,valid_upto), last_error=null, history=history||jsonb_build_object('at',now(),'by',l.created_by,'action','vehicle','details',l.request), updated_at=now() where id=w.id;
      elsif l.operation='eway.transporter' then update public.gst_eway_bills set transport=transport||jsonb_build_object('transporter_id',l.request->>'transporter_id','transporter_name',l.request->>'transporter_name'), last_error=null, history=history||jsonb_build_object('at',now(),'by',l.created_by,'action','transporter','details',l.request), updated_at=now() where id=w.id;
      elsif l.operation='eway.extend' then update public.gst_eway_bills set valid_upto=(p_result->>'valid_upto')::timestamptz, last_error=null, history=history||jsonb_build_object('at',now(),'by',l.created_by,'action','extend','details',l.request), updated_at=now() where id=w.id; end if;
    elsif st='FAILED' then update public.gst_eway_bills set status=case when l.operation='eway.generate' and status<>'Active' then 'Failed' else status end, last_error=p_error, updated_at=now() where id=w.id;
    else update public.gst_eway_bills set last_error='No answer from the provider: check the status before sending again', updated_at=now() where id=w.id; end if;
    perform public.gst_audit(w.company_id,l.operation||' '||lower(p_status)||' ['||p_env||']','EWB',w.id::text,coalesce(p_result->>'ewb_no',w.doc_no),w.status,(select status from public.gst_eway_bills where id=w.id),p_error);
  elsif l.operation like 'return.%' then
    select * into rp from public.gst_return_periods where id=l.record_id for update; s := rp.status;
    if p_env='PRODUCTION' and l.operation<>'return.otp' and rp.status<>'Filed' then
      s := case
        when p_status='SUCCESS' and state='FILED' and coalesce(p_result->>'arn','')<>'' then 'Filed'                       -- the only way to Filed: an ARN from the provider
        when p_status='SUCCESS' and state='READY' then 'Awaiting Authentication'
        when p_status='SUCCESS' and state='REJECTED' then 'Submission Failed'
        when p_status='SUCCESS' and l.operation='return.file' then 'Pending Response'
        when p_status='SUCCESS' and l.operation='return.submit' then 'Processing'
        when p_status='SUCCESS' and state='PROCESSING' and rp.status in ('Submitted','Processing','Pending Response') then rp.status
        when p_status='UNKNOWN' and l.operation in ('return.submit','return.file') then 'Pending Response'
        when p_status='FAILED' and l.operation='return.submit' then 'Submission Failed' else rp.status end;
      update public.gst_return_periods set status=s, arn=case when s='Filed' then p_result->>'arn' else arn end, filed_at=case when s='Filed' then coalesce((p_result->>'filed_at')::timestamptz,now()) end, filed_via=case when s='Filed' then 'PRODUCTION' end,
        filed_by=case when s='Filed' then l.created_by end, provider_response=coalesce(p_response,provider_response), updated_at=now() where id=l.record_id;
      -- what the status answer says about earlier requests that got no answer
      if l.operation='return.status' and p_status='SUCCESS' then update public.gst_api_logs set status=case when state='FILED' or (operation='return.submit' and state in ('READY','PROCESSING')) then 'SUCCESS' else 'RELEASED' end, finished_at=now()
        where record_id=l.record_id and environment=p_env and status in ('STARTED','UNKNOWN') and operation in ('return.submit','return.file') and started_at<now()-interval '1 minute' and (state<>'PROCESSING' or operation='return.submit'); end if;
    end if;
    perform public.gst_audit(l.company_id,l.operation||' '||lower(st)||' ['||p_env||']','RETURN',l.record_id::text,l.document_no,rp.status,s,p_error);
  end if;
end $$;

-- ==================================================================== returns: the new statuses
create or replace function public.gst_period_filed(p_reg uuid, p_date date) returns boolean language sql stable security definer set search_path = '' as $$
  select exists (select 1 from public.gst_return_periods where registration_id=p_reg and return_type='GSTR1' and status in ('Filed','Submitted','Processing','Awaiting Authentication','Pending Response') and p_date between period_from and period_to) $$;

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
    if p.status not in ('Under Review','Approved','Submission Failed','Awaiting Authentication') then raise exception 'The return is %', lower(p.status); end if;
    if exists (select 1 from public.gst_api_logs where record_id=p_id and operation='return.file' and environment='PRODUCTION' and status in ('STARTED','UNKNOWN')) then raise exception 'A filing request has no answer yet: check its status first'; end if;
    if coalesce(btrim(a->>'reason'),'')='' then raise exception 'A reason is required'; end if; s := 'Draft';
  elsif p_action='record_filed' then               -- filed by a person on the GST portal; the ARN is the proof
    if p.status not in ('Approved','Submitted','Processing','Awaiting Authentication','Pending Response') then raise exception 'Only an approved return can be recorded as filed'; end if;
    if upper(coalesce(a->>'arn','')) !~ '^[A-Z]{2}[0-9]{12}[A-Z0-9]$' then raise exception 'Enter the 15-character ARN from the GST portal'; end if;
    if nullif(a->>'filed_at','') is null or (a->>'filed_at')::date>public.erp_today(v) or (a->>'filed_at')::date<=p.period_from then raise exception 'Enter the date of filing'; end if;
    s := 'Filed';
  else raise exception 'Unknown action %', p_action; end if;
  update public.gst_return_periods set status=s, validation=c, approved_by=case when s='Approved' then public.gst_actor() when s='Filed' then approved_by end, approved_at=case when s='Approved' then now() when s='Filed' then approved_at end,
    arn=case when s='Filed' then upper(a->>'arn') end, filed_at=case when s='Filed' then (a->>'filed_at')::timestamptz end, filed_via=case when s='Filed' then 'MANUAL' end, filed_by=case when s='Filed' then public.gst_actor() end, updated_at=now() where id=p_id;
  perform public.gst_audit(v,replace(p_action,'_',' '),'RETURN',p_id::text,p.return_type||' '||to_char(p.period_to,'MM/YYYY'),p.status,s,a->>'reason',case when s='Filed' then a end);
  return s;
end $$;

-- ==================================================================== who may call what
do $$ declare f record; users text[] := array['gst_reg_scope','gst_connection_status','gst_einvoice_payload','gst_eway_check','gst_save_user_registrations','gst_save_place','gst_save_provider','gst_save_connection','gst_switch_connection','gst_api_begin','gst_return_action'];
  internal text[] := array['gst_check_scope','gst_guard_scope','gst_einvoice_payload_core','gst_eway_check_core','gst_eway_payload_core','gst_eway_payload','gst_audit_stamp','gst_require_admin','gst_period_filed'];
  server text[] := array['gst_connection_secret','gst_connection_token','gst_api_finish'];
begin
  for f in select p.oid::regprocedure sig, p.proname from pg_proc p where p.pronamespace='public'::regnamespace and p.proname = any (users||internal||server) loop
    execute format('revoke all on function %s from public, anon, authenticated, service_role', f.sig);
    if f.proname=any(users) then execute format('grant execute on function %s to authenticated', f.sig); end if;
    if f.proname=any(server) then execute format('grant execute on function %s to service_role', f.sig); end if;
  end loop;
end $$;
notify pgrst, 'reload schema';
commit;
