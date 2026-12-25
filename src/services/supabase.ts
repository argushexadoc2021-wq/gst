import { createClient } from '@supabase/supabase-js';
const url = import.meta.env.VITE_SUPABASE_URL as string | undefined, key = import.meta.env.VITE_SUPABASE_ANON_KEY as string | undefined;
export const configured = !!url && !!key;
// The database rejects these anyway; this stops a privileged key from ever being bundled by mistake.
if (key && (key.startsWith('sb_secret_') || /"role":"service_role"/.test((() => { try { return atob(key.split('.')[1] ?? ''); } catch { return ''; } })()))) throw new Error('A secret Supabase key must never be used in the frontend');
export const supabase = createClient(url || 'http://localhost', key || 'missing', { auth: { storageKey: 'argus-gst-auth' } });

export class AppError extends Error { constructor(message: string, public code?: string) { super(message); } }
export const setupMissing = (e: unknown) => e instanceof AppError && ['42P01', 'PGRST205', 'PGRST202', '42883'].includes(e.code ?? '');
const wrap = (e: { message: string; code?: string }) => new AppError(e.code === '42501' && /permission denied/.test(e.message) ? 'You do not have access to this.' : e.message, e.code);

export async function rpc<T>(fn: string, args: Record<string, unknown> = {}): Promise<T> {
  const { data, error } = await supabase.rpc(fn, args); if (error) throw wrap(error); return data as T;
}
type Q = any; // PostgREST builder type changes with every chained call
/** Reads every page: the API returns at most 1000 rows at a time, and totals must not be cut short. */
export async function all<T>(table: string, select = '*', build: (q: Q) => Q = (q) => q, order = 'id'): Promise<T[]> {
  const out: T[] = [];
  for (let from = 0; ; from += 1000) {
    const { data, error } = await build(supabase.from(table).select(select)).order(order).range(from, from + 999);
    if (error) throw wrap(error); out.push(...(data as T[])); if (data.length < 1000) return out;
  }
}
export async function one<T>(table: string, id: string, select = '*'): Promise<T> {
  const { data, error } = await supabase.from(table).select(select).eq('id', id).maybeSingle();
  if (error) throw wrap(error); if (!data) throw new AppError('Not found, or you do not have access to it.'); return data as T;
}
export async function gateway<T>(body: Record<string, unknown>): Promise<T> {
  const { data, error } = await supabase.functions.invoke(import.meta.env.VITE_GST_GATEWAY_FUNCTION || 'gst-gateway', { body });
  if (error) {
    const ctx = (error as { context?: Response }).context; let msg = '';
    try { msg = (await ctx?.json())?.error ?? ''; } catch { /* not JSON */ }
    throw new AppError(msg || (ctx?.status === 404 || !ctx?.status ? 'The GST gateway is not deployed yet. Use the manual export instead.' : 'The GST gateway could not be reached.'));
  }
  return data as T;
}
