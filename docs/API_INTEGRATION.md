# GST provider connection

**Status: ready to connect, not connected.** No provider account exists yet, so nothing has been sent to the IRP, the e-way bill system or GSTN. Invoices, challans, return preparation, exports and manual entry work without a provider.

## How it works

1. The browser calls the edge function `gst-gateway` with an operation and a record.
2. `gst_api_begin` runs as the signed-in user. It checks permission and status, refuses duplicates and builds the data from the database. The browser cannot supply the figures.
3. The adapter calls the provider once, with a time limit and a correlation ID.
4. `gst_api_finish` stores the result. A lost or unclear answer is stored as UNKNOWN and is never repeated automatically; "Check status" settles it.

`adapters.ts` contains the three interfaces (`InvoiceRegistrationAdapter`, `EWayBillAdapter`, `GSTProviderAdapter`) and one implementation for providers with a JSON API that uses the government field names. **The field names, paths and error codes must be checked against the chosen provider's documentation in its sandbox.** A provider with another format, or one that expects encryption or a separate login step, needs its own adapter in that file.

## Deploy

```
supabase functions deploy gst-gateway --no-verify-jwt --project-ref <ref>
supabase secrets set NAME=value --project-ref <ref>
```

`--no-verify-jwt` lets the browser's preflight request through; the function itself refuses every call without a valid ERP login.

## Secret names

| Name | Meaning |
| --- | --- |
| `GST_PROVIDER_MODE` | `sandbox`, `production` or `mock` |
| `GST_ALLOW_MOCK` | Must be `true` for mock mode. Never set it on the live project |
| `GST_PROVIDER_NAME` | Name shown in the log |
| `GST_ALLOWED_ORIGINS` | Addresses of this application, separated by commas |
| `GST_TIMEOUT_MS` | Optional, default 25000 |
| `GST_IRP_BASE_URL`, `GST_IRP_CLIENT_ID`, `GST_IRP_CLIENT_SECRET` | E-invoice |
| `GST_EWB_BASE_URL`, `GST_EWB_CLIENT_ID`, `GST_EWB_CLIENT_SECRET` | E-way bill |
| `GST_GSP_BASE_URL`, `GST_GSP_CLIENT_ID`, `GST_GSP_CLIENT_SECRET` | Returns |
| `GST_IRP_PATH_GENERATE`, `_CANCEL`, `_LOOKUP` | Endpoint paths |
| `GST_EWB_PATH_GENERATE`, `_CANCEL`, `_EXTEND`, `_VEHICLE`, `_LOOKUP` | Endpoint paths |
| `GST_GSP_PATH_SUBMIT`, `_STATUS` | Endpoint paths |
| `GST_IRP_USERNAME_<GSTIN>`, `GST_IRP_PASSWORD_<GSTIN>` (same for `GST_EWB`, `GST_GSP`) | API user of a GSTIN, if the provider needs it. Not the portal login |
| `GST_IRP_NOT_FOUND_CODES`, `GST_EWB_NOT_FOUND_CODES` | Error codes that mean "does not exist". Confirm them with the provider: a wrong code could allow a second submission |

Supabase supplies `SUPABASE_URL`, `SUPABASE_ANON_KEY` and `SUPABASE_SERVICE_ROLE_KEY` itself.

## Go-live order

Mock on a test project, then the provider's sandbox, then production for one GSTIN. Sandbox numbers are marked as not valid and never change a document to "IRN Generated" or a return to "Filed".
