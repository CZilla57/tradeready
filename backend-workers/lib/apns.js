// Direct APNs sender for the native app's owner alerts (G1, Phase 12 plan §3
// 12.00b.4). The native SwiftUI app writes its raw APNs device token into
// settings.pushToken with kind "apns"; lib/ownerPush.js sends those here and
// keeps sending Expo tokens (the RN app's) to Expo.
//
// Apple's provider API (token-based auth): POST /3/device/<token> on
// api.push.apple.com (production) or api.sandbox.push.apple.com (tokens from a
// development-signed build), authorized by an ES256 JWT signed with the team's
// .p8 key. WebCrypto only, so the same code runs in Workers and in Node's test
// runner. APNs speaks HTTP/2 only; the Worker's fetch negotiates the protocol,
// and the owner checklist (docs/native-remote-push-owner-checklist.md) makes
// the first real send the check that it does.
//
// Configuration (owner steps; never in the repo):
//   APNS_KEY_P8   secret: the .p8 file's text (PEM), or its bare base64 DER.
//   APNS_KEY_ID   secret: the key's 10-character Key ID.
//   APNS_TEAM_ID  secret: the 10-character Apple Developer Team ID.
//   APNS_TOPIC    optional var: the bundle id; defaults to the app's.
// Missing configuration means no APNs push: the email alert still goes out.

const { Buffer } = require('node:buffer');

const APNS_ORIGINS = {
  production: 'https://api.push.apple.com',
  sandbox: 'https://api.sandbox.push.apple.com',
};
const DEFAULT_TOPIC = 'com.gettradereadyapp.tradeready';
// Apple rejects a provider token older than an hour and answers
// TooManyProviderTokenUpdates when one is replaced more often than every 20
// minutes, so a token is reused for 50 minutes.
const PROVIDER_TOKEN_TTL_MS = 50 * 60 * 1000;
// APNs refuses an alert payload over 4 KB.
const MAX_PAYLOAD_BYTES = 4096;
const APPLE_ID_RE = /^[A-Z0-9]{10}$/;
// Apple says not to assume 32 bytes; the native app refuses anything over 100.
const DEVICE_TOKEN_RE = /^(?:[0-9a-f]{2}){8,100}$/;

class ApnsError extends Error {
  constructor(message, { status = 0, reason = '' } = {}) {
    super(message);
    this.name = 'ApnsError';
    this.status = status;
    this.reason = reason;
  }
}

function subtle() {
  const s = globalThis.crypto && globalThis.crypto.subtle;
  if (!s) throw new ApnsError('WebCrypto unavailable');
  return s;
}

function isApnsDeviceToken(token) {
  return typeof token === 'string' && DEVICE_TOKEN_RE.test(token);
}

// → { keyP8, keyId, teamId, topic } or null when anything is missing or
// malformed (the caller logs and skips the push).
function readApnsConfig(env) {
  const keyP8 = env && typeof env.APNS_KEY_P8 === 'string' ? env.APNS_KEY_P8.trim() : '';
  const keyId = env && typeof env.APNS_KEY_ID === 'string' ? env.APNS_KEY_ID.trim() : '';
  const teamId = env && typeof env.APNS_TEAM_ID === 'string' ? env.APNS_TEAM_ID.trim() : '';
  const topic = env && typeof env.APNS_TOPIC === 'string' && env.APNS_TOPIC.trim() ? env.APNS_TOPIC.trim() : DEFAULT_TOPIC;
  if (!keyP8 || !APPLE_ID_RE.test(keyId) || !APPLE_ID_RE.test(teamId)) return null;
  return { keyP8, keyId, teamId, topic };
}

function p8ToDer(keyP8) {
  const body = keyP8
    .replace(/-----BEGIN [A-Z ]+-----/g, '')
    .replace(/-----END [A-Z ]+-----/g, '')
    .replace(/\s+/g, '');
  if (!body || !/^[A-Za-z0-9+/]+={0,2}$/.test(body)) throw new ApnsError('APNS_KEY_P8 is not a PKCS#8 key');
  return Buffer.from(body, 'base64');
}

function base64url(input) {
  const bytes = typeof input === 'string' ? Buffer.from(input, 'utf8') : Buffer.from(input);
  return bytes.toString('base64').replace(/\+/g, '-').replace(/\//g, '_').replace(/=+$/, '');
}

// ES256 JWT: header {alg, kid}, claims {iss, iat}. WebCrypto's ECDSA output
// is already the raw r||s (IEEE P1363) form JWS needs.
async function signProviderToken({ keyP8, keyId, teamId }, nowMs) {
  const s = subtle();
  let key;
  try {
    key = await s.importKey('pkcs8', p8ToDer(keyP8), { name: 'ECDSA', namedCurve: 'P-256' }, false, ['sign']);
  } catch (err) {
    if (err instanceof ApnsError) throw err;
    throw new ApnsError('APNS_KEY_P8 is not a P-256 PKCS#8 key');
  }
  const header = base64url(JSON.stringify({ alg: 'ES256', kid: keyId }));
  const claims = base64url(JSON.stringify({ iss: teamId, iat: Math.floor(nowMs / 1000) }));
  const signingInput = `${header}.${claims}`;
  const signature = new Uint8Array(
    await s.sign({ name: 'ECDSA', hash: 'SHA-256' }, key, Buffer.from(signingInput, 'utf8'))
  );
  if (signature.length !== 64) throw new ApnsError('unexpected ES256 signature length');
  return `${signingInput}.${base64url(signature)}`;
}

// One provider token per isolate, reused for PROVIDER_TOKEN_TTL_MS and
// replaced when the configured key changes.
let cachedToken = null;

async function providerToken(config, nowMs = Date.now()) {
  const cacheKey = `${config.teamId}|${config.keyId}|${config.keyP8}`;
  if (cachedToken && cachedToken.cacheKey === cacheKey && nowMs - cachedToken.issuedAt < PROVIDER_TOKEN_TTL_MS && nowMs >= cachedToken.issuedAt) {
    return cachedToken.jwt;
  }
  const jwt = await signProviderToken(config, nowMs);
  cachedToken = { cacheKey, jwt, issuedAt: nowMs };
  return jwt;
}

function resetProviderTokenCache() {
  cachedToken = null;
}

// The alert body. `data` keys (type, jobId, …) sit at the top level, where the
// native app reads them from the notification's userInfo; `aps` always wins.
function buildApnsPayload({ title, body, data = {} }) {
  const payload = {
    ...data,
    aps: { alert: { title: String(title || ''), body: String(body || '') }, sound: 'default' },
  };
  const json = JSON.stringify(payload);
  if (Buffer.byteLength(json, 'utf8') > MAX_PAYLOAD_BYTES) throw new ApnsError('APNs payload over 4 KB');
  return json;
}

function buildApnsRequest({ token, environment, topic, jwt, message }) {
  const origin = environment === 'sandbox' ? APNS_ORIGINS.sandbox : APNS_ORIGINS.production;
  return {
    url: `${origin}/3/device/${token}`,
    init: {
      method: 'POST',
      headers: {
        authorization: `bearer ${jwt}`,
        'apns-topic': topic,
        'apns-push-type': 'alert',
        'apns-priority': '10',
        'content-type': 'application/json',
      },
      body: buildApnsPayload(message),
    },
  };
}

// Sends one alert. Resolves on 200; throws an ApnsError naming the status and
// Apple's reason otherwise. The device token is never put in an error message.
async function sendApns(env, { token, environment }, message, { nowMs = Date.now() } = {}) {
  const config = readApnsConfig(env);
  if (!config) throw new ApnsError('APNs not configured (APNS_KEY_P8, APNS_KEY_ID, APNS_TEAM_ID)');
  if (!isApnsDeviceToken(token)) throw new ApnsError('not an APNs device token');
  const jwt = await providerToken(config, nowMs);
  const { url, init } = buildApnsRequest({ token, environment, topic: config.topic, jwt, message });
  const res = await fetch(url, init);
  if (res.ok) return;
  let reason = '';
  try {
    const parsed = JSON.parse(await res.text());
    reason = parsed && typeof parsed.reason === 'string' ? parsed.reason : '';
  } catch {
    reason = '';
  }
  // A rejected provider token is signed again on the next send.
  if (res.status === 403 && /ProviderToken/.test(reason)) resetProviderTokenCache();
  throw new ApnsError(`APNs ${res.status}${reason ? `: ${reason}` : ''}`, { status: res.status, reason });
}

module.exports = {
  APNS_ORIGINS,
  DEFAULT_TOPIC,
  PROVIDER_TOKEN_TTL_MS,
  ApnsError,
  isApnsDeviceToken,
  readApnsConfig,
  signProviderToken,
  providerToken,
  resetProviderTokenCache,
  buildApnsPayload,
  buildApnsRequest,
  sendApns,
};
