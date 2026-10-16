import Foundation

// Task 11.15 (contract §11, C19): user-entered AI provider keys go through the
// existing secure store — the same `NativeKeychainSecureSettingsStore` backing
// and accounts (`anthropicKey`, `groqKey`) that migrated keys use — so they
// share its Keychain attributes (`AfterFirstUnlockThisDeviceOnly`) and its
// owner wipe (`clearAccountValues` / `clearAllValues`). No second Keychain
// wrapper exists. Policy lives in `NativeAIProviderKeyPolicy`.
//
// Phase 12 (L286.5b review I1): each item holds the key with the tag of the
// owner who saved it (`NativeAIProviderKeyOwnerTag`), and reads return it
// only for that owner.
extension NativeKeychainSecureSettingsStore {
    /// Phase 12 (L205.e): every account an AI provider credential can occupy —
    /// every catalog provider's key plus the migrated legacy `providerKey` and
    /// `geminiKey` fields. Nothing reads the legacy fields after migration,
    /// but they are credentials, so the switch/recovery-exit boundary wipe
    /// removes them too (sign-out and deletion already do, through
    /// `clearAccountValues`).
    ///
    /// Own-key providers (spec §3.2): every catalog provider's account plus
    /// the owner-bound selection (`aiProviderSelectionAccount`, defined in LegacyMigrationCoordinator.swift
    /// beside `clearAccountValueAccounts`) and the owner-bound AI data-sharing
    /// consent record (`aiConsentAccount`, same file) join the set.
    static let accountBoundaryAIKeyAccounts = NativeAIProvider.allCases.map(\.secureAccount)
        + [aiProviderSelectionAccount, aiConsentAccount, "providerKey", "geminiKey"]

    /// A verified remove of one of `accountBoundaryAIKeyAccounts`.
    func clearAccountBoundaryAIKey(account: String) throws {
        try backend.remove(key: account)
        guard try backend.read(key: account) == nil else {
            throw NativeSecureSettingsStoreError.verificationFailed(key: account)
        }
    }

    // MARK: Own-key providers (spec §3.2): per-provider keys and the selection

    /// The key saved by `ownerBinding` for `provider`, trimmed; nil when
    /// absent, empty, unreadable, untagged or another owner's. The coach reads
    /// through this, so any of those moves its route past the own provider.
    func readAIKey(provider: NativeAIProvider, ownerBinding: String?) -> String? {
        NativeAIProviderKeyOwnerTag.open(try? backend.read(key: provider.secureAccount), binding: ownerBinding)
    }

    /// The status row's view of the key: a read error is `.unreadable`, never
    /// "Not set" (fix round 1, M5); an untagged item or another owner's is
    /// "Not set", exactly like no item.
    func aiKeyState(provider: NativeAIProvider, ownerBinding: String?) -> NativeAIProviderKeyPolicy.SavedState {
        do {
            let data = try backend.read(key: provider.secureAccount)
            return NativeAIProviderKeyOwnerTag.open(data, binding: ownerBinding) == nil ? .notSet : .saved
        } catch {
            return .unreadable
        }
    }

    /// A verified upsert of `key` sealed with its owner's tag, under the
    /// provider's own account (other providers' keys are untouched).
    func saveAIKey(_ key: String, provider: NativeAIProvider, ownerBinding: String) throws {
        try verifiedUpsert(try NativeAIProviderKeyOwnerTag.seal(key, binding: ownerBinding), account: provider.secureAccount)
    }

    /// A verified remove of only this provider's key.
    func clearAIKey(provider: NativeAIProvider) throws {
        try clearAccountBoundaryAIKey(account: provider.secureAccount)
    }

    /// "Remove all": a verified remove of every provider's key and the
    /// selection. Every account is attempted even when one fails; the first
    /// failure is rethrown.
    func clearAllAIProviderKeys() throws {
        var firstFailure: Error?
        for account in NativeAIProvider.allCases.map(\.secureAccount) + [Self.aiProviderSelectionAccount] {
            do { try clearAccountBoundaryAIKey(account: account) } catch { firstFailure = firstFailure ?? error }
        }
        if let firstFailure { throw firstFailure }
    }

    /// The selection as `ownerBinding` stored it: `.some(.some(p))` a provider,
    /// `.some(nil)` an explicit None, outer nil when nothing readable is stored
    /// (no item, a read error, untagged, another owner's, or text naming no
    /// catalog provider).
    func storedAIProviderSelection(ownerBinding: String?) -> NativeAIProvider?? {
        guard let text = NativeAIProviderKeyOwnerTag.openValue(
            try? backend.read(key: Self.aiProviderSelectionAccount), binding: ownerBinding
        ) else { return nil }
        return NativeAIProviderKeyPolicy.parseSelection(text)
    }

    /// The effective selection for `ownerBinding`: the stored one (nil = None)
    /// or, when unset, the default from the saved keys (Anthropic, else Groq,
    /// else None).
    func readAIProviderSelection(ownerBinding: String?) -> NativeAIProvider? {
        if let stored = storedAIProviderSelection(ownerBinding: ownerBinding) { return stored }
        return NativeAIProviderKeyPolicy.defaultSelection(
            hasAnthropicKey: readAIKey(provider: .anthropic, ownerBinding: ownerBinding) != nil,
            hasGroqKey: readAIKey(provider: .groq, ownerBinding: ownerBinding) != nil
        )
    }

    /// A verified upsert of the selection (nil = an explicit None) sealed with
    /// its owner's tag. Keys are untouched.
    func saveAIProviderSelection(_ selection: NativeAIProvider?, ownerBinding: String) throws {
        try verifiedUpsert(
            try NativeAIProviderKeyOwnerTag.seal(NativeAIProviderKeyPolicy.selectionText(selection), binding: ownerBinding),
            account: Self.aiProviderSelectionAccount
        )
    }

    /// A verified remove of the selection, so the default applies again.
    func clearAIProviderSelection() throws {
        try clearAccountBoundaryAIKey(account: Self.aiProviderSelectionAccount)
    }

    // MARK: AI data-sharing consent (consent spec §2.3)

    /// The consent record `ownerBinding` saved; nil when absent, unreadable,
    /// corrupt, untagged or another owner's. A record of another version is
    /// returned as stored; `NativeAIConsent.isGranted` reads it as no consent.
    func readAIConsent(ownerBinding: String?) -> NativeAIConsentRecord? {
        if case .record(let record) = readAIConsentState(ownerBinding: ownerBinding) { return record }
        return nil
    }

    /// Like `readAIConsent`, but tells "nothing stored" from "something is
    /// stored that this owner cannot read" so a withdrawal can fail closed
    /// (consent spec §2.3). `.absent`: no item (or no verified owner).
    /// `.unreadable`: the Keychain read threw, or an item exists that is
    /// corrupt, untagged, malformed, another owner's, or has undecodable JSON.
    func readAIConsentState(ownerBinding: String?) -> NativeAIConsentReadState {
        guard let ownerBinding, !ownerBinding.isEmpty else { return .absent }
        let data: Data?
        do { data = try backend.read(key: Self.aiConsentAccount) } catch { return .unreadable }
        guard let data else { return .absent }
        guard let text = NativeAIProviderKeyOwnerTag.openValue(data, binding: ownerBinding),
              let record = try? JSONDecoder().decode(NativeAIConsentRecord.self, from: Data(text.utf8))
        else { return .unreadable }
        return .record(record)
    }

    /// A verified upsert of `record` (JSON, sealed with its owner's tag).
    func saveAIConsent(_ record: NativeAIConsentRecord, ownerBinding: String) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let text = String(decoding: try encoder.encode(record), as: UTF8.self)
        try verifiedUpsert(
            try NativeAIProviderKeyOwnerTag.seal(text, binding: ownerBinding),
            account: Self.aiConsentAccount
        )
    }

    /// A verified remove of the consent record.
    func clearAIConsent() throws {
        try clearAccountBoundaryAIKey(account: Self.aiConsentAccount)
    }

    private func verifiedUpsert(_ data: Data, account: String) throws {
        try backend.upsert(data, key: account)
        guard try backend.read(key: account) == data else {
            throw NativeSecureSettingsStoreError.verificationFailed(key: account)
        }
    }
}

/// What the Keychain holds for an owner's consent record (consent spec §2.3).
/// `.unreadable` is distinct from `.absent` so withdrawal fails closed.
enum NativeAIConsentReadState: Equatable {
    case absent
    case record(NativeAIConsentRecord)
    case unreadable
}
