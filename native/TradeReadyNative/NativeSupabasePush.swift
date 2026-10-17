import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
#if canImport(os)
import os

/// Phase 12 final review (M6): the superseded-change line goes to the unified
/// log, which a TestFlight or App Store build keeps (`print` never reaches
/// it). It carries the table name, a fixed code, and nothing else.
private let mutationPushLog = Logger(subsystem: "com.tradeready.native", category: "diagnostics")
#endif

enum NativeMutationPushError: LocalizedError, Equatable {
    case invalidConfiguration
    case malformedSession
    case productionWriteBlocked

    var errorDescription: String? {
        switch self {
        case .invalidConfiguration:
            "Cloud sync is not configured for this build."
        case .malformedSession:
            "Your sign-in needs to be refreshed before local changes can upload."
        case .productionWriteBlocked:
            "Cloud writes are blocked because this build does not have a safe Supabase environment."
        }
    }
}

protocol NativeMutationPushHTTPLoading {
    func data(for request: URLRequest) async throws -> (Data, URLResponse)
}

extension URLSession: NativeMutationPushHTTPLoading {}

/// The result of one push pass. The caller persists `remaining` as the new
/// queue and, when `authRejected` is set, refreshes the session before the next
/// attempt. Successful items are dropped; failed items are retained for retry.
struct NativeMutationPushOutcome: Equatable {
    var remaining: [Canonical.MutationItem]
    var pushedCount: Int
    var failedTables: [String]
    var authRejected: Bool
    var lastDiagnosticCode: String?
    /// Phase 12 (12.00b.1, I2): changes the server refused (a non-auth 4xx,
    /// or a 403 after one refresh). They are not in `remaining`: the
    /// coordinator moves them to the rejected-change store before the queue
    /// drops them, and keeps them queued if it cannot.
    var rejected: [NativeMutationRejection] = []
    /// Fix round 1 (review M1): the record keys of the changes this attempt
    /// got a 403 for. The coordinator's one retry after a refresh passes them
    /// back, so only a change whose 403 repeats is refused.
    var forbiddenKeys: Set<String> = []
    /// Phase 12 (12.02, charter TH-5): changes dropped as unsendable (code
    /// `record-contract/<table>`). They are in neither `remaining` nor
    /// `rejected`; the coordinator counts them for the pass, so the drop is
    /// reported even when the pass otherwise completes.
    var discarded: [Canonical.MutationItem] = []
    /// Phase 12 (12.00b.2-L, P12-017): guarded changes
    /// (``Canonical/MutationItem/ifUnchangedSince``) the server did not
    /// apply because the row had been written since this device's pull.
    /// They are in neither `remaining` nor `rejected`: the change is dropped,
    /// and the coordinator hands them to its settle step so the next pull
    /// fetches the row again (`AppStore.settleRejectedChanges`).
    var superseded: [Canonical.MutationItem] = []
}

/// Phase 4 write path for the existing JSON-blob sync contract.
///
/// It drains the durable ``Canonical/NativeMutationQueue`` to Supabase's Data
/// API using the same owner-filtered, credential-scrubbed, bounded-diagnostic
/// discipline as ``NativeSupabaseInitialSyncService``. Every write is idempotent
/// — collection and settings upserts resolve on their primary key and deletes
/// are soft `deleted = true` updates — so a crash between a server success and
/// the local queue commit safely replays. `updated_at` is never sent; the
/// database stamps it authoritatively.
///
/// Phase 12 (12.00b.2-L, P12-017): a guarded upsert
/// (``Canonical/MutationItem/ifUnchangedSince``) is a PATCH of the row's `data`
/// filtered on `updated_at=lte.<that timestamp>`, the committed PostgREST API
/// with no backend change (the Worker frees a slot the same way, a PATCH
/// filtered on `status=eq.booked`, `backend-workers/lib/booking/store.js:156-169`).
/// It replaces the blob only on the row this device last pulled; the rows it
/// returns (`select=id`) tell a write from a row that has moved on. A replay
/// after a lost acknowledgement finds the row moved on (its own write stamped
/// it) and is dropped, and the pull brings the row back.
struct NativeSupabaseMutationPushService {
    private static let diagnosticDefaultsKey = "TradeReadyMutationPushDiagnosticCode"

    /// Tables whose primary key is the record `id` and whose row wraps the blob
    /// in a `data` column. Everything else (`settings`, `customer_notes`) has a
    /// bespoke row shape handled explicitly below.
    /// Phase 20 adds `forms` (custom form templates and job form instances).
    /// Phase 33 adds `campaigns` (past-customer campaigns).
    private static let collectionTables: Set<String> = [
        "jobs", "invoices", "customers", "expenses", "pricebook",
        "recurringJobs", "recurringInvoices", "trips", "bookingRequests", "jobPhotos",
        "forms", "campaigns"
    ]

    private struct StoredSession: Decodable {
        let accessToken: String

        enum CodingKeys: String, CodingKey {
            case accessToken = "access_token"
        }
    }

    /// The latest bounded failure code for the most recent push attempt. It
    /// contains no account identifiers, URLs, credentials, or row values.
    static var lastDiagnosticCode: String? {
        UserDefaults.standard.string(forKey: diagnosticDefaultsKey)
    }

    let supabaseURL: URL
    let publishableKey: String
    let allowsWrites: Bool
    let loader: any NativeMutationPushHTTPLoading

    init(
        supabaseURL: URL,
        publishableKey: String,
        allowsWrites: Bool,
        loader: any NativeMutationPushHTTPLoading = URLSession.shared
    ) {
        self.supabaseURL = supabaseURL
        self.publishableKey = publishableKey
        self.allowsWrites = allowsWrites
        self.loader = loader
    }

    func push(
        sessionBytes: Data,
        expectedUserSubject: String,
        items: [Canonical.MutationItem]
    ) async throws -> NativeMutationPushOutcome {
        try await push(
            sessionBytes: sessionBytes,
            expectedUserSubject: expectedUserSubject,
            items: items,
            forbiddenBeforeRefresh: []
        )
    }

    /// `forbiddenBeforeRefresh` holds, for the coordinator's retry after one
    /// successful session refresh in the same pass, the record keys that got
    /// a 403 before it (the previous outcome's `forbiddenKeys`). A 403 for one
    /// of them is a rejection; a 403 for any other change is still an auth
    /// failure (`NativeMutationPushClassification`, review M1).
    func push(
        sessionBytes: Data,
        expectedUserSubject: String,
        items: [Canonical.MutationItem],
        forbiddenBeforeRefresh: Set<String>
    ) async throws -> NativeMutationPushOutcome {
        Self.clearDiagnostic()
        guard allowsWrites else { throw NativeMutationPushError.productionWriteBlocked }
        guard supabaseURL.scheme?.lowercased() == "https", supabaseURL.host != nil,
              !publishableKey.isEmpty, !expectedUserSubject.isEmpty
        else { throw NativeMutationPushError.invalidConfiguration }

        let session: StoredSession
        do { session = try JSONDecoder().decode(StoredSession.self, from: sessionBytes) }
        catch { throw NativeMutationPushError.malformedSession }
        guard !session.accessToken.isEmpty else { throw NativeMutationPushError.malformedSession }

        guard !items.isEmpty else {
            return NativeMutationPushOutcome(
                remaining: [], pushedCount: 0, failedTables: [], authRejected: false,
                lastDiagnosticCode: nil
            )
        }

        var remaining: [Canonical.MutationItem] = []
        var pushed = 0
        var failedTables: [String] = []
        var authRejected = false
        var rejected: [NativeMutationRejection] = []
        var forbiddenKeys: Set<String> = []
        var discarded: [Canonical.MutationItem] = []
        var superseded: [Canonical.MutationItem] = []

        for item in items {
            let request: URLRequest
            do {
                request = try buildRequest(
                    for: item,
                    subject: expectedUserSubject,
                    accessToken: session.accessToken
                )
            } catch {
                // A record whose blob id disagrees with its queued id, or an
                // unexpected row shape, can never be safely pushed. Drop it —
                // retaining it would wedge the queue behind an unsendable item —
                // and record a bounded diagnostic.
                Self.reportDiagnostic(stage: "record-contract", table: item.table)
                Self.appendUnique(item.table, to: &failedTables)
                discarded.append(item)
                continue
            }

            let key = NativeMutationPushClassification.recordKey(item)
            let (sentResult, response, body) = await send(request, forbiddenBeforeRefresh: forbiddenBeforeRefresh.contains(key))
            var result = sentResult
            if result == .accepted, Self.isGuarded(item) {
                switch Self.guardedRowsWritten(body) {
                case 1?:
                    break
                case 0?:
                    // The row was written after this device's pull (or is
                    // gone): nothing was applied. Drop the change; the next
                    // pull fetches the row.
                    #if canImport(os)
                    mutationPushLog.notice("TradeReadyMutationPush stage=superseded table=\(item.table, privacy: .public)")
                    #endif
                    superseded.append(item)
                    continue
                default:
                    // A 2xx whose body does not say: keep it queued. A
                    // replay is safe (see the type's comment).
                    result = .transient
                }
            }
            switch result {
            case .accepted:
                pushed += 1
            case .authRejected:
                Self.reportResponse(response, table: item.table)
                authRejected = true
                if response == .http(statusCode: 403) { forbiddenKeys.insert(key) }
                remaining.append(item)
                Self.appendUnique(item.table, to: &failedTables)
            case .rejected:
                // Phase 12 (12.00b.1, I2): the server will not take this
                // change on a retry. It leaves the remainder, so it can no
                // longer hold the queue; the coordinator sets it aside.
                // Unreachable (`classify` returns `.rejected` only for an HTTP
                // status), but a change is never dropped without one: keep it
                // queued (review fix round 1, M8).
                guard case let .http(statusCode) = response else {
                    remaining.append(item)
                    Self.appendUnique(item.table, to: &failedTables)
                    continue
                }
                Self.reportDiagnostic(stage: "rejected", table: item.table, statusCode: statusCode)
                rejected.append(NativeMutationRejection(item: item, statusCode: statusCode))
            case .transient:
                Self.reportResponse(response, table: item.table)
                remaining.append(item)
                Self.appendUnique(item.table, to: &failedTables)
            }
        }

        return NativeMutationPushOutcome(
            remaining: remaining,
            pushedCount: pushed,
            failedTables: failedTables,
            authRejected: authRejected,
            lastDiagnosticCode: Self.lastDiagnosticCode,
            rejected: rejected,
            forbiddenKeys: forbiddenKeys,
            discarded: discarded,
            superseded: superseded
        )
    }

    private func send(
        _ request: URLRequest,
        forbiddenBeforeRefresh: Bool
    ) async -> (NativeMutationPushResponseClass, NativeMutationPushResponse, Data) {
        let response: NativeMutationPushResponse
        var body = Data()
        do {
            let (data, urlResponse) = try await loader.data(for: request)
            body = data
            if let http = urlResponse as? HTTPURLResponse {
                response = .http(statusCode: http.statusCode)
            } else {
                response = .nonHTTP
            }
        } catch {
            response = .transportError
        }
        return (NativeMutationPushClassification.classify(response, forbiddenBeforeRefresh: forbiddenBeforeRefresh), response, body)
    }

    private static func isGuarded(_ item: Canonical.MutationItem) -> Bool {
        item.op == .upsert && item.ifUnchangedSince != nil
    }

    /// How many rows a guarded PATCH wrote: the length of the
    /// `return=representation` array (`[{"id":…}]` or `[]`), or nil when the
    /// body is not such an array. The filter is on the primary key, so it is
    /// 0 or 1.
    private static func guardedRowsWritten(_ body: Data) -> Int? {
        guard body.count <= 64 * 1024,
              case let .array(rows)? = try? JSONDecoder().decode(Canonical.JSONValue.self, from: body),
              rows.count <= 1
        else { return nil }
        return rows.count
    }

    /// The bounded diagnostic for a failed (auth or transient) response.
    private static func reportResponse(_ response: NativeMutationPushResponse, table: String) {
        switch response {
        case .transportError: reportDiagnostic(stage: "transport", table: table)
        case .nonHTTP: reportDiagnostic(stage: "non-http-response", table: table)
        case let .http(statusCode): reportDiagnostic(stage: "http-response", table: table, statusCode: statusCode)
        }
    }

    private func buildRequest(
        for item: Canonical.MutationItem,
        subject: String,
        accessToken: String
    ) throws -> URLRequest {
        switch item.op {
        case .upsert where Self.isGuarded(item):
            return try guardedUpdateRequest(for: item, subject: subject, accessToken: accessToken)
        case .upsert:
            return try upsertRequest(for: item, subject: subject, accessToken: accessToken)
        case .delete:
            return try deleteRequest(for: item, subject: subject, accessToken: accessToken)
        }
    }

    private func upsertRequest(
        for item: Canonical.MutationItem,
        subject: String,
        accessToken: String
    ) throws -> URLRequest {
        // Phase 12 12.00b.2-D (L286.1): every queued upsert passes here on its
        // way to the server, whichever producer queued it and whenever (a
        // queue file written by an earlier build included), so this is where
        // native-private keys (`Canonical.nativePrivateKeyPrefix`) are dropped:
        // at any depth, for every table. The queue and the rejected-change
        // store keep the payload as queued; both are local, and a Retry
        // pushes through here again. A delete sends a constant body.
        guard let payload = item.payload?.removingNativePrivateFields() else {
            throw NativeMutationPushError.malformedSession
        }
        let body: Canonical.JSONValue
        switch item.table {
        case "settings":
            guard case let .object(fields) = payload else {
                throw NativeMutationPushError.invalidConfiguration
            }
            var scrubbed = fields
            for key in Canonical.SnapshotCodec.secureSettingsKeys { scrubbed.removeValue(forKey: key) }
            body = .object(["user_id": .string(subject), "data": .object(scrubbed)])
        case "customer_notes":
            guard case .string = payload else { throw NativeMutationPushError.invalidConfiguration }
            body = .object([
                "user_id": .string(subject),
                "customer_key": .string(item.recordId),
                "note": payload
            ])
        default:
            guard Self.collectionTables.contains(item.table),
                  Self.recordID(in: payload) == item.recordId
            else { throw NativeMutationPushError.invalidConfiguration }
            body = .object([
                "id": .string(item.recordId),
                "user_id": .string(subject),
                "data": payload,
                "deleted": .bool(false)
            ])
        }

        var request = try baseRequest(path: "rest/v1/\(item.table)")
        request.httpMethod = "POST"
        request.setValue(
            "resolution=merge-duplicates,return=minimal",
            forHTTPHeaderField: "Prefer"
        )
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        request.httpBody = try Self.encoder.encode(body)
        return request
    }

    /// Phase 12 (12.00b.2-L, P12-017): the guarded upsert. Collection
    /// tables only; the blob passes the same native-private strip and id
    /// check as an upsert. The `updated_at` value is a raw server timestamp
    /// (`+00:00`), percent-encoded here because `URLQueryItem` leaves `+`
    /// as is, which a server reads as a space.
    private func guardedUpdateRequest(
        for item: Canonical.MutationItem,
        subject: String,
        accessToken: String
    ) throws -> URLRequest {
        guard let payload = item.payload?.removingNativePrivateFields(),
              let since = item.ifUnchangedSince, !since.isEmpty,
              let encodedSince = since.addingPercentEncoding(withAllowedCharacters: Self.queryValueAllowed),
              Self.collectionTables.contains(item.table),
              Self.recordID(in: payload) == item.recordId,
              var components = URLComponents(
                  url: supabaseURL.appending(path: "rest/v1/\(item.table)"),
                  resolvingAgainstBaseURL: false
              )
        else { throw NativeMutationPushError.invalidConfiguration }
        components.queryItems = [
            URLQueryItem(name: "user_id", value: "eq.\(subject)"),
            URLQueryItem(name: "id", value: "eq.\(item.recordId)"),
            URLQueryItem(name: "select", value: "id")
        ]
        components.percentEncodedQuery = (components.percentEncodedQuery ?? "") + "&updated_at=lte.\(encodedSince)"
        guard let url = components.url else { throw NativeMutationPushError.invalidConfiguration }

        var request = URLRequest(url: url)
        request.httpMethod = "PATCH"
        request.setValue(publishableKey, forHTTPHeaderField: "apikey")
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        request.setValue("return=representation", forHTTPHeaderField: "Prefer")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.httpBody = try Self.encoder.encode(Canonical.JSONValue.object(["data": payload]))
        return request
    }

    /// Query-value characters left as they are: `urlQueryAllowed` without
    /// the ones a query string gives a meaning to.
    private static let queryValueAllowed: CharacterSet = {
        var allowed = CharacterSet.urlQueryAllowed
        allowed.remove(charactersIn: "+&=#")
        return allowed
    }()

    private func deleteRequest(
        for item: Canonical.MutationItem,
        subject: String,
        accessToken: String
    ) throws -> URLRequest {
        guard var components = URLComponents(
            url: supabaseURL.appending(path: "rest/v1/\(item.table)"),
            resolvingAgainstBaseURL: false
        ) else { throw NativeMutationPushError.invalidConfiguration }

        var query = [URLQueryItem(name: "user_id", value: "eq.\(subject)")]
        switch item.table {
        case "settings":
            break // one row per user, keyed by user_id alone
        case "customer_notes":
            query.append(URLQueryItem(name: "customer_key", value: "eq.\(item.recordId)"))
        default:
            guard Self.collectionTables.contains(item.table) else {
                throw NativeMutationPushError.invalidConfiguration
            }
            query.append(URLQueryItem(name: "id", value: "eq.\(item.recordId)"))
        }
        components.queryItems = query
        guard let url = components.url else { throw NativeMutationPushError.invalidConfiguration }

        var request = URLRequest(url: url)
        request.httpMethod = "PATCH"
        request.setValue(publishableKey, forHTTPHeaderField: "apikey")
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        request.setValue("return=minimal", forHTTPHeaderField: "Prefer")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try Self.encoder.encode(Canonical.JSONValue.object(["deleted": .bool(true)]))
        return request
    }

    private func baseRequest(path: String) throws -> URLRequest {
        guard let components = URLComponents(
            url: supabaseURL.appending(path: path),
            resolvingAgainstBaseURL: false
        ), let url = components.url else { throw NativeMutationPushError.invalidConfiguration }
        var request = URLRequest(url: url)
        request.setValue(publishableKey, forHTTPHeaderField: "apikey")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        return request
    }

    private static func recordID(in value: Canonical.JSONValue) -> String? {
        guard case let .object(fields) = value,
              case let .string(id)? = fields["id"]
        else { return nil }
        return id
    }

    private static func appendUnique(_ table: String, to tables: inout [String]) {
        if !tables.contains(table) { tables.append(table) }
    }

    /// Emits only a bounded stage, known table name, and HTTP status. It must
    /// never include URLs, subjects, tokens, request bodies, or row values.
    private static func reportDiagnostic(
        stage: String,
        table: String? = nil,
        statusCode: Int? = nil
    ) {
        let tableValue = table ?? "none"
        let statusValue = statusCode.map(String.init) ?? "none"
        let code = [stage, table, statusCode.map(String.init)]
            .compactMap { $0 }
            .joined(separator: "/")
        if UserDefaults.standard.string(forKey: diagnosticDefaultsKey) == nil {
            UserDefaults.standard.set(code, forKey: diagnosticDefaultsKey)
        }
        print("TradeReadyMutationPush stage=\(stage) table=\(tableValue) status=\(statusValue)")
    }

    static func clearDiagnostic() {
        UserDefaults.standard.removeObject(forKey: diagnosticDefaultsKey)
    }

    private static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return encoder
    }()
}

// MARK: - G1 sign-out token release (checklist §4 risk 3)

/// Checklist §4 risk 3: an explicit sign-out removes this device's token from
/// the owner's server settings while the session still works, so the old
/// account's alerts stop reaching the phone. It edits the server's own row
/// (a read, then a PATCH guarded on the `updated_at` it read), never the local
/// settings: a sign-out that discards unsynced changes must not upload them.
/// Only `pushToken` changes, and only when it names this device's token. An
/// offline sign-out cannot run it; the Worker's newest-claim rule covers the
/// next account that signs in on the device.
struct NativeRemotePushTokenRelease {
    enum Outcome: Equatable {
        case cleared
        /// The server's settings do not name this device's token.
        case notNamed
        /// 401/403: the caller refreshes the session and tries once more.
        case authRejected
        /// A bounded stage code; no URL, id or token.
        case failed(String)
    }

    private struct StoredSession: Decodable {
        let accessToken: String
        enum CodingKeys: String, CodingKey { case accessToken = "access_token" }
    }

    private struct Row: Decodable {
        let data: Canonical.JSONValue
        let updatedAt: String
        enum CodingKeys: String, CodingKey {
            case data
            case updatedAt = "updated_at"
        }
    }

    private enum Step {
        case row(Row)
        case noRow
        case applied
        case movedOn
        case stop(Outcome)
    }

    let supabaseURL: URL
    let publishableKey: String
    let allowsWrites: Bool
    let loader: any NativeMutationPushHTTPLoading
    /// Sign-out waits on this, so it stays short.
    var timeout: TimeInterval = 10

    init(
        supabaseURL: URL,
        publishableKey: String,
        allowsWrites: Bool,
        loader: any NativeMutationPushHTTPLoading = URLSession.shared
    ) {
        self.supabaseURL = supabaseURL
        self.publishableKey = publishableKey
        self.allowsWrites = allowsWrites
        self.loader = loader
    }

    func release(token: String, subject: String, sessionBytes: Data) async -> Outcome {
        guard allowsWrites else { return .failed("writes-blocked") }
        guard supabaseURL.scheme?.lowercased() == "https", supabaseURL.host != nil,
              !publishableKey.isEmpty, !subject.isEmpty, !token.isEmpty
        else { return .failed("configuration") }
        guard let session = try? JSONDecoder().decode(StoredSession.self, from: sessionBytes),
              !session.accessToken.isEmpty
        else { return .failed("session") }

        // A write between the read and the PATCH moves `updated_at`, and the
        // PATCH then matches nothing: read once more and retry.
        for _ in 0..<2 {
            let row: Row
            switch await read(subject: subject, accessToken: session.accessToken) {
            case let .row(found): row = found
            case .noRow: return .notNamed
            case let .stop(outcome): return outcome
            default: return .failed("read")
            }
            guard case var .object(fields) = row.data, Self.names(fields["pushToken"], token: token) else {
                return .notNamed
            }
            fields.removeValue(forKey: "pushToken")
            switch await write(
                data: .object(fields), since: row.updatedAt, subject: subject, accessToken: session.accessToken
            ) {
            case .applied: return .cleared
            case .movedOn: continue
            case let .stop(outcome): return outcome
            default: return .failed("write")
            }
        }
        return .failed("moved")
    }

    static func names(_ value: Canonical.JSONValue?, token: String) -> Bool {
        guard case let .object(fields)? = value, case let .string(saved)? = fields["token"] else { return false }
        return saved.trimmingCharacters(in: .whitespacesAndNewlines) == token
    }

    private func read(subject: String, accessToken: String) async -> Step {
        guard var components = URLComponents(
            url: supabaseURL.appending(path: "rest/v1/settings"), resolvingAgainstBaseURL: false
        ) else { return .stop(.failed("configuration")) }
        components.queryItems = [
            URLQueryItem(name: "user_id", value: "eq.\(subject)"),
            URLQueryItem(name: "select", value: "data,updated_at")
        ]
        guard let url = components.url else { return .stop(.failed("configuration")) }
        var request = request(url: url, accessToken: accessToken)
        request.httpMethod = "GET"
        let rows: [Row]
        switch await send(request, stage: "read") {
        case let .success(data):
            guard let decoded = try? JSONDecoder().decode([Row].self, from: data) else {
                return .stop(.failed("read-body"))
            }
            rows = decoded
        case let .failure(outcome):
            return .stop(outcome)
        }
        return rows.first.map(Step.row) ?? .noRow
    }

    private func write(
        data: Canonical.JSONValue, since: String, subject: String, accessToken: String
    ) async -> Step {
        guard !since.isEmpty,
              let encodedSince = since.addingPercentEncoding(withAllowedCharacters: Self.queryValueAllowed),
              var components = URLComponents(
                  url: supabaseURL.appending(path: "rest/v1/settings"), resolvingAgainstBaseURL: false
              )
        else { return .stop(.failed("write-guard")) }
        components.queryItems = [
            URLQueryItem(name: "user_id", value: "eq.\(subject)"),
            URLQueryItem(name: "select", value: "user_id")
        ]
        // As the guarded upsert (`NativeSupabaseMutationPushService`): a raw
        // `+00:00` timestamp, percent-encoded so the server never reads a space.
        components.percentEncodedQuery = (components.percentEncodedQuery ?? "") + "&updated_at=lte.\(encodedSince)"
        guard let url = components.url,
              let body = try? JSONEncoder().encode(Canonical.JSONValue.object(["data": data]))
        else { return .stop(.failed("write-guard")) }
        var request = request(url: url, accessToken: accessToken)
        request.httpMethod = "PATCH"
        request.setValue("return=representation", forHTTPHeaderField: "Prefer")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = body
        switch await send(request, stage: "write") {
        case let .success(data):
            guard let rows = try? JSONSerialization.jsonObject(with: data) as? [Any] else {
                return .stop(.failed("write-body"))
            }
            return rows.isEmpty ? .movedOn : .applied
        case let .failure(outcome):
            return .stop(outcome)
        }
    }

    private func request(url: URL, accessToken: String) -> URLRequest {
        var request = URLRequest(url: url, timeoutInterval: timeout)
        request.setValue(publishableKey, forHTTPHeaderField: "apikey")
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        return request
    }

    private enum Sent {
        case success(Data)
        case failure(Outcome)
    }

    private func send(_ request: URLRequest, stage: String) async -> Sent {
        do {
            let (data, response) = try await loader.data(for: request)
            guard let status = (response as? HTTPURLResponse)?.statusCode else { return .failure(.failed("\(stage)-response")) }
            if status == 401 || status == 403 { return .failure(.authRejected) }
            guard (200..<300).contains(status) else { return .failure(.failed("\(stage)-\(status)")) }
            return .success(data)
        } catch {
            return .failure(.failed("network"))
        }
    }

    private static let queryValueAllowed: CharacterSet = {
        var allowed = CharacterSet.urlQueryAllowed
        allowed.remove(charactersIn: "+&=#")
        return allowed
    }()
}
