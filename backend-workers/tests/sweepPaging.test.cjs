// PostgREST returns at most 1000 rows per request (or fewer, if configured).
// The reminder and invoice-email sweeps read every owner's rows, so they must
// follow pages or owners past the cap silently get no emails.
const { test } = require('node:test');
const assert = require('node:assert/strict');
const { installFetch, jsonRes } = require('./helpers/fakes.cjs');
const { runReminders } = require('../lib/sendReminders.js');
const { runInvoiceEmails } = require('../lib/sendInvoiceEmails.js');

const ENV = { SUPABASE_URL: 'https://supa.test', SUPABASE_SERVICE_ROLE_KEY: 'srk', RESEND_API_KEY: 're_test' };
const CAP = 2; // rows the fake server returns per request, whatever is asked

for (const [name, run] of [['reminders', runReminders], ['invoice emails', runInvoiceEmails]]) {
  test(`${name}: every page of invoices, settings and log rows is read`, async () => {
    const ids = ['a', 'b', 'c', 'd', 'e'];
    const read = {};
    const net = installFetch((call) => {
      const table = call.u.pathname.split('/').pop();
      const key = table === 'settings' ? 'user_id' : 'id';
      const after = (call.u.searchParams.get(key) || '').replace(/^gt\./, '');
      const page = ids.filter((id) => id > after).slice(0, CAP)
        .map((id) => ({ id, user_id: table === 'settings' ? id : 'u', invoice_id: id, sent_at: null, data: {} }));
      (read[table] ||= new Set());
      page.forEach((r) => read[table].add(r[key]));
      return jsonRes(page);
    });
    try { await run(ENV); } finally { net.restore(); }
    const log = name === 'reminders' ? 'auto_reminder_log' : 'auto_invoice_email_log';
    for (const table of ['invoices', 'settings', log]) assert.deepEqual([...read[table]].sort(), ids, table);
  });
}
