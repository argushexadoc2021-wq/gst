# Deployment

Do the database steps on a copy of the project first if you have one.

## 1. Back up

Supabase dashboard > Database > Backups: confirm that a current backup exists, or take one with `pg_dump`.

## 2. Create the GST tables

In the Supabase SQL editor of the CNCFORGE project, run these files one at a time, in this order:

1. `supabase/migrations/0001_gst_schema.sql`
2. `supabase/migrations/0002_gst_functions.sql`
3. `supabase/migrations/0003_gst_rules_seed.sql`
4. `supabase/migrations/0004_gst_connections.sql`

If 0001-0003 were run earlier, run only 0004. Do it before publishing the matching web application. Publishing first is not harmful: the connection screen then asks for 0004 and the rest works as before.

Each file is one transaction: after an error nothing of that file is kept. Do not use `supabase db push`, because the migration history belongs to the ERP repository.

Check the result:

```sql
select count(*) from pg_tables where schemaname='public' and tablename like 'gst\_%';   -- 22
select count(*) from gst_rules;                                                         -- more than 0
```

## 3. Allow the login

Supabase dashboard > Authentication > URL Configuration > Redirect URLs: add the address of this application (and `http://localhost:5180/` for local use). Do not change the Site URL; the ERP uses it. Users sign in with the Google account they use in the ERP.

## 4. Host the web application

Any static host works; `vercel.json` is included.

- Build command `npm run build`, output folder `dist`
- Environment variables: `VITE_SUPABASE_URL`, `VITE_SUPABASE_ANON_KEY` (publishable key only), `VITE_GST_GATEWAY_FUNCTION` (`gst-gateway`)

## 5. First use, for each company

1. A Company Admin opens Company & GST Settings and adds the GST registration. City, PIN code and turnover are needed for e-invoices and e-way bills.
2. Add the HSN tax rates.
3. Have a GST professional review Statutory rules.
4. Set GST permissions for normal users. They have none at the start.
5. In GST Invoices, select the ERP invoices of the current period and press Prepare. Correct the ones marked "to fix".

## 6. GST provider (optional)

See [API_INTEGRATION.md](API_INTEGRATION.md). Without a provider use the JSON exports on the government portals, then enter the e-way bill numbers and ARNs in the application. An IRN can be stored only through a provider.

## Rollback

- Web application: publish the previous version, or take it offline. The ERP does not depend on it.
- Database: `supabase/rollback.sql` removes only `gst_` objects. It destroys all records made in this application, so it refuses to run when issued documents or filed returns exist. Invoices and challans already written to the ERP stay in the ERP.
