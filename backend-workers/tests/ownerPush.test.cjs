// G1 native remote push (Phase 12 plan §3 12.00b.4): the direct APNs sender
// (lib/apns.js), the shared owner-push helper and its token routing
// (lib/ownerPush.js), and the three callers (notifyOwner, notifyOwnerUpdate,
// alertOwner) keeping the fire-and-forget contract. No network: global.fetch
// is a recording fake, and the .p8 key is a P-256 key generated per run.

const assert = require('node:assert/strict');
const { describe, test, before, beforeEach, afterEach } = require('node:test');
const { Buffer } = require('node:buffer');
const A = require('../lib/apns.js');
const { claimTime, pushTarget, sendOwnerPush, EXPO_PUSH_URL } = require('../lib/ownerPush.js');
const { notifyOwner, notifyOwnerUpdate } = require('../lib/booking/notifyOwner.js');
const { alertOwner } = require('../lib/ownerAlert.js');
const { installFetch, jsonRes } = require('./helpers/fakes.cjs');

const HEX = '0f'.repeat(32);
const KEY_ID = 'ABC123DEFG';
const TEAM_ID = 'TEAM456XYZ';
const NATIVE = { token: HEX, kind: 'apns', environment: 'production', platform: 'ios', updatedAt: '2026-10-17T00:00:00.000Z' };
const EXPO = { token: 'ExponentPushToken[abc]', platform: 'ios', updatedAt: '2026-09-01T00:00:00.000Z' };

let keyP8;
let publicKey;

function b64urlDecode(part) {
  return Buffer.from(part.replace(/-/g, '+').replace(/_/g, '/'), 'base64');
}

function decodeJwt(jwt) {
  const [h, c, s] = jwt.split('.');
  return { header: JSON.parse(b64urlDecode(h)), claims: JSON.parse(b64urlDecode(c)), signature: b64urlDecode(s), signingInput: `${h}.${c}` };
}

function env(extra = {}) {
  return {
    SUPABASE_URL: 'https://supa.test',
    SUPABASE_SERVICE_ROLE_KEY: 'srk',
    RESEND_API_KEY: 're_test',
    APNS_KEY_P8: keyP8,
    APNS_KEY_ID: KEY_ID,
    APNS_TEAM_ID: TEAM_ID,
    ...extra,
  };
}

// Routes Supabase admin, the token claim lookup (`claims`: other owners'
// settings rows naming the token), Resend, Expo and APNs; records every call by kind.
function installWorld({ apnsStatus = 200, apnsReason = '', expoStatus = 200, resendStatus = 200, apnsThrows = false, claims = [], claimStatus = 200 } = {}) {
  const seen = { emails: [], expo: [], apns: [], claimChecks: [], order: [] };
  const net = installFetch((call) => {
    if (call.u.pathname.startsWith('/auth/v1/admin/users/')) return jsonRes({ id: 'u1', email: 'owner@example.com' });
    if (call.u.pathname === '/rest/v1/settings') {
      seen.claimChecks.push(call);
      seen.order.push('claim');
      return claimStatus === 200 ? jsonRes(claims) : jsonRes({ message: 'down' }, claimStatus);
    }
    if (call.u.origin === 'https://api.resend.com') {
      seen.emails.push(call.json);
      seen.order.push('email');
      return jsonRes({ id: 'email_1' }, resendStatus);
    }
    if (call.u.origin === 'https://exp.host') {
      seen.expo.push(call.json);
      seen.order.push('push');
      return jsonRes({ data: { status: 'ok' } }, expoStatus);
    }
    if (call.u.origin === A.APNS_ORIGINS.production || call.u.origin === A.APNS_ORIGINS.sandbox) {
      seen.apns.push(call);
      seen.order.push('push');
      if (apnsThrows) throw new TypeError('network connection lost');
      return apnsStatus === 200 ? new Response('', { status: 200, headers: { 'apns-id': 'x' } }) : jsonRes({ reason: apnsReason }, apnsStatus);
    }
    throw new Error(`unrouted ${call.method} ${call.url}`);
  });
  return { seen, restore: () => net.restore() };
}

function captureErrors() {
  const original = console.error;
  const lines = [];
  console.error = (...args) => lines.push(args.join(' '));
  return { lines, restore: () => { console.error = original; } };
}

before(async () => {
  const pair = await crypto.subtle.generateKey({ name: 'ECDSA', namedCurve: 'P-256' }, true, ['sign', 'verify']);
  const der = Buffer.from(await crypto.subtle.exportKey('pkcs8', pair.privateKey)).toString('base64');
  keyP8 = `-----BEGIN PRIVATE KEY-----\n${der.match(/.{1,64}/g).join('\n')}\n-----END PRIVATE KEY-----\n`;
  publicKey = pair.publicKey;
});

beforeEach(() => A.resetProviderTokenCache());

describe('APNs provider token (ES256 JWT)', () => {
  test('header, claims and a signature the public key verifies', async () => {
    const now = Date.parse('2026-10-17T12:00:00Z');
    const jwt = await A.signProviderToken({ keyP8, keyId: KEY_ID, teamId: TEAM_ID }, now);
    const { header, claims, signature, signingInput } = decodeJwt(jwt);
    assert.deepEqual(header, { alg: 'ES256', kid: KEY_ID });
    assert.deepEqual(claims, { iss: TEAM_ID, iat: Math.floor(now / 1000) });
    assert.equal(signature.length, 64, 'raw r||s, not DER');
    const ok = await crypto.subtle.verify({ name: 'ECDSA', hash: 'SHA-256' }, publicKey, signature, Buffer.from(signingInput));
    assert.equal(ok, true);
  });

  test('a bare base64 DER key works too', async () => {
    const bare = keyP8.replace(/-----[A-Z ]+-----/g, '').replace(/\s+/g, '');
    const jwt = await A.signProviderToken({ keyP8: bare, keyId: KEY_ID, teamId: TEAM_ID }, Date.now());
    assert.equal(jwt.split('.').length, 3);
  });

  test('a malformed key is refused with a named error', async () => {
    await assert.rejects(A.signProviderToken({ keyP8: 'not a key!', keyId: KEY_ID, teamId: TEAM_ID }, Date.now()), /APNS_KEY_P8/);
    await assert.rejects(A.signProviderToken({ keyP8: Buffer.from('junk').toString('base64'), keyId: KEY_ID, teamId: TEAM_ID }, Date.now()), /APNS_KEY_P8/);
  });

  test('reused for 50 minutes, then signed again; a key change signs again', async () => {
    const config = A.readApnsConfig(env());
    const t0 = Date.parse('2026-10-17T12:00:00Z');
    const first = await A.providerToken(config, t0);
    assert.equal(await A.providerToken(config, t0 + 49 * 60 * 1000), first, 'under 50 min: same token (Apple: not more often than every 20 min)');
    const later = await A.providerToken(config, t0 + 50 * 60 * 1000);
    assert.notEqual(later, first, 'at 50 min: a new token (Apple rejects one older than 60 min)');
    const otherKey = await A.providerToken({ ...config, keyId: 'ZZZ999ZZZZ' }, t0 + 50 * 60 * 1000 + 1);
    assert.equal(decodeJwt(otherKey).header.kid, 'ZZZ999ZZZZ');
    const clockBack = await A.providerToken({ ...config, keyId: 'ZZZ999ZZZZ' }, t0);
    assert.notEqual(clockBack, otherKey, 'a clock that went backwards signs again');
  });

  test('config: every secret is required and the ids are Apple-shaped', () => {
    assert.equal(A.readApnsConfig(env()).topic, A.DEFAULT_TOPIC);
    assert.equal(A.readApnsConfig(env({ APNS_TOPIC: 'com.example.app' })).topic, 'com.example.app');
    for (const missing of ['APNS_KEY_P8', 'APNS_KEY_ID', 'APNS_TEAM_ID']) {
      assert.equal(A.readApnsConfig(env({ [missing]: undefined })), null, `${missing} missing`);
    }
    assert.equal(A.readApnsConfig(env({ APNS_KEY_ID: 'short' })), null);
    assert.equal(A.readApnsConfig(env({ APNS_TEAM_ID: 'lowercase12' })), null);
  });
});

describe('APNs request', () => {
  test('production and sandbox hosts, the token in the path, alert headers', () => {
    const message = { title: 'New quote request', body: 'Pat — Fix sink', data: { type: 'booking_request' } };
    const prod = A.buildApnsRequest({ token: HEX, environment: 'production', topic: 'com.gettradereadyapp.tradeready', jwt: 'j.w.t', message });
    assert.equal(prod.url, `https://api.push.apple.com/3/device/${HEX}`);
    assert.deepEqual(prod.init.headers, {
      authorization: 'bearer j.w.t',
      'apns-topic': 'com.gettradereadyapp.tradeready',
      'apns-push-type': 'alert',
      'apns-priority': '10',
      'content-type': 'application/json',
    });
    assert.deepEqual(JSON.parse(prod.init.body), {
      type: 'booking_request',
      aps: { alert: { title: 'New quote request', body: 'Pat — Fix sink' }, sound: 'default' },
    });
    const sandbox = A.buildApnsRequest({ token: HEX, environment: 'sandbox', topic: 't', jwt: 'j', message });
    assert.equal(sandbox.url, `https://api.sandbox.push.apple.com/3/device/${HEX}`);
    const unknown = A.buildApnsRequest({ token: HEX, environment: 'staging', topic: 't', jwt: 'j', message });
    assert.equal(unknown.url.startsWith(A.APNS_ORIGINS.production), true, 'anything but sandbox is production');
  });

  test('data keys sit beside aps (the app reads userInfo.type / jobId); data cannot replace aps', () => {
    const body = JSON.parse(A.buildApnsPayload({ title: 't', body: 'b', data: { type: 'booking_update', jobId: 'j1', aps: { evil: 1 } } }));
    assert.equal(body.type, 'booking_update');
    assert.equal(body.jobId, 'j1');
    assert.deepEqual(body.aps, { alert: { title: 't', body: 'b' }, sound: 'default' });
  });

  test('a payload over 4 KB is refused before sending', () => {
    assert.throws(() => A.buildApnsPayload({ title: 't', body: 'x'.repeat(5000) }), /4 KB/);
  });

  test('device-token shape', () => {
    assert.equal(A.isApnsDeviceToken(HEX), true);
    assert.equal(A.isApnsDeviceToken('ab'.repeat(100)), true);
    assert.equal(A.isApnsDeviceToken('ab'.repeat(101)), false);
    assert.equal(A.isApnsDeviceToken('ab'.repeat(7)), false);
    assert.equal(A.isApnsDeviceToken(HEX.toUpperCase()), false, 'the app writes lowercase hex');
    assert.equal(A.isApnsDeviceToken(`${HEX}0`), false, 'odd length');
    assert.equal(A.isApnsDeviceToken('ExponentPushToken[abc]'), false);
    assert.equal(A.isApnsDeviceToken(`${HEX}/../x`), false, 'nothing that changes the path');
  });
});

describe('pushTarget: token routing', () => {
  test('native APNs, legacy Expo, nothing', () => {
    assert.deepEqual(pushTarget(NATIVE), { kind: 'apns', token: HEX, environment: 'production' });
    assert.deepEqual(pushTarget({ ...NATIVE, environment: 'sandbox' }), { kind: 'apns', token: HEX, environment: 'sandbox' });
    assert.deepEqual(pushTarget({ ...NATIVE, environment: undefined }), { kind: 'apns', token: HEX, environment: 'production' });
    assert.deepEqual(pushTarget(EXPO), { kind: 'expo', token: 'ExponentPushToken[abc]' }, 'RN tokens keep going to Expo');
    assert.equal(pushTarget({ ...NATIVE, token: 'ExponentPushToken[abc]' }), null, 'kind apns with a non-hex token is dropped');
    assert.equal(pushTarget(null), null);
    assert.equal(pushTarget(undefined), null);
    assert.equal(pushTarget({ token: '' }), null);
    assert.equal(pushTarget({ token: 42 }), null);
  });
});

describe('sendOwnerPush', () => {
  let world;
  let errors;
  afterEach(() => { world && world.restore(); errors && errors.restore(); world = null; errors = null; });

  test('a native token goes to APNs with a bearer JWT', async () => {
    world = installWorld();
    const ok = await sendOwnerPush(env(), { userId: 'u1', pushToken: NATIVE }, { title: 'T', body: 'B', data: { type: 'booking_request' } }, 'test');
    assert.equal(ok, true);
    assert.equal(world.seen.apns.length, 1);
    assert.equal(world.seen.expo.length, 0);
    const call = world.seen.apns[0];
    assert.equal(call.url, `https://api.push.apple.com/3/device/${HEX}`);
    assert.match(call.headers.authorization, /^bearer [\w-]+\.[\w-]+\.[\w-]+$/);
    assert.equal(decodeJwt(call.headers.authorization.slice(7)).header.kid, KEY_ID);
    assert.equal(call.headers['apns-topic'], 'com.gettradereadyapp.tradeready');
    assert.equal(call.json.type, 'booking_request');
  });

  test('a sandbox token goes to the sandbox host', async () => {
    world = installWorld();
    await sendOwnerPush(env(), { userId: 'u1', pushToken: { ...NATIVE, environment: 'sandbox' } }, { title: 'T', body: 'B', data: {} }, 'test');
    assert.equal(world.seen.apns[0].u.origin, A.APNS_ORIGINS.sandbox);
  });

  test('an Expo token goes to Expo exactly as before', async () => {
    world = installWorld();
    const ok = await sendOwnerPush(env(), { userId: 'u1', pushToken: EXPO }, { title: 'T', body: 'B', data: { type: 'autopay' } }, 'test');
    assert.equal(ok, true);
    assert.equal(world.seen.apns.length, 0);
    assert.deepEqual(world.seen.expo, [{ to: 'ExponentPushToken[abc]', title: 'T', body: 'B', data: { type: 'autopay' } }]);
    assert.equal(EXPO_PUSH_URL, 'https://exp.host/--/api/v2/push/send');
  });

  test('APNs not configured: no request, false, logged', async () => {
    world = installWorld();
    errors = captureErrors();
    const ok = await sendOwnerPush(env({ APNS_KEY_P8: undefined }), { userId: 'u1', pushToken: NATIVE }, { title: 'T', body: 'B', data: {} }, 'test');
    assert.equal(ok, false);
    assert.equal(world.seen.apns.length, 0);
    assert.match(errors.lines.join('\n'), /\[test\] push failed: APNs not configured/);
  });

  test('an APNs rejection is logged with Apple\'s reason, never the device token', async () => {
    world = installWorld({ apnsStatus: 410, apnsReason: 'Unregistered' });
    errors = captureErrors();
    const ok = await sendOwnerPush(env(), { userId: 'u1', pushToken: NATIVE }, { title: 'T', body: 'B', data: {} }, 'test');
    assert.equal(ok, false);
    const log = errors.lines.join('\n');
    assert.match(log, /APNs 410: Unregistered/);
    assert.equal(log.includes(HEX), false);
  });

  test('a network failure is swallowed', async () => {
    world = installWorld({ apnsThrows: true });
    errors = captureErrors();
    assert.equal(await sendOwnerPush(env(), { userId: 'u1', pushToken: NATIVE }, { title: 'T', body: 'B', data: {} }, 'test'), false);
    assert.match(errors.lines.join('\n'), /network connection lost/);
  });

  test('a rejected provider token is signed again on the next send', async () => {
    world = installWorld({ apnsStatus: 403, apnsReason: 'ExpiredProviderToken' });
    errors = captureErrors();
    const config = A.readApnsConfig(env());
    const cached = await A.providerToken(config, Date.now() - 10 * 60 * 1000);
    await sendOwnerPush(env(), { userId: 'u1', pushToken: NATIVE }, { title: 'T', body: 'B', data: {} }, 'test');
    assert.equal(world.seen.apns[0].headers.authorization, `bearer ${cached}`, 'the cached token was used');
    assert.notEqual(await A.providerToken(config), cached, 'the cache was cleared');
  });

  test('a malformed native token is skipped and logged', async () => {
    world = installWorld();
    errors = captureErrors();
    assert.equal(await sendOwnerPush(env(), { userId: 'u1', pushToken: { ...NATIVE, token: 'nope' } }, { title: 'T', body: 'B', data: {} }, 'test'), false);
    assert.equal(world.seen.apns.length + world.seen.expo.length, 0);
    assert.match(errors.lines.join('\n'), /malformed APNs token/);
  });

  test('no token: nothing sent, nothing logged', async () => {
    world = installWorld();
    errors = captureErrors();
    assert.equal(await sendOwnerPush(env(), { userId: 'u1', pushToken: undefined }, { title: 'T', body: 'B', data: {} }, 'test'), false);
    assert.equal(world.seen.apns.length + world.seen.expo.length, 0);
    assert.deepEqual(errors.lines, []);
  });
});

describe('callers: email first, push never fails the request', () => {
  let world;
  let errors;
  afterEach(() => { world && world.restore(); errors && errors.restore(); world = null; errors = null; });

  const request = { name: 'Pat Lee', details: 'Leaky faucet', phone: '555', email: 'pat@example.com', address: '1 Main', kind: 'quote' };

  test('notifyOwner: email, then an APNs booking_request push', async () => {
    world = installWorld();
    await notifyOwner(env(), { userId: 'u1', settingsData: { pushToken: NATIVE }, request });
    assert.equal(world.seen.emails.length, 1);
    assert.deepEqual(world.seen.order, ['email', 'claim', 'push'], 'the claim check runs after the email');
    const payload = world.seen.apns[0].json;
    assert.equal(payload.type, 'booking_request');
    assert.deepEqual(payload.aps.alert, { title: 'New quote request', body: 'Pat Lee — Leaky faucet' });
  });

  test('notifyOwner: a booked slot keeps its title and body', async () => {
    world = installWorld();
    await notifyOwner(env(), {
      userId: 'u1',
      settingsData: { pushToken: NATIVE },
      request: { ...request, kind: 'booked', slot: { date: '2026-10-20', start: '09:00', timeZone: 'America/Phoenix' } },
    });
    assert.deepEqual(world.seen.apns[0].json.aps.alert, { title: 'New booked appointment', body: 'Pat Lee — 2026-10-20 at 09:00' });
  });

  test('notifyOwner: an APNs failure does not throw and the email still went', async () => {
    world = installWorld({ apnsStatus: 400, apnsReason: 'BadDeviceToken' });
    errors = captureErrors();
    await assert.doesNotReject(notifyOwner(env(), { userId: 'u1', settingsData: { pushToken: NATIVE }, request }));
    assert.equal(world.seen.emails.length, 1);
    assert.match(errors.lines.join('\n'), /\[booking\/notify\] push failed: APNs 400: BadDeviceToken/);
  });

  test('notifyOwner: an email failure does not stop the push', async () => {
    world = installWorld({ resendStatus: 500 });
    errors = captureErrors();
    await notifyOwner(env(), { userId: 'u1', settingsData: { pushToken: NATIVE }, request });
    assert.equal(world.seen.apns.length, 1);
    assert.match(errors.lines.join('\n'), /\[booking\/notify\] email failed/);
  });

  test('notifyOwner: a legacy Expo token still goes to Expo', async () => {
    world = installWorld();
    await notifyOwner(env(), { userId: 'u1', settingsData: { pushToken: EXPO }, request });
    assert.equal(world.seen.apns.length, 0);
    assert.deepEqual(world.seen.expo[0].data, { type: 'booking_request' });
  });

  test('notifyOwnerUpdate: booking_update carries the job id', async () => {
    world = installWorld();
    await notifyOwnerUpdate(env(), {
      userId: 'u1',
      settingsData: { pushToken: NATIVE },
      request: { ...request, convertedJobId: 'job-7', slot: { date: '2026-10-21', start: '13:00' } },
      event: 'request_reschedule',
    });
    const payload = world.seen.apns[0].json;
    assert.equal(payload.type, 'booking_update');
    assert.equal(payload.jobId, 'job-7');
    assert.deepEqual(payload.aps.alert, { title: 'Reschedule requested', body: 'Pat Lee — 2026-10-21 at 13:00' });
  });

  test('notifyOwnerUpdate: an estimate row routes by jobRef; no id leaves jobId out', async () => {
    world = installWorld();
    await notifyOwnerUpdate(env(), { userId: 'u1', settingsData: { pushToken: NATIVE }, request: { ...request, jobRef: 'job-9' }, event: 'quote_update' });
    await notifyOwnerUpdate(env(), { userId: 'u1', settingsData: { pushToken: NATIVE }, request, event: 'cancel' });
    assert.equal(world.seen.apns[0].json.jobId, 'job-9');
    assert.equal('jobId' in world.seen.apns[1].json, false, 'undefined drops out of the JSON; the app opens the Jobs list');
  });

  test('alertOwner: reports emailed and pushed through APNs', async () => {
    world = installWorld();
    const alert = { subject: 'Autopay failed', text: 'x', pushTitle: 'Autopay failed', pushBody: 'Card declined' };
    const result = await alertOwner(env(), { userId: 'u1', settings: { pushToken: NATIVE }, alert, data: { invoiceId: 'inv1' } });
    assert.deepEqual(result, { emailed: true, pushed: true });
    assert.equal(world.seen.apns[0].json.type, 'autopay');
    assert.equal(world.seen.apns[0].json.invoiceId, 'inv1');
  });

  test('alertOwner: a push failure reports pushed false and does not throw', async () => {
    world = installWorld({ apnsStatus: 500, apnsReason: 'InternalServerError' });
    errors = captureErrors();
    const alert = { subject: 'Paid', text: 'x', pushTitle: 'Paid', pushBody: 'b' };
    const result = await alertOwner(env(), { userId: 'u1', settings: { pushToken: NATIVE }, alert });
    assert.deepEqual(result, { emailed: true, pushed: false });
    assert.match(errors.lines.join('\n'), /\[owner-alert\] push failed/);
  });
});

// Checklist §4 risk 3: one phone's token in two accounts' settings. The
// account that claimed it most recently is the one signed in on the phone.
describe('token claim: one device, two accounts', () => {
  let world;
  let errors;
  afterEach(() => { world && world.restore(); errors && errors.restore(); world = null; errors = null; });

  const msg = { title: 'New quote request', body: 'Pat Lee — Leaky faucet', data: { type: 'booking_request' } };
  const A_CLAIM = { ...NATIVE, updatedAt: '2026-10-17T10:00:00.000Z' };
  const B_LATER = { ...NATIVE, updatedAt: '2026-10-17T11:00:00.000Z' };
  const B_EARLIER = { ...NATIVE, updatedAt: '2026-10-17T09:00:00.000Z' };

  test('the lookup: service key, other owners only, filtered on this token', async () => {
    world = installWorld();
    assert.equal(await sendOwnerPush(env(), { userId: 'u A', pushToken: A_CLAIM }, msg, 'test'), true);
    const call = world.seen.claimChecks[0];
    assert.equal(call.method, 'GET');
    assert.equal(call.u.searchParams.get('user_id'), 'neq.u A');
    assert.equal(call.u.searchParams.get('data->pushToken->>token'), `eq.${HEX}`);
    assert.equal(call.u.searchParams.get('select'), 'user_id,pushToken:data->pushToken');
    assert.equal(call.headers.apikey, 'srk');
    assert.equal(call.headers.authorization, 'Bearer srk');
  });

  test('A signed out and B signed in later: A\'s push is withheld, B\'s is sent', async () => {
    world = installWorld({ claims: [{ user_id: 'uB', pushToken: B_LATER }] });
    errors = captureErrors();
    assert.equal(await sendOwnerPush(env(), { userId: 'uA', pushToken: A_CLAIM }, msg, 'booking/notify'), false);
    assert.equal(world.seen.apns.length, 0, 'nothing reaches the phone B is signed in on');
    assert.match(errors.lines.join('\n'), /\[booking\/notify\] push skipped: another account claimed/);
    assert.doesNotMatch(errors.lines.join('\n'), new RegExp(HEX), 'the token is never logged');
    world.restore();
    world = installWorld({ claims: [{ user_id: 'uA', pushToken: A_CLAIM }] });
    assert.equal(await sendOwnerPush(env(), { userId: 'uB', pushToken: B_LATER }, msg, 'test'), true, 'B, the newest claim, gets its push');
    assert.equal(world.seen.apns.length, 1);
  });

  test('an older claim elsewhere does not block the newest', async () => {
    world = installWorld({ claims: [{ user_id: 'uB', pushToken: B_EARLIER }] });
    assert.equal(await sendOwnerPush(env(), { userId: 'uA', pushToken: A_CLAIM }, msg, 'test'), true);
  });

  test('a tie, or two unreadable stamps, withholds (unknown owner)', async () => {
    world = installWorld({ claims: [{ user_id: 'uB', pushToken: { ...A_CLAIM } }] });
    errors = captureErrors();
    assert.equal(await sendOwnerPush(env(), { userId: 'uA', pushToken: A_CLAIM }, msg, 'test'), false, 'same instant');
    world.restore();
    world = installWorld({ claims: [{ user_id: 'uB', pushToken: { ...NATIVE, updatedAt: 'x' } }] });
    assert.equal(await sendOwnerPush(env(), { userId: 'uA', pushToken: { ...NATIVE, updatedAt: undefined } }, msg, 'test'), false);
    world.restore();
    world = installWorld({ claims: [{ user_id: 'uB', pushToken: { ...NATIVE, updatedAt: undefined } }] });
    assert.equal(await sendOwnerPush(env(), { userId: 'uA', pushToken: A_CLAIM }, msg, 'test'), true, 'a stamped claim beats an unstamped one');
    assert.equal(claimTime({ updatedAt: 'nope' }), -Infinity);
    assert.equal(claimTime(undefined), -Infinity);
  });

  test('rows that are this owner, or name another token, are ignored', async () => {
    world = installWorld({
      claims: [
        { user_id: 'uA', pushToken: B_LATER },
        { user_id: 'uC', pushToken: { ...B_LATER, token: '1e'.repeat(32) } },
        { user_id: 'uD', pushToken: null },
        { user_id: 'uE' },
      ],
    });
    assert.equal(await sendOwnerPush(env(), { userId: 'uA', pushToken: A_CLAIM }, msg, 'test'), true);
  });

  test('a legacy Expo token gets the same rule', async () => {
    world = installWorld({ claims: [{ user_id: 'uB', pushToken: { ...EXPO, updatedAt: '2026-09-02T00:00:00.000Z' } }] });
    errors = captureErrors();
    assert.equal(await sendOwnerPush(env(), { userId: 'uA', pushToken: EXPO }, msg, 'test'), false);
    assert.equal(world.seen.expo.length, 0);
    assert.equal(world.seen.claimChecks[0].u.searchParams.get('data->pushToken->>token'), 'eq.ExponentPushToken[abc]');
  });

  test('a failed lookup withholds the push and never throws', async () => {
    world = installWorld({ claimStatus: 503 });
    errors = captureErrors();
    assert.equal(await sendOwnerPush(env(), { userId: 'uA', pushToken: A_CLAIM }, msg, 'owner-alert'), false);
    assert.equal(world.seen.apns.length, 0);
    assert.match(errors.lines.join('\n'), /\[owner-alert\] push failed: token claim check 503/);
  });

  test('no owner id: withheld and logged; no token: silent, no lookup', async () => {
    world = installWorld();
    errors = captureErrors();
    assert.equal(await sendOwnerPush(env(), { pushToken: A_CLAIM }, msg, 'test'), false);
    assert.match(errors.lines.join('\n'), /push failed: no owner id/);
    assert.equal(await sendOwnerPush(env(), { userId: 'uA' }, msg, 'test'), false);
    assert.equal(await sendOwnerPush(env(), undefined, msg, 'test'), false);
    assert.equal(world.seen.claimChecks.length, 0, 'a missing token never queries');
    assert.equal(world.seen.apns.length, 0);
  });

  test('callers pass their owner id: notifyOwner, notifyOwnerUpdate and alertOwner withhold a superseded claim', async () => {
    world = installWorld({ claims: [{ user_id: 'uB', pushToken: B_LATER }] });
    errors = captureErrors();
    const request = { name: 'Pat Lee', details: 'Leaky faucet', kind: 'quote' };
    await notifyOwner(env(), { userId: 'uA', settingsData: { pushToken: A_CLAIM }, request });
    await notifyOwnerUpdate(env(), { userId: 'uA', settingsData: { pushToken: A_CLAIM }, request, event: 'cancel' });
    const alert = { subject: 'Paid', text: 'x', pushTitle: 'Paid', pushBody: 'b' };
    const result = await alertOwner(env(), { userId: 'uA', settings: { pushToken: A_CLAIM }, alert });
    assert.deepEqual(result, { emailed: true, pushed: false });
    assert.equal(world.seen.apns.length, 0);
    assert.equal(world.seen.emails.length, 3, 'the emails (to the owner\'s own address) still go');
    assert.deepEqual(world.seen.claimChecks.map((c) => c.u.searchParams.get('user_id')), ['neq.uA', 'neq.uA', 'neq.uA']);
  });
});
