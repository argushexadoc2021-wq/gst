# GST provider connection

**Status: built, not connected.** The code has only been tested against a simulated provider. No real provider, sandbox or government system has ever been called. Do not treat any service as working until it has been tested with the chosen provider.

## How it works

1. The browser calls the edge function `gst-gateway` with an operation and a record.
2. `gst_api_begin` runs as the signed-in user. It checks the permission, the GSTIN and the status, finds the connection of that GSTIN, refuses duplicates and builds the data. The browser cannot supply the figures.
3. The adapter logs in if needed and calls the provider, with a time limit and a request ID.
4. `gst_api_finish` stores the result. A lost answer to a registration or filing is stored as "No clear answer" and is never sent again automatically. "Check status" settles it.

Only questions (status, lookup, GSTR-2B) are repeated automatically, at most twice.

| Part | Where |
| --- | --- |
| Provider profile: addresses, paths, login format. No secrets | Table `gst_api_providers`, changed by a Super Admin only |
| Credentials per GSTIN, service and environment | Table `gst_api_secrets`, encrypted (AES-256-GCM). The key is only in the edge function |
| Connection status | Table `gst_api_connections` |
| Request history | Table `gst_api_logs`, with secrets masked. OTPs and PANs are never stored |

## Server set-up

Make a key once and keep a copy in a password manager. Without it the saved credentials cannot be read and must be entered again.

```
node -e "console.log(require('crypto').randomBytes(32).toString('base64'))"
npx supabase login
npx supabase secrets set GST_CREDENTIALS_KEY=<key> GST_ALLOWED_ORIGINS=<address of the web application> --project-ref <ref>
npx supabase functions deploy gst-gateway --no-verify-jwt --project-ref <ref>
```

`--no-verify-jwt` lets the browser's preflight request through; the function itself refuses every call without a valid ERP login.

| Secret | Meaning |
| --- | --- |
| `GST_CREDENTIALS_KEY` | Required. 32 random bytes in base64 |
| `GST_ALLOWED_ORIGINS` | Addresses of this application, separated by commas |
| `GST_TIMEOUT_MS` | Optional, default 25000 |
| `GST_PROVIDER_MODE=mock` with `GST_ALLOW_MOCK=true` | Development only: invented numbers starting with MOCK-. Never set on the live project |

Provider credentials are not server secrets any more. They are entered in Company & GST Settings > GST portal connection.

## Provider profile

One profile per service (e-invoice, e-way bill, returns) and environment. Take all values from the provider's documentation.

Login types:

- **Username and password**: the Login path returns a token.
- **Taxpayer OTP**: "Request OTP" sends an OTP to the taxpayer, then the Login path exchanges it for a session. Usual for returns.
- **Keys only**: no token. The Check path must be one that fails with wrong credentials, because Test connection relies on it.

Login format (JSON, all optional). Texts may contain `{client_id}`, `{client_secret}`, `{username}`, `{password}`, `{gstin}`, `{otp}`:

```json
{
  "headers": { "client-id": "{client_id}", "client-secret": "{client_secret}", "gstin": "{gstin}" },
  "login": { "username": "{username}", "password": "{password}" },
  "request_otp": { "username": "{username}" },
  "verify": { "username": "{username}", "otp": "{otp}" },
  "token_field": "Data.AuthToken", "expiry_field": "Data.TokenExpiry", "token_minutes": 330,
  "token_header": "authtoken", "token_prefix": "",
  "not_found_codes": "2148,2283"
}
```

`not_found_codes` are the error codes that mean "does not exist". Confirm them with the provider: a wrong code could allow a second registration.

The adapter sends POST requests in JSON with the government field names. A provider that uses GET, another format, or its own encryption needs a separate adapter in `adapters.ts`. The return upload in particular differs between providers.

## Go-live order for each GSTIN

1. Contract with a provider, sandbox credentials, provider profile.
2. Set up the sandbox, Test connection, Use for tests. Test IRN generation, cancellation and lookup; e-way bill generation, vehicle, transporter, extension and cancellation; GSTR-1, GSTR-3B and GSTR-2B.
3. Compare the submitted figures with the GST portal's own preview.
4. Production approval by the provider and API access on the government portals.
5. Production credentials, Test connection, Use for real. Start with one invoice.

Sandbox numbers are marked as tests. They never change a document to "IRN Generated" or a return to "Filed".

## Not supported through the provider

- Paying tax, setting off credit (GSTR-3B) and PMT-06: do this on the GST portal.
- Filing with a digital signature (DSC): file on the portal and record the ARN.
- Automatic background sending: every request is started by a person. Unanswered requests are listed in the request history.
