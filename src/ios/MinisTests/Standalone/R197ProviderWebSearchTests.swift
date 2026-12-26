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
      && native.contains("WebSearchSettings.isAdapterUsable"))
check("global Agent Tools switch remains separate",
      native.contains("The Agent Tools Web Search switch is still the global tool switch."))
check("no forced provider Web Search section identity reset",
      !native.contains(".id(webSearchRefresh)") && native.contains("let _ = webSearchRefresh"))
check("definition picker is single-select and disassociates previous definitions",
      definitions.contains("Text(AppLocalized(\"None\")).tag(\"\")")
      && definitions.contains("runtime.setAssociated(definition.id, providerId: instance.id, associated: false)")
      && definitions.contains("runtime.setAssociated(selectedId, providerId: instance.id, associated: true)"))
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
