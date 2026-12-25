// Provider adapters. The rest of the application knows only these interfaces, so a provider can be replaced here alone.
import { gstr1Json, gstr3bJson } from './gstn.ts';
export type Env = 'MOCK' | 'SANDBOX' | 'PRODUCTION';
export type Get = (name: string) => string | undefined;
export type Json = Record<string, unknown>;
/** FAILED: the provider refused it. UNKNOWN: no usable answer, so it may or may not have gone through. */
export interface Outcome { status: 'SUCCESS' | 'FAILED' | 'UNKNOWN'; result?: Json; raw?: unknown; code?: string; error?: string }
export interface Ctx { gstin: string; correlationId: string }
export interface InvoiceRegistrationAdapter { generate(c: Ctx, p: Json): Promise<Outcome>; cancel(c: Ctx, p: Json): Promise<Outcome>; lookup(c: Ctx, p: Json): Promise<Outcome> }
export interface EWayBillAdapter { generate(c: Ctx, p: Json): Promise<Outcome>; cancel(c: Ctx, p: Json): Promise<Outcome>; extend(c: Ctx, p: Json): Promise<Outcome>; vehicle(c: Ctx, p: Json): Promise<Outcome>; lookup(c: Ctx, p: Json): Promise<Outcome> }
export interface GSTProviderAdapter { submit(c: Ctx, p: Json): Promise<Outcome>; status(c: Ctx, p: Json): Promise<Outcome> }
export interface Provider { name: string; env: Env; einvoice: InvoiceRegistrationAdapter; eway: EWayBillAdapter; returns: GSTProviderAdapter }
export class NotConfigured extends Error {}

export const SERVICES = { 'E-invoice (IRP)': 'GST_IRP', 'E-way bill': 'GST_EWB', 'GST returns (GSP)': 'GST_GSP' } as const;
const NEEDED = ['BASE_URL', 'CLIENT_ID', 'CLIENT_SECRET'];
export const missing = (get: Get, prefix: string) => NEEDED.map((n) => `${prefix}_${n}`).filter((n) => !get(n));

const S = (v: unknown) => (v === undefined || v === null || v === '' ? undefined : String(v));
/** Government systems answer in Indian time: "2026-11-10 14:05:00" or "10/11/2026 02:05:00 PM". */
export function indianTime(v: unknown): string | undefined {
  const s = S(v); if (!s) return undefined;
  let m = s.match(/^(\d{4})-(\d{2})-(\d{2})(?:[ T](\d{2}):(\d{2})(?::(\d{2}))?)?$/); if (m) return `${m[1]}-${m[2]}-${m[3]}T${m[4] ?? '00'}:${m[5] ?? '00'}:${m[6] ?? '00'}+05:30`;
  m = s.match(/^(\d{2})[/-](\d{2})[/-](\d{4})(?: (\d{1,2}):(\d{2})(?::(\d{2}))?(?: ?([AP]M))?)?$/i);
  if (m) { let h = Number(m[4] ?? 0); if (/pm/i.test(m[7] ?? '') && h < 12) h += 12; if (/am/i.test(m[7] ?? '') && h === 12) h = 0; return `${m[3]}-${m[2]}-${m[1]}T${String(h).padStart(2, '0')}:${m[5] ?? '00'}:${m[6] ?? '00'}+05:30`; }
  return Number.isNaN(Date.parse(s)) ? undefined : new Date(s).toISOString();
}

/**
 * A GSP/ASP that offers a JSON API with the government field names. Endpoint paths differ per provider and are set by secrets
 * (for example GST_IRP_PATH_GENERATE). Encryption towards the government systems is done by the provider.
 */
export function httpProvider(get: Get, env: 'SANDBOX' | 'PRODUCTION', fetcher: typeof fetch = fetch): Provider {
  const timeout = Number(get('GST_TIMEOUT_MS')) || 25_000;
  const call = async (prefix: string, op: string, c: Ctx, body: Json, read: (d: Json) => Json | undefined): Promise<Outcome> => {
    const lack = missing(get, prefix); if (lack.length) throw new NotConfigured(`Not configured on the server: ${lack.join(', ')}`);
    const path = get(`${prefix}_PATH_${op}`); if (!path) throw new NotConfigured(`Not configured on the server: ${prefix}_PATH_${op}`);
    const base = get(`${prefix}_BASE_URL`)!; if (!base.startsWith('https://')) throw new NotConfigured(`${prefix}_BASE_URL must start with https://`);
    const headers: Record<string, string> = { 'content-type': 'application/json', accept: 'application/json', 'client-id': get(`${prefix}_CLIENT_ID`)!, 'client-secret': get(`${prefix}_CLIENT_SECRET`)!, gstin: c.gstin, 'x-correlation-id': c.correlationId };
    const user = get(`${prefix}_USERNAME_${c.gstin}`), pass = get(`${prefix}_PASSWORD_${c.gstin}`); if (user) headers.username = user; if (pass) headers.password = pass;
    let res: Response; let text = '';
    // Never retried here: after a lost answer the person checks the status first, so nothing is submitted twice.
    try { res = await fetcher(base.replace(/\/$/, '') + '/' + path.replace(/^\//, ''), { method: 'POST', headers, body: JSON.stringify(body), signal: AbortSignal.timeout(timeout), redirect: 'error' }); text = await res.text(); } catch (e) { return { status: 'UNKNOWN', error: `No answer from the provider (${(e as Error).name})` }; }
    let j: Json; try { j = JSON.parse(text); } catch { return { status: res.status >= 400 && res.status < 500 ? 'FAILED' : 'UNKNOWN', code: String(res.status), error: 'The provider answered in an unexpected format' }; }
    const err = (j.ErrorDetails ?? j.errorDetails ?? j.error) as unknown; const first = (Array.isArray(err) ? err[0] : err) as Json | string | undefined;
    if (res.status >= 500) return { status: 'UNKNOWN', raw: j, code: String(res.status), error: 'The provider reported a server error' };
    if (!res.ok || String(j.Status ?? j.status ?? '1') === '0' || j.success === false || first) return { status: 'FAILED', raw: j, code: typeof first === 'object' ? S(first.ErrorCode ?? first.errorCode ?? first.code) ?? String(res.status) : String(res.status), error: (typeof first === 'object' ? S(first.ErrorMessage ?? first.errorMessage ?? first.message) : S(first)) ?? S(j.message) ?? 'The provider refused the request' };
    let d = (j.Data ?? j.data ?? j.result ?? j) as Json | string; if (typeof d === 'string') { try { d = JSON.parse(d) as Json; } catch { return { status: 'UNKNOWN', raw: j, error: 'The provider data could not be read' }; } }
    const result = read(d as Json); return result ? { status: 'SUCCESS', result, raw: j } : { status: 'UNKNOWN', raw: j, error: 'The answer had no valid confirmation' };
  };
  const irn = (d: Json) => { const i = S(d.Irn ?? d.irn), q = S(d.SignedQRCode ?? d.signedQRCode), at = indianTime(d.AckDt ?? d.ackDt); return i && /^[0-9a-f]{64}$/i.test(i) && q && at ? { found: true, irn: i, ack_no: S(d.AckNo ?? d.ackNo), ack_date: at, signed_qr: q, signed_invoice: S(d.SignedInvoice ?? d.signedInvoice) } : undefined; };
  const ewb = (d: Json) => { const n = S(d.ewayBillNo ?? d.EwbNo ?? d.ewbNo), at = indianTime(d.ewayBillDate ?? d.EwbDt ?? d.ewbDate); return n && /^\d{12}$/.test(n) && at ? { found: true, ewb_no: n, ewb_date: at, valid_upto: indianTime(d.validUpto ?? d.EwbValidTill) } : undefined; };
  /** Only an explicit "does not exist" may release a request to be sent again. Any other refusal of a lookup leaves it open. */
  const orAbsent = (o: Outcome, codes: string): Outcome => (o.status === 'FAILED' && o.code && codes.split(',').map((x) => x.trim()).includes(o.code) ? { status: 'SUCCESS', result: { found: false }, raw: o.raw } : o);
  const ok = (d: Json) => ({ ...d, done: true }) as Json;
  const ret = (d: Json) => { const arn = S(d.arn ?? d.ack_num), st = String(d.status_cd ?? d.status ?? ''); return arn && /^[A-Z]{2}\d{12}[A-Z0-9]$/i.test(arn) && /^(FIL|FILED|P)$/i.test(st) ? { state: 'FILED', arn: arn.toUpperCase(), filed_at: indianTime(d.dof ?? d.filed_at) } : S(d.reference_id ?? d.ref_id) || st ? { state: 'SUBMITTED', reference: S(d.reference_id ?? d.ref_id) } : undefined; };
  return { name: get('GST_PROVIDER_NAME') ?? 'GSP', env,
    einvoice: { generate: (c, p) => call('GST_IRP', 'GENERATE', c, p, irn), cancel: (c, p) => call('GST_IRP', 'CANCEL', c, p, (d) => (S(d.CancelDate ?? d.cancelDate) ? ok(d) : undefined)), lookup: async (c, p) => orAbsent(await call('GST_IRP', 'LOOKUP', c, p, irn), get('GST_IRP_NOT_FOUND_CODES') ?? '2148,2283') },
    eway: { generate: (c, p) => call('GST_EWB', 'GENERATE', c, p, ewb), cancel: (c, p) => call('GST_EWB', 'CANCEL', c, { ewbNo: Number(p.ewbNo), cancelRsnCode: Number(p.code ?? 4), cancelRmrk: p.reason }, (d) => (S(d.cancelDate) ? ok(d) : undefined)),
      extend: (c, p) => call('GST_EWB', 'EXTEND', c, { ewbNo: Number(p.ewbNo), vehicleNo: p.vehicle_no, fromPlace: p.from_place, fromPincode: Number(p.from_pincode), fromState: Number(p.from_state ?? c.gstin.slice(0, 2)), remainingDistance: Number(p.remaining_distance), transMode: '1', extnRsnCode: Number(p.code ?? 99), extnRemarks: p.reason }, (d) => (indianTime(d.validUpto) ? { valid_upto: indianTime(d.validUpto) } : undefined)),
      vehicle: (c, p) => call('GST_EWB', 'VEHICLE', c, { ewbNo: Number(p.ewbNo), vehicleNo: String(p.vehicle_no ?? '').toUpperCase().replace(/[^A-Z0-9]/g, ''), fromPlace: p.from_place, fromState: Number(p.from_state ?? c.gstin.slice(0, 2)), reasonCode: String(p.code ?? '3'), reasonRem: p.reason, transMode: '1' }, (d) => (S(d.vehUpdDate) ? { valid_upto: indianTime(d.validUpto) } : undefined)),
      lookup: async (c, p) => orAbsent(await call('GST_EWB', 'LOOKUP', c, p, ewb), get('GST_EWB_NOT_FOUND_CODES') ?? '325') },
    returns: { submit: (c, p) => call('GST_GSP', 'SUBMIT', c, { gstin: c.gstin, return_type: p.return_type, ret_period: p.period, data: p.return_type === 'GSTR1' ? gstr1Json(p.data) : gstr3bJson(p.data) }, ret), status: (c, p) => call('GST_GSP', 'STATUS', c, { gstin: c.gstin, return_type: p.return_type, ret_period: p.period }, ret) } };
}

/** Development only. Every number is visibly a mock, and the database refuses a mock number without the MOCK- prefix. */
export function mockProvider(now = () => new Date()): Provider {
  const id = () => 'MOCK-' + crypto.randomUUID().replace(/-/g, '').slice(0, 16).toUpperCase(); const good = (result: Json): Promise<Outcome> => Promise.resolve({ status: 'SUCCESS', result, raw: { mock: true, ...result } });
  const no = (): Promise<Outcome> => Promise.resolve({ status: 'FAILED', code: 'MOCK', error: 'Mock mode never files returns' }); const day = 864e5;
  return { name: 'mock', env: 'MOCK', einvoice: { generate: () => good({ found: true, irn: id(), ack_no: id(), ack_date: now().toISOString(), signed_qr: 'MOCK - NOT REGISTERED' }), cancel: () => good({}), lookup: () => good({ found: false }) },
    eway: { generate: () => good({ found: true, ewb_no: id(), ewb_date: now().toISOString(), valid_upto: new Date(now().getTime() + day).toISOString() }), cancel: () => good({}), vehicle: () => good({}), extend: () => good({ valid_upto: new Date(now().getTime() + day).toISOString() }), lookup: () => good({ found: false }) }, returns: { submit: no, status: no } };
}

export function provider(get: Get, fetcher?: typeof fetch): Provider {
  const mode = (get('GST_PROVIDER_MODE') ?? '').toLowerCase();
  if (mode === 'mock') { if (get('GST_ALLOW_MOCK') !== 'true') throw new NotConfigured('Mock mode is switched off on this server'); return mockProvider(); }
  if (mode === 'sandbox' || mode === 'production') return httpProvider(get, mode.toUpperCase() as 'SANDBOX' | 'PRODUCTION', fetcher);
  throw new NotConfigured('No GST provider is configured yet. Export the JSON, use the government portal, and enter the result here.');
}
const SECRET = /pass|secret|token|sek|appkey|authorization|username|client.?id/i;
/** Keeps the log useful without credentials or long signed documents. */
export function mask(v: unknown, depth = 0): unknown { if (depth > 8) return '…'; if (Array.isArray(v)) return v.slice(0, 50).map((x) => mask(x, depth + 1)); if (v && typeof v === 'object') return Object.fromEntries(Object.entries(v).map(([k, x]) => [k, SECRET.test(k) ? '***' : mask(x, depth + 1)])); return typeof v === 'string' && v.length > 400 ? v.slice(0, 60) + `… (${v.length} characters)` : v; }
