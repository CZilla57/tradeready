// The */15 cron tick (Phase 24 spec §4.6, §4.10). Recurring visits and plan
// invoices are created first, so an invoice due today can be charged and
// emailed in the same tick. Then the autopay sweep, and after it the invoice
// auto-email sweep with its hand-off —
//   autopayHandled   → those invoices get a 'superseded' log row instead of
//                      a second email (the customer already got the autopay
//                      failure/skip notice with a pay link)
//   autopayByInvoice → the "will be charged automatically" line
// Last, payment reminders that failed earlier and are due for another try (the
// daily 15:00 UTC run sends new ones). No step's failure blocks the next. Kept out of
// src/index.js so the Worker's main module exports only its default.

const { runAutopayCharges } = require('./autopay/runAutopayCharges');
const { runInvoiceEmails } = require('./sendInvoiceEmails');
const { runReminderRetries } = require('./sendReminders');
const { runRecurring } = require('./recurring/runRecurring');

async function runQuarterHourly(env, { autopay = runAutopayCharges, invoiceEmails = runInvoiceEmails, reminderRetries = runReminderRetries, recurring = runRecurring } = {}) {
  try {
    await recurring(env);
  } catch (err) {
    console.error('[run-recurring] scheduled run failed:', err.message);
  }
  let handoff = {};
  try {
    const r = await autopay(env);
    handoff = { autopayHandled: r.autopayHandled, autopayByInvoice: r.autopayByInvoice };
  } catch (err) {
    console.error('[run-autopay] scheduled run failed:', err.message);
  }
  try {
    await invoiceEmails(env, handoff);
  } catch (err) {
    console.error('[send-invoice-emails] scheduled run failed:', err.message);
  }
  try {
    await reminderRetries(env);
  } catch (err) {
    console.error('[send-reminders] scheduled retry run failed:', err.message);
  }
}

module.exports = { runQuarterHourly };
