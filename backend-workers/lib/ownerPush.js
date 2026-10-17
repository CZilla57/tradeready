// One push sender for every owner alert: notifyOwner and notifyOwnerUpdate
// (lib/booking/notifyOwner.js) and alertOwner (lib/ownerAlert.js).
//
// settings.pushToken comes in two shapes:
//   - the native app's (G1, Phase 12 plan §3 12.00b.4):
//       { token: "<hex>", kind: "apns", environment: "production"|"sandbox", platform: "ios", updatedAt }
//     sent to APNs directly (lib/apns.js);
//   - the RN app's (utils/pushToken.ts): { token: "ExponentPushToken[…]", platform, updatedAt }
//     sent to Expo's push API, exactly as before.
//
// Fire-and-forget by contract: sendOwnerPush never throws. Every failure is
// logged under the caller's label and reported as `false`; a lost push must
// never fail a request or block the email, which callers send first.
//
// One phone, one token, many accounts (checklist §4 risk 3): signing out can
// leave this phone's token in the old account's settings (an offline sign-out
// cannot clear it), so after account B signs in on the phone, A's and B's
// settings can both name it. A token is a device's, so the claim with the
// newest updatedAt is the account signed in there now: both stamps come from
// that one device's clock, and the native app re-stamps whenever the device's
// owner changes (AppStore.saveRemotePushTokenIfNeeded). An owner's push is
// sent only when no other account claims the same token at least as recently.
// A failed check withholds the push: a lost banner beats a customer's name on
// another account's phone.

const { isApnsDeviceToken, sendApns } = require('./apns.js');

const EXPO_PUSH_URL = 'https://exp.host/--/api/v2/push/send';

// → { kind: 'apns', token, environment } | { kind: 'expo', token } | null
function pushTarget(pushToken) {
  const token = pushToken && typeof pushToken.token === 'string' ? pushToken.token.trim() : '';
  if (!token) return null;
  if (pushToken.kind === 'apns') {
    if (!isApnsDeviceToken(token)) return null;
    return { kind: 'apns', token, environment: pushToken.environment === 'sandbox' ? 'sandbox' : 'production' };
  }
  // Anything else is a legacy token for Expo (the pre-G1 behavior, unchanged).
  return { kind: 'expo', token };
}

async function sendExpo(token, { title, body, data }) {
  const r = await fetch(EXPO_PUSH_URL, {
    method: 'POST',
    headers: { 'Content-Type': 'application/json' },
    body: JSON.stringify({ to: token, title, body, data }),
  });
  if (!r.ok) throw new Error(`Expo push ${r.status}: ${await r.text()}`);
}

// A claim's time; a missing or unreadable updatedAt is the oldest possible.
function claimTime(pushToken) {
  const t = Date.parse(pushToken && pushToken.updatedAt);
  return Number.isFinite(t) ? t : -Infinity;
}

// → true when no other owner's settings name `target.token` with a claim at
// least as new as this owner's. Throws when the lookup fails.
async function isLatestClaim(env, userId, pushToken, target) {
  const r = await fetch(
    `${env.SUPABASE_URL}/rest/v1/settings?user_id=neq.${encodeURIComponent(userId)}` +
      `&data->pushToken->>token=eq.${encodeURIComponent(target.token)}&select=user_id,pushToken:data->pushToken`,
    { headers: { Authorization: `Bearer ${env.SUPABASE_SERVICE_ROLE_KEY}`, apikey: env.SUPABASE_SERVICE_ROLE_KEY } }
  );
  if (!r.ok) throw new Error(`token claim check ${r.status}`);
  const rows = await r.json();
  if (!Array.isArray(rows)) throw new Error('token claim check: unexpected body');
  const mine = claimTime(pushToken);
  return !rows.some((row) => {
    const other = row && row.pushToken;
    if (!other || row.user_id === userId) return false;
    const otherToken = typeof other.token === 'string' ? other.token.trim() : '';
    return otherToken === target.token && claimTime(other) >= mine;
  });
}

// owner: { userId, pushToken } (pushToken is settings.pushToken).
// message: { title, body, data }. → true when the push service accepted it.
async function sendOwnerPush(env, owner, message, label = 'owner-push') {
  const pushToken = owner && owner.pushToken;
  try {
    const target = pushTarget(pushToken);
    if (!target) {
      if (pushToken && pushToken.kind === 'apns') console.error(`[${label}] push skipped: malformed APNs token`);
      return false;
    }
    if (!owner.userId) throw new Error('no owner id for the token claim check');
    if (!(await isLatestClaim(env, owner.userId, pushToken, target))) {
      console.error(`[${label}] push skipped: another account claimed this device's token more recently`);
      return false;
    }
    if (target.kind === 'apns') await sendApns(env, target, message);
    else await sendExpo(target.token, message);
    return true;
  } catch (err) {
    console.error(`[${label}] push failed:`, err && err.message ? err.message : String(err));
    return false;
  }
}

module.exports = { EXPO_PUSH_URL, claimTime, isLatestClaim, pushTarget, sendOwnerPush };
