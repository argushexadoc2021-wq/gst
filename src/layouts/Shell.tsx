import { useState, type ReactNode } from 'react';
import { NavLink } from 'react-router-dom';
import { ArrowLeftRight, BarChart3, FileCheck2, FileText, History, LayoutDashboard, LogOut, Menu, Settings, Truck, Users, ScrollText } from 'lucide-react';
import { toast } from 'sonner';
import clsx from 'clsx';
import { Logo, PoweredBy } from '@/components/Brand';
import { useApp, useConnections } from '@/hooks/useApp';
import type { Module } from '@/types';
const NAV: [string, string, typeof FileText, Module | null][] = [['/', 'Dashboard', LayoutDashboard, null], ['/invoices', 'GST Invoices', FileText, 'gst-invoices'], ['/returns', 'GST Returns', FileCheck2, 'gst-returns'], ['/challans', 'Delivery Challans', ScrollText, 'gst-dc'], ['/eway', 'E-Way Bills', Truck, 'gst-eway'], ['/reconciliation', 'Reconciliation', ArrowLeftRight, 'gst-recon'], ['/reports', 'Reports', BarChart3, 'gst-reports'], ['/settings', 'Company & GST Settings', Settings, 'gst-settings'], ['/users', 'Users & Permissions', Users, null], ['/audit', 'Audit History', History, 'gst-audit']];
/** Always on screen, so a sandbox is never mistaken for the real government systems. */
function Connected() {
  const c = useConnections(), { can } = useApp(); if (!c) return null; const v = Object.values(c), n = v.length, live = v.filter((x) => x === 'PRODUCTION').length; const text = !n ? 'GST portal: not connected' : live === n ? `GST portal: production${n < 3 ? ` (${n} of 3)` : ''}` : live ? `GST portal: ${live} production, ${n - live} sandbox` : `GST portal: sandbox, test only`;
  const tip = ([['EINVOICE', 'E-invoice'], ['EWAY', 'E-way bill'], ['RETURNS', 'Returns']] as const).map(([k, l]) => `${l}: ${c[k] === 'PRODUCTION' ? 'production' : c[k] === 'SANDBOX' ? 'sandbox' : 'not connected'}`).join('\n'); const cls = clsx('ml-auto whitespace-nowrap rounded px-2 py-0.5 text-xs font-medium', !n ? 'bg-slate-100 text-slate-700' : live === n ? 'bg-emerald-50 text-emerald-800' : 'bg-amber-100 text-amber-900');
  return can('gst-settings') ? <NavLink to="/settings?tab=api" title={tip} className={cls}>{text}</NavLink> : <span title={tip} className={cls}>{text}</span>;
}
export function Shell({ children }: { children: ReactNode }) {
  const a = useApp(); const [open, setOpen] = useState(false); const ok = a.ready && !!a.company;
  return <div className="flex min-h-screen flex-col lg:pl-52">
    {open && <button aria-label="Close menu" className="fixed inset-0 z-20 bg-slate-900/30 lg:hidden" onClick={() => setOpen(false)} />}
    <aside className={clsx('fixed inset-y-0 left-0 z-30 flex w-52 flex-col bg-brand-900 text-white transition-transform lg:visible lg:translate-x-0', !open && 'invisible -translate-x-full')}>
      <div className="border-b border-white/10 px-3 py-3"><Logo className="mx-auto w-28" /><div className="mt-2 text-center text-xs font-medium text-white/80">GST &amp; Logistics</div></div>
      <nav className="flex-1 space-y-0.5 overflow-y-auto p-2">{NAV.filter(([p, , , m]) => p === '/' || (ok && (p === '/users' ? a.isAdmin : m && a.can(m)))).map(([to, l, I]) => <NavLink key={to} to={to} end={to === '/'} onClick={() => setOpen(false)} className={({ isActive }) => clsx('flex items-center gap-2 rounded px-2.5 py-1.5 text-[13px]', isActive ? 'bg-white/15 font-medium' : 'text-white/80 hover:bg-white/10')}><I className="h-4 w-4 shrink-0" />{l}</NavLink>)}</nav>
      <div className="border-t border-white/10 p-3 text-xs"><div className="truncate">{a.session?.user?.full_name || a.session?.email}</div><button className="mt-1 flex items-center gap-1 text-white/70 hover:text-white" onClick={() => void a.signOut()}><LogOut className="h-3.5 w-3.5" />Sign out</button></div>
      <PoweredBy dark className="border-t border-white/10 px-2 py-2" />
    </aside>
    <div className="sticky top-0 z-10 flex min-h-12 flex-wrap items-center gap-2 border-b border-line bg-white px-3 py-1.5">
      <button className="btn btn-ghost px-2 lg:hidden" aria-label="Open menu" onClick={() => setOpen(true)}><Menu className="h-4 w-4" /></button>
      {a.companies.length ? <select aria-label="Company" title="Also changes the company selected in the ERP" className="input w-56" value={a.company?.id ?? ''} onChange={(e) => void a.setCompany(e.target.value).catch((x) => toast.error(x.message))}><option value="" disabled>Select a company</option>{a.companies.map((c) => <option key={c.id} value={c.id}>{c.company_name}</option>)}</select> : <span className="font-medium">{a.company?.company_name}</span>}
      {a.registrations.length > 0 && <select aria-label="GST registration" className="input w-64" value={a.reg?.id ?? ''} onChange={(e) => a.setReg(e.target.value)}>{a.registrations.map((r) => <option key={r.id} value={r.id}>{r.gstin} · {r.trade_name || r.legal_name}</option>)}</select>}
      {a.session?.demo?.active && <span className="rounded bg-amber-100 px-2 py-0.5 text-xs font-medium text-amber-900">Demo company</span>}
      {a.reg && <Connected />}
    </div>
    <main className="mx-auto w-full max-w-[1500px] flex-1 p-3 sm:p-4">{children}</main>
    <footer className="border-t border-line bg-white py-1.5 print:hidden"><PoweredBy /></footer>
  </div>;
}
