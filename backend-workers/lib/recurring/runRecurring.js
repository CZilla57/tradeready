// Creates recurring visits (60 days ahead) and maintenance-plan invoices (on
// their date), whether or not anyone opens the app. Runs first in the */15
// tick, so an invoice due today can be charged and emailed in the same tick,
// and for one owner right after the app saves a plan
// (src/routes/recurring/run.js).
//
// Every change goes through apply_recurring_records, which refuses it if the
// plan changed since it was read. A plan that fails is logged and tried again
// next time; it never stops the others.

const { sbGetAll, sbWrite, fetchSettingsForUsers, fetchStripeAccountId } = require('../autopay/store');
const { nowInZone } = require('../booking/availability');
const { mintInvoicePayToken, payPageUrl, MAX_CENTS } = require('../pay/payToken');
const visits = require('./visits');
const invoices = require('./invoices');

// Used when the owner never set a time zone: the last US day to begin, so
// nothing is dated or billed before that day has started for the owner.
const FALLBACK_ZONE = 'Pacific/Honolulu';
// Two or three requests each; Cloudflare limits requests per run. The rest
// follow 15 minutes later.
const MAX_PLANS_PER_RUN = 150;
const PLAN_COLUMNS = 'id,user_id,data,deleted,updated_at';
const enc = encodeURIComponent;

function ownerToday(settings, deviceZone, nowMs) {
  for (const zone of [settings.schedule && settings.schedule.timeZone, deviceZone]) {
    if (typeof zone !== 'string' || !zone) continue;
    try {
      return nowInZone(zone, nowMs).date;
    } catch {
      // not a zone this runtime knows
    }
  }
  return nowInZone(FALLBACK_ZONE, nowMs).date;
}

async function apply(env, table, row, { creates = [], moves = [], removes = [], ruleData }) {
  return sbWrite(env, 'POST', 'rpc/apply_recurring_records', {
    p_user_id: row.user_id,
    p_rule_table: table,
    p_rule_id: row.id,
    p_rule_updated_at: row.updated_at,
    p_rule_data: ruleData,
    p_creates: creates,
    p_moves: moves,
    p_removes: removes,
  });
}

// What every invoice of one owner needs, read once per owner and run.
async function loadBilling(env, userId, settings) {
  const user = `user_id=eq.${enc(userId)}`;
  const [invoiceRows, customerRows, account] = await Promise.all([
    sbGetAll(env, `invoices?${user}&select=id,data,deleted`),
    sbGetAll(env, `customers?${user}&deleted=is.false&select=id,data`),
    settings.provider === 'stripe' && env.PAY_LINK_SIGNING_SECRET ? fetchStripeAccountId(env, userId) : null,
  ]);
  const contacts = new Map();
  const contactsByName = new Map();
  for (const { id, data } of customerRows) {
    if (!data) continue;
    const contact = { email: data.email, phone: data.phone };
    contacts.set(id, contact);
    if (!contactsByName.has(data.name)) contactsByName.set(data.name, contact);
  }
  return {
    invoiceRows,
    numbers: invoiceRows.filter((r) => !r.deleted && r.data).map((r) => r.data.number),
    contactFor: (rule) => contacts.get(rule.customerId) || contactsByName.get(rule.customerName),
    payLink: (invoiceId, amount) => {
      const cents = Math.round(Number(amount) * 100);
      if (!account || !(cents > 0 && cents <= MAX_CENTS)) return null;
      return payPageUrl(env, 't', mintInvoicePayToken(env.PAY_LINK_SIGNING_SECRET, { userId, invoiceId, cents, balanceCents: cents }));
    },
  };
}

// → { plans, created, moved, removed, stale, failed, deferred }
async function runRecurring(env, { now = new Date(), userId = null, timeZone = null } = {}) {
  if (!env.SUPABASE_URL || !env.SUPABASE_SERVICE_ROLE_KEY) {
    throw new Error('Server misconfiguration: SUPABASE_URL, SUPABASE_SERVICE_ROLE_KEY required.');
  }
  const only = userId ? `user_id=eq.${enc(userId)}&` : '';
  const [jobPlans, invoicePlans] = await Promise.all([
    sbGetAll(env, `recurringJobs?${only}select=${PLAN_COLUMNS}`),
    sbGetAll(env, `recurringInvoices?${only}deleted=is.false&select=${PLAN_COLUMNS}`),
  ]);
  const settingsByUser = await fetchSettingsForUsers(env, [...jobPlans, ...invoicePlans].map((r) => r.user_id));
  const settingsOf = (id) => settingsByUser.get(id) || {};
  const todayOf = (id) => ownerToday(settingsOf(id), timeZone, now.getTime());

  const work = [
    ...invoicePlans.filter((r) => invoices.needsInvoices(r, todayOf(r.user_id))).map((row) => ({ table: 'recurringInvoices', row })),
    ...jobPlans.filter((r) => r.data && visits.needsVisits(r, todayOf(r.user_id))).map((row) => ({ table: 'recurringJobs', row })),
  ];
  const counts = { plans: 0, created: 0, moved: 0, removed: 0, stale: 0, failed: 0, deferred: Math.max(0, work.length - MAX_PLANS_PER_RUN) };
  // Start somewhere else each tick, so plans that keep failing can't hold back
  // the rest.
  const start = work.length > MAX_PLANS_PER_RUN ? (Math.floor(now.getTime() / 900_000) * MAX_PLANS_PER_RUN) % work.length : 0;
  const batch = [...work.slice(start), ...work.slice(0, start)].slice(0, MAX_PLANS_PER_RUN);

  const billing = new Map();
  for (const { table, row } of batch) {
    try {
      const today = todayOf(row.user_id);
      let change;
      if (table === 'recurringInvoices') {
        if (!invoices.isUsablePlan(row)) throw new Error('plan is missing required fields');
        const settings = settingsOf(row.user_id);
        if (!billing.has(row.user_id)) billing.set(row.user_id, await loadBilling(env, row.user_id, settings));
        const b = billing.get(row.user_id);
        change = invoices.planInvoices({
          row, settings, today, invoiceRows: b.invoiceRows, numbers: b.numbers, contact: b.contactFor(row.data),
          payLink: b.payLink, stampedAt: now.toISOString(),
        });
      } else {
        if (!visits.isUsablePlan(row)) throw new Error('plan is missing required fields');
        const jobRows = await sbGetAll(
          env, `jobs?user_id=eq.${enc(row.user_id)}&data->>recurringJobId=eq.${enc(row.id)}&select=id,data,deleted,updated_at`);
        change = visits.planVisits({ row, jobRows, today });
      }
      const result = await apply(env, table, row, change);
      if (result.status !== 'ok') {
        counts.stale++;
        continue;
      }
      counts.plans++;
      for (const key of ['created', 'moved', 'removed']) counts[key] += result[key];
    } catch (err) {
      counts.failed++;
      console.error('[run-recurring] plan failed', table, row.id, err.message);
    }
  }
  if (counts.deferred) console.error('[run-recurring] plans left for the next run:', counts.deferred);
  return counts;
}

module.exports = { FALLBACK_ZONE, MAX_PLANS_PER_RUN, ownerToday, runRecurring };
