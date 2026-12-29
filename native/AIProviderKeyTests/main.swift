import Foundation
import Combine

// Task 11.15 host tests: Settings › AI Assistant advanced key entry
// (contract §11, C19; RN `screens/SettingsAIScreen.tsx`).
//
// - The pure policy (`NativeAIProviderKeyPolicy`): RN copy, trim/validation,
//   the save/clear outcome, masked display, and the transport's precedence.
// - The existing secure store (`NativeKeychainSecureSettingsStore`) over an
//   in-memory `NativeSecureKeyValueBacking`: save, clear, verification, and
//   the owner wipe (`clearAccountValues` / `clearAllValues`).
// - The real AppStore wiring: the provider summary and the coach request
//   follow a save or clear; sign-out and launch scrub recovery wipe the keys.
// - Redaction: an entered key never reaches an analytics payload, a crash
//   payload, UserDefaults, the App Group suite, the widget snapshot, the
//   business-data files, or AppStore diagnostics.
// The system Keychain is never touched. Run with TZ=America/Phoenix.

// MARK: - Harness

var failures = 0
var checks = 0

func expect(_ condition: @autoclosure () -> Bool, _ label: String) {
    checks += 1
    if !condition() { failures += 1; print("FAIL: \(label)") }
}

func expectEqual<T: Equatable>(_ actual: T, _ expected: T, _ label: String) {
    checks += 1
    if actual != expected {
        failures += 1
        print("FAIL: \(label)\n  expected: \(expected)\n  actual:   \(actual)")
    }
}

// Sample keys in the real provider shapes (not real credentials).
let anthropicKey = "sk-ant-api03-Zq7XwT9bLm2Nc4Vd8Rf6Hs1Jk3Pp5Yt0Ue2Wa4Qg6Ic8Ox-Tn1Mv3Br5_AAQ"
let groqKey = "gsk_R4nD0mGr0qK3yF1xtur3N0tR3aL9bQ2wE5tY7uI1oP3aS6dF8"

// One realistic sample per own-key provider (spec §3.3 / §9.2; not real
// credentials). The `sk-` family shares a prefix, so each differs in shape.
let openaiKey = "sk-proj-Hn5Tq8Zr2Lw6Vb9Xc3Kd7Mf1Ys4Pg0Ja5Ne8Ru2Ti6Ow9Qa3Sz7Ld1Cx4Vb8Nm2Kp6Hj0Fg"
let xaiKey = "xai-Qm7Rt2Wz9Lk4Vb6Xc1Nd8Hf3Js5Pg0Ya7Ue2Oi4Tw6Ra9Se1Dz3Cx5Vn8Bm0Kl2Jh4Gf6Dq"
let deepseekKey = "sk-9f3a7c1e5b2d4086a1c3e5f7092b4d6e"
let kimiKey = "sk-Lx4Qw8Er2Ty6Ui0Op3As7Df1Gh5Jk9Zc2Vb6Nm4Qa8Ws3Ed7Rf1Tg5"
let openrouterKey = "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"

/// Every provider's sample key, in catalog order.
let sampleKeys: [(provider: NativeAIProvider, key: String)] = [
    (.anthropic, anthropicKey), (.openai, openaiKey), (.xai, xaiKey), (.deepseek, deepseekKey),
    (.kimi, kimiKey), (.groq, groqKey), (.openrouter, openrouterKey),
]

/// True when any distinctive part of `key` appears in `text`: the whole key,
/// its last 12 characters, or the first 12 characters after its prefix.
func leaks(_ key: String, in text: String) -> Bool {
    let prefixes = NativeAIProvider.allCases.flatMap(\.acceptedPrefixes).sorted { $0.count > $1.count }
    let prefix = prefixes.first(where: key.hasPrefix) ?? ""
    let body = String(key.dropFirst(prefix.count))
    return text.contains(key) || text.contains(String(key.suffix(12))) || text.contains(String(body.prefix(12)))
}

func expectNoLeak(_ text: String, _ label: String) {
    for (provider, key) in sampleKeys {
        expect(!leaks(key, in: text), "\(label): no \(provider.displayName) key text")
    }
}

/// Seeds the other five providers' keys into `backend` as `binding`'s own
/// (AppStore's Settings wiring still covers Anthropic and Groq only), so the
/// storage and leak proofs hold with all seven keys present in the Keychain.
func seedOtherProviderKeys(into backend: MemorySecureBackend, binding: String) {
    let store = NativeKeychainSecureSettingsStore(backend: backend)
    for (provider, key) in sampleKeys where provider != .anthropic && provider != .groq {
        do { try store.saveAIKey(key, provider: provider, ownerBinding: binding) } catch { expect(false, "seed \(provider.rawValue): \(error)") }
    }
}

func canonicalJSON(_ object: Any) -> String {
    guard JSONSerialization.isValidJSONObject(object),
          let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes]),
          let text = String(data: data, encoding: .utf8)
    else { return "<invalid json>" }
    return text
}

func settle() async {
    for _ in 0..<5 { await Task.yield() }
    try? await Task.sleep(nanoseconds: 20_000_000)
    for _ in 0..<5 { await Task.yield() }
}

// MARK: - Fakes

final class MemorySecureBackend: NativeSecureKeyValueBacking {
    var values: [String: Data] = [:]
    var failUpsert = false
    var failRemove = false
    /// Removes of just these accounts fail (the AI keys, not the session).
    var failRemoveKeys: Set<String> = []
    /// A Keychain read error (for example before first unlock).
    var failRead = false
    /// Returns different bytes on read-back (a Keychain that did not persist).
    var corruptReads = false
    func upsert(_ value: Data, key: String) throws {
        if failUpsert { throw NativeSecureSettingsStoreError.writeFailed(key: key, status: -25300) }
        values[key] = value
    }
    func read(key: String) throws -> Data? {
        if failRead { throw NativeSecureSettingsStoreError.writeFailed(key: key, status: -25308) }
        guard let value = values[key] else { return nil }
        return corruptReads ? Data("x".utf8) : value
    }
    func remove(key: String) throws {
        if failRemove || failRemoveKeys.contains(key) { throw NativeSecureSettingsStoreError.writeFailed(key: key, status: -25300) }
        values.removeValue(forKey: key)
    }
    var allText: String {
        values.map { "\($0.key)=\(String(decoding: $0.value, as: UTF8.self))" }.sorted().joined(separator: "\n")
    }
}

final class FakeCoachLoader: NativeCoachHTTPDataLoading, @unchecked Sendable {
    private let lock = NSLock()
    private var requests: [URLRequest] = []
    var last: URLRequest? { lock.lock(); defer { lock.unlock() }; return requests.last }
    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        lock.lock(); requests.append(request); lock.unlock()
        let host = request.url?.host ?? ""
        let body: String
        if host.contains("anthropic") {
            body = #"{"content":[{"type":"text","text":"from anthropic"}]}"#
        } else if host.contains("groq") {
            body = #"{"choices":[{"message":{"content":"from groq"}}]}"#
        } else {
            body = #"{"text":"from backend"}"#
        }
        let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
        return (Data(body.utf8), response)
    }
}

enum AnalyticsCall {
    case capture(String, [String: NativeAnalyticsValue])
    case identify(String)
    case reset
    case screen(String)
}

final class FakeAnalyticsAdapter: NativeAnalyticsSDKAdapter {
    var calls: [AnalyticsCall] = []
    func capture(_ event: String, properties: [String: NativeAnalyticsValue]) throws { calls.append(.capture(event, properties)) }
    func identify(_ distinctID: String) throws { calls.append(.identify(distinctID)) }
    func reset() throws { calls.append(.reset) }
    func screen(_ name: String) throws { calls.append(.screen(name)) }

    var observed: String {
        calls.map { call -> String in
            switch call {
            case .capture(let event, let properties):
                return "\(event) \(canonicalJSON(properties.mapValues(\.jsonObject)))"
            case .identify(let id): return "identify \(id)"
            case .reset: return "reset"
            case .screen(let name): return "screen \(name)"
            }
        }.joined(separator: "\n")
    }
}

final class FakeCrashAdapter: NativeCrashReportingSDKAdapter, @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [NativeCrashReport] = []
    var reports: [NativeCrashReport] { lock.lock(); defer { lock.unlock() }; return recorded }
    func start(options: NativeCrashReportingOptions, redaction: NativeErrorRedaction) throws {}
    func capture(_ report: NativeCrashReport) throws { lock.lock(); recorded.append(report); lock.unlock() }
    func setUser(id: String?) throws {}
}

struct NoopReloader: NativeWidgetTimelineReloading {
    func reloadAllTimelines() {}
}

@MainActor
final class SubscriptionStub: NativeSubscriptionServing {
    /// Runs inside `useAnotherAccount`'s `logOut` await (mid-switch).
    var onLogOut: (@MainActor () -> Void)?
    func prepare(appUserID: String, apiKey: String, entitlementID: String) async throws -> NativeSubscriptionEntitlement {
        .init(isActive: false, isTrialing: false)
    }
    func loadOffering() async throws -> NativeSubscriptionOffering { .init(packages: []) }
    func purchase(packageID: String) async throws -> NativeSubscriptionPurchaseResult {
        .init(entitlement: .init(isActive: false, isTrialing: false), userCancelled: false)
    }
    func restore() async throws -> NativeSubscriptionEntitlement { .init(isActive: false, isTrialing: false) }
    func logOut() async { onLogOut?() }
}

struct TempAppGroup {
    let suiteName: String
    let defaults: UserDefaults
    let directory: URL
    var lockFile: URL { directory.appendingPathComponent(WidgetAppGroup.lockFileName) }

    init(_ label: String) {
        suiteName = "com.tradeready.ai-provider-key.tests.\(label).\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)!
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("tradeready-1115-group-\(label)-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    var scrubber: NativeAppGroupAccountScrubber {
        NativeAppGroupAccountScrubber(suiteName: suiteName, defaults: defaults, lockFile: lockFile)
    }

    func mirror() -> NativeWidgetMirror {
        NativeWidgetMirror(defaults: defaults, lockFile: lockFile, reloader: NoopReloader())
    }

    var everything: String { "\(defaults.dictionaryRepresentation())" }

    func cleanUp() {
        defaults.removePersistentDomain(forName: suiteName)
        try? FileManager.default.removeItem(at: directory)
    }
}

@MainActor
func makeStore(
    _ tag: String,
    backend: MemorySecureBackend,
    group: TempAppGroup,
    directory existing: URL? = nil,
    loader: FakeCoachLoader = FakeCoachLoader(),
    analytics: NativeAnalytics = NativeNoOpAnalytics(),
    crashReporting: NativeCrashReporting = NativeNoOpCrashReporting(),
    subscription: SubscriptionStub? = nil
) -> (AppStore, URL) {
    let directory = existing ?? FileManager.default.temporaryDirectory
        .appending(path: "tradeready-1115-\(tag)-\(UUID().uuidString)", directoryHint: .isDirectory)
    try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let store = AppStore(
        fileURL: directory.appending(path: "store.json"),
        seedIfMissing: true,
        appGroupAccountScrubber: group.scrubber,
        subscriptionService: subscription ?? SubscriptionStub(),
        coachTransport: NativeCoachTransport(backendBaseURL: URL(string: "https://backend.example.test/"), loader: loader),
        analytics: analytics,
        crashReporting: crashReporting,
        widgetTimelineReloader: NoopReloader(),
        secureSettingsStore: NativeKeychainSecureSettingsStore(backend: backend)
    )
    return (store, directory)
}

func filesText(in directory: URL) -> String {
    guard let enumerator = FileManager.default.enumerator(at: directory, includingPropertiesForKeys: nil) else { return "" }
    var text = ""
    for case let url as URL in enumerator {
        if let data = try? Data(contentsOf: url) { text += String(decoding: data, as: UTF8.self) + "\n" }
    }
    return text
}

// MARK: - 1. Policy

func testCopy() {
    typealias P = NativeAIProviderKeyPolicy
    // RN `screens/SettingsAIScreen.tsx`, verbatim.
    expectEqual(P.introHint, "AI features work automatically via our cloud service. Toggle Advanced to use your own API keys instead.", "intro hint (RN)")
    expectEqual(P.advancedTitle, "Advanced", "toggle title (RN)")
    expectEqual(P.advancedAccessibilityLabel, "Advanced AI settings", "toggle a11y label (RN)")
    expectEqual(P.storageNote, "Stored only on your device. Never share this key.", "key note (RN)")
    expectEqual(NativeAIProvider.groq.hint,
                "Groq API key — powers the AI chat tab (estimates, advice, invoice messages). Get a free key at console.groq.com — no billing required.",
                "Groq hint (RN)")
    expectEqual(NativeAIProvider.anthropic.hint,
                "Anthropic (Claude) API key — powers the AI coach when selected. Also used for receipt scanning and pricebook suggestions. Get one at console.anthropic.com.",
                "Anthropic hint (RN, plus the §3.6 OCR/pricebook note)")
    expectEqual(NativeAIProvider.groq.placeholder, "gsk_...", "Groq placeholder (RN)")
    expectEqual(NativeAIProvider.anthropic.placeholder, "sk-ant-...", "Anthropic placeholder (RN)")
    expectEqual(P.label(for: .groq), "Groq API key", "Groq a11y label (RN)")
    expectEqual(P.label(for: .anthropic), "Anthropic (Claude) API key", "Anthropic a11y label (catalog display name)")
    // The Keychain accounts are RN's SECURE_FIELDS names, which the canonical
    // codec strips and `clearAccountValues` removes.
    expectEqual(NativeAIProvider.anthropic.secureAccount, "anthropicKey", "Anthropic Keychain account")
    expectEqual(NativeAIProvider.groq.secureAccount, "groqKey", "Groq Keychain account")
    for provider in NativeAIProvider.allCases {
        expect(Canonical.SnapshotCodec.secureSettingsKeys.contains(provider.secureAccount),
               "\(provider.secureAccount) is a canonical secure-settings key (never serialized)")
    }
}

func testPickerAndPrivacyCopy() {
    typealias P = NativeAIProviderKeyPolicy
    expectEqual(P.providerOptionLabel(.openai, keySaved: true), "OpenAI (ChatGPT) — Key saved", "picker option shows Key saved")
    expectEqual(P.providerOptionLabel(.openai, keySaved: false), "OpenAI (ChatGPT)", "picker option without a key is the display name")
    for provider in NativeAIProvider.allCases {
        expect(P.providerOptionLabel(provider, keySaved: true).hasPrefix(provider.displayName), "\(provider.rawValue) option leads with its display name")
        let own = P.privacyText(for: .ownProvider(provider))
        expect(own.contains("sent to \(provider.displayName) under your own account with them, and their terms and data-handling policies apply."),
               "\(provider.rawValue) privacy copy names the provider (§6.2)")
        expect(!own.contains("TradeReady AI"), "\(provider.rawValue) privacy copy does not mention the backend")
        // §6.2 / D9: a provider's data-location notice appears in both the
        // PRIVACY copy and the key-card hint, and only where there is one.
        if let notice = provider.dataLocationNotice {
            expect(own.hasSuffix(notice), "\(provider.rawValue) privacy copy ends with its data-location notice")
            expect(provider.hint.hasSuffix(notice), "\(provider.rawValue) hint ends with its data-location notice")
        } else {
            expect(own.hasSuffix("data-handling policies apply."), "\(provider.rawValue) privacy copy carries no location claim")
        }
    }
    expectEqual(NativeAIProvider.deepseek.dataLocationNotice,
                "DeepSeek's privacy policy says it collects, processes and stores personal data in the People's Republic of China.",
                "DeepSeek notice names the People's Republic of China (D9)")
    expectEqual(NativeAIProvider.kimi.dataLocationNotice,
                "Moonshot's Kimi privacy policy says your data may be stored on servers outside your country.",
                "Moonshot notice says data may leave the country and names no location (D9)")
    expectEqual(NativeAIProvider.allCases.filter { $0.dataLocationNotice != nil }, [.deepseek, .kimi],
                "only DeepSeek and Moonshot carry a data-location notice")
    expect(P.privacyText(for: .onDevice).hasPrefix("Simple requests are answered on your iPhone and your business summary stays on it."), "on-device privacy copy (§6.2)")
    expect(P.privacyText(for: .onDevice).contains("sent to TradeReady AI with the same summary."), "on-device copy says what leaves the device")
    expect(P.privacyText(for: .backend).hasSuffix("It is sent to the provider above."), "backend privacy copy is unchanged")
    expect(P.privacyText(for: .backendNamed).contains("sent to TradeReady AI") && !P.privacyText(for: .backendNamed).contains("the provider above"),
           "selection-without-key backend privacy copy names TradeReady AI explicitly (F1)")
    expectEqual(P.privacyRoute(for: NativeCoachProviderSummary(route: .backend(.unavailable), selection: nil)), .backend, "no selection → pre-existing backend copy")
    expectEqual(P.privacyRoute(for: NativeCoachProviderSummary(route: .backend(.unavailable), selection: .xai)), .backendNamed, "selection without key on backend → named copy")
    expectEqual(P.privacyRoute(for: NativeCoachProviderSummary(route: .onDevice, selection: .xai)), .onDevice, "selection without key on-device → on-device copy")
    expectEqual(P.credentialsNeverInBusinessFileNote, "Secure provider credentials are never written to the local business-data file.", "credentials note kept")
}

func testTrimAndValidation() {
    typealias P = NativeAIProviderKeyPolicy
    expectEqual(P.normalized("  \n\t\(anthropicKey) \n"), anthropicKey, "entry is trimmed of whitespace and newlines")
    expectEqual(P.outcome(for: anthropicKey, provider: .anthropic), .store(anthropicKey), "a well-formed Anthropic key is stored")
    expectEqual(P.outcome(for: "  \(anthropicKey)\n", provider: .anthropic), .store(anthropicKey), "a pasted Anthropic key is stored trimmed")
    expectEqual(P.outcome(for: groqKey, provider: .groq), .store(groqKey), "a well-formed Groq key is stored")
    expectEqual(P.outcome(for: "\t\(groqKey)  ", provider: .groq), .store(groqKey), "a pasted Groq key is stored trimmed")
    // Contract §11: an empty trimmed field counts as a clear.
    expectEqual(P.outcome(for: "", provider: .groq), .clear, "an empty entry is a clear")
    expectEqual(P.outcome(for: "  \n ", provider: .anthropic), .clear, "a whitespace-only entry is a clear")
    // Shape checks (recorded native difference): only keys the shared
    // redaction screens recognize can be stored.
    expectEqual(P.outcome(for: groqKey, provider: .anthropic), .rejected(.wrongPrefix), "a Groq key in the Anthropic field is rejected")
    expectEqual(P.outcome(for: anthropicKey, provider: .groq), .rejected(.wrongPrefix), "an Anthropic key in the Groq field is rejected")
    expectEqual(P.outcome(for: "sk-proj-abcdefghijklmnopqrstuvwxyz0123", provider: .anthropic), .rejected(.wrongPrefix), "an OpenAI key is not an Anthropic key")
    expectEqual(P.outcome(for: "abcdefghijklmnopqrstuvwxyz0123456789", provider: .groq), .rejected(.wrongPrefix), "an unprefixed value is rejected")
    expectEqual(P.outcome(for: "sk-ant-api03-abc def-ghijklmnopqrstu", provider: .anthropic), .rejected(.invalidCharacters), "an inner space is rejected")
    expectEqual(P.outcome(for: "gsk_abcdefghijklmnop.qrstuvwxyz", provider: .groq), .rejected(.invalidCharacters), "a '.' is rejected (redaction stops there)")
    expectEqual(P.outcome(for: "gsk_abcdefghijklmnopé1234567", provider: .groq), .rejected(.invalidCharacters), "non-ASCII is rejected")
    expectEqual(P.outcome(for: "sk-ant-api03-abc\ndefghijklmnopqrstu", provider: .anthropic), .rejected(.invalidCharacters), "an inner newline is rejected")
    expectEqual(P.outcome(for: "sk-ant-abc", provider: .anthropic), .rejected(.wrongLength), "a truncated key is rejected")
    expectEqual(P.outcome(for: "gsk_", provider: .groq), .rejected(.wrongLength), "a bare prefix is rejected")
    expectEqual(P.outcome(for: "gsk_" + String(repeating: "a", count: P.maximumLength), provider: .groq), .rejected(.wrongLength), "an oversize value is rejected")
    expectEqual(P.outcome(for: "gsk_" + String(repeating: "a", count: P.minimumLength - 4), provider: .groq),
                .store("gsk_" + String(repeating: "a", count: P.minimumLength - 4)), "exactly the minimum length is accepted")
    // An account boundary (signed out, sign-out or deletion in flight, scrub
    // pending) blocks every change, including a clear.
    expectEqual(P.outcome(for: anthropicKey, provider: .anthropic, canChange: false), .rejected(.unavailable), "blocked: a valid key is not stored")
    expectEqual(P.outcome(for: "", provider: .anthropic, canChange: false), .rejected(.unavailable), "blocked: a clear is not applied")
    expectEqual(P.clearOutcome(canChange: true), .clear, "explicit remove is a clear")
    expectEqual(P.clearOutcome(canChange: false), .rejected(.unavailable), "blocked: explicit remove is refused")

    expect(!P.canSubmit(""), "Save is disabled for an empty field")
    expect(!P.canSubmit("   \n"), "Save is disabled for a whitespace-only field")
    expect(P.canSubmit("g"), "Save is enabled once something is typed")
}

func testMessagesNeverEchoTheEntry() {
    typealias P = NativeAIProviderKeyPolicy
    let entries = [
        "sk-ant-api03-abc def-\(anthropicKey.suffix(20))",
        groqKey,
        "sk-ant-x",
        anthropicKey + ".tail",
    ]
    var all = ""
    for kind in [NativeAIProvider.groq, .anthropic] {
        for entry in entries {
            if case .rejected(let rejection) = P.outcome(for: entry, provider: kind) {
                let message = rejection.message(forProvider: kind)
                expect(!message.isEmpty, "\(kind) \(rejection) has a message")
                all += message + "\n"
            }
        }
        for change in [NativeAIKeyChange.saved(kind), .cleared(kind), .failed(kind, removing: false), .failed(kind, removing: true)] {
            all += change.message + "\n"
        }
    }
    expectNoLeak(all, "validation and result messages")
    expectEqual(NativeAIProviderKeyPolicy.Rejection.wrongPrefix.message(forProvider: .groq),
                "That doesn't look like a Groq API key. Groq keys start with gsk_.", "wrong-prefix copy names the expected prefix")
    expectEqual(NativeAIKeyChange.saved(.anthropic).message, "Anthropic (Claude) API key saved.", "saved copy")
    expectEqual(NativeAIKeyChange.cleared(.groq).message, "Groq API key removed.", "removed copy")
}

func testMaskedDisplay() {
    typealias P = NativeAIProviderKeyPolicy
    // RN has no masked format (its secure field redisplays the saved value
    // as dots), so native shows only the provider name plus "Saved".
    expectEqual(P.statusTitle(for: .anthropic), "Anthropic (Claude) API key", "status row title is the provider name")
    expectEqual(P.savedStatus(isSaved: true), "Saved", "a saved key shows only \"Saved\"")
    expectEqual(P.savedStatus(isSaved: false), "Not set", "no key shows \"Not set\"")
    expectNoLeak(P.statusTitle(for: .anthropic) + P.statusTitle(for: .groq) + P.savedStatus(isSaved: true), "masked display")
    // Fix round 1 (M5): a Keychain read error is not "Not set".
    struct ReadError: Error {}
    expectEqual(P.savedState { Data(groqKey.utf8) }, .saved, "a readable key → saved")
    expectEqual(P.savedState { nil }, .notSet, "no item → not set")
    expectEqual(P.savedState { Data("  ".utf8) }, .notSet, "whitespace item → not set")
    expectEqual(P.savedState { throw ReadError() }, .unreadable, "a read error → unreadable")
    expectEqual(P.savedStatus(.saved), "Saved", "saved state copy")
    expectEqual(P.savedStatus(.notSet), "Not set", "not-set state copy")
    expectEqual(P.savedStatus(.unreadable), "Unavailable", "unreadable is not shown as Not set")
    expect(P.offersRemove(.saved) && P.offersRemove(.unreadable) && !P.offersRemove(.notSet), "Remove is offered whenever a key may exist")
}

func testStoredValueRule() {
    typealias P = NativeAIProviderKeyPolicy
    expectEqual(P.storedKey(from: nil), nil, "no Keychain item → no key")
    expectEqual(P.storedKey(from: Data()), nil, "empty item → no key")
    expectEqual(P.storedKey(from: Data("  \n".utf8)), nil, "whitespace item → no key")
    expectEqual(P.storedKey(from: Data(" \(groqKey)\n".utf8)), groqKey, "a migrated item is read trimmed")
    expectEqual(P.storedKey(from: Data([0xFF, 0xFE, 0xFD])), nil, "non-UTF-8 bytes → no key")
}

struct ApplyError: Error {}

func testApplyOutcome() {
    typealias P = NativeAIProviderKeyPolicy
    var saved: [String] = []
    var cleared = 0
    var result = P.apply(.store(anthropicKey), provider: .anthropic, save: { saved.append($0) }, clear: { cleared += 1 })
    expectEqual(result, .saved(.anthropic), "store → saved")
    expectEqual(saved, [anthropicKey], "store writes exactly the normalized key once")
    expectEqual(cleared, 0, "store never clears")

    saved = []
    result = P.apply(.clear, provider: .groq, save: { saved.append($0) }, clear: { cleared += 1 })
    expectEqual(result, .cleared(.groq), "clear → cleared")
    expectEqual(cleared, 1, "clear removes once")
    expect(saved.isEmpty, "clear never writes")

    cleared = 0
    result = P.apply(.rejected(.wrongPrefix), provider: .groq, save: { saved.append($0) }, clear: { cleared += 1 })
    expectEqual(result, .rejected(.groq, .wrongPrefix), "a rejection writes nothing")
    expect(saved.isEmpty && cleared == 0, "a rejection touches no store")

    result = P.apply(.store(groqKey), provider: .groq, save: { _ in throw ApplyError() }, clear: {})
    expectEqual(result, .failed(.groq, removing: false), "a failed write reports failure")
    result = P.apply(.clear, provider: .anthropic, save: { _ in }, clear: { throw ApplyError() })
    expectEqual(result, .failed(.anthropic, removing: true), "a failed remove reports failure")
    expect(NativeAIKeyChange.saved(.groq).clearsEntry, "a save empties the field")
    expect(NativeAIKeyChange.cleared(.groq).clearsEntry, "a remove empties the field")
    expect(!NativeAIKeyChange.rejected(.groq, .wrongPrefix).clearsEntry, "a rejection keeps the field for correction")
    expect(!NativeAIKeyChange.failed(.groq, removing: false).clearsEntry, "a failure keeps the field for retry")
}

/// Spec §2.1 / §3.5: for every (selection, key saved, on-device available,
/// gate, sticky) the summary's analytics name is the route's, and the summary
/// row is the §3.5 row for that situation.
func testPrecedence() {
    typealias P = NativeAIProviderKeyPolicy
    let selections: [NativeAIProvider?] = [nil] + NativeAIProvider.allCases.map { Optional($0) }
    for selection in selections {
        for keySaved in [false, true] {
            for available in [false, true] {
                for complex in [false, true] {
                    for sticky in [false, true] {
                        let key = keySaved ? "key-\(selection?.rawValue ?? "none")" : ""
                        let route = NativeCoachTransport.route(
                            ownProvider: selection, ownKey: key, onDeviceAvailable: available,
                            gateSaysComplex: complex, conversationUsedBackend: sticky
                        )
                        let summary = NativeCoachProviderSummary(route: route, selection: selection)
                        let label = "(\(selection?.rawValue ?? "none"), key \(keySaved), available \(available), complex \(complex), sticky \(sticky))"
                        let expectedName: String
                        if let selection, keySaved {
                            expectEqual(route, .ownKey(selection, apiKey: key), "\(label): own provider wins")
                            expectedName = selection.rawValue
                        } else if !available {
                            expectEqual(route, .backend(.unavailable), "\(label): unavailable → backend")
                            expectedName = "backend"
                        } else if sticky {
                            expectEqual(route, .backend(.sticky), "\(label): sticky → backend")
                            expectedName = "backend"
                        } else if complex {
                            expectEqual(route, .backend(.complex), "\(label): complex → backend")
                            expectedName = "backend"
                        } else {
                            expectEqual(route, .onDevice, "\(label): simple → on-device")
                            expectedName = "on_device"
                        }
                        expectEqual(summary.analyticsName, expectedName, "\(label): summary analytics name")
                        expectEqual(summary.analyticsName, NativeCoachProvider(route: route).analyticsName, "\(label): summary == route")
                        if let selection, keySaved {
                            expectEqual(summary.connection, "Your API key on this device", "\(label): row 1")
                            expectEqual(summary.service, selection.displayName, "\(label): row 1 service")
                        } else if let selection {
                            expectEqual(summary.connection,
                                        expectedName == "on_device" ? "Key not set — using Apple Intelligence on this device" : "Key not set — using TradeReady AI",
                                        "\(label): row 2 names the tier actually used")
                            let privacy = P.privacyText(for: P.privacyRoute(for: summary))
                            if expectedName == "on_device" {
                                expectEqual(privacy, P.privacyText(for: .onDevice), "\(label): row 2 on-device privacy text")
                            } else {
                                expect(privacy.contains("sent to TradeReady AI") && !privacy.contains("the provider above"),
                                       "\(label): row 2 backend privacy text names TradeReady AI, never \"the provider above\"")
                            }
                            expectEqual(summary.selectedWithoutKey, selection, "\(label): row 2 names the selection")
                        } else if expectedName == "on_device" {
                            expectEqual(summary.service, "Apple Intelligence (on this device)", "\(label): row 3")
                        } else {
                            expectEqual(summary.service, "TradeReady AI", "\(label): row 4")
                        }
                        expect(key.isEmpty || !"\(summary)".contains(key), "\(label): the summary carries no key")
                    }
                }
            }
        }
    }
}

// MARK: - 2. Secure store (existing store, in-memory backing)

/// The sealed item a save writes for `key` and `binding` (review I1).
func sealedItem(_ key: String, binding: String) -> Data? {
    try? NativeAIProviderKeyOwnerTag.seal(key, binding: binding)
}

func testSecureStore() {
    let backend = MemorySecureBackend()
    let store = NativeKeychainSecureSettingsStore(backend: backend)
    let owner = "bind-store"
    expectEqual(store.readAIKey(provider: .anthropic, ownerBinding: owner), nil, "empty store reads nil")

    do { try store.saveAIKey(anthropicKey, provider: .anthropic, ownerBinding: owner) } catch { expect(false, "save anthropic: \(error)") }
    expectEqual(backend.values["anthropicKey"], sealedItem(anthropicKey, binding: owner), "save = one upsert of the sealed item under anthropicKey")
    expectEqual(store.readAIKey(provider: .anthropic, ownerBinding: owner), anthropicKey, "saved key reads back for its owner")
    expectEqual(store.readAIKey(provider: .groq, ownerBinding: owner), nil, "saving Anthropic leaves Groq unset")

    do { try store.saveAIKey(groqKey, provider: .groq, ownerBinding: owner) } catch { expect(false, "save groq: \(error)") }
    expectEqual(backend.values["groqKey"], sealedItem(groqKey, binding: owner), "save = upsert under groqKey")
    expectEqual(store.readAIKey(provider: .anthropic, ownerBinding: owner), anthropicKey, "saving Groq leaves Anthropic intact")

    // Review I1: the item reads only for its owner.
    expectEqual(store.readAIKey(provider: .groq, ownerBinding: "bind-other"), nil, "I1: another owner reads nil")
    expectEqual(store.readAIKey(provider: .groq, ownerBinding: nil), nil, "I1: no owner reads nil")
    expectEqual(store.readAIKey(provider: .groq, ownerBinding: ""), nil, "I1: an empty owner reads nil")
    expectEqual(store.aiKeyState(provider: .groq, ownerBinding: owner), .saved, "I1: the owner's state is saved")
    expectEqual(store.aiKeyState(provider: .groq, ownerBinding: "bind-other"), .notSet, "I1: another owner's state is Not set")
    let tag = NativeAIProviderKeyOwnerTag.make(binding: owner)
    expectEqual(tag.count, 64, "I1: the owner tag is a 64-hex SHA-256")
    expect(tag != NativeWidgetOwnerTag.make(binding: owner), "I1: the key tag is domain-separated from the widget stamp")
    let text = String(decoding: backend.values["groqKey"] ?? Data(), as: UTF8.self)
    expect(text.contains(tag) && !text.contains(owner), "I1: the item carries the tag, never the binding")

    do { try store.clearAIKey(provider: .anthropic) } catch { expect(false, "clear anthropic: \(error)") }
    expect(backend.values["anthropicKey"] == nil, "clear = remove of anthropicKey")
    expectEqual(store.readAIKey(provider: .groq, ownerBinding: owner), groqKey, "clearing Anthropic leaves Groq intact")
    do { try store.clearAIKey(provider: .anthropic) } catch { expect(false, "clearing an absent key is a no-op: \(error)") }

    // Review I1: an untagged item (an RN-era migrated key) reads as absent;
    // a sealed item with stray whitespace in the key reads trimmed.
    backend.values["anthropicKey"] = Data("  \(anthropicKey)\n".utf8)
    expectEqual(store.readAIKey(provider: .anthropic, ownerBinding: owner), nil, "I1: an untagged migrated item reads as absent")
    expectEqual(store.aiKeyState(provider: .anthropic, ownerBinding: owner), .notSet, "I1: …and its state is Not set")
    backend.values["anthropicKey"] = sealedItem("  \(anthropicKey)\n", binding: owner)
    expectEqual(store.readAIKey(provider: .anthropic, ownerBinding: owner), anthropicKey, "a sealed key reads trimmed")
    backend.values["anthropicKey"] = Data(#"{"schemaVersion":2,"ownerTag":"\#(NativeAIProviderKeyOwnerTag.make(binding: owner))","key":"\#(anthropicKey)"}"#.utf8)
    expectEqual(store.readAIKey(provider: .anthropic, ownerBinding: owner), nil, "I1: an unknown item version reads as absent")

    // Read-back verification: a write that does not persist is an error.
    let flaky = MemorySecureBackend()
    flaky.corruptReads = true
    var threw = false
    do { try NativeKeychainSecureSettingsStore(backend: flaky).saveAIKey(groqKey, provider: .groq, ownerBinding: owner) } catch { threw = true }
    expect(threw, "an unverified write throws")
    let failing = MemorySecureBackend()
    failing.failUpsert = true
    threw = false
    do { try NativeKeychainSecureSettingsStore(backend: failing).saveAIKey(groqKey, provider: .groq, ownerBinding: owner) } catch {
        threw = true
        expectNoLeak("\(error) \(error.localizedDescription)", "Keychain write error text")
    }
    expect(threw, "a failed upsert throws")
}

func testOwnerWipe() {
    // Keys entered in Settings live in the same accounts migrated keys do, so
    // the existing account-boundary wipe removes them the same way.
    for scope in ["live", "all"] {
        let backend = MemorySecureBackend()
        let store = NativeKeychainSecureSettingsStore(backend: backend)
        do {
            try store.persist(LegacySecureSettings(providerKey: "rk_live_migratedproviderkey"))
            try store.saveAIKey(anthropicKey, provider: .anthropic, ownerBinding: "bind-wipe")
            try store.saveAIKey(groqKey, provider: .groq, ownerBinding: "bind-wipe")
            try store.saveAIConsent(NativeAIConsent.granting(.tradeReadyAI, at: Date(timeIntervalSince1970: 1_800_000_000), to: nil), ownerBinding: "bind-wipe")
            if scope == "live" { try store.clearAccountValues() } else { try store.clearAllValues() }
        } catch {
            expect(false, "owner wipe (\(scope)) threw \(error)")
        }
        expect(backend.values["anthropicKey"] == nil, "\(scope) wipe removes the entered Anthropic key")
        expect(backend.values["groqKey"] == nil, "\(scope) wipe removes the entered Groq key")
        expect(backend.values["providerKey"] == nil, "\(scope) wipe removes the migrated providerKey too")
        expect(backend.values["aiConsent"] == nil, "\(scope) wipe removes the AI consent record")
        expectNoLeak(backend.allText, "backing store after \(scope) wipe")
    }
}


// MARK: - 2b. Own-key providers (spec §3.2, §3.3, §9.2)

/// Per-provider accept/reject. The shape rules are shared; the prefix rule is
/// the catalog's `acceptedPrefixes` minus `rejectedPrefixes`.
func testProviderValidation() {
    typealias P = NativeAIProviderKeyPolicy
    for (provider, key) in sampleKeys {
        expectEqual(P.outcome(for: key, provider: provider), .store(key), "\(provider.displayName): its sample key is stored")
        expectEqual(P.outcome(for: "  \(key)\n", provider: provider), .store(key), "\(provider.displayName): a pasted key is stored trimmed")
        expectEqual(P.outcome(for: "  \n", provider: provider), .clear, "\(provider.displayName): a blank entry is a clear")
        expectEqual(P.outcome(for: key, provider: provider, canChange: false), .rejected(.unavailable), "\(provider.displayName): blocked change")
        expectEqual(P.outcome(for: key + ".tail", provider: provider), .rejected(.invalidCharacters), "\(provider.displayName): '.' is rejected")
        expectEqual(P.outcome(for: key + " x", provider: provider), .rejected(.invalidCharacters), "\(provider.displayName): an inner space is rejected")
        let bare = provider.acceptedPrefixes[0]
        expectEqual(P.outcome(for: bare, provider: provider), .rejected(.wrongLength), "\(provider.displayName): a bare prefix is too short")
        expectEqual(P.outcome(for: bare + String(repeating: "a", count: P.maximumLength), provider: provider), .rejected(.wrongLength),
                    "\(provider.displayName): an oversize key is rejected")
        let minimum = bare + String(repeating: "a", count: P.minimumLength - bare.count)
        expectEqual(P.outcome(for: minimum, provider: provider), .store(minimum), "\(provider.displayName): exactly 20 characters is accepted")
        expectEqual(P.outcome(for: String(minimum.dropLast()), provider: provider), .rejected(.wrongLength), "\(provider.displayName): 19 characters is rejected")
        expectEqual(P.outcome(for: "zz-" + String(repeating: "a", count: 40), provider: provider), .rejected(.wrongPrefix),
                    "\(provider.displayName): an unprefixed value is rejected")
        // The sample key's shape is also what the shared redaction screens
        // recognize (that is why the prefix rule exists).
        expect(NativeSensitiveData.secretValuePrefixes.contains(where: key.hasPrefix), "\(provider.displayName): its key prefix is a redaction prefix")
    }
    // Each provider rejects the others' distinct prefixes.
    expectEqual(P.outcome(for: groqKey, provider: .anthropic), .rejected(.wrongPrefix), "Anthropic rejects a Groq key")
    expectEqual(P.outcome(for: xaiKey, provider: .groq), .rejected(.wrongPrefix), "Groq rejects an xAI key")
    expectEqual(P.outcome(for: openaiKey, provider: .xai), .rejected(.wrongPrefix), "xAI rejects an sk- key")
    expectEqual(P.outcome(for: xaiKey, provider: .openai), .rejected(.wrongPrefix), "OpenAI rejects an xAI key")
    expectEqual(P.outcome(for: openaiKey, provider: .openrouter), .rejected(.wrongPrefix), "OpenRouter rejects a plain sk- key")
    expectEqual(P.outcome(for: openaiKey, provider: .anthropic), .rejected(.wrongPrefix), "Anthropic rejects an OpenAI key")
    // OpenAI takes sk- but not Anthropic's or OpenRouter's (both begin sk-).
    expectEqual(P.outcome(for: anthropicKey, provider: .openai), .rejected(.wrongPrefix), "OpenAI rejects an sk-ant- key")
    expectEqual(P.outcome(for: openrouterKey, provider: .openai), .rejected(.wrongPrefix), "OpenAI rejects an sk-or- key")
    expectEqual(P.outcome(for: "sk-ant-api03-Zq7XwT9bLm2Nc4Vd8Rf6Hs1", provider: .openai), .rejected(.wrongPrefix), "OpenAI rejects sk-ant- before checking length")
    expectEqual(P.outcome(for: "sk-or-abcdefghijklmnopqrstu", provider: .openai), .rejected(.wrongPrefix), "OpenAI rejects a bare sk-or- key")
    expectEqual(P.outcome(for: "sk-proj-abcdefghijklmnopqrstu", provider: .openai), .store("sk-proj-abcdefghijklmnopqrstu"), "OpenAI accepts sk-proj-")
    expectEqual(P.outcome(for: "sk-abcdefghijklmnopqrstuvwx", provider: .openai), .store("sk-abcdefghijklmnopqrstuvwx"), "OpenAI accepts plain sk-")
    // `sk-` is shared (spec §3.3): DeepSeek and Moonshot cannot tell each
    // other's keys apart and do not try.
    expectEqual(P.outcome(for: kimiKey, provider: .deepseek), .store(kimiKey), "DeepSeek accepts an sk- key")
    expectEqual(P.outcome(for: deepseekKey, provider: .kimi), .store(deepseekKey), "Moonshot accepts an sk- key")
    // F5: DeepSeek and Moonshot also refuse Anthropic's and OpenRouter's keys.
    for provider in [NativeAIProvider.deepseek, .kimi] {
        expectEqual(P.outcome(for: anthropicKey, provider: provider), .rejected(.wrongPrefix), "\(provider.displayName) rejects an sk-ant- key")
        expectEqual(P.outcome(for: openrouterKey, provider: provider), .rejected(.wrongPrefix), "\(provider.displayName) rejects an sk-or- key")
        expectEqual(provider.rejectedPrefixes, ["sk-ant-", "sk-or-"], "\(provider.displayName) rejected prefixes")
    }
    // OpenRouter's key is not an OpenAI-style key, and vice versa.
    expectEqual(P.outcome(for: openrouterKey, provider: .openrouter), .store(openrouterKey), "OpenRouter accepts sk-or-")

    // Messages name the provider's display name and never echo the entry.
    var all = ""
    let entries = sampleKeys.map(\.key) + ["sk-ant-api03-abc def-\(anthropicKey.suffix(20))", anthropicKey + ".tail", "sk-ant-x"]
    for provider in NativeAIProvider.allCases {
        for entry in entries {
            if case .rejected(let rejection) = P.outcome(for: entry, provider: provider) {
                let message = rejection.message(forProvider: provider)
                if rejection != .invalidCharacters {
                    expect(message.contains(provider.displayName), "\(provider.displayName) \(rejection): the message names the provider")
                }
                all += message + "\n"
            }
        }
        for change in [NativeAIKeyChange.saved(provider), .cleared(provider), .failed(provider, removing: false), .failed(provider, removing: true)] {
            expect(change.message.contains(provider.displayName), "\(provider.displayName): result messages name the provider")
            all += change.message + "\n"
        }
    }
    expectNoLeak(all, "per-provider validation and result messages")
    expect(NativeAIProviderKeyPolicy.Rejection.wrongPrefix.message(forProvider: .openai).contains("sk-ant-"),
           "the OpenAI prefix message says which prefixes it refuses")
    expectEqual(NativeAIProviderKeyPolicy.Rejection.wrongPrefix.message(forProvider: .xai),
                "That doesn't look like a xAI (Grok) API key. xAI (Grok) keys start with xai-.", "xAI wrong-prefix copy")
    expectEqual(NativeAIKeyChange.saved(.deepseek).message, "DeepSeek API key saved.", "saved copy (provider)")

    // apply(...) over the provider API.
    expectEqual(P.apply(.store(xaiKey), provider: .xai, save: { _ in }, clear: {}), .saved(.xai), "apply: save")
    expectEqual(P.apply(.clear, provider: .xai, save: { _ in }, clear: {}), .cleared(.xai), "apply: clear")
    expectEqual(P.apply(.store(xaiKey), provider: .xai, save: { _ in throw ApplyError() }, clear: {}), .failed(.xai, removing: false), "apply: save failure")
    expectEqual(P.apply(.clear, provider: .kimi, save: { _ in }, clear: { throw ApplyError() }), .failed(.kimi, removing: true), "apply: clear failure")
    expectEqual(P.apply(.rejected(.wrongPrefix), provider: .kimi, save: { _ in }, clear: {}), .rejected(.kimi, .wrongPrefix), "apply: rejection")
}

/// Per-provider save/read/clear, owner binding, state, and isolation.
func testPerProviderKeyStore() {
    let backend = MemorySecureBackend()
    let store = NativeKeychainSecureSettingsStore(backend: backend)
    let owner = "bind-providers"
    for (provider, key) in sampleKeys {
        expectEqual(store.readAIKey(provider: provider, ownerBinding: owner), nil, "\(provider.rawValue): empty store reads nil")
        expectEqual(store.aiKeyState(provider: provider, ownerBinding: owner), .notSet, "\(provider.rawValue): empty state is Not set")
        do { try store.saveAIKey(key, provider: provider, ownerBinding: owner) } catch { expect(false, "save \(provider.rawValue): \(error)") }
        expectEqual(backend.values[provider.secureAccount], sealedItem(key, binding: owner), "\(provider.rawValue): one sealed upsert under \(provider.secureAccount)")
        expectEqual(store.readAIKey(provider: provider, ownerBinding: owner), key, "\(provider.rawValue): reads back for its owner")
        expectEqual(store.aiKeyState(provider: provider, ownerBinding: owner), .saved, "\(provider.rawValue): state is Saved")
        expectEqual(store.readAIKey(provider: provider, ownerBinding: "bind-other"), nil, "\(provider.rawValue): another owner reads nil")
        expectEqual(store.aiKeyState(provider: provider, ownerBinding: "bind-other"), .notSet, "\(provider.rawValue): another owner's state is Not set")
        expectEqual(store.readAIKey(provider: provider, ownerBinding: nil), nil, "\(provider.rawValue): no owner reads nil")
    }
    expectEqual(Set(backend.values.keys), Set(NativeAIProvider.allCases.map(\.secureAccount)), "seven keys occupy seven distinct accounts")

    // Clear removes only the named provider's key.
    do { try store.clearAIKey(provider: .xai) } catch { expect(false, "clear xai: \(error)") }
    expect(backend.values["xaiKey"] == nil, "clear removes xaiKey")
    for (provider, key) in sampleKeys where provider != .xai {
        expectEqual(store.readAIKey(provider: provider, ownerBinding: owner), key, "clearing xAI leaves \(provider.rawValue) intact")
    }
    do { try store.clearAIKey(provider: .xai) } catch { expect(false, "clearing an absent key is a no-op: \(error)") }

    // A read error is .unreadable, never Not set; a failed upsert throws.
    backend.failRead = true
    expectEqual(store.aiKeyState(provider: .openai, ownerBinding: owner), .unreadable, "a read error is unreadable")
    expectEqual(store.readAIKey(provider: .openai, ownerBinding: owner), nil, "…and reads as absent")
    backend.failRead = false
    let flaky = MemorySecureBackend()
    flaky.corruptReads = true
    var threw = false
    do { try NativeKeychainSecureSettingsStore(backend: flaky).saveAIKey(openaiKey, provider: .openai, ownerBinding: owner) } catch { threw = true }
    expect(threw, "an unverified provider write throws")
}

/// Selection default, switching, None, owner binding.
func testProviderSelection() {
    typealias P = NativeAIProviderKeyPolicy
    expectEqual(P.defaultSelection(hasAnthropicKey: true, hasGroqKey: true), .anthropic, "default: both keys -> Anthropic")
    expectEqual(P.defaultSelection(hasAnthropicKey: true, hasGroqKey: false), .anthropic, "default: Anthropic only -> Anthropic")
    expectEqual(P.defaultSelection(hasAnthropicKey: false, hasGroqKey: true), .groq, "default: Groq only -> Groq")
    expectEqual(P.defaultSelection(hasAnthropicKey: false, hasGroqKey: false), nil, "default: no key -> None")
    expectEqual(NativeKeychainSecureSettingsStore.aiProviderSelectionAccount, "aiProvider", "the selection account is aiProvider")

    let owner = "bind-selection"
    // RN-era migrated keys are untagged; the default needs the owner's keys.
    do {
        let backend = MemorySecureBackend()
        let store = NativeKeychainSecureSettingsStore(backend: backend)
        expectEqual(store.readAIProviderSelection(ownerBinding: owner), nil, "no keys, nothing stored -> None")
        backend.values["anthropicKey"] = Data(anthropicKey.utf8)
        backend.values["groqKey"] = Data(groqKey.utf8)
        expectEqual(store.readAIProviderSelection(ownerBinding: owner), nil, "untagged RN-era keys are absent for the owner, so None")
        do { try store.saveAIKey(groqKey, provider: .groq, ownerBinding: owner) } catch { expect(false, "save groq: \(error)") }
        expectEqual(store.readAIProviderSelection(ownerBinding: owner), .groq, "Groq key only -> Groq")
        do { try store.saveAIKey(anthropicKey, provider: .anthropic, ownerBinding: owner) } catch { expect(false, "save anthropic: \(error)") }
        expectEqual(store.readAIProviderSelection(ownerBinding: owner), .anthropic, "both keys -> Anthropic")
        expect(backend.values["aiProvider"] == nil, "reading the default writes nothing")
        // A key for a provider that is neither default does not select it.
        do { try store.saveAIKey(openaiKey, provider: .openai, ownerBinding: owner) } catch { expect(false, "save openai: \(error)") }
        expectEqual(store.readAIProviderSelection(ownerBinding: owner), .anthropic, "an OpenAI key alone-added does not change the default")

        // Switching the selection keeps every saved key.
        for target in NativeAIProvider.allCases {
            do { try store.saveAIProviderSelection(target, ownerBinding: owner) } catch { expect(false, "select \(target): \(error)") }
            expectEqual(store.readAIProviderSelection(ownerBinding: owner), target, "selecting \(target.rawValue) reads back")
            expectEqual(backend.values["aiProvider"], sealedItem(target.rawValue, binding: owner), "\(target.rawValue): one sealed upsert under aiProvider")
            expectEqual(store.readAIKey(provider: .anthropic, ownerBinding: owner), anthropicKey, "switching to \(target.rawValue) keeps the Anthropic key")
            expectEqual(store.readAIKey(provider: .groq, ownerBinding: owner), groqKey, "switching to \(target.rawValue) keeps the Groq key")
            expectEqual(store.readAIKey(provider: .openai, ownerBinding: owner), openaiKey, "switching to \(target.rawValue) keeps the OpenAI key")
        }
        // An explicit None is remembered and beats the default.
        do { try store.saveAIProviderSelection(nil, ownerBinding: owner) } catch { expect(false, "select None: \(error)") }
        expectEqual(store.readAIProviderSelection(ownerBinding: owner), nil, "an explicit None beats the key default")
        expectEqual(store.storedAIProviderSelection(ownerBinding: owner), .some(nil), "…and is distinguishable from unset")
        // Clearing the selection restores the default.
        do { try store.clearAIProviderSelection() } catch { expect(false, "clear selection: \(error)") }
        expectEqual(store.storedAIProviderSelection(ownerBinding: owner), nil, "a cleared selection is unset")
        expectEqual(store.readAIProviderSelection(ownerBinding: owner), .anthropic, "…and the default applies again")
        // Text naming no catalog provider reads as unset.
        backend.values["aiProvider"] = sealedItem("gemini", binding: owner)
        expectEqual(store.storedAIProviderSelection(ownerBinding: owner), nil, "an unknown provider name reads as unset")
        expectEqual(store.readAIProviderSelection(ownerBinding: owner), .anthropic, "…so the default applies")
        // Clearing a key does not touch the stored selection.
        do { try store.saveAIProviderSelection(.openai, ownerBinding: owner) } catch { expect(false, "select openai: \(error)") }
        do { try store.clearAIKey(provider: .openai) } catch { expect(false, "clear openai: \(error)") }
        expectEqual(store.readAIProviderSelection(ownerBinding: owner), .openai, "removing a key leaves the selection (the UI shows it unset)")
    }

    // Owner binding: a selection written by another owner reads as unset.
    do {
        let backend = MemorySecureBackend()
        let store = NativeKeychainSecureSettingsStore(backend: backend)
        do {
            try store.saveAIKey(anthropicKey, provider: .anthropic, ownerBinding: "bind-b")
            try store.saveAIProviderSelection(.xai, ownerBinding: "bind-a")
        } catch { expect(false, "seed owners: \(error)") }
        expectEqual(store.readAIProviderSelection(ownerBinding: "bind-a"), .xai, "the writer reads its own selection")
        expectEqual(store.storedAIProviderSelection(ownerBinding: "bind-b"), nil, "another owner's selection reads as unset")
        expectEqual(store.readAIProviderSelection(ownerBinding: "bind-b"), .anthropic, "…so owner B gets B's default, not A's xAI")
        expectEqual(store.readAIProviderSelection(ownerBinding: nil), nil, "no owner reads None")
        expectEqual(store.readAIProviderSelection(ownerBinding: ""), nil, "an empty owner reads None")
        // An explicit None by A is not inherited either.
        do { try store.saveAIProviderSelection(nil, ownerBinding: "bind-a") } catch { expect(false, "A selects None: \(error)") }
        expectEqual(store.readAIProviderSelection(ownerBinding: "bind-b"), .anthropic, "A's explicit None is not inherited")
        // Untagged / hand-written selection items are inert.
        backend.values["aiProvider"] = Data("xai".utf8)
        expectEqual(store.storedAIProviderSelection(ownerBinding: "bind-a"), nil, "an untagged selection reads as unset")
        let text = String(decoding: sealedItem("xai", binding: "bind-a") ?? Data(), as: UTF8.self)
        expect(text.contains(NativeAIProviderKeyOwnerTag.make(binding: "bind-a")) && !text.contains("bind-a\""), "the selection item carries the tag, never the binding")
    }

    // A read error is not a selection; a failed write throws.
    do {
        let backend = MemorySecureBackend()
        let store = NativeKeychainSecureSettingsStore(backend: backend)
        do { try store.saveAIProviderSelection(.kimi, ownerBinding: owner) } catch { expect(false, "select kimi: \(error)") }
        backend.failRead = true
        expectEqual(store.readAIProviderSelection(ownerBinding: owner), nil, "a read error reads as None")
        backend.failRead = false
        backend.failUpsert = true
        var threw = false
        do { try store.saveAIProviderSelection(.groq, ownerBinding: owner) } catch { threw = true }
        expect(threw, "a failed selection write throws")
        backend.failUpsert = false
        backend.corruptReads = true
        threw = false
        do { try store.saveAIProviderSelection(.groq, ownerBinding: owner) } catch { threw = true }
        expect(threw, "an unverified selection write throws")
    }
}

/// "Remove all" clears every provider account plus the selection.
func testRemoveAll() {
    let owner = "bind-remove-all"
    let backend = MemorySecureBackend()
    let store = NativeKeychainSecureSettingsStore(backend: backend)
    do {
        for (provider, key) in sampleKeys { try store.saveAIKey(key, provider: provider, ownerBinding: owner) }
        try store.saveAIProviderSelection(.deepseek, ownerBinding: owner)
        backend.values["providerKey"] = Data("legacy-provider-value".utf8)
        backend.values["auxiliary-account-binding-key.v1"] = Data("device-binding".utf8)
        try store.clearAllAIProviderKeys()
    } catch { expect(false, "remove all threw \(error)") }
    for provider in NativeAIProvider.allCases { expect(backend.values[provider.secureAccount] == nil, "Remove all clears \(provider.secureAccount)") }
    expect(backend.values["aiProvider"] == nil, "Remove all clears the selection")
    expectEqual(store.readAIProviderSelection(ownerBinding: owner), nil, "after Remove all the selection is None")
    expect(backend.values["providerKey"] != nil && backend.values["auxiliary-account-binding-key.v1"] != nil,
           "Remove all touches only provider accounts and the selection")
    expectNoLeak(backend.allText, "backing store after Remove all")

    // Every account is attempted even when one fails; the failure is reported.
    do {
        for (provider, key) in sampleKeys { try store.saveAIKey(key, provider: provider, ownerBinding: owner) }
        try store.saveAIProviderSelection(.kimi, ownerBinding: owner)
    } catch { expect(false, "reseed threw \(error)") }
    backend.failRemoveKeys = ["openaiKey"]
    var threw = false
    do { try store.clearAllAIProviderKeys() } catch { threw = true }
    expect(threw, "Remove all reports a failed remove")
    expect(backend.values["openaiKey"] != nil, "…the failing account stays")
    expect(backend.values["aiProvider"] == nil && backend.values["xaiKey"] == nil && backend.values["openrouterKey"] == nil,
           "…while every other account was still cleared")
}

/// §3.2: the wipe/strip lists and `NativeAIProvider.allCases` agree.
func testWipeListAgreement() {
    let providerAccounts = NativeAIProvider.allCases.map(\.secureAccount)
    expectEqual(providerAccounts.count, 7, "seven providers")
    expectEqual(Set(providerAccounts).count, 7, "seven distinct accounts")
    let selection = NativeKeychainSecureSettingsStore.aiProviderSelectionAccount
    let consent = NativeKeychainSecureSettingsStore.aiConsentAccount
    expectEqual(consent, "aiConsent", "the consent account is aiConsent")
    let clearList = NativeKeychainSecureSettingsStore.clearAccountValueAccounts
    let boundary = NativeKeychainSecureSettingsStore.accountBoundaryAIKeyAccounts
    for account in providerAccounts + [selection, consent, "geminiKey", "providerKey"] {
        expect(clearList.contains(account), "clearAccountValues removes \(account)")
        expect(boundary.contains(account), "the owner-tag boundary wipe set removes \(account)")
    }
    expect(clearList.contains(NativeKeychainSecureSettingsStore.passwordRecoveryStateAccount), "clearAccountValues still removes the recovery state")
    expectEqual(Set(boundary), Set(providerAccounts + [selection, consent, "providerKey", "geminiKey"]), "the boundary wipe set is exactly providers + selection + consent + legacy")
    expectEqual(clearList.count, Set(clearList).count, "clearAccountValues lists no account twice")
    for account in providerAccounts {
        expect(Canonical.SnapshotCodec.secureSettingsKeys.contains(account), "\(account) is stripped from synced settings (secureSettingsKeys)")
    }

    // The list is what the method actually removes, for both scopes, and the
    // boundary set clears the same provider accounts one by one.
    for scope in ["live", "all", "boundary"] {
        let backend = MemorySecureBackend()
        let store = NativeKeychainSecureSettingsStore(backend: backend)
        do {
            for (provider, key) in sampleKeys { try store.saveAIKey(key, provider: provider, ownerBinding: "bind-wipe-list") }
            try store.saveAIProviderSelection(.openrouter, ownerBinding: "bind-wipe-list")
            try store.saveAIConsent(NativeAIConsent.granting(.ownKey(.kimi), at: Date(timeIntervalSince1970: 1_800_000_000), to: nil), ownerBinding: "bind-wipe-list")
            backend.values["providerKey"] = Data("legacy-provider-value".utf8)
            backend.values["geminiKey"] = Data("legacy-gemini-value".utf8)
            switch scope {
            case "live": try store.clearAccountValues()
            case "all": try store.clearAllValues()
            default: for account in boundary { try store.clearAccountBoundaryAIKey(account: account) }
            }
        } catch { expect(false, "\(scope) wipe threw \(error)") }
        for account in providerAccounts + [selection, consent, "providerKey", "geminiKey"] {
            expect(backend.values[account] == nil, "\(scope) wipe removes \(account)")
        }
        expectEqual(store.readAIConsent(ownerBinding: "bind-wipe-list"), nil, "\(scope) wipe: the consent record reads nil")
        expectEqual(store.readAIProviderSelection(ownerBinding: "bind-wipe-list"), nil, "\(scope) wipe: the selection reads None")
        expectNoLeak(backend.allText, "backing store after \(scope) wipe")
    }
}

/// Every real boundary (sign-out, account switch, recovery exit, deletion
/// scrub) clears all seven accounts and `aiProvider`.
@MainActor
func seedEveryProviderAccount(_ backend: MemorySecureBackend, binding: String) {
    let store = NativeKeychainSecureSettingsStore(backend: backend)
    do {
        for (provider, key) in sampleKeys { try store.saveAIKey(key, provider: provider, ownerBinding: binding) }
        try store.saveAIProviderSelection(.openai, ownerBinding: binding)
        try store.saveAIConsent(NativeAIConsent.granting(.tradeReadyAI, at: Date(timeIntervalSince1970: 1_800_000_000), to: nil), ownerBinding: binding)
        backend.values["geminiKey"] = Data("legacy-gemini-value".utf8)
    } catch { expect(false, "seed every account: \(error)") }
}

@MainActor
func expectEveryProviderAccountGone(_ backend: MemorySecureBackend, _ label: String) {
    for account in NativeAIProvider.allCases.map(\.secureAccount) + ["aiProvider", "aiConsent", "geminiKey", "providerKey"] {
        expect(backend.values[account] == nil, "\(label): \(account) is gone")
    }
    expectNoLeak(backend.allText, "backing store after \(label)")
}

@MainActor
func testBoundariesClearEveryProviderAccount() async {
    // Sign-out.
    do {
        let group = TempAppGroup("all-signout"); defer { group.cleanUp() }
        let backend = MemorySecureBackend()
        let (store, directory) = makeStore("all-signout", backend: backend, group: group)
        defer { try? FileManager.default.removeItem(at: directory) }
        store.scheduleBookingTestSeedSignedInOwner(subject: "user-a", binding: "bind-a")
        seedEveryProviderAccount(backend, binding: "bind-a")
        do { try await store.signOut(revokeRemote: false) } catch { expect(false, "signOut threw \(error)") }
        expectEveryProviderAccountGone(backend, "sign-out")
    }
    // Account switch.
    do {
        let group = TempAppGroup("all-switch"); defer { group.cleanUp() }
        let backend = MemorySecureBackend()
        let (store, directory) = makeStore("all-switch", backend: backend, group: group)
        defer { try? FileManager.default.removeItem(at: directory) }
        store.scheduleBookingTestSeedSignedInOwner(subject: "user-a", binding: "bind-a")
        store.scheduleBookingTestSeedIdentityActivator()
        seedEveryProviderAccount(backend, binding: "bind-a")
        await store.useAnotherAccount(clearGoogleCredential: {})
        expectEveryProviderAccountGone(backend, "account switch")
    }
    // Password-recovery exit.
    do {
        let group = TempAppGroup("all-recovery"); defer { group.cleanUp() }
        let backend = MemorySecureBackend()
        let (store, directory) = makeStore("all-recovery", backend: backend, group: group)
        defer { try? FileManager.default.removeItem(at: directory) }
        store.scheduleBookingTestSeedSignedInOwner(subject: "user-a", binding: "bind-a")
        seedEveryProviderAccount(backend, binding: "bind-a")
        await store.cancelPasswordRecovery()
        expectEveryProviderAccountGone(backend, "recovery exit")
    }
    // Deletion scrub (.all) finished at launch.
    do {
        let group = TempAppGroup("all-delete"); defer { group.cleanUp() }
        let backend = MemorySecureBackend()
        let (store, directory) = makeStore("all-delete", backend: backend, group: group)
        defer { try? FileManager.default.removeItem(at: directory) }
        store.scheduleBookingTestSeedSignedInOwner(subject: "user-a", binding: "bind-a")
        seedEveryProviderAccount(backend, binding: "bind-a")
        do {
            try Canonical.SnapshotRepository(primaryURL: directory.appending(path: "store.json")).beginAccountScrub(scope: .all)
        } catch { expect(false, "could not stage a pending deletion scrub: \(error)") }
        backend.values["auxiliary-account-binding-key.v1"] = Data("device-binding".utf8)
        let (relaunched, _) = makeStore("all-delete", backend: backend, group: group, directory: directory)
        expect(!relaunched.isAccountScrubBlocked, "the deletion scrub finished at launch")
        expectEveryProviderAccountGone(backend, "deletion scrub")
    }
    // A boundary wipe failure on a new account fails closed: the next owner
    // cannot read the previous owner's selection or keys either way.
    do {
        let group = TempAppGroup("all-fail"); defer { group.cleanUp() }
        let backend = MemorySecureBackend()
        let (store, directory) = makeStore("all-fail", backend: backend, group: group)
        defer { try? FileManager.default.removeItem(at: directory) }
        store.scheduleBookingTestSeedSignedInOwner(subject: "user-a", binding: "bind-a")
        store.scheduleBookingTestSeedIdentityActivator()
        seedEveryProviderAccount(backend, binding: "bind-a")
        let failuresBefore = store.aiProviderKeyWipeFailureCount
        backend.failRemoveKeys = ["aiProvider", "aiConsent", "kimiKey"]
        await store.useAnotherAccount(clearGoogleCredential: {})
        expect(store.aiProviderKeyWipeFailureCount > failuresBefore, "a selection/new-account wipe failure is counted")
        let reader = NativeKeychainSecureSettingsStore(backend: backend)
        expectEqual(reader.readAIProviderSelection(ownerBinding: "bind-b"), nil, "owner B cannot read A's leftover selection")
        expectEqual(reader.readAIConsent(ownerBinding: "bind-b"), nil, "owner B cannot read A's leftover consent")
        expectEqual(reader.readAIKey(provider: .kimi, ownerBinding: "bind-b"), nil, "owner B cannot read A's leftover Kimi key")
        backend.failRemoveKeys = []
        store.retryAccountScrub()
        expectEveryProviderAccountGone(backend, "retry after a failed wipe")
    }
}

// MARK: - 3. AppStore wiring

@MainActor
func testAppStoreWiring() async {
    let group = TempAppGroup("wiring")
    defer { group.cleanUp() }
    let backend = MemorySecureBackend()
    let loader = FakeCoachLoader()
    let (store, directory) = makeStore("wiring", backend: backend, group: group, loader: loader)
    defer { try? FileManager.default.removeItem(at: directory) }
    var changes = 0
    let token = store.objectWillChange.sink { _ in changes += 1 }
    defer { token.cancel() }

    // Signed out: nothing is written.
    expectEqual(store.setAIProviderKey(.anthropic, entry: anthropicKey), .rejected(.anthropic, .unavailable), "signed out → refused")
    expect(backend.values.isEmpty, "signed out → nothing written")
    expectEqual(store.coachProviderSummary.analyticsName, "backend", "no key → backend")

    store.scheduleBookingTestSeedSignedInOwner(subject: "user-1115", binding: "bind-1115")
    // Consent spec 2026-10-16: routing is tested with every recipient allowed.
    for recipient in [NativeAIRecipient.tradeReadyAI] + NativeAIProvider.allCases.map(NativeAIRecipient.ownKey) {
        expect(store.grantAIConsent(recipient, surface: .coach), "allow \(recipient.storageID)")
    }

    changes = 0
    expectEqual(store.setAIProviderKey(.groq, entry: "  \(groqKey)\n"), .saved(.groq), "save Groq")
    expect(changes > 0, "a save republishes the store so the page and summary refresh")
    expectEqual(backend.values["groqKey"], sealedItem(groqKey, binding: "bind-1115"), "Groq key stored trimmed, sealed for its owner")
    expect(store.aiProviderKeyIsSaved(.groq), "Groq shows as saved")
    expect(!store.aiProviderKeyIsSaved(.anthropic), "Anthropic shows as not set")
    expectEqual(store.coachProviderSummary.analyticsName, "groq", "Groq key → summary groq")
    expectEqual(store.advisoryAIKey(.groq), groqKey, "the coach's Groq read sees the saved key")

    expectEqual(store.setAIProviderKey(.anthropic, entry: anthropicKey), .saved(.anthropic), "save Anthropic")
    expectEqual(store.coachProviderSummary.analyticsName, "anthropic", "Anthropic wins over Groq (transport precedence)")
    expectEqual(store.coachProviderSummary.service, "Anthropic (Claude)", "summary service is the provider name")
    expectEqual(store.advisoryAnthropicKey, anthropicKey, "receipt/pricebook Anthropic read sees the saved key")

    // The coach transport routes by the same keys.
    let history = [NativeCoachMessage(role: .user, text: "How am I doing?")]
    _ = try? await store.sendCoachTurn(history: history, sourceIsInsightPrefill: false)
    expectEqual(loader.last?.url, NativeCoachTransport.anthropicURL, "coach routes to Anthropic after the save")
    expectEqual(loader.last?.value(forHTTPHeaderField: "x-api-key"), anthropicKey, "coach sends the saved Anthropic key")

    // A rejected entry changes nothing.
    expectEqual(store.setAIProviderKey(.anthropic, entry: groqKey), .rejected(.anthropic, .wrongPrefix), "wrong shape refused")
    expectEqual(store.advisoryAnthropicKey, anthropicKey, "a refused entry keeps the saved key")

    changes = 0
    expectEqual(store.clearAIProviderKey(.anthropic), .cleared(.anthropic), "remove Anthropic")
    expect(changes > 0, "a remove republishes the store")
    expect(backend.values["anthropicKey"] == nil, "Anthropic key removed from the secure store")
    expectEqual(store.coachProviderSummary.analyticsName, "groq", "remove Anthropic → Groq")
    _ = try? await store.sendCoachTurn(history: history, sourceIsInsightPrefill: false)
    expectEqual(loader.last?.url, NativeCoachTransport.groqURL, "coach routes to Groq after the remove")
    expectEqual(loader.last?.value(forHTTPHeaderField: "Authorization"), "Bearer \(groqKey)", "coach sends the saved Groq key")

    // Contract §11: an empty field saved counts as a clear.
    expectEqual(store.setAIProviderKey(.groq, entry: "   "), .cleared(.groq), "empty save clears Groq")
    expectEqual(store.coachProviderSummary.analyticsName, "backend", "no keys → backend")
    store.scheduleBookingSessionOverride = Data(#"{"access_token":"session-token-1115"}"#.utf8)
    _ = try? await store.sendCoachTurn(history: history, sourceIsInsightPrefill: false)
    expectEqual(loader.last?.url?.host, "backend.example.test", "coach routes to the backend with no user key")

    // A failing Keychain reports failure and republishes the real state.
    backend.failUpsert = true
    expectEqual(store.setAIProviderKey(.groq, entry: groqKey), .failed(.groq, removing: false), "Keychain failure surfaces")
    expectEqual(store.coachProviderSummary.analyticsName, "backend", "a failed save leaves the provider unchanged")
    backend.failUpsert = false

    // Fix round 1 (M5): an unreadable Keychain shows "Unavailable", and the
    // coach treats the key as absent (backend).
    expectEqual(store.setAIProviderKey(.groq, entry: groqKey), .saved(.groq), "save Groq again")
    expectEqual(store.aiProviderKeyState(.groq), .saved, "state saved")
    expectEqual(store.aiProviderKeyState(.anthropic), .notSet, "state not set")
    backend.failRead = true
    expectEqual(store.aiProviderKeyState(.groq), .unreadable, "a read error is unreadable, not Not set")
    expectEqual(store.coachProviderSummary.analyticsName, "backend", "an unreadable key routes to the backend")
    backend.failRead = false
}

@MainActor
func testAppStoreOwnerWipe() async {
    // Sign-out (scope .live) through the real signOut path.
    do {
        let group = TempAppGroup("signout")
        defer { group.cleanUp() }
        let backend = MemorySecureBackend()
        let (store, directory) = makeStore("signout", backend: backend, group: group)
        defer { try? FileManager.default.removeItem(at: directory) }
        store.scheduleBookingTestSeedSignedInOwner(subject: "user-a", binding: "bind-a")
        expectEqual(store.setAIProviderKey(.anthropic, entry: anthropicKey), .saved(.anthropic), "owner A saves Anthropic")
        expectEqual(store.setAIProviderKey(.groq, entry: groqKey), .saved(.groq), "owner A saves Groq")
        backend.values["auxiliary-account-binding-key.v1"] = Data("device-binding".utf8)
        do { try await store.signOut(revokeRemote: false) } catch { expect(false, "signOut threw \(error)") }
        expect(backend.values["auxiliary-account-binding-key.v1"] != nil, "sign-out is the .live scope (device binding kept)")
        expectEqual(store.advisoryAnthropicKey, nil, "sign-out wipes the entered Anthropic key")
        expectEqual(store.advisoryAIKey(.groq), nil, "sign-out wipes the entered Groq key")
        expect(backend.values["anthropicKey"] == nil && backend.values["groqKey"] == nil, "no key account survives sign-out")
        expectEqual(store.coachProviderSummary.analyticsName, "backend", "after sign-out the summary is backend")
        // The next owner starts with no key.
        store.scheduleBookingTestSeedSignedInOwner(subject: "user-b", binding: "bind-b")
        expect(!store.aiProviderKeyIsSaved(.anthropic) && !store.aiProviderKeyIsSaved(.groq), "owner B inherits no key")
    }

    // Deletion (scope .all) through the real launch scrub recovery: a pending
    // `.all` scrub marker is finished by the next launch, with the same store.
    do {
        let group = TempAppGroup("delete")
        defer { group.cleanUp() }
        let backend = MemorySecureBackend()
        let (store, directory) = makeStore("delete", backend: backend, group: group)
        defer { try? FileManager.default.removeItem(at: directory) }
        store.scheduleBookingTestSeedSignedInOwner(subject: "user-a", binding: "bind-a")
        _ = store.setAIProviderKey(.anthropic, entry: anthropicKey)
        _ = store.setAIProviderKey(.groq, entry: groqKey)
        do {
            try Canonical.SnapshotRepository(primaryURL: directory.appending(path: "store.json")).beginAccountScrub(scope: .all)
        } catch {
            expect(false, "could not stage a pending deletion scrub: \(error)")
        }
        // Fix round 1 (M2): seed the device binding so the scope check can fail.
        backend.values["auxiliary-account-binding-key.v1"] = Data("device-binding".utf8)
        let (relaunched, _) = makeStore("delete", backend: backend, group: group, directory: directory)
        expect(!relaunched.isAccountScrubBlocked, "the deletion scrub finished at launch")
        expect(backend.values["anthropicKey"] == nil && backend.values["groqKey"] == nil, "deletion scrub wipes both keys")
        expect(backend.values["auxiliary-account-binding-key.v1"] == nil, "deletion scrub is the .all scope")
        expectEqual(relaunched.coachProviderSummary.analyticsName, "backend", "after deletion the summary is backend")
    }
}

// Fix round 1 (I1, controller ruling): keys are owner-bound across the
// account switch and both password-recovery exits.
@MainActor
func testAppStoreAccountSwitchWipesKeys() async {
    let group = TempAppGroup("switch")
    defer { group.cleanUp() }
    let backend = MemorySecureBackend()
    let subscription = SubscriptionStub()
    let (store, directory) = makeStore("switch", backend: backend, group: group, subscription: subscription)
    defer { try? FileManager.default.removeItem(at: directory) }
    store.scheduleBookingTestSeedSignedInOwner(subject: "user-a", binding: "bind-a")
    store.scheduleBookingTestSeedIdentityActivator()
    expectEqual(store.setAIProviderKey(.anthropic, entry: anthropicKey), .saved(.anthropic), "owner A saves Anthropic")
    // A migrated key (written by the importer, untrimmed) follows the same rule.
    backend.values["groqKey"] = Data(" \(groqKey)\n".utf8)
    expectEqual(store.coachProviderSummary.analyticsName, "anthropic", "sanity: owner A routes to Anthropic")

    var midSwitchSave: NativeAIKeyChange?
    var midSwitchSaved = true
    var midSwitchSummary = ""
    subscription.onLogOut = { [unowned store] in
        // Already wiped before the first await.
        midSwitchSaved = store.aiProviderKeyIsSaved(.anthropic) || store.aiProviderKeyIsSaved(.groq)
        midSwitchSummary = store.coachProviderSummary.analyticsName
        // The gate is still `.signedIn` here; the switch must refuse a save.
        midSwitchSave = store.setAIProviderKey(.groq, entry: groqKey)
        // A key landing by any other path during the awaits is wiped after them.
        backend.values["anthropicKey"] = Data(anthropicKey.utf8)
    }
    await store.useAnotherAccount(clearGoogleCredential: {})
    expectEqual(store.authenticationGateState, .signedOut, "sanity: useAnotherAccount reached its success path")
    expect(!midSwitchSaved, "keys are wiped before the switch's first await")
    expectEqual(midSwitchSummary, "backend", "mid-switch the summary is already backend")
    expectEqual(midSwitchSave, .rejected(.groq, .unavailable), "a save attempted mid-switch is refused")
    expect(backend.values["anthropicKey"] == nil && backend.values["groqKey"] == nil, "no key survives the account switch (entered, migrated or mid-switch)")
    expectEqual(store.coachProviderSummary.analyticsName, "backend", "after the switch the summary is backend")
    store.scheduleBookingTestSeedSignedInOwner(subject: "user-b", binding: "bind-b")
    expect(!store.aiProviderKeyIsSaved(.anthropic) && !store.aiProviderKeyIsSaved(.groq), "owner B inherits no key after the switch")
    expectEqual(store.coachProviderSummary.analyticsName, "backend", "owner B's summary is backend")
    // The gate reopens for owner B.
    expectEqual(store.setAIProviderKey(.groq, entry: groqKey), .saved(.groq), "owner B can save after the switch")
}

@MainActor
func testAppStoreRecoveryExitWipesKeys() async {
    let group = TempAppGroup("recovery")
    defer { group.cleanUp() }
    let backend = MemorySecureBackend()
    let (store, directory) = makeStore("recovery", backend: backend, group: group)
    defer { try? FileManager.default.removeItem(at: directory) }
    store.scheduleBookingTestSeedSignedInOwner(subject: "user-a", binding: "bind-a")
    expectEqual(store.setAIProviderKey(.anthropic, entry: anthropicKey), .saved(.anthropic), "owner A saves Anthropic")
    expectEqual(store.setAIProviderKey(.groq, entry: groqKey), .saved(.groq), "owner A saves Groq")
    await store.cancelPasswordRecovery()
    expectEqual(store.authenticationGateState, .signedOut, "sanity: cancelPasswordRecovery reached the recovery sign-out")
    expect(backend.values["anthropicKey"] == nil && backend.values["groqKey"] == nil, "cancelPasswordRecovery wipes both keys")
    expectEqual(store.coachProviderSummary.analyticsName, "backend", "after recovery cancel the summary is backend")
    store.scheduleBookingTestSeedSignedInOwner(subject: "user-b", binding: "bind-b")
    expect(!store.aiProviderKeyIsSaved(.anthropic) && !store.aiProviderKeyIsSaved(.groq), "owner B inherits no key after recovery")
}

// Final review 1b: a failed boundary wipe fails closed and is retried.
@MainActor
func testAppStoreBoundaryWipeFailureFailsClosed() async {
    let group = TempAppGroup("wipe-fail")
    defer { group.cleanUp() }
    let backend = MemorySecureBackend()
    let (store, directory) = makeStore("wipe-fail", backend: backend, group: group)
    defer { try? FileManager.default.removeItem(at: directory) }
    let marker = directory.appending(path: "store.json").appendingPathExtension("ai-key-wipe-pending")
    store.scheduleBookingTestSeedSignedInOwner(subject: "user-a", binding: "bind-a")
    store.scheduleBookingTestSeedIdentityActivator()
    expectEqual(store.setAIProviderKey(.anthropic, entry: anthropicKey), .saved(.anthropic), "owner A saves Anthropic")

    backend.failRemoveKeys = ["anthropicKey", "groqKey"]
    await store.useAnotherAccount(clearGoogleCredential: {})
    expectEqual(store.authenticationGateState, .signedOut, "sanity: useAnotherAccount reached its success path")
    expect(backend.values["anthropicKey"] != nil, "sanity: the Keychain still holds A's key")
    expect(FileManager.default.fileExists(atPath: marker.path), "1b: the failed wipe leaves a durable pending marker")
    expect(store.aiProviderKeyWipeFailureCount >= 1, "1b: the failed wipe is counted")
    store.scheduleBookingTestSeedSignedInOwner(subject: "user-b", binding: "bind-b")
    expect(store.advisoryAnthropicKey == nil && store.advisoryAIKey(.groq) == nil,
           "1b: while the wipe is pending the coach reads no client key")
    expectEqual(store.coachProviderSummary.analyticsName, "backend", "1b: …so owner B's coach uses the backend")
    expectEqual(store.setAIProviderKey(.groq, entry: groqKey), .rejected(.groq, .unavailable),
                "1b: no key can be saved while the wipe is pending")

    // A relaunch while the Keychain still refuses keeps it pending.
    let (relaunched, _) = makeStore("wipe-fail", backend: backend, group: group, directory: directory)
    expect(FileManager.default.fileExists(atPath: marker.path), "1b: the pending wipe survives a relaunch")
    expect(relaunched.advisoryAnthropicKey == nil, "1b: …and still fails closed after it")

    // Sign-in retry.
    backend.failRemoveKeys = []
    store.testFinishInteractiveSignIn(subject: "user-b", binding: "bind-b", email: "b@example.test", method: .password)
    expect(!FileManager.default.fileExists(atPath: marker.path), "1b: the sign-in retry clears the marker")
    expect(backend.values["anthropicKey"] == nil, "1b: …after removing A's key")
    expectEqual(store.setAIProviderKey(.groq, entry: groqKey), .saved(.groq), "1b: B can save once the retry succeeded")

    // A recovery exit's failed wipe is pending too; the launch retry clears it.
    backend.failRemoveKeys = ["anthropicKey", "groqKey"]
    await store.cancelPasswordRecovery()
    expectEqual(store.authenticationGateState, .signedOut, "sanity: cancelPasswordRecovery reached the recovery sign-out")
    expect(FileManager.default.fileExists(atPath: marker.path), "1b: a recovery exit's failed wipe is pending")
    backend.failRemoveKeys = []
    let (launched, _) = makeStore("wipe-fail", backend: backend, group: group, directory: directory)
    expect(!FileManager.default.fileExists(atPath: marker.path), "1b: the launch retry clears the marker")
    expect(backend.values["groqKey"] == nil, "1b: …after removing the key")
    _ = launched
}

// MARK: - 3b. Phase 12.00b.2-A: boundary steps survive a double failure

/// Makes `directory` refuse new entries, so a boundary-step file marker
/// cannot be written there (a full or read-only volume). False when the
/// environment ignores the permission (for example, running as root).
func makeReadOnly(_ directory: URL) -> Bool {
    try? FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: directory.path)
    let probe = directory.appending(path: "probe-\(UUID().uuidString)")
    guard FileManager.default.createFile(atPath: probe.path, contents: Data()) else { return true }
    try? FileManager.default.removeItem(at: probe)
    return false
}

func makeWritable(_ directory: URL) {
    try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: directory.path)
}

/// The Keychain accounts that hold a boundary-step record (L286.5b).
func boundaryRecords(_ backend: MemorySecureBackend) -> [String] {
    backend.values.keys.filter { $0.hasPrefix("account-boundary-") }.sorted()
}

/// L286.5b (S1): for every (marker write fails) × (wipe fails) combination
/// followed by a relaunch — a fresh store on the same directory and Keychain —
/// the previous owner's keys are unreadable through every gated path (the
/// wipe still reads as pending, or the keys are gone), and a later successful
/// retry clears the pending state and reopens the gates.
@MainActor
func testAIKeyWipeSurvivesDoubleFailureAndRelaunch() async {
    for markerFails in [false, true] {
        for wipeFails in [false, true] {
            let label = "L286.5b ai-key-wipe (marker \(markerFails ? "fails" : "ok"), wipe \(wipeFails ? "fails" : "ok"))"
            let group = TempAppGroup("double-\(markerFails)-\(wipeFails)")
            defer { group.cleanUp() }
            let backend = MemorySecureBackend()
            let (store, directory) = makeStore("double", backend: backend, group: group)
            defer { makeWritable(directory); try? FileManager.default.removeItem(at: directory) }
            let marker = directory.appending(path: "store.json").appendingPathExtension("ai-key-wipe-pending")
            store.scheduleBookingTestSeedSignedInOwner(subject: "user-a", binding: "bind-a")
            store.scheduleBookingTestSeedIdentityActivator()
            expectEqual(store.setAIProviderKey(.anthropic, entry: anthropicKey), .saved(.anthropic), "\(label): owner A saves Anthropic")
            expectEqual(store.setAIProviderKey(.groq, entry: groqKey), .saved(.groq), "\(label): owner A saves Groq")

            if wipeFails { backend.failRemoveKeys = ["anthropicKey", "groqKey"] }
            if markerFails { expect(makeReadOnly(directory), "\(label): sanity: the marker write can be made to fail") }
            await store.useAnotherAccount(clearGoogleCredential: {})
            expectEqual(store.authenticationGateState, .signedOut, "\(label): sanity: the switch reached its success path")
            expectEqual(store.isAccountBoundaryCleanupPending, wipeFails, "\(label): the cleanup retry is offered exactly while the wipe is pending")
            if markerFails {
                expect(!FileManager.default.fileExists(atPath: marker.path), "\(label): sanity: no file marker was written")
                expect(store.boundaryStepMarkerWriteFailureCount >= 1, "\(label): the marker write failure is counted")
            }

            // Relaunch (the volume still refuses the file marker when it did
            // before), then the next owner signs in.
            let (relaunched, _) = makeStore("double", backend: backend, group: group, directory: directory)
            relaunched.scheduleBookingTestSeedSignedInOwner(subject: "user-b", binding: "bind-b")
            if wipeFails {
                expect(backend.values["anthropicKey"] != nil, "\(label): sanity: A's key is still in the Keychain")
                expect(relaunched.advisoryAnthropicKey == nil && relaunched.advisoryAIKey(.groq) == nil,
                       "\(label): after the relaunch the coach reads no client key")
                expectEqual(relaunched.coachProviderSummary.analyticsName, "backend", "\(label): …so B's coach uses the backend")
                expect(!relaunched.aiProviderKeyIsSaved(.anthropic) && !relaunched.aiProviderKeyIsSaved(.groq),
                       "\(label): Settings shows no saved key")
                expectEqual(relaunched.setAIProviderKey(.groq, entry: groqKey), .rejected(.groq, .unavailable),
                            "\(label): no key can be saved while the wipe is pending")
                expect(relaunched.isAccountBoundaryCleanupPending, "\(label): the relaunch offers the cleanup retry")
            } else {
                expect(backend.values["anthropicKey"] == nil && backend.values["groqKey"] == nil, "\(label): A's keys are gone")
                expect(!relaunched.isAccountBoundaryCleanupPending, "\(label): nothing is pending after the relaunch")
            }

            // A later successful retry clears the pending state and reopens
            // the gates.
            makeWritable(directory)
            backend.failRemoveKeys = []
            relaunched.retryAccountScrub()
            expect(backend.values["anthropicKey"] == nil && backend.values["groqKey"] == nil, "\(label): the retry removed A's keys")
            expect(!FileManager.default.fileExists(atPath: marker.path), "\(label): no file marker remains")
            expect(boundaryRecords(backend).isEmpty, "\(label): no Keychain boundary record remains")
            expect(!relaunched.isAccountBoundaryCleanupPending, "\(label): the cleanup retry is no longer offered")
            expectEqual(relaunched.setAIProviderKey(.groq, entry: groqKey), .saved(.groq), "\(label): B can save once the retry succeeded")
            expectEqual(relaunched.advisoryAIKey(.groq), groqKey, "\(label): …and the coach reads B's own key")
        }
    }
}

/// L286.5b: the Keychain record's own failures fail closed. An unreadable
/// record gates both steps as pending without running them (no wipe of the
/// current owner's key on a guess) until a retry can read it; a record that
/// cannot be removed keeps its step pending across a relaunch.
@MainActor
func testBoundaryRecordFailuresFailClosed() async {
    let group = TempAppGroup("record")
    defer { group.cleanUp() }
    let backend = MemorySecureBackend()
    let (store, directory) = makeStore("record", backend: backend, group: group)
    defer { makeWritable(directory); try? FileManager.default.removeItem(at: directory) }
    let recordAccount = NativeKeychainSecureSettingsStore.boundaryStepRecordAccount(.aiKeyWipe)
    store.scheduleBookingTestSeedSignedInOwner(subject: "user-a", binding: "bind-a")
    expectEqual(store.setAIProviderKey(.anthropic, entry: anthropicKey), .saved(.anthropic), "owner A saves Anthropic")

    // Unreadable at launch, absent once readable.
    backend.failRead = true
    let (unreadable, _) = makeStore("record", backend: backend, group: group, directory: directory)
    backend.failRead = false
    unreadable.scheduleBookingTestSeedSignedInOwner(subject: "user-a", binding: "bind-a")
    expect(unreadable.isAccountBoundaryCleanupPending, "L286.5b: an unreadable record gates as pending")
    expect(unreadable.advisoryAnthropicKey == nil, "L286.5b: …so the coach reads no client key")
    expect(unreadable.boundaryStepRecordFailureCount >= 1, "L286.5b: …and the read failure is counted")
    expect(backend.values["anthropicKey"] != nil, "L286.5b: the step did not run on a guess")
    unreadable.retryAccountScrub()
    expect(!unreadable.isAccountBoundaryCleanupPending, "L286.5b: a readable, absent record reopens the gates")
    expectEqual(unreadable.advisoryAnthropicKey, anthropicKey, "L286.5b: …with the owner's own key intact")

    // Unreadable at launch, present once readable: the step runs then.
    backend.values[recordAccount] = Data(#"{"schemaVersion":1}"#.utf8)
    backend.failRead = true
    let (recorded, _) = makeStore("record", backend: backend, group: group, directory: directory)
    backend.failRead = false
    recorded.retryAccountScrub()
    expect(backend.values["anthropicKey"] == nil, "L286.5b: a recorded step runs once its record can be read")
    expect(boundaryRecords(backend).isEmpty && !recorded.isAccountBoundaryCleanupPending, "L286.5b: …and its record is removed")

    // The step succeeds but its record cannot be removed.
    recorded.scheduleBookingTestSeedSignedInOwner(subject: "user-a", binding: "bind-a")
    recorded.scheduleBookingTestSeedIdentityActivator()
    expectEqual(recorded.setAIProviderKey(.anthropic, entry: anthropicKey), .saved(.anthropic), "owner A saves Anthropic again")
    backend.failRemoveKeys = [recordAccount]
    expect(makeReadOnly(directory), "sanity: the marker write can be made to fail")
    await recorded.useAnotherAccount(clearGoogleCredential: {})
    makeWritable(directory)
    expect(backend.values["anthropicKey"] == nil, "sanity: the wipe itself succeeded")
    expect(recorded.isAccountBoundaryCleanupPending, "L286.5b: a record that cannot be removed keeps the step pending")
    let (relaunched, _) = makeStore("record", backend: backend, group: group, directory: directory)
    expect(relaunched.isAccountBoundaryCleanupPending, "L286.5b: …across a relaunch")
    backend.failRemoveKeys = []
    relaunched.retryAccountScrub()
    expect(boundaryRecords(backend).isEmpty && !relaunched.isAccountBoundaryCleanupPending, "L286.5b: the retry removes it")
}

/// L286.4 (S2): a pending boundary step is reachable from the manual retry
/// on both of its branches, and sign-up's immediate session retries it before
/// binding the new owner.
@MainActor
func testPendingBoundaryStepsReachEveryRetry() async {
    let group = TempAppGroup("reach")
    defer { group.cleanUp() }
    let backend = MemorySecureBackend()
    let (store, directory) = makeStore("reach", backend: backend, group: group)
    defer { try? FileManager.default.removeItem(at: directory) }
    let storeURL = directory.appending(path: "store.json")
    let marker = storeURL.appendingPathExtension("ai-key-wipe-pending")

    func failSwitch(_ step: String) async {
        store.scheduleBookingTestSeedSignedInOwner(subject: "user-a", binding: "bind-a")
        store.scheduleBookingTestSeedIdentityActivator()
        backend.values["anthropicKey"] = Data(anthropicKey.utf8)
        backend.failRemoveKeys = ["anthropicKey"]
        await store.useAnotherAccount(clearGoogleCredential: {})
        expect(FileManager.default.fileExists(atPath: marker.path), "L286.4 \(step): sanity: the wipe is pending")
        expect(store.isAccountBoundaryCleanupPending, "L286.4 \(step): the cleanup retry is offered")
        backend.failRemoveKeys = []
    }

    // The retry while no account scrub is pending.
    await failSwitch("retry, no scrub pending")
    store.retryAccountScrub()
    expect(!FileManager.default.fileExists(atPath: marker.path), "L286.4 retry (no scrub pending): the step ran")
    expect(!store.isAccountBoundaryCleanupPending, "L286.4 retry (no scrub pending): the retry is no longer offered")

    // The retry while a sign-out scrub is also pending: finishing the scrub
    // runs the pending step too.
    await failSwitch("retry, scrub pending")
    do { try Canonical.SnapshotRepository(primaryURL: storeURL).beginAccountScrub(scope: .live) } catch {
        expect(false, "L286.4: could not stage a pending sign-out scrub: \(error)")
    }
    store.retryAccountScrub()
    expect(!store.isAccountScrubBlocked, "L286.4 retry (scrub pending): sanity: the scrub finished")
    expect(!FileManager.default.fileExists(atPath: marker.path), "L286.4 retry (scrub pending): the pending step ran too")
    expect(!store.isAccountBoundaryCleanupPending, "L286.4 retry (scrub pending): the retry is no longer offered")

    // Sign-up's immediate session retries before binding the new owner.
    await failSwitch("sign-up")
    store.testBindSignedUpOwner(subject: "user-b", binding: "bind-b", email: "b@example.test")
    expect(!FileManager.default.fileExists(atPath: marker.path), "L286.4 sign-up: the pre-bind retry cleared the marker")
    expect(backend.values["anthropicKey"] == nil, "L286.4 sign-up: …after removing A's key")
    expect(!store.isAccountBoundaryCleanupPending, "L286.4 sign-up: the retry is no longer offered")
    expectEqual(store.setAIProviderKey(.groq, entry: groqKey), .saved(.groq), "L286.4 sign-up: B can save")
}

/// L286.5a (S2): while the wipe is pending, Settings shows "Not set" for
/// both kinds — the same as a kind the previous owner never saved — and
/// offers no Remove, matching the closed change gate.
@MainActor
func testSavedStateHidesAPendingWipe() async {
    let group = TempAppGroup("saved-state")
    defer { group.cleanUp() }
    let backend = MemorySecureBackend()
    let (store, directory) = makeStore("saved-state", backend: backend, group: group)
    defer { try? FileManager.default.removeItem(at: directory) }
    store.scheduleBookingTestSeedSignedInOwner(subject: "user-a", binding: "bind-a")
    store.scheduleBookingTestSeedIdentityActivator()
    expectEqual(store.setAIProviderKey(.anthropic, entry: anthropicKey), .saved(.anthropic), "owner A saves Anthropic only")
    backend.failRemoveKeys = ["anthropicKey", "groqKey"]
    await store.useAnotherAccount(clearGoogleCredential: {})
    store.scheduleBookingTestSeedSignedInOwner(subject: "user-b", binding: "bind-b")
    expect(backend.values["anthropicKey"] != nil, "sanity: A's key is still in the Keychain")
    expect(!store.aiProviderKeyIsSaved(.anthropic), "L286.5a: A's key does not show as saved for B")
    expectEqual(store.aiProviderKeyState(.anthropic), .notSet, "L286.5a: the saved kind reads Not set while pending")
    expectEqual(store.aiProviderKeyState(.groq), .notSet, "L286.5a: …exactly like the kind A never saved")
    expect(!NativeAIProviderKeyPolicy.offersRemove(store.aiProviderKeyState(.anthropic)),
           "L286.5a: no Remove is offered while the change gate is closed")
    backend.failRemoveKeys = []
    store.retryAccountScrub()
    expectEqual(store.aiProviderKeyState(.anthropic), .notSet, "L286.5a: after the wipe the kind is really not set")
    expectEqual(store.setAIProviderKey(.anthropic, entry: anthropicKey), .saved(.anthropic), "B saves their own key")
    expectEqual(store.aiProviderKeyState(.anthropic), .saved, "L286.5a: B's own key reads Saved")
}

/// L205.e: the boundary wipe also removes the migrated legacy `providerKey`
/// and `geminiKey` fields, and a failure to remove one is counted and keeps
/// the step pending like the others.
@MainActor
func testBoundaryWipeClearsLegacyKeyFields() async {
    let legacy = ["providerKey": Data("legacy-provider-value".utf8), "geminiKey": Data("legacy-gemini-value".utf8)]
    let group = TempAppGroup("legacy")
    defer { group.cleanUp() }
    let backend = MemorySecureBackend()
    let (store, directory) = makeStore("legacy", backend: backend, group: group)
    defer { try? FileManager.default.removeItem(at: directory) }
    let marker = directory.appending(path: "store.json").appendingPathExtension("ai-key-wipe-pending")

    store.scheduleBookingTestSeedSignedInOwner(subject: "user-a", binding: "bind-a")
    store.scheduleBookingTestSeedIdentityActivator()
    backend.values.merge(legacy) { _, new in new }
    await store.useAnotherAccount(clearGoogleCredential: {})
    expect(backend.values["providerKey"] == nil && backend.values["geminiKey"] == nil, "L205.e: the account switch removes the legacy fields")

    store.scheduleBookingTestSeedSignedInOwner(subject: "user-a", binding: "bind-a")
    backend.values.merge(legacy) { _, new in new }
    await store.cancelPasswordRecovery()
    expectEqual(store.authenticationGateState, .signedOut, "sanity: cancelPasswordRecovery reached the recovery sign-out")
    expect(backend.values["providerKey"] == nil && backend.values["geminiKey"] == nil, "L205.e: a recovery exit removes the legacy fields")

    store.scheduleBookingTestSeedSignedInOwner(subject: "user-a", binding: "bind-a")
    store.scheduleBookingTestSeedIdentityActivator()
    backend.values.merge(legacy) { _, new in new }
    let failuresBefore = store.aiProviderKeyWipeFailureCount
    backend.failRemoveKeys = ["geminiKey"]
    await store.useAnotherAccount(clearGoogleCredential: {})
    expect(store.aiProviderKeyWipeFailureCount > failuresBefore, "L205.e: a legacy field that cannot be removed is counted")
    expect(FileManager.default.fileExists(atPath: marker.path), "L205.e: …and keeps the wipe pending")
    backend.failRemoveKeys = []
    store.retryAccountScrub()
    expect(backend.values["geminiKey"] == nil && !FileManager.default.fileExists(atPath: marker.path),
           "L205.e: the retry removes it and clears the marker")
}

// MARK: - 3c. Phase 12.00b.2-A review fix round 1

/// Review I1 (controller ruling: owner-tagged keys) and M2. The triple
/// failure: the file marker, the Keychain record and the wipe all fail, and
/// the process dies before any retry. Nothing durable could record the step,
/// so the relaunch finds nothing pending (the documented residual), but A's
/// keys carry A's tag: the next owner reads none of them and can save their
/// own.
@MainActor
func testTripleFailureLeavesKeysInertForTheNextOwner() async {
    let label = "I1 triple failure"
    let group = TempAppGroup("triple")
    defer { group.cleanUp() }
    let backend = MemorySecureBackend()
    let (store, directory) = makeStore("triple", backend: backend, group: group)
    defer { makeWritable(directory); try? FileManager.default.removeItem(at: directory) }
    store.scheduleBookingTestSeedSignedInOwner(subject: "user-a", binding: "bind-a")
    store.scheduleBookingTestSeedIdentityActivator()
    expectEqual(store.setAIProviderKey(.anthropic, entry: anthropicKey), .saved(.anthropic), "\(label): owner A saves Anthropic")
    expectEqual(store.setAIProviderKey(.groq, entry: groqKey), .saved(.groq), "\(label): owner A saves Groq")

    backend.failRemoveKeys = ["anthropicKey", "groqKey"]
    backend.failUpsert = true
    expect(makeReadOnly(directory), "\(label): sanity: the marker write can be made to fail")
    let recordFailuresBefore = store.boundaryStepRecordFailureCount
    await store.useAnotherAccount(clearGoogleCredential: {})
    expectEqual(store.authenticationGateState, .signedOut, "\(label): sanity: the switch reached its success path")
    // M2: the record write failed as well; the step is held in-process only.
    expect(store.boundaryStepRecordFailureCount > recordFailuresBefore, "M2: the record-write failure is counted")
    expect(boundaryRecords(backend).isEmpty, "M2: sanity: no Keychain record could be written")
    expect(store.isAccountBoundaryCleanupPending, "M2: in-process the step is still pending")
    store.scheduleBookingTestSeedSignedInOwner(subject: "user-b", binding: "bind-b")
    expect(store.advisoryAnthropicKey == nil && store.advisoryAIKey(.groq) == nil, "M2: in-process the coach reads no client key")
    expectEqual(store.setAIProviderKey(.groq, entry: groqKey), .rejected(.groq, .unavailable), "M2: in-process no key can be saved")

    // The process dies before any retry; the relaunch finds nothing pending.
    let (relaunched, _) = makeStore("triple", backend: backend, group: group, directory: directory)
    relaunched.scheduleBookingTestSeedSignedInOwner(subject: "user-b", binding: "bind-b")
    expect(!relaunched.isAccountBoundaryCleanupPending, "M2: the documented residual: after the relaunch nothing reads as pending")
    expect(backend.values["anthropicKey"] != nil && backend.values["groqKey"] != nil, "\(label): sanity: A's keys are still in the Keychain")
    expect(relaunched.advisoryAnthropicKey == nil && relaunched.advisoryAIKey(.groq) == nil, "\(label): B's coach reads none of A's keys")
    expectEqual(relaunched.coachProviderSummary.analyticsName, "backend", "\(label): …so B's coach uses the backend")
    expectEqual(relaunched.aiProviderKeyState(.anthropic), .notSet, "\(label): Settings shows Anthropic Not set")
    expectEqual(relaunched.aiProviderKeyState(.groq), .notSet, "\(label): Settings shows Groq Not set")
    expect(!relaunched.aiProviderKeyIsSaved(.anthropic) && !relaunched.aiProviderKeyIsSaved(.groq), "\(label): nothing shows as saved")
    backend.failUpsert = false
    expectEqual(relaunched.setAIProviderKey(.groq, entry: groqKey), .saved(.groq), "\(label): B can save their own key")
    expectEqual(relaunched.advisoryAIKey(.groq), groqKey, "\(label): …and B's coach reads it")
    expect(relaunched.advisoryAnthropicKey == nil, "\(label): A's Anthropic key stays inert")
}

/// Review I1: a key reads only for the owner it was saved for. A keeps
/// reading A's keys across a relaunch with no boundary crossed; another
/// owner, no owner, and an untagged item (an RN-era migrated key) read as
/// absent until the owner saves again.
@MainActor
func testKeysReadOnlyForTheirOwner() async {
    let group = TempAppGroup("owner-tag")
    defer { group.cleanUp() }
    let backend = MemorySecureBackend()
    let (store, directory) = makeStore("owner-tag", backend: backend, group: group)
    defer { try? FileManager.default.removeItem(at: directory) }
    store.scheduleBookingTestSeedSignedInOwner(subject: "user-a", binding: "bind-a")
    expectEqual(store.setAIProviderKey(.anthropic, entry: anthropicKey), .saved(.anthropic), "owner A saves Anthropic")
    expectEqual(store.setAIProviderKey(.groq, entry: groqKey), .saved(.groq), "owner A saves Groq")
    expect(!backend.allText.contains("bind-a") && !backend.allText.contains("user-a"),
           "I1: no raw binding or user id is stored with the key")

    // A relaunch with no boundary crossed: A still reads A's keys.
    let (relaunched, _) = makeStore("owner-tag", backend: backend, group: group, directory: directory)
    expect(relaunched.advisoryAnthropicKey == nil && relaunched.advisoryAIKey(.groq) == nil,
           "I1: before an owner is verified no key reads")
    relaunched.scheduleBookingTestSeedSignedInOwner(subject: "user-a", binding: "bind-a")
    expectEqual(relaunched.advisoryAnthropicKey, anthropicKey, "I1: after a relaunch A reads A's Anthropic key")
    expectEqual(relaunched.advisoryAIKey(.groq), groqKey, "I1: …and A's Groq key")
    expectEqual(relaunched.aiProviderKeyState(.anthropic), .saved, "I1: …and Settings shows it saved")

    // Another owner, with no boundary wipe at all: the items are inert.
    relaunched.scheduleBookingTestSeedSignedInOwner(subject: "user-b", binding: "bind-b")
    expect(relaunched.advisoryAnthropicKey == nil && relaunched.advisoryAIKey(.groq) == nil, "I1: another owner reads none of A's keys")
    expectEqual(relaunched.coachProviderSummary.analyticsName, "backend", "I1: …so their coach uses the backend")
    expectEqual(relaunched.aiProviderKeyState(.groq), .notSet, "I1: …and Settings shows Not set")
    expect(!relaunched.aiProviderKeyIsSaved(.anthropic), "I1: …and nothing saved")

    // An untagged item (an RN-era key the launch migration copied, or any
    // raw write) reads as absent until the owner saves again.
    relaunched.scheduleBookingTestSeedSignedInOwner(subject: "user-a", binding: "bind-a")
    backend.values["groqKey"] = Data(groqKey.utf8)
    backend.values["anthropicKey"] = Data("  \(anthropicKey)\n".utf8)
    expect(relaunched.advisoryAIKey(.groq) == nil && relaunched.advisoryAnthropicKey == nil, "I1: an untagged item reads as absent")
    expectEqual(relaunched.aiProviderKeyState(.groq), .notSet, "I1: …Not set in Settings")
    expectEqual(relaunched.setAIProviderKey(.groq, entry: groqKey), .saved(.groq), "I1: saving again tags it for the owner")
    expectEqual(relaunched.advisoryAIKey(.groq), groqKey, "I1: …and it reads again")
}

/// Review M7: deletion's Keychain clear removes the boundary-step records
/// with any backend, not only through the system Keychain's whole-service
/// delete; sign-out's clear keeps them.
func testDeletionClearRemovesBoundaryRecords() {
    let backend = MemorySecureBackend()
    let store = NativeKeychainSecureSettingsStore(backend: backend)
    let steps = Canonical.SnapshotRepository.BoundaryStep.allCases
    do {
        for step in steps { try store.recordBoundaryStep(step) }
        try store.clearAccountValues()
    } catch {
        expect(false, "M7: sign-out clear threw \(error)")
    }
    expectEqual(boundaryRecords(backend).count, steps.count, "M7: sign-out's clearAccountValues keeps the step records")
    do { try store.clearAllValues() } catch { expect(false, "M7: deletion clear threw \(error)") }
    expect(boundaryRecords(backend).isEmpty, "M7: deletion's clearAllValues removes every step record")

    // F6: the whole-service Keychain delete is verified by a read over the
    // account wipe's accounts (the real Keychain cannot be made to leave an
    // item behind, so the verification is exercised through its seam).
    let accounts = NativeKeychainSecureSettingsStore.clearAccountValueAccounts
    do {
        try NativeKeychainBackend.verifyAccountsRemoved(accounts, read: { _ in nil })
        expect(true, "F6: all accounts gone verifies")
    } catch { expect(false, "F6: a clean wipe threw \(error)") }
    for survivor in accounts {
        do {
            try NativeKeychainBackend.verifyAccountsRemoved(accounts, read: { $0 == survivor ? Data([1]) : nil })
            expect(false, "F6: a surviving \(survivor) item must fail verification")
        } catch NativeSecureSettingsStoreError.verificationFailed(let key) {
            expectEqual(key, survivor, "F6: verification names the surviving account")
        } catch { expect(false, "F6: wrong error for \(survivor): \(error)") }
    }
}

/// Review M1: scene activation re-reads a record that was unreadable at
/// launch (for example before first unlock), so the owner's gates reopen
/// without a tap, a sign-in or a relaunch.
@MainActor
func testActivationRereadsAnUnverifiedStep() async {
    let group = TempAppGroup("activation")
    defer { group.cleanUp() }
    let backend = MemorySecureBackend()
    let (store, directory) = makeStore("activation", backend: backend, group: group)
    defer { try? FileManager.default.removeItem(at: directory) }
    store.scheduleBookingTestSeedSignedInOwner(subject: "user-a", binding: "bind-a")
    expectEqual(store.setAIProviderKey(.anthropic, entry: anthropicKey), .saved(.anthropic), "owner A saves Anthropic")

    backend.failRead = true
    let (relaunched, _) = makeStore("activation", backend: backend, group: group, directory: directory)
    backend.failRead = false
    relaunched.scheduleBookingTestSeedSignedInOwner(subject: "user-a", binding: "bind-a")
    expect(relaunched.isAccountBoundaryCleanupPending, "M1: sanity: an unreadable record gates as pending")
    relaunched.retryAccountBoundaryCleanupOnActivation()
    expect(!relaunched.isAccountBoundaryCleanupPending, "M1: scene activation re-reads the record and reopens the gates")
    expectEqual(relaunched.advisoryAnthropicKey, anthropicKey, "M1: …with the owner's own key intact")
}

/// Review M1: a step still pending when a sign-out scrub succeeds is retried
/// right after it, so the sign-in screen shows no cleanup banner for data
/// the scrub already removed.
@MainActor
func testSignOutScrubFinishesAPendingStep() async {
    let group = TempAppGroup("scrub-step")
    defer { group.cleanUp() }
    let backend = MemorySecureBackend()
    let (store, directory) = makeStore("scrub-step", backend: backend, group: group)
    defer { try? FileManager.default.removeItem(at: directory) }
    let marker = directory.appending(path: "store.json").appendingPathExtension("ai-key-wipe-pending")
    store.scheduleBookingTestSeedSignedInOwner(subject: "user-a", binding: "bind-a")
    store.scheduleBookingTestSeedIdentityActivator()
    expectEqual(store.setAIProviderKey(.anthropic, entry: anthropicKey), .saved(.anthropic), "owner A saves Anthropic")
    backend.failRemoveKeys = ["anthropicKey"]
    await store.useAnotherAccount(clearGoogleCredential: {})
    expect(FileManager.default.fileExists(atPath: marker.path) && store.isAccountBoundaryCleanupPending, "M1: sanity: the wipe is pending")
    backend.failRemoveKeys = []

    store.scheduleBookingTestSeedSignedInOwner(subject: "user-a", binding: "bind-a")
    do { try await store.signOut(revokeRemote: false) } catch { expect(false, "M1: signOut threw \(error)") }
    expect(!FileManager.default.fileExists(atPath: marker.path), "M1: a successful sign-out scrub also finishes the pending step")
    expect(!store.isAccountBoundaryCleanupPending, "M1: …so the sign-in screen shows no cleanup banner")
}

// MARK: - 4. Redaction and storage

@MainActor
func testAnalyticsNeverCarriesAKey() async {
    let group = TempAppGroup("analytics")
    defer { group.cleanUp() }
    let backend = MemorySecureBackend()
    let adapter = FakeAnalyticsAdapter()
    var diagnostics: [NativeAnalyticsDiagnostic] = []
    let transport = NativeAnalyticsTransport(adapter: adapter, diagnostics: { diagnostics.append($0) }, catalogViolation: { _ in })
    let (store, directory) = makeStore("analytics", backend: backend, group: group, analytics: transport)
    defer { try? FileManager.default.removeItem(at: directory) }
    store.scheduleBookingTestSeedSignedInOwner(subject: "user-analytics", binding: "bind-analytics")
    expect(store.grantAIConsent(.ownKey(.anthropic), surface: .coach), "allow Anthropic (analytics)")
    expectEqual(store.setAIProviderKey(.anthropic, entry: anthropicKey), .saved(.anthropic), "save Anthropic (analytics)")
    expectEqual(store.setAIProviderKey(.groq, entry: groqKey), .saved(.groq), "save Groq (analytics)")
    seedOtherProviderKeys(into: backend, binding: "bind-analytics")

    // The real call site: ai_chat_sent carries the provider name only.
    adapter.calls = []
    _ = try? await store.sendCoachTurn(history: [NativeCoachMessage(role: .user, text: "Hi")], sourceIsInsightPrefill: false)
    if case .capture(let event, let properties)? = adapter.calls.last {
        expectEqual(event, "ai_chat_sent", "the coach send event is captured")
        expectEqual(properties["provider"], .string("anthropic"), "provider is the provider name only")
        expectEqual(Set(properties.keys), ["source", "provider"], "no other property rides along")
    } else {
        expect(false, "ai_chat_sent reached the adapter")
    }

    // Adversarial: the key in every slot a mistaken call site could use.
    for key in sampleKeys.map(\.key) + ["  \(anthropicKey)\n", "  \(xaiKey)\n"] {
        transport.track("ai_chat_sent", ["source": .string("organic"), "provider": .string(key)])
        transport.track("ai_chat_sent", ["source": .string("organic"), "provider": .string("anthropic"), "apiKey": .string(key)])
        transport.track("ai_chat_sent", ["source": .string("organic"), "provider": .string("anthropic"), "anthropicKey": .string(key), "groqKey": .string(key)])
        transport.track("ai_chat_sent", ["source": .string("organic"), "provider": .string("anthropic"), "tags": .strings([key])])
        transport.track("app_opened", ["context": .string("key \(key)")])
        transport.track(key, [:])
        transport.identify(key)
        transport.screen(key)
    }
    let observed = adapter.observed + "\n" + diagnostics.map(\.message).joined(separator: "\n")
    expectNoLeak(observed, "analytics adapter calls and diagnostics")
    for (provider, key) in sampleKeys {
        let label = provider.displayName
        expect(NativeAnalyticsPrivacyPolicy.screenNameRejection(key) != nil, "a \(label) key is not a valid screen name")
        expect(NativeAnalyticsPrivacyPolicy.identityRejection(key) != nil, "a \(label) key is not a valid distinct id")
        expectEqual(NativeAnalyticsDiagnostic.sanitizedName(key), "<redacted>", "a \(label) key is never echoed as a name")
    }
    expect(adapter.calls.contains { if case .capture("ai_chat_sent", _) = $0 { return true }; return false },
           "sanity: sanitized events still reached the adapter")
}

@MainActor
func testCrashPayloadsNeverCarryAKey() async {
    let group = TempAppGroup("crash")
    defer { group.cleanUp() }
    let backend = MemorySecureBackend()
    let adapter = FakeCrashAdapter()
    let reporter = NativeCrashReporter(adapter: adapter)
    let (store, directory) = makeStore("crash", backend: backend, group: group, crashReporting: reporter)
    defer { try? FileManager.default.removeItem(at: directory) }
    store.scheduleBookingTestSeedSignedInOwner(subject: "user-crash", binding: "bind-crash")
    _ = store.setAIProviderKey(.anthropic, entry: anthropicKey)
    _ = store.setAIProviderKey(.groq, entry: groqKey)
    seedOtherProviderKeys(into: backend, binding: "bind-crash")

    // The key in a non-Error value, in the context, and in an Error's text.
    for key in sampleKeys.map(\.key) {
        store.reportError(["code": "401", "message": "invalid x-api-key: \(key)"], context: [
            "context": "coach send failed for \(key)",
            "operation": key,
            "anthropicKey": key,
            "groqKey": key,
            "apiKey": key,
        ])
        store.reportError(key, context: ["context": "settings-ai"])
        store.reportError(NSError(domain: "Coach", code: 401, userInfo: [
            NSLocalizedDescriptionKey: "Provider rejected Bearer \(key)",
            NSDebugDescriptionErrorKey: "request failed key=\(key)",
        ]), context: ["context": "coach", "rawError": ["message": key, "hint": "check \(key)"]])
    }
    reporter.waitUntilIdle()
    expectEqual(adapter.reports.count, 3 * sampleKeys.count, "every report reached the adapter")

    let redaction = NativeErrorRedaction.standard
    var everything = ""
    for report in adapter.reports {
        everything += "\(report.title ?? "") \(canonicalJSON(report.extras)) \(report.fingerprint)\n"
        // What the SDK's `beforeSend` sees: the adapter's event mapping of the
        // captured error, plus SDK breadcrumbs and a request with headers.
        let ns = report.error as NSError
        var event = NativeCrashEventPayload()
        event.message = report.title
        event.exceptions = [.init(type: ns.domain, value: "\(ns.localizedDescription) \(ns.userInfo[NSDebugDescriptionErrorKey] ?? "")",
                                  mechanismDescription: nil, mechanismData: ["apiKey": anthropicKey])]
        event.extras = report.extras
        event.tags = ["provider": "anthropic", "groqKey": groqKey]
        event.contexts = ["app": ["anthropicKey": anthropicKey, "note": "sent \(groqKey)"],
                          "providers": Dictionary(uniqueKeysWithValues: sampleKeys.map { ("\($0.provider.rawValue)Key", $0.key) })]
        event.breadcrumbs = [NativeCrashBreadcrumbPayload(category: "http", type: "http",
                                                          message: "POST https://api.anthropic.com/v1/messages x-api-key: \(anthropicKey)",
                                                          data: ["headers": ["x-api-key": anthropicKey], "value": groqKey])]
        event.request = .init(url: "https://api.groq.com/openai/v1/chat/completions?key=\(groqKey)", method: "POST",
                              headers: ["Authorization": "Bearer \(groqKey)", "x-api-key": anthropicKey],
                              cookies: nil, queryString: "key=\(groqKey)", fragment: nil, bodySize: 10)
        let redacted = redaction.redactEvent(event)
        everything += canonicalJSON(redacted.jsonObject) + "\n"
    }
    expectNoLeak(everything, "crash reports and redacted crash events")
    expect(everything.contains("[Filtered]"), "sanity: redaction replaced the keys")
}

@MainActor
func testKeysNeverReachDefaultsAppGroupWidgetOrFiles() async {
    let group = TempAppGroup("storage")
    defer { group.cleanUp() }
    let backend = MemorySecureBackend()
    let (store, directory) = makeStore("storage", backend: backend, group: group)
    defer { try? FileManager.default.removeItem(at: directory) }
    store.installWidgetMirror(group.mirror())
    store.scheduleBookingTestSeedSignedInOwner(subject: "user-storage", binding: "bind-storage")
    await settle()
    expectEqual(store.setAIProviderKey(.anthropic, entry: anthropicKey), .saved(.anthropic), "save Anthropic (storage)")
    expectEqual(store.setAIProviderKey(.groq, entry: groqKey), .saved(.groq), "save Groq (storage)")
    seedOtherProviderKeys(into: backend, binding: "bind-storage")
    store.save()
    _ = store.refreshWidgetMirror(force: true)
    await settle()
    expect(group.defaults.string(forKey: WidgetAppGroup.snapshotKey) != nil, "sanity: the widget snapshot was written")
    expectNoLeak(group.defaults.string(forKey: WidgetAppGroup.snapshotKey) ?? "", "widget snapshot")
    expectNoLeak(group.everything, "App Group suite")
    expectNoLeak("\(UserDefaults.standard.dictionaryRepresentation())", "UserDefaults.standard")
    if let live = UserDefaults(suiteName: WidgetAppGroup.suiteName) {
        expectNoLeak("\(live.dictionaryRepresentation())", "the real App Group suite (read only)")
    }
    expect(FileManager.default.fileExists(atPath: directory.appending(path: "store.json").path), "sanity: the business file exists")
    expectNoLeak(filesText(in: directory), "business-data files")
    expectNoLeak(store.recordedDiagnostics.joined(separator: "\n"), "AppStore diagnostics")
    expectNoLeak("\(store.settings)", "BusinessSettings projection")
    for (provider, key) in sampleKeys {
        expect(NativeAIProviderKeyOwnerTag.open(backend.values[provider.secureAccount], binding: "bind-storage") == key,
               "the \(provider.displayName) key lives only in the secure store")
    }
}

// MARK: - 5. Source checks

/// The body of the first function declared by `marker`, brace-matched to its
/// end (fix round 1, M6: replaces a fixed 4,000-character window).
func functionBody(_ text: String, _ marker: String) -> String? {
    guard let start = text.range(of: marker) else { return nil }
    // Skip the parameter list (a default argument may hold a closure).
    var bodySearch = start.upperBound
    if marker.hasSuffix("(") {
        var parens = 1
        while bodySearch < text.endIndex, parens > 0 {
            if text[bodySearch] == "(" { parens += 1 }
            if text[bodySearch] == ")" { parens -= 1 }
            bodySearch = text.index(after: bodySearch)
        }
    }
    guard let open = text[bodySearch...].firstIndex(of: "{") else { return nil }
    var depth = 0
    var index = open
    while index < text.endIndex {
        switch text[index] {
        case "{": depth += 1
        case "}":
            depth -= 1
            if depth == 0 { return String(text[start.lowerBound...index]) }
        default: break
        }
        index = text.index(after: index)
    }
    return nil
}

func testSources(root: URL) {
    func source(_ path: String) -> String {
        (try? String(contentsOf: root.appending(path: path), encoding: .utf8)) ?? ""
    }
    let policy = source("native/TradeReadyNative/NativeAIProviderKeyPolicy.swift")
    let storeExtension = source("native/TradeReadyNative/NativeAIProviderKeyStore.swift")
    let settings = source("native/TradeReadyNative/SettingsView.swift")
    let appStore = source("native/TradeReadyNative/AppStore.swift")
    expect(!policy.isEmpty && !storeExtension.isEmpty && !settings.isEmpty && !appStore.isEmpty, "sources readable")

    // No logging, defaults, or telemetry in the key files.
    let ownerTag = source("native/TradeReadyNative/NativeAIProviderKeyOwnerTag.swift")
    expect(!ownerTag.isEmpty, "owner-tag source readable")
    for (name, text) in [("policy", policy), ("store", storeExtension), ("owner tag", ownerTag)] {
        for banned in ["print(", "NSLog", "Logger(", "os_log", "UserDefaults", "AppStorage", "reportError", "track(", "SecItem"] {
            expect(!text.contains(banned), "\(name) file does not use \(banned)")
        }
    }
    expect(!policy.contains("import SwiftUI") && !policy.contains("import Security"), "policy is Foundation-only")

    // The page: SecureField only, no key in @AppStorage/defaults, no log.
    if let start = settings.range(of: "struct AISettings: View"),
       let end = settings.range(of: "struct NotificationSettings: View", range: start.upperBound..<settings.endIndex) {
        let page = String(settings[start.lowerBound..<end.lowerBound])
        expect(page.contains("SecureField("), "key entry uses SecureField")
        expect(!page.contains("TextField("), "no plain TextField on the AI page")
        for banned in ["AppStorage", "UserDefaults", "print(", "Logger(", "reportError", "store.settings", "SceneStorage", ".textContentType(.password"] {
            expect(!page.contains(banned), "AI page does not use \(banned)")
        }
        expect(page.contains("NativeAIProviderKeyPolicy.introHint") && page.contains("NativeAIProviderKeyPolicy.storageNote"),
               "the page renders the policy's RN copy")
        expect(page.contains("store.setAIProviderKey(") && page.contains("store.clearAIProviderKey("), "the page saves and removes through AppStore")
    } else {
        expect(false, "AISettings page found")
    }

    // Every account-scrub site uses the injected secure store (the same one
    // the keys are written to), never a fresh default.
    for marker in ["func signOut(", "func deleteAccount(", "func retryAccountScrub(", "func useAnotherAccount(",
                   "func updateRecoveredPassword(", "func cancelPasswordRecovery(", "func dismissInvalidPasswordRecovery("] {
        guard let body = functionBody(appStore, marker) else { expect(false, "\(marker) found"); continue }
        expect(body.count > 200 && body.hasSuffix("}"), "\(marker) body scanned to its end")
        expect(!body.contains("NativeKeychainSecureSettingsStore()"), "\(marker) uses the injected secure store")
    }
    // Fix round 1 (M1): no AppStore path builds its own secure store.
    expect(!appStore.contains("NativeKeychainSecureSettingsStore()"), "AppStore never constructs its own secure store")
    // Fix round 1 (I1): the switch wipes before its first await and after its last.
    if let body = functionBody(appStore, "func useAnotherAccount(") {
        let wipe = "wipeAIProviderKeysForAccountBoundary()"
        let first = body.range(of: wipe)
        let last = body.range(of: wipe, options: .backwards)
        let clear = body.range(of: "await activator.clearSession()")
        let logOut = body.range(of: "await subscriptionService.logOut()")
        if let first, let last, let clear, let logOut {
            expect(first.lowerBound < clear.lowerBound, "switch wipes keys before the first await")
            expect(last.lowerBound > logOut.upperBound, "switch wipes keys after the last await")
        } else {
            expect(false, "switch wipe and awaits found")
        }
        expect(body.contains("accountSwitchInFlight = true"), "switch closes the key gate")
    }
    if let gate = functionBody(appStore, "private var canChangeAIProviderKeys") {
        expect(gate.contains("!accountSwitchInFlight"), "the key gate is closed during an account switch")
    }
    if let recovery = functionBody(appStore, "private func applyRecoverySignedOutState(") {
        expect(recovery.contains("wipeAIProviderKeysForAccountBoundary()"), "recovery sign-out wipes keys")
    }
    for marker in ["func updateRecoveredPassword(", "func cancelPasswordRecovery("] {
        expect(functionBody(appStore, marker)?.contains("applyRecoverySignedOutState()") == true, "\(marker) ends in the recovery sign-out")
    }
    expect(appStore.contains("case .live: try secureSettingsStore.clearAccountValues()"), "launch recovery / retry wipe via the injected store")
    expect(appStore.contains("performLocalAccountScrub(sessionStore: secureSettingsStore, scope: .live)"), "sign-out scrub uses the injected store")
    expect(appStore.contains("performLocalAccountScrub(sessionStore: secureSettingsStore, scope: .all)"), "deletion scrub uses the injected store")
    expect(appStore.contains("secureSettingsStore.readAIKey(provider: provider, ownerBinding: verifiedAccountBinding)")
           && appStore.contains("secureSettingsStore.readAIProviderSelection(ownerBinding: verifiedAccountBinding)"),
           "the coach reads the keys through the same store, for the verified owner (review I1)")

    // Phase 12.00b.2-A.
    // L286.4: the non-blocking retry banner is driven by the boundary-step
    // flag and runs `retryAccountScrub`.
    let rootView = source("native/TradeReadyNative/RootView.swift")
    let banner = source("native/TradeReadyNative/NativeAccountCleanupBanner.swift")
    expect(rootView.contains("NativeAccountCleanupBanner()"), "L286.4: RootView shows the account-cleanup banner")
    expect(banner.contains("store.isAccountBoundaryCleanupPending"), "L286.4: the banner is gated on the pending boundary steps")
    expect(banner.contains("store.retryAccountScrub()") && banner.contains("Try cleanup again"), "L286.4: the banner's button runs the retry")
    // L286.4: sign-up's immediate session binds through the same pre-bind retry.
    if let signUp = functionBody(appStore, "func signUp(") {
        expect(signUp.contains("bindInteractiveOwner("), "L286.4: signUp binds through bindInteractiveOwner")
        expect(!signUp.contains("applyAuthenticatedIdentityOutcome("), "L286.4: signUp never binds directly")
    } else {
        expect(false, "signUp found")
    }
    expect(functionBody(appStore, "private func finishInteractiveSignIn(")?.contains("bindInteractiveOwner(") == true,
           "L286.4: interactive sign-in binds through bindInteractiveOwner")
    if let bind = functionBody(appStore, "private func bindInteractiveOwner("),
       let retry = bind.range(of: "retryPendingBoundarySteps()"),
       let apply = bind.range(of: "applyAuthenticatedIdentityOutcome(") {
        expect(retry.lowerBound < apply.lowerBound, "L286.4: the pending steps are retried before the owner is bound")
    } else {
        expect(false, "L286.4: bindInteractiveOwner retries, then binds")
    }
    // L286.5a: the saved state is gated like the advisory reads.
    expect(functionBody(appStore, "func aiProviderKeyState(")?.contains("isBoundaryStepPending(.aiKeyWipe)") == true,
           "L286.5a: aiProviderKeyState is gated on the pending wipe")
    // L205.g: the key rows never read the Keychain in `body`.
    if let start = settings.range(of: "private struct AIProviderKeySection: View"),
       let body = settings.range(of: "var body: some View", range: start.upperBound..<settings.endIndex),
       let end = settings.range(of: "private func save()", range: body.upperBound..<settings.endIndex) {
        let rowBody = String(settings[body.lowerBound..<end.lowerBound])
        expect(!rowBody.contains("store.aiProviderKeyState("), "L205.g: the key row's body does no Keychain read")
        expect(settings[start.lowerBound..<end.lowerBound].contains(".onChange(of: store.isAccountBoundaryCleanupPending)"),
               "L205.g: the cached state refreshes when a boundary step changes")
    } else {
        expect(false, "AIProviderKeySection found")
    }
    // L286.3: the stale claim about the switch is gone.
    expect(!appStore.contains("`useAnotherAccount` does not hold"), "L286.3: no stale comment about the switch's operation flag")

    // Review fix round 1.
    // M1: every scene activation retries the pending boundary steps, which
    // re-reads a record that was unreadable at launch.
    let app = source("native/TradeReadyNative/TradeReadyNativeApp.swift")
    if let active = app.range(of: "case .active:"),
       let background = app.range(of: "case .background:", range: active.upperBound..<app.endIndex) {
        expect(app[active.upperBound..<background.lowerBound].contains("store.retryAccountBoundaryCleanupOnActivation()"),
               "M1: scene activation retries the pending boundary steps")
    } else {
        expect(false, "M1: the scene activation branch found")
    }
    // M3 (L286.7): each session-rejected catch tears down through
    // `applyRejectedSessionState()` and nothing else. (Phase 12 12.00b.2-G
    // fix round 1, R31: the catches live in the check's shared completion.)
    expect(functionBody(appStore, "func activateMigratedAuthenticatedIdentity(")?.contains("await completeIdentityActivation(") == true,
           "M3: the launch/activation identity check ends in its shared completion")
    if let activation = functionBody(appStore, "private func completeIdentityActivation(") {
        for error in ["rejectedSession", "malformedStoredSession", "missingAccessToken", "missingRefreshToken"] {
            guard let caught = activation.range(of: "catch NativeAuthenticatedIdentityError.\(error) {"),
                  let close = activation.range(of: "}", range: caught.upperBound..<activation.endIndex)
            else { expect(false, "M3: the \(error) catch found"); continue }
            let handler = activation[caught.upperBound..<close.lowerBound].trimmingCharacters(in: .whitespacesAndNewlines)
            expectEqual(handler, "applyRejectedSessionState()", "M3: the \(error) catch runs applyRejectedSessionState() only")
        }
    } else {
        expect(false, "M3: completeIdentityActivation found")
    }
}

// MARK: - AI data-sharing consent (consent spec §2, §3.2, §3.3)

let consentT0 = Date(timeIntervalSince1970: 1_800_000_000)
let consentT1 = Date(timeIntervalSince1970: 1_800_000_500)

func testConsentRules() {
    typealias C = NativeAIConsent
    expectEqual(C.currentVersion, 1, "consent version is 1")
    expectEqual(NativeAIRecipient.tradeReadyAI.storageID, "tradeready_ai", "TradeReady AI storage id")
    expectEqual(NativeAIRecipient.ownKey(.deepseek).storageID, "deepseek", "own-key storage id is the provider raw value")
    for provider in NativeAIProvider.allCases {
        expectEqual(NativeAIRecipient(storageID: provider.rawValue), .ownKey(provider), "\(provider.rawValue) storage id round-trips")
    }
    expectEqual(NativeAIRecipient(storageID: "tradeready_ai"), .tradeReadyAI, "tradeready_ai storage id round-trips")
    expectEqual(NativeAIRecipient(storageID: "gemini"), nil, "an unknown storage id names no recipient")
    expectEqual(NativeAIRecipient.tradeReadyAI.displayName, "TradeReady AI", "TradeReady AI display name")
    expectEqual(NativeAIRecipient.ownKey(.kimi).displayName, "Moonshot (Kimi)", "own-key display name is the provider's")
    for provider in NativeAIProvider.allCases {
        expectEqual(NativeAIRecipient.ownKey(provider).receivesReceiptsAndPricebook, provider == .anthropic, "\(provider.rawValue) receipts/pricebook only for Anthropic")
    }
    expect(NativeAIRecipient.tradeReadyAI.receivesReceiptsAndPricebook, "TradeReady AI receives receipts and pricebook")
    for (feature, raw) in [(NativeAIFeature.coach, "coach"), (.coachFallback, "coach_fallback"), (.campaign, "campaign"), (.receipt, "receipt"), (.pricebook, "pricebook")] {
        expectEqual(feature.rawValue, raw, "feature raw value \(raw)")
    }

    // Grant, withdraw, isGranted.
    expect(!C.isGranted(.tradeReadyAI, in: nil), "no record is not granted")
    var record = C.granting(.tradeReadyAI, at: consentT0, to: nil)
    expectEqual(record.version, 1, "a new record is at the current version")
    expectEqual(record.granted, ["tradeready_ai": consentT0], "granting stores the storage id and date")
    expect(C.isGranted(.tradeReadyAI, in: record), "granted after granting")
    expect(!C.isGranted(.ownKey(.openai), in: record), "another recipient is not granted")
    record = C.granting(.ownKey(.openai), at: consentT1, to: record)
    expect(C.isGranted(.tradeReadyAI, in: record) && C.isGranted(.ownKey(.openai), in: record), "grants accumulate")
    record = C.granting(.tradeReadyAI, at: consentT1, to: record)
    expectEqual(record.granted["tradeready_ai"], consentT1, "re-granting refreshes the date")
    let withdrawn = C.withdrawing(.tradeReadyAI, from: record)
    expect(!C.isGranted(.tradeReadyAI, in: withdrawn), "withdrawn is not granted")
    expect(C.isGranted(.ownKey(.openai), in: withdrawn), "withdrawing one leaves the others")
    expectEqual(C.withdrawing(.ownKey(.openai), from: withdrawn), nil, "withdrawing the last grant leaves no record")
    expectEqual(C.withdrawing(.tradeReadyAI, from: nil), nil, "withdrawing from no record is nil")
    expectEqual(C.withdrawing(.ownKey(.xai), from: record), record, "withdrawing a recipient that was never granted changes nothing")

    // Version mismatch reads as not granted and is not revived.
    let stale = NativeAIConsentRecord(version: 0, granted: ["tradeready_ai": consentT0, "openai": consentT0])
    let future = NativeAIConsentRecord(version: 2, granted: ["tradeready_ai": consentT0])
    expect(!C.isGranted(.tradeReadyAI, in: stale), "a stale record is not granted for TradeReady AI")
    expect(!C.isGranted(.ownKey(.openai), in: stale), "a stale record is not granted for an own key")
    expect(!C.isGranted(.tradeReadyAI, in: future), "a record from a later version is not granted")
    expectEqual(C.grants(in: stale).count, 0, "a stale record lists no grants")
    let regranted = C.granting(.ownKey(.groq), at: consentT1, to: stale)
    expectEqual(regranted, NativeAIConsentRecord(version: 1, granted: ["groq": consentT1]), "granting over a stale record starts fresh at the current version")
    expect(!C.isGranted(.ownKey(.openai), in: regranted), "…without reviving the stale grants")
    expectEqual(C.withdrawing(.tradeReadyAI, from: stale), nil, "withdrawing from a stale record leaves no record")
    expectEqual(C.clearingOwnKeyGrants(from: stale), nil, "clearing own-key grants of a stale record leaves no record")

    // grants(in:): known recipients only, oldest first.
    let mixed = NativeAIConsentRecord(version: 1, granted: [
        "kimi": consentT1, "tradeready_ai": consentT0, "mystery-ai": consentT0, "gemini": consentT0,
    ])
    let listed = C.grants(in: mixed)
    expectEqual(listed.map(\.recipient), [.tradeReadyAI, .ownKey(.kimi)], "unknown storage ids are ignored, known ones sorted by date")
    expectEqual(listed.map(\.date), [consentT0, consentT1], "grants carry their dates")
    expectEqual(C.grants(in: nil).count, 0, "no record lists no grants")

    // Remove all keys: own-key grants go, TradeReady AI stays.
    var all = C.granting(.tradeReadyAI, at: consentT0, to: nil)
    for provider in NativeAIProvider.allCases { all = C.granting(.ownKey(provider), at: consentT1, to: all) }
    let cleared = C.clearingOwnKeyGrants(from: all)
    expectEqual(cleared?.granted, ["tradeready_ai": consentT0], "clearingOwnKeyGrants keeps tradeready_ai and its date")
    expectEqual(cleared?.version, 1, "…at the same version")
    expectEqual(C.clearingOwnKeyGrants(from: C.granting(.ownKey(.groq), at: consentT0, to: nil)), nil, "only own-key grants -> no record")
    expectEqual(C.clearingOwnKeyGrants(from: nil), nil, "no record -> no record")
}

func testConsentStore() {
    let owner = "bind-consent"
    let backend = MemorySecureBackend()
    let store = NativeKeychainSecureSettingsStore(backend: backend)
    expectEqual(store.readAIConsent(ownerBinding: owner), nil, "empty store reads nil")

    let record = NativeAIConsent.granting(.ownKey(.deepseek), at: consentT0, to: NativeAIConsent.granting(.tradeReadyAI, at: consentT1, to: nil))
    do { try store.saveAIConsent(record, ownerBinding: owner) } catch { expect(false, "save consent: \(error)") }
    expectEqual(store.readAIConsent(ownerBinding: owner), record, "the record round-trips for its owner")
    expectEqual(store.readAIConsent(ownerBinding: "bind-other"), nil, "another owner's record reads nil")
    expectEqual(store.readAIConsent(ownerBinding: nil), nil, "no verified owner reads nil")
    expectEqual(store.readAIConsent(ownerBinding: ""), nil, "an empty owner reads nil")
    if let data = backend.values["aiConsent"] {
        expect(!String(decoding: data, as: UTF8.self).contains(owner), "the item never holds the owner binding")
    } else {
        expect(false, "aiConsent item exists after save")
    }

    // A second save replaces the first; other accounts are untouched.
    do {
        try store.saveAIKey(groqKey, provider: .groq, ownerBinding: owner)
        try store.saveAIProviderSelection(.groq, ownerBinding: owner)
        try store.saveAIConsent(NativeAIConsent.withdrawing(.tradeReadyAI, from: record)!, ownerBinding: owner)
    } catch { expect(false, "second consent save: \(error)") }
    expectEqual(store.readAIConsent(ownerBinding: owner)?.granted, ["deepseek": consentT0], "a later save replaces the record")
    expectEqual(store.readAIKey(provider: .groq, ownerBinding: owner), groqKey, "saving consent leaves keys untouched")
    expectEqual(store.readAIProviderSelection(ownerBinding: owner), .groq, "saving consent leaves the selection untouched")

    // A version-mismatched record reads back as stored, and is not granted.
    do { try store.saveAIConsent(NativeAIConsentRecord(version: 99, granted: ["tradeready_ai": consentT0]), ownerBinding: owner) } catch { expect(false, "save v99: \(error)") }
    let readBack = store.readAIConsent(ownerBinding: owner)
    expectEqual(readBack?.version, 99, "a record of another version reads as stored")
    expect(!NativeAIConsent.isGranted(.tradeReadyAI, in: readBack), "…and is not granted")

    // Corrupt, untagged and wrong-shape items read nil.
    backend.values["aiConsent"] = Data("not json at all".utf8)
    expectEqual(store.readAIConsent(ownerBinding: owner), nil, "corrupt bytes read nil")
    backend.values["aiConsent"] = Data(#"{"version":1,"granted":{"tradeready_ai":0}}"#.utf8)
    expectEqual(store.readAIConsent(ownerBinding: owner), nil, "an untagged record reads nil")
    backend.values["aiConsent"] = sealedItem("{not valid json", binding: owner)
    expectEqual(store.readAIConsent(ownerBinding: owner), nil, "a tagged item with corrupt JSON reads nil")
    backend.values["aiConsent"] = sealedItem(#"{"version":"one"}"#, binding: owner)
    expectEqual(store.readAIConsent(ownerBinding: owner), nil, "a tagged item with the wrong shape reads nil")
    backend.values["aiConsent"] = sealedItem("", binding: owner)
    expectEqual(store.readAIConsent(ownerBinding: owner), nil, "an empty tagged item reads nil")

    // readAIConsentState tells absent from unreadable (fail-closed withdrawal).
    backend.values["aiConsent"] = nil
    expectEqual(store.readAIConsentState(ownerBinding: owner), .absent, "state: no item is absent")
    expectEqual(store.readAIConsentState(ownerBinding: nil), .absent, "state: no verified owner is absent")
    do { try store.saveAIConsent(record, ownerBinding: owner) } catch { expect(false, "state save: \(error)") }
    expectEqual(store.readAIConsentState(ownerBinding: owner), .record(record), "state: a readable record")
    backend.failRead = true
    expectEqual(store.readAIConsentState(ownerBinding: owner), .unreadable, "state: a Keychain read error is unreadable")
    expectEqual(store.readAIConsent(ownerBinding: owner), nil, "…and the nil-returning read still reads nil")
    backend.failRead = false
    backend.values["aiConsent"] = Data("not json at all".utf8)
    expectEqual(store.readAIConsentState(ownerBinding: owner), .unreadable, "state: corrupt bytes are unreadable")
    backend.values["aiConsent"] = Data(#"{"version":1,"granted":{"tradeready_ai":0}}"#.utf8)
    expectEqual(store.readAIConsentState(ownerBinding: owner), .unreadable, "state: an untagged record is unreadable")
    backend.values["aiConsent"] = sealedItem("{not valid json", binding: owner)
    expectEqual(store.readAIConsentState(ownerBinding: owner), .unreadable, "state: a tagged item with corrupt JSON is unreadable")
    backend.values["aiConsent"] = sealedItem(#"{"version":"one"}"#, binding: owner)
    expectEqual(store.readAIConsentState(ownerBinding: owner), .unreadable, "state: a tagged item with the wrong shape is unreadable")

    // clearAIConsent removes only the consent item.
    do {
        try store.saveAIConsent(record, ownerBinding: owner)
        try store.clearAIConsent()
    } catch { expect(false, "clear consent: \(error)") }
    expect(backend.values["aiConsent"] == nil, "clearAIConsent removes the item")
    expectEqual(store.readAIKey(provider: .groq, ownerBinding: owner), groqKey, "clearing consent leaves keys")

    // An unverified write throws.
    let flaky = MemorySecureBackend()
    flaky.corruptReads = true
    var threw = false
    do { try NativeKeychainSecureSettingsStore(backend: flaky).saveAIConsent(record, ownerBinding: owner) } catch { threw = true }
    expect(threw, "an unverified consent write throws")

    // Remove all keys is a key operation: the app layer clears own-key grants
    // with clearingOwnKeyGrants; the store call itself leaves the record.
    do {
        try store.saveAIConsent(record, ownerBinding: owner)
        try store.clearAllAIProviderKeys()
    } catch { expect(false, "remove all with consent: \(error)") }
    expectEqual(store.readAIConsent(ownerBinding: owner), record, "clearAllAIProviderKeys leaves the consent record to the caller")
}

func testConsentCopy() {
    do {
        typealias P = NativeAIProviderKeyPolicy
        expectEqual(P.dataSharingSectionTitle, "AI DATA SHARING", "data sharing: section title")
        expectEqual(P.dataSharingEmptyState, "You haven't allowed any AI service yet. You'll be asked before anything is sent.", "data sharing: empty state")
        expectEqual(P.withdrawButtonTitle, "Withdraw", "data sharing: button title")
        expectEqual(P.withdrawFailed, "Permission could not be withdrawn. Try again.", "data sharing: failure line")
        expectEqual(P.privacyConsentSentence, "You're asked before anything is first sent to each AI service.", "data sharing: PRIVACY sentence")
        expectEqual(P.withdrawAccessibilityLabel(recipientName: "Anthropic (Claude)"), "Withdraw permission for Anthropic (Claude)", "data sharing: a11y label")
        expectEqual(P.withdrawConfirmationTitle(recipientName: "TradeReady AI"), "Withdraw permission for TradeReady AI?", "data sharing: confirmation title")
        expectEqual(P.withdrawConfirmationMessage(recipientName: "TradeReady AI"), "Nothing more is sent to TradeReady AI until you allow it again.", "data sharing: confirmation message")
        let date = Date(timeIntervalSince1970: 1_760_000_000)
        expectEqual(P.allowedLine(on: date), "Allowed \(date.formatted(date: .abbreviated, time: .omitted))", "data sharing: Allowed {date}")
        expect(P.allowedLine(on: date).hasPrefix("Allowed "), "data sharing: Allowed prefix")
        expect(!P.privacyText(for: .backend).contains(P.privacyConsentSentence), "data sharing: pinned privacy text unchanged")
    }
    typealias C = NativeAIConsent
    let tr = NativeAIRecipient.tradeReadyAI
    let ant = NativeAIRecipient.ownKey(.anthropic)

    expectEqual(C.title(for: tr), "Send to TradeReady AI?", "title: TradeReady AI")
    expectEqual(C.title(for: ant), "Send to Anthropic (Claude)?", "title: own key")
    expectEqual(C.title(for: .ownKey(.openrouter)), "Send to OpenRouter (many models)?", "title: provider display name")

    expectEqual(C.contextLine(feature: .coach, recipient: tr), "To answer this question, the coach needs to send it to TradeReady AI.", "context: coach")
    expectEqual(C.contextLine(feature: .coachFallback, recipient: tr), "This question needs TradeReady AI.", "context: coach fallback")
    expectEqual(C.contextLine(feature: .campaign, recipient: tr), "To draft this campaign, TradeReady needs to send it to TradeReady AI.", "context: campaign")
    expectEqual(C.contextLine(feature: .receipt, recipient: ant), "To read this receipt, TradeReady needs to send it to Anthropic (Claude).", "context: receipt")
    expectEqual(C.contextLine(feature: .pricebook, recipient: ant), "To suggest a price, TradeReady needs to send it to Anthropic (Claude).", "context: pricebook")
    expectEqual(C.contextLine(feature: .coach, recipient: .ownKey(.kimi)), "To answer this question, the coach needs to send it to Moonshot (Kimi).", "context: names the recipient")

    let coachLine = "Coach: your messages and a summary of your business: revenue, invoices, active jobs, and your top customers' names and balances."
    let campaignLine = "Campaigns: the campaign brief you write."
    let receiptLine = "Receipt scan: the receipt photo."
    let pricebookLine = "Pricebook: the item's name and details."
    for recipient in [tr, ant] {
        expectEqual(C.whatsSentItems(for: recipient), [coachLine, campaignLine, receiptLine, pricebookLine], "what's sent (all four): \(recipient.storageID)")
    }
    for provider in NativeAIProvider.allCases where provider != .anthropic {
        expectEqual(C.whatsSentItems(for: .ownKey(provider)), [coachLine, campaignLine], "what's sent (no receipt or pricebook): \(provider.rawValue)")
    }

    expectEqual(
        C.whoReceives(for: tr),
        "TradeReady's AI service. It sends your request to Groq, an AI provider, to generate the answer. TradeReady's privacy policy applies.",
        "who receives: TradeReady AI"
    )
    expectEqual(
        C.whoReceives(for: .ownKey(.openai)),
        "OpenAI (ChatGPT), using the API key you saved, directly from this iPhone. OpenAI (ChatGPT)'s terms and privacy policy apply.",
        "who receives: OpenAI has no data-location notice"
    )
    expectEqual(
        C.whoReceives(for: .ownKey(.deepseek)),
        "DeepSeek, using the API key you saved, directly from this iPhone. DeepSeek's terms and privacy policy apply. DeepSeek's privacy policy says it collects, processes and stores personal data in the People's Republic of China.",
        "who receives: DeepSeek includes its China notice"
    )
    expectEqual(
        C.whoReceives(for: .ownKey(.kimi)),
        "Moonshot (Kimi), using the API key you saved, directly from this iPhone. Moonshot (Kimi)'s terms and privacy policy apply. Moonshot's Kimi privacy policy says your data may be stored on servers outside your country.",
        "who receives: Kimi includes its data-location notice"
    )
    for provider in NativeAIProvider.allCases {
        let text = C.whoReceives(for: .ownKey(provider))
        if let notice = provider.dataLocationNotice {
            expect(text.hasSuffix(notice), "\(provider.rawValue): the data-location notice ends the text")
        } else {
            expect(text.hasSuffix("terms and privacy policy apply."), "\(provider.rawValue): no notice appended")
        }
    }
    expect(!C.whoReceives(for: tr).contains("China") && !C.whoReceives(for: tr).contains("outside your country"), "TradeReady AI copy names no data location")

    expectEqual(C.footer, "Nothing is sent until you tap Allow. You can withdraw this anytime in Settings › AI Assistant.", "footer")
    expectEqual(C.allowAccessibilityLabel(for: tr), "Allow sending to TradeReady AI", "allow label: TradeReady AI")
    expectEqual(C.allowAccessibilityLabel(for: .ownKey(.xai)), "Allow sending to xAI (Grok)", "allow label: own key")
}

// MARK: - Main

@main
struct AIProviderKeyTests {
    @MainActor
    static func main() async {
        let root = CommandLine.arguments.count > 1
            ? URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
            : URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true)
        testCopy()
        testTrimAndValidation()
        testMessagesNeverEchoTheEntry()
        testMaskedDisplay()
        testStoredValueRule()
        testApplyOutcome()
        testPrecedence()
        testSecureStore()
        testOwnerWipe()
        testProviderValidation()
        testPerProviderKeyStore()
        testPickerAndPrivacyCopy()
        testProviderSelection()
        testRemoveAll()
        testWipeListAgreement()
        testConsentRules()
        testConsentStore()
        testConsentCopy()
        await testBoundariesClearEveryProviderAccount()
        await testAppStoreWiring()
        await testAppStoreOwnerWipe()
        await testAppStoreAccountSwitchWipesKeys()
        await testAppStoreRecoveryExitWipesKeys()
        await testAppStoreBoundaryWipeFailureFailsClosed()
        await testAIKeyWipeSurvivesDoubleFailureAndRelaunch()
        await testBoundaryRecordFailuresFailClosed()
        await testPendingBoundaryStepsReachEveryRetry()
        await testSavedStateHidesAPendingWipe()
        await testBoundaryWipeClearsLegacyKeyFields()
        await testTripleFailureLeavesKeysInertForTheNextOwner()
        await testKeysReadOnlyForTheirOwner()
        testDeletionClearRemovesBoundaryRecords()
        await testActivationRereadsAnUnverifiedStep()
        await testSignOutScrubFinishesAPendingStep()
        await testAnalyticsNeverCarriesAKey()
        await testCrashPayloadsNeverCarryAKey()
        await testKeysNeverReachDefaultsAppGroupWidgetOrFiles()
        testSources(root: root)
        if failures > 0 {
            print("ai-provider-key tests: \(failures) of \(checks) checks FAILED")
            exit(1)
        }
        print("ai-provider-key tests: \(checks)/\(checks) checks passed")
    }
}
