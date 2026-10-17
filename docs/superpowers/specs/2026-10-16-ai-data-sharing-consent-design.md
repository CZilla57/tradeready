# AI Data-Sharing Consent — Design Spec

**Date:** 2026-10-16
**Status:** BUILT 2026-10-16 and committed on local `feat/ai-consent` (native only; owner approved local commits, no push). Verified: `run-all-domain-tests.sh` exit 0 including Worker `npm test` 710/710, Release compile succeeded. Device rows AI-21 to AI-26 still open. Build record: §13.
**Origin:** owner request, 2026-10-16: "spec the consent prompt". It follows the question of whether the coach provider work needs anything before App Store review.
**Builds on:** `docs/superpowers/specs/2026-10-16-coach-on-device-model-design.md` (own-key providers, on-device tier, `NativeAIProvider` catalog, `dataLocationNotice`).
**Build target:** native SwiftUI app only. **No Worker, React Native, Vercel or migration changes.**

## 0. Why, and what was verified

### 0.1 The rule

App Review Guideline 5.1.2(i), read from developer.apple.com/app-store/review/guidelines on 2026-10-16:

> "You must clearly disclose where personal data will be shared with third parties, including with third-party AI, and obtain explicit permission before doing so."

Guideline 5.1.1(ii) adds:

> "Apps must also provide the customer with an easily accessible and understandable way to withdraw consent."

Today the app discloses where coach data goes, in the Settings › AI Assistant PRIVACY copy. It never asks for permission before sending.

### 0.2 Every place the native app sends user content to a cloud AI (master, 2026-10-16)

| Feature | Entry point | What leaves the device | Recipients |
|---|---|---|---|
| Coach | `CoachView.send()` → `AppStore.sendCoachTurn` (`native/TradeReadyNative/AppStore.swift:14133`) | The conversation plus a business summary: revenue, outstanding and overdue totals, active jobs, **top customers' names and balances**, tax estimate, lead sources, referrals | The selected own-key provider, or TradeReady AI. The on-device tier sends nothing. |
| Campaign drafting | `NativeCampaignBuilderView.swift:791` → `draftCampaignMessage` (`native/TradeReadyNative/NativeCampaignsStore.swift:475`) → `AppStore.sendCampaignDraftRequest` (`AppStore.swift:5494`) | The owner's campaign brief. No BUSINESS DATA block. | The selected own-key provider, or TradeReady AI |
| Receipt scan | `NativeExpenseEditor.swift:355` → `AppStore.scanReceipt` (`AppStore.swift:13496`) | The receipt photo | A saved Anthropic key, or TradeReady AI (`api/receipt-extract`, `native/TradeReadyNative/NativeAITransport.swift:61`) |
| Pricebook suggestion | `NativePricebookEntryView.swift:367` → `AppStore.pricebookSuggestion` (`AppStore.swift:13521`) | The item's name and details | A saved Anthropic key, or TradeReady AI (`api/pricebook-suggest`, `NativeAITransport.swift:77`) |

### 0.3 What sits behind "TradeReady AI"

Every TradeReady AI route calls Groq with TradeReady's server key:
- `backend-workers/src/routes/aiChat.js`
- `backend-workers/src/routes/receiptExtract.js:79`
- `backend-workers/src/routes/pricebookSuggest.js:74`

So TradeReady AI is itself a third-party AI share, and it needs consent too.

### 0.4 Existing pieces this reuses

- **Storage:** the owner-tagged Keychain store and the boundary wipe sets in `native/TradeReadyNative/NativeAIProviderKeyStore.swift`, which already hold the `aiProvider` selection. They are wiped by `clearAccountValues()` and `wipeAIProviderKeysForAccountBoundary()` (`AppStore.swift:13450`).
- **Privacy policy URL:** `https://gettradereadyapp.com/privacy.html` (`native/TradeReadyNative/SettingsView.swift:129`).

## 1. Recommendation (summary)

- **Ask once per recipient, before anything is sent.** A recipient is TradeReady AI, or one own-key provider. The question is asked in a sheet that states what is sent, who receives it, where that recipient says it stores data, and how to withdraw. One answer covers every AI feature for that recipient, so an owner who uses the coach, receipt scan and pricebook through TradeReady AI is asked once, not three times.
- **Nothing is sent until Allow.**
  - "Not now" cancels that one action and leaves the owner's input where it was.
  - The on-device tier never asks, because nothing leaves the phone.
  - An on-device failure that would fall back to TradeReady AI asks first instead of falling back silently.
- **Consent is owner-bound and per device.** It is stored with the AI keys, wiped at every account boundary, and never synced.
- **Withdrawal:** Settings › AI Assistant gets an "AI data sharing" section listing each recipient the owner has allowed, each with a Withdraw button.
- **Material changes ask again.** A version number lets a later change to what is sent or who receives it re-ask everyone.

## 2. Recipients and records

### 2.1 Recipient

```
enum NativeAIRecipient: Hashable, Sendable {
    case tradeReadyAI                 // the Worker routes (Groq behind them)
    case ownKey(NativeAIProvider)     // the owner's own key, straight from the device
    var storageID: String             // "tradeready_ai" | provider.rawValue
}
```

### 2.2 Which recipient a request goes to

Computed from the same inputs the request itself uses, so the prompt can never name one recipient while the data goes to another:

- **Coach:**
  - `NativeCoachRoute.ownKey(p)` → `.ownKey(p)`.
  - `.backend` → `.tradeReadyAI`.
  - `.onDevice` → none up front. Fallback is §4.2.
- **Campaign drafting:** the selected own key with a saved key → `.ownKey(p)`; otherwise `.tradeReadyAI`.
- **Receipt scan and pricebook:** a saved Anthropic key → `.ownKey(.anthropic)`; otherwise `.tradeReadyAI`. This mirrors `advisoryAnthropicKey`.

Each feature's recipient logic is one function next to its request code, with host tests asserting it agrees with the transport's actual destination (§8).

### 2.3 Consent record

New file `native/TradeReadyNative/NativeAIConsent.swift`, Foundation only:

```
struct NativeAIConsentRecord: Codable, Equatable, Sendable {
    var version: Int                                   // NativeAIConsent.currentVersion when granted
    var granted: [String: Date]                        // storageID → when Allow was tapped
}
enum NativeAIConsent {
    static let currentVersion = 1
    static func isGranted(_ r: NativeAIRecipient, in record: NativeAIConsentRecord?) -> Bool   // version must equal currentVersion
    static func granting(_ r: NativeAIRecipient, at: Date, to record: NativeAIConsentRecord?) -> NativeAIConsentRecord
    static func withdrawing(_ r: NativeAIRecipient, from record: NativeAIConsentRecord?) -> NativeAIConsentRecord?
}
```

- **Storage:** one owner-tagged Keychain item, account `aiConsent`, through the same store and owner-tag mechanism as `aiProvider`.
- **Wipes:**
  - `aiConsent` joins `clearAccountValueAccounts`, `accountBoundaryAIKeyAccounts` and the existing wipe-list agreement test, which is extended.
  - Sign-out, account deletion, "Use another account" and the password-recovery exits wipe it with the keys.
  - A record written by another owner reads as no consent.
- **Versioning:** a record whose `version` is not `currentVersion` reads as no consent for every recipient. Bump `currentVersion` only when what is sent or who receives it changes materially, and record why in this spec's §11.
- **Keys and consent are separate:**
  - **Removing a key** does not withdraw consent, and **withdrawing consent** does not remove a key. These are different questions.
  - **Remove all keys** also clears every `.ownKey` grant. Leftover grants for providers with no key would only confuse the Settings list.

## 3. The consent sheet

### 3.1 Presentation

- A `.sheet` with a medium detent, opened from the screen where the action started.
- It is not dismissible by swipe while a decision is pending (`interactiveDismissDisabled`). Dismissing counts as "Not now".
- Buttons:
  - **Allow** (primary)
  - **Not now**
  - an inline **Privacy Policy** link to the URL in §0.4

### 3.2 Copy

All copy lives in `NativeAIConsent` as static functions, so it can be pinned by tests. `{name}` is the recipient's display name: "TradeReady AI" or `provider.displayName`.

- **Title:** "Send to {name}?"
- **"What's sent"** (always the full list, because one Allow covers every feature):
  - Coach: your messages and a summary of your business: revenue, invoices, active jobs, and your top customers' names and balances.
  - Campaigns: the campaign brief you write.
  - Receipt scan: the receipt photo. Only listed when the recipient can receive receipts, which is TradeReady AI and Anthropic.
  - Pricebook: the item's name and details. Same rule as receipt scan.
- **"Who receives it":**
  - **TradeReady AI:** "TradeReady's AI service. It sends your request to Groq, an AI provider, to generate the answer. TradeReady's privacy policy applies."
  - **Own key:** "{name}, using the API key you saved, directly from this iPhone. {name}'s terms and privacy policy apply." Followed by `provider.dataLocationNotice` when there is one, e.g. "DeepSeek's privacy policy says it collects, processes and stores personal data in the People's Republic of China."
- **Footer:** "Nothing is sent until you tap Allow. You can withdraw this anytime in Settings › AI Assistant."
- **Accessibility:**
  - all text is Dynamic Type;
  - the Allow button's label is "Allow sending to {name}";
  - the sheet scrolls at the largest text sizes.

### 3.3 Context line

A one-line lead-in above "What's sent", naming the action that triggered it:
- coach: "To answer this question, the coach needs to send it to {name}."
- campaign: "To draft this campaign, …"
- receipt: "To read this receipt, …"
- pricebook: "To suggest a price, …"

## 4. Behaviour per feature

### 4.1 Coach

**Before a send.** `CoachView.send()` asks a new pure query, `AppStore.coachConsentNeeded(history:) -> NativeAIRecipient?`. It computes the route exactly as `sendCoachTurn` will (selection, key, availability, gate, sticky) and returns the recipient when that recipient lacks consent.

- **Consent needed:**
  - the sheet opens before anything changes;
  - no user message is appended, no `ai_chat_sent` fires, and the composer keeps the text;
  - **Allow** records consent, then runs `send()` unchanged;
  - **Not now** closes the sheet, leaves the text in the composer and shows nothing in the transcript.
- **Route `.onDevice`:** no sheet. Nothing leaves the phone.

**Fallback guard (§4.2).** `sendCoachTurn` passes `backendAllowed: NativeAIConsent.isGranted(.tradeReadyAI, …)` to the transport.

- If the on-device tier fails and backend use is not allowed, the transport throws `NativeCoachTransportError.consentRequired(.tradeReadyAI)` instead of calling the backend. AppStore marks the conversation sticky, since on-device already failed for it.
- `CoachView` catches that error:
  1. It removes the just-appended user message and puts its text back in the composer.
  2. It opens the sheet with the coach context line: "This question needs TradeReady AI."
  3. **Allow** records consent and re-sends. Stickiness routes the retry straight to the backend.
  4. **Not now** leaves the text in the composer.
- No error bubble is shown for `consentRequired`.

### 4.2 The transport guard

`NativeCoachTransport.sendMessage(route:…)` gains `backendAllowed: Bool = true`. It is checked at the top of `backendFallback`, next to the existing `shouldContinue`. The default `true` keeps every existing caller and test unchanged until AppStore passes the real value.

A plain `.backend` route never reaches the transport without consent, because the §4.1 pre-check opens the sheet first. As a second line of defence, `sendCoachTurn` re-checks and throws the same `consentRequired` if called without it.

### 4.3 Campaign drafting, receipt scan, pricebook

Each entry point calls a new `AppStore.aiConsentNeeded(for feature: NativeAIFeature) -> NativeAIRecipient?`, where `NativeAIFeature` is `.campaignDraft | .receiptScan | .pricebook`. It runs before starting its async work.

- **Consent needed:** present the sheet.
  - **Allow** records consent and runs the action.
  - **Not now** cancels the action with no network call. The owner can still enter the receipt, price or campaign text by hand.
- **Second line of defence:** `scanReceipt`, `pricebookSuggestion` and `sendCampaignDraftRequest` each return their existing "no result" value when consent is missing:
  - `scanReceipt` and `pricebookSuggestion` return `nil`;
  - `sendCampaignDraftRequest` throws `consentRequired`, and `draftCampaignMessage` maps it to its existing failure result.

  Their existing UIs already handle these "no result" values.

### 4.4 Settings › AI Assistant (`struct AISettings`, `SettingsView.swift:692`)

New section **"AI DATA SHARING"**:
- One row per granted recipient: name, "Allowed {date}", and a **Withdraw** button. Withdrawing asks for confirmation ("Withdraw permission for {name}? Nothing more is sent to {name} until you allow it again."), then removes the grant.
- With no grants, a single line: "You haven't allowed any AI service yet. You'll be asked before anything is sent."

Two other changes:
- The PRIVACY copy gains one sentence: "You're asked before anything is first sent to each AI service."
- **Remove all keys** also clears `.ownKey` grants (§2.3).

## 5. Analytics

Two native-only events, added to the catalog (`native/TradeReadyNative/NativeAnalytics.swift`). They carry enum strings only; no content, names or amounts.

- `ai_consent_decided`:
  - `recipient`: `tradeready_ai|anthropic|openai|xai|deepseek|kimi|groq|openrouter`
  - `decision`: `allowed|declined`
  - `surface`: `coach|coach_fallback|campaign|receipt|pricebook`
- `ai_consent_withdrawn`: `recipient`, with the same value set.

Update in the same change:
- the catalog count and `nativeOnlyEvents` (`native/Phase11QualificationTests/main.swift`);
- the catalog copy in `docs/native-phase-11-platform-hardening-contract-decisions.md`.

The plan must budget for the Phase 11 "reachable native emission" check, which last time needed the call sites wired before it went green.

## 6. Code map

| File | Change |
|---|---|
| `N/NativeAIConsent.swift` | **New.** Recipient, record, grant/withdraw/isGranted, version, all sheet copy (§2, §3.2–3.3). |
| `N/NativeAIConsentSheet.swift` | **New.** The SwiftUI sheet (§3.1). |
| `N/NativeAIProviderKeyStore.swift`, `N/LegacyMigrationCoordinator.swift` | `aiConsent` account: read/write and wipe sets (§2.3). |
| `N/AppStore.swift` | `coachConsentNeeded`, `aiConsentNeeded(for:)`, `grantAIConsent`, `withdrawAIConsent`, `aiConsentGrants`, the `backendAllowed` pass-through, the second-line guards (§4), Remove all clearing grants, the events. |
| `N/NativeCoachTransport.swift` | `backendAllowed:` and `NativeCoachTransportError.consentRequired(NativeAIRecipient)` (§4.2). |
| `N/CoachView.swift` | Pre-send check, sheet, `consentRequired` handling with the message restored to the composer (§4.1). |
| `N/NativeCampaignBuilderView.swift`, `N/NativeExpenseEditor.swift`, `N/NativePricebookEntryView.swift` | Pre-action check and sheet (§4.3). |
| `N/SettingsView.swift` | AI DATA SHARING section and the PRIVACY sentence (§4.4). |
| `N/NativeAnalytics.swift`, `N/NativeAnalyticsEvents.swift` | Two events (§5). |

`N/` is `native/TradeReadyNative/`. `NativeAIConsent.swift` must stay host-compilable: add it to `native/run-appstore-sources-common.sh` and to the AI key runner.

## 7. Interactions and edge cases

- **Selection changes after Allow.** Allowing DeepSeek does not allow OpenAI. Switching providers re-asks on first use of the new one.
- **Insight prefill.** The prefill never auto-sends, so the check happens at send like any other message.
- **"New chat", sign-out or account switch while the sheet is open.** The sheet closes with no grant recorded (it observes the conversation ticket and the owner binding), and the stashed composer text is discarded on an owner change.
- **A grant from another device.** Not shared; that device asks again. This is intentional (§12 C3).
- **Receipt scan or pricebook with no Anthropic key and no session.** These already fail without a network call. The consent check runs first, so a signed-out owner may Allow and still see the existing sign-in failure. That is acceptable.
- **Version bump.** Every recipient reads as not granted, so the next use asks again. The Settings list shows nothing until then.

## 8. Testing

### 8.1 Host

**`run-ai-provider-key-tests.sh`, or a new `run-ai-consent-tests.sh` registered in the aggregate:**
- grant, withdraw, version mismatch, owner binding, wipe at every boundary;
- Remove all clears `.ownKey` grants only;
- the wipe-list agreement test includes `aiConsent`;
- pinned sheet copy per recipient, including both data-location notices and the receipt/pricebook lines appearing only for TradeReady AI and Anthropic.

**`run-store-integration-tests.sh`:**
- Recipient agreement: for each feature × (own key, no key) × (Anthropic key, none), the computed recipient equals the host the fake loader actually received.
- Coach:
  - no consent → `coachConsentNeeded` returns the recipient, and a forced `sendCoachTurn` throws `consentRequired` with **zero** requests and no `ai_chat_sent`;
  - after a grant → one request.
- Coach fallback:
  - on-device fails without TradeReady AI consent → `consentRequired`, zero backend requests, sticky set;
  - after a grant, the retry goes straight to the backend.
- Receipt, pricebook and campaign without consent → nil or failure and zero requests.
- Withdraw → the next use asks again.

**`run-coach-transport-tests.sh`:** with `backendAllowed: false`, every on-device failure kind → `consentRequired` and zero backend requests.

**Analytics:** schema and Phase 11 qualification for the two events.

### 8.2 Device (Phase 12 runsheet; new rows after AI-20)

- First coach question with no key → the sheet shows; Not now → nothing sent, the text stays; Allow → answered.
- Select DeepSeek with a key → the sheet names DeepSeek and the China notice.
- Receipt scan → the sheet lists the receipt photo.
- Withdraw in Settings → the next use asks again.
- Largest Dynamic Type → the sheet scrolls and the buttons stay reachable.

## 9. Rollout

1. `NativeAIConsent` (record, copy, storage, wipes) with tests. No behaviour change yet.
2. The transport `backendAllowed` guard and `consentRequired`. The default `true` means no change yet.
3. AppStore queries and the second-line guards, plus the coach pre-check and sheet.
4. The campaign, receipt and pricebook entry points.
5. Settings section and analytics.
6. Device rows.

## 10. Accepted residuals

- **Consent is per device.** An owner with two phones is asked on each.
- **Receipt scan and pricebook are tied to the Anthropic key.** An owner who chose DeepSeek for the coach is still asked about Anthropic for receipts if they saved an Anthropic key. This follows the coach spec §3.6.
- **The on-device tier is never gated**, by design.
- **The React Native app**, still the live App Store build until cutover, keeps today's behaviour. This is native-only, like the provider work.

## 11. Version log

- **v1 (2026-10-16):** initial. Recipients are TradeReady AI (Groq behind it) and the seven own-key providers. The data is the coach business summary, the campaign brief, the receipt photo and pricebook items.

## 12. Decisions (recommendations; owner may override)

- **C1. Ask per recipient, not per feature.** Fewer prompts, and the sheet lists every category so the one answer is informed.
- **C2. Ask TradeReady AI too, not just own-key providers.** Groq sits behind it, so it is third-party AI sharing under 5.1.2(i).
- **C3. Owner-bound, per-device storage in the Keychain, not synced.** This needs no schema or Worker change. Consent is given where the data leaves.
- **C4. "Not now" cancels only that action.** The app keeps working: on-device answers, and manual receipt, price and campaign entry.
- **C5. Withdraw lives in Settings › AI Assistant**, satisfying 5.1.1(ii).
- **C6. Re-ask only on a version bump**, not on a schedule.

**Owner check (not a code decision):** TradeReady's privacy policy at the §0.4 URL should name Groq as an AI subprocessor, and the App Store privacy label should cover user content and business data sent to AI services. Both are edited outside the app.

## 13. Build record (2026-10-16)

Built on the local branch `feat/ai-consent` (native only), following `docs/superpowers/plans/2026-10-16-ai-consent-implementation-plan.md`. The plan's ledger has the per-step record.

### 13.1 What was built

- **Core** `NativeAIConsent.swift`:
  - `NativeAIRecipient`;
  - `NativeAIFeature` with the cases `coach`, `coach_fallback`, `campaign`, `receipt`, `pricebook`. The code uses these names, not the spec's `campaignDraft`/`receiptScan`;
  - the versioned record and all copy.
- **Context lines:** the campaign, receipt and pricebook lines read "To …, TradeReady needs to send it to {name}." The spec had "…" there.
- **Storage:** an owner-tagged `aiConsent` Keychain item, in every boundary wipe set. `readAIConsentState` tells an absent record apart from an unreadable one. Withdraw and Remove all clear an unreadable record, so they fail closed.
- **Sheet** `NativeAIConsentSheet.swift`: detents are medium and large, so it fits the largest text sizes. Dismissing only works through the buttons.
- **Transport:**
  - `backendAllowed` is an async closure evaluated when the fallback happens, not a snapshot.
  - `consentRequired(NativeAIRecipient)` is never wrapped as a backend failure.
- **AppStore:**
  - one planned-turn computation feeds both `coachConsentNeeded` and `sendCoachTurn`;
  - second-line guards on every send path;
  - with no owner binding nothing is asked and nothing is sent; today's sign-in failures surface instead;
  - Remove all keeps the TradeReady AI grant;
  - "Not now" on the coach fallback prompt clears the sticky backend flag (C4).
- **UI:**
  - **Coach:** a pre-send check, and a fallback prompt that puts the message back in the composer. The sheet clears on New chat or an owner change, and ⌘N is disabled while it is up.
  - **Campaign, receipt, pricebook:** pre-action checks. The receipt check runs after the camera sheet has dismissed.
  - **Settings:** an AI DATA SHARING section with Withdraw. The PRIVACY sentence is its own line.
- **Analytics:** `ai_consent_decided` and `ai_consent_withdrawn`. Catalog count 58; 56 of 58 events wired.

### 13.2 Reviews

**Automated security review** (after Wave 3): 2 medium findings, both fixed.
- A fail-open withdrawal on an unreadable record.
- A stale `backendAllowed` snapshot.

**Opus full review:** no high-severity leak.
- **Fixed:**
  - medium: the fallback re-check failing open if the owner binding vanishes mid-turn;
  - low: the receipt sheet presenting while the camera sheet dismisses;
  - the sticky-after-"Not now" contradiction with C4.
- **Accepted residuals:**
  - In transient auth states, `grantAIConsent` can refuse a save (`canChangeAIProviderKeys` is false), so Allow does nothing and the app asks again. This fails closed.
  - `ai_chat_sent` fires twice when the owner allows after a fallback prompt. This only affects analytics.
  - Only the coach sheet observes owner changes. A grant from the other sheets still binds to the current verified owner.

### 13.3 Still open

- Device rows AI-21 to AI-26.
- TradeReady's privacy policy should name Groq, and the App Store privacy label needs a check. Both are for you to do.
- A test-only seam, `testMarkAIKeyWipePending()`, exists on AppStore. It is never called by app code, like `coachOwnKeyOverride`.
