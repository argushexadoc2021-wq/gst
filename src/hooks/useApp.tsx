import { createContext, useCallback, useContext, useEffect, useMemo, useRef, useState, type ReactNode } from 'react';
import { useQuery, useQueryClient } from '@tanstack/react-query';
import { all, rpc, setupMissing, supabase } from '@/services/supabase';
import type { Action, Module, Registration, Service } from '@/types';

interface Company { id: string; company_name: string; code: string | null; status: string }
interface Session { status: string; email?: string; user?: { id: string; full_name: string; role: string; company_id: string | null }; company?: Company | null; companies?: Company[]; demo?: { active: boolean; company_name: string } | null }
interface Ctx {
  session: Session | null; loading: boolean; error: string; signIn: () => Promise<void>; signOut: () => Promise<void>; reload: () => Promise<void>;
  company: Company | null; companies: Company[]; setCompany: (id: string) => Promise<void>;
  registrations: Registration[]; reg: Registration | null; setReg: (id: string) => void; can: (m: Module, a?: Action) => boolean;
  ready: boolean; needsSetup: boolean; setupError: string; isSuper: boolean; isAdmin: boolean;
}
const C = createContext<Ctx | null>(null);
export const useApp = () => { const c = useContext(C); if (!c) throw new Error('AppProvider missing'); return c; };

export function AppProvider({ children }: { children: ReactNode }) {
  const qc = useQueryClient(); const [session, setSession] = useState<Session | null>(null), [loading, setLoading] = useState(true), [error, setError] = useState(''), [regId, setRegId] = useState(''); const user = useRef<string | null>(null);
  const reload = useCallback(async () => { try { setSession(await rpc<Session>('erp_get_session')); setError(''); } catch (e) { setError((e as Error).message); } finally { setLoading(false); } }, []);
  useEffect(() => {
    // The company, role and status always come from the database (the ERP's own session function), never from the browser.
    const on = (id: string | null) => { if (id === user.current && id) return; user.current = id; qc.clear(); if (!id) { setSession(null); setLoading(false); } else { setLoading(true); void reload(); } };
    void supabase.auth.getSession().then(({ data }) => on(data.session?.user.id ?? null));
    const { data } = supabase.auth.onAuthStateChange((_e, s) => { setTimeout(() => on(s?.user.id ?? null), 0); });
    return () => data.subscription.unsubscribe();
  }, [qc, reload]);
  const ok = session?.status === 'authorized', company = ok ? session?.company ?? null : null;
  const setup = useQuery({ queryKey: ['setup', company?.id], enabled: !!company, retry: false, staleTime: 60_000, queryFn: async () => { const [perms, regs] = await Promise.all([rpc<Record<Module, Record<Action, boolean>>>('gst_my_permissions'), all<Registration>('gst_registrations', '*', (q) => q.eq('company_id', company!.id))]); return { perms, regs }; } });
  const registrations = useMemo(() => setup.data?.regs ?? [], [setup.data]);
  const key = `argus.gst.reg.${company?.id}`;
  const reg = registrations.find((r) => r.id === regId) ?? registrations.find((r) => r.id === (company ? localStorage.getItem(key) : '')) ?? registrations.find((r) => r.is_default) ?? registrations[0] ?? null;
  const value: Ctx = {
    session, loading, error, reload, company, companies: session?.companies ?? [], registrations, reg,
    signIn: async () => { const { error: e } = await supabase.auth.signInWithOAuth({ provider: 'google', options: { redirectTo: window.location.origin + '/', queryParams: { prompt: 'select_account' } } }); if (e) setError(e.message); },
    signOut: async () => { await supabase.auth.signOut({ scope: 'local' }); qc.clear(); setSession(null); },
    setCompany: async (id) => { await rpc('erp_set_active_company', { p_company_id: id }); setRegId(''); qc.clear(); await reload(); },
    setReg: (id) => { setRegId(id); try { localStorage.setItem(key, id); } catch { /* storage blocked */ } },
    can: (m, a = 'view') => setup.data?.perms?.[m]?.[a] ?? false,
    ready: !!setup.data, needsSetup: setupMissing(setup.error), setupError: setup.error && !setupMissing(setup.error) ? (setup.error as Error).message : '',
    isSuper: session?.user?.role === 'SUPER_ADMIN', isAdmin: ['SUPER_ADMIN', 'COMPANY_ADMIN'].includes(session?.user?.role ?? ''),
  };
  return <C.Provider value={value}>{children}</C.Provider>;
}
/** A query tied to the company and registration on screen, so switching never shows another company's rows. */
export function useData<T>(key: unknown[], fn: () => Promise<T>, enabled = true) { const { company, reg, ready } = useApp(); return useQuery<T>({ queryKey: [...key, company?.id, reg?.id], queryFn: fn, enabled: ready && !!company && enabled }); }
/** The environment in use per service of a GSTIN. Missing = not connected, also when the connection tables do not exist yet. */
export function useConnections(regId?: string) { const { reg } = useApp(); const id = regId ?? reg?.id; return useData(['conn', id], async () => { try { return await rpc<Partial<Record<Service, 'SANDBOX' | 'PRODUCTION'>>>('gst_connection_status', { p_registration: id }); } catch (e) { if (setupMissing(e)) return {}; throw e; } }, !!id).data; }
