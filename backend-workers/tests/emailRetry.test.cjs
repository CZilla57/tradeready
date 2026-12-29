// Failed automatic emails are retried a limited number of times, never sent
// twice, and the owner is told when retrying stops (launch-readiness item 2).

const assert = require('node:assert/strict');
const { afterEach, describe, test } = require('node:test');
const { installFetch, fakeSupabase, jsonRes } = require('./helpers/fakes.cjs');
const W = require('./helpers/autopayWorld.cjs');
const { runInvoiceEmails } = require('../lib/sendInvoiceEmails.js');
const { runReminders, runReminderRetries } = require('../lib/sendReminders.js');
const { MAX_ATTEMPTS } = require('../lib/emailRetry.js');

const { USER, OWNER_EMAIL } = W;
const ENV = { SUPABASE_URL: 'https://supa.test', SUPABASE_SERVICE_ROLE_KEY: 'srk', RESEND_API_KEY: 're_test' };
const T0 = Date.parse('2026-11-10T15:00:00.000Z');
const at = (min) => new Date(T0 + min * 60e3);
const DAY = 24 * 60;

let net;
afterEach(() => net && net.restore());

// A Resend that behaves as documented: a key it accepted answers the same
// again without sending; the same key with other content is a 409. `script`
// decides each customer send: 200 | status | 'lost' (accepted, reply lost).
function setup({ log = 'auto_invoice_email_log', script = [], invoice = {}, settings = {}, rows = [], ownerDown = false, pushToken = null } = {}) {
  const db = fakeSupabase(
    {
      invoices: [W.invoiceRow({ recurringInvoiceId: undefined, autoEmailRequestedAt: at(-2 * DAY).toISOString(), due: '2026-11-01', ...invoice })],
      settings: [W.settingsRow({ autoEmailInvoiceOnComplete: true, autoSendEmailEnabled: true, rules: [{ days: 3 }], pushToken, ...settings })],
      jobs: [], autopay_enrollments: [], autopay_charges: [],
      [log]: rows,
    },
    { unique: { [log]: [['user_id', 'invoice_id']] }, defaults: { [log]: () => ({ attempts: 1, key_seq: 1, unconfirmed_since: null, next_attempt_at: null, gave_up_at: null, owner_notified_at: null }) } }
  );
  const s = { db, script: [...script], attempts: [], delivered: [], owner: [], ownerDown, accepted: new Map(), row: () => db.rows(log)[0], invoice: () => db.rows('invoices')[0] };
  net = installFetch((call) => {
    if (call.u.origin === 'https://api.resend.com') {
      if (call.json.to[0] === OWNER_EMAIL || call.json.to === OWNER_EMAIL) {
        if (s.ownerDown) return jsonRes({ message: 'down' }, 500);
        s.owner.push(call.json);
        return jsonRes({ id: 'o' });
      }
      const key = call.headers['idempotency-key'];
      s.attempts.push(key);
      if (s.accepted.has(key)) return s.accepted.get(key) === call.body ? jsonRes({ id: 'e' }) : jsonRes({ name: 'invalid_idempotent_request' }, 409);
      const step = s.script.length ? s.script.shift() : 200;
      if (step === 200 || step === 'lost') {
        s.accepted.set(key, call.body);
        s.delivered.push(call.json);
        if (step === 'lost') throw new TypeError('network lost');
        return jsonRes({ id: 'e' });
      }
      return jsonRes({ name: 'x', message: 'nope' }, step);
    }
    if (call.u.pathname.startsWith('/auth/v1/admin/users/')) return jsonRes({ id: USER, email: OWNER_EMAIL });
    return db.handle(call);
  });
  return s;
}
const emails = (min) => runInvoiceEmails(ENV, { now: at(min) });

describe('invoice emails', () => {
  test('an outage: the email is retried and arrives once, and the owner hears nothing', async () => {
    const s = setup({ script: [503, 429] });
    await emails(0);
    assert.equal(s.row().status, 'failed');
    await emails(10);
    assert.equal(s.attempts.length, 1, 'not before its retry time');
    await emails(15);
    await emails(80);
    assert.equal(s.delivered.length, 1);
    assert.deepEqual([s.row().status, s.row().attempts, s.row().next_attempt_at], ['sent', 3, null]);
    await emails(DAY);
    assert.equal(s.attempts.length, 3);
    assert.equal(s.owner.length, 0);
  });

  test('accepted but the reply was lost: retried with the same key, delivered once', async () => {
    const s = setup({ script: ['lost'] });
    await emails(0);
    await emails(15);
    assert.equal(s.attempts[0], s.attempts[1]);
    assert.equal(s.delivered.length, 1);
    assert.equal(s.row().status, 'sent');
  });

  test('accepted, reply lost, then the invoice changed: not sent again, owner asked to check', async () => {
    const s = setup({ script: ['lost'] });
    await emails(0);
    s.invoice().data.amount = 95;
    await emails(15);
    await emails(DAY);
    assert.equal(s.delivered.length, 1);
    assert.equal(s.owner.length, 1);
    assert.match(s.owner[0].subject, /may not have arrived/);
  });

  test('a clear refusal gets a new key, unless an earlier send is still in doubt', async () => {
    let s = setup({ script: [403] });
    await emails(0); await emails(15);
    assert.notEqual(s.attempts[0], s.attempts[1]);
    net.restore();
    s = setup({ script: ['lost', 200] });
    // The key already accepted never reaches the script, so drop it to model a 429 in between.
    await emails(0);
    const key = s.attempts[0];
    s.accepted.delete(key); s.script = [429];
    await emails(15); await emails(80);
    assert.deepEqual(s.attempts, [key, key, key]);
  });

  test('a run that died mid-send is retried with the same key', async () => {
    const s = setup({ rows: [{ id: 'log1', user_id: USER, invoice_id: 'inv1', status: 'pending', attempts: 1, key_seq: 1, sent_at: at(-20).toISOString(), next_attempt_at: at(-5).toISOString() }] });
    await emails(0);
    assert.deepEqual(s.attempts, ['tr-invoice-email-log1-1']);
    assert.equal(s.row().status, 'sent');
  });

  test('an unconfirmed send older than Resend remembers is never resent', async () => {
    const s = setup({ rows: [{ id: 'log1', user_id: USER, invoice_id: 'inv1', status: 'pending', attempts: 1, key_seq: 1, sent_at: at(-DAY).toISOString(), next_attempt_at: at(-DAY + 15).toISOString() }] });
    await emails(0);
    assert.equal(s.attempts.length, 0);
    assert.equal(s.owner.length, 1);
  });

  test(`gives up after ${MAX_ATTEMPTS} tries and tells the owner once`, async () => {
    const s = setup({ script: Array(20).fill(429) });
    for (let m = 0; m <= 3 * DAY; m += 15) await emails(m);
    assert.equal(s.attempts.length, MAX_ATTEMPTS);
    assert.equal(s.owner.length, 1);
    assert.match(s.owner[0].subject, /^Not sent: invoice email for invoice INV-0042/);
    assert.ok(s.row().gave_up_at && s.row().owner_notified_at);
  });

  test('a message Resend rejects outright is not retried; the owner is told', async () => {
    const s = setup({ script: [422] });
    await emails(0); await emails(DAY);
    assert.equal(s.attempts.length, 1);
    assert.equal(s.owner.length, 1);
  });

  test('if the owner alert fails too, it is tried again', async () => {
    const s = setup({ script: [422], ownerDown: true });
    await emails(0);
    assert.equal(s.owner.length, 0);
    s.ownerDown = false;
    await emails(15); await emails(30);
    assert.equal(s.owner.length, 1);
  });

  test('paid before the retry: nothing is sent and the retry is dropped', async () => {
    const s = setup({ script: [503] });
    await emails(0);
    s.invoice().data.payments = [{ id: 'p', amount: 120, date: '2026-11-10', method: 'cash' }];
    await emails(15);
    assert.equal(s.attempts.length, 1);
    assert.equal(s.row().next_attempt_at, null);
    assert.equal(s.owner.length, 0);
  });

  test('rows from before the retry columns are never sent again', async () => {
    for (const status of ['failed', 'pending']) {
      const s = setup({ rows: [{ id: 'old', user_id: USER, invoice_id: 'inv1', status, attempts: 1, key_seq: 1, sent_at: at(-DAY).toISOString(), next_attempt_at: null }] });
      await emails(0);
      assert.equal(s.attempts.length + s.owner.length, 0);
      net.restore();
    }
  });

  test('two overlapping runs retry once', async () => {
    const s = setup({ script: [403] });
    await emails(0);
    await Promise.all([emails(15), emails(15)]);
    assert.equal(s.attempts.length, 2);
  });
});

describe('reminders', () => {
  const log = 'auto_reminder_log';

  test('a failed reminder is retried by the */15 tick the same day', async () => {
    const s = setup({ log, script: [503] });
    await runReminders(ENV, { now: at(0) });
    assert.equal(await runReminderRetries(ENV, { now: at(5) }), null, 'nothing due yet');
    const r = await runReminderRetries(ENV, { now: at(15) });
    assert.deepEqual([r.sent, r.retried], [1, 1]);
    assert.equal(s.delivered.length, 1);
    await runReminders(ENV, { now: at(DAY) });
    assert.equal(s.attempts.length, 2);
  });

  test('the retry tick never sends a reminder the daily run has not started', async () => {
    const s = setup({ log, script: [503] });
    await runReminders(ENV, { now: at(0) });
    s.db.rows('invoices').push(W.invoiceRow({ recurringInvoiceId: undefined, due: '2026-11-01' }, { id: 'inv2' }));
    await runReminderRetries(ENV, { now: at(15) });
    assert.equal(s.delivered.length, 1);
    assert.equal(s.db.rows(log).length, 1);
  });

  test('a reminder that never goes out is reported to the owner', async () => {
    const s = setup({ log, script: Array(20).fill(403) });
    await runReminders(ENV, { now: at(0) });
    for (let m = 15; m <= 2 * DAY; m += 15) await runReminderRetries(ENV, { now: at(m) });
    assert.equal(s.attempts.length, MAX_ATTEMPTS);
    assert.equal(s.owner.length, 1);
    assert.match(s.owner[0].subject, /^Not sent: payment reminder/);
  });
});
