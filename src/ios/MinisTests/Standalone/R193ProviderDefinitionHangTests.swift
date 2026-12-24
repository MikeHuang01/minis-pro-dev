#!/usr/bin/env swift
// R19.3 hotfix regression: tapping "AI 服务商定义文件" on iOS 16.0.2 hung the
// main thread for 27 s and was SIGKILLed (crash-20261224-180505.log). The page
// used `.id(refreshId)` while `onAppear -> reload()` assigned a fresh UUID, so
// each onAppear created a new identity and scheduled another onAppear forever.
// Refresh must only update snapshots and keep view identity stable.
//
// R19.4 re-audit: the R19.3 device log (crash-20261224-214809.log) still hung
// after the identity loop was removed. `entries=83` there means 83 MODEL
// entries, not 83 provider instances (only 7 distinct [Provider] instanceIds),
// and the definition page had likely never installed a definition (D=0). This
// test therefore pins an empty-state-safe shape (no inline per-instance
// ForEach, no provider-store observation on the main page, no state writes when
// snapshots are unchanged, no identity/onAppear recursion) plus a separate
// searchable/paged association screen for D>0, rate-limited lifecycle
// diagnostics, and the PROV-SAFETY runtime contracts.
import Foundation

let ios = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
func read(_ rel: String) -> String {
    (try? String(contentsOf: ios.appendingPathComponent(rel), encoding: .utf8)) ?? ""
}
func code(_ text: String) -> String {
    text.components(separatedBy: "\n")
        .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }
        .joined(separator: "\n")
}
func section(_ text: String, from start: String, to end: String) -> String {
    guard let s = text.range(of: start),
          let e = text.range(of: end, range: s.upperBound..<text.endIndex) else { return "" }
    return String(text[s.lowerBound..<e.lowerBound])
}
var failures = 0
func check(_ label: String, _ ok: Bool) {
    if ok { print("PASS \(label)") } else { print("FAIL \(label)"); failures += 1 }
}

let view = code(read("Views/Providers/ProviderDefinitionViews.swift"))
let providersView = code(read("Views/Providers/ProviderInstancesView.swift"))
let runtime = code(read("Providers/ProviderDefinitionRuntime.swift"))
let mainView = section(view, from: "struct ProviderDefinitionViews: View", to: "private struct ProviderDefinitionAssociationsView")
let installBlock = section(runtime, from: "func install(", to: "private static func jsStringLiteral")
let prepareBlock = section(runtime, from: "func prepare(_ request:", to: "private func apply(")
let applyBlock = section(runtime, from: "private func apply(", to: "static func isSensitiveHeaderName")

check("definition page has no identity churn in its refresh path",
      !view.contains(".id(refreshId)") && !view.contains("refreshId = UUID()"))
check("main page still refreshes on appear via one memory snapshot",
      view.contains("let counts = reload()")
      && view.contains("let snapshot = ProviderDefinitionRuntime.shared.snapshot()")
      && view.contains("definitions = snapshot.definitions")
      && view.contains("entries = snapshot.entries"))
check("refresh is idempotent: unchanged empty snapshots do not invalidate state",
      view.contains("if definitions != snapshot.definitions { definitions = snapshot.definitions }")
      && view.contains("if entries != snapshot.entries { entries = snapshot.entries }")
      && !view.contains("reload(); reload()") && !view.contains("onChange(of: definitions)"))
check("main page does not observe ProviderConfigStore or expand instances inline",
      !mainView.isEmpty && !mainView.contains("@ObservedObject")
      && !mainView.contains("ForEach(providers.instances)")
      && mainView.contains("ProviderDefinitionAssociationsView(definitionId: definition.id)"))
check("association manager is separate, searchable and paged",
      view.contains("private struct ProviderDefinitionAssociationsView")
      && view.contains("localizedCaseInsensitiveContains")
      && view.contains("Array(filtered.prefix(visibleLimit))")
      && view.contains("Array(definitions.prefix(visibleDefinitionLimit))")
      && view.contains("Array(entries.prefix(visibleEntryLimit))"))
check("lifecycle diagnostics are rate-limited milestone logs, never per-body",
      view.contains("enum ProviderDefinitionDiagnostics")
      && view.contains("minimumInterval")
      && view.contains("ProviderDefinitionDiagnostics.log(\"definition.init\"")
      && view.contains("ProviderDefinitionDiagnostics.log(\"definition.appear\"")
      && providersView.contains("ProviderDefinitionDiagnostics.log(\"providersList.appear\"")
      && !providersView.contains("NSLog("))
check("runtime reads are lock-guarded memory snapshots, not queue.sync waits",
      runtime.contains("private let lock = NSLock()")
      && runtime.contains("func snapshot() -> (definitions: [Definition], entries: [Entry])")
      && !runtime.contains("queue.sync")
      && runtime.contains("saveQueue.async"))
check("mutations update memory under the lock and schedule off-thread saves",
      runtime.contains("private func scheduleSaveLocked()")
      && runtime.contains("func setAssociated(")
      && runtime.contains("func setDefinitionEnabled(")
      && runtime.contains("func setLogging(")
      && runtime.contains("scheduleSaveLocked()"))
check("install syntax check compiles a function body without executing top-level code",
      installBlock.contains("new Function(\\(Self.jsStringLiteral(source)))")
      && !installBlock.contains("evaluateScript(source)")
      && installBlock.contains("throw NSError(domain: \"ProviderDefinition\", code: 1")
      && runtime.contains("private static func jsStringLiteral(_ source: String) -> String"))
check("multiple enabled definitions run as an ordered request chain",
      prepareBlock.contains("state.definitions.filter { $0.enabled && $0.providerIds.contains(providerId) }")
      && prepareBlock.contains("for definition in activeDefinitions")
      && prepareBlock.contains("try apply(definition, to: current")
      && prepareBlock.contains("current = next")
      && !prepareBlock.contains("state.definitions.first(where:"))
check("any stage throwing aborts the chain instead of silently bypassing",
      applyBlock.contains("fn.call(withArguments: [input])")
      && applyBlock.contains("throw NSError(domain: \"ProviderDefinition\", code: 4")
      && applyBlock.contains("throw NSError(domain: \"ProviderDefinition\", code: 5"))
check("JS executes outside the state lock",
      applyBlock.contains("let context = JSContext()!")
      && applyBlock.contains("let result = fn.call(withArguments: [input])")
      && applyBlock.contains("lock.lock(); defer { lock.unlock() }")
      && !applyBlock.contains("lock.lock(); defer { lock.unlock() }\n        let context = JSContext()!"))
check("log redaction covers token/secret headers and sensitive URL query values",
      runtime.contains("static func isSensitiveHeaderName")
      && runtime.contains("\"token\", \"secret\", \"password\"")
      && runtime.contains("static func isSensitiveQueryName")
      && runtime.contains("func addSensitiveQueryValues(from url: URL)")
      && runtime.contains("redactSensitiveQueryParameters(in: result)"))
check("one invocation's console capture is bounded (64 messages / 8000 chars)",
      runtime.contains("let consoleMessageLimit = 64")
      && runtime.contains("let consoleCharacterLimit = 8_000")
      && runtime.contains("let consoleLineLimit = 500"))
check("provider list still exposes the definition entry and detail callers keep the runtime API",
      providersView.contains("ProviderDefinitionViews")
      && code(read("Views/Providers/ProviderInstanceDetailView.swift")).contains("runtime.isLogging(providerId:")
      && code(read("Views/Providers/ProviderInstanceDetailView.swift")).contains("runtime.setLogging(providerId:")
      && code(read("Providers/OpenAI/OpenAIProvider.swift")).contains("ProviderDefinitionRuntime.shared.prepare(request, providerId:")
      && code(read("Providers/Gemini/GeminiProvider.swift")).contains("ProviderDefinitionRuntime.shared.prepare(request, providerId:")
      && code(read("Providers/Anthropic/OAuthHTTPClient.swift")).contains("ProviderDefinitionRuntime.shared.prepare("))

if failures > 0 {
    print("R193ProviderDefinitionHangTests FAILED (\(failures))")
    exit(1)
}
print("R193ProviderDefinitionHangTests passed")
