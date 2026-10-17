# Native remote push (G1): owner checklist

Phase 12 plan §3 12.00b.4 (`docs/native-phase-12-implementation-plan.md`). Built
2026-10-17 with **host evidence only**; nothing below has run on a device, and no
Apple or Cloudflare setting has changed. Until you finish §2, owners keep getting
booking and payment alerts by email only, exactly as in 2.0.

The guided version of §2 is `scripts/push-setup-wizard.sh` (run it from the repo
root: `bash scripts/push-setup-wizard.sh`). It opens each Apple page, collects the
key details, sets the Worker secrets and deploys, with a confirmation before each
change.

## 1. What is built

| Part | Where | Evidence |
|---|---|---|
| Registration: after notification permission is already granted and the owner is signed in, the app asks iOS for its APNs device token. It never prompts for push (RN `utils/pushToken.ts`) | `N/NativeEstimateFollowUpNotifications.swift` (`registerForRemotePush`), `N/NativeRemotePushRegistration.swift` | `native/run-remote-push-tests.sh` §5 |
| Token save: the token goes into the synced `settings.pushToken` as `{ token, platform: "ios", kind: "apns", environment, updatedAt }`, only when it changed, through the normal settings save (one upsert), and only for the exact signed-in owner. `environment` is `sandbox` for a development-signed build and `production` for TestFlight and the App Store | `N/NativeRemotePush.swift`, `AppStore.saveRemotePushTokenIfNeeded` in `N/AppStore.swift` | §1, §2, §6 |
| Tap routing, matching RN `App.tsx`: `booking_request` → the Jobs list; `booking_update` → the job when `jobId` names one of this owner's jobs, otherwise the Jobs list; `autopay` only opens the app (RN has no handler for it). A tap during launch waits for sign-in; a tap while signed out is dropped | `AppStore.openRemotePushRoute`, `N/NativeRemotePushRouting.swift`, `N/JobsView.swift` | §3, §6 |
| Analytics: `booking_request_opened` and `booking_update_opened` are emitted on a tap that navigates, and left the Q4 exclusion list | `native/Phase11QualificationTests/main.swift` | `native/run-phase11-qualification-tests.sh` |
| One phone, two accounts (§4 risk 3): an explicit sign-out removes this phone's token from the owner's server settings before it revokes the session (a read, then a PATCH guarded on the row's `updated_at`, so only `pushToken` changes and unsynced local changes are never uploaded). When the phone's owner changes, the next owner's save stamps the token again even if its settings already name it. The Worker sends an owner's push only when no other account claims the same token more recently | `NativeRemotePushClaimStore` and `NativeRemotePush.claimDigest` in `N/NativeRemotePush.swift`; `NativeRemotePushTokenRelease` in `N/NativeSupabasePush.swift`; `AppStore.releaseRemotePushTokenForSignOut`, `AppStore.signOut` and `AppStore.saveRemotePushTokenIfNeeded` in `N/AppStore.swift`; `isLatestClaim` in `backend-workers/lib/ownerPush.js` | `native/run-remote-push-tests.sh` §7; `backend-workers/tests/ownerPush.test.cjs` ("token claim") |
| Worker: one push helper for `notifyOwner`, `notifyOwnerUpdate` and `alertOwner`. A token with `kind: "apns"` goes to APNs directly (HTTP/2 provider API, ES256 JWT from the .p8 key, WebCrypto); any other token goes to Expo as before. A push failure is logged and never fails the request or blocks the email, which is sent first | `backend-workers/lib/ownerPush.js`, `backend-workers/lib/apns.js` | `backend-workers/tests/ownerPush.test.cjs` |

Not done here, on purpose: the `aps-environment` entitlement, the APNs key, the Worker
secrets and the deploy. Those are yours (§2).

## 2. Owner steps, in order

Your Apple Developer account is Individual. Push notifications work on it (unlike Tap to
Pay); nothing here needs an Organization account.

1. **Push capability on the App ID.** developer.apple.com → Certificates, Identifiers &
   Profiles → Identifiers → `com.gettradereadyapp.tradeready` → tick Push Notifications
   → Save. Do not create push certificates; the Worker uses a key.
2. **The `aps-environment` entitlement** (12.01 owns the entitlements file, so record a
   ruling). In Xcode: target TradeReadyNative → Signing & Capabilities → + Capability →
   Push Notifications. That writes `aps-environment` into
   `native/TradeReadyNative/TradeReadyNative.entitlements`. Not the widget target, and no
   Background Modes: these are alert pushes. Commit it.
3. **APNs key.** developer.apple.com → Keys → + → tick Apple Push Notifications service
   (APNs); if asked, Sandbox & Production and Team Scoped. Download the .p8 (once only)
   and note its Key ID. Your Team ID is under Membership details.
4. **Worker secrets**, from `backend-workers/`:

   ```bash
   npx wrangler secret put APNS_KEY_P8 --env "" < ~/.appstoreconnect/private_keys/AuthKey_<KEYID>.p8
   printf '%s' '<KEYID>' | npx wrangler secret put APNS_KEY_ID --env ""
   printf '%s' '<TEAMID>' | npx wrangler secret put APNS_TEAM_ID --env ""
   ```

   `APNS_TOPIC` is optional; it defaults to `com.gettradereadyapp.tradeready`.
5. **Deploy the Worker** after this work is merged: `npm run deploy` in `backend-workers/`.
   Until then the live Worker ignores the secrets and keeps sending email and Expo push.
6. **A push-capable build.** TestFlight (production tokens) or Xcode on your iPhone
   (sandbox tokens). Sign in, allow notifications (iOS Settings, or "Turn on" at the
   invoice-reminder prompt), then close and reopen the app once.
7. **First real push.** Watch `npx wrangler tail --env ""` in `backend-workers/`, lock the
   phone and submit a test request on your booking link. Then run the device rows (§3).
8. **OI-1 privacy check.** The app now sends its push token to TradeReady's own backend,
   where it is stored in the account's synced settings and used only to deliver the
   owner's own alerts through Apple. Check the App Store privacy answers and
   `native/TradeReadyNative/PrivacyInfo.xcprivacy` still describe that; no new third-party
   destination is added in the app (APNs is reached by the Worker, not the app).

### If the first push does not arrive

The tail shows a `[booking/notify] push failed: …` line:

| Line | Meaning | Fix |
|---|---|---|
| `APNs not configured` | A secret is missing or malformed | `npx wrangler secret list --env ""`; redo step 4 |
| `APNs 403: InvalidProviderToken` | The Key ID, Team ID and .p8 do not match | Redo steps 3 and 4 |
| `APNs 400: BadDeviceToken` | A sandbox token was sent to production or the reverse | Reopen the app on the build you are testing so it saves its token again |
| `APNs 400: DeviceTokenNotForTopic` | The build's bundle id is not `com.gettradereadyapp.tradeready` | Check the build, or set `APNS_TOPIC` |
| `APNs 410: Unregistered` | The app was deleted or push was turned off on that device | Reinstall, reopen |
| A protocol or connection error | The Worker could not reach APNs over HTTP/2 | Stop and report it (§4, risk 1) |
| `push skipped: another account claimed this device's token more recently` | Another account signed in on that phone after this one (§4 risk 3). Expected when you test an account switch | None; the account signed in on the phone gets its alerts |
| `push failed: token claim check <status>` | The Worker could not read the other accounts' tokens, so it withheld the push | Check Supabase; the next alert retries |

No line at all means no push token was saved: check notifications are allowed and the
app was reopened after step 2's build.

## 3. Device rows (12.03, pending)

Recorded in `docs/native-phase-12-evidence-index.md` §23 as P12-B4-1 to P12-B4-4:
delivery of each alert type, a tap from a warm app, a tap from a cold (killed) app, and
sign-out and an account switch on one phone (§4 risk 3). None has run.

## 4. Known limits and risks

1. **Workers and HTTP/2 to APNs are unproven.** APNs accepts HTTP/2 only. Cloudflare does
   not document which HTTP version a Worker's outbound `fetch` uses, so step 7 is the
   check. If it fails with a protocol error, the fallback is the plan's original option:
   exchange the APNs token for an Expo token on the device and let the Expo sender
   deliver it.
2. **One token per account (RN parity).** `settings.pushToken` holds one token, so the
   owner's most recent device to open the app gets the alerts.
3. **One phone, two accounts (fixed 2026-10-17, host evidence only).** Before the fix, if
   account A signed out and account B signed in on the same phone, A's settings still
   named the phone, so A's alert banners (with customer names) appeared on B's phone. RN
   behaves that way. Now three parts close it:
   - **Sign-out releases the token.** `signOut` (Settings › Sign out, and the paywall's
     sign-out) first removes this phone's token from A's server settings while the session
     still works. It reads A's row and PATCHes it guarded on the `updated_at` it read, so
     only `pushToken` changes and a sign-out that discards unsynced changes uploads none of
     them. It never blocks the sign-out: a failure is logged as
     `TradeReadyRemotePush stage=release-<code>`.
   - **The Worker sends to the newest claim.** Before each push the Worker looks for other
     accounts whose settings name the same token. If one has an `updatedAt` at least as
     new, the push is withheld (`push skipped: another account claimed …`). A token
     belongs to one device, so both stamps come from that device's clock. A failed lookup
     also withholds the push. Each alert now costs one extra Supabase read, filtered on
     `data->pushToken->>token` with no index, which is fine at today's scale.
   - **A new owner on the phone stamps again.** The app keeps a device-level record (a
     SHA-256 digest of owner, token and environment) of the owner it last stamped for, so
     when the phone changes hands the new owner's save writes a fresh `updatedAt` even if
     its settings already name this token from an earlier stint. The same owner reopening
     the app writes nothing, as before.

   The offline case: with no connection the sign-out cannot reach the server (Settings
   offers "Sign out on this device"), so A's settings keep the token. Once B signs in and
   B's save reaches the server, the Worker stops sending A's alerts to the phone. Left
   open: (a) after an offline sign-out with nobody signing in afterwards, A's own alerts
   still reach the signed-out phone until any account signs in on it or A's token is
   replaced; no other account sees them, and a tap is dropped by the routing gates;
   (b) if a sync pushes an older queued settings change while the sign-out is releasing
   the token, the token can come back, and the newest-claim rule is again the backstop;
   (c) the Expo rollback build does not release or re-stamp, so it is covered only by the
   Worker rule when B's own save changes the token. These Worker changes go live with the
   deploy in §2 step 5.
4. **A dead token is not cleaned up.** On `410 Unregistered` the Worker logs and skips;
   the token stays until the app saves a new one.
5. **Rollback.** The Expo rollback build saves its own Expo token over the native one
   (`utils/pushToken.ts` saves on change), and the Worker sends that to Expo, so alerts
   keep working in both directions.
