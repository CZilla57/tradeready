-- READ ONLY. Checks 20261229_autopay_occurrence_email_retry.sql is in place.
-- Run in the Supabase SQL editor after applying it. No rows back = all good;
-- each row names something missing.
with want(kind, tbl, name) as (values
  ('column','autopay_charges','recurring_invoice_id'),
  ('column','autopay_charges','occurrence_number'),
  ('index','autopay_charges','autopay_one_claim_per_occurrence'),
  ('index','auto_reminder_log','auto_reminder_log_due')
  union all
  select 'column', t, c
    from unnest(array['auto_invoice_email_log','auto_reminder_log']) t,
         unnest(array['attempts','key_seq','unconfirmed_since','next_attempt_at','gave_up_at','owner_notified_at']) c
)
select '20261229_autopay_occurrence_email_retry.sql' as migration, kind, tbl as on_table, name as missing
  from want
 where (kind = 'column' and not exists (
         select 1 from information_schema.columns
          where table_schema = 'public' and table_name = tbl and column_name = name))
    or (kind = 'index' and not exists (
         select 1 from pg_indexes
          where schemaname = 'public' and tablename = tbl and indexname = name))
 order by 2, 3, 4;
