// Recurring-plan math shared by visits and invoices. Pure. The twin of the
// app's RecurrenceRules / InvoiceNumberRules (native/TradeReadyNative/Domain/
// BusinessRules.swift); both load native/RecurringJobTests/Fixtures/
// recurring-vectors.json, so a change to one side fails the other's tests.
// Dates are the owner's calendar days ("YYYY-MM-DD"), compared as strings.

const { createHash } = require('node:crypto');

const DATE_RE = /^(\d{4})-(\d{2})-(\d{2})$/;
const CADENCES = new Set(['daily', 'weekly', 'monthly', 'quarterly', 'annually']);
const SEP = '\u001f';

const iso = (ms) => new Date(ms).toISOString().slice(0, 10);

function parts(date) {
  const m = DATE_RE.exec(typeof date === 'string' ? date : '');
  return m ? { y: Number(m[1]), m: Number(m[2]), d: Number(m[3]) } : null;
}

// A real calendar date (2026-02-30 is not).
function isDate(date) {
  const p = parts(date);
  if (!p || p.y < 1970) return false;
  const ms = Date.UTC(p.y, p.m - 1, p.d);
  return Number.isFinite(ms) && iso(ms) === date;
}

function addDays(date, days) {
  const p = parts(date);
  return p ? iso(Date.UTC(p.y, p.m - 1, p.d + days)) : date;
}

// The day to return to after a short month, for a start on the 29th-31st.
function monthEndAnchor(date) {
  const p = parts(date);
  return p && p.d > 28 ? p.d : null;
}

function nextDate(date, cadence, anchorDay = null) {
  const p = parts(date);
  if (!p) return date;
  if (cadence === 'daily') return addDays(date, 1);
  if (cadence === 'weekly') return addDays(date, 7);
  const months = { monthly: 1, quarterly: 3, annually: 12 }[cadence];
  if (!months) return date;
  const month = p.m - 1 + months;
  const last = new Date(Date.UTC(p.y, month + 1, 0)).getUTCDate();
  return iso(Date.UTC(p.y, month, Math.min(Math.max(p.d, anchorDay ?? p.d), last)));
}

function isEnded(rule) {
  if (rule.endCondition === 'count') return Number.isInteger(rule.endCount) && rule.occurrenceCount >= rule.endCount;
  if (rule.endCondition === 'date') return typeof rule.endDate === 'string' && rule.nextDueDate > rule.endDate;
  return false;
}

// What generation relies on. Anything else is skipped and logged.
function isUsableRule(rule) {
  return !!rule && CADENCES.has(rule.cadence) && isDate(rule.nextDueDate) &&
    Number.isInteger(rule.occurrenceCount) && rule.occurrenceCount >= 0 && rule.occurrenceCount < 1e6;
}

const sha = (text, chars) => createHash('sha256').update(text, 'utf8').digest('hex').slice(0, chars);

// The same ids the app gives (NativeRecurringJobs.jobID and
// NativeRecurringInvoices.invoiceID), so server and app never make two.
// A visit's id has no date in it: a changed plan can move the visit.
const visitId = (userId, ruleId, occurrence) => `jrv_${sha([userId, ruleId, occurrence].join(SEP), 24)}`;
const invoiceId = (userId, ruleId, occurrence, date) =>
  `inv${Date.parse(`${date}T12:00:00.000Z`)}_${sha([userId, ruleId, occurrence].join(SEP), 16)}`;

function invoiceNumber(existing, { prefix: rawPrefix, start: rawStart } = {}) {
  const prefix = String(rawPrefix ?? '').trim().replace(/[-\s]+$/, '') || 'INV';
  const start = Number.isFinite(rawStart) && rawStart >= 1 ? Math.trunc(rawStart) : 1;
  let max = 0;
  for (const number of existing) {
    let raw = String(number ?? '');
    if (raw.toLowerCase().startsWith(prefix.toLowerCase())) raw = raw.slice(prefix.length);
    const n = Number(raw.replace(/[^0-9]/g, ''));
    if (Number.isSafeInteger(n) && n > max) max = n;
  }
  return `${prefix}-${String(Math.max(max + 1, start)).padStart(4, '0')}`;
}

module.exports = {
  addDays, invoiceId, invoiceNumber, isDate, isEnded, isUsableRule, monthEndAnchor, nextDate, sha, visitId,
};
