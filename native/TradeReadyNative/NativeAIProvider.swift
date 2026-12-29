import Foundation

// MARK: - Own-key AI provider catalog (coach own-key providers, Wave 1)
//
// The single source of provider-specific facts: endpoint, model id, wire
// shape, Keychain account, key-prefix rules, body quirks (token-limit field,
// temperature, fixed extra body) and Settings copy. Transport, key policy,
// storage and Settings read from here and never branch on a provider's name.
// See docs/superpowers/specs/2026-10-16-coach-on-device-model-design.md §3.1
// and, where it differs, §14.2 (authoritative provider facts: Gemini is
// dropped, so the catalog is seven providers). The undocumented key prefixes
// are tunable: if a provider issues a new format, the fix is one constant.
//
// Foundation only, so the host-test runners compile it with no UI or Keychain.
// This type adds no behavior by itself; callers adopt it in later waves.

/// A JSON value for a provider's fixed extra request-body keys. `Equatable`
/// and `Sendable` (unlike `[String: Any]`) so the catalog stays a value type;
/// `jsonObject` hands `JSONSerialization` the `Any` form it needs.
enum NativeAIProviderJSONValue: Equatable, Sendable {
    case string(String)
    case bool(Bool)
    case number(Double)
    case object([String: NativeAIProviderJSONValue])

    /// The `Any` form `JSONSerialization` accepts.
    var jsonObject: Any {
        switch self {
        case .string(let text): return text
        case .bool(let flag): return flag
        case .number(let value): return value
        case .object(let fields): return fields.mapValues { $0.jsonObject }
        }
    }
}

/// How a provider's request and response bodies are shaped.
enum NativeAIProviderWireShape: Equatable, Sendable {
    /// Anthropic Messages API: `x-api-key` header, top-level `system`.
    case anthropicMessages
    /// OpenAI-style Chat Completions: `Authorization: Bearer`, a leading
    /// `system` message, replies at `choices[0].message.content`.
    case chatCompletions
}

enum NativeAIProvider: String, CaseIterable, Sendable {
    case anthropic
    case openai
    case xai
    case deepseek
    case kimi
    case groq
    case openrouter

    var displayName: String {
        switch self {
        case .anthropic: return "Anthropic (Claude)"
        case .openai: return "OpenAI (ChatGPT)"
        case .xai: return "xAI (Grok)"
        case .deepseek: return "DeepSeek"
        case .kimi: return "Moonshot (Kimi)"
        case .groq: return "Groq"
        case .openrouter: return "OpenRouter (many models)"
        }
    }

    var wireShape: NativeAIProviderWireShape {
        switch self {
        case .anthropic: return .anthropicMessages
        case .openai, .xai, .deepseek, .kimi, .groq, .openrouter: return .chatCompletions
        }
    }

    var endpoint: URL {
        switch self {
        case .anthropic: return URL(string: "https://api.anthropic.com/v1/messages")!
        case .openai: return URL(string: "https://api.openai.com/v1/chat/completions")!
        case .xai: return URL(string: "https://api.x.ai/v1/chat/completions")!
        case .deepseek: return URL(string: "https://api.deepseek.com/chat/completions")!
        case .kimi: return URL(string: "https://api.moonshot.ai/v1/chat/completions")!
        case .groq: return URL(string: "https://api.groq.com/openai/v1/chat/completions")!
        case .openrouter: return URL(string: "https://openrouter.ai/api/v1/chat/completions")!
        }
    }

    /// The fast, general chat tier (not a reasoning tier: replies are capped
    /// at 600 tokens and reasoning spends budget on hidden tokens). The
    /// anthropic and groq ids match `NativeCoachModel` today; the rest are
    /// spec §14.2.
    var modelID: String {
        switch self {
        case .anthropic: return "claude-sonnet-4-6"
        case .openai: return "gpt-6-luna"
        case .xai: return "grok-4.20-0309-non-reasoning"
        case .deepseek: return "deepseek-flash"
        case .kimi: return "kimi-k2.6"
        case .groq: return "openai/gpt-oss-20b"
        case .openrouter: return "openrouter/auto"
        }
    }

    /// The Keychain account under `NativeKeychainSecureSettingsStore`. The
    /// anthropic and groq accounts already exist (RN `SECURE_FIELDS` names).
    var secureAccount: String {
        switch self {
        case .anthropic: return "anthropicKey"
        case .openai: return "openaiKey"
        case .xai: return "xaiKey"
        case .deepseek: return "deepseekKey"
        case .kimi: return "kimiKey"
        case .groq: return "groqKey"
        case .openrouter: return "openrouterKey"
        }
    }

    /// A key is shaped for this provider only if it starts with one of these…
    var acceptedPrefixes: [String] {
        switch self {
        case .anthropic: return ["sk-ant-"]
        case .openai: return ["sk-"]
        case .xai: return ["xai-"]
        case .deepseek: return ["sk-"]
        case .kimi: return ["sk-"]
        case .groq: return ["gsk_"]
        case .openrouter: return ["sk-or-"]
        }
    }

    /// …and starts with none of these, which belong to a different provider
    /// whose prefix is a superset (`sk-ant-` and `sk-or-` both begin `sk-`).
    var rejectedPrefixes: [String] {
        switch self {
        case .openai, .deepseek, .kimi: return ["sk-ant-", "sk-or-"]
        case .anthropic, .xai, .groq, .openrouter: return []
        }
    }

    /// The request-body field that caps reply length (value:
    /// `NativeCoachTransport.maxTokens`).
    var tokenLimitField: String {
        switch self {
        case .openai, .xai, .kimi: return "max_completion_tokens"
        case .anthropic, .deepseek, .groq, .openrouter: return "max_tokens"
        }
    }

    /// Whether the body carries `temperature` (always 0.7 when it does). Only
    /// Groq (as today) and OpenRouter; Anthropic sends none, and the reasoning
    /// or fixed-temperature models reject or ignore it.
    var sendsTemperature: Bool {
        switch self {
        case .groq, .openrouter: return true
        case .anthropic, .openai, .xai, .deepseek, .kimi: return false
        }
    }

    /// Fixed key/values merged into the request body: reasoning is switched
    /// off so the 600-token budget goes to the visible reply (spec §14.2).
    var extraBody: [String: NativeAIProviderJSONValue] {
        switch self {
        case .openai:
            return ["reasoning_effort": .string("none")]
        case .deepseek, .kimi:
            return ["thinking": .object(["type": .string("disabled")])]
        case .groq:
            // GPT-OSS always reasons: keep it short and out of the reply, as
            // the Worker's ai-chat does.
            return ["reasoning_effort": .string("low"), "reasoning_format": .string("hidden")]
        case .anthropic, .xai, .openrouter:
            return [:]
        }
    }

    /// `extraBody` in the `[String: Any]` form `JSONSerialization` takes.
    var extraBodyJSONObject: [String: Any] {
        extraBody.mapValues { $0.jsonObject }
    }

    /// Where the provider says it stores data, taken from its own privacy
    /// policy (checked 2026-12-29, spec §6.2 / §12 D9). `nil` where the app
    /// makes no claim. Shown in the key card and the PRIVACY notice.
    /// DeepSeek: cdn.deepseek.com/policies/en-US/deepseek-privacy-policy.html.
    /// Moonshot: platform.kimi.ai/docs/agreement/userprivacy (the international
    /// platform this app calls). Its 2026-11-25 version no longer names a country.
    var dataLocationNotice: String? {
        switch self {
        case .deepseek:
            return "DeepSeek's privacy policy says it collects, processes and stores personal data in the People's Republic of China."
        case .kimi:
            return "Moonshot's Kimi privacy policy says your data may be stored on servers outside your country."
        case .anthropic, .openai, .xai, .groq, .openrouter:
            return nil
        }
    }

    /// Settings hint. Groq and Anthropic reuse the RN copy; the Anthropic key
    /// also powers receipt scanning and pricebook suggestions (spec §3.6).
    /// Ends with `dataLocationNotice` where there is one, so it is seen
    /// before a key is saved.
    var hint: String {
        guard let notice = dataLocationNotice else { return baseHint }
        return "\(baseHint) \(notice)"
    }

    private var baseHint: String {
        switch self {
        case .anthropic:
            return "Anthropic (Claude) API key — powers the AI coach when selected. Also used for receipt scanning and pricebook suggestions. Get one at console.anthropic.com."
        case .openai:
            return "OpenAI API key — powers the AI chat tab. A ChatGPT Plus subscription does not include API access. Create a key at platform.openai.com."
        case .xai:
            return "xAI (Grok) API key — powers the AI chat tab. Create a key at console.x.ai."
        case .deepseek:
            return "DeepSeek API key — powers the AI chat tab. Create a key at platform.deepseek.com."
        case .kimi:
            return "Moonshot (Kimi) API key — powers the AI chat tab. Create a key on the Moonshot platform at platform.kimi.ai, not in the Kimi app."
        case .groq:
            return "Groq API key — powers the AI chat tab (estimates, advice, invoice messages). Get a free key at console.groq.com — no billing required."
        case .openrouter:
            return "OpenRouter API key — powers the AI chat tab with a model OpenRouter picks. Create a key at openrouter.ai/keys."
        }
    }

    var placeholder: String {
        switch self {
        case .anthropic: return "sk-ant-..."
        case .openai: return "sk-..."
        case .xai: return "xai-..."
        case .deepseek: return "sk-..."
        case .kimi: return "sk-..."
        case .groq: return "gsk_..."
        case .openrouter: return "sk-or-..."
        }
    }

    /// The `ai_chat_sent` provider value; always the raw value.
    var analyticsName: String { rawValue }
}
