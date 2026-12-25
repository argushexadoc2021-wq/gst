-- ARGUS GST & LOGISTICS 3/3: statutory rules with effective dates. Reference data only, no business records.
-- Review against notifications before go-live; change them later in Settings > Rules (Super Admin), never in code.
begin;
insert into public.gst_rules(rule_key,state_code,value,effective_from,effective_to,source,note) values
 ('allowed_rates',null,'[0,0.1,0.25,1,1.5,3,5,6,7.5,12,18,28]','2017-07-01','2025-09-21','CGST rate notifications',null),
 ('allowed_rates',null,'[0,0.1,0.25,1,1.5,3,5,6,7.5,12,18,28,40]','2025-09-22',null,'56th GST Council rate rationalisation','6/12/28 retained only for the few goods still on those rates; confirm the rate of each HSN'),
 ('hsn_min_digits',null,'{"upto_5cr":4,"above_5cr":6}','2021-04-01',null,'Notification 78/2020-CT',null),
 ('b2cl_limit',null,'250000','2017-07-01','2024-07-31','CGST Rule 59',null),
 ('b2cl_limit',null,'100000','2024-08-01',null,'Notification 12/2024-CT','Inter-state B2C invoices above this are reported invoice-wise'),
 ('einvoice_turnover',null,'50000000','2023-08-01',null,'Notification 10/2023-CT',null),
 ('einvoice_report_days',null,'{"min_turnover":100000000,"days":30}','2025-04-01',null,'GSTN advisory 5 Nov 2024',null),
 ('einvoice_cancel_hours',null,'24','2020-10-01',null,'IRP rules',null),
 ('ewb_threshold',null,'50000','2018-04-01',null,'CGST Rule 138(1)','Consignment value including tax'),
 ('ewb_threshold_intra','33','100000','2018-06-02',null,'Tamil Nadu state notification','Movement wholly inside the state'),
 ('ewb_km_per_day',null,'{"normal":200,"odc":20}','2021-01-01',null,'CGST Rule 138(10)',null),
 ('ewb_cancel_hours',null,'24','2018-04-01',null,'CGST Rule 138(9)',null),
 ('ewb_extend_window_hours',null,'8','2018-04-01',null,'CGST Rule 138(10)','Hours before / after expiry'),
 ('ewb_doc_max_days',null,'180','2025-01-01',null,'GSTN advisory 17 Dec 2024',null),
 ('ewb_max_extension_days',null,'360','2025-01-01',null,'GSTN advisory 17 Dec 2024',null),
 ('ewb_jobwork_interstate_always',null,'true','2018-04-01',null,'CGST Rule 138(1) third proviso','Inter-state job work needs an e-way bill at any value'),
 ('due_days',null,'{"GSTR1":{"MONTHLY":11,"QUARTERLY":13},"GSTR3B":{"MONTHLY":20,"QUARTERLY":24}}','2021-01-01',null,'CGST Rules 59, 61','Government extensions are not automatic: override here'),
 ('due_days_3b_quarterly','33','22','2021-01-01',null,'CGST Rule 61','States in the first QRMP group file by the 22nd'),
 ('due_days_3b_quarterly','29','22','2021-01-01',null,'CGST Rule 61',null),('due_days_3b_quarterly','36','22','2021-01-01',null,'CGST Rule 61',null),
 ('due_days_3b_quarterly','32','22','2021-01-01',null,'CGST Rule 61',null),('due_days_3b_quarterly','27','22','2021-01-01',null,'CGST Rule 61',null),
 ('due_days_3b_quarterly','24','22','2021-01-01',null,'CGST Rule 61',null),('due_days_3b_quarterly','37','22','2021-01-01',null,'CGST Rule 61',null),
 ('due_days_3b_quarterly','22','22','2021-01-01',null,'CGST Rule 61',null),('due_days_3b_quarterly','23','22','2021-01-01',null,'CGST Rule 61',null),
 ('due_days_3b_quarterly','30','22','2021-01-01',null,'CGST Rule 61',null),('due_days_3b_quarterly','34','22','2021-01-01',null,'CGST Rule 61',null),
 ('due_days_3b_quarterly','26','22','2021-01-01',null,'CGST Rule 61',null),('due_days_3b_quarterly','31','22','2021-01-01',null,'CGST Rule 61',null),('due_days_3b_quarterly','35','22','2021-01-01',null,'CGST Rule 61',null),
 ('recon_tolerance',null,'1','2017-07-01',null,'Internal','Rupee difference still treated as matched')
on conflict do nothing;
commit;
