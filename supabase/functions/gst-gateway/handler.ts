import { mask, missing, NotConfigured, provider, SERVICES, type Get, type Json, type Outcome, type Provider } from './adapters.ts';
export interface Db { rpc(fn: string, args: Json): Promise<{ data: any; error: { message: string; code?: string } | null }> }
export interface Deps { get: Get; asUser: (jwt: string) => Db; service: () => Db; fetcher?: typeof fetch }
class Refused extends Error { constructor(m: string, public status = 400) { super(m); } }
const run = (p: Provider, op: string): ((c: { gstin: string; correlationId: string }, x: Json) => Promise<Outcome>) | undefined => ({ 'einvoice.generate': p.einvoice.generate, 'einvoice.cancel': p.einvoice.cancel, 'einvoice.lookup': p.einvoice.lookup, 'eway.generate': p.eway.generate, 'eway.cancel': p.eway.cancel, 'eway.extend': p.eway.extend, 'eway.vehicle': p.eway.vehicle, 'eway.lookup': p.eway.lookup, 'return.submit': p.returns.submit, 'return.status': p.returns.status })[op];
const PREFIX: Record<string, string> = { einvoice: 'GST_IRP', eway: 'GST_EWB', return: 'GST_GSP' };

export async function handle(req: { jwt: string; body: any }, d: Deps): Promise<{ status: number; body: Json }> {
  try {
    if (!req.jwt) throw new Refused('Sign in first', 401); const user = d.asUser(req.jwt); const op = String(req.body?.op ?? '');
    if (op === 'health') {
      const { data, error } = await user.rpc('gst_my_permissions', {}); if (error) throw new Refused(error.message, 401); if (!data?.['gst-settings']?.view) throw new Refused('You do not have access to this', 403);
      const mode = (d.get('GST_PROVIDER_MODE') ?? 'not configured').toUpperCase(), mock = mode === 'MOCK';
      return { status: 200, body: { mode, provider: mock ? 'mock' : d.get('GST_PROVIDER_NAME') ?? 'none', services: await Promise.all(Object.entries(SERVICES).map(async ([name, prefix]) => { const lack = mock ? [] : missing(d.get, prefix); let reachable: boolean | null = null; if (!mock && !lack.length) try { await (d.fetcher ?? fetch)(d.get(`${prefix}_BASE_URL`)!, { method: 'HEAD', signal: AbortSignal.timeout(5000) }); reachable = true; } catch { reachable = false; } return { name, configured: !lack.length, missing: lack, reachable }; })) } };
    }
    const p = provider(d.get, d.fetcher); const fn = run(p, op); if (!fn) throw new Refused('Unknown operation');
    // Check the settings before the request is opened, so a missing secret never blocks the document.
    if (p.env !== 'MOCK') { const lack = missing(d.get, PREFIX[op.split('.')[0]]); if (lack.length) throw new NotConfigured(`Not configured on the server: ${lack.join(', ')}`); }
    // The database decides, as this user, whether the action is allowed, and builds the data. The browser cannot supply either.
    const b = await user.rpc('gst_api_begin', { p_op: op, p_record: req.body.record_id, p_args: req.body.args ?? {} }); if (b.error) throw new Refused(b.error.message.replace(/^DUPLICATE_REQUEST: /, ''), b.error.code === '42501' ? 403 : 409);
    let o: Outcome; try { o = await fn({ gstin: b.data.gstin, correlationId: b.data.correlation_id }, b.data.payload); } catch (e) { o = e instanceof NotConfigured ? { status: 'FAILED', code: 'CONFIG', error: e.message } : { status: 'UNKNOWN', error: 'Unexpected gateway error' }; }
    const args = { p_log: b.data.log_id, p_status: o.status, p_env: p.env, p_provider: p.name, p_result: o.result ?? {}, p_response: mask(o.raw ?? null), p_code: o.code ?? null, p_error: o.error ?? null };
    const f = await d.service().rpc('gst_api_finish', args);
    if (f.error) { console.error('gst_api_finish failed', b.data.correlation_id, f.error.message); throw new Refused(`The provider answered, but the result could not be saved. Use "Check status". Reference ${b.data.correlation_id}`, 500); }
    if (o.status === 'FAILED') throw new Refused(`${o.error ?? 'Refused by the provider'}${o.code ? ` (${o.code})` : ''}`, 422);
    if (o.status === 'UNKNOWN') throw new Refused(`${o.error}. It may have been registered: use "Check status" before trying again. Reference ${b.data.correlation_id}`, 504);
    const tag = p.env === 'PRODUCTION' ? '' : ` (${p.env}: not a legal registration)`; const r = o.result ?? {};
    return { status: 200, body: { message: (op.endsWith('lookup') ? (r.found ? 'Found and saved' : 'Not found at the provider. It can be sent again') : op.startsWith('return.') ? (r.state === 'FILED' ? `Filed, ARN ${r.arn}` : 'Submitted. Not filed until an ARN is returned') : 'Done') + tag, environment: p.env, correlation_id: b.data.correlation_id } };
  } catch (e) {
    if (e instanceof Refused) return { status: e.status, body: { error: e.message } }; if (e instanceof NotConfigured) return { status: 503, body: { error: e.message } };
    console.error('gateway', (e as Error).message); return { status: 500, body: { error: 'Unexpected gateway error' } };
  }
}
