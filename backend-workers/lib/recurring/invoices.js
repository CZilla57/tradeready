// The invoices one maintenance plan owes through today. Pure. The twin of the
// app's NativeRecurringInvoices.generate: same ids, numbers and due dates.

const { addDays, invoiceId, invoiceNumber, isEnded, isUsableRule, monthEndAnchor, nextDate } = require('./schedule');
const { isPlausibleEmail } = require('../selectInvoicesToRemind');

const MAX_PER_RUN = 60;

const needsInvoices = (row, today) => !row.deleted && !!row.data && row.data.isActive === true && row.data.nextDueDate <= today;

const isUsablePlan = (row) => isUsableRule(row.data) && Number.isFinite(row.data.amount) && Number.isInteger(row.data.dueDays) &&
  ['customerId', 'customerName', 'description'].every((key) => typeof row.data[key] === 'string');

// numbers: every invoice number in use; added to as invoices are made.
// contact: { email, phone }. payLink(id, amount) → url or null.
// → { creates, ruleData }
function planInvoices({ row, invoiceRows, contact, settings, numbers, today, stampedAt, payLink = () => null }) {
  const rule = { ...row.data, id: row.id };
  const creates = [];
  const seen = new Set();
  for (const invoice of invoiceRows) {
    if (invoice.data && invoice.data.recurringInvoiceId === row.id) seen.add(invoice.data.occurrenceNumber);
  }
  // A plan made in the app stores its start date as createdAt.
  const anchorDay = monthEndAnchor(rule.createdAt);
  let steps = 0;
  while (rule.nextDueDate <= today && !isEnded(rule) && steps++ < MAX_PER_RUN) {
    const n = rule.occurrenceCount + 1;
    if (!seen.has(n)) {
      const id = invoiceId(row.user_id, row.id, n, rule.nextDueDate);
      const number = invoiceNumber(numbers, { prefix: settings.invoicePrefix, start: settings.invoiceStartNumber });
      numbers.push(number);
      creates.push({
        id,
        data: {
          id,
          customer: rule.customerName,
          customerId: rule.customerId,
          number,
          amount: rule.amount,
          due: addDays(rule.nextDueDate, rule.dueDays),
          email: contact?.email ?? '',
          phone: contact?.phone ?? '',
          desc: rule.description,
          paid: false,
          recurringInvoiceId: row.id,
          occurrenceNumber: n,
        },
      });
    }
    rule.lastGeneratedDate = rule.nextDueDate;
    rule.occurrenceCount = n;
    rule.nextDueDate = nextDate(rule.nextDueDate, rule.cadence, anchorDay);
  }
  if (isEnded(rule)) rule.isActive = false;

  // Only the newest is emailed, so catching up never sends a stack of bills.
  // A run that stopped early has a newer one coming.
  const newest = creates[creates.length - 1];
  const caughtUp = rule.isActive === false || rule.nextDueDate > today;
  if (newest && caughtUp && rule.autoSendEnabled === true && settings.autoSendRecurringInvoicesEnabled === true &&
      isPlausibleEmail(contact?.email)) {
    newest.data.autoEmailRequestedAt = stampedAt;
    const link = payLink(newest.id, rule.amount);
    if (link) {
      newest.data.paymentLinkUrl = link;
      newest.data.paymentLinkAmount = rule.amount;
    }
  }
  const ruleData = { ...row.data };
  for (const key of ['occurrenceCount', 'nextDueDate', 'lastGeneratedDate', 'isActive']) {
    if (rule[key] !== undefined) ruleData[key] = rule[key];
  }
  return { creates, ruleData };
}

module.exports = { MAX_PER_RUN, isUsablePlan, needsInvoices, planInvoices };
