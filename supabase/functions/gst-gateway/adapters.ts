// Provider adapters. The rest of the application knows only these interfaces, so a provider can be replaced here alone.
import { gstr1Json, gstr3bJson } from './gstn.ts';
export type Env = 'MOCK' | 'SANDBOX' | 'PRODUCTION';
export type Json = Record<string, unknown>;
/** FAILED: the provider refused it. UNKNOWN: no usable answer, so it may or may not have gone through. */
export interface Outcome { status: 'SUCCESS' | 'FAILED' | 'UNKNOWN'; result?: Json; raw?: unknown; code?: string; error?: string }
/** `otp` and `pan` exist only while the request runs. They are never stored or logged. */
export interface Ctx { gstin: string; correlationId: string; irn?: string; otp?: string; pan?: string }
type Call = (c: Ctx, p: Json) => Promise<Outcome>;
export interface InvoiceRegistrationAdapter { generate: Call; cancel: Call; lookup: Call }
export interface EWayBillAdapter { generate: Call; cancel: Call; extend: Call; vehicle: Call; transporter: Call; lookup: Call }
export interface GSTProviderAdapter { submit: Call; status: Call; otp: Call; file: Call; gstr2b: Call }
export interface ConnectionAdapter { test: Call; otp: Call; verify: Call }
export interface Provider { name: string; env: Env; connection: ConnectionAdapter; einvoice: InvoiceRegistrationAdapter; eway: EWayBillAdapter; returns: GSTProviderAdapter }
export class NotConfigured extends Error {}

/** One GSTIN's connection: the provider profile kept by the Super Admin plus the decrypted credentials. */
export interface Connection { name: string; environment: 'SANDBOX' | 'PRODUCTION'; service: string; base_url: string; paths: Record<string, string>; auth: Auth; credentials: Record<string, string>; token?: string; token_expires_at?: string | null }
/**
 * How the provider logs in.
 * password: the AUTH path gives a token. otp: the taxpayer receives an OTP first (OTP path, then AUTH path). header: no token; the CHECK path proves the credentials.
 * `headers`, `login` and `verify` are templates: "{client_id}", "{client_secret}", "{username}", "{password}", "{gstin}", "{otp}".
 */
export interface Auth { mode?: 'password' | 'otp' | 'header'; headers?: Record<string, string>; login?: Json; request_otp?: Json; verify?: Json; token_field?: string; token_header?: string; token_prefix?: string; expiry_field?: string; token_minutes?: number; not_found_codes?: string }
export interface Deps { fetcher?: typeof fetch; timeout?: number; wait?: (ms: number) => Promise<unknown>; saveToken: (token: string | null, expires: string | null) => Promise<void> }

const S = (v: unknown) => (v === undefined || v === null || v === '' ? undefined : String(v));
const at = (o: unknown, path: string) => path.split('.').reduce<unknown>((x, k) => (x && typeof x === 'object' ? (x as Json)[k] : undefined), o);
/** Government systems answer in Indian time: "2026-11-10 14:05:00" or "10/11/2026 02:05:00 PM". */
export function indianTime(v: unknown): string | undefined {
  const s = S(v); if (!s) return undefined;
  let m = s.match(/^(\d{4})-(\d{2})-(\d{2})(?:[ T](\d{2}):(\d{2})(?::(\d{2}))?)?$/); if (m) return `${m[1]}-${m[2]}-${m[3]}T${m[4] ?? '00'}:${m[5] ?? '00'}:${m[6] ?? '00'}+05:30`;
  m = s.match(/^(\d{2})[/-](\d{2})[/-](\d{4})(?: (\d{1,2}):(\d{2})(?::(\d{2}))?(?: ?([AP]M))?)?$/i);
  if (m) { let h = Number(m[4] ?? 0); if (/pm/i.test(m[7] ?? '') && h < 12) h += 12; if (/am/i.test(m[7] ?? '') && h === 12) h = 0; return `${m[3]}-${m[2]}-${m[1]}T${String(h).padStart(2, '0')}:${m[5] ?? '00'}:${m[6] ?? '00'}+05:30`; }
  return Number.isNaN(Date.parse(s)) ? undefined : new Date(s).toISOString();
}

const HEADERS = { 'client-id': '{client_id}', 'client-secret': '{client_secret}', username: '{username}', password: '{password}', gstin: '{gstin}' };
/**
 * A GSP/ASP that offers a JSON API with the government field names. Addresses, paths and login differ per provider and come from its profile.
 * Encryption towards the government systems is done by the provider. A provider with another format needs its own adapter beside this one.
 */
export function httpProvider(k: Connection, deps: Deps): Provider {
  const fetcher = deps.fetcher ?? fetch, wait = deps.wait ?? ((ms: number) => new Promise((r) => setTimeout(r, ms))), auth = k.auth ?? {}, mode = auth.mode ?? 'password';
  let token = k.token && (!k.token_expires_at || Date.parse(k.token_expires_at) > Date.now() + 60_000) ? k.token : undefined;
  const fill = (v: unknown, c: Ctx): unknown => (typeof v === 'string' ? v.replace(/\{(client_id|client_secret|username|password|gstin|otp)\}/g, (_m, n: string) => (n === 'gstin' ? c.gstin : n === 'otp' ? c.otp ?? '' : k.credentials[n] ?? '')) : v && typeof v === 'object' && !Array.isArray(v) ? Object.fromEntries(Object.entries(v).map(([n, x]) => [n, fill(x, c)])) : v);
  const path = (op: string) => { const p = k.paths?.[op]; if (!p) throw new NotConfigured(`The profile of ${k.name} has no ${op} address for ${k.service}`); return p; };

  const send = async (op: string, c: Ctx, body: Json, withToken: boolean): Promise<Outcome & { http?: number; after?: number }> => {
    const url = k.base_url.replace(/\/$/, '') + '/' + path(op).replace(/^\//, ''); if (!url.startsWith('https://')) throw new NotConfigured('The provider address must start with https://');
    const headers: Record<string, string> = { 'content-type': 'application/json', accept: 'application/json', 'x-correlation-id': c.correlationId };
    for (const [h, v] of Object.entries(auth.headers ?? HEADERS)) { const x = String(fill(v, c)); if (x) headers[h] = x; }
    if (withToken && token) headers[auth.token_header ?? 'authtoken'] = (auth.token_prefix ?? '') + token;
    let res: Response, text = '';
    try { res = await fetcher(url, { method: 'POST', headers, body: JSON.stringify(body), signal: AbortSignal.timeout(deps.timeout ?? 25_000), redirect: 'error' }); text = await res.text(); } catch (e) { return { status: 'UNKNOWN', error: `No answer from the provider (${(e as Error).name})` }; }
    const http = res.status; if (http === 429) return { status: 'FAILED', http, code: 'RATE_LIMIT', error: 'The provider is limiting requests. Wait a minute and try again', after: Number(res.headers.get('retry-after')) || undefined };
    let j: Json; try { j = JSON.parse(text); } catch { return { status: http >= 400 && http < 500 ? 'FAILED' : 'UNKNOWN', http, code: String(http), error: 'The provider answered in an unexpected format' }; }
    const err = (j.ErrorDetails ?? j.errorDetails ?? j.error) as unknown; const first = (Array.isArray(err) ? err[0] : err) as Json | string | undefined;
    if (http >= 500) return { status: 'UNKNOWN', http, raw: j, code: String(http), error: 'The provider reported a server error' };
    if (!res.ok || String(j.Status ?? j.status ?? '1') === '0' || j.success === false || first) return { status: 'FAILED', http, raw: j, code: typeof first === 'object' ? S(first.ErrorCode ?? first.errorCode ?? first.error_cd ?? first.code) ?? String(http) : String(http), error: (typeof first === 'object' ? S(first.ErrorMessage ?? first.errorMessage ?? first.message) : S(first)) ?? S(j.message) ?? 'The provider refused the request' };
    return { status: 'SUCCESS', http, raw: j };
  };
  const data = (j: Json): Json | undefined => { const d = j.Data ?? j.data ?? j.result ?? j; if (typeof d !== 'string') return d as Json; try { return JSON.parse(d) as Json; } catch { return undefined; } };

  /** Keeps the token of a login answer. Without a token the login does not count as accepted. */
  const accept = async (o: Outcome): Promise<Outcome> => {
    if (o.status !== 'SUCCESS') return o; const t = S(at(o.raw, auth.token_field ?? 'Data.AuthToken')); if (!t) return { status: 'FAILED', code: 'NO_TOKEN', error: 'The provider accepted the call but gave no login token. Check the token field in the provider profile' };
    const until = indianTime(auth.expiry_field ? at(o.raw, auth.expiry_field) : undefined) ?? new Date(Date.now() + (auth.token_minutes ?? 330) * 60_000).toISOString(); token = t; await deps.saveToken(t, until); return { status: 'SUCCESS', result: { authenticated: true } };
  };
  const login = async (c: Ctx) => accept(await send('AUTH', c, fill(auth.login ?? { username: '{username}', password: '{password}' }, c) as Json, false));
  const EXPIRED: Outcome = { status: 'FAILED', code: 'SESSION', error: 'The taxpayer session has ended. Request and verify a new OTP in Company & GST Settings > GST portal connection' };

  /** `ask`: a question that changes nothing, so it may be repeated. A registration, cancellation or filing is sent exactly once. */
  const call = async (op: string, c: Ctx, body: Json, read: (d: Json, raw: Json) => Json | undefined, ask = false): Promise<Outcome> => {
    path(op); if (mode !== 'header' && !token) { if (mode === 'otp') return EXPIRED; const l = await login(c); if (l.status !== 'SUCCESS') return { ...l, status: 'FAILED', error: `Login at the provider failed: ${l.error}` }; }
    let o = await send(op, c, body, true);
    // 401 means that nothing was processed, so one new login and one more try are safe.
    if (o.http === 401 && mode !== 'header') { token = undefined; await deps.saveToken(null, null); if (mode === 'otp') return EXPIRED; const l = await login(c); if (l.status !== 'SUCCESS') return { ...l, status: 'FAILED', error: `Login at the provider failed: ${l.error}` }; o = await send(op, c, body, true); }
    for (let i = 1; ask && i <= 2 && (o.http === 429 || o.status === 'UNKNOWN'); i++) { await wait(Math.min((o.after ?? i) * 1000, 5000)); o = await send(op, c, body, true); }
    if (o.status !== 'SUCCESS') return { status: o.status, raw: o.raw, code: o.code, error: o.error };
    const d = data(o.raw as Json); if (!d) return { status: 'UNKNOWN', raw: o.raw, error: 'The provider data could not be read' }; const result = read(d, o.raw as Json); return result ? { status: 'SUCCESS', result, raw: o.raw } : { status: 'UNKNOWN', raw: o.raw, error: 'The answer had no valid confirmation' };
  };
  const irn = (d: Json) => { const i = S(d.Irn ?? d.irn), q = S(d.SignedQRCode ?? d.signedQRCode), t = indianTime(d.AckDt ?? d.ackDt); return i && /^[0-9a-f]{64}$/i.test(i) && q && t ? { found: true, irn: i, ack_no: S(d.AckNo ?? d.ackNo), ack_date: t, signed_qr: q, signed_invoice: S(d.SignedInvoice ?? d.signedInvoice) } : undefined; };
  const ewb = (d: Json) => { const n = S(d.ewayBillNo ?? d.EwbNo ?? d.ewbNo), t = indianTime(d.ewayBillDate ?? d.EwbDt ?? d.ewbDate); return n && /^\d{12}$/.test(n) && t ? { found: true, ewb_no: n, ewb_date: t, valid_upto: indianTime(d.validUpto ?? d.EwbValidTill) } : undefined; };
  /** Only an explicit "does not exist" may release a request to be sent again. Any other refusal of a lookup leaves it open. */
  const orAbsent = (o: Outcome, codes: string): Outcome => (o.status === 'FAILED' && o.code && codes.split(',').map((x) => x.trim()).includes(o.code) ? { status: 'SUCCESS', result: { found: false }, raw: o.raw } : o);
  const ok = (d: Json) => ({ ...d, done: true }) as Json;
  /** FILED needs an ARN. READY: the data was accepted and waits for the signatory. Everything else is still in progress. */
  const ret = (d: Json) => { const arn = S(d.arn ?? d.ack_num), st = String(d.status_cd ?? d.status ?? '').toUpperCase(), reference = S(d.reference_id ?? d.ref_id); if (arn && /^[A-Z]{2}\d{12}[A-Z0-9]$/i.test(arn) && /^(FIL|FILED|P)$/.test(st)) return { state: 'FILED', arn: arn.toUpperCase(), filed_at: indianTime(d.dof ?? d.filed_at) }; if (/^(ER|PE|REJECTED)$/.test(st)) return { state: 'REJECTED', reference }; if (st === 'P') return { state: 'READY', reference }; return reference || st ? { state: 'PROCESSING', reference } : undefined; };
  const figures = (p: Json) => (p.return_type === 'GSTR1' ? gstr1Json(p.data) : gstr3bJson(p.data)); const head = (c: Ctx, p: Json) => ({ gstin: c.gstin, return_type: p.return_type, ret_period: p.period });
  const place = (c: Ctx, p: Json) => ({ ewbNo: Number(p.ewbNo), fromPlace: p.from_place, fromState: Number(p.from_state ?? c.gstin.slice(0, 2)) });

  return { name: k.name, env: k.environment,
    connection: {
      // A test is a real login. Having credentials, or a server that answers, is not enough.
      test: async (c) => { if (mode === 'otp') { if (!token) return { status: 'SUCCESS', result: { authenticated: false } }; const o = await call('CHECK', c, {}, ok, true); return o.status === 'SUCCESS' ? { status: 'SUCCESS', result: { authenticated: true } } : o.code === 'SESSION' ? { status: 'SUCCESS', result: { authenticated: false } } : o; } if (mode === 'header') { const o = await call('CHECK', c, {}, ok, true); return o.status === 'SUCCESS' ? { status: 'SUCCESS', result: { authenticated: true } } : o; } token = undefined; return login(c); },
      otp: async (c) => { if (mode !== 'otp') throw new NotConfigured('This provider does not use a taxpayer OTP'); const o = await send('OTP', c, fill(auth.request_otp ?? { username: '{username}' }, c) as Json, false); return o.status === 'SUCCESS' ? { status: 'SUCCESS', result: { authenticated: false } } : o; },
      verify: async (c) => { if (mode !== 'otp') throw new NotConfigured('This provider does not use a taxpayer OTP'); return accept(await send('AUTH', c, fill(auth.verify ?? { username: '{username}', otp: '{otp}' }, c) as Json, false)); } },
    einvoice: { generate: (c, p) => call('GENERATE', c, p, irn), cancel: (c, p) => call('CANCEL', c, p, (d) => (S(d.CancelDate ?? d.cancelDate) ? ok(d) : undefined)), lookup: async (c, p) => orAbsent(await call('LOOKUP', c, p, irn, true), auth.not_found_codes ?? '2148,2283') },
    eway: {
      generate: (c, p) => (c.irn && k.paths?.GENERATE_BY_IRN ? call('GENERATE_BY_IRN', c, { Irn: c.irn, Distance: Number(p.transDistance), TransMode: p.transMode, TransId: p.transporterId, TransName: p.transporterName, TransDocNo: p.transDocNo, TransDocDt: p.transDocDate, VehNo: p.vehicleNo, VehType: p.vehicleNo ? p.vehicleType : undefined }, ewb) : call('GENERATE', c, p, ewb)),
      cancel: (c, p) => call('CANCEL', c, { ewbNo: Number(p.ewbNo), cancelRsnCode: Number(p.code ?? 4), cancelRmrk: p.reason }, (d) => (S(d.cancelDate) ? ok(d) : undefined)),
      extend: (c, p) => call('EXTEND', c, { ...place(c, p), vehicleNo: p.vehicle_no, fromPincode: Number(p.from_pincode), remainingDistance: Number(p.remaining_distance), transMode: '1', extnRsnCode: Number(p.code ?? 99), extnRemarks: p.reason }, (d) => (indianTime(d.validUpto) ? { valid_upto: indianTime(d.validUpto) } : undefined)),
      vehicle: (c, p) => call('VEHICLE', c, { ...place(c, p), vehicleNo: String(p.vehicle_no ?? '').toUpperCase().replace(/[^A-Z0-9]/g, ''), reasonCode: String(p.code ?? '3'), reasonRem: p.reason, transMode: '1' }, (d) => (S(d.vehUpdDate) ? { valid_upto: indianTime(d.validUpto) } : undefined)),
      transporter: (c, p) => call('TRANSPORTER', c, { ewbNo: Number(p.ewbNo), transporterId: p.transporter_id }, (d) => (S(d.transUpdateDate) ? ok({}) : undefined)),
      lookup: async (c, p) => orAbsent(await call('LOOKUP', c, p, ewb, true), auth.not_found_codes ?? '325') },
    returns: { submit: (c, p) => call('SUBMIT', c, { ...head(c, p), data: figures(p) }, ret), status: (c, p) => call('STATUS', c, head(c, p), ret, true),
      // The signatory gets the EVC on the registered phone and email. It is passed on once and forgotten.
      otp: (c, p) => call('EVC_OTP', c, { ...head(c, p), pan: c.pan }, ok), file: (c, p) => call('FILE', c, { ...head(c, p), pan: c.pan, otp: c.otp, data: figures(p) }, ret), gstr2b: (c, p) => call('GSTR2B', c, p, (d, raw) => ({ document: at(d, 'docdata') ? d : raw }), true) } };
}

/** Development only. Every number is visibly a mock, and the database refuses a mock number without the MOCK- prefix. */
export function mockProvider(now = () => new Date()): Provider {
  const id = () => 'MOCK-' + crypto.randomUUID().replace(/-/g, '').slice(0, 16).toUpperCase(); const good = (result: Json): Promise<Outcome> => Promise.resolve({ status: 'SUCCESS', result, raw: { mock: true, ...result } });
  const no = (): Promise<Outcome> => Promise.resolve({ status: 'FAILED', code: 'MOCK', error: 'Mock mode never files returns or connects' }); const day = 864e5;
  return { name: 'mock', env: 'MOCK', connection: { test: no, otp: no, verify: no }, einvoice: { generate: () => good({ found: true, irn: id(), ack_no: id(), ack_date: now().toISOString(), signed_qr: 'MOCK - NOT REGISTERED' }), cancel: () => good({}), lookup: () => good({ found: false }) },
    eway: { generate: () => good({ found: true, ewb_no: id(), ewb_date: now().toISOString(), valid_upto: new Date(now().getTime() + day).toISOString() }), cancel: () => good({}), vehicle: () => good({}), transporter: () => good({}), extend: () => good({ valid_upto: new Date(now().getTime() + day).toISOString() }), lookup: () => good({ found: false }) }, returns: { submit: no, status: no, otp: no, file: no, gstr2b: no } };
}
const SECRET = /pass|secret|token|sek|appkey|authorization|username|client.?id|otp|evc|^pan$/i;
/** Keeps the log useful without credentials or long signed documents. */
export function mask(v: unknown, depth = 0): unknown { if (depth > 8) return '…'; if (Array.isArray(v)) return v.slice(0, 50).map((x) => mask(x, depth + 1)); if (v && typeof v === 'object') return Object.fromEntries(Object.entries(v).map(([k, x]) => [k, SECRET.test(k) ? '***' : mask(x, depth + 1)])); return typeof v === 'string' && v.length > 400 ? v.slice(0, 60) + `… (${v.length} characters)` : v; }
