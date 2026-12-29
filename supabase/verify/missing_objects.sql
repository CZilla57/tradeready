-- READ ONLY. Lists database objects the repo's migrations create that are missing live.
-- Run in the Supabase SQL editor. No rows back = nothing missing.
-- Covers 20260705 to 20261003. For 20261228, run booking_reschedule_slot.sql.
-- For 20261229 (columns and indexes), run autopay_occurrence_email_retry.sql.
-- For 20261230 (a function), run recurring_records.sql.
with expected(migration, kind, name) as (values
  ('20260705_stripe_accounts.sql','table','stripe_accounts'),
  ('20260705_subscriptions.sql','table','subscriptions'),
  ('20260708_pricebook.sql','table','pricebook'),
  ('20260714_pricebook.sql','table','pricebook'),
  ('20260715_auto_reminder_log.sql','table','auto_reminder_log'),
  ('20260718_invoice_payment_merge.sql','function','merge_invoice_payments'),
  ('20260718_invoice_payment_merge.sql','trigger','merge_invoice_payments_trg'),
  ('20260803_ai_usage_log.sql','table','ai_usage_log'),
  ('20260803_local_collections_sync.sql','table','recurringJobs'),
  ('20260803_local_collections_sync.sql','table','recurringInvoices'),
  ('20260803_local_collections_sync.sql','table','trips'),
  ('20260804_booking_requests.sql','table','bookingRequests'),
  ('20260806_auto_invoice_email_log.sql','table','auto_invoice_email_log'),
  ('20260806_job_photos.sql','table','jobPhotos'),
  ('20260807_booking_reservations.sql','table','booking_reservations'),
  ('20260807_portal_access_log.sql','table','portal_access_log'),
  ('20260807_portal_tokens.sql','table','portal_tokens'),
  ('20260831_updated_at_server_authority.sql','function','set_updated_at'),
  ('20260831_updated_at_server_authority.sql','trigger','set_updated_at_trg'),
  ('20260920_booking_lifecycle_rpcs.sql','function','booking_to_minutes'),
  ('20260920_booking_lifecycle_rpcs.sql','function','booking_take_lock'),
  ('20260920_booking_lifecycle_rpcs.sql','function','booking_is_client_caller'),
  ('20260920_booking_lifecycle_rpcs.sql','function','booking_fence_statement'),
  ('20260920_booking_lifecycle_rpcs.sql','function','booking_fence_row'),
  ('20260920_booking_lifecycle_rpcs.sql','function','claim_booking_slot'),
  ('20260920_booking_lifecycle_rpcs.sql','function','transition_booking'),
  ('20260920_booking_lifecycle_rpcs.sql','trigger','booking_fence_statement_trg'),
  ('20260920_booking_lifecycle_rpcs.sql','trigger','booking_fence_row_trg'),
  ('20260921_booking_admin_state.sql','table','booking_link_state'),
  ('20260921_booking_admin_state.sql','table','booking_operations'),
  ('20260921_booking_admin_state.sql','function','admin_booking_link'),
  ('20260922_portal_token_admin.sql','table','portal_operations'),
  ('20260922_portal_token_admin.sql','function','admin_portal_token'),
  ('20261002_forms.sql','table','forms'),
  ('20261002_forms.sql','trigger','set_updated_at_trg'),
  ('20261002_job_approval_preserve.sql','function','preserve_job_approvals'),
  ('20261002_job_approval_preserve.sql','trigger','preserve_job_approvals_trg'),
  ('20261003_api_keys.sql','table','api_keys'),
  ('20261003_api_keys.sql','table','api_access_log'),
  ('20261003_api_keys.sql','table','api_usage_counters'),
  ('20261003_api_keys.sql','function','api_key_authorize'),
  ('20261003_api_keys.sql','function','api_key_admin'),
  ('20261003_api_keys.sql','function','api_key_public'),
  ('20261003_autopay.sql','table','autopay_enrollments'),
  ('20261003_autopay.sql','table','autopay_charges'),
  ('20261003_calendar_busy.sql','table','calendar_busy'),
  ('20261003_campaigns.sql','table','campaigns'),
  ('20261003_campaigns.sql','trigger','set_updated_at_trg'),
  ('20261003_esign_records.sql','table','signature_records'),
  ('20261003_esign_records.sql','table','signature_pending'),
  ('20261003_esign_records.sql','table','signature_events'),
  ('20261003_esign_records.sql','function','esign_refuse_update'),
  ('20261003_esign_records.sql','function','preserve_job_approvals'),
  ('20261003_esign_records.sql','trigger','signature_records_no_update'),
  ('20261003_esign_records.sql','trigger','signature_pending_no_update'),
  ('20261003_esign_records.sql','trigger','signature_events_no_update')
)
select migration, kind, name from expected e
where not case kind
  when 'table' then exists (select 1 from pg_class c where c.relnamespace='public'::regnamespace and c.relname=e.name)
  when 'function' then exists (select 1 from pg_proc p where p.pronamespace='public'::regnamespace and p.proname=e.name)
  else exists (select 1 from pg_trigger t where not t.tgisinternal and t.tgname=e.name) end
order by 1,2,3;
