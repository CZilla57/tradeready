// 15-minute invoice auto-email batch (2026-08-06 spec) — structural sibling
// of sendReminders.js: this is the business logic both the Workers
// scheduled() trigger (*/15 cron) and the manual HTTP fallback route
// (src/routes/cron.js) call. Emails each client-stamped auto-invoice once
// (idempotency + audit via auto_invoice_email_log) for owners who opted in
// (settings.autoEmailInvoiceOnComplete). A send that fails is retried a few
// times, then the owner is told (lib/emailRetry.js).
//
// Required bindings:
//   SUPABASE_URL
//   SUPABASE_SERVICE_ROLE_KEY — service role (bypasses RLS to scan all users)
//   RESEND_API_KEY            — Resend REST API key (sender domain already verified)

const { selectInvoicesToAutoEmail } = require("./selectInvoicesToAutoEmail");
const { buildInvoiceEmail } = require("./invoiceEmail");
const { attachmentDecision, invoicePdfName } = require("./invoicePdfAttach");
const { sbGetAll } = require("./autopay/store");
const retry = require("./emailRetry");

const LOG = "auto_invoice_email_log";
const WHAT = "invoice email";

// Same rationale as sendReminders.js's cap: apart from retries of a failed
// send, each invoice is emailed once, so honest volume is bounded by NEW
// auto-invoices in a day; 25 covers a solo operator's busiest day while
// capping the blast radius of a hostile account. Counted from log rows stamped
// today (UTC); every claim stamps sent_at, so pending/failed attempts count too.
const MAX_INVOICE_EMAILS_PER_USER_PER_DAY = 25;

function sbFetch(env, path, init = {}) {
  return fetch(`${env.SUPABASE_URL}/rest/v1/${path}`, {
    ...init,
    headers: {
      Authorization: `Bearer ${env.SUPABASE_SERVICE_ROLE_KEY}`,
      apikey: env.SUPABASE_SERVICE_ROLE_KEY,
      "Content-Type": "application/json",
      ...(init.headers || {}),
    },
  });
}

// Runs one sweep. Returns { scanned, sent, failed, retried, capped,
// waitingOnPdf, superseded }; throws on a fatal (whole-batch) error — callers
// map that to a 500 / scheduled-run log.
//
// Phase 24 (spec §4.10): the autopay sweep runs first in the same */15 tick
// and hands over
//   - autopayHandled: invoice ids whose customer already got an autopay
//     failure/skip email (with a pay link) this run. Their claim row is
//     written as 'superseded' instead of sending, so the customer gets one
//     email, not two.
//   - autopayByInvoice: Map invoiceId → { card, chargeOn, manageUrl } for
//     invoices an active enrollment will charge; the email says so.
async function runInvoiceEmails(env, { autopayHandled = new Set(), autopayByInvoice = new Map(), now = new Date() } = {}) {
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
  let waitingOnPdf = 0;
  let superseded = 0;
  let warnedMissingBucket = false;

  const [invRows, setRows, logRows] = await Promise.all([
    // sbGetAll reads every page: PostgREST returns at most 1000 rows per
    // request, so a single fetch would silently skip customers past that.
    // All non-deleted invoices; the selector filters to stamped+fresh+unpaid.
    // No jobs fetch (unlike sendReminders.js): a deposit-finalize job never
    // enters this path — shouldAutoInvoice refuses jobs with an invoiceId.
    sbGetAll(env, "invoices?deleted=is.false&select=id,user_id,data"),
    sbGetAll(env, "settings?select=user_id,data", { key: "user_id" }),
    sbGetAll(env, `${LOG}?select=${retry.RETRY_COLUMNS}`),
  ]);

  const settingsByUser = new Map((setRows || []).map((r) => [r.user_id, r.data]));
  const dayStart = new Date(today);
  dayStart.setUTCHours(0, 0, 0, 0);
  const handledByUser = new Map();
  const todayCountByUser = new Map();
  const dueByInvoice = new Map(); // `${user}|${invoice}` → failed row due for a retry
  for (const row of logRows || []) {
    if (retry.isDue(row, nowMs)) {
      dueByInvoice.set(`${row.user_id}|${row.invoice_id}`, row);
    } else {
      if (!handledByUser.has(row.user_id)) handledByUser.set(row.user_id, new Set());
      handledByUser.get(row.user_id).add(row.invoice_id);
    }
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

  // Owners an earlier run could not reach about an email it gave up on.
  for (const row of logRows || []) {
    if (!retry.alertPending(row, nowMs)) continue;
    const invoice = (invByUser.get(row.user_id) || []).find((i) => i.id === row.invoice_id);
    await retry.tellOwner(env, { table: LOG, row, what: WHAT, invoice, settings: settingsByUser.get(row.user_id), nowMs });
  }

  for (const [userId, invoices] of invByUser) {
    const settings = settingsByUser.get(userId);
    const alreadyHandled = [...(handledByUser.get(userId) || [])];
    const toSend = selectInvoicesToAutoEmail({ invoices, settings, alreadyHandledInvoiceIds: alreadyHandled, today });
    let claimedToday = todayCountByUser.get(userId) || 0;
    let deferred = 0;

    for (const invoice of toSend) {
      const dueKey = `${userId}|${invoice.id}`;
      const dueRow = dueByInvoice.get(dueKey);
      dueByInvoice.delete(dueKey); // still wanted: not dropped below
      // A row already stamped today is already in today's count.
      const counted = !!dueRow && Date.parse(dueRow.sent_at) >= dayStart.getTime();
      // Daily cap: everything past the ceiling waits — no log row is written,
      // so a later run picks it up (within the 7-day freshness window).
      if (!counted && claimedToday >= MAX_INVOICE_EMAILS_PER_USER_PER_DAY) {
        deferred++;
        continue;
      }

      // Autopay already emailed this customer a failure/skip notice with a
      // pay link this run: record the invoice as handled, send nothing.
      if (autopayHandled.has(invoice.id)) {
        try {
          if (dueRow) {
            const taken = await retry.claimRetry(env, LOG, dueRow, { invoice, nowMs });
            if (taken) {
              await sbFetch(env, `${LOG}?id=eq.${taken.id}`, { method: "PATCH", body: JSON.stringify({ status: "superseded", next_attempt_at: null }) });
              superseded++;
            }
            continue;
          }
          const supRes = await sbFetch(env, "auto_invoice_email_log?on_conflict=user_id,invoice_id", {
            method: "POST",
            headers: { Prefer: "return=representation,resolution=ignore-duplicates" },
            body: JSON.stringify({ user_id: userId, invoice_id: invoice.id, to_email: invoice.email, status: "superseded" }),
          });
          const rows = supRes.ok ? await supRes.json().catch(() => []) : [];
          if (Array.isArray(rows) && rows.length) {
            superseded++;
            claimedToday++;
          }
        } catch (supErr) {
          console.error("[send-invoice-emails] superseded claim failed", invoice.id, supErr.message);
        }
        continue;
      }

      // Resolve the R2 PDF + grace decision BEFORE claiming: a deferral must
      // write no log row so a later sweep retries once the upload lands.
      let attachment = null;
      let pdfKey = null;
      try {
        const bucket = env.INVOICE_PDFS;
        let obj = null;
        if (bucket) {
          pdfKey = `${userId}/${invoice.id}.pdf`;
          obj = await bucket.get(pdfKey);
        } else if (!warnedMissingBucket) {
          warnedMissingBucket = true;
          console.error("[send-invoice-emails] INVOICE_PDFS binding missing — sending plain");
        }
        const stamped = Date.parse(invoice.autoEmailRequestedAt);
        const ageMs = Number.isFinite(stamped) ? today.getTime() - stamped : Infinity;
        const decision = attachmentDecision({ hasObject: !!obj, ageMs });
        if (decision === "defer") {
          waitingOnPdf++;
          continue; // no claim; retried next sweep
        }
        if (obj) {
          const buf = await obj.arrayBuffer();
          attachment = {
            filename: invoicePdfName(invoice),
            content: Buffer.from(buf).toString("base64"),
          };
        }
        // decision === "plain" → attachment stays null
      } catch (pdfErr) {
        // An R2 read glitch must never block billing — fall through to plain.
        console.error("[send-invoice-emails] pdf fetch error", invoice.id, pdfErr.message);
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
        if (!counted) claimedToday++;
        if (dueRow) retried++;

        const outcome = await retry.sendClaimed(env, {
          table: LOG,
          keyPrefix: "tr-invoice-email",
          what: WHAT,
          row,
          invoice,
          settings,
          build: () => buildInvoiceEmail({ invoice, settings, attachment, autopay: autopayByInvoice.get(invoice.id) }),
          nowMs,
        });
        if (outcome !== "sent") {
          failed++;
          continue;
        }
        sent++;
        if (pdfKey && env.INVOICE_PDFS) {
          try {
            await env.INVOICE_PDFS.delete(pdfKey);
          } catch (delErr) {
            console.error("[send-invoice-emails] pdf delete failed", invoice.id, delErr.message);
          }
        }
      } catch (invErr) {
        // e.g. the log table or its columns are missing (migration not
        // applied) or a permissions error: surfaced, nothing sent.
        failed++;
        console.error("[send-invoice-emails] invoice error", invoice.id, invErr.message);
      }
    }

    if (deferred > 0) {
      capped += deferred;
      console.error("[send-invoice-emails] daily cap reached", userId, "deferred", deferred);
    }
  }

  // Due rows the selector no longer wants: the invoice was paid or deleted, or
  // the owner turned the emails off.
  for (const row of dueByInvoice.values()) await retry.dropRetry(env, LOG, row);

  return { scanned, sent, failed, retried, capped, waitingOnPdf, superseded };
}

module.exports = { runInvoiceEmails, MAX_INVOICE_EMAILS_PER_USER_PER_DAY };
