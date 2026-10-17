#if canImport(UIKit)
import UIKit

// G1, plan §3 12.00b.4: the UIKit half of native remote push. The pure half
// (token value, save rule, tap routing) is `NativeRemotePush.swift`.
//
// Without the `aps-environment` entitlement (an owner step, see
// `docs/native-remote-push-owner-checklist.md`) registration fails and
// `didFailToRegister…` logs a stage code; the owner keeps getting email.

enum NativeRemotePushRegistrar {
    /// Asks the OS for this device's APNs token. Never prompts: the
    /// notification coordinator calls it only once permission is granted.
    @MainActor
    static func register() {
        UIApplication.shared.registerForRemoteNotifications()
    }

    /// Read once: whether this build's tokens are production or sandbox ones.
    static let environment: NativeRemotePushEnvironment = {
        guard let path = Bundle.main.path(forResource: "embedded", ofType: "mobileprovision"),
              let data = FileManager.default.contents(atPath: path)
        else { return .production }
        // The profile is a signed CMS blob around a plist; Latin-1 reads every byte.
        return NativeRemotePush.environment(provisioningProfile: String(data: data, encoding: .isoLatin1))
    }()
}

/// Receives the APNs token. Installed with `@UIApplicationDelegateAdaptor`;
/// it owns nothing else (the notification-center delegate is the coordinator).
final class NativeAppDelegate: NSObject, UIApplicationDelegate {
    func application(
        _ application: UIApplication,
        didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data
    ) {
        guard let token = NativeRemotePush.hexToken(deviceToken) else {
            print("TradeReadyRemotePush stage=token-shape")
            return
        }
        NativeRemotePushTokenRelay.shared.deliver(
            NativeRemotePushDeviceToken(token: token, environment: NativeRemotePushRegistrar.environment)
        )
    }

    func application(
        _ application: UIApplication,
        didFailToRegisterForRemoteNotificationsWithError error: Error
    ) {
        // Expected while the build has no `aps-environment` entitlement.
        print("TradeReadyRemotePush stage=register")
    }
}
#endif
