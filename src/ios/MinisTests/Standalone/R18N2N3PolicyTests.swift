// R18 N2/N3 executable policy harness.
//
// Compiles the SHIPPING Foundation-only policy sources extracted from
// ContextPolicy.swift and ProviderConfigStore.swift and executes them, then
// checks the production wiring by reading the owner files. The N2 shadow is
// checked not to replace the legacy trigger; N3 covers the rolling success
// window and separate failure backoff. No network calls, provider credentials
// or billable requests.
//
// Run: swift R18N2N3PolicyTests.swift   (needs swift in PATH)

import Foundation

var r18N2N3Failures = 0
func check(_ label: String, _ condition: Bool) {
    print(condition ? "  PASS \(label)" : "  FAIL \(label)")
    if !condition { r18N2N3Failures += 1 }
}

func source(_ relative: String) -> String {
    let root = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    return (try? String(contentsOf: root.appendingPathComponent(relative), encoding: .utf8)) ?? ""
}

func slice(_ text: String, from start: String, to end: String) -> String? {
    guard let a = text.range(of: start),
          let b = text.range(of: end, range: a.upperBound..<text.endIndex) else { return nil }
    return String(text[a.lowerBound..<b.lowerBound])
}

let contextSource = source("Agent/Chat/ContextPolicy.swift")
let storeSource = source("Providers/ProviderConfigStore.swift")
let compactionSource = source("Agent/Chat/AIChatViewModel+Compaction.swift")
let usageSheetSource = source("Views/Chat/AIChatView/Sheets/TokenUsageSheet.swift")

check("ContextPolicy.swift readable", !contextSource.isEmpty)
check("ProviderConfigStore.swift readable", !storeSource.isEmpty)
check("AIChatViewModel+Compaction.swift readable", !compactionSource.isEmpty)
check("TokenUsageSheet.swift readable", !usageSheetSource.isEmpty)

print("\n[1] N2 wiring — shadow only, unknown cost not fabricated")
check("compaction shadow keeps the legacy trigger and output budget",
      compactionSource.contains("let compactOutputReserve = 1024")
      && compactionSource.contains("let inputEstimate = conversationText.count / 4 + 600 + 200")
      && compactionSource.contains("CompactionEstimatePolicy.snapshot(")
      && compactionSource.contains("modelId: entry.model.id")
      && compactionSource.contains("renderedUserMessage: compactUserMessage")
      && compactionSource.contains("legacyTokens: conversationText.count / 4 + 800"))
check("token usage sheet reads the normalized snapshot and shows unknown cost as a dash",
       usageSheetSource.contains("UsageCostSnapshot(basis: .reportedSession, input: s.input,")
       && usageSheetSource.contains("let inputTotal = cost.totalInput")
       && usageSheetSource.contains("cost.cost(prices: prices)")
       && usageSheetSource.contains("?? \"—\""))
check("offline price catalog is versioned and unknown models remain unknown",
      contextSource.contains("enum OfflinePriceCatalog")
      && contextSource.contains("offline-public-prices-2026-12-23-peak-upper-bound")
      && contextSource.contains("static func prices(for modelId: String?)")
      && contextSource.contains("default: return nil"))
check("web search attribution records real native and independent requests",
      usageSheetSource.contains("AttributionStore.snapshot(sessionId: vm.sessionId)")
      && source("Agent/WebSearch/WebSearchService.swift").contains("AttributionStore.record")
      && source("Agent/Chat/AIChatViewModel+ConcurrentTools.swift").contains("sessionId: sessionId"))

print("\n[2] N3 wiring — one flight per config/auth epoch, stale results rejected")
check("manual and automatic refreshes join the same in-flight worker",
      storeSource.contains("if let flight = modelRefreshFlights[instance.id],")
       && storeSource.contains("flight.configRevision == revision, flight.authRevision == auth,")
       && storeSource.contains("flight.credentialScope == credentialScope")
      && storeSource.contains("return await flight.task.value")
      && storeSource.contains("modelRefreshFlights[instance.id]?.task.cancel()"))
check("cancelled, disabled or config/auth-rotated results never replace entries",
      storeSource.contains("guard !Task.isCancelled, configRevision == revision, authRevision == auth,")
      && storeSource.contains("config.instances.contains(where: { $0.id == instance.id && $0.isEnabled }) else {"))
check("attempt time is stamped before the task; only a vendor response counts as success",
      storeSource.contains("recordModelRefreshAttempt(for: credentialScope)")
      && storeSource.contains("if result.vendorError == nil {")
      && storeSource.contains("recordModelRefreshSuccess(for: credentialScope)")
      && storeSource.contains("recordModelRefreshFailure(for: credentialScope)")
       && storeSource.contains("modelRefreshAttemptDefaultsPrefix")
       && storeSource.contains("modelRefreshSuccessDefaultsPrefix")
       && storeSource.contains("modelRefreshFailureCountDefaultsPrefix")
       && storeSource.contains("UserDefaults.standard.set(min(max(oldCount, 0) + 1, 32)")
       && storeSource.contains("SHA256.hash(data: Data((providerVersion + \"|\" + credentialDigest).utf8))"))
check("automatic refreshes use one worker and the pure rolling/backoff gate",
      storeSource.contains("guard !automaticModelRefreshRunning else { return }")
      && storeSource.contains("guard ModelRefreshPolicy.shouldAttempt(now: Date(),")
      && storeSource.contains("successWindow: Self.modelsRefreshWindow,")
       && storeSource.contains("baseFailureBackoff: Self.modelRefreshFailureBackoff")
       && storeSource.contains("maximumFailureBackoff: Self.modelRefreshMaximumBackoff")
       && storeSource.contains("modelRefreshCredentialFingerprint"))

print("\n[3] Shipping Foundation-only policy source executes")
guard let policies = slice(contextSource, from: "struct CompactionEstimateSnapshot", to: "/// Determines offload"),
      let meter = slice(contextSource, from: "    static func estimateTokens(_ text: String) -> Int {", to: "    // MARK: Wire framing"),
      let wire = slice(contextSource, from: "    static let perMessageOverhead = 8", to: "    static func estimateTokens(_ part: AgentContentPart) -> Int {"),
      let refreshPolicy = slice(storeSource, from: "// BEGIN ModelRefreshPolicy", to: "// END ModelRefreshPolicy") else {
    print("  FAIL could not extract the production policy sources")
    exit(1)
}

let childTests = #"""
var checks = 0
var failed = 0
func verify(_ condition: Bool, _ label: String) {
    if condition { checks += 1 } else { failed += 1; print("FAIL \(label)") }
}
let cases = [
    String(repeating: "中文摘要。", count: 100),
    String(repeating: "English summary prose. ", count: 100),
    String(repeating: "func f() { return 42 }\n", count: 100),
    String(repeating: "{\"tool\":\"shell\",\"args\":{\"command\":\"ls -la\"}}", count: 100),
    String(repeating: "中文 English 123 {}\n", count: 100)
]
for text in cases {
    let s = CompactionEstimatePolicy.snapshot(modelId: "provider/model", systemPrompt: "Summarize faithfully.",
        renderedUserMessage: text, legacyTokens: text.count / 4 + 800,
        outputReserve: 1024, contextWindow: nil)
    verify(s.fitsKnownWindow == nil, "unknown window is not claimed to fit")
    verify(s.inputTokens > 0, "non-empty input measured")
    verify(s.deltaFromLegacy == s.inputTokens - s.legacyTokens, "delta")
    let atBoundary = CompactionEstimateSnapshot(modelId: s.modelId, inputTokens: s.inputTokens,
        legacyTokens: s.legacyTokens, outputReserve: 1024, contextWindow: s.inputTokens + 1024)
    verify(atBoundary.fitsKnownWindow == true, "reserve boundary fits")
    let over = CompactionEstimateSnapshot(modelId: s.modelId, inputTokens: s.inputTokens,
        legacyTokens: s.legacyTokens, outputReserve: 1024, contextWindow: s.inputTokens + 1023)
    verify(over.fitsKnownWindow == false, "one token beyond reserve fails")
}
let usage = UsageCostSnapshot(basis: .reportedSession, input: 1000, cacheRead: 2000,
    cacheWrite: 3000, output: 4000, reasoning: 1000, independentSearchRequests: 2)
let prices = UsageCostSnapshot.Prices(currency: "USD", version: "fixture-v1",
    inputPerMillion: 1, cacheReadPerMillion: 2, cacheWritePerMillion: 3,
    outputPerMillion: 4, independentSearchPerRequest: 0.01)
verify(usage.totalInput == 6000, "cache buckets counted once")
if let cost = usage.cost(prices: prices) {
    verify(abs(cost - 0.05) < 0.000001, "reasoning not added to output again")
} else {
    verify(false, "known prices produce a cost")
}
verify(usage.cost(prices: nil) == nil, "unknown prices not zero")
let unknownSearch = UsageCostSnapshot(basis: .reportedSession, input: 1, cacheRead: 0, cacheWrite: 0, output: 0)
verify(unknownSearch.cost(prices: prices) == nil, "missing search attribution not free")
let now = Date(timeIntervalSince1970: 100000)
func attempt(_ age: Double?, _ successAge: Double?) -> Bool {
    ModelRefreshPolicy.shouldAttempt(now: now, lastAttemptAt: age.map { now.addingTimeInterval(-$0) },
        lastSuccessAt: successAge.map { now.addingTimeInterval(-$0) }, successWindow: 21600,
        failureCount: 1, baseFailureBackoff: 900, maximumFailureBackoff: 21600)
}
verify(attempt(nil, nil), "cold start")
verify(!attempt(0, 21601), "failure does not freshen old success; backoff applies")
verify(attempt(900, 21601), "retry at backoff boundary")
verify(ModelRefreshPolicy.failureBackoff(failureCount: 1, base: 60, maximum: 3600) == 60, "first failure uses base delay")
verify(ModelRefreshPolicy.failureBackoff(failureCount: 4, base: 60, maximum: 3600) == 480, "failure delay doubles")
verify(ModelRefreshPolicy.failureBackoff(failureCount: 12, base: 60, maximum: 3600) == 3600, "failure delay is capped")
verify(!ModelRefreshPolicy.shouldAttempt(now: now, lastAttemptAt: now.addingTimeInterval(-100),
    lastSuccessAt: nil, successWindow: 21600, failureCount: 3, baseFailureBackoff: 60,
    maximumFailureBackoff: 3600), "retry waits for failure-count-derived delay")
verify(!attempt(1000, 21599), "success cache is fresh")
verify(attempt(1000, 21600), "six hour rolling boundary")
verify(attempt(-1000, -1000), "future clock stamp cannot block indefinitely")
if failed > 0 { exit(1) }
print("PASS: \(checks) production policy checks")
"""#

let temporary = FileManager.default.temporaryDirectory
    .appendingPathComponent("r18-n2n3-policy-\(UUID().uuidString)")
try? FileManager.default.createDirectory(at: temporary, withIntermediateDirectories: true)
defer { try? FileManager.default.removeItem(at: temporary) }
let mainURL = temporary.appendingPathComponent("main.swift")
let childSource = "import Foundation\n" + policies + "\nenum ContextSizeMeter {\n" + meter + wire + "}\n"
    + refreshPolicy + "\n" + childTests
do {
    try childSource.write(to: mainURL, atomically: true, encoding: .utf8)
} catch {
    check("write extracted policy harness: \(error)", false)
    exit(1)
}

let process = Process()
process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
process.arguments = ["swift", mainURL.path]
do {
    try process.run()
    process.waitUntilExit()
    check("shipping policy source compiles and passes executable checks", process.terminationStatus == 0)
} catch {
    check("launch swift child harness: \(error)", false)
}

print("\n\(r18N2N3Failures == 0 ? "R18N2N3PolicyTests passed" : "R18N2N3PolicyTests FAILED (\(r18N2N3Failures))")")
exit(r18N2N3Failures == 0 ? 0 : 1)
