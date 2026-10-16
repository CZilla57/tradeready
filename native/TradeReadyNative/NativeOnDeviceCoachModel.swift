import Foundation

// MARK: - On-device coach model (FoundationModels adapter)
//
// The app-only half of the on-device tier in
// `docs/superpowers/specs/2026-10-16-coach-on-device-model-design.md`
// (§5.1 seam, §5.2 context budget, §5.4 failure mapping). It conforms to
// `NativeOnDeviceCoachGenerating` from `NativeCoachTransport.swift`, backed by
// Apple's `SystemLanguageModel.default`.
//
// This file is NEVER compiled by the host runners (`native/run-*-tests.sh`):
// they build with plain `swiftc` and no deployment-target guarantee for
// FoundationModels. Only the Xcode app target (iOS 17.0 floor, so every use is
// behind `#available(iOS 26.0, *)`) compiles it. `NativeOnDeviceCoachFactory`
// sits outside the `canImport` block so the app entry point can always call it.
//
// The system prompt is passed verbatim as the session instructions. Prior turns
// become `Transcript` prompt/response entries. Error text is never copied into
// what this file throws; only the `NativeCoachFallbackReason` bucket survives.
// There is no timeout here: the transport owns the 45-second hang guard (§5.3).

#if canImport(FoundationModels)
import FoundationModels

@available(iOS 26.0, macOS 26.0, *)
final class NativeFoundationModelsCoach: NativeOnDeviceCoachGenerating {
    init() {}

    /// Model ready (Apple Intelligence on, assets downloaded) and the current
    /// locale supported. `supportsLocale(_:)` is the synchronous 26.0 variant;
    /// the interface only offers an async one on the iOS 27 cloud model.
    var isAvailable: Bool {
        let model = SystemLanguageModel.default
        return model.availability == .available && model.supportsLocale()
    }

    func respond(systemPrompt: String, history: [NativeCoachMessage], maxTokens: Int) async throws -> String {
        guard let latest = history.last else {
            throw NativeOnDeviceCoachError.failed(.other)
        }
        let prior = Array(history.dropLast())
        let model = SystemLanguageModel.default

        do {
            try await Self.checkBudget(
                model: model,
                systemPrompt: systemPrompt,
                prior: prior,
                latest: latest.text,
                maxTokens: maxTokens
            )

            let session: LanguageModelSession
            if prior.isEmpty {
                session = LanguageModelSession(model: model, instructions: systemPrompt)
            } else {
                var entries: [Transcript.Entry] = [Self.instructionsEntry(systemPrompt)]
                entries.append(contentsOf: Self.entries(for: prior))
                session = LanguageModelSession(model: model, transcript: Transcript(entries: entries))
            }

            let options = GenerationOptions(temperature: 0.7, maximumResponseTokens: maxTokens)
            let response = try await session.respond(to: latest.text, options: options)
            let text = response.content
            guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw NativeOnDeviceCoachError.empty
            }
            return text
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as NativeOnDeviceCoachError {
            throw error
        } catch {
            if Task.isCancelled { throw CancellationError() }
            throw Self.map(error)
        }
    }

    // MARK: Transcript

    private static func textSegment(_ text: String) -> Transcript.Segment {
        .text(Transcript.TextSegment(content: text))
    }

    private static func instructionsEntry(_ systemPrompt: String) -> Transcript.Entry {
        .instructions(Transcript.Instructions(segments: [textSegment(systemPrompt)], toolDefinitions: []))
    }

    private static func entries(for messages: [NativeCoachMessage]) -> [Transcript.Entry] {
        messages.map { message in
            switch message.role {
            case .user:
                return .prompt(Transcript.Prompt(segments: [textSegment(message.text)]))
            case .assistant:
                return .response(Transcript.Response(assetIDs: [], segments: [textSegment(message.text)]))
            }
        }
    }

    // MARK: Context budget (§5.2)

    private static func checkBudget(
        model: SystemLanguageModel,
        systemPrompt: String,
        prior: [NativeCoachMessage],
        latest: String,
        maxTokens: Int
    ) async throws {
        let used: Int
        if #available(iOS 26.4, macOS 26.4, *) {
            let instructionTokens = try await model.tokenCount(for: Instructions(systemPrompt))
            let priorTokens = prior.isEmpty ? 0 : try await model.tokenCount(for: entries(for: prior))
            let latestTokens = try await model.tokenCount(for: Prompt(latest))
            used = instructionTokens + priorTokens + latestTokens
        } else {
            let characters = systemPrompt.count + prior.reduce(0) { $0 + $1.text.count } + latest.count
            used = (characters + 2) / 3
        }
        if used + maxTokens > model.contextSize {
            throw NativeOnDeviceCoachError.doesNotFit
        }
    }

    // MARK: Error mapping (§5.4)

    /// Buckets a FoundationModels error without reading its text. iOS 27
    /// replaced `LanguageModelSession.GenerationError` with `LanguageModelError`
    /// and `SystemLanguageModel.Error`; both generations are matched.
    private static func map(_ error: Error) -> NativeOnDeviceCoachError {
        if #available(iOS 27.0, macOS 27.0, *) {
            if let modelError = error as? LanguageModelError {
                switch modelError {
                case .contextSizeExceeded: return .doesNotFit
                case .guardrailViolation, .refusal: return .failed(.guardrail)
                case .timeout: return .failed(.timeout)
                default: return .failed(.other)
                }
            }
            // SystemLanguageModel.Error (assets unavailable) and the rest.
            return .failed(.other)
        } else {
            return mapLegacy(error)
        }
    }

    /// The iOS 26 error type, deprecated in 27.
    @available(iOS, introduced: 26.0, deprecated: 27.0)
    @available(macOS, introduced: 26.0, deprecated: 27.0)
    private static func mapLegacy(_ error: Error) -> NativeOnDeviceCoachError {
        guard let generationError = error as? LanguageModelSession.GenerationError else {
            return .failed(.other)
        }
        switch generationError {
        case .exceededContextWindowSize: return .doesNotFit
        case .guardrailViolation, .refusal: return .failed(.guardrail)
        default: return .failed(.other)
        }
    }
}
#endif

/// Entry point the app calls to get the on-device tier, or `nil` when it cannot
/// exist (below iOS 26 or without FoundationModels). A non-nil result still
/// needs `isAvailable` to be true before routing uses it.
enum NativeOnDeviceCoachFactory {
    static func liveIfAvailable() -> (any NativeOnDeviceCoachGenerating)? {
        #if canImport(FoundationModels)
        if #available(iOS 26.0, macOS 26.0, *) {
            return NativeFoundationModelsCoach()
        }
        #endif
        return nil
    }
}
