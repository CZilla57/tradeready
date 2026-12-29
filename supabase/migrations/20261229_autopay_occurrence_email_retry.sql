-- 20261229_autopay_occurrence_email_retry.sql
--
-- Two launch-readiness fixes (docs/native-launch-readiness-handoff.md).
--
-- 1. One automatic charge per plan occurrence. Each device gives a generated
--    recurring invoice its own id, so two devices that generate the same
--    period before syncing make two invoices for it. The only unique key was
--    (user, invoice, attempt), so both could be charged. The claim row now
--    also carries the plan and occurrence, and a unique index allows one claim
--    per (user, plan, occurrence, attempt).
--
-- 2. Failed automatic emails can be retried. The invoice-email and reminder
--    logs kept any row as "handled", including failed ones. The new columns
--    hold the retry schedule, the Resend idempotency key's sequence number and
--    whether the owner was told (backend-workers/lib/emailRetry.js).
--
-- DEPLOY ORDER: apply this BEFORE deploying the Worker that uses it.
--   * This first, old Worker: safe. The old Worker ignores the new columns, so
--     it behaves as it did.
--   * New Worker first: NOT safe. Its queries name columns that do not exist,
--     so autopay charges, invoice emails and reminders all stop (nothing is
--     charged or sent twice) until this runs.
--
-- Rows already marked failed or pending keep a null next_attempt_at, which
-- means "never retry": applying this sends no old email.
--
-- REQUIRES 20260715, 20260806_auto_invoice_email_log and 20261003_autopay.
-- Idempotent, safe to re-run. Apply in the Supabase SQL editor, then run
-- supabase/verify/autopay_occurrence_email_retry.sql.
-- Rollback (old Worker deployed first):
--   drop index if exists public.autopay_one_claim_per_occurrence;
-- The columns can stay.

begin;

-- ── 1. autopay claims ──────────────────────────────────────────────────────

alter table public.autopay_charges
  add column if not exists recurring_invoice_id text,
  add column if not exists occurrence_number integer;

-- Existing claims get their invoice's occurrence. When a period already has
-- two claims, only the first gets it, so the index below can be built; that
-- one is enough to block any later claim for the period.
with source as (
  select c.id, c.user_id, c.attempt, c.created_at,
         i.data ->> 'recurringInvoiceId' as plan_id,
         case when i.data ->> 'occurrenceNumber' ~ '^[1-9][0-9]{0,8}$'
              then (i.data ->> 'occurrenceNumber')::integer end as occurrence
    from public.autopay_charges c
    join public.invoices i on i.id = c.invoice_id and i.user_id = c.user_id
), ranked as (
  select source.*,
         row_number() over (
           partition by user_id, plan_id, occurrence, attempt order by created_at, id
         ) as rn
    from source
   where plan_id is not null and occurrence is not null
)
update public.autopay_charges c
   set recurring_invoice_id = r.plan_id,
       occurrence_number = r.occurrence
  from ranked r
 where r.id = c.id
   and r.rn = 1
   and c.recurring_invoice_id is null
   and not exists (
     select 1 from public.autopay_charges o
      where o.user_id = c.user_id
        and o.recurring_invoice_id = r.plan_id
        and o.occurrence_number = r.occurrence
        and o.attempt = c.attempt
   );

-- Rows without an occurrence stay unique by invoice only (nulls are distinct).
create unique index if not exists autopay_one_claim_per_occurrence
  on public.autopay_charges (user_id, recurring_invoice_id, occurrence_number, attempt);

-- ── 2. email logs ──────────────────────────────────────────────────────────
-- attempts          sends started, the first one included
-- key_seq           which idempotency key is in use (part of the key)
-- unconfirmed_since first send with this key whose result never arrived; while
--                   set, a retry must reuse the key, and only within 24 hours
-- next_attempt_at   when the row may be tried (again); null = never
-- gave_up_at        when retrying stopped without a confirmed send
-- owner_notified_at when the owner was told about that

alter table public.auto_invoice_email_log
  add column if not exists attempts smallint not null default 1,
  add column if not exists key_seq smallint not null default 1,
  add column if not exists unconfirmed_since timestamptz,
  add column if not exists next_attempt_at timestamptz,
  add column if not exists gave_up_at timestamptz,
  add column if not exists owner_notified_at timestamptz;

alter table public.auto_reminder_log
  add column if not exists attempts smallint not null default 1,
  add column if not exists key_seq smallint not null default 1,
  add column if not exists unconfirmed_since timestamptz,
  add column if not exists next_attempt_at timestamptz,
  add column if not exists gave_up_at timestamptz,
  add column if not exists owner_notified_at timestamptz;

create index if not exists auto_reminder_log_due
  on public.auto_reminder_log (next_attempt_at) where next_attempt_at is not null;

commit;
