// One automatic charge per plan occurrence (launch-readiness item 1). Two
// devices that both generate a period before syncing make two invoices for
// it; only one may ever be charged. Also: a card payment refunded and voided
// inside the 7-day window must not be charged again.

const assert = require('node:assert/strict');
const { afterEach, describe, test } = require('node:test');
const { fakeStripe } = require('./helpers/fakes.cjs');
const W = require('./helpers/autopayWorld.cjs');
const store = require('../lib/autopay/store.js');
const { runAutopayCharges } = require('../lib/autopay/runAutopayCharges.js');

const { USER, ENV } = W;
const OPEN = new Date(Date.UTC(2026, 10, 1, 14, 5));
const later = (min) => new Date(OPEN.getTime() + min * 60e3);

let w;
afterEach(() => w && w.restore());

function stripeWith(over = {}) {
  let n = 0;
  return fakeStripe({
    'checkout.sessions.list': async () => ({ data: [], has_more: false }),
    'checkout.sessions.expire': async (id) => ({ id, status: 'expired' }),
    'paymentMethods.retrieve': async () => ({ id: 'pm_1', type: 'card', customer: 'cus_1', card: { brand: 'visa', last4: '4242', exp_month: 8, exp_year: 2027 } }),
    'paymentMethods.detach': async (id) => ({ id, customer: null }),
    'paymentIntents.create': async (p) => { n += 1; return { id: `pi_${n}`, status: 'succeeded', amount: p.amount, amount_received: p.amount }; },
    'paymentIntents.cancel': async (id) => ({ id, status: 'canceled' }),
    ...over,
  });
}
const sweep = (stripe, now = OPEN) => runAutopayCharges(ENV, { stripeFactory: () => stripe, now });
const creates = (s) => s.callsTo('paymentIntents.create');
const inv = (id, data = {}, extra = {}) => W.invoiceRow({ occurrenceNumber: 3, ...data }, { id, ...extra });
const stripePayment = (over = {}) => ({ id: 'stripe_cs_1', amount: 120, date: '2026-10-31', method: 'stripe', ...over });

describe('one charge per plan occurrence', () => {
  test('two invoices for the same period: one charge, in the same sweep and later ones', async () => {
    w = W.world({ enrollments: [W.enrollmentRow()], invoices: [inv('inv1'), inv('inv2')] });
    const stripe = stripeWith();
    await sweep(stripe);
    await sweep(stripe, later(15));
    assert.equal(creates(stripe).length, 1);
    const [c] = w.db.rows('autopay_charges');
    assert.deepEqual([c.recurring_invoice_id, c.occurrence_number], ['ri1', 3]);
  });

  test('a duplicate that syncs after the charge is not charged', async () => {
    w = W.world({ enrollments: [W.enrollmentRow()], invoices: [inv('inv2')] });
    const stripe = stripeWith();
    await sweep(stripe);
    w.db.rows('invoices').push(inv('inv1'));
    await sweep(stripe, later(15));
    assert.equal(creates(stripe).length, 1);
  });

  test('a declined charge uses up the period: its duplicate is not tried', async () => {
    const { cardError } = require('./helpers/fakes.cjs');
    w = W.world({ enrollments: [W.enrollmentRow()], invoices: [inv('inv1'), inv('inv2')] });
    const stripe = stripeWith({ 'paymentIntents.create': async () => { throw cardError('card_declined', 'generic_decline', { id: 'pi_x' }); } });
    await sweep(stripe);
    await sweep(stripe, later(15));
    assert.equal(creates(stripe).length, 1);
  });

  test('different periods of one plan are each charged', async () => {
    w = W.world({ enrollments: [W.enrollmentRow()], invoices: [inv('inv1'), inv('inv2', { occurrenceNumber: 4 })] });
    const stripe = stripeWith();
    await sweep(stripe);
    assert.equal(creates(stripe).length, 2);
  });

  test('a charge recorded before the occurrence columns existed still blocks the duplicate', async () => {
    const e = W.enrollmentRow();
    w = W.world({
      enrollments: [e],
      invoices: [inv('inv1', { payments: [stripePayment({ voidedAt: '2026-11-01' })] }), inv('inv2')],
      charges: [{ id: 'c0', user_id: USER, invoice_id: 'inv1', enrollment_id: e.id, attempt: 1, amount_cents: 12000, status: 'succeeded', created_at: '2026-11-01T14:00:00.000Z' }],
    });
    const stripe = stripeWith();
    await sweep(stripe);
    assert.equal(creates(stripe).length, 0);
  });

  test('the period was already paid on the duplicate, even one deleted since: not charged', async () => {
    for (const extra of [{}, { deleted: true }]) {
      w = W.world({
        enrollments: [W.enrollmentRow()],
        invoices: [inv('inv1', { payments: [{ id: 'p1', amount: 120, date: '2026-10-30', method: 'cash' }] }, extra), inv('inv2')],
      });
      const stripe = stripeWith();
      await sweep(stripe);
      assert.equal(creates(stripe).length, 0);
      assert.equal(w.db.rows('autopay_charges').length, 0, 'the claim is released');
      w.restore();
    }
  });

  test('the database refuses a second claim for the period, and claimCharge reads that as taken', async () => {
    const e = W.enrollmentRow();
    w = W.world({ enrollments: [e] });
    const row = (invoice_id) => ({ user_id: USER, invoice_id, enrollment_id: e.id, amount_cents: 12000, status: 'claimed', recurring_invoice_id: 'ri1', occurrence_number: 3 });
    assert.ok(await store.claimCharge(ENV, row('inv1')));
    assert.equal(await store.claimCharge(ENV, row('inv2')), null);
  });
});

describe('refunds inside the charge window', () => {
  test('an autopay charge refunded and voided is not charged again', async () => {
    w = W.world({ enrollments: [W.enrollmentRow()], invoices: [inv('inv1')] });
    const stripe = stripeWith();
    await sweep(stripe);
    const d = w.db.rows('invoices')[0].data;
    d.payments[0].voidedAt = '2026-11-02';
    d.paid = false;
    await sweep(stripe, later(24 * 60));
    assert.equal(creates(stripe).length, 1);
  });

  test('a pay-page payment refunded and voided is not charged to the saved card', async () => {
    w = W.world({ enrollments: [W.enrollmentRow()], invoices: [inv('inv1', { payments: [stripePayment({ voidedAt: '2026-11-01' })] })] });
    const stripe = stripeWith();
    await sweep(stripe);
    assert.equal(creates(stripe).length, 0);
  });

  test('a cash payment entered by mistake and voided does not stop autopay', async () => {
    w = W.world({ enrollments: [W.enrollmentRow()], invoices: [inv('inv1', { payments: [{ id: 'p1', amount: 120, date: '2026-10-30', method: 'cash', voidedAt: '2026-10-30' }] })] });
    const stripe = stripeWith();
    await sweep(stripe);
    assert.equal(creates(stripe).length, 1);
  });
});
