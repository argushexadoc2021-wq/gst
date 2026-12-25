# ARGUS GST & Logistics

GST invoices, GST returns, delivery challans and e-way bills on the existing CNCFORGE Supabase database. It is a separate web application; the ERP's code, tables and policies are not changed.

| Document | Content |
| --- | --- |
| [docs/DEPLOYMENT.md](docs/DEPLOYMENT.md) | Backup, database setup, login, hosting, first use, rollback |
| [docs/AUDIT_REPORT.md](docs/AUDIT_REPORT.md) | What exists in the ERP, how it is reused, data problems to fix |
| [docs/DATABASE.md](docs/DATABASE.md) | New tables, permissions, row level security, locking |
| [docs/API_INTEGRATION.md](docs/API_INTEGRATION.md) | GST provider connection and the names of its secrets |
| [docs/TESTING.md](docs/TESTING.md) | Tests, results and what is not tested |

## Run locally

1. `npm install`
2. Copy `.env.example` to `.env.local` and fill in the URL and the publishable key of the CNCFORGE project.
3. `npm run dev`, then open http://localhost:5180

`npm run build` makes the production files. `npm test` runs the tests that need no database.

## Pages

Dashboard, GST Invoices, GST Returns, Delivery Challans, E-Way Bills, Reconciliation, Reports (10), Company & GST Settings, Users & Permissions, Audit History.

## Source

- `src/pages`, `src/components`, `src/layouts`: screens
- `src/services`: database access; `erp.ts` holds every read of an ERP table and never writes
- `src/utils`: calculation preview, PDF, exports, GSTR-2B files
- `supabase/migrations`: tables and functions. Tax calculation, numbering, permissions and status changes are decided here.
- `supabase/functions/gst-gateway`: connection to a GST provider
