-- Removes ONLY the gst_* objects. DESTROYS every GST record made in this application: export first.
-- Refuses to run while issued documents or filed returns exist. ERP tables and data are not touched.
begin;
do $$ begin
  if exists (select 1 from public.gst_documents where issued_at is not null) or exists (select 1 from public.gst_return_periods where status='Filed') then raise exception 'Issued documents or filed returns exist: rollback refused'; end if;
end $$;
do $$ declare r record; begin
  for r in select tablename from pg_tables where schemaname='public' and tablename like 'gst\_%' loop execute format('drop table public.%I cascade', r.tablename); end loop;
  for r in select p.oid::regprocedure sig from pg_proc p join pg_namespace n on n.oid=p.pronamespace where n.nspname='public' and p.proname like 'gst\_%' loop execute format('drop function if exists %s cascade', r.sig); end loop;
end $$;
commit;
