import CryptoKit
import Foundation

// G1, plan §3 12.00b.4: native remote push for owner alerts. This file is the
// pure part (host-tested by `native/run-remote-push-tests.sh`): how an APNs
// device token is written into the synced `settings.pushToken` (and claimed
// for the owner signed in on the device), and how a delivered push routes when
// tapped. The sign-out release, which needs the Supabase transport, is
// `NativeRemotePushTokenRelease` in `NativeSupabasePush.swift`. The UIKit part (registration and the app
// delegate that receives the token) is `NativeRemotePushRegistration.swift`.
//
// RN reference: `utils/pushToken.ts` (save only on change, never prompt) and
// the push-tap listener in `App.tsx` (`booking_request` → Jobs list;
// `booking_update` → the job, or the Jobs list). RN registers an Expo push
// token; native writes the raw APNs token with `kind: "apns"`, and the Worker
// (`backend-workers/lib/ownerPush.js`) sends those to APNs directly.

enum NativeRemotePushEnvironment: String, Equatable, Sendable {
    case production
    case sandbox
}

/// The token this device would write into `settings.pushToken`.
struct NativeRemotePushDeviceToken: Equatable, Sendable {
    let token: String
    let environment: NativeRemotePushEnvironment
}

enum NativeRemotePush {
    /// `settings.pushToken.kind` for a raw APNs device token.
    static let tokenKind = "apns"
    /// `settings.pushToken.platform`, the value RN writes on iOS.
    static let platform = "ios"
    /// APNs tokens are 32 bytes today; Apple says not to rely on the length,
    /// so anything up to 100 bytes is accepted and longer is refused.
    static let maximumTokenBytes = 100

    /// Lowercase hex of the device token, the form APNs takes in its path.
    static func hexToken(_ data: Data) -> String? {
        guard !data.isEmpty, data.count <= maximumTokenBytes else { return nil }
        return data.map { String(format: "%02x", $0) }.joined()
    }

    /// The APNs environment this build's token belongs to. App Store and
    /// TestFlight builds carry no `embedded.mobileprovision`, and their tokens
    /// are production tokens. A development-signed build embeds a profile whose
    /// `aps-environment` is `development`, and its tokens only work against the
    /// APNs sandbox.
    static func environment(provisioningProfile: String?) -> NativeRemotePushEnvironment {
        guard let profile = provisioningProfile else { return .production }
        let pattern = #"<key>aps-environment</key>\s*<string>development</string>"#
        return profile.range(of: pattern, options: .regularExpression) == nil ? .production : .sandbox
    }

    /// True when `settings.pushToken` already names this device's token in the
    /// same environment, so nothing is written (RN: "saved only on change"; a
    /// settings save re-queues the whole blob).
    static func isCurrent(_ saved: Canonical.Settings.PushToken?, device: NativeRemotePushDeviceToken) -> Bool {
        guard let saved else { return false }
        return saved.token == device.token
            && saved.kind == tokenKind
            && saved.platform == platform
            && (saved.environment ?? NativeRemotePushEnvironment.production.rawValue) == device.environment.rawValue
    }

    /// The value written into `settings.pushToken`: a whole replacement, so an
    /// Expo-era token (and anything RN kept beside it) is dropped.
    static func savedToken(for device: NativeRemotePushDeviceToken, now: Date) -> Canonical.Settings.PushToken {
        Canonical.Settings.PushToken(
            token: device.token,
            platform: platform,
            updatedAt: isoTimestamp(now),
            kind: tokenKind,
            environment: device.environment.rawValue
        )
    }

    /// Checklist §4 risk 3: who this device last stamped its token for. The
    /// Worker sends an owner's push only when no other account claims the
    /// same token more recently (`backend-workers/lib/ownerPush.js`), so the
    /// account signed in on the device must hold the newest stamp. A digest,
    /// so the record names neither the owner nor the token.
    static func claimDigest(binding: String, device: NativeRemotePushDeviceToken) -> String {
        let input = "\(binding)|\(device.token)|\(device.environment.rawValue)"
        return SHA256.hash(data: Data(input.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    private static func isoTimestamp(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        return formatter.string(from: date)
    }
}

/// Where a tapped owner-alert push goes. The `type` values are the Worker's
/// (`backend-workers/lib/booking/notifyOwner.js`, `lib/ownerAlert.js`).
enum NativeRemotePushRoute: Equatable, Sendable {
    /// `booking_request`: a new quote request or booked appointment → Jobs list.
    case bookingRequest
    /// `booking_update`: a customer reschedule, cancel or quote-update request
    /// → the job when `jobId` names one, otherwise the Jobs list.
    case bookingUpdate(jobID: String?)
    /// `autopay`: a payment or autopay alert. RN has no tap handler for it, so
    /// the tap only opens the app, as in RN.
    case autopay

    static func decode(userInfo: [AnyHashable: Any]) -> Self? {
        guard let type = userInfo["type"] as? String else { return nil }
        switch type {
        case "booking_request":
            return .bookingRequest
        case "booking_update":
            return .bookingUpdate(jobID: recordID(userInfo["jobId"]))
        case "autopay":
            return .autopay
        default:
            return nil
        }
    }

    /// RN keeps `jobId` only when it is a string; a blank or oversized one
    /// (the 256-byte rule the local-notification routes use) falls back to
    /// the Jobs list.
    private static func recordID(_ raw: Any?) -> String? {
        guard let raw = raw as? String else { return nil }
        let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty, value.utf8.count <= 256 else { return nil }
        return value
    }
}

/// The app delegate's hand-off to the store, the same one-slot pattern as
/// `NativeIntentURLRouter`: a token that arrives before
/// `TradeReadyNativeApp.init` installs the handler is held and delivered on
/// install. The latest token stays held, because the store needs it again
/// after a sign-in.
@MainActor
final class NativeRemotePushTokenRelay {
    static let shared = NativeRemotePushTokenRelay()

    private var handler: ((NativeRemotePushDeviceToken) -> Void)?
    private(set) var latest: NativeRemotePushDeviceToken?

    init() {}

    func install(_ handler: @escaping (NativeRemotePushDeviceToken) -> Void) {
        self.handler = handler
        if let latest { handler(latest) }
    }

    func deliver(_ token: NativeRemotePushDeviceToken) {
        latest = token
        handler?(token)
    }
}

/// Checklist §4 risk 3: the device-level record of `NativeRemotePush.claimDigest`
/// for the owner this device last stamped its token for. It outlives sign-out on
/// purpose: when the device's owner changes, the next owner's save re-stamps
/// even if its settings already name this token from an earlier stint here.
/// A lost record only costs one extra stamp.
struct NativeRemotePushClaimStore {
    static let defaultsKey = "TradeReadyRemotePushClaim"
    let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    var lastClaim: String? {
        get { defaults.string(forKey: Self.defaultsKey) }
        nonmutating set { defaults.set(newValue, forKey: Self.defaultsKey) }
    }
}
