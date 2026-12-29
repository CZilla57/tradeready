import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

private final class PushLoader: NativeMutationPushHTTPLoading {
    var requests: [URLRequest] = []
    var respond: (URLRequest) -> Int

    init(respond: @escaping (URLRequest) -> Int) {
        self.respond = respond
    }

    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        requests.append(request)
        let status = respond(request)
        let response = HTTPURLResponse(
            url: request.url!, statusCode: status, httpVersion: nil,
            headerFields: ["Content-Type": "application/json"]
        )!
        return (Data("".utf8), response)
    }
}

/// Phase 12 (12.00b.2-L, P12-017): a loader that also answers a body, for
/// the guarded upsert's `return=representation` reply.
private final class BodyLoader: NativeMutationPushHTTPLoading {
    var requests: [URLRequest] = []
    var respond: (URLRequest) -> (Int, String)

    init(respond: @escaping (URLRequest) -> (Int, String)) {
        self.respond = respond
    }

    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        requests.append(request)
        let (status, body) = respond(request)
        let response = HTTPURLResponse(
            url: request.url!, statusCode: status, httpVersion: nil,
            headerFields: ["Content-Type": "application/json"]
        )!
        return (Data(body.utf8), response)
    }
}

@main
struct MutationPushTests {
    static func main() async throws {
        var failures = 0
        func expect(_ condition: @autoclosure () -> Bool, _ label: String) {
            if !condition() { failures += 1; print("FAIL: \(label)") }
        }

        let subject = "11111111-2222-3333-4444-555555555555"
        let session = try JSONSerialization.data(withJSONObject: [
            "access_token": "private-access-token",
            "refresh_token": "private-refresh-token"
        ], options: [.sortedKeys])
        let url = URL(string: "https://project.supabase.co")!

        func table(_ request: URLRequest) -> String {
            request.url!.pathComponents.last!.components(separatedBy: "?").first!
        }
        func body(_ request: URLRequest) -> Canonical.JSONValue? {
            guard let data = request.httpBody else { return nil }
            return try? JSONDecoder().decode(Canonical.JSONValue.self, from: data)
        }
        func fields(_ value: Canonical.JSONValue?) -> [String: Canonical.JSONValue]? {
            guard case let .object(fields)? = value else { return nil }
            return fields
        }
        func queryValue(_ request: URLRequest, _ name: String) -> String? {
            URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?
                .queryItems?.first(where: { $0.name == name })?.value
        }
        func item(
            _ table: String, _ op: Canonical.MutationOp, _ id: String,
            _ payload: Canonical.JSONValue?
        ) -> Canonical.MutationItem {
            Canonical.MutationItem(table: table, op: op, recordId: id, payload: payload, ts: "2026-09-11T00:00:00.000Z")
        }
        func jobBlob(_ id: String) -> Canonical.JSONValue {
            .object(["id": .string(id), "title": .string("Panel upgrade")])
        }

        // Collection upsert wire contract.
        let okLoader = PushLoader { _ in 201 }
        let service = NativeSupabaseMutationPushService(
            supabaseURL: url, publishableKey: "publishable-key", allowsWrites: true,
            loader: okLoader
        )
        let jobsOutcome = try await service.push(
            sessionBytes: session, expectedUserSubject: subject,
            items: [item("jobs", .upsert, "j1", jobBlob("j1"))]
        )
        expect(jobsOutcome.pushedCount == 1 && jobsOutcome.remaining.isEmpty,
               "a successful upsert is pushed and dropped from the queue")
        let jobsRequest = okLoader.requests[0]
        expect(jobsRequest.httpMethod == "POST" && table(jobsRequest) == "jobs",
               "a collection upsert POSTs to the collection table")
        expect(jobsRequest.value(forHTTPHeaderField: "apikey") == "publishable-key"
               && jobsRequest.value(forHTTPHeaderField: "Authorization") == "Bearer private-access-token",
               "every write is authenticated with the publishable key and bearer token")
        expect(jobsRequest.value(forHTTPHeaderField: "Prefer") == "resolution=merge-duplicates,return=minimal",
               "collection upserts use an idempotent merge-duplicates upsert")
        let jobsFields = fields(body(jobsRequest))
        expect(jobsFields?["id"] == .string("j1")
               && jobsFields?["user_id"] == .string(subject)
               && jobsFields?["data"] == jobBlob("j1")
               && jobsFields?["deleted"] == .bool(false),
               "the collection row wraps the blob under data with an owner and deleted flag")
        expect(jobsFields?["updated_at"] == nil,
               "the client never sends updated_at; the database stamps it authoritatively")

        // Settings upsert scrubs secure credential fields.
        let settingsLoader = PushLoader { _ in 200 }
        _ = try await NativeSupabaseMutationPushService(
            supabaseURL: url, publishableKey: "publishable-key", allowsWrites: true,
            loader: settingsLoader
        ).push(
            sessionBytes: session, expectedUserSubject: subject,
            items: [item("settings", .upsert, "settings", .object([
                "businessName": .string("Ada Electric"),
                "providerKey": .string("secret"),
                "anthropicKey": .string("secret"),
                "groqKey": .string("secret")
            ]))]
        )
        let settingsRequest = settingsLoader.requests[0]
        let settingsData = fields(fields(body(settingsRequest))?["data"])
        expect(fields(body(settingsRequest))?["user_id"] == .string(subject),
               "settings is keyed by the owner")
        expect(settingsData?["businessName"] == .string("Ada Electric"),
               "settings upsert carries plain business fields")
        expect(settingsData?["providerKey"] == nil && settingsData?["anthropicKey"] == nil
               && settingsData?["groqKey"] == nil,
               "settings upsert scrubs every secure credential field before sending")

        // Customer note upsert wire contract.
        let notesLoader = PushLoader { _ in 201 }
        _ = try await NativeSupabaseMutationPushService(
            supabaseURL: url, publishableKey: "publishable-key", allowsWrites: true,
            loader: notesLoader
        ).push(
            sessionBytes: session, expectedUserSubject: subject,
            items: [item("customer_notes", .upsert, "cust-key-1", .string("Prefers morning visits"))]
        )
        let notesFields = fields(body(notesLoader.requests[0]))
        expect(notesFields?["user_id"] == .string(subject)
               && notesFields?["customer_key"] == .string("cust-key-1")
               && notesFields?["note"] == .string("Prefers morning visits"),
               "a customer note upsert sends owner, customer_key, and note")

        // Soft delete wire contract.
        let deleteLoader = PushLoader { _ in 204 }
        let deleteOutcome = try await NativeSupabaseMutationPushService(
            supabaseURL: url, publishableKey: "publishable-key", allowsWrites: true,
            loader: deleteLoader
        ).push(
            sessionBytes: session, expectedUserSubject: subject,
            items: [item("jobs", .delete, "j1", nil)]
        )
        let deleteRequest = deleteLoader.requests[0]
        expect(deleteRequest.httpMethod == "PATCH", "a delete is a soft update, not a hard DELETE")
        expect(queryValue(deleteRequest, "id") == "eq.j1"
               && queryValue(deleteRequest, "user_id") == "eq.\(subject)",
               "a delete is scoped to the exact record and its owner")
        expect(fields(body(deleteRequest))?["deleted"] == .bool(true),
               "a delete sets the soft-delete flag")
        expect(deleteOutcome.pushedCount == 1 && deleteOutcome.remaining.isEmpty,
               "a successful delete is dropped from the queue")

        // Ownership guard: a blob whose id disagrees with the queued id is
        // dropped fail-closed and never sent.
        let mismatchLoader = PushLoader { _ in 201 }
        let mismatchOutcome = try await NativeSupabaseMutationPushService(
            supabaseURL: url, publishableKey: "publishable-key", allowsWrites: true,
            loader: mismatchLoader
        ).push(
            sessionBytes: session, expectedUserSubject: subject,
            items: [item("jobs", .upsert, "j1", jobBlob("DIFFERENT"))]
        )
        expect(mismatchLoader.requests.isEmpty, "a record-id/blob-id mismatch is never sent to the server")
        expect(mismatchOutcome.remaining.isEmpty && mismatchOutcome.pushedCount == 0
               && mismatchOutcome.failedTables == ["jobs"],
               "an unsendable record is dropped rather than wedging the queue")
        expect(mismatchOutcome.lastDiagnosticCode == "record-contract/jobs",
               "a contract failure exposes only a bounded diagnostic code")
        // Phase 12 (12.02, charter TH-5): the dropped change is handed back
        // as discarded, so the pass can report it remotely; an accepted one
        // never is.
        expect(mismatchOutcome.discarded == [item("jobs", .upsert, "j1", jobBlob("DIFFERENT"))],
               "12.02 TH-5: the unsendable change is returned as discarded")
        expect(jobsOutcome.discarded.isEmpty, "12.02 TH-5: an accepted change is never discarded")

        // Transient failure retains the item for retry.
        let failLoader = PushLoader { _ in 500 }
        let failOutcome = try await NativeSupabaseMutationPushService(
            supabaseURL: url, publishableKey: "publishable-key", allowsWrites: true,
            loader: failLoader
        ).push(
            sessionBytes: session, expectedUserSubject: subject,
            items: [item("jobs", .upsert, "j1", jobBlob("j1"))]
        )
        expect(failOutcome.remaining.count == 1 && failOutcome.pushedCount == 0
               && failOutcome.authRejected == false && failOutcome.failedTables == ["jobs"],
               "a transient server failure retains the item without flagging auth")

        // Auth rejection flags the session for refresh and retains the item.
        let authLoader = PushLoader { _ in 401 }
        let authOutcome = try await NativeSupabaseMutationPushService(
            supabaseURL: url, publishableKey: "publishable-key", allowsWrites: true,
            loader: authLoader
        ).push(
            sessionBytes: session, expectedUserSubject: subject,
            items: [item("jobs", .upsert, "j1", jobBlob("j1"))]
        )
        expect(authOutcome.authRejected && authOutcome.remaining.count == 1,
               "an unauthorized response flags the session for refresh and retains the item")
        expect(authOutcome.lastDiagnosticCode == "http-response/jobs/401",
               "an HTTP failure exposes only a bounded table and status diagnostic")

        // Partial progress: successes drop, failures (by table) are retained.
        let partialLoader = PushLoader { request in table(request) == "invoices" ? 500 : 201 }
        let partialOutcome = try await NativeSupabaseMutationPushService(
            supabaseURL: url, publishableKey: "publishable-key", allowsWrites: true,
            loader: partialLoader
        ).push(
            sessionBytes: session, expectedUserSubject: subject,
            items: [
                item("jobs", .upsert, "j1", jobBlob("j1")),
                item("invoices", .upsert, "inv1", .object(["id": .string("inv1")])),
                item("customers", .upsert, "c1", .object(["id": .string("c1")]))
            ]
        )
        expect(partialOutcome.pushedCount == 2, "successful items in a mixed push are pushed")
        expect(partialOutcome.remaining.map(\.recordId) == ["inv1"],
               "only the failed item is retained for retry")
        expect(partialOutcome.failedTables == ["invoices"], "the failed table is reported once")

        // An empty queue makes no requests.
        let emptyLoader = PushLoader { _ in 201 }
        let emptyOutcome = try await NativeSupabaseMutationPushService(
            supabaseURL: url, publishableKey: "publishable-key", allowsWrites: true,
            loader: emptyLoader
        ).push(sessionBytes: session, expectedUserSubject: subject, items: [])
        expect(emptyLoader.requests.isEmpty && emptyOutcome == NativeMutationPushOutcome(
            remaining: [], pushedCount: 0, failedTables: [], authRejected: false, lastDiagnosticCode: nil
        ), "an empty queue is a no-op push")

        // The environment boundary is evaluated before credentials or any
        // request construction, so an unsafe build cannot leak a queued write.
        let blockedLoader = PushLoader { _ in 201 }
        do {
            _ = try await NativeSupabaseMutationPushService(
                supabaseURL: url, publishableKey: "publishable-key", allowsWrites: false,
                loader: blockedLoader
            ).push(
                sessionBytes: session, expectedUserSubject: subject,
                items: [item("jobs", .upsert, "j1", jobBlob("j1"))]
            )
            expect(false, "an environment-blocked push must fail closed")
        } catch NativeMutationPushError.productionWriteBlocked {
            expect(blockedLoader.requests.isEmpty,
                   "an environment-blocked push sends no network request")
        }

        // Pre-flight validation throws before any request.
        do {
            _ = try await NativeSupabaseMutationPushService(
                supabaseURL: URL(string: "http://project.supabase.co")!,
                publishableKey: "publishable-key", allowsWrites: true,
                loader: PushLoader { _ in 201 }
            ).push(sessionBytes: session, expectedUserSubject: subject, items: [item("jobs", .upsert, "j1", jobBlob("j1"))])
            expect(false, "a non-https endpoint must fail closed")
        } catch NativeMutationPushError.invalidConfiguration {
            expect(true, "a non-https endpoint fails closed")
        }

        do {
            _ = try await NativeSupabaseMutationPushService(
                supabaseURL: url, publishableKey: "publishable-key", allowsWrites: true,
                loader: PushLoader { _ in 201 }
            ).push(
                sessionBytes: Data(#"{"refresh_token":"x"}"#.utf8),
                expectedUserSubject: subject,
                items: [item("jobs", .upsert, "j1", jobBlob("j1"))]
            )
            expect(false, "a session without an access token must fail closed")
        } catch NativeMutationPushError.malformedSession {
            expect(true, "a session without an access token fails closed")
        }

        // Phase 12 (12.00b.1, I2): the status → class table, one pure function.
        // A 403 is rejected only for a change that got a 403 before the
        // pass's one successful refresh (the Bool column, per change: review
        // M1); 408, 425, 429, 5xx, 3xx and every non-response stay transient.
        typealias Class = NativeMutationPushResponseClass
        let classTable: [(NativeMutationPushResponse, Bool, Class)] = [
            (.http(statusCode: 200), false, .accepted), (.http(statusCode: 201), false, .accepted),
            (.http(statusCode: 204), true, .accepted), (.http(statusCode: 299), false, .accepted),
            (.http(statusCode: 301), false, .transient), (.http(statusCode: 304), true, .transient),
            (.http(statusCode: 400), false, .rejected), (.http(statusCode: 400), true, .rejected),
            (.http(statusCode: 401), false, .authRejected), (.http(statusCode: 401), true, .authRejected),
            (.http(statusCode: 403), false, .authRejected), (.http(statusCode: 403), true, .rejected),
            (.http(statusCode: 404), false, .rejected), (.http(statusCode: 409), false, .rejected),
            (.http(statusCode: 413), false, .rejected), (.http(statusCode: 422), false, .rejected),
            (.http(statusCode: 422), true, .rejected), (.http(statusCode: 405), false, .rejected),
            (.http(statusCode: 408), false, .transient), (.http(statusCode: 408), true, .transient),
            (.http(statusCode: 425), false, .transient), (.http(statusCode: 429), false, .transient),
            (.http(statusCode: 429), true, .transient),
            (.http(statusCode: 500), false, .transient), (.http(statusCode: 502), true, .transient),
            (.http(statusCode: 503), false, .transient), (.http(statusCode: 504), false, .transient),
            (.http(statusCode: 100), false, .transient), (.http(statusCode: 600), false, .transient),
            (.transportError, false, .transient), (.transportError, true, .transient),
            (.nonHTTP, false, .transient), (.nonHTTP, true, .transient),
        ]
        for (response, forbiddenBefore, expected) in classTable {
            let actual = NativeMutationPushClassification.classify(response, forbiddenBeforeRefresh: forbiddenBefore)
            expect(actual == expected, "classify \(response) forbiddenBeforeRefresh=\(forbiddenBefore) is \(expected) (got \(actual))")
        }

        // A rejected change leaves the remainder: it is returned once, with its
        // status, beside the pushed and retained items. It is not a failed
        // table, and the diagnostic is the bounded rejected/<table>/<status>.
        let rejectLoader = PushLoader { request in
            switch table(request) {
            case "invoices": 422
            case "customers": 503
            default: 201
            }
        }
        let invoiceItem = item("invoices", .upsert, "inv1", .object(["id": .string("inv1")]))
        let rejectOutcome = try await NativeSupabaseMutationPushService(
            supabaseURL: url, publishableKey: "publishable-key", allowsWrites: true, loader: rejectLoader
        ).push(
            sessionBytes: session, expectedUserSubject: subject,
            items: [
                item("jobs", .upsert, "j1", jobBlob("j1")),
                invoiceItem,
                item("customers", .upsert, "c1", .object(["id": .string("c1")])),
            ]
        )
        expect(rejectOutcome.pushedCount == 1, "rejection: the accepted item is pushed")
        expect(rejectOutcome.rejected == [NativeMutationRejection(item: invoiceItem, statusCode: 422)],
               "rejection: the refused item is returned once with its status")
        expect(rejectOutcome.remaining.map(\.recordId) == ["c1"],
               "rejection: only the transient item is retained in the remainder")
        expect(rejectOutcome.failedTables == ["customers"] && !rejectOutcome.authRejected,
               "rejection: a refused table is not a failed table and never flags auth")
        expect(rejectOutcome.lastDiagnosticCode == "rejected/invoices/422",
               "rejection: the bounded rejected/<table>/<status> diagnostic")

        // The first 403 keeps the auth path and reports the change's key; the
        // same change's 403 on the push after one refresh is a rejection.
        let forbiddenLoader = PushLoader { _ in 403 }
        let forbiddenService = NativeSupabaseMutationPushService(
            supabaseURL: url, publishableKey: "publishable-key", allowsWrites: true, loader: forbiddenLoader
        )
        let jobItem = item("jobs", .upsert, "j1", jobBlob("j1"))
        let firstForbidden = try await forbiddenService.push(
            sessionBytes: session, expectedUserSubject: subject, items: [jobItem]
        )
        expect(firstForbidden.authRejected && firstForbidden.remaining == [jobItem] && firstForbidden.rejected.isEmpty,
               "403: the first 403 keeps the auth-refresh path")
        expect(firstForbidden.forbiddenKeys == ["jobs/j1"], "403: the first 403 reports the change's record key")
        let repeatedForbidden = try await forbiddenService.push(
            sessionBytes: session, expectedUserSubject: subject, items: [jobItem], forbiddenBeforeRefresh: ["jobs/j1"]
        )
        expect(!repeatedForbidden.authRejected && repeatedForbidden.remaining.isEmpty
               && repeatedForbidden.rejected == [NativeMutationRejection(item: jobItem, statusCode: 403)],
               "403: a 403 that repeats after one refresh is a rejection")
        expect(repeatedForbidden.lastDiagnosticCode == "rejected/jobs/403",
               "403: the repeated 403 reports rejected/jobs/403")
        let repeatedUnauthorized = try await NativeSupabaseMutationPushService(
            supabaseURL: url, publishableKey: "publishable-key", allowsWrites: true, loader: PushLoader { _ in 401 }
        ).push(sessionBytes: session, expectedUserSubject: subject, items: [jobItem], forbiddenBeforeRefresh: ["jobs/j1"])
        expect(repeatedUnauthorized.authRejected && repeatedUnauthorized.rejected.isEmpty,
               "401: a 401 after a refresh stays on the auth path (the coordinator refreshes once per pass)")
        expect(repeatedUnauthorized.forbiddenKeys.isEmpty, "401: a 401 is not reported as a 403")

        // Fix round 1 (review M1): per change. On the retry both changes get a
        // 403, but only j1 got one before the refresh: j1 is refused, and j2's
        // first 403 keeps the auth path (it stays queued and reports its key).
        let secondJob = item("jobs", .upsert, "j2", jobBlob("j2"))
        let mixedForbidden = try await forbiddenService.push(
            sessionBytes: session, expectedUserSubject: subject, items: [jobItem, secondJob],
            forbiddenBeforeRefresh: ["jobs/j1"]
        )
        expect(mixedForbidden.rejected == [NativeMutationRejection(item: jobItem, statusCode: 403)],
               "403 per change: only the change whose 403 repeated is refused")
        expect(mixedForbidden.remaining == [secondJob] && mixedForbidden.authRejected,
               "403 per change: a change's first 403 on the retry stays queued on the auth path")
        expect(mixedForbidden.forbiddenKeys == ["jobs/j2"],
               "403 per change: the retry reports only the new 403's key")

        // Phase 12 12.00b.2-D (L286.1): no native-private key reaches the
        // server. The request builder drops every `__native*` object key from
        // an upsert body, at any depth and for every table. Other keys, and
        // string values that merely contain the prefix, are sent unchanged.
        func nativeKeys(_ value: Canonical.JSONValue?) -> [String] {
            switch value {
            case let .object(fields)?:
                return fields.flatMap { key, nested in
                    (key.hasPrefix("__native") ? [key] : []) + nativeKeys(nested)
                }
            case let .array(values)?:
                return values.flatMap { nativeKeys($0) }
            default:
                return []
            }
        }
        let markedSession: Canonical.JSONValue = .object([
            "start": .string("2026-08-03T09:00:00.000Z"), "end": .string("2026-08-03T11:00:00.000Z"),
            "__nativeWidgetStartActionID": .string("start-1"), "__nativeWidgetStopActionID": .string("stop-1"),
        ])
        let markedJob: Canonical.JSONValue = .object([
            "id": .string("j1"), "title": .string("__native in a value is data"),
            "__nativeJobFlag": .bool(true), "__other": .string("kept"),
            "timeSessions": .array([markedSession]),
            "future": .object(["nested": .array([.object(["__nativeDeep": .number(1), "keep": .number(2)])])]),
        ])
        let markedInvoice = item("invoices", .upsert, "inv9", .object(["id": .string("inv9"), "__nativeFlag": .string("x")]))
        let stripLoader = PushLoader { request in table(request) == "invoices" ? 422 : 201 }
        let stripOutcome = try await NativeSupabaseMutationPushService(
            supabaseURL: url, publishableKey: "publishable-key", allowsWrites: true, loader: stripLoader
        ).push(
            sessionBytes: session, expectedUserSubject: subject,
            items: [
                item("jobs", .upsert, "j1", markedJob),
                item("settings", .upsert, "settings", .object([
                    "businessName": .string("Ada Electric"), "__nativeSettingsFlag": .bool(true),
                ])),
                item("customer_notes", .upsert, "cust-key-1", .string("__nativeWidgetStartActionID in a note is text")),
                markedInvoice,
                item("jobs", .delete, "j2", nil),
            ]
        )
        expect(stripLoader.requests.count == 5, "L286.1: sanity: every change was sent")
        for request in stripLoader.requests {
            expect(body(request) != nil && nativeKeys(body(request)).isEmpty,
                   "L286.1: the \(request.httpMethod ?? "?") \(table(request)) body has no __native key (got \(nativeKeys(body(request))))")
        }
        let strippedJob = fields(fields(body(stripLoader.requests[0]))?["data"])
        let strippedSession = fields({ () -> Canonical.JSONValue? in
            if case let .array(sessions)? = strippedJob?["timeSessions"] { return sessions.first }
            return nil
        }())
        expect(strippedJob?["id"] == .string("j1") && strippedJob?["title"] == .string("__native in a value is data")
               && strippedJob?["__other"] == .string("kept"),
               "L286.1: the job's other keys, and a value containing the prefix, are sent unchanged")
        expect(strippedSession == ["start": .string("2026-08-03T09:00:00.000Z"), "end": .string("2026-08-03T11:00:00.000Z")],
               "L286.1: the time session is sent without its replay markers")
        expect(strippedJob?["future"] == .object(["nested": .array([.object(["keep": .number(2)])])]),
               "L286.1: a native key nested inside an unknown field is dropped too")
        expect(fields(fields(body(stripLoader.requests[1]))?["data"]) == ["businessName": .string("Ada Electric")],
               "L286.1: settings are sent without a native key")
        expect(fields(body(stripLoader.requests[2]))?["note"] == .string("__nativeWidgetStartActionID in a note is text"),
               "L286.1: a customer note's text is sent unchanged")
        expect(fields(body(stripLoader.requests[4])) == ["deleted": .bool(true)],
               "L286.1: a delete body is the constant soft-delete flag")
        expect(stripOutcome.pushedCount == 4
               && stripOutcome.rejected == [NativeMutationRejection(item: markedInvoice, statusCode: 422)],
               "L286.1: a refused change is returned exactly as queued (the rejected store is local and Retry pushes through this builder)")

        // Phase 12 (12.00b.2-L, P12-017): a guarded upsert is a PATCH of the
        // row's data onto the row this device pulled, and the reply's rows
        // tell a write from a row that has moved on.
        let since = "2026-09-27T10:00:00.123456+00:00"
        func guarded(_ table: String, _ id: String, _ payload: Canonical.JSONValue) -> Canonical.MutationItem {
            Canonical.MutationItem(table: table, op: .upsert, recordId: id, payload: payload,
                                   ts: "2026-09-27T10:01:00.000Z", ifUnchangedSince: since)
        }
        let stamp: Canonical.JSONValue = .object([
            "id": .string("r1"), "status": .string("booked"), "convertedJobId": .string("jbk_r1"),
            "__nativeFlag": .bool(true),
        ])
        let stamped = guarded("bookingRequests", "r1", stamp)
        let written = BodyLoader { _ in (200, #"[{"id":"r1"}]"#) }
        let writtenOutcome = try await NativeSupabaseMutationPushService(
            supabaseURL: url, publishableKey: "publishable-key", allowsWrites: true, loader: written
        ).push(sessionBytes: session, expectedUserSubject: subject, items: [stamped])
        let guardedRequest = written.requests[0]
        expect(guardedRequest.httpMethod == "PATCH" && table(guardedRequest) == "bookingRequests",
               "P12-017: a guarded upsert PATCHes the collection table")
        expect(queryValue(guardedRequest, "user_id") == "eq.\(subject)" && queryValue(guardedRequest, "id") == "eq.r1"
               && queryValue(guardedRequest, "select") == "id",
               "P12-017: …the owner's row by id, returning its id")
        expect(queryValue(guardedRequest, "updated_at") == "lte.\(since)",
               "P12-017: …only while the row's updated_at is at or before the guard")
        expect(guardedRequest.url?.absoluteString.contains("updated_at=lte.2026-09-27T10:00:00.123456%2B00:00") == true,
               "P12-017: …with the offset's + percent-encoded (a bare + reads as a space)")
        expect(guardedRequest.value(forHTTPHeaderField: "Prefer") == "return=representation"
               && guardedRequest.value(forHTTPHeaderField: "apikey") == "publishable-key"
               && guardedRequest.value(forHTTPHeaderField: "Authorization") == "Bearer private-access-token",
               "P12-017: …authenticated, asking for the rows it wrote")
        expect(fields(body(guardedRequest)) == ["data": .object([
            "id": .string("r1"), "status": .string("booked"), "convertedJobId": .string("jbk_r1"),
        ])], "P12-017: the body is the record's data only, without native-private keys (no updated_at, no deleted)")
        expect(writtenOutcome.pushedCount == 1 && writtenOutcome.remaining.isEmpty && writtenOutcome.superseded.isEmpty,
               "P12-017: a row written is pushed")

        let movedOn = BodyLoader { _ in (200, "[]") }
        let movedOnOutcome = try await NativeSupabaseMutationPushService(
            supabaseURL: url, publishableKey: "publishable-key", allowsWrites: true, loader: movedOn
        ).push(sessionBytes: session, expectedUserSubject: subject, items: [stamped])
        expect(movedOnOutcome.superseded == [stamped] && movedOnOutcome.pushedCount == 0
               && movedOnOutcome.remaining.isEmpty && movedOnOutcome.rejected.isEmpty && movedOnOutcome.discarded.isEmpty
               && movedOnOutcome.failedTables.isEmpty,
               "P12-017: no row written (the row moved on) supersedes the change: dropped, not retried or refused")

        // An insert-only change adds the row when there is none and leaves an
        // existing one alone.
        let generated = Canonical.MutationItem(
            table: "invoices", op: .upsert, recordId: "inv1_a", payload: .object(["id": .string("inv1_a")]),
            ts: "2026-09-27T10:01:00.000Z", insertOnly: true)
        for (rows, isNew) in [(#"[{"id":"inv1_a"}]"#, true), ("[]", false)] {
            let loader = BodyLoader { _ in (201, rows) }
            let outcome = try await NativeSupabaseMutationPushService(
                supabaseURL: url, publishableKey: "publishable-key", allowsWrites: true, loader: loader
            ).push(sessionBytes: session, expectedUserSubject: subject, items: [generated])
            let request = loader.requests[0]
            expect(request.httpMethod == "POST" && queryValue(request, "select") == "id"
                   && request.value(forHTTPHeaderField: "Prefer") == "resolution=ignore-duplicates,return=representation",
                   "insert-only: a POST that ignores an existing row and says whether it wrote")
            expect(outcome.pushedCount == (isNew ? 1 : 0) && outcome.superseded == (isNew ? [] : [generated])
                   && outcome.remaining.isEmpty && outcome.rejected.isEmpty,
                   "insert-only: \(isNew ? "a new row is pushed" : "an existing row supersedes the change")")
        }

        let unreadable = BodyLoader { _ in (204, "") }
        let unreadableOutcome = try await NativeSupabaseMutationPushService(
            supabaseURL: url, publishableKey: "publishable-key", allowsWrites: true, loader: unreadable
        ).push(sessionBytes: session, expectedUserSubject: subject, items: [stamped])
        expect(unreadableOutcome.remaining == [stamped] && unreadableOutcome.superseded.isEmpty,
               "P12-017: a 2xx that does not say what it wrote keeps the change queued")

        let refusedGuard = BodyLoader { _ in (400, #"{"message":"bad filter"}"#) }
        let refusedGuardOutcome = try await NativeSupabaseMutationPushService(
            supabaseURL: url, publishableKey: "publishable-key", allowsWrites: true, loader: refusedGuard
        ).push(sessionBytes: session, expectedUserSubject: subject, items: [stamped])
        expect(refusedGuardOutcome.rejected == [NativeMutationRejection(item: stamped, statusCode: 400)],
               "P12-017: a refused guarded upsert is refused as queued (Retry keeps the guard)")

        let notesGuard = BodyLoader { _ in (200, "[]") }
        let notesGuardOutcome = try await NativeSupabaseMutationPushService(
            supabaseURL: url, publishableKey: "publishable-key", allowsWrites: true, loader: notesGuard
        ).push(sessionBytes: session, expectedUserSubject: subject,
               items: [guarded("settings", "settings", .object(["businessName": .string("Ada")])),
                       guarded("jobs", "j1", jobBlob("j2"))])
        expect(notesGuard.requests.isEmpty && notesGuardOutcome.discarded.count == 2,
               "P12-017: a guard outside the collection tables, or on a blob whose id disagrees, is never sent")

        // Phase 20: `forms` is a blob collection like `jobPhotos`: an upsert
        // POSTs the id/data/deleted row with merge-duplicates and a delete is
        // the owner-scoped soft delete. A table outside the set is discarded
        // unsent, so this proves the classification, not just the transport.
        let formBlob: Canonical.JSONValue = .object([
            "id": .string("fm1759420800000_k3x9"), "kind": .string("instance"), "jobId": .string("j1"),
            "title": .string("Electrical safety inspection"), "createdAt": .string("2026-10-02T16:00:00.000Z"),
            "items": .array([.object(["id": .string("fi_1"), "kind": .string("check"), "label": .string("Panel photo"),
                                      "checked": .bool(true), "__nativeDraft": .bool(true)])]),
        ])
        let formsLoader = PushLoader { _ in 201 }
        let formsOutcome = try await NativeSupabaseMutationPushService(
            supabaseURL: url, publishableKey: "publishable-key", allowsWrites: true, loader: formsLoader
        ).push(sessionBytes: session, expectedUserSubject: subject, items: [
            item("forms", .upsert, "fm1759420800000_k3x9", formBlob),
            item("forms", .delete, "fm1_gone", nil),
            item("formsV2", .upsert, "fm2_x", .object(["id": .string("fm2_x")])),
        ])
        expect(formsLoader.requests.count == 2 && formsOutcome.pushedCount == 2,
               "Phase 20: a forms upsert and delete are sent")
        expect(formsOutcome.discarded.map(\.table) == ["formsV2"], "Phase 20: a table outside the collections is never sent")
        let formUpsert = formsLoader.requests[0]
        let formFields = fields(body(formUpsert))
        expect(formUpsert.httpMethod == "POST" && table(formUpsert) == "forms"
               && formUpsert.value(forHTTPHeaderField: "Prefer") == "resolution=merge-duplicates,return=minimal",
               "Phase 20: a forms upsert is an idempotent merge-duplicates POST to forms")
        expect(formFields?["id"] == .string("fm1759420800000_k3x9") && formFields?["user_id"] == .string(subject)
               && formFields?["deleted"] == .bool(false) && formFields?["updated_at"] == nil,
               "Phase 20: the forms row wraps the blob with its owner")
        guard case let .array(sentItems)? = fields(formFields?["data"])?["items"],
              case let .object(sentItem)? = sentItems.first
        else { expect(false, "Phase 20: the form blob is sent under data"); return }
        expect(sentItem["checked"] == .bool(true) && sentItem["__nativeDraft"] == nil,
               "Phase 20: the form blob is sent without native-private keys")
        let formDelete = formsLoader.requests[1]
        expect(formDelete.httpMethod == "PATCH" && table(formDelete) == "forms"
               && queryValue(formDelete, "id") == "eq.fm1_gone" && queryValue(formDelete, "user_id") == "eq.\(subject)"
               && fields(body(formDelete)) == ["deleted": .bool(true)],
               "Phase 20: a forms delete is the owner-scoped soft delete")
        let formGuard = BodyLoader { _ in (200, #"[{"id":"fm1759420800000_k3x9"}]"#) }
        let formGuardOutcome = try await NativeSupabaseMutationPushService(
            supabaseURL: url, publishableKey: "publishable-key", allowsWrites: true, loader: formGuard
        ).push(sessionBytes: session, expectedUserSubject: subject,
               items: [guarded("forms", "fm1759420800000_k3x9", formBlob)])
        expect(formGuard.requests.first?.httpMethod == "PATCH" && formGuardOutcome.pushedCount == 1,
               "Phase 20: forms accepts a guarded upsert like every collection")

        // Phase 33: `campaigns` is a blob collection too.
        let campaignBlob: Canonical.JSONValue = .object([
            "id": .string("cmp_1"), "name": .string("Fall tune-up"), "code": .string("04hmasw9nf6yy41j"),
            "createdAt": .string("2026-10-03T15:00:00.000Z"), "status": .string("sending"),
            "recipients": .array([.object(["customerId": .string("c1"), "name": .string("Dana"), "channel": .string("text"),
                                           "status": .string("sent"), "__nativeDraft": .bool(true)])]),
        ])
        let campaignsLoader = PushLoader { _ in 201 }
        let campaignsOutcome = try await NativeSupabaseMutationPushService(
            supabaseURL: url, publishableKey: "publishable-key", allowsWrites: true, loader: campaignsLoader
        ).push(sessionBytes: session, expectedUserSubject: subject, items: [
            item("campaigns", .upsert, "cmp_1", campaignBlob),
            item("campaigns", .delete, "cmp_gone", nil),
            item("campaignsV2", .upsert, "cmp_x", .object(["id": .string("cmp_x")])),
        ])
        expect(campaignsLoader.requests.count == 2 && campaignsOutcome.pushedCount == 2,
               "Phase 33: a campaigns upsert and delete are sent")
        expect(campaignsOutcome.discarded.map(\.table) == ["campaignsV2"], "Phase 33: a table outside the collections is never sent")
        let campaignUpsert = campaignsLoader.requests[0]
        let campaignFields = fields(body(campaignUpsert))
        expect(campaignUpsert.httpMethod == "POST" && table(campaignUpsert) == "campaigns"
               && campaignFields?["id"] == .string("cmp_1") && campaignFields?["user_id"] == .string(subject),
               "Phase 33: a campaigns upsert POSTs the owner's row")
        guard case let .array(sentRecipients)? = fields(campaignFields?["data"])?["recipients"],
              case let .object(sentRecipient)? = sentRecipients.first
        else { expect(false, "Phase 33: the campaign blob is sent under data"); return }
        expect(sentRecipient["status"] == .string("sent") && sentRecipient["__nativeDraft"] == nil,
               "Phase 33: the campaign blob is sent without native-private keys")
        let campaignDelete = campaignsLoader.requests[1]
        expect(campaignDelete.httpMethod == "PATCH" && table(campaignDelete) == "campaigns"
               && queryValue(campaignDelete, "id") == "eq.cmp_gone" && fields(body(campaignDelete)) == ["deleted": .bool(true)],
               "Phase 33: a campaigns delete is the owner-scoped soft delete")

        if failures == 0 { print("PASS: native mutation push tests") }
        else { exit(1) }
    }
}
