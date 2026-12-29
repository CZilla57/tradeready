// A resolved reschedule reaches the customer: the booking page, the .ics file
// and one email all carry the job's new time. Drives the real routes over a
// fake PostgREST whose transition_booking stands in for
// supabase/migrations/20261228_booking_reschedule_slot.sql. What the SQL itself
// writes is proved by supabase/verify/local/run.sh on a real Postgres; these
// tests cover what the Worker does with the answer, including when that
// migration (or the RPC altogether) is missing.

const assert = require('node:assert/strict');
const { afterEach, before, beforeEach, describe, test } = require('node:test');
const { fakeC, installFetch } = require('./helpers/fakes.cjs');

const USER = 'u1';
const MANAGE = 'm'.repeat(48);
const AUTH = { authorization: 'Bearer user-jwt' };
const PROOF = { jobId: 'j1', updatedAt: '2027-01-04T12:00:00.000Z', date: '2027-01-14', start: '14:30' };
// 09:00 and 14:30 in New York (UTC-5 in January).
const OLD_SLOT = {
  date: '2027-01-12', start: '09:00', end: '10:00', timeZone: 'America/New_York',
  startUtc: '2027-01-12T14:00:00.000Z', endUtc: '2027-01-12T15:00:00.000Z',
};
const NEW_SLOT = {
  date: '2027-01-14', start: '14:30', end: '16:00', timeZone: 'America/New_York',
  startUtc: '2027-01-14T19:30:00.000Z', endUtc: '2027-01-14T21:00:00.000Z',
};

let respondHandler;
let manageHandler;
before(async () => {
  ({ bookingRespondHandler: respondHandler } = await import('../src/routes/booking/respond.js'));
  ({ bookingManageHandler: manageHandler } = await import('../src/routes/booking/manage.js'));
});

let net;
let warnings;
const realWarn = console.warn;
const realError = console.error;
beforeEach(() => {
  warnings = [];
  console.warn = (...a) => warnings.push(a.join(' '));
  console.error = () => {};
});
afterEach(() => {
  console.warn = realWarn;
  console.error = realError;
  if (net) net.restore();
  net = null;
});

// migration: 'applied' (returns and stores the slot), 'missing' (the 20260920
// function: status only), or 'no-rpc' (404, the legacy split path).
function world({ migration = 'applied', slot = NEW_SLOT, request = {}, resendStatus = 200, settingsStatus = 200 } = {}) {
  const row = {
    id: 'bk1',
    user_id: USER,
    data: {
      id: 'bk1', status: 'reschedule_requested', kind: 'booked', name: 'Dana Fox', email: 'dana@example.com',
      slot: OLD_SLOT, manageToken: MANAGE, convertedJobId: 'j1',
      history: [{ at: 'x', actor: 'customer', event: 'booked' }, { at: 'y', actor: 'customer', event: 'request_reschedule' }],
      ...request,
    },
  };
  const emails = [];
  net = installFetch(({ u, method, json }) => {
    if (u.pathname === '/auth/v1/user') return { status: 200, body: { id: USER } };
    if (u.pathname === '/rest/v1/rpc/transition_booking') {
      if (migration === 'no-rpc') return { status: 404, body: { message: 'function not found' } };
      if (!json.p_expected.includes(row.data.status)) {
        return { status: 200, body: { ok: false, error: 'invalid_state', status: row.data.status } };
      }
      const moved = migration === 'applied' && slot ? { slot: { ...row.data.slot, ...slot } } : {};
      row.data = { ...row.data, status: json.p_target, history: [...row.data.history, json.p_history], ...moved };
      return { status: 200, body: { ok: true, status: json.p_target, ...moved } };
    }
    if (u.pathname === '/rest/v1/bookingRequests') {
      if (method === 'PATCH') { row.data = json.data; return { status: 200, body: [] }; }
      return { status: 200, body: [structuredClone(row)] };
    }
    if (u.pathname === '/rest/v1/booking_reservations') return { status: 200, body: [] };
    if (u.pathname === '/rest/v1/jobs') {
      return { status: 200, body: [{ data: { scheduledDate: PROOF.date, scheduledStartTime: PROOF.start }, updated_at: '2027-01-05T00:00:00Z' }] };
    }
    if (u.pathname === '/rest/v1/settings') return { status: settingsStatus, body: [{ data: { businessName: 'Rivera Plumbing' } }] };
    if (u.host === 'api.resend.com') { emails.push(json); return { status: resendStatus, body: {} }; }
    return undefined;
  });
  return { row, emails };
}

const resolve = (body = {}) =>
  respondHandler(fakeC({ headers: AUTH, body: { requestId: 'bk1', action: 'resolve_reschedule', scheduleProof: PROOF, ...body } }));
const view = () => manageHandler(fakeC({ method: 'GET', query: { m: MANAGE } }));
const ics = async () => String((await manageHandler(fakeC({ method: 'GET', query: { m: MANAGE, format: 'ics' } }))).body);

describe('resolved reschedule', () => {
  test('page, .ics and email all show the new time in the owner zone', async () => {
    const { emails } = world();
    const res = await resolve();
    assert.equal(res.status, 200);
    assert.deepEqual(res.body, { ok: true, status: 'confirmed' });

    const page = await view();
    assert.deepEqual(page.body, { businessName: 'Rivera Plumbing', status: 'confirmed', slot: NEW_SLOT });

    const file = await ics();
    assert.match(file, /DTSTART:20270114T193000Z\r\n/);
    assert.match(file, /DTEND:20270114T210000Z\r\n/);
    assert.match(file, /SEQUENCE:1\r\n/);
    assert.doesNotMatch(file, /20270112/);

    assert.equal(emails.length, 1);
    assert.equal(emails[0].to, 'dana@example.com');
    assert.equal(emails[0].subject, 'Your appointment is now Thursday, January 14, 2027 at 2:30 PM');
    assert.match(emails[0].text, /with Rivera Plumbing has been moved/);
    assert.match(emails[0].text, /Thursday, January 14, 2027\n2:30 PM – 4:00 PM\nLocal time at the business \(America\/New_York\)/);
    assert.ok(emails[0].text.includes(`https://gettradereadyapp.com/booking.html?m=${MANAGE}`));
  });

  test('the email uses the committed slot, not times sent by the client', async () => {
    const { emails } = world();
    await resolve({ scheduleProof: { ...PROOF, date: '2030-02-02', start: '06:00' }, slot: { date: '2030-02-02', start: '06:00' } });
    assert.equal(emails.length, 1);
    assert.doesNotMatch(emails[0].subject + emails[0].text, /2030|6:00 AM/);
  });

  test('a retry answers 409 and sends no second email', async () => {
    const { emails } = world();
    await resolve();
    const again = await resolve();
    assert.equal(again.status, 409);
    assert.deepEqual(again.body, { error: 'invalid_state', status: 'confirmed' });
    assert.equal(emails.length, 1);
  });

  test('a verified resolve at the original time says so', async () => {
    const { emails } = world({ slot: OLD_SLOT });
    await resolve({ scheduleProof: { ...PROOF, date: OLD_SLOT.date, start: OLD_SLOT.start } });
    assert.equal(emails.length, 1);
    assert.equal(emails[0].subject, 'Your appointment is confirmed for Tuesday, January 12, 2027 at 9:00 AM');
    assert.match(emails[0].text, /confirmed for its original time/);
    assert.doesNotMatch(emails[0].text, /old time/);
  });

  test('without proof: emails a moved slot, stays quiet when the slot did not move', async () => {
    const moved = world();
    await resolve({ scheduleProof: undefined });
    assert.equal(moved.emails.length, 1);
    net.restore();
    const same = world({ slot: OLD_SLOT });
    assert.equal((await resolve({ scheduleProof: undefined })).status, 200);
    assert.equal(same.emails.length, 0);
  });

  test('email trouble never fails the resolve; no address means no email', async () => {
    const failing = world({ resendStatus: 500 });
    assert.equal((await resolve()).status, 200);
    assert.equal(failing.emails.length, 1);
    net.restore();
    const nameless = world({ settingsStatus: 500 });
    assert.equal((await resolve()).status, 200);
    assert.match(nameless.emails[0].text, /with the business has been moved/);
    net.restore();
    const noAddress = world({ request: { email: '' } });
    assert.equal((await resolve()).status, 200);
    assert.equal(noAddress.emails.length, 0);
  });
});

describe('before the migration is applied', () => {
  for (const migration of ['missing', 'no-rpc']) {
    test(`${migration}: the resolve still succeeds and no email contradicts the page`, async () => {
      const { emails, row } = world({ migration });
      const res = await resolve();
      assert.equal(res.status, 200);
      assert.deepEqual(res.body, { ok: true, status: 'confirmed' });
      assert.deepEqual(row.data.slot, OLD_SLOT);
      assert.equal(emails.length, 0);
      if (migration === 'missing') assert.ok(warnings.some((w) => w.includes('returned no new slot')));
    });
  }
});

test('an .ics for a booking that never moved has no SEQUENCE line', async () => {
  world({ request: { status: 'confirmed', history: [] } });
  const file = await ics();
  assert.match(file, /DTSTART:20270112T140000Z/);
  assert.doesNotMatch(file, /SEQUENCE/);
});
