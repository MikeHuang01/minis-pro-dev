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
check(view.contains("let since = UsageAggregator.boundedRangeStart(query)")
      && view.contains("ChatStore.shared.fetchUsageRows(since: since)"),
      "bounded ranges only fetch their eligible rows")
check(view.contains("private var cachedRows: [String: [UsageRow]]")
      && view.contains("private var cachedReports: [ReportCacheKey: UsageReport]")
      && view.contains("alternateQuery.groupBy = query.groupBy == .provider ? .model : .provider")
      && view.contains("cachedReports[alternateKey] = alternate")
      && view.contains("cachedRows.removeAll(keepingCapacity: true)"),
      "provider/model toggles reuse rows and precompute both reports until an explicit refresh")
check(view.contains("resolveHasAnyUsage(result: cached, query: query, generation: generation)"),
      "cached report switches preserve first-run empty-state semantics")
let widgetWriter = source("Agent/WidgetSnapshotWriter.swift")
let widget = source("AgentWidget/ChatsWidget.swift")
let home = source("Views/ContentView/ContentView+SessionList.swift")
let content = source("Views/ContentView/ContentView.swift")
let settings = source("Views/Settings/SettingsSheet.swift")
let usageSheet = content.components(separatedBy: "case .usage:").dropFirst().first?.components(separatedBy: "case .artifacts:").first ?? ""
let usageRoot = content.components(separatedBy: "struct StandaloneUsageSheet: View {").dropFirst().first?.components(separatedBy: "struct ContentView: View {").first ?? ""
check(home.contains("HomeUsageCard(activeToolSheet: $activeToolSheet)")
      && content.contains("guard activeToolSheet.wrappedValue == nil else { return }\n            activeToolSheet.wrappedValue = .usage")
      && view.contains("Button(action: openUsage)") && !view.contains("pendingSettingsTarget = .usage")
      && usageSheet.contains("StandaloneUsageSheet(activeToolSheet: $activeToolSheet)") && !usageSheet.contains("SettingsSheet(")
      && usageRoot.contains("CompatNavigationStack {\n            UsageStatsView()") && !usageRoot.contains("SettingsSheet(")
      && usageRoot.contains("Button(AppLocalized(\"Done\"), action: close)")
      && usageRoot.contains("guard activeToolSheet == .usage else { return }\n        activeToolSheet = nil"),
      "the home usage card presents one independent sheet and closes directly to the list")
check(content.contains("guard deepLink.pendingSettingsTarget == .usage, activeToolSheet != .settings else { return }")
      && content.contains("deepLink.pendingSettingsTarget = nil\n        guard activeToolSheet == nil, !rootfsMaintenance.isActive else { return }\n        activeToolSheet = .usage")
      && content.contains("else if deepLink.pendingSettingsTarget == .usage {")
      && content.contains("if target == .usage {\n                openStandaloneUsageIfPending()")
      && settings.contains("return settingsPage(UsageStatsView())"),
      "cold and warm widget links share the direct route; an open Settings stack owns its Usage destination")
check(view.contains("counting.setStart(Date())") && view.contains("counting.setStart(nil)")
      && view.contains(".onChange(of: counting.scope)") && view.contains("query.countingScope = UsageCountingSettings.shared.scope")
      && view.contains("query.countingScope != UsageCountingScope()"), "counting preferences are reversible and bypass unfiltered empty-state cache")
check(widgetWriter.contains("query.countingScope = UsageCountingSettings.shared.scope")
      && widgetWriter.contains("UsageAggregator.todayTotal(rows: rows, query: query)")
      && widgetWriter.contains("HomeUsageSummary.shared.publish(usageToday)")
      && widgetWriter.contains("WidgetCenter.shared.reloadTimelines(ofKind: WidgetSnapshotStore.usageWidgetKind)")
      && widget.contains("minis://settings/usage") && widget.contains(".privacySensitive()")
      && home.components(separatedBy: "homeUsageCard").count == 4, "home and widget publish the same scoped, day-bounded total")
check(session.contains("Label {") && session.contains("Text(LKey(\"Cache classification\"))")
      && session.contains(".font(.caption2)") && session.contains(".fixedSize(horizontal: false, vertical: true)"),
      "session cache title stays normal size with an aligned wrapping footnote")
check(session.contains("LKey(\"Estimated Current Context\")")
      && session.contains("LKey(\"Latest Reported Context\")")
      && session.contains("vm.contextUsage?.usedTokens ?? 0") && !session.contains("vm.measureOutboundContextTokens()"),
      "current outbound-context estimate is distinct from latest provider report")
check(session.contains("vm.displayOutputTokensPerSecond")
      && session.contains("vm.displayFirstTokenLatency"),
      "speed section uses latest valid speed and optional first-token sample")
check(session.contains("LKey(\"Estimated interactions\")")
      && session.contains("not provider request count"),
      "loopCount is explicitly presented as an interaction estimate, not request count")
check(session.contains("hasVisibleAssistantOutputWithoutUsage")
      && session.contains("Only reported usage is included; visible assistant output without usage is unknown, not zero.")
      && session.contains("value > 0 ? formatted(value) : (hasUnreportedOutput ? \"—\" : \"0\")")
      && session.contains("hasVisibleAssistantOutputWithoutUsage\n                        ? nil : cost.cost(prices: prices)"),
      "unreported visible assistant output does not turn missing token buckets or cost into zero")
let rates = prices.components(separatedBy: "private struct PriceRatesView: View {").last?.components(separatedBy: "// MARK: - Small rows").first ?? ""
check(prices.contains("PriceInfoRow(title: LKey(\"Price source\")")
      && prices.contains("Text(LKey(\"Rates\"))")
      && !prices.contains("Text(LKey(\"Rates\"))\n                        .font(.subheadline)")
      && prices.contains("PriceRatesView(quote: resolved.quote)")
      && prices.contains("%@ per 1M tokens")
      && prices.contains("@ScaledMetric(relativeTo: .caption)")
      && prices.components(separatedBy: "rateCell(title: LKey(").count == 5
      && prices.contains("PriceCatalogFormat.rateText(value)")
      && rates.components(separatedBy: ".font(.caption)").count == 2
      && rates.contains("Text(LKey(\"Rates\"))\n                    .font(.body)")
      && !rates.contains(".minimumScaleFactor("),
      "normal heading, one shared caption font for the unit and all four rates")

if failures > 0 { exit(1) }
print("PASS: UsageViewResponsivenessTests")
