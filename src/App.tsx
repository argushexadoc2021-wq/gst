import { Component, lazy, Suspense, type ReactNode } from 'react';
import { Navigate, Route, Routes } from 'react-router-dom';
import { useApp } from '@/hooks/useApp';
import { configured } from '@/services/supabase';
import { BiLogo, PoweredBy } from '@/components/Brand';
import { Empty, ErrorBox, Loading, Notice } from '@/components/ui';
import { Shell } from '@/layouts/Shell';
import type { Module } from '@/types';
const page = (f: () => Promise<any>, n: string) => lazy(() => f().then((m) => ({ default: m[n] })));
const inv = () => import('@/pages/Invoices'), dc = () => import('@/pages/DeliveryChallans'), ret = () => import('@/pages/GSTReturns'), set = () => import('@/pages/Settings');
const ErpPreview = page(() => import('@/pages/ErpPreview'), 'ErpPreview'), Dashboard = page(() => import('@/pages/Dashboard'), 'Dashboard'), Invoices = page(inv, 'Invoices'), InvoiceEdit = page(inv, 'InvoiceEdit'), InvoiceView = page(inv, 'InvoiceView'), Challans = page(dc, 'Challans'), ChallanEdit = page(dc, 'ChallanEdit'), ChallanView = page(dc, 'ChallanView'), Eways = page(() => import('@/pages/EWayBills'), 'Eways'), EwayNew = page(() => import('@/pages/EWayBills'), 'EwayNew'), Returns = page(ret, 'Returns'), ReturnView = page(ret, 'ReturnView'), Recon = page(() => import('@/pages/Reconciliation'), 'Recon'), Reports = page(() => import('@/pages/Reports'), 'Reports'), Settings = page(set, 'Settings'), Users = page(set, 'Users'), Audit = page(set, 'Audit');

class Boundary extends Component<{ children: ReactNode }, { e?: Error }> { state: { e?: Error } = {}; static getDerivedStateFromError(e: Error) { return { e }; } render() { return this.state.e ? <div className="mx-auto max-w-xl pt-20"><ErrorBox e={this.state.e} retry={() => window.location.reload()} /></div> : this.props.children; } }
const Center = ({ children }: { children: ReactNode }) => <main className="grid min-h-screen place-items-center p-4"><div className="card w-full max-w-sm space-y-4 p-6"><div className="text-center"><BiLogo className="mx-auto w-64 max-w-full" /><h1 className="text-[13px] font-medium text-slate-600">GST &amp; Logistics</h1></div>{children}<PoweredBy className="border-t border-line pt-4" /></div></main>;
const WHY: Record<string, string> = { not_registered: 'This Google account is not a CNCFORGE user. Ask your administrator to add it in the ERP.', inactive: 'Your account is inactive.', company_inactive: 'Your company is inactive.', not_google: 'Sign in with Google, as in the ERP.', account_conflict: 'This email is linked to another sign-in. Contact your administrator.' };
const Guard = ({ m, children }: { m: Module; children: ReactNode }) => { const { can } = useApp(); return can(m) ? <>{children}</> : <Empty title="You do not have access to this page">Ask your company administrator for GST permissions.</Empty>; };

export default function App() {
  const a = useApp();
  if (!configured) return <Center><Notice>Set VITE_SUPABASE_URL and VITE_SUPABASE_ANON_KEY to the existing CNCFORGE project, then restart.</Notice></Center>;
  if (a.loading) return <Loading label="Signing in" />;
  if (!a.session) return <Center>{a.error && <ErrorBox e={a.error} />}<p className="text-[13px] text-slate-600">Use the same Google account as in CNCFORGE ERP.</p><button className="btn btn-primary w-full" onClick={() => void a.signIn()}>Sign in with Google</button></Center>;
  if (a.session.status !== 'authorized') return <Center><p className="text-[13px]">{WHY[a.session.status] ?? 'You cannot sign in with this account.'}</p><p className="text-xs text-slate-500">{a.session.email}</p><button className="btn btn-secondary w-full" onClick={() => void a.signOut()}>Use another account</button></Center>;
  const g = (m: Module, el: ReactNode) => <Guard m={m}>{el}</Guard>;
  return <Boundary><Shell>
    {!a.company ? <Empty title="Select a company in the top bar" /> : a.needsSetup ? <Suspense fallback={<Loading />}><ErpPreview key={a.company.id} /></Suspense> : a.setupError ? <ErrorBox e={a.setupError} /> : !a.ready ? <Loading /> :
      <Suspense fallback={<Loading />}><Routes>
        <Route path="/" element={<Dashboard />} />
        <Route path="/invoices" element={g('gst-invoices', <Invoices />)} /><Route path="/invoices/new" element={g('gst-invoices', <InvoiceEdit key="new" />)} /><Route path="/invoices/:id/edit" element={g('gst-invoices', <InvoiceEdit key="edit" />)} /><Route path="/invoices/:id" element={g('gst-invoices', <InvoiceView />)} />
        <Route path="/returns" element={g('gst-returns', <Returns />)} /><Route path="/returns/:id" element={g('gst-returns', <ReturnView />)} />
        <Route path="/challans" element={g('gst-dc', <Challans />)} /><Route path="/challans/new" element={g('gst-dc', <ChallanEdit key="new" />)} /><Route path="/challans/:id/edit" element={g('gst-dc', <ChallanEdit key="edit" />)} /><Route path="/challans/:id" element={g('gst-dc', <ChallanView />)} />
        <Route path="/eway" element={g('gst-eway', <Eways />)} /><Route path="/eway/new" element={g('gst-eway', <EwayNew />)} />
        <Route path="/reconciliation" element={g('gst-recon', <Recon />)} /><Route path="/reports" element={g('gst-reports', <Reports />)} /><Route path="/settings" element={g('gst-settings', <Settings />)} /><Route path="/users" element={a.isAdmin ? <Users /> : <Empty title="Only administrators can manage permissions" />} /><Route path="/audit" element={g('gst-audit', <Audit />)} />
        <Route path="*" element={<Navigate to="/" replace />} />
      </Routes></Suspense>}
  </Shell></Boundary>;
}
