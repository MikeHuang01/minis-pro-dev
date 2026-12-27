#!/usr/bin/env swift
// R16 Web Search low-risk hardening source contracts.
// This standalone check deliberately inspects source only: app-bound request
// construction and Keychain readiness cannot be exercised by the policy harness.
import Foundation

let ios = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
func readIOS(_ rel: String) -> String {
    (try? String(contentsOf: ios.appendingPathComponent(rel), encoding: .utf8)) ?? ""
}

var failures = 0
func check(_ label: String, _ ok: Bool) {
    if ok { print("PASS \(label)") } else { print("FAIL \(label)"); failures += 1 }
}

let service = readIOS("Agent/WebSearch/WebSearchService.swift")
let tools = readIOS("Agent/Chat/AIChatViewModel+ToolDefinitions.swift")
let settings = readIOS("Views/Settings/ToolsSettingsView.swift")
let r15Tests = readIOS("MinisTests/Standalone/R15UIFixesTests.swift")
let r14Tests = readIOS("MinisTests/Standalone/WebSearchHardeningTests.swift")

// Restrict request-auth contracts to buildNativeRequest's Anthropic body so
// unrelated Gemini/OpenAI header behavior remains intentionally untouched.
let bodyStart = service.range(of: "var body: [String: Any] = [:]")
let anthropicBodyStart = bodyStart.flatMap { service.range(of: "case \"anthropic\":", range: $0.upperBound..<service.endIndex) }
let anthropicBodyEnd = anthropicBodyStart.flatMap { service.range(of: "case \"openaiResponses\":", range: $0.upperBound..<service.endIndex) }
let anthropicBody = anthropicBodyStart.flatMap { start in
    anthropicBodyEnd.map { String(service[start.lowerBound..<$0.lowerBound]) }
} ?? ""
let apiKeyStart = anthropicBody.range(of: "case .apiKey:")
let manualTokenStart = apiKeyStart.flatMap { anthropicBody.range(of: "case .manualToken:", range: $0.upperBound..<anthropicBody.endIndex) }
let apiKeyBranch = apiKeyStart.flatMap { start in
    manualTokenStart.map { String(anthropicBody[start.lowerBound..<$0.lowerBound]) }
} ?? ""
let manualTokenBranch = manualTokenStart.flatMap { start in
    anthropicBody.range(of: "case .oauthSignIn:", range: start.upperBound..<anthropicBody.endIndex)
        .map { String(anthropicBody[start.lowerBound..<$0.lowerBound]) }
} ?? ""
let apiKeyGuard = apiKeyBranch.range(of: "if !credential.token.isEmpty")
let apiKeyHeader = apiKeyBranch.range(of: "request.setValue(credential.token, forHTTPHeaderField: \"x-api-key\")")
check("Anthropic API-key branch guards non-empty token before x-api-key",
      apiKeyGuard != nil && apiKeyHeader != nil
      && apiKeyGuard!.lowerBound < apiKeyHeader!.lowerBound)
check("Anthropic manual token keeps both auth headers",
      manualTokenBranch.contains("request.setValue(credential.token, forHTTPHeaderField: \"x-api-key\")")
      && manualTokenBranch.contains("request.setValue(\"Bearer \\(credential.token)\", forHTTPHeaderField: \"Authorization\")"))
check("Anthropic version header remains unchanged",
      anthropicBody.contains("request.setValue(\"2023-06-01\", forHTTPHeaderField: \"anthropic-version\")"))

check("Anthropic max_uses follows clamped requested count",
      service.contains("\"max_uses\": count") && !service.contains("\"max_uses\": 3"))
check("max_results is clamped through the pure policy helper",
      service.contains("let count = WebSearchPolicy.clampedResultCount(rawCount)")
      && !service.contains("let count = min(10, max(1, rawCount))"))
check("web_search schema explains provider-native adapters may return fewer",
      tools.contains("provider-native adapters may return fewer"))

// Restrict the body-dialect contracts to buildNativeRequest's adapter switch so
// unrelated URL-building code cannot satisfy them by accident.
let bodyDeclaration = service.range(of: "var body: [String: Any] = [:]")
let responsesSwitchStart = bodyDeclaration.flatMap { service.range(of: "case \"openaiResponses\":", range: $0.upperBound..<service.endIndex) }
  let chatSwitchStart = responsesSwitchStart.flatMap { service.range(of: "case \"openaiChat\", \"openRouter\", \"xAI\":", range: $0.upperBound..<service.endIndex) }
let chatSwitchEnd = chatSwitchStart.flatMap { service.range(of: "case \"gemini\":", range: $0.upperBound..<service.endIndex) }
let geminiSwitchEnd = chatSwitchEnd.flatMap { service.range(of: "default:", range: $0.upperBound..<service.endIndex) }
let responsesSwitchBody = responsesSwitchStart.flatMap { start in
    chatSwitchStart.map { String(service[start.lowerBound..<$0.lowerBound]) }
} ?? ""
let chatSwitchBody = chatSwitchStart.flatMap { start in
    chatSwitchEnd.map { String(service[start.lowerBound..<$0.lowerBound]) }
} ?? ""
let geminiSwitchBody = chatSwitchEnd.flatMap { start in
    geminiSwitchEnd.map { String(service[start.lowerBound..<$0.lowerBound]) }
} ?? ""
check("Responses body keeps its native tool and does not fake a count field",
      responsesSwitchBody.contains("\"tools\": [[\"type\": \"web_search\"]]")
      && !responsesSwitchBody.contains("max_results")
      && !responsesSwitchBody.contains("max_uses"))
check("Gemini body keeps googleSearch and does not fake a count field",
      geminiSwitchBody.contains("\"googleSearch\": [:]")
      && !geminiSwitchBody.contains("max_results")
      && !geminiSwitchBody.contains("max_uses"))
check("OpenAI Chat keeps provider-specific count fields (OpenRouter only)",
      chatSwitchBody.contains("\"plugins\"")
      && chatSwitchBody.contains("\"max_results\": count")
      && chatSwitchBody.contains("body[\"search_parameters\"]")
      && chatSwitchBody.contains("body[\"web_search_options\"]"))
check("Anthropic body maps count only to max_uses",
      anthropicBody.contains("\"max_uses\": count") && !anthropicBody.contains("max_results"))
check("Independent Search APIs keep the clamped count",
      service.contains("\"api_key\": key, \"query\": query, \"max_results\": count")
      && service.contains("URLQueryItem(name: \"count\", value: String(count))")
      && service.contains("\"numResults\": count"))

// Anthropic beta fallback: only one conditional retry, with a merged header;
// the normal request and the final error path stay intact.
let nativeSearchStart = service.range(of: "private static func searchNative(")
let nativeSearchEnd = nativeSearchStart.flatMap { service.range(of: "/// Credential resolution mirrors", range: $0.upperBound..<service.endIndex) }
let nativeSearchBody = nativeSearchStart.flatMap { start in
    nativeSearchEnd.map { String(service[start.lowerBound..<$0.lowerBound]) }
} ?? ""
check("Anthropic beta retry is gated by adapter and the pure classifier",
      nativeSearchBody.contains("if adapter == \"anthropic\",")
      && nativeSearchBody.contains("WebSearchPolicy.shouldRetryAnthropicWithWebSearchBeta(statusCode: http.statusCode, body: data)"))
check("Anthropic beta retry sends the merged beta header on the retry request only",
      nativeSearchBody.contains("var retryRequest = prepared.request")
      && nativeSearchBody.contains("WebSearchPolicy.anthropicBetaHeaderValue(existing: existingBeta)")
      && nativeSearchBody.contains("forHTTPHeaderField: WebSearchPolicy.anthropicBetaHeaderName"))
let nativeSearchCode = nativeSearchBody.components(separatedBy: "\n")
    .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }
    .joined(separator: "\n")
check("Anthropic beta retry performs exactly one retry request and no loop",
      nativeSearchBody.components(separatedBy: "perform(retryRequest, session: session)").count - 1 == 1
      && !nativeSearchCode.contains("while "))
check("Anthropic normal request body carries no anthropic-beta header",
      !anthropicBody.contains("WebSearchPolicy.anthropicBetaHeaderName")
      && !anthropicBody.contains("forHTTPHeaderField: \"anthropic-beta\"")
      && !anthropicBody.contains("setValue(\"web-search-2025-03-05\""))
check("Final HTTP status after any retry keeps bounded secret-redacted detail",
      nativeSearchBody.contains("WebSearchPolicy.errorDetail(from: data, secrets: prepared.secrets)")
      && nativeSearchBody.contains("return .failure(\"Error: \\(adapter) Web Search returned HTTP \\(http.statusCode)\\(suffix).\")"))
check("Anthropic retry preserves the first error detail if the retry body is empty",
      nativeSearchBody.contains("firstErrorDetail = WebSearchPolicy.errorDetail(from: data, secrets: prepared.secrets)")
      && nativeSearchBody.contains("let detail = retryDetail.isEmpty ? (firstErrorDetail ?? \"\") : retryDetail"))
check("Anthropic retry propagates cancellation and keeps the first rejection on transport failure",
      nativeSearchBody.contains("} catch is CancellationError {\n                    throw CancellationError()")
      && nativeSearchBody.contains("catch let retryError as URLError where retryError.code == .cancelled")
      && nativeSearchBody.contains("throw retryError")
      && nativeSearchBody.contains("A transport failure on the single retry must not hide the"))
check("Retry keeps cancellable perform and provider-tagged session",
      nativeSearchBody.contains("perform(retryRequest, session: session)")
      && nativeSearchBody.contains("NetworkSessionFactory.plain(tag: NetworkSessionFactory.tag(forProvider: instance.id))"))

// Official host / adapter mismatch is checked before any credential lookup or
// network request; failed candidates still go through the normal errors path.
let buildStart = service.range(of: "private static func buildNativeRequest(")
let buildEnd = buildStart.flatMap { service.range(of: "// MARK: - Independent Search APIs", range: $0.upperBound..<service.endIndex) }
let buildBody = buildStart.flatMap { start in
    buildEnd.map { String(service[start.lowerBound..<$0.lowerBound]) }
} ?? ""
let mismatchPos = buildBody.range(of: "WebSearchPolicy.nativeAdapterMismatchMessage(adapter: adapter")
let credentialPos = buildBody.range(of: "let credential = try await resolveCredential(instance: instance, providerType: providerType)")
check("Native request checks official-host mismatch before credential resolution",
      mismatchPos != nil && credentialPos != nil && mismatchPos!.lowerBound < credentialPos!.lowerBound
      && buildBody.contains("throw NativeSearchError(message: mismatch)"))
check("Search loop records failed native mismatch results and continues to the next candidate",
      service.components(separatedBy: "errors.append(message)").count - 1 == 4
      && !service.contains("errors.append(result.output)")
      && service.contains("return Result(output: \"Error: all Web Search sources failed. \" + errors.joined(separator: \" | \"), success: false)"))

let usabilityStart = service.range(of: "static func adapterUsableWithoutProviderGate(")
let usabilityEnd = usabilityStart.flatMap { service.range(of: "    enum Provider:", range: $0.upperBound..<service.endIndex) }
let usabilityBody = usabilityStart.flatMap { start in
    usabilityEnd.map { String(service[start.lowerBound..<$0.lowerBound]) }
} ?? ""
check("OpenRouter readiness checks stored key and empty-key allowance inside isAdapterUsable",
      usabilityBody.contains("instance.providerType == .openRouter")
      && usabilityBody.contains("ProviderKeychainHelper.loadAPIKey(instanceId: instance.id)")
      && usabilityBody.contains("!instance.allowsEmptyAPIKey"))
let openRouterGuardPos = usabilityBody.range(of: "instance.providerType == .openRouter")
let usableReturnPos = usabilityBody.range(of: "return true")
check("OpenRouter key check runs before the usable-true return",
      openRouterGuardPos != nil && usableReturnPos != nil && openRouterGuardPos!.lowerBound < usableReturnPos!.lowerBound)

let credentialStart = service.range(of: "private static func resolveCredential(")
let credentialEnd = credentialStart.flatMap { service.range(of: "private static func applyOpenAIAuth(", range: $0.upperBound..<service.endIndex) }
let credentialBody = credentialStart.flatMap { start in
    credentialEnd.map { String(service[start.lowerBound..<$0.lowerBound]) }
} ?? ""
check("Empty API key allowance semantics stay intact in credential resolution",
      credentialBody.contains("if let key = ProviderKeychainHelper.loadAPIKey(instanceId: instance.id), !key.isEmpty")
      && credentialBody.contains("if instance.allowsEmptyAPIKey { return NativeCredential(token: \"\", kind: .apiKey) }")
      && credentialBody.contains("if key.isEmpty && !instance.allowsEmptyAPIKey")
      && credentialBody.contains("throw NativeSearchError(message: \"provider API key is unavailable.\")"))
check("OpenAI-compatible empty token still omits the Bearer header",
      service.contains("} else if !credential.token.isEmpty {\n            request.setValue(\"Bearer \\(credential.token)\", forHTTPHeaderField: \"Authorization\")"))

// Settings page: Keychain-backed values are @State snapshots refreshed on
// appear and after an explicit save; body rendering never touches Keychain.
let viewStart = settings.range(of: "struct WebSearchSettingsView: View {")
let viewEnd = viewStart.flatMap { settings.range(of: "enum RuntimeEnvironmentDestination", range: $0.upperBound..<settings.endIndex) }
let webSearchSettingsView = viewStart.flatMap { start in
    viewEnd.map { String(settings[start.lowerBound..<$0.lowerBound]) }
} ?? ""
let viewBodyStart = webSearchSettingsView.range(of: "var body: some View {")
let appearStart = viewBodyStart.flatMap { webSearchSettingsView.range(of: ".onAppear {", range: $0.upperBound..<webSearchSettingsView.endIndex) }
let viewBodySource = viewBodyStart.flatMap { start in
    appearStart.map { String(webSearchSettingsView[start.lowerBound..<$0.lowerBound]) }
} ?? ""
check("Settings view snapshots store and Keychain-backed credentials on appear",
      webSearchSettingsView.contains("private func refreshSnapshot()")
      && webSearchSettingsView.contains("groups = store.config.modelGroups")
      && webSearchSettingsView.contains("instances = store.config.instances")
      && webSearchSettingsView.contains("apiKey = WebSearchSettings.apiKey")
      && webSearchSettingsView.contains("nativeAdapterAvailable = WebSearchSettings.anyNativeAdapterAvailable")
      && webSearchSettingsView.contains(".onAppear {\n            refreshSnapshot()\n        }"))
check("Settings view body does not read Keychain, provider store, or computed availability",
      !viewBodySource.isEmpty
      && !viewBodySource.contains("WebSearchSettings.apiKey")
      && !viewBodySource.contains("WebSearchSettings.isConfigured")
      && !viewBodySource.contains("WebSearchSettings.anyNativeAdapterAvailable")
      && !viewBodySource.contains("ProviderKeychainHelper")
      && !viewBodySource.contains("ProviderConfigStore.shared"))
check("Settings view normalizes the saved key and refreshes its credential snapshot",
      viewBodySource.contains("let trimmed = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)")
      && viewBodySource.contains("WebSearchSettings.saveAPIKey(trimmed)")
      && viewBodySource.contains("refreshCredentialSnapshot()")
      && viewBodySource.contains("onSourceChange?()")
      && webSearchSettingsView.contains("groups = store.config.modelGroups")
      && webSearchSettingsView.contains("sourceStatus = WebSearchSettings.resolveSourceAvailability(currentEntryId: nil, store: store)")
      && webSearchSettingsView.contains("private func refreshCredentialSnapshot() {\n        apiKey = WebSearchSettings.apiKey\n        nativeAdapterAvailable = WebSearchSettings.anyNativeAdapterAvailable\n        sourceStatus = WebSearchSettings.resolveSourceAvailability(currentEntryId: nil)\n    }"))
let overridePickerStart = viewBodySource.range(of: "Section(header: Text(AppLocalized(\"Provider Adapter Overrides\"))")
let overridePickerBody = overridePickerStart.map { String(viewBodySource[$0.lowerBound...]) } ?? ""
check("Adapter override goes through the revisioned settings API and refreshes the availability snapshot",
      overridePickerBody.contains("set: { newValue in")
      && overridePickerBody.contains("WebSearchSettings.setAdapterOverride(newValue, providerId: instance.id)")
      && !overridePickerBody.contains("UserDefaults.standard.set(newValue, forKey: WebSearchSettings.overridePrefix + instance.id)")
      && overridePickerBody.contains("refreshCredentialSnapshot()")
      && overridePickerBody.contains("onSourceChange?()"))

check("renamed anyNativeAdapterAvailable property and call sites exist",
      service.contains("static var anyNativeAdapterAvailable: Bool")
      && settings.contains("nativeAdapterAvailable = WebSearchSettings.anyNativeAdapterAvailable")
      && r14Tests.contains("WebSearchSettings.anyNativeAdapterAvailable")
      && r15Tests.contains("nativeAdapterAvailable = WebSearchSettings.anyNativeAdapterAvailable"))

// Search every other iOS Swift source for old qualified call sites. The
// deprecated compatibility declaration itself is unqualified and remains OK.
let oldCall = "WebSearchSettings.currentModelHas" + "Adapter"
let selfURL = URL(fileURLWithPath: #filePath).standardizedFileURL
var staleCallSites: [String] = []
if let enumerator = FileManager.default.enumerator(at: ios, includingPropertiesForKeys: nil) {
    for case let url as URL in enumerator where url.pathExtension == "swift" {
        if url.standardizedFileURL == selfURL { continue }
        let source = (try? String(contentsOf: url, encoding: .utf8)) ?? ""
        if source.contains(oldCall) { staleCallSites.append(url.lastPathComponent) }
    }
}
check("no stale qualified currentModelHasAdapter call sites outside compatibility alias",
      staleCallSites.isEmpty)

if failures > 0 {
    print("WebSearchR16HardeningTests FAILED (\(failures))")
    exit(1)
}
print("WebSearchR16HardeningTests passed")
