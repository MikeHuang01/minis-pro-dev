#!/usr/bin/env swift
// R19.3 hotfix regression: tapping "AI 服务商定义文件" on iOS 16.0.2 hung the
// main thread for 27 s and was SIGKILLed (crash-20261224-180505.log). The page
// used `.id(refreshId)` while `onAppear -> reload()` assigned a fresh UUID, so
// each onAppear created a new identity and scheduled another onAppear forever.
// Refresh must only update snapshots and keep view identity stable.
//
// R19.4 re-audit: `entries=83` in the R19.3 log means 83 MODEL entries, not 83
// provider instances (only 7 distinct instanceIds); the page is also pinned to
// an empty-state-safe shape (no inline per-instance ForEach, no store
// observation on the main page, idempotent snapshot writes, paged/searchable
// association screen, rate-limited lifecycle diagnostics).
//
// R19.5 PROV-SAFETY / hooks: install must compile without running top-level
// code; hook execution uses an instrumented worker with JS-side deadline ticks
// + semaphore backstop (timeout code 7) so `while(true)` cannot pin CPU; multiple
// definitions chain in install order and any stage error aborts; console is
// bounded; redaction covers token/secret headers + URL query secrets; host
// fetch (Promise/await), onResponse (non-stream) and onStreamEvent (SSE live
// line) are wired into OpenAI/Gemini and all three Anthropic URLProtocol paths.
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
let openAI = code(read("Providers/OpenAI/OpenAIProvider.swift"))
let gemini = code(read("Providers/Gemini/GeminiProvider.swift"))
let oauth = code(read("Providers/Anthropic/OAuthHTTPClient.swift"))
let mainView = section(view, from: "struct ProviderDefinitionViews: View", to: "private struct ProviderDefinitionAssociationsView")
let installBlock = section(runtime, from: "func install(", to: "private static func jsStringLiteral")
let prepareBlock = section(runtime, from: "func prepare(_ request:", to: "func hasResponseHook(")
let responseBlock = section(runtime, from: "func transformResponse(providerId: String?, request: URLRequest?, url: URL?,", to: "func transformResponse(providerId: String?, request: URLRequest, response: URLResponse, data: Data)")
let streamBlock = section(runtime, from: "final class StreamSession", to: "static func isSensitiveHeaderName")
let executorBlock = section(runtime, from: "private final class DefinitionJSExecutor", to: "private static let jsPreamble")
let instrumentBlock = section(runtime, from: "static func instrumentLoopConditions", to: "private static func findMatchingParen")

check("definition page has no identity churn in its refresh path",
      !view.contains(".id(refreshId)") && !view.contains("refreshId = UUID()"))
check("main page still refreshes on appear via one memory snapshot",
      view.contains("let counts = reload()")
      && view.contains("let snapshot = ProviderDefinitionRuntime.shared.snapshot()")
      && view.contains("if definitions != snapshot.definitions { definitions = snapshot.definitions }")
      && view.contains("return (snapshot.definitions.count, snapshot.entries.count)"))
check("refresh is idempotent: unchanged empty snapshots do not invalidate state",
      view.contains("if definitions != snapshot.definitions { definitions = snapshot.definitions }")
      && !view.contains("@State private var entries")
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
      && !view.contains("visibleEntryLimit"))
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
      runtime.contains("state.definitions.filter { $0.enabled && $0.providerIds.contains(providerId) }")
      && prepareBlock.contains("for definition in active.definitions")
      && prepareBlock.contains("try executor.performRequest(request: current")
      && prepareBlock.contains("current = call.value.request")
      && !prepareBlock.contains("state.definitions.first(where:"))
check("any stage throwing aborts the chain instead of silently bypassing",
      executorBlock.contains("fn.call(withArguments: arguments)")
      && executorBlock.contains("hookError(from:")
      && executorBlock.contains("errorCode: 4")
      && executorBlock.contains("code: 5"))
check("hooks execute on a dedicated instrumented worker, not under the state lock",
      !executorBlock.isEmpty && !prepareBlock.contains("lock.lock()")
      && executorBlock.contains("private let condition = NSCondition()")
      && executorBlock.contains("let ctx = JSContext()!")
      && executorBlock.contains("instrumentLoopConditions(source)")
      && instrumentBlock.contains("__minisPdTick()")
      && executorBlock.contains("done.wait(timeout:")
      && executorBlock.contains("ProviderDefinitionRuntime.timeoutError")
      && runtime.contains("__minisPdNoteTimeout")
      && runtime.contains("timedOut = true")
      && runtime.contains("__MINIS_PROVIDER_DEFINITION_TIMEOUT__"))
check("while(true) / for(;;) conditions are tick-instrumented",
      instrumentBlock.contains("\"(__minisPdTick() && (\\(inner)))\"")
      && instrumentBlock.contains("\"__minisPdTick()\"")
      && instrumentBlock.contains("splitTopLevelSemicolons"))
check("host fetch is a Promise/await bridge with bounded response and http(s)-only",
      runtime.contains("function fetch(url, options)")
      && runtime.contains("return Promise.resolve(__minisPdMakeResponse(raw))")
      && runtime.contains("__minisPdFetchNative")
      && runtime.contains("func nativeFetch(urlString: String, optionsJSON: String)")
      && runtime.contains("func performHostFetch(_ request: URLRequest, timeout: TimeInterval)")
      && runtime.contains("2_000_000") && runtime.contains("scheme == \"http\" || scheme == \"https\""))
check("non-streaming onResponse hook rewrites status/headers/body",
      runtime.contains("func hasResponseHook(providerId: String?) -> Bool")
      && responseBlock.contains("executor.performResponse(current, providerId: providerId, deadline: deadline)")
      && executorBlock.contains("func runResponseHook(")
      && executorBlock.contains("object[\"status\"] as? NSNumber")
      && executorBlock.contains("object[\"headers\"] as? [String: String]")
      && executorBlock.contains("object[\"body\"] as? String"))
check("streaming onStreamEvent hook transforms live SSE lines and closes workers",
      !streamBlock.isEmpty
      && streamBlock.contains("let call = try binding.executor.performStream(")
      && streamBlock.contains("func transformData(_ data: Data) throws -> Data")
      && streamBlock.contains("func finish() throws -> Data")
      && streamBlock.contains("func cancel()")
      && executorBlock.contains("func runStreamHook(")
      && runtime.contains("func makeStreamSession(providerId: String?"))
check("onRequest/onResponse/onStreamEvent inputs expose the documented fields",
      executorBlock.contains("\"url\": request.url?.absoluteString ?? \"\", \"method\": request.httpMethod ?? \"GET\"")
      && executorBlock.contains("\"url\": response.urlString, \"status\": response.statusCode")
      && executorBlock.contains("\"providerId\": providerId, \"url\": urlString, \"status\": statusCode, \"line\": line"))
check("Bot class-style shims, metadata extraction and headers/config bridge exist",
      runtime.contains("private static func extractBotMetadata(from source: String)")
      && runtime.contains("var OpenAIResponsesProvider = __MinisProviderBase")
      && runtime.contains("function registerProvider(cls)")
      && runtime.contains("function __minisPdCallBotHeaders(headersJson, ctxJson)")
      && runtime.contains("var result = instance.headers(headers, ctx)")
      && runtime.contains("static func botConfig(for definition: Definition)")
      && runtime.contains("func runBotHeaders(context: JSContext")
      && runtime.contains("botFieldsSummary: bot?.fieldsSummary")
      && view.contains("Bot definition · %@ · Settings: %@"))
check("log redaction covers token/secret headers and sensitive URL query values",
      runtime.contains("static func isSensitiveHeaderName")
      && runtime.contains("\"token\", \"secret\", \"password\"")
      && runtime.contains("static func isSensitiveQueryName")
      && runtime.contains("func addSensitiveQueryValues(from url: URL)")
      && runtime.contains("redactSensitiveQueryParameters(in: result)"))
check("one invocation's console capture is bounded (64 messages / 8000 chars / 500 per line)",
      runtime.contains("maxConsoleMessages = 64")
      && runtime.contains("maxConsoleCharacters = 8_000")
      && runtime.contains("maxConsoleLine = 500"))
check("OpenAI non-stream + both streaming paths are wired to definition hooks",
      openAI.contains("ProviderDefinitionRuntime.shared.transformResponse(")
      && openAI.components(separatedBy: "ProviderDefinitionRuntime.shared.makeStreamSession(").count - 1 >= 2
      && openAI.components(separatedBy: "definitionStream?.transform(line: line)").count - 1 >= 2)
check("Gemini non-stream and tool/normal streams are wired to definition hooks",
      gemini.components(separatedBy: "ProviderDefinitionRuntime.shared.transformResponse(").count - 1 >= 2
      && gemini.components(separatedBy: "ProviderDefinitionRuntime.shared.makeStreamSession(").count - 1 >= 2
      && gemini.components(separatedBy: "definitionStream?.transform(line: line)").count - 1 >= 2)
check("Anthropic OAuth/Eager/DualAuth paths all prepare requests and bridge responses",
      oauth.contains("private final class ProviderDefinitionResponseBridge")
      && oauth.contains("private final class OAuthURLProtocol")
      && oauth.contains("private final class EagerStreamingURLProtocol")
      && oauth.contains("private final class DualAuthURLProtocol")
      && oauth.components(separatedBy: "ProviderDefinitionResponseBridge(").count - 1 >= 3
      && oauth.contains("ProviderDefinitionRuntime.shared.prepare(")
      && oauth.contains("streamSession.transformData(data)")
      && oauth.contains("ProviderDefinitionRuntime.shared.transformResponse(")
      && providersView.contains("SettingsDestination.providerDefinitions")
      && code(read("Views/Settings/SettingsSheet.swift")).contains("case .providerDefinitions:\n            return settingsPage(ProviderDefinitionViews())")
      && code(read("Views/Providers/ProviderInstanceDetailView.swift")).contains("runtime.isLogging(providerId:")
      && code(read("Views/Providers/ProviderInstanceDetailView.swift")).contains("runtime.setLogging(providerId:"))

if failures > 0 {
    print("R193ProviderDefinitionHangTests FAILED (\(failures))")
    exit(1)
}
print("R193ProviderDefinitionHangTests passed")
