#!/usr/bin/env swift
// R19.7 provider-detail Web Search and definition-picker source contracts.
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

let detail = readIOS("Views/Providers/ProviderInstanceDetailView.swift")
let service = readIOS("Agent/WebSearch/WebSearchService.swift")
let policy = readIOS("Agent/WebSearch/WebSearchPolicy.swift")
let native = detail.range(of: "private func providerWebSearchSection(")
    .flatMap { start in detail.range(of: "// MARK: - Credential Section", range: start.lowerBound..<detail.endIndex).map { String(detail[start.lowerBound..<$0.lowerBound]) } } ?? ""
let definitions = detail.range(of: "private func providerDefinitionSection(")
    .flatMap { start in detail.range(of: "private func providerWebSearchSection(", range: start.lowerBound..<detail.endIndex).map { String(detail[start.lowerBound..<$0.lowerBound]) } } ?? ""
let timeout = detail.range(of: "private func responseIdleTimeoutSection(")
    .flatMap { start in detail.range(of: "/// Out-of-range or non-numeric input", range: start.lowerBound..<detail.endIndex).map { String(detail[start.lowerBound..<$0.lowerBound]) } } ?? ""
func pickerSource(in source: String, label: String) -> String {
    guard let start = source.range(of: "Text(AppLocalized(\"\(label)\"))"),
          let picker = source.range(of: "Picker(selection: Binding(", range: source.startIndex..<start.lowerBound),
          let end = source.range(of: ".foregroundStyle(.secondary)", range: start.upperBound..<source.endIndex) else { return "" }
    return String(source[picker.lowerBound..<end.upperBound])
}
let definitionPicker = pickerSource(in: definitions, label: "Definition File")
let searchAdapterPicker = pickerSource(in: native, label: "Search Adapter")
let timeoutPicker = pickerSource(in: timeout, label: "Response idle timeout")

check("provider detail hosts Web Search section before custom User-Agent",
      detail.contains("providerWebSearchSection(instance)") && detail.range(of: "providerWebSearchSection(instance)")!.lowerBound < detail.range(of: "customUserAgentSection(instance)")!.lowerBound)
check("provider Web Search toggle and adapter picker persist per-instance choices",
      native.contains("WebSearchSettings.setProviderEnabled(value, providerId: instance.id)")
      && native.contains("WebSearchSettings.overridePrefix + instance.id")
      && native.contains("Text(\"OpenRouter (web plugin)\").tag(\"openRouter\")")
      && native.contains("Text(\"xAI (web_search)\").tag(\"xAI\")"))
check("dynamic automatic none/available status follows effective adapter",
       native.contains("Automatic (none)") && native.contains("Automatic — available adapter: %@")
       && native.contains("WebSearchSettings.isAdapterRoutable(override: override")
       && native.contains("webSearchStatus(instance: instance, adapter: adapter")
       && native.contains("private func webSearchStatus(instance: ProviderInstance, adapter: String")
       && native.contains("get: { enabled && adapterAvailable }")
       && native.contains(".disabled(!adapterAvailable)"))
check("automatic-none guidance is scoped to this protocol, endpoint and sign-in",
       native.contains("Automatic found no search adapter for this provider protocol, API address and sign-in.")
       && native.contains("case .openAIResponses where instance.credentialType == .oauth && instance.effectiveCustomBaseURL == nil:")
       && native.contains("direct OpenAI Responses endpoint with Codex sign-in")
       && native.contains("case .anthropic where instance.credentialType == .oauth && !WebSearchService.hasManualOAuthToken(instance: instance):")
       && native.contains("Claude subscription sign-in cannot use Anthropic web search here")
       && native.contains("an Anthropic API key or a compatible custom endpoint may change the result.")
       && native.contains("case .openAIResponses, .anthropic, .gemini, .openAI, .openRouter, .xAI:")
       && native.contains("recognized official API address and supported sign-in")
       && !native.contains("Claude providers do not support web search"))
check("provider section says a custom API address is checked separately from label",
       native.contains("a custom address is checked separately from the provider label."))
check("automatic restores discovery instead of persisting a stale availability result",
      native.contains("removeObject(forKey: WebSearchSettings.providerEnabledPrefix + instance.id)")
      && !native.contains("setProviderEnabled(WebSearchSettings.defaultProviderEnabled"))
check("search status appears as a footer, not as a third settings row",
      native.contains("} footer: {") && native.contains("Text(webSearchStatus(instance: instance,")
      && native.range(of: "} footer: {")!.lowerBound < native.range(of: "Text(webSearchStatus(")!.lowerBound)
check("global Agent Tools switch remains separate",
      native.contains("The Agent Tools Web Search switch is still the global tool switch."))
check("no forced provider Web Search section identity reset",
      !native.contains(".id(webSearchRefresh)") && native.contains("let _ = webSearchRefresh"))
check("definition picker is single-select and disassociates previous definitions",
      definitions.contains("Text(AppLocalized(\"None\")).tag(\"\")")
      && definitions.contains("runtime.setAssociated(definition.id, providerId: instance.id, associated: false)")
      && definitions.contains("runtime.setAssociated(selectedId, providerId: instance.id, associated: true)")
      && definitions.contains("ProviderConfigStore.shared.syncDefinitionModels()")
      && definitions.contains("definitionRefresh.toggle()"))
check("no unbound logging rows unless diagnostic switches need turning off",
      definitions.contains("if associated != nil || runtime.isLogging(providerId: instance.id) || runtime.isTracing(providerId: instance.id)")
      && definitions.contains("else if definitions.isEmpty"))
check("provider detail no longer adds a definition-manager action",
       !detail.contains("Manage Definition Files")
       && !detail.contains("showDefinitionManager")
       && detail.contains("providerDefinitionSection(instance)"))
check("definition section retains the native row and settings footer layout",
       definitions.contains("Picker(selection: Binding(")
       && definitions.contains("Text(AppLocalized(\"Definition File\")).foregroundStyle(.primary)")
       && definitions.contains("Choose a definition file to link it to this provider."))
check("response idle timeout covers Chat Completions and Responses but excludes direct Codex OAuth",
       detail.contains("if (instance.providerType == .openAI || instance.providerType == .openAIResponses)\n                && !(instance.credentialType == .oauth && instance.effectiveCustomBaseURL == nil) {\n                responseIdleTimeoutSection(instance)"))
check("API-key Responses with a custom base URL keeps the same idle timeout setting",
       detail.contains("instance.providerType == .openAIResponses")
       && detail.contains("instance.effectiveCustomBaseURL == nil"))
check("response idle timeout reads and writes the existing per-instance setting",
       timeout.contains("ResponseIdleTimeoutSetting.seconds(forInstanceId: instance.id)")
       && timeout.contains("ResponseIdleTimeoutSetting.set(picked, forInstanceId: instance.id)"))
check("definition and search adapter selected values stay secondary without disabling pickers",
       !definitionPicker.isEmpty
       && definitionPicker.contains(".tint(Color(UIColor.secondaryLabel))")
       && definitionPicker.contains("Text(AppLocalized(\"Definition File\")).foregroundStyle(.primary)")
       && !definitionPicker.contains(".disabled(")
       && !searchAdapterPicker.isEmpty
       && searchAdapterPicker.contains(".tint(Color(UIColor.secondaryLabel))")
       && searchAdapterPicker.contains("Text(AppLocalized(\"Search Adapter\")).foregroundStyle(.primary)")
       && !searchAdapterPicker.contains(".disabled("))
check("response idle timeout keeps native group header and secondary value tint",
       timeoutPicker.contains("Text(AppLocalized(\"Response idle timeout\")).foregroundStyle(.primary)")
       && timeoutPicker.contains(".tint(Color(UIColor.secondaryLabel))")
       && !timeoutPicker.contains(".disabled(")
       && detail.contains("} header: {\n            Text(AppLocalized(\"Response idle timeout\"))"))
let manager = readIOS("Views/Providers/ProviderDefinitionViews.swift")
let availability = service.components(separatedBy: "enum WebSearchService {").first ?? ""
check("detail readiness and native requests share the full endpoint mismatch policy",
      availability.contains("WebSearchPolicy.nativeAdapterMismatchMessage(adapter: adapter")
      && !availability.contains("WebSearchPolicy.explicitAdapterMismatchMessage(")
      && service.components(separatedBy: "WebSearchPolicy.nativeAdapterMismatchMessage(adapter: adapter").count == 3
      && policy.contains("return explicitAdapterMismatchMessage(adapter: adapter"))
check("master switch syncs model visibility, help outside switch row",
      manager.contains(".onChange(of: enabled) { _ in\n                        ProviderConfigStore.shared.syncDefinitionModels()")
      && manager.contains("} footer: {\n                Text(AppLocalized(\"When off, definition files below"))
check("definition logger and tracer controls remain wired",
      definitions.contains("runtime.isLogging(providerId: instance.id)")
      && definitions.contains("runtime.isTracing(providerId: instance.id)")
      && definitions.contains("setLogging(providerId: instance.id, logs: $0)")
      && definitions.contains("setLogging(providerId: instance.id, trace: $0)"))
check("native adapter availability excludes independent Search API adapters",
      service.contains("guard WebSearchPolicy.nativeAdapters.contains(resolved) else { return false }"))
check("per-provider explicit false gates availability and search",
      service.contains("webSearch.providerEnabled.") && service.contains("provider web search disabled")
      && policy.contains("explicitValue ?? automaticAdapterAvailable"))

if failures > 0 { exit(1) }
print("R197ProviderWebSearchTests passed")
