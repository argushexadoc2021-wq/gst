// Read-only access to existing CNCFORGE records. Nothing in this file writes.
import { all, supabase } from './supabase';
import { stateCode } from '@/utils/gst';
import type { ErpDelivery, ErpInvoice, Line, Party } from '@/types';
export const erpInvoices = (co: string, from?: string, to?: string) => all<ErpInvoice>('cnc_invoices', 'id,invoice_no,invoice_type,invoice_date,customer_name,customer_gstin,amount,taxable_value,cgst,sgst,igst,cancelled,dc_no,status', (q) => { let x = q.eq('company_id', co).not('invoice_type', 'in', '("Proforma Invoice","Quotation")'); if (from) x = x.gte('invoice_date', from); if (to) x = x.lte('invoice_date', to); return x; });
export const erpDeliveries = (co: string) => all<ErpDelivery>('cnc_deliveries', 'id,delivery_no,delivery_date,customer_name,customer_id,customer_gstin,part_name,quantity,dispatch_qty,unit_price,status,category,sales_order_id,sales_order_no,created_at,hsn,unit,billing_address,delivery_address,place_of_supply,po_no', (q) => q.eq('company_id', co));
export interface Order { id: string; order_no: string; customer: string; customer_id: string | null; status: string; order_date: string | null; items: any[] | null; billing_address: string | null; delivery_address: string | null; phone: string | null; email: string | null; customer_po_no: string | null; payment_terms: string | null; part_name: string; quantity: number; value: number | null }
export const erpOrders = (co: string) => all<Order>('cnc_sales_orders', 'id,order_no,customer,customer_id,status,order_date,items,billing_address,delivery_address,phone,email,customer_po_no,payment_terms,part_name,quantity,value', (q) => q.eq('company_id', co));
export interface Customer { id: string; name: string; gst: string | null; city: string | null; phone: string | null; email: string | null }
export const erpCustomers = (co: string) => all<Customer>('cnc_customers', 'id,name,gst,city,phone,email', (q) => q.eq('company_id', co));
export interface Part { id: string; part_no: string; part_name: string; unit: string | null; unit_price: number | null; stock_qty: number | null }
export const erpParts = (co: string) => all<Part>('cnc_parts', 'id,part_no,part_name,unit,unit_price,stock_qty', (q) => q.eq('company_id', co));
export const erpSuppliers = (co: string) => all<{ id: string; name: string; gst_number: string | null }>('cnc_suppliers', 'id,name,gst_number', (q) => q.eq('company_id', co));

export const pin = (a?: string | null) => a?.match(/[1-9]\d{5}(?!.*\d{6})/)?.[0] ?? '';
/** A delivery address is kept only when it differs from the billing address. */
export const shipTo = (addr: string | null | undefined, bill: Party, state?: string): Party => { const f = (x?: string | null) => (x ?? '').toLowerCase().replace(/[^a-z0-9]/g, ''); return addr && f(addr) !== f(bill.address) ? { address: addr, pincode: pin(addr), state_code: state || bill.state_code } : {}; };
const n = (v: unknown) => Number(v) || 0;
export const blankLine = (): Line => ({ line_no: 1, item_name: '', description: '', hsn: '', uqc: 'NOS', quantity: 1, rate: 0, discount_pct: 0, supply_class: 'TAXABLE', gst_rate: 18, cess_rate: 0, taxable: 0, cgst: 0, sgst: 0, igst: 0, cess: 0, total: 0 });
export const orderLines = (o: Order): Line[] => { const src = o.items?.length ? o.items : [{ partName: o.part_name, quantity: o.quantity, unitPrice: o.value && o.quantity ? o.value / o.quantity : 0 }]; return src.map((i) => { const off = n(i.unitDiscount), p = n(i.unitPrice), d = n(i.discount); return { ...blankLine(), item_name: i.partName || i.productName || i.description || o.part_name || '', description: i.partName && i.partName !== i.description ? i.description ?? '' : '', hsn: i.hsn ?? '', uqc: (i.unit || 'NOS').toUpperCase(), quantity: n(i.quantity), rate: off ? Math.max(0, Math.round((p * (1 - d / 100) - off) * 1e4) / 1e4) : p, discount_pct: off ? 0 : d, gst_rate: i.gst === undefined || i.gst === '' ? 18 : n(i.gst) }; }); };
export async function partyFor(co: string, c: Customer | undefined, o?: Partial<Order>): Promise<Party> {
  let address = o?.billing_address ?? '', gst = c?.gst ?? '';
  if ((!address || !gst) && c) { const { data } = await supabase.from('cnc_invoices').select('billing_address,customer_gstin').eq('company_id', co).eq('customer_id', c.id).order('created_at', { ascending: false }).limit(1); address ||= data?.[0]?.billing_address ?? ''; gst ||= data?.[0]?.customer_gstin ?? ''; }
  gst = gst.trim().toUpperCase(); return { name: c?.name ?? o?.customer ?? '', gstin: gst, address, city: c?.city ?? '', pincode: pin(address), state_code: /^\d{2}/.test(gst) ? gst.slice(0, 2) : stateCode(''), phone: c?.phone ?? o?.phone ?? '', email: c?.email ?? o?.email ?? '' };
}
/** One ERP challan is every cnc_deliveries row with the same number. */
export const groupDeliveries = (rows: ErpDelivery[]) => { const m = new Map<string, ErpDelivery[]>(); rows.forEach((r) => m.set(r.delivery_no, [...(m.get(r.delivery_no) ?? []), r])); return [...m.values()].map((l) => { const h = l.find((x) => x.status !== 'Cancelled') ?? l[0]; const live = h.status === 'Cancelled' ? l : l.filter((x) => x.status !== 'Cancelled'); return { ...h, lines: live, qty: live.reduce((s, x) => s + (x.dispatch_qty || x.quantity || 0), 0), value: live.reduce((s, x) => s + (x.dispatch_qty || x.quantity || 0) * (x.unit_price ?? 0), 0) }; }); };
