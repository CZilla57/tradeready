# Coach: Own-Key Providers and On-Device Model — Design Spec

**Date:** 2026-10-16
**Status:** BUILT 2026-10-16 and committed on local `feat/coach-ai-providers` (native only; owner approved local commits, no push). Verified: `run-all-domain-tests.sh` native runners 0 failures, Worker `npm test` 710/710 (run with the main checkout's node_modules), Release compile succeeded. Device rows (§9.3) still open. Build record: §14.3.
**Origin:** three owner requests, all 2026-10-16:
1. "having the user's own keys first, then on-device, then the backend backup";
2. "any prompt too complex for the on device goes to the backend as well";
3. "include more options for the user's to pick from for their own key such as chatgpt, kimi, deepseek, etc."

**Scope:** the AI coach (Coach sheet, `CoachView`) and Settings › AI Assistant. Receipt OCR and pricebook suggestions keep their current routing (§3.6). Campaign drafting is out of scope (§13).
**Build target:** native SwiftUI app only. **No Worker, React Native, Vercel or migration changes.** The Worker route `/api/ai-chat` is reused as-is.

## 0. Preconditions verified against the repo (master, 2026-10-16)

### Routing and transport
- **Routing is one provider choice with no fallback.** `NativeCoachTransport.provider(anthropicKey:groqKey:)` (`native/TradeReadyNative/NativeCoachTransport.swift:145`) returns `.anthropic`, `.groq` or `.backend` by key presence. `sendMessage` (`:154`) switches once. A thrown error ends the turn as an error bubble.
- **Each turn is stateless.** `AppStore.sendCoachMessage` (`native/TradeReadyNative/AppStore.swift:14047`) rebuilds the system prompt from live data (`NativeCoachPrompt.buildSystemPrompt`) and passes the whole transcript. The transport keeps the last `maxHistory = 20` messages and asks for `maxTokens = 600` (`NativeCoachTransport.swift:129-130`).
- **Groq already uses the OpenAI-style Chat Completions shape.** `sendGroq` sends a `system` message plus history, Bearer auth, `max_tokens`, `temperature: 0.7`, and reads `choices[0].message.content` and `error.message`. Its RN-parity behavior is pinned by `native/CoachTransportTests/main.swift`.
- **Cancellation already exists.** "New chat" cancels `activeSendTask` (`native/TradeReadyNative/CoachView.swift:79`; the send path cancels at `:215`), and the ticket guard drops stale replies. A fallback must not survive a cancel.

### Provider identity, keys and storage
- **The provider identity is shared by three places that must agree:**
  - the Settings label: `NativeCoachProviderSummary` (`NativeCoachTransport.swift:60`), read through `AppStore.coachProviderSummary` (`AppStore.swift:14108`);
  - the analytics value: `ai_chat_sent.provider` (`AppStore.swift:14097`);
  - the key policy: `NativeAIProviderKeyPolicy.provider` (`native/TradeReadyNative/NativeAIProviderKeyPolicy.swift:257`).

  The `AIProviderKeyTests` precedence table (`native/AIProviderKeyTests/main.swift:396-411`) pins all three.
- **Own-key entry is a fixed two-card UI.** `NativeAIProviderKeyKind` has `groq` and `anthropic`, each with:
  - a Keychain account (`groqKey`, `anthropicKey`);
  - a required prefix (`gsk_`, `sk-ant-`);
  - RN hint/placeholder copy;
  - length bounds of 20–512 and characters limited to `[A-Za-z0-9_-]`.
- **Why the prefix is required:** the shared redaction screens recognize keys by prefix, through `NativeSensitiveData.secretValuePrefixes` (`native/TradeReadyNative/NativeErrorRedaction.swift:24-30`). That list already includes `sk-` (which covers OpenAI, DeepSeek, Moonshot and OpenRouter keys) and `AIza` (Google). It does **not** include `xai-`.
- **Key names are hard-coded in three wipe/strip lists:**
  - `LegacyMigrationCoordinator.clearAccountValues()` (`native/TradeReadyNative/LegacyMigrationCoordinator.swift:388-397`) removes `providerKey`, `anthropicKey`, `groqKey` and `geminiKey` (a legacy account) at account boundaries;
  - `CanonicalSnapshot.secureSettingsKeys` (`native/TradeReadyNative/Domain/CanonicalSnapshot.swift:194`) is `providerKey`, `anthropicKey`, `groqKey`;
  - the canonical settings codec carries `anthropicKey`/`groqKey` (`native/TradeReadyNative/Domain/CanonicalModels.swift:2368`, `:2401`).
- **Keys are owner-bound.** Owner-tagged Keychain items (`native/TradeReadyNative/NativeAIProviderKeyOwnerTag.swift`) are wiped at sign-out, account deletion, "Use another account" and the password-recovery exits (parity matrix row "AI Assistant", `docs/native-parity-matrix.md:136`).
- **The Anthropic key also powers receipt OCR and pricebook suggestions** through `NativeAITransport` (`native/TradeReadyNative/NativeAITransport.swift`). That uses image input and its own synchronous protocol. Today's Anthropic hint copy says it is "used for AI-generated invoice outreach messages".

### Analytics and Settings copy
- **The analytics value set is pinned in two places:**
  - `NativeAnalytics.swift:105`: `"provider": "anthropic|groq|backend"`;
  - the catalog: `docs/native-phase-11-platform-hardening-contract-decisions.md:1246`, `:1320`, `:1406`.

  The Worker does not validate the provider string.
- **`ai_chat_sent` fires before the send** (`CoachView.swift:198`), matching RN. It can only report the *planned* route.
- **Settings privacy copy states where data goes.** "It is sent to the provider above" (`native/TradeReadyNative/SettingsView.swift:709`).

### Platform and tests
- **Toolchain and OS.** Xcode 27.1 / iOS 27.1 SDK is installed. The deployment target is **iOS 17.0**. The project uses file-system-synchronized groups, so new Swift files need no `pbxproj` edit.
- **FoundationModels API, read from the installed SDK's `.swiftinterface`:**
  - `SystemLanguageModel` (iOS 26.0+) with `.availability`. The unavailable reasons are `.deviceNotEligible`, `.appleIntelligenceNotEnabled` and `.modelNotReady`.
  - `contextSize` (26.0+).
  - `tokenCount(for:)` (**26.4**+).
  - `LanguageModelSession(model:tools:instructions:)` and `(model:tools:transcript:)`.
  - `GenerationOptions(…, maximumResponseTokens:)`.
  - **The error types changed in iOS 27.** `LanguageModelSession.GenerationError` is deprecated in favor of `LanguageModelError` and `SystemLanguageModel.Error`.
  - iOS 27 also adds `PrivateCloudComputeLanguageModel`, which is not on-device (§13).
- **Host tests compile listed files with `swiftc`.** `native/run-coach-transport-tests.sh` compiles only `NativeCoachTransport.swift` and the test `main.swift`. The FoundationModels adapter must stay out of the host runners.
- **No current app users** (owner decision). Restructuring key storage and the Settings page does not need to keep existing-user state, beyond keeping RN-era migrated keys readable (§3.2).

## 1. Recommendation (summary)

The coach routes each turn down one chain:

1. **The user's own provider.** One provider the owner picks in Settings, whose key is saved. There are seven choices (§3.1 and §14.2), up from two.
2. **On-device** (`SystemLanguageModel.default`). Used only when all of these hold:
   - no own provider is active;
   - iOS 26+ and the model is available;
   - the conversation hasn't already used the backend;
   - the message passes the **complexity gate** (§4).
3. **TradeReady AI (backend).** Used when on-device is skipped, or when it fails for any reason other than cancellation.

Key rules:
- **An own-key provider's errors surface as today.** The coach never routes around a key the owner chose (§12 D1).
- **Once a conversation uses the backend, it stays there until "New chat".**
- **Own-key providers that speak the OpenAI Chat Completions shape share one generic sender.** That is everything except Anthropic. Groq's sender becomes that generic path, with its RN-pinned behavior unchanged.
- **A fixed precedence between saved keys is replaced by an explicit selection.** With seven providers, "first non-empty key wins" would be unpredictable.

## 2. Routing

### 2.1 Route function (pure)

In `NativeCoachTransport.swift`, so the existing host runner compiles it:

```
enum NativeCoachRoute: Equatable, Sendable {
    case ownKey(NativeAIProvider, apiKey: String)
    case onDevice                         // with backend as backup
    case backend(NativeCoachBackendReason)
}
enum NativeCoachBackendReason: String, Equatable, Sendable {
    case unavailable   // pre-iOS 26, ineligible device, Apple Intelligence off, model not ready
    case complex       // the gate said no (§4)
    case sticky        // this conversation already used the backend
}
```

`NativeCoachTransport.route(ownProvider:ownKey:onDeviceAvailable:gate:conversationUsedBackend:)`:

| Selected provider with a saved key | On-device available | Conversation used backend | Gate | Route |
|---|---|---|---|---|
| yes | any | any | any | `.ownKey(provider, key)` |
| no | no | any | any | `.backend(.unavailable)` |
| no | yes | yes | any | `.backend(.sticky)` |
| no | yes | no | complex | `.backend(.complex)` |
| no | yes | no | simple | `.onDevice` |

"Selected provider with a saved key" means: the selection (§3.2) is not None, **and** that provider's Keychain item reads as a non-empty key for the current owner. If the selected provider's key is missing or unreadable, the chain moves on to on-device. Settings shows that state as "Key not set" (§3.5).

`NativeCoachProvider` becomes `ownKey(NativeAIProvider) | onDevice | backend`. `NativeAIProviderKeyPolicy.provider` passes the selection and availability through.

### 2.2 Sticky backend

- `AppStore` holds `coachConversationUsedBackend: Bool`, set when a turn is sent to the backend.
- It resets in `bumpCoachConversationGeneration()` ("New chat") and at every account boundary that already bumps the generation.
- It is never persisted.
- Changing the own-key selection mid-conversation takes effect on the next turn, because the own-key route outranks stickiness.

### 2.3 Transport result

`sendMessage` returns `NativeCoachReply { text; answeredBy: NativeCoachAnsweredBy; fallback: NativeCoachFallbackReason? }`, where `answeredBy` is `ownKey(provider) | onDevice | backend`. `AppStore.sendCoachMessage` sets the sticky flag, and `CoachView` uses `answeredBy` for the reply caption (§6.1).

## 3. Own-key providers

### 3.1 Catalog

New `enum NativeAIProvider: String, CaseIterable` replaces `NativeAIProviderKeyKind`. Every provider-specific fact lives in this one table, as named constants.

| Provider (`rawValue`) | Display name | Wire shape | Endpoint | Key prefix accepted | Keychain account |
|---|---|---|---|---|---|
| `anthropic` | Anthropic (Claude) | Anthropic Messages | `https://api.anthropic.com/v1/messages` | `sk-ant-` | `anthropicKey` (existing) |
| `openai` | OpenAI (ChatGPT) | Chat Completions | `https://api.openai.com/v1/chat/completions` | `sk-`, but not `sk-ant-` or `sk-or-` | `openaiKey` |
| `xai` | xAI (Grok) | Chat Completions | `https://api.x.ai/v1/chat/completions` | `xai-` | `xaiKey` |
| `deepseek` | DeepSeek | Chat Completions | `https://api.deepseek.com/chat/completions` | `sk-` | `deepseekKey` |
| `kimi` | Moonshot (Kimi) | Chat Completions | `https://api.moonshot.ai/v1/chat/completions` | `sk-` | `kimiKey` |
| `groq` | Groq | Chat Completions | `https://api.groq.com/openai/v1/chat/completions` (existing) | `gsk_` | `groqKey` (existing) |
| `openrouter` | OpenRouter (many models) | Chat Completions | `https://openrouter.ai/api/v1/chat/completions` | `sk-or-` | `openrouterKey` |

Each provider also carries:
- **Model id.** One `static let` per provider, as `NativeCoachModel` does today. The builder sets each from that provider's current docs at build time, picking the provider's fast, general chat tier rather than a reasoning tier: replies are capped at 600 tokens, and reasoning tiers spend budget on hidden tokens. The existing `anthropic` and `groq` ids are unchanged. **The spec deliberately does not fix the new ids.** They go stale within months, and the build record must cite the docs page each was taken from.
- **Body quirks**, as data rather than branches:
  - the name of the token-limit field (`max_tokens` or `max_completion_tokens`);
  - whether `temperature` is sent.

  The builder checks both against the provider's docs for the chosen model.
- **Hint and link domain.** The console URL appears as plain text, matching today's hints.
  - OpenAI's hint must say **"A ChatGPT Plus subscription does not include API access. Create a key at platform.openai.com."**
  - Kimi's hint must name the Moonshot platform rather than the Kimi app.
- **Placeholder**, e.g. `sk-...`, `AIza...`, `xai-...`.

**Not offered:**
- **Mistral:** keys carry no prefix, so the redaction screens couldn't recognize one (§12 D7).
- **Any provider that needs a base URL the owner types in** (self-hosted, Azure).

### 3.2 Selection and storage

- **Selection.** One owner-bound value, `aiProvider` (a `NativeAIProvider.rawValue`, or empty for None). It is stored with the keys, as an owner-tagged Keychain item, so every existing boundary wipe clears it with them. It is not a secret, but keeping it with the keys means a new owner can never inherit a selection that points at a wiped key.
- **One key per provider.** Each is stored in its own account, so switching the selection doesn't destroy a saved key. Remove deletes only the shown provider's key.
- **Default selection on first read:**
  - `anthropic` if an Anthropic key is saved;
  - else `groq` if a Groq key is saved;
  - else None.

  This reproduces today's precedence for RN-era migrated keys.
- **Wipe and strip lists**, all in the same change, with a host test asserting the three lists and `NativeAIProvider.allCases` agree:
  - add every new account and `aiProvider` to `clearAccountValues()`;
  - add the new accounts to `CanonicalSnapshot.secureSettingsKeys`;
  - add them to the owner-tag store's account set.

  The canonical settings codec does **not** gain fields. New keys exist only in the Keychain, never in the synced settings blob.

### 3.3 Validation and redaction

- The existing shape rules (trim, 20–512 characters, `[A-Za-z0-9_-]` only) apply to every provider. The prefix rule is per provider (§3.1).
- **Add `xai-` to `NativeSensitiveData.secretValuePrefixes`.** It is the only new prefix the shared screens don't already recognize. Extend `run-ai-provider-key-tests.sh`'s "an entered key never reaches analytics, crash payloads, UserDefaults, the App Group suite, the widget snapshot or the business-data files" proof to one sample key per provider.
- **`sk-` is shared** by OpenAI, DeepSeek, Moonshot and OpenRouter. Validation can't tell them apart and doesn't try: the owner picks the provider explicitly. A wrong-provider key fails at the first request with that provider's own error message, which the error bubble shows.

### 3.4 Transport

- `sendClaude` is unchanged.
- `sendGroq` becomes `sendChatCompletions(provider:messages:systemPrompt:apiKey:)`, parameterized by the §3.1 row. Shared behavior with today's Groq path:
  - a `system` message first, when the prompt is non-empty;
  - the last 20 messages;
  - Bearer auth;
  - the JS-truthiness `error` check;
  - `choices[0].message.content`;
  - `error.message`, or the "AI error" fallback.
- **The existing Groq fixtures must pass unchanged**, byte for byte on the request body.
- `NativeCoachTransportError.missingAnthropicKey`/`missingGroqKey` become `missingKey(NativeAIProvider)`. The message is "No AI key set. Add your \(displayName) API key in Settings → AI Assistant."
- Keys appear only in the auth header, as today. The existing "a key never appears in a prompt, error or log" fixture is repeated for each provider.

### 3.5 Settings › AI Assistant

Advanced section, replacing the two fixed key cards:

1. **"Your provider" picker:** None plus the seven providers, in §3.1 order. Each option shows "Key saved" when that provider has a saved key.
2. **One key card for the selected provider**, using today's card behavior (`AIProviderKeySection`): hint, status, `SecureField`, Save, Remove, and the "Saved / Not set / Unavailable" states.
3. **Remove all keys:** clears every provider account and the selection. Most useful before handing over a device.

The PROVIDER section reads the route (§2.1):

| Situation | Service | Connection |
|---|---|---|
| Own provider with a saved key | the display name | "Your API key on this device" |
| Own provider selected, no key | the display name | "Key not set — using Apple Intelligence on this device" or "Key not set — using TradeReady AI" (the tier actually used) |
| On-device | "Apple Intelligence (on this device)" | "Pricing, tax and longer questions use TradeReady AI" |
| Backend | "TradeReady AI" | "Backend managed" |

### 3.6 Other AI features keep their routing

- Receipt OCR and pricebook suggestions still use **the saved Anthropic key if there is one, otherwise the backend**, whatever the coach selection. OCR needs image input, and porting both features to eight providers is its own spec (§13).
- The Anthropic card's hint is updated to say so: "Also used for receipt scanning and pricebook suggestions." The current hint still describes "invoice outreach messages".

## 4. Complexity gate

### 4.1 Shape

New pure module `native/TradeReadyNative/Domain/NativeCoachComplexity.swift` (Foundation only):

```
enum NativeCoachComplexityRule: String { case pricing, tax, math, length, multiPart, depth }
enum NativeCoachComplexity {
    static func classify(latest: String, priorMessageCount: Int) -> NativeCoachComplexityRule?   // nil = simple
}
```

- Matching is case-insensitive, on word boundaries, against the **latest user message only**. Earlier turns are covered by `depth` and by stickiness.
- Every word list is a `static let` table, so tuning is a one-line, separately reviewed edit.
- The gate never sees the system prompt or business data.
- **The gate applies only to the on-device step.** Own-key providers and the backend get every prompt.

### 4.2 Rules (first match wins; order is the table order)

| Rule | Fires when | Why on-device is weak here |
|---|---|---|
| `pricing` | Any of: `price`, `pricing`, `priced`, `charge`, `bid`, `markup`, `margin`, `itemize`, `itemized`, `how much`. **Or** `estimate`/`quote` together with a build verb in the same message: `write`, `create`, `draft`, `build`, `put together`, `make`, `prepare`, `revise`, `update`. | The system prompt asks for itemized estimates in USD from the owner's rates. That is multi-step arithmetic. |
| `tax` | `tax`, `taxes`, `irs`, `deduct*`, `write-off`/`write off`, `1099`, `w-2`, `llc`, `s-corp`, `depreciat*`, `legal`, `lawsuit`, `lien`, `contract`, `insurance`, `liability` | The system prompt's tax guardrail ("decline and refer the user to a tax professional") needs reliable instruction-following. |
| `math` | `calculate`, `compute`, `break-even`/`breakeven`, `forecast`, `projection`, `roi`, `what percent`, `how many hours`. **Or** 3+ separate numeric figures in the message (digits, with or without `$`/`%`). | Arithmetic and multi-figure reasoning. |
| `length` | The message is over 500 characters (the input cap is 2,000, `NativeCoachInputLimit.maxLength`). | Long inputs crowd the context and usually hold several asks. |
| `multiPart` | 3+ `?`, or 3+ lines starting with a bullet or `1.`/`1)`-style numbering. | Several questions in one turn. |
| `depth` | `priorMessageCount > 8` (more than four earlier exchanges). | Long threads need the full history, which won't fit on-device. |

### 4.3 Built-in prompts, pinned (host test fixtures)

A rule edit that changes any row must change this table in the same review.

| Source | Prompt (abridged) | Result |
|---|---|---|
| Quick: Follow up on overdue | "I have N overdue invoices totaling $X. Write a … follow-up message" | simple → on-device |
| Quick: Write an estimate | "Help me write a professional estimate …" | `pricing` |
| Quick: Increase job value | "… average completed job … profit margin?" | `pricing` |
| Quick: Price a job | "I need help pricing a job …" | `pricing` |
| Quick: How's my month? | "Give me a summary of how my business is performing …" | simple → on-device |
| Quick: Who owes me? | "Who are my unpaid customers …" | simple → on-device |
| Insight: labor overrun (`NativeTodayInsights.swift:197`) | "… logged Xh against a Yh labor estimate at $Z/hr (estimate total $W) …" | `math` (3+ figures) |
| Insight: low margin (`:265`) | "My estimate … labor $, materials $, overhead $ … margin …" | `pricing` |
| Insight: quote expiring (`:477`) | "My estimate for '…' expires … What's a good follow-up, and should I extend it?" | simple → on-device |
| Insight: maintenance due (`:592`) | "… N months since … Draft a short, friendly check-in text …" | simple → on-device |
| Insight: warranty expiring (`:639`) | "… warranty ends … Draft a short, friendly text …" | simple → on-device |
| Insight: referral thanks (`:781`) | "Help me write a short thank-you text to …" | simple → on-device |

The result is that drafting and summaries run on-device. Pricing, tax and math go to the backend.

### 4.4 "Doesn't fit" is also complex

The on-device adapter checks the context budget before generating (§5.2). If the turn doesn't fit, it throws `doesNotFit`. The transport sends the turn to the backend, analytics records `on_device_failed`/`context`, and the conversation goes sticky.

## 5. On-device generation

### 5.1 Seam

In `NativeCoachTransport.swift` (host-compiled):

```
protocol NativeOnDeviceCoachGenerating: Sendable {
    var isAvailable: Bool { get }                       // synchronous; Settings and routing read it
    func respond(systemPrompt: String, history: [NativeCoachMessage], maxTokens: Int) async throws -> String
}
```

`NativeCoachTransport` takes `onDevice: (any NativeOnDeviceCoachGenerating)?`, defaulting to `nil`. `nil` means unavailable, which keeps every existing host test and call site behaving as today.

In a new app-only file, `native/TradeReadyNative/NativeOnDeviceCoachModel.swift` (`#if canImport(FoundationModels)`, `@available(iOS 26.0, *)` inside), `NativeFoundationModelsCoach` does the following:

- **`isAvailable`:** `SystemLanguageModel.default.availability == .available`, and `supportsLocale()` is true for the current locale.
- **Session:** a new `LanguageModelSession` per turn.
  - Its instructions are the system prompt **byte-identical** to the cloud tiers, so the `CoachPromptTests` fixtures keep covering it.
  - Prior turns go in as a `Transcript`. If the transcript entry initializers aren't usable at the 26.0 floor, they are flattened into one labeled block ahead of the latest message.
- **Generation:** `respond(to: latest, options: GenerationOptions(temperature: 0.7, maximumResponseTokens: 600))`. Use whichever initializer compiles warning-free at both 26.0 and 27.
- **Wiring:** `AppStore` takes `onDeviceCoach: (any NativeOnDeviceCoachGenerating)? = nil`. `TradeReadyNativeApp.swift` passes `NativeFoundationModelsCoach.liveIfAvailable()`, which returns `nil` below iOS 26. The host runners compile `AppStore.swift` through `native/run-appstore-sources-common.sh` and must never compile the adapter.

### 5.2 Context budget

- **iOS 26.4+:** `tokenCount(instructions) + tokenCount(transcript) + tokenCount(latest) + 600 ≤ contextSize`.
- **iOS 26.0–26.3:** estimate tokens as `characters / 3`. That is deliberately pessimistic.
- **No trimming beyond the shared `maxHistory = 20`.** If the turn doesn't fit, throw `doesNotFit`.

### 5.3 Hang guard

The on-device call runs under a 45-second budget. If it runs out, generation is cancelled and the turn falls back (`on_device_failed`/`timeout`). The number is tunable and needs device evidence (§9.3).

### 5.4 Failure → backend

- **Cancellation never falls back.** If the task is cancelled (`Task.isCancelled` or `CancellationError`), the error is rethrown and no backend request is made.
- **Every other thrown error falls back**, as does an empty or whitespace-only reply. The backend gets the same messages and system prompt it gets today.
- **Errors are not enumerated**, because iOS 26 and 27 use different error types. For analytics only, the adapter maps the error to `NativeCoachFallbackReason`: `context | guardrail | timeout | empty | other`. Error text is never recorded.
- **Backend errors surface as today.** There is no on-device retry after a backend failure (§12 D4).

## 6. User-facing changes

### 6.1 Reply caption

- On-device replies get a small secondary caption: "Answered on this device".
- Own-key replies get "via \(displayName)", so an owner who switches providers can tell answers apart.
- Backend replies get no caption, as today (§12 D3).
- The caption is not part of the copied text.

### 6.2 Privacy copy (`SettingsView.swift:709`)

The privacy text depends on the route:

- **Own provider:** "Each coach message includes a summary of your business data … It is sent to \(displayName) under your own account with them, and their terms and data-handling policies apply." For DeepSeek and Moonshot (Kimi) it then adds the provider's `dataLocationNotice`, which is also appended to that provider's key-card hint so it is seen before a key is saved:
  - DeepSeek: "DeepSeek's privacy policy says it collects, processes and stores personal data in the People's Republic of China." (cdn.deepseek.com/policies/en-US/deepseek-privacy-policy.html)
  - Moonshot: "Moonshot's Kimi privacy policy says your data may be stored on servers outside your country." (platform.kimi.ai/docs/agreement/userprivacy, the international platform this app calls. Updated 2026-12-29: the policy's 2026-11-25 version no longer names Singapore.)
- **On-device:** "Simple requests are answered on your iPhone and your business summary stays on it. Pricing, tax, math and longer questions, and anything the on-device model can't answer, are sent to TradeReady AI with the same summary."
- **Backend:** unchanged.

The line "Secure provider credentials are never written to the local business-data file." stays.

## 7. Analytics

- **`ai_chat_sent.provider`** stays the *planned* route, fired before the send (RN parity). New value set: `anthropic|openai|xai|deepseek|kimi|groq|openrouter|on_device|backend`.
- **New event `ai_chat_backend_used`**, fired once per turn when no own provider is active and the backend is called. Properties:
  - `reason`: `unavailable|complex|sticky|on_device_failed`
  - `detail` (only for `complex` and `on_device_failed`): the gate rule (`pricing|tax|math|length|multiPart|depth`) or the fallback reason (`context|guardrail|timeout|empty|other`)

  These are enum strings only. Never prompt text, error text, amounts or key material.
- **New event `ai_provider_selected`**, with `provider` (the §3.1 `rawValue`, or `none`). It fires when the Settings picker changes.
- **Update in the same change:**
  - the catalog JSON in `NativeAnalytics.swift`;
  - `docs/native-phase-11-platform-hardening-contract-decisions.md` (`:1246`, `:1320`, `:1406`).

## 8. Code map

| File | Change |
|---|---|
| `N/NativeAIProvider.swift` | **New.** The `NativeAIProvider` catalog (§3.1): endpoints, prefixes, model ids, body quirks, copy. |
| `N/NativeAIProviderKeyPolicy.swift` | `NativeAIProviderKeyKind` replaced by `NativeAIProvider`; per-provider prefix rules, selection default (§3.2). |
| `N/NativeAIProviderKeyStore.swift`, `N/NativeAIProviderKeyOwnerTag.swift` | Accounts for the new providers and `aiProvider`; Remove all. |
| `N/LegacyMigrationCoordinator.swift`, `N/Domain/CanonicalSnapshot.swift` | Wipe and strip lists (§3.2). |
| `N/NativeErrorRedaction.swift` | Add `xai-` (§3.3). |
| `N/Domain/NativeCoachComplexity.swift` | **New.** The gate (§4). |
| `N/NativeOnDeviceCoachModel.swift` | **New.** FoundationModels adapter (§5). Not in host runners. |
| `N/NativeCoachTransport.swift` | `NativeCoachRoute`, `sendChatCompletions`, `NativeOnDeviceCoachGenerating`, `NativeCoachReply`, fallback rule, `missingKey(_:)`, provider summary. |
| `N/AppStore.swift` | Selection read, adapter wiring, sticky flag, `priorMessageCount`, the new events, `coachProviderSummary`. |
| `N/SettingsView.swift` | Picker, single key card, Remove all, PROVIDER and PRIVACY copy (§3.5, §6.2). |
| `N/CoachView.swift`, `N/Domain/NativeCoachTranscript.swift` | `answeredBy` on transcript messages (in memory only) and the caption (§6.1). |
| `N/NativeAnalytics.swift`, `N/NativeAnalyticsEvents.swift` | Provider values and the two new events (§7). |
| `N/TradeReadyNativeApp.swift` | Inject the live on-device adapter (§5.1). |
| `native/run-coach-complexity-tests.sh`, `native/CoachComplexityTests/main.swift` | **New.** Gate tests (§9.1), registered in `native/run-all-domain-tests.sh`. |
| `native/run-appstore-sources-common.sh`, `native/run-coach-transport-tests.sh` | Add `NativeAIProvider.swift` (and, for the common list, `Domain/NativeCoachComplexity.swift`). Never the adapter. |

## 9. Testing

### 9.1 Coach transport (`sh native/run-coach-transport-tests.sh`)

Use a fake `NativeOnDeviceCoachGenerating` and the existing `FakeLoader`.

- **Route table:** every row of §2.1, including "selected but no key → on-device".
- **Generic sender:**
  - the existing Groq fixtures pass unchanged, with a byte-identical body;
  - for each Chat Completions provider: the URL, Bearer header, model constant, body-quirk fields, and a success and an error parse;
  - the key appears only in the auth header.
- **Gate:**
  - one positive and one negative case per rule;
  - word-boundary cases (`taxi` must not match `tax`);
  - every row of §4.3, built from the real `NativeCoachQuickPrompts`/`NativeTodayInsights` output.
- **On-device success:** zero HTTP requests, and `answeredBy == .onDevice`.
- **Each failure kind** (throw, empty, `doesNotFit`, timeout): exactly one backend request, with today's backend body, and `fallback` set.
- **Cancellation:** cancel during on-device generation → no backend request.
- **Complex gate hit:** the fake is never called.
- **Sticky:** after a backend turn the next simple turn goes to the backend; after "New chat", on-device again.
- **Own provider active:** the fake is never called, even for simple prompts.

### 9.2 Provider keys and other host suites

`sh native/run-ai-provider-key-tests.sh`:
- prefix rules per provider, including OpenAI rejecting `sk-ant-` and `sk-or-`;
- the selection default from RN-era keys;
- switching the selection keeps the other keys;
- Remove all;
- every boundary wipe clears all accounts and `aiProvider`;
- the wipe/strip-list agreement test (§3.2);
- the key-never-leaks proof for one sample key per provider.

Also:
- analytics schema tests for the new values and events;
- `sh native/run-coach-prompt-tests.sh`, unchanged and green;
- `sh native/run-all-domain-tests.sh`;
- the Release `xcodebuild` from `CLAUDE.md`.

### 9.3 Device (deferred to the Phase 12 runsheet, like AI-1 to AI-5)

**Own keys:** one live request per new provider with a real key. The owner runs these, since it needs paid accounts. Also a wrong-provider `sk-` key, which must show that provider's error.

**On-device** (the Simulator on an Apple Silicon Mac with Apple Intelligence on covers all but the timing row):
- an eligible device with Apple Intelligence on: a simple prompt answers on-device, with the caption;
- Apple Intelligence off: backend;
- airplane mode with a simple prompt: on-device;
- airplane mode with a complex prompt: backend error;
- model not ready: backend;
- a long thread: backend, then sticky;
- "New chat" mid-generation: no backend call;
- hang-guard timing on the oldest eligible device.

**Quality check:** run the §4.3 prompts plus about 10 free-form owner questions, on-device vs backend, and record the results. That is the evidence for tuning the gate.

## 10. Rollout

1. **Provider catalog, selection, storage, wipe lists and redaction, plus the generic sender and Settings picker.** The coach routes own-key → backend, as today. This ships independently of on-device.
2. **The complexity gate and route function**, with tests. No behavior change until the adapter is wired.
3. **The on-device adapter and wiring** (live on iOS 26+), then the captions, privacy copy and analytics.
4. **The device rows and the quality check.** Tune the §4.2 tables and the §3.1 model ids.

## 11. Accepted residuals

- **The gate is keyword-based.** Some easy prompts will go to the backend and some hard ones will run on-device. The coach is advisory and never writes canonical state.
- **A weak but non-empty on-device answer does not fall back.**
- **`ai_chat_sent.provider` is the planned route.** A fallback shows up only in `ai_chat_backend_used`.
- **Signed out or offline with no own provider:** simple prompts work; complex prompts get today's backend errors.
- **Model ids for seven providers will go stale.** Each is one constant, and a retired model surfaces as that provider's error in the bubble.
- **Receipt OCR and pricebook use only the Anthropic key** (§3.6). An owner who picks another provider still sends receipts and pricebook requests to the backend.
- **Native-only difference from RN.** Record it in `docs/native-parity-matrix.md` rows "AI coach" (`:119`) and "AI Assistant" (`:136`).

## 12. Decisions (recommendations; owner may override)

- **D1. A failing own-key provider does not fall through** to on-device or the backend. Its error is shown. Falling through would hide a broken or out-of-credit key and quietly change who sees the owner's business data.
- **D2. Choosing a provider opts out of on-device.** There is no separate "always use cloud" toggle.
- **D3. Captions:** "Answered on this device" for on-device replies, "via \(provider)" for own-key replies, and none for the backend.
- **D4. No on-device retry after a backend failure.**
- **D5. Sticky backend per conversation** (§2.2).
- **D6. Gate thresholds:** 500 characters, 3 figures, 3 questions, more than 8 prior messages, 45-second hang guard. These are starting values.
- **D7. Provider list** (§3.1, §14.2): Anthropic, OpenAI, xAI, DeepSeek, Moonshot (Kimi), Groq, OpenRouter. Google Gemini is deferred (§14.2).
  - Mistral is excluded because its keys have no prefix the redaction screens can recognize.
  - OpenRouter is included as the catch-all for other models (Qwen, Llama and so on) with one fixed default model. A free-text model field is deferred.
- **D8. Explicit selection** instead of key-presence precedence (§3.2). With seven providers, "first saved key wins" is unpredictable.
- **D9. Factual data-handling copy for every provider** (§6.2). The copy names the provider and says its terms apply. **Updated 2026-10-16 (owner):** DeepSeek and Moonshot also carry a one-sentence data-location notice taken from their own privacy policies (§6.2): the People's Republic of China for DeepSeek, Singapore for Moonshot's international platform. (Since 2026-12-29 Moonshot's notice names no country; see §6.2.) An earlier version of this note said both process data in China, which was wrong for Moonshot. **Still owner-run:** confirm the App Store privacy label still describes "sent to a third-party AI provider the user chooses with their own key".

## 13. Out of scope

- **Pricebook suggestions on other providers or on-device.** A good later fit for on-device guided generation (`@Generable`), as its own spec.
- **Receipt OCR on other providers.** It needs image input per provider. On-device would need Vision text recognition first.
- **Campaign drafting.**
- **A free-text model id or a custom base URL** (OpenRouter models, self-hosted, Azure OpenAI).
- **`PrivateCloudComputeLanguageModel` (iOS 27):** a possible tier between on-device and the backend. It has its own quota and availability model, and it is not on-device.
- **Streaming replies.**

## 14. Build record

### 14.1 Provider facts (2026-10-16)

| Provider | Endpoint | Key prefix | Model id | Token-limit field | temperature | Auth | Sources |
|---|---|---|---|---|---|---|---|
| OpenAI | POST `https://api.openai.com/v1/chat/completions` | UNKNOWN (docs show only the placeholder `sk-...`) | `gpt-6-luna` (reasoning model; default effort `medium`; `none` turns reasoning off) | `max_completion_tokens` (`max_tokens` deprecated) | Omit unless reasoning effort is `none` | `Authorization: Bearer <key>` | https://developers.openai.com/api/reference/python/resources/chat/subresources/completions/methods/create ; https://developers.openai.com/api/docs/models/gpt-6-luna ; https://developers.openai.com/api/docs/guides/latest-model ; https://developers.openai.com/api/reference/overview |
| Google Gemini | POST `https://generativelanguage.googleapis.com/v1beta/openai/chat/completions` | UNKNOWN (docs state no key format) | `gemini-3.5-flash-lite` (thinking status UNKNOWN; compat-page example uses `gemini-3.8-flash`) | UNKNOWN | UNKNOWN | `Authorization: Bearer <key>` | https://ai.google.dev/gemini-api/docs/openai ; https://ai.google.dev/gemini-api/docs/models ; https://ai.google.dev/gemini-api/docs/api-key.md.txt |
| xAI (Grok) | POST `https://api.x.ai/v1/chat/completions` (documented as legacy; Responses API recommended) | UNKNOWN | `grok-4.20-0309-non-reasoning` (docs: Reasoning: No) | `max_completion_tokens` (`max_tokens` deprecated) | UNKNOWN for this model (generic docs say only "between 0 and 2") | `Authorization: Bearer <key>` | https://docs.x.ai/developers/model-capabilities/legacy/chat-completions ; https://docs.x.ai/developers/rest-api-reference/inference/chat-completions ; https://docs.x.ai/developers/models/grok-4.20-0309-non-reasoning |
| DeepSeek | POST `https://api.deepseek.com/chat/completions` | UNKNOWN (docs say only "apply for an API key") | `deepseek-flash` (thinking is the default mode; non-thinking also supported) | `max_tokens` (only field documented; `max_completion_tokens` not mentioned) | Accepted; "Has no effect in thinking mode." | `Authorization: Bearer <key>` | https://api-docs.deepseek.com/api/create-chat-completion ; https://api-docs.deepseek.com/quick_start/pricing ; https://api-docs.deepseek.com/ |
| Moonshot (Kimi) | POST `https://api.moonshot.ai/v1/chat/completions` | UNKNOWN (docs say only "create and copy an API Key") | `kimi-k3` (always thinking; docs' getting-started model). Docs call `kimi-k2.6` "A powerful general-purpose model." | `max_completion_tokens` (`max_tokens` deprecated) | Do not send (fixed at 1.0 for `kimi-k3`) | `Authorization: Bearer <key>` | https://platform.kimi.ai/docs/api/chat ; https://platform.kimi.ai/docs/guide/start-using-kimi-api ; https://platform.kimi.ai/docs/guide/kimi-k3-quickstart |
| OpenRouter | POST `https://openrouter.ai/api/v1/chat/completions` | `sk-or-v1-` followed by 64 lowercase hex characters | UNKNOWN (no fast default named; quickstart example uses `~openai/gpt-sol-latest`) | `max_tokens` (schema only; `max_completion_tokens` not mentioned) | Schema range [0, 2]; model-specific UNKNOWN | `Authorization: Bearer <key>` | https://openrouter.ai/docs/api/reference/overview ; https://openrouter.ai/docs/quickstart ; https://openrouter.ai/docs/projects/docs/guides/features/guardrails/secret-formats |

- **OpenAI**
  - Endpoint: "/chat/completions" (create reference, endpoint path); base URL from the models example: "https://api.openai.com/v1/models".
  - Auth: "Authorization: Bearer OPENAI_API_KEY_OR_ACCESS_TOKEN".
  - Token field: "This value is now deprecated in favor of `max_completion_tokens`, and is not compatible with o-series models."
  - Temperature: "When reasoning effort is not `none`, remove `temperature`, `top_p`, and `top_logprobs`;".
  - Model: "Our most efficient model for focused, high-volume tasks." (`gpt-6-luna`); "`reasoning.effort` supports `none`, `low`, `medium` (default), `high`, `xhigh`, and `max`."
  - Key prefix: UNKNOWN (no format statement; only the example "sk-...").
- **Google Gemini**
  - Endpoint: "https://generativelanguage.googleapis.com/v1beta/openai/chat/completions".
  - Auth: "Authorization: Bearer $GEMINI_API_KEY".
  - Model: "Our fastest, most cost-effective 3.5 model for high-throughput execution." (`gemini-3.5-flash-lite`).
  - Key prefix: UNKNOWN. The API-key page has no prefix statement (NONE). Forum posts report newer "AQ." keys; these are not official.
  - Token field and temperature: UNKNOWN. The compat page has no statement on them.
- **xAI (Grok)**
  - Endpoint: "POST /v1/chat/completions"; "Chat Completions is offered as a legacy endpoint."
  - Auth: "Authorization: Bearer $XAI_API_KEY".
  - Token field: "[DEPRECATED] The maximum number of tokens that can be generated in the chat completion."; "Deprecated in favor of `max_completion_tokens`."
  - Temperature: "What sampling temperature to use, between 0 and 2." (generic; no model-specific statement).
  - Model: "Grok 4.20 is a high-performance model with industry-leading speed and agentic tool calling capabilities." ("Reasoning: No").
  - Key prefix: UNKNOWN (no statement found).
- **DeepSeek**
  - Endpoint: "https://api.deepseek.com/chat/completions" (curl example).
  - Auth: "Authorization: Bearer ${DEEPSEEK_API_KEY}".
  - Model: "Use `deepseek-flash` as the model name."; "Supports both non-thinking and thinking (default) modes".
  - Token field: "The maximum number of tokens that can be generated in the chat completion." (`max_tokens` only).
  - Temperature: "Has no effect in thinking mode."
  - Key prefix: UNKNOWN ("apply for an API key"; no format).
- **Moonshot (Kimi)**
  - Endpoint: "https://api.moonshot.ai/v1/chat/completions".
  - Auth: "Authorization: Bearer $MOONSHOT_API_KEY".
  - Model: "If you are not sure which model to choose, start with `kimi-k3`."; "K3 always has thinking mode enabled."
  - Token field: "Deprecated, please refer to max_completion_tokens" (`max_tokens`); "The maximum number of tokens to generate for the chat completion."
  - Temperature: "`temperature=1.0`, `top_p=0.95`, `n=1`, `presence_penalty=0`, and `frequency_penalty=0` are fixed; omit them from requests."
  - Key prefix: UNKNOWN (no format statement).
- **OpenRouter**
  - Endpoint: "This will be the body of your `POST` request to the `/api/v1/chat/completions` endpoint."
  - Auth: "Authorization: 'Bearer <OPENROUTER_API_KEY>'".
  - Key prefix: "`sk-or-v1-` followed by 64 lowercase hexadecimal characters."
  - Token field: "max_tokens?: number; // Range: [1, context_length)" (schema; no `max_completion_tokens` mention).
  - Temperature: "temperature?: number; // Range: [0, 2]" (schema).
  - Model: "You can substitute any model slug here." (quickstart; no default fast model named).

### 14.2 Orchestrator decisions on provider facts (2026-10-16)

Checked against the providers' own docs before Wave 1. These override the §3.1 table where they differ.

| Provider | Model id | Token field (limit) | temperature | Extra body | Key prefix rule |
|---|---|---|---|---|---|
| `openai` | `gpt-6-luna` | `max_completion_tokens` (600) | not sent | `"reasoning_effort": "none"` (developers.openai.com/api/docs/models: Luna is the only listed model whose effort includes `none`) | `sk-`, not `sk-ant-`/`sk-or-` (format undocumented; widely used, recorded as an assumption) |
| `xai` | `grok-4.20-0309-non-reasoning` | `max_completion_tokens` (600) | not sent (unconfirmed for this model) | none | `xai-` (undocumented assumption) |
| `deepseek` | `deepseek-flash` | `max_tokens` (600) | not sent (no effect in thinking mode; omitted for simplicity) | `"thinking": {"type": "disabled"}` (api-docs.deepseek.com/guides/thinking_mode: "Thinking mode is enabled by default") | `sk-` (undocumented assumption) |
| `kimi` | `kimi-k2.6` | `max_completion_tokens` (600) | not sent | `"thinking": {"type": "disabled"}` (platform.kimi.ai models overview: `thinking` accepted as enabled/disabled on kimi-k2.6; `kimi-k3` always reasons and is not used) | `sk-` (undocumented assumption) |
| `openrouter` | `openrouter/auto` (openrouter.ai auto-router docs) | `max_tokens` (600) | `0.7` | none | `sk-or-` (documented: `sk-or-v1-` + 64 hex) |

- **`gemini` is dropped from §3.1 for this build (deferred).** Google AI Studio now issues only "AQ." keys, and Google staff replies in discuss.ai.google.dev threads say AI Studio "will now only generate Authentication Key (AQ) keys". Users report those keys return 401 on the REST endpoint. They also contain a `.`, which fails the `[A-Za-z0-9_-]` rule and is not in the redaction prefixes. The `geminiKey` account stays in the wipe list (it predates this work). Re-add Gemini once Google documents AQ keys on the OpenAI-compatible endpoint. The catalog is now **seven** providers, and analytics drops `gemini`.
- **Body quirks become data.** Each catalog entry carries: the token-field name, whether `temperature` is sent, and a fixed extra-body dictionary (the `reasoning_effort`/`thinking` keys above).
- **Responses are parsed from `choices[0].message.content` only.** `reasoning_content` is ignored, and an empty `content` is `emptyResponse`.
- **The undocumented key prefixes are tunable.** If a provider issues a new format, the Save button rejects the key with the prefix message. The fix is one constant plus, if needed, one redaction prefix.

### 14.3 What was built (2026-10-16)

Built on the local branch `feat/coach-ai-providers` (native only), following `docs/superpowers/plans/2026-10-16-coach-ai-providers-implementation-plan.md`. Each wave was built on its own branch and merged with `--no-ff`. The plan's ledger has the per-step record.

- **Catalog** `NativeAIProvider.swift`: seven providers with §14.2 facts. Body quirks are data, including `extraBody`.
- **Gate** `Domain/NativeCoachComplexity.swift`, runner `run-coach-complexity-tests.sh`. Terms also match inflected forms (`s`/`es`/`d`/`ed`/`ing`), so "prices" and "charged" match. Leading list markers are not counted as figures, so a numbered question list reads as `multiPart`, not `math`.
- **Transport:**
  - `route(...)` takes `gateSaysComplex: Bool`, so the transport has no dependency on the gate file.
  - `sendChatCompletions` serves every non-Anthropic provider. The Groq request body is unchanged from master.
  - On-device → backend fallback runs under a 45 s hang guard. Cancellation never falls back.
  - A `shouldContinue` check before the fallback stops a backend call after an account boundary (review F3).
  - `NativeCoachFallbackBackendError` carries the fallback reason when the backend then also fails.
- **Adapter** `NativeOnDeviceCoachModel.swift`:
  - prior turns go in through `Transcript`, not a flattened block;
  - runtime context overflow maps to `doesNotFit`;
  - error mapping covers both the iOS 26 and iOS 27 types;
  - `NativeOnDeviceCoachFactory.liveIfAvailable()` is called only from `TradeReadyNativeApp.swift`.
- **Key layer:**
  - per-provider Keychain accounts plus an owner-tagged `aiProvider` selection, where an explicit None is stored as an empty item;
  - the default selection comes from RN-era keys;
  - Remove all;
  - `xai-` added to the redaction prefixes;
  - every boundary path wipes all seven keys and the selection;
  - account deletion re-reads every account to confirm it is gone (review F6);
  - DeepSeek and Kimi reject `sk-ant-`/`sk-or-` keys, as OpenAI does (review F5).
- **AppStore:**
  - `sendCoachTurn(history:sourceIsInsightPrefill:) -> NativeCoachReply`;
  - sticky backend is set only when a backend request is actually attempted (review F2);
  - `ai_chat_sent` fires before the await. `ai_chat_backend_used` fires after the backend call and is skipped for `backendNotConfigured`/`signInRequired`;
  - `ai_provider_selected` fires only on a real change (review F4);
  - campaign drafting uses the selected own key, else the backend, and never on-device (recorded in the campaigns spec §6.2).
- **UI:**
  - Settings: a picker (None plus seven, each with a "Key saved" badge), one key card, Remove all with a confirmation, and route-aware PROVIDER and PRIVACY copy. When the selected provider has no key, the copy names the tier actually used (review F1).
  - Coach: a reply caption, "Answered on this device" or "via <provider>". It is not part of the copied text.
- **Test adjustments outside the spec's code map:**
  - the analytics catalog count is 56;
  - Phase 11 `nativeOnlyEvents` includes the two new events;
  - the accessibility audit's in-row destructive count is 27 (for Remove all);
  - the `AppStore` convenience init keeps `analytics:` first, because three source checks pin the entry point to `AppStore(analytics:`.

**Reviews:**
- Opus full-diff review: 0 high, 1 medium, 3 low findings and a stale Anthropic hint.
- Fable credential review: 0 high or medium, 2 low.
- All were fixed (F1–F7) and re-tested.

**Still open:**
- Every §9.3 device row (runsheet AI-6 to AI-20), including live requests with real keys, which you run.
- The quality check that tunes the gate.
- Whether the App Store privacy label needs a change for user-chosen providers (§12 D9), which is yours to decide.
- Gemini is deferred (§14.2).
- `ai_chat_sent.provider` still records the planned route.
