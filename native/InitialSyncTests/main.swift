import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

private final class InitialSyncLoader: NativeInitialSyncHTTPDataLoading {
    var requests: [URLRequest] = []
    var response: (URLRequest) throws -> (Int, Data)

    init(response: @escaping (URLRequest) throws -> (Int, Data)) {
        self.response = response
    }

    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        requests.append(request)
        let (status, data) = try response(request)
        let response = HTTPURLResponse(
            url: request.url!, statusCode: status, httpVersion: nil,
            headerFields: ["Content-Type": "application/json"]
        )!
        return (data, response)
    }
}

@main
struct InitialSyncTests {
    static func main() async throws {
        var failures = 0
        func expect(_ condition: @autoclosure () -> Bool, _ label: String) {
            if !condition() { failures += 1; print("FAIL: \(label)") }
        }

        let fixtureRoot = URL(fileURLWithPath: ProcessInfo.processInfo.environment["CANONICAL_FIXTURES_PATH"]!)
        let richData = try Data(contentsOf: fixtureRoot.appendingPathComponent("canonical-rich.json"))
        let rich = try JSONDecoder().decode([String: Canonical.JSONValue].self, from: richData)
        let subject = "11111111-2222-3333-4444-555555555555"
        let session = try JSONSerialization.data(withJSONObject: [
            "access_token": "private-access-token",
            "refresh_token": "private-refresh-token"
        ], options: [.sortedKeys])

        func decoded<T: Decodable>(_ type: T.Type, _ value: Canonical.JSONValue) throws -> T {
            try JSONDecoder().decode(type, from: JSONEncoder().encode(value))
        }
        func row(
            id: String,
            value: Canonical.JSONValue,
            deleted: Bool = false,
            userID: String? = nil
        ) -> Canonical.JSONValue {
            .object([
                "id": .string(id),
                "user_id": .string(userID ?? subject),
                "data": value,
                "deleted": .bool(deleted),
                "updated_at": .string("2026-09-08T12:00:00.000Z")
            ])
        }
        func tableName(_ request: URLRequest) -> String {
            request.url!.pathComponents.last!
        }
        func offset(_ request: URLRequest) -> Int {
            let components = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)
            return Int(components?.queryItems?.first(where: { $0.name == "offset" })?.value ?? "0") ?? 0
        }

        var localJobFields: [String: Canonical.JSONValue]
        guard case let .object(jobFields) = rich["job"]! else { fatalError("job fixture") }
        localJobFields = jobFields
        localJobFields["title"] = .string("Local title")
        localJobFields["localFutureField"] = .string("local-only")
        var remoteJobFields = jobFields
        remoteJobFields["serverFutureField"] = .string("remote-only")

        var localInvoiceFields: [String: Canonical.JSONValue]
        guard case let .object(invoiceFields) = rich["invoice"]! else { fatalError("invoice fixture") }
        localInvoiceFields = invoiceFields
        var localPayments: [Canonical.JSONValue]
        guard case let .array(invoicePayments) = invoiceFields["payments"]! else { fatalError("payments fixture") }
        localPayments = invoicePayments
        localPayments.append(.object([
            "id": .string("local-cash"),
            "amount": .number(Decimal(1000)),
            "date": .string("2026-09-01"),
            "method": .string("cash"),
            "futureReceipt": .string("retain-me")
        ]))
        localInvoiceFields["payments"] = .array(localPayments)

        var remoteLegacyInvoiceFields = invoiceFields
        remoteLegacyInvoiceFields["id"] = .string("inv-legacy")
        remoteLegacyInvoiceFields["paid"] = .bool(true)
        remoteLegacyInvoiceFields["paidAt"] = .string("2026-08-01")
        remoteLegacyInvoiceFields.removeValue(forKey: "payments")

        var localBookingFields: [String: Canonical.JSONValue]
        guard case let .object(bookingFields) = rich["bookingRequest"]! else { fatalError("booking fixture") }
        localBookingFields = bookingFields
        guard case let .array(bookingHistory) = bookingFields["history"]! else { fatalError("history fixture") }
        localBookingFields["history"] = .array(bookingHistory + [.object([
            "at": .string("2026-08-10T08:02:00Z"),
            "actor": .string("pro"),
            "event": .string("called"),
            "futureAudit": .string("retain-me")
        ])])

        let local = Canonical.Snapshot(payload: .init(
            invoices: [try decoded(Canonical.Invoice.self, .object(localInvoiceFields))],
            jobs: [try decoded(Canonical.Job.self, .object(localJobFields))],
            customers: [try decoded(Canonical.Customer.self, rich["customer"]!)],
            settings: try decoded(Canonical.Settings.self, rich["settings"]!),
            expenses: [try decoded(Canonical.Expense.self, rich["expense"]!)],
            bookingRequests: [try decoded(Canonical.BookingRequest.self, .object(localBookingFields))]
        ))

        let loader = InitialSyncLoader { request in
            let table = tableName(request)
            switch table {
            case "jobs":
                return (200, try JSONEncoder().encode([row(
                    id: "j_20260812_precision", value: .object(remoteJobFields)
                )]))
            case "invoices":
                return (200, try JSONEncoder().encode([
                    row(id: "inv_1723456789012", value: rich["invoice"]!),
                    row(id: "inv-legacy", value: .object(remoteLegacyInvoiceFields))
                ]))
            case "expenses":
                return (200, try JSONEncoder().encode([row(
                    id: "e-1", value: rich["expense"]!, deleted: true
                )]))
            case "bookingRequests":
                return (200, try JSONEncoder().encode([row(
                    id: "bk-1", value: rich["bookingRequest"]!
                )]))
            case "forms":
                // Phase 20: an instance, a template, and a tombstone.
                return (200, try JSONEncoder().encode([
                    row(id: "fm1759420800000_k3x9", value: rich["form"]!),
                    row(id: "fm1759420700000_z0", value: rich["formTemplate"]!),
                    row(id: "fm1_gone", value: .object(["id": .string("fm1_gone")]), deleted: true)
                ]))
            case "campaigns":
                // Phase 33: a campaign and a tombstone.
                return (200, try JSONEncoder().encode([
                    row(id: "cmp_3f6c2a10-8d4e-4b7a-9c1d-2e5f6a7b8c9d", value: rich["campaign"]!),
                    row(id: "cmp_gone", value: .object(["id": .string("cmp_gone")]), deleted: true)
                ]))
            case "settings":
                return (200, try JSONEncoder().encode([Canonical.JSONValue.object([
                    "user_id": .string(subject),
                    "data": rich["settings"]!
                ])]))
            case "customer_notes":
                let start = offset(request)
                let count = start == 0 ? NativeSupabaseInitialSyncService.pageSize : 1
                let rows = (start..<(start + count)).map { index in
                    Canonical.JSONValue.object([
                        "user_id": .string(subject),
                        "customer_key": .string("customer-\(index)"),
                        "note": .string("note-\(index)")
                    ])
                }
                return (200, try JSONEncoder().encode(rows))
            default:
                return (200, Data("[]".utf8))
            }
        }
        let service = NativeSupabaseInitialSyncService(
            supabaseURL: URL(string: "https://project.supabase.co")!,
            publishableKey: "publishable-key",
            loader: loader
        )
        let pulled = try await service.pull(
            sessionBytes: session,
            expectedUserSubject: subject,
            localSnapshot: local
        )

        expect(pulled.payload.jobs?.first?.title == "Panel upgrade",
               "remote scalar fields replace the local record")
        expect(pulled.payload.jobs?.first?.preservation.unknownFields["localFutureField"] == nil,
               "whole-record replacement does not retain stale local-only fields")
        expect(pulled.payload.jobs?.first?.preservation.unknownFields["serverFutureField"]
            == .string("remote-only"),
               "whole-record replacement retains remote additive fields")
        expect(pulled.payload.expenses?.isEmpty == true,
               "remote tombstones remove the matching local record")
        expect(pulled.payload.invoices?.first?.payments?.contains(where: { $0.id == "local-cash" }) == true,
               "invoice merge retains a local-only payment")
        expect(pulled.payload.invoices?.first?.payments?.first(where: { $0.id == "local-cash" })?
            .preservation.unknownFields["futureReceipt"] == .string("retain-me"),
               "invoice merge retains unknown payment fields")
        expect(pulled.payload.invoices?.first?.paid == true
               && pulled.payload.invoices?.first?.paidAt == "2026-09-01",
               "merged payment ledgers rederive paid and paidAt")
        expect(pulled.payload.invoices?.first(where: { $0.id == "inv-legacy" })?.payments == nil,
               "a newly pulled legacy paid invoice remains in its legacy representation")
        expect(pulled.payload.bookingRequests?.first?.history?.count == 3,
               "booking history unions the local audit entry")
        expect(pulled.payload.bookingRequests?.first?.history?.last?
            .preservation.unknownFields["futureAudit"] == .string("retain-me"),
               "booking history retains unknown entry fields")
        expect(pulled.payload.settings?.businessName == "Ada Electric"
               && pulled.payload.settings?.providerKey == ""
               && pulled.payload.settings?.anthropicKey == ""
               && pulled.payload.settings?.groqKey == "",
               "remote settings load while credential fields are scrubbed")
        expect(pulled.payload.customerNotes?.count == 501,
               "initial sync drains a collection beyond one Data API page")

        let collectionRequests = loader.requests.filter {
            !["settings", "customer_notes"].contains(tableName($0))
        }
        expect(Set(collectionRequests.map(tableName)).count == 12,
               "all twelve production collection tables are pulled")
        expect(Set(collectionRequests.map(tableName)).contains("campaigns"), "Phase 33: the campaigns table is pulled")
        expect(pulled.payload.campaigns?.map(\.id) == ["cmp_3f6c2a10-8d4e-4b7a-9c1d-2e5f6a7b8c9d"],
               "Phase 33: a campaign row lands in the snapshot; a tombstone adds nothing")
        expect(pulled.payload.campaigns?.first?.segment.preservation.unknownFields["futureSegmentField"] != nil
               && pulled.payload.campaigns?.first?.recipients?.first?.preservation.unknownFields["futureRecipientField"] != nil,
               "Phase 33: a pulled campaign keeps unknown keys in its segment and recipients")
        expect(Set(collectionRequests.map(tableName)).contains("forms"), "Phase 20: the forms table is pulled")
        expect(pulled.payload.forms?.map(\.id) == ["fm1759420800000_k3x9", "fm1759420700000_z0"],
               "forms rows (instance and template) land in the snapshot; a tombstone adds nothing")
        expect(pulled.payload.forms?.first?.preservation.unknownFields["futureFormField"] != nil
               && pulled.payload.forms?.first?.items[4].kind == "signature",
               "a pulled form keeps unknown keys and an unknown item kind")
        expect(loader.requests.allSatisfy {
            $0.httpMethod == "GET"
                && $0.value(forHTTPHeaderField: "apikey") == "publishable-key"
                && $0.value(forHTTPHeaderField: "Authorization") == "Bearer private-access-token"
                && URLComponents(url: $0.url!, resolvingAgainstBaseURL: false)?
                    .queryItems?.contains(URLQueryItem(name: "user_id", value: "eq.\(subject)")) == true
        }, "every read is authenticated and explicitly owner-filtered")

        let wrongOwnerLoader = InitialSyncLoader { request in
            if tableName(request) == "jobs" {
                return (200, try JSONEncoder().encode([row(
                    id: "j_20260812_precision",
                    value: rich["job"]!,
                    userID: "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee"
                )]))
            }
            return (200, Data("[]".utf8))
        }
        do {
            _ = try await NativeSupabaseInitialSyncService(
                supabaseURL: URL(string: "https://project.supabase.co")!,
                publishableKey: "publishable-key",
                loader: wrongOwnerLoader
            ).pull(sessionBytes: session, expectedUserSubject: subject, localSnapshot: local)
            expect(false, "a mismatched response owner must fail closed")
        } catch NativeInitialSyncError.invalidResponse {
            expect(
                NativeSupabaseInitialSyncService.lastDiagnosticCode == "row-contract/jobs",
                "wrong-owner failures expose only a bounded diagnostic code"
            )
        }

        // One record that cannot be read must not keep the owner out of the rest.
        let incompleteLoader = InitialSyncLoader { request in
            tableName(request) == "jobs"
                ? (200, try JSONEncoder().encode([
                    row(id: "j_incomplete", value: .object(["id": .string("j_incomplete")])),
                    row(id: "j_20260812_precision", value: rich["job"]!)
                ]))
                : (200, Data("[]".utf8))
        }
        let withIncomplete = try await NativeSupabaseInitialSyncService(
            supabaseURL: URL(string: "https://project.supabase.co")!,
            publishableKey: "publishable-key",
            loader: incompleteLoader
        ).pullWithWatermarks(
            sessionBytes: session, expectedUserSubject: subject, localSnapshot: Canonical.Snapshot(payload: .init()))
        expect(withIncomplete.snapshot.payload.jobs?.map(\.id) == ["j_20260812_precision"],
               "the readable job loads beside an incomplete one")
        expect(withIncomplete.setAside == ["jobs": ["j_incomplete"]], "the incomplete job is reported, by table and id")

        let rejectedLoader = InitialSyncLoader { _ in (401, Data("{}".utf8)) }
        do {
            _ = try await NativeSupabaseInitialSyncService(
                supabaseURL: URL(string: "https://project.supabase.co")!,
                publishableKey: "publishable-key",
                loader: rejectedLoader
            ).pull(sessionBytes: session, expectedUserSubject: subject, localSnapshot: local)
            expect(false, "an unauthorized Data API response must not advance")
        } catch NativeInitialSyncError.rejectedSession {
            expect(
                NativeSupabaseInitialSyncService.lastDiagnosticCode == "http-response/jobs/401",
                "HTTP failures expose only a bounded table and status diagnostic"
            )
        }

        // Phase 18 (Tap to Pay): the device copy and the webhook copy of the SAME
        // `stripe_<pi>` entry both exist. They share an id and identical bytes, so
        // the merge keeps ONE entry and the invoice is credited once.
        func tapEntry(voidedAt: String? = nil) -> Canonical.JSONValue {
            var fields: [String: Canonical.JSONValue] = [
                "id": .string("stripe_pi_tap_1"), "amount": .number(Decimal(120)), "date": .string("2026-10-13"),
                "method": .string("stripe"), "stripePaymentIntentId": .string("pi_tap_1"), "channel": .string("card_present"),
            ]
            if let voidedAt { fields["voidedAt"] = .string(voidedAt) }
            return .object(fields)
        }
        func tapInvoice(_ payments: [Canonical.JSONValue]) -> Canonical.JSONValue {
            var fields = invoiceFields
            fields["id"] = .string("inv_tap"); fields["amount"] = .number(Decimal(120))
            fields["paid"] = .bool(false); fields["paidAt"] = .null
            fields["payments"] = .array(payments)
            return .object(fields)
        }
        func tapPull(local localPayments: [Canonical.JSONValue]?, remote remotePayments: [Canonical.JSONValue]) async throws -> Canonical.Invoice? {
            let localSnapshot = Canonical.Snapshot(payload: .init(
                invoices: try localPayments.map { [try decoded(Canonical.Invoice.self, tapInvoice($0))] } ?? []))
            let tapLoader = InitialSyncLoader { request in
                tableName(request) == "invoices"
                    ? (200, try JSONEncoder().encode([row(id: "inv_tap", value: tapInvoice(remotePayments))]))
                    : (200, Data("[]".utf8))
            }
            let result = try await NativeSupabaseInitialSyncService(
                supabaseURL: URL(string: "https://project.supabase.co")!,
                publishableKey: "publishable-key", loader: tapLoader
            ).pull(sessionBytes: session, expectedUserSubject: subject, localSnapshot: localSnapshot)
            return result.payload.invoices?.first { $0.id == "inv_tap" }
        }
        func credited(_ invoice: Canonical.Invoice?) -> Decimal {
            (invoice?.payments ?? []).reduce(Decimal.zero) { $0 + ($1.voidedAt == nil ? $1.amount : 0) }
        }
        let both = try await tapPull(local: [tapEntry()], remote: [tapEntry()])
        expect(both?.payments?.count == 1 && both?.payments?.first?.id == "stripe_pi_tap_1",
               "Phase 18: the device copy and the webhook copy of one stripe_<pi> entry merge into ONE entry")
        expect(credited(both) == 120 && both?.paid == true && both?.paidAt == "2026-10-13",
               "Phase 18: the invoice is credited once (120, not 240) and settles on the payment's day")
        expect(both?.payments?.first?.preservation.unknownFields["channel"] == .string("card_present")
               && both?.payments?.first?.preservation.unknownFields["stripePaymentIntentId"] == .string("pi_tap_1"),
               "Phase 18: the merged entry keeps channel and the intent id")
        let webhookFirst = try await tapPull(local: nil, remote: [tapEntry()])
        expect(webhookFirst?.payments?.count == 1 && credited(webhookFirst) == 120,
               "Phase 18: a webhook-only copy pulled to a device that has none books once")
        let voidedHere = try await tapPull(local: [tapEntry(voidedAt: "2026-10-14T10:00:00Z")], remote: [tapEntry()])
        expect(voidedHere?.payments?.count == 1 && voidedHere?.payments?.first?.voidedAt != nil
               && credited(voidedHere) == 0 && voidedHere?.paid == false,
               "Phase 18: a void on the device wins over the webhook's live copy (one entry, nothing credited)")

        if failures == 0 { print("PASS: native initial sync tests") }
        else { exit(1) }
    }
}
