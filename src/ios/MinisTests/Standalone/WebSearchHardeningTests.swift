#!/usr/bin/env swift
// R14 Web Search hardening checks.
//
// The Foundation-only policy file is compiled as-is together with the harness
// below and executed by the Swift interpreter, so URL building, automatic
// adapter selection, headers, response parsing, citations and error redaction
// are actually run (not only string-grepped). Source contracts cover the
// parts that need app types (Keychain, OAuth managers, Settings UI, CI).
import Foundation

let ios = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
let root = ios.deletingLastPathComponent().deletingLastPathComponent()
func readIOS(_ rel: String) -> String {
    (try? String(contentsOf: ios.appendingPathComponent(rel), encoding: .utf8)) ?? ""
}
func readRoot(_ rel: String) -> String {
    (try? String(contentsOf: root.appendingPathComponent(rel), encoding: .utf8)) ?? ""
}

let policy = readIOS("Agent/WebSearch/WebSearchPolicy.swift")
let service = readIOS("Agent/WebSearch/WebSearchService.swift")
let systemPrompt = readIOS("Agent/Chat/AIChatViewModel+SystemPrompt.swift")
let agentLoop = readIOS("Agent/Chat/AIChatViewModel+AgentLoop.swift")
let settingsView = readIOS("Views/Settings/ToolsSettingsView.swift")
let pbx = readIOS("Minis.xcodeproj/project.pbxproj")
let workflow = readRoot(".github/workflows/r18-build.yml")
let standaloneRunner = readRoot("scripts/r17_run_standalone_tests.sh")
let shellNet = readIOS("Agent/Network/ShellTransparentNet.swift")

let harness = ##"""
var failures = 0
func check(_ label: String, _ ok: Bool) {
    if ok { print("PASS \(label)") } else { print("FAIL \(label)"); failures += 1 }
}
func eq<T: Equatable>(_ label: String, _ got: T, _ want: T) {
    if got == want { print("PASS \(label)") } else { print("FAIL \(label): got \(got) | want \(want)"); failures += 1 }
}
func jsonData(_ raw: String) -> Data { raw.data(using: .utf8)! }

// MARK: 1. Default bases + append-v1 table (mirrors LLMProviderFactory)
eq("default openAI", WebSearchPolicy.defaultBase(providerType: "openAI"), "https://api.openai.com")
eq("default anthropic", WebSearchPolicy.defaultBase(providerType: "anthropic"), "https://api.anthropic.com")
eq("default gemini", WebSearchPolicy.defaultBase(providerType: "gemini"), "https://generativelanguage.googleapis.com")
eq("default openRouter", WebSearchPolicy.defaultBase(providerType: "openRouter"), "https://openrouter.ai/api")
eq("default xAI", WebSearchPolicy.defaultBase(providerType: "xAI"), "https://api.x.ai/v1")
eq("default kimiCode", WebSearchPolicy.defaultBase(providerType: "kimiCode"), "https://api.kimi.com/coding")
eq("default copilot", WebSearchPolicy.defaultBase(providerType: "githubCopilot"), "https://api.githubcopilot.com")
check("appendV1 table", WebSearchPolicy.defaultAppendV1(providerType: "openAI")
      && WebSearchPolicy.defaultAppendV1(providerType: "openRouter")
      && WebSearchPolicy.defaultAppendV1(providerType: "kimiCode")
      && !WebSearchPolicy.defaultAppendV1(providerType: "xAI")
      && !WebSearchPolicy.defaultAppendV1(providerType: "githubCopilot"))

// MARK: 2. OpenAI-family URLs (the four types R12 sent to api.openai.com)
eq("openAI chat", WebSearchPolicy.openAIURL(providerType: "openAI", customBase: nil, appendV1Suffix: true, modelId: "gpt-4o", adapter: "openaiChat"), "https://api.openai.com/v1/chat/completions")
eq("openAI responses", WebSearchPolicy.openAIURL(providerType: "openAIResponses", customBase: nil, appendV1Suffix: true, modelId: "gpt-4o", adapter: "openaiResponses"), "https://api.openai.com/v1/responses")
eq("deepseek custom base", WebSearchPolicy.openAIURL(providerType: "openAI", customBase: "https://api.deepseek.com", appendV1Suffix: true, modelId: "deepseek-v4-pro", adapter: "openaiChat"), "https://api.deepseek.com/v1/chat/completions")
eq("custom base ending /v1", WebSearchPolicy.openAIURL(providerType: "openAI", customBase: "https://relay.example/v1/", appendV1Suffix: true, modelId: "m", adapter: "openaiChat"), "https://relay.example/v1/chat/completions")
eq("verbatim custom base", WebSearchPolicy.openAIURL(providerType: "openAI", customBase: "https://relay.example/api/v2", appendV1Suffix: false, modelId: "m", adapter: "openaiChat"), "https://relay.example/api/v2/chat/completions")
eq("openRouter default", WebSearchPolicy.openAIURL(providerType: "openRouter", customBase: nil, appendV1Suffix: true, modelId: "openai/gpt-4o", adapter: "openaiChat"), "https://openrouter.ai/api/v1/chat/completions")
eq("xAI default has one /v1", WebSearchPolicy.openAIURL(providerType: "xAI", customBase: nil, appendV1Suffix: true, modelId: "grok-4", adapter: "openaiChat"), "https://api.x.ai/v1/chat/completions")
eq("kimiCode default", WebSearchPolicy.openAIURL(providerType: "kimiCode", customBase: nil, appendV1Suffix: true, modelId: "kimi-for-coding", adapter: "openaiChat"), "https://api.kimi.com/coding/v1/chat/completions")
eq("copilot never /v1", WebSearchPolicy.openAIURL(providerType: "githubCopilot", customBase: nil, appendV1Suffix: true, modelId: "gpt-4o", adapter: "openaiChat"), "https://api.githubcopilot.com/chat/completions")
eq("azure chat deployment", WebSearchPolicy.openAIURL(providerType: "openAI", customBase: "https://x.openai.azure.com/?api-version=2025-01-01", appendV1Suffix: true, modelId: "dep1", adapter: "openaiChat", azureMode: true), "https://x.openai.azure.com/openai/deployments/dep1/chat/completions?api-version=2025-01-01")
eq("azure strips pasted openai/v1", WebSearchPolicy.openAIURL(providerType: "openAIResponses", customBase: "https://x.openai.azure.com/openai/v1?api-version=2025-01-01", appendV1Suffix: true, modelId: "dep2", adapter: "openaiResponses", azureMode: true), "https://x.openai.azure.com/openai/deployments/dep2/responses?api-version=2025-01-01")
eq("azure ignored for non-openai provider", WebSearchPolicy.openAIURL(providerType: "xAI", customBase: "https://api.x.ai/v1", appendV1Suffix: false, modelId: "grok-4", adapter: "openaiChat", azureMode: true), "https://api.x.ai/v1/chat/completions")

// MARK: 3. Anthropic / Gemini URL spelling
eq("anthropic default", WebSearchPolicy.anthropicMessagesURL(customBase: nil, appendV1Suffix: true), "https://api.anthropic.com/v1/messages")
eq("anthropic relay path", WebSearchPolicy.anthropicMessagesURL(customBase: "https://relay.example/anthropic", appendV1Suffix: true), "https://relay.example/anthropic/v1/messages")
eq("anthropic trailing /v1 stripped once", WebSearchPolicy.anthropicMessagesURL(customBase: "https://relay.example/anthropic/v1/", appendV1Suffix: true), "https://relay.example/anthropic/v1/messages")
eq("anthropic SDK always appends /v1/messages", WebSearchPolicy.anthropicMessagesURL(customBase: "https://relay.example/api/v2", appendV1Suffix: false), "https://relay.example/api/v2/v1/messages")
eq("gemini default base contains v1beta", WebSearchPolicy.geminiBase(customBase: nil), "https://generativelanguage.googleapis.com/v1beta")
eq("gemini default URL", WebSearchPolicy.geminiGenerateURL(customBase: nil, modelId: "gemini-2.5-flash"), "https://generativelanguage.googleapis.com/v1beta/models/gemini-2.5-flash:generateContent")
eq("gemini custom base not doubled", WebSearchPolicy.geminiGenerateURL(customBase: "https://relay.example/v1beta", modelId: "gemini-2.5-flash"), "https://relay.example/v1beta/models/gemini-2.5-flash:generateContent")
eq("gemini custom base verbatim", WebSearchPolicy.geminiGenerateURL(customBase: "https://relay.example/proxy", modelId: "gemini-2.5-pro"), "https://relay.example/proxy/models/gemini-2.5-pro:generateContent")
eq("gemini models/ prefix normalised", WebSearchPolicy.geminiGenerateURL(customBase: nil, modelId: "models/gemini-2.5-pro"), "https://generativelanguage.googleapis.com/v1beta/models/gemini-2.5-pro:generateContent")

// MARK: 4. Automatic adapter: address + sign-in + model aware
func auto(_ type: String, _ base: String?, _ cred: String = "apiKey", _ model: String = "m", manual: Bool = false) -> String {
    WebSearchPolicy.automaticAdapter(providerType: type, customBase: base, credentialType: cred, modelId: model, hasManualToken: manual)
}
eq("DeepSeek custom base is NOT auto openaiChat", auto("openAI", "https://api.deepseek.com", "apiKey", "deepseek-v4-pro"), "off")
eq("generic OpenAI relay is NOT auto", auto("openAI", "https://relay.example", "apiKey", "gpt-4o"), "off")
eq("plain gpt-4o has no auto chat search", auto("openAI", nil, "apiKey", "gpt-4o"), "off")
eq("openai search-preview model auto", auto("openAI", nil, "apiKey", "gpt-4o-search-preview"), "openaiChat")
eq("openAI official apiKey without search model", auto("openAI", "https://api.openai.com/v1", "apiKey", "gpt-4o"), "off")
eq("openAI Codex OAuth is off", auto("openAI", nil, "oauth", "gpt-5"), "off")
eq("openAI OAuth with manual token can auto", auto("openAI", nil, "oauth", "gpt-5-search-api", manual: true), "openaiChat")
eq("Responses official apiKey", auto("openAIResponses", nil), "openaiResponses")
eq("Responses relay is off", auto("openAIResponses", "https://relay.example"), "off")
eq("Responses Codex OAuth is off", auto("openAIResponses", nil, "oauth"), "off")
eq("Responses OAuth manual token", auto("openAIResponses", nil, "oauth", manual: true), "openaiResponses")
eq("anthropic official", auto("anthropic", nil), "anthropic")
eq("anthropic custom relay is manual-only", auto("anthropic", "https://relay.example"), "off")
eq("anthropic official host pasted", auto("anthropic", "https://api.anthropic.com/v1"), "anthropic")
eq("Claude OAuth is off without manual", auto("anthropic", nil, "oauth"), "off")
eq("Claude OAuth manual token", auto("anthropic", nil, "oauth", manual: true), "anthropic")
eq("gemini official", auto("gemini", nil), "gemini")
eq("gemini relay is off", auto("gemini", "https://relay.example/v1beta"), "off")
eq("Gemini OAuth is off", auto("gemini", nil, "oauth"), "off")
eq("Gemini OAuth manual token", auto("gemini", nil, "oauth", manual: true), "gemini")
eq("openRouter official auto uses web plugin alias", auto("openRouter", nil, "apiKey", "openai/gpt-4o"), "openRouter")
eq("openRouter OAuth stores api key -> auto", auto("openRouter", nil, "oauth", "openai/gpt-4o"), "openRouter")
eq("openRouter relay off", auto("openRouter", "https://relay.example"), "off")
eq("xAI official auto uses web_search alias", auto("xAI", nil, "apiKey", "grok-4"), "xAI")
eq("xAI relay off", auto("xAI", "https://relay.example"), "off")
eq("kimiCode is off (no native tool)", auto("kimiCode", nil), "off")
eq("copilot is off", auto("githubCopilot", nil), "off")
eq("antigravity is off", auto("antigravity", nil, "oauth"), "off")
eq("explicit override survives automatic off", WebSearchPolicy.resolvedAdapter(override: "tavily", providerType: "openAI", customBase: "https://api.deepseek.com", credentialType: "apiKey", modelId: "deepseek-v4-pro"), "tavily")
eq("off override wins", WebSearchPolicy.resolvedAdapter(override: "off", providerType: "anthropic", customBase: nil, credentialType: "apiKey", modelId: "claude"), "off")
eq("empty override means automatic", WebSearchPolicy.resolvedAdapter(override: "", providerType: "anthropic", customBase: nil, credentialType: "apiKey", modelId: "claude"), "anthropic")
check("known override set contains distinct vendor aliases", WebSearchPolicy.knownOverrides.contains("openRouter") && WebSearchPolicy.knownOverrides.contains("xAI"))
check("provider search defaults follow automatic availability and explicit value wins",
      !WebSearchPolicy.providerSearchEnabled(explicitValue: nil, automaticAdapterAvailable: false)
      && WebSearchPolicy.providerSearchEnabled(explicitValue: nil, automaticAdapterAvailable: true)
      && WebSearchPolicy.providerSearchEnabled(explicitValue: true, automaticAdapterAvailable: false)
      && !WebSearchPolicy.providerSearchEnabled(explicitValue: false, automaticAdapterAvailable: true))
check("vendor aliases only route to matching official endpoint",
      WebSearchPolicy.explicitAdapterMismatchMessage(adapter: "openRouter", providerType: "openRouter", customBase: nil) == nil
      && WebSearchPolicy.explicitAdapterMismatchMessage(adapter: "xAI", providerType: "xAI", customBase: nil) == nil
      && WebSearchPolicy.explicitAdapterMismatchMessage(adapter: "openRouter", providerType: "xAI", customBase: nil) != nil
      && WebSearchPolicy.explicitAdapterMismatchMessage(adapter: "xAI", providerType: "openAI", customBase: "https://relay.example") != nil)

// MARK: 5. Chat dialect / token field / header filtering
eq("openrouter dialect", WebSearchPolicy.chatDialect(providerType: "openRouter", customBase: nil), "openrouter")
eq("xai dialect", WebSearchPolicy.chatDialect(providerType: "xAI", customBase: nil), "xai")
eq("openai dialect", WebSearchPolicy.chatDialect(providerType: "openAI", customBase: nil), "openai")
eq("relay defaults to openai dialect", WebSearchPolicy.chatDialect(providerType: "xAI", customBase: "https://relay.example"), "openai")
eq("official openai token field", WebSearchPolicy.chatTokenField(providerType: "openAI", customBase: nil), "max_completion_tokens")
eq("relay token field", WebSearchPolicy.chatTokenField(providerType: "openAI", customBase: "https://api.deepseek.com"), "max_tokens")
eq("openrouter token field", WebSearchPolicy.chatTokenField(providerType: "openRouter", customBase: nil), "max_tokens")
let filtered = WebSearchPolicy.filteredCustomHeaders([
    "Authorization": "Bearer x", "api-key": "x", "X-Api-Key": "x", "anthropic-version": "x",
    "Content-Type": "x", "Content-Length": "x", "Host": "x", "X-Custom": "ok", "User-Agent": "MyUA",
])
eq("reserved headers refused, custom kept", filtered, ["X-Custom": "ok", "User-Agent": "MyUA"])
eq("nil custom headers -> empty", WebSearchPolicy.filteredCustomHeaders(nil), [:])
check("reserved header set matches LLMProviderFactory", WebSearchPolicy.reservedHeaderNames == ["authorization", "api-key", "x-api-key", "anthropic-version", "content-type", "content-length", "host"])

// MARK: 5b. R16: max_results clamp, official host mismatch, Anthropic beta fallback
eq("max_results clamp below range", WebSearchPolicy.clampedResultCount(-3), 1)
eq("max_results clamp zero", WebSearchPolicy.clampedResultCount(0), 1)
eq("max_results clamp one", WebSearchPolicy.clampedResultCount(1), 1)
eq("max_results clamp middle", WebSearchPolicy.clampedResultCount(5), 5)
eq("max_results clamp ten", WebSearchPolicy.clampedResultCount(10), 10)
eq("max_results clamp above range", WebSearchPolicy.clampedResultCount(99), 10)

func mismatch(_ adapter: String, _ type: String, _ base: String? = nil) -> String? {
    WebSearchPolicy.nativeAdapterMismatchMessage(adapter: adapter, providerType: type, customBase: base)
}
check("mismatch: xAI official accepts openaiChat", mismatch("openaiChat", "xAI") == nil)
check("mismatch: xAI official rejects gemini", mismatch("gemini", "xAI")?.contains("api.x.ai") == true)
check("mismatch: xAI official rejects anthropic", mismatch("anthropic", "xAI") != nil)
check("mismatch: xAI official leaves Responses allowed (uncertain)", mismatch("openaiResponses", "xAI") == nil)
check("mismatch: Kimi official rejects openaiChat", mismatch("openaiChat", "kimiCode")?.contains("api.kimi.com") == true)
check("mismatch: Kimi official rejects openaiResponses", mismatch("openaiResponses", "kimiCode") != nil)
check("mismatch: Copilot official rejects openaiChat", mismatch("openaiChat", "githubCopilot")?.contains("api.githubcopilot.com") == true)
check("mismatch: Copilot official rejects openaiResponses", mismatch("openaiResponses", "githubCopilot") != nil)
check("mismatch: DeepSeek official host rejects openaiChat", mismatch("openaiChat", "openAI", "https://api.deepseek.com")?.contains("api.deepseek.com") == true)
check("mismatch: custom relay host never rejected for Kimi", mismatch("openaiChat", "kimiCode", "https://relay.example") == nil)
check("mismatch: custom relay host never rejected for Copilot", mismatch("openaiResponses", "githubCopilot", "https://relay.example/v1") == nil)
check("mismatch: custom relay host never rejected for xAI", mismatch("gemini", "xAI", "https://relay.example/anthropic") == nil)
check("mismatch: uncertain Moonshot host left allowed", mismatch("openaiChat", "kimiCode", "https://api.moonshot.cn") == nil)
check("mismatch: unknown provider type with no custom base is not guessed",
      mismatch("gemini", "antigravity") == nil && mismatch("openaiChat", "unsupported") == nil)
check("mismatch: official anthropic rejects openaiChat", mismatch("openaiChat", "anthropic") != nil)
check("mismatch: official anthropic rejects gemini", mismatch("gemini", "anthropic") != nil)
check("mismatch: official anthropic accepts anthropic", mismatch("anthropic", "anthropic") == nil)
check("mismatch: official OpenAI rejects anthropic", mismatch("anthropic", "openAI") != nil)
check("mismatch: official OpenAI rejects gemini", mismatch("gemini", "openAIResponses") != nil)
check("mismatch: official OpenAI accepts chat and responses",
      mismatch("openaiChat", "openAI") == nil && mismatch("openaiResponses", "openAIResponses") == nil)
check("mismatch: official Gemini rejects openaiChat", mismatch("openaiChat", "gemini") != nil)
check("mismatch: official Gemini accepts gemini", mismatch("gemini", "gemini") == nil)
check("mismatch: OpenRouter accepts chat and leaves Responses allowed",
      mismatch("openaiChat", "openRouter") == nil && mismatch("openaiResponses", "openRouter") == nil)
check("mismatch: OpenRouter rejects anthropic and gemini",
      mismatch("anthropic", "openRouter") != nil && mismatch("gemini", "openRouter") != nil)
check("mismatch: independent adapters never rejected",
      mismatch("tavily", "xAI") == nil && mismatch("brave", "kimiCode") == nil && mismatch("exa", "githubCopilot") == nil)
check("mismatch: off is never rejected", mismatch("off", "kimiCode") == nil)
check("mismatch: all automatic native choices pass",
      auto("anthropic", nil) == "anthropic" && mismatch("anthropic", "anthropic") == nil
      && auto("gemini", nil) == "gemini" && mismatch("gemini", "gemini") == nil
      && auto("openAIResponses", nil) == "openaiResponses" && mismatch("openaiResponses", "openAIResponses") == nil
      && auto("openAI", nil, "apiKey", "gpt-4o-search-preview") == "openaiChat" && mismatch("openaiChat", "openAI") == nil
       && auto("openRouter", nil, "apiKey", "openai/gpt-4o") == "openRouter" && mismatch("openRouter", "openRouter") == nil
       && auto("xAI", nil) == "xAI" && mismatch("xAI", "xAI") == nil)

let betaBody: (String) -> Data = { message in
    jsonData("{\"error\":{\"message\":\"\(message)\"}}")
}
check("beta retry: 400 beta rejection",
      WebSearchPolicy.shouldRetryAnthropicWithWebSearchBeta(statusCode: 400, body: betaBody("web_search_20250305 is not supported without the web-search-2025-03-05 beta header")))
check("beta retry: 404 beta rejection",
      WebSearchPolicy.shouldRetryAnthropicWithWebSearchBeta(statusCode: 404, body: betaBody("The web search beta is not enabled for this organization")))
check("beta retry: unknown web search tool",
      WebSearchPolicy.shouldRetryAnthropicWithWebSearchBeta(statusCode: 400, body: betaBody("unknown tool type: web_search_20250305")))
check("beta retry: plain-text web search rejection",
      WebSearchPolicy.shouldRetryAnthropicWithWebSearchBeta(statusCode: 400, body: jsonData("The web search tool is not accepted by this endpoint; enable its beta.")))
check("beta retry: web-beta rejection without tool wording",
      WebSearchPolicy.shouldRetryAnthropicWithWebSearchBeta(statusCode: 400, body: betaBody("web-search-2025-03-05 beta required")))
check("beta retry: tool type unexpected value",
      WebSearchPolicy.shouldRetryAnthropicWithWebSearchBeta(statusCode: 400, body: betaBody("tools.0.type: unexpected value 'web_search_20250305'")))
check("beta retry: tool inputs not permitted",
      WebSearchPolicy.shouldRetryAnthropicWithWebSearchBeta(statusCode: 400, body: betaBody("tools.0: web_search_20250305 extra inputs are not permitted")))
check("beta retry: unrecognized request argument for the tool",
      WebSearchPolicy.shouldRetryAnthropicWithWebSearchBeta(statusCode: 400, body: betaBody("unrecognized request argument supplied: web_search_20250305")))
check("beta no retry: 401 even if body mentions web search beta",
      !WebSearchPolicy.shouldRetryAnthropicWithWebSearchBeta(statusCode: 401, body: betaBody("web search beta required")))
check("beta no retry: 403",
      !WebSearchPolicy.shouldRetryAnthropicWithWebSearchBeta(statusCode: 403, body: betaBody("web search beta required")))
check("beta no retry: 429",
      !WebSearchPolicy.shouldRetryAnthropicWithWebSearchBeta(statusCode: 429, body: betaBody("web search beta rate limited")))
check("beta no retry: 500",
      !WebSearchPolicy.shouldRetryAnthropicWithWebSearchBeta(statusCode: 500, body: betaBody("web search beta required")))
check("beta no retry: 529",
      !WebSearchPolicy.shouldRetryAnthropicWithWebSearchBeta(statusCode: 529, body: betaBody("web search beta overloaded")))
check("beta no retry: success status",
      !WebSearchPolicy.shouldRetryAnthropicWithWebSearchBeta(statusCode: 200, body: betaBody("web search beta required")))
check("beta no retry: ordinary max_tokens parameter error",
      !WebSearchPolicy.shouldRetryAnthropicWithWebSearchBeta(statusCode: 400, body: betaBody("max_tokens: Input should be less than or equal to 8192")))
check("beta no retry: ordinary web_search max_uses parameter error",
      !WebSearchPolicy.shouldRetryAnthropicWithWebSearchBeta(statusCode: 400, body: betaBody("tools.0.web_search_20250305.max_uses: Input should be less than or equal to 100")))
check("beta no retry: web search tool parameter wording is not a beta rejection",
      !WebSearchPolicy.shouldRetryAnthropicWithWebSearchBeta(statusCode: 400, body: betaBody("web search tool max_uses must be greater than 0")))
check("beta no retry: invalid model",
      !WebSearchPolicy.shouldRetryAnthropicWithWebSearchBeta(statusCode: 400, body: betaBody("invalid model: claude-unknown")))
check("beta no retry: empty body",
      !WebSearchPolicy.shouldRetryAnthropicWithWebSearchBeta(statusCode: 400, body: Data()))
check("beta no retry: 404 missing model",
      !WebSearchPolicy.shouldRetryAnthropicWithWebSearchBeta(statusCode: 404, body: betaBody("model: claude-unknown not found")))
eq("beta header merge: nil", WebSearchPolicy.anthropicBetaHeaderValue(existing: nil), "web-search-2025-03-05")
eq("beta header merge: empty", WebSearchPolicy.anthropicBetaHeaderValue(existing: "  "), "web-search-2025-03-05")
eq("beta header merge: preserves other betas", WebSearchPolicy.anthropicBetaHeaderValue(existing: "prompt-caching-2024-07-31"), "prompt-caching-2024-07-31,web-search-2025-03-05")
eq("beta header merge: no duplicate", WebSearchPolicy.anthropicBetaHeaderValue(existing: "prompt-caching-2024-07-31, web-search-2025-03-05"), "prompt-caching-2024-07-31, web-search-2025-03-05")
eq("beta header merge: already only flag", WebSearchPolicy.anthropicBetaHeaderValue(existing: "web-search-2025-03-05"), "web-search-2025-03-05")

// MARK: 6. Response parsing + citations
let anthropicFixture = #"{"content":[{"type":"text","text":"Paris is the capital.","citations":[{"type":"web_search_result_location","url":"https://a.example/paris","title":"Paris guide"}]},{"type":"web_search_tool_result","content":[{"type":"web_search_result","url":"https://b.example/france","title":"France facts"}]},{"type":"text","text":"More details."}]}"#
let anthropicParsed = WebSearchPolicy.parseAnthropic(jsonData(anthropicFixture))
eq("anthropic text", anthropicParsed.text, "Paris is the capital.\nMore details.")
eq("anthropic sources", anthropicParsed.sources.map { $0.url }, ["https://a.example/paris", "https://b.example/france"])
let anthropicOut = WebSearchPolicy.formatNative(anthropicParsed)
check("anthropic formatted cites sources", anthropicOut.contains("Sources:") && anthropicOut.contains("Paris guide — https://a.example/paris") && anthropicOut.contains("France facts — https://b.example/france"))

let responsesFixture = #"{"output_text":"Answer text","output":[{"type":"message","content":[{"type":"output_text","text":"Answer text","annotations":[{"type":"url_citation","url":"https://c.example","title":"C title"},{"type":"url_citation","url_citation":{"url":"https://d.example","title":"D title"}},{"type":"url_citation","url":"ftp://bad.example"}]}]}]}"#
let responsesParsed = WebSearchPolicy.parseOpenAIResponses(jsonData(responsesFixture))
eq("responses text", responsesParsed.text, "Answer text")
eq("responses sources filtered+deduped", responsesParsed.sources.map { $0.url }, ["https://c.example", "https://d.example"])
let responsesFallback = WebSearchPolicy.parseOpenAIResponses(jsonData(#"{"output":[{"type":"message","content":[{"type":"output_text","text":"Only output"}]}]}"#))
eq("responses fallback text", responsesFallback.text, "Only output")

let chatFixture = #"{"choices":[{"message":{"content":"Chat answer","annotations":[{"type":"url_citation","url_citation":{"url":"https://e.example","title":"E title"}}]}}]}"#
let chatParsed = WebSearchPolicy.parseOpenAIChat(jsonData(chatFixture))
eq("chat text", chatParsed.text, "Chat answer")
eq("chat annotation source", chatParsed.sources.map { $0.url }, ["https://e.example"])
let xaiFixture = #"{"choices":[{"message":{"content":"Grok answer"}}],"citations":["https://x.example/1",{"url":"https://x.example/2","title":"X two"},"not a url"]}"#
let xaiParsed = WebSearchPolicy.parseOpenAIChat(jsonData(xaiFixture))
eq("xai text", xaiParsed.text, "Grok answer")
eq("xai citations strings+objects", xaiParsed.sources.map { $0.url }, ["https://x.example/1", "https://x.example/2"])

let geminiFixture = #"{"candidates":[{"content":{"parts":[{"text":"hidden thought","thought":true},{"text":"Gemini answer"}]},"groundingMetadata":{"groundingChunks":[{"web":{"uri":"https://g.example/1","title":"G one"}},{"web":{"uri":"https://g.example/1","title":"dup"}}]}}]}"#
let geminiParsed = WebSearchPolicy.parseGemini(jsonData(geminiFixture))
eq("gemini skips thought text", geminiParsed.text, "Gemini answer")
eq("gemini grounding sources dedupe", geminiParsed.sources.map { $0.url }, ["https://g.example/1"])
let geminiWrapped = WebSearchPolicy.parseGemini(jsonData(#"{"response":{"candidates":[{"content":{"parts":[{"text":"Wrapped"}]}}]}}"#))
eq("gemini cloud-code envelope unwraps", geminiWrapped.text, "Wrapped")

eq("formatNative without sources is text only", WebSearchPolicy.formatNative(WebSearchPolicy.ParsedNative(text: " Plain ", sources: [])), "Plain")
eq("formatNative sources only", WebSearchPolicy.formatNative(WebSearchPolicy.ParsedNative(text: "", sources: [.init(title: "", url: "https://only.example")])), "Sources:\n1. https://only.example")
eq("parseNative dispatch anthropic", WebSearchPolicy.parseNative(jsonData(anthropicFixture), adapter: "anthropic").sources.count, 2)
eq("parseNative dispatch chat", WebSearchPolicy.parseNative(jsonData(chatFixture), adapter: "openaiChat").text, "Chat answer")
eq("parseNative unknown adapter is empty", WebSearchPolicy.parseNative(jsonData(chatFixture), adapter: "nope").text, "")

// MARK: 7. Independent APIs
let tavily = WebSearchPolicy.independentItems(jsonData(#"{"results":[{"title":"T title","url":"https://t.example","content":"T content"}]}"#), provider: "tavily")
let brave = WebSearchPolicy.independentItems(jsonData(#"{"web":{"results":[{"title":"B title","url":"https://b.example","description":"B desc"}]}}"#), provider: "brave")
let exa = WebSearchPolicy.independentItems(jsonData(#"{"results":[{"title":"E title","url":"https://e.example","text":"E text"}]}"#), provider: "exa")
eq("tavily items", tavily, [WebSearchPolicy.IndependentItem(title: "T title", url: "https://t.example", content: "T content")])
eq("brave items", brave, [WebSearchPolicy.IndependentItem(title: "B title", url: "https://b.example", content: "B desc")])
eq("exa items", exa, [WebSearchPolicy.IndependentItem(title: "E title", url: "https://e.example", content: "E text")])
eq("independent format", WebSearchPolicy.formatIndependent(tavily, count: 5), "1. T title\nhttps://t.example\nT content")
eq("independent unknown provider", WebSearchPolicy.independentItems(jsonData(#"{"results":[]}"#), provider: "other").count, 0)

// MARK: 8. Error detail + redaction
let errWithSecret = WebSearchPolicy.errorDetail(from: jsonData(#"{"error":{"message":"bad key sk-abcdef1234567890 and Bearer abcdefghijklmnop"}}"#), secrets: ["sk-abcdef1234567890"])
check("error message extracted+redacted", errWithSecret == "bad key [redacted] and [redacted]" || errWithSecret == "bad key [redacted] and Bearer [redacted]")
check("error detail message does not leak", !errWithSecret.contains("abcdef1234567890") && !errWithSecret.contains("abcdefghijklmnop"))
eq("error string form", WebSearchPolicy.errorDetail(from: jsonData(#"{"error":"boom"}"#)), "boom")
eq("detail string form", WebSearchPolicy.errorDetail(from: jsonData(#"{"detail":"not found"}"#)), "not found")
eq("plain body collapsed", WebSearchPolicy.errorDetail(from: jsonData("line one\n  line two\tend")), "line one line two end")
let longDetail = WebSearchPolicy.errorDetail(from: jsonData(String(repeating: "a", count: 400)))
check("error detail bounded", longDetail.count == 241 && longDetail.hasSuffix("…"))
eq("redact explicit secret", WebSearchPolicy.redact("token=my-secret-token", secrets: ["my-secret-token"]), "token=[redacted]")

print(failures == 0 ? "HARNESS_ALL_PASS" : "HARNESS_FAILURES \(failures)")
exit(failures == 0 ? 0 : 1)
"""##

let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("websearch-hardening-\(UUID().uuidString)")
try! FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
defer { try? FileManager.default.removeItem(at: tmp) }
let combined = tmp.appendingPathComponent("main.swift")
try! (policy + "\n" + harness).write(to: combined, atomically: true, encoding: .utf8)

let proc = Process()
proc.executableURL = URL(fileURLWithPath: "/usr/bin/env")
proc.arguments = ["swift", combined.path]
let pipe = Pipe()
proc.standardOutput = pipe
proc.standardError = pipe
do { try proc.run() } catch { print("could not launch swift: \(error)"); exit(1) }
let outData = pipe.fileHandleForReading.readDataToEndOfFile()
proc.waitUntilExit()
let out = String(decoding: outData, as: UTF8.self)
print(out)

var failures = 0
func check(_ label: String, _ ok: Bool) {
    if ok { print("PASS \(label)") } else { print("FAIL \(label)"); failures += 1 }
}

var harnessFailures = 0
var harnessPasses = 0
for line in out.split(separator: "\n") {
    if line.hasPrefix("FAIL ") || line.hasPrefix("FAIL:") { harnessFailures += 1 }
    if line.hasPrefix("PASS ") { harnessPasses += 1 }
}
check("harness compiled and ran (passes>40)", harnessPasses > 40)
check("harness reported no failures", harnessFailures == 0 && out.contains("HARNESS_ALL_PASS"))
_ = (harnessFailures, proc.terminationStatus)

// MARK: Source contracts (app-only pieces)
check("WebSearchPolicy is registered in the app target", pbx.contains("WebSearchPolicy.swift"))
check("WebSearchService uses the pure policy", service.contains("WebSearchPolicy.automaticAdapter(") && service.contains("WebSearchPolicy.parseNative(") && service.contains("WebSearchPolicy.openAIURL("))
check("native search follows provider-tagged NetworkSessionFactory", service.contains("NetworkSessionFactory.plain(tag: NetworkSessionFactory.tag(forProvider: instance.id))"))
check("independent search follows NetworkSessionFactory.plain()", service.contains("let session = NetworkSessionFactory.plain()"))
check("WebSearchService no longer uses URLSession.shared directly", !service.contains("URLSession.shared"))
check("search is cancellable via withTaskCancellationHandler", service.contains("withTaskCancellationHandler"))
check("manual OAuth token is read", service.contains("manualOAuthTokenAccount = \"manual-oauth-token\"") && service.contains("loadOAuthString(instanceId: instance.id, account: WebSearchSettings.manualOAuthTokenAccount)"))
check("Claude OAuth gets an explicit unsupported message", service.contains("Anthropic OAuth (Claude Code) sign-in does not support native Web Search"))
check("Codex OAuth gets an explicit unsupported message", service.contains("OpenAI OAuth (Codex) sign-in does not support native Web Search"))
check("Gemini OAuth gets an explicit unsupported message", service.contains("Gemini OAuth (Cloud Code Assist) sign-in does not support native Web Search"))
check("Copilot gets an explicit no-native-tool message", service.contains("GitHub Copilot sign-in does not provide a native Web Search tool"))
check("bogus anthropic-beta flag removed; beta header is only a conditional retry",
      !service.contains("setValue(\"web_search_20250305\", forHTTPHeaderField: \"anthropic-beta\")")
      && service.contains("\"type\": \"web_search_20250305\"")
      && service.contains("shouldRetryAnthropicWithWebSearchBeta(")
      && policy.contains("static let anthropicWebSearchBetaValue = \"web-search-2025-03-05\""))
check("gemini uses x-goog-api-key header", service.contains("request.setValue(credential.token, forHTTPHeaderField: \"x-goog-api-key\")"))
check("gemini avoids double v1beta via policy", service.contains("WebSearchPolicy.geminiGenerateURL(") && !service.contains("/v1beta/models/"))
check("azure api-key header path present", service.contains("request.setValue(credential.token, forHTTPHeaderField: \"api-key\")"))
check("openrouter web plugin body present", service.contains("body[\"plugins\"]") && service.contains("\"max_results\": count"))
check("xai live search body present", service.contains("body[\"search_parameters\"]") && service.contains("return_citations"))
check("distinct OpenRouter/xAI adapter aliases route through actual dialect bodies", service.contains("case \"openaiChat\", \"openRouter\", \"xAI\":") && policy.contains("case \"openRouter\", \"xAI\": return parseOpenAIChat(data)"))
check("per-provider disable gates availability and execution",
      service.contains("providerEnabledPrefix = \"webSearch.providerEnabled.\"")
      && service.contains("guard isProviderEnabled(providerId: instance.id) else { return false }")
      && service.contains("guard isAdapterUsable(override: override, instance: instance, modelId: entry.model.id) else {")
      && service.contains("if let unavailable = WebSearchSettings.candidateUnavailableReason(entry, store: store) {")
      && service.contains("if follow { return Result(output: \"Error: \\(unavailable)\", success: false) }"))
check("legacy missing provider preference follows automatic adapter", service.contains("automaticAdapterAvailable: defaultProviderEnabled(providerId: providerId)"))
check("custom UA applied only via supportsCustomUserAgent", service.contains("instance.supportsCustomUserAgent") && service.contains("effectiveCustomUserAgent"))
check("per-model custom headers applied", service.contains("WebSearchPolicy.filteredCustomHeaders(entry.overrides.customHeaders)"))
check("reasoning/thinking text is not required", service.contains("WebSearchPolicy.formatNative(parsed)"))
check("status prompt follows actual adapter availability", systemPrompt.contains("func webSearchStatusFragment(currentEntryId: String?)") && systemPrompt.contains("WebSearchSettings.isAvailable(currentEntryId: currentEntryId)"))
check("all three agent-loop call sites pass the active entry and refresh its cached status",
      agentLoop.components(separatedBy: "webSearchStatusFragment(currentEntryId: activeEntryId)").count - 1 == 3
      && !agentLoop.contains("webSearchStatusFragment(currentEntryId: resolveCurrentEntry()?.id)")
      && agentLoop.contains("var activeWebSearchStatus = webSearchStatusFragment(currentEntryId: activeEntryId)")
      && agentLoop.contains("activeWebSearchStatus = webSearchStatusFragment(currentEntryId: activeEntryId)")
      && agentLoop.contains("userSystemPrompt += activeWebSearchStatus"))
check("tool availability uses isAdapterUsable", service.contains("func isAdapterUsable(") && service.contains("isAdapterUsable(override: adapterOverride(providerId: instance.id)"))
check("old type-only automatic adapter removed", !service.contains("automaticAdapter(_ type: ProviderType)"))
check("UI footer mentions Network routing", settingsView.contains("Search API requests follow Settings › Network (Default Route)."))
check("UI has automatic adapter footer", settingsView.contains("Automatic only matches official provider endpoints and compatible sign-ins."))
check("UI status understands native adapters", settingsView.contains("private var statusText: String") && settingsView.contains("WebSearchSettings.anyNativeAdapterAvailable"))
check("CI runs WebSearchHardeningTests", workflow.contains("scripts/r17_run_standalone_tests.sh") && standaloneRunner.contains("WebSearchHardeningTests"))
check("R14 localization data exists", readRoot("scripts/r14_l10n_data.json").contains("No Search API key is set. Provider-native search adapters can still answer web_search."))

if let catalogData = try? Data(contentsOf: ios.appendingPathComponent("Localizable.xcstrings")),
   let catalog = (try? JSONSerialization.jsonObject(with: catalogData)) as? [String: Any],
   let strings = catalog["strings"] as? [String: Any] {
    let key = "Automatic only matches official provider endpoints and compatible sign-ins. For a relay or custom base URL, choose the protocol adapter explicitly, or Off."
    let entry = strings[key] as? [String: Any]
    let locs = entry?["localizations"] as? [String: Any]
    let hans = ((locs?["zh-Hans"] as? [String: Any])?["stringUnit"] as? [String: Any])?["value"] as? String ?? ""
    check("localization catalog has the new adapter footer with zh-Hans", !hans.isEmpty && hans.contains("自动"))
} else {
    check("localization catalog readable", false)
}

check("R14 xnet resolver retry is present", shellNet.contains("resolverRetryCount") && shellNet.contains("resolver retry"))

if failures > 0 || proc.terminationStatus != 0 {
    print("WebSearchHardeningTests FAILED (source failures=\(failures), harness status=\(proc.terminationStatus))")
    exit(1)
}
print("WebSearchHardeningTests passed")
