// Shown while the GST tables are not installed: the existing ERP invoices and challans, read only.
import { useState } from 'react';
import { useQuery } from '@tanstack/react-query';
import { useApp } from '@/hooks/useApp';
import { erpDeliveries, erpInvoices, groupDeliveries } from '@/services/erp';
import { DataTable } from '@/components/DataTable';
import { Badge, Loaded, Notice, Page, Tabs } from '@/components/ui';
import { date, qty } from '@/utils/gst';
export function ErpPreview() {
  const { company } = useApp(); const id = company!.id; const [t, setT] = useState('inv'); const inv = useQuery({ queryKey: ['p-inv', id], queryFn: () => erpInvoices(id) }), dc = useQuery({ queryKey: ['p-dc', id], queryFn: async () => groupDeliveries(await erpDeliveries(id)) });
  return <Page title="Invoices and challans from the ERP" sub="Read only" actions={<button className="btn btn-primary" onClick={() => window.location.reload()}>Check setup again</button>}>
    <Notice><b>Database setup is not finished.</b> GST preparation, returns and e-way bills start working after the files 0001, 0002 and 0003 from supabase/migrations are run, in that order, in the Supabase SQL editor. They only add gst_ tables and functions. ERP data does not change.</Notice><Tabs value={t} onChange={setT} tabs={[['inv', `Invoices (${inv.data?.length ?? '…'})`], ['dc', `Delivery challans (${dc.data?.length ?? '…'})`]]} />
    {t === 'inv' ? <Loaded q={inv}>{(d) => <DataTable rows={[...d].sort((a, b) => (b.invoice_date ?? '').localeCompare(a.invoice_date ?? ''))} file="erp-invoices" empty="No invoices for this company" cols={[{ key: 'invoice_no', label: 'Number' }, { key: 'invoice_date', label: 'Date', render: (r) => date(r.invoice_date) }, { key: 'invoice_type', label: 'Type' }, { key: 'customer_name', label: 'Customer' }, { key: 'customer_gstin', label: 'GSTIN' }, { key: 'status', label: 'Status', value: (r) => (r.cancelled ? 'Cancelled' : r.status), render: (r) => <Badge s={r.cancelled ? 'Cancelled' : r.status ?? ''} /> }, { key: 'taxable_value', label: 'Taxable', right: true, value: (r) => +r.taxable_value }, { key: 'tax', label: 'GST', right: true, value: (r) => +r.cgst + +r.sgst + +r.igst }, { key: 'amount', label: 'Total', right: true, value: (r) => +r.amount }]} />}</Loaded>
      : <Loaded q={dc}>{(d) => <DataTable rows={[...d].sort((a, b) => b.created_at.localeCompare(a.created_at))} file="erp-challans" empty="No challans for this company" cols={[{ key: 'delivery_no', label: 'Challan' }, { key: 'date', label: 'Date', value: (r) => r.delivery_date || r.created_at.slice(0, 10), render: (r) => date(r.delivery_date || r.created_at.slice(0, 10)) }, { key: 'customer_name', label: 'Customer' }, { key: 'category', label: 'Category' }, { key: 'sales_order_no', label: 'Sales order' }, { key: 'qty', label: 'Qty', right: true, render: (r) => qty(r.qty) }, { key: 'status', label: 'Status', render: (r) => <Badge s={r.status ?? ''} /> }]} />}</Loaded>}</Page>;
}
