# AI data-sharing consent — implementation plan

Written 2026-10-16. Builds `docs/superpowers/specs/2026-10-16-ai-data-sharing-consent-design.md` (the "spec"; section numbers below are its sections).

**Status:** DONE 2026-10-16. All waves complete; see the ledger.

**Goal:** every spec section built, with green host tests and a green Release compile, spending most tokens on cheaper agents. Device rows stay deferred (spec §8.2).

## Rules for the run

- **Native only** (`native/` and docs). No React Native, Worker, `backend/` or `web/` changes. No new dependencies.
- **Branch and worktrees:** `feat/ai-consent`, cut from master `f28a5c4f`, in `.claude/worktrees/ai-consent`. Each parallel agent gets its own worktree on a `feat/ai-consent-<task>` sub-branch, which the orchestrator merges with `--no-ff`. Local commits only.
- **Leave the main checkout alone.** It has another agent's uncommitted edits to three docs.
- **Ownership:** each agent edits only the files its task names. Everything else is read-only for it. If the spec and the code disagree, the agent reports the mismatch rather than guessing.
- **Escalation:** a bug that survives two fix attempts moves up one tier (Haiku → Sonnet → Opus).
- **Lessons from the coach run, applied here:**
  - **Run the full aggregate early.** Several source checks pin exact text, e.g. `AppStore(analytics:` in the retention, re-import and rollback tests, and the analytics catalog counts. The aggregate stops at the first failure, so run it on the merged branch after Wave 3, not only at the end.
  - **Phase 11 reachability.** New analytics events must have an emitting call site before `run-phase11-qualification-tests.sh` goes green, and must be listed in its `nativeOnlyEvents`.
  - **Worker tests in a fresh worktree:** `npm test` in `backend-workers` needs `node_modules`. Symlink the main checkout's for the run, then remove the link.
  - **Runners share `$TMPDIR` output paths.** Don't run the same runner in two places at once.

## Model routing

This follows `docs/roadmap-execution-prompt.md`.

| Tier | Used for | Steps |
|---|---|---|
| Haiku | Analytics catalog and doc rows, runner sweeps | 2C, 5.2 |
| Sonnet | Consent core, transport guard, the sheet view, CoachView, the three entry points, Settings section, review fixes | 1, 2A, 2B, 4A, 4B, 4C, 6.2 |
| Opus | `AppStore` integration (cross-cutting state), independent review | 3, 6.1 |
| Orchestrator | Worktrees, merges, gates, ledger, commits, the full aggregate | — |

There is no Fable review. This change handles no credentials or money: it gates sending and stores a timestamp map. The Opus review covers the "nothing is sent before Allow" invariants.

## Dependency graph

```
1 core (S) ──► 2A transport guard (S) ─┐
           ├─► 2B consent sheet (S)    ─┼─► merge ─► 3 AppStore (O) ─► aggregate ─┬─► 4A CoachView (S)       ─┐
           └─► 2C analytics + docs (H) ─┘                                         ├─► 4B entry points (S)    ─┼─► 5 verify ─► 6 review/fix ─► 7 close
                                                                                  └─► 4C Settings section (S) ─┘
```

## Waves

### Wave 1 — Consent core (Sonnet)

- **Spec:** §2 (all), §3.2, §3.3, §11.
- **Owns:**
  - new `native/TradeReadyNative/NativeAIConsent.swift`: `NativeAIRecipient`, `NativeAIConsentRecord`, `NativeAIConsent` (version, grant, withdraw, `isGranted`, all sheet copy as static functions);
  - `NativeAIProviderKeyStore.swift`: read/write of the `aiConsent` item, owner-tagged; `aiConsent` in the boundary wipe set;
  - `LegacyMigrationCoordinator.swift`: `aiConsent` in `clearAccountValueAccounts` only;
  - `native/AIProviderKeyTests/main.swift`;
  - `native/run-appstore-sources-common.sh` and any runner that compiles the key store without the common list (add `NativeAIConsent.swift`).
- **Tests** (spec §8.1, first group):
  - grant, withdraw, version mismatch, owner binding, every boundary wipe;
  - the extended wipe-list agreement;
  - pinned copy per recipient, including both data-location notices, and the receipt/pricebook lines only for TradeReady AI and Anthropic.
- **Verify:** `run-ai-provider-key-tests.sh`, `run-migration-coordinator-tests.sh`, `run-account-deletion-tests.sh`, `run-store-integration-tests.sh`.

### Wave 2 — parallel, separate worktrees

#### 2A Transport guard (Sonnet)

- **Spec:** §4.2.
- **Owns:** `NativeCoachTransport.swift` and `native/CoachTransportTests/main.swift`.
- **Builds:**
  - `backendAllowed: Bool = true` on `sendMessage(route:…)`, checked at the top of `backendFallback` beside `shouldContinue`;
  - `NativeCoachTransportError.consentRequired(NativeAIRecipient)`, with a message that is never shown, because CoachView handles it.
- **Tests:** with `backendAllowed: false`, every on-device failure kind → `consentRequired(.tradeReadyAI)` and zero backend requests. Defaults unchanged.
- **Runner:** add `NativeAIConsent.swift` to `run-coach-transport-tests.sh` (this runner is 2A's).
- **Verify:** `run-coach-transport-tests.sh`, `run-phase10-qualification-tests.sh`.

#### 2B Consent sheet (Sonnet)

- **Spec:** §3.1–3.3.
- **Owns:** new `native/TradeReadyNative/NativeAIConsentSheet.swift` only.
- **Builds:** `NativeAIConsentSheet(recipient:context:onAllow:onNotNow:)`:
  - medium detent;
  - `interactiveDismissDisabled`, so dismissal goes through Not now;
  - copy from `NativeAIConsent`;
  - Privacy Policy link `https://gettradereadyapp.com/privacy.html`;
  - Dynamic Type, scrolling, and the accessibility labels from §3.2.
- **Verify:** `run-accessibility-audit-tests.sh`, `run-layout-metrics-tests.sh`, and the full-module iOS typecheck. If the audits enumerate views, register the sheet the way other sheets are.

#### 2C Analytics and docs (Haiku; escalate to Sonnet on a second failure)

- **Spec:** §5, §8.2.
- **Owns:**
  - the catalog JSON in `NativeAnalytics.swift`;
  - `NativeAnalyticsEvents.swift` (`aiConsentDecided(recipient:decision:surface:)`, `aiConsentWithdrawn(recipient:)`);
  - `native/AnalyticsEventTests/main.swift`;
  - the catalog count in `native/AnalyticsTransportTests/main.swift` and `native/Phase11QualificationTests/main.swift` (56 → 58), and both events in `nativeOnlyEvents`;
  - `docs/native-phase-11-platform-hardening-contract-decisions.md` (events table, catalog JSON copy, emission table);
  - new device rows after AI-20 in `docs/native-phase-11-device-runsheet.md`;
  - one sentence on the "AI Assistant" row of `docs/native-parity-matrix.md`.
- **Expected:** phase11-qualification fails once on reachability until Wave 3.
- **Verify:** `run-analytics-event-tests.sh`, `run-analytics-transport-tests.sh`, `run-doc-reference-check.sh`.

**Merge (orchestrator):**
- 2A–2C into `feat/ai-consent`;
- `node scripts/parity-manifest.mjs --write`;
- the touched runners;
- one Release compile.

### Wave 3 — AppStore integration (Opus)

- **Spec:** §2.2, §4.1 (store side), §4.2, §4.3 (store side), §4.4 (store side), §5 (emission), §7.
- **Owns:**
  - `AppStore.swift`;
  - `NativeCampaignsStore.swift` (the `draftCampaignMessage` mapping of `consentRequired`);
  - `native/StoreIntegrationTests/main.swift`;
  - compile-only call-site fixes elsewhere.
- **Builds:**
  - recipient functions per feature (§2.2);
  - `coachConsentNeeded(history:)`, `aiConsentNeeded(for:)`, `grantAIConsent(_:surface:)`, `withdrawAIConsent(_:)`, `aiConsentGrants`;
  - `backendAllowed` passed into `sendCoachTurn`'s transport call;
  - on `consentRequired` from fallback, set sticky;
  - the second-line guards in `sendCoachTurn` (throw), `scanReceipt`/`pricebookSuggestion` (nil) and `sendCampaignDraftRequest` (throw);
  - Remove all clears `.ownKey` grants;
  - event emission (`ai_consent_decided` from `grantAIConsent` and a `declineAIConsent(_:surface:)`; `ai_consent_withdrawn`).

  Phase 11 reachability needs real call sites. If the UI isn't wired yet, the AppStore API calls count; confirm with the runner.
- **Tests** (spec §8.1, store group):
  - recipient agreement against the fake loader's actual host;
  - zero requests and no `ai_chat_sent` without consent;
  - fallback without consent → `consentRequired`, zero backend calls, sticky set; after a grant, the retry goes straight to the backend;
  - receipt, pricebook and campaign without consent → nil or failure, zero requests;
  - withdraw → the next use asks again.
- **Verify:** `run-store-integration-tests.sh`, `run-ai-provider-key-tests.sh`, `run-coach-transport-tests.sh`, `run-campaign-tests.sh`, `run-receipt-ocr-tests.sh`, `run-pricebook-ai-tests.sh`, `run-phase10-qualification-tests.sh`, `run-phase11-qualification-tests.sh`, `run-analytics-transport-tests.sh`, plus the full-module typecheck.
- **Then the orchestrator** runs the **full aggregate** (`run-all-domain-tests.sh`, Worker deps symlinked) before Wave 4.

### Wave 4 — UI (parallel, disjoint files)

- **4A CoachView (Sonnet).**
  - **Spec:** §4.1 and §7 (sheet closes on New chat or an owner change).
  - **Owns:** `CoachView.swift`.
  - **Builds:**
    - the pre-send check: present the sheet; the composer keeps its text; no transcript change on Not now;
    - `consentRequired`: remove the just-appended user message, put its text back in the composer, show the sheet with the `coach_fallback` surface; Allow → grant and re-send;
    - no error bubble for `consentRequired`.
  - **Verify:** `run-accessibility-audit-tests.sh`, `run-layout-metrics-tests.sh`, `run-chat-markdown-tests.sh`, the typecheck.
- **4B Entry points (Sonnet).**
  - **Spec:** §4.3.
  - **Owns:** `NativeCampaignBuilderView.swift`, `NativeExpenseEditor.swift`, `NativePricebookEntryView.swift` (only the AI action paths).
  - **Builds:** before the async call, `aiConsentNeeded(for:)`; the sheet with that feature's surface; Allow → grant and run; Not now → cancel with no call.
  - **Verify:** `run-accessibility-audit-tests.sh`, `run-layout-metrics-tests.sh`, `run-campaign-tests.sh`, `run-expense-editor-tests.sh`, `run-pricebook-ui-tests.sh`, the typecheck.
- **4C Settings section (Sonnet).**
  - **Spec:** §4.4.
  - **Owns:** `SettingsView.swift` (the `AISettings` region) and `NativeAIProviderKeyPolicy.swift` (new copy only).
  - **Builds:**
    - the AI DATA SHARING section: rows with the date, Withdraw with a confirmation, and the empty-state line;
    - the PRIVACY sentence;
    - tests for the new copy in `AIProviderKeyTests`.
  - **Verify:** `run-ai-provider-key-tests.sh`, `run-accessibility-audit-tests.sh`, `run-layout-metrics-tests.sh`, the typecheck.

### Wave 5 — Verification

- **Orchestrator:** the full aggregate (Worker deps symlinked), one Release compile, `run-doc-reference-check.sh`, `run-fixture-manifest-check.sh` (regenerate if stale).
- **5.2 (Haiku), only if the aggregate is red:** triage the failure list verbatim.

### Wave 6 — Review and fixes

- **6.1 Opus, fresh agent.** It gets only the spec path and `git diff master...feat/ai-consent`. Checklist:
  1. No path sends user content to a cloud AI without a grant for the exact recipient: coach pre-check, coach fallback, campaign, receipt, pricebook, and the second-line guards.
  2. "Not now" and dismissal cancel with no request and no lost input.
  3. The recipient shown equals the destination host.
  4. Grants are owner-bound, wiped at every boundary, and version-gated.
  5. Withdraw works and the next use asks again.
  6. The on-device tier is never gated.
  7. Analytics carry no content.
  8. The sheet closes on an owner change.
- **6.2 Sonnet** fixes confirmed findings and re-runs the affected runners.

### Wave 7 — Close

- Spec Status line and a §13 build record.
- Ledger.
- Local commit. No merge to master unless the owner asks.

## Ledger

| Step | Model | State | Result / notes |
|---|---|---|---|
| 0 setup | orchestrator | done | Spec committed to master f28a5c4f; worktree `.claude/worktrees/ai-consent` on `feat/ai-consent` |
| 1 core | Sonnet | done | ec59d59d. ai-provider-key 2083/2083, migration, deletion, store-integration, error-redaction green. Context lines for campaign/receipt/pricebook read "To …, TradeReady needs to send it to {name}." (spec gave "…"); grants(in:) empty on version mismatch |
| 2A transport guard | Sonnet | done | Merged 9d81b261. backendAllowed checked after shouldContinue; consentRequired unwrapped. Orchestrator added NativeAIConsent.swift to run-phase10-qualification-tests.sh (outside 2A ownership). coach-transport, phase10, store-integration green |
| 2B consent sheet | Sonnet | done | Merged 4c9651a9. Registered in a11y viewFileInventory and layout scrollRootInventory; a11y 2306/2306, layout 1119/1119 |
| 2C analytics + docs | Haiku | done | 70a748e2, merged 1413bcf3. analytics-event 590, transport 227 green; phase11 1 expected FAIL until Wave 3. Runsheet AI-21..AI-26 |
| merge + compile | orchestrator | done | Release BUILD SUCCEEDED (same non-fatal appintentsnltrainingprocessor SSU log line seen intermittently in the coach run) |
| 3 AppStore | Opus | done | Merged 674189aa. Guards on every send path; follow-up: with no owner binding no consent is asked and today's sign-in errors surface (zero requests). store-integration, ai-provider-key 2092/2092, campaign, receipt-ocr, pricebook-ai, coach-transport, retention/re-import/rollback green. phase11: 2 expected FAILs until Wave 4 calls grant/decline/withdraw (scanner counts call sites outside AppStore only) |
| aggregate after 3 | orchestrator | skipped | Per-runner sweep stopped after 7 green runners: the loop also matched run-all-domain-tests.sh (hours). Replaced by the full aggregate after Wave 4. Security review of Wave 3 found 2 medium issues (fail-open withdraw on unreadable record; stale backendAllowed snapshot) → Sonnet fix in `ai-consent-secfix` |
| 4A CoachView | Sonnet | done | 421cf461 merged. Pre-send check + fallback sheet; generation observer clears the sheet on New chat/owner change; ⌘N gated while sheet is up |
| 4B entry points | Sonnet | done | 01edda45 merged. campaign, expense-editor, pricebook-ui green |
| 4C Settings | Sonnet | done | 883e707a merged. a11y destructive count 27→28 (Withdraw). Orchestrator: phase11 wired count 54→56, now 525/525 |
| 5 verification | orchestrator | done | Full aggregate exit 0 twice (before and after review fixes), Worker 710/710 (main checkout node_modules symlinked), Release BUILD SUCCEEDED, doc refs and manifest current |
| 6 review + fixes | Opus, Sonnet | done | Automated security review: 2 medium fixed (fail-open withdraw, stale backendAllowed snapshot). Opus: no high; fixed R1 medium (owner vanishes mid-turn), R2 (Not now clears sticky, C4), R3 (receipt sheet after camera dismiss). 3 low accepted (spec §13.2) |
| 7 close | orchestrator | done | Spec Status + §13 build record; local commits only, nothing pushed or merged to master |
