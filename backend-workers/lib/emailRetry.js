// Send-with-retry for the automatic invoice and reminder emails (launch
// readiness item 2). Both sweeps claim a log row per invoice before sending;
// this module owns what happens to that row afterwards.
//
// The rule: an email that MAY have been sent is only ever resent with the
// same Resend idempotency key, inside the 24 hours Resend remembers it, so
// the customer can't get it twice.
//   - Resend refused it (401, 403, 429, …): nothing was sent. Retry later
//     with a new key.
//   - No clear answer (network error, 5xx, a Worker that died mid-send): it
//     may have been sent. Retry later with the SAME key.
//   - Resend says the message itself is wrong (400/422): stop.
//   - 409 invalid_idempotent_request: Resend already holds this key with
//     different content, so an earlier send got through to it. Stop.
// After MAX_ATTEMPTS, or once the key is too old to be safe, it stops and
// tells the owner.
//
// Row states (columns: 20261229_autopay_occurrence_email_retry.sql):
//   pending + next_attempt_at   being sent; the time is a lease. Still pending
//                               after it = the run died, outcome unknown.
//   failed + next_attempt_at    waiting for its retry
//   failed + gave_up_at         stopped; owner told once owner_notified_at set
//   next_attempt_at null        never tried again (every row from before the
//                               migration, sent and superseded rows)
//
// https://resend.com/docs/dashboard/emails/idempotency-keys

const { alertOwner } = require('./ownerAlert.js');

const MINUTE_MS = 60 * 1000;
const HOUR_MS = 60 * MINUTE_MS;
const LEASE_MS = 15 * MINUTE_MS;
// Wait after attempt 1, 2, 3, 4. All of it fits inside KEY_SAFE_MS.
const RETRY_DELAYS_MS = [15 * MINUTE_MS, HOUR_MS, 4 * HOUR_MS, 12 * HOUR_MS];
const MAX_ATTEMPTS = RETRY_DELAYS_MS.length + 1;
// Resend forgets a key after 24 h; stop an hour short.
const KEY_SAFE_MS = 23 * HOUR_MS;
const ALERT_RETRY_MS = 7 * 24 * HOUR_MS;

const RETRY_COLUMNS = 'id,user_id,invoice_id,sent_at,status,attempts,key_seq,unconfirmed_since,next_attempt_at,gave_up_at,owner_notified_at';

const iso = (ms) => new Date(ms).toISOString();

function rest(env, path, method, body, prefer = 'return=minimal') {
  return fetch(`${env.SUPABASE_URL}/rest/v1/${path}`, {
    method,
    headers: {
      Authorization: `Bearer ${env.SUPABASE_SERVICE_ROLE_KEY}`,
      apikey: env.SUPABASE_SERVICE_ROLE_KEY,
      'Content-Type': 'application/json',
      Prefer: prefer,
    },
    body: JSON.stringify(body),
  });
}

// Best effort, never throws: a failed status write must not abort the batch.
// The row then keeps its lease and is retried with the same key, which Resend
// answers without sending again.
async function patchRow(env, table, id, patch) {
  try {
    const r = await rest(env, `${table}?id=eq.${encodeURIComponent(id)}`, 'PATCH', patch);
    if (!r.ok) console.error(`[email-retry] ${table} status write non-2xx`, id, r.status);
  } catch (err) {
    console.error(`[email-retry] ${table} status write threw`, id, err.message);
  }
}

const isDue = (row, nowMs) => {
  if (row.status !== 'failed' && row.status !== 'pending') return false;
  const t = Date.parse(row.next_attempt_at);
  return Number.isFinite(t) && t <= nowMs;
};

const alertPending = (row, nowMs) => {
  const t = Date.parse(row.gave_up_at);
  return Number.isFinite(t) && !row.owner_notified_at && nowMs - t <= ALERT_RETRY_MS;
};

// First claim: insert-first, so a second run can't also send. → the row, or
// null when another run already has this invoice. Throws on a database error.
async function claimNew(env, table, { userId, invoice, nowMs }) {
  const res = await rest(
    env,
    `${table}?on_conflict=user_id,invoice_id`,
    'POST',
    { user_id: userId, invoice_id: invoice.id, to_email: invoice.email, status: 'pending', sent_at: iso(nowMs), next_attempt_at: iso(nowMs + LEASE_MS) },
    'return=representation,resolution=ignore-duplicates'
  );
  if (!res.ok) throw new Error(`claim ${res.status}: ${await res.text()}`);
  const rows = await res.json().catch(() => []);
  return Array.isArray(rows) && rows.length ? rows[0] : null;
}

// Takes a due row for another attempt. Conditional on the attempt count, so of
// two overlapping runs only one gets it. → the claimed row or null.
async function claimRetry(env, table, row, { invoice, nowMs }) {
  // A lease that ran out: the run that held it may have sent the email.
  const unconfirmed = row.unconfirmed_since || (row.status === 'pending' ? row.sent_at : null);
  const res = await rest(
    env,
    `${table}?id=eq.${encodeURIComponent(row.id)}&status=eq.${row.status}&attempts=eq.${row.attempts}`,
    'PATCH',
    { status: 'pending', attempts: row.attempts + 1, to_email: invoice.email, sent_at: iso(nowMs), next_attempt_at: iso(nowMs + LEASE_MS), unconfirmed_since: unconfirmed },
    'return=representation'
  );
  if (!res.ok) throw new Error(`retry claim ${res.status}: ${await res.text()}`);
  const rows = await res.json().catch(() => []);
  return Array.isArray(rows) && rows.length ? rows[0] : null;
}

// → { kind: 'sent' | 'refused' | 'invalid' | 'unknown' | 'mismatch', error }
async function postToResend(env, email, key) {
  let r;
  try {
    r = await fetch('https://api.resend.com/emails', {
      method: 'POST',
      headers: { Authorization: `Bearer ${env.RESEND_API_KEY}`, 'Content-Type': 'application/json', 'Idempotency-Key': key },
      body: JSON.stringify(email),
    });
  } catch (err) {
    return { kind: 'unknown', error: err.message };
  }
  if (r.ok) return { kind: 'sent' };
  const text = await r.text().catch(() => '');
  const error = `Resend ${r.status}: ${text}`;
  if (r.status === 409) return { kind: text.includes('invalid_idempotent_request') ? 'mismatch' : 'unknown', error };
  if (r.status >= 500 || r.status === 408) return { kind: 'unknown', error };
  // A bad API key can also be a 400; that is ours to fix, not the message's.
  if ([400, 413, 422].includes(r.status) && !/api key/i.test(text)) return { kind: 'invalid', error };
  return { kind: 'refused', error };
}

// The row patch after an attempt that did not end in a confirmed send.
function failurePatch(row, { kind, error }, nowMs) {
  const base = { status: 'failed', error: String(error || '').slice(0, 500) };
  const unconfirmedSince = row.unconfirmed_since || (kind === 'unknown' ? iso(nowMs) : null);
  const patch = {
    ...base,
    unconfirmed_since: unconfirmedSince,
    // A new key only when nothing sent with this one is still in doubt.
    key_seq: unconfirmedSince || kind !== 'refused' ? row.key_seq : row.key_seq + 1,
  };
  const next = nowMs + (RETRY_DELAYS_MS[row.attempts - 1] || 0);
  const canRetry =
    (kind === 'unknown' || kind === 'refused') &&
    row.attempts < MAX_ATTEMPTS &&
    (!unconfirmedSince || next - Date.parse(unconfirmedSince) <= KEY_SAFE_MS);
  return canRetry
    ? { ...patch, next_attempt_at: iso(next), gave_up_at: null }
    : { ...patch, next_attempt_at: null, gave_up_at: iso(nowMs), ...(kind === 'mismatch' && !unconfirmedSince ? { unconfirmed_since: iso(nowMs) } : {}) };
}

const line = (v, n) => String(v || '').replace(/\s+/g, ' ').trim().slice(0, n);

function notDeliveredAlert({ what, invoice, unconfirmed }) {
  const number = line(invoice && invoice.number, 60);
  const which = number ? `invoice ${number}` : 'an invoice';
  const who = line(invoice && invoice.customer, 80) || 'your customer';
  return {
    subject: unconfirmed ? `Check with ${who}: ${what} for ${which} may not have arrived` : `Not sent: ${what} for ${which}`,
    text: [
      unconfirmed
        ? `We couldn't confirm that the automatic ${what} for ${which} reached ${who}, and we've stopped trying so they don't get it twice.`
        : `The automatic ${what} for ${which} could not be sent to ${who}.`,
      unconfirmed
        ? 'Ask them if they got it. If not, open the invoice in TradeReady and send it yourself.'
        : "Check the customer's email address, then open the invoice in TradeReady and send it yourself.",
    ].join('\n'),
    pushTitle: unconfirmed ? `Check that the ${what} arrived` : `The ${what} was not sent`,
    pushBody: `${who} — ${which}`,
  };
}

async function tellOwner(env, { table, row, what, invoice, settings, nowMs }) {
  const { emailed, pushed } = await alertOwner(env, {
    userId: row.user_id,
    settings,
    alert: notDeliveredAlert({ what, invoice, unconfirmed: !!row.unconfirmed_since }),
    data: { type: 'invoice_email', invoiceId: row.invoice_id },
  });
  if (emailed || pushed) await patchRow(env, table, row.id, { owner_notified_at: iso(nowMs) });
}

// Sends the claimed row's email and records the outcome. `build` returns the
// Resend payload. → 'sent' | 'retrying' | 'gave_up'. Never throws.
async function sendClaimed(env, { table, keyPrefix, what, row, invoice, settings, build, nowMs }) {
  let result;
  if (row.unconfirmed_since && nowMs - Date.parse(row.unconfirmed_since) > KEY_SAFE_MS) {
    result = { kind: 'mismatch', error: 'earlier send unconfirmed for too long to retry safely' };
  } else {
    let email;
    try {
      email = build();
      result = await postToResend(env, email, `${keyPrefix}-${row.id}-${row.key_seq || 1}`);
    } catch (err) {
      result = { kind: 'invalid', error: err.message };
    }
  }
  if (result.kind === 'sent') {
    await patchRow(env, table, row.id, { status: 'sent', sent_at: iso(nowMs), next_attempt_at: null, unconfirmed_since: null, error: null });
    return 'sent';
  }
  console.error(`[email-retry] ${what} not sent`, invoice.id, result.kind, result.error);
  const patch = failurePatch({ ...row, attempts: row.attempts || 1, key_seq: row.key_seq || 1 }, result, nowMs);
  await patchRow(env, table, row.id, patch);
  if (patch.next_attempt_at) return 'retrying';
  await tellOwner(env, { table, row: { ...row, ...patch, user_id: row.user_id, invoice_id: invoice.id }, what, invoice, settings, nowMs });
  return 'gave_up';
}

// A due row whose email no longer applies (paid, deleted, turned off): stop
// quietly.
const dropRetry = (env, table, row) => patchRow(env, table, row.id, { next_attempt_at: null });

module.exports = {
  RETRY_COLUMNS, MAX_ATTEMPTS, RETRY_DELAYS_MS, KEY_SAFE_MS, LEASE_MS,
  isDue, alertPending, claimNew, claimRetry, sendClaimed, dropRetry, tellOwner, failurePatch,
};
