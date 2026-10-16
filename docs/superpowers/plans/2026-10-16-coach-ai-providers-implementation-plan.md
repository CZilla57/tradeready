# Coach: own-key providers and on-device model — implementation plan

Written 2026-10-16. Builds `docs/superpowers/specs/2026-10-16-coach-on-device-model-design.md` (the "spec"; section numbers below are its sections).

**Status:** PLAN ONLY. Not started. The owner must approve the run, including the local commits in step 0.1.

**Goal:** build every spec section to green host tests and a green Release compile, on one local branch, spending most tokens on cheaper agents. Device evidence stays deferred (spec §9.3).

## Rules for the run

- **Native only** (`native/` and docs). No React Native, Worker, `backend/` or `web/` changes. No new dependencies.
- **Local branch `feat/coach-ai-providers`**, cut from `master`, in the worktree `.claude/worktrees/coach-ai-providers`.
  - Wave 2 agents each get their own worktree and sub-branch (`feat/coach-ai-providers-<task>`), cut from the Wave 1 commit.
  - **Local commits only** (the owner approves them when starting the run). No push, PR, TestFlight or archive.
- **Leave the main checkout alone.** It has another agent's uncommitted edits to `docs/native-ios-migration-roadmap.md` and `docs/post-launch-feature-roadmap.md`.
- **Wave 2 and 3 are additive.** Old symbols stay as thin shims until Wave 3 removes them:
  - `NativeAIProviderKeyKind`;
  - `NativeCoachTransport.provider(anthropicKey:groqKey:)`;
  - the old `sendMessage(...anthropicKey:groqKey:...)`.

  This keeps every runner green while parallel agents work.
- **Each agent edits only the files its task "owns".** Everything else is read-only for it. If the spec and the code disagree, the agent reports the mismatch instead of guessing.
- **Escalation:** a bug that survives two fix attempts moves up one tier (Haiku → Sonnet → Opus), with the failed attempts in the brief. Never a third try at the same tier.

## Model routing

This follows `docs/roadmap-execution-prompt.md` "Model routing".

| Tier | Used for in this plan | Agents |
|---|---|---|
| **Haiku** (`model: "haiku"`) | Baseline runs, line-reference drift check, provider docs research, analytics catalog and doc rows, the reply caption, verification runs | 0.2, 0.3, 2E, 4B, 5.2 |
| **Sonnet** (`model: "sonnet"`) | Building settled spec sections: contracts, gate, key layer, transport, on-device adapter, Settings UI, review fixes | 1, 2A, 2B, 2C, 2D, 4A, 6.3 |
| **Opus** (`model: "opus"`) | `AppStore` state flow and shim removal (cross-cutting), independent full review | 3, 6.1 |
| **Fable** (`model: "fable"`) | Review of the credential-handling diff only (key storage, wipe lists, redaction) | 6.2 |
| **Orchestrator** (this session, Opus) | Worktrees, merges, gates, the ledger, commits. A handful of commands needs no agent. | — |

About 13 agents in total: 5 Haiku, 7 Sonnet, 2 Opus, 1 Fable. Nearly all the code is written at the Sonnet tier.

## Dependency graph

```
0.1 setup ─┬─ 0.2 baseline (H)
           └─ 0.3 provider docs (H) ──► 1 contracts (S) ──► 2A gate (S)      ─┐
                                                       ├─► 2B key layer (S)  ─┤
                                                       ├─► 2C transport (S)  ─┼─► merge ─► 3 AppStore integration (O) ─┬─► 4A Settings UI (S) ─┐
                                                       ├─► 2D adapter (S)    ─┤                                         └─► 4B caption (H)     ─┼─► 5 verify ─► 6 review ─► 7 close
                                                       └─► 2E analytics+docs (H)┘
```

Wave 2: at most three Sonnet agents at once. Start 2D when the first of 2A–2C finishes. Haiku agents don't count toward the cap.

---

## Wave 0 — Setup

### 0.1 Worktree and ledger (orchestrator)

- `git worktree add .claude/worktrees/coach-ai-providers -b feat/coach-ai-providers master`
- Then add this plan and the spec to the branch. Both are untracked in the main checkout today.
- Fill in the ledger at the end of this file. Update it after every wave, and re-read it instead of relying on conversation history.

### 0.2 Baseline (Haiku, read-only) — parallel with 0.3

- Run these in the worktree and quote the result lines verbatim:
  - `run-coach-transport-tests.sh`
  - `run-coach-prompt-tests.sh`
  - `run-ai-provider-key-tests.sh`
  - `run-analytics-event-tests.sh`
  - `run-error-redaction-tests.sh`
  - `run-migration-coordinator-tests.sh`
  - `run-store-integration-tests.sh`
  - `run-phase10-qualification-tests.sh`
  - `run-chat-markdown-tests.sh`
- Check that every `file:line` in spec §0 still points at what the spec says it does. Report any drift.
- Report in under 250 words, separating what was run from what was inferred.

### 0.3 Provider facts (Haiku with WebSearch/WebFetch)

For each of `openai`, `gemini`, `xai`, `deepseek`, `kimi` and `openrouter`, find from the provider's **own** docs:
- the Chat Completions endpoint;
- the API key prefix;
- the recommended fast general chat model id;
- whether that model takes `max_tokens` or `max_completion_tokens`;
- whether it accepts `temperature`.

Quote the doc line and URL for each fact. Anything not found verbatim is reported as unknown, never guessed.

- **Owns:** a new spec §14 "Build record → Provider facts (2026-10-16)" only.
- **The orchestrator checks it before Wave 1.** Any unknown is resolved by the orchestrator with one WebFetch. If it still can't be confirmed, the provider is dropped from §3.1 and recorded.

## Wave 1 — Shared contracts (one Sonnet agent)

This wave exists so Wave 2 can run in parallel against fixed types.

- **Spec:** §2.1 (types), §2.3, §3.1, §5.1 (protocol only).
- **Owns:**
  - new `native/TradeReadyNative/NativeAIProvider.swift`: the catalog, the eight providers, endpoints, prefixes, model ids and body quirks from 0.3, hints and placeholders;
  - `native/TradeReadyNative/NativeCoachTransport.swift`, **types only**: `NativeCoachRoute`, `NativeCoachBackendReason`, `NativeCoachAnsweredBy`, `NativeCoachFallbackReason`, `NativeCoachReply`, `NativeOnDeviceCoachGenerating`;
  - `native/run-appstore-sources-common.sh` and `native/run-coach-transport-tests.sh`, to add `NativeAIProvider.swift`.
- **Does not change behavior.**
- **Verify:** `sh native/run-coach-transport-tests.sh` and `sh native/run-ai-provider-key-tests.sh`, both green and unchanged.
- **Orchestrator** commits `chore(coach): shared contracts for own-key providers and on-device tier`, then cuts the five Wave 2 worktrees from it.

## Wave 2 — Parallel builds (separate worktrees, disjoint files)

### 2A Complexity gate (Sonnet)

- **Spec:** §4.
- **Owns:**
  - new `native/TradeReadyNative/Domain/NativeCoachComplexity.swift`;
  - new `native/CoachComplexityTests/main.swift`;
  - new `native/run-coach-complexity-tests.sh`;
  - its registration line in `native/run-all-domain-tests.sh`.
- **Tests:**
  - every rule, positive and negative;
  - word-boundary cases;
  - every §4.3 row.

  Quick-prompt rows use the real `NativeCoachQuickPrompts` output (compile that file and its small closure). Insight rows use the strings rendered by the `NativeTodayInsights` templates. If compiling `NativeTodayInsights.swift` pulls in a large closure, pin the rendered strings as literals and add a source-guard test that fails if the template text changes. Report which approach was used.
- **Verify:** `sh native/run-coach-complexity-tests.sh`.

### 2B Key layer (Sonnet)

- **Spec:** §3.2, §3.3, §3.6 (copy only).
- **Owns:**
  - `NativeAIProviderKeyPolicy.swift`, `NativeAIProviderKeyStore.swift` and `NativeAIProviderKeyOwnerTag.swift`;
  - the `clearAccountValues()` list in `LegacyMigrationCoordinator.swift`;
  - `secureSettingsKeys` in `Domain/CanonicalSnapshot.swift`;
  - `secretValuePrefixes` in `NativeErrorRedaction.swift`;
  - `native/AIProviderKeyTests/main.swift` (except the precedence test, which belongs to 3);
  - the error-redaction test files.
- **Builds:**
  - per-provider accounts plus `aiProvider`;
  - the selection default from RN-era keys;
  - Remove all;
  - per-provider prefix rules;
  - `xai-`;
  - the wipe/strip-list agreement test;
  - the "key never leaks" proof for one sample key per provider.
- **Keeps** the old `NativeAIProviderKeyKind` API working as a shim.
- **Verify:** `run-ai-provider-key-tests.sh`, `run-error-redaction-tests.sh`, `run-migration-coordinator-tests.sh`, `run-account-deletion-tests.sh`.

### 2C Transport (Sonnet)

- **Spec:** §2.1 (route function), §3.4, §5.4.
- **Owns:** `NativeCoachTransport.swift` (behavior) and `native/CoachTransportTests/main.swift`.
- **Builds:**
  - `route(...)`;
  - `sendChatCompletions(provider:...)`, with Groq moved onto it;
  - `missingKey(_:)`;
  - `sendMessage(route:...)` returning `NativeCoachReply`, with the on-device → backend fallback, the cancellation rule and the hang guard.
- **Tests:** every §9.1 transport case, with a fake generator and the existing `FakeLoader`.
- **The Groq fixtures must pass with byte-identical request bodies.** Report this explicitly.
- **Keeps** the old `provider`/`sendMessage` signatures as shims.
- **Verify:** `run-coach-transport-tests.sh`, `run-coach-prompt-tests.sh`.

### 2D On-device adapter (Sonnet; escalate to Opus after two failed typechecks)

- **Spec:** §5.1–5.3.
- **Owns:** new `native/TradeReadyNative/NativeOnDeviceCoachModel.swift`, and nothing else.
- **Builds:** `NativeFoundationModelsCoach: NativeOnDeviceCoachGenerating`:
  - `#if canImport(FoundationModels)`, `@available(iOS 26.0, *)`;
  - availability and locale check;
  - per-turn session with the instructions and transcript (or the flattened fallback);
  - `GenerationOptions`;
  - the context budget (`tokenCount` on 26.4+, `characters / 3` below);
  - `doesNotFit`;
  - the error-to-`NativeCoachFallbackReason` mapping;
  - a `static func liveIfAvailable() -> (any NativeOnDeviceCoachGenerating)?` that returns `nil` below iOS 26.
- **Read the API from the SDK, not from memory:**
  `$(xcrun --sdk iphoneos --show-sdk-path)/System/Library/Frameworks/FoundationModels.framework/Modules/FoundationModels.swiftmodule/arm64e-apple-ios.swiftinterface`.
- **Verify without a full build.** Typecheck at the deployment floor, so a missing `#available` fails here:
  `xcrun --sdk iphoneos swiftc -typecheck -target arm64-apple-ios17.0 native/TradeReadyNative/NativeAIProvider.swift native/TradeReadyNative/NativeCoachTransport.swift native/TradeReadyNative/NativeOnDeviceCoachModel.swift`
  Zero warnings is required.
- **No host tests.** The real model is never exercised on the host.

### 2E Analytics and docs (Haiku; escalate to Sonnet if the analytics runner fails twice)

- **Spec:** §7, §11 (last bullet), §9.3.
- **Owns:**
  - the catalog JSON line in `NativeAnalytics.swift`;
  - the new event constructors in `NativeAnalyticsEvents.swift` (`aiChatSent` provider values, `aiChatBackendUsed`, `aiProviderSelected`);
  - the analytics event test file;
  - `docs/native-phase-11-platform-hardening-contract-decisions.md` (`:1246`, `:1320`, `:1406`);
  - `docs/native-parity-matrix.md` rows "AI coach" and "AI Assistant";
  - new rows AI-6 onward in `docs/native-phase-11-device-runsheet.md`, from spec §9.3.
- **Verify:** `run-analytics-event-tests.sh`, `run-doc-reference-check.sh`.

### Merge (orchestrator)

1. Merge 2A–2E into `feat/coach-ai-providers` one at a time. The files are disjoint, so expect no conflicts. Any conflict means an agent edited outside its ownership: stop and inspect.
2. Run every runner named in Wave 2, plus the 2D typecheck.
3. Run **one** Release compile from `CLAUDE.md`.
4. Commit `feat(coach): own-key providers, complexity gate, on-device adapter (unwired)`.

## Wave 3 — AppStore integration (one Opus agent)

`AppStore` is the shared state file every boundary runs through, so this goes to Opus per the routing table.

- **Spec:** §2.2, §2.3, §3.5 (the store side only), §6 (data the UI needs), §7 (emission points).
- **Owns:**
  - `AppStore.swift`;
  - `TradeReadyNativeApp.swift` (inject `NativeFoundationModelsCoach.liveIfAvailable()`; see deviation D-a);
  - `run-appstore-sources-common.sh` (add `Domain/NativeCoachComplexity.swift`; **never** the adapter file);
  - the `NativeAIProviderKeyPolicy.provider` bridge;
  - the precedence test in `AIProviderKeyTests`;
  - coach cases in `native/StoreIntegrationTests/main.swift`;
  - removal of every Wave 2 shim, and their call sites in `SettingsView.swift` (compile-only fixes, no UI changes).
- **Builds:**
  - selection read and write;
  - route computation: own key → on-device (availability + gate + sticky) → backend;
  - `sendCoachMessage` returning `NativeCoachReply`;
  - the sticky flag set and reset at "New chat" and account boundaries;
  - `ai_chat_sent` with the planned provider, `ai_chat_backend_used` and `ai_provider_selected`;
  - `coachProviderSummary` covering the four §3.5 situations.
- **Verify:** `run-store-integration-tests.sh`, `run-ai-provider-key-tests.sh`, `run-coach-transport-tests.sh`, `run-phase10-qualification-tests.sh`, `run-migration-coordinator-tests.sh`, and `grep` showing no remaining references to the shims.
- **Orchestrator** then runs one Release compile and commits.

## Wave 4 — UI (parallel, disjoint files)

### 4A Settings › AI Assistant (Sonnet)

- **Spec:** §3.5, §6.2.
- **Owns:** `SettingsView.swift` (the `AISettings` and `AIProviderKeySection` region).
- **Builds:**
  - the provider picker with "Key saved" badges;
  - a single key card for the selected provider;
  - Remove all, with a confirmation;
  - the PROVIDER rows;
  - the route-specific PRIVACY copy.
- **Accessibility:** labels on the picker and buttons, following the existing pattern in the file.
- **Verify:** `run-accessibility-audit-tests.sh` and `run-layout-metrics-tests.sh`. Both were fully green at the 0.2 baseline, so any failure is new and must be fixed.

### 4B Reply caption (Haiku; escalate to Sonnet on a compile failure)

- **Spec:** §6.1.
- **Owns:** `CoachView.swift`, `Domain/NativeCoachTranscript.swift` and `NativeCoachComponents.swift`.
- **Builds:**
  - `answeredBy` on transcript messages (in memory only);
  - a caption under the bubble, excluded from copied text.
- **Verify:** `run-chat-markdown-tests.sh`, `run-coach-prompt-tests.sh`.

## Wave 5 — Verification

- **5.1 Orchestrator,** in the branch worktree:
  - `sh native/run-all-domain-tests.sh`;
  - one Release compile;
  - `sh native/run-doc-reference-check.sh`;
  - `sh native/run-fixture-manifest-check.sh`. If it reports drift, regenerate with `node scripts/parity-manifest.mjs --write`; never hand-edit.
- **5.2 Haiku, optional (owner choice),** a Simulator smoke on this Mac, which runs macOS 27:
  - launch the app;
  - check that Settings shows the on-device or backend tier correctly;
  - send one simple and one pricing quick prompt, and screenshot both replies.

  This is useful evidence, not a gate. Device rows stay deferred.

## Wave 6 — Review and fixes

- **6.1 Opus, fresh agent.** It gets only the spec path and `git diff master...feat/coach-ai-providers`. It reviews against spec §2–§7 and §12. Checklist:
  - cancellation never falls back;
  - own-key errors never fall through;
  - the gate applies only to the on-device step;
  - the system prompt is byte-identical across tiers;
  - analytics carry no content.
- **6.2 Fable, fresh agent.** It gets only the key-layer diff (2B plus Wave 3's key-related hunks). Checklist:
  - key leakage paths;
  - wipe completeness at every boundary;
  - redaction coverage for each prefix;
  - selection or key surviving an account switch.
- **6.3 Sonnet** fixes confirmed findings from both. Re-run the affected runners. No re-review unless the fix is large.

## Wave 7 — Close (orchestrator)

- **Update the spec:**
  - its Status line;
  - §14 build record: what was built, deviations D-a to D-c, test result lines, open items.
- **Commit** `feat(coach): wire own-key providers and on-device tier`. Local only.
- **Final report to the owner:**
  - the ledger;
  - every non-green result with its output;
  - review findings not fixed, and why;
  - the owner-run steps: live provider-key rows, and the D9 privacy-label check.

## Spec adjustments made while planning (2026-10-16)

These are already written into the spec. Record them in spec §14 at close.

- **D-a.** The live adapter is injected from `TradeReadyNativeApp.swift` (spec §5.1 "Wiring"). The 26 host runners compile `AppStore.swift` through `run-appstore-sources-common.sh` and must never compile the FoundationModels adapter.
- **D-b.** Gate tests get their own runner, `run-coach-complexity-tests.sh` (spec §8). This lets 2A and 2C run in parallel without sharing a file.
- **D-c.** The catalog is its own file, `NativeAIProvider.swift` (spec §8). Wave 1 lands the shared types before any behavior, and old symbols survive as shims through Wave 2. This changes only the order of work, not the result.

## Ledger

| Step | Model | State | Result / notes |
|---|---|---|---|
| 0.1 setup | orchestrator | done | Worktree `.claude/worktrees/coach-ai-providers` on `feat/coach-ai-providers` from master d5aa1133; spec+plan committed 63c6381d |
| 0.2 baseline | Haiku | done | All 12 runners green incl. accessibility-audit (2288/2288) and layout-metrics (1110/1110) — Wave 4 must add no failures. Two spec line drifts fixed (CoachView :79, SettingsView :709) |
| 0.3 provider facts | Haiku | done | Spec §14.1; orchestrator verified gaps → §14.2 (Gemini deferred: AQ. keys; reasoning off via extra body; kimi-k2.6; openrouter/auto). Commit e04543bb |
| 1 contracts | Sonnet | done | ea92c04d; merged with gate at bde0df5f; coach-transport, ai-provider-key, phase10, store-integration green; iOS 17 typecheck clean |
| 2A gate | Sonnet | done | Branch `feat/coach-ai-providers-gate` 5bb83385; inflection suffixes + list-marker fix added in follow-up; runner green (orchestrator re-ran) |
| 2B key layer | Sonnet | done | Merged ea743d97. ai-provider-key 1110/1110, error-redaction 826/826 (orchestrator re-ran). New store APIs use `provider:` labels; explicit None stored as empty item; removing a key keeps the selection (Wave 3 treats selection without key as fall-through, per §2.1) |
| 2C transport | Sonnet | done | Merged 6527d607; coach-transport green (orchestrator re-ran), typecheck clean 17/27 with adapter. gate passed as Bool `gateSaysComplex`; unavailable generator → backend with fallback .other |
| 2D adapter | Sonnet | done | Merged; typecheck clean at iOS 17.0/26.0/27.0 (orchestrator re-ran). Transcript (not flatten); runtime context overflow → doesNotFit; unverified on device |
| 2E analytics + docs | Haiku | done | Merged. Orchestrator fixed catalog counts 54→56 (AnalyticsTransportTests, Phase11QualificationTests) and added both events to `nativeOnlyEvents`. analytics-event 579, analytics-transport 227 green. phase11-qualification: 1 expected FAIL (new events have no emission yet) — Wave 3 must clear it. Fixture manifest regenerated |
| merge + compile | orchestrator | done | Release BUILD SUCCEEDED (appintentsnltrainingprocessor "Could not archive SSU artifacts" log line, non-fatal — compare vs master at Wave 5). Haiku sweep: 15/16 green; phase11-qualification 1 expected FAIL (no emission yet) |
| 3 AppStore integration | Opus | done | Merged 9a13c7db. Shims removed (0 refs). Follow-up closed fallback-then-backend-error gap (`NativeCoachFallbackBackendError`). store-integration, ai-provider-key 1834/1834, phase11 522/522, coach-transport green. Campaign drafting: own key else backend, never on-device. Interim None/Groq/Anthropic picker added so `ai_provider_selected` is reachable (4A replaces) |
| 4A Settings UI | Sonnet | done | Merged. Picker (None + 7, "Key saved" badges), one key card, Remove all with confirmation, route-aware PRIVACY copy. a11y audit in-row destructive count 26→27 for Remove all (review in Wave 6). ai-provider-key 1861/1861, a11y 2300/2300, layout 1113/1113 |
| 4B caption | Haiku | done | Merged. answeredBy on transcript messages (in memory); caption hidden from copy and folded into the a11y label. Orchestrator added caption-helper test to coach-transport runner (+NativeCoachTranscript, NativeChatMarkdown). a11y 2297/2297, layout 1113/1113 |
| 5 verification | orchestrator | done | all-domain native runners 0 FAIL after fixing 3 stale source/expectation checks (retention, re-import, rollback pin `AppStore(analytics:` → kept analytics: first; analytics-transport expectation after F2). Worker npm test 710/710 (worktree lacked node_modules; symlinked main checkout's). Release BUILD SUCCEEDED. Doc refs and manifest current. Simulator smoke (5.2, optional) not run |
| 6 review + fixes | Opus, Fable, Sonnet | done | Opus: 0 high; 1 medium (privacy copy names wrong recipient when selected provider has no key), 3 low (sticky without a backend request; fallback after account boundary; duplicate ai_provider_selected), stale Anthropic hint. Fable: 0 high/medium; 2 low (deepseek/kimi accept sk-ant-/sk-or-; deletion wipe lacks verification read). All 7 sent to a Sonnet fix agent (worktree `coach-ai-providers-fixes`). Campaigns spec §6.2 note added by orchestrator. Fixed F1–F7 and merged; affected runners green |
| 7 close | orchestrator | done | Spec Status + §14.3 build record; local commits only, nothing pushed |

## Agent brief template

Every brief states:
1. the goal and step id;
2. the worktree path and branch;
3. the spec sections to read, plus the files the spec's code map names. Never the whole spec or the whole of `AppStore.swift`;
4. the files it owns, with everything else read-only;
5. the rules above: native only, no commit unless told, additive shims in Wave 2;
6. the exact verify commands;
7. the report format: files changed, the verbatim result lines of each command, deviations and why, anything unverified. Under 300 words.
