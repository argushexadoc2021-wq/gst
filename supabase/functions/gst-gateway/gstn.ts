// GSTN return layouts. Shared by the browser (file export) and the gateway (submission), so both always send the same figures.
// No imports: this file also runs inside the edge function.
const sum = (rows: any[], f: (r: any) => unknown) => rows.reduce((t, r) => t + Math.round(Number(f(r) ?? 0) * 100), 0) / 100;
const date = (v: string) => v.slice(0, 10).split('-').reverse().join('-');

/** GSTR-1 in the GSTN offline-upload layout, built from the data the server prepared. */
export function gstr1Json(d: any) {
  const n = (v: unknown) => Number(v ?? 0), dt = (v: string) => date(v);
  const det = (r: any) => ({ txval: n(r.taxable), rt: n(r.rt), iamt: n(r.igst), camt: n(r.cgst), samt: n(r.sgst), csamt: n(r.cess) });
  const inter = (r: any) => { const { camt: _c, samt: _s, ...x } = det(r); return x; };
  const typ: Record<string, string> = { B2B: 'R', SEZWP: 'SEWP', SEZWOP: 'SEWOP', DEXP: 'DE' };
  const group = (rows: any[] = [], key: (r: any) => string) => { const m = new Map<string, any[]>(); rows.forEach((r) => m.set(key(r), [...(m.get(key(r)) ?? []), r])); return [...m.values()]; };
  const items = (rs: any[], f = det) => rs.map((r) => ({ num: Math.round(n(r.rt) * 100) + 1, itm_det: f(r) }));
  const note = (rs: any[]) => ({ ntty: rs[0].doc_kind === 'CRN' ? 'C' : 'D', nt_num: rs[0].doc_no, nt_dt: dt(rs[0].doc_date), val: n(rs[0].total), pos: rs[0].pos });
  const hsn = (b2b: boolean) => (d.hsn ?? []).filter((h: any) => h.b2b === b2b).map((h: any, i: number) => ({ num: i + 1, hsn_sc: h.hsn, desc: (h.description ?? '').slice(0, 30), uqc: h.uqc, qty: h.uqc === 'NA' ? 0 : n(h.quantity), ...det(h) }));
  const kinds: Record<string, number> = { INV: 1, DBN: 4, CRN: 5, DC_JOB: 9, DC_OTHER: 12 };
  const am = (d.amendments ?? []) as any[]; const amItems = (a: any) => group(a.revised.items, (r) => String(r.gst_rate)).map((rs) => ({ num: Math.round(n(rs[0].gst_rate) * 100) + 1, itm_det: { txval: sum(rs, (r) => r.taxable), rt: n(rs[0].gst_rate), iamt: sum(rs, (r) => r.igst), camt: sum(rs, (r) => r.cgst), samt: sum(rs, (r) => r.sgst), csamt: sum(rs, (r) => r.cess) } }));
  const out: Record<string, unknown> = {
    gstin: d.gstin, fp: d.to.slice(5, 7) + d.to.slice(0, 4),
    b2b: group(d.b2b, (r) => r.gstin).map((c) => ({ ctin: c[0].gstin, inv: group(c, (r) => r.id).map((rs) => ({ inum: rs[0].doc_no, idt: dt(rs[0].doc_date), val: n(rs[0].total), pos: rs[0].pos, rchrg: rs[0].reverse_charge ? 'Y' : 'N', inv_typ: typ[rs[0].supply_type], itms: items(rs) })) })),
    b2cl: group(d.b2cl, (r) => r.pos).map((c) => ({ pos: c[0].pos, inv: group(c, (r) => r.id).map((rs) => ({ inum: rs[0].doc_no, idt: dt(rs[0].doc_date), val: n(rs[0].total), itms: items(rs, inter as any) })) })),
    b2cs: (d.b2cs ?? []).map((r: any) => ({ sply_ty: r.inter ? 'INTER' : 'INTRA', pos: r.pos, typ: 'OE', ...det(r) })),
    exp: group(d.exp, (r) => r.supply_type).map((c) => ({ exp_typ: c[0].supply_type === 'EXPWP' ? 'WPAY' : 'WOPAY', inv: group(c, (r) => r.id).map((rs) => ({ inum: rs[0].doc_no, idt: dt(rs[0].doc_date), val: n(rs[0].total), sbpcode: rs[0].export_info?.port_code || undefined, sbnum: rs[0].export_info?.shipping_bill_no || undefined, sbdt: rs[0].export_info?.shipping_bill_date ? dt(rs[0].export_info.shipping_bill_date) : undefined, itms: rs.map(inter) })) })),
    cdnr: group(d.cdnr, (r) => r.gstin).map((c) => ({ ctin: c[0].gstin, nt: group(c, (r) => r.id).map((rs) => ({ ...note(rs), rchrg: rs[0].reverse_charge ? 'Y' : 'N', inv_typ: typ[rs[0].supply_type], itms: items(rs) })) })),
    cdnur: group(d.cdnur, (r) => r.id).map((rs) => ({ ...note(rs), typ: rs[0].supply_type === 'B2C' ? 'B2CL' : rs[0].supply_type, itms: items(rs, inter as any) })),
    b2ba: group(am.filter((a) => a.doc_kind === 'INV' && a.revised.gstin), (a) => a.revised.gstin).map((c) => ({ ctin: c[0].revised.gstin, inv: c.map((a) => ({ oinum: a.doc_no, oidt: dt(a.doc_date), inum: a.doc_no, idt: dt(a.doc_date), val: n(a.revised.totals.total), pos: a.revised.pos, rchrg: 'N', inv_typ: 'R', itms: amItems(a) })) })),
    cdnra: group(am.filter((a) => a.doc_kind !== 'INV' && a.revised.gstin), (a) => a.revised.gstin).map((c) => ({ ctin: c[0].revised.gstin, nt: c.map((a) => ({ ntty: a.doc_kind === 'CRN' ? 'C' : 'D', ont_num: a.doc_no, ont_dt: dt(a.doc_date), nt_num: a.doc_no, nt_dt: dt(a.doc_date), val: n(a.revised.totals.total), pos: a.revised.pos, rchrg: 'N', inv_typ: 'R', itms: amItems(a) })) })),
    nil: { inv: (d.nil ?? []).map((r: any) => ({ sply_ty: (r.inter ? 'INTR' : 'INTRA') + (r.registered ? 'B2B' : 'B2C'), nil_amt: n(r.nil), expt_amt: n(r.exempt), ngsup_amt: n(r.non_gst) })) },
    hsn: { hsn_b2b: hsn(true), hsn_b2c: hsn(false) },
    doc_issue: { doc_det: group(d.docs, (r) => r.k).map((c) => ({ doc_num: kinds[c[0].k], docs: c.map((r, i) => ({ num: i + 1, from: r.first_no, to: r.last_no, totnum: n(r.total), cancel: n(r.cancelled), net_issue: n(r.total) - n(r.cancelled) })) })) },
  };
  for (const k of Object.keys(out)) { const v = out[k]; if (Array.isArray(v) && !v.length) delete out[k]; } if (!(out.nil as any).inv.length) delete out.nil;
  return out;
}
/** GSTR-3B in the GSTN layout. */
export function gstr3bJson(d: any) {
  const n = (v: unknown) => Number(v ?? 0), x = (r: any, tax = true) => ({ txval: n(r?.taxable), ...(tax ? { iamt: n(r?.igst), camt: n(r?.cgst), samt: n(r?.sgst), csamt: n(r?.cess) } : {}) }), t = (r: any) => ({ iamt: n(r?.igst), camt: n(r?.cgst), samt: n(r?.sgst), csamt: n(r?.cess) }); const o = d.outward ?? {}, i = d.itc ?? {};
  const plus = (a: any, b: any) => Object.fromEntries(['igst', 'cgst', 'sgst', 'cess'].map((k) => [k, sum([a, b], (r) => r?.[k])]));
  return { gstin: d.gstin, ret_period: d.to.slice(5, 7) + d.to.slice(0, 4),
    sup_details: { osup_det: x(o.a), osup_zero: { txval: n(o.b?.taxable), iamt: n(o.b?.igst), csamt: n(o.b?.cess) }, osup_nil_exmp: x(o.c, false), isup_rev: x(d.rcm_inward), osup_nongst: x(o.e, false) },
    inter_sup: { unreg_details: (o.inter_unregistered ?? []).map((r: any) => ({ pos: r.pos, txval: n(r.taxable), iamt: n(r.igst) })), comp_details: [], uin_details: [] },
    itc_elg: { itc_avl: [['IMPG', i.IMPORT_GOODS], ['IMPS', i.IMPORT_SERVICES], ['ISRC', i.RCM], ['ISD', i.ISD], ['OTH', plus(plus(i.OTHER, i.ineligible_17_5), d.reclaim)]].map(([ty, r]) => ({ ty, ...t(r) })), itc_rev: [{ ty: 'RUL', ...t(d.reversal_permanent) }, { ty: 'OTH', ...t(d.reversal_temporary) }], itc_net: t(d.net_itc), itc_inelg: [{ ty: 'RUL', ...t(null) }, { ty: 'OTH', ...t(i.ineligible_other) }] },
    intr_ltfee: { intr_details: t(d.interest), ltfee_details: t(d.late_fee) } };
}
