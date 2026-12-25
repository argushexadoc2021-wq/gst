// Supabase Edge Function. Secrets are read from the server environment only; docs/API_INTEGRATION.md lists their names.
import { createClient } from 'npm:@supabase/supabase-js@2';
import { handle, type Db } from './handler.ts';
declare const Deno: { env: { get(n: string): string | undefined }; serve(f: (r: Request) => Promise<Response> | Response): void };
const get = (n: string) => Deno.env.get(n) || undefined; const url = get('SUPABASE_URL')!, opts = { auth: { persistSession: false, autoRefreshToken: false } };
const allowed = (get('GST_ALLOWED_ORIGINS') ?? '').split(',').map((x) => x.trim()).filter(Boolean);
Deno.serve(async (r) => {
  const origin = r.headers.get('origin') ?? ''; const headers = { 'content-type': 'application/json', vary: 'Origin', ...(allowed.includes(origin) ? { 'access-control-allow-origin': origin, 'access-control-allow-headers': 'authorization, x-client-info, apikey, content-type', 'access-control-allow-methods': 'POST' } : {}) };
  if (r.method === 'OPTIONS') return new Response(null, { status: 204, headers }); if (r.method !== 'POST') return new Response('{"error":"Use POST"}', { status: 405, headers });
  const body = await r.json().catch(() => ({})); const jwt = (r.headers.get('authorization') ?? '').replace(/^Bearer /i, '');
  const out = await handle({ jwt, body }, { get, asUser: (t) => createClient(url, get('SUPABASE_ANON_KEY')!, { ...opts, global: { headers: { Authorization: `Bearer ${t}` } } }) as unknown as Db, service: () => createClient(url, get('SUPABASE_SERVICE_ROLE_KEY')!, opts) as unknown as Db });
  return new Response(JSON.stringify(out.body), { status: out.status, headers });
});
