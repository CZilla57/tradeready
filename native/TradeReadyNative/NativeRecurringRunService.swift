import Foundation

/// Asks the server to bring the signed-in owner's recurring visits and plan
/// invoices up to date now (`POST /api/recurring/run`,
/// `backend-workers/src/routes/recurring/run.js`).
protocol NativeRecurringRunning: Sendable {
    /// Whether anything changed, so there is something new to fetch.
    func run(sessionBytes: Data, timeZone: String) async throws -> Bool
}

struct NativeRecurringRunService: NativeRecurringRunning {
    private struct Session: Decodable {
        let accessToken: String
        enum CodingKeys: String, CodingKey { case accessToken = "access_token" }
    }
    private struct Reply: Decodable { let changed: Bool }

    let endpoint: URL
    var loader: any NativeAutopayHTTPDataLoading = URLSession.shared

    func run(sessionBytes: Data, timeZone: String) async throws -> Bool {
        let session = try JSONDecoder().decode(Session.self, from: sessionBytes)
        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.httpBody = try JSONEncoder().encode(["timeZone": timeZone])
        request.setValue("Bearer \(session.accessToken)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let (data, response) = try await loader.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
        return try JSONDecoder().decode(Reply.self, from: data).changed
    }
}
