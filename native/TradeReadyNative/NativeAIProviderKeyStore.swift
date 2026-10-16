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
    /// The key saved by `ownerBinding`, trimmed; nil when absent, empty,
    /// unreadable, untagged or another owner's. The coach reads through this,
    /// so any of those routes to the backend.
    func readAIProviderKey(_ kind: NativeAIProviderKeyKind, ownerBinding: String?) -> String? {
        NativeAIProviderKeyOwnerTag.open(try? backend.read(key: kind.secureAccount), binding: ownerBinding)
    }

    /// The status row's view of the key: a read error is `.unreadable`, never
    /// "Not set" (fix round 1, M5); an untagged item or another owner's is
    /// "Not set", exactly like no item.
    func aiProviderKeyState(_ kind: NativeAIProviderKeyKind, ownerBinding: String?) -> NativeAIProviderKeyPolicy.SavedState {
        do {
            let data = try backend.read(key: kind.secureAccount)
            return NativeAIProviderKeyOwnerTag.open(data, binding: ownerBinding) == nil ? .notSet : .saved
        } catch {
            return .unreadable
        }
    }

    /// Contract §11 save: a verified upsert of the key sealed with its
    /// owner's tag, one Keychain item in one write.
    func saveAIProviderKey(_ key: String, kind: NativeAIProviderKeyKind, ownerBinding: String) throws {
        let data = try NativeAIProviderKeyOwnerTag.seal(key, binding: ownerBinding)
        try backend.upsert(data, key: kind.secureAccount)
        guard try backend.read(key: kind.secureAccount) == data else {
            throw NativeSecureSettingsStoreError.verificationFailed(key: kind.secureAccount)
        }
    }

    /// Contract §11 clear: a verified remove of the account.
    func clearAIProviderKey(_ kind: NativeAIProviderKeyKind) throws {
        try backend.remove(key: kind.secureAccount)
        guard try backend.read(key: kind.secureAccount) == nil else {
            throw NativeSecureSettingsStoreError.verificationFailed(key: kind.secureAccount)
        }
    }

    /// Phase 12 (L205.e): every account an AI provider credential can occupy —
    /// the two keys above plus the migrated legacy `providerKey` and
    /// `geminiKey` fields. Nothing reads the legacy fields after migration,
    /// but they are credentials, so the switch/recovery-exit boundary wipe
    /// removes them too (sign-out and deletion already do, through
    /// `clearAccountValues`).
    ///
    /// Own-key providers (spec §3.2): every catalog provider's account plus
    /// the owner-bound selection (`aiProviderSelectionAccount`, defined in LegacyMigrationCoordinator.swift
    /// beside `clearAccountValueAccounts`) join the set.
    static let accountBoundaryAIKeyAccounts = NativeAIProvider.allCases.map(\.secureAccount)
        + [aiProviderSelectionAccount, "providerKey", "geminiKey"]

    /// A verified remove of one of `accountBoundaryAIKeyAccounts`.
    func clearAccountBoundaryAIKey(account: String) throws {
        try backend.remove(key: account)
        guard try backend.read(key: account) == nil else {
            throw NativeSecureSettingsStoreError.verificationFailed(key: account)
        }
    }

    // MARK: Own-key providers (spec §3.2): per-provider keys and the selection

    /// The key saved by `ownerBinding` for `provider`, trimmed; nil when
    /// absent, empty, unreadable, untagged or another owner's.
    func readAIKey(provider: NativeAIProvider, ownerBinding: String?) -> String? {
        NativeAIProviderKeyOwnerTag.open(try? backend.read(key: provider.secureAccount), binding: ownerBinding)
    }

    /// `aiProviderKeyState` for any catalog provider.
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

    private func verifiedUpsert(_ data: Data, account: String) throws {
        try backend.upsert(data, key: account)
        guard try backend.read(key: account) == data else {
            throw NativeSecureSettingsStoreError.verificationFailed(key: account)
        }
    }
}
