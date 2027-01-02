import Foundation

/// Pure planning and response-parsing rules for the built-in Web Search
/// adapters.
///
/// Foundation-only on purpose: `WebSearchHardeningTests` compiles this exact
/// file on the CI host so the URL, adapter, header and response decisions are
/// executed without the app target (no SwiftUI, Keychain or live network).
///
/// The URL/base rules here mirror what the chat providers actually send
/// (`LLMProviderFactory` + `OpenAIProvider` + `GeminiProvider` +
/// `AnthropicProvider`). When a search request uses the same base URL, path,
/// auth header and user agent as the chat request that already works, a
/// provider that accepts chat accepts search too.
enum WebSearchPolicy {

    // MARK: - Adapter names

    /// Adapters that talk to a model provider's own server-side search tool.
    static let nativeAdapters: Set<String> = ["anthropic", "openaiResponses", "openaiChat", "gemini", "openRouter", "xAI"]
    /// Standalone public-web search APIs (Tavily / Brave / Exa).
    static let independentAdapters: Set<String> = ["tavily", "brave", "exa"]
    /// Every value the Settings picker can write (plus "automatic").
    static let knownOverrides: Set<String> = [
        "automatic", "anthropic", "openaiResponses", "openaiChat", "gemini", "openRouter", "xAI", "tavily", "brave", "exa", "off",
    ]

    static func providerSearchEnabled(explicitValue: Bool?, automaticAdapterAvailable: Bool) -> Bool {
        explicitValue ?? automaticAdapterAvailable
    }

    /// Regional subscriptions may only use an independently configured Search API.
    static func regionalAdapter(override: String, configuredProvider: String?, explicitEnabled: Bool?) -> String {
        guard explicitEnabled != false, let configuredProvider,
              independentAdapters.contains(configuredProvider) else { return "off" }
        if override == "automatic" || override.isEmpty {
            return explicitEnabled == true ? configuredProvider : "off"
        }
        // An existing matching manual override predates the per-provider switch.
        return override == configuredProvider ? configuredProvider : "off"
    }

    /// Returns the choice to persist only when an explicit enable can take effect.
    static func regionalActivationOverride(choice: String, configuredProvider: String?,
                                          globalEnabled: Bool, providerEnabled: Bool) -> String? {
        guard globalEnabled, providerEnabled else { return nil }
        let selected = choice == "off" ? "automatic" : choice
        return regionalAdapter(override: selected, configuredProvider: configuredProvider,
                               explicitEnabled: true) == "off" ? nil : selected
    }

    /// A manual selection is an explicit opt-in only when it matches the
    /// configured independent API and neither gate is off.
    static func regionalSelectionEnables(choice: String, configuredProvider: String?,
                                         globalEnabled: Bool, providerEnabled: Bool) -> Bool {
        guard choice != "automatic", choice != "off", globalEnabled, providerEnabled else { return false }
        return regionalAdapter(override: choice, configuredProvider: configuredProvider,
                               explicitEnabled: true) == choice
    }

    // MARK: - Provider address facts

    /// Default API host for each provider type (what the chat provider uses).
    static func defaultBase(providerType: String) -> String {
        switch providerType {
        case "anthropic": return "https://api.anthropic.com"
        case "gemini": return "https://generativelanguage.googleapis.com"
        case "openRouter": return "https://openrouter.ai/api"
        case "xAI": return "https://api.x.ai/v1"
        case "kimiCode": return "https://api.kimi.com/coding"
        case "githubCopilot": return "https://api.githubcopilot.com"
        default: return "https://api.openai.com"
        }
    }

    /// Whether the default (no custom base) URL appends `/v1` for the
    /// OpenAI-family chat endpoints.
    static func defaultAppendV1(providerType: String) -> Bool {
        switch providerType {
        case "xAI", "githubCopilot": return false
        default: return true
        }
    }

    static func trimSlash(_ raw: String) -> String {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        while s.hasSuffix("/") { s.removeLast() }
        return s
    }

    static func host(_ url: String) -> String {
        URL(string: url)?.host?.lowercased() ?? ""
    }

    private static func stripV1(_ raw: String) -> String {
        var s = trimSlash(raw)
        if s.hasSuffix("/v1") { s = trimSlash(String(s.dropLast(3))) }
        return s
    }

    /// The URL the OpenAI-family chat provider sends for `adapter`
    /// (`openaiChat` -> chat/completions, `openaiResponses` -> responses).
    ///
    /// Mirrors `OpenAIProvider.resolvedAPIBase` and every
    /// `LLMProviderFactory.make*` rule:
    /// - OpenAI/Responses: default base api.openai.com, `/v1` appended.
    /// - OpenRouter: default base https://openrouter.ai/api, `/v1` appended.
    /// - xAI: default base already ends in `/v1`, so no second `/v1`.
    /// - Kimi Code: default base https://api.kimi.com/coding, `/v1` appended.
    /// - GitHub Copilot: never `/v1` (`appendV1Suffix` forced off).
    /// - Azure: deployment path with the preserved `?api-version=...` query.
    static func openAIURL(providerType: String,
                          customBase: String?,
                          appendV1Suffix: Bool,
                          modelId: String,
                          adapter: String,
                          azureMode: Bool = false) -> String? {
        let endpoint = adapter == "openaiResponses" ? "responses" : "chat/completions"
        let custom = trimSlash(customBase ?? "")
        if azureMode, !custom.isEmpty,
           providerType == "openAI" || providerType == "openAIResponses" {
            return azureDeploymentURL(customBase: custom, modelId: modelId, endpoint: endpoint)
        }
        switch providerType {
        case "openRouter":
            let base0 = custom.isEmpty ? "https://openrouter.ai/api" : custom
            let append = custom.isEmpty ? true : appendV1Suffix
            return (append ? stripV1(base0) + "/v1" : base0) + "/" + endpoint
        case "xAI":
            let base0 = custom.isEmpty ? "https://api.x.ai/v1" : custom
            let append = custom.isEmpty ? false : appendV1Suffix
            return (append ? stripV1(base0) + "/v1" : base0) + "/" + endpoint
        case "kimiCode":
            let base0 = custom.isEmpty ? "https://api.kimi.com/coding" : custom
            let append = custom.isEmpty ? true : appendV1Suffix
            return (append ? stripV1(base0) + "/v1" : base0) + "/" + endpoint
        case "githubCopilot":
            let base0 = custom.isEmpty ? "https://api.githubcopilot.com" : custom
            return base0 + "/" + endpoint
        default:
            let base0 = custom.isEmpty ? "https://api.openai.com" : custom
            let append = custom.isEmpty ? true : appendV1Suffix
            return (append ? stripV1(base0) + "/v1" : base0) + "/" + endpoint
        }
    }

    /// Azure OpenAI deployment URL, mirroring `OpenAIProvider.azureURL(path:)`.
    /// Keeps the user-pasted `?api-version=...` query, strips a stray `/openai`
    /// or `/v1`, and inserts `/openai/deployments/{model}/`.
    static func azureDeploymentURL(customBase: String, modelId: String, endpoint: String) -> String? {
        let raw = customBase.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else { return nil }
        var query = ""
        var pathPart = raw
        if let q = raw.firstIndex(of: "?") {
            query = String(raw[q...])
            pathPart = String(raw[..<q])
        }
        var p = trimSlash(pathPart)
        if p.hasSuffix("/v1") { p = trimSlash(String(p.dropLast(3))) }
        if p.hasSuffix("/openai") { p = trimSlash(String(p.dropLast("/openai".count))) }
        let ep = endpoint.hasPrefix("/") ? String(endpoint.dropFirst()) : endpoint
        return p + "/openai/deployments/" + modelId + "/" + ep + query
    }

    /// Anthropic Messages URL. The SwiftAnthropic SDK always concatenates
    /// `/v1/messages`; `appendV1Suffix` only strips a trailing `/v1` from the
    /// custom base first (see `AnthropicProvider` init).
    static func anthropicMessagesURL(customBase: String?, appendV1Suffix: Bool) -> String {
        let custom = trimSlash(customBase ?? "")
        var base = custom.isEmpty ? "https://api.anthropic.com" : custom
        if appendV1Suffix && base.hasSuffix("/v1") { base = trimSlash(String(base.dropLast(3))) }
        return base + "/v1/messages"
    }

    /// Gemini base path, mirroring `GeminiProvider`: the default already ends
    /// in `/v1beta`; a custom base is used verbatim (the add-provider field
    /// says e.g. `https://generativelanguage.googleapis.com/v1beta`).
    static func geminiBase(customBase: String?) -> String {
        let custom = trimSlash(customBase ?? "")
        return custom.isEmpty ? "https://generativelanguage.googleapis.com/v1beta" : custom
    }

    static func geminiGenerateURL(customBase: String?, modelId: String) -> String {
        var model = modelId.trimmingCharacters(in: .whitespacesAndNewlines)
        if model.hasPrefix("models/") { model = String(model.dropFirst("models/".count)) }
        let encoded = model.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? model
        return geminiBase(customBase: customBase) + "/models/" + encoded + ":generateContent"
    }

    // MARK: - Automatic adapter choice

    /// "Automatic picks it from the provider's protocol, address and sign-in"
    /// (official 1.17 wording). Only endpoints whose vendor search tool is
    /// known to exist — and to accept the saved sign-in — are chosen
    /// automatically. A relay/custom base is never guessed: the user picks the
    /// adapter explicitly in Provider Adapter Overrides.
    static func automaticAdapter(providerType: String,
                                 customBase: String?,
                                 credentialType: String,
                                 modelId: String,
                                 hasManualToken: Bool = false) -> String {
        let custom = trimSlash(customBase ?? "")
        let base = custom.isEmpty ? defaultBase(providerType: providerType) : custom
        let h = host(base)
        let isOAuth = credentialType == "oauth"
        // OAuth sign-ins that this build cannot use for native search stay off
        // unless the instance also holds a manually pasted bearer token.
        let signInUsable = !isOAuth || hasManualToken
        switch providerType {
        case "anthropic":
            return ((h == "api.anthropic.com" || h.hasSuffix(".anthropic.com")) && signInUsable) ? "anthropic" : "off"
        case "gemini":
            return (h == "generativelanguage.googleapis.com" && signInUsable) ? "gemini" : "off"
        case "openAIResponses":
            // API key only: Codex OAuth uses the streaming chatgpt.com backend.
            return (h == "api.openai.com" && signInUsable) ? "openaiResponses" : "off"
        case "openAI":
            // Chat Completions' web_search_options is documented only for
            // search-preview models. A DeepSeek-style custom base must never be
            // auto-mapped to OpenAI Chat search (DeepSeek has no such tool).
            guard h == "api.openai.com", signInUsable else { return "off" }
            return modelId.lowercased().contains("search") ? "openaiChat" : "off"
        case "openRouter":
            return h == "openrouter.ai" ? "openRouter" : "off"
        case "xAI":
            return h == "api.x.ai" ? "xAI" : "off"
        default:
            return "off"
        }
    }

    /// Resolves the user's override string ("automatic" or explicit) into the
    /// concrete adapter name, or "off".
    static func resolvedAdapter(override: String,
                                providerType: String,
                                customBase: String?,
                                credentialType: String,
                                modelId: String,
                                hasManualToken: Bool = false) -> String {
        if override == "automatic" || override.isEmpty {
            return automaticAdapter(providerType: providerType, customBase: customBase,
                                    credentialType: credentialType, modelId: modelId,
                                    hasManualToken: hasManualToken)
        }
        return override
    }

    /// Explicit dialect-specific adapters are only routable on their matching
    /// official host. Relays remain eligible for the generic OpenAI adapters.
    static func explicitAdapterMismatchMessage(adapter: String, providerType: String, customBase: String?) -> String? {
        guard adapter == "openRouter" || adapter == "xAI" else { return nil }
        let base = trimSlash(customBase ?? "").isEmpty ? defaultBase(providerType: providerType) : trimSlash(customBase ?? "")
        let expectedProvider = adapter == "openRouter" ? "openRouter" : "xAI"
        let expectedHost = adapter == "openRouter" ? "openrouter.ai" : "api.x.ai"
        guard providerType == expectedProvider, host(base) == expectedHost else {
            return "The \(adapter) Web Search adapter requires the official \(expectedHost) endpoint."
        }
        return nil
    }

    /// The adapter's `web_search_options` / `search_parameters` dialect is
    /// decided by protocol + address: OpenRouter's web plugin and xAI Live
    /// Search are not OpenAI's `web_search_options`.
    static func chatDialect(providerType: String, customBase: String?) -> String {
        let custom = trimSlash(customBase ?? "")
        let base = custom.isEmpty ? defaultBase(providerType: providerType) : custom
        let h = host(base)
        if providerType == "openRouter", h == "openrouter.ai" { return "openrouter" }
        if providerType == "xAI", h == "api.x.ai" { return "xai" }
        if h.contains("mistral.ai") { return "mistral" }
        return "openai"
    }

    /// Which token-limit field the chat body should carry.
    /// `max_completion_tokens` for official OpenAI; `max_tokens` for relays and
    /// the OpenRouter/Mistral compatibility paths (mirrors the chat provider).
    static func chatTokenField(providerType: String, customBase: String?) -> String {
        let dialect = chatDialect(providerType: providerType, customBase: customBase)
        if dialect == "openai" {
            let custom = trimSlash(customBase ?? "")
            let base = custom.isEmpty ? defaultBase(providerType: providerType) : custom
            return host(base) == "api.openai.com" ? "max_completion_tokens" : "max_tokens"
        }
        return "max_tokens"
    }

    /// Headers a per-model override must never replace (same reserved set as
    /// `LLMProviderFactory.isReservedOverrideHeader`).
    static let reservedHeaderNames: Set<String> = [
        "authorization", "api-key", "x-api-key", "anthropic-version",
        "content-type", "content-length", "host",
    ]

    static func filteredCustomHeaders(_ headers: [String: String]?) -> [String: String] {
        guard let headers else { return [:] }
        var out: [String: String] = [:]
        for (name, value) in headers where !reservedHeaderNames.contains(name.lowercased()) && !name.isEmpty {
            out[name] = value
        }
        return out
    }

    /// Clamps the `max_results` tool argument to the documented 1...10 range.
    static func clampedResultCount(_ raw: Int) -> Int {
        min(10, max(1, raw))
    }

    // MARK: - Adapter / official host mismatch

    /// Native search adapters accepted by each known official endpoint.
    ///
    /// Deliberately conservative: a host is only listed when the repository's
    /// own automatic-adapter rules or endpoint builders prove the mapping. An
    /// unknown host (relay, proxy, custom base) is never in this table, so it
    /// is never rejected up front; an uncertain official pair (for example
    /// OpenRouter's Responses endpoint) is left allowed as well.
    private static let officialNativeSearchAdapters: [String: Set<String>] = [
        "api.anthropic.com": ["anthropic"],
        "api.openai.com": ["openaiResponses", "openaiChat"],
        "generativelanguage.googleapis.com": ["gemini"],
        "openrouter.ai": ["openaiChat", "openaiResponses"],
        "api.x.ai": ["openaiChat", "openaiResponses"],
        "api.kimi.com": [],
        "api.githubcopilot.com": [],
        "api.deepseek.com": [],
    ]

    private static let officialHostLabels: [String: String] = [
        "api.anthropic.com": "Anthropic",
        "api.openai.com": "OpenAI",
        "generativelanguage.googleapis.com": "Gemini",
        "openrouter.ai": "OpenRouter",
        "api.x.ai": "xAI",
        "api.kimi.com": "Kimi",
        "api.githubcopilot.com": "GitHub Copilot",
        "api.deepseek.com": "DeepSeek",
    ]

    static func nativeAdapterLabel(_ adapter: String) -> String {
        switch adapter {
        case "anthropic": return "Anthropic"
        case "openaiResponses": return "OpenAI Responses"
        case "openaiChat": return "OpenAI Chat"
        case "gemini": return "Gemini"
        case "openRouter": return "OpenRouter (web plugin)"
        case "xAI": return "xAI (web_search)"
        default: return adapter
        }
    }

    /// Returns a precise unsupported-adapter message when an explicit native
    /// adapter is known not to fit an official endpoint, otherwise nil.
    ///
    /// Only the host matters: custom relays (anything not in
    /// `officialNativeSearchAdapters`) and independent Search API adapters are
    /// always accepted. `customBase` pointing at one of the known official
    /// hosts is still treated as that official endpoint.
    static func nativeAdapterMismatchMessage(adapter: String,
                                             providerType: String,
                                             customBase: String?) -> String? {
        if adapter == "openRouter" || adapter == "xAI" {
            return explicitAdapterMismatchMessage(adapter: adapter, providerType: providerType, customBase: customBase)
        }
        guard nativeAdapters.contains(adapter) else { return nil }
        let custom = trimSlash(customBase ?? "")
        let base: String
        if !custom.isEmpty {
            base = custom
        } else {
            // defaultBase() falls back to api.openai.com for unrecognized
            // provider types (antigravity/unsupported); only types with an
            // actual known official host participate in the matrix.
            switch providerType {
            case "anthropic", "gemini", "openRouter", "xAI", "kimiCode",
                 "githubCopilot", "openAI", "openAIResponses":
                base = defaultBase(providerType: providerType)
            default:
                return nil
            }
        }
        let h = host(base)
        guard let supported = officialNativeSearchAdapters[h],
              !supported.contains(adapter) else { return nil }
        let label = officialHostLabels[h] ?? h
        let chosen = nativeAdapterLabel(adapter)
        if supported.isEmpty {
            return "\(chosen) Web Search is not supported on \(label)'s official endpoint (\(h)); use a Search API or a model group, or point this provider at a custom relay."
        }
        let alternatives = supported.sorted().map { nativeAdapterLabel($0) }.joined(separator: " or ")
        return "\(chosen) Web Search is not supported on \(label)'s official endpoint (\(h)); use \(alternatives), a Search API, or a model group."
    }

    // MARK: - Anthropic beta fallback

    /// Beta flag that gated Anthropic's server-side web search tool before it
    /// became GA. The normal request never sends it; a single retry may.
    static let anthropicBetaHeaderName = "anthropic-beta"
    static let anthropicWebSearchBetaValue = "web-search-2025-03-05"

    /// Merges the web-search beta flag into an existing `anthropic-beta`
    /// header value without discarding flags supplied by per-model headers.
    static func anthropicBetaHeaderValue(existing: String?) -> String {
        let value = anthropicWebSearchBetaValue
        let raw = (existing ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if raw.isEmpty { return value }
        let parts: [String] = raw.split(separator: ",").map {
            String($0).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if parts.contains(where: { $0.lowercased() == value }) { return raw }
        return raw + "," + value
    }

    /// Classifies an Anthropic HTTP error as a web-search-tool beta rejection
    /// that is worth exactly one retry with `anthropic-beta:
    /// web-search-2025-03-05`.
    ///
    /// Only 400/404 responses whose own error text mentions the web search tool
    /// (or the beta flag) and either the beta header or a tool rejection are
    /// accepted. Authentication (401/403), rate limits (429), server errors
    /// (5xx) and ordinary parameter validation errors never retry.
    static func shouldRetryAnthropicWithWebSearchBeta(statusCode: Int, body: Data) -> Bool {
        guard statusCode == 400 || statusCode == 404 else { return false }
        let raw = errorDetail(from: body, secrets: [], limit: 1024).lowercased()
        guard !raw.isEmpty else { return false }
        let normalized = raw
            .replacingOccurrences(of: "_", with: " ")
            .replacingOccurrences(of: "-", with: " ")
        let mentionsWebSearch = normalized.contains("web search") || normalized.contains("websearch")
        guard mentionsWebSearch else { return false }
        if normalized.contains("beta") { return true }
        let rejectionMarkers = [
            "not accepted", "not supported", "does not support", "doesn't support",
            "unsupported", "unknown tool", "unknown type", "unrecognized tool",
            "unrecognized type", "not recognized", "invalid tool", "not a valid tool",
            "invalid tool type", "not enabled", "not available", "no such tool",
            "tool not found", "not permitted", "does not match", "unexpected value",
            "unexpected field", "unrecognized beta", "unrecognized request argument",
        ]
        return rejectionMarkers.contains(where: { normalized.contains($0) })
    }

    // MARK: - Native response parsing

    struct WebSource: Equatable {
        let title: String
        let url: String
    }

    struct ParsedNative {
        var text: String
        var sources: [WebSource]
    }

    static func parseNative(_ data: Data, adapter: String) -> ParsedNative {
        switch adapter {
        case "anthropic": return parseAnthropic(data)
        case "openaiResponses": return parseOpenAIResponses(data)
        case "openaiChat": return parseOpenAIChat(data)
        case "openRouter", "xAI": return parseOpenAIChat(data)
        case "gemini": return parseGemini(data)
        default: return ParsedNative(text: "", sources: [])
        }
    }

    private static func cleaned(_ raw: String?) -> String {
        guard let raw else { return "" }
        return raw.replacingOccurrences(of: "\n", with: " ")
            .split(whereSeparator: { $0 == " " || $0 == "\t" || $0 == "\r" })
            .joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func addSource(_ sources: inout [WebSource], title: String?, url: String?) {
        guard let rawURL = url?.trimmingCharacters(in: .whitespacesAndNewlines), !rawURL.isEmpty else { return }
        let lower = rawURL.lowercased()
        guard lower.hasPrefix("http://") || lower.hasPrefix("https://") else { return }
        let t = cleaned(title)
        if sources.contains(where: { $0.url == rawURL }) { return }
        sources.append(WebSource(title: t, url: rawURL))
    }

    /// OpenAI Responses / Chat annotations (and OpenRouter's nested form):
    /// `{type: "url_citation", url_citation: {url, title}}` or a flat
    /// `{type: "url_citation", url, title}`.
    private static func addAnnotation(_ sources: inout [WebSource], _ annotation: [String: Any]) {
        let nested = annotation["url_citation"] as? [String: Any] ?? annotation
        addSource(&sources, title: nested["title"] as? String, url: nested["url"] as? String)
    }

    static func parseAnthropic(_ data: Data) -> ParsedNative {
        guard let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            return ParsedNative(text: "", sources: [])
        }
        var texts: [String] = []
        var sources: [WebSource] = []
        for block in json["content"] as? [[String: Any]] ?? [] {
            let type = block["type"] as? String ?? ""
            if type == "text" {
                if let t = block["text"] as? String, !t.isEmpty { texts.append(t) }
                for c in block["citations"] as? [[String: Any]] ?? [] {
                    addSource(&sources, title: c["title"] as? String, url: c["url"] as? String)
                }
            } else if type == "web_search_tool_result" {
                // content is either an array of web_search_result entries or an
                // error object; only the array form yields sources.
                for r in block["content"] as? [[String: Any]] ?? [] {
                    addSource(&sources, title: r["title"] as? String, url: r["url"] as? String)
                }
            }
        }
        return ParsedNative(text: texts.joined(separator: "\n"), sources: sources)
    }

    static func parseOpenAIResponses(_ data: Data) -> ParsedNative {
        guard let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            return ParsedNative(text: "", sources: [])
        }
        var text = (json["output_text"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        var fallback: [String] = []
        var sources: [WebSource] = []
        for item in json["output"] as? [[String: Any]] ?? [] {
            for content in item["content"] as? [[String: Any]] ?? [] {
                let ctype = content["type"] as? String ?? ""
                if let t = content["text"] as? String, !t.isEmpty {
                    if ctype == "output_text" || ctype == "text" {
                        fallback.append(t)
                    }
                }
                for a in content["annotations"] as? [[String: Any]] ?? [] {
                    addAnnotation(&sources, a)
                }
            }
        }
        if text.isEmpty { text = fallback.joined(separator: "\n") }
        return ParsedNative(text: text, sources: sources)
    }

    static func parseOpenAIChat(_ data: Data) -> ParsedNative {
        guard let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            return ParsedNative(text: "", sources: [])
        }
        var texts: [String] = []
        var sources: [WebSource] = []
        for choice in json["choices"] as? [[String: Any]] ?? [] {
            guard let message = choice["message"] as? [String: Any] else { continue }
            if let s = message["content"] as? String {
                if !s.isEmpty { texts.append(s) }
            } else if let parts = message["content"] as? [[String: Any]] {
                for p in parts {
                    if let t = p["text"] as? String, !t.isEmpty { texts.append(t) }
                }
            }
            for a in message["annotations"] as? [[String: Any]] ?? [] {
                addAnnotation(&sources, a)
            }
        }
        // xAI Live Search returns top-level `citations` (URL strings, sometimes
        // objects) instead of message annotations.
        for c in json["citations"] as? [Any] ?? [] {
            if let url = c as? String { addSource(&sources, title: nil, url: url) }
            else if let d = c as? [String: Any] { addSource(&sources, title: d["title"] as? String, url: d["url"] as? String) }
        }
        return ParsedNative(text: texts.joined(separator: "\n"), sources: sources)
    }

    static func parseGemini(_ data: Data) -> ParsedNative {
        guard var json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            return ParsedNative(text: "", sources: [])
        }
        // Cloud Code Assist wraps the GenerateContent response in `response`.
        if json["candidates"] == nil, let inner = json["response"] as? [String: Any] { json = inner }
        var texts: [String] = []
        var sources: [WebSource] = []
        for cand in json["candidates"] as? [[String: Any]] ?? [] {
            let content = cand["content"] as? [String: Any] ?? [:]
            for part in content["parts"] as? [[String: Any]] ?? [] {
                // Thought summaries are not part of the answer.
                if (part["thought"] as? Bool) == true { continue }
                if let t = part["text"] as? String, !t.isEmpty { texts.append(t) }
            }
            if let gm = cand["groundingMetadata"] as? [String: Any] {
                for chunk in gm["groundingChunks"] as? [[String: Any]] ?? [] {
                    if let web = chunk["web"] as? [String: Any] {
                        addSource(&sources, title: web["title"] as? String, url: web["uri"] as? String)
                    }
                }
            }
        }
        return ParsedNative(text: texts.joined(separator: "\n"), sources: sources)
    }

    /// Answer text plus a de-duplicated source list. The list is what lets the
    /// chat model cite real URLs; it is appended only when the provider
    /// returned citations/annotations/grounding chunks.
    static func formatNative(_ parsed: ParsedNative, maxSources: Int = 8) -> String {
        let text = parsed.text.trimmingCharacters(in: .whitespacesAndNewlines)
        var seen = Set<String>()
        var unique: [WebSource] = []
        for s in parsed.sources where !seen.contains(s.url) {
            seen.insert(s.url)
            unique.append(s)
        }
        guard !unique.isEmpty else { return text }
        let lines = unique.prefix(maxSources).enumerated().map { index, source in
            "\(index + 1). " + (source.title.isEmpty ? source.url : "\(source.title) — \(source.url)")
        }
        let list = "Sources:\n" + lines.joined(separator: "\n")
        return text.isEmpty ? list : text + "\n\n" + list
    }

    // MARK: - Independent Search API responses (Tavily / Brave / Exa)

    struct IndependentItem: Equatable {
        let title: String?
        let url: String?
        let content: String?
    }

    static func independentItems(_ data: Data, provider: String) -> [IndependentItem] {
        guard let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return [] }
        switch provider {
        case "tavily":
            let results = json["results"] as? [[String: Any]] ?? []
            return results.map { IndependentItem(title: $0["title"] as? String, url: $0["url"] as? String,
                                                 content: $0["content"] as? String) }
        case "brave":
            let web = json["web"] as? [String: Any] ?? [:]
            let results = web["results"] as? [[String: Any]] ?? []
            return results.map { IndependentItem(title: $0["title"] as? String, url: $0["url"] as? String,
                                                 content: $0["description"] as? String) }
        case "exa":
            let results = json["results"] as? [[String: Any]] ?? []
            return results.map { IndependentItem(title: $0["title"] as? String, url: $0["url"] as? String,
                                                 content: ($0["text"] as? String) ?? ($0["summary"] as? String)) }
        default:
            return []
        }
    }

    static func formatIndependent(_ items: [IndependentItem], count: Int) -> String {
        items.prefix(count).enumerated().map { index, item in
            "\(index + 1). \(item.title ?? "Untitled")\n\(item.url ?? "")\n\(clipped(item.content ?? "", 1200))"
        }.joined(separator: "\n\n")
    }

    /// Keeps one search snippet from flooding the chat model's context.
    private static func clipped(_ text: String, _ limit: Int) -> String {
        text.count > limit ? String(text.prefix(limit)) + "…" : text
    }

    // MARK: - Error text

    /// Pulls a short, human-useful message out of an error body and removes
    /// any credential that could appear in an echoed request.
    static func errorDetail(from data: Data, secrets: [String] = [], limit: Int = 240) -> String {
        var message = ""
        if let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
            if let err = json["error"] as? [String: Any] {
                message = (err["message"] as? String) ?? (err["type"] as? String) ?? ""
            } else if let err = json["error"] as? String {
                message = err
            }
            if message.isEmpty {
                for key in ["message", "detail", "msg", "error_description"] {
                    if let s = json[key] as? String, !s.isEmpty { message = s; break }
                }
            }
            if message.isEmpty, let detail = json["detail"] as? [String: Any] {
                message = (detail["message"] as? String) ?? ""
            }
        }
        if message.isEmpty {
            message = String(data: data, encoding: .utf8) ?? ""
        }
        var cleaned = message
            .replacingOccurrences(of: "\r", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\t", with: " ")
        while cleaned.contains("  ") { cleaned = cleaned.replacingOccurrences(of: "  ", with: " ") }
        cleaned = redact(cleaned, secrets: secrets)
        cleaned = cleaned.trimmingCharacters(in: .whitespacesAndNewlines)
        if cleaned.count > limit { cleaned = String(cleaned.prefix(limit)) + "…" }
        return cleaned
    }

    static func redact(_ text: String, secrets: [String] = []) -> String {
        var out = text
        for secret in secrets where secret.count >= 4 {
            out = out.replacingOccurrences(of: secret, with: "[redacted]")
        }
        let patterns = ["sk-[A-Za-z0-9_\\-]{6,}", "Bearer\\s+[A-Za-z0-9._\\-]{6,}"]
        for pattern in patterns {
            guard let regex = try? NSRegularExpression(pattern: pattern) else { continue }
            let range = NSRange(out.startIndex..<out.endIndex, in: out)
            out = regex.stringByReplacingMatches(in: out, options: [], range: range, withTemplate: "[redacted]")
        }
        return out
    }
}
