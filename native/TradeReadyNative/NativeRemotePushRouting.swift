import Foundation

// G1, plan §3 12.00b.4: the gate decision for a tapped owner-alert push. Kept
// apart from `NativeRemotePush.swift` because it reads the deep-link gate
// phase (`NativeDeepLinkRouting.swift`), which the notification-only host
// runners do not compile.

/// What a tap does once the store's gates have been read.
enum NativeRemotePushTapDecision: Equatable, Sendable {
    /// Not signed in to an exact workspace yet (launch, initial sync, a
    /// recovery gate): hold the route until the gate opens.
    case park
    /// Signed out or a different account: drop it (RN ignores a tap with no
    /// session).
    case discard
    case openJobList
    case openJob(String)
    /// The app is open; nothing to navigate to.
    case none

    /// `jobExists` is read in the current owner's data at the same instant.
    static func decide(
        _ route: NativeRemotePushRoute,
        phase: NativeDeepLinkGatePhase,
        hasExactWorkspace: Bool,
        jobExists: (String) -> Bool
    ) -> Self {
        switch phase {
        case .closed: return .discard
        case .pending: return .park
        case .signedIn: break
        }
        guard hasExactWorkspace else { return .park }
        switch route {
        case .bookingRequest:
            return .openJobList
        case .bookingUpdate(let jobID):
            if let jobID, jobExists(jobID) { return .openJob(jobID) }
            return .openJobList
        case .autopay:
            return .none
        }
    }
}
