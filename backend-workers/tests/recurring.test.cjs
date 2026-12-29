// Recurring visits (60 days ahead) and maintenance-plan invoices created by
// the server. The database function is stood in for here; the real one is
// tested by supabase/verify/local/recurring_records_test.sql.

const { test, describe, afterEach } = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const { fakeSupabase, installFetch, fakeC, jsonRes } = require('./helpers/fakes.cjs');
const schedule = require('../lib/recurring/schedule.js');
const { buildVisit, fingerprint, isUnedited, needsVisits } = require('../lib/recurring/visits.js');
const { runRecurring, ownerToday } = require('../lib/recurring/runRecurring.js');
const { runQuarterHourly } = require('../lib/cronQuarterHourly.js');
const { verifyPayToken } = require('../lib/pay/payToken.js');

const V = JSON.parse(fs.readFileSync(path.join(__dirname, '../../native/RecurringJobTests/Fixtures/recurring-vectors.json'), 'utf8'));
const U = V.ownerID;
const OTHER = '99999999-2222-3333-4444-555555555555';
const RULE = 'rj_1767000000.123456';
const ENV = { SUPABASE_URL: 'https://supa.test', SUPABASE_SERVICE_ROLE_KEY: 'srk', PAY_LINK_SIGNING_SECRET: 'pay-secret' };
const at = (date, hour = 15) => new Date(`${date}T${String(hour).padStart(2, '0')}:00:00.000Z`);
const ZONE = { schedule: { timeZone: 'America/Phoenix' } };

let clock = 0;
const stamp = () => `2027-01-01T00:00:00.${String(++clock).padStart(6, '0')}+00:00`;
const rule = (over = {}) => ({ ...V.visit.rule, cadence: 'monthly', nextDueDate: '2027-01-20', ...over });
const row = (data, over = {}) => ({ id: data.id, user_id: U, data, deleted: false, updated_at: stamp(), ...over });

// The rules of apply_recurring_records, on the fake tables.
function applyRecords(db, p) {
  const plan = db.rows(p.p_rule_table).find((r) => r.id === p.p_rule_id && r.user_id === p.p_user_id && r.updated_at === p.p_rule_updated_at);
  if (!plan) return { status: 'stale', created: 0, moved: 0, removed: 0 };
  const table = p.p_rule_table === 'recurringJobs' ? 'jobs' : 'invoices';
  const attached = new Set(['jobPhotos', 'forms', 'invoices'].flatMap((t) => db.rows(t).filter((r) => !r.deleted).map((r) => r.data.jobId)));
  const out = { status: 'ok', created: 0, moved: 0, removed: 0 };
  for (const c of p.p_creates) {
    const old = db.rows(table).find((r) => r.id === c.id);
    if (!old) db.rows(table).push({ id: c.id, user_id: p.p_user_id, data: c.data, deleted: false, updated_at: stamp() });
    else if (table === 'jobs' && old.deleted && old.data.planRemoved) Object.assign(old, { data: c.data, deleted: false, updated_at: stamp() });
    else continue;
    out.created++;
  }
  const current = (x) => db.rows('jobs').find((r) => r.id === x.id && r.updated_at === x.updated_at && !r.deleted && !attached.has(r.id));
  for (const m of p.p_moves) { const r = current(m); if (r) { Object.assign(r, { data: m.data, updated_at: stamp() }); out.moved++; } }
  for (const d of p.p_removes) {
    const r = current(d);
    if (r) { Object.assign(r, { data: { ...r.data, planRemoved: true }, deleted: true, updated_at: stamp() }); out.removed++; }
  }
  if (p.p_rule_data) Object.assign(plan, { data: p.p_rule_data, updated_at: stamp() });
  return out;
}

let net;
afterEach(() => { if (net) net.restore(); net = null; });
function world(tables = {}, { beforeApply } = {}) {
  const db = fakeSupabase({ settings: [{ user_id: U, data: ZONE }], recurringJobs: [], recurringInvoices: [], jobs: [], invoices: [], customers: [], ...tables });
  net = installFetch(async (call) => {
    if (call.u.pathname === '/auth/v1/user') return jsonRes({ id: U });
    if (call.u.pathname === '/rest/v1/rpc/apply_recurring_records') {
      if (beforeApply) await beforeApply(db, call.json);
      return jsonRes(applyRecords(db, call.json));
    }
    return db.handle(call);
  });
  return db;
}
const live = (db) => db.rows('jobs').filter((r) => !r.deleted).sort((a, b) => (a.data.scheduledDate < b.data.scheduledDate ? -1 : 1));
const dates = (db) => live(db).map((r) => r.data.scheduledDate);
const plan = (db, table = 'recurringJobs') => db.rows(table)[0];
// The owner saving something on the phone.
const edit = (r, patch) => Object.assign(r, { data: { ...r.data, ...patch }, updated_at: stamp() });
const run = (date, opts) => runRecurring(ENV, { now: at(date), ...opts });

describe('shared with the app', () => {
  test('dates, ids, numbers and the visit itself', () => {
    for (const c of V.nextDates) assert.equal(schedule.nextDate(c.from, c.cadence, c.anchorDay), c.expected, `${c.from} ${c.cadence}`);
    for (const c of V.visitIDs) assert.equal(schedule.visitId(U, c.ruleID, c.occurrence), c.expected);
    for (const c of V.invoiceIDs) assert.equal(schedule.invoiceId(U, c.ruleID, c.occurrence, c.date), c.expected);
    for (const c of V.invoiceNumbers) assert.equal(schedule.invoiceNumber(c.existing, c), c.expected);
    const { planVisit, ...visit } = buildVisit(V.visit.rule, { userId: U, occurrence: V.visit.occurrence, date: V.visit.date, today: V.visit.today });
    assert.deepEqual(visit, V.visit.expected);
    assert.match(planVisit, /^[0-9a-f]{16}$/);
  });
  test('impossible dates are not dates', () => {
    assert.equal(schedule.isDate('2027-02-28'), true);
    for (const d of ['2027-02-30', '2027-13-01', '27-01-01', '', null, '0001-01-01']) assert.equal(schedule.isDate(d), false, String(d));
  });
});

describe('visits 60 days ahead', () => {
  test('creates every visit through day 60, once, and leaves the plan dates alone', async () => {
    const db = world({ recurringJobs: [row(rule({ cadence: 'weekly', nextDueDate: '2027-01-08' }))] });
    assert.equal((await run('2027-01-04')).created, 9);
    assert.deepEqual([dates(db)[0], dates(db).at(-1)], ['2027-01-08', '2027-03-05']); // day 60 is 03-05
    assert.equal(plan(db).data.nextDueDate, '2027-01-08');
    assert.equal(plan(db).data.occurrenceCount, 1);
    assert.equal(plan(db).data.visitPlan.through, '2027-03-05');
    const again = await run('2027-01-04');
    assert.deepEqual([again.plans, again.created], [0, 0]);
    // A day later: the window slides; a week later there is one more visit.
    await run('2027-01-08');
    await run('2027-01-12');
    assert.equal(dates(db).at(-1), '2027-03-12');
    assert.equal(new Set(live(db).map((r) => r.data.occurrenceNumber)).size, live(db).length);
    assert.equal(plan(db).data.occurrenceCount, 2);
    assert.equal(plan(db).data.nextDueDate, '2027-01-15');
  });

  test('a phone that saves an older copy of the plan makes no second visit', async () => {
    const db = world({ recurringJobs: [row(rule({ cadence: 'weekly', nextDueDate: '2027-01-08' }))] });
    await run('2027-01-04');
    const old = plan(db).data;
    await run('2027-01-20');
    const before = dates(db);
    Object.assign(plan(db), { data: old, updated_at: stamp() });
    await run('2027-01-20');
    assert.deepEqual(dates(db), before);
    assert.equal(plan(db).data.nextDueDate, '2027-01-22');
  });

  test('visits an older app version made, under other ids, count', async () => {
    const { planVisit, ...old } = buildVisit(rule(), { userId: U, occurrence: 2, date: '2027-01-20', today: '2027-01-20' });
    const db = world({ recurringJobs: [row(rule())], jobs: [row({ ...old, id: 'j17_rj_2' })] });
    await run('2027-01-20');
    assert.deepEqual(live(db).map((r) => [r.data.occurrenceNumber, r.data.scheduledDate]), [[2, '2027-01-20'], [3, '2027-02-20'], [4, '2027-03-20']]);
  });

  test('the phone being a day ahead of the server makes no visit come and go', async () => {
    const db = world({ settings: [], recurringJobs: [row(rule({ cadence: 'daily', nextDueDate: '2027-01-05' }))] });
    const early = { now: at('2027-01-05', 6) }; // still Jan 4 in Honolulu, Jan 5 in New York
    await runRecurring(ENV, { ...early, userId: U, timeZone: 'America/New_York' });
    const before = dates(db);
    assert.equal(before.at(-1), '2027-03-06');
    edit(plan(db), { notes: 'x', visitPlan: null });
    const r = await runRecurring(ENV, early);
    assert.deepEqual([r.created, r.moved, r.removed], [0, 0, 0]);
    assert.deepEqual(dates(db), before);
  });

  test('ends: after a number of visits, on a date', async () => {
    let db = world({ recurringJobs: [row(rule({ endCondition: 'count', endCount: 2 }))] });
    await run('2027-01-04');
    assert.deepEqual(dates(db), ['2027-01-20']);
    assert.equal(plan(db).data.isActive, true);
    await run('2027-01-20');
    assert.equal(plan(db).data.isActive, false);
    assert.deepEqual(dates(db), ['2027-01-20']);
    net.restore();
    db = world({ recurringJobs: [row(rule({ endCondition: 'date', endDate: '2027-02-19' }))] });
    await run('2027-01-04');
    assert.deepEqual(dates(db), ['2027-01-20']);
  });

  test('month ends come back to the 31st', async () => {
    const db = world({ recurringJobs: [row(rule({ nextDueDate: '2027-01-31', anchorDay: 31 }))] });
    await run('2027-01-31');
    assert.deepEqual(dates(db), ['2027-01-31', '2027-02-28', '2027-03-31']);
  });

  test('a long gap is caught up a part at a time', async () => {
    const db = world({ recurringJobs: [row(rule({ cadence: 'daily', nextDueDate: '2026-10-01' }))] });
    await run('2027-01-04');
    assert.equal(live(db).length, 60);
    await run('2027-01-04');
    await run('2027-01-04');
    assert.equal(live(db).length, 96 + 60); // Oct 1 to Jan 4, then 60 days
    assert.equal(new Set(dates(db)).size, 156);
  });
});

describe('pausing, cancelling and resuming', () => {
  async function planned(opts) {
    const db = world({ recurringJobs: [row(rule({ cadence: 'weekly', nextDueDate: '2027-01-08' }))], jobPhotos: [], forms: [] }, opts);
    await run('2027-01-04');
    return db;
  }

  test('pausing removes upcoming visits the owner has not touched, and only those', async () => {
    const db = await planned();
    const [today, moved, noted, photographed, renamed] = live(db);
    edit(moved, { scheduledDate: '2027-01-16' });
    edit(noted, { notes: 'Bring ladder' });
    db.rows('jobPhotos').push(row({ id: 'ph1', jobId: photographed.id }));
    edit(renamed, { customerName: 'Ana Ruiz', customerId: 'c9' }); // a merged customer is not an edit
    edit(plan(db), { isActive: false });
    const r = await run('2027-01-08'); // `today` is due today: it stays
    assert.equal(r.removed, 5);
    assert.deepEqual(live(db).map((x) => x.id).sort(), [today, moved, noted, photographed].map((x) => x.id).sort());
    assert.equal((await run('2027-01-09')).plans, 0);
  });

  test('deleting the plan does the same; another plan and another owner are untouched', async () => {
    const db = await planned();
    const keep = row({ ...live(db)[2].data, id: 'x1', recurringJobId: 'rj_other' });
    const foreign = row({ ...live(db)[2].data, id: 'x2' }, { user_id: OTHER });
    db.rows('jobs').push(keep, foreign);
    Object.assign(plan(db), { deleted: true, updated_at: stamp() });
    await run('2027-01-04');
    assert.deepEqual(live(db).map((r) => r.id).sort(), ['x1', 'x2']);
    assert.equal(plan(db).deleted, true);
  });

  test('a paused plan saved by a phone that never saw the server’s copy is still cleaned up', async () => {
    const db = await planned();
    Object.assign(plan(db), { data: rule({ cadence: 'weekly', nextDueDate: '2027-01-08', isActive: false }), updated_at: stamp() });
    await run('2027-01-04');
    assert.equal(live(db).length, 0);
  });

  test('resuming brings the visits back; one the owner deleted stays deleted', async () => {
    const db = await planned();
    const skipped = live(db)[1];
    Object.assign(skipped, { deleted: true, updated_at: stamp() });
    await run('2027-01-05');
    edit(plan(db), { isActive: false });
    await run('2027-01-05');
    assert.equal(live(db).length, 0);
    edit(plan(db), { isActive: true });
    await run('2027-01-05');
    assert.equal(live(db).length, 8);
    assert.ok(!dates(db).includes('2027-01-15'));
    assert.ok(live(db).every((r) => isUnedited(r.data) && r.data.planRemoved === undefined));
  });

  test('changing how often moves unedited visits and drops the extra ones', async () => {
    const db = await planned();
    edit(plan(db), { cadence: 'monthly' });
    await run('2027-01-04');
    assert.deepEqual(dates(db), ['2027-01-08', '2027-02-08']);
    edit(plan(db), { endCondition: 'count', endCount: 2 });
    await run('2027-01-04');
    assert.deepEqual(dates(db), ['2027-01-08']);
  });

  test('a visit pulled forward to today moves instead of disappearing', async () => {
    const db = await planned();
    edit(plan(db), { nextDueDate: '2027-01-04' });
    await run('2027-01-04');
    assert.equal(live(db).find((r) => r.data.occurrenceNumber === 2).data.scheduledDate, '2027-01-04');
  });

  test('a plan changed between the read and the write is left for the next run', async () => {
    let race = false;
    const db = await planned({ beforeApply: (d) => { if (race) { race = false; edit(plan(d), { isActive: false }); } } });
    race = true;
    const r = await run('2027-01-12');
    assert.deepEqual([r.stale, r.created], [1, 0]);
    await run('2027-01-12');
    assert.ok(dates(db).every((d) => d <= '2027-01-12'));
  });

  test('saving a visit again without changing it is not an edit', () => {
    const job = buildVisit(rule(), { userId: U, occurrence: 2, date: '2027-01-20', today: '2027-01-04' });
    const resaved = { photos: null, ...Object.fromEntries(Object.entries(job).reverse()) };
    assert.equal(isUnedited(resaved), true);
    assert.equal(isUnedited({ ...job, scheduledStartTime: '09:00' }), false);
    assert.equal(isUnedited({ ...job, planVisit: undefined }), false);
    assert.notEqual(fingerprint(job), fingerprint({ ...job, status: 'complete' }));
  });
});

describe('plan invoices', () => {
  const invoicePlan = (over = {}) => ({
    id: 'rinv_1767000000000', customerId: 'c1', customerName: 'Ana Diaz', description: 'Pool plan', amount: 120, dueDays: 14, cadence: 'monthly',
    endCondition: 'never', occurrenceCount: 2, nextDueDate: '2027-01-01', isActive: true, createdAt: '2026-11-01', autoSendEnabled: true, ...over,
  });
  const customer = { id: 'c1', user_id: U, data: { id: 'c1', name: 'Ana Diaz', email: 'ana@example.test', phone: '555' }, deleted: false };
  const billed = (settings = {}, over = {}, tables = {}) => world({
    settings: [{ user_id: U, data: { ...ZONE, provider: 'stripe', autoSendRecurringInvoicesEnabled: true, ...settings } }],
    recurringInvoices: [row(invoicePlan(over))],
    customers: [customer],
    invoices: [row({ id: 'a', number: 'INV-0041' })],
    stripe_accounts: [{ user_id: U, stripe_account_id: 'acct_1' }],
    ...tables,
  });
  const made = (db) => db.rows('invoices').filter((r) => r.data.recurringInvoiceId);

  test('created on its date, with the app’s id, next number, due date and a pay link', async () => {
    const db = billed();
    assert.equal((await run('2026-12-31')).created, 0);
    assert.equal((await run('2027-01-01')).created, 1);
    const [{ id, data }] = made(db);
    assert.equal(id, schedule.invoiceId(U, 'rinv_1767000000000', 3, '2027-01-01'));
    const { paymentLinkUrl, ...rest } = data;
    assert.deepEqual(rest, {
      id, customer: 'Ana Diaz', customerId: 'c1', number: 'INV-0042', amount: 120, due: '2027-01-15', email: 'ana@example.test', phone: '555',
      desc: 'Pool plan', paid: false, recurringInvoiceId: 'rinv_1767000000000', occurrenceNumber: 3,
      autoEmailRequestedAt: '2027-01-01T15:00:00.000Z', paymentLinkAmount: 120,
    });
    const verified = verifyPayToken(ENV.PAY_LINK_SIGNING_SECRET, new URL(paymentLinkUrl).searchParams.get('t'));
    assert.match(JSON.stringify(verified), new RegExp(id));
    assert.equal(plan(db, 'recurringInvoices').data.nextDueDate, '2027-02-01');
    assert.equal((await run('2027-01-01')).created, 0);
  });

  test('catching up bills each month once and emails only the newest', async () => {
    const db = billed({}, { nextDueDate: '2026-11-01' });
    await run('2027-01-04');
    assert.deepEqual(made(db).map((r) => [r.data.number, r.data.due, !!r.data.autoEmailRequestedAt]),
      [['INV-0042', '2026-11-15', false], ['INV-0043', '2026-12-15', false], ['INV-0044', '2027-01-15', true]]);
  });

  test('not emailed unless both switches are on and there is an address; no pay link without Stripe', async () => {
    for (const [settings, over, tables] of [
      [{ autoSendRecurringInvoicesEnabled: false }, {}, {}], [{}, { autoSendEnabled: false }, {}],
      [{}, {}, { customers: [{ ...customer, data: { ...customer.data, email: '' } }] }],
    ]) {
      const db = billed(settings, over, tables);
      await run('2027-01-01');
      assert.equal(made(db)[0].data.autoEmailRequestedAt, undefined);
      net.restore();
    }
    const db = billed({ provider: 'venmo' });
    await run('2027-01-01');
    assert.ok(made(db)[0].data.autoEmailRequestedAt);
    assert.equal(made(db)[0].data.paymentLinkUrl, undefined);
  });

  test('a paused, deleted or already billed period makes nothing', async () => {
    for (const [over, rowOver, extra] of [
      [{ isActive: false }, {}, []], [{}, { deleted: true }, []],
      [{}, {}, [row({ id: 'phone', recurringInvoiceId: 'rinv_1767000000000', occurrenceNumber: 3 }, { deleted: true })]],
    ]) {
      const db = billed({}, {}, { recurringInvoices: [row(invoicePlan(over), rowOver)], invoices: extra });
      await run('2027-01-01');
      assert.equal(made(db).length, extra.length);
      net.restore();
    }
  });
});

describe('the run', () => {
  test('uses the owner’s day: their time zone, the phone’s, or the last US day to begin', () => {
    const ms = at('2027-01-05', 8).getTime();
    assert.equal(ownerToday({ schedule: { timeZone: 'America/New_York' } }, null, ms), '2027-01-05');
    assert.equal(ownerToday({ schedule: { timeZone: 'America/Los_Angeles' } }, 'America/New_York', ms), '2027-01-05');
    assert.equal(ownerToday({}, 'America/New_York', ms), '2027-01-05');
    assert.equal(ownerToday({ schedule: { timeZone: 'Not/AZone' } }, null, ms), '2027-01-04');
    assert.equal(ownerToday({}, null, ms), '2027-01-04');
  });

  test('a broken plan is skipped and the others still run', async () => {
    const db = world({ recurringJobs: [row(rule({ id: 'rj_bad', nextDueDate: '2027-02-31' })), row(rule({ id: 'rj_gap', title: undefined })), row(rule())] });
    const r = await run('2027-01-20');
    assert.equal(r.failed, 2);
    assert.deepEqual([...new Set(live(db).map((x) => x.data.recurringJobId))], [RULE]);
  });

  test('for one owner, only that owner’s plans', async () => {
    const db = world({ recurringJobs: [row(rule()), row(rule({ id: 'rj_2' }), { user_id: OTHER })] });
    await run('2027-01-04', { userId: OTHER });
    assert.ok(live(db).length && live(db).every((r) => r.user_id === OTHER));
  });

  test('without the database function nothing changes', async () => {
    const db = world({ recurringJobs: [row(rule())] }, { beforeApply: () => { throw new Error('missing'); } });
    assert.equal((await run('2027-01-04')).failed, 1);
    assert.equal(needsVisits(plan(db), '2027-01-04'), true);
  });

  test('the 15-minute tick creates first, and a failure never blocks billing', async () => {
    const order = [];
    const step = (name, result) => async () => { order.push(name); return result; };
    await runQuarterHourly(ENV, {
      recurring: async () => { order.push('recurring'); throw new Error('boom'); },
      autopay: step('autopay', {}), invoiceEmails: step('emails'), reminderRetries: step('reminders'),
    });
    assert.deepEqual(order, ['recurring', 'autopay', 'emails', 'reminders']);
  });

  test('the app’s route needs a session and runs for that owner', async () => {
    const { recurringRunHandler } = await import('../src/routes/recurring/run.js');
    const db = world({ recurringJobs: [row(rule({ cadence: 'daily', nextDueDate: schedule.addDays(new Date().toISOString().slice(0, 10), 1) }))] });
    assert.equal((await recurringRunHandler(fakeC({ body: {} }))).status, 401);
    const headers = { authorization: 'Bearer jwt' };
    assert.deepEqual((await recurringRunHandler(fakeC({ headers, body: { timeZone: 'America/Phoenix' } }))).body, { changed: true });
    assert.ok(live(db).length >= 59);
    assert.deepEqual((await recurringRunHandler(fakeC({ headers, body: { timeZone: 'America/Phoenix' } }))).body, { changed: false });
    assert.equal((await recurringRunHandler(fakeC({ method: 'GET', headers }))).status, 405);
  });
});
