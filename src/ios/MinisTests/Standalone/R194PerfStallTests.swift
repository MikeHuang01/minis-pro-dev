#!/usr/bin/env swift
// R19.4 perf-stalls regression harness.
//
// Device log 2026-12-24 21:48:13: `[ModelRank] release index built: full=4302
// tail=2876` landed in the same millisecond as a 504 ms main-thread busy span
// right after SettingsSheet opened. Call chain: ProviderInstancesView row
// badge -> store.visibleEntries(for:).count -> sortedByReleaseRank ->
// ModelReleaseIndex.rank -> ModelsDevAPI.releaseIndex(), whose first call
// loaded and parsed the catalog and built the index synchronously on main.
//
// Checks the three-part fix at the source-contract level:
//   1. the row badge counts without ranking,
//   2. ModelsDevAPI guards every static cache read/write and offers an
//      idempotent synchronous prewarm,
//   3. MinisApp starts that prewarm off-main, after a short delay, never in
//      init or synchronously on the first frame.
//
// Not a full app compile and not a device test.
// Run: swift R194PerfStallTests.swift
import Foundation

var failures = 0
func check(_ label: String, _ ok: Bool) {
    print(ok ? "  PASS \(label)" : "  FAIL \(label)")
    if !ok { failures += 1 }
}

func source(_ relative: String) -> String {
    let ios = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    return (try? String(contentsOf: ios.appendingPathComponent(relative), encoding: .utf8)) ?? ""
}

/// Slice starting at the first `start`, ending before the next `end`.
func between(_ text: String, _ start: String, _ end: String) -> String {
    guard let a = text.range(of: start),
          let b = text.range(of: end, range: a.upperBound..<text.endIndex) else { return "" }
    return String(text[a.lowerBound..<b.lowerBound])
}

let api = source("Providers/ModelsDevAPI.swift")
let store = source("Providers/ProviderConfigStore.swift")
let view = source("Views/Providers/ProviderInstancesView.swift")
let app = source("MinisApp.swift")
check("four shipping sources readable", !api.isEmpty && !store.isEmpty && !view.isEmpty && !app.isEmpty)

print("\n[1] Providers-list row badge counts visible entries without ranking")
do {
    check("row uses the unsorted count helper",
          view.contains("store.visibleEntryCount(for: instance.id)"))
    check("row no longer sorts a list just to read .count",
          !view.contains("store.visibleEntries(for: instance.id).count"))
    let helper = between(store, "func visibleEntryCount(for instanceId: String) -> Int {",
                         "/// [T-model-release-ranking] Release-rank sort")
    check("store helper exists", !helper.isEmpty)
    check("helper keeps the visibleEntries predicate (same instance, not hidden)",
          helper.contains("entry.providerInstanceId == instanceId && !entry.isHidden"))
    check("helper is O(n) counting only — no rank/sort on this path",
          !helper.contains("sortedByReleaseRank") && !helper.contains("ModelReleaseIndex"))
    let sortedCallSites = store.components(separatedBy: "Self.sortedByReleaseRank(").count - 1
    check("both real entry getters still share the one release-rank sort",
          store.contains("static func sortedByReleaseRank(") && sortedCallSites == 2)
}

print("\n[2] ModelsDevAPI static caches are serialized; prewarm reuses releaseIndex()")
do {
    check("recursive cache lock exists", api.contains("private static let cacheLock = NSRecursiveLock()"))

    let release = between(api, "static func releaseIndex() -> ReleaseIndex? {", "static func prewarmReleaseIndex()")
    check("releaseIndex holds the lock and unlocks on every exit",
          release.contains("cacheLock.lock()") && release.contains("defer { cacheLock.unlock() }"))
    check("releaseIndex keeps cacheTimestamp-keyed memoization",
          release.contains("if let cached = cachedReleaseIndex, releaseIndexBuiltFrom == cacheTimestamp"))
    check("prewarm is idempotent synchronous reuse of releaseIndex",
          between(api, "static func prewarmReleaseIndex() {", "private static func loadRegistry()")
            .contains("_ = releaseIndex()"))
    check("loadRegistry holds the lock",
          between(api, "private static func loadRegistry() -> [String: ModelsDevProvider]? {",
                  "/// Schedule a background refresh")
            .contains("cacheLock.lock()"))
    check("stage2Index holds the lock",
          between(api, "private static func stage2Index(for registry: [String: ModelsDevProvider]) -> [String: DevModelMatch]? {",
                  "/// Group every catalog entry by normalized id")
            .contains("cacheLock.lock()"))
    check("aggregateIndex holds the lock",
          between(api, "private static func aggregateIndex(for registry: [String: ModelsDevProvider]) -> [String: ModelsDevModel]? {",
                  "/// Group every catalog record under each of its own id prefixes")
            .contains("cacheLock.lock()"))
    let enrichSingle = between(api, "static func enrichModel(_ model: LLMModel) -> LLMModel {",
                              "/// [T-modelsdev-id-normalization] Normalize a model id")
    let enrichBulk = between(api, "static func enrichModels(_ models: [LLMModel]) -> [LLMModel] {",
                             "// MARK: - Apply models.dev data to LLMModel")
    check("both enrichment entry points hold the lock across registry + index use",
          enrichSingle.contains("cacheLock.lock()") && enrichBulk.contains("cacheLock.lock()"))
    let schedule = between(api, "private static func scheduleBackgroundRefresh() {",
                           "private static func refreshFromNetwork() async {")
    check("refresh flag is checked and set under the lock",
          schedule.contains("cacheLock.lock()") && schedule.contains("isRefreshing = true")
            && schedule.contains("cacheLock.unlock()") && schedule.contains("guard !alreadyRefreshing else { return }"))
    let refresh = between(api, "private static func refreshFromNetwork() async {",
                          "private static func parseRegistry(_ data: Data)")
    check("network refresh resets isRefreshing under the lock",
          refresh.contains("cacheLock.lock()") && refresh.contains("isRefreshing = false")
            && refresh.contains("cacheLock.unlock()"))
    check("refreshed registry + timestamp are published together under the lock",
          refresh.contains("cachedRegistry = parsed") && refresh.contains("cacheTimestamp = Date()")
            && refresh.contains("cacheLock.unlock()"))
}

print("\n[3] Launch hook prewarms off-main after a short delay, never in init")
do {
    check("MinisApp calls the prewarm once", app.components(separatedBy: "ModelsDevAPI.prewarmReleaseIndex()").count - 1 == 1)
    let hook = between(app, "// [R19.4 perf] Warm the models.dev release index off the",
                       "// [T-tools-granular-switches]")
    check("hook is a detached utility task", hook.contains("Task.detached(priority: .utility)"))
    check("hook sleeps before building so first frame/launch burst goes first",
          hook.contains("Task.sleep(nanoseconds: 300_000_000)")
            && (hook.range(of: "Task.sleep(nanoseconds: 300_000_000)")?.lowerBound ?? hook.endIndex)
                < (hook.range(of: "ModelsDevAPI.prewarmReleaseIndex()")?.lowerBound ?? hook.startIndex))
    let initBody = between(app, "init() {", "/// [T-ios-reboot-keychain-identity-rotation]")
    check("init does not run the prewarm synchronously",
          !initBody.isEmpty && !initBody.contains("prewarmReleaseIndex"))
    check("provider refresh launch/foreground call sites stay at exactly two",
          app.components(separatedBy: "ProviderConfigStore.shared.refreshAllModelsIfNeeded()").count - 1 == 2)
}

print("\n\(failures == 0 ? "✅ ALL PASSED" : "❌ \(failures) FAILURE(S)")")
exit(failures == 0 ? 0 : 1)
