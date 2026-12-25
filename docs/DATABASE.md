# Database

All objects start with `gst_`. No ERP table, column, function, trigger or policy is altered.

| Table | Content |
| --- | --- |
| `gst_registrations` | GSTINs of a company, filing frequency, number prefixes |
| `gst_rules` | Statutory limits with effective dates, shared by all companies |
| `gst_tax_configurations` | GST rate per HSN with effective dates |
| `gst_number_series` | Last number per registration, year and document type |
| `gst_documents`, `gst_document_items` | Invoices, credit notes, debit notes |
| `gst_einvoice_records` | IRN, acknowledgement, signed QR |
| `gst_challans` | Delivery challans |
| `gst_eway_bills` | E-way bills and their history |
| `gst_purchases` | Purchase register |
| `gst_reconciliation_imports`, `gst_reconciliation_entries` | GSTR-2B and the comparison |
| `gst_return_periods`, `gst_amendments` | GSTR-1 and GSTR-3B, amendments |
| `gst_user_permissions` | View, create, edit, approve, export per module |
| `gst_user_registrations` | GSTINs a normal user is limited to. No rows: all GSTINs of the company |
| `gst_places` | Other places of business of a GSTIN |
| `gst_api_providers`, `gst_api_connections`, `gst_api_secrets` | Provider profiles, connection per GSTIN, encrypted credentials |
| `gst_api_logs`, `gst_audit_logs` | Provider requests, audit history |

## Access

- Every table has row level security with the ERP's own rule, `company_id = any(erp_visible_company_ids())`, plus the view permission of its module.
- Signed-in users can only read tables. Every change goes through a function that checks the user, the company, the permission and the current status. Anonymous access is refused.
- Super Admin and Company Admin have all GST rights in their companies. Support can only view. Normal users have the rights that were given to them.
- A user limited to some GSTINs can neither read nor change records of the others. The limit is checked by row level security and by a trigger on every table.
- A user belongs to one company, as in the ERP. Only Super Admin and Support can switch between companies.
- No user can read `gst_api_secrets`, and its content is encrypted.
- Issuing an invoice and dispatching against a sales order also need the matching ERP permission.
- `gst_api_finish`, which stores IRNs and acknowledgements from a provider, and the functions that read credentials can be called only with the server key.

## Safety rules enforced by the database

- Issued documents, filed returns and the audit history are locked for every role, the server key included.
- "Filed" needs an ARN, a filing time and a source.
- A mock IRN or e-way bill number must start with `MOCK-`.
- One ERP invoice links to one GST document; one document has one live e-way bill; numbers are unique per registration and year.
- A connection can be used only after the provider accepted a login, and one environment at a time per service.
- A second identical request to a provider is refused while the first is open or successful.
- Linked ERP rows must belong to the same company.
