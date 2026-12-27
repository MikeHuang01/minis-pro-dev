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
var failures = 0
func check(_ ok: Bool, _ label: String) {
    if ok { print("✓ \(label)") }
    else { print("✗ \(label)"); failures += 1 }
}

check(view.contains("Task.detached(priority: .userInitiated)"), "usage aggregation stays off the main actor")
check(view.contains("generation == loadGeneration"), "superseded range loads cannot publish stale reports")
check(view.contains("cachedHasAnyUsage"), "all-time empty-state query is cached across range changes")
check(view.contains("allUsageTask: Task<Bool, Never>?"), "overlapping empty-state checks share one all-time task")
check(view.contains("reloadDebounceNanoseconds: UInt64 = 120_000_000")
      && view.contains("startLoadCoordinatorIfNeeded()"), "rapid selection changes coalesce before database work")
check(view.contains("if generation == loadGeneration")
      && view.contains("if result { cachedHasAnyUsage = true }")
      && !view.contains("cachedHasAnyUsage = false"),
      "only a current positive result is cached")
check(view.contains("hasUsageRows()") && !view.contains("allUsageTask!.value"),
      "empty state uses an EXISTS candidate check without force unwrap")
check(view.contains(".onReceive(NotificationCenter.default.publisher(for: .NSCalendarDayChanged)) { _ in vm.refresh() }")
      && view.contains(".onReceive(NotificationCenter.default.publisher(for: .NSSystemTimeZoneDidChange)) { _ in vm.refresh() }"),
      "calendar and time-zone refreshes invalidate positive page cache")
check(view.contains("fetchUsageRows(since: UsageAggregator.boundedRangeStart(query))"), "bounded ranges only fetch their eligible rows")
check(session.contains(".font(.caption2)") && session.contains(".fixedSize(horizontal: false, vertical: true)"),
      "session cache explanation uses a wrapping small footnote")
check(prices.contains("Text(verbatim: PriceCatalogFormat.quoteLine(resolved.quote))")
      && prices.contains(".fixedSize(horizontal: false, vertical: true)"),
      "price rates use a wrapping secondary detail line")

if failures > 0 { exit(1) }
print("PASS: UsageViewResponsivenessTests")
