// Standalone source regression checks for the usage page's iOS interaction path.
// Run: swift UsageViewResponsivenessTests.swift

import Foundation

let here = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
let ios = here.deletingLastPathComponent().deletingLastPathComponent()
func source(_ relative: String) -> String {
    (try? String(contentsOf: ios.appendingPathComponent(relative), encoding: .utf8)) ?? ""
}
let view = source("Views/Chat/UsageStatsView.swift")
let session = source("Views/Chat/AIChatView/Sheets/TokenUsageSheet.swift")
let prices = source("Views/Chat/AIChatView/Sheets/PriceSettingsSheet.swift")
let usageStore = source("Agent/Chat/ChatStore+UsageStats.swift")
var failures = 0
func check(_ ok: Bool, _ label: String) {
    if ok { print("✓ \(label)") }
    else { print("✗ \(label)"); failures += 1 }
}

check(view.contains("Task.detached(priority: .userInitiated)"), "usage aggregation stays off the main actor")
check(view.contains("generation == loadGeneration"), "superseded range loads cannot publish stale reports")
check(view.contains("cachedHasAnyUsage"), "all-time empty-state query is cached across range changes")
check(view.contains("reloadDebounceNanoseconds: UInt64 = 120_000_000")
      && view.contains("startLoadCoordinatorIfNeeded()"), "rapid selection changes coalesce before database work")
check(view.contains("guard !Task.isCancelled, generation == loadGeneration else { return }")
      && view.contains("if generation == loadGeneration")
      && view.contains("if result, generation == loadGeneration { cachedHasAnyUsage = true }")
      && !view.contains("cachedHasAnyUsage = false")
      && !view.contains("allUsageTask"),
      "superseded generations cannot publish; only a current positive empty-state check is cached")
check(view.contains("hasUsageRows()") && !view.contains("fetchUsageRows()\n                return await Self.aggregate"),
      "empty state uses a data-layer EXISTS check rather than a full-history scan")
check(usageStore.contains("func hasUsageRows() -> Bool")
      && usageStore.contains("SELECT EXISTS(SELECT 1 FROM messages WHERE token_usage IS NOT NULL LIMIT 1)")
      && !usageStore.contains("json_valid(token_usage)")
      && !usageStore.contains("json_type(token_usage")
      && usageStore.contains("UsageAggregator.report(rows: fetchUsageRows(since: UsageAggregator.boundedRangeStart(query)), query: query)"),
      "empty-state SQL stays a conservative candidate check without JSON1 dependence; report still uses bounded exact aggregation")
check(view.contains("if result, generation == loadGeneration { cachedHasAnyUsage = true }")
      && !view.contains("cachedHasAnyUsage = false"),
      "empty results are never cached and positives are generation-guarded")
check(view.contains(".navigationBarTitleDisplayMode(.inline)") && !view.contains("progressViewStyle(.linear)"),
      "usage title is centered inline without a range-switch progress bar")
check(!view.contains("if vm.isLoading && vm.report != nil"), "range switching does not overlay a loading bar")
check(view.contains(".onReceive(NotificationCenter.default.publisher(for: .NSCalendarDayChanged)) { _ in vm.refresh() }")
      && view.contains(".onReceive(NotificationCenter.default.publisher(for: .NSSystemTimeZoneDidChange)) { _ in vm.refresh() }"),
      "calendar and time-zone refreshes invalidate positive page cache")
check(view.contains("fetchUsageRows(since: UsageAggregator.boundedRangeStart(query))"), "bounded ranges only fetch their eligible rows")
check(session.contains("Label {") && session.contains("Text(LKey(\"Cache classification\"))")
      && session.contains(".font(.caption2)") && session.contains(".fixedSize(horizontal: false, vertical: true)"),
      "session cache title stays normal size with an aligned wrapping footnote")
check(prices.contains("PriceInfoRow(title: LKey(\"Price source\")")
      && prices.contains("Text(LKey(\"Rates\"))")
      && !prices.contains("Text(LKey(\"Rates\"))\n                        .font(.subheadline)")
      && prices.contains("Text(verbatim: PriceCatalogFormat.quoteLine(resolved.quote))")
      && prices.contains(".font(.caption)"),
      "price rate title stays at source-row size with only a small detail")

if failures > 0 { exit(1) }
print("PASS: UsageViewResponsivenessTests")
