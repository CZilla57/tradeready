// Daily payment-reminder batch — Workers port of
// backend/api/cron/send-reminders.js with the HTTP shell peeled off: this is
// the business logic both the Workers scheduled() trigger and the manual
// HTTP fallback route (src/routes/cron.js) call. Emails a one-and-done
// payment reminder for each overdue invoice whose owner opted in
// (settings.autoSendEmailEnabled) once it passes the owner's earliest
// reminder age. Idempotency + audit via auto_reminder_log. A send that fails is
// retried a few times from the */15 tick (runReminderRetries), then the owner
// is told (lib/emailRetry.js).
//
// Required bindings:
//   SUPABASE_URL
//   SUPABASE_SERVICE_ROLE_KEY — service role (bypasses RLS to scan all users)
//   RESEND_API_KEY            — Resend REST API key (sender domain already verified)

const { selectInvoicesToRemind } = require("./selectInvoicesToRemind");
const { buildReminderEmail } = require("./reminderEmail");
const { autopayReminderExclusions } = require("./autopay/runAutopayCharges");
const { sbGetAll } = require("./autopay/store");
const retry = require("./emailRetry");

const LOG = "auto_reminder_log";
const WHAT = "payment reminder";

// Owner-tunable per-user daily ceiling. Reminders are one-and-done per
// invoice, so honest volume is bounded by NEW overdue invoices in a day — 25
// covers any solo operator's worst backlog day while capping the blast radius
// of a hostile account (unbounded synced invoices → unbounded mail from the
// verified domain). Counted from auto_reminder_log rows stamped today (UTC):
// the claim insert defaults sent_at to now(), so pending/failed attempts
// count too — the conservative direction.
const MAX_REMINDERS_PER_USER_PER_DAY = 25;

// Runs the daily batch. Returns { scanned, sent, failed, retried, capped }; throws on
// a fatal (whole-batch) error — callers map that to a 500 / scheduled-run log,
// mirroring the source handler's outer try/catch.
// `retriesOnly`: only invoices whose reminder already failed and is due again.
async function runReminders(env, { now = new Date(), retriesOnly = false } = {}) {
  if (!env.SUPABASE_URL || !env.SUPABASE_SERVICE_ROLE_KEY || !env.RESEND_API_KEY) {
    throw new Error("Server misconfiguration: SUPABASE_URL, SUPABASE_SERVICE_ROLE_KEY, RESEND_API_KEY required.");
  }

  const today = now;
  const nowMs = now.getTime();
  let scanned = 0;
  let sent = 0;
  let failed = 0;
  let retried = 0;
  let capped = 0;

  const [invRows, setRows, logRows, jobRows] = await Promise.all([
    // sbGetAll reads every page: PostgREST returns at most 1000 rows per
    // request, so a single fetch would silently skip customers past that.
    // All non-deleted invoices; selectInvoicesToRemind filters out paid ones.
    // (Avoids fragile JSONB-filter URL encoding; scale is small at launch.)
    sbGetAll(env, "invoices?deleted=is.false&select=id,user_id,data"),
    sbGetAll(env, "settings?select=user_id,data", { key: "user_id" }),
    // sent_at rides along so the daily cap can count today's rows per user
    // from the fetch we already make — no extra request, no schema change.
    sbGetAll(env, `${LOG}?select=${retry.RETRY_COLUMNS}`),
    // Needed so selectInvoicesToRemind can exclude a pre-work deposit
    // invoice whose job isn't done yet — "overdue" on that due date doesn't
    // mean the customer is late on a finished bill.
    sbGetAll(env, "jobs?deleted=is.false&select=id,user_id,data"),
  ]);

  // Phase 24 (spec §4.10): an invoice an active autopay enrollment is about
  // to charge (window open, no claim yet) gets no reminder — a 0-day rule
  // could otherwise race the charge. Kept out of the pure selector, which is
  // byte-identical with the dormant Vercel twin.
  const autopayPending = await autopayReminderExclusions(env, { now: today });

  const settingsByUser = new Map((setRows || []).map((r) => [r.user_id, r.data]));
  const dayStart = new Date(today);
  dayStart.setUTCHours(0, 0, 0, 0);
  const sentByUser = new Map();
  const todayCountByUser = new Map();
  const dueByInvoice = new Map(); // `${user}|${invoice}` → failed row due for a retry
  for (const row of logRows || []) {
    if (retry.isDue(row, nowMs)) {
      dueByInvoice.set(`${row.user_id}|${row.invoice_id}`, row);
    } else {
      if (!sentByUser.has(row.user_id)) sentByUser.set(row.user_id, new Set());
      sentByUser.get(row.user_id).add(row.invoice_id);
    }
    // An unparseable sent_at simply doesn't count toward the cap — the row
    // still blocks its invoice via the one-and-done set above.
    const stamped = Date.parse(row.sent_at);
    if (Number.isFinite(stamped) && stamped >= dayStart.getTime()) {
      todayCountByUser.set(row.user_id, (todayCountByUser.get(row.user_id) || 0) + 1);
    }
  }

  const invByUser = new Map();
  for (const row of invRows || []) {
    const invoice = { ...row.data, id: row.id };
    if (!invByUser.has(row.user_id)) invByUser.set(row.user_id, []);
    invByUser.get(row.user_id).push(invoice);
  }

  const jobsByUser = new Map();
  for (const row of jobRows || []) {
    const job = { ...row.data, id: row.id };
    if (!jobsByUser.has(row.user_id)) jobsByUser.set(row.user_id, []);
    jobsByUser.get(row.user_id).push(job);
  }

  // Owners an earlier run could not reach about a reminder it gave up on.
  for (const row of logRows || []) {
    if (!retry.alertPending(row, nowMs)) continue;
    const invoice = (invByUser.get(row.user_id) || []).find((i) => i.id === row.invoice_id);
    await retry.tellOwner(env, { table: LOG, row, what: WHAT, invoice, settings: settingsByUser.get(row.user_id), nowMs });
  }

  for (const [userId, invoices] of invByUser) {
    const settings = settingsByUser.get(userId);
    const alreadySent = [...(sentByUser.get(userId) || [])];
    const jobs = jobsByUser.get(userId) || [];
    const toSend = selectInvoicesToRemind({ invoices, settings, alreadySentInvoiceIds: alreadySent, jobs, today })
      .filter((invoice) => !autopayPending.has(invoice.id))
      .filter((invoice) => !retriesOnly || dueByInvoice.has(`${userId}|${invoice.id}`));
    // Rows this user already claimed today plus claims made in this run.
    let claimedToday = todayCountByUser.get(userId) || 0;
    let deferred = 0;

    for (const invoice of toSend) {
      const dueKey = `${userId}|${invoice.id}`;
      const dueRow = dueByInvoice.get(dueKey);
      dueByInvoice.delete(dueKey); // still wanted: not dropped below
      // A row already stamped today is already in today's count.
      const counted = !!dueRow && Date.parse(dueRow.sent_at) >= dayStart.getTime();
      // Daily cap: everything past the ceiling simply waits — no log row is
      // written for it, so tomorrow's run picks it up via one-and-done.
      if (!counted && claimedToday >= MAX_REMINDERS_PER_USER_PER_DAY) {
        deferred++;
        continue;
      }
      scanned++;
      // Per-invoice isolation: a throw on the claim must not abort the batch.
      try {
        // CLAIM first (insert, or take the failed row), then send. No row back
        // → another run has this invoice.
        const row = dueRow
          ? await retry.claimRetry(env, LOG, dueRow, { invoice, nowMs })
          : await retry.claimNew(env, LOG, { userId, invoice, nowMs });
        if (!row) continue;
        // Counted against today's cap whatever the outcome, matching what the
        // DB count will say next run.
        if (!counted) claimedToday++;
        if (dueRow) retried++;

        const outcome = await retry.sendClaimed(env, {
          table: LOG,
          keyPrefix: "tr-reminder",
          what: WHAT,
          row,
          invoice,
          settings,
          build: () => buildReminderEmail({ invoice, settings, today }),
          nowMs,
        });
        if (outcome === "sent") sent++;
        else failed++;
      } catch (invErr) {
        // e.g. the log table or its columns are missing (migration not
        // applied) or a permissions error: surfaced, nothing sent.
        failed++;
        console.error("[send-reminders] invoice error", invoice.id, invErr.message);
      }
    }

    if (deferred > 0) {
      capped += deferred;
      // Worth a look when it fires: either a genuine backlog or an account
      // generating mail volume on purpose.
      console.error("[send-reminders] daily cap reached", userId, "deferred", deferred);
    }
  }

  // Due rows the selector no longer wants: the invoice was paid or deleted, or
  // the owner turned reminders off. One an autopay charge is about to settle
  // keeps its row and is looked at again.
  for (const row of dueByInvoice.values()) {
    if (!autopayPending.has(row.invoice_id)) await retry.dropRetry(env, LOG, row);
  }

  return { scanned, sent, failed, retried, capped };
}

// The */15 tick's half: retries due reminders between the daily runs. Cheap
// when there is nothing to do (two small queries, no full read).
async function runReminderRetries(env, { now = new Date() } = {}) {
  const [due, unalerted] = await Promise.all([
    sbGetAll(env, `${LOG}?next_attempt_at=lte.${encodeURIComponent(now.toISOString())}&select=${retry.RETRY_COLUMNS}`),
    sbGetAll(env, `${LOG}?gave_up_at=not.is.null&owner_notified_at=is.null&select=${retry.RETRY_COLUMNS}`),
  ]);
  const nowMs = now.getTime();
  if (!due.some((r) => retry.isDue(r, nowMs)) && !unalerted.some((r) => retry.alertPending(r, nowMs))) return null;
  return runReminders(env, { now, retriesOnly: true });
}

module.exports = { runReminders, runReminderRetries, MAX_REMINDERS_PER_USER_PER_DAY };
