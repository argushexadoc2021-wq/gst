type Cell = string | number | boolean | null | undefined; export interface Sheet { head: string[]; body: Cell[][] }
export function save(name: string, content: BlobPart, type: string) { const u = URL.createObjectURL(new Blob([content], { type })); const a = document.createElement('a'); a.href = u; a.download = name; document.body.appendChild(a); a.click(); a.remove(); setTimeout(() => URL.revokeObjectURL(u), 5000); }
// text starting with = + - @ would run as a formula when the file is opened in a spreadsheet
const safe = (v: Cell) => (typeof v === 'string' && /^[=+\-@\t\r]/.test(v) ? "'" + v : v ?? '');
export const toCsv = (s: Sheet) => [s.head, ...s.body].map((r) => r.map((v) => { const t = String(safe(v)); return /[",\n\r]/.test(t) ? `"${t.replace(/"/g, '""')}"` : t; }).join(',')).join('\r\n');
export const exportCsv = (f: string, s: Sheet) => save(f + '.csv', '\ufeff' + toCsv(s), 'text/csv;charset=utf-8');
export const exportJson = (f: string, o: unknown) => save(f + '.json', JSON.stringify(o, null, 2), 'application/json');
export async function exportXlsx(f: string, sheets: ({ name: string } & Sheet)[]) {
  const { default: write } = await import('write-excel-file/browser');
  const mk = (s: Sheet) => [s.head.map((h) => ({ value: h, fontWeight: 'bold' as const })), ...s.body.map((r) => r.map((v) => (v === '' || v == null ? null : typeof v === 'number' ? { type: Number, value: v } : { type: String, value: String(v) })))];
  await write(sheets.map((s) => ({ sheet: s.name.slice(0, 31), data: mk(s) as any, columns: s.head.map((h, i) => ({ width: Math.min(40, Math.max(h.length + 2, ...s.body.slice(0, 200).map((r) => String(r[i] ?? '').length + 2))) })) }))).toFile(f + '.xlsx');
}
export { gstr1Json, gstr3bJson } from '../../supabase/functions/gst-gateway/gstn';
