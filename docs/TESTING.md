# Testing

| Command | Covers |
| --- | --- |
| `npm run typecheck` | Types |
| `npm test` | Calculation, GSTR-2B files, exports, PDFs, provider gateway |
| `bash tests/run-db.sh` | The migrations on a local copy of the ERP schema: access, invoices, challans and stock, e-way bills, purchases, returns, provider connections, access per GSTIN, browser/database calculation, rollback |

The database tests refuse any address that is not local.

## Local database for the tests

1. Start a local PostgreSQL 17 on port 55439 with the user `postgres`.
2. Create the database `erp` with the roles `anon`, `authenticated` and `service_role`, and simple `auth` and `storage` schemas (`auth.users`, `auth.identities`, `auth.uid()`, `auth.jwt()`).
3. Run the ERP migrations on it in order. In the copy, make `cnc_invoices.id` a `uuid`, as it is in the live database.
4. Run `PSQL=/path/to/psql bash tests/run-db.sh`.

## Not tested

- The migrations on the live database, and Google login on the final address
- Any real provider, sandbox or government system
- Upload of the exported JSON to the GST offline tools and portals
- The edge function on Supabase itself; its logic is tested with a simulated provider
