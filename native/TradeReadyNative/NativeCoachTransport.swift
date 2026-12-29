import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

// MARK: - Coach transport and provider routing (task 10.10, requirement C1)
//
// Port of `utils/aiService.ts`'s three transports. RN's fixed precedence
// (`screens/ChatScreen.tsx#send`: Anthropic key, then Groq key, then backend)
// is replaced by the route function below (spec 2026-10-16 §2.1): the owner's
// selected own-key provider, then the on-device tier, then the authenticated
// backend proxy (`backend-workers/src/routes/aiChat.js`, the live `/api/ai-chat`
// route — NOT the legacy `backend/api/ai-chat.js` Vercel proxy). Secure
// provider keys are sent only in the `x-api-key` / `Authorization` request
// headers — never interpolated into the prompt, an error message, or a log
// line (see `NativeCoachTransportTests` for a fixture proving this).
//
// Networking follows the injected-loader pattern in `NativeInvoiceDelivery.swift`
// rather than the synchronous-bridge one in `NativeAITransport.swift`: coach
// replies are consumed from `async` UI code (10.13's `CoachView` rewrite), so
// there is no need for a blocking semaphore bridge, and an injectable
// `async throws -> (Data, URLResponse)` loader lets host tests run with no
// live network calls. `backendBaseURL` and the session bytes are supplied by
// the caller per-call (mirroring `NativeInvoiceDeliveryService`), so this file
// stays free of `BuildEnvironment`/Keychain dependencies and compiles for the
// focused host-test runner on its own.
//
// RN throws a plain `Error` from all three transports and `ChatScreen.send`
// catches it into an `isError` bubble reading `Something went wrong: <message>`
// (see the contract's §7). This file mirrors that throw contract exactly with
// a typed `NativeCoachTransportError` — a "typed result the UI renders as an
// error bubble" per the task brief, and never a raw/opaque failure.

/// One message in the transcript sent to a provider. RN's `ChatMessage` shape
/// (`{ role: "user" | "assistant", text }`).
struct NativeCoachMessage: Equatable, Sendable {
    enum Role: String, Equatable, Sendable { case user, assistant }
    var role: Role
    var text: String
}

/// Each provider model id is one named constant, so a future model change is
/// a one-line, separately reviewed edit rather than a scattered string change.
enum NativeCoachModel {
    static let anthropic = "claude-sonnet-4-6"
    /// Groq shut down llama-3.1-8b-instant on 2026-08-16.
    static let groq = "openai/gpt-oss-20b"
}

/// The tier one coach turn routes to (§2.1), key-free. Built only from a
/// `NativeCoachRoute`, so the `ai_chat_sent` provider value and the real
/// routing can never disagree.
enum NativeCoachProvider: Equatable, Sendable {
    case ownKey(NativeAIProvider)
    case onDevice
    case backend

    init(route: NativeCoachRoute) {
        switch route {
        case .ownKey(let provider, _): self = .ownKey(provider)
        case .onDevice: self = .onDevice
        case .backend: self = .backend
        }
    }

    /// The `ai_chat_sent` provider value (§7): the own provider's raw value,
    /// `on_device` or `backend`.
    var analyticsName: String {
        switch self {
        case .ownKey(let provider): return provider.analyticsName
        case .onDevice: return "on_device"
        case .backend: return "backend"
        }
    }
}

/// Final-review I4, extended by spec §3.5: key-free, display-safe description
/// of where the coach routes (Settings › AI Assistant PROVIDER rows,
/// analytics). Built only from a `NativeCoachRoute` plus the owner's
/// selection, so the label, the `ai_chat_sent` provider value and the real
/// routing can never disagree. Never carries the key itself.
struct NativeCoachProviderSummary: Equatable, Sendable {
    static let ownKeyConnection = "Your API key on this device"
    static let keyNotSetOnDeviceConnection = "Key not set — using Apple Intelligence on this device"
    static let keyNotSetBackendConnection = "Key not set — using TradeReady AI"
    static let onDeviceService = "Apple Intelligence (on this device)"
    static let onDeviceConnection = "Pricing, tax and longer questions use TradeReady AI"
    static let backendService = "TradeReady AI"
    static let backendConnection = "Backend managed"

    let provider: NativeCoachProvider
    /// The selected own provider whose key is not set (or not readable): the
    /// §3.5 "Key not set" row. Routing has already moved on to on-device or
    /// the backend.
    let selectedWithoutKey: NativeAIProvider?
    /// `ai_chat_sent` provider value: an own provider's raw value,
    /// `on_device` or `backend`.
    let analyticsName: String
    let service: String
    let connection: String

    init(route: NativeCoachRoute, selection: NativeAIProvider?) {
        provider = NativeCoachProvider(route: route)
        analyticsName = provider.analyticsName
        if case .ownKey(let own) = provider {
            selectedWithoutKey = nil
            service = own.displayName
            connection = Self.ownKeyConnection
            return
        }
        if let selection {
            selectedWithoutKey = selection
            service = selection.displayName
            // The Connection row names the tier actually used, never the
            // unkeyed provider (final review F1).
            if case .onDevice = provider {
                connection = Self.keyNotSetOnDeviceConnection
            } else {
                connection = Self.keyNotSetBackendConnection
            }
            return
        }
        selectedWithoutKey = nil
        switch provider {
        case .onDevice:
            service = Self.onDeviceService
            connection = Self.onDeviceConnection
        case .backend, .ownKey:
            service = Self.backendService
            connection = Self.backendConnection
        }
    }
}

/// Typed failures mirroring RN's thrown `Error` messages exactly, so the UI's
/// `Something went wrong: \(error.message)` bubble reads identically. Provider
/// keys never appear in any case's message.
enum NativeCoachTransportError: Error, Equatable, Sendable {
    /// Chat Completions / Anthropic call made with an empty key (§3.4).
    case missingKey(NativeAIProvider)
    case backendNotConfigured
    case signInRequired
    /// The provider (or backend) responded with its own error message.
    case providerError(String)
    case emptyResponse
    /// A transport-level failure (network error, non-2xx from the backend, or
    /// an unparseable response body) with no provider-supplied message.
    case unavailable
    /// The on-device tier failed and the owner has not allowed TradeReady AI,
    /// so no backend request was made (consent spec §4.2). Not a backend
    /// failure; the UI handles it with the consent sheet, not an error bubble.
    case consentRequired(NativeAIRecipient)

    var message: String {
        switch self {
        case .consentRequired(let recipient):
            return "Permission needed to send this to \(recipient.displayName)."
        case .missingKey(let provider):
            return "No AI key set. Add your \(provider.displayName) API key in Settings → AI Assistant."
        case .backendNotConfigured:
            return "Backend not configured."
        case .signInRequired:
            return "Sign in to use the AI assistant."
        case .providerError(let text):
            return text
        case .emptyResponse:
            return "No response from AI"
        case .unavailable:
            return "AI error"
        }
    }
}

// MARK: - Routing contracts (coach own-key providers and on-device tier)
//
// Spec: docs/superpowers/specs/2026-10-16-coach-on-device-model-design.md.
// `AppStore.sendCoachTurn` computes the route and sends through it.

/// Where one coach turn goes (§2.1).
enum NativeCoachRoute: Equatable, Sendable {
    case ownKey(NativeAIProvider, apiKey: String)
    /// On-device first, with the backend as backup.
    case onDevice
    case backend(NativeCoachBackendReason)
}

/// Why a turn goes to the backend (§2.1).
enum NativeCoachBackendReason: String, Equatable, Sendable {
    /// Pre-iOS 26, ineligible device, Apple Intelligence off, or model not ready.
    case unavailable
    /// The complexity gate said no (§4).
    case complex
    /// This conversation already used the backend (§2.2).
    case sticky
}

/// Which tier produced a reply, for the reply caption and analytics (§2.3).
enum NativeCoachAnsweredBy: Equatable, Sendable {
    case ownKey(NativeAIProvider)
    case onDevice
    case backend
}

/// Why an on-device turn fell back to the backend (§5.4). Analytics only;
/// error text is never recorded.
enum NativeCoachFallbackReason: String, Equatable, Sendable {
    case context, guardrail, timeout, empty, other
}

/// A coach reply and how it was produced (§2.3). `fallback` is set when the
/// on-device tier was tried first and the backend answered instead.
struct NativeCoachReply: Equatable, Sendable {
    var text: String
    var answeredBy: NativeCoachAnsweredBy
    var fallback: NativeCoachFallbackReason?
}

/// An on-device turn fell back to the backend (§5.4) and the backend call
/// then threw. `reason` is why on-device was skipped; `underlying` is the
/// backend error exactly as a backend route would have thrown it (callers
/// rethrow it unchanged, so the error bubble reads as today).
struct NativeCoachFallbackBackendError: Error, Sendable {
    let reason: NativeCoachFallbackReason
    let underlying: any Error
}

/// The on-device generation seam (§5.1). The FoundationModels adapter lives
/// in an app-only file; host runners never compile it.
protocol NativeOnDeviceCoachGenerating: Sendable {
    /// Synchronous; Settings and routing read it.
    var isAvailable: Bool { get }
    func respond(systemPrompt: String, history: [NativeCoachMessage], maxTokens: Int) async throws -> String
}

/// What the on-device adapter throws (§5.2-§5.4). Cancellation is not
/// represented here: it is rethrown as `CancellationError` and never falls back.
enum NativeOnDeviceCoachError: Error, Equatable, Sendable {
    /// The turn does not fit the context budget (§5.2); also counts as complex.
    case doesNotFit
    /// The hang guard's budget ran out (§5.3).
    case timedOut
    /// An empty or whitespace-only reply.
    case empty
    /// Any other failure, already mapped to its analytics reason.
    case failed(NativeCoachFallbackReason)
}

/// Injectable HTTP loader — the URLSession-like seam `NativeInvoiceDelivery.swift`
/// uses, so host tests never touch the network.
protocol NativeCoachHTTPDataLoading: Sendable {
    func data(for request: URLRequest) async throws -> (Data, URLResponse)
}
extension URLSession: NativeCoachHTTPDataLoading {}

struct NativeCoachTransport: Sendable {
    /// `MAX_HISTORY` — the last 20 messages are sent, computed AFTER the new
    /// user message has been appended (so a 21-message history sends 20).
    static let maxHistory = 20
    static let maxTokens = 600
    static let anthropicVersion = "2023-06-01"
    static let anthropicURL = URL(string: "https://api.anthropic.com/v1/messages")!
    static let groqURL = URL(string: "https://api.groq.com/openai/v1/chat/completions")!
    static let backendPath = "api/ai-chat"

    var backendBaseURL: URL?
    var loader: any NativeCoachHTTPDataLoading
    /// The on-device tier (§5.1). `nil` means unavailable.
    var onDevice: (any NativeOnDeviceCoachGenerating)?
    /// The hang guard's budget (§5.3). Injectable so tests use a short one.
    var onDeviceTimeout: Duration

    init(
        backendBaseURL: URL?,
        loader: any NativeCoachHTTPDataLoading = URLSession.shared,
        onDevice: (any NativeOnDeviceCoachGenerating)? = nil,
        onDeviceTimeout: Duration = .seconds(45)
    ) {
        self.backendBaseURL = backendBaseURL
        self.loader = loader
        self.onDevice = onDevice
        self.onDeviceTimeout = onDeviceTimeout
    }

    // MARK: Route selection (§2.1)

    /// Pure route table. A selected own-key provider with a non-empty key
    /// always wins; otherwise unavailable -> sticky -> complex -> on-device.
    /// `gateSaysComplex` is the complexity gate's verdict, passed as a `Bool`
    /// so this file does not depend on `NativeCoachComplexity.swift`.
    static func route(
        ownProvider: NativeAIProvider?,
        ownKey: String,
        onDeviceAvailable: Bool,
        gateSaysComplex: Bool,
        conversationUsedBackend: Bool
    ) -> NativeCoachRoute {
        if let ownProvider, !ownKey.isEmpty { return .ownKey(ownProvider, apiKey: ownKey) }
        if !onDeviceAvailable { return .backend(.unavailable) }
        if conversationUsedBackend { return .backend(.sticky) }
        if gateSaysComplex { return .backend(.complex) }
        return .onDevice
    }

    // MARK: Routed send (§2.3, §5.4)

    /// Sends one turn along `route` and reports which tier answered.
    /// `refreshSession` renews an expired sign-in: the backend call is retried
    /// once with the bytes it returns.
    /// Own-key errors propagate (no fallback). An on-device failure of any
    /// kind except cancellation falls back to the backend with the same
    /// messages and system prompt; backend errors surface as today.
    ///
    /// `shouldContinue` is asked immediately before the on-device -> backend
    /// fallback; when it answers false (an account boundary or "New chat"
    /// moved on while the on-device model ran) the transport throws
    /// `CancellationError` and makes no backend request, so the previous
    /// owner's session token and business summary are never sent.
    ///
    /// `backendAllowed` is evaluated right after `shouldContinue` at the same
    /// fallback point, so a withdrawal made while the on-device model ran is
    /// honoured (never a snapshot taken at turn start): when it answers false the transport throws
    /// `NativeCoachTransportError.consentRequired(.tradeReadyAI)` (unwrapped,
    /// since no backend call happened) and makes no backend request. Own-key
    /// and plain `.backend` routes ignore it; the store pre-checks those.
    func sendMessage(
        route: NativeCoachRoute,
        messages: [NativeCoachMessage],
        systemPrompt: String?,
        sessionBytes: Data?,
        refreshSession: (@Sendable () async -> Data?)? = nil,
        shouldContinue: @Sendable () async -> Bool = { true },
        backendAllowed: @Sendable () async -> Bool = { true }
    ) async throws -> NativeCoachReply {
        switch route {
        case .ownKey(let provider, let key):
            let text: String
            switch provider.wireShape {
            case .anthropicMessages:
                text = try await sendClaude(messages: messages, systemPrompt: systemPrompt, apiKey: key)
            case .chatCompletions:
                text = try await sendChatCompletions(provider: provider, messages: messages, systemPrompt: systemPrompt, apiKey: key)
            }
            return NativeCoachReply(text: text, answeredBy: .ownKey(provider), fallback: nil)
        case .backend:
            let text = try await sendBackend(
                messages: messages, systemPrompt: systemPrompt, sessionBytes: sessionBytes,
                refreshSession: refreshSession, shouldContinue: shouldContinue
            )
            return NativeCoachReply(text: text, answeredBy: .backend, fallback: nil)
        case .onDevice:
            guard let generator = onDevice, generator.isAvailable else {
                // Routed on-device but the tier vanished (or was never
                // injected): not a generation failure, so `.other`.
                return try await backendFallback(.other, messages: messages, systemPrompt: systemPrompt, sessionBytes: sessionBytes, refreshSession: refreshSession, shouldContinue: shouldContinue, backendAllowed: backendAllowed)
            }
            let reason: NativeCoachFallbackReason
            do {
                let text = try await generateOnDevice(generator, messages: messages, systemPrompt: systemPrompt)
                if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    reason = .empty
                } else {
                    return NativeCoachReply(text: text, answeredBy: .onDevice, fallback: nil)
                }
            } catch {
                if error is CancellationError || Task.isCancelled { throw CancellationError() }
                reason = Self.fallbackReason(for: error)
            }
            try Task.checkCancellation()
            return try await backendFallback(reason, messages: messages, systemPrompt: systemPrompt, sessionBytes: sessionBytes, refreshSession: refreshSession, shouldContinue: shouldContinue, backendAllowed: backendAllowed)
        }
    }

    /// The backend half of an on-device fallback. A backend error is wrapped
    /// in `NativeCoachFallbackBackendError` so the caller still learns the
    /// backend was called and why (§2.2 sticky, §7 analytics); cancellation
    /// is rethrown as-is.
    private func backendFallback(
        _ reason: NativeCoachFallbackReason,
        messages: [NativeCoachMessage],
        systemPrompt: String?,
        sessionBytes: Data?,
        refreshSession: (@Sendable () async -> Data?)?,
        shouldContinue: @Sendable () async -> Bool,
        backendAllowed: @Sendable () async -> Bool
    ) async throws -> NativeCoachReply {
        guard await shouldContinue() else { throw CancellationError() }
        guard await backendAllowed() else { throw NativeCoachTransportError.consentRequired(.tradeReadyAI) }
        let text: String
        do {
            text = try await sendBackend(
                messages: messages, systemPrompt: systemPrompt, sessionBytes: sessionBytes,
                refreshSession: refreshSession, shouldContinue: shouldContinue
            )
        } catch let error as CancellationError {
            throw error
        } catch {
            throw NativeCoachFallbackBackendError(reason: reason, underlying: error)
        }
        return NativeCoachReply(text: text, answeredBy: .backend, fallback: reason)
    }

    private static func fallbackReason(for error: Error) -> NativeCoachFallbackReason {
        guard let onDeviceError = error as? NativeOnDeviceCoachError else { return .other }
        switch onDeviceError {
        case .doesNotFit: return .context
        case .timedOut: return .timeout
        case .empty: return .empty
        case .failed(let reason): return reason
        }
    }

    /// Runs the on-device call under the hang guard (§5.3). The result is
    /// delivered through a once-only race, so a timeout falls back promptly
    /// even if the generator ignores cancellation; the generation task is
    /// still cancelled. Outer cancellation cancels both and throws
    /// `CancellationError`.
    private func generateOnDevice(
        _ generator: any NativeOnDeviceCoachGenerating,
        messages: [NativeCoachMessage],
        systemPrompt: String?
    ) async throws -> String {
        let recent = Array(messages.suffix(Self.maxHistory))
        let prompt = systemPrompt ?? ""
        let timeout = onDeviceTimeout
        let race = NativeOnDeviceRace()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<String, Error>) in
                let generation = Task {
                    do {
                        race.finish(.success(try await generator.respond(systemPrompt: prompt, history: recent, maxTokens: Self.maxTokens)))
                    } catch {
                        race.finish(.failure(error))
                    }
                }
                let timer = Task {
                    try? await Task.sleep(for: timeout)
                    if !Task.isCancelled { race.finish(.failure(NativeOnDeviceCoachError.timedOut)) }
                }
                race.start(continuation, tasks: [generation, timer])
            }
        } onCancel: {
            race.finish(.failure(CancellationError()))
        }
    }

    // MARK: Anthropic (`sendClaudeMessage`)

    func sendClaude(messages: [NativeCoachMessage], systemPrompt: String?, apiKey: String) async throws -> String {
        guard !apiKey.isEmpty else { throw NativeCoachTransportError.missingKey(.anthropic) }
        let recent = Array(messages.suffix(Self.maxHistory))
        var body: [String: Any] = [
            "model": NativeCoachModel.anthropic,
            "max_tokens": Self.maxTokens,
            "messages": recent.map { ["role": $0.role.rawValue, "content": $0.text] },
        ]
        if let systemPrompt, !systemPrompt.isEmpty { body["system"] = systemPrompt }

        var request = URLRequest(url: Self.anthropicURL)
        request.httpMethod = "POST"
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(apiKey, forHTTPHeaderField: "x-api-key")
        request.setValue(Self.anthropicVersion, forHTTPHeaderField: "anthropic-version")

        // RN does not check `res.ok` for the direct providers — only whether
        // the parsed body carries a truthy `error` field — so this mirrors
        // that (a JSON `null` is present but falsy, and must not throw).
        let json = try await performJSON(request)
        let errorValue = json["error"]
        if Self.isTruthy(errorValue) {
            throw NativeCoachTransportError.providerError(Self.errorText(errorValue!) ?? "AI error")
        }
        let blocks = json["content"] as? [[String: Any]] ?? []
        let text = blocks.compactMap { $0["text"] as? String }.joined()
        guard !text.isEmpty else { throw NativeCoachTransportError.emptyResponse }
        return text
    }

    // MARK: Chat Completions (`sendGroqMessage`, generalized per §3.4)

    /// Groq through the generic sender (RN `sendGroqMessage`); the request
    /// body is unchanged and an empty key is `missingKey(.groq)`.
    func sendGroq(messages: [NativeCoachMessage], systemPrompt: String?, apiKey: String) async throws -> String {
        try await sendChatCompletions(provider: .groq, messages: messages, systemPrompt: systemPrompt, apiKey: apiKey)
    }

    /// OpenAI-style Chat Completions for any catalog provider whose
    /// `wireShape` is `.chatCompletions`; every provider-specific fact (URL,
    /// model, token-limit field, temperature, extra body) comes from the
    /// catalog row.
    func sendChatCompletions(
        provider: NativeAIProvider,
        messages: [NativeCoachMessage],
        systemPrompt: String?,
        apiKey: String
    ) async throws -> String {
        guard provider.wireShape == .chatCompletions else { throw NativeCoachTransportError.unavailable }
        guard !apiKey.isEmpty else { throw NativeCoachTransportError.missingKey(provider) }
        let recent = Array(messages.suffix(Self.maxHistory))
        var chatMessages: [[String: String]] = []
        if let systemPrompt, !systemPrompt.isEmpty {
            chatMessages.append(["role": "system", "content": systemPrompt])
        }
        chatMessages.append(contentsOf: recent.map { ["role": $0.role.rawValue, "content": $0.text] })
        // Fixed extra keys first; the core keys below win on any collision.
        var body: [String: Any] = provider.extraBodyJSONObject
        body["model"] = provider.modelID
        body["messages"] = chatMessages
        body[provider.tokenLimitField] = Self.maxTokens
        if provider.sendsTemperature { body["temperature"] = 0.7 }

        var request = URLRequest(url: provider.endpoint)
        request.httpMethod = "POST"
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")

        let json = try await performJSON(request)
        // RN's `if (data.error) throw new Error(data.error.message || "AI error")`
        // is a plain JS truthiness check on `error` — a JSON `null` is falsy
        // and must not throw — so this uses the same shared `isTruthy` rule
        // as the other two transports.
        let errorValue = json["error"]
        if Self.isTruthy(errorValue) {
            // RN reads `data.error.message` unconditionally (no `typeof` branch
            // like the Anthropic path) — an object's `message` field, or the
            // "AI error" fallback for anything else, including a bare string.
            let message = (errorValue as? [String: Any])?["message"] as? String
            throw NativeCoachTransportError.providerError(message ?? "AI error")
        }
        let choices = json["choices"] as? [[String: Any]] ?? []
        let text = (choices.first?["message"] as? [String: Any])?["content"] as? String ?? ""
        guard !text.isEmpty else { throw NativeCoachTransportError.emptyResponse }
        return text
    }

    // MARK: Backend proxy (`sendBackendGroqMessage`)

    /// The server refuses a request with a longer message or system prompt
    /// (`backend-workers/lib/guards.js`), counted in UTF-16 units.
    static let backendMaxMessageLength = 4_000
    static let backendMaxSystemPromptLength = 8_000

    /// One of the coach's own replies can be longer than the server accepts.
    /// Sent back whole as history, it would fail every later message.
    static func clipped(_ text: String, to limit: Int) -> String {
        guard text.utf16.count > limit else { return text }
        var result = "", length = 0
        for character in text {
            length += character.utf16.count
            guard length < limit else { break }
            result.append(character)
        }
        return result + "…"
    }

    func sendBackend(
        messages: [NativeCoachMessage],
        systemPrompt: String?,
        sessionBytes: Data?,
        refreshSession: (@Sendable () async -> Data?)? = nil,
        shouldContinue: @Sendable () async -> Bool = { true }
    ) async throws -> String {
        guard let base = backendBaseURL else { throw NativeCoachTransportError.backendNotConfigured }
        guard let token = Self.accessToken(sessionBytes) else { throw NativeCoachTransportError.signInRequired }

        let recent = Array(messages.suffix(Self.maxHistory))
        var body: [String: Any] = [
            "messages": recent.map {
                ["role": $0.role.rawValue, "text": Self.clipped($0.text, to: Self.backendMaxMessageLength)]
            },
        ]
        if let systemPrompt {
            body["systemPrompt"] = Self.clipped(systemPrompt, to: Self.backendMaxSystemPromptLength)
        }

        var request = URLRequest(url: base.appending(path: Self.backendPath))
        request.httpMethod = "POST"
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")

        var (data, response) = try await load(request)
        if (response as? HTTPURLResponse)?.statusCode == 401, let refreshSession,
           let renewed = Self.accessToken(await refreshSession()), renewed != token {
            guard await shouldContinue() else { throw CancellationError() }
            request.setValue("Bearer \(renewed)", forHTTPHeaderField: "Authorization")
            (data, response) = try await load(request)
        }
        let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        let ok = (response as? HTTPURLResponse).map { (200..<300).contains($0.statusCode) } ?? false
        let errorValue = json?["error"]
        // RN: `if (!res.ok || data.error) throw new Error(data.error || "AI error")`
        // — the same shared JS-truthiness rule (a JSON `null` `error` on a 2xx
        // response is falsy and must not throw).
        if !ok || Self.isTruthy(errorValue) {
            throw NativeCoachTransportError.providerError((errorValue as? String) ?? "AI error")
        }
        let text = json?["text"] as? String ?? ""
        guard !text.isEmpty else { throw NativeCoachTransportError.emptyResponse }
        return text
    }

    // MARK: Helpers

    private static func accessToken(_ bytes: Data?) -> String? {
        guard let bytes, !bytes.isEmpty,
              let json = try? JSONSerialization.jsonObject(with: bytes) as? [String: Any],
              let token = json["access_token"] as? String, !token.isEmpty
        else { return nil }
        return token
    }

    private static func errorText(_ error: Any) -> String? {
        if let text = error as? String { return text }
        if let object = error as? [String: Any] { return object["message"] as? String }
        return nil
    }

    /// JS truthiness for a decoded JSON value. `null`, `false`, `0`, `""`,
    /// and absence (`nil`) are all falsy; everything else — including an
    /// empty object or array — is truthy. Every `if (data.error)` /
    /// `if (!res.ok || data.error)` check RN performs across all three
    /// transports is a plain truthiness test, not a "key exists" test, so a
    /// JSON `null` `error` field must be treated as success, not a failure.
    /// One shared rule here rather than three separate ad hoc null-guards.
    private static func isTruthy(_ value: Any?) -> Bool {
        guard let value, !(value is NSNull) else { return false }
        switch value {
        case let flag as Bool: return flag
        case let text as String: return !text.isEmpty
        case let number as NSNumber: return number.doubleValue != 0
        default: return true
        }
    }

    private func performJSON(_ request: URLRequest) async throws -> [String: Any] {
        let (data, _) = try await load(request)
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw NativeCoachTransportError.unavailable
        }
        return json
    }

    private func load(_ request: URLRequest) async throws -> (Data, URLResponse) {
        do { return try await loader.data(for: request) }
        catch { throw NativeCoachTransportError.unavailable }
    }
}

/// Once-only hand-off between the on-device generation, the hang-guard timer
/// and outer cancellation. The first `finish` wins: it cancels the other
/// tasks and resumes the continuation exactly once, whichever of `start` and
/// `finish` happens first.
private final class NativeOnDeviceRace: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<String, Error>?
    private var tasks: [Task<Void, Never>] = []
    private var result: Result<String, Error>?
    private var resumed = false

    func start(_ continuation: CheckedContinuation<String, Error>, tasks: [Task<Void, Never>]) {
        lock.lock()
        self.continuation = continuation
        self.tasks = tasks
        let pending = result
        lock.unlock()
        if let pending { deliver(pending) }
    }

    func finish(_ outcome: Result<String, Error>) {
        lock.lock()
        guard result == nil else { lock.unlock(); return }
        result = outcome
        lock.unlock()
        deliver(outcome)
    }

    private func deliver(_ outcome: Result<String, Error>) {
        lock.lock()
        guard !resumed, let continuation else { lock.unlock(); return }
        resumed = true
        let toCancel = tasks
        self.continuation = nil
        lock.unlock()
        toCancel.forEach { $0.cancel() }
        continuation.resume(with: outcome)
    }
}
