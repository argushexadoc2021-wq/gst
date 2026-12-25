// Instant preview of the tax calculation. The database (gst_compute) is the authority and recalculates on every save;
// tests/engine.test.ts runs both on the same cases.
import Decimal from 'decimal.js';
import type { Line, Totals } from '@/types';
export const STATES: Record<string, string> = { '01': 'Jammu and Kashmir', '02': 'Himachal Pradesh', '03': 'Punjab', '04': 'Chandigarh', '05': 'Uttarakhand', '06': 'Haryana', '07': 'Delhi', '08': 'Rajasthan', '09': 'Uttar Pradesh', '10': 'Bihar', '11': 'Sikkim', '12': 'Arunachal Pradesh', '13': 'Nagaland', '14': 'Manipur', '15': 'Mizoram', '16': 'Tripura', '17': 'Meghalaya', '18': 'Assam', '19': 'West Bengal', '20': 'Jharkhand', '21': 'Odisha', '22': 'Chhattisgarh', '23': 'Madhya Pradesh', '24': 'Gujarat', '26': 'Dadra and Nagar Haveli and Daman and Diu', '27': 'Maharashtra', '29': 'Karnataka', '30': 'Goa', '31': 'Lakshadweep', '32': 'Kerala', '33': 'Tamil Nadu', '34': 'Puducherry', '35': 'Andaman and Nicobar Islands', '36': 'Telangana', '37': 'Andhra Pradesh', '38': 'Ladakh', '96': 'Other country', '97': 'Other territory' };
export const stateName = (c?: string | null) => (c ? `${STATES[c] ?? 'Unknown'} (${c})` : '');
export const stateCode = (s?: string | null) => { const t = (s ?? '').trim(); return t.match(/\((\d{2})\)/)?.[1] ?? (/^\d{2}$/.test(t) ? t : Object.entries(STATES).find(([, n]) => n.toLowerCase().replace(/ /g, '') === t.toLowerCase().replace(/ /g, ''))?.[0] ?? ''); };
export const UQC = ['NOS', 'PCS', 'SET', 'KGS', 'GMS', 'MTR', 'SQM', 'LTR', 'BOX', 'PRS', 'UNT', 'TON', 'OTH'];

const CS = '0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZ';
export function gstinValid(g?: string | null): boolean {
  if (!g || !/^\d{2}[A-Z]{5}\d{4}[A-Z][1-9A-Z][A-Z][0-9A-Z]$/.test(g)) return false;
  let s = 0; for (let i = 0; i < 14; i++) { const v = CS.indexOf(g[i]) * (i % 2 ? 2 : 1); s += Math.floor(v / 36) + (v % 36); }
  return CS[(36 - (s % 36)) % 36] === g[14];
}
const D = (v: unknown) => { try { return new Decimal(v === '' || v == null ? 0 : (v as string)); } catch { return new Decimal(0); } };
const r2 = (d: Decimal) => d.toDecimalPlaces(2, Decimal.ROUND_HALF_UP);
export function compute(supplierState: string, supply: string, pos: string, reverse: boolean, round: boolean, items: Partial<Line>[]): { items: Line[]; totals: Totals; inter: boolean } {
  const zero = ['SEZWOP', 'EXPWOP'].includes(supply), inter = /^(SEZ|EXP)/.test(supply) || supplierState !== pos;
  const t = { gross: D(0), taxable: D(0), cgst: D(0), sgst: D(0), igst: D(0), cess: D(0) };
  const out = items.map((l, i) => {
    const taxed = (l.supply_class ?? 'TAXABLE') === 'TAXABLE', rate = taxed ? D(l.gst_rate) : D(0), cr = taxed ? D(l.cess_rate) : D(0);
    const g = r2(D(l.quantity).mul(D(l.rate))), x = r2(D(l.quantity).mul(D(l.rate)).mul(D(1).minus(D(l.discount_pct).div(100))));
    let c = D(0), ig = D(0), ce = D(0);
    if (!zero) { if (inter) ig = r2(x.mul(rate).div(100)); else c = r2(x.mul(rate).div(200)); ce = r2(x.mul(cr).div(100)); }
    t.gross = t.gross.add(g); t.taxable = t.taxable.add(x); t.cgst = t.cgst.add(c); t.sgst = t.sgst.add(c); t.igst = t.igst.add(ig); t.cess = t.cess.add(ce);
    return { ...l, line_no: i + 1, taxable: x.toNumber(), cgst: c.toNumber(), sgst: c.toNumber(), igst: ig.toNumber(), cess: ce.toNumber(), total: x.add(reverse ? 0 : c.mul(2).add(ig).add(ce)).toNumber() } as Line;
  });
  const pre = t.taxable.add(reverse ? 0 : t.cgst.add(t.sgst).add(t.igst).add(t.cess)), total = round ? pre.toDecimalPlaces(0, Decimal.ROUND_HALF_UP) : pre;
  return { items: out, inter, totals: { gross: t.gross.toNumber(), discount: t.gross.minus(t.taxable).toNumber(), taxable: t.taxable.toNumber(), cgst: t.cgst.toNumber(), sgst: t.sgst.toNumber(), igst: t.igst.toNumber(), cess: t.cess.toNumber(), round_off: total.minus(pre).toNumber(), total: total.toNumber() } };
}
export const sum = <T,>(rows: T[] | undefined, f: (r: T) => unknown) => (rows ?? []).reduce((s, r) => s.add(D(f(r))), D(0)).toNumber();

const nf = new Intl.NumberFormat('en-IN', { minimumFractionDigits: 2, maximumFractionDigits: 2 });
export const money = (v: unknown) => '₹' + nf.format(Number(v ?? 0));
export const amt = (v: unknown) => nf.format(Number(v ?? 0));
export const qty = (v: unknown) => new Intl.NumberFormat('en-IN', { maximumFractionDigits: 3 }).format(Number(v ?? 0));
export const date = (v?: string | null) => (v ? (/^\d{4}-\d{2}-\d{2}$/.test(v) ? v.split('-').reverse().join('-') : new Date(v).toLocaleDateString('en-GB', { timeZone: 'Asia/Kolkata' }).replace(/\//g, '-')) : '');
export const dateTime = (v?: string | null) => (v ? new Date(v).toLocaleString('en-GB', { timeZone: 'Asia/Kolkata', day: '2-digit', month: '2-digit', year: 'numeric', hour: '2-digit', minute: '2-digit' }).replace(/\//g, '-').replace(',', '') : '');
export const today = () => new Date().toLocaleDateString('en-CA', { timeZone: 'Asia/Kolkata' });
export const fyOf = (d: string) => { const [y, m] = d.split('-').map(Number), s = m < 4 ? y - 1 : y; return `${s}-${String((s + 1) % 100).padStart(2, '0')}`; };
export const fyRange = (fy: string) => { const y = Number(fy.slice(0, 4)); return { from: `${y}-04-01`, to: `${y + 1}-03-31` }; };
export const fyList = () => { const y = Number(fyOf(today()).slice(0, 4)); return Array.from({ length: 8 }, (_, i) => y - i).filter((x) => x >= 2017).map((x) => `${x}-${String((x + 1) % 100).padStart(2, '0')}`); };
export const monthEnd = (from: string, months = 1) => { const [y, m] = from.split('-').map(Number); return new Date(Date.UTC(y, m - 1 + months, 0)).toISOString().slice(0, 10); };
export const periodName = (from: string, to: string) => { const f = (d: string) => new Date(d + 'T00:00:00Z').toLocaleDateString('en-IN', { month: 'short', year: 'numeric', timeZone: 'UTC' }); return f(from) === f(to) ? f(from) : `${f(from)} – ${f(to)}`; };

const ones = ['', 'One', 'Two', 'Three', 'Four', 'Five', 'Six', 'Seven', 'Eight', 'Nine', 'Ten', 'Eleven', 'Twelve', 'Thirteen', 'Fourteen', 'Fifteen', 'Sixteen', 'Seventeen', 'Eighteen', 'Nineteen'], tens = ['', '', 'Twenty', 'Thirty', 'Forty', 'Fifty', 'Sixty', 'Seventy', 'Eighty', 'Ninety'];
const words = (n: number): string => n === 0 ? '' : n < 20 ? ones[n] : n < 100 ? `${tens[Math.floor(n / 10)]} ${ones[n % 10]}`.trim() : n < 1000 ? `${ones[Math.floor(n / 100)]} Hundred ${words(n % 100)}`.trim() : n < 1e5 ? `${words(Math.floor(n / 1000))} Thousand ${words(n % 1000)}`.trim() : n < 1e7 ? `${words(Math.floor(n / 1e5))} Lakh ${words(n % 1e5)}`.trim() : `${words(Math.floor(n / 1e7))} Crore ${words(n % 1e7)}`.trim();
export const inWords = (v: number) => { const p = Math.round(v * 100), r = Math.floor(p / 100), c = p % 100; return `Indian Rupees ${words(r) || 'Zero'}${c ? ` and ${words(c)} Paise` : ''} Only`; };
