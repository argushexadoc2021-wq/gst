import { httpProvider, mask, mockProvider, NotConfigured, type Connection, type Ctx, type Json, type Outcome, type Provider } from './adapters.ts';
import { goodKey, open, seal } from './vault.ts';
export type Get = (name: string) => string | undefined;
export interface Db { rpc(fn: string, args: Json): Promise<{ data: any; error: { message: string; code?: string } | null }> }
export interface Deps { get: Get; asUser: (jwt: string) => Db; service: () => Db; fetcher?: typeof fetch; wait?: (ms: number) => Promise<unknown> }
class Refused extends Error { constructor(m: string, public status = 400) { super(m); } }
type Run = (c: Ctx, x: Json) => Promise<Outcome>;
const OPS: Record<string, (p: Provider) => Run> = { 'connection.test': (p) => p.connection.test, 'connection.otp': (p) => p.connection.otp, 'connection.verify': (p) => p.connection.verify, 'einvoice.generate': (p) => p.einvoice.generate, 'einvoice.cancel': (p) => p.einvoice.cancel, 'einvoice.lookup': (p) => p.einvoice.lookup, 'eway.generate': (p) => p.eway.generate, 'eway.cancel': (p) => p.eway.cancel, 'eway.extend': (p) => p.eway.extend, 'eway.vehicle': (p) => p.eway.vehicle, 'eway.transporter': (p) => p.eway.transporter, 'eway.lookup': (p) => p.eway.lookup, 'return.submit': (p) => p.returns.submit, 'return.status': (p) => p.returns.status, 'return.otp': (p) => p.returns.otp, 'return.file': (p) => p.returns.file, 'gstr2b.fetch': (p) => p.returns.gstr2b };
const FIELDS = ['client_id', 'client_secret', 'username', 'password'];
const owner = (registration: string, service: string, environment: string) => `${registration}:${service}:${environment}`;
const NO_KEY = 'The server has no encryption key yet: set the secret GST_CREDENTIALS_KEY (docs/API_INTEGRATION.md)';
const STATE: Record<string, string> = { READY: 'The GST system accepted the data. It is not filed yet: the signatory must confirm with an OTP', REJECTED: 'The GST system found errors in the data. See the request history', PROCESSING: 'Sent. Not filed until an ARN is returned: check the status in a few minutes' };
const refuse = (e: { message: string; code?: string }) => { const m = e.message.replace(/^(DUPLICATE_REQUEST|NOT_CONNECTED): /, ''); return new Refused(m, e.code === '42501' ? 403 : /^NOT_CONNECTED/.test(e.message) ? 503 : 409); };

export async function handle(req: { jwt: string; body: any }, d: Deps): Promise<{ status: number; body: Json }> {
  try {
    if (!req.jwt) throw new Refused('Sign in first', 401); const user = d.asUser(req.jwt); const op = String(req.body?.op ?? ''), key = d.get('GST_CREDENTIALS_KEY');
    const mock = (d.get('GST_PROVIDER_MODE') ?? '').toLowerCase() === 'mock'; if (mock && d.get('GST_ALLOW_MOCK') !== 'true') throw new NotConfigured('Mock mode is switched off on this server');
    if (op === 'health') {
      const { data, error } = await user.rpc('gst_my_permissions', {}); if (error) throw new Refused(error.message, 401); if (!data?.['gst-settings']?.view) throw new Refused('You do not have access to this', 403);
      return { status: 200, body: { ready: goodKey(key), mock, message: goodKey(key) ? '' : NO_KEY } };
    }
    if (op === 'connection.save') {
      if (!goodKey(key)) throw new NotConfigured(NO_KEY); const b = req.body; const given = Object.fromEntries(FIELDS.map((f) => [f, String(b.credentials?.[f] ?? '').trim()] as [string, string]).filter(([, v]) => v)); const fields = Object.keys(given);
      if (Object.values(given).some((v) => v.length > 2000)) throw new Refused('A credential is too long');
      const sealed = fields.length ? await seal(key!, owner(String(b.registration_id), String(b.service), String(b.environment)), JSON.stringify(given)) : null;
      const r = await user.rpc('gst_save_connection', { p_registration: b.registration_id, p_provider: b.provider_id, p_secret: sealed, p_fields: fields }); if (r.error) throw refuse(r.error);
      return { status: 200, body: { id: r.data, message: 'Saved, encrypted. Test the connection next' } };
    }
    const pick = Object.hasOwn(OPS, op) ? OPS[op] : undefined; if (!pick) throw new Refused('Unknown operation');
    // Checked before the request is opened, so a missing setting never blocks the document.
    if (!mock && !goodKey(key)) throw new NotConfigured(NO_KEY);
    const { otp: rawOtp, pan: rawPan, ...args } = (req.body.args ?? {}) as Record<string, any>; const otp = rawOtp === undefined ? undefined : String(rawOtp).trim(), pan = rawPan === undefined ? undefined : String(rawPan).trim().toUpperCase();
    if (['connection.verify', 'return.file'].includes(op) && !/^[0-9A-Za-z]{4,10}$/.test(otp ?? '')) throw new Refused('Enter the OTP');
    if (['return.otp', 'return.file'].includes(op) && !/^[A-Z]{5}\d{4}[A-Z]$/.test(pan ?? '')) throw new Refused('Enter the PAN of the authorised signatory');
    // The database decides, as this user, whether the action is allowed, and builds the data. The browser cannot supply either.
    const b = await user.rpc('gst_api_begin', { p_op: op, p_record: req.body.record_id, p_args: args, p_mock: mock }); if (b.error) throw refuse(b.error);
    const ctx: Ctx = { gstin: b.data.gstin, correlationId: b.data.correlation_id, irn: b.data.irn ?? undefined, otp, pan }, k = b.data.connection; let p: Provider | undefined, o: Outcome, sent = false; const fetcher = ((u: any, i: any) => { sent = true; return (d.fetcher ?? fetch)(u, i); }) as typeof fetch;
    try {
      if (mock) p = mockProvider();
      else {
        const s = await d.service().rpc('gst_connection_secret', { p_id: k.id }); if (s.error || !s.data?.credentials) throw new NotConfigured('The credentials of this connection are missing: enter them again');
        const own = owner(k.registration_id, k.service, k.environment); let credentials: Record<string, string>, token: string | undefined;
        try { credentials = JSON.parse(await open(key!, own, s.data.credentials)); token = s.data.token ? await open(key!, own, s.data.token) : undefined; } catch { throw new NotConfigured('The saved credentials cannot be read with the present server key: enter them again'); }
        const c: Connection = { name: k.name, environment: k.environment, service: k.service, base_url: k.base_url, paths: k.paths ?? {}, auth: k.auth ?? {}, credentials, token, token_expires_at: s.data.token_expires_at };
        p = httpProvider(c, { fetcher, wait: d.wait, timeout: Number(d.get('GST_TIMEOUT_MS')) || undefined, saveToken: async (t, until) => { const r = await d.service().rpc('gst_connection_token', { p_id: k.id, p_token: t === null ? null : await seal(key!, own, t), p_expires: until }); if (r.error) console.error('gst_connection_token failed', ctx.correlationId); } });
      }
      o = await pick(p)(ctx, b.data.payload);
    } catch (e) { o = e instanceof NotConfigured ? { status: 'FAILED', code: 'CONFIG', error: e.message } : { status: sent ? 'UNKNOWN' : 'FAILED', error: sent ? 'Unexpected gateway error' : 'The request could not be prepared. Nothing was sent' }; }
    const env = b.data.environment as string, r = o.result ?? {}; const fetched = op === 'gstr2b.fetch';
    // A login answer holds the token, and a GSTR-2B is stored when it is imported: neither goes into the log.
    const f = await d.service().rpc('gst_api_finish', { p_log: b.data.log_id, p_status: o.status, p_env: env, p_provider: p?.name ?? k?.name ?? 'none', p_result: fetched ? {} : r, p_response: op.startsWith('connection.') || fetched ? null : mask(o.raw ?? null), p_code: o.code ?? null, p_error: o.error ?? null });
    if (f.error) { console.error('gst_api_finish failed', b.data.correlation_id, f.error.message); throw new Refused(`The provider answered, but the result could not be saved. Use "Check status". Reference ${b.data.correlation_id}`, 500); }
    if (o.status === 'FAILED') throw new Refused(`${o.error ?? 'Refused by the provider'}${o.code ? ` (${o.code})` : ''}`, o.code === 'CONFIG' ? 503 : 422);
    if (o.status === 'UNKNOWN') throw new Refused(/lookup|status|fetch|^connection|otp$/.test(op) ? `${o.error}. Nothing was changed; try again later. Reference ${b.data.correlation_id}` : `${o.error}. It may have been registered: use "Check status" before trying again. Reference ${b.data.correlation_id}`, 504);
    const tag = env === 'PRODUCTION' ? '' : ` (${env}: not a legal registration)`;
    const message = op.startsWith('connection.') ? (r.authenticated ? 'Connected: the provider accepted the login' : op === 'connection.otp' ? 'OTP sent to the phone and email registered on the GST portal' : 'The credentials are saved. Request an OTP to start the taxpayer session')
      : fetched ? 'GSTR-2B received' : (op.endsWith('lookup') ? (r.found ? 'Found and saved' : 'Not found at the provider. It can be sent again') : op === 'return.otp' ? 'OTP sent to the authorised signatory' : op.startsWith('return.') ? (r.state === 'FILED' ? `Filed, ARN ${r.arn}` : STATE[String(r.state)] ?? STATE.PROCESSING) : 'Done') + tag;
    return { status: 200, body: { message, environment: env, correlation_id: b.data.correlation_id, ...(fetched ? { document: r.document } : {}) } };
  } catch (e) {
    if (e instanceof Refused) return { status: e.status, body: { error: e.message } }; if (e instanceof NotConfigured) return { status: 503, body: { error: e.message } };
    console.error('gateway', (e as Error).message); return { status: 500, body: { error: 'Unexpected gateway error' } };
  }
}
