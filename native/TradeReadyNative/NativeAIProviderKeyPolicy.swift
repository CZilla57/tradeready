import Foundation

// Task 11.15 (contract §11, C19): the Foundation-only policy for Settings ›
// AI Assistant "Advanced" key entry (RN `screens/SettingsAIScreen.tsx`).
// Copy, trim and shape validation, the save/clear outcome, the masked saved
// state, and the default provider selection live here; the view only renders them and
// `AppStore` only applies them to the existing secure store
// (`NativeAIProviderKeyStore.swift`). Nothing here logs, persists or reports.

/// What a save or remove did, for the page's feedback line. Messages name
/// the provider's display name only and never echo the entry.
enum NativeAIKeyChange: Equatable, Sendable {
    case saved(NativeAIProvider)
    case cleared(NativeAIProvider)
    case rejected(NativeAIProvider, NativeAIProviderKeyPolicy.Rejection)
    case failed(NativeAIProvider, removing: Bool)

    var message: String {
        switch self {
        case .saved(let provider):
            return "\(NativeAIProviderKeyPolicy.label(for: provider)) saved."
        case .cleared(let provider):
            return "\(NativeAIProviderKeyPolicy.label(for: provider)) removed."
        case .rejected(let provider, let rejection):
            return rejection.message(forProvider: provider)
        case .failed(let provider, let removing):
            let label = NativeAIProviderKeyPolicy.label(for: provider)
            return removing
                ? "The \(label) could not be removed from this device. Try again."
                : "The \(label) could not be saved securely on this device. Try again."
        }
    }

    var isError: Bool {
        switch self {
        case .saved, .cleared: return false
        case .rejected, .failed: return true
        }
    }

    /// A completed save or remove empties the field so the key does not stay
    /// in view state; a refused or failed one keeps it for correction.
    var clearsEntry: Bool { !isError }
}

enum NativeAIProviderKeyPolicy {
    // MARK: RN copy (verbatim)

    static let introHint = "AI features work automatically via our cloud service. Toggle Advanced to use your own API keys instead."
    static let advancedTitle = "Advanced"
    static let advancedAccessibilityLabel = "Advanced AI settings"
    static let storageNote = "Stored only on your device. Never share this key."

    // MARK: Native copy

    static let saveButtonTitle = "Save key"
    static let removeButtonTitle = "Remove key"

    // MARK: Provider picker and privacy copy (coach spec 2026-10-16 §3.5, §6.2)

    static let providerPickerTitle = "Your provider"
    static let providerPickerAccessibilityLabel = "Your AI provider"
    static let noProviderTitle = "None"
    static let keySavedSuffix = "Key saved"
    static let removeAllKeysTitle = "Remove all keys"
    static let removeAllKeysAccessibilityLabel = "Remove all AI provider keys"
    static let removeAllKeysConfirmationTitle = "Remove all AI keys?"
    static let removeAllKeysConfirmationMessage = "Every saved AI provider key is deleted from this device and the provider selection is reset to None. This cannot be undone."
    static let removeAllKeysDone = "All AI keys removed."
    static let removeAllKeysFailed = "The AI keys could not all be removed from this device. Try again."
    static let providerChangeFailed = "The provider could not be changed. Try again."
    static let credentialsNeverInBusinessFileNote = "Secure provider credentials are never written to the local business-data file."

    // MARK: AI DATA SHARING copy (consent spec 2026-10-16 §4.4)

    static let dataSharingSectionTitle = "AI DATA SHARING"
    static let dataSharingEmptyState = "You haven't allowed any AI service yet. You'll be asked before anything is sent."
    static let withdrawButtonTitle = "Withdraw"
    static let withdrawFailed = "Permission could not be withdrawn. Try again."
    /// Shown after the PRIVACY route paragraph (its own line, so the pinned
    /// `privacyText(for:)` copy is unchanged).
    static let privacyConsentSentence = "You're asked before anything is first sent to each AI service."

    /// "Allowed Oct 16, 2026" (the date in the device's locale).
    static func allowedLine(on date: Date) -> String {
        "Allowed \(date.formatted(date: .abbreviated, time: .omitted))"
    }

    static func withdrawAccessibilityLabel(recipientName name: String) -> String {
        "Withdraw permission for \(name)"
    }

    static func withdrawConfirmationTitle(recipientName name: String) -> String {
        "Withdraw permission for \(name)?"
    }

    static func withdrawConfirmationMessage(recipientName name: String) -> String {
        "Nothing more is sent to \(name) until you allow it again."
    }

    /// A picker option: "OpenAI (ChatGPT) — Key saved" when a key is saved.
    static func providerOptionLabel(_ provider: NativeAIProvider, keySaved: Bool) -> String {
        keySaved ? "\(provider.displayName) — \(keySavedSuffix)" : provider.displayName
    }

    /// Where the coach's next message goes, for the PRIVACY copy.
    enum PrivacyRoute: Equatable, Sendable {
        case ownProvider(NativeAIProvider)
        case onDevice
        case backend
        /// The backend route while a selected provider has no saved key: the
        /// PROVIDER row names the unkeyed provider, so "the provider above"
        /// would read as that provider. Names TradeReady AI explicitly.
        case backendNamed
    }

    /// The privacy route for a coach summary: the on-device text when the
    /// route is on-device, and TradeReady AI named explicitly (never "the
    /// provider above") when a selected provider has no key and the backend
    /// answers.
    static func privacyRoute(for summary: NativeCoachProviderSummary) -> PrivacyRoute {
        switch summary.provider {
        case .ownKey(let own): return .ownProvider(own)
        case .onDevice: return .onDevice
        case .backend: return summary.selectedWithoutKey == nil ? .backend : .backendNamed
        }
    }

    private static let businessSummary = "a summary of your business data (revenue, outstanding and overdue invoices, active jobs, top customers, tax estimate)"

    /// §6.2: the privacy paragraph for the route. The backend text is the
    /// pre-existing copy.
    static func privacyText(for route: PrivacyRoute) -> String {
        switch route {
        case .ownProvider(let provider):
            let base = "Each coach message includes \(businessSummary) so the coach can answer questions about your business. It is sent to \(provider.displayName) under your own account with them, and their terms and data-handling policies apply."
            guard let notice = provider.dataLocationNotice else { return base }
            return "\(base) \(notice)"
        case .onDevice:
            return "Simple requests are answered on your iPhone and your business summary stays on it. Pricing, tax, math and longer questions, and anything the on-device model can't answer, are sent to TradeReady AI with the same summary."
        case .backend:
            return "Each coach message includes \(businessSummary) so the coach can answer questions about your business. It is sent to the provider above."
        case .backendNamed:
            return "Each coach message includes \(businessSummary) so the coach can answer questions about your business. It is sent to TradeReady AI, not to the provider you selected, because that provider has no saved key."
        }
    }

    // MARK: Validation

    /// Whole-key length bounds, prefix included. Real keys are 56 (Groq) and
    /// about 108 (Anthropic) characters; the bounds only catch a truncated or
    /// wrong paste.
    static let minimumLength = 20
    static let maximumLength = 512
    /// The characters `NativeErrorRedaction.secretPrefixPattern` consumes after
    /// a credential prefix. A key limited to them is redacted whole, never
    /// with a surviving tail.
    static let allowedCharacters = CharacterSet(
        charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_-"
    )

    enum Rejection: Equatable, Sendable {
        case wrongPrefix
        case invalidCharacters
        case wrongLength
        /// Signed out, or an account boundary (sign-out, deletion, scrub,
        /// account switch) is in progress or its AI-key wipe is still pending:
        /// keys are owner-bound and cannot change then.
        case unavailable

        /// The message for a catalog provider. Names the provider's display
        /// name and its accepted prefixes (and any it refuses); never the entry.
        func message(forProvider provider: NativeAIProvider) -> String {
            let label = NativeAIProviderKeyPolicy.label(for: provider)
            switch self {
            case .wrongPrefix:
                let accepted = provider.acceptedPrefixes.joined(separator: " or ")
                let refused = provider.rejectedPrefixes.isEmpty
                    ? ""
                    : " (not \(provider.rejectedPrefixes.joined(separator: " or ")), which belong to another provider)"
                return "That doesn't look like a \(label). \(provider.displayName) keys start with \(accepted)\(refused)."
            case .invalidCharacters:
                return "API keys contain only letters, numbers, - and _. Check for extra spaces or characters and try again."
            case .wrongLength:
                return "That doesn't look like a complete \(label). Paste the whole key and try again."
            case .unavailable:
                return "Sign in to change your AI keys."
            }
        }
    }

    enum Outcome: Equatable, Sendable {
        case store(String)
        case clear
        case rejected(Rejection)
    }

    /// The entry with surrounding whitespace and newlines removed.
    static func normalized(_ entry: String) -> String {
        entry.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Save is offered only when something other than whitespace is typed.
    /// The field never shows the saved key, so an empty field is not a
    /// deletion; removing a key is the explicit Remove action.
    static func canSubmit(_ entry: String) -> Bool {
        !normalized(entry).isEmpty
    }

    /// Save: a well-formed key is stored trimmed; an empty trimmed entry is a
    /// clear (contract §11); anything else is refused. Nothing changes while
    /// `canChange` is false. The shape rules (trim, 20-512, `[A-Za-z0-9_-]`) are shared; the prefix rule is
    /// the provider's `acceptedPrefixes` minus its `rejectedPrefixes`.
    static func outcome(for entry: String, provider: NativeAIProvider, canChange: Bool = true) -> Outcome {
        guard canChange else { return .rejected(.unavailable) }
        let key = normalized(entry)
        if key.isEmpty { return .clear }
        if let rejection = rejection(forKey: key, provider: provider) { return .rejected(rejection) }
        return .store(key)
    }

    /// The first rule a trimmed, non-empty key breaks for `provider`, in the
    /// order prefix, characters, length; nil when it is well formed.
    static func rejection(forKey key: String, provider: NativeAIProvider) -> Rejection? {
        guard provider.acceptedPrefixes.contains(where: key.hasPrefix),
              !provider.rejectedPrefixes.contains(where: key.hasPrefix)
        else { return .wrongPrefix }
        guard key.unicodeScalars.allSatisfy(allowedCharacters.contains) else { return .invalidCharacters }
        guard (minimumLength...maximumLength).contains(key.count) else { return .wrongLength }
        return nil
    }

    /// "OpenAI (ChatGPT) API key": the status title and message subject for a
    /// catalog provider.
    static func label(for provider: NativeAIProvider) -> String { "\(provider.displayName) API key" }

    /// The explicit Remove action.
    static func clearOutcome(canChange: Bool) -> Outcome {
        canChange ? .clear : .rejected(.unavailable)
    }

    /// Applies `outcome` through the secure store's `save`/`clear` and maps
    /// the result. Store errors are reduced to `.failed`; their text (which
    /// names only the Keychain account) is not surfaced.
    static func apply(
        _ outcome: Outcome,
        provider: NativeAIProvider,
        save: (String) throws -> Void,
        clear: () throws -> Void
    ) -> NativeAIKeyChange {
        switch outcome {
        case .rejected(let rejection):
            return .rejected(provider, rejection)
        case .store(let key):
            do { try save(key) } catch { return .failed(provider, removing: false) }
            return .saved(provider)
        case .clear:
            do { try clear() } catch { return .failed(provider, removing: true) }
            return .cleared(provider)
        }
    }

    // MARK: Provider selection

    /// The selection when none is stored: Anthropic if its key is saved, else
    /// Groq if its key is saved, else None. This reproduces the precedence
    /// RN-era migrated keys had (spec §3.2).
    static func defaultSelection(hasAnthropicKey: Bool, hasGroqKey: Bool) -> NativeAIProvider? {
        if hasAnthropicKey { return .anthropic }
        if hasGroqKey { return .groq }
        return nil
    }

    /// The stored text of a selection: the provider's raw value, or empty for
    /// None.
    static func selectionText(_ selection: NativeAIProvider?) -> String { selection?.rawValue ?? "" }

    /// Parses stored selection text. `.some(nil)` is an explicit None (empty
    /// text); outer nil is text that names no catalog provider (treated as
    /// unset by the store).
    static func parseSelection(_ text: String) -> NativeAIProvider?? {
        let trimmed = normalized(text)
        if trimmed.isEmpty { return .some(nil) }
        guard let provider = NativeAIProvider(rawValue: trimmed) else { return nil }
        return .some(provider)
    }

    // MARK: Reading and display

    /// The key a Keychain item holds: UTF-8, trimmed, nil when empty. The
    /// same rule the coach used for migrated keys before 11.15.
    static func storedKey(from data: Data?) -> String? {
        guard let data, let value = String(data: data, encoding: .utf8) else { return nil }
        let trimmed = normalized(value)
        return trimmed.isEmpty ? nil : trimmed
    }

    /// Masked display. RN has no masked format (its secure field redisplays
    /// the saved value as dots), so native shows the provider name and
    /// "Saved" — no character of the key, not even the last four.
    static func statusTitle(for provider: NativeAIProvider) -> String { label(for: provider) }

    static func savedStatus(isSaved: Bool) -> String { isSaved ? "Saved" : "Not set" }

    /// Task 11.15 fix round 1 (M5): what the status row can say about a saved
    /// key. A Keychain read that throws (for example before first unlock) is
    /// `.unreadable`, not "Not set" — the page must not claim no key exists
    /// when one may. The coach still treats an unreadable key as absent and
    /// takes the backend path (it never guesses).
    enum SavedState: Equatable {
        case saved
        case notSet
        case unreadable
    }

    static func savedState(read: () throws -> Data?) -> SavedState {
        do {
            return storedKey(from: try read()) == nil ? .notSet : .saved
        } catch {
            return .unreadable
        }
    }

    static func savedStatus(_ state: SavedState) -> String {
        switch state {
        case .saved: savedStatus(isSaved: true)
        case .notSet: savedStatus(isSaved: false)
        case .unreadable: "Unavailable"
        }
    }

    /// Remove is offered whenever a key may exist, including an unreadable one.
    static func offersRemove(_ state: SavedState) -> Bool { state != .notSet }
}
