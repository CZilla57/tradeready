import Foundation

// AI data-sharing consent core (App Review 5.1.2(i)). Spec:
// docs/superpowers/specs/2026-10-16-ai-data-sharing-consent-design.md
// §2 (recipients and the consent record), §3.2/§3.3 (sheet copy), §11 (version
// log: bump `currentVersion` only when what is sent or who receives it
// changes materially, and record why there).
//
// Foundation only, so the host-test runners compile it with no UI or Keychain.
// The record is persisted by `NativeKeychainSecureSettingsStore` (owner-tagged,
// account `aiConsent`); this file holds the pure rules and every string the
// consent sheet shows, so tests can pin the copy.

/// Who receives the owner's content when an AI feature runs (spec §2.1).
enum NativeAIRecipient: Hashable, Sendable {
    /// TradeReady's Worker routes (Groq behind them).
    case tradeReadyAI
    /// The owner's own key, straight from the device.
    case ownKey(NativeAIProvider)

    static let tradeReadyAIStorageID = "tradeready_ai"

    /// The key in `NativeAIConsentRecord.granted`.
    var storageID: String {
        switch self {
        case .tradeReadyAI: return Self.tradeReadyAIStorageID
        case .ownKey(let provider): return provider.rawValue
        }
    }

    /// The recipient a stored id names; nil for an id this build does not know.
    init?(storageID: String) {
        if storageID == Self.tradeReadyAIStorageID {
            self = .tradeReadyAI
        } else if let provider = NativeAIProvider(rawValue: storageID) {
            self = .ownKey(provider)
        } else {
            return nil
        }
    }

    /// "TradeReady AI" or the provider's display name.
    var displayName: String {
        switch self {
        case .tradeReadyAI: return "TradeReady AI"
        case .ownKey(let provider): return provider.displayName
        }
    }

    /// Receipt photos and pricebook items are only ever sent to TradeReady AI
    /// or Anthropic (spec §2.2), so only those two recipients' sheets list them.
    var receivesReceiptsAndPricebook: Bool {
        switch self {
        case .tradeReadyAI, .ownKey(.anthropic): return true
        case .ownKey: return false
        }
    }
}

/// The action that opened a consent sheet (spec §3.3). Raw values are the
/// analytics `surface` strings.
enum NativeAIFeature: String, Sendable {
    case coach
    case coachFallback = "coach_fallback"
    case campaign
    case receipt
    case pricebook
}

/// The owner's consent, as stored (spec §2.3).
struct NativeAIConsentRecord: Codable, Equatable, Sendable {
    /// `NativeAIConsent.currentVersion` when granted.
    var version: Int
    /// `NativeAIRecipient.storageID` -> when Allow was tapped.
    var granted: [String: Date]
}

enum NativeAIConsent {
    static let currentVersion = 1

    // MARK: Record rules

    /// True when `record` is current and holds a grant for `recipient`. A record
    /// of any other version reads as no consent for every recipient.
    static func isGranted(_ recipient: NativeAIRecipient, in record: NativeAIConsentRecord?) -> Bool {
        guard let record, record.version == currentVersion else { return false }
        return record.granted[recipient.storageID] != nil
    }

    /// `record` with a grant for `recipient` at `date`. A missing or stale-version
    /// record starts over at the current version, so a re-ask never revives
    /// grants made under an older version.
    static func granting(_ recipient: NativeAIRecipient, at date: Date, to record: NativeAIConsentRecord?) -> NativeAIConsentRecord {
        var next: NativeAIConsentRecord
        if let record, record.version == currentVersion {
            next = record
        } else {
            next = NativeAIConsentRecord(version: currentVersion, granted: [:])
        }
        next.granted[recipient.storageID] = date
        return next
    }

    /// `record` without `recipient`'s grant; nil when nothing is left (or the
    /// record is stale, which already reads as no consent).
    static func withdrawing(_ recipient: NativeAIRecipient, from record: NativeAIConsentRecord?) -> NativeAIConsentRecord? {
        guard var next = record, next.version == currentVersion else { return nil }
        next.granted[recipient.storageID] = nil
        return next.granted.isEmpty ? nil : next
    }

    /// Every grant this build can name, oldest first (ties by storage id), for
    /// Settings. Empty for a missing or stale-version record. Ids no recipient
    /// matches are ignored.
    static func grants(in record: NativeAIConsentRecord?) -> [(recipient: NativeAIRecipient, date: Date)] {
        guard let record, record.version == currentVersion else { return [] }
        return record.granted
            .compactMap { id, date in NativeAIRecipient(storageID: id).map { (recipient: $0, date: date) } }
            .sorted { lhs, rhs in
                lhs.date != rhs.date ? lhs.date < rhs.date : lhs.recipient.storageID < rhs.recipient.storageID
            }
    }

    /// "Remove all keys": `record` with every grant except TradeReady AI's
    /// removed (spec §2.3); nil when nothing is left (or the record is stale).
    static func clearingOwnKeyGrants(from record: NativeAIConsentRecord?) -> NativeAIConsentRecord? {
        guard var next = record, next.version == currentVersion else { return nil }
        next.granted = next.granted.filter { $0.key == NativeAIRecipient.tradeReadyAIStorageID }
        return next.granted.isEmpty ? nil : next
    }

    // MARK: Sheet copy (spec §3.2, §3.3)

    /// "Send to {name}?"
    static func title(for recipient: NativeAIRecipient) -> String {
        "Send to \(recipient.displayName)?"
    }

    /// The lead-in above "What's sent", naming the action that triggered the
    /// sheet. The coach lines are the spec's wording; the campaign, receipt and
    /// pricebook lines use the spec's lead-ins with "TradeReady" as the subject.
    static func contextLine(feature: NativeAIFeature, recipient: NativeAIRecipient) -> String {
        let name = recipient.displayName
        switch feature {
        case .coach: return "To answer this question, the coach needs to send it to \(name)."
        case .coachFallback: return "This question needs \(name)."
        case .campaign: return "To draft this campaign, TradeReady needs to send it to \(name)."
        case .receipt: return "To read this receipt, TradeReady needs to send it to \(name)."
        case .pricebook: return "To suggest a price, TradeReady needs to send it to \(name)."
        }
    }

    /// The "What's sent" list: always everything one Allow covers. Receipt and
    /// pricebook lines appear only when the recipient can receive them.
    static func whatsSentItems(for recipient: NativeAIRecipient) -> [String] {
        var items = [
            "Coach: your messages and a summary of your business: revenue, invoices, active jobs, and your top customers' names and balances.",
            "Campaigns: the campaign brief you write.",
        ]
        if recipient.receivesReceiptsAndPricebook {
            items.append("Receipt scan: the receipt photo.")
            items.append("Pricebook: the item's name and details.")
        }
        return items
    }

    /// The "Who receives it" text; an own-key provider's data-location notice
    /// follows when it has one.
    static func whoReceives(for recipient: NativeAIRecipient) -> String {
        switch recipient {
        case .tradeReadyAI:
            return "TradeReady's AI service. It sends your request to Groq, an AI provider, to generate the answer. TradeReady's privacy policy applies."
        case .ownKey(let provider):
            let base = "\(provider.displayName), using the API key you saved, directly from this iPhone. \(provider.displayName)'s terms and privacy policy apply."
            guard let notice = provider.dataLocationNotice else { return base }
            return "\(base) \(notice)"
        }
    }

    static let footer = "Nothing is sent until you tap Allow. You can withdraw this anytime in Settings › AI Assistant."

    /// The Allow button's VoiceOver label.
    static func allowAccessibilityLabel(for recipient: NativeAIRecipient) -> String {
        "Allow sending to \(recipient.displayName)"
    }
}
