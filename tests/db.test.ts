// Integration tests against a THROWAWAY PostgreSQL holding the CNCFORGE schema + the gst migrations.
// Needs TEST_DATABASE_URL on localhost; never point it at Supabase (refused below).
import { afterAll, beforeAll, describe, expect, it } from 'vitest';
import pg from 'pg';
const url = process.env.TEST_DATABASE_URL ?? '';
if (url && !/@?(127\.0\.0\.1|localhost)[:/]/.test(url)) throw new Error('TEST_DATABASE_URL must be a local throwaway database');
pg.types.setTypeParser(1700, Number); pg.types.setTypeParser(20, Number); pg.types.setTypeParser(1082, (v) => v);
const d = url ? describe : describe.skip;
const db = new pg.Client({ connectionString: url });
type U = { id: string; auth: string };
const users: Record<string, U> = {}; const co: Record<string, string> = {};
export const checksum = (g14: string) => { const cs = '0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZ'; let s = 0; [...g14].forEach((c, i) => { const v = cs.indexOf(c) * (i % 2 ? 2 : 1); s += Math.floor(v / 36) + (v % 36); }); return g14 + cs[(36 - (s % 36)) % 36]; };
const OWN = checksum('33AAAAA0000A1Z'), OWN2 = checksum('29AAAAA0000A1Z'), TN = checksum('33BBBBB1111B1Z'), KA = checksum('29CCCCC2222C1Z'), SUP = checksum('33DDDDD3333D1Z');

async function as<T = any>(who: string | null, sql: string, args: unknown[] = []): Promise<T[]> {
  await db.query('begin');
  try {
    if (who) { await db.query(`select set_config('request.jwt.claims',$1,true)`, [JSON.stringify({ sub: users[who].auth, role: 'authenticated', amr: [{ method: 'oauth' }] })]); await db.query('set local role authenticated'); }
    const r = await db.query(sql, args as any[]); await db.query('commit'); return r.rows as T[];
  } catch (e) { await db.query('rollback'); throw e; }
}
const call = async (who: string, fn: string, args: Record<string, unknown> = {}) => {
  const k = Object.keys(args); const rows = await as(who, `select public.${fn}(${k.map((x, i) => `${x} => $${i + 1}`).join(', ')}) r`, k.map((x) => { const v = args[x]; return v !== null && typeof v === 'object' && !Array.isArray(v) ? JSON.stringify(v) : v; })); return rows[0].r;
};
const one = async (sql: string, a: unknown[] = []) => (await as(null, sql, a))[0];
const service = async (sql: string, a: unknown[]) => { await db.query('begin'); try { await db.query('set local role service_role'); await db.query(sql, a as any[]); await db.query('commit'); } catch (e) { await db.query('rollback'); throw e; } };
/** A provider profile and a tested, active connection, as the gateway leaves them. */
const connect = async (registration: string, svc: string, env: string, active = true) => {
  const pid = (await one(`insert into gst_api_providers(name,service,environment,base_url) values ('TestGSP',$1,$2,'https://gsp.test') on conflict (name,service,environment) do update set active=true returning id`, [svc, env])).id;
  const id = await call('admin', 'gst_save_connection', { p_registration: registration, p_provider: pid, p_secret: 'v1.AAAA.BBBB', p_fields: ['client_id'] }); await login(id); if (active) await call('admin', 'gst_switch_connection', { p_id: id, p_active: true }); return id as string;
};
const finish = (log: string, st: string, env: string, res: any, err: string | null = null) => service('select gst_api_finish($1,$2,$3,$4,$5,$5,null,$6)', [log, st, env, 'test', JSON.stringify(res), err]);
const login = async (id: string, ok = true) => { const env = (await one('select environment e from gst_api_connections where id=$1', [id])).e; const b = await call('admin', 'gst_api_begin', { p_op: 'connection.test', p_record: id }); await finish(b.log_id, ok ? 'SUCCESS' : 'FAILED', env, ok ? { authenticated: true } : {}, ok ? null : 'bad login'); };
const age = async (log: string) => { await as(null, `update gst_api_logs set started_at=now()-interval '1 hour' where id=$1`, [log]); };
let reg = '', reg2 = ''; const today = new Date().toISOString().slice(0, 10); const M = '2026-11-01';
const buyer = (g: string | null, st = '33') => ({ name: 'Cust ' + st, gstin: g, address: '1 Street, City 641001', city: 'City', pincode: '641001', state_code: st });
const item = (o = {}) => ({ item_name: 'Bracket', hsn: '732690', quantity: 10, rate: 100, gst_rate: 18, uqc: 'NOS', ...o });
const draft = (o: any = {}) => ({ registration_id: reg, doc_kind: 'INV', doc_date: '2026-11-10', supply_type: 'B2B', pos: '33', source: 'MANUAL', buyer: buyer(TN), items: [item()], ...o });
const issue = async (o: any = {}, who = 'admin') => { const id = await call(who, 'gst_save_document', { p: draft(o) }); await call(who, 'gst_document_action', { p_id: id, p_action: 'validate' }); await call(who, 'gst_document_action', { p_id: id, p_action: 'approve' }); const r = await call(who, 'gst_issue_document', { p_id: id }); return { ...r, id }; };
const erpInvoice = async (o: any = {}) => (await one(`insert into cnc_invoices(company_id,invoice_no,invoice_type,invoice_date,customer_name,customer_gstin,billing_address,place_of_supply,basic_value,taxable_value,cgst,sgst,igst,amount,status) values ($1,$2,$3,$4,'ERP Cust',$5,'2 Road 641002',$6,1000,1000,$7,$7,$8,$9,'Sent') returning id::text`, [o.company ?? co.a, o.no, o.type ?? 'Sales Invoice', o.date ?? '2026-10-05', o.gstin ?? TN, o.pos ?? 'Tamil Nadu (33)', o.igst ? 0 : 90, o.igst ?? 0, 1180])).id as string;
const erpLine = (id: string, c = co.a, rate = 18) => one(`insert into cnc_invoice_items(company_id,invoice_id,line_no,description,hsn,quantity,unit,rate,gst_rate,amount) values ($1,$2,1,'Part','732690',10,'Nos',100,$3,1000) returning id`, [c, id, rate]);

d('GST database', () => {
  beforeAll(async () => {
    await db.connect();
    const c = async (n: string) => (await one(`insert into companies(company_name,code) values ($1,$1) returning id`, [n])).id;
    co.a = await c('TESTA'); co.b = await c('TESTB');
    const u = async (k: string, role: string, company: string | null) => { const a = (await one(`insert into auth.users(email) values ($1) returning id`, [k + '@t.test'])).id; await one(`insert into auth.identities(user_id,provider,identity_data) values ($1,'google',$2) returning id`, [a, { email: k + '@t.test' }]); users[k] = { auth: a, id: (await one(`insert into company_users(auth_user_id,email,full_name,role,company_id) values ($1,$2,$3,$4,$5) returning id`, [a, k + '@t.test', k, role, company])).id }; };
    await u('admin', 'COMPANY_ADMIN', co.a); await u('adminb', 'COMPANY_ADMIN', co.b); await u('clerk', 'USER', co.a); await u('super', 'SUPER_ADMIN', null);
    const r = (g: string, o = {}) => ({ p: { gstin: g, legal_name: 'Test Co', address: '9 Works Rd', city: 'Coimbatore', pincode: '641004', aggregate_turnover: 60000000, ...o } });
    reg = await call('admin', 'gst_save_registration', r(OWN)); reg2 = await call('admin', 'gst_save_registration', r(OWN2, { filing_frequency: 'QUARTERLY' })); await call('adminb', 'gst_save_registration', r(SUP));
    await as(null, `insert into cnc_customers(id,company_id,name,gst) values ('C1',$1,'SO Cust','${TN}')`, [co.a]);
    await as(null, `insert into cnc_parts(id,company_id,part_no,part_name,stock_qty) values ('P1',$1,'PN1','Widget',0)`, [co.a]);
    for (const n of ['1', '2']) await as(null, `insert into cnc_sales_orders(id,company_id,order_no,customer,customer_id,part_name,part_no,quantity) values ($2,$1,$2,'SO Cust','C1','Widget','PN1',50)`, [co.a, 'SO' + n]);
    await as(null, `select erp_insert_movement($1,'PART','P1','Opening','IN',100,null,'test','t1','T1',null,'2026-04-01','t')`, [co.a]);
  });
  afterAll(async () => { await db.end(); });
  const stock = async () => (await one(`select stock_qty from cnc_parts where id='P1'`)).stock_qty;

  describe('access', () => {
    it('shows each company only its own rows and blocks direct writes', async () => {
      expect((await as('adminb', 'select gstin from gst_registrations')).map((x: any) => x.gstin)).toEqual([SUP]);
      expect((await as('admin', 'select 1 from gst_registrations')).length).toBe(2);
      await expect(as('admin', `update gst_registrations set legal_name='x'`)).rejects.toThrow(/permission denied/);
      await expect(call('adminb', 'gst_save_document', { p: draft() })).rejects.toThrow(/registration not found/);
    });
    it('gives anonymous callers nothing', async () => {
      await db.query('begin'); await db.query('set local role anon'); await expect(db.query('select * from gst_documents')).rejects.toThrow(/permission denied/); await db.query('rollback');
      await db.query('begin'); await db.query('set local role anon'); await expect(db.query(`select gst_save_document('{}')`)).rejects.toThrow(/permission denied/); await db.query('rollback');
    });
    it('keeps internal and service functions away from users', async () => {
      for (const s of [`select gst_write_document('{}',null)`, `select gst_api_finish(gen_random_uuid(),'SUCCESS','PRODUCTION','x','{}','{}')`, `select gst_audit(null,'','','','','','')`]) await expect(as('admin', s)).rejects.toThrow(/permission denied/);
    });
    it('applies granular user permissions, independent of an ERP permission save', async () => {
      await expect(call('clerk', 'gst_save_document', { p: draft() })).rejects.toThrow(/permission/);
      await call('admin', 'gst_save_user_permissions', { p_user: users.clerk.id, p: { 'gst-invoices': { view: true, create: true, edit: true } } });
      const id = await call('clerk', 'gst_save_document', { p: draft() });
      await call('clerk', 'gst_document_action', { p_id: id, p_action: 'validate' });
      await expect(call('clerk', 'gst_document_action', { p_id: id, p_action: 'approve' })).rejects.toThrow(/approve permission/);
      await call('admin', 'erp_save_permissions', { p_user_id: users.clerk.id, p_permissions: { invoices: { view: true } } });
      expect((await call('clerk', 'gst_my_permissions'))['gst-invoices'].create).toBe(true);
      await expect(call('clerk', 'gst_save_user_permissions', { p_user: users.clerk.id, p: {} })).rejects.toThrow(/administrators/);
      await expect(call('adminb', 'gst_save_user_permissions', { p_user: users.clerk.id, p: {} })).rejects.toThrow(/Not authorized/);
      await call('admin', 'gst_document_action', { p_id: id, p_action: 'discard', p_reason: 'test' });
    });
    it('makes a super admin pick a company', async () => {
      await expect(call('super', 'gst_save_document', { p: draft() })).rejects.toThrow(/Select a company/);
      await as('super', `select erp_set_active_company($1)`, [co.b]); expect((await as('super', 'select gstin from gst_registrations')).length).toBe(1);
    });
    it('lets only a super admin change statutory rules', async () => {
      const p = { rule_key: 'ewb_threshold', value: 50000, effective_from: '2018-04-01', source: 'CGST Rule 138(1)' };
      await expect(call('admin', 'gst_save_rule', { p })).rejects.toThrow(/Super Admin/); await call('super', 'gst_save_rule', { p });
    });
  });

  describe('invoices', () => {
    it('validates GSTIN check digits', async () => { const q = async (g: string) => (await one('select gst_gstin_valid($1) v', [g])).v; expect(await q(OWN)).toBe(true); expect(await q(OWN.slice(0, 14) + (OWN[14] === 'A' ? 'B' : 'A'))).toBe(false); expect(await q('33AAAAA')).toBe(false); });
    it('issues an intra-state invoice as ONE balanced ERP invoice', async () => {
      const n0 = (await one('select count(*) n from cnc_invoices')).n; const r = await issue({ items: [item({ rate: 100.55, quantity: 3 })] });
      const g = await one('select * from gst_documents where id=$1', [r.id]); const e = await one('select * from cnc_invoices where id::text=$1', [g.erp_invoice_id]);
      expect((await one('select count(*) n from cnc_invoices')).n).toBe(n0 + 1);
      expect([g.taxable, g.cgst, g.sgst, g.igst, g.total]).toEqual([301.65, 27.15, 27.15, 0, 356]); expect([e.taxable_value, e.cgst, e.sgst, e.igst, e.amount]).toEqual([301.65, 27.15, 27.15, 0, 356]);
      const j = await one(`select sum(l.debit) d, sum(l.credit) c from journal_entry_lines l join journal_entries h on h.id=l.journal_entry_id where h.source_type='invoice' and h.source_id=$1`, [g.erp_invoice_id]); expect(j.d).toBe(356); expect(j.c).toBe(356);
      await expect(call('admin', 'gst_issue_document', { p_id: r.id })).rejects.toThrow(/already issued/);
    });
    it('charges IGST inter-state although the ERP company has no state code', async () => { const r = await issue({ pos: '29', buyer: buyer(KA, '29') }); const e = await one('select i.* from cnc_invoices i join gst_documents g on g.erp_invoice_id=i.id::text where g.id=$1', [r.id]); expect([e.cgst, e.sgst, e.igst, e.amount]).toEqual([0, 0, 180, 1180]); });
    it('handles SEZ, reverse charge, exempt and cess', async () => {
      const c = async (st: string, pos: string, rc: boolean, i: any) => (await one('select gst_compute($1,$2,$3,$4,true,$5) r', ['33', st, pos, rc, JSON.stringify([i])])).r.totals;
      expect(await c('SEZWP', '33', false, item())).toMatchObject({ igst: 180, cgst: 0, total: 1180 }); expect(await c('SEZWOP', '33', false, item())).toMatchObject({ igst: 0, total: 1000 });
      expect(await c('B2B', '33', true, item())).toMatchObject({ cgst: 90, sgst: 90, total: 1000 }); expect(await c('B2B', '33', false, item({ supply_class: 'EXEMPT' }))).toMatchObject({ cgst: 0, total: 1000 }); expect(await c('B2B', '29', false, item({ cess_rate: 5 }))).toMatchObject({ igst: 180, cess: 50, total: 1230 });
    });
    it('reports missing HSN, wrong rate, bad GSTIN and blocks approval', async () => {
      const id = await call('admin', 'gst_save_document', { p: draft({ buyer: buyer('33BBBBB1111B1Z0'), items: [item({ hsn: '', gst_rate: 32 })] }) }); const v = await call('admin', 'gst_document_action', { p_id: id, p_action: 'validate' });
      expect(v.errors.join('|')).toMatch(/HSN\/SAC is missing.*32% is not a GST rate/); await expect(call('admin', 'gst_document_action', { p_id: id, p_action: 'approve' })).rejects.toThrow(/validated/); await call('admin', 'gst_document_action', { p_id: id, p_action: 'discard', p_reason: 'x' });
    });
    it('freezes an issued document, even for the database owner', async () => {
      const r = await issue(); await expect(as(null, `update gst_documents set total=1 where id=$1`, [r.id])).rejects.toThrow(/locked/); await expect(as(null, `delete from gst_documents where id=$1`, [r.id])).rejects.toThrow(/cannot be deleted/); await expect(as(null, `update gst_document_items set rate=1 where document_id=$1`, [r.id])).rejects.toThrow(/locked/); await expect(as(null, `delete from gst_audit_logs`)).rejects.toThrow(/cannot be changed/);
    });
    it('links existing ERP invoices without changing them and never twice', async () => {
      const id = await erpInvoice({ no: 'INV-90001' }); await erpLine(id); const before = await one('select to_jsonb(i) j from cnc_invoices i where id::text=$1', [id]);
      const [r] = await call('admin', 'gst_import_invoices', { p_registration: reg, p_ids: [id] }); expect(r).toMatchObject({ ok: true, errors: [] });
      for (const a of ['validate', 'approve']) await call('admin', 'gst_document_action', { p_id: r.document_id, p_action: a }); const n0 = (await one('select count(*) n from cnc_invoices')).n;
      expect((await call('admin', 'gst_issue_document', { p_id: r.document_id })).doc_no).toBe('INV-90001'); expect((await one('select count(*) n from cnc_invoices')).n).toBe(n0); expect((await one('select to_jsonb(i) j from cnc_invoices i where id::text=$1', [id])).j).toEqual(before.j);
      expect((await call('admin', 'gst_import_invoices', { p_registration: reg, p_ids: [id] }))[0].error).toMatch(/Already/);
      const foreign = await erpInvoice({ no: 'B-1', company: co.b }); expect((await call('admin', 'gst_import_invoices', { p_registration: reg, p_ids: [foreign] }))[0].error).toMatch(/not found/);
    });
    it('flags an ERP invoice whose tax type is wrong for its place of supply', async () => { const id = await erpInvoice({ no: 'INV-90002', gstin: KA, pos: 'Karnataka (29)' }); await erpLine(id); const [r] = await call('admin', 'gst_import_invoices', { p_registration: reg, p_ids: [id] }); expect(r.errors.join()).toMatch(/Tax type differs/); await call('admin', 'gst_document_action', { p_id: r.document_id, p_action: 'discard', p_reason: 'x' }); await as(null, `update cnc_invoices set cancelled=true where id::text=$1`, [id]); });
    it('warns before billing a sales order twice', async () => {
      const so = { source: 'SALES_ORDER', erp_sales_order_id: 'SO2', erp_sales_order_no: 'SO2', erp_customer_id: 'C1' }; await issue(so); await expect(issue(so)).rejects.toThrow(/REPEAT_BILLING/);
      const id = (await one(`select id from gst_documents where status='Approved' and erp_sales_order_id='SO2'`)).id; expect((await call('admin', 'gst_issue_document', { p_id: id, p_confirm_repeat: true })).status).toBe('Issued');
    });
    it('caps credit notes at the invoice value, posts notes to the ERP, and blocks cancelling the invoice', async () => {
      const inv = await issue(); const note = (k: string, q: number) => ({ doc_kind: k, original_document_id: inv.id, reason: 'Return', doc_date: '2026-11-12', items: [item({ quantity: q })] });
      const cn = await issue(note('CRN', 4)); const e = await one('select i.invoice_type t,i.credit_note_of o,i.amount from cnc_invoices i join gst_documents g on g.erp_invoice_id=i.id::text where g.id=$1', [cn.id]); expect(e).toMatchObject({ t: 'Credit Note', amount: 472 }); expect(e.o).toBeTruthy();
      const over = await call('admin', 'gst_save_document', { p: draft(note('CRN', 7)) }); expect((await call('admin', 'gst_document_action', { p_id: over, p_action: 'validate' })).errors.join()).toMatch(/exceed/); await call('admin', 'gst_document_action', { p_id: over, p_action: 'discard', p_reason: 'x' });
      expect((await issue(note('DBN', 1))).doc_no).toMatch(/^DN\/26-27\/0001$/); await expect(call('admin', 'gst_cancel_document', { p_id: inv.id, p_reason: 'x' })).rejects.toThrow(/notes exist/);
    });
    it('cancels in both places with a reason', async () => { const r = await issue(); await expect(call('admin', 'gst_cancel_document', { p_id: r.id, p_reason: ' ' })).rejects.toThrow(/reason/); await call('admin', 'gst_cancel_document', { p_id: r.id, p_reason: 'Wrong' }); expect((await one('select i.cancelled c from cnc_invoices i join gst_documents g on g.erp_invoice_id=i.id::text where g.id=$1', [r.id])).c).toBe(true); expect(await one(`select previous_status p,new_status n,reason r from gst_audit_logs where document_id=$1 and action='cancelled'`, [r.id])).toEqual({ p: 'Issued', n: 'Cancelled', r: 'Wrong' }); });
  });

  describe('challans and stock', () => {
    const dc = (o = {}) => ({ registration_id: reg, dc_date: '2026-11-15', movement_type: 'SUPPLY', erp_sales_order_id: 'SO1', erp_sales_order_no: 'SO1', erp_customer_id: 'C1', consignee: buyer(TN), ship_to: { state_code: '33', address: 'x' }, items: [item({ item_name: 'Widget' })], ...o });
    it('reduces stock once, at dispatch only, and returns it on cancel', async () => {
      const id = await call('admin', 'gst_save_challan', { p: dc() }); const act = (a: string, x = {}) => call('admin', 'gst_challan_action', { p_id: id, p_action: a, p_args: x }); expect(await stock()).toBe(100);
      await expect(act('dispatch')).rejects.toThrow(/approved/); await act('approve'); expect(await stock()).toBe(100); await act('dispatch'); expect(await stock()).toBe(90); await expect(act('dispatch')).rejects.toThrow(/approved/); expect(await stock()).toBe(90);
      await act('receive', { received: [6] }); expect((await one('select status from gst_challans where id=$1', [id])).status).toBe('Partially Received'); await act('cancel', { reason: 'x' }); expect(await stock()).toBe(100); expect((await as(null, `select action from gst_audit_logs where document_id=$1 order by id`, [id])).map((x: any) => x.action)).toEqual(['created', 'approve', 'dispatch', 'receive', 'cancel']);
    });
    it('rolls back completely when the ERP refuses the stock', async () => { await as(null, `drop trigger if exists t_guard on cnc_deliveries`); await as(null, `create trigger t_guard before insert on cnc_deliveries for each row execute function erp_validate_delivery_stock()`); /* the live ERP has the function but not the trigger */ const id = await call('admin', 'gst_save_challan', { p: dc({ items: [item({ item_name: 'Widget', quantity: 500 })] }) }); await call('admin', 'gst_challan_action', { p_id: id, p_action: 'approve' }); await expect(call('admin', 'gst_challan_action', { p_id: id, p_action: 'dispatch' })).rejects.toThrow(/exceeds available/); expect((await one('select status from gst_challans where id=$1', [id])).status).toBe('Approved'); expect(await stock()).toBe(100); });
    it('handles each movement type and its rules', async () => {
      for (const m of ['JOB_WORK', 'REPAIR', 'OUTSIDE_PROCESSING', 'SALES_RETURN', 'OTHER']) expect(await call('admin', 'gst_save_challan', { p: dc({ movement_type: m, erp_sales_order_id: null }) })).toBeTruthy();
      await expect(call('admin', 'gst_save_challan', { p: dc({ erp_sales_order_id: null }) })).rejects.toThrow(/sales order/); await expect(call('admin', 'gst_save_challan', { p: dc({ movement_type: 'STOCK_TRANSFER' }) })).rejects.toThrow(/same PAN/); expect(await call('admin', 'gst_save_challan', { p: dc({ movement_type: 'STOCK_TRANSFER', erp_sales_order_id: null, consignee: buyer(OWN2, '29') }) })).toBeTruthy();
    });
    it('takes the GSTIN from the customer record when the ERP challan has none', async () => {
      await as(null, `insert into cnc_deliveries(id,company_id,delivery_no,sales_order_id,sales_order_no,customer_id,customer_name,part_name,quantity,dispatch_qty,delivery_date,place_of_supply,unit,unit_price,status) values ('dlx',$1,'DC-NOGST','SO1','SO1','C1','SO Cust','Widget',1,1,'2026-10-09','Tamil Nadu (33)','Nos',100,'Delivered')`, [co.a]);
      const id = await call('admin', 'gst_import_challan', { p_registration: reg, p_delivery_no: 'DC-NOGST' }); expect((await one('select consignee from gst_challans where id=$1', [id])).consignee.gstin).toBe(TN);
    });
    it('links a multi-line ERP challan without touching stock', async () => {
      for (const n of [1, 2]) await as(null, `insert into cnc_deliveries(id,company_id,delivery_no,sales_order_id,sales_order_no,customer_id,customer_name,part_name,quantity,dispatch_qty,delivery_date,customer_gstin,place_of_supply,hsn,unit,unit_price,status) values ($2,$1,'DC-2026-0009','SO1','SO1','C1','SO Cust','Widget',5,5,'2026-10-09','${TN}','Tamil Nadu (33)','7326','Nos',100,'Delivered')`, [co.a, 'dl' + n]);
      const s = await stock(); const id = await call('admin', 'gst_import_challan', { p_registration: reg, p_delivery_no: 'DC-2026-0009' }); const c = await one('select * from gst_challans where id=$1', [id]); expect(c.items.length).toBe(2); expect([c.total_qty, c.taxable, c.status]).toEqual([10, 1000, 'Delivered']); expect(await stock()).toBe(s);
      await expect(call('admin', 'gst_challan_action', { p_id: id, p_action: 'cancel', p_args: { reason: 'x' } })).rejects.toThrow(/cannot be cancelled/);
    });
  });

  describe('e-way bills and provider calls', () => {
    const t = { mode: 'ROAD', vehicle_no: 'TN37AB1234', distance: 120, to_pincode: '641002' };
    const invoice = () => issue({ doc_date: today, items: [item({ quantity: 1000 })] });
    it('applies thresholds and special cases from the rules table', async () => {
      const small = await issue({ doc_date: today }); expect((await call('admin', 'gst_eway_check', { p_document: small.id, p_challan: null, p_transport: t })).required).toBe(false); const big = await invoice(); expect(await call('admin', 'gst_eway_check', { p_document: big.id, p_challan: null, p_transport: t })).toMatchObject({ required: true, errors: [] });
      const mid = await issue({ doc_date: today, items: [item({ quantity: 700 })] }); expect((await call('admin', 'gst_eway_check', { p_document: mid.id, p_challan: null, p_transport: t })).required).toBe(false); const inter = await issue({ doc_date: today, pos: '29', buyer: buyer(KA, '29'), items: [item({ quantity: 700 })] }); expect((await call('admin', 'gst_eway_check', { p_document: inter.id, p_challan: null, p_transport: t })).required).toBe(true);
      const jw = await call('admin', 'gst_save_challan', { p: { registration_id: reg, dc_date: today, movement_type: 'JOB_WORK', consignee: buyer(KA, '29'), items: [item({ quantity: 1 })] } }); await call('admin', 'gst_challan_action', { p_id: jw, p_action: 'approve' }); expect((await call('admin', 'gst_eway_check', { p_document: null, p_challan: jw, p_transport: t })).required).toBe(true);
    });
    it('records a portal e-way bill as MANUAL and rejects bad numbers', async () => {
      const i = await invoice(); const e = await call('admin', 'gst_prepare_eway', { p_document: i.id, p_challan: null, p_transport: t }); const rec = (a: any, x = 'record') => call('admin', 'gst_eway_manual', { p_id: e, p_action: x, a }); await expect(rec({ ewb_no: '123', ewb_date: today })).rejects.toThrow(/12 digits/);
      await rec({ ewb_no: '181234567890', ewb_date: new Date().toISOString(), valid_upto: new Date(Date.now() + 864e5).toISOString() }); expect(await one('select status,environment from gst_eway_bills where id=$1', [e])).toEqual({ status: 'Active', environment: 'MANUAL' });
      await expect(call('admin', 'gst_prepare_eway', { p_document: i.id, p_challan: null, p_transport: t })).rejects.toThrow(/already active/); await expect(call('admin', 'gst_cancel_document', { p_id: i.id, p_reason: 'x' })).rejects.toThrow(/e-way bill first/); await rec({ reason: 'x' }, 'cancel'); await call('admin', 'gst_prepare_eway', { p_document: i.id, p_challan: null, p_transport: t });
    });
    it('never sends twice, survives failure and settles a lost answer by lookup', async () => {
      const i = await invoice(); const e = await call('admin', 'gst_prepare_eway', { p_document: i.id, p_challan: null, p_transport: t }); await expect(call('admin', 'gst_api_begin', { p_op: 'eway.generate', p_record: e })).rejects.toThrow(/NOT_CONNECTED/); await connect(reg, 'EWAY', 'SANDBOX'); const begin = (op = 'eway.generate') => call('admin', 'gst_api_begin', { p_op: op, p_record: e });
      const a = await begin(); await expect(begin()).rejects.toThrow(/DUPLICATE_REQUEST/); await finish(a.log_id, 'FAILED', 'SANDBOX', {}, 'bad pin'); expect(await one('select status,last_error from gst_eway_bills where id=$1', [e])).toEqual({ status: 'Failed', last_error: 'bad pin' }); expect((await one('select status from gst_documents where id=$1', [i.id])).status).toBe('Issued');
      const b = await begin(); await finish(b.log_id, 'UNKNOWN', 'SANDBOX', {}); await expect(begin()).rejects.toThrow(/DUPLICATE_REQUEST/); await age(b.log_id);
      const l = await begin('eway.lookup'); await finish(l.log_id, 'SUCCESS', 'SANDBOX', { found: true, ewb_no: '191234567890', ewb_date: new Date().toISOString() }); expect((await one('select status from gst_eway_bills where id=$1', [e])).status).toBe('Active');
    });
    it('never lets a mock look registered', async () => {
      await as(null, `update gst_registrations set einvoice_enabled=true where id=$1`, [reg]); const i = await invoice(); expect(i.status).toBe('E-Invoice Pending'); const a = await call('admin', 'gst_api_begin', { p_op: 'einvoice.generate', p_record: i.id, p_mock: true }); expect(a.payload.ValDtls.TotInvVal).toBe(118000);
      await expect(finish(a.log_id, 'SUCCESS', 'MOCK', { irn: 'abc', ack_date: new Date() })).rejects.toThrow(/check constraint/); await finish(a.log_id, 'SUCCESS', 'MOCK', { irn: 'MOCK-abc', ack_date: new Date() }); expect((await one('select status from gst_documents where id=$1', [i.id])).status).toBe('E-Invoice Pending');
      await connect(reg, 'EINVOICE', 'PRODUCTION'); const b = await call('admin', 'gst_api_begin', { p_op: 'einvoice.generate', p_record: i.id }); await finish(b.log_id, 'SUCCESS', 'PRODUCTION', { irn: 'f'.repeat(64), ack_no: '1', ack_date: new Date() }); expect((await one('select status from gst_documents where id=$1', [i.id])).status).toBe('IRN Generated'); await expect(call('admin', 'gst_cancel_document', { p_id: i.id, p_reason: 'x' })).rejects.toThrow(/IRN first/);
      await as(null, `update gst_registrations set einvoice_enabled=false where id=$1`, [reg]);
    });
  });

  describe('connections', () => {
    const t = { mode: 'ROAD', vehicle_no: 'TN37AB1234', distance: 120, to_pincode: '641002' }; const conn = (id: string) => one('select status s, active a, last_error e from gst_api_connections where id=$1', [id]);
    const big = (o = {}) => issue({ doc_date: today, items: [item({ quantity: 1000 })], ...o }); const begin = (op: string, r: string, a = {}) => call('admin', 'gst_api_begin', { p_op: op, p_record: r, p_args: a });
    it('keeps profiles for the Super Admin and secrets from everyone', async () => {
      const p = { name: 'X', service: 'EWAY', environment: 'SANDBOX', base_url: 'https://x.test', paths: { AUTH: '/a' }, auth: {} }; await expect(call('admin', 'gst_save_provider', { p })).rejects.toThrow(/Super Admin/); await expect(call('super', 'gst_save_provider', { p: { ...p, base_url: 'http://x.test' } })).rejects.toThrow(/check constraint/); await expect(call('super', 'gst_save_provider', { p: { ...p, base_url: 'https://user@evil.test' } })).rejects.toThrow(/check constraint/); expect(await call('super', 'gst_save_provider', { p })).toBeTruthy();
      const id = await connect(reg, 'EWAY', 'SANDBOX'); await expect(as('admin', 'select * from gst_api_secrets')).rejects.toThrow(/permission denied/); for (const f of [`gst_connection_secret('${id}')`, `gst_connection_token('${id}',null,null)`]) await expect(as('admin', `select ${f}`)).rejects.toThrow(/permission denied/);
      await expect(call('admin', 'gst_save_connection', { p_registration: reg, p_provider: (await one('select provider_id p from gst_api_connections where id=$1', [id])).p, p_secret: 'plain password', p_fields: [] })).rejects.toThrow(/check constraint/); expect((await as('adminb', 'select 1 from gst_api_connections')).length).toBe(0); expect((await as('admin', 'select 1 from gst_api_connections')).length).toBe(1); await expect(call('adminb', 'gst_switch_connection', { p_id: id, p_active: false })).rejects.toThrow(/not found/); await expect(call('clerk', 'gst_save_connection', { p_registration: reg, p_provider: id, p_secret: null, p_fields: [] })).rejects.toThrow(/administrators/);
    });
    it('can be used only after the provider accepted a login', async () => {
      const id = await connect(reg2, 'EWAY', 'SANDBOX', false); expect(await conn(id)).toEqual({ s: 'CONNECTED', a: false, e: null }); await login(id, false); expect(await conn(id)).toEqual({ s: 'FAILED', a: false, e: 'bad login' }); await expect(call('admin', 'gst_switch_connection', { p_id: id, p_active: true })).rejects.toThrow(/Test the connection first/);
      await login(id); await call('admin', 'gst_switch_connection', { p_id: id, p_active: true }); const prod = await connect(reg2, 'EWAY', 'PRODUCTION'); expect([(await conn(id)).a, (await conn(prod)).a]).toEqual([false, true]); await call('super', 'erp_set_active_company', { p_company_id: co.a });
      const pr = await one('select p.* from gst_api_providers p join gst_api_connections c on c.provider_id=p.id where c.id=$1', [prod]); await call('super', 'gst_save_provider', { p: { ...pr, base_url: 'https://other.test' } }); expect(await conn(prod)).toMatchObject({ s: 'NOT_TESTED', a: false });
    });
    it('uses the connection of the GSTIN on the document, not of another one', async () => { await connect(reg2, 'EINVOICE', 'SANDBOX'); const i = await big(); await expect(begin('einvoice.generate', i.id)).rejects.toThrow(/NOT_CONNECTED/); const id = await connect(reg, 'EINVOICE', 'SANDBOX'); const b = await begin('einvoice.generate', i.id); expect([b.connection.id, b.gstin, b.environment]).toEqual([id, OWN, 'SANDBOX']); expect(JSON.stringify(b)).not.toContain('v1.'); await expect(finish(b.log_id, 'SUCCESS', 'PRODUCTION', {})).rejects.toThrow(/another environment/); await finish(b.log_id, 'SUCCESS', 'SANDBOX', { irn: 'a'.repeat(64), ack_date: new Date() });
      expect((await one('select status s from gst_documents where id=$1', [i.id])).s).toBe('Issued'); await connect(reg, 'EINVOICE', 'PRODUCTION'); const p = await begin('einvoice.generate', i.id); await finish(p.log_id, 'SUCCESS', 'PRODUCTION', { irn: 'b'.repeat(64), ack_date: new Date() }); expect((await one('select status s from gst_documents where id=$1', [i.id])).s).toBe('IRN Generated'); await expect(begin('einvoice.generate', i.id)).rejects.toThrow(/IRN Generated|already/); expect(await one('select reference_no r, registration_id g, document_no is not null d from gst_api_logs where id=$1', [p.log_id])).toEqual({ r: 'b'.repeat(64), g: reg, d: true });
      const c = await begin('einvoice.cancel', i.id, { reason: 'x' }); await finish(c.log_id, 'UNKNOWN', 'PRODUCTION', {}); await expect(begin('einvoice.cancel', i.id, { reason: 'x' })).rejects.toThrow(/DUPLICATE/); await age(c.log_id); const c2 = await begin('einvoice.cancel', i.id, { reason: 'x' }); await finish(c2.log_id, 'SUCCESS', 'PRODUCTION', {}); expect((await one('select status s from gst_documents where id=$1', [i.id])).s).toBe('Issued'); await expect(begin('einvoice.generate', i.id)).rejects.toThrow(/cannot be registered again/); });
    it('lets the real e-way bill follow a sandbox one, changes the transporter, and is not held by an unanswered question', async () => {
      const i = await big(); const place = await call('admin', 'gst_save_place', { p: { registration_id: reg, name: 'Unit 2', address: '5 Mill Rd', city: 'Tiruppur', pincode: '641601' } }); const other = await call('admin', 'gst_save_place', { p: { registration_id: reg2, name: 'BLR', address: '1 MG Rd', city: 'Bengaluru', pincode: '560001' } });
      await expect(call('admin', 'gst_prepare_eway', { p_document: i.id, p_challan: null, p_transport: { ...t, place_id: other } })).rejects.toThrow(/dispatch place/); const e = await call('admin', 'gst_prepare_eway', { p_document: i.id, p_challan: null, p_transport: { ...t, place_id: place } }); expect((await one('select payload p from gst_eway_bills where id=$1', [e])).p).toMatchObject({ fromPincode: 641601, transactionType: 3, fromGstin: OWN });
      await connect(reg, 'EWAY', 'SANDBOX'); const s = await begin('eway.generate', e); await finish(s.log_id, 'SUCCESS', 'SANDBOX', { ewb_no: '111234567890', ewb_date: new Date() }); await expect(begin('eway.generate', e)).rejects.toThrow(/is Active/); await connect(reg, 'EWAY', 'PRODUCTION'); await expect(begin('eway.cancel', e, { reason: 'x' })).rejects.toThrow(/sandbox mode/); const p = await begin('eway.generate', e); await finish(p.log_id, 'SUCCESS', 'PRODUCTION', { ewb_no: '121234567890', ewb_date: new Date(), valid_upto: new Date(Date.now() + 864e5) }); expect(await one('select environment e, ewb_no n from gst_eway_bills where id=$1', [e])).toEqual({ e: 'PRODUCTION', n: '121234567890' });
      await expect(begin('eway.transporter', e, { transporter_id: 'x', reason: 'r' })).rejects.toThrow(/15 characters/); const c = await begin('eway.transporter', e, { transporter_id: TN, transporter_name: 'ABC', reason: 'r' }); await finish(c.log_id, 'SUCCESS', 'PRODUCTION', {}); expect((await one('select transport t from gst_eway_bills where id=$1', [e])).t.transporter_id).toBe(TN);
      const q = await begin('eway.lookup', e); await finish(q.log_id, 'UNKNOWN', 'PRODUCTION', {}); expect((await one('select status s from gst_api_logs where id=$1', [q.log_id])).s).toBe('FAILED');
    });
    it('does not let sandbox numbers stop the real document', async () => { const i = await big(); await connect(reg, 'EWAY', 'SANDBOX'); const e = await call('admin', 'gst_prepare_eway', { p_document: i.id, p_challan: null, p_transport: t }); const s = await begin('eway.generate', e); await finish(s.log_id, 'SUCCESS', 'SANDBOX', { ewb_no: '131234567890', ewb_date: new Date() }); await call('admin', 'gst_cancel_document', { p_id: i.id, p_reason: 'x' }); const j = await big(), f = await call('admin', 'gst_prepare_eway', { p_document: j.id, p_challan: null, p_transport: t }); const u = await begin('eway.generate', f); await finish(u.log_id, 'SUCCESS', 'SANDBOX', { ewb_no: '141234567890', ewb_date: new Date() }); await call('admin', 'gst_eway_manual', { p_id: f, p_action: 'record', a: { ewb_no: '151234567890', ewb_date: new Date().toISOString() } }); expect(await one('select environment e, ewb_no n from gst_eway_bills where id=$1', [f])).toEqual({ e: 'MANUAL', n: '151234567890' }); await expect(call('admin', 'gst_cancel_document', { p_id: j.id, p_reason: 'x' })).rejects.toThrow(/Cancel the e-way bill first/); });
    it('files only in steps: accepted, then OTP, then ARN', async () => {
      await connect(reg, 'RETURNS', 'PRODUCTION'); await issue({ doc_date: '2026-10-10' }); const id = await call('admin', 'gst_prepare_return', { p_registration: reg, p_type: 'GSTR1', p_from: '2026-10-01' }); const act = (a: string, x = {}) => call('admin', 'gst_return_action', { p_id: id, p_action: a, a: x }); const st = async () => (await one('select status s from gst_return_periods where id=$1', [id])).s; const run = async (op: string, s: string, res: any, a = {}) => { const b = await begin(op, id, a); await finish(b.log_id, s, 'PRODUCTION', res); return b.log_id as string; };
      await expect(begin('return.submit', id)).rejects.toThrow(/approved first/); for (const a of ['validate', 'review', 'approve']) await act(a); expect(await st()).toBe('Approved'); await expect(begin('return.file', id)).rejects.toThrow(/can be filed when/);
      await run('return.submit', 'SUCCESS', { state: 'PROCESSING', reference: 'R1' }); expect(await st()).toBe('Processing'); await expect(begin('return.submit', id)).rejects.toThrow(/approved first/); await run('return.status', 'SUCCESS', { state: 'REJECTED' }); expect(await st()).toBe('Submission Failed'); await run('return.submit', 'SUCCESS', { state: 'PROCESSING' }); await run('return.status', 'SUCCESS', { state: 'READY' }); expect(await st()).toBe('Awaiting Authentication');
      await run('return.otp', 'SUCCESS', {}, { otp: '918273', pan: 'ABCDE1234F' }); expect(await st()).toBe('Awaiting Authentication'); await run('return.file', 'FAILED', {}); expect(await st()).toBe('Awaiting Authentication'); const f = await run('return.file', 'UNKNOWN', {}, { otp: '918273', pan: 'ABCDE1234F' }); expect(await st()).toBe('Pending Response'); await expect(act('send_back', { reason: 'x' })).rejects.toThrow(); await age(f);
      await run('return.status', 'SUCCESS', { state: 'READY' }); expect((await one('select status s from gst_api_logs where id=$1', [f])).s).toBe('RELEASED'); await run('return.file', 'SUCCESS', { state: 'PROCESSING' }); expect(await st()).toBe('Pending Response'); await run('return.status', 'SUCCESS', { state: 'FILED', arn: 'AA331026000001X' }); expect(await st()).toBe('Filed'); expect(await one('select arn a, filed_via v from gst_return_periods where id=$1', [id])).toEqual({ a: 'AA331026000001X', v: 'PRODUCTION' });
      await expect(begin('return.status', id)).rejects.toThrow(/already filed/); const all = JSON.stringify((await as(null, 'select * from gst_api_logs')).concat(await as(null, 'select * from gst_audit_logs'))); expect(all).not.toContain('918273'); expect(all).not.toContain('ABCDE1234F');
    });
    it('limits a user to the chosen GSTINs, for reading and writing', async () => {
      const save = (r: string[] | null, who = 'admin') => as(who, 'select gst_save_user_registrations($1,$2)', [users.clerk.id, r]); const all = { view: true, create: true, edit: true, approve: true }; await call('admin', 'gst_save_user_permissions', { p_user: users.clerk.id, p: { 'gst-invoices': all, 'gst-eway': all, 'gst-audit': all } }); const a = await big(), b = await big({ registration_id: reg2, pos: '29', buyer: buyer(KA, '29') }); expect((await as('clerk', 'select distinct registration_id from gst_documents')).length).toBe(2);
      await as(null, `update gst_api_connections set active=false`); await connect(reg2, 'EWAY', 'SANDBOX'); await expect(save([])).rejects.toThrow(/at least one/); await expect(save([reg], 'adminb')).rejects.toThrow(/Not authorized/); await expect(save([(await one('select id from gst_registrations where gstin=$1', [SUP])).id])).rejects.toThrow(/does not belong/); await expect(save([reg], 'clerk')).rejects.toThrow(/administrators/); await save([reg2]);
      expect((await as('clerk', 'select id from gst_registrations')).map((x: any) => x.id)).toEqual([reg2]); expect((await as('clerk', 'select distinct registration_id r from gst_documents')).map((x: any) => x.r)).toEqual([reg2]); expect((await as('clerk', 'select 1 from gst_document_items where document_id=$1', [a.id])).length).toBe(0); expect((await as('clerk', 'select 1 from gst_document_items where document_id=$1', [b.id])).length).toBe(1); expect((await as('clerk', 'select 1 from gst_audit_logs where document_id=$1', [a.id])).length).toBe(0); expect((await as('clerk', 'select 1 from gst_audit_logs where document_id=$1', [b.id])).length).toBeGreaterThan(0);
      for (const [f, x] of [['gst_save_document', { p: draft() }], ['gst_einvoice_payload', { p_id: a.id }], ['gst_eway_check', { p_document: a.id, p_challan: null, p_transport: t }], ['gst_prepare_eway', { p_document: a.id, p_challan: null, p_transport: t }], ['gst_api_begin', { p_op: 'einvoice.lookup', p_record: a.id }], ['gst_cancel_document', { p_id: a.id, p_reason: 'x' }]] as [string, any][]) await expect(call('clerk', f, x), f).rejects.toThrow(f === 'gst_cancel_document' ? /access to this GSTIN|Invoice edit permission/ : /access to this GSTIN/); await expect(call('clerk', 'gst_connection_status', { p_registration: reg })).rejects.toThrow(/access to this GSTIN/); expect(await call('clerk', 'gst_connection_status', { p_registration: reg2 })).toEqual({ EWAY: 'SANDBOX' }); expect(await call('clerk', 'gst_eway_check', { p_document: b.id, p_challan: null, p_transport: t })).toBeTruthy();
      await save(null); expect((await as('clerk', 'select id from gst_registrations')).length).toBe(2);
    });
  });

  describe('purchases, GSTR-2B and returns', () => {
    const pur = (no: string, o = {}) => call('admin', 'gst_save_purchase', { p: { registration_id: reg, supplier_name: 'Sup', supplier_gstin: SUP, doc_no: no, doc_date: '2026-11-05', taxable: 1000, cgst: 90, sgst: 90, ...o } });
    const e2 = (no: string, o = {}) => ({ supplier_gstin: SUP, supplier_name: 'Sup', doc_type: 'INV', doc_no: no, doc_date: '2026-11-05', taxable: 1000, cgst: 90, sgst: 90, itc_available: true, ...o });
    it('classifies every kind of difference', async () => {
      await pur('A/001'); await pur('A-2'); await pur('A3'); await pur('X4', { taxable: 444, cgst: 39.96, sgst: 39.96 }); await pur('A5', { supplier_gstin: KA, taxable: 555, cgst: 49.95, sgst: 49.95 }); await pur('ONLYBOOKS', { taxable: 777 });
      const id = await call('admin', 'gst_import_2b', { p_registration: reg, p_period: M, p_file: 'f', p_hash: 'h1', p_gstin: OWN, p_entries: JSON.stringify([e2('A001'), e2('A001'), e2('A2', { taxable: 1200, cgst: 108, sgst: 108 }), e2('A3', { cgst: 0, sgst: 0 }), e2('B4', { taxable: 444, cgst: 39.96, sgst: 39.96 }), e2('A5', { taxable: 555, cgst: 49.95, sgst: 49.95 }), e2('NEW', { taxable: 9 })]) as any });
      const s = Object.fromEntries((await as('admin', 'select match_status m,count(*) n from gst_reconciliation_entries where import_id=$1 group by 1', [id])).map((x: any) => [x.m, x.n])); expect(s).toEqual({ MATCHED: 1, DUPLICATE: 1, VALUE_MISMATCH: 1, TAX_MISMATCH: 1, NUMBER_MISMATCH: 1, GSTIN_MISMATCH: 1, MISSING_IN_BOOKS: 1, MISSING_IN_2B: 1 });
      await expect(call('admin', 'gst_import_2b', { p_registration: reg, p_period: M, p_file: 'f', p_hash: 'h2', p_gstin: OWN2, p_entries: JSON.stringify([e2('Z')]) as any })).rejects.toThrow(/belongs to GSTIN/);
    });
    it('prepares GSTR-1 whose sections, HSN and totals agree', async () => {
      const base = await issue(); for (const k of ['CRN', 'DBN']) await issue({ doc_kind: k, original_document_id: base.id, reason: 'Return', doc_date: '2026-11-12', items: [item({ quantity: 2 })] });
      await issue({ supply_type: 'B2C', buyer: { name: 'Walk in', address: 'x' } }); await issue({ items: [item(), item({ supply_class: 'EXEMPT', gst_rate: 0, quantity: 5 })] }); await issue({ supply_type: 'B2C', pos: '29', buyer: { name: 'Big', address: 'x' }, items: [item({ quantity: 1000 })] });
      const id = await call('admin', 'gst_prepare_return', { p_registration: reg, p_type: 'GSTR1', p_from: M }); const p = await one('select * from gst_return_periods where id=$1', [id]); const x = p.data; const sum = (a: any[] = [], k: string) => a.reduce((s, r) => s + r[k] * 100, 0) / 100;
      expect(p.due_date).toBe('2026-12-11'); expect(x.b2cl.length).toBe(1); expect(x.b2cs.length).toBe(1); expect(x.cdnr.length).toBe(2);
      const cn = x.cdnr.filter((r: any) => r.doc_kind === 'CRN'), dn = x.cdnr.filter((r: any) => r.doc_kind === 'DBN'); const all = sum(x.b2b, 'taxable') + sum(x.b2cl, 'taxable') + sum(x.b2cs, 'taxable') + sum(dn, 'taxable') - sum(cn, 'taxable') + sum(x.nil, 'exempt'); expect(x.nil).toEqual([{ inter: false, registered: true, nil: null, exempt: 500, non_gst: null }]); expect(all).toBeCloseTo(x.totals.taxable, 2); expect(sum(x.hsn, 'taxable')).toBeCloseTo(x.totals.taxable, 2); expect(x.docs.find((q: any) => q.k === 'DBN').total).toBe(1);
    });
    it('uses only matched credit in GSTR-3B and the statutory set-off order', async () => {
      const id = await call('admin', 'gst_prepare_return', { p_registration: reg, p_type: 'GSTR3B', p_from: M, p_inputs: { opening_credit: { igst: 1000000 } } }); const x = (await one('select data from gst_return_periods where id=$1', [id])).data;
      expect(x.itc.OTHER).toMatchObject({ cgst: 90, sgst: 90 }); expect(x.itc.not_in_2b.cgst).toBeGreaterThan(0); expect(x.credit_used[0]).toMatchObject({ credit: 'igst', against: 'igst' }); expect(x.credit_used.some((u: any) => u.credit === 'cgst' && u.against === 'sgst')).toBe(false); expect(x.cash_total).toBe(0);
    });
    it('needs review, approval and a real ARN before Filed, then locks the period', async () => {
      const act = (a: string, x = {}) => call('admin', 'gst_return_action', { p_id: id, p_action: a, a: x }); const drafts = await as(null, `select id from gst_documents where issued_at is null and doc_date between '2026-11-01' and '2026-11-30'`); for (const x of drafts as any[]) await call('admin', 'gst_document_action', { p_id: x.id, p_action: 'discard', p_reason: 't' });
      const stray = await erpInvoice({ no: 'INV-90100', date: '2026-11-20' }); await erpLine(stray); let id = await call('admin', 'gst_prepare_return', { p_registration: reg, p_type: 'GSTR1', p_from: M }); expect(await act('validate')).toBe('Reconciliation Required'); expect((await one('select validation v from gst_return_periods where id=$1', [id])).v.errors.join()).toMatch(/INV-90100/);
      await as(null, `update cnc_invoices set cancelled=true where id::text=$1`, [stray]); expect(await act('validate')).toBe('Validated'); await expect(act('approve')).rejects.toThrow(/under review/); await act('review'); const late = await issue(); await expect(act('approve')).rejects.toThrow(/changed after/); await act('send_back', { reason: 'late invoice' });
      id = await call('admin', 'gst_prepare_return', { p_registration: reg, p_type: 'GSTR1', p_from: M }); await act('validate'); await act('review'); expect(await act('approve')).toBe('Approved'); await expect(act('record_filed', { arn: 'x', filed_at: today })).rejects.toThrow(/ARN/); await expect(as(null, `update gst_return_periods set status='Filed' where id=$1`, [id])).rejects.toThrow(/check constraint/);
      expect(await act('record_filed', { arn: 'AA331126000001X', filed_at: today })).toBe('Filed'); await expect(as(null, `update gst_return_periods set arn='z' where id=$1`, [id])).rejects.toThrow(/filed return is locked/); await expect(call('admin', 'gst_cancel_document', { p_id: late.id, p_reason: 'x' })).rejects.toThrow(/credit note/); await expect(issue()).rejects.toThrow();
      expect(await call('admin', 'gst_save_amendment', { p_document: late.id, p_period: '2026-12-01', p_revised: { gstin: KA, pos: '29' }, p_reason: 'Wrong GSTIN' })).toBeTruthy(); const dec = await call('admin', 'gst_prepare_return', { p_registration: reg, p_type: 'GSTR1', p_from: '2026-12-01' }); expect((await one('select data from gst_return_periods where id=$1', [dec])).data.amendments[0].revised.totals.igst).toBe(180);
    });
    it('uses quarters for a quarterly registration', async () => { const id = await call('admin', 'gst_prepare_return', { p_registration: reg2, p_type: 'GSTR3B', p_from: '2026-08-01' }); expect(await one('select period_from f,period_to t,due_date d from gst_return_periods where id=$1', [id])).toEqual({ f: '2026-07-01', t: '2026-09-30', d: '2026-10-22' }); });
    it('writes an audit entry for each step', async () => { const a = await as('admin', `select distinct action from gst_audit_logs`); for (const x of ['created', 'approve', 'issued', 'imported', 'record filed', 'amendment recorded']) expect(a.map((r: any) => r.action)).toContain(x); expect((await as('adminb', `select 1 from gst_audit_logs where company_id=$1`, [co.a])).length).toBe(0); });
  });
});
