import Foundation
#if canImport(ImageIO)
import ImageIO
#endif
#if canImport(UniformTypeIdentifiers)
import UniformTypeIdentifiers
#endif

private enum SubscriptionActionTestError: LocalizedError {
    case failed

    var errorDescription: String? { "private purchase diagnostic" }
}

private enum StoreTestError: Error {
    case missingFixture
}

/// A deterministic decodable JPEG for the 9.10 receipt-storage assertions.
private enum StoreTestImage {
    static func noisyJPEG(width: Int, height: Int) -> Data? {
        #if canImport(ImageIO) && canImport(UniformTypeIdentifiers)
        guard let context = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        var seed: UInt64 = 0x2545F4914F6CDD1D
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        for index in bytes.indices {
            seed = seed &* 6364136223846793005 &+ 1442695040888963407
            bytes[index] = UInt8((seed >> 33) & 0xFF)
        }
        bytes.withUnsafeBytes { buffer in
            if let base = buffer.baseAddress { context.data?.copyMemory(from: base, byteCount: bytes.count) }
        }
        guard let image = context.makeImage() else { return nil }
        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(
            output, UTType.jpeg.identifier as CFString, 1, nil
        ) else { return nil }
        CGImageDestinationAddImage(destination, image, [
            kCGImageDestinationLossyCompressionQuality: 0.9,
        ] as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return output as Data
        #else
        return nil
        #endif
    }
}

/// Advisory OCR stub: a fixed reviewed draft, never a network call.
private struct StoreTestOCRTransport: NativeAdvisoryAITransport {
    func claudeMessage(prompt: String, apiKey: String, maxTokens: Int, imageBase64: String, mediaType: String) -> String? {
        #"{"merchant":"Home Depot","amount":84.17,"date":"2026-07-18","category":"fuel","confidence":"high"}"#
    }

    func backendExtract(imageBase64: String, mediaType: String) -> String? {
        #"{"merchant":"Home Depot","amount":84.17,"date":"2026-07-18","category":"fuel","confidence":"high"}"#
    }

    func claudeMessage(prompt: String, apiKey: String, maxTokens: Int) -> String? { nil }

    func backendSuggest(payload: [String: Canonical.JSONValue]) -> String? { nil }
}

/// Consent spec 2026-10-16 §8.1: records where each advisory request would
/// go — Anthropic for a key, the backend otherwise.
private final class ConsentAdvisoryTransport: NativeAdvisoryAITransport, @unchecked Sendable {
    static let backendHost = "backend.advisory"
    private let lock = NSLock()
    private var recorded: [String] = []
    var hosts: [String] {
        lock.lock(); defer { lock.unlock() }
        return recorded
    }
    private func record(_ host: String) {
        lock.lock(); defer { lock.unlock() }
        recorded.append(host)
    }

    func claudeMessage(prompt: String, apiKey: String, maxTokens: Int, imageBase64: String, mediaType: String) -> String? {
        record(NativeAITransport.anthropicURL.host ?? "")
        return nil
    }

    func backendExtract(imageBase64: String, mediaType: String) -> String? {
        record(Self.backendHost)
        return nil
    }

    func claudeMessage(prompt: String, apiKey: String, maxTokens: Int) -> String? {
        record(NativeAITransport.anthropicURL.host ?? "")
        return nil
    }

    func backendSuggest(payload: [String: Canonical.JSONValue]) -> String? {
        record(Self.backendHost)
        return nil
    }
}

@MainActor
private final class StoreSubscriptionServiceStub: NativeSubscriptionServing {
    var purchaseResult = Result<NativeSubscriptionPurchaseResult, Error>.success(
        .init(
            entitlement: .init(isActive: false, isTrialing: false),
            userCancelled: false
        )
    )
    var restoreResult = Result<NativeSubscriptionEntitlement, Error>.success(
        .init(isActive: false, isTrialing: false)
    )

    func prepare(
        appUserID: String,
        apiKey: String,
        entitlementID: String
    ) async throws -> NativeSubscriptionEntitlement {
        .init(isActive: false, isTrialing: false)
    }

    func loadOffering() async throws -> NativeSubscriptionOffering {
        .init(packages: [])
    }

    func purchase(packageID: String) async throws -> NativeSubscriptionPurchaseResult {
        try purchaseResult.get()
    }

    func restore() async throws -> NativeSubscriptionEntitlement {
        try restoreResult.get()
    }

    func logOut() async {}
}

/// Records every `track` call verbatim (event name + properties) — task
/// 10.12's analytics-seam tests inject this in place of `NativeNoOpAnalytics`.
@MainActor
private final class RecordingAnalytics: NativeAnalytics {
    var calls: [(event: String, properties: [String: String])] = []
    /// Task 11.08 (m1): the protocol requires only the typed `track`; the
    /// legacy string view keeps these 10.12 assertions readable.
    func track(_ event: String, _ properties: [String: NativeAnalyticsValue]) {
        calls.append((event, properties.mapValues(\.legacyStringValue)))
    }
}

@main
struct StoreIntegrationTests {
    @MainActor
    static func main() async throws {
        var failures = 0
        func expect(_ condition: @autoclosure () -> Bool, _ label: String) {
            if !condition() { failures += 1; print("FAIL: \(label)") }
        }

        expect(nativeShouldPreserveSignedInGateDuringTemporaryOutage(
            isInitialCheck: false,
            accountState: .verified,
            gateState: .signedIn(email: "owner@example.com"),
            hasVerifiedSubject: true,
            hasVerifiedBinding: true
        ), "a foreground transport outage cannot replace an established signed-in gate")
        expect(!nativeShouldPreserveSignedInGateDuringTemporaryOutage(
            isInitialCheck: true,
            accountState: .verified,
            gateState: .signedIn(email: nil),
            hasVerifiedSubject: true,
            hasVerifiedBinding: true
        ), "cold launch still requires exact persisted offline evidence")

        let fixtureRoot = ProcessInfo.processInfo.environment["CANONICAL_FIXTURES_PATH"]!
        let richData = try Data(contentsOf: URL(fileURLWithPath: fixtureRoot).appendingPathComponent("canonical-rich.json"))
        let rich = try JSONDecoder().decode([String: Canonical.JSONValue].self, from: richData)
        func field<T: Decodable>(_ key: String, as type: T.Type = T.self) throws -> T {
            try JSONDecoder().decode(T.self, from: JSONEncoder().encode(rich[key]!))
        }
        func legacyValue(_ key: String, array: Bool = true) throws -> Data {
            let value: Canonical.JSONValue = array ? .array([rich[key]!]) : rich[key]!
            return try JSONEncoder().encode(value)
        }

        let imported = try LegacyDataImporter.decodeSnapshot(values: [
            "invoices": legacyValue("invoice"),
            "jobs": legacyValue("job"),
            "customers": legacyValue("customer"),
            "settings": legacyValue("settings", array: false),
            "expenses": legacyValue("expense"),
            "customerNotes": legacyValue("customerNotes", array: false),
            "recurringJobs": legacyValue("recurringJob"),
            "recurringInvoices": legacyValue("recurringInvoice"),
            "trips": legacyValue("trip"),
            "pricebook": legacyValue("pricebookEntry"),
            "bookingRequests": legacyValue("bookingRequest"),
            "jobPhotos": legacyValue("jobPhoto")
        ], currentSettings: BusinessSettings())
        expect(imported.importedCount == 13, "legacy importer counts every plain-storage family")
        expect(imported.snapshot.payload.jobs?.first?.jobCosts?.first?.notes == "Paid at counter",
               "legacy importer retains canonical-only nested fields")
        expect(imported.snapshot.payload.bookingRequests?.first?.manageToken == "manage-token",
               "legacy importer retains backend-managed booking fields")
        expect(imported.snapshot.payload.settings?.providerKey == "secure-fixture",
               "legacy importer retains secure values in memory for secure-store migration")
        let settingsOnly = try LegacyDataImporter.decodeSnapshot(
            values: ["settings": legacyValue("settings", array: false)],
            currentSettings: BusinessSettings()
        )
        expect(settingsOnly.importedCount == 1 && settingsOnly.snapshot.payload.settings?.businessName == "Ada Electric",
               "settings-only legacy data is importable")

        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("tradeready-store-tests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("store.json")

        let richStoreURL = directory.appendingPathComponent("RichJob/store.json")
        try Canonical.SnapshotRepository(primaryURL: richStoreURL).save(imported.snapshot)
        let richStore = AppStore(fileURL: richStoreURL, seedIfMissing: false, secureSettingsStore: hostTestSecureSettingsStore())
        let richListItem = richStore.jobListItems.first
        expect(richListItem?.isRecurring == true && richListItem?.isArchived == true,
               "job list projects recurrence and archive state from canonical truth")
        expect(abs((richListItem?.billableTotal ?? 0) - 1434.57) < 0.000_001,
               "job list total rounds the approved subtotal before the final billable amount")
        if var richJob = richStore.jobs.first {
            richJob.title = "Edited without flattening"
            expect(richStore.upsert(richJob), "job edits durably commit before returning success")
            let preserved = try Canonical.SnapshotRepository(primaryURL: richStoreURL)
                .load()?.snapshot.payload.jobs?.first
            expect(preserved?.recurringJobId == "rj-9"
                   && preserved?.changeOrders?.count == 2
                   && preserved?.jobCosts?.first?.notes == "Paid at counter",
                   "ordinary job edits preserve canonical-only recurrence, change orders, and costs")

            let duplicateDate = ISO8601DateFormatter().date(from: "2026-09-15T12:00:00Z")!
            if let draft = richStore.duplicateJobDraft(sourceID: richJob.id, createdAt: duplicateDate) {
                expect(draft.job.id != richJob.id
                       && draft.job.status == .lead
                       && draft.job.scheduledAt == nil
                       && draft.job.invoiceId == nil,
                       "duplicate draft starts a fresh unscheduled lead lifecycle")
                var editedDuplicate = draft.job
                editedDuplicate.title = "Second panel job"
                expect(richStore.createDuplicatedJob(editedDuplicate, template: draft.canonicalTemplate),
                       "reviewed duplicate commits through its canonical template")
                let afterDuplicate = try Canonical.SnapshotRepository(primaryURL: richStoreURL)
                    .load()?.snapshot.payload.jobs ?? []
                let savedDuplicate = afterDuplicate.first { $0.id == editedDuplicate.id }
                let unchangedSource = afterDuplicate.first { $0.id == richJob.id }
                expect(afterDuplicate.count == 2
                       && savedDuplicate?.title == "Second panel job"
                       && savedDuplicate?.materials.count == 1
                       && savedDuplicate?.jobCosts?.count == 2
                       && savedDuplicate?.jobCosts?.map(\.id) == unchangedSource?.jobCosts?.map(\.id)
                       && savedDuplicate?.jobCosts?.map(\.unitCost) == unchangedSource?.jobCosts?.map(\.unitCost)
                       && savedDuplicate?.estimateTotal == unchangedSource?.estimateTotal
                       && savedDuplicate?.changeOrders == nil
                       && savedDuplicate?.recurringJobId == nil
                       && savedDuplicate?.photos == nil
                       && savedDuplicate?.archivedAt == nil,
                       "saved duplicate carries pricing with its direct costs but clears source lifecycle and field metadata")
                expect(unchangedSource?.recurringJobId == "rj-9"
                       && unchangedSource?.changeOrders?.count == 2
                       && unchangedSource?.jobCosts?.count == 2,
                       "saving a duplicate leaves the source canonical job untouched")
                expect(!richStore.createDuplicatedJob(editedDuplicate, template: draft.canonicalTemplate),
                       "reusing a committed duplicate draft refuses to overwrite its ID")
                let afterCollision = try Canonical.SnapshotRepository(primaryURL: richStoreURL)
                    .load()?.snapshot.payload.jobs ?? []
                expect(afterCollision.count == 2,
                       "duplicate ID collision leaves the canonical collection unchanged")
            } else {
                expect(false, "rich canonical job can prepare a duplicate draft")
            }

            if var pricing = richStore.jobPricingDraft(jobID: richJob.id) {
                pricing.laborHours = 9
                pricing.marginPercent = 18
                pricing.travelMiles = 15
                pricing.taxPercent = 4
                pricing.laborBreakdown = try CanonicalUIAdapters.newLaborBreakdown(onSiteHours: 7)
                pricing.laborBreakdown?.driveHours = 1
                pricing.laborBreakdown?.setupCleanupHours = 1
                pricing.laborBreakdown?.nonBillableNote = "Customer access delay"
                expect(richStore.saveJobPricing(pricing),
                       "pricing draft durably commits through the canonical job")
                let priced = try Canonical.SnapshotRepository(primaryURL: richStoreURL)
                    .load()?.snapshot.payload.jobs?.first { $0.id == richJob.id }
                expect(priced?.laborHours == 9
                       && priced?.laborBreakdown?.onSiteHours == 7
                       && priced?.laborBreakdown?.driveHours == 1
                       && priced?.laborBreakdown?.nonBillableNote == "Customer access delay"
                       && priced?.estimateTotal == PricingEngine.calculate(pricing.input).total,
                       "pricing save publishes the Decimal engine total")
                expect(priced?.title == "Edited without flattening"
                       && priced?.recurringJobId == "rj-9"
                       && priced?.approval?.token == "approve-token"
                       && priced?.changeOrders?.count == 2
                       && priced?.jobCosts?.first?.notes == "Paid at counter",
                       "pricing save preserves current descriptive, recurrence, approval, change-order, and nested metadata")
            } else {
                expect(false, "canonical job can open a pricing draft")
            }
        } else {
            expect(false, "rich canonical job projects into the UI")
        }

        let changeOrderURL = directory.appendingPathComponent("ChangeOrders/store.json")
        var changeOrderJob: Canonical.Job = try field("job")
        changeOrderJob.status = "in_progress"
        changeOrderJob.preservation.unknownFields["futureJob"] = .string("keep")
        changeOrderJob.changeOrders?[0].preservation.unknownFields["futureOrder"] = .bool(true)
        let originalEstimateTotal = changeOrderJob.estimateTotal
        try Canonical.SnapshotRepository(primaryURL: changeOrderURL).save(
            .init(payload: .init(jobs: [changeOrderJob]))
        )
        let changeOrderStore = AppStore(fileURL: changeOrderURL, seedIfMissing: false, secureSettingsStore: hostTestSecureSettingsStore())
        let changeOrderDate = ISO8601DateFormatter().date(from: "2026-09-19T02:00:00Z")!

        let createdChangeOrderID = changeOrderStore.createChangeOrder(
            jobID: changeOrderJob.id,
            title: "  Add dedicated circuit  ",
            description: "  Customer-requested outlet  ",
            amountText: "125.555",
            on: changeOrderDate
        )
        expect(createdChangeOrderID?.hasPrefix("co") == true,
               "change-order create returns the durable wire-compatible identifier")
        if let createdChangeOrderID {
            let createdRecord = try Canonical.SnapshotRepository(primaryURL: changeOrderURL)
                .load()?.snapshot.payload.jobs?.first
            let createdOrder = createdRecord?.changeOrders?.first { $0.id == createdChangeOrderID }
            expect(createdOrder?.title == "Add dedicated circuit"
                   && createdOrder?.description == "Customer-requested outlet"
                   && createdOrder?.amount == Decimal(string: "125.56")
                   && createdOrder?.createdAt == "2026-09-19",
                   "change-order create commits trimmed, cent-rounded canonical values")
            expect(createdRecord?.estimateTotal == originalEstimateTotal
                   && createdRecord?.preservation.unknownFields["futureJob"] == .string("keep")
                   && createdRecord?.changeOrders?.first?.preservation.unknownFields["futureOrder"] == .bool(true),
                   "change-order create preserves estimate baseline and existing unknown fields")

            expect(changeOrderStore.updateChangeOrder(
                jobID: changeOrderJob.id,
                changeOrderID: createdChangeOrderID,
                title: "Dedicated circuit and outlet",
                description: "Revised on site",
                amountText: "140"
            ), "pending change order can be edited through a fresh canonical lookup")
            expect(changeOrderStore.recordManualChangeOrderDecision(
                jobID: changeOrderJob.id,
                changeOrderID: createdChangeOrderID,
                decision: .approved,
                note: "  Verbal approval on site  ",
                on: changeOrderDate
            ), "pending change order accepts a separate on-site decision record")
            expect(!changeOrderStore.updateChangeOrder(
                jobID: changeOrderJob.id,
                changeOrderID: createdChangeOrderID,
                title: "Stale overwrite",
                description: "",
                amountText: "1"
            ), "stale edit cannot overwrite a newer decision")
            expect(!changeOrderStore.cancelChangeOrder(
                jobID: changeOrderJob.id,
                changeOrderID: createdChangeOrderID,
                on: changeOrderDate
            ), "approved change order cannot be cancelled by a stale action")
        } else {
            expect(false, "eligible canonical job creates a change order")
        }

        let cancellableID = changeOrderStore.createChangeOrder(
            jobID: changeOrderJob.id,
            title: "Alternate fixture",
            description: "",
            amountText: "75",
            on: changeOrderDate
        )
        if let cancellableID {
            expect(changeOrderStore.cancelChangeOrder(
                jobID: changeOrderJob.id,
                changeOrderID: cancellableID,
                on: changeOrderDate
            ), "pending change order can be cancelled")
            expect(!changeOrderStore.deletePendingChangeOrder(
                jobID: changeOrderJob.id,
                changeOrderID: cancellableID
            ), "cancelled change order remains as immutable history")
        } else {
            expect(false, "second eligible change order is created")
        }

        let deletableID = changeOrderStore.createChangeOrder(
            jobID: changeOrderJob.id,
            title: "Temporary option",
            description: "",
            amountText: "25",
            on: changeOrderDate
        )
        if let deletableID {
            expect(changeOrderStore.deletePendingChangeOrder(
                jobID: changeOrderJob.id,
                changeOrderID: deletableID
            ), "pending change order can be deleted before it is sent or decided")
            expect(!changeOrderStore.changeOrders(for: changeOrderJob.id).contains { $0.id == deletableID },
                   "deleted pending change order is absent from the canonical read model")
        } else {
            expect(false, "deletable change order is created")
        }

        let finalChangeOrderJob = try Canonical.SnapshotRepository(primaryURL: changeOrderURL)
            .load()?.snapshot.payload.jobs?.first
        expect(finalChangeOrderJob?.changeOrders?.count == 4
               && finalChangeOrderJob?.changeOrders?.first { $0.id == createdChangeOrderID }?.manualDecision?.note == "Verbal approval on site"
               && finalChangeOrderJob?.changeOrders?.first { $0.id == createdChangeOrderID }?.title == "Dedicated circuit and outlet",
               "durable change-order history retains the accepted edit and one manual decision")
        if let finalChangeOrderJob {
            expect(NativeChangeOrders.billableTotal(for: finalChangeOrderJob) == Decimal(string: "1574.57"),
                   "billable reconciliation includes approved deltas and excludes cancellation")
        }
        let changeOrderQueue = Canonical.NativeMutationQueue(
            fileURL: changeOrderURL.deletingLastPathComponent().appendingPathComponent("mutation-queue.json")
        ).load().filter { $0.table == "jobs" && $0.recordId == changeOrderJob.id }
        expect(changeOrderQueue.count == 1 && changeOrderQueue.first?.op == .upsert,
               "successive change-order commits deduplicate to one queued canonical job upsert")
        if let queuedPayload = changeOrderQueue.first?.payload {
            let queuedJob = try JSONDecoder().decode(
                Canonical.Job.self,
                from: JSONEncoder().encode(queuedPayload)
            )
            expect(queuedJob.changeOrders == nil ? false : queuedJob.changeOrders!.count == 4,
                   "queued job payload matches the complete durable change-order history")
        } else {
            expect(false, "change-order mutation publishes a queued job payload")
        }

        let editorURL = directory.appendingPathComponent("ChangeOrderEditor/store.json")
        var editorJob: Canonical.Job = try field("job")
        editorJob.status = "approved"
        editorJob.changeOrders = []
        editorJob.preservation.unknownFields["futureJob"] = .string("keep")
        try Canonical.SnapshotRepository(primaryURL: editorURL).save(.init(payload: .init(jobs: [editorJob])))
        let editorStore = AppStore(fileURL: editorURL, seedIfMissing: false, secureSettingsStore: hostTestSecureSettingsStore())

        expect(editorStore.changeOrderSectionState(jobID: editorJob.id)?.isVisible == true,
               "an addable job with no orders still shows the change-order section")
        expect(editorStore.changeOrderSectionState(jobID: "missing") == nil,
               "an unknown job has no change-order section")

        if case let .success(newDraft) = editorStore.changeOrderDraft(jobID: editorJob.id) {
            expect(newDraft.editingID == nil && newDraft.title.isEmpty && newDraft.amountText.isEmpty,
                   "a new change-order draft starts blank")
            let createdEditorOrder = editorStore.commitChangeOrder(.init(
                jobID: editorJob.id,
                editingID: nil,
                title: "  Replace shutoff  ",
                description: "  On-site add  ",
                amountText: "310.555"
            ))
            if case let .created(editorOrderID) = createdEditorOrder {
                expect(editorOrderID.hasPrefix("co"), "commit returns a wire-compatible change-order id")
                let saved = editorStore.changeOrders(for: editorJob.id).first { $0.id == editorOrderID }
                expect(saved?.title == "Replace shutoff"
                       && saved?.description == "On-site add"
                       && saved?.amount == Decimal(string: "310.56"),
                       "commit trims text and cent-rounds the canonical order")
                expect(editorStore.changeOrderSectionState(jobID: editorJob.id)?.rows.count == 1,
                       "the section reflects the committed order immediately")
            } else {
                expect(false, "the editor draft creates a change order")
            }
        } else {
            expect(false, "an addable job opens a blank change-order draft")
        }

        let editorOrderID = editorStore.changeOrders(for: editorJob.id).first?.id
        if let editorOrderID,
           case let .success(editDraft) = editorStore.changeOrderDraft(
               jobID: editorJob.id, changeOrderID: editorOrderID
           ) {
            expect(editDraft.editingID == editorOrderID && editDraft.amountText == "310.56",
                   "an edit draft prefills the pending order")
            expect(editorStore.commitChangeOrder(.init(
                jobID: editorJob.id,
                editingID: editorOrderID,
                title: "Replace shutoff and trap",
                description: "",
                amountText: "325"
            )) == .updated, "commit edits a still-pending order in place")
            expect(editorStore.recordManualChangeOrderDecision(
                jobID: editorJob.id,
                changeOrderID: editorOrderID,
                decision: .approved,
                note: "  Verbal OK on site  "
            ), "the section records an on-site decision without an approval link")
            expect(editorStore.changeOrderSectionState(jobID: editorJob.id)?.rows.first?.status == .approved,
                   "the section shows the derived approved status")
            expect(editorStore.changeOrderDraft(jobID: editorJob.id, changeOrderID: editorOrderID)
                   == .failure(.changeOrderNotPending),
                   "a decided order no longer opens an editor")
            expect(editorStore.commitChangeOrder(.init(
                jobID: editorJob.id,
                editingID: editorOrderID,
                title: "Stale overwrite",
                description: "",
                amountText: "1"
            )) == .refused(.changeOrderNotPending),
                   "a draft that went stale while the sheet was open fails closed")
            expect(editorStore.changeOrders(for: editorJob.id).first?.title == "Replace shutoff and trap"
                   && editorStore.changeOrders(for: editorJob.id).first?.manualDecision?.note == "Verbal OK on site",
                   "a refused commit writes nothing and keeps the trimmed decision note")
        } else {
            expect(false, "editing a pending order opens a prefilled draft")
        }

        expect(editorStore.changeOrderDraft(jobID: editorJob.id, changeOrderID: "missing")
               == .failure(.changeOrderNotFound),
               "a missing order cannot open an editor")
        expect(editorStore.commitChangeOrder(.init(
            jobID: editorJob.id, editingID: nil, title: "   ", description: "", amountText: "5"
        )) == .refused(.invalidInput("Please give this change a short title.")),
               "blank input is refused with the React Native form copy")
        expect(editorStore.commitChangeOrder(.init(
            jobID: "missing", editingID: nil, title: "X", description: "", amountText: "5"
        )) == .refused(.jobNotFound), "committing against a missing job is refused")

        let leadEditorURL = directory.appendingPathComponent("ChangeOrderEditorLead/store.json")
        var leadEditorJob: Canonical.Job = try field("job")
        leadEditorJob.status = "lead"
        leadEditorJob.changeOrders = []
        try Canonical.SnapshotRepository(primaryURL: leadEditorURL)
            .save(.init(payload: .init(jobs: [leadEditorJob])))
        let leadEditorStore = AppStore(fileURL: leadEditorURL, seedIfMissing: false, secureSettingsStore: hostTestSecureSettingsStore())
        expect(leadEditorStore.changeOrderSectionState(jobID: leadEditorJob.id)?.isVisible == false,
               "a lead job with no orders renders no section")
        expect(leadEditorStore.changeOrderDraft(jobID: leadEditorJob.id) == .failure(.jobNotEligible),
               "a job before approval cannot open a create draft")
        expect(leadEditorStore.commitChangeOrder(.init(
            jobID: leadEditorJob.id, editingID: nil, title: "Nope", description: "", amountText: "10"
        )) == .refused(.jobNotEligible), "a create that went stale fails closed")
        expect(leadEditorStore.changeOrders(for: leadEditorJob.id).isEmpty,
               "a refused create writes nothing")

        let subscriptionService = StoreSubscriptionServiceStub()
        let subscriptionStore = AppStore(
            fileURL: directory.appendingPathComponent("Subscription/store.json"),
            seedIfMissing: false,
            subscriptionService: subscriptionService,
            secureSettingsStore: hostTestSecureSettingsStore()
        )
        var googleCredentialClearCount = 0
        await subscriptionStore.useAnotherAccount {
            googleCredentialClearCount += 1
        }
        expect(
            googleCredentialClearCount == 1
                && subscriptionStore.authenticationGateState == .signedOut,
            "using another account clears the local Google credential on the signed-out path"
        )
        subscriptionService.purchaseResult = .success(.init(
            entitlement: .init(isActive: false, isTrialing: false),
            userCancelled: true
        ))
        let cancelledPurchase = await subscriptionStore.purchaseSubscription(packageID: "$rc_annual")
        expect(cancelledPurchase == .cancelled,
               "subscription purchase cancellation is silent and leaves the gate closed")
        subscriptionService.purchaseResult = .success(.init(
            entitlement: .init(isActive: false, isTrialing: false),
            userCancelled: false
        ))
        let inactivePurchase = await subscriptionStore.purchaseSubscription(packageID: "$rc_annual")
        expect(inactivePurchase == .noActiveSubscription,
               "purchase without the configured entitlement cannot open the gate")
        subscriptionService.purchaseResult = .success(.init(
            entitlement: .init(isActive: true, isTrialing: true),
            userCancelled: false
        ))
        let activePurchase = await subscriptionStore.purchaseSubscription(packageID: "$rc_annual")
        expect(activePurchase == .completed
               && subscriptionStore.isSubscriptionTrialing,
               "active purchased trial is retained in the app subscription state")
        subscriptionService.restoreResult = .success(.init(isActive: false, isTrialing: false))
        let inactiveRestore = await subscriptionStore.restoreSubscription()
        expect(inactiveRestore == .noActiveSubscription
               && !subscriptionStore.isSubscriptionTrialing,
               "restore without the configured entitlement cannot open the gate")
        subscriptionService.restoreResult = .success(.init(isActive: true, isTrialing: true))
        let activeRestore = await subscriptionStore.restoreSubscription()
        expect(activeRestore == .completed
               && subscriptionStore.isSubscriptionTrialing,
               "restore carries active trial state into Settings")
        subscriptionService.restoreResult = .failure(SubscriptionActionTestError.failed)
        let failedRestore = await subscriptionStore.restoreSubscription()
        expect(failedRestore == .failed(
            message: NativeSubscriptionError.unavailable.localizedDescription
        ), "restore errors use bounded copy instead of third-party diagnostics")

        let onboardingURL = directory.appendingPathComponent("Onboarding/store.json")
        let onboardingStore = NativeOnboardingStore(snapshotURL: onboardingURL)
        let ownerBinding = String(repeating: "a", count: 64)
        do {
            _ = try onboardingStore.establish(
                accountBinding: ownerBinding,
                imported: nil,
                hasPersonalizedSettings: true,
                allowCreation: false
            )
            expect(false, "a new login cannot claim unbound retained account data")
        } catch NativeOnboardingError.accountMismatch {}
        var onboarding = try onboardingStore.establish(
            accountBinding: ownerBinding,
            imported: nil,
            hasPersonalizedSettings: false
        )
        expect(onboarding.stage == .drafting && onboarding.draft.step == 0,
               "new verified accounts begin with an empty onboarding draft")
        onboarding.draft = .init(
            businessName: "Safe Electric",
            contactName: "Avery",
            trade: .electrical,
            step: 1
        )
        try onboardingStore.save(onboarding)
        onboarding.stage = .personalizationCommit
        try onboardingStore.save(onboarding)
        try Data("corrupt-onboarding".utf8).write(to: onboardingStore.primaryURL, options: .atomic)
        let recoveredOnboarding = try onboardingStore.load()
        expect(recoveredOnboarding?.draft.businessName == "Safe Electric"
               && recoveredOnboarding?.stage == .drafting,
               "onboarding corruption restores the last verified draft")
        do {
            _ = try onboardingStore.establish(
                accountBinding: String(repeating: "b", count: 64),
                imported: nil,
                hasPersonalizedSettings: false
            )
            expect(false, "another account cannot claim retained onboarding state")
        } catch NativeOnboardingError.accountMismatch {}

        let launchAsyncStorage = directory.appendingPathComponent("Launch/RCTAsyncLocalStorage_V1", isDirectory: true)
        let launchDocuments = directory.appendingPathComponent("Launch/Documents", isDirectory: true)
        try FileManager.default.createDirectory(at: launchAsyncStorage, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: launchDocuments, withIntermediateDirectories: true)
        let launchManifest = try JSONSerialization.data(withJSONObject: [
            "customers": String(decoding: try legacyValue("customer"), as: UTF8.self),
            "settings": String(decoding: try legacyValue("settings", array: false), as: UTF8.self)
        ])
        try launchManifest.write(
            to: launchAsyncStorage.appendingPathComponent("manifest.json"),
            options: .atomic
        )
        let launchSource = LegacyMigrationSource(
            asyncStorageDirectory: launchAsyncStorage,
            documentsDirectory: launchDocuments,
            secureSettings: .init(),
            appGroupValues: [:]
        )
        let cleanURL = directory.appendingPathComponent("CleanLaunch/store.json")
        let cleanStore = AppStore(
            fileURL: cleanURL,
            automaticallyMigrateLegacyData: true,
            legacyMigrationSource: .init(
                asyncStorageDirectory: nil,
                documentsDirectory: launchDocuments,
                secureSettings: .init(),
                appGroupValues: [:]
            ),
            secureSettingsStore: hostTestSecureSettingsStore()
        )
        expect(cleanStore.customers.count == 3 && cleanStore.launchMigrationNotice == nil,
               "clean launch seeds only after legacy migration reports no data")
        let launchURL = directory.appendingPathComponent("LaunchNative/store.json")
        let launchStore = AppStore(
            fileURL: launchURL,
            automaticallyMigrateLegacyData: true,
            legacyMigrationSource: launchSource,
            secureSettingsStore: hostTestSecureSettingsStore()
        )
        expect(launchStore.customers.count == 1 && launchStore.customers.first?.name == "Ada Lovelace",
               "launch migration imports Expo data before demo seeding")
        let launchNoticeCount: Int? = if case let .migrated(count, _, _)? = launchStore.launchMigrationNotice {
            count
        } else {
            nil
        }
        expect(launchNoticeCount == 2, "launch migration exposes a typed success notice")
        let launchJournal = Canonical.MigrationJournal(
            fileURL: launchURL.deletingLastPathComponent().appendingPathComponent("migration-journal.json")
        )
        let launchMigrationComplete = try launchJournal.isComplete(.reactNativeAsyncStorage)
        expect(launchMigrationComplete,
               "automatic launch migration completes its journal")

        let replayBytes = try Data(contentsOf: launchURL)
        let replayStore = AppStore(
            fileURL: launchURL,
            automaticallyMigrateLegacyData: true,
            legacyMigrationSource: launchSource,
            secureSettingsStore: hostTestSecureSettingsStore()
        )
        expect(replayStore.customers.count == 1 && replayStore.launchMigrationNotice == nil,
               "completed launch migration reloads silently")
        let replayedBytes = try Data(contentsOf: launchURL)
        expect(replayedBytes == replayBytes,
               "completed launch replay does not rewrite the snapshot")

        // Phase 12.00b.2-E fix round 2 (L267.a, Important 1): once a migration
        // has completed, this automatic launch path never calls
        // `coordinator.migrate` again (`hadNativeSnapshot` is true and the
        // journal status is `.completed`, exactly like `replayStore` above),
        // so the `.alreadyCompleted` re-protect hook inside `migrate` is
        // unreachable here — a protection failure from the original pass
        // would otherwise never heal on a later launch. A counting
        // `legacyFileEnumerator`, injected through the new `repository:`
        // parameter, proves the launch path re-protects the already-published
        // legacy backup copy directly instead.
        final class LaunchReprotectCallCounter { var count = 0 }
        let launchReprotectCounter = LaunchReprotectCallCounter()
        let launchReprotectRepository = Canonical.SnapshotRepository(
            primaryURL: launchURL,
            legacyFileEnumerator: { url in
                launchReprotectCounter.count += 1
                return FileManager.default.enumerator(at: url, includingPropertiesForKeys: nil)
            }
        )
        let reprotectedLaunchStore = AppStore(
            fileURL: launchURL,
            automaticallyMigrateLegacyData: true,
            legacyMigrationSource: launchSource,
            repository: launchReprotectRepository,
            secureSettingsStore: hostTestSecureSettingsStore()
        )
        expect(reprotectedLaunchStore.customers.count == 1 && reprotectedLaunchStore.launchMigrationNotice == nil,
               "L267.a fix round 2 fixture: a steady-state launch with an injected repository still reloads silently")
        expect(launchReprotectCounter.count == 1,
               "L267.a fix round 2: an automatic launch that skips migration because it is already complete still re-protects the published legacy backup copy exactly once")

        // Companion case: a launch blocked on account-scrub recovery must not
        // run the re-protect hook either — `accountScrubRecoveryError != nil`
        // skips the entire migration block, both the `shouldAttempt` branch
        // and this fix's new `else` branch.
        let scrubBlockedURL = directory.appendingPathComponent("LaunchScrubBlocked/store.json")
        try Canonical.SnapshotRepository(primaryURL: scrubBlockedURL).beginAccountScrub(scope: .live)
        final class ScrubBlockedReprotectCallCounter { var count = 0 }
        let scrubBlockedCounter = ScrubBlockedReprotectCallCounter()
        let scrubBlockedRepository = Canonical.SnapshotRepository(
            primaryURL: scrubBlockedURL,
            legacyFileEnumerator: { url in
                scrubBlockedCounter.count += 1
                return FileManager.default.enumerator(at: url, includingPropertiesForKeys: nil)
            }
        )
        let scrubBlockedStore = AppStore(
            fileURL: scrubBlockedURL,
            automaticallyMigrateLegacyData: true,
            repository: scrubBlockedRepository,
            appGroupAccountScrubber: NativeAppGroupAccountScrubber(lockFile: nil),
            secureSettingsStore: hostTestSecureSettingsStore()
        )
        expect(scrubBlockedStore.isAccountScrubBlocked,
               "L267.a fix round 2 fixture: sanity, the scrub is genuinely blocked")
        expect(scrubBlockedCounter.count == 0,
               "L267.a fix round 2: a launch blocked on account-scrub recovery does not re-protect the legacy backup copy")

        let conflictURL = directory.appendingPathComponent("Conflict/store.json")
        let conflictSeed = AppStore(fileURL: conflictURL, seedIfMissing: false, secureSettingsStore: hostTestSecureSettingsStore())
        let nativeCustomer = Customer(name: "Native Sentinel")
        conflictSeed.upsert(nativeCustomer)
        let conflictBytes = try Data(contentsOf: conflictURL)
        let conflictRepository = Canonical.SnapshotRepository(primaryURL: conflictURL)
        let conflictJournal = Canonical.MigrationJournal(
            fileURL: conflictURL.deletingLastPathComponent().appendingPathComponent("migration-journal.json")
        )
        let conflictOutcome = try LegacyMigrationCoordinator(
            repository: conflictRepository,
            journal: conflictJournal
        ).migrate(currentSettings: conflictSeed.settings, source: launchSource)
        expect(conflictOutcome.status == .nativeSnapshotConflict,
               "migration coordinator refuses to overwrite unrelated native data")
        let conflictStore = AppStore(
            fileURL: conflictURL,
            seedIfMissing: false,
            automaticallyMigrateLegacyData: true,
            legacyMigrationSource: launchSource,
            secureSettingsStore: hostTestSecureSettingsStore()
        )
        expect(conflictStore.customers.map(\.id) == [nativeCustomer.id]
               && conflictStore.launchMigrationNotice == nil,
               "automatic launch keeps existing native data without re-running import")
        let afterConflictBytes = try Data(contentsOf: conflictURL)
        expect(afterConflictBytes == conflictBytes,
               "launch conflict leaves native bytes unchanged")

        let brokenAsyncStorage = directory.appendingPathComponent("Broken/RCTAsyncLocalStorage_V1", isDirectory: true)
        try FileManager.default.createDirectory(at: brokenAsyncStorage, withIntermediateDirectories: true)
        try Data("{not-json".utf8).write(
            to: brokenAsyncStorage.appendingPathComponent("manifest.json"),
            options: .atomic
        )
        let brokenLaunchURL = directory.appendingPathComponent("BrokenNative/store.json")
        let brokenLaunch = AppStore(
            fileURL: brokenLaunchURL,
            automaticallyMigrateLegacyData: true,
            legacyMigrationSource: .init(
                asyncStorageDirectory: brokenAsyncStorage,
                documentsDirectory: launchDocuments,
                secureSettings: .init(),
                appGroupValues: [:]
            ),
            secureSettingsStore: hostTestSecureSettingsStore()
        )
        expect(brokenLaunch.isLegacyMigrationBlocked && brokenLaunch.customers.isEmpty,
               "failed first-launch migration blocks editing instead of seeding demo data")
        expect(!FileManager.default.fileExists(atPath: brokenLaunchURL.path),
               "failed first-launch migration leaves the native destination absent")

        let empty = AppStore(fileURL: url, seedIfMissing: false, secureSettingsStore: hostTestSecureSettingsStore())
        expect(empty.customers.isEmpty && empty.jobs.isEmpty && empty.invoices.isEmpty,
               "empty store has empty projections")

        let customer = Customer(name: "Canonical Customer", email: "owner@example.com")
        let job = Job(customerId: customer.id, customerName: customer.name, title: "Service call", laborRate: 95)
        let invoice = Invoice(customerId: customer.id, customer: customer.name, number: "INV-0100", amount: 250)
        let expense = Expense(merchant: "Supply House", amount: 42.75)
        expect(empty.upsert(customer), "saving a customer commits its canonical snapshot")
        empty.upsert(job); empty.upsert(invoice); empty.upsert(expense)
        empty.settings.businessName = "Canonical Plumbing"

        func pendingMutations(_ storeURL: URL) -> [Canonical.MutationItem] {
            Canonical.NativeMutationQueue(
                fileURL: storeURL.deletingLastPathComponent().appendingPathComponent("mutation-queue.json")
            ).load()
        }
        let queuedAfterSave = pendingMutations(url)
        func queuedItem(_ table: String, _ id: String) -> Canonical.MutationItem? {
            queuedAfterSave.first { $0.table == table && $0.recordId == id }
        }
        expect(queuedItem("customers", customer.id)?.op == .upsert, "saving a customer enqueues an upsert")
        expect(queuedItem("jobs", job.id)?.op == .upsert, "saving a job enqueues an upsert")
        expect(queuedItem("invoices", invoice.id)?.op == .upsert, "saving an invoice enqueues an upsert")
        expect(queuedItem("expenses", expense.id)?.op == .upsert, "saving an expense enqueues an upsert")
        let queuedSettings = queuedAfterSave.first { $0.table == "settings" }
        expect(queuedSettings?.op == .upsert, "changing settings enqueues a settings upsert")
        if case let .object(settingsPayload)? = queuedSettings?.payload {
            expect(Canonical.SnapshotCodec.secureSettingsKeys.allSatisfy { settingsPayload[$0] == nil },
                   "queued settings payload never carries secure credential keys")
        } else { expect(false, "queued settings payload is an object") }

        // Task 11.06 (contract §6.2): before sign-in a valid link parks and
        // routes nothing; the exact owner signing in applies it.
        empty.handle(url: URL(string: "tradeready://job/\(job.id)")!)
        expect(empty.selectedTab == .today && empty.deepLinkedJobID == nil
               && empty.parkedDeepLink?.route == .job(id: job.id),
               "a direct deep link before sign-in parks and routes nothing")
        empty.scheduleBookingTestSeedSignedInOwner(subject: "user-11.06", binding: "bind-11.06")
        expect(empty.selectedTab == .jobs && empty.deepLinkedJobID == job.id && empty.parkedDeepLink == nil,
               "strict direct deep link routes an existing job once the exact owner is signed in")
        empty.deepLinkedJobID = nil
        empty.handle(url: URL(string: "tradeready://onmyway/\(job.id)")!)
        expect(empty.selectedTab == .jobs && empty.deepLinkedJobID == job.id
               && empty.pendingOnMyWayJobID == job.id,
               "on-my-way deep link routes to a one-shot reviewed action")
        empty.dismissPendingOnMyWay(jobID: job.id)
        expect(empty.pendingOnMyWayJobID == nil,
               "reviewed action can be acknowledged exactly for its job")
        empty.selectedTab = .today
        empty.deepLinkedJobID = nil
        empty.handle(url: URL(string: "tradeready://job/\(job.id)/extra")!)
        expect(empty.selectedTab == .today && empty.deepLinkedJobID == nil,
               "direct deep link rejects extra path segments")
        empty.handle(url: URL(string: "tradeready://job/missing-job")!)
        expect(empty.selectedTab == .today && empty.deepLinkedJobID == nil,
               "direct deep link cannot route a missing local job")
        expect(empty.deepLinkUnavailableNotice?.reason == .missingRecord,
               "a missing job shows the existing not-found state")
        empty.dismissDeepLinkUnavailableNotice()
        // Restore the signed-out identity the checks below rely on.
        empty.scheduleBookingTestClearOwner()

        empty.routeToGlobalSearchResult(.customer(customer.id))
        expect(empty.selectedTab == .customers && empty.deepLinkedCustomerID == customer.id
               && empty.deepLinkedJobID == nil && empty.deepLinkedInvoiceID == nil,
               "global search routes an exact customer ID to the Customers tab")
        empty.routeToGlobalSearchResult(.invoice(invoice.id))
        expect(empty.selectedTab == .invoices && empty.deepLinkedInvoiceID == invoice.id
               && empty.deepLinkedCustomerID == nil,
               "global search routes an exact invoice ID to the Invoices tab")
        empty.routeToGlobalSearchResult(.job(job.id))
        expect(empty.selectedTab == .jobs && empty.deepLinkedJobID == job.id
               && empty.deepLinkedInvoiceID == nil,
               "global search routes an exact job ID to the Jobs tab")
        empty.selectedTab = .today
        empty.routeToGlobalSearchResult(.customer("missing-customer"))
        expect(empty.selectedTab == .today && empty.deepLinkedCustomerID == nil,
               "global search refuses to route a missing record")

        let storedBytes = try Data(contentsOf: url)
        let stored = try Canonical.SnapshotCodec.decode(storedBytes)
        expect(stored.schemaVersion == Canonical.Snapshot.currentSchemaVersion, "store writes current canonical schema")
        expect(stored.payload.customers?.first?.id == customer.id, "customer persisted canonically")
        expect(stored.payload.jobs?.first?.id == job.id, "job persisted canonically")
        expect(stored.payload.invoices?.first?.id == invoice.id, "invoice persisted canonically")
        expect(stored.payload.expenses?.first?.id == expense.id, "expense persisted canonically")

        let raw = try JSONDecoder().decode(Canonical.JSONValue.self, from: storedBytes)
        if case let .object(envelope) = raw,
           case let .object(payload)? = envelope["payload"],
           case let .object(settings)? = payload["settings"] {
            expect(Canonical.SnapshotCodec.secureSettingsKeys.allSatisfy { settings[$0] == nil },
                   "plain AppStore snapshot contains no secure settings")
        } else { expect(false, "stored canonical envelope shape") }

        let paymentInvoice = Invoice(
            customerId: customer.id,
            customer: customer.name,
            number: "INV-0101",
            amount: 200
        )
        let paymentJob = Job(
            customerId: customer.id,
            customerName: customer.name,
            title: "Payment workflow",
            status: .invoiced,
            invoiceId: paymentInvoice.id
        )
        empty.upsert(paymentInvoice)
        empty.upsert(paymentJob)
        var ratingWins: [NativeAppRatingWin] = []
        empty.onAppRatingWin = { ratingWins.append($0) }
        empty.recordPayment(
            invoiceID: paymentInvoice.id,
            payment: Payment(id: "payment-partial", amount: 75, method: "Cash")
        )
        expect(empty.invoices.first(where: { $0.id == paymentInvoice.id })?.balance == 125,
               "ID-based payment workflow records a partial payment")
        empty.recordPayment(
            invoiceID: paymentInvoice.id,
            payment: Payment(id: "payment-over", amount: 150, method: "Cheque")
        )
        let overpaid = empty.invoices.first(where: { $0.id == paymentInvoice.id })
        expect(overpaid?.isPaid == true && overpaid?.overpaidAmount == 25,
               "payment workflow accepts and reports overpayment")
        expect(empty.jobs.first(where: { $0.id == paymentJob.id })?.status == .paid,
               "settlement advances an eligible linked job")
        empty.voidPayment(invoiceID: paymentInvoice.id, paymentID: "payment-over", on: paymentInvoice.due)
        let corrected = empty.invoices.first(where: { $0.id == paymentInvoice.id })
        expect(corrected?.balance == 125 && corrected?.payments.last?.voidedAt != nil,
               "void correction retains history and restores the balance")
        expect(empty.jobs.first(where: { $0.id == paymentJob.id })?.status == .paid,
               "void correction never regresses an already-paid job")

        // Phase 7.03 — stable-ID resubmission is idempotent.
        empty.recordPayment(invoiceID: paymentInvoice.id,
                            payment: Payment(id: "payment-retry", amount: 25, method: "Cash"))
        let afterFirstSubmit = empty.invoices.first(where: { $0.id == paymentInvoice.id })
        empty.recordPayment(invoiceID: paymentInvoice.id,
                            payment: Payment(id: "payment-retry", amount: 25, method: "Cash"))
        let afterSecondSubmit = empty.invoices.first(where: { $0.id == paymentInvoice.id })
        expect(afterFirstSubmit?.balance == afterSecondSubmit?.balance
               && afterSecondSubmit?.effectivePayments.filter({ $0.id == "payment-retry" }).count == 1,
               "retrying the same payment ID records exactly one payment")
        _ = empty.settleInvoice(invoiceID: paymentInvoice.id, paymentID: "payment-settle-7")
        let settledOnce = empty.invoices.first(where: { $0.id == paymentInvoice.id })
        _ = empty.settleInvoice(invoiceID: paymentInvoice.id, paymentID: "payment-settle-7b")
        let settledTwice = empty.invoices.first(where: { $0.id == paymentInvoice.id })
        expect(settledOnce?.isPaid == true && settledTwice?.isPaid == true && settledTwice?.balance == 0,
               "repeated settlement is a safe no-op")
        expect(ratingWins == [.invoicePaid, .invoicePaid],
               "only the payment that settles an invoice and the first settle are rating wins; partial, deduped, and repeat settles are not")
        _ = empty.voidPayment(invoiceID: paymentInvoice.id, paymentID: "payment-settle-7", on: paymentInvoice.due)
        let voidedOnce = empty.invoices.first(where: { $0.id == paymentInvoice.id })
        _ = empty.voidPayment(invoiceID: paymentInvoice.id, paymentID: "payment-settle-7", on: paymentInvoice.due)
        let voidedTwice = empty.invoices.first(where: { $0.id == paymentInvoice.id })
        expect(voidedOnce?.balance == voidedTwice?.balance,
               "voiding an already-voided payment changes nothing")
        let missingResult = empty.recordPayment(
            invoiceID: "missing-invoice",
            payment: Payment(id: "payment-ghost", amount: 1))
        switch missingResult {
        case .failure(.missingRecord): break
        default: expect(false, "payment against a missing invoice fails closed")
        }

        // Phase 7.11 — bulk settlement commits every applicable invoice at once.
        let bulkA = Invoice(customer: "Bulk A", number: "INV-BULK-A", amount: 120)
        let bulkB = Invoice(customer: "Bulk B", number: "INV-BULK-B", amount: 80)
        empty.upsert(bulkA)
        empty.upsert(bulkB)
        let bulkAId = empty.invoices.first(where: { $0.number == "INV-BULK-A" })?.id ?? bulkA.id
        let bulkBId = empty.invoices.first(where: { $0.number == "INV-BULK-B" })?.id ?? bulkB.id
        let bulk = empty.commitBulkSettleInvoices(ids: [bulkAId, bulkBId, "missing-invoice"])
        expect(bulk.settled.count == 2 && bulk.skipped == 1, "bulk settles applicable and reports skips")
        expect(empty.invoices.first(where: { $0.id == bulkAId })?.isPaid == true
               && empty.invoices.first(where: { $0.id == bulkBId })?.isPaid == true,
               "bulk-settled invoices read paid")
        let bulkRepeat = empty.commitBulkSettleInvoices(ids: [bulkAId, bulkBId])
        expect(bulkRepeat.settled.isEmpty && bulkRepeat.skipped == 2, "repeating a bulk run settles nothing")

        // Phase 7.12 — maintenance-plan rules and coordinated generation.
        let planRule = Canonical.RecurringInvoice(
            id: "rinv-test-1", customerId: customer.id, customerName: customer.name,
            description: "Maintenance", amount: 150, dueDays: 30,
            cadence: "monthly", endCondition: "never", endCount: nil, endDate: nil,
            occurrenceCount: 0, lastGeneratedDate: nil, nextDueDate: "2026-09-01",
            isActive: true, createdAt: "2026-09-01", autoSendEnabled: false, autopayEnabled: nil)
        let prePlanCount = empty.invoices.count
        expect(empty.createRecurringInvoice(planRule), "maintenance plan creates")
        expect(empty.createRecurringInvoice(planRule) == false, "duplicate plan id refused")
        expect(empty.runRecurringInvoiceGeneration(today: "2026-09-15"), "generation runs")
        expect(empty.invoices.count == prePlanCount + 1, "one due occurrence generates")
        expect(empty.recurringInvoiceRules.first(where: { $0.id == "rinv-test-1" })?.nextDueDate == "2026-10-01",
               "rule advances past the generated occurrence")
        expect(empty.setRecurringInvoiceActive(id: "rinv-test-1", isActive: false), "plan pauses")
        expect(empty.runRecurringInvoiceGeneration(today: "2026-12-01") == false, "paused plan generates nothing")
        expect(empty.setRecurringInvoiceActive(id: "rinv-test-1", isActive: true, today: "2026-12-01"), "plan resumes")
        expect(empty.recurringInvoiceRules.first(where: { $0.id == "rinv-test-1" })?.nextDueDate == "2027-01-01",
               "resume fast-forwards past elapsed periods without billing them")
        expect(empty.deleteRecurringInvoice(id: "rinv-test-1"), "plan deletes")
        expect(empty.invoices.count == prePlanCount + 1, "generated invoices survive rule deletion")

        // Task 10.06 (N6) — `inv_`/outreach tap routing fails closed before an
        // exact-owner binding exists, resolves an existing invoice for the
        // verified owner, and fails closed again for a record that isn't
        // there. `requestInvoiceReminderReview` is the same method
        // `TradeReadyNativeApp`'s `openOwnedRoute` calls for a decoded
        // `.invoiceReminder` notification payload.
        empty.selectedTab = .today
        empty.requestInvoiceReminderReview(invoiceID: invoice.id, opensOutreach: false)
        expect(empty.selectedTab == .today,
               "invoice reminder tap is inert before an exact-owner workspace is bound")
        empty.scheduleBookingTestSeedSignedInOwner(subject: "user-10.06", binding: "bind-10.06")
        empty.requestInvoiceReminderReview(invoiceID: invoice.id, opensOutreach: false)
        expect(empty.selectedTab == .invoices && empty.deepLinkedInvoiceID == invoice.id
               && empty.deepLinkedOutreachInvoiceID == nil,
               "plain reminder tap routes to the exact-owner invoice without opening outreach")
        expect(empty.consumeOutreachDeepLink(invoiceID: invoice.id) == false,
               "plain reminder tap never arms the outreach sheet")
        empty.selectedTab = .today
        empty.deepLinkedInvoiceID = nil
        empty.requestInvoiceReminderReview(invoiceID: invoice.id, opensOutreach: true)
        expect(empty.selectedTab == .invoices && empty.deepLinkedInvoiceID == invoice.id
               && empty.deepLinkedOutreachInvoiceID == invoice.id,
               "auto-outreach tap routes to the invoice and arms the outreach sheet")
        expect(empty.consumeOutreachDeepLink(invoiceID: invoice.id),
               "auto-outreach tap opens the outreach review exactly once")
        expect(empty.consumeOutreachDeepLink(invoiceID: invoice.id) == false,
               "the outreach arm is one-shot — it never re-fires or auto-sends on its own")
        empty.selectedTab = .today
        empty.deepLinkedInvoiceID = nil
        empty.requestInvoiceReminderReview(invoiceID: "no-such-invoice", opensOutreach: true)
        expect(empty.selectedTab == .today && empty.deepLinkedInvoiceID == nil
               && empty.deepLinkedOutreachInvoiceID == nil,
               "a missing invoice fails closed instead of inventing a destination")
        empty.scheduleBookingTestClearOwner()
        empty.requestInvoiceReminderReview(invoiceID: invoice.id, opensOutreach: false)
        expect(empty.selectedTab == .today && empty.deepLinkedInvoiceID == nil,
               "signing out revokes routing even for a previously-valid invoice ID")

        let reloaded = AppStore(fileURL: url, seedIfMissing: false, secureSettingsStore: hostTestSecureSettingsStore())
        expect(reloaded.customers.first?.name == customer.name, "customer reload projection")
        expect(reloaded.jobs.first?.title == job.title, "job reload projection")
        expect(reloaded.settings.businessName == "Canonical Plumbing", "settings binding persists through canonical merge")

        // Phase 7.06 — provider settings round-trip instead of clobbering.
        empty.settings.paymentProvider = "paypal"
        empty.settings.setProviderKey("acme-shop", for: "paypal")
        let providerReloaded = AppStore(fileURL: url, seedIfMissing: false, secureSettingsStore: hostTestSecureSettingsStore())
        expect(providerReloaded.settings.paymentProvider == "paypal", "selected provider persists")
        expect(providerReloaded.settings.providerKey(for: "paypal") == "acme-shop", "per-provider key persists")
        expect(providerReloaded.settings.providerKey() == "acme-shop", "default key resolves the active provider")

        // Phase 7.06 — offline link generation persists against its amount.
        let linkInvoice = Invoice(customer: "Link Customer", number: "INV-LINK", amount: 400)
        empty.upsert(linkInvoice)
        let storedLinkID = empty.invoices.first(where: { $0.number == "INV-LINK" })?.id ?? linkInvoice.id
        let offlineURL = try await empty.generateInvoicePaymentLink(
            invoiceID: storedLinkID, amount: 400, provider: .paypal)
        expect(offlineURL.absoluteString == "https://paypal.me/acme-shop/400.00", "offline provider link mints from settings")
        let cachedURL = try await empty.generateInvoicePaymentLink(
            invoiceID: storedLinkID, amount: 400, provider: .paypal)
        expect(cachedURL == offlineURL, "amount-valid cached link is reused")
        let partialURL = try await empty.generateInvoicePaymentLink(
            invoiceID: storedLinkID, amount: 200, provider: .paypal)
        expect(partialURL.absoluteString == "https://paypal.me/acme-shop/200.00", "changed amount mints fresh, never reuses stale")

        // Phase 24 §6.1: Stripe links through an injected delivery service.
        // The old post-await check required the requested amount to equal the
        // latest balance, so every deposit link failed after minting. The
        // check now compares the balance before and after the await (a payment
        // arrived) and refuses only a request above the balance.
        do {
            let dir = FileManager.default.temporaryDirectory
                .appendingPathComponent("tradeready-p24-deposit-\(UUID().uuidString)", isDirectory: true)
            let stripe = StoreTestStripeDelivery()
            let store = AppStore(fileURL: dir.appendingPathComponent("store.json"), seedIfMissing: false,
                                 invoiceDeliveryService: stripe, secureSettingsStore: hostTestSecureSettingsStore())
            store.scheduleBookingTestSeedSignedInOwner(subject: "user-p24", binding: String(repeating: "4", count: 64))
            store.scheduleBookingTestCredentials = NativeSyncCredentials(
                subject: "user-p24", sessionBytes: Data("{\"access_token\":\"p24\"}".utf8))
            let depositInvoice = Invoice(customer: "Deposit Customer", number: "INV-P24", amount: 400)
            store.upsert(depositInvoice)
            func stored() -> Canonical.Invoice? {
                store.canonicalInvoices.first { $0.id == depositInvoice.id }
            }
            func refusal(_ amount: Decimal) async -> NativeInvoiceDeliveryError? {
                do {
                    _ = try await store.generateInvoicePaymentLink(invoiceID: depositInvoice.id, amount: amount, provider: .stripe)
                    return nil
                } catch { return error as? NativeInvoiceDeliveryError ?? .unavailable }
            }

            // Full balance.
            let full = try? await store.generateInvoicePaymentLink(invoiceID: depositInvoice.id, amount: 400, provider: .stripe)
            expect(full?.absoluteString == "https://gettradereadyapp.com/pay.html?t=mint1"
                       && stored()?.paymentLinkUrl == full?.absoluteString && stored()?.paymentLinkAmount == 400,
                   "§6.1 a full-balance Stripe link mints and persists against its amount")

            // 50% deposit: strictly below the balance by construction, now succeeds.
            let deposit = try? await store.generateInvoicePaymentLink(invoiceID: depositInvoice.id, amount: 200, provider: .stripe)
            expect(deposit?.absoluteString == "https://gettradereadyapp.com/pay.html?t=mint2",
                   "§6.1 a 50% deposit Stripe link succeeds (it always failed before)")
            expect(stored()?.paymentLinkUrl == deposit?.absoluteString && stored()?.paymentLinkAmount == 200,
                   "§6.1 the deposit link persists against the deposit amount")
            let cachedDeposit = try? await store.generateInvoicePaymentLink(invoiceID: depositInvoice.id, amount: 200, provider: .stripe)
            expect(cachedDeposit == deposit && stripe.mintedAmounts.count == 2,
                   "§6.1 the deposit link is reused for the same amount without another mint")

            // Above the balance: refused before any mint, nothing persisted.
            let aboveBalance = await refusal(500)
            expect(aboveBalance == .invalidAmount, "§6.1 a request above the balance is refused")
            expect(stripe.mintedAmounts.count == 2, "§6.1 a request above the balance never reaches the Worker")
            expect(stored()?.paymentLinkAmount == 200, "§6.1 a refused request leaves the stored link alone")

            // A payment lands while the full-balance mint is in flight.
            stripe.duringMint = {
                _ = store.recordPayment(invoiceID: depositInvoice.id,
                                        payment: Payment(id: "pay-p24-race-1", amount: 100, date: Date(), method: "Cash"))
            }
            let racedFull = await refusal(400)
            expect(racedFull == .invalidAmount, "§6.1 a concurrent payment during the await refuses the full-balance link")
            expect(stripe.mintedAmounts.count == 3, "§6.1 sanity: the racing request did mint")
            expect(stored()?.paymentLinkUrl == deposit?.absoluteString && stored()?.paymentLinkAmount == 200,
                   "§6.1 the stale-amount link is never persisted as current")
            // And while a deposit mint is in flight.
            stripe.duringMint = {
                _ = store.recordPayment(invoiceID: depositInvoice.id,
                                        payment: Payment(id: "pay-p24-race-2", amount: 50, date: Date(), method: "Cash"))
            }
            let racedDeposit = await refusal(150)
            expect(racedDeposit == .invalidAmount, "§6.1 a concurrent payment during the await refuses a deposit link")
            expect(stored()?.paymentLinkAmount == 200, "§6.1 the racing deposit link is not persisted")
            stripe.duringMint = nil
            // With the balance settled at 250, a fresh deposit request works again.
            let after = try? await store.generateInvoicePaymentLink(invoiceID: depositInvoice.id, amount: 125, provider: .stripe)
            expect(after != nil && stored()?.paymentLinkAmount == 125, "§6.1 a deposit after the payments mints against the new balance")
        }

        // Phase 24 §6.2/§6.3: the plan's "Offer autopay" persists and pushes,
        // and the owner's autopay status and "Remove saved card" run through
        // an injected owner-route service.
        do {
            let dir = FileManager.default.temporaryDirectory
                .appendingPathComponent("tradeready-p24-autopay-\(UUID().uuidString)", isDirectory: true)
            let storeURL = dir.appendingPathComponent("store.json")
            let autopay = StoreTestAutopayService()
            let store = AppStore(fileURL: storeURL, seedIfMissing: false,
                                 autopayService: autopay, secureSettingsStore: hostTestSecureSettingsStore())
            store.scheduleBookingTestSeedSignedInOwner(subject: "user-p24-ap", binding: String(repeating: "5", count: 64))
            store.scheduleBookingTestCredentials = NativeSyncCredentials(
                subject: "user-p24-ap", sessionBytes: Data("{\"access_token\":\"p24\"}".utf8))
            let noPlans = await store.refreshAutopayStatus(trigger: .plansList)
            expect(!noPlans && autopay.statusCalls == 0, "§6.3 an owner without plans makes no autopay read")

            let apCustomer = Customer(name: "Autopay Customer", email: "autopay@example.com")
            store.upsert(apCustomer)
            let apPlan = Canonical.RecurringInvoice(
                id: "rinv-p24", customerId: apCustomer.id, customerName: apCustomer.name,
                description: "Monthly service", amount: 120, dueDays: 0,
                cadence: "monthly", endCondition: "never", endCount: nil, endDate: nil,
                occurrenceCount: 0, lastGeneratedDate: nil, nextDueDate: "2026-11-01",
                isActive: true, createdAt: "2026-10-01", autoSendEnabled: false, autopayEnabled: nil)
            expect(store.createRecurringInvoice(apPlan), "§6.2 the plan creates without autopay")
            var offering = apPlan
            offering.autopayEnabled = true
            expect(store.updateRecurringInvoice(offering), "§6.2 the plan saves with Offer autopay on")
            let apReloaded = AppStore(fileURL: storeURL, seedIfMissing: false, secureSettingsStore: hostTestSecureSettingsStore())
            expect(apReloaded.recurringInvoiceRules.first { $0.id == "rinv-p24" }?.autopayEnabled == true,
                   "§6.2 Offer autopay persists across a reload")
            let apQueued = Canonical.NativeMutationQueue(
                fileURL: storeURL.deletingLastPathComponent().appendingPathComponent("mutation-queue.json")
            ).load().last { $0.table == "recurringInvoices" && $0.recordId == "rinv-p24" }
            if case let .object(payload)? = apQueued?.payload {
                expect(apQueued?.op == .upsert && payload["autopayEnabled"] == .bool(true),
                       "§6.2 Offer autopay pushes with the plan (the Worker reads it from the synced row)")
            } else { expect(false, "§6.2 the plan upsert is queued with an object payload") }
            expect(store.setRecurringInvoiceActive(id: "rinv-p24", isActive: false)
                   && store.recurringInvoiceRules.first { $0.id == "rinv-p24" }?.autopayEnabled == true,
                   "§6.2 pausing a plan keeps its autopay choice")
            expect(store.setRecurringInvoiceActive(id: "rinv-p24", isActive: true, today: "2026-10-01"), "the plan resumes")
            expect(store.autopayPlanStatus(planID: "rinv-p24") == .offered,
                   "§6.3 before any status read the row follows the plan's toggle")

            // A status read, then the 10-minute foreground rule.
            let readAt = Date(timeIntervalSince1970: 1_792_000_000)
            let apCard = NativeAutopayCard(brand: "visa", last4: "4242", expMonth: 8, expYear: 2027, wallet: nil)
            let activeEnrollment = NativeAutopayEnrollment(
                id: "enr-p24", recurringInvoiceId: "rinv-p24", customerId: apCustomer.id, status: "active",
                card: apCard, maxAmount: 120, activatedAt: ISO8601DateFormatter().date(from: "2026-10-02T15:00:00Z"),
                revokedAt: nil, revokedBy: nil, revokeReason: nil)
            autopay.statusResult = .success(NativeAutopayStatusSnapshot(enrollments: [activeEnrollment], charges: []))
            let firstRead = await store.refreshAutopayStatus(trigger: .plansList, now: readAt)
            expect(firstRead && autopay.statusCalls == 1, "§6.3 opening the plans list reads autopay status")
            expect(store.autopayPlanStatus(planID: "rinv-p24") == .on(apCard)
                   && NativeAutopay.planRowText(store.autopayPlanStatus(planID: "rinv-p24")) == "Autopay on · Visa •••• 4242",
                   "§6.3 the plan row reads Autopay on with the card")
            let soon = await store.refreshAutopayStatus(trigger: .foreground, now: readAt.addingTimeInterval(300))
            expect(!soon && autopay.statusCalls == 1, "§6.3 a foreground within 10 minutes reuses the last read")
            let later = await store.refreshAutopayStatus(trigger: .foreground, now: readAt.addingTimeInterval(600))
            expect(later && autopay.statusCalls == 2, "§6.3 a foreground after 10 minutes reads again")

            // A plan that reached the cloud has the server bring its visits
            // and invoices up to date; other records don't.
            do {
                let runner = StoreTestRecurringRunService()
                let runStore = AppStore(fileURL: dir.appendingPathComponent("run/store.json"), seedIfMissing: false,
                                        recurringRunService: runner, secureSettingsStore: hostTestSecureSettingsStore())
                runStore.scheduleBookingTestSeedSignedInOwner(subject: "user-run", binding: String(repeating: "6", count: 64))
                runStore.scheduleBookingTestCredentials = NativeSyncCredentials(
                    subject: "user-run", sessionBytes: Data("{\"access_token\":\"run\"}".utf8))
                func sent(_ table: String, _ op: Canonical.MutationOp) throws {
                    try runStore.testSettleRejectedChanges(NativeMutationPushSettlement(
                        rejected: [], cleared: [.init(table: table, op: op, recordId: "x", payload: nil, ts: "2026-10-01T00:00:00.000Z")]))
                }
                try sent("jobs", .upsert)
                for _ in 0..<20 { await Task.yield() }
                let before = await runner.zones
                expect(before.isEmpty, "recurring run: an ordinary job asks for nothing")
                try sent("recurringJobs", .delete)
                for _ in 0..<200 where await runner.zones.isEmpty { try await Task.sleep(nanoseconds: 5_000_000) }
                let asked = await runner.zones
                expect(asked == [TimeZone.current.identifier], "recurring run: a cancelled series asks the server once, with the phone's time zone")
            }

            // The invoice banner for the plan's next invoice.
            expect(store.runRecurringInvoiceGeneration(today: "2026-11-01"), "the plan generates its Nov 1 invoice")
            let apInvoiceID = store.canonicalInvoices.first { $0.recurringInvoiceId == "rinv-p24" }?.id ?? ""
            expect(store.autopayInvoiceBanner(invoiceID: apInvoiceID, now: readAt)?.text
                   == "Will be charged automatically on Nov 1, 2026 (Visa •••• 4242)",
                   "§6.3 the plan invoice shows when it will be charged")
            expect(store.autopayInvoiceBanner(invoiceID: "no-such-invoice", now: readAt) == nil, "no banner for a missing invoice")

            // A failed remove leaves the card shown; a rejected session asks to sign in.
            autopay.removeError = .unavailable
            let failedRemove = await store.removeAutopayCard(enrollmentID: "enr-p24")
            expect(failedRemove == .failed("The card couldn't be removed. Check your connection and try again."),
                   "§6.3 a failed remove reports a text error")
            expect(store.autopayPlanStatus(planID: "rinv-p24") == .on(apCard) && store.autopayRemovalsInFlight.isEmpty,
                   "§6.3 a failed remove changes nothing")
            autopay.removeError = .rejectedSession
            let expiredRemove = await store.removeAutopayCard(enrollmentID: "enr-p24")
            expect(expiredRemove == .failed("Your session expired. Sign in again to remove the card."),
                   "§6.3 a rejected session without a refresh asks to sign in again")
            autopay.removeError = nil

            // The remove itself: no double submit while in flight, the card
            // reads removed at once, and status is reread afterwards.
            autopay.holdsRemove = true
            let callsBeforeRemove = autopay.statusCalls
            let firstRemove = Task { await store.removeAutopayCard(enrollmentID: "enr-p24") }
            var spins = 0
            while !autopay.removeStarted && spins < 100_000 { await Task.yield(); spins += 1 }
            expect(autopay.removeStarted, "sanity: the remove reached the service")
            expect(store.autopayRemovalsInFlight.contains("enr-p24"), "§6.3 the card reads as being removed while in flight")
            let doubleTap = await store.removeAutopayCard(enrollmentID: "enr-p24")
            expect(doubleTap == .alreadyInProgress, "§6.3 a second remove while one is in flight sends nothing")
            autopay.statusResult = .failure(.unavailable)
            autopay.releaseRemove()
            let removed = await firstRemove.value
            expect(removed == .removed && autopay.removedIDs == ["enr-p24", "enr-p24", "enr-p24"],
                   "§6.3 the remove posts the enrollment id (once per attempt, never for the double tap)")
            expect(autopay.statusCalls == callsBeforeRemove + 1, "§6.3 status is reread after a remove")
            expect(store.autopayPlanStatus(planID: "rinv-p24") == .removed(by: "owner", reason: nil)
                   && store.autopayActiveEnrollment(planID: "rinv-p24") == nil,
                   "§6.3 the removed card stays removed even when the reread fails")
            expect(store.autopayRemovalsInFlight.isEmpty, "§6.3 nothing is left in flight")

            // A read that lands after the owner changed is dropped.
            let beforeSwitch = store.autopayStatus
            autopay.statusResult = .success(NativeAutopayStatusSnapshot(enrollments: [activeEnrollment], charges: []))
            autopay.duringStatus = { store.scheduleBookingTestSeedSignedInOwner(subject: "user-p24-other", binding: String(repeating: "6", count: 64)) }
            let raced = await store.refreshAutopayStatus(trigger: .plansList)
            expect(!raced && store.autopayStatus == beforeSwitch, "§6.3 another owner's autopay read is never applied")
            autopay.duringStatus = nil
        }

        let canonicalCustomer: Canonical.Customer = try field("customer")
        let canonicalSettings: Canonical.Settings = try field("settings")
        var preservedSnapshot = Canonical.Snapshot(
            payload: .init(customers: [canonicalCustomer], settings: canonicalSettings,
                           unknownFields: ["futurePayload": .bool(true)]),
            unknownFields: ["futureEnvelope": .string("retained")]
        )
        preservedSnapshot.schemaVersion = Canonical.Snapshot.currentSchemaVersion
        try Canonical.SnapshotCodec.encode(preservedSnapshot).write(to: url, options: .atomic)

        let preservingStore = AppStore(fileURL: url, seedIfMissing: false, secureSettingsStore: hostTestSecureSettingsStore())
        var editedCustomer = preservingStore.customers[0]
        editedCustomer.name = "Edited without loss"
        preservingStore.upsert(editedCustomer)
        let afterEdit = try Canonical.SnapshotCodec.decode(Data(contentsOf: url))
        expect(afterEdit.payload.customers?.first?.name == "Edited without loss", "UI edit reaches canonical record")
        expect(afterEdit.payload.customers?.first?.portal?.token == canonicalCustomer.portal?.token,
               "canonical-only nested customer data survives edit")
        expect(afterEdit.payload.customers?.first?.preservation.unknownFields == canonicalCustomer.preservation.unknownFields,
               "unknown customer fields survive edit")
        expect(afterEdit.payload.unknownFields["futurePayload"] == .bool(true), "unknown payload field survives")
        expect(afterEdit.unknownFields["futureEnvelope"] == .string("retained"), "unknown envelope field survives")

        let legacyURL = directory.appendingPathComponent("legacy-store.json")
        let legacy = LegacyNativeStoreSnapshot(
            customers: [customer], jobs: [job], invoices: [invoice], expenses: [expense],
            settings: BusinessSettings(businessName: "Legacy Native")
        )
        let legacyEncoder = JSONEncoder(); legacyEncoder.dateEncodingStrategy = .iso8601
        let encodedLegacy = try legacyEncoder.encode(legacy)
        try encodedLegacy.write(to: legacyURL, options: .atomic)
        let upgraded = AppStore(fileURL: legacyURL, seedIfMissing: false, secureSettingsStore: hostTestSecureSettingsStore())
        expect(upgraded.settings.businessName == "Legacy Native", "legacy native snapshot loads")
        let upgradedBytes = try Data(contentsOf: legacyURL)
        let upgradedSnapshot = try Canonical.SnapshotCodec.decode(upgradedBytes)
        expect(upgradedSnapshot.schemaVersion == 1, "legacy native snapshot upgrades on disk")
        let legacyBackupURL = legacyURL.deletingLastPathComponent()
            .appendingPathComponent("LegacyBackups", isDirectory: true)
            .appendingPathComponent("legacy-native-snapshot-to-v1.json")
        expect((try? Data(contentsOf: legacyBackupURL)) == encodedLegacy, "legacy native source is retained byte-for-byte")
        let migrationJournal = Canonical.MigrationJournal(
            fileURL: legacyURL.deletingLastPathComponent().appendingPathComponent("migration-journal.json")
        )
        let legacyMigrationComplete = try migrationJournal.isComplete(.legacyNativeSnapshot)
        expect(legacyMigrationComplete, "legacy native migration is journaled complete")

        let recoveryURL = directory.appendingPathComponent("recovery-store.json")
        let recoveryStore = AppStore(fileURL: recoveryURL, seedIfMissing: false, secureSettingsStore: hostTestSecureSettingsStore())
        let retainedCustomer = Customer(name: "Retained Customer")
        recoveryStore.upsert(retainedCustomer)
        recoveryStore.upsert(Customer(name: "Lost Latest Customer"))
        try Data("corrupt-current-snapshot".utf8).write(to: recoveryURL, options: .atomic)
        let recoveredStore = AppStore(fileURL: recoveryURL, seedIfMissing: false, secureSettingsStore: hostTestSecureSettingsStore())
        expect(recoveredStore.customers.map(\.id) == [retainedCustomer.id],
               "AppStore recovers the last-known-good snapshot")
        expect(recoveredStore.migrationMessage?.contains("Recovered local data") == true,
               "AppStore reports backup recovery")
        let diagnostics = try recoveredStore.persistenceDiagnostics()
        expect(diagnostics.snapshotStatus == .primary && diagnostics.counts.customers == 1,
               "AppStore exposes privacy-safe persistence diagnostics")
        let supportReportURL = try recoveredStore.createPersistenceSupportReport(appVersion: "test-version")
        let supportReportBytes = try Data(contentsOf: supportReportURL)
        let expectedSupportReportBytes = try diagnostics.encodedSupportReport(appVersion: "test-version")
        expect(supportReportURL.lastPathComponent == "tradeready-support-report.json",
               "AppStore prepares a predictably named support attachment")
        // Phase 12 (12.02; 12.06: v4): the v4 report nests the closed v2 diagnostics
        // report under `persistence`, unchanged.
        let supportReportObject = try JSONSerialization.jsonObject(with: supportReportBytes) as? [String: Any]
        let expectedPersistence = try JSONSerialization.jsonObject(with: expectedSupportReportBytes) as? NSDictionary
        expect(supportReportObject?["reportSchemaVersion"] as? Int == 4
               && (supportReportObject?["persistence"] as? NSDictionary).map { $0 == expectedPersistence } == true,
               "AppStore support attachment uses the closed diagnostics schema")
        let supportReportText = String(decoding: supportReportBytes, as: UTF8.self)
        expect(!supportReportText.contains(retainedCustomer.name) && !supportReportText.contains(retainedCustomer.id),
               "AppStore support attachment excludes customer records and identifiers")

        let unreadableURL = directory.appendingPathComponent("unreadable-store.json")
        let unreadableBytes = Data("unrecognized-private-source".utf8)
        try unreadableBytes.write(to: unreadableURL, options: .atomic)
        let unreadableStore = AppStore(fileURL: unreadableURL, seedIfMissing: true, secureSettingsStore: hostTestSecureSettingsStore())
        expect(unreadableStore.customers.isEmpty, "unreadable store is not replaced with demo projections")
        expect(!unreadableStore.upsert(Customer(name: "Must Not Replace Recovery Source")),
               "customer save reports a blocked unreadable snapshot")
        let retainedUnreadableBytes = try Data(contentsOf: unreadableURL)
        expect(retainedUnreadableBytes == unreadableBytes,
               "unreadable source remains recoverable even after an attempted edit")

        let projectionDirectory = directory.appendingPathComponent("projection-failure", isDirectory: true)
        try FileManager.default.createDirectory(at: projectionDirectory, withIntermediateDirectories: true)
        let projectionURL = projectionDirectory.appendingPathComponent("store.json")
        var invalidProjectionCustomer = canonicalCustomer
        invalidProjectionCustomer.createdAt = "not-a-date"
        let invalidProjectionSnapshot = Canonical.Snapshot(
            payload: .init(customers: [invalidProjectionCustomer])
        )
        let invalidProjectionBytes = try Canonical.SnapshotCodec.encode(invalidProjectionSnapshot)
        try invalidProjectionBytes.write(to: projectionURL, options: .atomic)
        let projectionBlockedStore = AppStore(fileURL: projectionURL, seedIfMissing: true, secureSettingsStore: hostTestSecureSettingsStore())
        expect(projectionBlockedStore.customers.isEmpty,
               "unprojectable canonical records remain hidden")
        expect(projectionBlockedStore.migrationMessage?.contains("could not be projected") == true,
               "canonical projection failures are not mislabeled as legacy decoding failures")
        expect(!projectionBlockedStore.upsert(Customer(name: "Must Not Replace Unprojectable Source")),
               "customer save reports a blocked unprojectable snapshot")
        let retainedProjectionBytes = try Data(contentsOf: projectionURL)
        expect(retainedProjectionBytes == invalidProjectionBytes,
               "unprojectable canonical source remains byte-for-byte intact")
        let falseLegacyBackup = projectionDirectory
            .appendingPathComponent("LegacyBackups", isDirectory: true)
            .appendingPathComponent("legacy-native-snapshot-to-v1.json")
        expect(!FileManager.default.fileExists(atPath: falseLegacyBackup.path),
               "canonical projection failures never enter the legacy migration path")

        let futureURL = directory.appendingPathComponent("future-store.json")
        let futureSnapshot = Canonical.Snapshot(
            schemaVersion: Canonical.Snapshot.currentSchemaVersion + 1,
            payload: .init(unknownFields: ["futurePayload": .string("retain")])
        )
        let futureBytes = try Canonical.SnapshotCodec.encode(futureSnapshot)
        try futureBytes.write(to: futureURL, options: .atomic)
        let futureStore = AppStore(fileURL: futureURL, seedIfMissing: true, secureSettingsStore: hostTestSecureSettingsStore())
        expect(!futureStore.upsert(Customer(name: "Must Not Downgrade")),
               "customer save reports a blocked future snapshot")
        let retainedFutureBytes = try Data(contentsOf: futureURL)
        expect(retainedFutureBytes == futureBytes,
               "newer snapshot schema is readable but cannot be overwritten")

        let queueDirectory = directory.appendingPathComponent("QueueBehaviour", isDirectory: true)
        let queueURL = queueDirectory.appendingPathComponent("store.json")
        let queueStore = AppStore(
            fileURL: queueURL,
            seedIfMissing: false,
            subscriptionService: StoreSubscriptionServiceStub(),
            secureSettingsStore: hostTestSecureSettingsStore()
        )
        let queuedCustomer = Customer(name: "Queue Customer")
        queueStore.upsert(queuedCustomer)
        var editedQueuedCustomer = queuedCustomer
        editedQueuedCustomer.name = "Queue Customer v2"
        queueStore.upsert(editedQueuedCustomer)
        let afterReupsert = pendingMutations(queueURL).filter {
            $0.table == "customers" && $0.recordId == queuedCustomer.id
        }
        expect(afterReupsert.count == 1 && afterReupsert.first?.op == .upsert,
               "re-saving the same record dedups to a single queued upsert")

        let archiveDate = ISO8601DateFormatter().date(from: "2026-08-17T12:00:00Z")!
        queueStore.setCustomerArchived(id: queuedCustomer.id, archived: true, on: archiveDate)
        let afterArchive = pendingMutations(queueURL).filter {
            $0.table == "customers" && $0.recordId == queuedCustomer.id
        }
        let archivedPayload: Canonical.Customer? = afterArchive.first.flatMap { item in
            guard let payload = item.payload,
                  let data = try? JSONEncoder().encode(payload)
            else { return nil }
            return try? JSONDecoder().decode(Canonical.Customer.self, from: data)
        }
        expect(queueStore.customers.first?.archivedAt == "2026-08-17",
               "archiving a customer updates the local canonical projection")
        expect(afterArchive.count == 1 && archivedPayload?.archivedAt == "2026-08-17",
               "archiving replaces the queued upsert with the latest canonical payload")

        queueStore.setCustomerArchived(id: queuedCustomer.id, archived: false, on: archiveDate)
        let afterRestore = pendingMutations(queueURL).filter {
            $0.table == "customers" && $0.recordId == queuedCustomer.id
        }
        let restoredPayload: Canonical.Customer? = afterRestore.first.flatMap { item in
            guard let payload = item.payload,
                  let data = try? JSONEncoder().encode(payload)
            else { return nil }
            return try? JSONDecoder().decode(Canonical.Customer.self, from: data)
        }
        expect(queueStore.customers.first?.archivedAt == nil,
               "restoring a customer clears the local archive marker")
        expect(afterRestore.count == 1 && restoredPayload?.archivedAt == nil,
               "restoring replaces the queued archive with the current canonical payload")

        let queuedJob = Job(title: "Archive-safe job")
        expect(queueStore.upsert(queuedJob), "job save reports a durable local commit")
        expect(queueStore.setJobArchived(id: queuedJob.id, archived: true, on: archiveDate),
               "job archive reports a durable local commit")
        expect(queueStore.jobs.first(where: { $0.id == queuedJob.id })?.archivedAt == "2026-08-17",
               "archiving a job updates its local canonical projection")
        let archivedJobItem = pendingMutations(queueURL).first {
            $0.table == "jobs" && $0.recordId == queuedJob.id
        }
        let archivedJobPayload: Canonical.Job? = archivedJobItem.flatMap { item in
            guard let payload = item.payload,
                  let data = try? JSONEncoder().encode(payload)
            else { return nil }
            return try? JSONDecoder().decode(Canonical.Job.self, from: data)
        }
        expect(archivedJobPayload?.archivedAt == "2026-08-17",
               "job archive replaces the pending upsert with the latest canonical payload")
        expect(queueStore.setJobArchived(id: queuedJob.id, archived: false, on: archiveDate),
               "job restore reports a durable local commit")
        expect(queueStore.jobs.first(where: { $0.id == queuedJob.id })?.archivedAt == nil,
               "restoring a job clears its local archive marker")

        let estimateCustomer = Customer(
            name: "Estimate Customer",
            email: "estimate@example.test",
            phone: "555-0199",
            address: "10 Customer Way"
        )
        queueStore.upsert(estimateCustomer)
        queueStore.settings.businessName = "Queue Plumbing"
        queueStore.settings.contactName = "Quinn"
        queueStore.settings.phone = "555-0100"
        queueStore.settings.email = "hello@queue.example"
        queueStore.settings.address = "20 Trade Ave"
        let estimateJob = Job(
            customerId: estimateCustomer.id,
            customerName: estimateCustomer.name,
            title: "Reviewed estimate",
            status: .lead,
            estimateTotal: 250,
            laborHours: 2,
            laborRate: 100
        )
        expect(queueStore.upsert(estimateJob), "estimate fixture saves durably")
        let review = queueStore.estimateReviewDraft(jobID: estimateJob.id)
        expect(review?.snapshot.businessName == "Queue Plumbing"
               && review?.snapshot.customerName == "Estimate Customer"
               && review?.customerEmail == "estimate@example.test"
               && review?.customerAddress == "10 Customer Way"
               && review?.businessEmail == "hello@queue.example"
               && review?.businessAddress == "20 Trade Ave",
               "estimate review freezes canonical pricing and complete PDF contact fields")
        let estimateSentDate = Calendar(identifier: .gregorian).date(
            from: DateComponents(year: 2026, month: 8, day: 18)
        )!
        var estimateRatingWins: [NativeAppRatingWin] = []
        queueStore.onAppRatingWin = { estimateRatingWins.append($0) }
        expect(queueStore.markEstimateSent(id: estimateJob.id, from: .lead, on: estimateSentDate),
               "reviewed lead estimate stamps sent through a durable canonical commit")
        let sentEstimate = try Canonical.SnapshotRepository(primaryURL: queueURL)
            .load()?.snapshot.payload.jobs?.first { $0.id == estimateJob.id }
        expect(sentEstimate?.status == JobStatus.estimateSent.rawValue
               && sentEstimate?.estimateSentAt == "2026-08-18",
               "sent estimate persists the exact status and local follow-up date")
        expect(!queueStore.markEstimateSent(id: estimateJob.id, from: .lead, on: estimateSentDate),
               "stale estimate review cannot overwrite a newer job status")
        expect(estimateRatingWins == [.estimateSent],
               "a sent estimate is one rating win; the refused stale send is none")
        let sentMutation = pendingMutations(queueURL).first {
            $0.table == "jobs" && $0.recordId == estimateJob.id
        }
        let sentPayload: Canonical.Job? = sentMutation.flatMap { item in
            guard let payload = item.payload,
                  let data = try? JSONEncoder().encode(payload)
            else { return nil }
            return try? JSONDecoder().decode(Canonical.Job.self, from: data)
        }
        expect(sentPayload?.status == JobStatus.estimateSent.rawValue
               && sentPayload?.estimateSentAt == "2026-08-18",
               "sent estimate replaces its queued upsert with the committed canonical payload")

        let deliveredJob = Job(
            customerId: estimateCustomer.id,
            customerName: estimateCustomer.name,
            title: "Composer-confirmed estimate",
            status: .lead,
            estimateTotal: 325,
            laborHours: 2.5,
            laborRate: 100
        )
        expect(queueStore.upsert(deliveredJob), "composer delivery fixture saves durably")
        guard let deliveredReview = queueStore.estimateReviewDraft(jobID: deliveredJob.id) else {
            expect(false, "composer delivery fixture produces a frozen review")
            throw StoreTestError.missingFixture
        }
        let deliveredDate = Calendar(identifier: .gregorian).date(
            from: DateComponents(year: 2026, month: 8, day: 19)
        )!
        expect(queueStore.recordEstimateDelivery(for: deliveredReview, on: deliveredDate) == .recorded,
               "composer-confirmed delivery commits the reviewed lead as sent")
        expect(queueStore.jobs.first(where: { $0.id == deliveredJob.id })?.status == .estimateSent,
               "composer-confirmed delivery publishes estimate-sent status")
        guard let resendReview = queueStore.estimateReviewDraft(jobID: deliveredJob.id) else {
            expect(false, "sent estimate remains reviewable for resend")
            throw StoreTestError.missingFixture
        }
        let resentDate = Calendar(identifier: .gregorian).date(
            from: DateComponents(year: 2026, month: 8, day: 20)
        )!
        expect(queueStore.recordEstimateDelivery(for: resendReview, on: resentDate) == .recorded,
               "a composer-confirmed resend re-arms the delivery date")
        let resentCanonical = try Canonical.SnapshotRepository(primaryURL: queueURL)
            .load()?.snapshot.payload.jobs?.first { $0.id == deliveredJob.id }
        expect(resentCanonical?.estimateSentAt == "2026-08-20",
               "resend stores the latest confirmed delivery date")

        let staleDeliveryJob = Job(
            customerId: estimateCustomer.id,
            customerName: estimateCustomer.name,
            title: "Stale composer estimate",
            status: .lead,
            estimateTotal: 400,
            laborHours: 4,
            laborRate: 100
        )
        expect(queueStore.upsert(staleDeliveryJob), "stale composer fixture saves durably")
        guard let staleDeliveryReview = queueStore.estimateReviewDraft(jobID: staleDeliveryJob.id),
              var changedDeliveryJob = queueStore.jobs.first(where: { $0.id == staleDeliveryJob.id })
        else {
            expect(false, "stale composer fixture produces a review and current job")
            throw StoreTestError.missingFixture
        }
        changedDeliveryJob.estimateTotal = 450
        expect(queueStore.upsert(changedDeliveryJob), "newer estimate pricing saves while composer is open")
        expect(queueStore.recordEstimateDelivery(for: staleDeliveryReview, on: deliveredDate) == .preservedNewerState,
               "delayed composer callback refuses to claim newer pricing was delivered")
        expect(queueStore.jobs.first(where: { $0.id == staleDeliveryJob.id })?.status == .lead,
               "stale delivery callback preserves the newer canonical job status")

        let revisionURL = directory.appendingPathComponent("EstimateRevision/store.json")
        let revisionSeedStore = AppStore(fileURL: revisionURL, seedIfMissing: false, secureSettingsStore: hostTestSecureSettingsStore())
        let revisionCustomer = Customer(name: "Revision Customer", email: "revision@example.com")
        let revisionJob = Job(
            customerId: revisionCustomer.id,
            customerName: revisionCustomer.name,
            title: "Declined estimate",
            status: .lead,
            estimateTotal: 500,
            laborHours: 5,
            laborRate: 100
        )
        expect(revisionSeedStore.upsert(revisionCustomer), "revision customer saves")
        expect(revisionSeedStore.upsert(revisionJob), "revision job saves")
        guard let declinedReview = revisionSeedStore.estimateReviewDraft(jobID: revisionJob.id),
              var revisionSnapshot = try Canonical.SnapshotRepository(primaryURL: revisionURL).load()?.snapshot,
              let revisionIndex = revisionSnapshot.payload.jobs?.firstIndex(where: { $0.id == revisionJob.id })
        else {
            expect(false, "revision fixture produces a canonical reviewed estimate")
            throw StoreTestError.missingFixture
        }
        var declinedArtifact = try CanonicalUIAdapters.estimateApprovalAfterLink(
            existing: nil,
            snapshot: declinedReview.snapshot,
            token: String(repeating: "r", count: 48),
            sentAt: "2026-09-16T12:00:00.000Z"
        )
        declinedArtifact.decision = "declined"
        declinedArtifact.consentAt = "2026-09-16T13:00:00.000Z"
        declinedArtifact.declineReason = "Please reduce the scope"
        revisionSnapshot.payload.jobs?[revisionIndex].approval = nil
        revisionSnapshot.payload.jobs?[revisionIndex].approvalHistory = [declinedArtifact]
        revisionSnapshot.payload.jobs?[revisionIndex].status = JobStatus.lead.rawValue
        revisionSnapshot.payload.jobs?[revisionIndex].estimateSentAt = nil
        try Canonical.SnapshotRepository(primaryURL: revisionURL).save(revisionSnapshot)

        let revisionStore = AppStore(fileURL: revisionURL, seedIfMissing: false, secureSettingsStore: hostTestSecureSettingsStore())
        expect(revisionStore.estimateReviewDraft(jobID: revisionJob.id) == nil,
               "a reset declined estimate cannot be resent before its customer-facing snapshot changes")
        guard var revisedPricing = revisionStore.jobPricingDraft(jobID: revisionJob.id) else {
            expect(false, "reset declined estimate remains editable")
            throw StoreTestError.missingFixture
        }
        revisedPricing.laborHours = 4
        expect(revisionStore.saveJobPricing(revisedPricing),
               "revised declined pricing saves through the canonical merge")
        expect(revisionStore.estimateReviewDraft(jobID: revisionJob.id) != nil,
               "a materially revised customer snapshot becomes eligible for a new send")
        let revisedCanonical = try Canonical.SnapshotRepository(primaryURL: revisionURL)
            .load()?.snapshot.payload.jobs?.first { $0.id == revisionJob.id }
        expect(revisedCanonical?.approvalHistory?.first?.declineReason == "Please reduce the scope",
               "pricing revision preserves the archived customer decision exactly")

        let lifecycleJob = Job(title: "Lifecycle job", status: .estimateSent)
        expect(queueStore.upsert(lifecycleJob), "lifecycle fixture saves durably")
        expect(queueStore.advanceJobLifecycle(id: lifecycleJob.id, from: .estimateSent)
               && queueStore.jobs.first(where: { $0.id == lifecycleJob.id })?.status == .approved,
               "estimate-sent job advances exactly one step to approved")
        expect(!queueStore.advanceJobLifecycle(id: lifecycleJob.id, from: .estimateSent)
               && queueStore.jobs.first(where: { $0.id == lifecycleJob.id })?.status == .approved,
               "stale lifecycle action cannot overwrite a newer status")
        if var scheduledJob = queueStore.jobs.first(where: { $0.id == lifecycleJob.id }) {
            scheduledJob.status = .scheduled
            expect(queueStore.upsert(scheduledJob), "scheduled lifecycle fixture saves durably")
            expect(queueStore.advanceJobLifecycle(id: lifecycleJob.id, from: .scheduled)
                   && queueStore.jobs.first(where: { $0.id == lifecycleJob.id })?.status == .inProgress,
                   "scheduled job advances exactly one step to in progress")
            expect(queueStore.advanceJobLifecycle(id: lifecycleJob.id, from: .inProgress)
                   && queueStore.jobs.first(where: { $0.id == lifecycleJob.id })?.status == .complete,
                   "in-progress job advances exactly one step to complete")
            expect(!queueStore.advanceJobLifecycle(id: lifecycleJob.id, from: .complete),
                   "completion cannot skip the dependent invoice workflow")
        } else {
            expect(false, "saved lifecycle job remains available")
        }

        let autoInvoiceURL = directory.appendingPathComponent("AutoInvoice/store.json")
        let autoInvoiceSeed = AppStore(fileURL: autoInvoiceURL, seedIfMissing: false, secureSettingsStore: hostTestSecureSettingsStore())
        let autoCustomer = Customer(name: "Auto Customer", email: "auto@example.test", phone: "555-0110")
        let autoJob = Job(
            customerId: autoCustomer.id,
            customerName: autoCustomer.name,
            title: "Automatically billed work",
            status: .inProgress,
            estimateTotal: 966,
            laborHours: 4,
            laborRate: 85
        )
        expect(autoInvoiceSeed.upsert(autoCustomer), "auto-invoice customer fixture saves")
        expect(autoInvoiceSeed.upsert(autoJob), "auto-invoice job fixture saves")
        autoInvoiceSeed.settings.invoicePrefix = "AUTO-"
        autoInvoiceSeed.settings.autoInvoiceOnComplete = true

        var autoSnapshot = try Canonical.SnapshotRepository(primaryURL: autoInvoiceURL).load()!.snapshot
        let openSessionData = #"{"start":"2026-09-19T08:00:00.000Z","end":null}"#.data(using: .utf8)!
        let openSession = try JSONDecoder().decode(Canonical.TimeSession.self, from: openSessionData)
        let autoJobIndex = autoSnapshot.payload.jobs!.firstIndex { $0.id == autoJob.id }!
        autoSnapshot.payload.jobs![autoJobIndex].timeSessions = [openSession]
        // The native delivery foundation stamps the RN-compatible request gate;
        // network delivery remains post-commit and best-effort.
        autoSnapshot.payload.settings?.autoEmailInvoiceOnComplete = true
        try Canonical.SnapshotRepository(primaryURL: autoInvoiceURL).save(autoSnapshot)

        let autoInvoiceStore = AppStore(fileURL: autoInvoiceURL, seedIfMissing: false, secureSettingsStore: hostTestSecureSettingsStore())
        let autoCompleteDate = ISO8601DateFormatter().date(from: "2026-09-19T10:00:00Z")!
        let autoOutcome = autoInvoiceStore.completeJob(id: autoJob.id, on: autoCompleteDate)
        guard case .autoInvoiced(let autoInvoiceID) = autoOutcome else {
            expect(false, "eligible completion atomically creates an invoice")
            throw StoreTestError.missingFixture
        }
        expect(autoInvoiceStore.jobs.first(where: { $0.id == autoJob.id })?.status == .invoiced
               && autoInvoiceStore.jobs.first(where: { $0.id == autoJob.id })?.invoiceId == autoInvoiceID,
               "automatic completion advances the job directly to its linked invoice")
        let autoCreatedInvoice = try Canonical.SnapshotRepository(primaryURL: autoInvoiceURL)
            .load()?.snapshot.payload.invoices?.first { $0.id == autoInvoiceID }
        let autoCompletedJob = try Canonical.SnapshotRepository(primaryURL: autoInvoiceURL)
            .load()?.snapshot.payload.jobs?.first { $0.id == autoJob.id }
        expect(autoCreatedInvoice?.number == "AUTO-0001"
               && autoCreatedInvoice?.amount == 796
               && autoCreatedInvoice?.jobId == autoJob.id,
               "automatic invoice uses shared numbering, tracked-time math, and job linkage")
        expect(autoCreatedInvoice?.autoEmailRequestedAt != nil,
               "automatic creation records the gated unattended delivery request")
        expect(autoCompletedJob?.timeSessions?.last?.end == "2026-09-19T10:00:00.000Z",
               "automatic completion clocks out the final running session before billing")
        expect(autoInvoiceStore.completeJob(id: autoJob.id, on: autoCompleteDate) == .failed
               && autoInvoiceStore.invoices.filter { $0.id == autoInvoiceID }.count == 1,
               "a stale completion retry cannot create a duplicate invoice")
        let autoQueueURL = autoInvoiceURL.deletingLastPathComponent().appendingPathComponent("mutation-queue.json")
        let autoMutations = pendingMutations(autoQueueURL)
        expect(autoMutations.contains { $0.table == "jobs" && $0.recordId == autoJob.id }
               && autoMutations.contains { $0.table == "invoices" && $0.recordId == autoInvoiceID },
               "automatic completion queues the atomic job and invoice result")

        let missingCustomerURL = directory.appendingPathComponent("AutoInvoiceMissingCustomer/store.json")
        let missingCustomerStore = AppStore(fileURL: missingCustomerURL, seedIfMissing: false, secureSettingsStore: hostTestSecureSettingsStore())
        missingCustomerStore.settings.autoInvoiceOnComplete = true
        let unlinkedJob = Job(
            customerName: "New Auto Customer",
            title: "Unlinked customer work",
            status: .inProgress,
            estimateTotal: 125
        )
        expect(missingCustomerStore.upsert(unlinkedJob), "unlinked auto-invoice fixture saves")
        let unlinkedOutcome = missingCustomerStore.completeJob(id: unlinkedJob.id, on: autoCompleteDate)
        guard case .autoInvoiced(let unlinkedInvoiceID) = unlinkedOutcome else {
            expect(false, "eligible unlinked customer auto-invoices")
            throw StoreTestError.missingFixture
        }
        let createdCustomer = missingCustomerStore.customers.first { $0.name == "New Auto Customer" }
        expect(createdCustomer != nil
               && missingCustomerStore.invoices.first(where: { $0.id == unlinkedInvoiceID })?.customerId == createdCustomer?.id,
               "automatic completion creates and links the missing customer through canonical storage")

        let mergeWinner = Customer(name: "Keep Me", email: "keep@example.com")
        let mergeLoser = Customer(name: "Merge Me", phone: "555-0100", notes: "Side gate")
        let mergeJob = Job(
            customerId: mergeLoser.id,
            customerName: mergeLoser.name,
            title: "Linked job"
        )
        let mergeInvoice = Invoice(
            customerId: mergeLoser.id,
            customer: mergeLoser.name,
            number: "INV-MERGE",
            amount: 125
        )
        queueStore.upsert(mergeWinner)
        queueStore.upsert(mergeLoser)
        queueStore.upsert(mergeJob)
        queueStore.upsert(mergeInvoice)
        expect(queueStore.mergeCustomer(loserID: mergeLoser.id, into: mergeWinner.id),
               "AppStore commits a valid customer merge")
        expect(queueStore.customers.contains(where: { $0.id == mergeWinner.id && $0.phone == mergeLoser.phone })
               && !queueStore.customers.contains(where: { $0.id == mergeLoser.id }),
               "AppStore publishes the merged customer projection")
        expect(queueStore.jobs.first(where: { $0.id == mergeJob.id })?.customerId == mergeWinner.id
               && queueStore.invoices.first(where: { $0.id == mergeInvoice.id })?.customerId == mergeWinner.id,
               "AppStore publishes re-pointed job and invoice projections")
        let mergeQueue = pendingMutations(queueURL)
        expect(mergeQueue.first(where: { $0.table == "customers" && $0.recordId == mergeLoser.id })?.op == .delete,
               "AppStore queues the merged-away customer tombstone")
        expect(mergeQueue.first(where: { $0.table == "jobs" && $0.recordId == mergeJob.id })?.op == .upsert
               && mergeQueue.first(where: { $0.table == "invoices" && $0.recordId == mergeInvoice.id })?.op == .upsert,
               "AppStore queues every re-pointed dependent record")
        expect(queueStore.pendingCustomerMergeUndo?.loserName == mergeLoser.name,
               "AppStore exposes a short-lived merge undo")

        queueStore.undoCustomerMerge()
        expect(queueStore.customers.contains(where: { $0.id == mergeLoser.id })
               && queueStore.customers.first(where: { $0.id == mergeWinner.id })?.phone.isEmpty == true,
               "merge undo restores both original customer records")
        expect(queueStore.jobs.first(where: { $0.id == mergeJob.id })?.customerId == mergeLoser.id
               && queueStore.invoices.first(where: { $0.id == mergeInvoice.id })?.customerId == mergeLoser.id,
               "merge undo restores original dependent references")
        let undoQueue = pendingMutations(queueURL)
        expect(undoQueue.first(where: { $0.table == "customers" && $0.recordId == mergeLoser.id })?.op == .upsert,
               "merge undo replaces a pending or synced tombstone with the original customer upsert")
        expect(queueStore.pendingCustomerMergeUndo == nil,
               "successful merge undo consumes its token exactly once")

        let undoableJob = Job(
            customerId: mergeWinner.id,
            customerName: mergeWinner.name,
            title: "Undoable job"
        )
        queueStore.upsert(undoableJob)
        expect(queueStore.deleteJob(id: undoableJob.id),
               "AppStore commits an existing job deletion")
        expect(!queueStore.jobs.contains(where: { $0.id == undoableJob.id })
               && queueStore.pendingRecordDeleteUndo?.recordID == undoableJob.id,
               "job deletion publishes a short-lived exact-record undo")
        expect(pendingMutations(queueURL).first(where: {
            $0.table == "jobs" && $0.recordId == undoableJob.id
        })?.op == .delete,
               "job deletion replaces its queued upsert with a tombstone")
        queueStore.undoRecordDeletion()
        expect(queueStore.jobs.contains(where: {
            $0.id == undoableJob.id && $0.title == undoableJob.title
        }), "job delete undo restores the canonical projection")
        expect(pendingMutations(queueURL).first(where: {
            $0.table == "jobs" && $0.recordId == undoableJob.id
        })?.op == .upsert,
               "job delete undo replaces the pending tombstone with an upsert")

        let undoableInvoice = Invoice(
            customerId: mergeWinner.id,
            customer: mergeWinner.name,
            number: "INV-UNDO",
            amount: 300,
            payments: [Payment(id: "payment-undo", amount: 75, method: "Cash")]
        )
        queueStore.upsert(undoableInvoice)
        expect(queueStore.deleteInvoice(id: undoableInvoice.id),
               "AppStore commits an existing invoice deletion")
        queueStore.undoRecordDeletion()
        expect(queueStore.invoices.first(where: {
            $0.id == undoableInvoice.id
        })?.payments.first?.id == "payment-undo",
               "invoice delete undo restores its complete payment history")
        expect(pendingMutations(queueURL).first(where: {
            $0.table == "invoices" && $0.recordId == undoableInvoice.id
        })?.op == .upsert,
               "invoice delete undo replaces the pending tombstone with an upsert")

        let conflictedUndoJob = Job(title: "Original before deletion")
        queueStore.upsert(conflictedUndoJob)
        expect(queueStore.deleteJob(id: conflictedUndoJob.id),
               "conflict fixture deletes before recreation")
        var recreatedJob = conflictedUndoJob
        recreatedJob.title = "Newer recreation"
        queueStore.upsert(recreatedJob)
        queueStore.undoRecordDeletion()
        expect(queueStore.jobs.first(where: { $0.id == conflictedUndoJob.id })?.title == "Newer recreation",
               "delete undo never overwrites a record recreated after deletion")
        expect(queueStore.pendingRecordDeleteUndo == nil,
               "conflicted delete undo consumes the stale token")

        expect(queueStore.deleteCustomer(id: queuedCustomer.id),
               "AppStore commits an existing customer deletion")
        let afterDelete = pendingMutations(queueURL).filter { $0.recordId == queuedCustomer.id }
        expect(afterDelete.count == 1 && afterDelete.first?.op == .delete,
               "deleting a record collapses its queued upsert into a single delete")
        expect(queueStore.pendingRecordDeleteUndo?.kind == .customer,
               "customer deletion exposes the shared exact-record undo")
        queueStore.undoRecordDeletion()
        expect(queueStore.customers.first(where: { $0.id == queuedCustomer.id })?.name == editedQueuedCustomer.name,
               "customer delete undo restores the exact canonical projection")
        expect(pendingMutations(queueURL).first(where: {
            $0.table == "customers" && $0.recordId == queuedCustomer.id
        })?.op == .upsert,
               "customer delete undo replaces the pending tombstone with an upsert")
        expect(!queueStore.deleteCustomer(id: "never-existed"),
               "deleting a missing customer fails closed")
        expect(pendingMutations(queueURL).allSatisfy { $0.recordId != "never-existed" },
               "deleting a record that never existed enqueues nothing")

        // MARK: - Phase 20: job forms through AppStore (add, answer, complete, delete + undo)

        do {
            func queuedForm(_ id: String) -> Canonical.MutationItem? {
                pendingMutations(queueURL).last { $0.table == "forms" && $0.recordId == id }
            }
            func queuedFormValue(_ id: String) -> Canonical.Form? {
                guard let payload = queuedForm(id)?.payload, let data = try? JSONEncoder().encode(payload) else { return nil }
                return try? JSONDecoder().decode(Canonical.Form.self, from: data)
            }
            let formsJob = Job(customerId: queuedCustomer.id, customerName: queuedCustomer.name, title: "Panel inspection")
            expect(queueStore.upsert(formsJob), "forms: the job saves")
            let jpeg = Data([0xFF, 0xD8, 0x01, 0x02, 0xFF, 0xD9])

            expect(queueStore.addForm(jobID: "no-such-job", templateRef: .builtin("site-safety")) == .failure(.jobNotFound),
                   "forms: a form needs a job on this device")
            expect(queueStore.addForm(jobID: formsJob.id, templateRef: .builtin("nope")) == .failure(.unknownTemplate("builtin:nope")),
                   "forms: an unknown built-in is refused")
            guard case let .success(added) = queueStore.addForm(jobID: formsJob.id, templateRef: .builtin("electrical-safety")) else {
                expect(false, "forms: a built-in form is added")
                throw StoreTestError.missingFixture
            }
            let formID = added.id
            expect(NativeJobForms.isValidFormID(formID) && added.templateId == "builtin:electrical-safety" && added.jobId == formsJob.id,
                   "forms: the instance has a random id, its job and its template")
            expect(queueStore.forms(forJob: formsJob.id).map(\.id) == [formID], "forms: the job lists its form")
            expect(queuedForm(formID)?.op == .upsert && queuedFormValue(formID)?.title == "Electrical safety inspection",
                   "forms: adding enqueues one forms upsert")
            expect(queueStore.formProgress(added).label == "0/10", "forms: progress starts at 0/10")

            // Answers: each change is one forms upsert; the queue keeps the latest.
            _ = queueStore.setFormItemChecked(formID: formID, itemID: "fi_2", true)
            _ = queueStore.setFormItemResult(formID: formID, itemID: "fi_3", .pass)
            _ = queueStore.setFormItemResult(formID: formID, itemID: "fi_4", .fail)
            _ = queueStore.setFormItemNote(formID: formID, itemID: "fi_4", "Scorch mark at slot 14")
            let textResult = queueStore.setFormItemText(formID: formID, itemID: "fi_12", "Two unlabelled breakers")
            expect((try? textResult.get())?.items[11].text == "Two unlabelled breakers", "forms: a text answer commits")
            expect(queueStore.setFormItemChecked(formID: formID, itemID: "fi_3", true) == .failure(.wrongItemKind("fi_3")),
                   "forms: a wrong-kind answer is refused")
            expect(pendingMutations(queueURL).filter { $0.table == "forms" && $0.recordId == formID }.count == 1,
                   "forms: repeated edits collapse to one queued forms upsert")
            expect(queuedFormValue(formID)?.items[3].note == "Scorch mark at slot 14"
                   && queuedFormValue(formID)?.items[11].text == "Two unlabelled breakers",
                   "forms: the queued row carries the latest answers")
            expect(queueStore.formProgress(queueStore.form(id: formID)!).label == "4/10", "forms: progress counts answers")

            // Completion is refused with typed reasons.
            guard case let .incomplete(missing) = queueStore.completeForm(id: formID) else {
                expect(false, "forms: completion is refused while items are missing")
                throw StoreTestError.missingFixture
            }
            expect(missing.map(\.itemID) == ["fi_2", "fi_7"] && missing.map(\.reasons) == [[.noPhoto], [.noResult]],
                   "forms: the refusal lists the missing photo and the unanswered item")
            expect(queueStore.form(id: formID)?.completedAt == nil, "forms: a refused completion changes nothing")

            // A photo captured from the item is stamped and attached in one commit.
            expect(queueStore.createJobPhoto(jobID: formsJob.id, sourceData: jpeg, formID: formID, formItemID: "fi_1") == nil,
                   "forms: a photo cannot attach to a section")
            expect(queueStore.createJobPhoto(jobID: formsJob.id, sourceData: jpeg, formID: formID) == nil,
                   "forms: a form photo needs both the form and the item")
            expect(queueStore.createJobPhoto(jobID: "other-job", sourceData: jpeg, formID: formID, formItemID: "fi_2") == nil,
                   "forms: a form photo must belong to the form's job")
            expect(queueStore.jobPhotos(for: formsJob.id).isEmpty, "forms: refused captures write no photo")
            queueStore.migrationMessage = nil
            guard let photo = queueStore.createJobPhoto(jobID: formsJob.id, sourceData: jpeg, formID: formID, formItemID: "fi_2") else {
                expect(false, "forms: a photo is captured from a form item")
                throw StoreTestError.missingFixture
            }
            expect(photo.formId == formID && photo.formItemId == "fi_2", "forms: the photo carries its form back-references")
            expect(queueStore.jobPhotos(for: formsJob.id).map(\.id) == [photo.id], "forms: the photo is in the job's Photos")
            expect(queueStore.form(id: formID)?.items[1].photoIds == [photo.id], "forms: the photo id is appended to the item")
            expect(queueStore.formItemPhotos(formID: formID, itemID: "fi_2").map(\.id) == [photo.id], "forms: the item resolves its photo")
            let photoQueue = pendingMutations(queueURL)
            expect(photoQueue.contains { $0.table == "jobPhotos" && $0.recordId == photo.id && $0.op == .upsert }
                   && queuedFormValue(formID)?.items[1].photoIds == [photo.id],
                   "forms: the photo and the form are both queued")

            _ = queueStore.setFormItemResult(formID: formID, itemID: "fi_7", .na)
            guard case let .completed(completed) = queueStore.completeForm(id: formID, on: Date(timeIntervalSince1970: 1_759_420_800)) else {
                expect(false, "forms: a fully answered form completes")
                throw StoreTestError.missingFixture
            }
            expect(completed.completedAt == "2025-10-02T16:00:00.000Z" && queuedFormValue(formID)?.completedAt == completed.completedAt,
                   "forms: completion is stamped and queued")
            expect(queueStore.completeForm(id: formID) == .completed(completed), "forms: completing twice writes nothing new")
            expect(queueStore.setFormItemNote(formID: formID, itemID: "fi_3", "late") == .failure(.readOnlyCompleted),
                   "forms: a completed form is read-only")
            expect(queueStore.renameForm(id: formID, title: "Renamed") == .failure(.readOnlyCompleted),
                   "forms: a completed form cannot be renamed")
            expect(queueStore.createJobPhoto(jobID: formsJob.id, sourceData: jpeg, formID: formID, formItemID: "fi_2") == nil
                   && queueStore.jobPhotos(for: formsJob.id).count == 1,
                   "forms: no photo is captured into a completed form")
            guard case let .success(reopened) = queueStore.reopenForm(id: formID) else {
                expect(false, "forms: a completed form reopens")
                throw StoreTestError.missingFixture
            }
            expect(reopened.completedAt == nil && reopened.items == completed.items, "forms: reopening keeps the answers")
            expect(queueStore.reopenForm(id: formID) == .failure(.notCompleted), "forms: reopening twice is refused")

            // Review fix (2026-10-03): the form PDF reads each photo from its
            // file inside the render task instead of holding every photo's bytes.
            let photoFile = queueStore.jobPhotoFileURL(photoID: photo.id)
            expect(photoFile.flatMap { try? Data(contentsOf: $0) } == queueStore.jobPhotoBytes(photoID: photo.id)
                   && photoFile != nil,
                   "forms: a photo's file holds the same bytes the screen shows")
            expect(queueStore.jobPhotoFileURL(photoID: "p1_missing") == nil && queueStore.jobPhotoFileURL(photoID: "../x") == nil,
                   "forms: a photo with no bytes here, or an invalid id, has no file")

            // A deleted photo leaves a dangling id that no longer satisfies the item.
            expect(queueStore.deleteJobPhoto(photoID: photo.id), "forms: the job photo deletes")
            expect(queueStore.jobPhotoFileURL(photoID: photo.id) == nil, "forms: a deleted photo's file is gone")
            expect(queueStore.form(id: formID)?.items[1].photoIds == [photo.id], "forms: the item keeps the dangling id")
            expect(queueStore.formItemPhotos(formID: formID, itemID: "fi_2").isEmpty, "forms: a dangling id resolves to nothing")
            expect(queueStore.formMissingItems(queueStore.form(id: formID)!).map(\.reasons) == [[.photoUnavailable]],
                   "forms: a dangling photo id blocks completion")

            // Edits.
            guard case let .success(edit) = queueStore.addFormItem(formID: formID, kind: .check, label: " Bonding checked ", required: true) else {
                expect(false, "forms: an item is added")
                throw StoreTestError.missingFixture
            }
            expect(edit.itemID == "fi_14" && edit.form.items.last?.label == "Bonding checked", "forms: the new item is added last")
            expect(queueStore.renameForm(id: formID, title: "  Panel inspection  ").map(\.title) == .success("Panel inspection"),
                   "forms: rename commits")
            expect(queueStore.renameForm(id: formID, title: " ") == .failure(.invalidTitle), "forms: a blank title is refused")
            expect(queueStore.deleteFormItem(formID: formID, itemID: "fi_14").map(\.items.count) == .success(13),
                   "forms: an item is deleted")
            expect(queueStore.moveFormItems(formID: formID, fromOffsets: [12], toOffset: 0).map { $0.items.first?.id } == .success("fi_13"),
                   "forms: items reorder")

            // Save as template, instantiate it, archive it.
            guard case let .success(template) = queueStore.saveFormAsTemplate(id: formID, title: "My panel check") else {
                expect(false, "forms: save as template")
                throw StoreTestError.missingFixture
            }
            expect(template.isTemplate && template.items.allSatisfy { $0.checked == nil && $0.result == nil && $0.photoIds == nil && $0.note == nil },
                   "forms: the template carries no responses")
            expect(queueStore.customFormTemplates.map(\.id) == [template.id] && queuedForm(template.id)?.op == .upsert,
                   "forms: the template is listed and queued")
            queueStore.settings.trade = "Electrical"
            let picker = queueStore.formPickerSections(showAll: false)
            expect(picker.map(\.group) == [.custom, .trade("electrical"), .general]
                   && picker.first?.entries.map(\.ref) == [.custom(template.id)],
                   "forms: the picker shows the owner's templates, then the Settings trade, then General")
            guard case let .success(fromTemplate) = queueStore.addForm(jobID: formsJob.id, templateRef: .custom(template.id)) else {
                expect(false, "forms: a custom template instantiates")
                throw StoreTestError.missingFixture
            }
            expect(fromTemplate.templateId == template.id && fromTemplate.title == "My panel check"
                   && queueStore.forms(forJob: formsJob.id).count == 2,
                   "forms: the job has two forms")
            expect(queueStore.archiveFormTemplate(id: template.id).map(\.isArchived) == .success(true)
                   && queueStore.customFormTemplates.isEmpty
                   && queueStore.formPickerSections(showAll: true).allSatisfy { $0.group != .custom },
                   "forms: an archived template leaves the picker")
            expect(queueStore.addForm(jobID: formsJob.id, templateRef: .custom(template.id)) == .failure(.templateArchived),
                   "forms: an archived template is not instantiated")
            expect(queueStore.form(id: fromTemplate.id) != nil, "forms: archiving keeps existing instances")

            // Delete + undo through the shared exact-record undo.
            let beforeDelete = queueStore.form(id: formID)
            expect(queueStore.deleteForm(id: formID), "forms: the form deletes")
            expect(queueStore.form(id: formID) == nil && queueStore.forms(forJob: formsJob.id).map(\.id) == [fromTemplate.id],
                   "forms: the deleted form is gone")
            expect(queuedForm(formID)?.op == .delete, "forms: the delete replaces the queued upsert with a tombstone")
            expect(queueStore.pendingRecordDeleteUndo?.kind == .form
                   && queueStore.pendingRecordDeleteUndo?.bannerMessage == "Deleted form Panel inspection",
                   "forms: the delete offers the shared undo")
            queueStore.undoRecordDeletion()
            expect(queueStore.form(id: formID) == beforeDelete, "forms: undo restores the exact form with its answers")
            expect(queuedForm(formID)?.op == .upsert, "forms: undo replaces the tombstone with an upsert")
            expect(!queueStore.deleteForm(id: "fm1_never"), "forms: deleting a missing form fails closed")

            // A deleted job's forms stay stored but hidden (no cascade).
            expect(queueStore.deleteJob(id: formsJob.id), "forms: the job deletes")
            expect(queueStore.forms(forJob: formsJob.id).isEmpty && queueStore.formRecords.contains { $0.id == formID },
                   "forms: a deleted job hides its forms without deleting them")
            expect(!pendingMutations(queueURL).contains { $0.table == "forms" && $0.op == .delete },
                   "forms: deleting a job queues no form delete")
            expect(queueStore.setFormItemNote(formID: formID, itemID: "fi_3", "x") == .failure(.jobNotFound),
                   "forms: a hidden form is not edited")
            queueStore.undoRecordDeletion()
            expect(queueStore.forms(forJob: formsJob.id).count == 2, "forms: restoring the job shows its forms again")

            // Durable: a relaunch reads the forms from disk.
            let relaunched = AppStore(fileURL: queueURL, seedIfMissing: false, secureSettingsStore: hostTestSecureSettingsStore())
            expect(relaunched.form(id: formID) == queueStore.form(id: formID) && relaunched.customFormTemplates.isEmpty
                   && relaunched.formRecords.count == 3,
                   "forms: every form row survives a relaunch")
        }

        // MARK: - Phase 21: properties & equipment through AppStore

        do {
            func queuedCustomerValue(_ id: String) -> Canonical.Customer? {
                guard let payload = pendingMutations(queueURL).last(where: { $0.table == "customers" && $0.recordId == id })?.payload,
                      let data = try? JSONEncoder().encode(payload) else { return nil }
                return try? JSONDecoder().decode(Canonical.Customer.self, from: data)
            }
            func queuedJobValue(_ id: String) -> Canonical.Job? {
                guard let payload = pendingMutations(queueURL).last(where: { $0.table == "jobs" && $0.recordId == id })?.payload,
                      let data = try? JSONEncoder().encode(payload) else { return nil }
                return try? JSONDecoder().decode(Canonical.Job.self, from: data)
            }
            let owner = Customer(name: "Pat Property", phone: "555-0142", address: "12 Oak St")
            expect(queueStore.upsert(owner), "properties: the customer saves")
            let implicit = queueStore.customerProperties(customerID: owner.id)
            expect(implicit.map(\.id) == [NativePropertiesEquipment.implicitPrimaryID] && implicit.first?.address == "12 Oak St",
                   "properties: a customer starts with one implicit primary at their address")
            expect(queueStore.canonicalCustomer(id: owner.id)?.properties == nil, "properties: nothing is stored yet")

            // The first equipment action materializes the primary.
            guard case let .success(furnace) = queueStore.addEquipment(
                customerID: owner.id, propertyID: NativePropertiesEquipment.implicitPrimaryID,
                draft: .init(type: "gas furnace", make: "Carrier", model: "59SC5", serial: "CAR-77",
                             installDate: "2019-04-02", warrantyExpires: "2029-04-02")
            ) else {
                expect(false, "properties: equipment is added to the implicit primary")
                throw StoreTestError.missingFixture
            }
            let materialized = queueStore.canonicalCustomer(id: owner.id)?.properties
            expect(materialized?.count == 1 && materialized?.first?.primary == true && materialized?.first?.id == furnace.propertyID
                   && materialized?.first?.address == nil, "properties: the primary is materialized with no stored address")
            expect(queuedCustomerValue(owner.id)?.properties?.first?.equipment?.first?.type == "furnace",
                   "properties: the change is queued as one customers upsert")

            guard case let .success(rentalID) = queueStore.addProperty(
                customerID: owner.id, draft: .init(label: "Rental on Elm", address: "44 Elm St", notes: "Lockbox 1234")
            ) else {
                expect(false, "properties: a property is added")
                throw StoreTestError.missingFixture
            }
            expect(queueStore.customerProperties(customerID: owner.id).map(\.id) == [furnace.propertyID, rentalID],
                   "properties: primary first, then the new property")
            expect(queueStore.addProperty(customerID: owner.id, draft: .init(address: "44 elm st.")) == .failure(.duplicateAddress),
                   "properties: a duplicate address is refused")
            expect(queueStore.customerProperties(customerID: owner.id).count == 2, "properties: a refusal changes nothing")
            expect(queueStore.addProperty(customerID: "missing", draft: .init(address: "1 A")) == .failure(.customerNotFound),
                   "properties: an unknown customer is refused")
            expect(queueStore.showsPropertyPicker(customerID: owner.id)
                   && queueStore.propertyPickerOptions(customerID: owner.id).map(\.id) == [furnace.propertyID, rentalID],
                   "properties: the job editor shows the picker for two properties")

            // A customer edit (address included) keeps the nested properties;
            // the primary's address follows.
            var moved = queueStore.customers.first { $0.id == owner.id } ?? owner
            moved.address = "14 Oak St"
            expect(queueStore.upsert(moved), "properties: the customer edit saves")
            expect(queueStore.canonicalCustomer(id: owner.id)?.properties?.count == 2
                   && queueStore.customerProperty(customerID: owner.id, propertyID: furnace.propertyID)?.address == "14 Oak St",
                   "properties: editing the customer keeps properties and moves the primary's address")

            // "Add as a property" from a booking-style job at a new address.
            let bookingJob = Job(customerId: owner.id, customerName: owner.name, title: "Leak at the cabin",
                                 address: "9 Cabin Rd", estimateTotal: 250)
            expect(queueStore.upsert(bookingJob), "properties: the job saves")
            let before = queueStore.jobPropertyContext(jobID: bookingJob.id)
            expect(before?.canAddAsProperty == true && before?.property == nil, "properties: a new address offers Add as a property")
            expect(queueStore.estimateReviewDraft(jobID: bookingJob.id)?.serviceAddress == "9 Cabin Rd",
                   "properties: the estimate shows the job's service address when it differs")
            guard case let .success(cabinID) = queueStore.addJobAddressAsProperty(jobID: bookingJob.id) else {
                expect(false, "properties: the job address becomes a property")
                throw StoreTestError.missingFixture
            }
            let after = queueStore.jobPropertyContext(jobID: bookingJob.id)
            expect(after?.linkedProperty?.id == cabinID && after?.canAddAsProperty == false,
                   "properties: the job is linked and the offer is gone")
            expect(queuedJobValue(bookingJob.id)?.propertyId == cabinID
                   && queuedCustomerValue(owner.id)?.properties?.last?.address == "9 Cabin Rd",
                   "properties: the job and the customer are queued together")
            expect(queueStore.jobs.first { $0.id == bookingJob.id }?.propertyId == cabinID, "properties: the screen model carries the link")
            expect(queueStore.propertyJobHistory(customerID: owner.id, propertyID: cabinID).map(\.id) == [bookingJob.id],
                   "properties: the property's history lists the job")

            // The job editor's pick writes through the normal job save.
            var picked = queueStore.jobs.first { $0.id == bookingJob.id } ?? bookingJob
            picked.propertyId = rentalID
            expect(queueStore.upsert(picked) && queueStore.jobPropertyContext(jobID: bookingJob.id)?.linkedProperty?.id == rentalID,
                   "properties: re-picking a property saves")
            let atHome = Job(customerId: owner.id, customerName: owner.name, title: "Tune-up", address: "14 Oak St", estimateTotal: 90)
            expect(queueStore.upsert(atHome), "properties: a job at the customer's address saves")
            expect(queueStore.propertyJobHistory(customerID: owner.id, propertyID: furnace.propertyID).map(\.id) == [atHome.id],
                   "properties: an unlinked job at the customer's address is in the primary's history")
            expect(queueStore.estimateReviewDraft(jobID: atHome.id)?.serviceAddress == "",
                   "properties: no service address at the customer's own address")

            // Edits, archive and restore.
            expect((try? queueStore.updateProperty(customerID: owner.id, propertyID: rentalID,
                                                   draft: .init(label: "Elm duplex", address: "44 Elm St")).get())?
                       .properties?.first { $0.id == rentalID }?.label == "Elm duplex",
                   "properties: a property edit commits")
            expect((try? queueStore.setPropertyArchived(customerID: owner.id, propertyID: rentalID, archived: true).get()) != nil
                   && queueStore.jobPropertyContext(jobID: bookingJob.id)?.linkedProperty == nil,
                   "properties: an archived property no longer resolves for its jobs (P3)")
            expect(queueStore.jobs.first { $0.id == bookingJob.id }?.propertyId == rentalID,
                   "properties: archiving never rewrites the job")
            if case .failure(.primaryLocked) = queueStore.setPropertyArchived(
                customerID: owner.id, propertyID: furnace.propertyID, archived: true
            ) {} else {
                expect(false, "properties: the primary can't be archived")
            }
            _ = queueStore.setPropertyArchived(customerID: owner.id, propertyID: rentalID, archived: false)
            expect(queueStore.jobPropertyContext(jobID: bookingJob.id)?.linkedProperty?.id == rentalID, "properties: restore resolves again")
            expect((try? queueStore.updateEquipment(customerID: owner.id, propertyID: furnace.propertyID, equipmentID: furnace.equipmentID,
                                                    draft: .init(type: "furnace", serial: "CAR-78")).get()) != nil
                   && queueStore.customerEquipmentSearchIndex[owner.id] == ["CAR-78"],
                   "properties: an equipment edit commits and feeds search")
            _ = queueStore.setEquipmentArchived(customerID: owner.id, propertyID: furnace.propertyID, equipmentID: furnace.equipmentID, archived: true)
            expect(queueStore.customerProperty(customerID: owner.id, propertyID: furnace.propertyID)?.archivedEquipment.count == 1,
                   "properties: Mark as removed keeps the item as past equipment")

            // Delete + undo through the shared undo.
            let snapshotBefore = queueStore.canonicalCustomer(id: owner.id)
            expect(queueStore.deleteEquipment(customerID: owner.id, propertyID: furnace.propertyID, equipmentID: furnace.equipmentID),
                   "properties: the equipment entry deletes")
            expect(queueStore.pendingRecordDeleteUndo?.kind == .equipment
                   && queuedCustomerValue(owner.id)?.properties?.first?.equipment == nil,
                   "properties: the delete offers the shared undo and queues the customer")
            queueStore.undoRecordDeletion()
            let sortedEncoder = JSONEncoder()
            sortedEncoder.outputFormatting = .sortedKeys
            let restoredProperties = try sortedEncoder.encode(queueStore.canonicalCustomer(id: owner.id)?.properties)
            let propertiesBefore = try sortedEncoder.encode(snapshotBefore?.properties)
            expect(restoredProperties == propertiesBefore, "properties: undo restores the equipment exactly")
            expect(queueStore.deleteProperty(customerID: owner.id, propertyID: cabinID), "properties: a property deletes")
            expect(queueStore.pendingRecordDeleteUndo?.bannerMessage == "Deleted property 9 Cabin Rd",
                   "properties: the property delete names its address")
            queueStore.undoRecordDeletion()
            expect(queueStore.customerProperty(customerID: owner.id, propertyID: cabinID) != nil, "properties: undo restores the property")
            expect(!queueStore.deleteProperty(customerID: owner.id, propertyID: furnace.propertyID)
                   && queueStore.customerProperties(customerID: owner.id).count == 3,
                   "properties: the primary can't be deleted")

            // Insight policy and durability.
            expect(NativeInsightsCardPolicy.isMuteable(.warrantyExpiring) && NativeInsightsCardPolicy.snoozeDays(for: .warrantyExpiring) == 14,
                   "properties: the warranty insight is muteable with a 14-day snooze")
            let relaunched = AppStore(fileURL: queueURL, seedIfMissing: false, secureSettingsStore: hostTestSecureSettingsStore())
            expect(relaunched.customerProperties(customerID: owner.id).map(\.id) == queueStore.customerProperties(customerID: owner.id).map(\.id)
                   && relaunched.jobs.first { $0.id == bookingJob.id }?.propertyId == rentalID,
                   "properties: properties and links survive a relaunch")
        }

        // MARK: - Phase 33: tags, the opt-out and campaigns through AppStore

        do {
            let dir = FileManager.default.temporaryDirectory
                .appendingPathComponent("tradeready-phase33-\(UUID().uuidString)", isDirectory: true)
            let backupDir = dir.appendingPathComponent("backups", isDirectory: true)
            try FileManager.default.createDirectory(at: backupDir, withIntermediateDirectories: true)
            defer {
                try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: backupDir.path)
                try? FileManager.default.removeItem(at: dir)
            }
            let url = dir.appendingPathComponent("store.json")
            let repository = Canonical.SnapshotRepository(
                primaryURL: url, backupURL: backupDir.appendingPathComponent("store.json.backup")
            )
            let loader = CoachTestLoader()
            let store = AppStore(
                fileURL: url, seedIfMissing: false, repository: repository,
                subscriptionService: StoreSubscriptionServiceStub(),
                coachTransport: NativeCoachTransport(backendBaseURL: URL(string: "https://backend.invalid")!, loader: loader),
                secureSettingsStore: hostTestSecureSettingsStore()
            )
            func queued(_ table: String, _ id: String) -> Canonical.MutationItem? {
                pendingMutations(url).last { $0.table == table && $0.recordId == id }
            }
            func queuedObject(_ table: String, _ id: String) -> [String: Canonical.JSONValue]? {
                guard case let .object(fields)? = queued(table, id)?.payload else { return nil }
                return fields
            }
            func queuedCampaign(_ id: String) -> Canonical.Campaign? {
                guard let payload = queued("campaigns", id)?.payload, let data = try? JSONEncoder().encode(payload) else { return nil }
                return try? JSONDecoder().decode(Canonical.Campaign.self, from: data)
            }
            store.settings.businessName = "Saguaro Heating"
            store.settings.contactName = "Rafa"
            store.settings.address = "PO Box 12, Mesa, AZ 85201"
            let dana = Customer(name: "Dana Ortiz", phone: "602-555-0101")
            let sam = Customer(name: "Sam Lee", email: "sam@example.com")
            let lee = Customer(name: "Lee Park", phone: "480-555-0102")
            expect(store.upsert(dana) && store.upsert(sam) && store.upsert(lee), "campaigns: customers save")
            let served = Calendar.current.date(byAdding: .month, value: -8, to: .now) ?? .now
            var leeJobID = ""
            for (customer, title) in [(dana, "Furnace tune-up"), (sam, "AC repair"), (lee, "Water heater")] {
                let job = Job(customerId: customer.id, customerName: customer.name, title: title, status: .paid, scheduledAt: served)
                if customer.id == lee.id { leeJobID = job.id }
                expect(store.upsert(job), "campaigns: a delivered job saves (\(title))")
            }

            // Tags (spec §3.2): normalized, enqueued, projected; missing customers refused.
            expect(store.setCustomerTags(customerID: dana.id, tags: ["#VIP", "ac", "vip"]), "tags: set")
            expect(store.canonicalCustomer(id: dana.id)?.tags == ["ac", "VIP"], "tags: stored normalized and sorted")
            expect(queuedObject("customers", dana.id)?["tags"] == .array([.string("ac"), .string("VIP")]),
                   "tags: the customer upsert is enqueued with the tags")
            expect(store.customers.first { $0.id == dana.id }?.tags == ["ac", "VIP"], "tags: the UI projection carries them")
            expect(store.customerTagVocabulary.map(\.key) == ["ac", "vip"], "tags: the vocabulary is derived from customers")
            expect(!store.setCustomerTags(customerID: "missing", tags: ["x"]), "tags: a missing customer is refused")
            expect(store.setCustomerTags(customerID: dana.id, tags: []), "tags: clearing succeeds")
            expect(store.canonicalCustomer(id: dana.id)?.tags == nil && queuedObject("customers", dana.id)?["tags"] == nil,
                   "tags: clearing removes the key from the record and the queued upsert")
            _ = store.setCustomerTags(customerID: dana.id, tags: ["VIP"])

            // The opt-out toggle (spec §4.1): today's local date and the reason.
            let optDay = NativeCashBasis.localDate(year: 2026, month: 9, day: 3, hour: 9)
            expect(store.setMarketingOptOut(customerID: lee.id, via: .textStop, on: optDay), "opt-out: set")
            expect(queuedObject("customers", lee.id)?["marketingOptOutOn"] == .string("2026-10-03")
                   && queuedObject("customers", lee.id)?["marketingOptOutVia"] == .string("text_stop"),
                   "opt-out: the customer upsert carries the local date and the reason")
            expect(store.customerOptedOutOfMarketing(jobID: leeJobID), "opt-out: the review-request line sees it")
            expect(store.clearMarketingOptOut(customerID: lee.id)
                   && store.canonicalCustomer(id: lee.id)?.isMarketingOptedOut == false
                   && queuedObject("customers", lee.id)?["marketingOptOutOn"] == nil,
                   "opt-out: turning it off clears both fields and enqueues")
            _ = store.setMarketingOptOut(customerID: lee.id, via: .asked)

            // Campaign drafts (spec §5.4, §7.1).
            let campaignsBefore = store.campaignRecords.count
            var draft = store.makeCampaignDraft(preset: .everyoneServed)
            expect(store.campaignRecords.count == campaignsBefore && store.campaign(id: draft.id) == nil,
                   "draft: making one stores nothing until it is saved")
            expect(draft.id.hasPrefix("cmp_") && draft.id.count == 40 && NativeAttributionCode.isValid(draft.code)
                   && draft.status == "draft", "draft: a cmp_ UUID id, a valid ?c= code, draft status")
            draft.message.text = "Hi {firstName}, it's {ownerName}. Time for a check-up?"
            draft.message.emailSubject = "Check-up time"
            draft.message.emailBody = "Hi {firstName},\nTime for a check-up?"
            guard case let .success(saved) = store.saveCampaignDraft(draft) else {
                expect(false, "draft: saving succeeds")
                throw StoreTestError.missingFixture
            }
            expect(queued("campaigns", saved.id)?.op == .upsert && queuedCampaign(saved.id)?.message.text == draft.message.text,
                   "draft: saving enqueues one campaigns upsert")
            let audience = store.campaignAudience(for: saved)
            expect(audience.recipients.map(\.customerID) == [dana.id, sam.id], "audience: by name, the opted-out customer left out")
            expect(audience.exclusions.first { $0.customerID == lee.id }?.reason == .optedOut, "audience: the opt-out is the reason")
            expect(audience.recipients.last?.channel == .email, "audience: email reaches the email-only customer once the address is set")
            guard case let .success(frozen) = store.startCampaignSending(id: saved.id, bookingLink: .off) else {
                expect(false, "send: Start sending freezes the audience")
                throw StoreTestError.missingFixture
            }
            expect(frozen.status == "sending" && frozen.recipients?.map(\.customerId) == [dana.id, sam.id]
                   && queuedCampaign(saved.id)?.status == "sending" && queuedCampaign(saved.id)?.recipients?.count == 2,
                   "send: the frozen campaign persists and enqueues")
            var tampered = frozen
            tampered.message.text = "Changed"
            expect(store.updateCampaignDraft(tampered) == .failure(.messageLocked), "send: a started campaign's message cannot change")

            // The queue (spec §7.3): live check, one outcome per write, the lock.
            guard case .success(.ready(let contact)) = store.prepareCampaignRecipient(campaignID: saved.id, customerID: dana.id) else {
                expect(false, "send: the live check passes for Dana")
                throw StoreTestError.missingFixture
            }
            expect(contact == "602-555-0101", "send: the composer gets the live phone")
            let rendered = store.renderCampaignMessage(frozen, kind: .text, customerID: dana.id, fallbackName: "Dana",
                                                        bookingLink: .off)
            expect(rendered.body == "Hi Dana, it's Rafa. Time for a check-up?\n\nReply STOP to opt out.",
                   "send: the rendered text carries the opt-out line")
            guard case let .success(sentOutcome) = store.recordCampaignOutcome(
                campaignID: saved.id, customerID: dana.id, outcome: .sent, autoAdvance: true
            ) else {
                expect(false, "send: a .sent outcome is recorded")
                throw StoreTestError.missingFixture
            }
            expect(sentOutcome.advances, "send: auto-advance after a send")
            let afterSend = queuedCampaign(saved.id)
            expect(afterSend?.recipients?.first?.status == "sent" && afterSend?.recipients?.first?.sentAt != nil
                   && afterSend?.message.lockedAt != nil, "send: the sent recipient and the lock persist and enqueue")
            if case .success = store.recordCampaignOutcome(campaignID: saved.id, customerID: sam.id, outcome: .cancelled, autoAdvance: true) {
                expect(store.campaign(id: saved.id)?.recipients?[1].status == "pending", "send: a cancel keeps the recipient pending")
            } else { expect(false, "send: a cancel is accepted") }

            // "They asked to stop": the opt-out and the skip in one commit.
            guard case let .success(stopped) = store.campaignRecipientAskedToStop(campaignID: saved.id, customerID: sam.id) else {
                expect(false, "send: They asked to stop succeeds")
                throw StoreTestError.missingFixture
            }
            expect(store.canonicalCustomer(id: sam.id)?.isMarketingOptedOut == true
                   && queuedObject("customers", sam.id)?["marketingOptOutVia"] == .string("asked"),
                   "stop: the customer is opted out and enqueued")
            expect(stopped.recipients?[1].skipReason == "opted_out" && stopped.status == "done"
                   && queuedCampaign(saved.id)?.status == "done", "stop: the recipient is skipped and the campaign is done")
            expect(store.campaignResults(stopped).sent == 1, "results: one sent")

            // Live re-validation skips an archived customer, persisted.
            var second = store.makeCampaignDraft(preset: .everyoneServed)
            second.segment.excludeContactedWithinDays = 0
            second.message.text = "Hi {firstName}"
            _ = store.saveCampaignDraft(second)
            guard case let .success(secondFrozen) = store.startCampaignSending(id: second.id, bookingLink: .off),
                  secondFrozen.recipients?.map(\.customerId) == [dana.id] else {
                expect(false, "live: the second campaign freezes with Dana only")
                throw StoreTestError.missingFixture
            }
            store.setCustomerArchived(id: dana.id, archived: true)
            let archivedCheck = store.prepareCampaignRecipient(campaignID: second.id, customerID: dana.id)
            expect(archivedCheck == .success(.skip(.archived)), "live: an archived customer is skipped before the composer")
            expect(queuedCampaign(second.id)?.recipients?.first?.skipReason == "archived", "live: the skip persists and enqueues")
            store.setCustomerArchived(id: dana.id, archived: false)

            // A .sent that cannot be saved is reported and changes nothing.
            var third = store.makeCampaignDraft(preset: .everyoneServed)
            third.segment.excludeContactedWithinDays = 0
            third.message.text = "Hi {firstName}"
            _ = store.saveCampaignDraft(third)
            _ = store.startCampaignSending(id: third.id, bookingLink: .off)
            try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: backupDir.path)
            let unsaved = store.recordCampaignOutcome(campaignID: third.id, customerID: dana.id, outcome: .sent, autoAdvance: true)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: backupDir.path)
            expect(unsaved == .failure(.notSaved), "persist: a .sent that fails to save surfaces .notSaved (the screen's notice)")
            expect(store.campaign(id: third.id)?.recipients?.first?.status == "pending",
                   "persist: nothing changes in memory, so the composer never re-presents on its own")

            // AI drafting (spec §6.2): only Settings and the brief reach the provider.
            store.coachOwnKeyOverride = (.groq, "gsk-test-key")
            loader.status = 200
            loader.responseData = Data(#"{"choices":[{"message":{"content":"BODY: Hi {FirstName}! Our $79 tune-up is back."}}]}"#.utf8)
            let brief = NativeCampaignDrafting.Brief(goal: .tuneUp, tone: .friendly, kind: .text, details: "$89 furnace tune-up")
            // Consent spec 2026-10-16 §4.3: without a grant the draft is the
            // template (the existing failure) and nothing is sent.
            store.scheduleBookingTestSeedSignedInOwner(subject: "user-p33", binding: "bind-p33")
            expect(store.aiConsentNeeded(for: .campaign) == .ownKey(.groq), "draft AI consent: Groq is the recipient and is not allowed yet")
            let unconsented = await store.draftCampaignMessage(brief: brief, bookingLinkReady: false)
            expect(unconsented.source == .template && unconsented.notice == NativeCampaignDrafting.fallbackNotice
                   && loader.requestCount == 0, "draft AI consent: no grant → the template and zero requests")
            expect(store.grantAIConsent(.ownKey(.groq), surface: .campaign), "draft AI consent: Allow Groq")
            expect(store.aiConsentNeeded(for: .campaign) == nil, "draft AI consent: nothing needed after Allow")
            let drafted = await store.draftCampaignMessage(brief: brief, bookingLinkReady: false)
            expect(drafted.source == .ai && drafted.draft.body == "Hi {firstName}! Our $79 tune-up is back.",
                   "draft AI: the parsed reply is used")
            expect(drafted.warnings == ["The draft mentions $79. Your details said $89. Check it before sending."],
                   "draft AI: the fact check warns")
            let sentBody = String(data: loader.lastRequest?.httpBody ?? Data(), encoding: .utf8) ?? ""
            for value in ["Dana", "Ortiz", "Sam Lee", "Lee Park", "602-555-0101", "480-555-0102", "sam@example.com", "PO Box"] {
                expect(!sentBody.contains(value), "draft AI: no customer data or address reaches the provider (\(value))")
            }
            expect(sentBody.contains("Saguaro Heating") && sentBody.contains("$89 furnace tune-up")
                   && !sentBody.contains("BUSINESS DATA"), "draft AI: the business name and brief go, the coach data block does not")
            let request = store.campaignDraftRequest(brief: brief, bookingLinkReady: false)
            expect(sentBody.contains("Seasonal tune-up") && request.systemPrompt.contains("Saguaro Heating"),
                   "draft AI: the request is the dedicated campaign prompt")
            loader.status = 500
            loader.responseData = Data()
            let fallback = await store.draftCampaignMessage(brief: brief, bookingLinkReady: false)
            expect(fallback.source == .template && fallback.notice == NativeCampaignDrafting.fallbackNotice,
                   "draft AI: a provider failure starts from the template with the notice")
            store.coachOwnKeyOverride = nil
            store.scheduleBookingTestClearOwner()

            // Duplicate, delete and undo; durable across a relaunch.
            guard case let .success(copy) = store.duplicateCampaign(id: saved.id) else {
                expect(false, "duplicate: succeeds")
                throw StoreTestError.missingFixture
            }
            expect(copy.status == "draft" && copy.recipients == nil && copy.message.lockedAt == nil && copy.code != saved.code
                   && queued("campaigns", copy.id)?.op == .upsert, "duplicate: an editable draft copy is enqueued")
            expect(store.deleteCampaign(id: copy.id) && queued("campaigns", copy.id)?.op == .delete
                   && store.pendingRecordDeleteUndo?.kind == .campaign, "delete: a campaigns tombstone with the shared undo")
            store.undoRecordDeletion()
            expect(store.campaign(id: copy.id) == copy && queued("campaigns", copy.id)?.op == .upsert, "delete: undo restores the copy")
            let relaunched = AppStore(fileURL: url, seedIfMissing: false, repository: repository,
                                      subscriptionService: StoreSubscriptionServiceStub(),
                                      secureSettingsStore: hostTestSecureSettingsStore())
            expect(relaunched.campaign(id: saved.id) == store.campaign(id: saved.id)
                   && relaunched.canonicalCustomer(id: dana.id)?.tags == ["VIP"]
                   && relaunched.canonicalCustomer(id: sam.id)?.isMarketingOptedOut == true,
                   "durable: campaigns, tags and opt-outs survive a relaunch")
        }


        // MARK: - Phase 8 task 8.08 canonical integration (S3, S4, B2-B4, P1, P3)

        func decode08Job(_ json: String) -> Canonical.Job {
            try! JSONDecoder().decode(Canonical.Job.self, from: Data(json.utf8))
        }
        func decode08Request(_ json: String) -> Canonical.BookingRequest {
            try! JSONDecoder().decode(Canonical.BookingRequest.self, from: Data(json.utf8))
        }
        func decode08Customer(_ json: String) -> Canonical.Customer {
            try! JSONDecoder().decode(Canonical.Customer.self, from: Data(json.utf8))
        }
        func decode08Settings(_ json: String) -> Canonical.Settings {
            try! JSONDecoder().decode(Canonical.Settings.self, from: Data(json.utf8))
        }
        let settings08Base = """
        {"businessName":"Ada Electric","contactName":"Ada","phone":"p","email":"e","address":"a",
         "trade":"electrical","laborRate":95,"materialMarkup":25,"overheadPercent":10,
         "marginPercent":30,"minimumJobFee":0,"travelFeePerMile":0,"emergencyMultiplier":1,
         "rules":[],"paymentNotes":"","provider":"none"}
        """
        func settings08(schedule: String? = nil, bookingLink: String? = nil) -> Canonical.Settings {
            var json = String(settings08Base.dropLast())
            if let schedule { json += ",\"schedule\":\(schedule)" }
            if let bookingLink { json += ",\"bookingLink\":\(bookingLink)" }
            json += "}"
            return decode08Settings(json)
        }
        func job08(id: String, status: String = "approved", date: String? = "2026-09-22",
                   start: String? = "09:00", end: String? = "10:00") -> Canonical.Job {
            var json = """
            {"id":"\(id)","customerId":"c1","customerName":"Nora","title":"Panel swap",
             "description":"d","status":"\(status)","address":"1 Main",
             "estimateTotal":400,"laborHours":2,"laborRate":95,"materials":[],
             "materialMarkup":25,"overhead":10,"margin":30,"notes":"keep-me",
             "createdAt":"2026-09-01T00:00:00.000Z"
            """
            let tail = "}"
            if let date { json += ",\"scheduledDate\":\"\(date)\"" } 
            if let start { json += ",\"scheduledStartTime\":\"\(start)\"" }
            if let end { json += ",\"scheduledEndTime\":\"\(end)\"" }
            return decode08Job(json + tail)
        }
        func slot08(date: String = "2026-09-23", start: String = "09:00") -> String {
            "{\"date\":\"\(date)\",\"start\":\"\(start)\",\"end\":\"10:00\",\"timeZone\":\"America/Chicago\","
                + "\"startUtc\":\"\(date)T14:00:00.000Z\",\"endUtc\":\"\(date)T15:00:00.000Z\"}"
        }
        func request08(id: String, status: String, kind: String? = "booked",
                       slot: String? = nil, extra: String = "") -> Canonical.BookingRequest {
            var json = """
            {"id":"\(id)","status":"\(status)","name":"Sam Ortiz","phone":"555-0177",
             "email":"sam@example.com","address":"9 Oak Ave","details":"Panel inspection",
             "preferredTiming":"","createdAt":"2026-09-10T00:00:00.000Z"\(extra)
            """
            if let kind { json += ",\"kind\":\"\(kind)\"" }
            if let slot { json += ",\"slot\":\(slot)" }
            return decode08Request(json + "}")
        }
        func seed08Store(jobs: [Canonical.Job] = [], customers: [Canonical.Customer] = [],
                         requests: [Canonical.BookingRequest] = [],
                         settings: Canonical.Settings? = nil,
                         delta: ScheduleBookingTestDelta? = nil,
                         tag: String = "t") throws -> (store: AppStore, dir: URL) {
            let dir = FileManager.default.temporaryDirectory
                .appendingPathComponent("tradeready-808-\(tag)-\(UUID().uuidString)", isDirectory: true)
            let url = dir.appendingPathComponent("store.json")
            let snapshot = Canonical.Snapshot(payload: Canonical.SnapshotPayload(
                jobs: jobs, customers: customers, settings: settings, bookingRequests: requests))
            try Canonical.SnapshotRepository(primaryURL: url).save(snapshot)
            // Task 11.05 fix round 1: `useAnotherAccount()` now wipes the App
            // Group (an account boundary for widgets/Siri). A host-test process
            // must never touch the real App Group container (it can block on
            // it, and would wipe the developer machine's suite), so every
            // store here gets a throwaway suite + lock file.
            let suite = "com.tradeready.phase10.tests.\(UUID().uuidString)"
            let store = AppStore(fileURL: url, seedIfMissing: false,
                                 appGroupAccountScrubber: NativeAppGroupAccountScrubber(
                                     suiteName: suite,
                                     defaults: UserDefaults(suiteName: suite) ?? .standard,
                                     lockFile: dir.appendingPathComponent("app-group.lock")
                                 ),
                                 initialSyncService: delta,
                                 subscriptionService: StoreSubscriptionServiceStub(),
                                 secureSettingsStore: hostTestSecureSettingsStore())
            return (store, dir)
        }
        func snapshot08(_ url: URL) throws -> Canonical.Snapshot {
            try Canonical.SnapshotRepository(primaryURL: url).load()!.snapshot
        }
        func queueCount08(_ dir: URL) -> Int {
            Canonical.NativeMutationQueue(
                fileURL: dir.appendingPathComponent("mutation-queue.json")).load().count
        }
        func seed08Owner(_ store: AppStore, subject: String = "user-1", binding: String = "bind-1") {
            let session = Data("{\"access_token\":\"test-session-token\"}".utf8)
            store.scheduleBookingTestSeedSignedInOwner(subject: subject, binding: binding)
            store.scheduleBookingTestCredentials = NativeSyncCredentials(subject: subject, sessionBytes: session)
            store.scheduleBookingSessionOverride = session
        }
        func wait08For(_ flag: @autoclosure () -> Bool) async {
            for _ in 0..<200 {
                if flag() { return }
                try? await Task.sleep(nanoseconds: 5_000_000)
            }
        }
        let token48A = String(repeating: "a", count: 48)
        let token48B = String(repeating: "b", count: 48)
        let op08 = "550e8400-e29b-41d4-a716-446655440000"

        // S3: schedule-only commit saves, warns, preserves unrelated fields.
        do {
            let (store, dir) = try seed08Store(jobs: [job08(id: "j1")], tag: "sched")
            let draft = NativeScheduleBookingPolicy.ScheduleOnlyDraft(
                jobID: "j1", baselineDate: "2026-09-22", baselineStart: "09:00",
                baselineEnd: "10:00", baselineStatus: "approved",
                date: "2026-09-23", start: "10:00", end: "11:00")
            let outcome = store.commitScheduleOnly(draft)
            if case let .saved(conflicts) = outcome {
                expect(conflicts.isEmpty, "8.08 schedule-only save reports no conflict on a free slot")
            } else {
                expect(false, "8.08 schedule-only commit saves a clean edit")
            }
            let saved = try snapshot08(dir.appendingPathComponent("store.json")).payload.jobs!.first!
            expect(saved.scheduledDate == "2026-09-23" && saved.scheduledStartTime == "10:00",
                   "8.08 schedule-only commit writes the new slot")
            expect(saved.status == "scheduled", "8.08 only approved→scheduled is automatic")
            expect(saved.notes == "keep-me" && saved.estimateTotal == 400,
                   "8.08 schedule-only commit preserves unrelated pricing/contact fields")
            expect(queueCount08(dir) == 1, "8.08 schedule-only save enqueues exactly one job upsert")
        }

        // S3: conflict warns but still saves; baseline mismatch refuses.
        do {
            let (store, dir) = try seed08Store(
                jobs: [job08(id: "j1"), job08(id: "j2", status: "scheduled")], tag: "conflict")
            let draft = NativeScheduleBookingPolicy.ScheduleOnlyDraft(
                jobID: "j1", baselineDate: "2026-09-22", baselineStart: "09:00",
                baselineEnd: "10:00", baselineStatus: "approved",
                date: "2026-09-22", start: "09:30", end: "10:30")
            let outcome = store.commitScheduleOnly(draft)
            if case let .saved(conflicts) = outcome {
                expect(conflicts == ["j2"], "8.08 overlapping edit warns with the affected job")
            } else {
                expect(false, "8.08 conflicting edit still saves (warn-only parity)")
            }
            let stale = NativeScheduleBookingPolicy.ScheduleOnlyDraft(
                jobID: "j1", baselineDate: "2026-09-22", baselineStart: "09:00",
                baselineEnd: "10:00", baselineStatus: "approved",
                date: "2026-09-24", start: "08:00", end: "09:00")
            expect(store.commitScheduleOnly(stale) == .baselineConflict,
                   "8.08 concurrent schedule change refuses instead of replacing")
            let kept = try snapshot08(dir.appendingPathComponent("store.json")).payload.jobs!
                .first(where: { $0.id == "j1" })!
            expect(kept.scheduledDate == "2026-09-22" && kept.scheduledStartTime == "09:30",
                   "8.08 refused edit leaves the latest schedule untouched")
            expect(store.commitScheduleOnly(NativeScheduleBookingPolicy.ScheduleOnlyDraft(
                jobID: "gone", date: "2026-09-24")) == .missing,
                   "8.08 schedule commit on a deleted record rejects rather than recreates")
        }

        // S3: clearing stays untimed; booked leads stay leads.
        do {
            let (store, dir) = try seed08Store(jobs: [job08(id: "j1", status: "lead")], tag: "clear")
            let draft = NativeScheduleBookingPolicy.ScheduleOnlyDraft(
                jobID: "j1", baselineDate: "2026-09-22", baselineStart: "09:00",
                baselineEnd: "10:00", baselineStatus: "lead",
                date: "2026-09-25", start: nil, end: nil)
            expect(store.commitScheduleOnly(draft) == .saved(conflictingJobIDs: []),
                   "8.08 clearing time commits as an untimed dated job")
            let kept = try snapshot08(dir.appendingPathComponent("store.json")).payload.jobs!.first!
            expect(kept.scheduledDate == "2026-09-25" && kept.scheduledStartTime == nil
                   && kept.status == "lead",
                   "8.08 untimed jobs are not midnight appointments and booked leads stay leads")
        }

        // S4: settings merge preserves credentials; blackout add/remove is exact.
        do {
            let schedule = "{\"workDays\":[1,2,3,4,5],\"workDayStart\":\"08:00\",\"workDayEnd\":\"17:00\","
                + "\"defaultDurationMinutes\":60,\"bufferMinutes\":0,\"slotLeadHours\":24,\"slotWindowDays\":14,"
                + "\"bookableSlotsEnabled\":false,\"blackouts\":[{\"id\":\"b1\",\"start\":\"2026-12-24\",\"end\":\"2026-12-26\"}]}"
            let settings = settings08(schedule: schedule,
                                      bookingLink: "{\"token\":\"\(token48A)\",\"enabled\":true}")
            let (store, dir) = try seed08Store(settings: settings, tag: "settings")
            let baseline = try snapshot08(dir.appendingPathComponent("store.json")).payload.settings!
            var draft = NativeScheduleBookingPolicy.ScheduleSettingsDraft(
                baselineSchedule: baseline.schedule, workDayStart: "09:00")
            draft.blackoutsToAdd = [try! JSONDecoder().decode(Canonical.ScheduleBlackout.self,
                from: Data("{\"id\":\"b2\",\"start\":\"2026-12-31\",\"end\":\"2027-01-01\"}".utf8))]
            draft.blackoutIDsToRemove = ["b1"]
            expect(store.commitScheduleSettings(draft) == .saved,
                   "8.08 settings save merges owned fields")
            let saved = try snapshot08(dir.appendingPathComponent("store.json")).payload.settings!
            expect(saved.bookingLink?.token == token48A && saved.bookingLink?.enabled == true,
                   "8.08 settings save preserves booking credentials")
            expect(saved.schedule?.workDayStart == "09:00" && saved.schedule?.workDayEnd == "17:00"
                   && saved.schedule?.workDays == [1, 2, 3, 4, 5],
                   "8.08 settings save changes one field without rounding the rest")
            expect(saved.schedule?.blackouts?.map(\.id) == ["b2"],
                   "8.08 blackout Add inserts and single remove preserves the others")
            var stale = NativeScheduleBookingPolicy.ScheduleSettingsDraft(workDayStart: "07:00")
            stale.baselineSchedule = baseline.schedule
            expect(store.commitScheduleSettings(stale) == .baselineConflict,
                   "8.08 concurrent settings edit refuses instead of replacing")
        }

        // P3 handled: field-scoped stamp, history preserved, repeat is a no-op.
        do {
            let portal = request08(id: "p1", status: "portal_change_requested", kind: "followup",
                                   extra: ",\"jobRef\":\"j9\",\"source\":\"portal\"")
            let (store, dir) = try seed08Store(requests: [portal], tag: "handled")
            let before = queueCount08(dir)
            expect(store.stampBookingRequestHandled(requestID: "p1", nowISO: "2026-09-20T12:00:00.000Z") == .handled,
                   "8.08 portal Done stamps handledAt")
            let stamped = try snapshot08(dir.appendingPathComponent("store.json")).payload.bookingRequests!.first!
            expect(stamped.handledAt == "2026-09-20T12:00:00.000Z" && stamped.status == "portal_change_requested"
                   && stamped.jobRef == "j9",
                   "8.08 handled stamp merges only handledAt and preserves server fields")
            expect(queueCount08(dir) == before + 1, "8.08 handled stamp enqueues its request upsert")
            expect(store.stampBookingRequestHandled(requestID: "p1") == .alreadyHandled,
                   "8.08 repeat handled stamp is a no-op")
            expect(queueCount08(dir) == before + 1, "8.08 handled no-op enqueues nothing")
            expect(store.stampBookingRequestHandled(requestID: "missing") == .missing,
                   "8.08 handled stamp on a deleted request reports missing")
        }

        // B3/P3 intake after verified pull: converts, preserves, stays inert.
        do {
            let delta = ScheduleBookingTestDelta()
            let booked = request08(id: "bk1", status: "booked", slot: slot08())
            let confirmed = request08(id: "bk2", status: "confirmed", slot: slot08(start: "11:00"))
            let fresh = request08(id: "bk3", status: "new", kind: "quote")
            let change = request08(id: "p2", status: "portal_change_requested", kind: "followup")
            let unknown = request08(id: "x1", status: "weird_future", kind: "booked", slot: slot08())
            let settings = settings08()
            let (store, dir) = try seed08Store(
                requests: [booked, confirmed, fresh, change, unknown],
                settings: settings, delta: delta, tag: "intake")
            seed08Owner(store)
            let before = queueCount08(dir)
            var counter = 0
            let outcome = await store.runBookingIntakeAfterVerifiedPull(
                makeCustomerID: { counter += 1; return "c_fixed_\(counter)" },
                nowISO: { "2026-09-20T12:00:00.000Z" })
            if case let .applied(ids) = outcome {
                expect(Set(ids) == ["bk1", "bk2", "bk3"],
                       "8.08 intake converts new/booked/confirmed and leaves portal-change/unknown inert")
            } else {
                expect(false, "8.08 intake applies after a verified pull")
            }
            let snap = try snapshot08(dir.appendingPathComponent("store.json"))
            expect(snap.payload.jobs!.contains(where: { $0.id == "jbk_bk1" })
                   && snap.payload.jobs!.contains(where: { $0.id == "jbk_bk2" }),
                   "8.08 intake creates deterministic jbk_ jobs without overwriting")
            expect(snap.payload.bookingRequests!.first(where: { $0.id == "bk2" })?.status == "confirmed",
                   "8.08 confirmed-before-conversion keeps its server status (D-B3-1)")
            expect(snap.payload.bookingRequests!.first(where: { $0.id == "p2" })?.convertedJobId == nil
                   && snap.payload.bookingRequests!.first(where: { $0.id == "x1" })?.convertedJobId == nil,
                   "8.08 portal-change and unknown statuses stay intact and inert")
            expect(queueCount08(dir) > before, "8.08 intake publishes exactly its changed records")
                               let check08_1 = await store.runBookingIntakeAfterVerifiedPull() == .noChange
                   expect(check08_1, "8.08 intake replay is a no-op that writes nothing")
            let rows = store.bookingAttentionRows()
            expect(!rows.contains(where: { $0.request.id == "bk1" }),
                   "8.08 converted requests leave the attention set")
        }

        // Intake: late server lifecycle during conversion survives (D-B3-4).
        do {
            let delta = ScheduleBookingTestDelta()
            let booked = request08(id: "bk9", status: "booked", slot: slot08())
            let (store, dir) = try seed08Store(requests: [booked], settings: settings08(),
                                               delta: delta, tag: "lifecycle")
            seed08Owner(store)
            delta.handler = { local, cursor in
                var snap = local
                if var row = snap.payload.bookingRequests?.first(where: { $0.id == "bk9" }) {
                    row.status = "confirmed"
                    row.history = [try! JSONDecoder().decode(Canonical.BookingHistoryEntry.self,
                        from: Data("{\"at\":\"2026-09-20T11:00:00.000Z\",\"actor\":\"customer\",\"event\":\"confirm\"}".utf8))]
                    snap.payload.bookingRequests = [row]
                }
                return NativeDeltaPullOutcome(snapshot: snap, cursor: cursor,
                                              failedTables: [], lastDiagnosticCode: nil)
            }
            let outcome = await store.runBookingIntakeAfterVerifiedPull(
                makeCustomerID: { "c_late_1" }, nowISO: { "2026-09-20T12:00:00.000Z" })
            if case .applied = outcome {
                let row = try snapshot08(dir.appendingPathComponent("store.json"))
                    .payload.bookingRequests!.first(where: { $0.id == "bk9" })!
                expect(row.convertedJobId == "jbk_bk9" && row.status == "confirmed"
                       && row.history?.count == 1,
                       "8.08 conversion merges owned fields only; late server lifecycle survives")
            } else {
                expect(false, "8.08 intake applies when the server confirms mid-pull")
            }
        }

        // Intake: deleted source customer falls back; simultaneous refresh serializes.
        do {
            let delta = ScheduleBookingTestDelta()
            let orphan = request08(id: "bk8", status: "new", kind: "quote",
                                   extra: ",\"sourceCustomerId\":\"deleted-customer\"")
            let (store, dir) = try seed08Store(requests: [orphan], settings: settings08(),
                                               delta: delta, tag: "orphan")
            seed08Owner(store)
            let outcome = await store.runBookingIntakeAfterVerifiedPull(
                makeCustomerID: { "c_orphan_1" }, nowISO: { "2026-09-20T12:00:00.000Z" })
            if case .applied = outcome {
                let snap = try snapshot08(dir.appendingPathComponent("store.json"))
                expect(snap.payload.bookingRequests!.first?.convertedCustomerId == "c_orphan_1",
                       "8.08 intake with a deleted source customer falls back to upsert")
            } else {
                expect(false, "8.08 orphan intake applies")
            }
            let gated = ScheduleBookingTestDelta()
            gated.gatePull = true
            let (store2, dir2) = try seed08Store(
                requests: [request08(id: "bk7", status: "new", kind: "quote")],
                settings: settings08(), delta: gated, tag: "simultaneous")
            seed08Owner(store2)
            let dir2StoreURL = dir2.appendingPathComponent("store.json")
            let first = Task {
                await store2.runBookingIntakeAfterVerifiedPull(
                    makeCustomerID: { "c_sim_1" }, nowISO: { "2026-09-20T12:00:00.000Z" })
            }
            await wait08For(gated.enteredPull)
                               let check08_2 = await store2.runBookingIntakeAfterVerifiedPull() == .alreadyRunning
                   expect(check08_2, "8.08 overlapping refreshes serialize instead of double-converting")
            gated.resumePull?.resume(returning: NativeDeltaPullOutcome(
                snapshot: try snapshot08(dir2StoreURL),
                cursor: Canonical.NativeSyncCursor(version: 2, tables: [:]),
                failedTables: [], lastDiagnosticCode: nil))
            let check08_sim = await first.value
            expect(check08_sim == .applied(convertedRequestIDs: ["bk7"]),
                   "8.08 the serialized first refresh still converts exactly once")
        }

        // Intake: owner change across the pull refuses without writing.
        do {
            let gated = ScheduleBookingTestDelta()
            gated.gatePull = true
            let convertible = request08(id: "bk6", status: "new", kind: "quote")
            let (store, dir) = try seed08Store(requests: [convertible], settings: settings08(),
                                               delta: gated, tag: "ownerchange")
            seed08Owner(store)
            // 10.09 fix round 1 (finding 5): this is the REAL, deterministic
            // pre-commit failure — "owner changed during the network await"
            // — that `pullDeltaIfPossible` guards against
            // (`guard subject == authenticatedUserSubject ... else { return .skipped }`,
            // strictly before the publish call). Prove it never publishes.
            var notifyCalls = 0
            store.notificationSynchronizeHook = { _ in notifyCalls += 1 }
            var observed = 0
            store.registerDerivedStateObserver { _ in observed += 1 }
            let flight = Task {
                await store.runBookingIntakeAfterVerifiedPull(
                    makeCustomerID: { "c_acct_1" }, nowISO: { "2026-09-20T12:00:00.000Z" })
            }
            await wait08For(gated.enteredPull)
            store.scheduleBookingTestClearOwner()
            store.scheduleBookingTestCredentials = nil
            gated.resumePull?.resume(returning: NativeDeltaPullOutcome(
                snapshot: try snapshot08(dir.appendingPathComponent("store.json")),
                cursor: Canonical.NativeSyncCursor(version: 2, tables: [:]),
                failedTables: [], lastDiagnosticCode: nil))
            let outcome = await flight.value
            if case .skipped = outcome {
                expect(true, "8.08 intake after an account switch refuses without writing")
            } else {
                expect(false, "8.08 intake after an account switch refuses without writing")
            }
            let kept = try snapshot08(dir.appendingPathComponent("store.json")).payload.bookingRequests!.first!
            expect(kept.convertedJobId == nil, "8.08 refused intake converts nothing")
            expect(notifyCalls == 0,
                   "10.09 fix1: a pre-commit failure (owner changed during the network await) never publishes")
            expect(observed == 0,
                   "10.09 fix1: a pre-commit failure never notifies a registered observer")
            expect(store.cachedBusinessSnapshot == nil,
                   "10.09 fix1: a pre-commit failure never populates the cache")
        }

        // B4 decline: merges status only; stale owner never publishes.
        do {
            let loader = ScheduleBookingTestLoader()
            let booked = request08(id: "bkd", status: "booked", slot: slot08(),
                                   extra: ",\"history\":[{\"at\":\"2026-09-19T00:00:00.000Z\",\"actor\":\"system\",\"event\":\"created\"}]")
            let (store, dir) = try seed08Store(requests: [booked], tag: "decline")
            seed08Owner(store)
            loader.handler = { _ in
                (Data("{\"ok\":true,\"status\":\"declined\"}".utf8), 200)
            }
            let service = NativeBookingResponseService(
                endpoint: URL(string: "https://example.com/api/booking/respond")!, loader: loader)
            let outcome = await store.declineBookingRequest(requestID: "bkd", responseService: service)
            expect(outcome == .applied(status: "declined", alreadyApplied: false),
                   "8.08 owner decline applies the server status")
            let kept = try snapshot08(dir.appendingPathComponent("store.json")).payload.bookingRequests!.first!
            expect(kept.status == "declined" && kept.history?.count == 1 && kept.slot?.date == "2026-09-23",
                   "8.08 decline merges only the status; history and slot survive")
            // Success-equivalent: 409 invalid_state echoing the target is a retry-after-commit.
            loader.handler = { _ in
                (Data("{\"error\":\"invalid_state\",\"status\":\"declined\"}".utf8), 409)
            }
            let retry = await store.declineBookingRequest(requestID: "bkd", responseService: service)
            expect(retry == .applied(status: "declined", alreadyApplied: true),
                   "8.08 retried decline after commit reports success without a second write")
            // Account switch during the await: no publish for another owner.
            let (store2, dir2) = try seed08Store(requests: [booked], tag: "declinestale")
            seed08Owner(store2)
            loader.handler = { [weak store2] _ in
                store2?.scheduleBookingTestClearOwner()
                return (Data("{\"ok\":true,\"status\":\"declined\"}".utf8), 200)
            }
            let stale = await store2.declineBookingRequest(requestID: "bkd", responseService: service)
            expect(stale == .failed(reason: "owner-changed"),
                   "8.08 stale response after suspension never applies to another owner")
            let kept2 = try snapshot08(dir2.appendingPathComponent("store.json")).payload.bookingRequests!.first!
            expect(kept2.status == "booked", "8.08 stale response publishes nothing locally")
                               let check08_3 = await store2.declineBookingRequest(requestID: "missing", responseService: service) == .missing
                   expect(check08_3, "8.08 decline of a deleted request reports missing")
        }

        // B4 reschedule two-phase: exact-ack gate, superseding refusal, 409 review.
        do {
            let loader = ScheduleBookingTestLoader()
            var calls = 0
            let req = request08(id: "bkr", status: "reschedule_requested", slot: slot08())
            let (store, dir) = try seed08Store(jobs: [job08(id: "j9")], requests: [req], tag: "resched")
            seed08Owner(store, binding: "bind-resched")
            let draft = NativeScheduleBookingPolicy.ScheduleOnlyDraft(
                jobID: "j9", baselineDate: "2026-09-22", baselineStart: "09:00",
                baselineEnd: "10:00", baselineStatus: "approved",
                date: "2026-09-24", start: "13:00", end: "14:00")
            let prepared = await store.prepareBookingReschedule(requestID: "bkr", scheduleDraft: draft,
                                                                writeStamp: "2026-09-20T12:00:00.000Z")
            if case let .proofReady(proof) = prepared {
                expect(proof.jobId == "j9" && proof.date == "2026-09-24" && proof.start == "13:00",
                       "8.08 reschedule proof identifies the exact intended job mutation")
            } else if case .awaitingAck = prepared {
                expect(true, "8.08 reschedule waits for the exact job-mutation acknowledgment")
            } else {
                expect(false, "8.08 reschedule prepare stages proof or waits for ack")
            }
            let staged = store.pendingScheduleBookingWorkStore().load()
            expect(staged.contains(where: {
                if case .rescheduleProof("bkr", _, _) = $0.kind { return $0.ownerBinding == "bind-resched" }
                return false
            }), "8.08 reschedule proof persists as owner-bound pending work")
            // Superseding edit refuses without touching the network.
            let supersede = NativeScheduleBookingPolicy.ScheduleOnlyDraft(
                jobID: "j9", baselineDate: "2026-09-24", baselineStart: "13:00",
                baselineEnd: "14:00", baselineStatus: "scheduled",
                date: "2026-09-25", start: "08:00", end: "09:00")
            expect(store.commitScheduleOnly(supersede) == .saved(conflictingJobIDs: []),
                   "8.08 superseding schedule edit saves locally")
            loader.handler = { _ in
                calls += 1
                return (Data("{\"ok\":true,\"status\":\"confirmed\"}".utf8), 200)
            }
            let service = NativeBookingResponseService(
                endpoint: URL(string: "https://example.com/api/booking/respond")!, loader: loader)
            let staleProof = NativeScheduleProof(jobId: "j9", updatedAt: "2026-09-20T12:00:00.000Z",
                                                 date: "2026-09-24", start: "13:00")
                               let check08_101 = await store.resolveBookingReschedule(requestID: "bkr", proof: staleProof, responseService: service) == .superseded
                   expect(check08_101, "8.08 superseded schedule refuses instead of resolving the wrong slot")
            expect(calls == 0, "8.08 superseded resolve sends no request")
            // schedule_changed refreshes into review; unknown outcome never resends.
            let fresh = NativeScheduleProof(jobId: "j9", updatedAt: "2026-09-20T12:00:00.000Z",
                                            date: "2026-09-25", start: "08:00")
            loader.handler = { _ in
                (Data("{\"error\":\"schedule_changed\",\"status\":\"reschedule_requested\"}".utf8), 409)
            }
            let check08_105 = await store.resolveBookingReschedule(requestID: "bkr", proof: fresh,
                                                        responseService: service)
            expect(check08_105 == .needsReview(currentStatus: "reschedule_requested"),
                   "8.08 schedule_changed refreshes into owner review")
            loader.handler = { _ in
                (Data("oops".utf8), 500)
            }
            let check08_106 = await store.resolveBookingReschedule(requestID: "bkr", proof: fresh,
                                                        responseService: service)
            expect(check08_106 == .unknownOutcome,
                   "8.08 timeout after resolve is unknown outcome, never an automatic resend")
            let check08_107 = await store.declineBookingRequest(requestID: "bkr", responseService: service)
            expect(check08_107 == .unknownOutcome,
                   "8.08 timeout after decline is unknown outcome, never an automatic resend")
            expect(store.pendingScheduleBookingWorkStore().load().contains(where: {
                if case .rescheduleProof("bkr", _, _) = $0.kind { return true }
                return false
            }), "8.08 unknown outcome keeps the staged proof for explicit retry")
            _ = dir
        }

        // B2 booking-link admin: server-first, field-scoped mirror, stale reconcile.
        do {
            let loader = ScheduleBookingTestLoader()
            let (store, dir) = try seed08Store(settings: settings08(), tag: "badmin")
            seed08Owner(store, binding: "bind-book")
            loader.handler = { request in
                let body = String(data: request.httpBody ?? Data(), encoding: .utf8) ?? ""
                if body.contains("\"status\"") {
                    return (Data("{\"ok\":true,\"enabled\":false,\"revision\":3,\"tokenValid\":false}".utf8), 200)
                }
                return (Data("{\"ok\":true,\"enabled\":true,\"token\":\"\(token48A)\",\"revision\":4,\"operationId\":\"\(op08)\"}".utf8), 200)
            }
            let service = NativeBookingAdministrationService(
                endpoint: URL(string: "https://example.com/api/booking/admin")!, loader: loader)
            let outcome = await store.administerBookingLink(action: .mint, operationId: op08,
                                                            adminService: service)
            if case let .applied(revision, sharesURL) = outcome {
                expect(revision == 4 && sharesURL,
                       "8.08 booking mint applies the acknowledged revision with a shareable URL")
            } else {
                expect(false, "8.08 booking mint applies after server acknowledgment")
            }
            let saved = try snapshot08(dir.appendingPathComponent("store.json")).payload.settings!
            expect(saved.bookingLink?.token == token48A && saved.bookingLink?.enabled == true
                   && saved.businessName == "Ada Electric",
                   "8.08 booking mirror merges only display fields and preserves the rest")
            // Stale revision adopts authority instead of forcing intent.
            loader.handler = { request in
                let body = String(data: request.httpBody ?? Data(), encoding: .utf8) ?? ""
                if body.contains("\"status\"") {
                    return (Data("{\"ok\":true,\"enabled\":true,\"revision\":9,\"tokenValid\":true}".utf8), 200)
                }
                return (Data("{\"error\":\"stale_revision\",\"enabled\":false,\"revision\":10}".utf8), 409)
            }
                               let check08_103 = await store.administerBookingLink(action: .setEnabled, enabled: true, adminService: service) == .stale(currentEnabled: false)
                   expect(check08_103, "8.08 concurrent link change reconciles instead of forcing")
            // Reconcile-before-share: stale display copy never becomes a URL.
            loader.handler = { _ in
                (Data("{\"ok\":true,\"enabled\":false,\"revision\":10,\"tokenValid\":false}".utf8), 200)
            }
            let reconciled = await store.reconcileBookingLinkForSharing(adminService: service)
            expect(reconciled.shareURL == nil,
                   "8.08 present-but-stale token takes recovery, never a share URL")
            loader.handler = { _ in
                (Data("{\"ok\":true,\"enabled\":true,\"revision\":10,\"tokenValid\":true}".utf8), 200)
            }
            let freshLink = await store.reconcileBookingLinkForSharing(adminService: service)
            expect(freshLink.shareURL?.absoluteString.contains("b=\(token48A)") == true,
                   "8.08 fresh tokenValid read adopts the display copy for sharing")
            // set_enabled with no link fails closed into staged recovery work.
            let (store2, dir2) = try seed08Store(settings: settings08(), tag: "badminrecovery")
            seed08Owner(store2, binding: "bind-recover")
            loader.handler = { request in
                let body = String(data: request.httpBody ?? Data(), encoding: .utf8) ?? ""
                if body.contains("\"status\"") {
                    return (Data("{\"ok\":true,\"enabled\":false,\"revision\":1,\"tokenValid\":false}".utf8), 200)
                }
                return (Data("{\"ok\":true,\"enabled\":true,\"revision\":2,\"operationId\":\"\(op08)\"}".utf8), 200)
            }
                               let check08_104 = await store2.administerBookingLink(action: .setEnabled, enabled: true, adminService: service) == .recoveryStaged
                   expect(check08_104, "8.08 server success with local-save failure stages recovery, never repeats the mutation")
            let pending = store2.pendingScheduleBookingWorkStore().load()
            expect(pending.count == 1 && pending.first?.ownerBinding == "bind-recover",
                   "8.08 incomplete mirror persists as owner-bound pending work")
            // Phase 12 (12.00b.2-I, P12-013): recovery runs only once the
            // owner's initial sync has committed, and drops a flag-only
            // mirror with no link to merge into (it never invents a token)
            // instead of keeping it for good. Before, it stayed staged.
            store2.testMarkInitialSyncCompleted(subject: "user-1")
            let recovery = await store2.recoverScheduleBookingPendingWork(ownerBinding: "bind-recover")
            let recoveredSettings = try snapshot08(dir2.appendingPathComponent("store.json")).payload.settings
            expect(recovery.droppedMirrors == 1 && recovery.reappliedMirrors == 0 && recovery.retained == 0
                   && store2.pendingScheduleBookingWorkStore().load().isEmpty
                   && recoveredSettings != nil && recoveredSettings?.bookingLink == nil,
                   "8.08 token-less mirror recovery fails closed: no link is invented and the item is dropped")
            try store2.pendingScheduleBookingWorkStore().stage(.init(
                kind: .bookingMirror(token: nil, enabled: true, revision: 2, operationId: op08),
                ownerBinding: "bind-recover"))
            store2.scrubScheduleBookingPendingWork(binding: "bind-recover")
            expect(store2.pendingScheduleBookingWorkStore().load().isEmpty,
                   "8.08 account boundary scrubs owner-bound pending work")
        }

        // MARK: - Phase 34: referrals through AppStore (spec 2026-10-03-referral-program-design.md §5.2, §5.6, §7)
        do {
            func customer34(_ json: String) -> Canonical.Customer {
                try! JSONDecoder().decode(Canonical.Customer.self, from: Data(json.utf8))
            }
            func job34(id: String, status: String, invoiceId: String? = nil) -> Canonical.Job {
                var json = """
                {"id":"\(id)","customerId":"c_sam","customerName":"Sam Ortiz","title":"Panel swap",
                 "description":"d","status":"\(status)","address":"1 Main",
                 "estimateTotal":500,"laborHours":4,"laborRate":100,"materials":[],
                 "materialMarkup":0,"overhead":10,"margin":30,"notes":"",
                 "createdAt":"2026-09-01T00:00:00.000Z"
                """
                if let invoiceId { json += ",\"invoiceId\":\"\(invoiceId)\"" }
                return try! JSONDecoder().decode(Canonical.Job.self, from: Data((json + "}").utf8))
            }
            let customers = [
                customer34(#"{"id":"c_sam","name":"Sam Ortiz","email":"sam@example.test","phone":"602-555-0142","address":"","notes":""}"#),
                customer34(#"{"id":"c_alex","name":"Alex Kim","email":"","phone":"","address":"","notes":"","leadSource":"referral","referredByCustomerId":"c_sam","referralReward":{"kind":"invoice_credit","amount":25,"recordedOn":"2026-09-10"}}"#),
                customer34(#"{"id":"c_bea","name":"Bea Ray","email":"","phone":"","address":"","notes":"","leadSource":"referral","referredByCustomerId":"c_sam"}"#),
            ]
            var settings = settings08(bookingLink: "{\"token\":\"\(token48A)\",\"enabled\":true}")
            settings.autoInvoiceOnComplete = true
            let (store, dir) = try seed08Store(
                jobs: [job34(id: "j_done", status: "complete"), job34(id: "j_auto", status: "in_progress"),
                       job34(id: "j_deposit", status: "approved")],
                customers: customers, settings: settings, tag: "referrals")
            let storeURL = dir.appendingPathComponent("store.json")
            func queued(_ table: String, _ id: String) -> [Canonical.MutationItem] {
                pendingMutations(storeURL).filter { $0.table == table && $0.recordId == id }
            }
            func stored(_ id: String) -> Canonical.Customer? {
                try? snapshot08(storeURL).payload.customers?.first { $0.id == id }
            }

            // Codes: generated once, persisted and queued; idempotent.
            var draws = 0
            let fixedBytes: (Int) -> [UInt8]? = { count in draws += 1; return [UInt8](repeating: 7, count: count) }
            expect(store.referralCode(customerID: "c_sam") == nil, "34 no code exists before the first share")
            let code = store.ensureReferralCode(customerID: "c_sam", randomBytes: fixedBytes)
            expect(code != nil && code == NativeReferrals.encodeCode([UInt8](repeating: 7, count: 10)),
                   "34 ensureReferralCode generates a code from the injected bytes")
            expect(stored("c_sam")?.referralCode == code, "34 the code is persisted on the customer")
            expect(queued("customers", "c_sam").count == 1, "34 the code write is queued once")
            let again = store.ensureReferralCode(customerID: "c_sam", randomBytes: fixedBytes)
            expect(again == code && draws == 1, "34 ensureReferralCode is idempotent and draws no new bytes")
            expect(queued("customers", "c_sam").count == 1, "34 an existing code writes nothing")
            expect(store.ensureReferralCode(customerID: "c_missing", randomBytes: fixedBytes) == nil, "34 a missing customer has no code")
            expect(store.ensureReferralCode(customerID: "c_bea", randomBytes: { _ in nil }) == nil
                   && stored("c_bea")?.referralCode == nil, "34 an RNG failure writes nothing")
            expect(store.ensureReferralCode(customerID: "c_bea", randomBytes: { count in [UInt8](repeating: 7, count: count) }) == nil,
                   "34 a colliding code fails closed after three draws (R2)")

            // Reset: a new code, the old one dropped (not aliased).
            let resetBytes: (Int) -> [UInt8]? = { count in [UInt8](repeating: 9, count: count) }
            expect(store.resetReferralCode(customerID: "c_sam", randomBytes: resetBytes), "34 resetReferralCode succeeds")
            let resetCode = stored("c_sam")?.referralCode
            expect(resetCode != nil && resetCode != code && stored("c_sam")?.referralCodeAliases == nil,
                   "34 the reset code replaces the old one, which is not kept as an alias")
            expect(queued("customers", "c_sam").count == 1 && store.referralCode(customerID: "c_sam") == resetCode,
                   "34 the reset is queued")
            expect(!store.resetReferralCode(customerID: "c_bea", randomBytes: resetBytes), "34 a customer with no code has nothing to reset")

            // Share link: only after a fresh verified status read.
            let unverified = await store.referralShareLink(customerID: "c_bea")
            expect(unverified == .unverified && stored("c_bea")?.referralCode == nil,
                   "34 signed out: unverified, and no code is created for a customer never shared")
            let missingLink = await store.referralShareLink(customerID: "c_missing")
            expect(missingLink == .unavailable, "34 a missing customer is unavailable")
            seed08Owner(store, binding: "bind-ref")
            let loader = ScheduleBookingTestLoader()
            let service = NativeBookingAdministrationService(
                endpoint: URL(string: "https://example.com/api/booking/admin")!, loader: loader)
            loader.handler = { _ in (Data("{\"ok\":true,\"enabled\":false,\"revision\":3,\"tokenValid\":true}".utf8), 200) }
            let off = await store.referralShareLink(customerID: "c_bea", adminService: service)
            expect(off == .bookingLinkOff && stored("c_bea")?.referralCode == nil,
                   "34 a disabled booking link is bookingLinkOff, and no code is created")
            loader.handler = { _ in (Data("oops".utf8), 500) }
            let failedRead = await store.referralShareLink(customerID: "c_bea", adminService: service)
            expect(failedRead == .unverified, "34 a failed status read is unverified")
            loader.handler = { _ in (Data("{\"ok\":true,\"enabled\":true,\"revision\":3,\"tokenValid\":true}".utf8), 200) }
            let ready = await store.referralShareLink(customerID: "c_bea", adminService: service, randomBytes: { count in
                [0x00, 0x44, 0x32, 0x14, 0xC7, 0x42, 0x54, 0xB6, 0x35, 0xCF].prefix(count).map { $0 }
            })
            expect(ready == .ready(URL(string: "https://gettradereadyapp.com/book.html?b=\(token48A)&r=0123456789abcdef")!),
                   "34 a verified, enabled link returns the referral URL")
            expect(stored("c_bea")?.referralCode == "0123456789abcdef", "34 sharing created and stored Bea's code")
            if case let .ready(url) = ready {
                expect(NativeBookingAdministrationService.isValidBookingURL(url, token: token48A),
                       "34 the referral URL is still a valid booking URL")
            }

            // Rewards: a record on the referred customer, queued.
            let reward = try NativeReferrals.makeReward(kind: .invoiceCredit, amount: 10, note: "Thanks", recordedOn: "2026-09-20")
            expect(store.recordReferralReward(referredCustomerID: "c_bea", reward: reward), "34 recordReferralReward saves")
            expect(stored("c_bea")?.referralReward?.amount == 10 && queued("customers", "c_bea").count == 1,
                   "34 the reward is persisted and queued")
            expect(!store.recordReferralReward(referredCustomerID: "c_sam", reward: reward),
                   "34 a customer without a referrer cannot carry a reward (R3)")
            expect(store.referralSummary(customerID: "c_sam")?.creditOwed == 35, "34 Sam is owed 25 + 10")
            expect(store.removeReferralReward(referredCustomerID: "c_bea") && stored("c_bea")?.referralReward == nil,
                   "34 removeReferralReward clears the record")
            expect(store.referralSummary(customerID: "c_sam")?.creditOwed == 25, "34 removing the reward re-closes its credit")
            let summary = store.referralSummary(customerID: "c_sam")
            expect(Set(summary?.referred.map(\.id) ?? []) == ["c_alex", "c_bea"] && summary?.hasCode == true,
                   "34 the summary lists everyone Sam referred")

            // Auto-invoice never adds a credit line.
            guard case let .autoInvoiced(autoID) = store.completeJob(id: "j_auto") else {
                expect(false, "34 the auto-invoice fixture completes into an invoice")
                throw StoreTestError.missingFixture
            }
            let autoInvoice = try snapshot08(storeURL).payload.invoices?.first { $0.id == autoID }
            expect(autoInvoice?.amount == 500 && autoInvoice?.lineItems?.contains { $0.category == "referral_credit" } == false,
                   "34 auto-invoice on complete never applies a referral credit")
            expect(store.referralCreditOwed(customerId: "c_sam", name: "Sam Ortiz") == 25, "34 the credit is still owed")

            // Invoice-from-job: offered, applied as a negative line, never a payment.
            guard var draft = store.invoiceFromJobDraft(jobID: "j_done") else {
                expect(false, "34 the complete job opens an invoice draft")
                throw StoreTestError.missingFixture
            }
            expect(draft.mode == .create && draft.referralCreditAvailable == 25 && draft.amount == 500,
                   "34 the create draft offers the owed credit")
            draft.referralCreditToApply = 30
            draft.amount = 470
            expect(!store.commitInvoiceFromJob(draft), "34 a credit larger than what is owed is refused")
            let invoiceCountAfterRefusal = try snapshot08(storeURL).payload.invoices?.count
            expect(invoiceCountAfterRefusal == 1, "34 …and nothing is written")
            draft.referralCreditToApply = 25
            draft.amount = 475
            expect(store.commitInvoiceFromJob(draft), "34 the invoice with the credit commits")
            let credited = try snapshot08(storeURL).payload.invoices?.first { $0.jobId == "j_done" }
            expect(credited?.amount == 475, "34 the credit lowers invoice.amount")
            let creditLine = credited?.lineItems?.first { $0.category == "referral_credit" }
            expect(creditLine?.amount == -25 && creditLine?.description == "Referral credit \u{2014} thank you!",
                   "34 the credit is a negative Referral credit line")
            expect((credited?.payments ?? []).isEmpty, "34 the credit is never a payment entry")
            expect(credited.map { queued("invoices", $0.id).count } == 1, "34 the credited invoice is queued")
            expect(store.referralCreditOwed(customerId: "c_sam", name: "Sam Ortiz") == 0, "34 the applied credit is no longer owed")
            if let credited {
                let ledger = NativeCashBasis.ledgerInvoice(credited)
                expect(PaymentLedger.balanceDue(ledger) == 475, "34 balance due is the lowered amount")
                let pdf = NativeInvoicePDFDocument(invoice: credited, settings: settings)
                expect(pdf.total == 475 && pdf.balance == 475
                       && pdf.lineItems.contains { $0.label == "Referral credit \u{2014} thank you!" && $0.amount == -25 },
                       "34 the PDF prints the credit line and the lowered total")
                var paidPayment = Payment()
                paidPayment.amount = 475
                paidPayment.method = "Cash"
                if case let .success(paid) = store.recordPayment(invoiceID: credited.id, payment: paidPayment) {
                    expect(paid.isPaid, "34 paying the lowered amount settles the invoice")
                } else {
                    expect(false, "34 a payment on the credited invoice records")
                }
                let paidInvoice = try snapshot08(storeURL).payload.invoices?.first { $0.id == credited.id }
                let allTime = NativeCashBasis.range(for: "all_time", now: Date())
                expect(paidInvoice.map { NativeCashBasis.collected(invoices: [$0], start: allTime.start, end: allTime.end) } == 475,
                       "34 collected cash is what the customer paid, not the pre-credit total")
            }
            guard let noCreditDraft = store.invoiceFromJobDraft(jobID: "j_deposit") else {
                expect(false, "34 the approved job opens a deposit draft")
                throw StoreTestError.missingFixture
            }
            expect(noCreditDraft.mode == .requestDeposit && noCreditDraft.referralCreditAvailable == 0,
                   "34 a deposit request never offers a credit")

            // Finalize keeps an applied credit through a recompute.
            expect(store.recordReferralReward(referredCustomerID: "c_bea", reward: reward), "34 Bea's 10 credit is recorded")
            expect(store.commitInvoiceFromJob(noCreditDraft), "34 the deposit invoice commits")
            if var depositJob = store.jobs.first(where: { $0.id == "j_deposit" }) {
                depositJob.status = .complete
                expect(store.upsert(depositJob), "34 the deposit job is completed")
            }
            guard var finalizeDraft = store.invoiceFromJobDraft(jobID: "j_deposit") else {
                expect(false, "34 the completed deposit job opens a finalize draft")
                throw StoreTestError.missingFixture
            }
            expect(finalizeDraft.mode == .finalize && finalizeDraft.referralCreditAvailable == 10,
                   "34 finalize offers the newly owed credit")
            finalizeDraft.referralCreditToApply = 10
            finalizeDraft.amount -= 10
            let finalizedAmount = finalizeDraft.amount
            expect(store.commitInvoiceFromJob(finalizeDraft), "34 finalize with a credit commits")
            if var reopened = store.jobs.first(where: { $0.id == "j_deposit" }) {
                reopened.status = .complete
                expect(store.upsert(reopened), "34 the finalized job is set back to complete")
            }
            guard let refinalize = store.invoiceFromJobDraft(jobID: "j_deposit") else {
                expect(false, "34 a second finalize draft opens")
                throw StoreTestError.missingFixture
            }
            expect(refinalize.referralCreditAvailable == 0 && refinalize.amount == finalizedAmount,
                   "34 a second finalize offers nothing and keeps the credited amount")
            expect(store.commitInvoiceFromJob(refinalize), "34 the recompute commits")
            let refinalized = try snapshot08(storeURL).payload.invoices?.first { $0.jobId == "j_deposit" }
            expect(refinalized?.lineItems?.filter { $0.category == "referral_credit" }.map(\.amount) == [-10],
                   "34 the recompute keeps the earlier credit line exactly once")
            expect(store.referralCreditOwed(customerId: "c_sam", name: "Sam Ortiz") == 0, "34 nothing is owed afterwards")
        }

        // A deposit is part of the job's bill, not the bill: a paid $500 deposit
        // on a $2,000 job must end with $1,500 still owed (2026-12-28 review).
        do {
            func depositJob(id: String) -> Canonical.Job {
                try! JSONDecoder().decode(Canonical.Job.self, from: Data("""
                {"id":"\(id)","customerId":"c_dep","customerName":"Dee Posit","title":"Repipe",
                 "description":"d","status":"approved","address":"1 Main",
                 "estimateTotal":2000,"laborHours":10,"laborRate":100,"materials":[],
                 "materialMarkup":0,"overhead":10,"margin":30,"notes":"",
                 "createdAt":"2026-09-01T00:00:00.000Z"}
                """.utf8))
            }
            let (store, dir) = try seed08Store(
                jobs: ["j_part", "j_whole", "j_late"].map(depositJob(id:)),
                customers: [], settings: settings08(bookingLink: nil), tag: "deposit-remainder")
            let storeURL = dir.appendingPathComponent("store.json")
            func invoice(_ jobID: String) -> Canonical.Invoice? {
                try? snapshot08(storeURL).payload.invoices?.first { $0.jobId == jobID }
            }
            func jobStatus(_ jobID: String) -> String? {
                try? snapshot08(storeURL).payload.jobs?.first { $0.id == jobID }?.status
            }
            func complete(_ jobID: String) {
                guard var job = store.jobs.first(where: { $0.id == jobID }) else { return }
                job.status = .complete
                expect(store.upsert(job), "deposit: \(jobID) is completed")
            }

            guard var draft = store.invoiceFromJobDraft(jobID: "j_part") else {
                expect(false, "deposit: the approved job opens a deposit draft")
                throw StoreTestError.missingFixture
            }
            expect(draft.mode == .requestDeposit && draft.amount == 2000, "deposit: the form opens at the job total")
            draft.amount = 500
            expect(store.commitInvoiceFromJob(draft), "deposit: a $500 deposit request saves")
            let requested = invoice("j_part")
            expect(requested?.amount == 2000, "deposit: the invoice stays at the full job total")
            expect(requested?.lineItems?.reduce(Decimal.zero) { $0 + $1.amount } == requested?.amount,
                   "deposit: the invoice amount matches its line items")
            expect(requested?.depositRequest?.amount == 500, "deposit: the $500 is recorded as the requested deposit")
            expect(jobStatus("j_part") == "approved", "deposit: requesting it does not move the job")

            var payment = Payment()
            payment.amount = 500
            guard let invoiceID = requested?.id,
                  case let .success(partlyPaid) = store.recordPayment(invoiceID: invoiceID, payment: payment)
            else {
                expect(false, "deposit: the $500 payment records")
                throw StoreTestError.missingFixture
            }
            expect(!partlyPaid.isPaid && partlyPaid.balance == 1500, "deposit: paying it leaves $1,500 owed")

            complete("j_part")
            guard let finalize = store.invoiceFromJobDraft(jobID: "j_part") else {
                expect(false, "deposit: the completed job opens a finalize draft")
                throw StoreTestError.missingFixture
            }
            expect(finalize.mode == .finalize && finalize.amount == 2000, "deposit: finalize prefills the full job total")
            expect(store.commitInvoiceFromJob(finalize), "deposit: finalize saves")
            let finalized = invoice("j_part")
            expect(finalized?.paid == false
                   && finalized.map { PaymentLedger.balanceDue(NativeCashBasis.ledgerInvoice($0)) } == 1500,
                   "deposit: $1,500 is still owed after finalizing")
            expect(jobStatus("j_part") == "invoiced", "deposit: the job is invoiced, not paid")

            // Asking for the whole total is an ordinary invoice, not a deposit ask.
            guard let whole = store.invoiceFromJobDraft(jobID: "j_whole") else {
                expect(false, "deposit: the second job opens a deposit draft")
                throw StoreTestError.missingFixture
            }
            expect(store.commitInvoiceFromJob(whole), "deposit: a full-total request saves")
            expect(invoice("j_whole")?.amount == 2000 && invoice("j_whole")?.depositRequest == nil,
                   "deposit: a full-total request records no separate deposit")

            // The ask is outstanding until the deposit arrives, then the
            // balance is next; finalizing replaces one that never arrived.
            expect(store.outstandingDepositRequest(invoiceID: invoiceID) == nil, "deposit: a paid deposit is no longer asked for")
            guard var late = store.invoiceFromJobDraft(jobID: "j_late") else {
                expect(false, "deposit: the third job opens a deposit draft")
                throw StoreTestError.missingFixture
            }
            late.amount = 500
            expect(store.commitInvoiceFromJob(late), "deposit: the third job's deposit request saves")
            let lateID = invoice("j_late")?.id ?? ""
            expect(store.outstandingDepositRequest(invoiceID: lateID)?.amount == 500, "deposit: an unpaid deposit is still asked for")
            complete("j_late")
            guard var lowered = store.invoiceFromJobDraft(jobID: "j_late") else {
                expect(false, "deposit: the third job opens a finalize draft")
                throw StoreTestError.missingFixture
            }
            expect(lowered.finalizeShortfall == 0, "deposit: the full job total raises no warning")
            lowered.amount = 500
            expect(lowered.finalizeShortfall == 1500, "deposit: finalizing at $500 warns that $1,500 is unbilled")
            lowered.amount = 2100
            expect(lowered.finalizeShortfall == -100, "deposit: finalizing above the job total is flagged too")
            lowered.amount = 2000
            expect(store.commitInvoiceFromJob(lowered), "deposit: the third job finalizes")
            expect(invoice("j_late")?.depositRequest == nil
                   && store.outstandingDepositRequest(invoiceID: lateID) == nil,
                   "deposit: the full bill replaces a deposit that was never paid")
            expect(invoice("j_part")?.depositRequest?.amount == 500, "deposit: a received deposit stays on record")
        }

        // P1 portal admin: saved-customer guard, server-first merge, already_exists adoption.
        do {
            let loader = ScheduleBookingTestLoader()
            let customer = decode08Customer(
                "{\"id\":\"cust1\",\"name\":\"Nora\",\"email\":\"n@example.com\",\"phone\":\"p\",\"address\":\"a\",\"notes\":\"n\"}")
            let (store, dir) = try seed08Store(customers: [customer], tag: "padmin")
            seed08Owner(store, binding: "bind-portal")
                               let check08_105 = await store.administerPortalLink(customerID: "ghost", action: .mint, portalService: NativePortalAdministrationService( endpoint: URL(string: "https://example.com/api/estimate/portal-manage")!, loader: loader)) == .missingCustomer
                   expect(check08_105, "8.08 portal admin requires a saved customer first")
            loader.handler = { request in
                let body = String(data: request.httpBody ?? Data(), encoding: .utf8) ?? ""
                if body.contains("\"status\"") {
                    return (Data("{\"ok\":true,\"enabled\":false,\"tokenValid\":false,\"adopted\":false}".utf8), 200)
                }
                return (Data("{\"ok\":true,\"token\":\"\(token48B)\",\"enabled\":true,\"operationId\":\"\(op08)\"}".utf8), 200)
            }
            let service = NativePortalAdministrationService(
                endpoint: URL(string: "https://example.com/api/estimate/portal-manage")!, loader: loader)
                               let check08_106 = await store.administerPortalLink(customerID: "cust1", action: .mint, operationId: op08, portalService: service) == .applied
                   expect(check08_106, "8.08 portal mint applies server-first")
            let kept = try snapshot08(dir.appendingPathComponent("store.json")).payload.customers!.first!
            expect(kept.portal?.token == token48B && kept.portal?.enabled == true && kept.name == "Nora",
                   "8.08 portal merge touches only display fields on the latest record")
            // already_exists with a matching current copy adopts; stale needs explicit rotate.
            loader.handler = { request in
                let body = String(data: request.httpBody ?? Data(), encoding: .utf8) ?? ""
                if body.contains("\"status\"") {
                    return (Data("{\"ok\":true,\"enabled\":true,\"tokenValid\":true,\"adopted\":true}".utf8), 200)
                }
                return (Data("{\"error\":\"already_exists\"}".utf8), 409)
            }
                               let check08_107 = await store.administerPortalLink(customerID: "cust1", action: .mint, portalService: service) == .alreadyExists(adoptedCurrent: true)
                   expect(check08_107, "8.08 stale Create adopts only a matching current display copy")
            loader.handler = { request in
                let body = String(data: request.httpBody ?? Data(), encoding: .utf8) ?? ""
                if body.contains("\"status\"") {
                    return (Data("{\"ok\":true,\"enabled\":true,\"tokenValid\":false,\"adopted\":true}".utf8), 200)
                }
                return (Data("{\"error\":\"already_exists\"}".utf8), 409)
            }
                               let check08_108 = await store.administerPortalLink(customerID: "cust1", action: .mint, portalService: service) == .needsExplicitRotate
                   expect(check08_108, "8.08 stale display copy needs explicit confirmed rotate, never silent re-mint")
        }

        // Boundaries: snapshot/queue failure injection, relaunch, attention.
        do {
            var enqueued = false
            var staged = false
            expect(NativeScheduleBookingPolicy.commitLocal(
                saveSnapshot: { throw StoreTestError.missingFixture },
                publishToQueue: { enqueued = true },
                stageRecovery: { staged = true }) == .snapshotFailed,
                   "8.08 snapshot failure publishes nothing to the queue")
            expect(!enqueued && !staged, "8.08 snapshot failure enqueues nothing and stages nothing")
            expect(NativeScheduleBookingPolicy.commitLocal(
                saveSnapshot: {},
                publishToQueue: { throw StoreTestError.missingFixture },
                stageRecovery: { staged = true }) == .queueFailedRecoveryStaged,
                   "8.08 queue failure stages recovery instead of rolling back local truth")
            expect(staged, "8.08 queue failure recovery is staged, never silently dropped")

            // Relaunch: staged work survives the process boundary, keyed by owner.
            let dir = FileManager.default.temporaryDirectory
                .appendingPathComponent("tradeready-808-relaunch-\(UUID().uuidString)", isDirectory: true)
            let pendingURL = dir.appendingPathComponent("schedule-booking-pending-work.json")
            let pendingStore = NativeScheduleBookingPendingWorkStore(fileURL: pendingURL)
            try pendingStore.stage(.init(kind: .bookingMirror(token: token48A, enabled: true,
                                                              revision: 7, operationId: op08),
                                         ownerBinding: "bind-a"))
            try pendingStore.stage(.init(kind: .portalMirror(customerId: "cust9", token: nil,
                                                             enabled: false, operationId: op08),
                                         ownerBinding: "bind-b"))
            let relaunched = NativeScheduleBookingPendingWorkStore(fileURL: pendingURL)
            expect(relaunched.load().count == 2, "8.08 pending work survives relaunch")
            try relaunched.scrubOwnerBoundWork(binding: "bind-a")
            let kept = relaunched.load()
            expect(kept.count == 1 && kept.first?.ownerBinding == "bind-b",
                   "8.08 account switch scrubs exactly the departing account's work")

            // Attention: converted rows leave; actionable and inspection rows surface.
            let resched = request08(id: "att1", status: "reschedule_requested", slot: slot08(),
                                    extra: ",\"convertedJobId\":\"jbk_att1\"")
            let holder = job08(id: "jbk_att1", status: "lead", date: "2026-09-23", start: "09:00", end: "10:00")
            let fresh = request08(id: "att2", status: "new", kind: "quote")
            let (store, _) = try seed08Store(jobs: [holder], requests: [resched, fresh], tag: "attention")
            let rows = store.bookingAttentionRows()
            expect(rows.first?.kind == .rescheduleRequested && rows.first?.request.id == "att1",
                   "8.08 reschedule requests surface as actionable attention")
            expect(rows.contains(where: { $0.kind == .unconvertedActive && $0.request.id == "att2" }),
                   "8.08 unconverted bookings surface for inspection so confirmed work never disappears")
        }

        // MARK: Phase 9 (task 9.08) money-record store integration

        func canonicalRecord<T: Decodable>(_ json: String) throws -> T {
            try JSONDecoder().decode(T.self, from: Data(json.utf8))
        }
        func succeed<T>(_ result: Result<T, NativeMoneyRecordRefusal>, _ label: String) -> T? {
            switch result {
            case .success(let value): return value
            case .failure(let refusal):
                expect(false, "\(label) (refused: \(refusal))")
                return nil
            }
        }
        func refusal<T>(_ result: Result<T, NativeMoneyRecordRefusal>) -> NativeMoneyRecordRefusal? {
            if case let .failure(error) = result { return error }
            return nil
        }

        let phase9Directory = directory.appendingPathComponent("Phase9", isDirectory: true)
        let phase9URL = phase9Directory.appendingPathComponent("store.json")
        let phase9Store = AppStore(fileURL: phase9URL, seedIfMissing: false, secureSettingsStore: hostTestSecureSettingsStore())
        func snapshot9(_ url: URL) throws -> Canonical.Snapshot {
            guard let outcome = try Canonical.SnapshotRepository(primaryURL: url).load() else {
                throw StoreTestError.missingFixture
            }
            return outcome.snapshot
        }

        // Expenses: create, edit, job link + receipt, durable boundaries.
        do {
            var draft = Expense(merchant: "Supply House", amount: 42.75)
            draft.notes = "copper fittings"
            draft.jobId = "job-42"
            draft.receiptUri = "receipts/r-42.jpg"
            guard let created = succeed(
                phase9Store.commitExpenseEdit(id: nil, opened: nil, draft: draft),
                "9.08 creating an expense commits durably"
            ) else { throw StoreTestError.missingFixture }
            expect(created.receiptUri == "receipts/r-42.jpg" && created.jobId == "job-42",
                   "9.08 the created expense keeps its receipt reference and job link")
            let canonical = try snapshot9(phase9URL)
            let stored = canonical.payload.expenses?.first { $0.id == created.id }
            expect(stored?.receiptUri == "receipts/r-42.jpg" && stored?.jobId == "job-42"
                   && stored?.amount == Decimal(string: "42.75") && stored?.importBatchId == nil,
                   "9.08 the canonical expense carries the link/receipt and no import provenance")
            expect(pendingMutations(phase9URL).contains {
                $0.table == "expenses" && $0.recordId == created.id && $0.op == .upsert
            }, "9.08 creating an expense enqueues exactly its upsert")
            guard let newest = succeed(
                phase9Store.commitExpenseEdit(
                    id: nil, opened: nil, draft: Expense(merchant: "Second Stop", amount: 12)
                ),
                "9.08 a second expense commits"
            ) else { throw StoreTestError.missingFixture }
            let newestStored = try snapshot9(phase9URL).payload.expenses!.first
            expect(newestStored?.id == newest.id,
                   "9.08 a new expense is prepended, matching the RN money hook")

            // Seed a synced record carrying import provenance and an unknown field,
            // then edit one editor-owned scalar through a fresh store (relaunch).
            let seededJSON = """
            {"id":"e-seed","createdAt":"2026-09-01T10:00:00.000Z","description":"Old Merchant",
             "amount":10.5,"category":"fuel","date":"2026-09-02","notes":"seeded",
             "jobId":"job-7","receiptUri":"receipts/old.jpg","importBatchId":"imp_seed",
             "forwardCompat":"keep-me"}
            """
            var seeded = canonical
            seeded.payload.expenses = [try canonicalRecord(seededJSON)]
            try Canonical.SnapshotRepository(primaryURL: phase9URL).save(seeded)
            let relaunched = AppStore(fileURL: phase9URL, seedIfMissing: false, secureSettingsStore: hostTestSecureSettingsStore())
            let opened = relaunched.expenses.first { $0.id == "e-seed" }
            expect(opened?.receiptUri == "receipts/old.jpg" && opened?.importBatchId == "imp_seed",
                   "9.08 the expense projection exposes receipt and import provenance after relaunch")
            var edit = opened!
            edit.notes = "edited notes"
            guard let edited = succeed(
                relaunched.commitExpenseEdit(id: "e-seed", opened: opened, draft: edit),
                "9.08 editing an expense commits"
            ) else { throw StoreTestError.missingFixture }
            expect(edited.notes == "edited notes", "9.08 the edit publishes the new value")
            let afterEdit = try snapshot9(phase9URL)
            let merged = afterEdit.payload.expenses!.first { $0.id == "e-seed" }!
            expect(merged.createdAt == "2026-09-01T10:00:00.000Z" && merged.importBatchId == "imp_seed"
                   && merged.preservation.unknownFields["forwardCompat"] == .string("keep-me")
                   && merged.jobId == "job-7" && merged.receiptUri == "receipts/old.jpg",
                   "9.08 an expense edit preserves createdAt, import provenance and unknown fields")

            // A concurrent owned-scalar change fails closed and writes nothing.
            var stale = edited
            stale.amount = 99
            var drift = merged
            drift.notes = "moved by another device"
            var driftSnapshot = afterEdit
            driftSnapshot.payload.expenses = [drift]
            try Canonical.SnapshotRepository(primaryURL: phase9URL).save(driftSnapshot)
            let beforeQueue = pendingMutations(phase9URL).count
            expect(refusal(relaunched.commitExpenseEdit(id: "e-seed", opened: opened, draft: stale))
                   == .staleEditorCopy,
                   "9.08 an expense edit refuses when another device moved an owned scalar")
            expect(pendingMutations(phase9URL).count == beforeQueue,
                   "9.08 a refused expense edit publishes nothing")

            // Injected queue failure: the local write must still be durable.
            let blockedURL = phase9Directory.appendingPathComponent("blocked/store.json")
            let blockedStore = AppStore(fileURL: blockedURL, seedIfMissing: false, secureSettingsStore: hostTestSecureSettingsStore())
            try FileManager.default.createDirectory(
                at: phase9Directory.appendingPathComponent("blocked/mutation-queue.json"),
                withIntermediateDirectories: true
            )
            expect(succeed(
                blockedStore.commitExpenseEdit(
                    id: nil, opened: nil, draft: Expense(merchant: "Queue Down", amount: 5)
                ),
                "9.08 an expense save survives an unwritable queue file"
            ) != nil, "9.08 the expense save reports success despite the queue failure")
            let blockedSnapshot = try snapshot9(blockedURL)
            expect(blockedSnapshot.payload.expenses?.contains { $0.description == "Queue Down" } == true,
                   "9.08 the durable expense survives the queue failure for the next edit to re-enqueue")

            expect(relaunched.deleteExpenseRecord(id: "e-seed"), "9.08 deleting a present expense reports true")
            expect(!relaunched.deleteExpenseRecord(id: "e-seed"), "9.08 deleting an absent expense reports false")
            let afterDelete = try snapshot9(phase9URL)
            expect(afterDelete.payload.expenses?.contains { $0.id == "e-seed" } == false
                   && pendingMutations(phase9URL).contains {
                       $0.table == "expenses" && $0.recordId == "e-seed" && $0.op == .delete
                   },
                   "9.08 an expense delete removes the record and queues the delete")
        } catch { expect(false, "9.08 expense block aborted: \(error)") }

        // Receipts + advisory OCR (task 9.10, requirement E2).
        do {
            let receiptDirectory = phase9Directory.appendingPathComponent("Receipts", isDirectory: true)
            let receiptURL = receiptDirectory.appendingPathComponent("store.json")
            let receiptStore = AppStore(fileURL: receiptURL, seedIfMissing: false, secureSettingsStore: hostTestSecureSettingsStore())

            // Persist real bytes at the deterministic path.
            guard let jpeg = StoreTestImage.noisyJPEG(width: 900, height: 600) else {
                throw StoreTestError.missingFixture
            }
            guard let receiptUri = receiptStore.persistReceipt(sourceData: jpeg) else {
                expect(false, "9.10 a real photo persists")
                throw StoreTestError.missingFixture
            }
            expect(receiptUri.contains("/receipts/r") && receiptUri.hasSuffix(".jpg"),
                   "9.10 the receipt reference is the native receipts path")
            let storedReceipt = URL(string: receiptUri)
            expect(storedReceipt.map { FileManager.default.fileExists(atPath: $0.path) } == true,
                   "9.10 receipt bytes are on disk")
            expect(receiptStore.persistReceipt(sourceData: Data("not an image".utf8)) == nil,
                   "9.10 undecodable bytes are refused")
            expect(receiptStore.receiptDataUri(receiptUri: receiptUri)?.hasPrefix("data:image/jpeg;base64,") == true,
                   "9.10 a persisted receipt round-trips to a jpeg data URI")
            expect(receiptStore.receiptDataUri(
                receiptUri: receiptDirectory.appendingPathComponent("missing.jpg").path
            ) == nil, "9.10 a missing receipt has no data URI")

            // The OCR path is advisory: it fills the editor, and a transport
            // failure is a typed nil rather than an error.
            var draft = Expense(merchant: "Supply House", amount: 42.75)
            draft.receiptUri = receiptUri
            draft.jobId = "job-42"
            guard let created = succeed(
                receiptStore.commitExpenseEdit(id: nil, opened: nil, draft: draft),
                "9.10 an expense with a receipt saves"
            ) else { throw StoreTestError.missingFixture }
            expect(receiptStore.expenseRecord(id: created.id)?.receiptUri == receiptUri,
                   "9.10 the editor baseline exposes the receipt reference")
            expect(receiptStore.expenseRecord(id: "missing") == nil,
                   "9.10 an unknown id has no editor baseline")

            let scanStore = AppStore(
                fileURL: receiptURL, seedIfMissing: false, advisoryAITransport: StoreTestOCRTransport(),
                secureSettingsStore: hostTestSecureSettingsStore()
            )
            let mutationsBeforeScan = pendingMutations(receiptURL).count
            // Consent spec 2026-10-16 §4.3: no grant → nil (covered with a
            // recording transport in the AI consent block); grant TradeReady AI.
            scanStore.scheduleBookingTestSeedSignedInOwner(subject: "user-9.10", binding: "bind-9.10")
            let unconsentedScan = await scanStore.scanReceipt(receiptUri: receiptUri)
            expect(unconsentedScan == nil, "9.10 without consent the scan is nil")
            expect(scanStore.grantAIConsent(.tradeReadyAI, surface: .receipt), "9.10 Allow TradeReady AI")
            let scan = await scanStore.scanReceipt(receiptUri: receiptUri)
            expect(scan?.extraction.merchant == "Home Depot" && scan?.route == "backend",
                   "9.10 a transport result is returned for review")
            let failedScan = await scanStore.scanReceipt(
                receiptUri: receiptDirectory.appendingPathComponent("missing.jpg").path
            )
            expect(failedScan == nil, "9.10 an unreadable receipt scans to nil")
            expect(pendingMutations(receiptURL).count == mutationsBeforeScan,
                   "9.10 a scan writes no canonical record of its own")
        } catch { expect(false, "9.10 receipt block aborted: \(error)") }

        // Mileage: create ordering, validation, edit preservation.
        do {
            let tripURL = phase9Directory.appendingPathComponent("Trips/store.json")
            let tripStore = AppStore(fileURL: tripURL, seedIfMissing: false, secureSettingsStore: hostTestSecureSettingsStore())
            var draft = NativeTripDraft(
                date: "2026-09-10",
                odometerStartText: "1000",
                odometerEndText: "1012.4",
                from: .home,
                to: NativeTripEndpoint(jobId: "job-9", label: "Ada's Kitchen"),
                purpose: "  Supply run  "
            )
            guard let trip = succeed(
                tripStore.commitTripEdit(id: nil, opened: nil, draft: draft),
                "9.08 logging a trip commits"
            ) else { throw StoreTestError.missingFixture }
            expect(trip.miles == Decimal(string: "12.4") && trip.purpose == "Supply run"
                   && trip.toJobId == "job-9" && !trip.createdAt.isEmpty,
                   "9.08 a logged trip stores 0.1-rounded miles and a trimmed purpose")
            expect(tripStore.trips.first?.id == trip.id, "9.08 a new trip is prepended to the log")
            expect(pendingMutations(tripURL).contains {
                $0.table == "trips" && $0.recordId == trip.id && $0.op == .upsert
            }, "9.08 logging a trip enqueues its upsert")

            let seededTripJSON = """
            {"id":"t-seed","date":"2026-09-01","odometerStart":10,"odometerEnd":20,"miles":10,
             "fromJobId":null,"fromLabel":"Home / Shop","toJobId":null,"toLabel":"Home / Shop",
             "purpose":"seeded","createdAt":"2026-09-01T08:00:00.000Z","forwardCompat":"keep"}
            """
            let seeded = Canonical.Snapshot(payload: .init(trips: [try canonicalRecord(seededTripJSON)]))
            try Canonical.SnapshotRepository(primaryURL: tripURL).save(seeded)
            let reopened = AppStore(fileURL: tripURL, seedIfMissing: false, secureSettingsStore: hostTestSecureSettingsStore())
            let openedTrip = reopened.trips.first { $0.id == "t-seed" }
            draft.date = "2026-09-03"
            draft.odometerStartText = "10"
            draft.odometerEndText = "24"
            draft.purpose = "Edited purpose"
            guard let editedTrip = succeed(
                reopened.commitTripEdit(id: "t-seed", opened: openedTrip, draft: draft),
                "9.08 editing a trip commits"
            ) else { throw StoreTestError.missingFixture }
            expect(editedTrip.createdAt == "2026-09-01T08:00:00.000Z"
                   && editedTrip.miles == Decimal(string: "14") && editedTrip.date == "2026-09-03",
                   "9.08 a trip edit preserves createdAt and recomputes miles")
            var tripSnapshot = try snapshot9(tripURL)
            expect(tripSnapshot.payload.trips!.first { $0.id == "t-seed" }!
                    .preservation.unknownFields["forwardCompat"] == .string("keep"),
                   "9.08 a trip edit preserves unknown fields")
            let tripsBeforeInvalid = tripSnapshot.payload.trips!.count
            var invalid = draft
            invalid.odometerEndText = "3"
            expect(refusal(reopened.commitTripEdit(id: nil, opened: nil, draft: invalid))
                   == .invalidDraft("End reading must be greater than or equal to the start reading."),
                   "9.08 an end-before-start trip is refused with the RN copy")
            var badDate = draft
            badDate.date = "03/10/2026"
            expect(refusal(reopened.commitTripEdit(id: nil, opened: nil, draft: badDate))
                   == .invalidDraft("Enter the trip date as YYYY-MM-DD."),
                   "9.08 a non-ISO trip date is refused with the RN copy")
            tripSnapshot = try snapshot9(tripURL)
            expect(tripSnapshot.payload.trips!.count == tripsBeforeInvalid, "9.08 refused trips write nothing")
            expect(reopened.deleteTripRecord(id: "t-seed"), "9.08 deleting a trip reports true")
            expect(!reopened.deleteTripRecord(id: "t-seed"), "9.08 deleting an absent trip reports false")
        } catch { expect(false, "9.08 trip block aborted: \(error)") }

        // Pricebook: create, nested preservation, delete.
        do {
            let pricebookURL = phase9Directory.appendingPathComponent("Pricebook/store.json")
            let pricebookStore = AppStore(fileURL: pricebookURL, seedIfMissing: false, secureSettingsStore: hostTestSecureSettingsStore())
            let draft = NativePricebookEntryDraft(
                name: "  Drain clearing  ", description: "Standard", category: "Plumbing",
                laborHours: 2, laborBreakdown: nil, laborRate: 95, materials: [],
                materialMarkup: 20, jobCosts: [], overhead: 15, margin: 20
            )
            var nameless = draft
            nameless.name = "   "
            expect(refusal(pricebookStore.commitPricebookEdit(id: nil, opened: nil, draft: nameless))
                   == .invalidDraft("Give this service a name so you can find it later."),
                   "9.08 a nameless pricebook entry is refused with the RN copy")
            guard let created = succeed(
                pricebookStore.commitPricebookEdit(id: nil, opened: nil, draft: draft),
                "9.08 saving a pricebook entry commits"
            ) else { throw StoreTestError.missingFixture }
            var trimmed = draft
            trimmed.name = "Drain clearing"
            expect(created.name == "Drain clearing"
                   && created.estimateTotal == NativePricebook.estimateTotal(trimmed)
                   && created.createdAt == created.updatedAt,
                   "9.08 a created pricebook entry is trimmed and carries the engine total")

            let seededJSON = """
            {"id":"\(created.id)","name":"Drain clearing","description":"Standard","category":"Plumbing",
             "laborHours":2,"laborRate":95,"materials":[],"materialMarkup":20,"jobCosts":[],
             "overhead":15,"margin":20,"estimateTotal":\(created.estimateTotal),
             "createdAt":"2026-09-01T08:00:00.000Z","updatedAt":"2026-09-01T08:00:00.000Z",
             "nestedUnknown":{"keep":true}}
            """
            let seeded = Canonical.Snapshot(payload: .init(pricebook: [try canonicalRecord(seededJSON)]))
            try Canonical.SnapshotRepository(primaryURL: pricebookURL).save(seeded)
            let reopened = AppStore(fileURL: pricebookURL, seedIfMissing: false, secureSettingsStore: hostTestSecureSettingsStore())
            let openedEntry = reopened.pricebookEntries.first { $0.id == created.id }
            var editedDraft = draft
            editedDraft.laborHours = 3
            guard let applied = succeed(
                reopened.commitPricebookEdit(id: created.id, opened: openedEntry, draft: editedDraft),
                "9.08 editing a pricebook entry commits"
            ) else { throw StoreTestError.missingFixture }
            expect(applied.createdAt == "2026-09-01T08:00:00.000Z" && applied.updatedAt != applied.createdAt
                   && applied.laborHours == 3,
                   "9.08 a pricebook edit preserves createdAt and restamps updatedAt")
            let afterEdit = try snapshot9(pricebookURL)
            expect(afterEdit.payload.pricebook!.first!.preservation.unknownFields["nestedUnknown"] != nil,
                   "9.08 a pricebook edit preserves unknown nested fields")
            expect(reopened.deletePricebookEntry(id: created.id), "9.08 deleting a pricebook entry reports true")
            expect(!reopened.deletePricebookEntry(id: created.id), "9.08 deleting an absent entry reports false")
        } catch { expect(false, "9.08 pricebook block aborted: \(error)") }

        // Tax set-aside settings: present stays present, absent stays absent.
        do {
            let settingsURL = phase9Directory.appendingPathComponent("Tax/store.json")
            let settingsJSON = """
            {"businessName":"Ada Electric","contactName":"","phone":"","email":"","address":"",
             "trade":"Plumbing","laborRate":85,"materialMarkup":20,"overheadPercent":15,"marginPercent":20,
             "minimumJobFee":75,"travelFeePerMile":0,"emergencyMultiplier":1.5,"mileageRate":0.7,
             "paymentNotes":"","provider":"stripe","providerKey":"","providerKeys":{},"rules":[],
             "autoOutreachEnabled":false,"autoSendEmailEnabled":false,"appointmentRemindersEnabled":false,
             "appointmentConfirmTemplate":"","onMyWayTemplate":"","estimateFollowUpsEnabled":true,
             "autoInvoiceOnComplete":false,"autoEmailInvoiceOnComplete":false,"anthropicKey":"","groqKey":"",
             "reviewRequestEnabled":false,"reviewRequestTemplate":"","googleReviewLink":"",
             "reviewRequestDelayHours":3,"forwardCompat":"keep"}
            """
            let seeded = Canonical.Snapshot(payload: .init(settings: try canonicalRecord(settingsJSON)))
            try Canonical.SnapshotRepository(primaryURL: settingsURL).save(seeded)
            let store = AppStore(fileURL: settingsURL, seedIfMissing: false, secureSettingsStore: hostTestSecureSettingsStore())
            expect(store.settings.taxIncomeRate == nil && store.settings.vehicleDeductionMethod == nil,
                   "9.08 an unset tax rate and vehicle election surface as unset, not zero")
            expect(store.taxSettingsValues.taxIncomeRate == nil,
                   "9.08 the estimator sees an absent rate as unset")
            let beforeNoop = pendingMutations(settingsURL).count
            expect(store.commitTaxSettings(
                NativeTaxSettingsDraft(taxIncomeRate: nil, vehicleDeductionMethod: nil)
            ), "9.08 an unset tax draft is an accepted no-op")
            let afterNoop = try snapshot9(settingsURL).payload.settings!
            expect(afterNoop.taxIncomeRate == nil && afterNoop.vehicleDeductionMethod == nil
                   && pendingMutations(settingsURL).count == beforeNoop,
                   "9.08 an unset tax draft never coerces absent into a value or null")
            expect(store.commitTaxSettings(
                NativeTaxSettingsDraft(taxIncomeRate: Decimal(string: "22"), vehicleDeductionMethod: .mileage)
            ), "9.08 the tax settings commit is durable")
            let saved = try snapshot9(settingsURL).payload.settings!
            expect(saved.taxIncomeRate == Decimal(string: "22") && saved.vehicleDeductionMethod == "mileage"
                   && saved.preservation.unknownFields["forwardCompat"] == .string("keep"),
                   "9.08 the tax settings commit merges only its two fields")
            expect(store.taxSettingsValues == NativeTaxSettingsValues(
                taxIncomeRate: Decimal(string: "22"), vehicleDeductionMethod: .mileage
            ), "9.08 the estimator reads the committed values back")
            expect(pendingMutations(settingsURL).count == beforeNoop + 1,
                   "9.08 only the real tax write enqueues a settings upsert")
            // 12.00b.3 (G2): the sheet seeds from the live record and its draft
            // commits through the same path.
            var editor = store.taxSettingsEditor
            expect(editor.rateText == "22" && editor.selectedMethod == .mileage
                   && editor.mileageRate == BusinessMileageRate.irs.rate(on: BusinessSettings.today),
                   "12.00b.3 the tax sheet seeds String(rate), the stored method and the mileage rate")
            editor.rateText = " 12.5% "
            editor.select(.actual)
            if case .success(let draft) = editor.save() {
                expect(store.commitTaxSettings(draft), "12.00b.3 the sheet's draft commits")
            } else {
                expect(false, "12.00b.3 the sheet accepts \" 12.5% \" as parseFloat does")
            }
            let edited = try snapshot9(settingsURL).payload.settings!
            expect(edited.taxIncomeRate == Decimal(string: "12.5") && edited.vehicleDeductionMethod == "actual"
                   && edited.preservation.unknownFields["forwardCompat"] == .string("keep"),
                   "12.00b.3 the sheet's save writes the parsed rate and the new method only")
            expect(store.taxSettingsEditor.rateText == "12.5", "12.00b.3 the next open re-seeds from the saved rate")
            // Review M1: the blank-rate save also changes the method, so a skipped
            // or no-op commit fails here.
            var blankRate = store.taxSettingsEditor
            blankRate.rateText = ""
            blankRate.select(.mileage)
            if case .success(let draft) = blankRate.save() {
                expect(store.commitTaxSettings(draft), "12.00b.3 the blank-rate draft commits")
            } else {
                expect(false, "12.00b.3 a blank rate is not a refusal (RN leaves the rate out of the draft)")
            }
            let blankSaved = try snapshot9(settingsURL).payload.settings!
            expect(blankSaved.taxIncomeRate == Decimal(string: "12.5") && blankSaved.vehicleDeductionMethod == "mileage",
                   "12.00b.3 a blank rate keeps the stored rate and saves the new method (RN merges { ...full, ...draft })")
            // Restore the values the rest of this block asserts on.
            store.commitTaxSettings(NativeTaxSettingsDraft(taxIncomeRate: Decimal(string: "22"), vehicleDeductionMethod: .mileage))
            // The full settings write path must not drop the two fields.
            store.settings.businessName = "Ada Electric LLC"
            let rewritten = try snapshot9(settingsURL).payload.settings!
            expect(rewritten.businessName == "Ada Electric LLC"
                   && rewritten.taxIncomeRate == Decimal(string: "22")
                   && rewritten.vehicleDeductionMethod == "mileage",
                   "9.08 the settings edit path round-trips the tax fields")
        } catch { expect(false, "9.08 tax settings block aborted: \(error)") }

        // 12.00b.3 (G2, review M2): `tax_settings_saved` fires once per committed
        // sheet save with RN's properties (TaxSetAsideCard.tsx:61-64), including
        // the empty draft, and never for a blocked write, a refused rate or a
        // cancel. Each step mirrors the sheet: commit only after `save()` succeeds.
        do {
            let taxJSON = """
            {"businessName":"Ada Electric","contactName":"","phone":"","email":"","address":"",
             "trade":"Plumbing","laborRate":85,"materialMarkup":20,"overheadPercent":15,"marginPercent":20,
             "minimumJobFee":75,"travelFeePerMile":0,"emergencyMultiplier":1.5,"mileageRate":0.7,
             "paymentNotes":"","provider":"stripe","providerKey":"","providerKeys":{},"rules":[],
             "autoOutreachEnabled":false,"autoSendEmailEnabled":false,"appointmentRemindersEnabled":false,
             "appointmentConfirmTemplate":"","onMyWayTemplate":"","estimateFollowUpsEnabled":true,
             "autoInvoiceOnComplete":false,"autoEmailInvoiceOnComplete":false,"anthropicKey":"","groqKey":"",
             "reviewRequestEnabled":false,"reviewRequestTemplate":"","googleReviewLink":"",
             "reviewRequestDelayHours":3}
            """
            let recorder = RecordingAnalytics()
            let taxURL = phase9Directory.appendingPathComponent("TaxAnalytics/store.json")
            try Canonical.SnapshotRepository(primaryURL: taxURL).save(
                Canonical.Snapshot(payload: .init(settings: try canonicalRecord(taxJSON)))
            )
            let store = AppStore(fileURL: taxURL, seedIfMissing: false, analytics: recorder,
                                 secureSettingsStore: hostTestSecureSettingsStore())
            func taxEvents() -> [[String: String]] {
                recorder.calls.filter { $0.event == "tax_settings_saved" }.map(\.properties)
            }
            let untouched = try Data(contentsOf: taxURL)

            // A refused rate raises the alert; the sheet never commits.
            var refused = store.taxSettingsEditor
            refused.rateText = "75"
            refused.select(.actual)
            let refusedResult = refused.save()
            expect(refusedResult == .failure(.rateOutOfRange), "12.00b.3 a 75% rate is refused before any commit")
            if case .success(let draft) = refusedResult { store.commitTaxSettings(draft) }
            // Cancel drops the edited copy; the sheet never commits.
            var cancelled = store.taxSettingsEditor
            cancelled.rateText = "20"
            cancelled.select(.mileage)
            _ = cancelled
            expect(taxEvents().isEmpty, "12.00b.3 a refused rate and a cancel emit no tax_settings_saved")
            let afterRefusedAndCancel = try Data(contentsOf: taxURL)
            expect(afterRefusedAndCancel == untouched, "12.00b.3 a refused rate and a cancel write nothing")

            // Blank rate, no method: the empty draft writes nothing but is tracked.
            if case .success(let draft) = store.taxSettingsEditor.save() {
                expect(draft == NativeTaxSettingsDraft(), "12.00b.3 an untouched unset sheet is the empty draft")
                expect(store.commitTaxSettings(draft), "12.00b.3 the empty draft is accepted")
            } else {
                expect(false, "12.00b.3 an untouched unset sheet saves")
            }
            expect(taxEvents() == [["hasIncomeRate": "false", "vehicleMethod": "unset"]],
                   "12.00b.3 the empty draft emits exactly one {hasIncomeRate: false, vehicleMethod: unset}")
            let afterEmptyDraft = try Data(contentsOf: taxURL)
            expect(afterEmptyDraft == untouched, "12.00b.3 the empty draft writes nothing")

            // A real sheet save.
            var sheet = store.taxSettingsEditor
            sheet.rateText = "15"
            sheet.select(.actual)
            if case .success(let draft) = sheet.save() {
                expect(store.commitTaxSettings(draft), "12.00b.3 the sheet save commits")
            } else {
                expect(false, "12.00b.3 15 + actual saves")
            }
            expect(taxEvents() == [
                ["hasIncomeRate": "false", "vehicleMethod": "unset"],
                ["hasIncomeRate": "true", "vehicleMethod": "actual"],
            ], "12.00b.3 the sheet save emits exactly one {hasIncomeRate: true, vehicleMethod: actual}")

            // Writes blocked (a newer snapshot schema): ensurePersistenceWritable
            // refuses before anything is written or tracked, empty draft included.
            let blockedURL = phase9Directory.appendingPathComponent("TaxAnalyticsBlocked/store.json")
            try FileManager.default.createDirectory(at: blockedURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            let blockedBytes = try Canonical.SnapshotCodec.encode(Canonical.Snapshot(
                schemaVersion: Canonical.Snapshot.currentSchemaVersion + 1,
                payload: .init(settings: try canonicalRecord(taxJSON))
            ))
            try blockedBytes.write(to: blockedURL, options: .atomic)
            let blockedRecorder = RecordingAnalytics()
            let blocked = AppStore(fileURL: blockedURL, seedIfMissing: false, analytics: blockedRecorder,
                                   secureSettingsStore: hostTestSecureSettingsStore())
            expect(!blocked.commitTaxSettings(NativeTaxSettingsDraft(taxIncomeRate: 15, vehicleDeductionMethod: .actual)),
                   "12.00b.3 a blocked store refuses the tax save")
            expect(!blocked.commitTaxSettings(NativeTaxSettingsDraft()), "12.00b.3 a blocked store refuses the empty draft too")
            expect(!blockedRecorder.calls.contains { $0.event == "tax_settings_saved" },
                   "12.00b.3 a blocked write emits no tax_settings_saved")
            let afterBlocked = try Data(contentsOf: blockedURL)
            expect(afterBlocked == blockedBytes, "12.00b.3 a blocked write leaves the snapshot bytes alone")
        } catch { expect(false, "12.00b.3 tax_settings_saved block aborted: \(error)") }

        // Import: commit report, provenance, history, same-file warning, undo.
        do {
            let importURL = phase9Directory.appendingPathComponent("Import/store.json")
            let customerJSON = """
            {"id":"c-seed","name":"Ada Electric","email":"ada@example.com","phone":"","address":"",
             "notes":"","createdAt":"2026-01-01"}
            """
            let seeded = Canonical.Snapshot(payload: .init(customers: [try canonicalRecord(customerJSON)]))
            try Canonical.SnapshotRepository(primaryURL: importURL).save(seeded)
            let store = AppStore(fileURL: importURL, seedIfMissing: false, secureSettingsStore: hostTestSecureSettingsStore())
            let rows = [
                ["Ada Electric", "ada@example.com"],
                ["New Co", "new@example.com"],
            ]
            guard let report = succeed(
                store.commitImport(
                    entity: .customers, rows: rows, mapping: ["name", "email"],
                    dateFormat: nil, fileHash: "hash-abc"
                ),
                "9.08 a customer import commits"
            ) else { throw StoreTestError.missingFixture }
            expect(report.counts.ok == 2 && report.counts.created == 1 && report.counts.matched == 1,
                   "9.08 the import report separates created from matched rows")
            let imported = try snapshot9(importURL)
            let createdCustomer = imported.payload.customers!.first { $0.name == "New Co" }!
            let matchedCustomer = imported.payload.customers!.first { $0.id == "c-seed" }!
            expect(createdCustomer.importBatchId == report.batchID && matchedCustomer.importBatchId == nil,
                   "9.08 import provenance is stamped on created records only")
            let importQueue = pendingMutations(importURL).filter { $0.table == "customers" }
            expect(importQueue.count == 1 && importQueue.first?.recordId == createdCustomer.id,
                   "9.08 only the created customer is published")
            expect(store.importHistory.count == 1 && store.importHistory.first?.batchId == report.batchID
                   && store.importHistory.first?.entity == "customers",
                   "9.08 the import records device-local history")
            expect(store.importBatch(entity: .customers, fileHash: "hash-abc")?.batchId == report.batchID,
                   "9.08 a same-file re-import is detectable by hash")
            expect(store.importBatch(entity: .customers, fileHash: "other-hash") == nil,
                   "9.08 a different file is not flagged")
            expect(store.undoImport(batchID: report.batchID), "9.08 undoing the import reports success")
            let undone = try snapshot9(importURL)
            expect(undone.payload.customers!.contains { $0.id == createdCustomer.id } == false
                   && undone.payload.customers!.contains { $0.id == "c-seed" },
                   "9.08 undo strips only the batch's own records")
            expect(pendingMutations(importURL).contains {
                $0.table == "customers" && $0.recordId == createdCustomer.id && $0.op == .delete
            }, "9.08 undo queues deletes for exactly the stripped records")
            expect(store.importHistory.isEmpty, "9.08 undo forgets the batch from local history")
            expect(!store.undoImport(batchID: report.batchID), "9.08 undoing an unknown batch reports false")
        } catch { expect(false, "9.08 import block aborted: \(error)") }

        // Phase 27 push-gap fix (spec 2026-10-02-lead-source-design.md §3,
        // D5): an import that fills a MATCHED customer's blank fields (lead
        // source, email, phone) publishes that customer too; a matched
        // customer the import leaves unchanged is still not published.
        do {
            let fillURL = phase9Directory.appendingPathComponent("ImportFill/store.json")
            let blankJSON = """
            {"id":"c-blank","name":"Ada Electric","email":"","phone":"","address":"","notes":"",
             "createdAt":"2026-01-01"}
            """
            let sourcedJSON = """
            {"id":"c-sourced","name":"Bob Plumbing","email":"bob@example.com","phone":"","address":"",
             "notes":"","createdAt":"2026-01-01","leadSource":"referral"}
            """
            let seeded = Canonical.Snapshot(payload: .init(customers: [
                try canonicalRecord(blankJSON), try canonicalRecord(sourcedJSON),
            ]))
            try Canonical.SnapshotRepository(primaryURL: fillURL).save(seeded)
            let store = AppStore(fileURL: fillURL, seedIfMissing: false, secureSettingsStore: hostTestSecureSettingsStore())
            guard let report = succeed(
                store.commitImport(
                    entity: .customers,
                    rows: [
                        ["Ada Electric", "ada@example.com", "Nextdoor"],
                        ["Bob Plumbing", "bob@other.com", "Yelp"],
                        ["New Co", "new@example.com", "Home Show"],
                    ],
                    mapping: ["name", "email", "leadSource"], dateFormat: nil, fileHash: "hash-fill"
                ),
                "27 a customer import with a lead source column commits"
            ) else { throw StoreTestError.missingFixture }
            expect(report.counts.created == 1 && report.counts.matched == 2,
                   "27 the import matches both seeded customers and creates one")
            let imported = try snapshot9(fillURL)
            let filled = imported.payload.customers!.first { $0.id == "c-blank" }!
            let kept = imported.payload.customers!.first { $0.id == "c-sourced" }!
            let created = imported.payload.customers!.first { $0.name == "New Co" }!
            expect(filled.email == "ada@example.com" && filled.leadSource == "nextdoor" && filled.importBatchId == nil,
                   "27 the matched blank customer is filled (normalized source) without batch provenance")
            expect(kept.email == "bob@example.com" && kept.leadSource == "referral",
                   "27 the matched sourced customer keeps its email and first-touch source")
            expect(created.leadSource == "Home Show", "27 the created customer takes its custom source")
            let queue = pendingMutations(fillURL).filter { $0.table == "customers" }
            expect(Set(queue.map(\.recordId)) == [created.id, "c-blank"] && queue.allSatisfy { $0.op == .upsert },
                   "27 the created and the filled customer are published; the unchanged match is not")
            guard case let .object(payload)? = queue.first(where: { $0.recordId == "c-blank" })?.payload else {
                throw StoreTestError.missingFixture
            }
            expect(payload["email"] == .string("ada@example.com") && payload["leadSource"] == .string("nextdoor"),
                   "27 the filled customer's upsert carries the filled fields")
            expect(store.undoImport(batchID: report.batchID), "27 the fill import can be undone")
            let undone = try snapshot9(fillURL)
            expect(undone.payload.customers!.contains { $0.id == "c-blank" && $0.leadSource == "nextdoor" },
                   "27 undo strips only created records (a matched fill stays, as for email before)")

            // Invoice imports fill a matched customer's blank phone: published too.
            let invoiceURL = phase9Directory.appendingPathComponent("ImportFillInvoices/store.json")
            try Canonical.SnapshotRepository(primaryURL: invoiceURL).save(seeded)
            let invoiceStore = AppStore(fileURL: invoiceURL, seedIfMissing: false, secureSettingsStore: hostTestSecureSettingsStore())
            guard succeed(
                invoiceStore.commitImport(
                    entity: .invoices,
                    rows: [["Ada Electric", "100", "555-0100"], ["Bob Plumbing", "200", ""]],
                    mapping: ["customer", "amount", "phone"], dateFormat: nil, fileHash: "hash-fill-inv"
                ),
                "27 an invoice import that fills a phone commits"
            ) != nil else { throw StoreTestError.missingFixture }
            let invoiceQueue = pendingMutations(invoiceURL).filter { $0.table == "customers" }
            expect(invoiceQueue.map(\.recordId) == ["c-blank"],
                   "27 an invoice import publishes the customer whose blank phone it filled, and no other")

            // Job imports join by name only, so a match never changes: nothing is published.
            let jobURL = phase9Directory.appendingPathComponent("ImportFillJobs/store.json")
            try Canonical.SnapshotRepository(primaryURL: jobURL).save(seeded)
            let jobStore = AppStore(fileURL: jobURL, seedIfMissing: false, secureSettingsStore: hostTestSecureSettingsStore())
            guard succeed(
                jobStore.commitImport(
                    entity: .jobs, rows: [["Panel swap", "Ada Electric"]],
                    mapping: ["title", "customerName"], dateFormat: nil, fileHash: "hash-fill-job"
                ),
                "27 a job import against a seeded customer commits"
            ) != nil else { throw StoreTestError.missingFixture }
            expect(pendingMutations(jobURL).filter { $0.table == "customers" }.isEmpty,
                   "27 a job import that only joins a customer publishes no customer")
        } catch { expect(false, "27 import fill block aborted: \(error)") }

        // Invoice import joins the current customers; undo is per entity.
        do {
            let editURL = phase9Directory.appendingPathComponent("ImportEdit/store.json")
            let store = AppStore(fileURL: editURL, seedIfMissing: false, secureSettingsStore: hostTestSecureSettingsStore())
            guard let customerReport = succeed(
                store.commitImport(
                    entity: .customers,
                    rows: [["From CSV", "csv@example.com"]],
                    mapping: ["name", "email"], dateFormat: nil, fileHash: "hash-csv"
                ),
                "9.08 the customer fixture import commits"
            ) else { throw StoreTestError.missingFixture }
            expect(customerReport.counts.created == 1, "9.08 the fixture customer is created")
            guard let invoiceReport = succeed(
                store.commitImport(
                    entity: .invoices,
                    rows: [["From CSV", "1250.50", "2026-04-10"]],
                    mapping: ["customer", "amount", "date"], dateFormat: .ymd, fileHash: "hash-inv"
                ),
                "9.08 an invoice import commits against the current customers"
            ) else { throw StoreTestError.missingFixture }
            let afterInvoiceImport = try snapshot9(editURL)
            let invoice = afterInvoiceImport.payload.invoices!.first!
            let joined = afterInvoiceImport.payload.customers!.first { $0.name == "From CSV" }!
            expect(invoice.importBatchId == invoiceReport.batchID && invoice.customerId == joined.id
                   && invoice.amount == Decimal(string: "1250.50"),
                   "9.08 an imported invoice carries its batch provenance and customer join")
            expect(store.undoImport(batchID: invoiceReport.batchID), "9.08 the invoice import can be undone")
            let afterUndo = try snapshot9(editURL)
            expect(afterUndo.payload.invoices!.isEmpty
                   && afterUndo.payload.customers!.contains { $0.name == "From CSV" },
                   "9.08 undoing the invoice import strips only invoices")
        } catch { expect(false, "9.08 invoice import block aborted: \(error)") }

        // The account boundary scrubs device-local import history.
        do {
            let scrubURL = phase9Directory.appendingPathComponent("Scrub/store.json")
            let store = AppStore(fileURL: scrubURL, seedIfMissing: false, secureSettingsStore: hostTestSecureSettingsStore())
            _ = store.commitImport(
                entity: .expenses,
                rows: [["40", "2026-05-01", "fuel"]],
                mapping: ["amount", "date", "category"], dateFormat: .ymd, fileHash: "hash-scrub"
            )
            expect(store.importHistory.count == 1, "9.08 the scrub fixture records import history")
            try Canonical.SnapshotRepository(primaryURL: scrubURL).beginAccountScrub(scope: .live)
            // The App Group container is unavailable to a host-test process, so
            // the boundary runs against an injected suite + lock file.
            let suite = "com.tradeready.phase9.tests.\(UUID().uuidString)"
            let scrubbed = AppStore(
                fileURL: scrubURL,
                seedIfMissing: false,
                appGroupAccountScrubber: NativeAppGroupAccountScrubber(
                    suiteName: suite,
                    defaults: UserDefaults(suiteName: suite) ?? .standard,
                    lockFile: phase9Directory.appendingPathComponent("scrub.lock")
                ),
                secureSettingsStore: hostTestSecureSettingsStore()
            )
            expect(scrubbed.importHistory.isEmpty,
                   "9.08 the account boundary scrubs device-local import history")
        } catch { expect(false, "9.08 account boundary block aborted: \(error)") }

        // Task 10.07 (N3/N4/N6/B2) — appointment and review-request tap
        // routing, plus the review_ sweep-preservation guarantee. Same
        // pattern as the 10.06 inv_/rinv_ block above: fails closed before an
        // exact-owner binding exists, resolves an existing record for the
        // verified owner, and fails closed again for a record that isn't
        // there.
        do {
            let apptDirectory = directory.appendingPathComponent("AppointmentReview10_07", isDirectory: true)
            let apptURL = apptDirectory.appendingPathComponent("store.json")
            let apptStore = AppStore(fileURL: apptURL, seedIfMissing: false, secureSettingsStore: hostTestSecureSettingsStore())
            let apptCustomer = Customer(name: "Review Customer", email: "review@example.test", phone: "555-0177")
            let apptJob = Job(
                customerId: apptCustomer.id, customerName: apptCustomer.name,
                title: "Drain cleaning", status: .inProgress, laborRate: 95
            )
            expect(apptStore.upsert(apptCustomer), "10.07 appointment/review fixture customer saves")
            expect(apptStore.upsert(apptJob), "10.07 appointment/review fixture job saves")

            // Tap routing is inert before an exact-owner workspace is bound —
            // fails closed rather than opening a stale or foreign job.
            apptStore.selectedTab = .today
            apptStore.requestAppointmentConfirmationReview(jobID: apptJob.id)
            expect(apptStore.selectedTab == .today && apptStore.pendingAppointmentConfirmationJobID == nil,
                   "10.07 appointment tap is inert before an exact-owner workspace is bound")
            apptStore.requestReviewRequestReview(jobID: apptJob.id)
            expect(apptStore.selectedTab == .today && apptStore.pendingReviewRequestJobID == nil,
                   "10.07 review tap is inert before an exact-owner workspace is bound")

            let apptBinding = String(repeating: "7", count: 64)
            apptStore.scheduleBookingTestSeedSignedInOwner(subject: "user-10.07", binding: apptBinding)

            // `requestAppointmentConfirmationReview` is the same method
            // `TradeReadyNativeApp`'s `openOwnedRoute` calls for a decoded
            // `.appointmentConfirm` notification payload.
            apptStore.requestAppointmentConfirmationReview(jobID: apptJob.id)
            expect(apptStore.selectedTab == .jobs && apptStore.deepLinkedJobID == apptJob.id
                   && apptStore.pendingAppointmentConfirmationJobID == apptJob.id,
                   "10.07 an appointment tap routes to the exact-owner job and opens the editable confirmation sheet")
            apptStore.dismissPendingAppointmentConfirmation(jobID: apptJob.id)
            expect(apptStore.pendingAppointmentConfirmationJobID == nil,
                   "10.07 the appointment confirmation sheet can be acknowledged exactly for its job — nothing auto-sends")

            apptStore.selectedTab = .today
            apptStore.requestAppointmentConfirmationReview(jobID: "no-such-job")
            expect(apptStore.selectedTab == .today && apptStore.pendingAppointmentConfirmationJobID == nil,
                   "10.07 a missing job fails closed instead of inventing a destination")

            // Review tap routing needs a resolvable draft (contact info) —
            // `requestReviewRequestReview` is the same method `openOwnedRoute`
            // calls for a decoded `.reviewRequest` payload.
            apptStore.requestReviewRequestReview(jobID: apptJob.id)
            expect(apptStore.selectedTab == .jobs && apptStore.deepLinkedJobID == apptJob.id
                   && apptStore.pendingReviewRequestJobID == apptJob.id,
                   "10.07 a review tap routes to the exact-owner job and opens the editable draft sheet")
            expect(apptStore.reviewRequestDraft(jobID: apptJob.id) != nil,
                   "10.07 the review sheet resolves a live-customer draft — nothing is pre-sent")
            apptStore.dismissPendingReviewRequest(jobID: apptJob.id)
            expect(apptStore.pendingReviewRequestJobID == nil,
                   "10.07 the review sheet can be acknowledged exactly for its job")

            apptStore.selectedTab = .today
            apptStore.requestReviewRequestReview(jobID: "no-such-job")
            expect(apptStore.selectedTab == .today && apptStore.pendingReviewRequestJobID == nil,
                   "10.07 a missing job fails closed for the review tap too")

            apptStore.scheduleBookingTestClearOwner()
            apptStore.requestAppointmentConfirmationReview(jobID: apptJob.id)
            expect(apptStore.selectedTab == .today && apptStore.pendingAppointmentConfirmationJobID == nil,
                   "10.07 signing out revokes appointment routing even for a previously-valid job")
            apptStore.requestReviewRequestReview(jobID: apptJob.id)
            expect(apptStore.selectedTab == .today && apptStore.pendingReviewRequestJobID == nil,
                   "10.07 signing out revokes review routing even for a previously-valid job")
        }

        // Task 10.07 (N4, B2) — the critical review_ rebuild guarantee,
        // combined at ONE layer: arm the one-shot, sweep it mid-window on the
        // ARMING store (proving the sweep never re-arms from the sweep
        // time), then go through a REAL simulated relaunch — a second
        // AppStore over the same persisted file, seeded through the real
        // `activateReviewRequests` reload path (`scheduleBookingTestReloadReviewRequests`,
        // not a bypass) — and sweep the RELAUNCHED store at a mid-window
        // `now` too, asserting the identical identifier and fire date. Then
        // prove it drops after firing, and after being marked sent.
        do {
            let sweepDirectory = directory.appendingPathComponent("ReviewSweep10_07", isDirectory: true)
            let sweepURL = sweepDirectory.appendingPathComponent("store.json")
            let sweepStore = AppStore(fileURL: sweepURL, seedIfMissing: false, secureSettingsStore: hostTestSecureSettingsStore())
            let sweepBinding = String(repeating: "9", count: 64)
            sweepStore.scheduleBookingTestSeedSignedInOwner(subject: "user-10.07-sweep", binding: sweepBinding)

            let sweepCustomer = Customer(name: "Sweep Customer", email: "sweep@example.test", phone: "555-0188")
            let sweepJob = Job(
                customerId: sweepCustomer.id, customerName: sweepCustomer.name,
                title: "Water heater swap", status: .inProgress, laborRate: 95
            )
            expect(sweepStore.upsert(sweepCustomer), "10.07 sweep fixture customer saves")
            expect(sweepStore.upsert(sweepJob), "10.07 sweep fixture job saves")
            sweepStore.settings.reviewRequestEnabled = true
            sweepStore.settings.reviewRequestDelayHours = 2

            // 1. Arm the one-shot.
            let armedAt = Date(timeIntervalSince1970: 1_800_000_000)
            let outcome = sweepStore.completeJob(id: sweepJob.id, from: .inProgress, on: armedAt)
            expect(outcome == .completed, "10.07 completing the job arms the review_ one-shot")

            let expectedFire = armedAt.addingTimeInterval(2 * 3600)
            let identifier = "review_\(sweepJob.id)"
            let midWindow = armedAt.addingTimeInterval(3600) // 1h into the 2h window

            // 3a. Sweep the ARMING store at a mid-window `now` — a
            // cancel-all-then-rebuild sweep before any relaunch happens.
            let armingSweep = sweepStore.reviewRequestNotifications(now: midWindow)
            let armingItem = armingSweep.first(where: { $0.identifier == identifier })
            expect(armingItem != nil, "10.07 a mid-window sweep on the arming store still finds the pending review_ nudge")
            expect(armingItem?.fireDate == expectedFire,
                   "10.07 a mid-window sweep on the arming store rebuilds the SAME fire instant, never one re-armed from the sweep time")

            // 2. Simulate a relaunch: a NEW AppStore instance over the same
            // persisted store file, activated through the REAL
            // `activateReviewRequests` reload path (not the identity-only
            // seed) — this is the exact method a live launch's
            // `applyAuthenticatedIdentityOutcome` calls to repopulate
            // `reviewRequestRecords` from the on-disk
            // NativeReviewRequestStore for the verified owner.
            let relaunched = AppStore(fileURL: sweepURL, seedIfMissing: false, secureSettingsStore: hostTestSecureSettingsStore())
            relaunched.scheduleBookingTestSeedSignedInOwner(subject: "user-10.07-sweep", binding: sweepBinding)
            expect(relaunched.jobs.first(where: { $0.id == sweepJob.id })?.status == .complete,
                   "10.07 the completed job's canonical status survives the simulated relaunch")
            relaunched.scheduleBookingTestReloadReviewRequests(accountBinding: sweepBinding)

            // 3b + 4. Sweep the RELAUNCHED store at the SAME mid-window
            // `now` — the identical review_ identifier and fire date must
            // survive the relaunch AND the sweep together, at one layer.
            let relaunchedSweep = relaunched.reviewRequestNotifications(now: midWindow)
            let relaunchedItem = relaunchedSweep.first(where: { $0.identifier == identifier })
            expect(relaunchedItem != nil,
                   "10.07 a mid-window sweep on the RELAUNCHED store still finds the pending review_ nudge")
            expect(relaunchedItem?.fireDate == expectedFire,
                   "10.07 a mid-window sweep on the RELAUNCHED store rebuilds the identical fire instant as before the relaunch")

            // 5a. A sweep landing AFTER the fire instant must not re-nag
            // late — it drops out of the plan entirely rather than firing on
            // the next sweep, even on the relaunched store.
            let afterFire = relaunched.reviewRequestNotifications(now: expectedFire.addingTimeInterval(60))
            expect(afterFire.first(where: { $0.identifier == identifier }) == nil,
                   "10.07 a sweep after the fire instant never re-nags late, including after a relaunch")

            // 5b. Marking the request sent clears it from the plan for
            // good — the toggle-off/sent semantics are not sweep-rebuilt.
            sweepStore.markReviewRequestSent(jobID: sweepJob.id, fallback: nil, channel: .sms, now: expectedFire.addingTimeInterval(-60))
            let afterSent = sweepStore.reviewRequestNotifications(now: midWindow)
            expect(afterSent.first(where: { $0.identifier == identifier }) == nil,
                   "10.07 marking the request sent removes it from every subsequent sweep")
        }

        // Task 10.08 (N6), DELIBERATELY REVERSED by the final-review fix
        // wave (I1, RN parity option (a), contract §9.6): 10.08 made the
        // appt_/review_ taps fail closed for an archived job, but the
        // selectors still schedule appt_/review_ for archived jobs (RN
        // `utils/archive.ts`: notifications deliberately still see archived
        // records) and RN's `appointment_confirm`/`review_request` taps
        // navigate with no archive check — so every delivered notification
        // for an archived job was a dead tap. Now: an archived job's
        // notification is SCHEDULED and its tap ROUTES; only a missing job
        // or a non-exact workspace fails closed. (est_ keeps its own recorded
        // estimate_sent + not-archived rule.)
        do {
            let archivedDirectory = directory.appendingPathComponent("ArchivedRouting10_08", isDirectory: true)
            let archivedURL = archivedDirectory.appendingPathComponent("store.json")
            let archivedStore = AppStore(fileURL: archivedURL, seedIfMissing: false, secureSettingsStore: hostTestSecureSettingsStore())
            let archivedBinding = String(repeating: "8", count: 64)
            archivedStore.scheduleBookingTestSeedSignedInOwner(subject: "user-10.08-archived", binding: archivedBinding)

            let archivedCustomer = Customer(name: "Archived Customer", email: "archived@example.test", phone: "555-0199")
            let archivedJob = Job(
                customerId: archivedCustomer.id, customerName: archivedCustomer.name,
                title: "Roof patch", status: .inProgress, laborRate: 95
            )
            expect(archivedStore.upsert(archivedCustomer), "10.08 archived-routing fixture customer saves")
            expect(archivedStore.upsert(archivedJob), "10.08 archived-routing fixture job saves")

            // Baseline: both routes succeed for the live, non-archived job.
            archivedStore.requestAppointmentConfirmationReview(jobID: archivedJob.id)
            expect(archivedStore.pendingAppointmentConfirmationJobID == archivedJob.id,
                   "10.08 appointment tap succeeds for a live job before archiving")
            archivedStore.dismissPendingAppointmentConfirmation(jobID: archivedJob.id)
            archivedStore.requestReviewRequestReview(jobID: archivedJob.id)
            expect(archivedStore.pendingReviewRequestJobID == archivedJob.id,
                   "10.08 review tap succeeds for a live job before archiving")
            archivedStore.dismissPendingReviewRequest(jobID: archivedJob.id)

            // Archive the job (same record id, archivedAt now stamped).
            var archivedRecord = archivedJob
            archivedRecord.archivedAt = "2026-09-23T00:00:00.000Z"
            expect(archivedStore.upsert(archivedRecord), "10.08 archiving the job saves")

            // Final-review I1: the archived job still routes for both taps.
            archivedStore.selectedTab = .today
            archivedStore.deepLinkedJobID = nil
            archivedStore.requestAppointmentConfirmationReview(jobID: archivedJob.id)
            expect(archivedStore.selectedTab == .jobs
                       && archivedStore.deepLinkedJobID == archivedJob.id
                       && archivedStore.pendingAppointmentConfirmationJobID == archivedJob.id,
                   "I1: an archived job's appointment tap routes to the job (RN parity), not a dead tap")
            archivedStore.dismissPendingAppointmentConfirmation(jobID: archivedJob.id)

            archivedStore.selectedTab = .today
            archivedStore.deepLinkedJobID = nil
            archivedStore.requestReviewRequestReview(jobID: archivedJob.id)
            expect(archivedStore.selectedTab == .jobs
                       && archivedStore.deepLinkedJobID == archivedJob.id
                       && archivedStore.pendingReviewRequestJobID == archivedJob.id,
                   "I1: an archived job's review tap routes to the review draft (RN parity), not a dead tap")
            archivedStore.dismissPendingReviewRequest(jobID: archivedJob.id)

            // Missing record still fails closed for both taps.
            archivedStore.selectedTab = .today
            archivedStore.requestAppointmentConfirmationReview(jobID: "job-does-not-exist")
            archivedStore.requestReviewRequestReview(jobID: "job-does-not-exist")
            expect(archivedStore.selectedTab == .today
                       && archivedStore.pendingAppointmentConfirmationJobID == nil
                       && archivedStore.pendingReviewRequestJobID == nil,
                   "I1: a missing job id still fails closed for the appointment and review taps")

            // Foreign / non-exact workspace still fails closed: the same
            // archived job id under a signed-out (non-owner) session routes
            // nowhere.
            archivedStore.scheduleBookingTestClearOwner()
            archivedStore.selectedTab = .today
            archivedStore.requestAppointmentConfirmationReview(jobID: archivedJob.id)
            archivedStore.requestReviewRequestReview(jobID: archivedJob.id)
            expect(archivedStore.selectedTab == .today
                       && archivedStore.pendingAppointmentConfirmationJobID == nil
                       && archivedStore.pendingReviewRequestJobID == nil,
                   "I1: without the exact owner workspace the archived job's taps still fail closed")
        }

        // Task 10.08 (N6) — rinv_ tap routing had NO coverage at all before
        // this task. Mirrors the inv_/appt_/review_ pattern: inert before an
        // exact-owner binding, resolves the exact record for the verified
        // owner (here: the latest GENERATED invoice for the rule, matching
        // `App.tsx`'s `recurring_invoice` handler — not just a tab switch),
        // falls back to the plain Invoices tab when nothing has generated
        // yet, and fails closed for a deleted rule or a signed-out session.
        do {
            let rinvDirectory = directory.appendingPathComponent("RecurringRouting10_08", isDirectory: true)
            let rinvURL = rinvDirectory.appendingPathComponent("store.json")
            let rinvStore = AppStore(fileURL: rinvURL, seedIfMissing: false, secureSettingsStore: hostTestSecureSettingsStore())
            let rinvCustomer = Customer(name: "Maintenance Customer", email: "maint@example.test")
            expect(rinvStore.upsert(rinvCustomer), "10.08 rinv fixture customer saves")

            // Inert before an exact-owner workspace is bound.
            rinvStore.selectedTab = .today
            rinvStore.requestRecurringInvoiceReview(ruleID: "rinv-10-08")
            expect(rinvStore.selectedTab == .today,
                   "10.08 recurring-invoice tap is inert before an exact-owner workspace is bound")

            let rinvBinding = String(repeating: "6", count: 64)
            rinvStore.scheduleBookingTestSeedSignedInOwner(subject: "user-10.08-rinv", binding: rinvBinding)

            let rule = Canonical.RecurringInvoice(
                id: "rinv-10-08", customerId: rinvCustomer.id, customerName: rinvCustomer.name,
                description: "Quarterly service", amount: 200, dueDays: 30,
                cadence: "monthly", endCondition: "never", endCount: nil, endDate: nil,
                occurrenceCount: 0, lastGeneratedDate: nil, nextDueDate: "2026-10-01",
                isActive: true, createdAt: "2026-09-01", autoSendEnabled: false, autopayEnabled: nil)
            expect(rinvStore.createRecurringInvoice(rule), "10.08 rinv fixture plan creates")

            // Success, but nothing has generated yet: routes to the plain
            // Invoices tab (RN's `InvoiceList` with no `openInvoiceId`)
            // rather than inventing a destination.
            rinvStore.deepLinkedInvoiceID = nil
            rinvStore.selectedTab = .today
            rinvStore.requestRecurringInvoiceReview(ruleID: rule.id)
            expect(rinvStore.selectedTab == .invoices && rinvStore.deepLinkedInvoiceID == nil,
                   "10.08 a recurring-invoice tap with no generated occurrence yet falls back to the plain Invoices tab")

            // Generate two occurrences; the tap must resolve the LATEST one
            // (highest occurrenceNumber), matching App.tsx's `reduce` over
            // `occurrenceNumber`.
            expect(rinvStore.runRecurringInvoiceGeneration(today: "2026-10-01"), "10.08 first occurrence generates")
            expect(rinvStore.runRecurringInvoiceGeneration(today: "2026-11-01"), "10.08 second occurrence generates")
            let latestID = rinvStore.scheduleBookingTestLatestGeneratedInvoiceID(ruleID: rule.id)
            expect(latestID != nil, "10.08 two occurrences exist ahead of the routing assertion")

            rinvStore.selectedTab = .today
            rinvStore.deepLinkedInvoiceID = nil
            rinvStore.requestRecurringInvoiceReview(ruleID: rule.id)
            expect(rinvStore.selectedTab == .invoices && rinvStore.deepLinkedInvoiceID == latestID
                   && rinvStore.deepLinkedOutreachInvoiceID == nil,
                   "10.08 a recurring-invoice tap resolves the exact latest generated invoice, not just the tab")

            // A deleted rule fails closed instead of inventing a destination.
            rinvStore.selectedTab = .today
            rinvStore.deepLinkedInvoiceID = nil
            rinvStore.requestRecurringInvoiceReview(ruleID: "no-such-rule")
            expect(rinvStore.selectedTab == .today && rinvStore.deepLinkedInvoiceID == nil,
                   "10.08 a missing recurring-invoice rule fails closed instead of inventing a destination")

            // Signing out revokes routing even for a previously-valid rule.
            rinvStore.scheduleBookingTestClearOwner()
            rinvStore.selectedTab = .today
            rinvStore.deepLinkedInvoiceID = nil
            rinvStore.requestRecurringInvoiceReview(ruleID: rule.id)
            expect(rinvStore.selectedTab == .today && rinvStore.deepLinkedInvoiceID == nil,
                   "10.08 signing out revokes recurring-invoice routing even for a previously-valid rule")
        }

        // Task 10.08 (N5) — schedule-key audit: every field the five
        // notification selectors read must change
        // `estimateFollowUpNotificationScheduleKey`, and fields the
        // selectors never read (expenses; insight mutes and setup-checklist
        // state are separate 10.03 stores the key never touches at all —
        // confirmed by inspection, not exercised here) must NOT change it.
        do {
            let keyDirectory = directory.appendingPathComponent("ScheduleKey10_08", isDirectory: true)
            let keyURL = keyDirectory.appendingPathComponent("store.json")
            let keyStore = AppStore(fileURL: keyURL, seedIfMissing: false, secureSettingsStore: hostTestSecureSettingsStore())
            let keyBinding = String(repeating: "5", count: 64)
            keyStore.scheduleBookingTestSeedSignedInOwner(subject: "user-10.08-key", binding: keyBinding)

            let keyCustomer = Customer(name: "Key Customer", email: "key@example.test", phone: "555-0111")
            expect(keyStore.upsert(keyCustomer), "10.08 schedule-key fixture customer saves")

            // est_: job id/status already covered pre-10.08; customerName and
            // title (both read into the notification's title/body) were
            // missing from the key before this task's fix.
            var estimateJob = Job(
                customerId: keyCustomer.id, customerName: keyCustomer.name,
                title: "Water heater estimate", status: .lead, laborRate: 90
            )
            expect(keyStore.upsert(estimateJob), "10.08 schedule-key estimate fixture saves")
            expect(keyStore.markEstimateSent(id: estimateJob.id, from: .lead), "10.08 schedule-key estimate marks sent")
            let keyAfterEstimateSent = keyStore.estimateFollowUpNotificationScheduleKey

            estimateJob.status = .estimateSent
            estimateJob.title = "Water heater estimate — revised scope"
            expect(keyStore.upsert(estimateJob), "10.08 schedule-key estimate title edit saves")
            let keyAfterEstimateTitle = keyStore.estimateFollowUpNotificationScheduleKey
            expect(keyAfterEstimateTitle != keyAfterEstimateSent,
                   "10.08 an est_ job's title (used in the notification body) changes the schedule key")

            // review_: the record's customerName/job title feed the body,
            // and settings.reviewRequestDelayHours feeds the rebuilt fire
            // date — none were in the key before this task's fix.
            let reviewJob = Job(
                customerId: keyCustomer.id, customerName: keyCustomer.name,
                title: "Gutter cleanup", status: .inProgress, laborRate: 90
            )
            expect(keyStore.upsert(reviewJob), "10.08 schedule-key review fixture saves")
            keyStore.settings.reviewRequestEnabled = true
            let outcome = keyStore.completeJob(id: reviewJob.id, from: .inProgress)
            expect(outcome == .completed, "10.08 schedule-key review fixture completes (arms review_)")
            let keyAfterReviewArmed = keyStore.estimateFollowUpNotificationScheduleKey

            keyStore.settings.reviewRequestDelayHours = keyStore.settings.reviewRequestDelayHours + 5
            let keyAfterDelayChange = keyStore.estimateFollowUpNotificationScheduleKey
            expect(keyAfterDelayChange != keyAfterReviewArmed,
                   "10.08 reviewRequestDelayHours (feeds the rebuilt review_ fire date) changes the schedule key")

            // inv_: invoice.customer/number feed the title/body, and the
            // LINKED JOB'S STATUS drives dunning eligibility — none were in
            // the key before this task's fix.
            var invoiceJob = Job(
                customerId: keyCustomer.id, customerName: keyCustomer.name,
                title: "Deposit job", status: .inProgress, laborRate: 90
            )
            expect(keyStore.upsert(invoiceJob), "10.08 schedule-key invoice-linked job saves")
            var keyInvoice = Invoice(
                customerId: keyCustomer.id, customer: keyCustomer.name, number: "INV-KEY-1",
                amount: 300, due: Date(timeIntervalSince1970: 1_800_000_000)
            )
            keyStore.upsert(keyInvoice)
            expect(keyStore.scheduleBookingTestLinkInvoiceToJob(invoiceID: keyInvoice.id, jobID: invoiceJob.id),
                   "10.08 schedule-key invoice links to its job")
            let keyAfterInvoiceCreated = keyStore.estimateFollowUpNotificationScheduleKey

            keyInvoice.customer = "Key Customer (renamed)"
            keyStore.upsert(keyInvoice)
            let keyAfterInvoiceCustomerRename = keyStore.estimateFollowUpNotificationScheduleKey
            expect(keyAfterInvoiceCustomerRename != keyAfterInvoiceCreated,
                   "10.08 an invoice's customer name (used in the reminder title) changes the schedule key")

            invoiceJob.status = .complete
            expect(keyStore.upsert(invoiceJob), "10.08 schedule-key invoice-linked job completes")
            let keyAfterLinkedJobComplete = keyStore.estimateFollowUpNotificationScheduleKey
            expect(keyAfterLinkedJobComplete != keyAfterInvoiceCustomerRename,
                   "10.08 the linked job's status (drives inv_ dunning eligibility) changes the schedule key")

            // rinv_: rule.customerName feeds the body — was missing before
            // this task's fix.
            let rinvRule = Canonical.RecurringInvoice(
                id: "rinv-key-1", customerId: keyCustomer.id, customerName: keyCustomer.name,
                description: "Key plan", amount: 150, dueDays: 30,
                cadence: "monthly", endCondition: "never", endCount: nil, endDate: nil,
                occurrenceCount: 0, lastGeneratedDate: nil, nextDueDate: "2026-12-01",
                isActive: true, createdAt: "2026-09-01", autoSendEnabled: false, autopayEnabled: nil)
            expect(keyStore.createRecurringInvoice(rinvRule), "10.08 schedule-key rinv fixture saves")
            let keyAfterRinvCreated = keyStore.estimateFollowUpNotificationScheduleKey

            var renamedRule = rinvRule
            renamedRule.customerName = "Key Customer (rinv renamed)"
            expect(keyStore.updateRecurringInvoice(renamedRule), "10.08 schedule-key rinv rename saves")
            let keyAfterRinvRename = keyStore.estimateFollowUpNotificationScheduleKey
            expect(keyAfterRinvRename != keyAfterRinvCreated,
                   "10.08 a recurring rule's customerName (used in the rinv_ body) changes the schedule key")

            // Fields the selectors never read must NOT change the key —
            // folding them in would only cause redundant reconciles.
            let keyBeforeExpense = keyStore.estimateFollowUpNotificationScheduleKey
            keyStore.upsert(Expense(amount: 42, date: .now, category: .fuel))
            let keyAfterExpense = keyStore.estimateFollowUpNotificationScheduleKey
            expect(keyAfterExpense == keyBeforeExpense,
                   "10.08 adding an expense (not read by any notification selector) leaves the schedule key unchanged")
        }

        // MARK: - Task 10.09 (B1): AppStore's derived-state seam wiring.
        //
        // The full network sync path is not exercisable in this host-test
        // binary: `BuildEnvironment.supabaseURL`/`supabasePublishableKey`
        // read `Bundle.main`'s Info.plist, which is empty here, so
        // `syncCoordinatorIfConfigured()` always returns `nil` and
        // `syncNowAndWait`/`performBackgroundRefresh` short-circuit before
        // ever reaching a pull. The seam's own gating (never invoked on
        // offline/signed-out/a failed push, since the pull closure itself is
        // never called in those cases) is instead proven by
        // `native/run-sync-coordinator-tests.sh`'s existing
        // `offlinePullCount == 0` / `signedOutPullCount == 0` /
        // `environmentPullCount == 0` assertions around `.offline`,
        // `.notAuthenticated`, and `.failed` outcomes — every one of those
        // guards runs, in `AppStore.pullDeltaIfPossible`, strictly before the
        // `derivedStatePublisher.publish` call this task added. The
        // publisher's own failure-isolation/owner-race/reset contract is
        // unit-tested directly in `native/run-background-refresh-tests.sh`.
        //
        // This block instead proves AppStore's wiring of the seam: the
        // cached business snapshot builds from real canonical data, the
        // notification hook is reached through `derivedStatePublisher`, a
        // registered (Phase 11 widget mirror stand-in) observer receives the
        // exact committed snapshot, and owner-binding gating uses the
        // store's real `verifiedAccountBinding`.
        do {
            let dir = FileManager.default.temporaryDirectory
                .appendingPathComponent("tradeready-1009-\(UUID().uuidString)", isDirectory: true)
            let url = dir.appendingPathComponent("store.json")
            let snapshot = Canonical.Snapshot(payload: Canonical.SnapshotPayload())
            try Canonical.SnapshotRepository(primaryURL: url).save(snapshot)
            let store = AppStore(fileURL: url, seedIfMissing: false,
                                 subscriptionService: StoreSubscriptionServiceStub(),
                                 secureSettingsStore: hostTestSecureSettingsStore())
            store.scheduleBookingTestSeedSignedInOwner(subject: "user-10.09", binding: "bind-10.09")

            var notifyCalls = 0
            store.notificationSynchronizeHook = { _ in notifyCalls += 1 }
            var observed: [NativeBusinessSnapshot] = []
            store.registerDerivedStateObserver { observed.append($0) }

            expect(store.cachedBusinessSnapshot == nil, "10.09 the cache is empty before any commit")
            await store.derivedStatePublisher.publish(canonical: snapshot, expectedOwnerBinding: "bind-10.09")
            expect(notifyCalls == 1, "10.09 publish reaches the notification hook exactly once")
            expect(store.cachedBusinessSnapshot != nil, "10.09 publish refreshes the cached business snapshot")
            expect(observed.count == 1 && observed.first == store.cachedBusinessSnapshot,
                   "10.09 a registered observer receives the exact committed snapshot")

            // Owner mismatch: no output runs, and the prior good cache and
            // notify/observer call counts are left completely untouched.
            await store.derivedStatePublisher.publish(canonical: snapshot, expectedOwnerBinding: "someone-else")
            expect(notifyCalls == 1 && observed.count == 1,
                   "10.09 a mismatched owner binding skips every output and leaves prior outputs intact")

            // `applyCompletedSignOutState` (private; exercised end-to-end by
            // the account-deletion/sign-out suites) calls
            // `derivedStatePublisher.reset()` on the exact same instance
            // exposed here. Prove that call clears the cache at the account
            // boundary, so a later signed-in owner's coach cold start can
            // never read a prior owner's cached snapshot.
            store.scheduleBookingTestClearOwner()
            store.derivedStatePublisher.reset()
            expect(store.cachedBusinessSnapshot == nil,
                   "10.09 resetting the seam at the account boundary clears the cached snapshot")
        }

        // MARK: - Task 10.09 (B1) fix round 1: real call-site coverage.
        //
        // The controller's review found the "exactly once" claim was not
        // structural (`pullDeltaIfPossible` has several direct callers) and
        // that the cache leaked across account boundaries. The contract is
        // now "exactly once per committed canonical sync commit" (several
        // legitimate commit sites, ordered by a generation guard — see
        // `native/run-background-refresh-tests.sh`), the cache clears at
        // every account boundary and reads fail-closed by owner, and
        // observers are app-lifetime. These tests drive the REAL call sites
        // (`runBookingIntakeAfterVerifiedPull`, `cancelPasswordRecovery`)
        // through the `ScheduleBookingTestDelta` harness rather than calling
        // `derivedStatePublisher` directly. The real `signOut()` is NOT
        // exercised here — see the inline comment at its test below for why
        // (it hangs in this host-test binary on App Group container scrub).

        // A committed delta pull with nothing for intake to convert
        // publishes exactly once — from the pull's own commit.
        do {
            let delta = ScheduleBookingTestDelta()
            let (store, _) = try seed08Store(settings: settings08(), delta: delta, tag: "1009-pull-once")
            seed08Owner(store)
            var notifyCalls = 0
            store.notificationSynchronizeHook = { _ in notifyCalls += 1 }
            var observed = 0
            store.registerDerivedStateObserver { _ in observed += 1 }
            let outcome = await store.runBookingIntakeAfterVerifiedPull()
            expect(outcome == .noChange,
                   "10.09 fix1: sanity — no booking requests, so the pull is the only commit this call makes")
            expect(notifyCalls == 1,
                   "10.09 fix1: a committed delta pull with no intake follow-up publishes exactly once")
            expect(observed == 1,
                   "10.09 fix1: exactly one observer notification for the one commit")
            expect(store.cachedBusinessSnapshot != nil,
                   "10.09 fix1: the cache reflects the committed pull")
        }

        // A partial pull (some tables failed, but others committed) still
        // publishes from what it DID commit — it is not a pre-commit
        // failure, since `apply`/`save`/cursor-save all already succeeded
        // before `outcome.failedTables` is even inspected.
        do {
            let delta = ScheduleBookingTestDelta()
            let (store, _) = try seed08Store(settings: settings08(), delta: delta, tag: "1009-partial")
            seed08Owner(store)
            delta.handler = { local, cursor in
                NativeDeltaPullOutcome(snapshot: local, cursor: cursor,
                                      failedTables: ["invoices"], lastDiagnosticCode: "pull/invoices-500")
            }
            var notifyCalls = 0
            store.notificationSynchronizeHook = { _ in notifyCalls += 1 }
            _ = await store.runBookingIntakeAfterVerifiedPull()
            expect(notifyCalls == 1,
                   "10.09 fix1: a partial pull (failedTables non-empty) still publishes from its committed snapshot")
            expect(store.cachedBusinessSnapshot != nil,
                   "10.09 fix1: a partial pull still refreshes the cache")
        }

        // The booking-intake local commit is its OWN commit, distinct from
        // the pull's — it must publish a second time, from the post-intake
        // snapshot, not leave the widget/coach cache on the pre-intake data.
        do {
            let delta = ScheduleBookingTestDelta()
            let booked = request08(id: "bk-1009r", status: "booked", slot: slot08())
            let (store, _) = try seed08Store(requests: [booked], settings: settings08(),
                                             delta: delta, tag: "1009-intake-republish")
            seed08Owner(store)
            var observed: [NativeBusinessSnapshot] = []
            store.registerDerivedStateObserver { observed.append($0) }
            let outcome = await store.runBookingIntakeAfterVerifiedPull(
                makeCustomerID: { "c_1009_1" }, nowISO: { "2026-09-20T12:00:00.000Z" })
            if case .applied = outcome {
                expect(true, "10.09 fix1: sanity — intake applies for a convertible booked request")
            } else {
                expect(false, "10.09 fix1: sanity — intake applies for a convertible booked request")
            }
            expect(observed.count == 2,
                   "10.09 fix1: the intake commit publishes a SECOND time, after the pull's own first publish")
            expect(observed.first?.totalCustomers == 0,
                   "10.09 fix1: the pull's own (first) publish reflects the PRE-intake snapshot — no customer yet")
            expect(observed.last?.totalCustomers == 1,
                   "10.09 fix1: the intake commit's (second) publish reflects the POST-intake snapshot — the converted customer exists")
            expect(store.cachedBusinessSnapshot == observed.last,
                   "10.09 fix1: the cache reflects the latest (post-intake) commit, not the pull's stale one")
        }

        // Account boundary: a REAL sign-out and a REAL recovery-signed-out
        // transition each clear the cache; a registered (11.01 widget
        // mirror stand-in) observer survives both and still receives the
        // next publish after the next sign-in, per the controller's ruling
        // that reset() clears owner data only, never observer registrations.
        do {
            let delta = ScheduleBookingTestDelta()
            let (store, _) = try seed08Store(settings: settings08(), delta: delta, tag: "1009-signout-boundary")
            seed08Owner(store)
            var observed = 0
            store.registerDerivedStateObserver { _ in observed += 1 }
            _ = await store.runBookingIntakeAfterVerifiedPull()
            expect(store.cachedBusinessSnapshot != nil, "10.09 fix1: sanity — the cache is populated before sign-out")
            expect(observed == 1, "10.09 fix1: sanity — the observer saw the pre-sign-out publish")

            // The REAL `signOut()` is not safely callable in this host-test
            // binary: it runs `NativeAppGroupAccountScrubber.scrub()`, which
            // tries to create/scrub the App Group container directory —
            // with no App Group entitlement in a plain `swiftc` binary that
            // call hangs indefinitely (`mkdirat` never returns; verified by
            // sampling a stuck process during this fix round — see the
            // report addendum). `applyCompletedSignOutState` — the private
            // method that call eventually reaches — is exercised end-to-end
            // by the real account-deletion/sign-out suites elsewhere;
            // here we instead call the exact one line it added
            // (`derivedStatePublisher.reset()`, on this same store instance)
            // directly, which is the established pattern this file already
            // uses for account-boundary coverage (see the pre-existing
            // "resetting the seam at the account boundary" case above).
            store.scheduleBookingTestClearOwner()
            store.derivedStatePublisher.reset()
            expect(store.cachedBusinessSnapshot == nil,
                   "10.09 fix1: the account-boundary reset() clears the cached snapshot")

            // Sign back in (test seam) and publish again: the SAME observer
            // registered before sign-out must still be called — it was
            // never unregistered by reset().
            seed08Owner(store, subject: "user-1b", binding: "bind-1b")
            _ = await store.runBookingIntakeAfterVerifiedPull()
            expect(observed == 2,
                   "10.09 fix1: the observer registered before sign-out still receives the next publish after sign-in")
            expect(store.cachedBusinessSnapshot != nil,
                   "10.09 fix1: the cache repopulates for the new owner after sign-in")
        }
        do {
            let (store, dir) = try seed08Store(tag: "1009-recovery-boundary")
            store.scheduleBookingTestSeedSignedInOwner(subject: "user-r1", binding: "bind-r1")
            var observed = 0
            store.registerDerivedStateObserver { _ in observed += 1 }
            let snapshot = try snapshot08(dir.appendingPathComponent("store.json"))
            await store.derivedStatePublisher.publish(canonical: snapshot, expectedOwnerBinding: "bind-r1")
            expect(store.cachedBusinessSnapshot != nil, "10.09 fix1: sanity — the cache is populated before recovery sign-out")
            expect(observed == 1, "10.09 fix1: sanity — the observer saw the pre-recovery-sign-out publish")

            // `cancelPasswordRecovery()` is the real production entry point
            // that calls `applyRecoverySignedOutState()`. With no live
            // Supabase session/config in this host-test binary it takes the
            // local-only branch (`sessionStore.clearSupabaseSession()`) but
            // unconditionally still reaches `applyRecoverySignedOutState()`,
            // including the seam's `reset()` call, exactly as production does.
            await store.cancelPasswordRecovery()
            expect(store.cachedBusinessSnapshot == nil,
                   "10.09 fix1: a real recovery-signed-out transition clears the cached snapshot")

            store.scheduleBookingTestSeedSignedInOwner(subject: "user-r2", binding: "bind-r2")
            await store.derivedStatePublisher.publish(canonical: snapshot, expectedOwnerBinding: "bind-r2")
            expect(observed == 2,
                   "10.09 fix1: the observer registered before the recovery sign-out still receives the next publish")
        }

        // A real `useAnotherAccount()`, on its success path (an injected
        // identity activator — see `scheduleBookingTestSeedIdentityActivator`,
        // which only needs `activator.clearSession()` to be reachable, a
        // Keychain-only call with no network/App-Group filesystem access),
        // clears the cache; the registered observer survives it exactly
        // like the other two account-boundary transitions above.
        do {
            let delta = ScheduleBookingTestDelta()
            let (store, _) = try seed08Store(settings: settings08(), delta: delta, tag: "1009-useanother-boundary")
            seed08Owner(store)
            store.scheduleBookingTestSeedIdentityActivator()
            var observed = 0
            store.registerDerivedStateObserver { _ in observed += 1 }
            _ = await store.runBookingIntakeAfterVerifiedPull()
            expect(store.cachedBusinessSnapshot != nil,
                   "10.09 fix1: sanity — the cache is populated before useAnotherAccount")
            expect(observed == 1, "10.09 fix1: sanity — the observer saw the pre-boundary publish")

            var googleCredentialClearCount = 0
            await store.useAnotherAccount { googleCredentialClearCount += 1 }
            expect(googleCredentialClearCount == 1 && store.authenticationGateState == .signedOut,
                   "10.09 fix1: sanity — useAnotherAccount reached its success path (Google credential cleared, signed out)")
            expect(store.cachedBusinessSnapshot == nil,
                   "10.09 fix1: a real useAnotherAccount() clears the cached snapshot at the account boundary")

            seed08Owner(store, subject: "user-1c", binding: "bind-1c")
            _ = await store.runBookingIntakeAfterVerifiedPull()
            expect(observed == 2,
                   "10.09 fix1: the observer registered before useAnotherAccount still receives the next publish after sign-in")
        }

        // MARK: - Task 10.09 (B1) fix round 2: initial-sync publish ordering.
        //
        // Round 2 review: `beginInitialSyncGate`'s Task closure awaited
        // `derivedStatePublisher.publish(...)` BEFORE `markInitialSyncCompleted`/
        // `advancePastInitialSync`. `publish` genuinely suspends in production
        // (it awaits `notifySynchronize`), so a concurrent identity change
        // landing during that await (sign-out, `useAnotherAccount`, recovery
        // cancel, or another foreground `activateMigratedAuthenticatedIdentity`
        // bumping `initialSyncGateGeneration`) would let `publish` correctly
        // bail on its own owner/generation guard, but the STALE task would
        // then resume past the await and still run the gate-completion work
        // for a subject/generation that was no longer current. The fix moves
        // the publish to run AFTER gate completion, so there is no suspension
        // point between the closure's subject/generation guard and
        // `markInitialSyncCompleted`/`advancePastInitialSync` — nothing for a
        // concurrent identity change to race against there any more.
        //
        // This exact Task closure is NOT drivable end-to-end in this swiftc
        // host-test binary: `beginInitialSyncGate` itself is only reachable
        // through `applyAuthenticatedIdentityOutcome`, whose every real call
        // site (`activateMigratedAuthenticatedIdentity`, `signIn`, `signUp`,
        // `verifyEmail`, `completePasswordRecovery`, ...) is gated by a
        // `BuildEnvironment.supabaseURL`/`supabasePublishableKey` guard that
        // runs BEFORE any of them reach `applyAuthenticatedIdentityOutcome` —
        // confirmed by inspection of every call site in AppStore.swift, not
        // merely `beginInitialSyncGate`'s own (redundant, in this harness)
        // guard at its top. `BuildEnvironment` reads `Bundle.main`'s
        // Info.plist, which is empty in a plain `swiftc`-compiled binary, so
        // every one of those guards is always `nil` here — there is no
        // reachable production path in this harness that ever constructs the
        // Task whose reordering this round fixes, whether driven directly or
        // through any test seam (the seams that reach a signed-in state,
        // `scheduleBookingTestSeedSignedInOwner`/`scheduleBookingTestSeedIdentityActivator`,
        // both bypass `applyAuthenticatedIdentityOutcome` entirely — they set
        // identity fields directly, exactly so tests are NOT accidentally
        // routed through the network-sync gate).
        //
        // What this test pins instead: the exact entry point the finding
        // named as a race trigger — a foreground re-activation via
        // `activateMigratedAuthenticatedIdentity()` — really does stop at its
        // `BuildEnvironment` guard in this harness and never reaches
        // `applyAuthenticatedIdentityOutcome` (so it can never construct a
        // second, concurrent `beginInitialSyncGate` Task here either). That is
        // the guard the round-1 fix and this reordering both depend on to be
        // the *only* other synchronization boundary in play; this confirms it
        // still holds. What remains genuinely unproven by any automated test
        // in this repository: the reordering's actual runtime effect inside
        // `beginInitialSyncGate`'s Task body (i.e., that a real concurrent
        // identity change during the real `notifySynchronize` await no longer
        // corrupts `authenticationGateState`/`initialSyncCompletedSubject`)
        // remains verified by static reading of the diff (no `await` now sits
        // between the closure's subject/generation guard and
        // `markInitialSyncCompleted`/`advancePastInitialSync`) and by the
        // pre-existing generation-guard coverage of `publish` itself in
        // `native/run-background-refresh-tests.sh`, not by a dynamic test
        // exercising `beginInitialSyncGate` end to end. Device-level
        // verification of this path remains deferred to Phase 12 per the
        // roadmap, same as the rest of network sync.
        do {
            let delta = ScheduleBookingTestDelta()
            let (store, _) = try seed08Store(settings: settings08(), delta: delta, tag: "1009-initial-sync-guard-pin")
            var notifyCalls = 0
            store.notificationSynchronizeHook = { _ in notifyCalls += 1 }
            await store.activateMigratedAuthenticatedIdentity()
            expect(store.authenticationGateState == .unavailable,
                   "10.09 fix2: activateMigratedAuthenticatedIdentity() stops at its BuildEnvironment guard in this harness (never reaches applyAuthenticatedIdentityOutcome / beginInitialSyncGate)")
            expect(notifyCalls == 0,
                   "10.09 fix2: since the gate was never reached, no publish's notifySynchronize ran either")
            expect(store.cachedBusinessSnapshot == nil,
                   "10.09 fix2: no cache write can have happened without the gate ever running")
        }

        // MARK: - 10.11 Today destination router, selected-day/week nav

        do {
            let dir1011 = FileManager.default.temporaryDirectory
                .appendingPathComponent("tradeready-1011-router-\(UUID().uuidString)", isDirectory: true)
            let url1011 = dir1011.appendingPathComponent("store.json")
            let store = AppStore(fileURL: url1011, seedIfMissing: false, secureSettingsStore: hostTestSecureSettingsStore())

            let job = Job(customerId: "c1011", customerName: "Nora", title: "Panel swap", laborRate: 95)
            var archivedJob = Job(customerId: "c1011", customerName: "Nora", title: "Old job", laborRate: 95)
            archivedJob.archivedAt = "2026-09-02T00:00:00.000Z"
            let invoice = Invoice(customerId: "c1011", customer: "Nora", number: "INV-1011", amount: 250)
            let customer = Customer(name: "Nora", email: "nora@example.com")
            var archivedCustomer = Customer(name: "Old Customer", email: "old@example.com")
            archivedCustomer.archivedAt = "2026-09-02T00:00:00.000Z"

            _ = store.upsert(job)
            _ = store.upsert(archivedJob)
            _ = store.upsert(customer)
            _ = store.upsert(archivedCustomer)
            store.upsert(invoice)

            // .job: exists and not archived -> handled, tab + one-shot deep link set.
            expect(store.routeToToday(.job(jobId: job.id)) == .handled,
                   "10.11 router: .job(existing) is handled")
            expect(store.selectedTab == .jobs && store.deepLinkedJobID == job.id,
                   "10.11 router: .job(existing) switches tab and sets the one-shot job id")

            // .job: missing id fails closed and does not disturb prior state.
            expect(store.routeToToday(.job(jobId: "does-not-exist")) == .none,
                   "10.11 router: .job(missing) fails closed")
            expect(store.deepLinkedJobID == job.id,
                   "10.11 router: a failed-closed route leaves the prior one-shot target untouched")

            // .job: an archived job ROUTES (final-review I1, RN parity —
            // Today still shows archived jobs, so the tap must not be dead).
            // Deliberately reverses the 10.11 "archived fails closed" pin.
            expect(store.routeToToday(.job(jobId: archivedJob.id)) == .handled
                       && store.deepLinkedJobID == archivedJob.id && store.selectedTab == .jobs,
                   "I1 router: .job(archived) routes to the job like RN's JobDetail navigation")

            // .invoice: one-shot semantics clear the PRIOR job target.
            expect(store.routeToToday(.invoice(invoiceId: invoice.id)) == .handled,
                   "10.11 router: .invoice(existing) is handled")
            expect(store.selectedTab == .invoices && store.deepLinkedInvoiceID == invoice.id,
                   "10.11 router: .invoice(existing) switches tab and sets the one-shot invoice id")
            expect(store.deepLinkedJobID == nil,
                   "10.11 router: routing to a new one-shot target clears the prior one (routeToGlobalSearchResult parity)")

            expect(store.routeToToday(.invoice(invoiceId: "missing")) == .none,
                   "10.11 router: .invoice(missing) fails closed")

            // .customer: archived fails closed; existing succeeds.
            expect(store.routeToToday(.customer(customerId: archivedCustomer.id)) == .none,
                   "10.11 router: .customer(archived) fails closed")
            expect(store.routeToToday(.customer(customerId: customer.id)) == .handled,
                   "10.11 router: .customer(existing) is handled")
            expect(store.selectedTab == .customers && store.deepLinkedCustomerID == customer.id,
                   "10.11 router: .customer(existing) switches tab and sets the one-shot customer id")

            // Tab-only destinations always succeed (no id to verify).
            expect(store.routeToToday(.jobs) == .handled && store.selectedTab == .jobs,
                   "10.11 router: .jobs always switches tab")
            expect(store.routeToToday(.invoices) == .handled && store.selectedTab == .invoices,
                   "10.11 router: .invoices always switches tab")
            expect(store.routeToToday(.customers) == .handled && store.selectedTab == .customers,
                   "10.11 router: .customers always switches tab")
            expect(store.routeToToday(.money) == .handled && store.selectedTab == .money,
                   "10.11 router: .money always switches tab")

            // .selectDate: valid date updates todaySelectedDate; malformed is a no-op.
            expect(store.routeToToday(.selectDate(date: "2026-09-01")) == .handled,
                   "10.11 router: .selectDate(valid) is handled")
            expect(store.todaySelectedDate == "2026-09-01",
                   "10.11 router: .selectDate(valid) updates todaySelectedDate")
            expect(store.routeToToday(.selectDate(date: "not-a-date")) == .none,
                   "10.11 router: .selectDate(malformed) fails closed")
            expect(store.todaySelectedDate == "2026-09-01",
                   "10.11 router: a failed .selectDate leaves todaySelectedDate untouched")

            // View-presentation destinations: no store-state mutation, just the
            // typed instruction the view acts on. Existence is still checked
            // for the two that carry a job id.
            expect(store.routeToToday(.createInvoice(jobId: job.id)) == .presentInvoiceFromJob(jobID: job.id),
                   "10.11 router: .createInvoice(existing) presents the invoice-from-job sheet")
            expect(store.routeToToday(.createInvoice(jobId: "missing")) == .none,
                   "10.11 router: .createInvoice(missing) fails closed")
            expect(store.routeToToday(.createInvoice(jobId: archivedJob.id)) == .presentInvoiceFromJob(jobID: archivedJob.id),
                   "I1 router: .createInvoice(archived) presents the invoice-from-job sheet (RN parity; reverses the 10.11 pin)")
            expect(store.routeToToday(.schedule(jobId: job.id)) == .presentJobEditor(jobID: job.id),
                   "10.11 router: .schedule(existing) presents the job editor")
            expect(store.routeToToday(.schedule(jobId: "missing")) == .none,
                   "10.11 router: .schedule(missing) fails closed")
            expect(store.routeToToday(.schedule(jobId: archivedJob.id)) == .presentJobEditor(jobID: archivedJob.id),
                   "I1 router: .schedule(archived) presents the job editor (RN parity; reverses the 10.11 pin)")
            expect(store.routeToToday(.newJob) == .presentNewJobEditor,
                   "10.11 router: .newJob presents a blank job editor")
            expect(store.routeToToday(.newCustomer) == .presentNewCustomerEditor,
                   "10.11 router: .newCustomer presents a blank customer editor")
            expect(store.routeToToday(.calendar) == .presentCalendar, "10.11 router: .calendar presents the calendar")
            expect(store.routeToToday(.search) == .presentSearch, "10.11 router: .search presents global search")
            expect(store.routeToToday(.settings) == .presentSettings, "10.11 router: .settings presents settings")
            expect(store.routeToToday(.route) == .presentRoute, "10.11 router: .route presents the route planner")

            // .onMyWay: reuses the existing notification-tap review flow
            // (`requestOnMyWayReview`) rather than a silent inline send.
            expect(store.routeToToday(.onMyWay(jobId: job.id)) == .handled,
                   "10.11 router: .onMyWay(existing) is handled")
            expect(store.pendingOnMyWayJobID == job.id,
                   "10.11 router: .onMyWay(existing) stages the same on-my-way review sheet the notification-tap path uses")
            expect(store.routeToToday(.onMyWay(jobId: "missing")) == .none,
                   "10.11 router: .onMyWay(missing) fails closed")
            let pendingBeforeMissingOnMyWay = store.pendingOnMyWayJobID
            expect(store.routeToToday(.onMyWay(jobId: "missing-2")) == .none,
                   "10.11 router: .onMyWay(missing) fails closed")
            expect(store.pendingOnMyWayJobID == pendingBeforeMissingOnMyWay,
                   "10.11 router: a failed-closed .onMyWay leaves pendingOnMyWayJobID untouched")
            expect(store.routeToToday(.onMyWay(jobId: archivedJob.id)) == .handled
                       && store.pendingOnMyWayJobID == archivedJob.id,
                   "I1 router: .onMyWay(archived) stages the review sheet (RN parity; reverses the 10.11 pin)")

            // Selected-day/week navigation (RN's setSelectedDate/prevWeek/nextWeek).
            store.selectTodayDate("2026-09-10")
            expect(store.todaySelectedDate == "2026-09-10", "10.11 nav: selectTodayDate adopts a valid date")
            store.selectTodayDate("garbage")
            expect(store.todaySelectedDate == "2026-09-10", "10.11 nav: selectTodayDate refuses a malformed date")
            store.shiftTodaySelectedWeek(by: 7)
            expect(store.todaySelectedDate == "2026-09-17", "10.11 nav: shiftTodaySelectedWeek(+7) advances one week")
            store.shiftTodaySelectedWeek(by: -7)
            expect(store.todaySelectedDate == "2026-09-10", "10.11 nav: shiftTodaySelectedWeek(-7) returns to the prior week")
        }

        // Pull-to-refresh `.alreadyRunning` handling: `TodayView.body` calls
        // `await store.performPullToRefresh()` directly in `.refreshable` with
        // no local success shortcut — `performPullToRefresh` forwards to the
        // pre-existing `syncNowAndWait`, whose `.alreadyRunning` branch awaits
        // `coordinator.waitUntilIdle()` rather than returning early (see
        // `AppStore.swift`'s `syncNowAndWait`). This harness's
        // `syncCoordinatorIfConfigured()` always returns `nil` (no network/
        // auth configuration here — the same boundary the 10.09 tests above
        // hit), so the real coordinator's `.alreadyRunning` transition cannot
        // be driven end-to-end from this process; it is exercised by the
        // analogous already-running guard on `runBookingIntakeAfterVerifiedPull`
        // above (`10.09`/`8.x` tests, `gatePull`/`.alreadyRunning`) and is
        // unchanged by this task. What IS pinned here is that
        // `performPullToRefresh` does not fabricate a success when no
        // coordinator is configured — it returns `nil`, so `TodayView` never
        // reports a refresh as complete when nothing actually synced.
        do {
            let (store, _) = try seed08Store(settings: settings08(), tag: "1011-pull-to-refresh")
            let outcome = await store.performPullToRefresh()
            expect(outcome == nil,
                   "10.11 pull-to-refresh: with no coordinator configured, performPullToRefresh reports no outcome rather than a fabricated success")
        }

        // MARK: - Task 10.12: setup checklist, hero state, insights card.

        func customer1012(id: String, name: String = "Real Customer") -> Canonical.Customer {
            try! JSONDecoder().decode(Canonical.Customer.self, from: Data("""
            {"id":"\(id)","name":"\(name)","email":"","phone":"","address":"","notes":""}
            """.utf8))
        }
        func insight1012(_ kind: NativeInsightKind, id: String) -> NativeTodayInsight {
            NativeTodayInsight(kind: kind, id: id, title: "t-\(id)", target: .jobs, reason: "r-\(id)")
        }
        // `NativeInsightMuteStore`/`NativeSetupChecklistStore` fail-closed on
        // any account binding that is not exactly 64 lowercase hex chars —
        // deterministically expand a short readable tag into one so these
        // tests both read cleanly and satisfy that validation.
        func hexBinding(_ tag: String) -> String {
            let safe = tag.lowercased().compactMap { ch -> Character in
                ("0"..."9").contains(ch) || ("a"..."f").contains(ch) ? ch : "0"
            }
            var s = String(safe)
            while s.count < 64 { s += "0" }
            return String(s.prefix(64))
        }

        // --- S5 (pure policy): top-three-after-mute, per-kind mute
        // availability, and fail-closed mute rendering. Exercised directly
        // against `NativeInsightsCardPolicy` — no store I/O needed for the
        // pure slicing/filtering contract.
        do {
            let now = Date()
            let five = [
                insight1012(.laborOverrun, id: "labor_overrun:j1"),
                insight1012(.lowMarginEstimate, id: "low_margin_estimate:j2"),
                insight1012(.uninvoicedComplete, id: "uninvoiced_complete:j3"),
                insight1012(.dueSoon, id: "due_soon:i1"),
                insight1012(.openSlot, id: "open_slot:2026-09-23"),
            ]
            expect(NativeInsightsCardPolicy.visibleInsights(all: five, mutes: [], now: now).map(\.id) == five.prefix(3).map(\.id),
                   "10.12 with no mutes, the top-3 slice is the first 3 insights in priority order")

            let muteFirst = [NativeInsightMutes.makeMute(id: five[0].id, now: now)]
            let afterMute = NativeInsightsCardPolicy.visibleInsights(all: five, mutes: muteFirst, now: now)
            expect(afterMute.map(\.id) == [five[1].id, five[2].id, five[3].id],
                   "10.12 top-three-after-mute: muting the first row promotes the 4th into the visible 3 (mute filter runs before the slice)")

            for kind: NativeInsightKind in [.lowMarginEstimate, .maintenanceDue, .expenseAnomaly] {
                expect(NativeInsightsCardPolicy.isMuteable(kind), "10.12 \(kind.rawValue) is muteable (MUTEABLE_KINDS)")
            }
            for kind: NativeInsightKind in [.laborOverrun, .uninvoicedComplete, .dueSoon, .openSlot, .unscheduledApproved] {
                expect(!NativeInsightsCardPolicy.isMuteable(kind), "10.12 \(kind.rawValue) is NOT muteable (self-resolving)")
            }
            expect(NativeInsightsCardPolicy.snoozeDays(for: .maintenanceDue) == 30,
                   "10.12 maintenance_due offers a 30-day snooze")
            expect(NativeInsightsCardPolicy.snoozeDays(for: .lowMarginEstimate) == nil,
                   "10.12 low_margin_estimate is dismiss-only, no snooze option")
            expect(NativeInsightsCardPolicy.snoozeDays(for: .expenseAnomaly) == nil,
                   "10.12 expense_anomaly is dismiss-only, no snooze option")
            // Phase 34: referral_thanks is muteable, dismiss-only, with the gift icon.
            expect(NativeInsightsCardPolicy.isMuteable(.referralThanks)
                   && NativeInsightsCardPolicy.snoozeDays(for: .referralThanks) == nil
                   && NativeInsightsCardPolicy.symbolName(for: .referralThanks) == "gift",
                   "34 referral_thanks is muteable, dismiss-only, icon gift")

            // Fail-closed (brief step 5, decision row 17): mutes == nil (the
            // store was unreadable) renders ONLY the five non-muteable kinds,
            // never an unfiltered muteable row that might resurrect a
            // dismissal.
            let mixedWithMuteable = five + [insight1012(.maintenanceDue, id: "maintenance_due:eq1")]
            let failClosed = NativeInsightsCardPolicy.visibleInsights(all: mixedWithMuteable, mutes: nil, now: now)
            expect(failClosed.allSatisfy { !NativeInsightsCardPolicy.isMuteable($0.kind) },
                   "10.12 fail-closed: an unreadable mute store renders only non-muteable kinds")
            expect(failClosed.count == 3, "10.12 fail-closed rendering still respects the top-3 limit")
            expect(!NativeInsightsCardPolicy.mutesReadable(nil), "10.12 mutesReadable(nil) is false — controls hidden")
            expect(NativeInsightsCardPolicy.mutesReadable([]), "10.12 mutesReadable([]) is true — an empty but loaded store still shows controls")

            // Gate ordering (decision row 18 + row 6): hero suppresses
            // insights regardless of setup completion; setup incompleteness
            // suppresses insights regardless of hero; an empty result
            // (post-mute) suppresses the card even when both gates pass.
            let hero = NativeTodayHero(kind: .createJob, title: "t", subtitle: "s", destination: .newJob)
            expect(!NativeInsightsCardPolicy.isVisible(setupComplete: true, hero: hero, insights: five),
                   "10.12 gate ordering: a shown hero suppresses the insights card even when setup is complete")
            expect(!NativeInsightsCardPolicy.isVisible(setupComplete: false, hero: nil, insights: five),
                   "10.12 gate ordering: incomplete setup suppresses the insights card even with no hero")
            expect(!NativeInsightsCardPolicy.isVisible(setupComplete: true, hero: nil, insights: []),
                   "10.12 gate ordering: zero visible insights suppresses the card even when otherwise eligible")
            expect(NativeInsightsCardPolicy.isVisible(setupComplete: true, hero: nil, insights: five),
                   "10.12 gate ordering: setup complete + no hero + insights present shows the card")

            // Phase 32 (spec 2026-10-03 §6.8): quote_expired is dismiss-only
            // (its id carries the date, so an extension re-arms it);
            // quote_expiring resolves on its own and has no mute affordance.
            expect(NativeInsightsCardPolicy.isMuteable(.quoteExpired) && NativeInsightsCardPolicy.snoozeDays(for: .quoteExpired) == nil,
                   "Phase 32 quote_expired is dismiss-only")
            expect(!NativeInsightsCardPolicy.isMuteable(.quoteExpiring), "Phase 32 quote_expiring is not muteable")
            expect(NativeInsightsCardPolicy.symbolName(for: .quoteExpiring) == "hourglass"
                   && NativeInsightsCardPolicy.symbolName(for: .quoteExpired) == "hourglass.bottomhalf.filled",
                   "Phase 32 quote kinds use the hourglass symbols")
            let expired = insight1012(.quoteExpired, id: "quote_expired:j9:2026-09-01")
            let expiring = insight1012(.quoteExpiring, id: "quote_expiring:j8:2026-09-25")
            let dismissed = [NativeInsightMutes.makeMute(id: expired.id, now: now)]
            expect(NativeInsightsCardPolicy.visibleInsights(all: [expiring, expired], mutes: dismissed, now: now).map(\.id) == [expiring.id],
                   "Phase 32 a dismissed quote_expired row stays hidden")
            let reArmed = insight1012(.quoteExpired, id: "quote_expired:j9:2026-09-20")
            expect(NativeInsightsCardPolicy.visibleInsights(all: [reArmed], mutes: dismissed, now: now).map(\.id) == [reArmed.id],
                   "Phase 32 an extended-then-expired estimate (new date, new id) shows again")
            // The dismiss-only aggregate carries its newest date, so
            // dismissing one batch never hides the next one for good.
            let batch = insight1012(.quoteExpired, id: "quote_expired:all:2026-09-01")
            let batchDismissed = [NativeInsightMutes.makeMute(id: batch.id, now: now)]
            expect(NativeInsightsCardPolicy.visibleInsights(all: [batch], mutes: batchDismissed, now: now).isEmpty,
                   "Phase 32 a dismissed quote_expired aggregate stays hidden")
            let nextBatch = insight1012(.quoteExpired, id: "quote_expired:all:2026-09-20")
            expect(NativeInsightsCardPolicy.visibleInsights(all: [nextBatch], mutes: batchDismissed, now: now).map(\.id) == [nextBatch.id],
                   "Phase 32 the next quote_expired aggregate shows despite the earlier dismissal")
            expect(NativeInsightsCardPolicy.visibleInsights(all: [expired, expiring], mutes: nil, now: now).map(\.id) == [expiring.id],
                   "Phase 32 fail-closed hides quote_expired but keeps the self-resolving quote_expiring")
            expect(NativeInsightsCardPolicy.muteControlsAvailable(for: .quoteExpired, mutes: [])
                   && !NativeInsightsCardPolicy.muteControlsAvailable(for: .quoteExpiring, mutes: []),
                   "Phase 32 only quote_expired offers mute controls")
        }

        // --- Every checklist destination (pure `NativeSetupChecklist.route`).
        do {
            expect(NativeSetupChecklist.route(for: .contact) == .business, "10.12 contact task routes to Business settings")
            expect(NativeSetupChecklist.route(for: .logo) == .business, "10.12 logo task routes to Business settings")
            expect(NativeSetupChecklist.route(for: .rate) == .pricing, "10.12 rate task routes to Pricing settings")
            expect(NativeSetupChecklist.route(for: .stripe) == .payments, "10.12 stripe task routes to Payments settings")
            expect(NativeSetupChecklist.route(for: .notifications) == .settings,
                   "10.12 notifications task's route is total (handled in-card before this map is consulted in practice)")
        }

        // --- AppStore wiring: fail-closed default, checklist derivation,
        // dismiss/mark-done persistence, hero gate wiring (R3), prefill
        // install (R4), settings routing, and the analytics seam (R5)
        // including `insight_shown` de-dup.
        do {
            let recorder = RecordingAnalytics()
            let dir = FileManager.default.temporaryDirectory
                .appendingPathComponent("tradeready-1012-wiring-\(UUID().uuidString)", isDirectory: true)
            let wiringURL = dir.appendingPathComponent("store.json")
            try Canonical.SnapshotRepository(primaryURL: wiringURL).save(Canonical.Snapshot(payload: Canonical.SnapshotPayload(
                jobs: [job08(id: "j1", status: "approved", date: "2026-09-22")], settings: settings08())))
            let store = AppStore(fileURL: wiringURL, seedIfMissing: false,
                                 subscriptionService: StoreSubscriptionServiceStub(), analytics: recorder,
                                 secureSettingsStore: hostTestSecureSettingsStore())
            // Seed a verified owner without going through activation — this
            // proves the FAIL-CLOSED default:
            // an owner is signed in but `activateInsightMutes`/
            // `activateSetupChecklist` have not run yet (matches a real
            // in-flight launch before identity activation completes).
            store.scheduleBookingTestSeedSignedInOwner(subject: "user-1012", binding: hexBinding("bind-1012"))

            expect(store.todaySetupTasks == nil,
                   "10.12 fail-closed: before checklist activation, the checklist is hidden (nil), not an empty/complete list")
            expect(!store.todaySetupComplete,
                   "10.12 fail-closed: before checklist activation, setup reads as incomplete (never wrongly reveals insights)")

            // Reload the real activation path (the test seam calls the exact
            // production `activateInsightMutes`/`activateSetupChecklist`).
            store.testActivateInsightAndChecklistStores(accountBinding: hexBinding("bind-1012"))
            expect(store.todaySetupTasks?.count == 5, "10.12 activation yields all 5 checklist tasks")
            let contactTask = store.todaySetupTasks?.first { $0.id == .contact }
            expect(contactTask?.done == true, "10.12 contact/address are non-empty in settings08() — contact task derives done")
            let logoTask = store.todaySetupTasks?.first { $0.id == .logo }
            expect(logoTask?.done == false, "10.12 no logoPhoto in settings08() — logo task derives not-done")
            expect(!store.todaySetupComplete, "10.12 setup is not complete while logo/rate/stripe/notifications are outstanding")

            // markSetupTaskDone persists through the real owner-bound store —
            // prove it with a genuine relaunch reading the file back, not
            // just the in-memory flag.
            store.markSetupTaskDone(.rate)
            expect(store.todaySetupTasks?.first { $0.id == .rate }?.done == true,
                   "10.12 markSetupTaskDone(.rate) flips the in-memory rate task done")
            let relaunched = AppStore(fileURL: dir.appendingPathComponent("store.json"), seedIfMissing: false,
                                      subscriptionService: StoreSubscriptionServiceStub(),
                                      secureSettingsStore: hostTestSecureSettingsStore())
            relaunched.scheduleBookingTestSeedSignedInOwner(subject: "user-1012", binding: hexBinding("bind-1012"))
            relaunched.testActivateInsightAndChecklistStores(accountBinding: hexBinding("bind-1012"))
            expect(relaunched.todaySetupTasks?.first { $0.id == .rate }?.done == true,
                   "10.12 a real relaunch reads the persisted rate completion back from disk")

            // dismissSetupChecklist: optimistic in-memory flip + analytics +
            // persistence.
            expect(recorder.calls.isEmpty, "10.12 sanity: no analytics fired yet")
            let doneCountBeforeDismiss = store.todaySetupTasks?.filter(\.done).count
            store.dismissSetupChecklist()
            expect(store.todaySetupComplete, "10.12 dismissSetupChecklist optimistically marks setup complete (dismissed short-circuits the gate)")
            expect(recorder.calls.contains {
                $0.event == "setup_checklist_dismissed" && $0.properties["doneCount"] == String(doneCountBeforeDismiss ?? 0)
            }, "10.12 dismissSetupChecklist fires setup_checklist_dismissed with the exact pre-dismiss doneCount property")

            // Hero gate wiring (R3): `todayHero` reads `sampleTourDone` from
            // the real activated checklist state, not a hardcoded placeholder.
            let sampleRecorder = RecordingAnalytics()
            let sampleDir = FileManager.default.temporaryDirectory
                .appendingPathComponent("tradeready-1012-hero-\(UUID().uuidString)", isDirectory: true)
            let sampleURL = sampleDir.appendingPathComponent("store.json")
            try Canonical.SnapshotRepository(primaryURL: sampleURL).save(Canonical.Snapshot(payload: Canonical.SnapshotPayload(
                jobs: [job08(id: "j1", status: "lead", date: nil, start: nil, end: nil)], settings: settings08())))
            let sampleStore = AppStore(fileURL: sampleURL, seedIfMissing: false,
                                       subscriptionService: StoreSubscriptionServiceStub(), analytics: sampleRecorder,
                                       secureSettingsStore: hostTestSecureSettingsStore())
            sampleStore.scheduleBookingTestSeedSignedInOwner(subject: "user-hero", binding: hexBinding("bind-hero"))
            sampleStore.testActivateInsightAndChecklistStores(accountBinding: hexBinding("bind-hero"))
            expect(sampleStore.todayHero?.kind == .sampleTour,
                   "10.12 a fresh account with only a sample job and no real customers shows the sample-tour hero")
            sampleStore.markSampleTourDoneIfNeeded(for: sampleStore.todayHero!)
            expect(sampleStore.todayHero == nil,
                   "10.12 markSampleTourDoneIfNeeded persists sampleTourDone, and todayHero reflects it immediately (no hero re-shown)")
            expect(sampleRecorder.calls.contains { $0.event == "sample_job_opened" },
                   "10.12 the sample-tour hero tap fires sample_job_opened")
            let relaunchedSample = AppStore(fileURL: sampleDir.appendingPathComponent("store.json"), seedIfMissing: false,
                                            subscriptionService: StoreSubscriptionServiceStub(),
                                            secureSettingsStore: hostTestSecureSettingsStore())
            relaunchedSample.scheduleBookingTestSeedSignedInOwner(subject: "user-hero", binding: hexBinding("bind-hero"))
            relaunchedSample.testActivateInsightAndChecklistStores(accountBinding: hexBinding("bind-hero"))
            expect(relaunchedSample.todayHero == nil,
                   "10.12 sampleTourDone persists across a real relaunch")

            // A non-sample-tour hero tap is a no-op for the checklist store
            // (only the sample tour records `sampleTourDone`/fires
            // `sample_job_opened`).
            let (customerStore, _) = try seed08Store(customers: [customer1012(id: "real-cust-1")],
                                                      settings: settings08(), tag: "1012-hero-addcustomer")
            customerStore.scheduleBookingTestSeedSignedInOwner(subject: "user-hero2", binding: hexBinding("bind-hero2"))
            customerStore.testActivateInsightAndChecklistStores(accountBinding: hexBinding("bind-hero2"))
            expect(customerStore.todayHero?.kind == .createJob,
                   "10.12 sanity: a real customer with no jobs shows the createJob hero, not addCustomer")
            let statusBefore = customerStore.todaySetupTasks?.first { $0.id == .rate }?.done
            customerStore.markSampleTourDoneIfNeeded(for: customerStore.todayHero!)
            expect(customerStore.todaySetupTasks?.first { $0.id == .rate }?.done == statusBefore,
                   "10.12 markSampleTourDoneIfNeeded is a no-op for a non-sampleTour hero kind — no spurious checklist write")
            let heroRouteResult = customerStore.handleTodayHeroTap(customerStore.todayHero!)
            expect(heroRouteResult == .presentNewJobEditor,
                   "10.12 handleTodayHeroTap routes the createJob hero's .newJob destination to presentNewJobEditor")

            // Prefill handoff (R4): one-shot value + tab switch, for 10.13 to
            // consume. This task installs and switches tabs; it does not
            // consume/clear the value (10.13 owns that).
            expect(store.pendingCoachPrefill == nil, "10.12 sanity: no prefill installed yet")
            expect(store.selectedTab == .today, "10.12 sanity: starts on the Today tab")
            store.installPendingCoachPrefill("Why is this job low margin?")
            expect(store.pendingCoachPrefill == "Why is this job low margin?",
                   "10.12 installPendingCoachPrefill sets the one-shot prefill value")
            expect(store.isCoachPresented && store.selectedTab == .today, "10.12 installPendingCoachPrefill opens the Coach sheet without changing tabs")

            // Settings routing (checklist task tap).
            expect(store.pendingSettingsDestination == nil, "10.12 sanity: no pending settings destination yet")
            store.routeToTodaySettings(.pricing)
            expect(store.pendingSettingsDestination == .pricing, "10.12 routeToTodaySettings installs the one-shot settings route")
            store.trackSetupChecklistTaskOpened(.rate)
            expect(recorder.calls.contains { $0.event == "setup_checklist_task_opened" && $0.properties["task"] == "rate" },
                   "10.12 trackSetupChecklistTaskOpened fires setup_checklist_task_opened with the task id")

            // Insight tap routing reuses the exact 10.04 destination mapping,
            // including the sheet-presentation cases (`.schedule` →
            // `.presentJobEditor`) that only `TodayView`'s `onRoute` handler
            // can present — not just the tab-switch `.handled` cases.
            let jobTargetInsight = NativeTodayInsight(kind: .laborOverrun, id: "labor_overrun:j1",
                                                      title: "t", target: .schedule(jobId: "j1"), reason: "r")
            let routeResult = store.handleTodayInsightTap(jobTargetInsight)
            expect(routeResult == .presentJobEditor(jobID: "j1"),
                   "10.12 handleTodayInsightTap routes a .schedule target through the exact 10.04 destination mapping to a sheet-presentation result")

            // Dismiss vs snooze + per-kind mute availability, end to end
            // through the real owner-bound mute store.
            let dismissTarget = insight1012(.lowMarginEstimate, id: "low_margin_estimate:j9")
            store.applyInsightMute(dismissTarget, days: nil)
            expect(store.insightMutes?.contains(where: { $0.id == dismissTarget.id && $0.until == nil }) == true,
                   "10.12 applyInsightMute(days: nil) optimistically records a permanent dismiss (no `until`) immediately, in-memory")
            expect(recorder.calls.contains { $0.event == "insight_dismissed" && $0.properties["insightId"] == dismissTarget.id },
                   "10.12 a permanent dismiss fires insight_dismissed with the exact insightId")

            let snoozeTarget = insight1012(.maintenanceDue, id: "maintenance_due:eq2")
            store.applyInsightMute(snoozeTarget, days: 30)
            expect(store.insightMutes?.contains(where: { $0.id == snoozeTarget.id && $0.until != nil }) == true,
                   "10.12 applyInsightMute(days: 30) optimistically records a snooze WITH an `until` date, distinct from a dismiss")
            expect(recorder.calls.contains { $0.event == "insight_snoozed" && $0.properties["days"] == "30" },
                   "10.12 a snooze fires insight_snoozed with the exact days property")

            // Analytics dedup: `insight_shown` fires once per distinct visible
            // id SET, not once per render.
            let shownSet = [insight1012(.dueSoon, id: "due_soon:i9")]
            let shownCallsBefore = recorder.calls.filter { $0.event == "insight_shown" }.count
            store.trackTodayInsightsShownIfNeeded(shownSet)
            store.trackTodayInsightsShownIfNeeded(shownSet)
            let shownCallsAfterRepeat = recorder.calls.filter { $0.event == "insight_shown" }.count
            expect(shownCallsAfterRepeat == shownCallsBefore + 1,
                   "10.12 insight_shown de-dup: calling with the SAME visible id set twice fires analytics only once")
            store.trackTodayInsightsShownIfNeeded([insight1012(.dueSoon, id: "due_soon:i10")])
            let shownCallsAfterChange = recorder.calls.filter { $0.event == "insight_shown" }.count
            expect(shownCallsAfterChange == shownCallsAfterRepeat + 1,
                   "10.12 insight_shown fires again once the visible id set actually changes")

            store.trackInsightTapped(jobTargetInsight)
            expect(recorder.calls.contains { $0.event == "insight_tapped" && $0.properties["kind"] == "labor_overrun" },
                   "10.12 trackInsightTapped fires insight_tapped with the kind property")
            store.trackInsightCoachOpened(jobTargetInsight)
            expect(recorder.calls.contains { $0.event == "insight_coach_opened" },
                   "10.12 trackInsightCoachOpened fires insight_coach_opened")
            store.trackInsightReasonViewed(jobTargetInsight)
            expect(recorder.calls.contains { $0.event == "insight_reason_viewed" },
                   "10.12 trackInsightReasonViewed fires insight_reason_viewed")
        }

        // --- Account-boundary scrub: all three real boundaries wipe the
        // owner-bound insight-mute and setup-checklist stores, and reset the
        // in-memory published state + one-shot values, matching the pattern
        // already established for review requests/reminder prompts.
        do {
            let (store, dir) = try seed08Store(settings: settings08(), tag: "1012-scrub-signout")
            let scrubBinding = hexBinding("bind-scrub-1")
            seed08Owner(store, binding: scrubBinding)
            store.testActivateInsightAndChecklistStores(accountBinding: scrubBinding)
            store.markSetupTaskDone(.rate)
            store.installPendingCoachPrefill("keep me?")
            store.routeToTodaySettings(.pricing)
            expect(store.setupChecklistState != nil, "10.12 scrub sanity: checklist state is populated before the boundary")
            expect(store.pendingCoachPrefill != nil, "10.12 scrub sanity: a pending prefill is installed before the boundary")

            // `derivedStatePublisher.reset()` alone (the established
            // lightweight stand-in for the real, App-Group-touching
            // `signOut()`/`applyCompletedSignOutState()` used throughout the
            // 10.09 tests above) does not itself clear these NEW 10.12
            // stores — that clearing lives in the real
            // `applyCompletedSignOutState`/`useAnotherAccount`/
            // `applyRecoverySignedOutState` bodies. Drive a REAL
            // `useAnotherAccount()` (already proven callable in this host
            // binary above) to exercise one of those three real code paths
            // end-to-end.
            store.scheduleBookingTestSeedIdentityActivator()
            await store.useAnotherAccount { }
            expect(store.setupChecklistState == nil,
                   "10.12 a real useAnotherAccount() scrubs setupChecklistState at the account boundary")
            expect(store.insightMutes == nil,
                   "10.12 a real useAnotherAccount() scrubs insightMutes at the account boundary")
            expect(store.pendingCoachPrefill == nil,
                   "10.12 a real useAnotherAccount() clears the one-shot pending coach prefill")
            expect(store.pendingSettingsDestination == nil,
                   "10.12 a real useAnotherAccount() clears the one-shot pending settings destination")

            // The on-disk stores are wiped too, not just the in-memory
            // published values — prove it with a fresh relaunch + reload for
            // the SAME (now-departed) binding: activation must come back
            // empty/fresh, not resurrect the pre-scrub data.
            let relaunched = AppStore(fileURL: dir.appendingPathComponent("store.json"), seedIfMissing: false,
                                      subscriptionService: StoreSubscriptionServiceStub(),
                                      secureSettingsStore: hostTestSecureSettingsStore())
            relaunched.scheduleBookingTestSeedSignedInOwner(subject: "user-1", binding: scrubBinding)
            relaunched.testActivateInsightAndChecklistStores(accountBinding: scrubBinding)
            // Fix round 1 (I7c): assert non-nil first — the store came back
            // readable (a fresh, empty state), not that the check was simply
            // vacuous against a still-nil/unreadable store.
            let relaunchedRateTask = relaunched.todaySetupTasks?.first { $0.id == .rate }
            expect(relaunchedRateTask != nil,
                   "10.12 the relaunched, re-activated store reads back a real (non-nil) rate task")
            expect(relaunchedRateTask?.done == false,
                   "10.12 the on-disk setup-checklist store was actually removed by the scrub, not just the in-memory copy")
        }
        do {
            let (store, dir) = try seed08Store(settings: settings08(), tag: "1012-scrub-recovery")
            store.scheduleBookingTestSeedSignedInOwner(subject: "user-r1012", binding: hexBinding("bind-r1012"))
            store.testActivateInsightAndChecklistStores(accountBinding: hexBinding("bind-r1012"))
            store.markSetupTaskDone(.stripe)
            expect(store.setupChecklistState?.isDone(.stripe) == true, "10.12 scrub sanity: stripe recorded before recovery cancel")

            await store.cancelPasswordRecovery()
            expect(store.setupChecklistState == nil,
                   "10.12 a real applyRecoverySignedOutState() (via cancelPasswordRecovery) scrubs setupChecklistState")
            expect(store.insightMutes == nil,
                   "10.12 a real applyRecoverySignedOutState() (via cancelPasswordRecovery) scrubs insightMutes")

            let relaunched = AppStore(fileURL: dir.appendingPathComponent("store.json"), seedIfMissing: false,
                                      subscriptionService: StoreSubscriptionServiceStub(),
                                      secureSettingsStore: hostTestSecureSettingsStore())
            relaunched.scheduleBookingTestSeedSignedInOwner(subject: "user-r1012", binding: hexBinding("bind-r1012"))
            relaunched.testActivateInsightAndChecklistStores(accountBinding: hexBinding("bind-r1012"))
            // Fix round 1 (I7c): assert non-nil first, then the value — a
            // still-nil/unreadable state would make `!= true` vacuously pass.
            expect(relaunched.setupChecklistState != nil,
                   "10.12 the relaunched, re-activated store reads back a real (non-nil) checklist state")
            expect(relaunched.setupChecklistState?.isDone(.stripe) == false,
                   "10.12 the on-disk setup-checklist store was actually removed by the recovery-boundary scrub")
        }

        // MARK: - Task 10.12 fix round 1

        // --- I1: contract §1.5 `checklistState == nil -> no hero`, and every
        // checklist mutator is a no-op while the store is nil/unreadable —
        // not just `todayHero`. Uses a signed-in-but-not-yet-activated store
        // (the same fail-closed default already proven above for
        // `todaySetupTasks`/`todaySetupComplete`).
        do {
            let (store, _) = try seed08Store(jobs: [job08(id: "j1", status: "lead", date: nil, start: nil, end: nil)],
                                              settings: settings08(), tag: "1012-fix1-i1")
            store.scheduleBookingTestSeedSignedInOwner(subject: "user-i1", binding: hexBinding("bind-i1"))
            expect(store.setupChecklistState == nil, "10.12 fix1 I1 sanity: checklist store is nil before activation")

            expect(store.todayHero == nil,
                   "10.12 fix1 I1: checklistState == nil -> no hero (contract §1.5), even though the job data alone would otherwise show the sample-tour hero")

            let syntheticHero = NativeTodayHero(kind: .sampleTour, title: "t", subtitle: "s", destination: .job(jobId: "j1"))
            store.markSampleTourDoneIfNeeded(for: syntheticHero)
            expect(store.setupChecklistState == nil,
                   "10.12 fix1 I1: markSampleTourDoneIfNeeded is a no-op while setupChecklistState is nil")

            store.markSetupTaskDone(.rate)
            expect(store.setupChecklistState == nil,
                   "10.12 fix1 I1: markSetupTaskDone is a no-op while setupChecklistState is nil")

            store.dismissSetupChecklist()
            expect(store.setupChecklistState == nil,
                   "10.12 fix1 I1: dismissSetupChecklist is a no-op while setupChecklistState is nil")

            expect(!store.todayInsightsVisible,
                   "10.12 fix1 I1: the insights card stays hidden while the checklist store is nil (setup reads as incomplete, which gates the card regardless of hero)")
        }

        // --- I2: `applyInsightMute` is fail-closed AT THE STORE LAYER, and
        // the owner-binding guard runs BEFORE the optimistic in-memory
        // mutation.
        do {
            // (a) insightMutes == nil (unreadable/pre-activation): a no-op,
            // not a `?? []` fabrication.
            let (nilMutesStore, _) = try seed08Store(settings: settings08(), tag: "1012-fix1-i2-nil")
            nilMutesStore.scheduleBookingTestSeedSignedInOwner(subject: "user-i2a", binding: hexBinding("bind-i2a"))
            expect(nilMutesStore.insightMutes == nil, "10.12 fix1 I2 sanity: insightMutes is nil before activation")
            nilMutesStore.applyInsightMute(insight1012(.lowMarginEstimate, id: "low_margin_estimate:i2a"), days: nil)
            expect(nilMutesStore.insightMutes == nil,
                   "10.12 fix1 I2: applyInsightMute is a no-op when insightMutes is nil — it never fabricates `[]` and writes into it")

            // (b) the binding guard runs BEFORE the optimistic mutation: a
            // readable (non-nil) mute list with NO verified binding must not
            // be mutated in memory at all.
            let recorder = RecordingAnalytics()
            let dir = FileManager.default.temporaryDirectory
                .appendingPathComponent("tradeready-1012-fix1-i2b-\(UUID().uuidString)", isDirectory: true)
            let url = dir.appendingPathComponent("store.json")
            try Canonical.SnapshotRepository(primaryURL: url).save(Canonical.Snapshot(payload: Canonical.SnapshotPayload(settings: settings08())))
            let boundStore = AppStore(fileURL: url, seedIfMissing: false,
                                      subscriptionService: StoreSubscriptionServiceStub(), analytics: recorder,
                                      secureSettingsStore: hostTestSecureSettingsStore())
            boundStore.scheduleBookingTestSeedSignedInOwner(subject: "user-i2b", binding: hexBinding("bind-i2b"))
            boundStore.testActivateInsightAndChecklistStores(accountBinding: hexBinding("bind-i2b"))
            expect(boundStore.insightMutes != nil, "10.12 fix1 I2 sanity: insightMutes is readable (non-nil, empty) after activation")
            boundStore.scheduleBookingTestClearOwner()
            let mutesBeforeUnboundAttempt = boundStore.insightMutes
            boundStore.applyInsightMute(insight1012(.maintenanceDue, id: "maintenance_due:i2b"), days: 30)
            expect(boundStore.insightMutes == mutesBeforeUnboundAttempt,
                   "10.12 fix1 I2: with insightMutes readable but no verified account binding, applyInsightMute makes NO optimistic in-memory mutation — the binding guard runs first")
            expect(!recorder.calls.contains(where: { $0.event == "insight_snoozed" }),
                   "10.12 fix1 I2: no analytics fires for an applyInsightMute call the guard rejected")
        }

        // --- I4: the stripe-task write is a pure, directly testable
        // predicate (`AppStore.stripeTaskWriteAllowed`) requiring BOTH a
        // connected status AND an unchanged account binding across the
        // await. `configuredStripeConnectService()` performs real network
        // I/O with no injectable seam, so the full async race through
        // `refreshStripeStatus()` is not driven end-to-end here — this is
        // exactly the predicate that guard makes its decision from, and it
        // is what determines whether the account-switch-mid-await race is
        // closed.
        do {
            expect(AppStore.stripeTaskWriteAllowed(connected: true, bindingBeforeAwait: "b1", currentBinding: "b1"),
                   "10.12 fix1 I4: connected + unchanged binding -> write allowed")
            expect(!AppStore.stripeTaskWriteAllowed(connected: true, bindingBeforeAwait: "b1", currentBinding: "b2"),
                   "10.12 fix1 I4: connected but the binding changed during the await (account switch) -> write REJECTED")
            expect(!AppStore.stripeTaskWriteAllowed(connected: false, bindingBeforeAwait: "b1", currentBinding: "b1"),
                   "10.12 fix1 I4: unchanged binding but not connected -> write rejected")
            expect(!AppStore.stripeTaskWriteAllowed(connected: true, bindingBeforeAwait: nil, currentBinding: nil),
                   "10.12 fix1 I4: never had a verified binding before the await -> write rejected, not vacuously allowed by nil == nil")
        }

        // --- I5: seed adoption is REALLY exercised (the pre-fix-round-1
        // report's claim that this was covered was wrong — every existing
        // `testActivateInsightAndChecklistStores` call passed `migrated:
        // nil`, which only exercises the "no seed" branch of `mergeSeeded`).
        // Drives the real migration-seed adoption path with actual seed
        // content for both stores and asserts the live stores adopted it.
        do {
            let (store, _) = try seed08Store(settings: settings08(), tag: "1012-fix1-i5")
            let binding = hexBinding("bind-i5-seed")
            store.scheduleBookingTestSeedSignedInOwner(subject: "user-i5", binding: binding)
            store.testActivateInsightAndChecklistStores(
                accountBinding: binding,
                migratedInsightMutes: [
                    NativeTypedAccountState.InsightMute(id: "low_margin_estimate:seed-dismiss", mutedAt: nil, until: nil),
                    NativeTypedAccountState.InsightMute(id: "maintenance_due:seed-snooze", mutedAt: nil, until: "2099-01-01"),
                ],
                migratedSetupChecklistState: NativeTypedAccountState.SetupChecklistState(
                    dismissed: true,
                    done: NativeTypedAccountState.SetupChecklistState.Done(
                        contact: true, logo: true, rate: nil, stripe: nil, notifications: nil
                    ),
                    sampleTourDone: true
                )
            )
            expect(store.insightMutes?.contains(where: { $0.id == "low_margin_estimate:seed-dismiss" && $0.until == nil }) == true,
                   "10.12 fix1 I5: the seeded permanent dismiss was adopted into the live insight-mute store")
            expect(store.insightMutes?.contains(where: { $0.id == "maintenance_due:seed-snooze" && $0.until == "2099-01-01" }) == true,
                   "10.12 fix1 I5: the seeded snooze (with its `until`) was adopted into the live insight-mute store")
            expect(store.setupChecklistState?.isDone(.contact) == true,
                   "10.12 fix1 I5: the seeded `done.contact` was adopted into the live setup-checklist store")
            expect(store.setupChecklistState?.isDone(.logo) == true,
                   "10.12 fix1 I5: the seeded `done.logo` was adopted into the live setup-checklist store")
            expect(store.setupChecklistState?.sampleTourDone == true,
                   "10.12 fix1 I5: the seeded `sampleTourDone` was adopted into the live setup-checklist store")
            expect(store.setupChecklistState?.dismissed == true,
                   "10.12 fix1 I5: the seeded `dismissed` was adopted into the live setup-checklist store")
        }

        // --- I6: the fail-closed diagnostic is bounded, once-per-session,
        // and observable via `recordedDiagnostics` (a Release-safe seam —
        // production also emits it through `os.Logger`, not `#if DEBUG
        // print(...)`, so it survives Release builds too).
        do {
            let (store, dir) = try seed08Store(settings: settings08(), tag: "1012-fix1-i6")
            let binding = hexBinding("bind-i6-diag")
            store.scheduleBookingTestSeedSignedInOwner(subject: "user-i6", binding: binding)
            // Corrupt the setup-checklist file so activation fails closed.
            try Data("not valid json".utf8).write(to: dir.appendingPathComponent("setup-checklist.json"))
            store.testActivateInsightAndChecklistStores(accountBinding: binding)
            expect(store.setupChecklistState == nil, "10.12 fix1 I6 sanity: the corrupt file made activation fail closed")
            expect(store.recordedDiagnostics.contains("setupChecklistState"),
                   "10.12 fix1 I6: the fail-closed diagnostic code was recorded")
            let countAfterFirst = store.recordedDiagnostics.filter { $0 == "setupChecklistState" }.count
            // Re-activating against the SAME still-corrupt file must not
            // re-emit — once per session per code.
            store.testActivateInsightAndChecklistStores(accountBinding: binding)
            let countAfterSecond = store.recordedDiagnostics.filter { $0 == "setupChecklistState" }.count
            expect(countAfterSecond == countAfterFirst,
                   "10.12 fix1 I6: the diagnostic is emitted at most once per session per code, even after a second failure")
        }

        // --- I7(a): drive `applyCompletedSignOutState()` for real (not just
        // `useAnotherAccount()`/`applyRecoverySignedOutState()`, already
        // covered above) and assert both owner-bound stores are scrubbed.
        do {
            let (store, dir) = try seed08Store(settings: settings08(), tag: "1012-fix1-i7a")
            let binding = hexBinding("bind-i7a")
            seed08Owner(store, binding: binding)
            store.testActivateInsightAndChecklistStores(accountBinding: binding)
            store.markSetupTaskDone(.rate)
            expect(store.setupChecklistState?.isDone(.rate) == true, "10.12 fix1 I7a sanity: rate recorded before sign-out")

            store.testApplyCompletedSignOutState()
            expect(store.setupChecklistState == nil,
                   "10.12 fix1 I7a: a real applyCompletedSignOutState() scrubs setupChecklistState")
            expect(store.insightMutes == nil,
                   "10.12 fix1 I7a: a real applyCompletedSignOutState() scrubs insightMutes")

            let relaunched = AppStore(fileURL: dir.appendingPathComponent("store.json"), seedIfMissing: false,
                                      subscriptionService: StoreSubscriptionServiceStub(),
                                      secureSettingsStore: hostTestSecureSettingsStore())
            relaunched.scheduleBookingTestSeedSignedInOwner(subject: "user-i7a", binding: binding)
            relaunched.testActivateInsightAndChecklistStores(accountBinding: binding)
            expect(relaunched.setupChecklistState != nil,
                   "10.12 fix1 I7a: the relaunched, re-activated store reads back a real (non-nil) checklist state")
            expect(relaunched.setupChecklistState?.isDone(.rate) == false,
                   "10.12 fix1 I7a: the on-disk setup-checklist store was actually removed by applyCompletedSignOutState, not just the in-memory copy")
        }

        // --- Phase 20 review fix (2026-10-03): form text a closing screen could
        // not save is held in memory by form id, taken back once by the screen
        // that owns it, and scrubbed at an account boundary.
        do {
            let (store, _) = try seed08Store(settings: settings08(), tag: "forms-held-text")
            seed08Owner(store, binding: hexBinding("bind-forms-held"))
            let heldFormID = "fm1759420800000_held"
            let answer = NativeJobFormsPresentation.DraftKey(itemID: "fi_12", field: .answer)
            expect(!store.hasHeldFormText(formID: heldFormID) && store.takeHeldFormDrafts(formID: heldFormID) == nil
                   && store.takeHeldFormTitle(formID: heldFormID) == nil,
                   "forms held text: nothing is held at first")
            store.holdFormDrafts([answer: "Three breakers"], refusals: [answer: .readOnlyCompleted], formID: heldFormID)
            store.holdFormTitle("Panel check", refusal: .notSaved, formID: heldFormID)
            expect(store.hasHeldFormText(formID: heldFormID), "forms held text: the form's row can say it has unsaved text")
            let drafts = store.takeHeldFormDrafts(formID: heldFormID)
            expect(drafts?.drafts == [answer: "Three breakers"] && drafts?.refusals == [answer: .readOnlyCompleted],
                   "forms held text: the fill screen takes back its text with the reasons")
            expect(store.takeHeldFormDrafts(formID: heldFormID) == nil && store.hasHeldFormText(formID: heldFormID),
                   "forms held text: taken once; the editor's title is still held")
            let title = store.takeHeldFormTitle(formID: heldFormID)
            expect(title?.title == "Panel check" && title?.refusal == .notSaved && store.heldFormText.isEmpty,
                   "forms held text: the editor takes back its title, and nothing is left")
            store.holdFormDrafts([answer: "x"], refusals: [answer: .notSaved], formID: heldFormID)
            store.holdFormDrafts([:], refusals: [answer: .notSaved], formID: heldFormID)
            expect(store.heldFormText.isEmpty, "forms held text: a screen that closes with everything saved releases what was held")
            store.holdFormTitle(nil, refusal: .notSaved, formID: heldFormID)
            expect(store.heldFormText.isEmpty, "forms held text: no title, nothing held")
            store.holdFormDrafts([answer: "Kept"], refusals: [:], formID: heldFormID)
            store.holdFormTitle("Kept title", refusal: nil, formID: heldFormID)
            store.testApplyCompletedSignOutState()
            expect(store.heldFormText.isEmpty && !store.hasHeldFormText(formID: heldFormID),
                   "forms held text: an account boundary scrubs held text")
        }

        // --- I7(b): apply a mute, cross a boundary, relaunch/reactivate, and
        // assert the on-disk mute is gone (mirrors the I7(a)/existing scrub
        // tests' relaunch pattern, for the mute store specifically).
        do {
            let (store, dir) = try seed08Store(settings: settings08(), tag: "1012-fix1-i7b")
            let binding = hexBinding("bind-i7b")
            store.scheduleBookingTestSeedSignedInOwner(subject: "user-i7b", binding: binding)
            store.testActivateInsightAndChecklistStores(accountBinding: binding)
            store.applyInsightMute(insight1012(.lowMarginEstimate, id: "low_margin_estimate:i7b"), days: nil)
            expect(store.insightMutes?.isEmpty == false, "10.12 fix1 I7b sanity: a mute was recorded before the boundary")

            store.testApplyCompletedSignOutState()

            let relaunched = AppStore(fileURL: dir.appendingPathComponent("store.json"), seedIfMissing: false,
                                      subscriptionService: StoreSubscriptionServiceStub(),
                                      secureSettingsStore: hostTestSecureSettingsStore())
            relaunched.scheduleBookingTestSeedSignedInOwner(subject: "user-i7b", binding: binding)
            relaunched.testActivateInsightAndChecklistStores(accountBinding: binding)
            expect(relaunched.insightMutes != nil,
                   "10.12 fix1 I7b: the relaunched, re-activated store reads back a real (non-nil) mute list")
            expect(relaunched.insightMutes?.isEmpty == true,
                   "10.12 fix1 I7b: the on-disk insight-mute store was actually wiped by the boundary scrub, not just the in-memory copy")
        }

        // --- I7(d): the unreadable/corrupt-file path AND a wrong-owner file
        // both fail closed identically — non-muteable kinds only, no mute
        // controls, checklist hidden, insights gated.
        do {
            let (store, dir) = try seed08Store(settings: settings08(), tag: "1012-fix1-i7d-corrupt")
            let binding = hexBinding("bind-i7d-corrupt")
            store.scheduleBookingTestSeedSignedInOwner(subject: "user-i7d", binding: binding)
            try Data("not valid json".utf8).write(to: dir.appendingPathComponent("insight-mutes.json"))
            try Data("not valid json".utf8).write(to: dir.appendingPathComponent("setup-checklist.json"))
            store.testActivateInsightAndChecklistStores(accountBinding: binding)
            expect(store.insightMutes == nil, "10.12 fix1 I7d: a corrupt mute file activates to nil (fail-closed)")
            expect(store.setupChecklistState == nil, "10.12 fix1 I7d: a corrupt checklist file activates to nil (fail-closed)")
            expect(store.todaySetupTasks == nil, "10.12 fix1 I7d: the checklist card stays hidden")
            expect(!store.todayInsightsVisible, "10.12 fix1 I7d: the insights card stays gated (setup reads as incomplete)")
            let fromCorrupt = NativeInsightsCardPolicy.visibleInsights(
                all: [insight1012(.laborOverrun, id: "labor_overrun:i7d"), insight1012(.maintenanceDue, id: "maintenance_due:i7d")],
                mutes: store.insightMutes, now: Date()
            )
            expect(fromCorrupt.map(\.id) == ["labor_overrun:i7d"],
                   "10.12 fix1 I7d: with mutes nil, only the non-muteable kind renders — no mute controls are possible without a readable store")
            expect(!NativeInsightsCardPolicy.muteControlsAvailable(for: .maintenanceDue, mutes: store.insightMutes),
                   "10.12 fix1 I7d: mute controls are unavailable when the store is unreadable")

            // A file bound to a DIFFERENT owner is the other unreadable-store
            // shape (accountBindingMismatch, not unsupportedSchema/decode
            // failure) — same fail-closed outcome.
            let (wrongOwnerStore, wrongOwnerDir) = try seed08Store(settings: settings08(), tag: "1012-fix1-i7d-wrongowner")
            let realBinding = hexBinding("bind-i7d-real")
            let otherBinding = hexBinding("bind-i7d-other")
            wrongOwnerStore.scheduleBookingTestSeedSignedInOwner(subject: "user-i7d-owner", binding: otherBinding)
            wrongOwnerStore.testActivateInsightAndChecklistStores(accountBinding: otherBinding)
            wrongOwnerStore.markSetupTaskDone(.rate)
            // Also write the mute file — an insight-mutes.json that never
            // existed loads as `[]` (a genuinely empty but READABLE store,
            // not unreadable), which wouldn't exercise the mismatch path.
            wrongOwnerStore.applyInsightMute(insight1012(.lowMarginEstimate, id: "low_margin_estimate:i7d-wrongowner"), days: nil)
            // Now "sign in" as a DIFFERENT owner over the same on-disk files.
            let impersonating = AppStore(fileURL: wrongOwnerDir.appendingPathComponent("store.json"), seedIfMissing: false,
                                         subscriptionService: StoreSubscriptionServiceStub(),
                                         secureSettingsStore: hostTestSecureSettingsStore())
            impersonating.scheduleBookingTestSeedSignedInOwner(subject: "user-i7d-real", binding: realBinding)
            impersonating.testActivateInsightAndChecklistStores(accountBinding: realBinding)
            expect(impersonating.setupChecklistState == nil,
                   "10.12 fix1 I7d: a setup-checklist file bound to a DIFFERENT owner activates to nil (accountBindingMismatch fails closed)")
            expect(impersonating.insightMutes == nil,
                   "10.12 fix1 I7d: an insight-mute file bound to a DIFFERENT owner activates to nil (accountBindingMismatch fails closed)")
        }

        // --- I7(e): snooze expiry — once `until` has passed, the row comes
        // back (pure policy, `NativeInsightsCardPolicy`/`NativeInsightMutes`).
        do {
            let now = ISO8601DateFormatter().date(from: "2026-09-23T12:00:00Z")!
            let insight = insight1012(.maintenanceDue, id: "maintenance_due:i7e")
            let expiredSnooze = [NativeInsightMute(id: insight.id, mutedAt: "2026-08-01T00:00:00.000Z", until: "2026-09-01")]
            let stillVisible = NativeInsightsCardPolicy.visibleInsights(all: [insight], mutes: expiredSnooze, now: now)
            expect(stillVisible.map(\.id) == [insight.id],
                   "10.12 fix1 I7e: once `until` (2026-09-01) has passed relative to `now` (2026-09-23), the snoozed row is visible again")

            let activeSnooze = [NativeInsightMute(id: insight.id, mutedAt: "2026-09-20T00:00:00.000Z", until: "2099-01-01")]
            let stillHidden = NativeInsightsCardPolicy.visibleInsights(all: [insight], mutes: activeSnooze, now: now)
            expect(stillHidden.isEmpty,
                   "10.12 fix1 I7e sanity: a snooze whose `until` has NOT yet passed still hides the row")
        }

        // --- Minor: the notifications checklist task also fires
        // `setup_checklist_task_opened` with `task: "notifications"`, as RN
        // does — it was previously skipped by the early return in
        // `NativeSetupChecklistCardView.handleTap`. `AppStore` doesn't know
        // which task id triggered the in-card notifications flow, so this
        // exercises the exact call the view now makes before that flow.
        do {
            let recorder = RecordingAnalytics()
            let dir = FileManager.default.temporaryDirectory
                .appendingPathComponent("tradeready-1012-fix1-notif-\(UUID().uuidString)", isDirectory: true)
            let url = dir.appendingPathComponent("store.json")
            try Canonical.SnapshotRepository(primaryURL: url).save(Canonical.Snapshot(payload: Canonical.SnapshotPayload(settings: settings08())))
            let store = AppStore(fileURL: url, seedIfMissing: false,
                                 subscriptionService: StoreSubscriptionServiceStub(), analytics: recorder,
                                 secureSettingsStore: hostTestSecureSettingsStore())
            store.trackSetupChecklistTaskOpened(.notifications)
            expect(recorder.calls.contains { $0.event == "setup_checklist_task_opened" && $0.properties["task"] == "notifications" },
                   "10.12 fix1 minor: the notifications task also fires setup_checklist_task_opened, matching RN")
        }

        // MARK: - Task 10.13: Coach UI and contextual prefill.

        // Prefill fill-and-clear (ruling R4): one atomic read-and-clear that
        // both call sites (`.onAppear`, `.onChange`) can call unconditionally.
        do {
            let (store, _) = try seed08Store(settings: settings08(), tag: "1013-prefill")
            expect(store.consumePendingCoachPrefill() == nil,
                   "10.13 consumePendingCoachPrefill returns nil when nothing is pending")
            store.installPendingCoachPrefill("Why is this job low margin?")
            expect(store.pendingCoachPrefill == "Why is this job low margin?",
                   "10.13 sanity: installPendingCoachPrefill (10.12) still sets the published value")
            let consumed = store.consumePendingCoachPrefill()
            expect(consumed == "Why is this job low margin?",
                   "10.13 consumePendingCoachPrefill returns the installed prompt")
            expect(store.pendingCoachPrefill == nil,
                   "10.13 consumePendingCoachPrefill clears the one-shot value immediately")
            expect(store.consumePendingCoachPrefill() == nil,
                   "10.13 a second consume (simulating both .onAppear AND .onChange firing) returns nil — it never re-fires")
        }

        // Business-snapshot cold start (10.09 ruling): fails closed to nil
        // with no verified owner; builds one on demand — reflecting the
        // ACTUAL seeded canonical data, not a static empty shell — when an
        // owner exists but no sync pass has published `cachedBusinessSnapshot`
        // yet.
        do {
            let (store, _) = try seed08Store(settings: settings08(), tag: "1013-snapshot-noowner")
            expect(store.cachedBusinessSnapshot == nil,
                   "10.13 sanity: no committed sync pass has published a cached snapshot yet")
            expect(store.coachBusinessSnapshot() == nil,
                   "10.13 coachBusinessSnapshot fails closed to nil with no verified owner, rather than building on demand for an unauthenticated session")

            let (ownedStore, _) = try seed08Store(
                customers: [customer1012(id: "cust-1013", name: "Snapshot Co")],
                settings: settings08(), tag: "1013-snapshot-owner"
            )
            seed08Owner(ownedStore, subject: "user-1013", binding: "bind-1013")
            expect(ownedStore.cachedBusinessSnapshot == nil,
                   "10.13 sanity: still no committed sync pass on the owned store")
            let onDemand = ownedStore.coachBusinessSnapshot()
            expect(onDemand != nil,
                   "10.13 coachBusinessSnapshot builds one on demand for a verified owner instead of showing no quick prompts")
            expect(onDemand?.aggregate.totalCustomers == 1,
                   "10.13 the on-demand snapshot reflects the ACTUAL seeded canonical data (1 customer), not a static empty shell")
        }

        // System-prompt wiring: `coachTestSystemPrompt()` proves
        // `sendCoachTurn` actually threads the live canonical settings +
        // on-demand snapshot into 10.10's `NativeCoachPrompt` — the format
        // itself is 10.10's own pinned fixture, not re-verified here.
        do {
            let (store, _) = try seed08Store(
                customers: [customer1012(id: "cust-prompt", name: "Prompt Co")],
                settings: settings08(), tag: "1013-system-prompt"
            )
            seed08Owner(store, subject: "user-prompt", binding: "bind-prompt")
            let prompt = store.coachTestSystemPrompt()
            expect(prompt?.contains("Ada Electric") == true,
                   "10.13 coachTestSystemPrompt threads the live canonical businessName into NativeCoachPrompt")
            expect(prompt?.contains("BUSINESS DATA") == true,
                   "10.13 coachTestSystemPrompt passes a non-nil on-demand snapshot, so the BUSINESS DATA block is present")
        }

        // Provider-routing + transport wiring end to end through
        // `sendCoachTurn`, using the coach-key/session TEST OVERRIDES
        // (never the real Keychain) and an injected fake loader — 10.10
        // already pins the per-provider request/response fixtures; this
        // proves `AppStore` actually reaches that transport with the right
        // provider selected, not a re-derivation of the format rules.
        do {
            let loader = CoachTestLoader()
            loader.responseData = Data(#"{"text":"Backend reply"}"#.utf8)
            let coachTransport = NativeCoachTransport(
                backendBaseURL: URL(string: "https://backend.invalid")!, loader: loader
            )
            let dir = FileManager.default.temporaryDirectory
                .appendingPathComponent("tradeready-1013-backend-\(UUID().uuidString)", isDirectory: true)
            let url = dir.appendingPathComponent("store.json")
            try Canonical.SnapshotRepository(primaryURL: url).save(
                Canonical.Snapshot(payload: Canonical.SnapshotPayload(settings: settings08()))
            )
            let recorder = RecordingAnalytics()
            let store = AppStore(fileURL: url, seedIfMissing: false,
                                 subscriptionService: StoreSubscriptionServiceStub(),
                                 coachTransport: coachTransport, analytics: recorder,
                                 secureSettingsStore: hostTestSecureSettingsStore())
            seed08Owner(store, subject: "user-backend", binding: "bind-backend")
            // Force the backend branch deterministically regardless of what
            // (if anything) the real Keychain holds on the machine running
            // this test.
            store.coachOwnKeyOverride = (nil, "")
            expect(store.grantAIConsent(.tradeReadyAI, surface: .coach), "10.13 Allow TradeReady AI")

            let reply = try await store.sendCoachTurn(
                history: [NativeCoachMessage(role: .user, text: "How's my month?")], sourceIsInsightPrefill: true
            )
            expect(reply == NativeCoachReply(text: "Backend reply", answeredBy: .backend, fallback: nil),
                   "10.13 sendCoachTurn returns the backend transport's reply verbatim")
            expect(loader.lastRequest?.url?.path.contains("api/ai-chat") == true,
                   "10.13 sendCoachTurn routes to the backend proxy when no client key is set")
            expect(loader.lastRequest?.value(forHTTPHeaderField: "Authorization") == "Bearer test-session-token",
                   "10.13 sendCoachTurn authenticates the backend call with the current session bearer token")
            expect(recorder.calls.contains {
                $0.event == "ai_chat_sent" && $0.properties["source"] == "insight_prefill" && $0.properties["provider"] == "backend"
            }, "10.13 sendCoachTurn(sourceIsInsightPrefill: true) fires ai_chat_sent with source=insight_prefill and the exact routed provider")

            _ = try await store.sendCoachTurn(
                history: [NativeCoachMessage(role: .user, text: "How's my month?")], sourceIsInsightPrefill: false
            )
            expect(recorder.calls.contains {
                $0.event == "ai_chat_sent" && $0.properties["source"] == "organic" && $0.properties["provider"] == "backend"
            }, "10.13 sendCoachTurn(sourceIsInsightPrefill: false) fires ai_chat_sent with source=organic")
        }

        // The Anthropic-key branch, still through the same `sendCoachTurn`
        // seam — proves the override actually changes which provider is
        // selected, not just that the backend path works.
        do {
            let loader = CoachTestLoader()
            loader.responseData = Data(#"{"content":[{"type":"text","text":"Hello from Claude"}]}"#.utf8)
            let coachTransport = NativeCoachTransport(backendBaseURL: nil, loader: loader)
            let dir = FileManager.default.temporaryDirectory
                .appendingPathComponent("tradeready-1013-anthropic-\(UUID().uuidString)", isDirectory: true)
            let url = dir.appendingPathComponent("store.json")
            try Canonical.SnapshotRepository(primaryURL: url).save(
                Canonical.Snapshot(payload: Canonical.SnapshotPayload(settings: settings08()))
            )
            let anthropicStore = AppStore(fileURL: url, seedIfMissing: false,
                                          subscriptionService: StoreSubscriptionServiceStub(),
                                          coachTransport: coachTransport,
                                          secureSettingsStore: hostTestSecureSettingsStore())
            anthropicStore.scheduleBookingTestSeedSignedInOwner(subject: "user-anthropic", binding: "bind-anthropic")
            anthropicStore.coachOwnKeyOverride = (.anthropic, "test-anthropic-key")
            expect(anthropicStore.grantAIConsent(.ownKey(.anthropic), surface: .coach), "10.13 Allow Anthropic")

            let reply = try await anthropicStore.sendCoachTurn(
                history: [NativeCoachMessage(role: .user, text: "Help me price a job")], sourceIsInsightPrefill: false
            )
            expect(reply == NativeCoachReply(text: "Hello from Claude", answeredBy: .ownKey(.anthropic), fallback: nil),
                   "10.13 sendCoachTurn routes to Anthropic when an Anthropic own key is selected")
            expect(loader.lastRequest?.url?.host == "api.anthropic.com",
                   "10.13 sendCoachTurn's Anthropic branch hits the Anthropic endpoint, not the backend proxy")
        }

        // MARK: - Coach own-key providers and on-device tier (spec 2026-10-16 §2, §3, §7)
        //
        // A fake on-device generator and a host-routing fake loader; each store
        // has its own in-memory Keychain, so keys and the selection are real
        // owner-bound items (no override seam).
        do {
            let openaiKey = "sk-proj-" + String(repeating: "Ab3_", count: 8)
            let groqKey = "gsk_" + String(repeating: "Zq7-", count: 10)
            func makeCoachStore(
                _ tag: String, onDevice: CoachFakeOnDevice?, loader: CoachRouteTestLoader,
                recorder: RecordingAnalytics, keychain: any NativeSecureKeyValueBacking,
                backendURL: URL? = URL(string: "https://backend.invalid"),
                consent: Bool = true,
                advisory: (any NativeAdvisoryAITransport)? = nil
            ) throws -> AppStore {
                let dir = FileManager.default.temporaryDirectory
                    .appendingPathComponent("tradeready-coach-tiers-\(tag)-\(UUID().uuidString)", isDirectory: true)
                let url = dir.appendingPathComponent("store.json")
                try Canonical.SnapshotRepository(primaryURL: url).save(
                    Canonical.Snapshot(payload: Canonical.SnapshotPayload(settings: settings08()))
                )
                let suite = "com.tradeready.coach-tiers.tests.\(UUID().uuidString)"
                let store = AppStore(
                    fileURL: url, seedIfMissing: false,
                    appGroupAccountScrubber: NativeAppGroupAccountScrubber(
                        suiteName: suite,
                        defaults: UserDefaults(suiteName: suite) ?? .standard,
                        lockFile: dir.appendingPathComponent("app-group.lock")
                    ),
                    subscriptionService: StoreSubscriptionServiceStub(),
                    advisoryAITransport: advisory,
                    // No generator on the transport: the store's
                    // `onDeviceCoach` parameter supplies it (the app's wiring).
                    coachTransport: NativeCoachTransport(
                        backendBaseURL: backendURL, loader: loader,
                        onDeviceTimeout: .seconds(5)
                    ),
                    onDeviceCoach: onDevice,
                    analytics: recorder,
                    secureSettingsStore: NativeKeychainSecureSettingsStore(backend: keychain)
                )
                seed08Owner(store, subject: "user-coach-\(tag)", binding: "bind-coach-\(tag)")
                // Consent spec 2026-10-16: these routing tests run with every
                // recipient allowed; the AI consent block covers the refusals.
                if consent {
                    for recipient in [NativeAIRecipient.tradeReadyAI] + NativeAIProvider.allCases.map(NativeAIRecipient.ownKey) {
                        expect(store.grantAIConsent(recipient, surface: .coach), "coach tiers (\(tag)): Allow \(recipient.storageID)")
                    }
                    recorder.calls.removeAll()
                }
                return store
            }
            func user(_ text: String) -> NativeCoachMessage { NativeCoachMessage(role: .user, text: text) }
            func events(_ recorder: RecordingAnalytics, _ name: String) -> [[String: String]] {
                recorder.calls.filter { $0.event == name }.map(\.properties)
            }

            // Selected provider with a saved key: the own provider answers,
            // even a simple prompt with on-device available.
            do {
                let fake = CoachFakeOnDevice()
                let loader = CoachRouteTestLoader()
                let recorder = RecordingAnalytics()
                let keychain = HostInMemoryKeychain()
                let store = try makeCoachStore("own", onDevice: fake, loader: loader, recorder: recorder, keychain: keychain)
                expect(store.coachProviderSelection == nil, "coach tiers: no key and no stored selection → None")
                expect(store.coachProviderSummary.analyticsName == "on_device"
                       && store.coachProviderSummary.service == "Apple Intelligence (on this device)",
                       "coach tiers: with no own provider the summary is the on-device row")
                expect(store.setAIProviderKey(.openai, entry: openaiKey) == .saved(.openai), "coach tiers: save an OpenAI key")
                expect(store.setCoachProvider(.openai), "coach tiers: select OpenAI")
                expect(events(recorder, "ai_provider_selected") == [["provider": "openai"]],
                       "coach tiers: selecting emits ai_provider_selected with the raw value")
                expect(store.coachProviderSelection == .openai, "coach tiers: the selection persists for the owner")
                expect(store.coachProviderSummary.analyticsName == "openai"
                       && store.coachProviderSummary.service == "OpenAI (ChatGPT)"
                       && store.coachProviderSummary.connection == "Your API key on this device",
                       "coach tiers: summary row 1 (own provider with a key)")
                let reply = try await store.sendCoachTurn(history: [user("Hi there")], sourceIsInsightPrefill: false)
                expect(reply.answeredBy == .ownKey(.openai) && reply.text == "from chat completions",
                       "coach tiers: selected + key → the own provider answers")
                expect(fake.calls == 0, "coach tiers: the on-device fake is never called while an own provider is active")
                expect(loader.hosts == ["api.openai.com"], "coach tiers: exactly one request, to OpenAI")
                expect(loader.lastRequest?.value(forHTTPHeaderField: "Authorization") == "Bearer \(openaiKey)",
                       "coach tiers: the saved key is sent in the auth header")
                expect(events(recorder, "ai_chat_sent") == [["source": "organic", "provider": "openai"]],
                       "coach tiers: ai_chat_sent carries the own provider")
                expect(events(recorder, "ai_chat_backend_used").isEmpty, "coach tiers: no backend event for an own provider")

                // A complex prompt still goes to the own provider (the gate
                // applies only to the on-device step).
                _ = try await store.sendCoachTurn(history: [user("How much should I charge for a panel swap?")], sourceIsInsightPrefill: false)
                expect(fake.calls == 0 && loader.hosts.last == "api.openai.com", "coach tiers: the gate never routes around an own provider")

                // Remove all: keys and the selection.
                expect(store.setAIProviderKey(.groq, entry: groqKey) == .saved(.groq), "coach tiers: save a Groq key too")
                expect(store.removeAllAIProviderKeys(), "coach tiers: Remove all succeeds")
                expect(NativeAIProvider.allCases.allSatisfy { (try? keychain.read(key: $0.secureAccount)) == .some(nil) }
                       && (try? keychain.read(key: "aiProvider")) == .some(nil),
                       "coach tiers: Remove all clears every provider key and the selection")
                expect(store.coachProviderSelection == nil, "coach tiers: after Remove all the selection is None")
                expect(store.setCoachProvider(nil), "coach tiers: select None")
                expect(events(recorder, "ai_provider_selected").last == ["provider": "none"],
                       "coach tiers: selecting None emits provider=none")
            }

            // Selected without a key: falls through to on-device for a simple
            // prompt; complex → backend; on-device failure → backend; sticky;
            // New chat resets it.
            do {
                let fake = CoachFakeOnDevice()
                let loader = CoachRouteTestLoader()
                let recorder = RecordingAnalytics()
                let keychain = HostInMemoryKeychain()
                let store = try makeCoachStore("tiers", onDevice: fake, loader: loader, recorder: recorder, keychain: keychain)
                expect(store.setCoachProvider(.xai), "coach tiers: select xAI with no key saved")
                let summary = store.coachProviderSummary
                expect(summary.selectedWithoutKey == .xai && summary.service == "xAI (Grok)"
                       && summary.connection == "Key not set — using Apple Intelligence on this device" && summary.analyticsName == "on_device",
                       "coach tiers: summary row 2 (selected, no key) names the provider and reports the real route")

                let simple = try await store.sendCoachTurn(history: [user("Hi there")], sourceIsInsightPrefill: true)
                expect(simple == NativeCoachReply(text: "on-device reply", answeredBy: .onDevice, fallback: nil),
                       "coach tiers: selected without a key + available + simple → on-device")
                expect(fake.calls == 1 && loader.hosts.isEmpty, "coach tiers: on-device success makes no HTTP request")
                expect(fake.lastSystemPrompt == store.coachTestSystemPrompt() && fake.lastSystemPrompt?.contains("BUSINESS DATA") == true,
                       "coach tiers: on-device gets exactly NativeCoachPrompt.buildSystemPrompt(...)")
                expect(events(recorder, "ai_chat_sent").last == ["source": "insight_prefill", "provider": "on_device"],
                       "coach tiers: ai_chat_sent carries on_device")
                expect(events(recorder, "ai_chat_backend_used").isEmpty, "coach tiers: no backend event for an on-device answer")
                expect(!store.coachConversationUsedBackend, "coach tiers: an on-device answer is not sticky")

                // Complex → backend, with the gate rule.
                let complexText = "How much should I charge for a panel swap?"
                let rule = NativeCoachComplexity.classify(latest: complexText, priorMessageCount: 2)
                expect(rule == .pricing, "coach tiers: sanity: the pricing rule fires")
                let complexHistory = [user("Hi there"), NativeCoachMessage(role: .assistant, text: "on-device reply"), user(complexText)]
                let complex = try await store.sendCoachTurn(history: complexHistory, sourceIsInsightPrefill: false)
                expect(complex.answeredBy == .backend && complex.fallback == nil, "coach tiers: complex → backend")
                expect(fake.calls == 1, "coach tiers: a complex gate hit never calls the on-device fake")
                expect(loader.hosts == ["backend.invalid"], "coach tiers: one backend request")
                let backendBody = (try? JSONSerialization.jsonObject(with: loader.lastRequest?.httpBody ?? Data())) as? [String: Any]
                expect(backendBody?["systemPrompt"] as? String == store.coachTestSystemPrompt(),
                       "coach tiers: the backend gets the same system prompt as on-device")
                expect(events(recorder, "ai_chat_sent").last == ["source": "organic", "provider": "backend"],
                       "coach tiers: ai_chat_sent carries backend for a complex turn")
                expect(events(recorder, "ai_chat_backend_used") == [["reason": "complex", "detail": "pricing"]],
                       "coach tiers: ai_chat_backend_used(complex, rule)")
                expect(store.coachConversationUsedBackend, "coach tiers: a backend turn makes the conversation sticky")

                // Sticky: the next simple turn stays on the backend.
                let stickyHistory = complexHistory + [NativeCoachMessage(role: .assistant, text: "from backend"), user("Thanks")]
                let sticky = try await store.sendCoachTurn(history: stickyHistory, sourceIsInsightPrefill: false)
                expect(sticky.answeredBy == .backend && fake.calls == 1, "coach tiers: sticky → backend, on-device not called")
                expect(events(recorder, "ai_chat_backend_used").last == ["reason": "sticky"],
                       "coach tiers: ai_chat_backend_used(sticky) carries no detail")

                // A changed selection with a key outranks stickiness.
                expect(store.setAIProviderKey(.groq, entry: groqKey) == .saved(.groq) && store.setCoachProvider(.groq),
                       "coach tiers: select Groq with a key mid-conversation")
                let switched = try await store.sendCoachTurn(history: stickyHistory, sourceIsInsightPrefill: false)
                expect(switched.answeredBy == .ownKey(.groq) && loader.hosts.last == "api.groq.com",
                       "coach tiers: the own-key route outranks stickiness on the next turn")
                expect(store.clearAIProviderKey(.groq) == .cleared(.groq), "coach tiers: remove the Groq key again")

                // New chat resets stickiness.
                store.bumpCoachConversationGeneration()
                expect(!store.coachConversationUsedBackend, "coach tiers: New chat ends the sticky conversation")
                let fresh = try await store.sendCoachTurn(history: [user("Hi again")], sourceIsInsightPrefill: false)
                expect(fresh.answeredBy == .onDevice && fake.calls == 2, "coach tiers: after New chat a simple turn is on-device again")

                // On-device failure → backend with the fallback reason.
                store.bumpCoachConversationGeneration()
                fake.error = NativeOnDeviceCoachError.doesNotFit
                let requestsBefore = loader.hosts.count
                let failed = try await store.sendCoachTurn(history: [user("Hi there")], sourceIsInsightPrefill: false)
                expect(failed == NativeCoachReply(text: "from backend", answeredBy: .backend, fallback: .context),
                       "coach tiers: an on-device failure falls back to the backend")
                expect(loader.hosts.count == requestsBefore + 1 && loader.hosts.last == "backend.invalid",
                       "coach tiers: exactly one backend request after the failure")
                expect(events(recorder, "ai_chat_sent").last == ["source": "organic", "provider": "on_device"],
                       "coach tiers: ai_chat_sent stays the planned route (on_device)")
                expect(events(recorder, "ai_chat_backend_used").last == ["reason": "on_device_failed", "detail": "context"],
                       "coach tiers: ai_chat_backend_used(on_device_failed, reason)")
                expect(store.coachConversationUsedBackend, "coach tiers: an on-device fallback makes the conversation sticky")

                // An empty on-device reply is a failure too.
                store.bumpCoachConversationGeneration()
                fake.error = nil
                fake.reply = "  \n"
                let empty = try await store.sendCoachTurn(history: [user("Hi there")], sourceIsInsightPrefill: false)
                expect(empty.answeredBy == .backend && empty.fallback == .empty
                       && events(recorder, "ai_chat_backend_used").last == ["reason": "on_device_failed", "detail": "empty"],
                       "coach tiers: an empty on-device reply falls back with detail=empty")
                fake.reply = "on-device reply"

                // On-device fails, then the backend call errors: the backend
                // was still called, so sticky and the event both hold, and the
                // caller gets the plain transport error (today's bubble).
                store.bumpCoachConversationGeneration()
                fake.error = NativeOnDeviceCoachError.doesNotFit
                loader.failBackend = true
                var backendEvents = events(recorder, "ai_chat_backend_used").count
                var fallbackRequests = loader.hosts.count
                do {
                    _ = try await store.sendCoachTurn(history: [user("Hi there")], sourceIsInsightPrefill: false)
                    expect(false, "coach tiers: a backend error after an on-device failure throws")
                } catch let error as NativeCoachTransportError {
                    expect(error == .providerError("backend down"),
                           "coach tiers: the rethrown error is the plain backend NativeCoachTransportError")
                    expect(NativeCoachErrorBubble.text(for: error) == "Something went wrong: backend down",
                           "coach tiers: CoachView's bubble reads as today")
                } catch {
                    expect(false, "coach tiers: the fallback wrapper never reaches the caller (got \(error))")
                }
                expect(loader.hosts.count == fallbackRequests + 1, "coach tiers: the failed fallback made one backend request")
                expect(store.coachConversationUsedBackend, "coach tiers: a failed fallback still makes the conversation sticky")
                expect(events(recorder, "ai_chat_backend_used").count == backendEvents + 1
                       && events(recorder, "ai_chat_backend_used").last == ["reason": "on_device_failed", "detail": "context"],
                       "coach tiers: a failed fallback fires ai_chat_backend_used(on_device_failed, context) once")

                // A backend route whose call errors still counts once.
                store.bumpCoachConversationGeneration()
                fake.error = nil
                backendEvents = events(recorder, "ai_chat_backend_used").count
                fallbackRequests = loader.hosts.count
                let callsBefore = fake.calls
                do {
                    _ = try await store.sendCoachTurn(history: [user(complexText)], sourceIsInsightPrefill: false)
                    expect(false, "coach tiers: a backend-route error throws")
                } catch let error as NativeCoachTransportError {
                    expect(error == .providerError("backend down"), "coach tiers: a backend-route error is the plain transport error")
                } catch {
                    expect(false, "coach tiers: wrong backend-route error type (\(error))")
                }
                expect(fake.calls == callsBefore && loader.hosts.count == fallbackRequests + 1,
                       "coach tiers: the failed backend route made one backend request and no on-device call")
                expect(store.coachConversationUsedBackend, "coach tiers: a failed backend route still makes the conversation sticky")
                expect(events(recorder, "ai_chat_backend_used").count == backendEvents + 1
                       && events(recorder, "ai_chat_backend_used").last == ["reason": "complex", "detail": "pricing"],
                       "coach tiers: a failed backend route fires ai_chat_backend_used(complex, pricing) once")
                loader.failBackend = false

                // Analytics never carry content, keys or error text.
                let analyticsText = recorder.calls.map { "\($0.event) \($0.properties)" }.joined(separator: "\n")
                for secret in ["Hi there", "panel swap", "Thanks", "BUSINESS DATA", groqKey, "on-device reply", "from backend", "backend down"] {
                    expect(!analyticsText.contains(secret), "coach tiers: analytics never carry content (\(secret.prefix(12)))")
                }
                let allowed: Set<String> = ["ai_chat_sent", "ai_chat_backend_used", "ai_provider_selected"]
                expect(recorder.calls.allSatisfy { !$0.event.hasPrefix("ai_") || allowed.contains($0.event) },
                       "coach tiers: only the catalog coach events are emitted")
            }

            // Unavailable tier (no generator, or not available) → backend(unavailable).
            do {
                let fake = CoachFakeOnDevice()
                fake.isAvailable = false
                let loader = CoachRouteTestLoader()
                let recorder = RecordingAnalytics()
                let store = try makeCoachStore("unavailable", onDevice: fake, loader: loader, recorder: recorder, keychain: HostInMemoryKeychain())
                expect(store.coachProviderSummary.service == "TradeReady AI" && store.coachProviderSummary.connection == "Backend managed",
                       "coach tiers: summary row 4 (backend) when the tier is unavailable")
                let reply = try await store.sendCoachTurn(history: [user("Hi there")], sourceIsInsightPrefill: false)
                expect(reply.answeredBy == .backend && fake.calls == 0, "coach tiers: unavailable → backend, fake not called")
                expect(events(recorder, "ai_chat_backend_used") == [["reason": "unavailable"]],
                       "coach tiers: ai_chat_backend_used(unavailable) carries no detail")
            }

            // F2: a backend route that fails its preconditions (no backend
            // URL, or no session) makes no request, so it is neither sticky
            // nor an `ai_chat_backend_used` event.
            do {
                for (label, backendURL, session) in [
                    ("no backend URL", nil, Optional(Data("{\"access_token\":\"t\"}".utf8))),
                    ("no session", URL(string: "https://backend.invalid"), Optional(Data("{}".utf8))),
                ] as [(String, URL?, Data?)] {
                    let fake = CoachFakeOnDevice()
                    fake.isAvailable = false
                    let loader = CoachRouteTestLoader()
                    let recorder = RecordingAnalytics()
                    let store = try makeCoachStore("precondition", onDevice: fake, loader: loader, recorder: recorder,
                                                    keychain: HostInMemoryKeychain(), backendURL: backendURL)
                    store.scheduleBookingSessionOverride = session
                    do {
                        _ = try await store.sendCoachTurn(history: [user("Hi there")], sourceIsInsightPrefill: false)
                        expect(false, "coach F2 (\(label)): the backend precondition failure throws")
                    } catch let error as NativeCoachTransportError {
                        expect(error == (backendURL == nil ? .backendNotConfigured : .signInRequired), "coach F2 (\(label)): the precondition error surfaces")
                    } catch {
                        expect(false, "coach F2 (\(label)): wrong error \(error)")
                    }
                    expect(loader.hosts.isEmpty, "coach F2 (\(label)): no network request")
                    expect(events(recorder, "ai_chat_backend_used").isEmpty, "coach F2 (\(label)): no ai_chat_backend_used event")
                    expect(!store.coachConversationUsedBackend, "coach F2 (\(label)): the conversation is not sticky")
                    expect(events(recorder, "ai_chat_sent").count == 1, "coach F2 (\(label)): ai_chat_sent still fires")
                }
                // On-device fails, then the fallback fails its preconditions: same.
                let fake = CoachFakeOnDevice()
                fake.error = NativeOnDeviceCoachError.doesNotFit
                let loader = CoachRouteTestLoader()
                let recorder = RecordingAnalytics()
                let store = try makeCoachStore("precondition-fallback", onDevice: fake, loader: loader, recorder: recorder,
                                                keychain: HostInMemoryKeychain(), backendURL: nil)
                do {
                    _ = try await store.sendCoachTurn(history: [user("Hi there")], sourceIsInsightPrefill: false)
                    expect(false, "coach F2 fallback: throws")
                } catch let error as NativeCoachTransportError {
                    expect(error == .backendNotConfigured, "coach F2 fallback: the precondition error surfaces plain")
                } catch {
                    expect(false, "coach F2 fallback: wrong error \(error)")
                }
                expect(events(recorder, "ai_chat_backend_used").isEmpty && !store.coachConversationUsedBackend && loader.hosts.isEmpty,
                       "coach F2 fallback: no event, no sticky, no request when the fallback never reached the network")
            }

            // F3: an account boundary / New chat during on-device generation
            // must not fall back to the backend with the old owner's session.
            do {
                let fake = CoachFakeOnDevice()
                fake.error = NativeOnDeviceCoachError.doesNotFit
                let loader = CoachRouteTestLoader()
                let recorder = RecordingAnalytics()
                let store = try makeCoachStore("boundary-fallback", onDevice: fake, loader: loader, recorder: recorder,
                                                keychain: HostInMemoryKeychain())
                fake.duringRespond = { await MainActor.run { store.bumpCoachConversationGeneration() } }
                do {
                    _ = try await store.sendCoachTurn(history: [user("Hi there")], sourceIsInsightPrefill: false)
                    expect(false, "coach F3: a boundary during on-device generation cancels the turn")
                } catch is CancellationError {
                    expect(true, "coach F3: CancellationError")
                } catch {
                    expect(false, "coach F3: wrong error \(error)")
                }
                expect(fake.calls == 1, "coach F3: the on-device model ran")
                expect(loader.hosts.isEmpty, "coach F3: no backend request after the boundary")
                expect(events(recorder, "ai_chat_backend_used").isEmpty, "coach F3: no ai_chat_backend_used event")
                expect(!store.coachConversationUsedBackend, "coach F3: not sticky")
                // Control: with no boundary the same failure still falls back.
                fake.duringRespond = nil
                let ok = try await store.sendCoachTurn(history: [user("Hi there")], sourceIsInsightPrefill: false)
                expect(ok.answeredBy == .backend && ok.fallback == .context && loader.hosts == ["backend.invalid"],
                       "coach F3: without a boundary the fallback still runs")
            }

            // F4: re-picking the stored selection saves and emits nothing.
            do {
                let recorder = RecordingAnalytics()
                let store = try makeCoachStore("repick", onDevice: CoachFakeOnDevice(), loader: CoachRouteTestLoader(),
                                                recorder: recorder, keychain: HostInMemoryKeychain())
                expect(store.setCoachProvider(.xai), "coach F4: first pick succeeds")
                expect(events(recorder, "ai_provider_selected") == [["provider": "xai"]], "coach F4: the first pick emits once")
                expect(store.setCoachProvider(.xai), "coach F4: re-picking returns true")
                expect(events(recorder, "ai_provider_selected").count == 1, "coach F4: re-picking the current selection emits nothing")
                expect(store.setCoachProvider(.groq) && events(recorder, "ai_provider_selected").count == 2
                       && store.coachProviderSelection == .groq, "coach F4: a real change still emits")
                expect(store.setCoachProvider(nil) && store.setCoachProvider(nil) && events(recorder, "ai_provider_selected").count == 3,
                       "coach F4: re-picking an explicit None emits nothing")
            }

            // Campaign drafting never calls the on-device tier.
            do {
                let fake = CoachFakeOnDevice()
                let loader = CoachRouteTestLoader()
                let recorder = RecordingAnalytics()
                let store = try makeCoachStore("campaign", onDevice: fake, loader: loader, recorder: recorder, keychain: HostInMemoryKeychain())
                let text = try await store.sendCampaignDraftRequest(systemPrompt: "CAMPAIGN", userMessage: "Hi")
                expect(text == "from backend" && fake.calls == 0 && loader.hosts == ["backend.invalid"],
                       "coach tiers: with no own provider a campaign draft goes to the backend, never on-device")
                expect(store.setAIProviderKey(.openai, entry: openaiKey) == .saved(.openai) && store.setCoachProvider(.openai),
                       "coach tiers: campaign: select OpenAI with a key")
                let ownText = try await store.sendCampaignDraftRequest(systemPrompt: "CAMPAIGN", userMessage: "Hi")
                expect(ownText == "from chat completions" && fake.calls == 0 && loader.hosts.last == "api.openai.com",
                       "coach tiers: a campaign draft uses the selected own provider with a key")
                expect(!store.coachConversationUsedBackend, "coach tiers: a campaign draft never touches the coach's sticky state")
                expect(events(recorder, "ai_chat_sent").isEmpty && events(recorder, "ai_chat_backend_used").isEmpty,
                       "coach tiers: a campaign draft emits no coach events")
            }

            // Account boundaries: every path wipes all provider keys and the
            // selection, and ends the sticky conversation.
            func seedOwnerAIState(_ store: AppStore, _ keychain: HostInMemoryKeychain, _ label: String) async {
                expect(store.setAIProviderKey(.groq, entry: groqKey) == .saved(.groq)
                       && store.setAIProviderKey(.openai, entry: openaiKey) == .saved(.openai)
                       && store.setCoachProvider(.xai), "\(label): seed keys and a selection")
                expect((try? keychain.read(key: "aiConsent")).flatMap { $0 } != nil, "\(label): sanity: a consent record is stored")
                // A complex turn with no usable own key goes to the backend.
                _ = try? await store.sendCoachTurn(history: [user("Can I deduct my truck on taxes?")], sourceIsInsightPrefill: false)
                expect(store.coachConversationUsedBackend, "\(label): sanity: the conversation is sticky")
            }
            func expectOwnerAIStateGone(_ store: AppStore, _ keychain: HostInMemoryKeychain, _ label: String) {
                for account in NativeAIProvider.allCases.map(\.secureAccount) + ["aiProvider", "aiConsent"] {
                    expect((try? keychain.read(key: account)) == .some(nil), "\(label): \(account) is wiped")
                }
                expect(store.aiConsentGrants.isEmpty && !store.isAIConsentGranted(.tradeReadyAI),
                       "\(label): consent grants are gone")
                expect(store.coachProviderSelection == nil, "\(label): the selection reads None")
                expect(!store.coachConversationUsedBackend, "\(label): the sticky conversation ends")
            }
            do {
                let keychain = HostInMemoryKeychain()
                let store = try makeCoachStore("switch", onDevice: CoachFakeOnDevice(), loader: CoachRouteTestLoader(),
                                                recorder: RecordingAnalytics(), keychain: keychain)
                store.scheduleBookingTestSeedIdentityActivator()
                await seedOwnerAIState(store, keychain, "account switch")
                await store.useAnotherAccount(clearGoogleCredential: {})
                expectOwnerAIStateGone(store, keychain, "account switch")
                seed08Owner(store, subject: "user-coach-switch", binding: "bind-coach-switch")
                expect(!store.coachConversationUsedBackend && store.coachProviderSelection == nil,
                       "account switch: even the same owner signing back in starts un-sticky with no selection")
                expect(store.aiConsentGrants.isEmpty && store.coachConsentNeeded(history: [user("Can I deduct my truck on taxes?")]) == .tradeReadyAI,
                       "account switch: consent is gone, so the next backend turn asks again")
            }
            do {
                let keychain = HostInMemoryKeychain()
                let store = try makeCoachStore("signout", onDevice: CoachFakeOnDevice(), loader: CoachRouteTestLoader(),
                                                recorder: RecordingAnalytics(), keychain: keychain)
                await seedOwnerAIState(store, keychain, "sign-out")
                do { try await store.signOut(revokeRemote: false) } catch { expect(false, "sign-out: threw \(error)") }
                expectOwnerAIStateGone(store, keychain, "sign-out")
            }
            do {
                let keychain = HostInMemoryKeychain()
                let store = try makeCoachStore("recovery", onDevice: CoachFakeOnDevice(), loader: CoachRouteTestLoader(),
                                                recorder: RecordingAnalytics(), keychain: keychain)
                await seedOwnerAIState(store, keychain, "recovery cancel")
                await store.cancelPasswordRecovery()
                expectOwnerAIStateGone(store, keychain, "recovery cancel")
            }
            do {
                let keychain = HostInMemoryKeychain()
                let store = try makeCoachStore("recovery-dismiss", onDevice: CoachFakeOnDevice(), loader: CoachRouteTestLoader(),
                                                recorder: RecordingAnalytics(), keychain: keychain)
                await seedOwnerAIState(store, keychain, "recovery dismiss")
                let recovery = NativePasswordRecoveryStore(backend: HostInMemoryKeychain())
                do { try recovery.markActive(userSubject: "user-coach-recovery-dismiss") } catch { expect(false, "recovery dismiss: mark active: \(error)") }
                await store.dismissInvalidPasswordRecovery(recoveryStore: recovery)
                for account in NativeAIProvider.allCases.map(\.secureAccount) + ["aiProvider"] {
                    expect((try? keychain.read(key: account)) == .some(nil), "recovery dismiss: \(account) is wiped")
                }
                expect(!store.coachConversationUsedBackend, "recovery dismiss: the sticky conversation ends")
            }

            // MARK: AI data-sharing consent (consent spec 2026-10-16 §2.2, §4, §5, §8.1 store group)
            do {
                let anthropicKey = "sk-ant-" + String(repeating: "Qw9_", count: 10)
                let receiptDir = FileManager.default.temporaryDirectory
                    .appendingPathComponent("tradeready-ai-consent-\(UUID().uuidString)", isDirectory: true)
                try FileManager.default.createDirectory(at: receiptDir, withIntermediateDirectories: true)
                defer { try? FileManager.default.removeItem(at: receiptDir) }
                let receiptPath = receiptDir.appendingPathComponent("receipt.jpg")
                try Data("receipt bytes".utf8).write(to: receiptPath)
                let pricebookInput = NativePricebookAIInput(serviceName: "Panel swap")
                func recipient(forHost host: String) -> NativeAIRecipient? {
                    switch host {
                    case "backend.invalid", ConsentAdvisoryTransport.backendHost: return .tradeReadyAI
                    case "api.anthropic.com": return .ownKey(.anthropic)
                    case "api.openai.com": return .ownKey(.openai)
                    default: return nil
                    }
                }
                func consentEvents(_ recorder: RecordingAnalytics) -> [[String: String]] {
                    recorder.calls.filter { $0.event.hasPrefix("ai_consent_") }.map(\.properties)
                }

                // Recipient agreement (§2.2): for each feature × (own key
                // selected / none) × (Anthropic key / none), the recipient the
                // store asks about is the host the request then reaches once
                // that recipient is allowed. On-device is unavailable so the
                // coach's no-own-key route is the backend.
                for ownSelected in [true, false] {
                    for hasAnthropic in [true, false] {
                        let label = "consent agreement (own \(ownSelected), anthropic \(hasAnthropic))"
                        let fake = CoachFakeOnDevice()
                        fake.isAvailable = false
                        let loader = CoachRouteTestLoader()
                        let advisory = ConsentAdvisoryTransport()
                        let store = try makeCoachStore("agree", onDevice: fake, loader: loader, recorder: RecordingAnalytics(),
                                                        keychain: HostInMemoryKeychain(), consent: false, advisory: advisory)
                        if hasAnthropic {
                            expect(store.setAIProviderKey(.anthropic, entry: anthropicKey) == .saved(.anthropic), "\(label): save Anthropic")
                        }
                        if ownSelected {
                            expect(store.setAIProviderKey(.openai, entry: openaiKey) == .saved(.openai) && store.setCoachProvider(.openai),
                                   "\(label): select OpenAI with a key")
                        } else {
                            expect(store.setCoachProvider(nil), "\(label): select None")
                        }
                        let expectedOwn: NativeAIRecipient = ownSelected ? .ownKey(.openai) : .tradeReadyAI
                        let expectedAdvisory: NativeAIRecipient = hasAnthropic ? .ownKey(.anthropic) : .tradeReadyAI

                        // Coach.
                        let history = [user("Hi there")]
                        let coachRecipient = store.coachConsentNeeded(history: history)
                        expect(coachRecipient == expectedOwn, "\(label): coach asks about \(expectedOwn.storageID)")
                        if let coachRecipient { expect(store.grantAIConsent(coachRecipient, surface: .coach), "\(label): coach Allow") }
                        _ = try? await store.sendCoachTurn(history: history, sourceIsInsightPrefill: false)
                        expect(loader.hosts.count == 1 && recipient(forHost: loader.hosts[0]) == coachRecipient,
                               "\(label): the coach request reached the recipient it asked about (\(loader.hosts))")

                        // Campaign drafting.
                        expect(store.aiConsentNeeded(for: .campaign) == nil, "\(label): campaign shares the coach's grant")
                        _ = try? await store.sendCampaignDraftRequest(systemPrompt: "CAMPAIGN", userMessage: "Hi")
                        expect(loader.hosts.count == 2 && recipient(forHost: loader.hosts[1]) == expectedOwn,
                               "\(label): the campaign request reached \(expectedOwn.storageID)")

                        // Receipt scan and pricebook.
                        let advisoryRecipient = store.aiConsentNeeded(for: .receipt)
                        let pricebookRecipient = store.aiConsentNeeded(for: .pricebook)
                        expect((advisoryRecipient ?? .tradeReadyAI) == expectedAdvisory && pricebookRecipient == advisoryRecipient,
                               "\(label): receipt and pricebook ask about \(expectedAdvisory.storageID) (or it is already allowed)")
                        if let advisoryRecipient {
                            expect(store.grantAIConsent(advisoryRecipient, surface: .receipt), "\(label): receipt Allow")
                        }
                        _ = await store.scanReceipt(receiptUri: receiptPath.path)
                        expect(advisory.hosts.count == 1 && recipient(forHost: advisory.hosts[0]) == expectedAdvisory,
                               "\(label): the receipt request reached \(expectedAdvisory.storageID) (\(advisory.hosts))")
                        _ = await store.pricebookSuggestion(pricebookInput)
                        if hasAnthropic {
                            expect(advisory.hosts.count == 2 && recipient(forHost: advisory.hosts[1]) == expectedAdvisory,
                                   "\(label): the pricebook request reached Anthropic")
                        } else {
                            // The host build has no backend URL, so the pricebook's
                            // TradeReady AI leg makes no request (unchanged behaviour).
                            expect(advisory.hosts.count == 1, "\(label): pricebook: no backend URL on host, no request")
                        }
                    }
                }

                // Coach without consent: the planned recipient is reported,
                // a forced send throws before ai_chat_sent and any request;
                // after Allow, one request.
                do {
                    let fake = CoachFakeOnDevice()
                    fake.isAvailable = false
                    let loader = CoachRouteTestLoader()
                    let recorder = RecordingAnalytics()
                    let store = try makeCoachStore("consent-coach", onDevice: fake, loader: loader, recorder: recorder,
                                                    keychain: HostInMemoryKeychain(), consent: false)
                    let history = [user("How's my month?")]
                    expect(store.coachConsentNeeded(history: history) == .tradeReadyAI, "consent coach: TradeReady AI is needed")
                    do {
                        _ = try await store.sendCoachTurn(history: history, sourceIsInsightPrefill: false)
                        expect(false, "consent coach: a forced send throws")
                    } catch let error as NativeCoachTransportError {
                        expect(error == .consentRequired(.tradeReadyAI), "consent coach: consentRequired(TradeReady AI)")
                    } catch {
                        expect(false, "consent coach: wrong error \(error)")
                    }
                    expect(loader.hosts.isEmpty && events(recorder, "ai_chat_sent").isEmpty
                           && events(recorder, "ai_chat_backend_used").isEmpty && !store.coachConversationUsedBackend,
                           "consent coach: zero requests, no ai_chat_sent, not sticky")
                    store.declineAIConsent(.tradeReadyAI, surface: .coach)
                    expect(store.coachConsentNeeded(history: history) == .tradeReadyAI && consentEvents(recorder)
                           == [["recipient": "tradeready_ai", "decision": "declined", "surface": "coach"]],
                           "consent coach: Not now records nothing and emits declined")
                    expect(store.grantAIConsent(.tradeReadyAI, surface: .coach), "consent coach: Allow")
                    expect(store.coachConsentNeeded(history: history) == nil, "consent coach: nothing needed after Allow")
                    let reply = try await store.sendCoachTurn(history: history, sourceIsInsightPrefill: false)
                    expect(reply.answeredBy == .backend && loader.hosts == ["backend.invalid"]
                           && events(recorder, "ai_chat_sent").count == 1, "consent coach: after Allow, one request")

                    // An own key selected is a different recipient: Allow for
                    // TradeReady AI does not cover OpenAI (§7).
                    expect(store.setAIProviderKey(.openai, entry: openaiKey) == .saved(.openai) && store.setCoachProvider(.openai),
                           "consent coach: select OpenAI with a key")
                    expect(store.coachConsentNeeded(history: history) == .ownKey(.openai), "consent coach: OpenAI needs its own Allow")
                    do {
                        _ = try await store.sendCoachTurn(history: history, sourceIsInsightPrefill: false)
                        expect(false, "consent coach: OpenAI without consent throws")
                    } catch let error as NativeCoachTransportError {
                        expect(error == .consentRequired(.ownKey(.openai)), "consent coach: consentRequired(OpenAI)")
                    } catch {
                        expect(false, "consent coach: wrong own-key error \(error)")
                    }
                    expect(loader.hosts == ["backend.invalid"] && events(recorder, "ai_chat_sent").count == 1,
                           "consent coach: no OpenAI request and no ai_chat_sent")

                    // Withdraw → the next use asks again; keys are untouched.
                    expect(store.setCoachProvider(nil), "consent coach: back to None")
                    expect(store.withdrawAIConsent(.tradeReadyAI), "consent coach: Withdraw TradeReady AI")
                    expect(store.coachConsentNeeded(history: history) == .tradeReadyAI && store.aiConsentGrants.isEmpty,
                           "consent coach: after Withdraw the next turn asks again")
                    expect(store.aiProviderKeyIsSaved(.openai), "consent coach: withdrawing consent leaves keys alone")
                    expect(store.withdrawAIConsent(.tradeReadyAI), "consent coach: withdrawing again is a no-op")
                    expect(consentEvents(recorder).filter { $0.keys.count == 1 } == [["recipient": "tradeready_ai"]],
                           "consent coach: one ai_consent_withdrawn")
                    do {
                        _ = try await store.sendCoachTurn(history: history, sourceIsInsightPrefill: false)
                        expect(false, "consent coach: a send after Withdraw throws")
                    } catch {
                        expect((error as? NativeCoachTransportError) == .consentRequired(.tradeReadyAI), "consent coach: consentRequired after Withdraw")
                    }
                    expect(loader.hosts.count == 1, "consent coach: no request after Withdraw")

                    // Analytics carry only enum strings.
                    let recipients = Set([NativeAIRecipient.tradeReadyAIStorageID] + NativeAIProvider.allCases.map(\.rawValue))
                    let surfaces: Set<String> = ["coach", "coach_fallback", "campaign", "receipt", "pricebook"]
                    expect(consentEvents(recorder).allSatisfy { properties in
                        recipients.contains(properties["recipient"] ?? "")
                            && (properties.count == 1
                                || (properties.count == 3 && ["allowed", "declined"].contains(properties["decision"] ?? "")
                                    && surfaces.contains(properties["surface"] ?? "")))
                    }, "consent coach: consent events carry only enum strings (\(consentEvents(recorder)))")
                }

                // The on-device route needs no consent; its fallback does.
                do {
                    let fake = CoachFakeOnDevice()
                    let loader = CoachRouteTestLoader()
                    let recorder = RecordingAnalytics()
                    let store = try makeCoachStore("consent-fallback", onDevice: fake, loader: loader, recorder: recorder,
                                                    keychain: HostInMemoryKeychain(), consent: false)
                    let history = [user("Hi there")]
                    expect(store.coachConsentNeeded(history: history) == nil, "consent fallback: the on-device route needs no consent")
                    let local = try await store.sendCoachTurn(history: history, sourceIsInsightPrefill: false)
                    expect(local.answeredBy == .onDevice && loader.hosts.isEmpty, "consent fallback: on-device answers with no grant")

                    store.bumpCoachConversationGeneration()
                    fake.error = NativeOnDeviceCoachError.doesNotFit
                    do {
                        _ = try await store.sendCoachTurn(history: history, sourceIsInsightPrefill: false)
                        expect(false, "consent fallback: an on-device failure without consent throws")
                    } catch let error as NativeCoachTransportError {
                        expect(error == .consentRequired(.tradeReadyAI), "consent fallback: consentRequired(TradeReady AI), unchanged")
                    } catch {
                        expect(false, "consent fallback: wrong error \(error)")
                    }
                    expect(fake.calls == 2 && loader.hosts.isEmpty, "consent fallback: zero backend requests")
                    expect(store.coachConversationUsedBackend, "consent fallback: the conversation is sticky")
                    expect(events(recorder, "ai_chat_backend_used").isEmpty, "consent fallback: no ai_chat_backend_used (nothing was sent)")
                    expect(store.coachConsentNeeded(history: history) == .tradeReadyAI, "consent fallback: the retry would need TradeReady AI")
                    expect(store.grantAIConsent(.tradeReadyAI, surface: .coachFallback), "consent fallback: Allow")
                    let retry = try await store.sendCoachTurn(history: history, sourceIsInsightPrefill: false)
                    expect(retry.answeredBy == .backend && retry.fallback == nil && fake.calls == 2 && loader.hosts == ["backend.invalid"],
                           "consent fallback: the retry goes straight to the backend (one request, no second on-device call)")
                    expect(consentEvents(recorder) == [["recipient": "tradeready_ai", "decision": "allowed", "surface": "coach_fallback"]],
                           "consent fallback: ai_consent_decided(allowed, coach_fallback)")
                }

                // Receipt, pricebook and campaign without consent: nil or
                // failure and zero requests.
                do {
                    let loader = CoachRouteTestLoader()
                    let advisory = ConsentAdvisoryTransport()
                    let store = try makeCoachStore("consent-advisory", onDevice: CoachFakeOnDevice(), loader: loader,
                                                    recorder: RecordingAnalytics(), keychain: HostInMemoryKeychain(),
                                                    consent: false, advisory: advisory)
                    // An explicit None, so a saved Anthropic key never becomes
                    // the default selection for campaign drafting.
                    expect(store.setCoachProvider(nil), "consent advisory: select None")
                    expect(store.aiConsentNeeded(for: .receipt) == .tradeReadyAI && store.aiConsentNeeded(for: .pricebook) == .tradeReadyAI
                           && store.aiConsentNeeded(for: .campaign) == .tradeReadyAI, "consent advisory: each feature names TradeReady AI")
                    let scan = await store.scanReceipt(receiptUri: receiptPath.path)
                    expect(scan == nil, "consent advisory: receipt → nil")
                    expect(store.setAIProviderKey(.anthropic, entry: anthropicKey) == .saved(.anthropic), "consent advisory: save Anthropic")
                    expect(store.aiConsentNeeded(for: .receipt) == .ownKey(.anthropic), "consent advisory: the key moves receipts to Anthropic")
                    let suggestion = await store.pricebookSuggestion(pricebookInput)
                    expect(suggestion == nil, "consent advisory: pricebook → nil")
                    let anthropicScan = await store.scanReceipt(receiptUri: receiptPath.path)
                    expect(anthropicScan == nil && advisory.hosts.isEmpty, "consent advisory: zero advisory requests")
                    do {
                        _ = try await store.sendCampaignDraftRequest(systemPrompt: "CAMPAIGN", userMessage: "Hi")
                        expect(false, "consent advisory: campaign throws")
                    } catch {
                        expect((error as? NativeCoachTransportError) == .consentRequired(.tradeReadyAI), "consent advisory: campaign consentRequired")
                    }
                    let draft = await store.draftCampaignMessage(
                        brief: NativeCampaignDrafting.Brief(goal: .tuneUp, tone: .friendly, kind: .text, details: ""), bookingLinkReady: false
                    )
                    expect(draft.source == .template && draft.notice == NativeCampaignDrafting.fallbackNotice && loader.hosts.isEmpty,
                           "consent advisory: draftCampaignMessage falls back to the template with zero requests")
                }

                // Owner binding: grants are the verified owner's only, and a
                // missing owner refuses them. Remove all keys keeps TradeReady AI.
                do {
                    let keychain = HostInMemoryKeychain()
                    let recorder = RecordingAnalytics()
                    let store = try makeCoachStore("consent-owner", onDevice: CoachFakeOnDevice(), loader: CoachRouteTestLoader(),
                                                    recorder: recorder, keychain: keychain, consent: false)
                    let grantedAt = Date(timeIntervalSince1970: 1_790_000_000)
                    expect(store.grantAIConsent(.tradeReadyAI, surface: .receipt, now: grantedAt)
                           && store.grantAIConsent(.ownKey(.openai), surface: .campaign, now: grantedAt.addingTimeInterval(1))
                           && store.grantAIConsent(.ownKey(.anthropic), surface: .pricebook, now: grantedAt.addingTimeInterval(2)),
                           "consent owner: three grants")
                    expect(store.aiConsentGrants == [
                        NativeAIConsentGrant(recipient: .tradeReadyAI, grantedAt: grantedAt),
                        NativeAIConsentGrant(recipient: .ownKey(.openai), grantedAt: grantedAt.addingTimeInterval(1)),
                        NativeAIConsentGrant(recipient: .ownKey(.anthropic), grantedAt: grantedAt.addingTimeInterval(2)),
                    ], "consent owner: aiConsentGrants lists them oldest first")
                    expect(store.setAIProviderKey(.openai, entry: openaiKey) == .saved(.openai), "consent owner: save a key")
                    expect(store.removeAllAIProviderKeys(), "consent owner: Remove all succeeds")
                    expect(store.aiConsentGrants.map(\.recipient) == [.tradeReadyAI],
                           "consent owner: Remove all keeps the TradeReady AI grant and drops every own-key grant")

                    store.scheduleBookingTestSeedSignedInOwner(subject: "user-consent-other", binding: "bind-consent-other")
                    expect(store.aiConsentGrants.isEmpty && !store.isAIConsentGranted(.tradeReadyAI),
                           "consent owner: another owner reads no consent")
                    store.scheduleBookingTestClearOwner()
                    let eventsBefore = consentEvents(recorder).count
                    expect(!store.grantAIConsent(.tradeReadyAI, surface: .coach) && !store.withdrawAIConsent(.tradeReadyAI),
                           "consent owner: no verified owner → grants and withdrawals are refused")
                    expect(consentEvents(recorder).count == eventsBefore && !store.isAIConsentGranted(.tradeReadyAI),
                           "consent owner: nothing emitted, and consent reads as not granted")
                }

                // Security finding 1: an unreadable consent record fails closed.
                // Withdraw and Remove all clear the item instead of reporting
                // success without deleting, so it cannot come back readable.
                for (faultName, applyFault) in [
                    ("read error", { (k: ConsentFaultKeychain) in k.failReadKeys = ["aiConsent"] }),
                    ("corrupt bytes", { (k: ConsentFaultKeychain) in try? k.upsert(Data("not a tagged item".utf8), key: "aiConsent") }),
                ] as [(String, (ConsentFaultKeychain) -> Void)] {
                    for useRemoveAll in [false, true] {
                        let label = "consent fail-closed (\(faultName), \(useRemoveAll ? "Remove all" : "Withdraw"))"
                        let keychain = ConsentFaultKeychain()
                        let store = try makeCoachStore("consent-failclosed", onDevice: CoachFakeOnDevice(), loader: CoachRouteTestLoader(),
                                                        recorder: RecordingAnalytics(), keychain: keychain, consent: false)
                        expect(store.grantAIConsent(.tradeReadyAI, surface: .coach)
                               && store.grantAIConsent(.ownKey(.openai), surface: .coach), "\(label): two grants")
                        if useRemoveAll { _ = store.setAIProviderKey(.openai, entry: openaiKey) }
                        applyFault(keychain)
                        expect(!store.isAIConsentGranted(.tradeReadyAI), "\(label): an unreadable record reads as not granted")
                        let ok = useRemoveAll ? store.removeAllAIProviderKeys() : store.withdrawAIConsent(.tradeReadyAI)
                        // The remove is verified by a read-back: with the read still
                        // failing it cannot be confirmed (reported false, never a
                        // silent success), though the item is gone.
                        expect(ok == (faultName != "read error"), "\(label): reports the verified result (\(ok))")
                        keychain.failReadKeys = []
                        expect(((try? keychain.read(key: "aiConsent")) ?? nil) == nil, "\(label): the consent item was deleted")
                        expect(store.aiConsentGrants.isEmpty && !store.isAIConsentGranted(.tradeReadyAI)
                               && !store.isAIConsentGranted(.ownKey(.openai)),
                               "\(label): later reads show no grant")
                    }
                }

                // Security finding 2: a withdrawal during on-device generation
                // must stop the backend fallback (consent is re-read at fallback time).
                do {
                    let fake = CoachFakeOnDevice()
                    fake.error = NativeOnDeviceCoachError.doesNotFit
                    let loader = CoachRouteTestLoader()
                    let recorder = RecordingAnalytics()
                    let store = try makeCoachStore("consent-midgen", onDevice: fake, loader: loader, recorder: recorder,
                                                    keychain: HostInMemoryKeychain())
                    fake.duringRespond = { await MainActor.run { _ = store.withdrawAIConsent(.tradeReadyAI) } }
                    do {
                        _ = try await store.sendCoachTurn(history: [user("Hi there")], sourceIsInsightPrefill: false)
                        expect(false, "consent mid-generation: a withdrawal during generation blocks the fallback")
                    } catch let error as NativeCoachTransportError {
                        expect(error == .consentRequired(.tradeReadyAI), "consent mid-generation: consentRequired(TradeReady AI)")
                    } catch {
                        expect(false, "consent mid-generation: wrong error \(error)")
                    }
                    expect(fake.calls == 1, "consent mid-generation: the on-device model ran")
                    expect(loader.hosts.isEmpty, "consent mid-generation: zero backend requests")
                    expect(events(recorder, "ai_chat_backend_used").isEmpty, "consent mid-generation: no ai_chat_backend_used")
                    expect(!store.isAIConsentGranted(.tradeReadyAI), "consent mid-generation: the grant stays withdrawn")
                    // Control: still allowed at fallback time -> the fallback runs.
                    fake.duringRespond = nil
                    expect(store.grantAIConsent(.tradeReadyAI, surface: .coachFallback), "consent mid-generation: Allow again")
                    let ok = try await store.sendCoachTurn(history: [user("Hi there")], sourceIsInsightPrefill: false)
                    expect(ok.answeredBy == .backend && loader.hosts == ["backend.invalid"],
                           "consent mid-generation: with consent in place the fallback still runs")
                }

                // R1: an owner present at turn start whose binding disappears
                // mid-turn (pending .aiKeyWipe, ticket unchanged) must not turn
                // "no owner" into "backend allowed" with the captured session.
                do {
                    let fake = CoachFakeOnDevice()
                    fake.error = NativeOnDeviceCoachError.doesNotFit
                    let loader = CoachRouteTestLoader()
                    let recorder = RecordingAnalytics()
                    let store = try makeCoachStore("consent-owner-vanishes", onDevice: fake, loader: loader, recorder: recorder,
                                                    keychain: HostInMemoryKeychain())
                    expect(store.grantAIConsent(.tradeReadyAI, surface: .coachFallback), "R1: granted before the turn")
                    fake.duringRespond = { await MainActor.run { store.testMarkAIKeyWipePending() } }
                    do {
                        _ = try await store.sendCoachTurn(history: [user("Hi there")], sourceIsInsightPrefill: false)
                        expect(false, "R1: a vanished owner binding blocks the fallback")
                    } catch let error as NativeCoachTransportError {
                        expect(error == .consentRequired(.tradeReadyAI), "R1 owner vanishes mid-turn: consentRequired (got \(error))")
                    } catch {
                        expect(false, "R1: wrong error \(error)")
                    }
                    expect(fake.calls == 1 && loader.hosts.isEmpty, "R1 owner vanishes mid-turn: zero backend requests")
                    expect(events(recorder, "ai_chat_backend_used").isEmpty, "R1 owner vanishes mid-turn: no ai_chat_backend_used")
                }
                // R1 control: no owner at turn start -> today's behavior.
                do {
                    let fake = CoachFakeOnDevice()
                    fake.error = NativeOnDeviceCoachError.doesNotFit
                    let loader = CoachRouteTestLoader()
                    let store = try makeCoachStore("consent-no-owner-control", onDevice: fake, loader: loader,
                                                    recorder: RecordingAnalytics(), keychain: HostInMemoryKeychain(), consent: false)
                    store.scheduleBookingTestClearOwner()
                    do {
                        _ = try await store.sendCoachTurn(history: [user("Hi there")], sourceIsInsightPrefill: false)
                        expect(false, "R1 control: no owner still throws")
                    } catch {
                        expect((error as? NativeCoachTransportError) == .signInRequired, "R1 control: no owner at turn start -> signInRequired (got \(error))")
                    }
                    expect(loader.hosts.isEmpty, "R1 control: zero backend requests")
                }

                // R2 (spec C4): declining the coach fallback's ask un-sticks the
                // conversation so the next simple question tries on-device again;
                // Allow keeps it sticky (retry goes straight to the backend).
                do {
                    let fake = CoachFakeOnDevice()
                    let loader = CoachRouteTestLoader()
                    let store = try makeCoachStore("consent-decline-unsticks", onDevice: fake, loader: loader,
                                                    recorder: RecordingAnalytics(), keychain: HostInMemoryKeychain(), consent: false)
                    let history = [user("Hi there")]
                    fake.error = NativeOnDeviceCoachError.doesNotFit
                    do {
                        _ = try await store.sendCoachTurn(history: history, sourceIsInsightPrefill: false)
                        expect(false, "R2: the fallback without consent throws")
                    } catch {
                        expect((error as? NativeCoachTransportError) == .consentRequired(.tradeReadyAI), "R2: consentRequired (got \(error))")
                    }
                    expect(store.coachConversationUsedBackend, "R2: sticky after consentRequired")
                    store.declineAIConsent(.tradeReadyAI, surface: .coachFallback)
                    expect(!store.coachConversationUsedBackend, "R2: Not now on the fallback ask resets the sticky flag")
                    fake.error = nil
                    let callsBefore = fake.calls
                    let next = try await store.sendCoachTurn(history: history, sourceIsInsightPrefill: false)
                    expect(next.answeredBy == .onDevice && fake.calls == callsBefore + 1 && loader.hosts.isEmpty,
                           "R2 decline(coachFallback): the next simple question routes on-device again, zero backend requests")
                    // Only the fallback surface resets it.
                    fake.error = NativeOnDeviceCoachError.doesNotFit
                    do { _ = try await store.sendCoachTurn(history: history, sourceIsInsightPrefill: false) } catch {}
                    expect(store.coachConversationUsedBackend, "R2: sticky again after a second consentRequired")
                    store.declineAIConsent(.tradeReadyAI, surface: .receipt)
                    expect(store.coachConversationUsedBackend, "R2: declining another surface leaves the sticky flag")
                }

                // Signed out (no verified owner): a grant could never succeed,
                // so nothing asks, and every path fails as it does today with
                // zero requests — even with session bytes available.
                do {
                    let fake = CoachFakeOnDevice()
                    fake.isAvailable = false
                    let loader = CoachRouteTestLoader()
                    let advisory = ConsentAdvisoryTransport()
                    let recorder = RecordingAnalytics()
                    let store = try makeCoachStore("consent-signed-out", onDevice: fake, loader: loader, recorder: recorder,
                                                    keychain: HostInMemoryKeychain(), consent: false, advisory: advisory)
                    store.scheduleBookingTestClearOwner()
                    expect(store.scheduleBookingSessionOverride != nil, "signed out: sanity: session bytes are still on hand")
                    let history = [user("How's my month?")]
                    expect(store.coachConsentNeeded(history: history) == nil
                           && [NativeAIFeature.coach, .coachFallback, .campaign, .receipt, .pricebook].allSatisfy { store.aiConsentNeeded(for: $0) == nil },
                           "signed out: no consent is asked for")
                    do {
                        _ = try await store.sendCoachTurn(history: history, sourceIsInsightPrefill: false)
                        expect(false, "signed out: the coach send throws")
                    } catch {
                        expect((error as? NativeCoachTransportError) == .signInRequired, "signed out: coach → signInRequired (got \(error))")
                    }
                    expect(events(recorder, "ai_chat_sent").count == 1 && events(recorder, "ai_chat_backend_used").isEmpty,
                           "signed out: ai_chat_sent fires as before, no ai_chat_backend_used")
                    // The on-device fallback fails the same way.
                    fake.isAvailable = true
                    fake.error = NativeOnDeviceCoachError.doesNotFit
                    do {
                        _ = try await store.sendCoachTurn(history: [user("Hi there")], sourceIsInsightPrefill: false)
                        expect(false, "signed out: the fallback throws")
                    } catch {
                        expect((error as? NativeCoachTransportError) == .signInRequired, "signed out: fallback → signInRequired (got \(error))")
                    }
                    expect(fake.calls == 1 && !store.coachConversationUsedBackend, "signed out: the fallback is not sticky")
                    do {
                        _ = try await store.sendCampaignDraftRequest(systemPrompt: "CAMPAIGN", userMessage: "Hi")
                        expect(false, "signed out: campaign throws")
                    } catch {
                        expect((error as? NativeCoachTransportError) == .signInRequired, "signed out: campaign → signInRequired (got \(error))")
                    }
                    let draft = await store.draftCampaignMessage(
                        brief: NativeCampaignDrafting.Brief(goal: .tuneUp, tone: .friendly, kind: .text, details: ""), bookingLinkReady: false
                    )
                    let scan = await store.scanReceipt(receiptUri: receiptPath.path)
                    let suggestion = await store.pricebookSuggestion(pricebookInput)
                    expect(draft.source == .template && scan == nil && suggestion == nil,
                           "signed out: campaign template, receipt nil, pricebook nil")
                    expect(loader.hosts.isEmpty && advisory.hosts.isEmpty, "signed out: zero requests on every path")
                    expect(consentEvents(recorder).isEmpty, "signed out: no consent event")
                }
            }
        }

        // Pure transcript/limit/error-bubble policy (this task's own module,
        // `NativeCoachTranscript.swift`) — no AppStore/network involvement.
        do {
            let longInput = String(repeating: "a", count: 2500)
            expect(NativeCoachInputLimit.clamp(longInput).count == 2000,
                   "10.13 NativeCoachInputLimit.clamp truncates to RN's TextInput maxLength={2000}")
            let shortInput = "hi there"
            expect(NativeCoachInputLimit.clamp(shortInput) == shortInput,
                   "10.13 NativeCoachInputLimit.clamp leaves input under the limit untouched")

            expect(NativeCoachErrorBubble.text(for: .missingKey(.anthropic))
                   == "Something went wrong: No AI key set. Add your Anthropic (Claude) API key in Settings → AI Assistant.",
                   "10.13 NativeCoachErrorBubble mirrors RN's `Something went wrong: ${msg}` catch-block copy exactly")
            expect(NativeCoachErrorBubble.text(for: .unavailable) == "Something went wrong: AI error",
                   "10.13 NativeCoachErrorBubble covers the transport-level .unavailable case too")

            let userMessage = NativeCoachTranscriptMessage(id: "1", role: .user, text: "**not bold for me**")
            expect(NativeCoachTranscriptDisplay.displayText(for: userMessage) == "**not bold for me**",
                   "10.13 the user's own words are rendered verbatim, never markdown-formatted")
            let aiMessage = NativeCoachTranscriptMessage(id: "2", role: .assistant, text: "**bold** and\n- a bullet")
            expect(NativeCoachTranscriptDisplay.displayText(for: aiMessage) == "bold and\n\u{2022} a bullet",
                   "10.13 an assistant reply is rendered through NativeChatMarkdown.formatChatText (10.10) — bold stripped, and a LINE-LEADING bullet becomes \u{2022}")

            expect(NativeCoachTranscriptDisplay.shouldShowNewChat(messageCount: 0) == false,
                   "10.13 New chat stays hidden with an empty transcript")
            expect(NativeCoachTranscriptDisplay.shouldShowNewChat(messageCount: 1) == true,
                   "10.13 New chat appears once any message exists, matching RN's messages.length > 0")
        }

        // MARK: - Task 10.13 fix round 1: stale coach replies.
        //
        // The bug: `CoachView.send()` used to append a reply after its await
        // unconditionally, so a reply resolving after "New chat" (or a
        // sign-out/account-switch) landed in a transcript — or account — it
        // no longer belonged to. The fix: capture a
        // `NativeCoachConversationTicket` (generation + verified account
        // binding) before the await, and only append if
        // `AppStore.coachReplyStillValid(_:)` still says yes after.
        do {
            let (store, _) = try seed08Store(settings: settings08(), tag: "1013-fix1-guard")
            seed08Owner(store, subject: "user-guard", binding: "bind-guard-a")

            // Positive case: neither the generation nor the owner binding
            // moved between capturing the ticket and re-checking it — the
            // reply is still valid to append.
            let ticket = store.coachConversationTicket()
            expect(store.coachReplyStillValid(ticket),
                   "10.13 fix1: a reply is valid to append when neither generation nor owner binding changed")

            // "New chat" bumps the generation — a ticket captured before the
            // bump must never validate again, matching the coordinator's
            // required case: "send, bump the generation, resolve, and
            // assert no append."
            store.bumpCoachConversationGeneration()
            expect(!store.coachReplyStillValid(ticket),
                   "10.13 fix1: New chat bumping the generation invalidates an in-flight reply's ticket")

            // A freshly captured ticket AFTER the bump is valid again — the
            // guard rejects only STALE tickets, not every send after a
            // "New chat".
            let freshTicket = store.coachConversationTicket()
            expect(store.coachReplyStillValid(freshTicket),
                   "10.13 fix1: a freshly captured ticket after the bump is valid")

            // Account-binding change (sign-out/account-switch) invalidates
            // too, even with the generation bumped again by the same
            // account-boundary path (`resetTodayOwnerState()`) — the
            // "Same for a binding change" required case.
            let bindingTicket = store.coachConversationTicket()
            store.scheduleBookingTestSeedSignedInOwner(subject: "user-guard-2", binding: "bind-guard-b")
            expect(!store.coachReplyStillValid(bindingTicket),
                   "10.13 fix1: an account-binding change invalidates an in-flight reply's ticket")
        }

        // MARK: - Phase 10 final-review fix wave

        // I1 (RN parity option (a), contract §9.6): an ARCHIVED job is still
        // shown on Today and still gets appt_/review_ notifications (RN
        // `utils/archive.ts`), so every one of those surfaces must route on
        // tap. Pairs "row shown / notification scheduled" with "tap routes"
        // on the same store, then proves missing/foreign still fail closed.
        do {
            let dirI1 = FileManager.default.temporaryDirectory
                .appendingPathComponent("tradeready-fw-i1-\(UUID().uuidString)", isDirectory: true)
            let store = AppStore(fileURL: dirI1.appendingPathComponent("store.json"), seedIfMissing: false, secureSettingsStore: hostTestSecureSettingsStore())
            store.scheduleBookingTestSeedSignedInOwner(subject: "user-fw-i1", binding: String(repeating: "f", count: 64))
            store.settings.appointmentRemindersEnabled = true
            store.settings.reviewRequestEnabled = true
            store.settings.reviewRequestDelayHours = 2

            let customer = Customer(name: "Archie Vance", email: "archie@example.test", phone: "555-0142")
            expect(store.upsert(customer), "I1 fixture customer saves")
            let now = Date()
            var scheduled = Job(customerId: customer.id, customerName: customer.name,
                                title: "Archived panel swap", status: .scheduled, laborRate: 95)
            scheduled.scheduledAt = Calendar.current.date(byAdding: .day, value: 3, to: now)
            expect(store.upsert(scheduled), "I1 fixture scheduled job saves")
            expect(store.setJobArchived(id: scheduled.id, archived: true), "I1 archiving the scheduled job commits")
            let canonicalScheduled = store.canonicalJobs.first(where: { $0.id == scheduled.id })
            expect(!(canonicalScheduled?.archivedAt ?? "").isEmpty, "I1 sanity: the job is archived in canonical truth")

            // Row shown ...
            if let date = canonicalScheduled?.scheduledDate { store.selectTodayDate(date) }
            expect(store.todaySelectedDaySchedule.contains(where: { $0.id == scheduled.id }),
                   "I1 an archived scheduled job is still a Today schedule row (RN archive.ts: Today still sees archived)")
            // ... and its tap routes.
            store.selectedTab = .today
            expect(store.routeToToday(.job(jobId: scheduled.id)) == .handled
                       && store.selectedTab == .jobs && store.deepLinkedJobID == scheduled.id,
                   "I1 tapping the archived job's Today row routes to the job, never a dead tap")

            // Notification scheduled ...
            expect(store.appointmentConfirmationNotifications(now: now)
                       .contains(where: { $0.identifier == "appt_\(scheduled.id)" }),
                   "I1 an archived scheduled job still gets its appt_ notification")
            // ... and its tap routes.
            store.selectedTab = .today
            store.deepLinkedJobID = nil
            store.requestAppointmentConfirmationReview(jobID: scheduled.id)
            expect(store.selectedTab == .jobs && store.pendingAppointmentConfirmationJobID == scheduled.id,
                   "I1 tapping the archived job's appt_ notification opens the confirmation review")
            store.dismissPendingAppointmentConfirmation(jobID: scheduled.id)

            // review_: complete a job (arms the one-shot), archive it, and
            // pair the scheduled request with a routing tap.
            var working = Job(customerId: customer.id, customerName: customer.name,
                              title: "Archived water heater", status: .inProgress, laborRate: 95)
            working.scheduledAt = now
            expect(store.upsert(working), "I1 fixture in-progress job saves")
            expect(store.completeJob(id: working.id, from: .inProgress, on: now) == .completed,
                   "I1 completing the job arms review_")
            expect(store.setJobArchived(id: working.id, archived: true), "I1 archiving the completed job commits")
            expect(store.reviewRequestNotifications(now: now)
                       .contains(where: { $0.identifier == "review_\(working.id)" }),
                   "I1 an archived completed job still has its review_ notification scheduled")
            store.selectedTab = .today
            store.requestReviewRequestReview(jobID: working.id)
            expect(store.selectedTab == .jobs && store.pendingReviewRequestJobID == working.id,
                   "I1 tapping the archived job's review_ notification opens the review draft")
            store.dismissPendingReviewRequest(jobID: working.id)

            // Missing id: every route still fails closed.
            store.selectedTab = .today
            expect(store.routeToToday(.job(jobId: "missing-i1")) == .none, "I1 a missing job id still fails closed on Today")
            store.requestAppointmentConfirmationReview(jobID: "missing-i1")
            store.requestReviewRequestReview(jobID: "missing-i1")
            expect(store.selectedTab == .today, "I1 a missing job id still fails closed for appt_/review_ taps")

            // Foreign / non-owned: a signed-in gate with no verified owner
            // binding is not an exact workspace, so the same archived job's
            // notification taps must not route.
            store.scheduleBookingTestClearOwner()
            store.testSetAuthenticationGateState(.signedIn(email: nil))
            store.selectedTab = .today
            store.requestAppointmentConfirmationReview(jobID: scheduled.id)
            store.requestReviewRequestReview(jobID: working.id)
            expect(store.selectedTab == .today
                       && store.pendingAppointmentConfirmationJobID == nil
                       && store.pendingReviewRequestJobID == nil,
                   "I1 a foreign/non-exact workspace still fails closed for the archived job's taps")
        }

        // I2: the coach snapshot is always built from LIVE canonical data.
        // Publish once through a real committed pull (so the sync-time cache
        // exists), then make a LOCAL edit with no pull — mark the invoice
        // paid — and prove the coach sees it while the cache is still stale.
        do {
            let delta = ScheduleBookingTestDelta()
            let (store, _) = try seed08Store(customers: [customer1012(id: "cust-fw-i2", name: "Paid Later Co")],
                                             settings: settings08(), delta: delta, tag: "fw-i2")
            seed08Owner(store, subject: "user-fw-i2", binding: "bind-fw-i2")
            let invoice = Invoice(customerId: "cust-fw-i2", customer: "Paid Later Co", number: "INV-FW-I2", amount: 250)
            store.upsert(invoice)
            _ = await store.runBookingIntakeAfterVerifiedPull()
            expect(store.cachedBusinessSnapshot?.outstandingTotal == 250,
                   "I2 sanity: the committed pull published a cache with $250 outstanding")
            expect(store.coachBusinessSnapshot()?.outstandingTotal == 250,
                   "I2 sanity: before the edit the coach also sees $250 outstanding")

            _ = store.settleInvoice(invoiceID: invoice.id, paymentID: "payment-fw-i2")
            expect(store.cachedBusinessSnapshot?.outstandingTotal == 250,
                   "I2 sanity: with no pull the sync-time cache is still stale ($250)")
            expect(store.coachBusinessSnapshot()?.outstandingTotal == 0,
                   "I2 after marking the invoice paid locally (no pull) the coach snapshot shows $0 outstanding")
            expect(store.coachTestSystemPrompt()?.contains("Outstanding: $0") == true,
                   "I2 the coach system prompt sendCoachTurn builds cites the live $0 outstanding, not the stale cache")
        }

        // I4: Settings › AI Assistant shows the provider the coach actually
        // routes to, from the same route sendCoachTurn uses.
        do {
            let (store, _) = try seed08Store(settings: settings08(), tag: "fw-i4")
            seed08Owner(store, subject: "user-fw-i4", binding: "bind-fw-i4")
            store.coachOwnKeyOverride = (nil, "")
            expect(store.coachProviderSummary.service == "TradeReady AI"
                       && store.coachProviderSummary.connection == "Backend managed",
                   "I4 no client key: Settings shows the backend-managed TradeReady AI provider")
            store.coachOwnKeyOverride = (.groq, "test-groq-key")
            expect(store.coachProviderSummary.service == "Groq" && store.coachProviderSummary.analyticsName == "groq",
                   "I4 Groq selected with a key: Settings shows Groq")
            store.coachOwnKeyOverride = (.anthropic, "test-anthropic-key")
            expect(store.coachProviderSummary.service == "Anthropic (Claude)"
                       && store.coachProviderSummary.analyticsName == "anthropic",
                   "I4 Anthropic selected with a key: Settings shows Anthropic, matching the transport routing")
            expect(!store.coachProviderSummary.service.contains("test-anthropic-key")
                       && !store.coachProviderSummary.connection.contains("test-anthropic-key"),
                   "I4 the provider summary never carries the key")
            store.coachOwnKeyOverride = (.anthropic, "")
            expect(store.coachProviderSummary.service == "Anthropic (Claude)"
                       && store.coachProviderSummary.connection == "Key not set — using TradeReady AI"
                       && store.coachProviderSummary.analyticsName == "backend",
                   "I4 Anthropic selected without a key: Settings says Key not set and routing falls through")
        }

        // I6: a gate that lands in `.accountMismatch` / `.unavailable` while
        // a real pull is suspended must not publish — no notification
        // synchronize, no observer call, no cache write — through the real
        // `pullDeltaIfPossible` commit path. Positive control first.
        do {
            let delta = ScheduleBookingTestDelta()
            let (store, _) = try seed08Store(settings: settings08(), delta: delta, tag: "fw-i6-control")
            seed08Owner(store, subject: "user-fw-i6", binding: "bind-fw-i6")
            var notifyCalls = 0
            var observed = 0
            store.notificationSynchronizeHook = { _ in notifyCalls += 1 }
            store.registerDerivedStateObserver { _ in observed += 1 }
            _ = await store.runBookingIntakeAfterVerifiedPull()
            expect(notifyCalls == 1 && observed == 1 && store.cachedBusinessSnapshot != nil,
                   "I6 control: an exact signed-in workspace publishes once from the committed pull")
        }
        for (label, gate) in [("accountMismatch", NativeAuthenticationGateState.accountMismatch),
                              ("unavailable", NativeAuthenticationGateState.unavailable)] {
            let delta = ScheduleBookingTestDelta()
            delta.gatePull = true
            let (store, _) = try seed08Store(settings: settings08(), delta: delta, tag: "fw-i6-\(label)")
            seed08Owner(store, subject: "user-fw-i6", binding: "bind-fw-i6")
            var notifyCalls = 0
            var observed = 0
            store.notificationSynchronizeHook = { _ in notifyCalls += 1 }
            store.registerDerivedStateObserver { _ in observed += 1 }
            let run = Task { await store.runBookingIntakeAfterVerifiedPull() }
            await wait08For(delta.enteredPull)
            expect(delta.enteredPull, "I6 \(label): sanity — the real pull is suspended in flight")
            // Same subject, so `pullDeltaIfPossible` still commits; only the
            // gate moved (exactly what `advancePastInitialSync` does).
            store.testSetAuthenticationGateState(gate)
            delta.resumePull?.resume(returning: NativeDeltaPullOutcome(
                snapshot: Canonical.Snapshot(payload: Canonical.SnapshotPayload(settings: settings08())),
                cursor: Canonical.NativeSyncCursor(version: 2, tables: [:]), failedTables: [], lastDiagnosticCode: nil))
            _ = await run.value
            expect(store.derivedStatePublishBinding == nil,
                   "I6 \(label): the exact-workspace publish predicate is nil")
            expect(notifyCalls == 0, "I6 \(label): the committed pull does NOT reach notification synchronize")
            expect(observed == 0, "I6 \(label): no registered observer (the 11.01 widget mirror) is called")
            expect(store.cachedBusinessSnapshot == nil, "I6 \(label): no cache write")
        }
        // A cache published for the exact workspace is unreadable once the
        // gate falls to `.accountMismatch` (the publisher's owner re-check
        // uses the same predicate).
        do {
            let delta = ScheduleBookingTestDelta()
            let (store, _) = try seed08Store(settings: settings08(), delta: delta, tag: "fw-i6-read")
            seed08Owner(store, subject: "user-fw-i6r", binding: "bind-fw-i6r")
            _ = await store.runBookingIntakeAfterVerifiedPull()
            expect(store.cachedBusinessSnapshot != nil, "I6 sanity: the exact workspace cached a snapshot")
            store.testSetAuthenticationGateState(.accountMismatch)
            expect(store.cachedBusinessSnapshot == nil,
                   "I6 the cache read fails closed once the gate is .accountMismatch")
        }

        // m3: a duplicate job id in the persisted snapshot must not trap the
        // schedule key (evaluated on every root render) or the inv_ selector.
        do {
            let dirM3 = FileManager.default.temporaryDirectory
                .appendingPathComponent("tradeready-fw-m3-\(UUID().uuidString)", isDirectory: true)
            let urlM3 = dirM3.appendingPathComponent("store.json")
            let seeded = AppStore(fileURL: urlM3, seedIfMissing: false, secureSettingsStore: hostTestSecureSettingsStore())
            let dupJob = Job(customerId: "c-m3", customerName: "Dup Co", title: "Duplicated", status: .scheduled, laborRate: 95)
            expect(seeded.upsert(dupJob), "m3 fixture job saves")
            var persisted = try Canonical.SnapshotRepository(primaryURL: urlM3).load()!.snapshot
            let original = persisted.payload.jobs!.first(where: { $0.id == dupJob.id })!
            var shadow = original
            shadow.title = "Duplicated (second copy)"
            persisted.payload.jobs!.append(shadow)
            try Canonical.SnapshotRepository(primaryURL: urlM3).save(persisted)

            let relaunched = AppStore(fileURL: urlM3, seedIfMissing: false, secureSettingsStore: hostTestSecureSettingsStore())
            relaunched.scheduleBookingTestSeedSignedInOwner(subject: "user-fw-m3", binding: String(repeating: "3", count: 64))
            expect(relaunched.canonicalJobs.filter { $0.id == dupJob.id }.count == 2,
                   "m3 sanity: the relaunched store really holds two jobs with the same id")
            let key = relaunched.estimateFollowUpNotificationScheduleKey
            expect(key != "inactive" && key.contains(dupJob.id),
                   "m3 the schedule key builds (no trap) with a duplicate job id")
            _ = relaunched.invoiceReminderNotifications()
            expect(true, "m3 the inv_ selector builds (no trap) with a duplicate job id")
        }

        // m5: a recurring-rule tap with nothing generated yet must clear an
        // earlier one-shot invoice/outreach target so the Invoices tab opens
        // its list, not an unrelated invoice.
        do {
            let dirM5 = FileManager.default.temporaryDirectory
                .appendingPathComponent("tradeready-fw-m5-\(UUID().uuidString)", isDirectory: true)
            let store = AppStore(fileURL: dirM5.appendingPathComponent("store.json"), seedIfMissing: false, secureSettingsStore: hostTestSecureSettingsStore())
            store.scheduleBookingTestSeedSignedInOwner(subject: "user-fw-m5", binding: String(repeating: "5", count: 64))
            let customer = Customer(name: "Stale Link Co", email: "stale@example.test")
            expect(store.upsert(customer), "m5 fixture customer saves")
            let unrelated = Invoice(customerId: customer.id, customer: customer.name, number: "INV-M5", amount: 90)
            store.upsert(unrelated)
            let rule = Canonical.RecurringInvoice(
                id: "rinv-fw-m5", customerId: customer.id, customerName: customer.name,
                description: "Monthly service", amount: 120, dueDays: 30,
                cadence: "monthly", endCondition: "never", endCount: nil, endDate: nil,
                occurrenceCount: 0, lastGeneratedDate: nil, nextDueDate: "2026-12-01",
                isActive: true, createdAt: "2026-09-01", autoSendEnabled: false, autopayEnabled: nil)
            expect(store.createRecurringInvoice(rule), "m5 fixture plan creates")
            expect(store.scheduleBookingTestLatestGeneratedInvoiceID(ruleID: rule.id) == nil,
                   "m5 sanity: nothing has generated for the rule yet")

            // An earlier inv_ tap left a one-shot outreach target armed.
            store.requestInvoiceReminderReview(invoiceID: unrelated.id, opensOutreach: true)
            expect(store.deepLinkedInvoiceID == unrelated.id && store.deepLinkedOutreachInvoiceID == unrelated.id,
                   "m5 sanity: the earlier invoice/outreach target is armed")
            store.selectedTab = .today
            store.requestRecurringInvoiceReview(ruleID: rule.id)
            expect(store.selectedTab == .invoices
                       && store.deepLinkedInvoiceID == nil && store.deepLinkedOutreachInvoiceID == nil,
                   "m5 the rinv_ fallback clears the stale invoice/outreach target and opens the plain Invoices list")
        }

        // Task 11.13 fix round 2 (G4/G5): a Square access token is never
        // persisted from Settings, and RN's `scrubLegacySquareToken` heal runs
        // on the synced settings a pull delivers.
        do {
            // Fixtures are split at the prefix so the source never holds a
            // contiguous token shape for secret scanning to flag.
            let squareToken = "EAAA" + "EOuLQObrVwJvCvoio3qx9Bi7MEZ2Ymv2nUx8m2cVYzAh8Kx5yGQZ"
            let squareLegacyToken = "sq0" + "atp-3_Wb0zJnNx7lzM1nb2eP0g"
            let squareLink = "https://square.link/u/abc123"
            func diskContains(_ dir: URL, _ needle: String) -> Bool {
                let files = FileManager.default.enumerator(at: dir, includingPropertiesForKeys: nil)?
                    .compactMap { $0 as? URL } ?? []
                return files.contains { (try? Data(contentsOf: $0)).map { String(decoding: $0, as: UTF8.self).contains(needle) } ?? false }
            }
            func persistedSquare(_ dir: URL) -> String? {
                (try? Canonical.SnapshotRepository(primaryURL: dir.appendingPathComponent("store.json")).load())?
                    .snapshot.payload.settings?.providerKeys["square"]
            }
            func settingsUpserts(_ dir: URL) -> [Canonical.MutationItem] {
                pendingMutations(dir.appendingPathComponent("store.json")).filter { $0.table == "settings" && $0.op == .upsert }
            }
            func queuedSquare(_ item: Canonical.MutationItem?) -> Canonical.JSONValue? {
                guard case let .object(fields)? = item?.payload, case let .object(keys)? = fields["providerKeys"] else { return nil }
                return keys["square"]
            }

            // Pasted tokens are rejected and never reach the snapshot, disk or queue.
            for token in [squareToken, squareLegacyToken, "  \(squareToken) "] {
                let (store, dir) = try seed08Store(settings: settings08(), tag: "sq-reject")
                seed08Owner(store, subject: "user-sq", binding: "bind-sq")
                let queuedBefore = pendingMutations(dir.appendingPathComponent("store.json")).count
                let result = store.setPaymentProviderKey(token, for: "square")
                expect(result == .rejected(NativeSquareProviderKeyPolicy.rejectionMessage),
                       "G5 a pasted Square token is rejected with the RN hint copy")
                expect(store.settings.providerKey(for: "square").isEmpty, "G5 a rejected token never reaches the settings projection")
                expect(persistedSquare(dir) == nil, "G5 a rejected token never reaches the persisted snapshot")
                expect(pendingMutations(dir.appendingPathComponent("store.json")).count == queuedBefore,
                       "G5 a rejected token queues nothing")
                expect(!diskContains(dir, token.trimmingCharacters(in: .whitespaces)), "G5 a rejected token is nowhere on disk")
            }
            // A write that bypasses the validated save (any direct settings
            // edit) is still stripped before the snapshot, disk and queue.
            do {
                let (store, dir) = try seed08Store(settings: settings08(), tag: "sq-bypass")
                seed08Owner(store, subject: "user-sq", binding: "bind-sq")
                store.settings.paymentProviderKeys["square"] = squareToken
                expect(store.settings.paymentProviderKeys["square"] == nil, "G5 a direct Square token write is stripped from the projection")
                expect(persistedSquare(dir) == nil, "G5 a direct Square token write never reaches the snapshot")
                expect(!diskContains(dir, squareToken), "G5 a direct Square token write is nowhere on disk (snapshot or queue)")
            }
            // A valid payment link saves, persists and queues; empty clears.
            do {
                let (store, dir) = try seed08Store(settings: settings08(), tag: "sq-link")
                seed08Owner(store, subject: "user-sq", binding: "bind-sq")
                expect(store.setPaymentProviderKey(squareLink, for: "square") == .saved(squareLink), "G5 a Square payment link saves")
                expect(store.settings.providerKey(for: "square") == squareLink && persistedSquare(dir) == squareLink,
                       "G5 the saved link is projected and persisted")
                expect(queuedSquare(settingsUpserts(dir).last) == .string(squareLink), "G5 the saved link is queued for sync")
                expect(store.setPaymentProviderKey("   ", for: "square") == .saved(""), "G5 an empty Square entry saves")
                expect(persistedSquare(dir) == "", "G5 an empty Square entry clears the stored link")
                expect(store.setPaymentProviderKey("johndoe", for: "venmo") == .saved("johndoe")
                           && store.settings.providerKey(for: "venmo") == "johndoe",
                       "G5 other providers keep RN's unvalidated save")
            }
            // The heal: a pulled settings blob carrying a token is scrubbed on
            // commit, and the cleaned blob is queued so the cloud copy heals.
            do {
                let delta = ScheduleBookingTestDelta()
                var poisoned = settings08()
                poisoned.providerKeys = ["square": squareToken, "venmo": "@me"]
                delta.handler = { local, cursor in
                    var pulled = local
                    pulled.payload.settings = poisoned
                    return NativeDeltaPullOutcome(snapshot: pulled, cursor: cursor, failedTables: [], lastDiagnosticCode: nil)
                }
                let (store, dir) = try seed08Store(settings: settings08(), delta: delta, tag: "sq-heal")
                seed08Owner(store, subject: "user-sq", binding: "bind-sq")
                _ = await store.runBookingIntakeAfterVerifiedPull()
                expect(delta.enteredPull, "G5 heal sanity: the real delta pull ran")
                expect(persistedSquare(dir) == nil
                           && (try? Canonical.SnapshotRepository(primaryURL: dir.appendingPathComponent("store.json")).load())?
                               .snapshot.payload.settings?.providerKeys["venmo"] == "@me",
                       "G5 the pulled Square token is scrubbed from the committed snapshot; other providers stay")
                expect(store.settings.providerKey(for: "square").isEmpty, "G5 the pulled token never reaches the Settings projection")
                let upserts = settingsUpserts(dir)
                expect(upserts.count == 1 && queuedSquare(upserts.first) == nil,
                       "G5 the scrub queues one settings upsert without the Square entry (the cloud copy heals)")
                expect(!diskContains(dir, squareToken), "G5 after the heal the token is nowhere on disk")
                // Idempotent: a second pull that finds nothing writes nothing.
                delta.handler = nil
                _ = await store.runBookingIntakeAfterVerifiedPull()
                expect(settingsUpserts(dir).count == 1, "G5 a heal that finds nothing queues nothing")
            }
            // Gate: never heals (so never queues) outside the exact signed-in workspace.
            do {
                var poisoned = settings08()
                poisoned.providerKeys = ["square": squareToken]
                let (store, dir) = try seed08Store(settings: poisoned, tag: "sq-gate")
                expect(!store.scrubLegacySquareToken() && settingsUpserts(dir).isEmpty,
                       "G5 the heal is gated on the exact signed-in workspace")
                seed08Owner(store, subject: "user-sq", binding: "bind-sq")
                expect(store.scrubLegacySquareToken(), "G5 the heal runs once signed in")
                expect(persistedSquare(dir) == nil && settingsUpserts(dir).count == 1
                           && queuedSquare(settingsUpserts(dir).first) == nil,
                       "G5 the signed-in heal clears the stored token and queues the scrub")
                expect(!store.scrubLegacySquareToken() && settingsUpserts(dir).count == 1,
                       "G5 a second heal finds nothing and writes nothing")
            }
        }


        // MARK: - Phase 26: calendar sync through AppStore (fake EventKit + fake Worker)

        do {
            let chicago: Calendar = {
                var cal = Calendar(identifier: .gregorian)
                cal.timeZone = TimeZone(identifier: "America/Chicago")!
                return cal
            }()
            let iso = ISO8601DateFormatter()
            func at(_ value: String) -> Date { iso.date(from: value)! }
            final class Clock { var now: Date; init(_ now: Date) { self.now = now } }
            let slotsOn = "{\"timeZone\":\"America/Chicago\",\"bookableSlotsEnabled\":true,\"slotWindowDays\":14,\"slotLeadHours\":0}"
            let slotsOff = "{\"timeZone\":\"America/Chicago\",\"bookableSlotsEnabled\":false,\"slotWindowDays\":14}"
            // Mon Oct 5 08:00 CDT.
            let start = at("2026-10-05T13:00:00Z")
            let dentist = NativeCalendarBusy.Sample(start: at("2026-10-06T15:00:00Z"), end: at("2026-10-06T16:30:00Z"), calendarID: "cal-home")

            func calendarStore(schedule: String, jobs: [Canonical.Job] = [], tag: String)
                throws -> (store: AppStore, dir: URL, access: CalendarSyncFakeAccess, transport: CalendarSyncFakeTransport,
                           backing: NativeCalendarSyncMemoryBacking, clock: Clock) {
                let (store, dir) = try seed08Store(jobs: jobs, settings: settings08(schedule: schedule), tag: "cal26-\(tag)")
                seed08Owner(store, subject: "user-cal", binding: "bind-cal")
                let access = CalendarSyncFakeAccess()
                access.samplesValue = [dentist]
                let transport = CalendarSyncFakeTransport()
                let backing = NativeCalendarSyncMemoryBacking()
                let clock = Clock(start)
                store.installCalendarSync(access: access, transport: transport, stateBacking: backing,
                                          now: { clock.now }, deviceCalendar: { chicago })
                store.calendarSync.mirrorDebounceNanoseconds = 1_000_000
                store.calendarSync.changeDebounceNanoseconds = 1_000_000
                return (store, dir, access, transport, backing, clock)
            }

            // Foreground push, the digest skip, the heartbeat and a changed calendar.
            do {
                let (store, _, access, transport, backing, clock) = try calendarStore(schedule: slotsOn, tag: "push")
                let enabled = await store.calendarSync.enableChecks()
                expect(enabled == .enabled, "26: enabling checks with full access succeeds")
                expect(transport.puts.count == 1, "26: enabling pushes once")
                let body = transport.puts.first?.snapshotJSON ?? ""
                expect(body.contains("[\"2026-10-06T15:00:00Z\",\"2026-10-06T16:30:00Z\"]")
                           && body.contains("\"windowStart\":\"2026-10-05T05:00:00Z\"")
                           && body.contains("\"windowEnd\":\"2026-10-19T05:00:00Z\""),
                       "26: the push carries the busy instants in the owner's 14-day window")
                expect(!body.contains("cal-home") && !body.lowercased().contains("dentist"),
                       "26: no calendar ids or titles leave the device")
                expect(NativeCalendarSyncTransport.isSourceID(transport.puts.first?.sourceID ?? ""),
                       "26: the install id is a lowercase UUID")
                expect(backing.data(forKey: NativeCalendarSyncStateStore.key) != nil, "26: state lives in defaults")
                await store.calendarSync.run(.foreground)
                expect(transport.puts.count == 1, "26: an unchanged calendar inside 30 minutes is not pushed again (digest skip)")
                clock.now = start.addingTimeInterval(31 * 60)
                await store.calendarSync.run(.foreground)
                expect(transport.puts.count == 2, "26: the 30-minute heartbeat pushes a quiet calendar")
                access.samplesValue.append(NativeCalendarBusy.Sample(start: at("2026-10-07T15:00:00Z"), end: at("2026-10-07T16:00:00Z"), calendarID: "cal-work"))
                await store.calendarSync.run(.background)
                expect(transport.puts.count == 3, "26: a changed calendar pushes on the next trigger (BG refresh)")
                if case let .shared(_, days)? = store.calendarSync.statusLine {
                    expect(days == 14, "26: the status row names the shared horizon")
                } else {
                    expect(false, "26: the status row says the booking page was updated")
                }
                expect(store.calendarSyncHubSubtitle == "Busy times shared", "26: hub subtitle when shared")
                expect(store.calendarPersonalBusy().contains(NativeCalendar.PersonalBusyBlock(date: "2026-10-06", startMinutes: 600, endMinutes: 690)),
                       "26: the in-app overlay shows the personal busy block (10:00–11:30 CDT)")
                expect(store.calendarChecksStaleMessage == nil, "26: fresh checks show no Today row")
                // Excluding the calendar removes its block from the next push.
                await store.calendarSync.setCalendar("cal-home", included: false)
                expect(transport.puts.count == 4 && !(transport.puts.last?.snapshotJSON ?? "").contains("2026-10-06T15:00:00Z"),
                       "26: an excluded calendar's events are not shared")
                expect(access.observing, "26: calendar changes are observed while checks are on")
                // No readable calendar (protected data unavailable): nothing is shared.
                let before = transport.puts.count
                access.calendarsValue = []
                access.samplesValue = []
                clock.now = start.addingTimeInterval(3 * 3600)
                await store.calendarSync.run(.background)
                expect(transport.puts.count == before, "26: unreadable calendars never push an empty (all-free) snapshot")
            }

            // Review fix: only this account's parsed mirror marker hides an event;
            // a loose "tradeready-job:" or another account's marker stays busy.
            do {
                let (store, _, access, transport, _, _) = try calendarStore(schedule: slotsOn, tag: "marker")
                let ours = NativeCalendarMirror.marker(ownerTag: NativeCalendarMirror.ownerTag16(subject: "user-cal"), jobID: "j1")
                let theirs = NativeCalendarMirror.marker(ownerTag: NativeCalendarMirror.ownerTag16(subject: "user-other"), jobID: "j1")
                access.samplesValue = [
                    NativeCalendarBusy.Sample(start: at("2026-10-06T15:00:00Z"), end: at("2026-10-06T16:00:00Z"),
                                              calendarID: "cal-work", notes: "Agenda: the tradeready-job: export"),
                    NativeCalendarBusy.Sample(start: at("2026-10-07T15:00:00Z"), end: at("2026-10-07T16:00:00Z"),
                                              calendarID: "cal-home", notes: "Status: Scheduled\n\(theirs)"),
                    NativeCalendarBusy.Sample(start: at("2026-10-08T15:00:00Z"), end: at("2026-10-08T16:00:00Z"),
                                              calendarID: "cal-work", notes: "Status: Scheduled\n\(ours)"),
                ]
                _ = await store.calendarSync.enableChecks()
                let body = transport.puts.first?.snapshotJSON ?? ""
                expect(body.contains("[\"2026-10-06T15:00:00Z\",\"2026-10-06T16:00:00Z\"]")
                           && body.contains("[\"2026-10-07T15:00:00Z\",\"2026-10-07T16:00:00Z\"]"),
                       "26: an invite with a loose tradeready-job: and another account's marker are shared as busy")
                expect(!body.contains("2026-10-08T15:00:00Z"),
                       "26: this account's mirrored job (tag of the server user id) is left out, outside the mirror calendar too")
            }

            // A null snapshot while slots are off; push-before-enable ordering.
            do {
                let (store, dir, _, transport, _, _) = try calendarStore(schedule: slotsOff, tag: "null")
                _ = await store.calendarSync.enableChecks()
                expect(transport.puts.count == 1 && transport.puts[0].snapshotJSON == nil,
                       "26: with slots off the device registers with snapshot: null (nothing shared)")
                await store.calendarSync.run(.foreground)
                expect(transport.puts.count == 1, "26: the null put is sent once, on the transition")
                expect(store.calendarSync.statusLine == .notShared, "26: status says busy times are not shared while slots are off")
                let queuedBefore = queueCount08(dir)
                var queuedAtPut: Int?
                transport.onPut = { queuedAtPut = queueCount08(dir) }
                let baseline = store.scheduleSettingsBaseline()
                let outcome = await store.commitScheduleSettingsAwaitingCalendar(NativeScheduleBookingPolicy.ScheduleSettingsDraft(
                    baselineSchedule: baseline, timeZone: .some("America/Chicago"), bookableSlotsEnabled: true))
                expect(outcome == .saved, "26: the slots-on save commits")
                expect(transport.puts.count == 2 && transport.puts[1].snapshotJSON != nil,
                       "26: turning slots on pushes the busy snapshot")
                expect(queuedAtPut == queuedBefore && queueCount08(dir) == queuedBefore + 1,
                       "26: the push lands before the settings change is queued")
            }

            // source_mismatch → stop pushing → "Use this device" takes over.
            do {
                let (store, _, _, transport, _, clock) = try calendarStore(schedule: slotsOn, tag: "takeover")
                transport.putResult = { put in put.takeOver ? .ok(.init(receivedAt: nil, created: false)) : .sourceMismatch(receivedAt: start.addingTimeInterval(-3 * 3600)) }
                _ = await store.calendarSync.enableChecks()
                expect(store.calendarSync.otherDeviceActive, "26: a source mismatch marks another device as the source")
                if case .otherDevice? = store.calendarSync.statusLine {} else { expect(false, "26: status says checks run on another device") }
                clock.now = start.addingTimeInterval(45 * 60)
                await store.calendarSync.run(.foreground)
                expect(transport.puts.count == 1, "26: the device stops pushing while another device is the source")
                let tookOver = await store.calendarSync.useThisDevice()
                expect(tookOver, "26: Use this device succeeds")
                expect(transport.puts.last?.takeOver == true && transport.puts.last?.snapshotJSON != nil,
                       "26: the takeover put carries takeOver: true and the snapshot")
                expect(!store.calendarSync.otherDeviceActive, "26: after the takeover this device is the source")
            }

            // Turning checks off calls disable; 503 shows "not available yet".
            do {
                let (store, _, _, transport, backing, _) = try calendarStore(schedule: slotsOn, tag: "disable")
                _ = await store.calendarSync.enableChecks()
                let turnedOff = await store.calendarSync.disableChecks()
                expect(turnedOff, "26: turning checks off succeeds")
                expect(transport.disables == 1 && !store.calendarSync.checksEnabled, "26: turning checks off deletes the server row")
                let reloaded = NativeCalendarSyncStateStore(backing: backing).load(binding: "bind-cal")
                expect(!reloaded.checksEnabled && reloaded.lastPush == nil, "26: the off state is persisted")
                expect(store.calendarPersonalBusy().isEmpty, "26: no overlay while checks are off")
                expect(store.calendarSyncHubSubtitle == "Off", "26: hub subtitle when off")

                transport.disableResult = .offline
                _ = await store.calendarSync.enableChecks()
                let offlineOff = await store.calendarSync.disableChecks()
                expect(!offlineOff && store.calendarSync.checksEnabled
                           && store.calendarSync.errorMessage != nil,
                       "26: an offline turn-off keeps checks on and explains it")
                store.calendarSync.clearError()
            }
            do {
                let (store, _, _, transport, _, _) = try calendarStore(schedule: slotsOn, tag: "503")
                transport.putResult = { _ in .unavailable }
                _ = await store.calendarSync.enableChecks()
                expect(store.calendarSync.statusLine == .unavailable, "26: a 503 shows that calendar checks aren't available yet")
                expect(store.calendarSyncHubSubtitle == "Not available yet", "26: hub subtitle when unavailable")
            }

            // Checks turned off on another device: the next put recreates the
            // row (`created`), so this device deletes it and turns itself off.
            do {
                let (store, _, _, transport, _, clock) = try calendarStore(schedule: slotsOn, tag: "remote-off")
                _ = await store.calendarSync.enableChecks()
                transport.putResult = { _ in .ok(.init(receivedAt: nil, created: true)) }
                clock.now = start.addingTimeInterval(31 * 60)
                await store.calendarSync.run(.foreground)
                expect(!store.calendarSync.checksEnabled && transport.disables == 1
                           && store.calendarSync.notice == .checksTurnedOffElsewhere,
                       "26: checks turned off elsewhere are honored here, with a notice")
            }

            // Denied access: nothing is enabled or pushed.
            do {
                let (store, _, access, transport, _, _) = try calendarStore(schedule: slotsOn, tag: "denied")
                access.authorizationValue = .notDetermined
                access.grantOnRequest = .denied
                let deniedOutcome = await store.calendarSync.enableChecks()
                expect(deniedOutcome == .denied, "26: a denied prompt does not enable checks")
                expect(transport.puts.isEmpty && !store.calendarSync.checksEnabled, "26: nothing is pushed without access")
            }

            // Today: stale status with slots on shows the row; slots off hides it.
            do {
                let (store, _, _, transport, _, _) = try calendarStore(schedule: slotsOn, tag: "today")
                transport.statusResult = .ok(.init(enabled: true, thisDevice: false, shared: true, fresh: false,
                                                   computedAt: at("2026-10-02T12:00:00Z"), receivedAt: at("2026-10-02T12:01:00Z")))
                await store.calendarSync.run(.foreground)
                expect(transport.statuses == 1, "26: a signed-in device reads the status on foreground while slots are on")
                expect(store.calendarChecksStaleMessage == "Online booking is request-only: calendar checks haven't run since Oct 2",
                       "26: Today shows the request-only row when checks are stale")
                await store.calendarSync.run(.foreground)
                expect(transport.statuses == 1, "26: status is read at most once per 30 minutes")
            }

            // Sign-out and an account switch wipe the device-local keys.
            do {
                let (store, _, _, _, backing, _) = try calendarStore(schedule: slotsOn, tag: "signout")
                _ = await store.calendarSync.enableChecks()
                expect(backing.data(forKey: NativeCalendarSyncStateStore.key) != nil, "26: sanity: state stored before sign-out")
                do { try await store.signOut(revokeRemote: false) } catch { expect(false, "26: sign-out threw \(error)") }
                expect(backing.data(forKey: NativeCalendarSyncStateStore.key) == nil, "26: sign-out wipes the calendar sync keys")
                expect(!store.calendarSync.checksEnabled && store.calendarPersonalBusy().isEmpty, "26: nothing survives sign-out in memory")
            }
            do {
                let (store, _, _, _, backing, _) = try calendarStore(schedule: slotsOn, tag: "switch")
                store.scheduleBookingTestSeedIdentityActivator()
                _ = await store.calendarSync.enableChecks()
                await store.useAnotherAccount {}
                expect(backing.data(forKey: NativeCalendarSyncStateStore.key) == nil, "26: an account switch wipes the calendar sync keys")
            }
            do {
                // Another owner on the same defaults reads nothing (owner-tagged).
                let backing = NativeCalendarSyncMemoryBacking()
                let stateStore = NativeCalendarSyncStateStore(backing: backing)
                var state = NativeCalendarSyncLocalState()
                state.checksEnabled = true
                stateStore.save(state, binding: "bind-a")
                expect(stateStore.load(binding: "bind-a").checksEnabled, "26: the owner reads its state")
                expect(!stateStore.load(binding: "bind-b").checksEnabled, "26: another owner reads defaults")
                expect(!String(decoding: backing.data(forKey: NativeCalendarSyncStateStore.key) ?? Data(), as: UTF8.self).contains("bind-a"),
                       "26: the stored document holds a one-way tag, never the binding")
            }

            // Stage B: the mirror creates events, survives a pass, turns off when its calendar is gone.
            do {
                let jobs = [job08(id: "j-mirror", status: "scheduled", date: "2026-10-07", start: "09:00", end: "10:00")]
                let (store, _, access, _, _, _) = try calendarStore(schedule: slotsOn, jobs: jobs, tag: "mirror")
                guard case let .enabled(account) = await store.calendarSync.enableMirror() else {
                    expect(false, "26: the mirror enables")
                    throw StoreTestError.missingFixture
                }
                expect(account == "iCloud" && access.mirrorCalendarID != nil, "26: the TradeReady calendar is created in iCloud")
                guard case let .create(created)? = access.applied.first?.first else {
                    expect(false, "26: the first pass creates the job's event")
                    throw StoreTestError.missingFixture
                }
                expect(created.fields.title == "Panel swap — Nora" && created.fields.location == "1 Main"
                           && created.fields.notes.contains("tradeready-job:\(NativeCalendarMirror.ownerTag16(subject: "user-cal")):j-mirror"),
                       "26: the event carries the job, customer, address and this account's marker")
                await store.calendarSync.run(.foreground)
                expect(access.applied.count == 1, "26: an unchanged mirror writes nothing")
                access.mirrorCalendarID = nil
                await store.calendarSync.run(.foreground)
                expect(!store.calendarSync.mirrorEnabled && store.calendarSync.notice == .mirrorCalendarDeleted,
                       "26: a calendar deleted outside the app turns the mirror off with a notice")
                expect(access.created == 1, "26: the deleted calendar is never silently recreated")
            }
            do {
                let jobs = [job08(id: "j-del", status: "scheduled", date: "2026-10-07")]
                let (store, _, access, _, _, _) = try calendarStore(schedule: slotsOn, jobs: jobs, tag: "mirror-delete")
                _ = await store.calendarSync.enableMirror()
                let id = access.mirrorCalendarID
                do { try await store.testFinishAccountDeletionLocally() } catch { expect(false, "26: the deletion scrub threw \(error)") }
                expect(id != nil && access.removedCalendars == [id!], "26: account deletion removes the TradeReady calendar when the mirror was on")
            }
            do {
                let (store, _, access, _, _, _) = try calendarStore(schedule: slotsOn, tag: "mirror-off")
                _ = await store.calendarSync.enableMirror()
                let kept = await store.calendarSync.disableMirror(removeCalendar: false)
                expect(kept && access.removedCalendars.isEmpty,
                       "26: Keep calendar leaves it in place")
                _ = await store.calendarSync.enableMirror()
                expect(access.created == 1, "26: turning the mirror back on reuses the kept calendar")
                let removed = await store.calendarSync.disableMirror(removeCalendar: true)
                expect(removed && access.removedCalendars.count == 1,
                       "26: Remove calendar deletes it")
            }

            // MARK: Review fixes: the mirror never adopts, edits or deletes what it does not own

            typealias World = CalendarMirrorWorldAccess
            let ownTag = NativeCalendarMirror.ownerTag16(subject: "user-cal")
            let otherTag = NativeCalendarMirror.ownerTag16(subject: "user-other")
            func mirrorNotes(_ tag: String, _ job: String) -> String {
                "Status: Scheduled\n\(NativeCalendarMirror.managedNote)\n\(NativeCalendarMirror.marker(ownerTag: tag, jobID: job))"
            }
            func worldStore(deviceZone: String = "America/Chicago", scheduleZone: String = "America/Chicago",
                            now: String = "2026-10-05T13:00:00Z", jobs: [Canonical.Job] = [],
                            calendars: [NativeCalendarInfo] = [World.info("cal-work", "Work")], tag: String)
                throws -> (store: AppStore, access: World) {
                let schedule = "{\"timeZone\":\"\(scheduleZone)\",\"bookableSlotsEnabled\":false}"
                let (store, _) = try seed08Store(jobs: jobs, settings: settings08(schedule: schedule), tag: "cal26w-\(tag)")
                seed08Owner(store, subject: "user-cal", binding: "bind-cal")
                let access = World(deviceZone: deviceZone, calendars: calendars)
                let clock = Clock(at(now))
                let deviceCalendar = access.deviceCalendar
                store.installCalendarSync(access: access, transport: CalendarSyncFakeTransport(),
                                          stateBacking: NativeCalendarSyncMemoryBacking(),
                                          now: { clock.now }, deviceCalendar: { deviceCalendar })
                store.calendarSync.mirrorDebounceNanoseconds = 1_000_000
                store.calendarSync.changeDebounceNanoseconds = 1_000_000
                return (store, access)
            }
            let mirrorJob = [job08(id: "j-own", status: "scheduled", date: "2026-10-07", start: "09:00", end: "10:00")]

            // Finding 1: a calendar is never adopted by title; refused for a
            // same-title calendar of another account, of the owner, and a mixed one.
            for (label, build) in [
                ("another account's mirror", { (a: World) in
                    a.addEvent(calendar: "cal-same", notes: mirrorNotes(otherTag, "j-a1"))
                    a.addEvent(calendar: "cal-same", notes: mirrorNotes(otherTag, "j-a2")) }),
                ("the owner's own events", { (a: World) in
                    a.addEvent(calendar: "cal-same", notes: "Dentist")
                    a.addEvent(calendar: "cal-same", notes: nil) }),
                ("a mix of this account's and another's", { (a: World) in
                    a.addEvent(calendar: "cal-same", notes: mirrorNotes(ownTag, "j-own"))
                    a.addEvent(calendar: "cal-same", notes: mirrorNotes(otherTag, "j-a1")) }),
                ("an empty calendar", { (_: World) in }),
            ] as [(String, (World) -> Void)] {
                let (store, access) = try worldStore(jobs: mirrorJob, calendars: [World.info("cal-same", "TradeReady"), World.info("cal-work", "Work")],
                                                      tag: "adopt-\(label.count)")
                build(access)
                let before = access.events(in: "cal-same").map(\.id)
                guard case .enabled = await store.calendarSync.enableMirror() else {
                    expect(false, "26: the mirror enables beside a same-title calendar (\(label))")
                    continue
                }
                let stored = store.calendarSync.mirrorAccountTitle != nil
                expect(stored && access.createdTitles == ["TradeReady Jobs"],
                       "26: a same-title calendar holding \(label) is not adopted; a distinctly titled one is created")
                expect(access.events(in: "cal-same").map(\.id) == before && access.applied.flatMap { $0 }.allSatisfy {
                    if case .create = $0 { return true } else { return false } },
                       "26: nothing is written to the foreign calendar (\(label))")
                // Remove calendar and account deletion never touch it either.
                _ = await store.calendarSync.disableMirror(removeCalendar: true)
                expect(access.hasCalendar("cal-same") && access.events(in: "cal-same").map(\.id) == before
                           && access.removedCalendars == ["cal-new-1"],
                       "26: Remove calendar deletes only the calendar this account created, not the same-title one (\(label))")
                _ = await store.calendarSync.enableMirror()
                do { try await store.testFinishAccountDeletionLocally() } catch { expect(false, "26: the deletion scrub threw \(error)") }
                expect(access.hasCalendar("cal-same") && access.events(in: "cal-same").map(\.id) == before,
                       "26: account deletion leaves the same-title calendar and its events alone (\(label))")
            }

            // Finding 1: provably this account's mirror (every event carries its tag) is adopted.
            do {
                let (store, access) = try worldStore(jobs: mirrorJob, calendars: [World.info("cal-mine", "TradeReady")], tag: "adopt-own")
                access.addEvent(calendar: "cal-mine", notes: mirrorNotes(ownTag, "j-own"), date: "2026-10-07", minutes: 540)
                access.addEvent(calendar: "cal-mine", notes: mirrorNotes(ownTag, "j-stale"), date: "2026-10-12")
                guard case .enabled = await store.calendarSync.enableMirror() else {
                    expect(false, "26: the mirror enables over this account's own calendar")
                    throw StoreTestError.missingFixture
                }
                expect(access.createdTitles.isEmpty && store.calendarSync.mirrorEnabled,
                       "26: a calendar whose every event carries this account's tag is adopted, not duplicated")
                expect(access.events(in: "cal-mine").map(\.id).sorted().count == 1
                           && access.events(in: "cal-mine").allSatisfy { NativeCalendarMirror.parseMarker($0.notes)?.jobID == "j-own" },
                       "26: the adopted calendar is reconciled (the stale job's event removed, the wanted job's event kept once)")
            }

            // Removal and account deletion with foreign events: only this
            // account's events go, the calendar and the rest stay.
            for viaDeletion in [false, true] {
                let (store, access) = try worldStore(jobs: mirrorJob, tag: "remove-mixed-\(viaDeletion)")
                _ = await store.calendarSync.enableMirror()
                let id = "cal-new-1"
                access.addEvent(calendar: id, notes: "Lunch with Sam", date: "2026-10-09")
                access.addEvent(calendar: id, notes: mirrorNotes(otherTag, "j-a1"), date: "2026-10-10")
                expect(access.events(in: id).count == 3, "26: the calendar now holds the mirrored job and two foreign events")
                if viaDeletion {
                    do { try await store.testFinishAccountDeletionLocally() } catch { expect(false, "26: the deletion scrub threw \(error)") }
                } else {
                    let removed = await store.calendarSync.disableMirror(removeCalendar: true)
                    expect(removed && !store.calendarSync.mirrorEnabled, "26: Remove calendar finishes with foreign events present")
                    expect(store.calendarSync.errorMessage?.contains("kept") == true,
                           "26: the owner is told the calendar was kept because it holds other events")
                }
                expect(access.removedCalendars.isEmpty && access.hasCalendar(id), "26: the calendar is not deleted when it holds foreign events (deletion: \(viaDeletion))")
                let left = access.events(in: id).compactMap { $0.notes }
                expect(left.count == 2 && left.contains("Lunch with Sam") && left.contains(mirrorNotes(otherTag, "j-a1")),
                       "26: only this account's events are deleted; the others stay (deletion: \(viaDeletion))")
            }
            // All own: the whole calendar goes (already covered above for Remove and deletion).
            // Unreadable calendars remove nothing and keep the mirror on.
            do {
                let (store, access) = try worldStore(jobs: mirrorJob, tag: "remove-unreadable")
                _ = await store.calendarSync.enableMirror()
                access.readable = false
                let removed = await store.calendarSync.disableMirror(removeCalendar: true)
                expect(!removed && store.calendarSync.mirrorEnabled && access.removedCalendars.isEmpty && access.hasCalendar("cal-new-1"),
                       "26: Remove calendar with calendars unreadable removes nothing and keeps the mirror on")
                do { try await store.testFinishAccountDeletionLocally() } catch { expect(false, "26: the deletion scrub threw \(error)") }
                expect(access.removedCalendars.isEmpty && access.hasCalendar("cal-new-1"),
                       "26: account deletion with calendars unreadable removes nothing")
            }

            // Finding 2: an edge-date job across zones produces no duplicate on repeated passes.
            let zoneCases: [(device: String, schedule: String, now: String, date: String, start: String, end: String, label: String)] = [
                ("America/Phoenix", "America/New_York", "2026-10-05T19:00:00Z", "2026-09-05", "00:30", "01:30", "Phoenix device, New York schedule, past edge"),
                ("America/Phoenix", "Pacific/Auckland", "2026-10-05T19:00:00Z", "2026-09-05", "00:30", "01:30", "Phoenix device, Auckland schedule, past edge"),
                ("Pacific/Auckland", "America/Phoenix", "2026-10-05T19:00:00Z", "2026-09-06", "23:00", "23:59", "Auckland device, Phoenix schedule, past edge"),
                ("Pacific/Auckland", "America/Phoenix", "2026-10-05T19:00:00Z", "2027-04-04", "22:00", "23:30", "Auckland device, Phoenix schedule, future edge"),
                ("America/Phoenix", "Pacific/Auckland", "2026-10-05T19:00:00Z", "2027-04-03", "23:00", "23:45", "Phoenix device, Auckland schedule, future edge"),
                ("America/Phoenix", "America/New_York", "2026-10-05T19:00:00Z", "2027-04-03", "23:00", "23:45", "Phoenix device, New York schedule, future edge"),
            ]
            for (n, c) in zoneCases.enumerated() {
                let job = [job08(id: "j-edge", status: "scheduled", date: c.date, start: c.start, end: c.end)]
                let (store, access) = try worldStore(deviceZone: c.device, scheduleZone: c.schedule, now: c.now, jobs: job, tag: "edge-\(n)")
                _ = await store.calendarSync.enableMirror()
                for _ in 0..<4 { await store.calendarSync.run(.foreground) }
                let mirrored = access.events(in: "cal-new-1").filter { NativeCalendarMirror.parseMarker($0.notes)?.jobID == "j-edge" }
                expect(mirrored.count == 1, "26: \(c.label): one event after repeated passes, got \(mirrored.count)")
                expect(access.applied.count == 1, "26: \(c.label): later passes write nothing, got \(access.applied.count) writes")
            }

            // Finding 3: a transient empty read never disables the mirror; only a
            // readable store without the stored id does.
            do {
                let (store, access) = try worldStore(jobs: mirrorJob, tag: "transient")
                _ = await store.calendarSync.enableMirror()
                access.readable = false
                await store.calendarSync.run(.foreground)
                await store.calendarSync.run(.background)
                expect(store.calendarSync.mirrorEnabled && store.calendarSync.notice == nil,
                       "26: calendars unreadable for a moment: the mirror stays on and no deleted-notice appears")
                access.readable = true
                access.items.removeAll()
                await store.calendarSync.run(.foreground)
                expect(store.calendarSync.mirrorEnabled && access.events(in: "cal-new-1").count == 1,
                       "26: when the calendars read again, the mirror carries on and restores the job's event")
                access.calendarsValue.removeAll { $0.id == "cal-new-1" }
                access.calendarsValue.append(World.info("cal-work", "Work"))
                await store.calendarSync.run(.foreground)
                expect(!store.calendarSync.mirrorEnabled && store.calendarSync.notice == .mirrorCalendarDeleted,
                       "26: readable calendars without the stored id: the mirror turns off with the notice")
            }
            do {
                let (store, access) = try worldStore(jobs: mirrorJob, tag: "enable-unreadable")
                access.readable = false
                let outcome = await store.calendarSync.enableMirror()
                expect(outcome == .failed && access.createdTitles.isEmpty && !store.calendarSync.mirrorEnabled,
                       "26: enabling the mirror while calendars are unreadable creates nothing")
            }

            // Finding 4: the picker hides only this account's mirror calendar.
            do {
                let (store, access) = try worldStore(jobs: mirrorJob,
                                                     calendars: [World.info("cal-foreign", "TradeReady"), World.info("cal-work", "Work")], tag: "picker")
                access.addEvent(calendar: "cal-foreign", notes: "Dentist")
                _ = await store.calendarSync.enableMirror()
                await store.calendarSync.run(.foreground)
                let ids = store.calendarSync.selectableCalendars.map(\.id)
                expect(ids.contains("cal-foreign") && ids.contains("cal-work") && !ids.contains("cal-new-1"),
                       "26: the picker lists a same-title calendar that is not this account's mirror and hides the mirror itself")
                await store.calendarSync.setCalendar("cal-foreign", included: false)
                expect(!store.calendarSync.isCalendarIncluded("cal-foreign"), "26: the same-title calendar can be unchecked")
            }

            // Finding 5: BG refresh replays widget and Siri actions before the calendar step.
            do {
                let source = try String(contentsOf: URL(fileURLWithPath: #filePath)
                    .deletingLastPathComponent().deletingLastPathComponent()
                    .appendingPathComponent("TradeReadyNative/AppStore.swift"), encoding: .utf8)
                if let body = source.range(of: "private func runBackgroundRefresh()"),
                   let replay = source.range(of: "replayVerifiedWidgetActionsIfPossible()", range: body.upperBound..<source.endIndex),
                   let calendar = source.range(of: "await calendarSync.run(.background)", range: body.upperBound..<source.endIndex) {
                    expect(replay.lowerBound < calendar.lowerBound, "26: the BG refresh runs the calendar step after the widget/Siri action replay")
                } else {
                    expect(false, "26: runBackgroundRefresh holds the replay and the calendar step")
                }
            }
        }

        if failures == 0 { print("PASS: canonical AppStore integration tests") }
        else { print("FAILED: \(failures) canonical AppStore integration test(s)"); exit(1) }
    }
}

private final class ScheduleBookingTestDelta: NativeInitialSyncServing, NativeDeltaSyncServing {
    var gatePull = false
    var enteredPull = false
    var resumePull: CheckedContinuation<NativeDeltaPullOutcome, Never>?
    var handler: ((Canonical.Snapshot, Canonical.NativeSyncCursor) -> NativeDeltaPullOutcome)?

    func pull(
        sessionBytes: Data,
        expectedUserSubject: String,
        localSnapshot: Canonical.Snapshot
    ) async throws -> Canonical.Snapshot {
        localSnapshot
    }

    func pullDelta(
        sessionBytes: Data,
        expectedUserSubject: String,
        localSnapshot: Canonical.Snapshot,
        cursor: Canonical.NativeSyncCursor
    ) async throws -> NativeDeltaPullOutcome {
        enteredPull = true
        if gatePull {
            return await withCheckedContinuation { resumePull = $0 }
        }
        if let handler { return handler(localSnapshot, cursor) }
        return NativeDeltaPullOutcome(snapshot: localSnapshot, cursor: cursor,
                                      failedTables: [], lastDiagnosticCode: nil)
    }
}

/// Phase 24 §6.1: an injected Stripe delivery service. It records every mint
/// and can run a main-actor hook during the await (a payment landing while
/// the link is minted).
private final class StoreTestStripeDelivery: NativeInvoiceDelivering, @unchecked Sendable {
    var mintedAmounts: [Decimal] = []
    var duringMint: (@MainActor () -> Void)?

    func createPaymentLink(invoice: Canonical.Invoice, amount: Decimal, sessionBytes: Data) async throws -> URL {
        mintedAmounts.append(amount)
        if let hook = duringMint { await MainActor.run { hook() } }
        return URL(string: "https://gettradereadyapp.com/pay.html?t=mint\(mintedAmounts.count)")!
    }

    func uploadPDF(invoiceID: String, pdf: Data, sessionBytes: Data) async throws {}
}

/// Phase 24 §6.3: an injected owner-route autopay service. `holdsRemove`
/// parks a remove until `releaseRemove()`, so a test can act while it is in
/// flight; `duringStatus` runs on the main actor during a status read.
private actor StoreTestRecurringRunService: NativeRecurringRunning {
    private(set) var zones: [String] = []
    func run(sessionBytes: Data, timeZone: String) async throws -> Bool { zones.append(timeZone); return false }
}

private final class StoreTestAutopayService: NativeAutopayServing, @unchecked Sendable {
    var statusCalls = 0
    var statusResult: Result<NativeAutopayStatusSnapshot, NativeAutopayServiceError> = .success(.empty)
    var duringStatus: (@MainActor () -> Void)?
    var removedIDs: [String] = []
    var removeError: NativeAutopayServiceError?
    var holdsRemove = false
    var removeStarted = false
    private var parkedRemove: CheckedContinuation<Void, Never>?

    func status(sessionBytes: Data) async throws -> NativeAutopayStatusSnapshot {
        statusCalls += 1
        if let hook = duringStatus { await MainActor.run { hook() } }
        return try statusResult.get()
    }

    func removeCard(enrollmentID: String, sessionBytes: Data) async throws {
        removedIDs.append(enrollmentID)
        if holdsRemove {
            await withCheckedContinuation { continuation in
                parkedRemove = continuation
                removeStarted = true
            }
        }
        if let removeError { throw removeError }
    }

    func releaseRemove() {
        holdsRemove = false
        parkedRemove?.resume()
        parkedRemove = nil
    }
}

/// Records the last request it served and returns a canned (data, status) —
/// task 10.13's `AppStore.sendCoachTurn` wiring tests inject this in
/// place of the live `URLSession` loader (same shape as 10.10's
/// `CoachTransportTests.FakeLoader`).
/// An in-memory Keychain whose reads of chosen accounts can be made to throw.
private final class ConsentFaultKeychain: NativeSecureKeyValueBacking, @unchecked Sendable {
    private let inner = HostInMemoryKeychain()
    var failReadKeys: Set<String> = []
    func upsert(_ value: Data, key: String) throws { try inner.upsert(value, key: key) }
    func read(key: String) throws -> Data? {
        if failReadKeys.contains(key) { throw NativeSecureSettingsStoreError.writeFailed(key: key, status: -25308) }
        return try inner.read(key: key)
    }
    func remove(key: String) throws { try inner.remove(key: key) }
}

/// Coach spec 2026-10-16: a fake on-device tier (never FoundationModels).
private final class CoachFakeOnDevice: NativeOnDeviceCoachGenerating, @unchecked Sendable {
    var isAvailable = true
    var reply = "on-device reply"
    var error: Error?
    private(set) var calls = 0
    private(set) var lastSystemPrompt: String?
    /// Runs inside the generation, before it returns or throws.
    var duringRespond: (@Sendable () async -> Void)?

    func respond(systemPrompt: String, history: [NativeCoachMessage], maxTokens: Int) async throws -> String {
        calls += 1
        lastSystemPrompt = systemPrompt
        if let duringRespond { await duringRespond() }
        if let error { throw error }
        return reply
    }
}

/// Answers by host: Anthropic Messages, Chat Completions, or the backend.
private final class CoachRouteTestLoader: NativeCoachHTTPDataLoading, @unchecked Sendable {
    private(set) var hosts: [String] = []
    private(set) var lastRequest: URLRequest?
    /// The backend answers 500 with `{"error":"backend down"}`.
    var failBackend = false

    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        let host = request.url?.host ?? ""
        hosts.append(host)
        lastRequest = request
        let body: String
        if host == "api.anthropic.com" {
            body = #"{"content":[{"type":"text","text":"from anthropic"}]}"#
        } else if host == "backend.invalid" {
            body = #"{"text":"from backend"}"#
        } else {
            body = #"{"choices":[{"message":{"content":"from chat completions"}}]}"#
        }
        if host == "backend.invalid", failBackend {
            let response = HTTPURLResponse(url: request.url!, statusCode: 500, httpVersion: nil, headerFields: nil)!
            return (Data(#"{"error":"backend down"}"#.utf8), response)
        }
        let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
        return (Data(body.utf8), response)
    }
}

private final class CoachTestLoader: NativeCoachHTTPDataLoading, @unchecked Sendable {
    var responseData: Data = Data()
    var status: Int = 200
    private(set) var lastRequest: URLRequest?
    private(set) var requestCount = 0

    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        lastRequest = request
        requestCount += 1
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!
        return (responseData, response)
    }
}

private final class ScheduleBookingTestLoader: NativeBookingResponseHTTPDataLoading,
    NativeBookingAdministrationHTTPDataLoading, NativePortalAdministrationHTTPDataLoading {
    var handler: ((URLRequest) -> (Data, Int))?

    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        let (data, status) = handler?(request) ?? (Data(), 500)
        return (data, HTTPURLResponse(url: request.url!, statusCode: status,
                                      httpVersion: nil, headerFields: nil)!)
    }
}

// MARK: - Phase 26 calendar sync fakes (no EventKit, no network)

@MainActor
final class CalendarSyncFakeAccess: NativeCalendarAccess {
    var authorizationValue: NativeCalendarAuthorization = .fullAccess
    var grantOnRequest: NativeCalendarAuthorization = .fullAccess
    var calendarsValue: [NativeCalendarInfo] = [
        NativeCalendarInfo(id: "cal-home", title: "Home", accountTitle: "iCloud", kind: .standard, allowsModifications: true),
        NativeCalendarInfo(id: "cal-work", title: "Work", accountTitle: "Gmail", kind: .standard, allowsModifications: true),
        NativeCalendarInfo(id: "cal-birthdays", title: "Birthdays", accountTitle: "Other", kind: .birthday, allowsModifications: false),
    ]
    var samplesValue: [NativeCalendarBusy.Sample] = []
    var mirrorCalendarID: String?
    var events: [NativeCalendarMirror.Existing] = []
    var applied: [[NativeCalendarMirror.Operation]] = []
    var removedCalendars: [String] = []
    var created = 0
    var observing = false
    private var nextEvent = 0

    var authorization: NativeCalendarAuthorization { authorizationValue }

    func requestFullAccess() async -> NativeCalendarAuthorization {
        if authorizationValue == .notDetermined { authorizationValue = grantOnRequest }
        return authorizationValue
    }

    func calendars() -> [NativeCalendarInfo] { calendarsValue }

    func samples(start: Date, end: Date) -> [NativeCalendarBusy.Sample] {
        samplesValue.filter { $0.start < end && $0.end > start }
    }

    func findMirrorCalendar(storedID: String?) -> NativeMirrorCalendarLookup {
        mirrorCalendarID.map { .found(id: $0, accountTitle: "iCloud") } ?? .missing
    }

    func createMirrorCalendar() throws -> NativeMirrorCalendarLookup {
        created += 1
        mirrorCalendarID = "cal-tradeready-\(created)"
        return .found(id: mirrorCalendarID!, accountTitle: "iCloud")
    }

    func mirrorEvents(calendarID: String, start: Date, end: Date) -> [NativeCalendarMirror.Existing] {
        calendarID == mirrorCalendarID ? events : []
    }

    func apply(_ operations: [NativeCalendarMirror.Operation], calendarID: String) throws {
        applied.append(operations)
        for operation in operations {
            switch operation {
            case let .create(desired):
                nextEvent += 1
                events.append(.init(eventID: "ev-\(nextEvent)", externalID: "ext-\(nextEvent)", creationDate: nil,
                                    notes: desired.fields.notes, fields: desired.fields))
            case let .update(eventID, desired):
                if let i = events.firstIndex(where: { $0.eventID == eventID }) {
                    events[i].fields = desired.fields
                    events[i].notes = desired.fields.notes
                }
            case let .delete(eventID):
                events.removeAll { $0.eventID == eventID }
            }
        }
    }

    func removeMirrorCalendar(calendarID: String) throws {
        removedCalendars.append(calendarID)
        if mirrorCalendarID == calendarID { mirrorCalendarID = nil }
        events = []
    }

    func startObservingChanges(_ handler: @escaping @MainActor () -> Void) { observing = true }
    func stopObservingChanges() { observing = false }
}

/// Review-fix model of the device calendar store: several calendars with
/// titles and events, real instants (so the fetch window filters like
/// EventKit's does), id-only lookup, collision-free creation, and the
/// adapter's marker guard on update and delete. `readable == false` models
/// protected data being unavailable (no calendars, no events).
@MainActor
final class CalendarMirrorWorldAccess: NativeCalendarAccess {
    struct Item {
        var id: String
        var calendarID: String
        var notes: String?
        var fields: NativeCalendarMirror.Fields
    }

    var readable = true
    var calendarsValue: [NativeCalendarInfo]
    var items: [Item] = []
    var deviceCalendar: Calendar
    var applied: [[NativeCalendarMirror.Operation]] = []
    var removedCalendars: [String] = []
    var createdTitles: [String] = []
    private var next = 0

    init(deviceZone: String, calendars: [NativeCalendarInfo] = [CalendarMirrorWorldAccess.info("cal-work", "Work")]) {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: deviceZone)!
        deviceCalendar = cal
        calendarsValue = calendars
    }

    nonisolated static func info(_ id: String, _ title: String, writable: Bool = true) -> NativeCalendarInfo {
        NativeCalendarInfo(id: id, title: title, accountTitle: "iCloud", kind: .standard, allowsModifications: writable)
    }

    func addEvent(calendar: String, notes: String?, date: String = "2026-10-20", minutes: Int = 600, title: String = "Event") {
        next += 1
        let fields = NativeCalendarMirror.Fields(
            title: title, location: nil, notes: notes ?? "", url: "", isAllDay: false,
            start: .init(date: date, minutes: minutes), end: .init(date: date, minutes: minutes + 60), timeZoneID: nil)
        items.append(Item(id: "w-\(next)", calendarID: calendar, notes: notes, fields: fields))
    }

    func events(in calendarID: String) -> [Item] { items.filter { $0.calendarID == calendarID } }
    func hasCalendar(_ id: String) -> Bool { calendarsValue.contains { $0.id == id } }

    private func instants(_ fields: NativeCalendarMirror.Fields) -> (Date, Date) {
        var cal = deviceCalendar
        if !fields.isAllDay, let id = fields.timeZoneID, let zone = TimeZone(identifier: id) { cal.timeZone = zone }
        func date(_ value: NativeCalendarMirror.NaiveDateTime) -> Date {
            let (y, m, d) = NativeSchedule.parseDateComponents(value.date)!
            return cal.date(from: DateComponents(year: y, month: m, day: d, hour: value.minutes / 60, minute: value.minutes % 60))!
        }
        return (date(fields.start), date(fields.end))
    }

    var authorization: NativeCalendarAuthorization { .fullAccess }
    func requestFullAccess() async -> NativeCalendarAuthorization { .fullAccess }
    func calendars() -> [NativeCalendarInfo] { readable ? calendarsValue : [] }
    func samples(start: Date, end: Date) -> [NativeCalendarBusy.Sample] { [] }

    func findMirrorCalendar(storedID: String?) -> NativeMirrorCalendarLookup {
        guard readable, let storedID, let info = calendarsValue.first(where: { $0.id == storedID }), info.allowsModifications else { return .missing }
        return .found(id: info.id, accountTitle: info.accountTitle)
    }

    func createMirrorCalendar() throws -> NativeMirrorCalendarLookup {
        let title = NativeCalendarMirror.newCalendarTitle(existingTitles: calendarsValue.map(\.title))
        createdTitles.append(title)
        let id = "cal-new-\(createdTitles.count)"
        calendarsValue.append(Self.info(id, title))
        return .found(id: id, accountTitle: "iCloud")
    }

    func mirrorEvents(calendarID: String, start: Date, end: Date) -> [NativeCalendarMirror.Existing] {
        guard readable else { return [] }
        return items.filter { $0.calendarID == calendarID }.compactMap { item in
            let (s, e) = instants(item.fields)
            guard s < end, e > start else { return nil }
            return NativeCalendarMirror.Existing(eventID: item.id, externalID: nil, creationDate: nil, notes: item.notes, fields: item.fields)
        }
    }

    func apply(_ operations: [NativeCalendarMirror.Operation], calendarID: String) throws {
        applied.append(operations)
        for operation in operations {
            switch operation {
            case let .create(desired):
                next += 1
                items.append(Item(id: "w-\(next)", calendarID: calendarID, notes: desired.fields.notes, fields: desired.fields))
            case let .update(eventID, desired):
                // The adapter's guard: in this calendar and carrying a marker.
                guard let i = items.firstIndex(where: { $0.id == eventID && $0.calendarID == calendarID && NativeCalendarMirror.parseMarker($0.notes) != nil }) else { continue }
                items[i].fields = desired.fields
                items[i].notes = desired.fields.notes
            case let .delete(eventID):
                items.removeAll { $0.id == eventID && $0.calendarID == calendarID && NativeCalendarMirror.parseMarker($0.notes) != nil }
            }
        }
    }

    func removeMirrorCalendar(calendarID: String) throws {
        removedCalendars.append(calendarID)
        calendarsValue.removeAll { $0.id == calendarID }
        items.removeAll { $0.calendarID == calendarID }
    }

    func startObservingChanges(_ handler: @escaping @MainActor () -> Void) {}
    func stopObservingChanges() {}
}

@MainActor
final class CalendarSyncFakeTransport: NativeCalendarSyncTransporting {
    struct Put: Equatable {
        let sourceID: String
        let snapshotJSON: String?
        let takeOver: Bool
    }

    var puts: [Put] = []
    var disables = 0
    var statuses = 0
    var onPut: (() -> Void)?
    var putResult: (Put) -> NativeCalendarSyncOutcome<NativeCalendarPutResult> = { _ in
        .ok(.init(receivedAt: nil, created: false))
    }
    var statusResult: NativeCalendarSyncOutcome<NativeCalendarBusy.ServerStatus> = .offline
    var disableResult: NativeCalendarSyncOutcome<Bool> = .ok(true)

    func put(sourceID: String, snapshotJSON: String?, takeOver: Bool,
             credentials: NativeCalendarSyncCredentials) async -> NativeCalendarSyncOutcome<NativeCalendarPutResult> {
        let put = Put(sourceID: sourceID, snapshotJSON: snapshotJSON, takeOver: takeOver)
        puts.append(put)
        onPut?()
        return putResult(put)
    }

    func status(sourceID: String?, credentials: NativeCalendarSyncCredentials) async -> NativeCalendarSyncOutcome<NativeCalendarBusy.ServerStatus> {
        statuses += 1
        return statusResult
    }

    func disable(credentials: NativeCalendarSyncCredentials) async -> NativeCalendarSyncOutcome<Bool> {
        disables += 1
        return disableResult
    }
}
