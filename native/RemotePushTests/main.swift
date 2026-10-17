import Foundation
import UserNotifications

// G1 native remote push (plan §3 12.00b.4). Every check runs the real code:
// `NativeRemotePush` (token value, environment, save rule), the tap route and
// its gate decision, the token relay, the notification coordinator's
// registration and tap hand-off, and `AppStore` (the settings save and the
// gated tap routing with its analytics). Run with TZ=America/Phoenix.
//
// RN reference: `utils/pushToken.ts` and the push-tap listener in `App.tsx`.

private var failures = 0

private func expect(_ condition: @autoclosure () -> Bool, _ label: String) {
    if !condition() {
        failures += 1
        print("FAIL: \(label)")
    }
}

private func expectEqual<T: Equatable>(_ actual: T?, _ expected: T?, _ label: String) {
    if actual != expected {
        failures += 1
        print("FAIL: \(label) — expected \(String(describing: expected)), got \(String(describing: actual))")
    }
}

private let bindingA = String(repeating: "a1", count: 32)
private let bindingB = String(repeating: "b2", count: 32)
private let hexA = String(repeating: "0f", count: 32)
private let deviceA = NativeRemotePushDeviceToken(token: hexA, environment: .production)

private func pushToken(_ json: String) -> Canonical.Settings.PushToken {
    try! JSONDecoder().decode(Canonical.Settings.PushToken.self, from: Data(json.utf8))
}

private func object(_ value: some Encodable) -> [String: Any] {
    let data = try! JSONEncoder().encode(value)
    return try! JSONSerialization.jsonObject(with: data) as! [String: Any]
}

// MARK: - 1. Token value and environment

private func testTokenValue() {
    expectEqual(NativeRemotePush.hexToken(Data([0x00, 0x0f, 0xab, 0xff])), "000fabff", "hex is lowercase, two digits per byte")
    expectEqual(NativeRemotePush.hexToken(Data(repeating: 0x0f, count: 32)), hexA, "a 32-byte token")
    expectEqual(NativeRemotePush.hexToken(Data()), nil, "an empty token is refused")
    expect(NativeRemotePush.hexToken(Data(repeating: 1, count: 100)) != nil, "100 bytes is accepted (Apple: do not assume 32)")
    expectEqual(NativeRemotePush.hexToken(Data(repeating: 1, count: 101)), nil, "over 100 bytes is refused")

    expectEqual(NativeRemotePush.environment(provisioningProfile: nil), .production,
                "no embedded profile (App Store, TestFlight) → production")
    let development = "<plist><dict><key>Entitlements</key><dict><key>aps-environment</key>\n\t\t<string>development</string></dict></dict></plist>"
    expectEqual(NativeRemotePush.environment(provisioningProfile: development), .sandbox, "a development profile → sandbox")
    let adHoc = "<key>aps-environment</key><string>production</string>"
    expectEqual(NativeRemotePush.environment(provisioningProfile: adHoc), .production, "an ad hoc profile → production")
    expectEqual(NativeRemotePush.environment(provisioningProfile: "<key>get-task-allow</key><true/>"), .production,
                "a profile with no push entitlement → production (registration fails anyway)")
}

// MARK: - 2. settings.pushToken shape and the save-on-change rule

private func testSavedToken() {
    let now = ISO8601DateFormatter().date(from: "2026-10-17T15:04:05Z")!
    let saved = NativeRemotePush.savedToken(for: deviceA, now: now)
    let fields = object(saved)
    expectEqual(fields["token"] as? String, hexA, "the raw hex token is saved")
    expectEqual(fields["platform"] as? String, "ios", "platform stays RN's \"ios\"")
    expectEqual(fields["kind"] as? String, "apns", "kind marks a native APNs token for the Worker")
    expectEqual(fields["environment"] as? String, "production", "the APNs environment is saved")
    expectEqual(fields["updatedAt"] as? String, "2026-10-17T15:04:05.000Z", "updatedAt is RN's toISOString shape")
    expectEqual(Set(fields.keys), ["token", "platform", "kind", "environment", "updatedAt"], "no other keys")

    // RN's Expo token round-trips byte for byte (no kind/environment added).
    let rnJSON = #"{"platform":"ios","token":"ExponentPushToken[abc]","updatedAt":"2026-09-01T00:00:00.000Z"}"#
    let rn = pushToken(rnJSON)
    expectEqual(rn.kind, nil, "an RN token has no kind")
    expectEqual(Set(object(rn).keys), ["token", "platform", "updatedAt"], "an RN token re-encodes with its own keys only")
    expect(!NativeRemotePush.isCurrent(rn, device: deviceA), "an Expo-era token is replaced")
    expect(!NativeRemotePush.isCurrent(nil, device: deviceA), "no token → save")
    expect(NativeRemotePush.isCurrent(saved, device: deviceA), "the same token and environment → no save")
    expect(!NativeRemotePush.isCurrent(saved, device: .init(token: hexA, environment: .sandbox)),
           "a different environment → save")
    expect(!NativeRemotePush.isCurrent(saved, device: .init(token: String(repeating: "1e", count: 32), environment: .production)),
           "a new token → save")
    let noEnvironment = pushToken(#"{"platform":"ios","token":"\#(hexA)","kind":"apns","updatedAt":"x"}"#)
    expect(NativeRemotePush.isCurrent(noEnvironment, device: deviceA), "a missing environment reads as production")
    let rnSameValue = pushToken(#"{"platform":"ios","token":"\#(hexA)","updatedAt":"x"}"#)
    expect(!NativeRemotePush.isCurrent(rnSameValue, device: deviceA), "the right token without kind is rewritten with it")
    // An unknown key kept beside RN's token survives a decode/encode, but the
    // native save replaces the whole value.
    let extra = pushToken(#"{"platform":"ios","token":"t","updatedAt":"x","future":1}"#)
    expectEqual(object(extra)["future"] as? Int, 1, "unknown pushToken keys are preserved on round trip")
}

// MARK: - 3. Tap routes

private func testRouteDecode() {
    expectEqual(NativeRemotePushRoute.decode(userInfo: ["type": "booking_request", "aps": ["alert": "x"]]), .bookingRequest,
                "booking_request")
    expectEqual(NativeRemotePushRoute.decode(userInfo: ["type": "booking_update", "jobId": "j1"]), .bookingUpdate(jobID: "j1"),
                "booking_update with a job id")
    expectEqual(NativeRemotePushRoute.decode(userInfo: ["type": "booking_update", "jobId": "  j1 \n"]), .bookingUpdate(jobID: "j1"),
                "the job id is trimmed")
    expectEqual(NativeRemotePushRoute.decode(userInfo: ["type": "booking_update"]), .bookingUpdate(jobID: nil),
                "booking_update without a job id (the Worker sends undefined when neither id exists)")
    expectEqual(NativeRemotePushRoute.decode(userInfo: ["type": "booking_update", "jobId": "   "]), .bookingUpdate(jobID: nil),
                "a blank job id → Jobs list")
    expectEqual(NativeRemotePushRoute.decode(userInfo: ["type": "booking_update", "jobId": 42]), .bookingUpdate(jobID: nil),
                "a non-string job id → Jobs list (RN: typeof data.jobId === \"string\")")
    expectEqual(NativeRemotePushRoute.decode(userInfo: ["type": "booking_update", "jobId": String(repeating: "x", count: 257)]),
                .bookingUpdate(jobID: nil), "an oversized job id → Jobs list")
    expectEqual(NativeRemotePushRoute.decode(userInfo: ["type": "autopay", "invoiceId": "inv1"]), .autopay, "autopay")
    expectEqual(NativeRemotePushRoute.decode(userInfo: ["type": "estimate_follow_up", "jobId": "j1"]), nil,
                "a local-notification type is not a push route")
    expectEqual(NativeRemotePushRoute.decode(userInfo: ["type": "something_new"]), nil, "an unknown type")
    expectEqual(NativeRemotePushRoute.decode(userInfo: ["jobId": "j1"]), nil, "no type")
    expectEqual(NativeNotificationRoute.decode(userInfo: ["type": "booking_request"]), nil,
                "the local-notification decoder does not claim push types")
}

private func testTapDecision() {
    let exists: (String) -> Bool = { $0 == "j1" }
    func decide(_ route: NativeRemotePushRoute, _ phase: NativeDeepLinkGatePhase = .signedIn, exact: Bool = true)
        -> NativeRemotePushTapDecision {
        NativeRemotePushTapDecision.decide(route, phase: phase, hasExactWorkspace: exact, jobExists: exists)
    }
    for route in [NativeRemotePushRoute.bookingRequest, .bookingUpdate(jobID: "j1"), .autopay] {
        expectEqual(decide(route, .closed), .discard, "\(route): signed out drops the tap")
        expectEqual(decide(route, .pending), .park, "\(route): a pending gate parks")
        expectEqual(decide(route, exact: false), .park, "\(route): signed in without the exact workspace parks")
    }
    expectEqual(decide(.bookingRequest), .openJobList, "booking_request → Jobs list")
    expectEqual(decide(.bookingUpdate(jobID: "j1")), .openJob("j1"), "booking_update → the job")
    expectEqual(decide(.bookingUpdate(jobID: "gone")), .openJobList, "booking_update for a job not in this owner's data → Jobs list")
    expectEqual(decide(.bookingUpdate(jobID: nil)), .openJobList, "booking_update with no id → Jobs list")
    expectEqual(decide(.autopay), NativeRemotePushTapDecision.none, "autopay only opens the app (RN has no handler)")
}

// MARK: - 4. Token relay

@MainActor
private func testRelay() {
    let relay = NativeRemotePushTokenRelay()
    relay.deliver(deviceA)
    var received: [NativeRemotePushDeviceToken] = []
    relay.install { received.append($0) }
    expectEqual(received, [deviceA], "a token that arrived before install is delivered on install")
    let next = NativeRemotePushDeviceToken(token: "ab", environment: .sandbox)
    relay.deliver(next)
    expectEqual(received, [deviceA, next], "later tokens are delivered at once")
    expectEqual(relay.latest, next, "the latest token stays held")
}

// MARK: - 5. Coordinator: register only when granted and signed in

@MainActor
private final class FakeCenter: NativeEstimateFollowUpNotificationCenter {
    var permission: NativeNotificationPermissionState = .authorized
    func install(delegate: any UNUserNotificationCenterDelegate) {}
    func authorizationState() async -> NativeNotificationPermissionState { permission }
    func requestAuthorization() async throws { permission = .authorized }
    func pendingNotificationIdentifiers() async -> [String] { [] }
    func removePendingNotificationRequests(withIdentifiers identifiers: [String]) {}
    func schedule(_ notification: NativeEstimateFollowUpNotification, secondsFromNow: TimeInterval) async throws {}
}

@MainActor
private func testCoordinatorRegistration() async {
    let center = FakeCenter()
    var binding: String? = bindingA
    var registrations = 0
    let coordinator = NativeNotificationCoordinator(
        center: center,
        exactWorkspaceBinding: { binding },
        notificationPlan: { _ in [] },
        namespacePlans: [],
        openFollowUp: { _ in },
        registerForRemotePush: { registrations += 1 }
    )
    await coordinator.synchronize()
    expectEqual(registrations, 1, "granted + exact owner registers")
    await coordinator.synchronize()
    await coordinator.synchronize(now: Date().addingTimeInterval(60))
    expectEqual(registrations, 1, "later passes (every sync commit runs one) do not register again")
    center.permission = .notRequested
    await coordinator.synchronize()
    expectEqual(registrations, 1, "not yet asked: no registration (RN never prompts for push)")
    center.permission = .denied
    await coordinator.synchronize()
    expectEqual(registrations, 1, "denied: no registration")
    center.permission = .authorized
    binding = nil
    await coordinator.synchronize()
    expectEqual(registrations, 1, "signed out: no registration")
    binding = bindingB
    await coordinator.synchronize()
    expectEqual(registrations, 2, "the next owner, granted: registers again (the store saves only on change)")

    await coordinator.synchronize()
    expectEqual(registrations, 2, "B again: no second registration")

    // The invoice-reminder "Turn on" grant registers through the same pass.
    center.permission = .notRequested
    await coordinator.synchronize()
    let granted = await coordinator.confirmInvoiceReminderPrompt()
    expect(granted, "Turn on grants")
    expectEqual(registrations, 3, "a fresh grant registers at once")

    // A coordinator built without the closures (every pre-G1 caller) still works.
    let legacy = NativeNotificationCoordinator(
        center: FakeCenter(), exactWorkspaceBinding: { bindingA }, notificationPlan: { _ in [] }, openFollowUp: { _ in }
    )
    await legacy.synchronize()
    expectEqual(legacy.permissionState, .authorized, "the legacy init is unaffected")
}

// MARK: - 6. AppStore: the settings save and the gated tap

private final class RecordingAnalytics: NativeAnalytics {
    var events: [String] = []
    func track(_ event: String, _ properties: [String: NativeAnalyticsValue]) { events.append(event) }
}

private struct NoopReloader: NativeWidgetTimelineReloading {
    func reloadAllTimelines() {}
}

private func job(_ id: String) -> Canonical.Job {
    let fields: [String: Any] = [
        "id": id, "customerId": "c1", "customerName": "Dave Smith", "title": "Job \(id)",
        "description": "", "status": "scheduled", "scheduledDate": "2099-01-01",
        "scheduledStartTime": "10:30", "scheduledEndTime": NSNull(), "address": "1 Main St",
        "estimateTotal": 850, "laborHours": 0, "laborRate": 0, "materials": [], "materialMarkup": 0,
        "overhead": 0, "margin": 0, "notes": "", "invoiceId": NSNull(), "createdAt": "2026-08-01",
        "timeSessions": [],
    ]
    return try! JSONDecoder().decode(Canonical.Job.self, from: JSONSerialization.data(withJSONObject: fields))
}

@MainActor
private final class Harness {
    let directory: URL
    let analytics = RecordingAnalytics()
    private(set) var store: AppStore
    /// A private defaults suite standing in for the device's claim record,
    /// shared across `relaunch()` as the real one is across launches.
    let claimDefaultsSuite = "tradeready-remote-push-claim-\(UUID().uuidString)"
    var fileURL: URL { directory.appendingPathComponent("store.json") }

    init(bound binding: String = bindingA, settings: Canonical.Settings?) throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("tradeready-remote-push-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let fileURL = directory.appendingPathComponent("store.json")
        try Canonical.SnapshotRepository(primaryURL: fileURL).save(Canonical.Snapshot(
            payload: Canonical.SnapshotPayload(invoices: [], jobs: [job("j1")], customers: [], settings: settings)
        ))
        try NativeOnboardingStore(snapshotURL: fileURL).save(NativeOnboardingDocument(
            accountBinding: binding, stage: .done,
            draft: .init(businessName: "Biz", contactName: "Owner", trade: .electrical, step: 1)
        ))
        store = Self.makeStore(fileURL: fileURL, analytics: analytics)
        store.remotePushClaimStore = claimStore
    }

    private static func makeStore(fileURL: URL, analytics: RecordingAnalytics) -> AppStore {
        AppStore(
            fileURL: fileURL,
            seedIfMissing: false,
            analytics: analytics,
            widgetTimelineReloader: NoopReloader(),
            secureSettingsStore: hostTestSecureSettingsStore()
        )
    }

    var claimStore: NativeRemotePushClaimStore {
        NativeRemotePushClaimStore(defaults: UserDefaults(suiteName: claimDefaultsSuite)!)
    }

    /// A new process over the same files and the same device claim record.
    func relaunch() {
        store = Self.makeStore(fileURL: fileURL, analytics: analytics)
        store.remotePushClaimStore = claimStore
    }

    func signIn(_ binding: String = bindingA) {
        store.testSeedNativeSignedInOwner(subject: "user-\(binding.prefix(2))", binding: binding)
    }

    var queuedSettings: [Canonical.MutationItem] {
        Canonical.NativeMutationQueue(
            fileURL: directory.appendingPathComponent("mutation-queue.json")
        ).load().filter { $0.table == "settings" }
    }

    func queuedPushToken() -> [String: Canonical.JSONValue]? {
        guard case let .object(payload)? = queuedSettings.last?.payload,
              case let .object(token)? = payload["pushToken"] else { return nil }
        return token
    }

    func savedPushToken() -> Canonical.Settings.PushToken? {
        (try? Canonical.SnapshotRepository(primaryURL: fileURL).load())??.snapshot.payload.settings?.pushToken
    }

    func cleanUp() {
        try? FileManager.default.removeItem(at: directory)
        UserDefaults().removePersistentDomain(forName: claimDefaultsSuite)
    }
}

private func baseSettings(pushToken: String? = nil) -> Canonical.Settings {
    var settings = try! CanonicalUIAdapters.canonical(from: BusinessSettings())
    if let pushToken { settings.pushToken = Canonical.Settings.PushToken(token: pushToken, platform: "ios", updatedAt: "2026-09-01T00:00:00.000Z") }
    return settings
}

@MainActor
private func testStoreSave() throws {
    // Before sign-in nothing is written; the token is held.
    let h = try Harness(settings: baseSettings(pushToken: "ExponentPushToken[old]"))
    defer { h.cleanUp() }
    h.store.receiveRemotePushDeviceToken(deviceA)
    expect(h.queuedSettings.isEmpty, "signed out (launch gate): no save")
    h.signIn()
    expect(h.store.saveRemotePushTokenIfNeeded(), "signed in: the held token is saved (the sign-in chain)")
    let queued = h.queuedPushToken()
    expectEqual(queued?["token"], .string(hexA), "the settings upsert carries the APNs token")
    expectEqual(queued?["kind"], .string("apns"), "… marked kind apns")
    expectEqual(queued?["environment"], .string("production"), "… with its environment")
    expectEqual(queued?["platform"], .string("ios"), "… and platform ios")
    expectEqual(h.queuedSettings.count, 1, "one settings upsert")
    expectEqual(h.savedPushToken()?.token, hexA, "the token is in the saved snapshot")
    expectEqual(h.savedPushToken()?.kind, "apns", "the saved token is kind apns")

    // Same token again (every activation registers): no second write.
    h.store.receiveRemotePushDeviceToken(deviceA)
    expect(!h.store.saveRemotePushTokenIfNeeded(), "the same token and owner: no save")
    expectEqual(h.queuedSettings.count, 1, "still one upsert")

    // A new token (APNs rotated it): saved.
    let rotated = NativeRemotePushDeviceToken(token: String(repeating: "1e", count: 32), environment: .production)
    h.store.receiveRemotePushDeviceToken(rotated)
    expectEqual(h.queuedPushToken()?["token"], .string(rotated.token), "a rotated token is saved")
}

@MainActor
private func testStoreSaveSkipsWhenCurrent() throws {
    var settings = baseSettings()
    settings.pushToken = NativeRemotePush.savedToken(for: deviceA, now: Date())
    let h = try Harness(settings: settings)
    defer { h.cleanUp() }
    h.claimStore.lastClaim = NativeRemotePush.claimDigest(binding: bindingA, device: deviceA)
    h.signIn()
    h.store.receiveRemotePushDeviceToken(deviceA)
    expect(h.queuedSettings.isEmpty, "settings already hold this token, claimed here: nothing is queued (RN: saved only on change)")
}

@MainActor
private func testStoreSaveNeedsExactOwner() throws {
    // The workspace belongs to A; B signs in. The token never lands in A's settings.
    let h = try Harness(bound: bindingA, settings: baseSettings())
    defer { h.cleanUp() }
    h.signIn(bindingB)
    h.store.receiveRemotePushDeviceToken(deviceA)
    expect(h.queuedSettings.isEmpty, "another account's workspace: no save")

    // Signing B out and A back in: A's own workspace saves.
    h.store.testSetAuthenticationGateState(.signedOut)
    h.signIn(bindingA)
    expect(h.store.saveRemotePushTokenIfNeeded(), "the workspace's own owner saves")
    expectEqual(h.queuedPushToken()?["token"], .string(hexA), "… into A's settings")
}

// MARK: - 7. Checklist §4 risk 3: one phone, two accounts

private func testClaimDigest() {
    let a = NativeRemotePush.claimDigest(binding: bindingA, device: deviceA)
    expectEqual(a.count, 64, "a SHA-256 hex digest")
    expectEqual(a, NativeRemotePush.claimDigest(binding: bindingA, device: deviceA), "stable")
    expect(a != NativeRemotePush.claimDigest(binding: bindingB, device: deviceA), "another owner → another claim")
    expect(a != NativeRemotePush.claimDigest(binding: bindingA, device: .init(token: hexA, environment: .sandbox)),
           "another environment → another claim")
    expect(!a.contains(hexA) && !a.contains(bindingA), "names neither the token nor the owner")
}

@MainActor
private func testStoreReclaimsWhenTheDeviceOwnerChanges() throws {
    // B used this phone first; A signed in later and stamped the same token
    // (newer), then signed out offline, so A's server settings still name it.
    // B signs in: B's settings already name the token, but this device last
    // stamped for A, so B stamps again and the Worker's newest-claim rule
    // sends A's alerts nowhere and B's to this phone.
    var settings = baseSettings()
    settings.pushToken = NativeRemotePush.savedToken(
        for: deviceA, now: ISO8601DateFormatter().date(from: "2026-10-01T00:00:00Z")!
    )
    let h = try Harness(bound: bindingB, settings: settings)
    defer { h.cleanUp() }
    h.claimStore.lastClaim = NativeRemotePush.claimDigest(binding: bindingA, device: deviceA)
    h.signIn(bindingB)
    let later = ISO8601DateFormatter().date(from: "2026-10-17T12:00:00Z")!
    h.store.receiveRemotePushDeviceToken(deviceA, now: later)
    expectEqual(h.queuedSettings.count, 1, "the device last stamped for A: B stamps again")
    expectEqual(h.queuedPushToken()?["updatedAt"], .string("2026-10-17T12:00:00.000Z"), "… with a fresh claim time")
    expectEqual(h.claimStore.lastClaim, NativeRemotePush.claimDigest(binding: bindingB, device: deviceA),
                "the device now records B's claim")

    // A relaunch with B still signed in writes nothing (RN: only on change).
    h.relaunch()
    h.signIn(bindingB)
    h.store.receiveRemotePushDeviceToken(deviceA)
    expectEqual(h.queuedSettings.count, 1, "same owner, same token, already claimed here: no write")
}

@MainActor
private func testStoreFirstClaimRecordStampsOnce() throws {
    // Settings saved by the first G1 build name the token but this device has
    // no claim record yet: one stamp, then quiet.
    var settings = baseSettings()
    settings.pushToken = NativeRemotePush.savedToken(for: deviceA, now: Date())
    let h = try Harness(settings: settings)
    defer { h.cleanUp() }
    h.signIn()
    h.store.receiveRemotePushDeviceToken(deviceA)
    expectEqual(h.queuedSettings.count, 1, "no claim record: one stamp")
    h.relaunch()
    h.signIn()
    h.store.receiveRemotePushDeviceToken(deviceA)
    expectEqual(h.queuedSettings.count, 1, "recorded: no second stamp")
}

@MainActor
private func testStoreSignInAgainAfterSignOutChecksAgain() throws {
    // A signs out (its server token removed) and back in, in one process.
    let h = try Harness(settings: baseSettings())
    defer { h.cleanUp() }
    h.signIn()
    h.store.receiveRemotePushDeviceToken(deviceA)
    expectEqual(h.queuedSettings.count, 1, "A's first save")
    h.store.testApplyCompletedSignOutState()
    h.signIn()
    h.store.settings = BusinessSettings() // the pulled settings, without the token
    expect(h.queuedPushToken() == nil, "the settings as pulled carry no token")
    expect(h.store.saveRemotePushTokenIfNeeded(), "after a sign-out boundary the same owner checks again")
    expectEqual(h.queuedPushToken()?["token"], .string(hexA), "… and saves the token back into A's settings")
    expectEqual(h.savedPushToken()?.token, hexA, "… locally too")
}

private final class FakeLoader: NativeMutationPushHTTPLoading {
    struct Reply {
        var status: Int
        var body: String
        var fails = false
    }
    var replies: [Reply]
    var requests: [URLRequest] = []

    init(_ replies: [Reply]) { self.replies = replies }

    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        requests.append(request)
        guard !replies.isEmpty else { throw URLError(.badServerResponse) }
        let reply = replies.removeFirst()
        if reply.fails { throw URLError(.notConnectedToInternet) }
        let response = HTTPURLResponse(url: request.url!, statusCode: reply.status, httpVersion: nil, headerFields: nil)!
        return (Data(reply.body.utf8), response)
    }

    var methods: [String] { requests.map { $0.httpMethod ?? "" } }
}

private let releaseURL = URL(string: "https://supa.test")!
private let releaseSession = Data(#"{"access_token":"at-1"}"#.utf8)
private let stamp = "2026-10-17T10:00:00.123456+00:00"

private func settingsRow(pushToken: String?, extra: String = #""businessName":"Biz","future":{"x":1}"#) -> String {
    let token = pushToken.map { #","pushToken":{"token":"\#($0)","kind":"apns","platform":"ios","updatedAt":"x"}"# } ?? ""
    return #"[{"data":{\#(extra)\#(token)},"updated_at":"\#(stamp)"}]"#
}

private func release(_ loader: FakeLoader, writes: Bool = true, session: Data = releaseSession)
    async -> NativeRemotePushTokenRelease.Outcome {
    await NativeRemotePushTokenRelease(
        supabaseURL: releaseURL, publishableKey: "pk", allowsWrites: writes, loader: loader
    ).release(token: hexA, subject: "user-a", sessionBytes: session)
}

private func testRelease() async {
    // Names this device: read, then a guarded PATCH of the server's own blob.
    let cleared = FakeLoader([.init(status: 200, body: settingsRow(pushToken: hexA)), .init(status: 200, body: #"[{"user_id":"user-a"}]"#)])
    expectEqual(await release(cleared), .cleared, "the server's settings name this device: cleared")
    expectEqual(cleared.methods, ["GET", "PATCH"], "one read, one write")
    let read = cleared.requests[0]
    expectEqual(read.url?.query, "user_id=eq.user-a&select=data,updated_at", "the owner's own row, blob and stamp")
    expectEqual(read.value(forHTTPHeaderField: "Authorization"), "Bearer at-1", "the owner's session, not a service key")
    expectEqual(read.value(forHTTPHeaderField: "apikey"), "pk", "the publishable key")
    expectEqual(read.timeoutInterval, 10, "sign-out never waits long")
    let patch = cleared.requests[1]
    expectEqual(patch.url?.query, "user_id=eq.user-a&select=user_id&updated_at=lte.2026-10-17T10:00:00.123456%2B00:00",
                "guarded on the stamp it read, + percent-encoded")
    expectEqual(patch.value(forHTTPHeaderField: "Prefer"), "return=representation", "rows back tell a write from a moved row")
    let body = try? JSONSerialization.jsonObject(with: patch.httpBody ?? Data()) as? [String: Any]
    let data = body?["data"] as? [String: Any]
    expectEqual(data?["pushToken"] == nil, true, "pushToken is removed")
    expectEqual(data?["businessName"] as? String, "Biz", "the rest of the server blob is kept")
    expectEqual((data?["future"] as? [String: Any])?["x"] as? Int, 1, "… unknown keys included")
    expectEqual(Set(body?.keys.map { $0 } ?? []), ["data"], "only data is written")

    let other = FakeLoader([.init(status: 200, body: settingsRow(pushToken: String(repeating: "1e", count: 32)))])
    expectEqual(await release(other), .notNamed, "another device's token (A's newer phone) is left alone")
    expectEqual(other.methods, ["GET"], "… and nothing is written")
    let expo = FakeLoader([.init(status: 200, body: settingsRow(pushToken: "ExponentPushToken[abc]"))])
    expectEqual(await release(expo), .notNamed, "an Expo-era token is not this device's APNs token")
    let none = FakeLoader([.init(status: 200, body: settingsRow(pushToken: nil))])
    expectEqual(await release(none), .notNamed, "no token: nothing to do")
    let noRow = FakeLoader([.init(status: 200, body: "[]")])
    expectEqual(await release(noRow), .notNamed, "no settings row")

    // A write landed between the read and the PATCH: read again once.
    let moved = FakeLoader([
        .init(status: 200, body: settingsRow(pushToken: hexA)), .init(status: 200, body: "[]"),
        .init(status: 200, body: settingsRow(pushToken: hexA)), .init(status: 200, body: #"[{"user_id":"user-a"}]"#)
    ])
    expectEqual(await release(moved), .cleared, "a moved row is read again and cleared")
    expectEqual(moved.methods, ["GET", "PATCH", "GET", "PATCH"], "two rounds")
    let stillMoving = FakeLoader([
        .init(status: 200, body: settingsRow(pushToken: hexA)), .init(status: 200, body: "[]"),
        .init(status: 200, body: settingsRow(pushToken: hexA)), .init(status: 200, body: "[]")
    ])
    expectEqual(await release(stillMoving), .failed("moved"), "gives up after two rounds")

    let rejected = FakeLoader([.init(status: 401, body: "{}")])
    expectEqual(await release(rejected), .authRejected, "401 → refresh and retry is the caller's")
    let forbidden = FakeLoader([.init(status: 200, body: settingsRow(pushToken: hexA)), .init(status: 403, body: "{}")])
    expectEqual(await release(forbidden), .authRejected, "403 on the write")
    let serverError = FakeLoader([.init(status: 503, body: "")])
    expectEqual(await release(serverError), .failed("read-503"), "a server error is a bounded code")
    let offline = FakeLoader([.init(status: 0, body: "", fails: true)])
    expectEqual(await release(offline), .failed("network"), "offline: fails fast, never throws")
    let garbage = FakeLoader([.init(status: 200, body: "nope")])
    expectEqual(await release(garbage), .failed("read-body"), "an unreadable body")

    let blocked = FakeLoader([])
    expectEqual(await release(blocked, writes: false), .failed("writes-blocked"), "a build that may not write")
    expectEqual(blocked.requests.count, 0, "… sends nothing")
    let badSession = FakeLoader([])
    expectEqual(await release(badSession, session: Data("{}".utf8)), .failed("session"), "no access token")
    expectEqual(badSession.requests.count, 0, "… sends nothing")
}

@MainActor
private func testStoreReleaseAtSignOut() async throws {
    let h = try Harness(settings: baseSettings())
    defer { h.cleanUp() }
    h.signIn()
    h.store.scheduleBookingTestCredentials = NativeSyncCredentials(subject: "user-a", sessionBytes: releaseSession)

    // No token this launch (push not granted): nothing to release.
    let idle = FakeLoader([])
    h.store.remotePushTokenReleaseService = .init(supabaseURL: releaseURL, publishableKey: "pk", allowsWrites: true, loader: idle)
    expectEqual(await h.store.releaseRemotePushTokenForSignOut(), nil, "no device token: no release")
    expectEqual(idle.requests.count, 0, "… and no request")

    h.store.receiveRemotePushDeviceToken(deviceA)
    let loader = FakeLoader([.init(status: 200, body: settingsRow(pushToken: hexA)), .init(status: 200, body: #"[{"user_id":"user-a"}]"#)])
    h.store.remotePushTokenReleaseService = .init(supabaseURL: releaseURL, publishableKey: "pk", allowsWrites: true, loader: loader)
    let queuedBefore = h.queuedSettings.count
    expectEqual(await h.store.releaseRemotePushTokenForSignOut(), .cleared, "the signed-in owner's server token is cleared")
    expectEqual(h.queuedSettings.count, queuedBefore, "the local queue is untouched (unsynced changes are not uploaded)")

    // The sign-out runs it before revoking (the host binary has no auth
    // configuration, so revocation then fails; the release already ran).
    let ordered = FakeLoader([.init(status: 200, body: settingsRow(pushToken: hexA)), .init(status: 200, body: #"[{"user_id":"user-a"}]"#)])
    h.store.remotePushTokenReleaseService = .init(supabaseURL: releaseURL, publishableKey: "pk", allowsWrites: true, loader: ordered)
    do {
        try await h.store.signOut(revokeRemote: true)
    } catch {}
    expectEqual(ordered.methods, ["GET", "PATCH"], "signOut(revokeRemote: true) releases the token first, with the live session")

    // A local-only sign-out (offline, or the mismatch gate) cannot reach the
    // server and does not try.
    let local = FakeLoader([])
    h.store.remotePushTokenReleaseService = .init(supabaseURL: releaseURL, publishableKey: "pk", allowsWrites: true, loader: local)
    try? await h.store.signOut(revokeRemote: false)
    expectEqual(local.requests.count, 0, "revokeRemote false: no release request")

    // An auth rejection with no refresh available: reported, not retried.
    let h2 = try Harness(settings: baseSettings())
    defer { h2.cleanUp() }
    h2.signIn()
    h2.store.scheduleBookingTestCredentials = NativeSyncCredentials(subject: "user-a", sessionBytes: releaseSession)
    h2.store.receiveRemotePushDeviceToken(deviceA)
    let stale = FakeLoader([.init(status: 401, body: "{}")])
    h2.store.remotePushTokenReleaseService = .init(supabaseURL: releaseURL, publishableKey: "pk", allowsWrites: true, loader: stale)
    expectEqual(await h2.store.releaseRemotePushTokenForSignOut(), .authRejected, "a refused session that cannot refresh")
    expectEqual(stale.requests.count, 1, "… is not retried without a fresh session")
}

@MainActor
private func testStoreTapRouting() throws {
    let h = try Harness(settings: baseSettings())
    defer { h.cleanUp() }

    // Cold launch: the tap arrives while the gate is still loading → parked.
    h.store.openRemotePushRoute(.bookingUpdate(jobID: "j1"))
    expectEqual(h.store.parkedRemotePushRoute, .bookingUpdate(jobID: "j1"), "a cold-launch tap parks")
    expect(h.analytics.events.isEmpty, "a parked tap emits nothing yet")
    h.signIn()
    expectEqual(h.store.parkedRemotePushRoute, nil, "sign-in flushes the parked tap")
    expectEqual(h.store.selectedTab, .jobs, "… to the Jobs tab")
    expectEqual(h.store.deepLinkedJobID, "j1", "… on the job")
    expectEqual(h.analytics.events.filter { $0 == "booking_update_opened" }.count, 1, "booking_update_opened once")

    // Warm: booking_request → the Jobs list itself.
    h.store.selectedTab = .today
    h.store.deepLinkedJobID = "j1"
    h.store.openRemotePushRoute(.bookingRequest)
    expectEqual(h.store.selectedTab, .jobs, "booking_request → Jobs tab")
    expect(h.store.pendingJobListRoute, "… popped to the list")
    expectEqual(h.store.deepLinkedJobID, nil, "… with no job left armed")
    expectEqual(h.analytics.events.last, "booking_request_opened", "booking_request_opened")

    // booking_update for a job this owner does not have → Jobs list.
    h.store.pendingJobListRoute = false
    h.store.openRemotePushRoute(.bookingUpdate(jobID: "elsewhere"))
    expect(h.store.pendingJobListRoute && h.store.deepLinkedJobID == nil, "an unknown job id → the Jobs list")
    expectEqual(h.analytics.events.last, "booking_update_opened", "booking_update_opened for the list fallback too")

    // booking_update with a job clears a pending list request.
    h.store.openRemotePushRoute(.bookingUpdate(jobID: "j1"))
    expect(!h.store.pendingJobListRoute && h.store.deepLinkedJobID == "j1", "a job route replaces a pending list route")

    // autopay: nothing to navigate to, no event.
    let before = h.analytics.events.count
    h.store.selectedTab = .today
    h.store.openRemotePushRoute(.autopay)
    expectEqual(h.store.selectedTab, .today, "autopay does not navigate (RN has no handler)")
    expectEqual(h.analytics.events.count, before, "autopay emits nothing")

    // Signed out: dropped, and a parked tap does not survive the sign-out.
    h.store.testSetAuthenticationGateState(.loading)
    h.store.openRemotePushRoute(.bookingRequest)
    expectEqual(h.store.parkedRemotePushRoute, .bookingRequest, "a pending gate parks")
    h.store.testSetAuthenticationGateState(.signedOut)
    expectEqual(h.store.parkedRemotePushRoute, nil, "entering signed-out drops the parked tap")
    let eventsSignedOut = h.analytics.events.count
    h.store.openRemotePushRoute(.bookingRequest)
    expectEqual(h.store.parkedRemotePushRoute, nil, "a signed-out tap is not parked")
    expectEqual(h.analytics.events.count, eventsSignedOut, "a signed-out tap emits nothing")

    // Backgrounding drops a parked tap (the deep-link rule).
    h.store.testSetAuthenticationGateState(.loading)
    h.store.openRemotePushRoute(.bookingRequest)
    h.store.discardParkedDeepLink()
    expectEqual(h.store.parkedRemotePushRoute, nil, "backgrounding drops a parked tap")
}

@main
private enum RemotePushTests {
    @MainActor
    static func main() async {
        testTokenValue()
        testSavedToken()
        testRouteDecode()
        testTapDecision()
        testRelay()
        await testCoordinatorRegistration()
        do {
            try testStoreSave()
            try testStoreSaveSkipsWhenCurrent()
            try testStoreSaveNeedsExactOwner()
            testClaimDigest()
            try testStoreReclaimsWhenTheDeviceOwnerChanges()
            try testStoreFirstClaimRecordStampsOnce()
            try testStoreSignInAgainAfterSignOutChecksAgain()
            await testRelease()
            try await testStoreReleaseAtSignOut()
            try testStoreTapRouting()
        } catch {
            failures += 1
            print("FAIL: store fixture threw \(error)")
        }
        if failures > 0 {
            print("Remote push tests: \(failures) failure(s)")
            exit(1)
        }
        print("Remote push tests passed.")
    }
}
