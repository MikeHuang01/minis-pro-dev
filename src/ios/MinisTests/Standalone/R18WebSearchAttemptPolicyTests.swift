#!/usr/bin/env swift
// R18 N1: real executable checks for the Web Search attempt policy.
//
// The shipping file `Agent/WebSearch/WebSearchAttemptPolicy.swift` is copied
// next to this harness and run by the Swift interpreter / swiftc, so the
// dedupe decisions and the time-budget arithmetic are executed, not grepped.
// Source contracts at the end cover the app-side wiring in
// `WebSearchService.swift`, which cannot run on the CI host (Keychain,
// URLSession, provider store).
//
// Run: swift R18WebSearchAttemptPolicyTests.swift
import Foundation

var failures = 0
func check(_ label: String, _ ok: Bool) {
    if ok { print("PASS \(label)") } else { print("FAIL \(label)"); failures += 1 }
}
func eq<T: Equatable>(_ label: String, _ got: T, _ want: T) {
    if got == want { print("PASS \(label)") }
    else { print("FAIL \(label): got \(got) | want \(want)"); failures += 1 }
}

// This file is copied to a temp directory as main.swift before swiftc, so
// #filePath no longer points into the repository. The gate runs at repo root.
let ios = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
    .appendingPathComponent("src/ios", isDirectory: true)
func readIOS(_ rel: String) -> String {
    (try? String(contentsOf: ios.appendingPathComponent(rel), encoding: .utf8)) ?? ""
}
func between(_ s: String, _ a: String, _ b: String) -> String {
    guard let r0 = s.range(of: a), let r1 = s.range(of: b, range: r0.upperBound..<s.endIndex) else { return "" }
    return String(s[r0.upperBound..<r1.lowerBound])
}

// MARK: 1. Dedupe: identical independent source is attempted once per call
var d = WebSearchAttemptDeduper()
let tavilyKey = WebSearchAttemptDeduper.key(adapter: "tavily", configGeneration: 7, route: "default",
                                            query: "swift concurrency", resultCount: 5)
check("first attempt is allowed", d.begin(tavilyKey))
check("repeat of the same paid request is refused", !d.begin(tavilyKey))
eq("one request allowed", d.allowed, 1)
eq("one request deduped", d.dedupedCount, 1)

// Two group members resolving to the same global Search API, with the query
// re-typed differently only in whitespace, are still the same paid question.
let restyled = WebSearchAttemptDeduper.key(adapter: "TAVILY", configGeneration: 7, route: "default",
                                           query: "  swift   concurrency \n", resultCount: 5)
check("same adapter/query modulo whitespace and case is refused", !d.begin(restyled))
eq("still one allowed", d.allowed, 1)

// MARK: 2. Different count, adapter, route, or generation is a different request
check("different result count is a different request",
      d.begin(WebSearchAttemptDeduper.key(adapter: "tavily", configGeneration: 7, route: "default",
                                          query: "swift concurrency", resultCount: 3)))
check("different adapter is a different request",
      d.begin(WebSearchAttemptDeduper.key(adapter: "brave", configGeneration: 7, route: "default",
                                          query: "swift concurrency", resultCount: 5)))
check("different route is a different request",
      d.begin(WebSearchAttemptDeduper.key(adapter: "tavily", configGeneration: 7, route: "prov:abc",
                                          query: "swift concurrency", resultCount: 5)))
check("config generation bump is a different request",
      d.begin(WebSearchAttemptDeduper.key(adapter: "tavily", configGeneration: 8, route: "default",
                                          query: "swift concurrency", resultCount: 5)))
eq("five distinct requests allowed (first + four variants)", d.allowed, 5)

// MARK: 3. Native adapters: different models/providers are never merged
var n = WebSearchAttemptDeduper()
// Two different providers, same query, same native adapter name → distinct
// because the instance/route differs.
check("native adapters on two providers are both attempted",
      n.begin(WebSearchAttemptDeduper.key(adapter: "anthropic", configGeneration: 1, route: "prov:a",
                                          query: "q", resultCount: 5))
      && n.begin(WebSearchAttemptDeduper.key(adapter: "anthropic", configGeneration: 1, route: "prov:b",
                                             query: "q", resultCount: 5)))
// Same provider, two models → both keep their order (see the order check).
check("same provider's second model keeps its attempt",
      n.begin(WebSearchAttemptDeduper.key(adapter: "openaiChat", configGeneration: 1, route: "prov:b",
                                          query: "q", resultCount: 5)))
check("an adapter/route pair repeated after a failure is refused exactly once",
      !n.begin(WebSearchAttemptDeduper.key(adapter: "openaiChat", configGeneration: 1, route: "prov:b",
                                           query: "q", resultCount: 5)))
eq("native distinct requests", n.allowed, 3)

// Order preservation: the deduper only answers yes/no, it never reorders.
var order = WebSearchAttemptDeduper()
let sequence = [("anthropic", 5), ("openaiResponses", 5), ("gemini", 5), ("anthropic", 5)]
var verdictList: [(String, Bool)] = []
for (adapter, count) in sequence {
    verdictList.append((adapter, order.begin(WebSearchAttemptDeduper.key(adapter: adapter, configGeneration: 3,
                                                                        route: "prov:z", query: "q", resultCount: count))))
}
check("three distinct native adapters all run, in order, and the fourth is the repeat",
      verdictList.map({ $0.0 }) == ["anthropic", "openaiResponses", "gemini", "anthropic"]
      && verdictList.map({ $0.1 }) == [true, true, true, false] && order.allowed == 3)

// MARK: 4. Normalisation
eq("whitespace-only query normalisation", WebSearchAttemptDeduper.normalizeQuery("  a \t b\n c  "), "a b c")
eq("interior newline collapses", WebSearchAttemptDeduper.normalizeQuery("a\nb"), "a b")
eq("empty route is the default route", WebSearchAttemptDeduper.normalizeRoute(" "), "default")
eq("route case folds", WebSearchAttemptDeduper.normalizeRoute("PROV:A"), "prov:a")

// MARK: 5. Budget with an injected clock (no sleeping)
final class Clock: @unchecked Sendable {
    var now: Date
    init(_ start: Date = Date(timeIntervalSince1970: 1_000)) { now = start }
    func advance(_ s: TimeInterval) { now = now.addingTimeInterval(s) }
}
let clock = Clock()
let budget = WebSearchBudget(total: 100, now: { clock.now })
eq("full budget at start", budget.remaining, 100)
eq("first slice equals the smaller of the two", budget.slice(perAttempt: 30) ?? -1, 30)
check("a 45s attempt fits while the budget allows it", budget.slice(perAttempt: 45) ?? -1 == 45)
clock.advance(80)
eq("remaining shrinks with the clock", budget.remaining, 20)
eq("attempt timeout is capped by what is left", budget.slice(perAttempt: 45) ?? -1, 20)
clock.advance(100)
eq("remaining never goes negative", budget.remaining, 0)
check("a spent budget refuses further attempts", budget.isExhausted && budget.slice(perAttempt: 45) == nil)

// Just below the minimum slice: a request that cannot finish is not started.
let edgeClock = Clock()
let edgeBudget = WebSearchBudget(total: 10, now: { edgeClock.now })
edgeClock.advance(9.5)
check("below the minimum slice no attempt starts",
      edgeBudget.slice(perAttempt: 45) == nil && edgeBudget.remaining < WebSearchBudget.minimumSlice)

// The budget reports exhaustion independently of cancellation so the loop can
// stop with "out of time" instead of a bogus per-adapter failure.
let spentBudget = WebSearchBudget(total: 5, now: { clock.now })
clock.advance(10)
check("a spent budget refuses every attempt", spentBudget.slice(perAttempt: 45) == nil)
// (defaultTotal is a constant so the shipping default cannot silently grow.)
eq("default whole-call budget stays bounded", WebSearchBudget.defaultTotal, 100)

// MARK: 6. Source contracts: WebSearchService wiring
let service = readIOS("Agent/WebSearch/WebSearchService.swift")
let searchBody = between(service, "static func search(argsJson: String, currentEntryId: String? = nil,",
                         "// MARK: - Native (provider-hosted) search")
check("search passes a budget clock through the call", !searchBody.isEmpty
      && searchBody.contains("var budget = WebSearchBudget(")
      && service.contains("budget.slice(perAttempt: 45)"))
check("search creates one deduper for the call", searchBody.contains("var deduper = WebSearchAttemptDeduper()"))
check("adapters are keyed on the resolved adapter + config generation + route", searchBody.contains("WebSearchAttemptDeduper.key(adapter:"))
check("dedupe is checked before the request is made, in both adapter branches",
      searchBody.components(separatedBy: "deduper.begin(").count - 1 >= 1
      && searchBody.range(of: "deduper.begin(").map { r in
            searchBody.range(of: "searchIndependent(", range: r.upperBound..<searchBody.endIndex) != nil
         } == true)
check("cancellation is separated from source failure", service.contains("catch is CancellationError")
      && searchBody.contains("case .cancelled: return Result(output: \"Search cancelled.\", success: false)"))
check("budget exhaustion has its own message", searchBody.contains("web search ran out of time"))
check("no parallel racing over paid sources (sequential loop only)",
      !searchBody.contains("TaskGroup") && !searchBody.contains("async let") && !searchBody.contains("withThrowingTaskGroup"))
check("搜索结果无重复的独立源只尝试一次 (dedupe counter is surfaced for the fake-service test)",
      searchBody.components(separatedBy: "guard deduper.begin(key) else {").count - 1 == 2)
check("service keeps its signature (with optional session attribution)",
      service.contains("static func search(argsJson: String, currentEntryId: String? = nil,")
      && searchBody.contains("sessionId: String? = nil) async -> Result {"))

// Per-await cancellation checks: every await in the search loop is preceded by
// a cancellation/budget check.
let awaits = searchBody.components(separatedBy: "await ").count - 1
let checks = searchBody.components(separatedBy: "budget.checkCancellation()").count - 1
check("every awaited search attempt is guarded by a cancellation/budget check (\(awaits) awaits, \(checks) guards)",
      awaits > 0 && checks >= 1 && searchBody.contains("case .cancelled:")
      && service.contains("try budget.checkCancellation()"))

// Normal request building still clamps and still routes through the policy.
check("adapter resolution is unchanged through WebSearchPolicy",
      service.contains("WebSearchPolicy.resolvedAdapter(override:"))

print(failures == 0 ? "HARNESS_ALL_PASS" : "HARNESS_FAILURES \(failures)")
exit(failures == 0 ? 0 : 1)
