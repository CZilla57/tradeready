// The customer's page says "Your tradesperson has been notified" after an
// online Approve / Decline. These tests hold the Worker to that: one owner
// email per recorded decision, none on a replay, and a failed email never
// costs the customer their decision.
const { describe, test, beforeEach, afterEach } = require('node:test');
const assert = require('node:assert/strict');
const { fakeC, installFetch, jsonRes } = require('./helpers/fakes.cjs');
const { buildDecisionAlert } = require('../lib/estimate/decisionNotice.js');

const TOKEN = 'a'.repeat(48);
const OWNER = '11111111-1111-4111-8111-111111111111';
const settle = () => new Promise((r) => setTimeout(r, 20));

function jobRow(approval, extra = {}) {
  return {
    id: 'j1', user_id: OWNER, updated_at: '2026-12-01T00:00:00.000Z',
    data: { id: 'j1', title: 'Water heater swap', customerName: 'Dana Ruiz', approval, ...extra },
  };
}

describe('owner notice on an online decision', () => {
  let row; let emails; let net; let resendStatus; let respond; let changeRespond;
  beforeEach(async () => {
    ({ estimateRespondHandler: respond } = await import('../src/routes/estimate/respond.js'));
    ({ changeRespondHandler: changeRespond } = await import('../src/routes/estimate/changeRespond.js'));
    emails = []; resendStatus = 200;
    net = installFetch((call) => {
      if (call.u.host === 'api.resend.com') { emails.push(call.json); return jsonRes({ id: 'e1' }, resendStatus); }
      if (call.u.pathname.startsWith('/auth/v1/admin/users/')) return jsonRes({ email: 'owner@example.com' });
      if (call.u.pathname === '/rest/v1/settings') return jsonRes([{ data: { businessName: 'Rector HVAC' } }]);
      if (call.u.pathname === '/rest/v1/jobs') {
        if (call.method === 'GET') return jsonRes([row]);
        row = { ...row, data: call.json.data };
        return jsonRes([row]);
      }
      return jsonRes([]);
    });
  });
  afterEach(() => net.restore());

  const snapshot = { jobTitle: 'Water heater swap', customerName: 'Dana Ruiz', total: 1200 };
  const answer = (handler, body) => handler(fakeC({ body: { jobId: 'j1', token: TOKEN, ...body } }));

  test('approve sends exactly one email; replaying the approval sends none', async () => {
    row = jobRow({ token: TOKEN, snapshot });
    const first = await answer(respond, { decision: 'approved', signerName: 'Dana Ruiz' });
    await settle();
    assert.equal(first.status, 200);
    assert.equal(emails.length, 1);
    assert.equal(emails[0].subject, 'Estimate approved: Dana Ruiz, Water heater swap');
    assert.match(emails[0].text, /Approved by: Dana Ruiz/);
    assert.doesNotMatch(JSON.stringify(emails[0]), new RegExp(TOKEN));

    const again = await answer(respond, { decision: 'approved', signerName: 'Dana Ruiz' });
    await settle();
    assert.equal(again.status, 200);
    assert.equal(emails.length, 1);
  });

  test('decline sends the reason', async () => {
    row = jobRow({ token: TOKEN, snapshot });
    assert.equal((await answer(respond, { decision: 'declined', declineReason: 'Went with\nsomeone else' })).status, 200);
    await settle();
    assert.equal(emails.length, 1);
    assert.match(emails[0].subject, /^Estimate declined/);
    assert.match(emails[0].text, /Reason given: Went with someone else/);
  });

  test('a refused decision sends nothing', async () => {
    row = jobRow({ token: TOKEN, snapshot });
    assert.equal((await answer(respond, { token: 'b'.repeat(48), decision: 'approved', signerName: 'X' })).status, 404);
    await settle();
    assert.equal(emails.length, 0);
  });

  test('a failed email never fails the decision', async () => {
    resendStatus = 500;
    row = jobRow({ token: TOKEN, snapshot });
    assert.equal((await answer(respond, { decision: 'approved', signerName: 'Dana' })).status, 200);
    await settle();
    assert.equal(row.data.approval.decision, 'approved');
  });

  test('a change order names the change', async () => {
    row = jobRow(undefined, { changeOrders: [{ id: 'co1', title: 'Add shutoff valve', approval: { token: TOKEN, snapshot } }] });
    const res = await answer(changeRespond, { changeOrderId: 'co1', decision: 'approved', signerName: 'Dana Ruiz' });
    await settle();
    assert.equal(res.status, 200);
    assert.equal(emails.length, 1);
    assert.match(emails[0].subject, /^Change order approved/);
    assert.match(emails[0].text, /Change: Add shutoff valve/);
  });
});

test('the chosen option and total are listed; header fields cannot carry a newline', () => {
  const a = buildDecisionAlert({
    documentType: 'estimate', decision: 'approved',
    job: { title: 'Roof\r\nBcc: x@example.com', customerName: 'Dana' },
    signerName: 'Dana', selection: { tierName: 'Better', total: 2450.5 },
  });
  assert.doesNotMatch(a.subject, /[\r\n]/);
  assert.match(a.text, /Option chosen: Better\nApproved total: \$2,450\.50/);
});
