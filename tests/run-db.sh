#!/usr/bin/env bash
# Migrates one local template (only when a migration changed), clones it per section and runs the sections in parallel.
# Needs a local PostgreSQL with a database called "erp" holding the CNCFORGE schema (docs/TESTING.md).
export PGCLIENTENCODING=UTF8; P="${PSQL:-psql}"; PORT="${PGPORT:-55439}"; L="$(mktemp -d)"; q() { "$P" -h 127.0.0.1 -p $PORT -U postgres -q "$@" 2>&1 | grep -v NOTICE; }
H=$(cat supabase/migrations/*.sql | sha1sum | cut -c1-12); T="gst_tpl_$H"
if [ "$("$P" -h 127.0.0.1 -p $PORT -U postgres -Atc "select datistemplate from pg_database where datname='$T'")" != "t" ]; then
  q -c "drop database if exists $T" -c "create database $T template erp strategy file_copy"
  for f in supabase/migrations/*.sql; do "$P" -h 127.0.0.1 -p $PORT -U postgres -d $T -q -v ON_ERROR_STOP=1 -f "$f" >"$L/mig" 2>&1 || { grep -m3 ERROR "$L/mig"; exit 1; }; done
  q -c "alter database $T is_template true"
fi
run() { q -c "drop database if exists gst_t$1" -c "create database gst_t$1 template $T strategy file_copy"
  TEST_DATABASE_URL="postgres://postgres@127.0.0.1:$PORT/gst_t$1" NO_COLOR=1 npx vitest run tests/db.test.ts -t "GST database $2" >"$L/$1" 2>&1; }
i=0; pids=(); for s in access invoices challans "e-way" purchases connections; do i=$((i+1)); run $i "$s" & pids+=($!); done
# the browser's calculation against the SQL one, and the rollback on a clone that must leave the CNCFORGE schema exactly as it was
par() { q -c "drop database if exists gst_t8" -c "create database gst_t8 template $T strategy file_copy"; TEST_DATABASE_URL="postgres://postgres@127.0.0.1:$PORT/gst_t8" NO_COLOR=1 npx vitest run tests/engine.test.ts >"$L/8" 2>&1; }
shape() { "$P" -h 127.0.0.1 -p $PORT -U postgres -d $1 -Atc "select 'c',table_name,column_name,data_type from information_schema.columns where table_schema='public' union all select 'f',p.oid::regprocedure::text,md5(p.prosrc),'' from pg_proc p where pronamespace='public'::regnamespace union all select 'p',tablename,policyname,coalesce(qual,'')||coalesce(with_check,'') from pg_policies where schemaname='public' union all select 't',tgrelid::regclass::text,tgname,'' from pg_trigger where not tgisinternal order by 1,2,3,4"; }
back() { q -c "drop database if exists gst_t7" -c "create database gst_t7 template $T strategy file_copy"; "$P" -h 127.0.0.1 -p $PORT -U postgres -d gst_t7 -q -v ON_ERROR_STOP=1 -f supabase/rollback.sql >"$L/7r" 2>&1 || { echo "× rollback failed: $(grep -m1 ERROR "$L/7r")" >"$L/7"; return 1; }
  shape erp >"$L/a"; shape gst_t7 >"$L/b"; if cmp -s "$L/a" "$L/b"; then echo "Tests  rollback leaves the ERP schema identical ($(wc -l <"$L/a") objects compared)" >"$L/7"; else { echo "× rollback differs"; diff "$L/a" "$L/b" | head -5; } >"$L/7"; return 1; fi; }
par & pids+=($!); back & pids+=($!)
rc=0; for p in "${pids[@]}"; do wait $p || rc=1; done
for n in 1 2 3 4 5 6 7 8; do grep -E "×|→|Tests |Error:" "$L/$n" | cut -c1-240 | head -25; done; exit $rc
