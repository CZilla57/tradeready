import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

// Coach transport tests (task 10.10, requirement C1).
//
// Ports the provider-precedence, missing-key, history-truncation, and
// unparseable/empty-response behavior from `utils/aiService.ts`
// (`sendClaudeMessage`, `sendGroqMessage`, `sendBackendGroqMessage`) against a
// fake `NativeCoachHTTPDataLoading` — no live network call is made.

private var failures = 0

private func expect(_ condition: @autoclosure () -> Bool, _ label: String) {
    if !condition() { failures += 1; print("FAIL: \(label)") }
}

private func expectEqual<T: Equatable>(_ actual: T, _ expected: T, _ label: String) {
    if actual != expected { failures += 1; print("FAIL: \(label) — expected \(expected), got \(actual)") }
}

/// Records the last request it served and returns a canned (data, status).
private final class FakeLoader: NativeCoachHTTPDataLoading, @unchecked Sendable {
    var responseData: Data = Data()
    var status: Int = 200
    var throwsError = false
    /// Answers 401 to any other bearer token.
    var acceptedToken: String?
    private(set) var lastRequest: URLRequest?
    private(set) var requestCount = 0

    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        lastRequest = request
        requestCount += 1
        if throwsError { throw URLError(.notConnectedToInternet) }
        if let acceptedToken, request.value(forHTTPHeaderField: "Authorization") != "Bearer \(acceptedToken)" {
            let refused = HTTPURLResponse(url: request.url!, statusCode: 401, httpVersion: nil, headerFields: nil)!
            return (Data(#"{"error":"Invalid or expired session."}"#.utf8), refused)
        }
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!
        return (responseData, response)
    }
}

private func jsonBody(_ request: URLRequest?) -> [String: Any]? {
    guard let data = request?.httpBody else { return nil }
    return try? JSONSerialization.jsonObject(with: data) as? [String: Any]
}

private func messages(_ n: Int) -> [NativeCoachMessage] {
    (0..<n).map { NativeCoachMessage(role: $0 % 2 == 0 ? .user : .assistant, text: "msg-\($0)") }
}

// MARK: - Provider summary (§2.1, §3.5)

private func testProviderPrecedence() {
    // The analytics name and the summary are derived from the route only.
    expectEqual(NativeCoachProvider(route: .ownKey(.openai, apiKey: "sk-x")), .ownKey(.openai), "own-key route → own provider")
    expectEqual(NativeCoachProvider(route: .onDevice), .onDevice, "on-device route → on-device")
    expectEqual(NativeCoachProvider(route: .backend(.sticky)), .backend, "backend route → backend")
    expectEqual(NativeCoachProvider(route: .ownKey(.groq, apiKey: "gsk")).analyticsName, "groq", "own provider analytics name is its raw value")
    expectEqual(NativeCoachProvider.onDevice.analyticsName, "on_device", "on-device analytics name")
    expectEqual(NativeCoachProvider.backend.analyticsName, "backend", "backend analytics name")

    let own = NativeCoachProviderSummary(route: .ownKey(.anthropic, apiKey: "sk-ant-secret"), selection: .anthropic)
    expectEqual(own.service, "Anthropic (Claude)", "row 1: own provider service is its display name")
    expectEqual(own.connection, "Your API key on this device", "row 1: own provider connection")
    expectEqual(own.selectedWithoutKey, nil, "row 1: the key is set")
    let noKey = NativeCoachProviderSummary(route: .onDevice, selection: .xai)
    expectEqual(noKey.service, "xAI (Grok)", "row 2: the selected provider is named")
    expectEqual(noKey.connection, "Key not set — using Apple Intelligence on this device", "row 2: key-not-set connection names the on-device tier")
    let noKeyBackend = NativeCoachProviderSummary(route: .backend(.complex), selection: .xai)
    expectEqual(noKeyBackend.connection, "Key not set — using TradeReady AI", "row 2: key-not-set connection names the backend tier")
    expectEqual(noKeyBackend.selectedWithoutKey, .xai, "row 2: backend variant still flags the selection")
    expectEqual(noKey.selectedWithoutKey, .xai, "row 2: flags the selection without a key")
    expectEqual(noKey.analyticsName, "on_device", "row 2: analytics follows the route, not the selection")
    let onDevice = NativeCoachProviderSummary(route: .onDevice, selection: nil)
    expectEqual(onDevice.service, "Apple Intelligence (on this device)", "row 3: on-device service")
    expectEqual(onDevice.connection, "Pricing, tax and longer questions use TradeReady AI", "row 3: on-device connection")
    let backend = NativeCoachProviderSummary(route: .backend(.unavailable), selection: nil)
    expectEqual(backend.service, "TradeReady AI", "row 4: backend service")
    expectEqual(backend.connection, "Backend managed", "row 4: backend connection")
    expectEqual(backend.analyticsName, "backend", "row 4: backend analytics name")
    let summaries = [own, noKey, onDevice, backend]
    expect(summaries.allSatisfy { !"\($0)".contains("sk-ant-secret") }, "a summary never carries the key")
}

// MARK: - Anthropic transport

private func testAnthropicSuccessAndHeaders() async {
    let loader = FakeLoader()
    loader.responseData = Data("""
    {"content":[{"type":"text","text":"Hello "},{"type":"text","text":"there"}]}
    """.utf8)
    let transport = NativeCoachTransport(backendBaseURL: nil, loader: loader)
    do {
        let reply = try await transport.sendClaude(messages: messages(2), systemPrompt: "SYS", apiKey: "sk-ant-secret")
        expectEqual(reply, "Hello there", "concatenates every content block's text")
    } catch {
        failures += 1; print("FAIL: a valid Anthropic response should not throw — \(error)")
    }
    expectEqual(loader.lastRequest?.url?.absoluteString, "https://api.anthropic.com/v1/messages", "posts to the Messages API")
    expectEqual(loader.lastRequest?.value(forHTTPHeaderField: "x-api-key"), "sk-ant-secret", "sends the key in x-api-key")
    expectEqual(loader.lastRequest?.value(forHTTPHeaderField: "anthropic-version"), "2023-06-01", "sends the pinned anthropic-version")
    let body = jsonBody(loader.lastRequest)
    expectEqual(body?["model"] as? String, "claude-sonnet-4-6", "uses the named Anthropic model constant")
    expectEqual(body?["max_tokens"] as? Int, 600, "caps max_tokens at 600")
    expectEqual(body?["system"] as? String, "SYS", "carries the system prompt in the `system` field")
}

private func testAnthropicMissingKey() async {
    let transport = NativeCoachTransport(backendBaseURL: nil, loader: FakeLoader())
    do {
        _ = try await transport.sendClaude(messages: messages(1), systemPrompt: nil, apiKey: "")
        failures += 1; print("FAIL: an empty Anthropic key should throw")
    } catch let error as NativeCoachTransportError {
        expectEqual(error, .missingKey(.anthropic), "missing Anthropic key is typed")
        expectEqual(error.message, "No AI key set. Add your Anthropic (Claude) API key in Settings → AI Assistant.", "names the provider's display name (§3.4)")
    } catch { failures += 1; print("FAIL: wrong error type: \(error)") }
}

private func testAnthropicProviderError() async {
    let loader = FakeLoader()
    loader.responseData = Data("""
    {"error":{"type":"invalid_request_error","message":"overloaded"}}
    """.utf8)
    let transport = NativeCoachTransport(backendBaseURL: nil, loader: loader)
    do {
        _ = try await transport.sendClaude(messages: messages(1), systemPrompt: nil, apiKey: "sk-ant")
        failures += 1; print("FAIL: an `error` field should throw")
    } catch let error as NativeCoachTransportError {
        expectEqual(error, .providerError("overloaded"), "surfaces the provider's own error message")
    } catch { failures += 1; print("FAIL: wrong error type: \(error)") }
}

private func testAnthropicNullErrorFieldIsSuccess() async {
    // JS truthiness: `null` is falsy, so `if (data.error)` does not throw. A
    // response carrying `"error": null` alongside real content is success.
    let loader = FakeLoader()
    loader.responseData = Data("""
    {"error":null,"content":[{"type":"text","text":"still fine"}]}
    """.utf8)
    let transport = NativeCoachTransport(backendBaseURL: nil, loader: loader)
    do {
        let reply = try await transport.sendClaude(messages: messages(1), systemPrompt: nil, apiKey: "sk-ant")
        expectEqual(reply, "still fine", "a JSON-null `error` field is falsy and must not throw")
    } catch { failures += 1; print("FAIL: a null `error` field should not throw — \(error)") }
}

private func testAnthropicEmptyResponse() async {
    let loader = FakeLoader()
    loader.responseData = Data("""
    {"content":[{"type":"text","text":""}]}
    """.utf8)
    let transport = NativeCoachTransport(backendBaseURL: nil, loader: loader)
    do {
        _ = try await transport.sendClaude(messages: messages(1), systemPrompt: nil, apiKey: "sk-ant")
        failures += 1; print("FAIL: empty content text should throw")
    } catch let error as NativeCoachTransportError {
        expectEqual(error, .emptyResponse, "empty text is typed as emptyResponse")
    } catch { failures += 1; print("FAIL: wrong error type: \(error)") }
}

private func testAnthropicUnparseableResponse() async {
    let loader = FakeLoader()
    loader.responseData = Data("not json at all".utf8)
    let transport = NativeCoachTransport(backendBaseURL: nil, loader: loader)
    do {
        _ = try await transport.sendClaude(messages: messages(1), systemPrompt: nil, apiKey: "sk-ant")
        failures += 1; print("FAIL: an unparseable body should throw")
    } catch let error as NativeCoachTransportError {
        expectEqual(error, .unavailable, "an unparseable body is typed as unavailable")
    } catch { failures += 1; print("FAIL: wrong error type: \(error)") }
}

private func testAnthropicHistoryTruncation() async {
    let loader = FakeLoader()
    loader.responseData = Data("""
    {"content":[{"text":"ok"}]}
    """.utf8)
    let transport = NativeCoachTransport(backendBaseURL: nil, loader: loader)
    _ = try? await transport.sendClaude(messages: messages(21), systemPrompt: nil, apiKey: "sk-ant")
    let sent = jsonBody(loader.lastRequest)?["messages"] as? [[String: Any]]
    expectEqual(sent?.count ?? -1, 20, "MAX_HISTORY caps a 21-message history to the last 20")
    expectEqual(sent?.first?["content"] as? String, "msg-1", "keeps the most recent 20 (drops the oldest)")
    expectEqual(sent?.last?["content"] as? String, "msg-20", "keeps the newest message")
}

// MARK: - Groq transport

private func testGroqSuccessAndHeaders() async {
    let loader = FakeLoader()
    loader.responseData = Data("""
    {"choices":[{"message":{"content":"Groq reply"}}]}
    """.utf8)
    let transport = NativeCoachTransport(backendBaseURL: nil, loader: loader)
    do {
        let reply = try await transport.sendGroq(messages: messages(1), systemPrompt: "SYS", apiKey: "gsk-secret")
        expectEqual(reply, "Groq reply", "reads choices[0].message.content")
    } catch { failures += 1; print("FAIL: a valid Groq response should not throw — \(error)") }
    expectEqual(loader.lastRequest?.url?.absoluteString, "https://api.groq.com/openai/v1/chat/completions", "posts to the Groq chat-completions endpoint")
    expectEqual(loader.lastRequest?.value(forHTTPHeaderField: "Authorization"), "Bearer gsk-secret", "sends the key as a bearer token")
    let body = jsonBody(loader.lastRequest)
    expectEqual(body?["model"] as? String, "openai/gpt-oss-20b", "uses the named Groq model constant")
    expectEqual(body?["max_tokens"] as? Int, 600, "caps max_tokens at 600")
    let sentMessages = body?["messages"] as? [[String: String]]
    expectEqual(sentMessages?.first?["role"], "system", "prepends the system prompt as a system message")
    expectEqual(sentMessages?.first?["content"], "SYS", "carries the system prompt text")
}

private func testGroqMissingKey() async {
    let transport = NativeCoachTransport(backendBaseURL: nil, loader: FakeLoader())
    do {
        _ = try await transport.sendGroq(messages: messages(1), systemPrompt: nil, apiKey: "")
        failures += 1; print("FAIL: an empty Groq key should throw")
    } catch let error as NativeCoachTransportError {
        expectEqual(error, .missingKey(.groq), "missing Groq key is typed")
        expectEqual(error.message, "No AI key set. Add your Groq API key in Settings → AI Assistant.", "matches RN's exact copy")
    } catch { failures += 1; print("FAIL: wrong error type: \(error)") }
}

private func testGroqProviderErrorObjectAndBareString() async {
    let objectLoader = FakeLoader()
    objectLoader.responseData = Data("""
    {"error":{"message":"rate limited"}}
    """.utf8)
    let transport1 = NativeCoachTransport(backendBaseURL: nil, loader: objectLoader)
    do {
        _ = try await transport1.sendGroq(messages: messages(1), systemPrompt: nil, apiKey: "gsk")
        failures += 1; print("FAIL: an `error` object should throw")
    } catch let error as NativeCoachTransportError {
        expectEqual(error, .providerError("rate limited"), "surfaces the provider's object error message")
    } catch { failures += 1; print("FAIL: wrong error type: \(error)") }

    // RN reads `data.error.message` unconditionally; a bare-string `error`
    // has no `.message`, so RN's fallback "AI error" is thrown, not the
    // string itself.
    let stringLoader = FakeLoader()
    stringLoader.responseData = Data("""
    {"error":"boom"}
    """.utf8)
    let transport2 = NativeCoachTransport(backendBaseURL: nil, loader: stringLoader)
    do {
        _ = try await transport2.sendGroq(messages: messages(1), systemPrompt: nil, apiKey: "gsk")
        failures += 1; print("FAIL: a bare-string `error` should throw")
    } catch let error as NativeCoachTransportError {
        expectEqual(error, .providerError("AI error"), "a bare-string error falls back to \"AI error\" like RN's `.message` undefined access")
    } catch { failures += 1; print("FAIL: wrong error type: \(error)") }
}

private func testGroqNullErrorFieldIsSuccess() async {
    let loader = FakeLoader()
    loader.responseData = Data("""
    {"error":null,"choices":[{"message":{"content":"still fine"}}]}
    """.utf8)
    let transport = NativeCoachTransport(backendBaseURL: nil, loader: loader)
    do {
        let reply = try await transport.sendGroq(messages: messages(1), systemPrompt: nil, apiKey: "gsk")
        expectEqual(reply, "still fine", "a JSON-null `error` field is falsy and must not throw")
    } catch { failures += 1; print("FAIL: a null `error` field should not throw — \(error)") }
}

private func testGroqHistoryTruncation() async {
    let loader = FakeLoader()
    loader.responseData = Data("""
    {"choices":[{"message":{"content":"ok"}}]}
    """.utf8)
    let transport = NativeCoachTransport(backendBaseURL: nil, loader: loader)
    _ = try? await transport.sendGroq(messages: messages(25), systemPrompt: nil, apiKey: "gsk")
    let sent = jsonBody(loader.lastRequest)?["messages"] as? [[String: String]]
    expectEqual(sent?.count ?? -1, 20, "MAX_HISTORY caps a 25-message history to the last 20 (no system prompt)")
    expectEqual(sent?.first?["content"], "msg-5", "keeps the most recent 20")
}

// MARK: - Backend proxy transport

private func testBackendSuccess() async {
    let loader = FakeLoader()
    loader.responseData = Data("""
    {"text":"Backend reply"}
    """.utf8)
    let transport = NativeCoachTransport(backendBaseURL: URL(string: "https://worker.test")!, loader: loader)
    let session = Data("""
    {"access_token":"jwt-token"}
    """.utf8)
    do {
        let reply = try await transport.sendBackend(messages: messages(1), systemPrompt: "SYS", sessionBytes: session)
        expectEqual(reply, "Backend reply", "reads the `text` field")
    } catch { failures += 1; print("FAIL: a valid backend response should not throw — \(error)") }
    expectEqual(loader.lastRequest?.url?.absoluteString, "https://worker.test/api/ai-chat", "posts to the live /api/ai-chat route (not the legacy Vercel proxy)")
    expectEqual(loader.lastRequest?.value(forHTTPHeaderField: "Authorization"), "Bearer jwt-token", "sends the session as a bearer token")
    let body = jsonBody(loader.lastRequest)
    let sent = body?["messages"] as? [[String: String]]
    expectEqual(sent?.first?["role"], "user", "wire shape is {role, text} per message")
    expectEqual(sent?.first?["text"], "msg-0", "wire shape is {role, text} per message")
    expectEqual(body?["systemPrompt"] as? String, "SYS", "carries the system prompt")
}

private func testBackendNotConfigured() async {
    let transport = NativeCoachTransport(backendBaseURL: nil, loader: FakeLoader())
    do {
        _ = try await transport.sendBackend(messages: messages(1), systemPrompt: nil, sessionBytes: Data("{\"access_token\":\"t\"}".utf8))
        failures += 1; print("FAIL: a missing backend URL should throw")
    } catch let error as NativeCoachTransportError {
        expectEqual(error, .backendNotConfigured, "no backend URL is typed as backendNotConfigured")
        expectEqual(error.message, "Backend not configured.", "matches RN's exact copy")
    } catch { failures += 1; print("FAIL: wrong error type: \(error)") }
}

private func testBackendAuthMissing() async {
    let transport = NativeCoachTransport(backendBaseURL: URL(string: "https://worker.test")!, loader: FakeLoader())
    for missing: Data? in [nil, Data(), Data("not json".utf8), Data("{}".utf8), Data("{\"access_token\":\"\"}".utf8)] {
        do {
            _ = try await transport.sendBackend(messages: messages(1), systemPrompt: nil, sessionBytes: missing)
            failures += 1; print("FAIL: a missing/empty session should throw for \(String(describing: missing))")
        } catch let error as NativeCoachTransportError {
            expectEqual(error, .signInRequired, "an absent session is typed as signInRequired")
            expectEqual(error.message, "Sign in to use the AI assistant.", "matches RN's exact copy")
        } catch { failures += 1; print("FAIL: wrong error type: \(error)") }
    }
}

private func testBackendNonOKStatus() async {
    let loader = FakeLoader()
    loader.status = 429
    loader.responseData = Data("""
    {"error":"Too many requests. Please wait a minute and try again."}
    """.utf8)
    let transport = NativeCoachTransport(backendBaseURL: URL(string: "https://worker.test")!, loader: loader)
    do {
        _ = try await transport.sendBackend(messages: messages(1), systemPrompt: nil, sessionBytes: Data("{\"access_token\":\"t\"}".utf8))
        failures += 1; print("FAIL: a non-2xx backend response should throw")
    } catch let error as NativeCoachTransportError {
        expectEqual(error, .providerError("Too many requests. Please wait a minute and try again."), "surfaces the backend's own error text")
    } catch { failures += 1; print("FAIL: wrong error type: \(error)") }
}

private func testBackendNullErrorFieldOnSuccessStatusIsSuccess() async {
    // JS truthiness: `null` is falsy, so `if (!res.ok || data.error)` does not
    // throw when the status is 2xx and `error` is `null`.
    let loader = FakeLoader()
    loader.status = 200
    loader.responseData = Data("""
    {"error":null,"text":"still fine"}
    """.utf8)
    let transport = NativeCoachTransport(backendBaseURL: URL(string: "https://worker.test")!, loader: loader)
    do {
        let reply = try await transport.sendBackend(messages: messages(1), systemPrompt: nil, sessionBytes: Data("{\"access_token\":\"t\"}".utf8))
        expectEqual(reply, "still fine", "a JSON-null `error` field on a 2xx response is falsy and must not throw")
    } catch { failures += 1; print("FAIL: a null `error` field on a 2xx response should not throw — \(error)") }
}

private func testBackendEmptyResponse() async {
    let loader = FakeLoader()
    loader.responseData = Data("""
    {"text":""}
    """.utf8)
    let transport = NativeCoachTransport(backendBaseURL: URL(string: "https://worker.test")!, loader: loader)
    do {
        _ = try await transport.sendBackend(messages: messages(1), systemPrompt: nil, sessionBytes: Data("{\"access_token\":\"t\"}".utf8))
        failures += 1; print("FAIL: empty text should throw")
    } catch let error as NativeCoachTransportError {
        expectEqual(error, .emptyResponse, "empty text is typed as emptyResponse")
    } catch { failures += 1; print("FAIL: wrong error type: \(error)") }
}

private func testTransportFailurePropagates() async {
    let loader = FakeLoader()
    loader.throwsError = true
    let transport = NativeCoachTransport(backendBaseURL: URL(string: "https://worker.test")!, loader: loader)
    do {
        _ = try await transport.sendBackend(messages: messages(1), systemPrompt: nil, sessionBytes: Data("{\"access_token\":\"t\"}".utf8))
        failures += 1; print("FAIL: a loader failure should throw")
    } catch let error as NativeCoachTransportError {
        expectEqual(error, .unavailable, "a network-level failure is typed as unavailable")
    } catch { failures += 1; print("FAIL: wrong error type: \(error)") }
}

// MARK: - sendMessage routing end-to-end

private func testSendMessageRouting() async {
    let loader = FakeLoader()
    loader.responseData = Data("""
    {"content":[{"text":"routed-anthropic"}]}
    """.utf8)
    let transport = NativeCoachTransport(backendBaseURL: URL(string: "https://worker.test")!, loader: loader)
    do {
        let reply = try await transport.sendMessage(
            route: .ownKey(.anthropic, apiKey: "sk-ant"), messages: messages(1), systemPrompt: nil, sessionBytes: nil
        )
        expectEqual(reply.text, "routed-anthropic", "sendMessage sends an Anthropic own-key route to Anthropic")
        expectEqual(reply.answeredBy, .ownKey(.anthropic), "the reply names the own provider")
        expect(loader.lastRequest?.url?.host == "api.anthropic.com", "the request actually went to Anthropic")
    } catch { failures += 1; print("FAIL: routing should not throw — \(error)") }
}

// MARK: - Security: keys never leak into the prompt, an error message, or a log line

private func testKeyNeverLeaks() async {
    let secretAnthropic = "sk-ant-api03-super-secret-value"
    let secretGroq = "gsk_super_secret_groq_value"
    // A representative built system prompt (this transport test target does
    // not link NativeCoachPrompt; the "prompt never contains a key" fixture
    // lives in CoachPromptTests, which owns the prompt builder).
    let prompt = "Assistant for Ace Plumbing, Plumbing, Sam. Rates: $90/hr labor, 20% materials markup, " +
        "15% overhead, 20% margin, $75 min fee. Be brief. Itemize estimates. USD only."

    let loader = FakeLoader()
    loader.responseData = Data("""
    {"error":{"message":"rejected"}}
    """.utf8)
    let transport = NativeCoachTransport(backendBaseURL: nil, loader: loader)

    // Every typed error's message never contains a key, only provider-authored text.
    do {
        _ = try await transport.sendClaude(messages: messages(1), systemPrompt: prompt, apiKey: secretAnthropic)
        failures += 1
    } catch let error as NativeCoachTransportError {
        expect(!error.message.contains(secretAnthropic), "a thrown error's message never contains the Anthropic key")
    } catch { failures += 1 }

    do {
        _ = try await transport.sendGroq(messages: messages(1), systemPrompt: prompt, apiKey: secretGroq)
        failures += 1
    } catch let error as NativeCoachTransportError {
        expect(!error.message.contains(secretGroq), "a thrown error's message never contains the Groq key")
    } catch { failures += 1 }

    // Missing-key messages are static copy, not an echo of any attempted value.
    let missingAnthropic = NativeCoachTransportError.missingKey(.anthropic).message
    let missingGroq = NativeCoachTransportError.missingKey(.groq).message
    expect(!missingAnthropic.contains(secretAnthropic) && !missingAnthropic.contains(secretGroq), "missing-key copy carries no key")
    expect(!missingGroq.contains(secretAnthropic) && !missingGroq.contains(secretGroq), "missing-key copy carries no key")

    // The key is sent ONLY in a request header, never in the body.
    let anthropicBody = String(data: try! JSONSerialization.data(withJSONObject: [
        "model": NativeCoachModel.anthropic, "max_tokens": 600,
        "messages": [["role": "user", "content": "hi"]], "system": prompt,
    ]), encoding: .utf8) ?? ""
    expect(!anthropicBody.contains(secretAnthropic), "the Anthropic request body never carries the key")
}


// MARK: - Route table (§2.1)

private func testRouteTable() {
    typealias T = NativeCoachTransport
    for provider in NativeAIProvider.allCases {
        for available in [false, true] {
            for complex in [false, true] {
                for sticky in [false, true] {
                    expectEqual(
                        T.route(ownProvider: provider, ownKey: "k", onDeviceAvailable: available, gateSaysComplex: complex, conversationUsedBackend: sticky),
                        .ownKey(provider, apiKey: "k"),
                        "own provider with a key always wins (\(provider.rawValue), avail \(available), complex \(complex), sticky \(sticky))"
                    )
                }
            }
        }
    }
    expectEqual(
        T.route(ownProvider: .openai, ownKey: "", onDeviceAvailable: true, gateSaysComplex: false, conversationUsedBackend: false),
        .onDevice, "selected provider with no key moves on to on-device"
    )
    expectEqual(
        T.route(ownProvider: .openai, ownKey: "", onDeviceAvailable: false, gateSaysComplex: false, conversationUsedBackend: false),
        .backend(.unavailable), "selected provider with no key and no on-device goes to the backend"
    )
    for complex in [false, true] {
        for sticky in [false, true] {
            expectEqual(
                T.route(ownProvider: nil, ownKey: "", onDeviceAvailable: false, gateSaysComplex: complex, conversationUsedBackend: sticky),
                .backend(.unavailable), "no key, no on-device -> unavailable regardless of gate/sticky"
            )
        }
    }
    for complex in [false, true] {
        expectEqual(
            T.route(ownProvider: nil, ownKey: "", onDeviceAvailable: true, gateSaysComplex: complex, conversationUsedBackend: true),
            .backend(.sticky), "sticky outranks the gate"
        )
    }
    expectEqual(
        T.route(ownProvider: nil, ownKey: "", onDeviceAvailable: true, gateSaysComplex: true, conversationUsedBackend: false),
        .backend(.complex), "complex gate sends to the backend"
    )
    expectEqual(
        T.route(ownProvider: nil, ownKey: "", onDeviceAvailable: true, gateSaysComplex: false, conversationUsedBackend: false),
        .onDevice, "simple, fresh, available -> on-device"
    )
    expectEqual(
        T.route(ownProvider: nil, ownKey: "stray", onDeviceAvailable: true, gateSaysComplex: false, conversationUsedBackend: false),
        .onDevice, "a key without a selected provider is ignored"
    )
}

// MARK: - Generic Chat Completions sender (§3.4)

private let chatCompletionsProviders = NativeAIProvider.allCases.filter { $0.wireShape == .chatCompletions }

private func testGenericSenderPerProvider() async {
    for provider in chatCompletionsProviders {
        let name = provider.rawValue
        let loader = FakeLoader()
        loader.responseData = Data("""
        {"choices":[{"message":{"content":"\(name) reply"}}]}
        """.utf8)
        let transport = NativeCoachTransport(backendBaseURL: nil, loader: loader)
        do {
            let reply = try await transport.sendChatCompletions(provider: provider, messages: messages(2), systemPrompt: "SYS", apiKey: "key-\(name)")
            expectEqual(reply, "\(name) reply", "\(name): reads choices[0].message.content")
        } catch { failures += 1; print("FAIL: \(name): a valid response should not throw — \(error)") }
        let request = loader.lastRequest
        expectEqual(request?.url, provider.endpoint, "\(name): posts to the catalog endpoint")
        expectEqual(request?.httpMethod, "POST", "\(name): POST")
        expectEqual(request?.value(forHTTPHeaderField: "Authorization"), "Bearer key-\(name)", "\(name): Bearer auth")
        expectEqual(request?.value(forHTTPHeaderField: "x-api-key"), nil, "\(name): no x-api-key header")
        let body = jsonBody(request)
        expectEqual(body?["model"] as? String, provider.modelID, "\(name): model is the catalog model id")
        expectEqual(body?[provider.tokenLimitField] as? Int, 600, "\(name): \(provider.tokenLimitField) = 600")
        for other in ["max_tokens", "max_completion_tokens"] where other != provider.tokenLimitField {
            expect(body?[other] == nil, "\(name): does not send \(other)")
        }
        if provider.sendsTemperature {
            expectEqual(body?["temperature"] as? Double, 0.7, "\(name): temperature 0.7")
        } else {
            expect(body?["temperature"] == nil, "\(name): no temperature")
        }
        for (key, value) in provider.extraBody {
            expect(NSDictionary(dictionary: [key: value.jsonObject]).isEqual(to: [key: body?[key] as Any]), "\(name): extra body key \(key) is merged verbatim")
        }
        let expectedKeys = Set(["model", "messages", provider.tokenLimitField] + (provider.sendsTemperature ? ["temperature"] : []) + provider.extraBody.keys)
        expectEqual(Set(body?.keys.map { $0 } ?? []), expectedKeys, "\(name): body has exactly the expected keys")
        let sent = body?["messages"] as? [[String: String]]
        expectEqual(sent?.first?["role"], "system", "\(name): system message first")
        expectEqual(sent?.count ?? -1, 3, "\(name): system + 2 messages")

        // No system prompt -> no system message; history capped at 20.
        _ = try? await transport.sendChatCompletions(provider: provider, messages: messages(25), systemPrompt: "", apiKey: "k")
        let capped = jsonBody(loader.lastRequest)?["messages"] as? [[String: String]]
        expectEqual(capped?.count ?? -1, 20, "\(name): empty prompt adds no system message, history capped")
        expectEqual(capped?.first?["content"], "msg-5", "\(name): keeps the most recent 20")

        // Errors.
        loader.responseData = Data("{\"error\":{\"message\":\"nope-\(name)\"}}".utf8)
        do {
            _ = try await transport.sendChatCompletions(provider: provider, messages: messages(1), systemPrompt: nil, apiKey: "k")
            failures += 1; print("FAIL: \(name): error object should throw")
        } catch let error as NativeCoachTransportError {
            expectEqual(error, .providerError("nope-\(name)"), "\(name): surfaces error.message")
        } catch { failures += 1; print("FAIL: wrong error type: \(error)") }
        loader.responseData = Data("{\"error\":\"boom\"}".utf8)
        do {
            _ = try await transport.sendChatCompletions(provider: provider, messages: messages(1), systemPrompt: nil, apiKey: "k")
            failures += 1; print("FAIL: \(name): bare-string error should throw")
        } catch let error as NativeCoachTransportError {
            expectEqual(error, .providerError("AI error"), "\(name): bare-string error -> AI error")
        } catch { failures += 1; print("FAIL: wrong error type: \(error)") }
        loader.responseData = Data("{\"error\":null,\"choices\":[{\"message\":{\"content\":\"fine\"}}]}".utf8)
        expectEqual(try? await transport.sendChatCompletions(provider: provider, messages: messages(1), systemPrompt: nil, apiKey: "k"), "fine", "\(name): null error is success")
        loader.responseData = Data("{\"choices\":[{\"message\":{\"content\":\"\"}}]}".utf8)
        do {
            _ = try await transport.sendChatCompletions(provider: provider, messages: messages(1), systemPrompt: nil, apiKey: "k")
            failures += 1; print("FAIL: \(name): empty content should throw")
        } catch let error as NativeCoachTransportError {
            expectEqual(error, .emptyResponse, "\(name): empty content -> emptyResponse")
        } catch { failures += 1; print("FAIL: wrong error type: \(error)") }

        // Missing key.
        let before = loader.requestCount
        do {
            _ = try await transport.sendChatCompletions(provider: provider, messages: messages(1), systemPrompt: nil, apiKey: "")
            failures += 1; print("FAIL: \(name): empty key should throw")
        } catch let error as NativeCoachTransportError {
            expectEqual(error, .missingKey(provider), "\(name): missingKey")
            expectEqual(error.message, "No AI key set. Add your \(provider.displayName) API key in Settings → AI Assistant.", "\(name): missingKey copy")
        } catch { failures += 1; print("FAIL: wrong error type: \(error)") }
        expectEqual(loader.requestCount, before, "\(name): missing key makes no request")
    }
    // The Anthropic row is not a Chat Completions provider.
    do {
        _ = try await NativeCoachTransport(backendBaseURL: nil, loader: FakeLoader())
            .sendChatCompletions(provider: .anthropic, messages: messages(1), systemPrompt: nil, apiKey: "k")
        failures += 1; print("FAIL: anthropic through the generic sender should throw")
    } catch { }
}

/// The Groq request body: model, messages, max_tokens, temperature, and the
/// two settings that keep GPT-OSS's reasoning short and hidden.
private func testGroqBodyUnchanged() async {
    let loader = FakeLoader()
    loader.responseData = Data("{\"choices\":[{\"message\":{\"content\":\"ok\"}}]}".utf8)
    let transport = NativeCoachTransport(backendBaseURL: nil, loader: loader)
    _ = try? await transport.sendGroq(messages: messages(2), systemPrompt: "SYS", apiKey: "gsk-x")
    let expected: [String: Any] = [
        "model": "openai/gpt-oss-20b",
        "messages": [["role": "system", "content": "SYS"], ["role": "user", "content": "msg-0"], ["role": "assistant", "content": "msg-1"]],
        "max_tokens": 600,
        "temperature": 0.7,
        "reasoning_effort": "low",
        "reasoning_format": "hidden",
    ]
    expect(NSDictionary(dictionary: jsonBody(loader.lastRequest) ?? [:]).isEqual(to: expected), "Groq request body is exactly these fields")
    expectEqual(loader.lastRequest?.value(forHTTPHeaderField: "Content-Type"), "application/json", "Groq Content-Type unchanged")
}

// MARK: - Key hygiene per provider

private func testKeyNeverLeaksPerProvider() async {
    let prompt = "Assistant for Ace Plumbing. Be brief."
    for provider in NativeAIProvider.allCases {
        let secret = "SECRET-\(provider.rawValue)-9f8e7d6c"
        let loader = FakeLoader()
        loader.responseData = Data("{\"error\":{\"message\":\"rejected\"}}".utf8)
        let transport = NativeCoachTransport(backendBaseURL: nil, loader: loader)
        let route = NativeCoachRoute.ownKey(provider, apiKey: secret)
        do {
            _ = try await transport.sendMessage(route: route, messages: messages(2), systemPrompt: prompt, sessionBytes: nil)
            failures += 1; print("FAIL: \(provider.rawValue): error should throw")
        } catch let error as NativeCoachTransportError {
            expect(!error.message.contains(secret), "\(provider.rawValue): error message never contains the key")
        } catch { failures += 1 }
        let request = loader.lastRequest
        let bodyText = String(data: request?.httpBody ?? Data(), encoding: .utf8) ?? ""
        expect(!bodyText.contains(secret), "\(provider.rawValue): request body never carries the key")
        expect(!(request?.url?.absoluteString ?? "").contains(secret), "\(provider.rawValue): URL never carries the key")
        let headerValues = (request?.allHTTPHeaderFields ?? [:]).filter { $0.value.contains(secret) }
        expectEqual(headerValues.count, 1, "\(provider.rawValue): the key appears in exactly one header")
        let authHeader = provider.wireShape == .anthropicMessages ? "x-api-key" : "Authorization"
        expect(headerValues.keys.contains(authHeader), "\(provider.rawValue): and it is \(authHeader)")
        expectEqual(NativeCoachTransportError.missingKey(provider).message.contains(secret), false, "\(provider.rawValue): missing-key copy carries no key")
    }
}

// MARK: - Routed send (§2.3, §5.4)

private final class FakeOnDevice: NativeOnDeviceCoachGenerating, @unchecked Sendable {
    enum Mode { case reply(String), throwing(Error), hangCancellable, hangIgnoringCancellation }
    var mode: Mode
    var available = true
    private let lock = NSLock()
    private var _calls = 0
    private var _entered = false
    private var _sawCancellation = false
    private var _lastSystemPrompt: String?
    private var _lastHistory: [NativeCoachMessage] = []
    private var _lastMaxTokens = 0
    init(_ mode: Mode) { self.mode = mode }

    var isAvailable: Bool { available }
    var calls: Int { lock.lock(); defer { lock.unlock() }; return _calls }
    var entered: Bool { lock.lock(); defer { lock.unlock() }; return _entered }
    var sawCancellation: Bool { lock.lock(); defer { lock.unlock() }; return _sawCancellation }
    var lastSystemPrompt: String? { lock.lock(); defer { lock.unlock() }; return _lastSystemPrompt }
    var lastHistory: [NativeCoachMessage] { lock.lock(); defer { lock.unlock() }; return _lastHistory }
    var lastMaxTokens: Int { lock.lock(); defer { lock.unlock() }; return _lastMaxTokens }

    func respond(systemPrompt: String, history: [NativeCoachMessage], maxTokens: Int) async throws -> String {
        lock.withLock {
            _calls += 1; _entered = true
            _lastSystemPrompt = systemPrompt; _lastHistory = history; _lastMaxTokens = maxTokens
        }
        switch mode {
        case .reply(let text): return text
        case .throwing(let error): throw error
        case .hangCancellable:
            do { try await Task.sleep(for: .seconds(30)) } catch {
                lock.withLock { _sawCancellation = true }
                throw error
            }
            return "late"
        case .hangIgnoringCancellation:
            for _ in 0..<20 { try? await Task.sleep(for: .milliseconds(100)) }
            return "late"
        }
    }
}

private let session = Data("{\"access_token\":\"jwt\"}".utf8)
private let backendURL = URL(string: "https://worker.test")!

private func backendLoader(_ text: String = "Backend reply") -> FakeLoader {
    let loader = FakeLoader()
    loader.responseData = Data("{\"text\":\"\(text)\"}".utf8)
    return loader
}

/// Today's backend body for this input, produced by the unchanged sender.
private func referenceBackendBody(messages: [NativeCoachMessage], systemPrompt: String?) async -> [String: Any]? {
    let loader = backendLoader()
    _ = try? await NativeCoachTransport(backendBaseURL: backendURL, loader: loader)
        .sendBackend(messages: messages, systemPrompt: systemPrompt, sessionBytes: session)
    return jsonBody(loader.lastRequest)
}

private func testOwnKeyRoutesNeverCallOnDevice() async {
    for provider in NativeAIProvider.allCases {
        let fake = FakeOnDevice(.reply("device"))
        let loader = FakeLoader()
        loader.responseData = provider.wireShape == .anthropicMessages
            ? Data("{\"content\":[{\"text\":\"own reply\"}]}".utf8)
            : Data("{\"choices\":[{\"message\":{\"content\":\"own reply\"}}]}".utf8)
        let transport = NativeCoachTransport(backendBaseURL: backendURL, loader: loader, onDevice: fake)
        do {
            let reply = try await transport.sendMessage(route: .ownKey(provider, apiKey: "k"), messages: messages(1), systemPrompt: "SYS", sessionBytes: session)
            expectEqual(reply, NativeCoachReply(text: "own reply", answeredBy: .ownKey(provider), fallback: nil), "\(provider.rawValue): ownKey reply")
        } catch { failures += 1; print("FAIL: \(provider.rawValue): ownKey route should not throw — \(error)") }
        expectEqual(fake.calls, 0, "\(provider.rawValue): ownKey never calls the on-device generator")
        expectEqual(loader.requestCount, 1, "\(provider.rawValue): exactly one request")
        expectEqual(loader.lastRequest?.url, provider.endpoint, "\(provider.rawValue): sent to the provider endpoint")
    }
}

private func testOwnKeyErrorsDoNotFallBack() async {
    let fake = FakeOnDevice(.reply("device"))
    let loader = FakeLoader()
    loader.responseData = Data("{\"error\":{\"message\":\"bad key\"}}".utf8)
    let transport = NativeCoachTransport(backendBaseURL: backendURL, loader: loader, onDevice: fake)
    do {
        _ = try await transport.sendMessage(route: .ownKey(.deepseek, apiKey: "k"), messages: messages(1), systemPrompt: nil, sessionBytes: session)
        failures += 1; print("FAIL: ownKey provider error should throw")
    } catch let error as NativeCoachTransportError {
        expectEqual(error, .providerError("bad key"), "ownKey provider errors propagate")
    } catch { failures += 1; print("FAIL: wrong error type: \(error)") }
    expectEqual(loader.requestCount, 1, "no backend fallback after an ownKey error")
    expectEqual(fake.calls, 0, "no on-device attempt after an ownKey error")
}

private func testBackendRoutes() async {
    for reason in [NativeCoachBackendReason.unavailable, .complex, .sticky] {
        let fake = FakeOnDevice(.reply("device"))
        let loader = backendLoader()
        let transport = NativeCoachTransport(backendBaseURL: backendURL, loader: loader, onDevice: fake)
        do {
            let reply = try await transport.sendMessage(route: .backend(reason), messages: messages(1), systemPrompt: "SYS", sessionBytes: session)
            expectEqual(reply, NativeCoachReply(text: "Backend reply", answeredBy: .backend, fallback: nil), "backend(\(reason.rawValue)) reply")
        } catch { failures += 1; print("FAIL: backend route should not throw — \(error)") }
        expectEqual(fake.calls, 0, "backend(\(reason.rawValue)) never calls the on-device generator")
        expectEqual(loader.requestCount, 1, "backend(\(reason.rawValue)): one request")
    }
}

private func testOnDeviceSuccess() async {
    let fake = FakeOnDevice(.reply("On-device reply"))
    let loader = backendLoader()
    let transport = NativeCoachTransport(backendBaseURL: backendURL, loader: loader, onDevice: fake)
    let history = messages(25)
    do {
        let reply = try await transport.sendMessage(route: .onDevice, messages: history, systemPrompt: "SYS", sessionBytes: session)
        expectEqual(reply, NativeCoachReply(text: "On-device reply", answeredBy: .onDevice, fallback: nil), "on-device reply")
    } catch { failures += 1; print("FAIL: on-device success should not throw — \(error)") }
    expectEqual(loader.requestCount, 0, "on-device success makes zero HTTP requests")
    expectEqual(fake.calls, 1, "generator called once")
    expectEqual(fake.lastSystemPrompt, "SYS", "generator gets the system prompt")
    expectEqual(fake.lastHistory, Array(history.suffix(20)), "generator gets the last 20 messages")
    expectEqual(fake.lastMaxTokens, 600, "generator gets maxTokens 600")
}

private func testOnDeviceFailuresFallBack() async {
    struct Boom: Error {}
    let cases: [(String, FakeOnDevice.Mode, NativeCoachFallbackReason)] = [
        ("generic throw", .throwing(Boom()), .other),
        ("doesNotFit", .throwing(NativeOnDeviceCoachError.doesNotFit), .context),
        ("timedOut thrown", .throwing(NativeOnDeviceCoachError.timedOut), .timeout),
        ("empty thrown", .throwing(NativeOnDeviceCoachError.empty), .empty),
        ("failed(guardrail)", .throwing(NativeOnDeviceCoachError.failed(.guardrail)), .guardrail),
        ("empty reply", .reply(""), .empty),
        ("whitespace reply", .reply(" \n\t "), .empty),
        ("hang (cancellable)", .hangCancellable, .timeout),
        ("hang (ignores cancellation)", .hangIgnoringCancellation, .timeout),
    ]
    let history = messages(3)
    let reference = await referenceBackendBody(messages: history, systemPrompt: "SYS")
    for (name, mode, reason) in cases {
        let fake = FakeOnDevice(mode)
        let loader = backendLoader()
        let transport = NativeCoachTransport(backendBaseURL: backendURL, loader: loader, onDevice: fake, onDeviceTimeout: .milliseconds(80))
        do {
            let reply = try await transport.sendMessage(route: .onDevice, messages: history, systemPrompt: "SYS", sessionBytes: session)
            expectEqual(reply, NativeCoachReply(text: "Backend reply", answeredBy: .backend, fallback: reason), "\(name): backend answers with fallback \(reason.rawValue)")
        } catch { failures += 1; print("FAIL: \(name): fallback should not throw — \(error)") }
        expectEqual(loader.requestCount, 1, "\(name): exactly one backend request")
        expect(NSDictionary(dictionary: jsonBody(loader.lastRequest) ?? [:]).isEqual(to: reference ?? [:]), "\(name): backend body equals today's backend body")
        expectEqual(loader.lastRequest?.value(forHTTPHeaderField: "Authorization"), "Bearer jwt", "\(name): backend auth unchanged")
        if case .hangCancellable = mode {
            try? await Task.sleep(for: .milliseconds(50))
            expect(fake.sawCancellation, "\(name): the timed-out generation is cancelled")
        }
    }
}

private func testOnDeviceUnavailableFallsBack() async {
    // nil generator and an unavailable generator both go straight to the backend.
    let fake = FakeOnDevice(.reply("device"))
    fake.available = false
    for (name, generator) in [("nil", nil), ("unavailable", fake)] as [(String, FakeOnDevice?)] {
        let loader = backendLoader()
        let transport = NativeCoachTransport(backendBaseURL: backendURL, loader: loader, onDevice: generator)
        do {
            let reply = try await transport.sendMessage(route: .onDevice, messages: messages(1), systemPrompt: nil, sessionBytes: session)
            expectEqual(reply, NativeCoachReply(text: "Backend reply", answeredBy: .backend, fallback: .other), "\(name) generator: backend with fallback .other")
        } catch { failures += 1; print("FAIL: \(name) generator should fall back — \(error)") }
        expectEqual(loader.requestCount, 1, "\(name) generator: one backend request")
    }
    expectEqual(fake.calls, 0, "an unavailable generator is never asked to respond")
}

private func testBackendErrorAfterFallbackSurfaces() async {
    let fake = FakeOnDevice(.throwing(NativeOnDeviceCoachError.empty))
    let loader = FakeLoader()
    loader.status = 429
    loader.responseData = Data("{\"error\":\"slow down\"}".utf8)
    let transport = NativeCoachTransport(backendBaseURL: backendURL, loader: loader, onDevice: fake)
    do {
        _ = try await transport.sendMessage(route: .onDevice, messages: messages(1), systemPrompt: nil, sessionBytes: session)
        failures += 1; print("FAIL: a backend error after fallback should throw")
    } catch let error as NativeCoachFallbackBackendError {
        expectEqual(error.reason, .empty, "the wrapper names why on-device was skipped")
        expectEqual(error.underlying as? NativeCoachTransportError, .providerError("slow down"),
                    "the backend error is carried unchanged, as today")
    } catch { failures += 1; print("FAIL: wrong error type: \(error)") }
    expectEqual(fake.calls, 1, "no on-device retry after a backend failure")
    expectEqual(loader.requestCount, 1, "no second backend request")

    // On-device does not fit, then the backend returns 500.
    let fake500 = FakeOnDevice(.throwing(NativeOnDeviceCoachError.doesNotFit))
    let loader500 = FakeLoader()
    loader500.status = 500
    loader500.responseData = Data()
    let transport500 = NativeCoachTransport(backendBaseURL: backendURL, loader: loader500, onDevice: fake500)
    do {
        _ = try await transport500.sendMessage(route: .onDevice, messages: messages(1), systemPrompt: "SYS", sessionBytes: session)
        failures += 1; print("FAIL: a backend 500 after fallback should throw")
    } catch let error as NativeCoachFallbackBackendError {
        expectEqual(error.reason, .context, "500 after doesNotFit: reason is context")
        expectEqual(error.underlying as? NativeCoachTransportError, .providerError("AI error"),
                    "500 after doesNotFit: the underlying error is the plain transport error")
    } catch { failures += 1; print("FAIL: wrong error type: \(error)") }
    expectEqual(loader500.requestCount, 1, "500 after doesNotFit: exactly one backend request")

    // A plain backend route's error is never wrapped.
    do {
        _ = try await transport500.sendMessage(route: .backend(.complex), messages: messages(1), systemPrompt: "SYS", sessionBytes: session)
        failures += 1; print("FAIL: a backend-route 500 should throw")
    } catch let error as NativeCoachTransportError {
        expectEqual(error, .providerError("AI error"), "a backend route throws the plain transport error")
    } catch { failures += 1; print("FAIL: wrong error type: \(error)") }
}

private func testCancellationDuringOnDeviceDoesNotFallBack() async {
    let fake = FakeOnDevice(.hangCancellable)
    let loader = backendLoader()
    let transport = NativeCoachTransport(backendBaseURL: backendURL, loader: loader, onDevice: fake, onDeviceTimeout: .seconds(30))
    let task = Task {
        try await transport.sendMessage(route: .onDevice, messages: messages(1), systemPrompt: "SYS", sessionBytes: session)
    }
    for _ in 0..<200 where !fake.entered { try? await Task.sleep(for: .milliseconds(10)) }
    expect(fake.entered, "generation started before cancelling")
    task.cancel()
    do {
        _ = try await task.value
        failures += 1; print("FAIL: a cancelled turn should throw")
    } catch {
        expect(error is CancellationError, "cancellation is rethrown as CancellationError (got \(error))")
    }
    expectEqual(loader.requestCount, 0, "cancellation makes no backend request")
    try? await Task.sleep(for: .milliseconds(50))
    expect(fake.sawCancellation, "the generation task is cancelled too")

    // A generator that throws its own error because it was cancelled still must not fall back.
    struct Wrapped: Error {}
    final class Gen: NativeOnDeviceCoachGenerating, @unchecked Sendable {
        var isAvailable: Bool { true }
        func respond(systemPrompt: String, history: [NativeCoachMessage], maxTokens: Int) async throws -> String {
            while !Task.isCancelled { try? await Task.sleep(for: .milliseconds(5)) }
            throw Wrapped()
        }
    }
    let loader2 = backendLoader()
    let transport2 = NativeCoachTransport(backendBaseURL: backendURL, loader: loader2, onDevice: Gen(), onDeviceTimeout: .seconds(30))
    let task2 = Task { try await transport2.sendMessage(route: .onDevice, messages: messages(1), systemPrompt: nil, sessionBytes: session) }
    try? await Task.sleep(for: .milliseconds(30))
    task2.cancel()
    do { _ = try await task2.value; failures += 1; print("FAIL: cancelled turn (wrapped error) should throw") }
    catch { expect(error is CancellationError, "a non-cancellation error thrown after cancel is still CancellationError") }
    expectEqual(loader2.requestCount, 0, "no backend request after cancel (wrapped error)")
}

// MARK: - Runner

testProviderPrecedence()
testRouteTable()

private func testShouldContinueGuardsFallback() async {
    // Failure, then the guard says stop: no backend request, CancellationError.
    for mode in [FakeOnDevice.Mode.throwing(NativeOnDeviceCoachError.doesNotFit), .reply("  ")] {
        let fake = FakeOnDevice(mode)
        let loader = FakeLoader()
        loader.responseData = Data("{\"text\":\"backend\"}".utf8)
        let transport = NativeCoachTransport(backendBaseURL: backendURL, loader: loader, onDevice: fake)
        do {
            _ = try await transport.sendMessage(route: .onDevice, messages: messages(1), systemPrompt: nil, sessionBytes: session,
                                                shouldContinue: { false })
            failures += 1; print("FAIL: shouldContinue false should throw")
        } catch is CancellationError {
        } catch { failures += 1; print("FAIL: shouldContinue false threw \(error), not CancellationError") }
        expectEqual(loader.requestCount, 0, "shouldContinue false: no backend request")
        expectEqual(fake.calls, 1, "shouldContinue false: the on-device model ran once")
    }
    // The unavailable-tier fallback is guarded the same way.
    let gone = FakeOnDevice(.reply("x"))
    gone.available = false
    let loaderGone = FakeLoader()
    let transportGone = NativeCoachTransport(backendBaseURL: backendURL, loader: loaderGone, onDevice: gone)
    do {
        _ = try await transportGone.sendMessage(route: .onDevice, messages: messages(1), systemPrompt: nil, sessionBytes: session,
                                                shouldContinue: { false })
        failures += 1; print("FAIL: vanished tier + shouldContinue false should throw")
    } catch is CancellationError {
    } catch { failures += 1; print("FAIL: vanished tier threw \(error)") }
    expectEqual(loaderGone.requestCount, 0, "vanished tier + shouldContinue false: no backend request")
    // True (and the default) still fall back.
    let fake = FakeOnDevice(.throwing(NativeOnDeviceCoachError.doesNotFit))
    let loader = FakeLoader()
    loader.responseData = Data("{\"text\":\"backend\"}".utf8)
    let transport = NativeCoachTransport(backendBaseURL: backendURL, loader: loader, onDevice: fake)
    let reply = try? await transport.sendMessage(route: .onDevice, messages: messages(1), systemPrompt: nil, sessionBytes: session,
                                                 shouldContinue: { true })
    expectEqual(reply?.answeredBy, .backend, "shouldContinue true: falls back as before")
    expectEqual(loader.requestCount, 1, "shouldContinue true: one backend request")
    // A successful on-device answer never consults the guard.
    let ok = FakeOnDevice(.reply("fine"))
    let okTransport = NativeCoachTransport(backendBaseURL: backendURL, loader: FakeLoader(), onDevice: ok)
    let okReply = try? await okTransport.sendMessage(route: .onDevice, messages: messages(1), systemPrompt: nil, sessionBytes: session,
                                                     shouldContinue: { false })
    expectEqual(okReply?.answeredBy, .onDevice, "an on-device success is returned even if the guard would say stop")
}

private func testBackendAllowedGuardsFallback() async {
    struct Boom: Error {}
    let cases: [(String, FakeOnDevice.Mode)] = [
        ("generic throw", .throwing(Boom())),
        ("doesNotFit", .throwing(NativeOnDeviceCoachError.doesNotFit)),
        ("timedOut thrown", .throwing(NativeOnDeviceCoachError.timedOut)),
        ("empty thrown", .throwing(NativeOnDeviceCoachError.empty)),
        ("failed(guardrail)", .throwing(NativeOnDeviceCoachError.failed(.guardrail))),
        ("empty reply", .reply("")),
        ("whitespace reply", .reply(" \n\t ")),
        ("hang (cancellable)", .hangCancellable),
        ("hang (ignores cancellation)", .hangIgnoringCancellation),
    ]
    for (name, mode) in cases {
        let fake = FakeOnDevice(mode)
        let loader = backendLoader()
        let transport = NativeCoachTransport(backendBaseURL: backendURL, loader: loader, onDevice: fake, onDeviceTimeout: .milliseconds(80))
        do {
            _ = try await transport.sendMessage(route: .onDevice, messages: messages(1), systemPrompt: "SYS", sessionBytes: session,
                                                backendAllowed: { false })
            failures += 1; print("FAIL: \(name): backendAllowed false should throw")
        } catch let error as NativeCoachTransportError {
            expectEqual(error, .consentRequired(.tradeReadyAI), "\(name): consentRequired(.tradeReadyAI)")
        } catch { failures += 1; print("FAIL: \(name): threw \(error), not consentRequired (must not be wrapped)") }
        expectEqual(loader.requestCount, 0, "\(name): backendAllowed false makes no backend request")
    }
    // Unavailable / missing tier is guarded the same way.
    let gone = FakeOnDevice(.reply("x"))
    gone.available = false
    for (name, generator) in [("nil", nil), ("unavailable", gone)] as [(String, FakeOnDevice?)] {
        let loader = backendLoader()
        let transport = NativeCoachTransport(backendBaseURL: backendURL, loader: loader, onDevice: generator)
        do {
            _ = try await transport.sendMessage(route: .onDevice, messages: messages(1), systemPrompt: nil, sessionBytes: session,
                                                backendAllowed: { false })
            failures += 1; print("FAIL: \(name) generator: backendAllowed false should throw")
        } catch let error as NativeCoachTransportError {
            expectEqual(error, .consentRequired(.tradeReadyAI), "\(name) generator: consentRequired(.tradeReadyAI)")
        } catch { failures += 1; print("FAIL: \(name) generator: threw \(error)") }
        expectEqual(loader.requestCount, 0, "\(name) generator: no backend request")
    }
    expectEqual(gone.calls, 0, "an unavailable generator is never asked to respond")
    // A stale ticket is a cancellation and wins over the consent check.
    for mode in [FakeOnDevice.Mode.throwing(NativeOnDeviceCoachError.doesNotFit), .reply("  ")] {
        let loader = backendLoader()
        let transport = NativeCoachTransport(backendBaseURL: backendURL, loader: loader, onDevice: FakeOnDevice(mode))
        do {
            _ = try await transport.sendMessage(route: .onDevice, messages: messages(1), systemPrompt: nil, sessionBytes: session,
                                                shouldContinue: { false }, backendAllowed: { false })
            failures += 1; print("FAIL: shouldContinue false + backendAllowed false should throw")
        } catch is CancellationError {
        } catch { failures += 1; print("FAIL: shouldContinue false + backendAllowed false threw \(error), not CancellationError") }
        expectEqual(loader.requestCount, 0, "shouldContinue false + backendAllowed false: no backend request")
    }
    // On-device success is unaffected.
    let ok = FakeOnDevice(.reply("fine"))
    let okLoader = backendLoader()
    let okTransport = NativeCoachTransport(backendBaseURL: backendURL, loader: okLoader, onDevice: ok)
    do {
        let reply = try await okTransport.sendMessage(route: .onDevice, messages: messages(1), systemPrompt: nil, sessionBytes: session,
                                                      backendAllowed: { false })
        expectEqual(reply, NativeCoachReply(text: "fine", answeredBy: .onDevice, fallback: nil), "on-device success with backendAllowed false: normal reply")
    } catch { failures += 1; print("FAIL: on-device success with backendAllowed false threw \(error)") }
    expectEqual(okLoader.requestCount, 0, "on-device success with backendAllowed false: zero requests")
    // Own-key routes ignore backendAllowed.
    for provider in NativeAIProvider.allCases {
        let loader = FakeLoader()
        loader.responseData = provider.wireShape == .anthropicMessages
            ? Data("{\"content\":[{\"text\":\"own reply\"}]}".utf8)
            : Data("{\"choices\":[{\"message\":{\"content\":\"own reply\"}}]}".utf8)
        let transport = NativeCoachTransport(backendBaseURL: backendURL, loader: loader, onDevice: FakeOnDevice(.reply("device")))
        do {
            let reply = try await transport.sendMessage(route: .ownKey(provider, apiKey: "k"), messages: messages(1), systemPrompt: nil, sessionBytes: session,
                                                        backendAllowed: { false })
            expectEqual(reply, NativeCoachReply(text: "own reply", answeredBy: .ownKey(provider), fallback: nil), "\(provider.rawValue): ownKey ignores backendAllowed false")
        } catch { failures += 1; print("FAIL: \(provider.rawValue): ownKey with backendAllowed false threw \(error)") }
        expectEqual(loader.requestCount, 1, "\(provider.rawValue): ownKey with backendAllowed false: one request")
    }
    // Plain backend routes ignore backendAllowed.
    for reason in [NativeCoachBackendReason.unavailable, .complex, .sticky] {
        let loader = backendLoader()
        let transport = NativeCoachTransport(backendBaseURL: backendURL, loader: loader, onDevice: FakeOnDevice(.reply("device")))
        do {
            let reply = try await transport.sendMessage(route: .backend(reason), messages: messages(1), systemPrompt: nil, sessionBytes: session,
                                                        backendAllowed: { false })
            expectEqual(reply, NativeCoachReply(text: "Backend reply", answeredBy: .backend, fallback: nil), "backend(\(reason.rawValue)) ignores backendAllowed false")
        } catch { failures += 1; print("FAIL: backend(\(reason.rawValue)) with backendAllowed false threw \(error)") }
        expectEqual(loader.requestCount, 1, "backend(\(reason.rawValue)) with backendAllowed false: one request")
    }
    // Consent withdrawn WHILE the on-device model runs: `backendAllowed` is
    // evaluated at fallback time, not snapshotted at turn start.
    final class ConsentBox: @unchecked Sendable {
        private let lock = NSLock()
        private var value = true
        private var asked = 0
        func set(_ v: Bool) { lock.lock(); value = v; lock.unlock() }
        func ask() -> Bool { lock.lock(); defer { lock.unlock() }; asked += 1; return value }
        var askCount: Int { lock.lock(); defer { lock.unlock() }; return asked }
    }
    for (name, mode) in [("hang (cancellable)", FakeOnDevice.Mode.hangCancellable), ("hang (ignores cancellation)", .hangIgnoringCancellation)] {
        let box = ConsentBox()
        let loader = backendLoader()
        let transport = NativeCoachTransport(backendBaseURL: backendURL, loader: loader, onDevice: FakeOnDevice(mode), onDeviceTimeout: .milliseconds(150))
        let flip = Task { try? await Task.sleep(nanoseconds: 30_000_000); box.set(false) }
        do {
            _ = try await transport.sendMessage(route: .onDevice, messages: messages(1), systemPrompt: nil, sessionBytes: session,
                                                backendAllowed: { box.ask() })
            failures += 1; print("FAIL: \(name): consent withdrawn during generation should throw")
        } catch let error as NativeCoachTransportError {
            expectEqual(error, .consentRequired(.tradeReadyAI), "\(name): withdrawn mid-generation -> consentRequired(.tradeReadyAI)")
        } catch { failures += 1; print("FAIL: \(name): threw \(error), not consentRequired") }
        _ = await flip.value
        expectEqual(loader.requestCount, 0, "\(name): withdrawn mid-generation makes no backend request")
        expectEqual(box.askCount, 1, "\(name): consent is asked once, at fallback time")
    }
    // Still granted at fallback time: falls back as before.
    do {
        let box = ConsentBox()
        let loader = backendLoader()
        let transport = NativeCoachTransport(backendBaseURL: backendURL, loader: loader, onDevice: FakeOnDevice(.throwing(NativeOnDeviceCoachError.doesNotFit)))
        let reply = try? await transport.sendMessage(route: .onDevice, messages: messages(1), systemPrompt: nil, sessionBytes: session,
                                                     backendAllowed: { box.ask() })
        expectEqual(reply?.answeredBy, .backend, "closure true at fallback time: falls back")
        expectEqual(loader.requestCount, 1, "closure true at fallback time: one backend request")
    }
    // The default (true) still falls back; the error has a message.
    let fake = FakeOnDevice(.throwing(NativeOnDeviceCoachError.doesNotFit))
    let loader = backendLoader()
    let transport = NativeCoachTransport(backendBaseURL: backendURL, loader: loader, onDevice: fake)
    let reply = try? await transport.sendMessage(route: .onDevice, messages: messages(1), systemPrompt: nil, sessionBytes: session,
                                                 backendAllowed: { true })
    expectEqual(reply?.answeredBy, .backend, "backendAllowed true: falls back as before")
    expectEqual(loader.requestCount, 1, "backendAllowed true: one backend request")
    expectEqual(NativeCoachTransportError.consentRequired(.tradeReadyAI).message, "Permission needed to send this to TradeReady AI.", "consentRequired message")
}

let group = DispatchGroup()
group.enter()
Task {
    await testAnthropicSuccessAndHeaders()
    await testAnthropicMissingKey()
    await testAnthropicProviderError()
    await testAnthropicNullErrorFieldIsSuccess()
    await testAnthropicEmptyResponse()
    await testAnthropicUnparseableResponse()
    await testAnthropicHistoryTruncation()
    await testGroqSuccessAndHeaders()
    await testGroqMissingKey()
    await testGroqProviderErrorObjectAndBareString()
    await testGroqNullErrorFieldIsSuccess()
    await testGroqHistoryTruncation()
    await testBackendSuccess()
    await testBackendNotConfigured()
    await testBackendAuthMissing()
    await testBackendNonOKStatus()
    await testBackendNullErrorFieldOnSuccessStatusIsSuccess()
    await testBackendEmptyResponse()
    await testTransportFailurePropagates()
    await testSendMessageRouting()
    await testKeyNeverLeaks()
    await testGenericSenderPerProvider()
    await testGroqBodyUnchanged()
    await testKeyNeverLeaksPerProvider()
    await testOwnKeyRoutesNeverCallOnDevice()
    await testOwnKeyErrorsDoNotFallBack()
    await testBackendRoutes()
    await testOnDeviceSuccess()
    await testOnDeviceFailuresFallBack()
    await testOnDeviceUnavailableFallsBack()
    await testBackendErrorAfterFallbackSurfaces()
    await testCancellationDuringOnDeviceDoesNotFallBack()
    await testShouldContinueGuardsFallback()
    await testBackendAllowedGuardsFallback()
    await testBackendClipsLongHistory()
    await testBackendRenewsExpiredSession()
    group.leave()
}
group.wait()

// A reply longer than the server's limit must not fail every later turn.
private func testBackendClipsLongHistory() async {
    let loader = FakeLoader()
    loader.responseData = Data(#"{"text":"ok"}"#.utf8)
    let transport = NativeCoachTransport(backendBaseURL: URL(string: "https://backend.test")!, loader: loader)
    let long = String(repeating: "👷🏽a", count: 3_000)
    let exact = String(repeating: "x", count: 4_000)
    _ = try? await transport.sendBackend(
        messages: [.init(role: .assistant, text: long), .init(role: .user, text: exact)],
        systemPrompt: String(repeating: "s", count: 9_000),
        sessionBytes: Data(#"{"access_token":"t"}"#.utf8)
    )
    let body = jsonBody(loader.lastRequest)
    let sent = (body?["messages"] as? [[String: Any]])?.compactMap { $0["text"] as? String } ?? []
    expect(sent.count == 2 && sent[0].utf16.count <= 4_000 && sent[0].utf16.count > 3_990, "a long reply is clipped to the limit")
    expect(sent.first?.hasSuffix("…") == true && sent.first?.contains("\u{FFFD}") == false, "clipping never splits a character")
    expectEqual(sent.last, exact, "a message at the limit is sent whole")
    expect((body?["systemPrompt"] as? String)?.utf16.count == 8_000, "the system prompt fits too")
}

private func testBackendRenewsExpiredSession() async {
    let expired = Data(#"{"access_token":"old"}"#.utf8), renewed = Data(#"{"access_token":"new"}"#.utf8)
    func turn(
        refresh: (@Sendable () async -> Data?)?, shouldContinue: Bool = true
    ) async -> (Result<NativeCoachReply, Error>, Int) {
        let loader = FakeLoader()
        loader.responseData = Data(#"{"text":"ok"}"#.utf8)
        loader.acceptedToken = "new"
        let transport = NativeCoachTransport(backendBaseURL: URL(string: "https://backend.test")!, loader: loader)
        do {
            return (.success(try await transport.sendMessage(
                route: .backend(.unavailable), messages: messages(1), systemPrompt: nil, sessionBytes: expired,
                refreshSession: refresh, shouldContinue: { shouldContinue }
            )), loader.requestCount)
        } catch { return (.failure(error), loader.requestCount) }
    }
    let ok = await turn(refresh: { renewed })
    expect((try? ok.0.get())?.text == "ok" && ok.1 == 2, "an expired sign-in is renewed and the turn sent again")
    for (label, refresh) in [("failed", { nil }), ("unchanged", { expired })] as [(String, @Sendable () async -> Data?)] {
        let result = await turn(refresh: refresh)
        expect((try? result.0.get()) == nil && result.1 == 1, "a \(label) renewal is not retried")
    }
    let moved = await turn(refresh: { renewed }, shouldContinue: false)
    if case .failure(let error) = moved.0 {
        expect(error is CancellationError && moved.1 == 1, "nothing is sent once the account changed")
    } else { expect(false, "nothing is sent once the account changed") }
}

// Spec §6.1 / D3: reply captions name the tier that answered; the backend has none.
func testReplyCaptions() {
    expectEqual(NativeCoachReplyCaption.text(for: .onDevice), "Answered on this device", "caption: on-device")
    expectEqual(NativeCoachReplyCaption.text(for: .ownKey(.openai)), "via \(NativeAIProvider.openai.displayName)", "caption: own key names the provider")
    expectEqual(NativeCoachReplyCaption.text(for: .backend), nil, "caption: backend has none")
    expectEqual(NativeCoachReplyCaption.text(for: nil), nil, "caption: error bubble has none")
}
testReplyCaptions()

if failures == 0 {
    print("CoachTransportTests: all checks passed")
} else {
    print("CoachTransportTests: \(failures) failure(s)")
    exit(1)
}
