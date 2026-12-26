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
      && native.contains("get: { enabled && adapterAvailable }")
      && native.contains(".disabled(!adapterAvailable)"))
check("automatic restores discovery instead of persisting a stale availability result",
      native.contains("removeObject(forKey: WebSearchSettings.providerEnabledPrefix + instance.id)")
      && !native.contains("setProviderEnabled(WebSearchSettings.defaultProviderEnabled"))
check("search status appears as a footer, not as a third settings row",
      native.contains("} footer: {") && native.contains("Text(webSearchStatus(")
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
check("definition management remains available outside the settings navigation stack",
      definitions.contains("showDefinitionManager = true")
      && detail.contains(".sheet(isPresented: $showDefinitionManager, onDismiss: { definitionRefresh.toggle() })")
      && detail.contains("ProviderDefinitionViews()"))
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
