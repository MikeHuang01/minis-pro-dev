import Foundation
import SwiftUI
import Combine

// [T-usage-step2] The global usage page (Settings → Token Usage), built on the
// shared aggregation layer (UsageAggregator / UsageReport in
// ChatStore+UsageStats.swift, which runs the 44 shared vectors). Every number
// on screen comes from that report, so iOS and Android count the same way
// (src/shared/usage/USAGE_METRICS_SPEC.md):
// total = input + cache read + cache write + output; the cache hit rate only
// over rows that report a cache ("—" otherwise); ranges end at tomorrow 00:00.
//
// Ported from the public OpenMinis source (GPL, same project family).
// Pro R19 adaptations:
//   • The bar chart is drawn with plain SwiftUI shapes instead of Swift Charts
//     (Charts is not linked into the Pro app target).
//   • `UsageFormat.tokens` drops a trailing ".0" for M/B too ("4M", not
//     "4.0M"), matching the Minis Bot reference screenshots.
//   • The legacy "final reply only" footnote is driven by the report, and the
//     query opts out of the legacy-scope heuristic because Pro R19 persists a
//     separate assistant row per agent-loop iteration (every request counts).
//   • Every user-facing string goes through AppLocalized / LKey so the page
//     follows the in-app and system language.
//
// The chat-local TokenUsageSheet (cost / context / search / speed) is kept
// separate and unchanged in purpose.
//
// Data path note: every number here comes from SQLite message rows
// (`ChatStore.shared.fetchUsageRows`, the same table as
// `ChatStore.shared.fetchUsageStats()`), never from the child-agent usage
// ledger — so the ledger can never be double-counted on this page.

// MARK: - ViewModel

@MainActor
final class UsageCountingSettings: ObservableObject {
    static let shared = UsageCountingSettings()
    private static let sinceKey = "usageStats.countingSinceMs.v1"
    private static let hideKey = "usageStats.hideDeletedProviders.v1"
    @Published private(set) var scope: UsageCountingScope

    private init() {
        let d = UserDefaults.standard
        scope = UsageCountingScope(sinceMs: (d.object(forKey: Self.sinceKey) as? NSNumber)?.int64Value,
                                   hideDeletedProviders: d.bool(forKey: Self.hideKey))
    }

    func setStart(_ date: Date?) {
        let cutoff = date.map { Int64(($0.timeIntervalSince1970 * 1000).rounded()) }
        guard scope.sinceMs != cutoff else { return }
        if let cutoff { UserDefaults.standard.set(cutoff, forKey: Self.sinceKey) }
        else { UserDefaults.standard.removeObject(forKey: Self.sinceKey) }
        scope.sinceMs = cutoff
        WidgetSnapshotCoordinator.shared.scheduleWrite(reason: "usage-period", urgent: true)
    }

    func setHideDeleted(_ value: Bool) {
        guard scope.hideDeletedProviders != value else { return }
        UserDefaults.standard.set(value, forKey: Self.hideKey)
        scope.hideDeletedProviders = value
        WidgetSnapshotCoordinator.shared.scheduleWrite(reason: "usage-providers", urgent: true)
    }
}

/// The home list observes this small value rather than observing the whole
/// widget coordinator or the provider store. No per-row DB reads on scroll.
@MainActor
final class HomeUsageSummary: ObservableObject {
    static let shared = HomeUsageSummary()
    @Published private(set) var value: WidgetUsageTotal?
    func publish(_ next: WidgetUsageTotal?) {
        if value != next { value = next }
    }
}

struct HomeUsageCard: View {
    @ObservedObject private var summary = HomeUsageSummary.shared
    let openUsage: () -> Void

    var body: some View {
        Button(action: openUsage) {
            HStack(spacing: 8) {
                Image(systemName: "chart.line.uptrend.xyaxis").foregroundColor(.accentColor)
                Text(LKey("Today"))
                Text(LKey("Token Usage")).foregroundColor(.secondary)
                Spacer(minLength: 4)
                Text(verbatim: summary.value?.currentTotal(at: Date()).map(UsageFormat.tokens) ?? "—")
                    .monospacedDigit().privacySensitive()
                Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundColor(.secondary)
            }
            .font(.subheadline)
            .padding(.horizontal, 12)
            .frame(minHeight: 44)
            .background(Color(UIColor.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 12))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

@MainActor
final class UsageStatsViewModel: ObservableObject {
    /// Remembered per device (design §5.1, §3.3): range, dimension, exact ids.
    @Published var range: UsageRange {
        didSet { UserDefaults.standard.set(range.rawValue, forKey: Self.rangeKey); reload() }
    }
    @Published var groupBy: UsageGroupBy {
        didSet { UserDefaults.standard.set(groupBy.rawValue, forKey: Self.groupByKey); reload() }
    }
    @Published var exactModelIds: Bool {
        didSet { UserDefaults.standard.set(exactModelIds, forKey: Self.exactKey); reload() }
    }

    @Published private(set) var report: UsageReport?
    /// False when no stored row counts in ANY range (the first-run empty state).
    @Published private(set) var hasAnyUsage = true
    @Published private(set) var isLoading = false

    private static let rangeKey = "usageStats.range"
    private static let groupByKey = "usageStats.groupBy"
    private static let exactKey = "usageStats.exactModelIds"
    /// One serialized worker for the view. New taps update the generation and
    /// are coalesced by the worker instead of starting another SQLite query.
    private var loadCoordinator: Task<Void, Never>?
    private var loadGeneration = 0
    private var cachedHasAnyUsage: Bool?
    /// Rows and reports are cached for the lifetime of the current page. A
    /// provider/model toggle reuses the same bounded SQLite result and only
    /// recomputes the lightweight grouping on the detached worker.
    private struct ReportCacheKey: Hashable {
        let range: String
        let groupBy: String
        let exactModelIds: Bool
        let sinceMs: Int64?
        let hideDeletedProviders: Bool
    }
    private var cachedRows: [String: [UsageRow]] = [:]
    private var cachedReports: [ReportCacheKey: UsageReport] = [:]
    private let reloadDebounceNanoseconds: UInt64 = 120_000_000

    init() {
        let d = UserDefaults.standard
        range = d.string(forKey: Self.rangeKey).flatMap(UsageRange.init(rawValue:)) ?? .last7Days
        groupBy = d.string(forKey: Self.groupByKey).flatMap(UsageGroupBy.init(rawValue:)) ?? .provider
        exactModelIds = d.bool(forKey: Self.exactKey)
    }

    func reload() {
        loadGeneration += 1
        isLoading = true
        startLoadCoordinatorIfNeeded()
    }

    /// Explicit refresh invalidates the page-lifetime positive empty-state
    /// cache. Range/group taps use `reload()` and keep a known `true` answer.
    func refresh() {
        cachedHasAnyUsage = nil
        cachedRows.removeAll(keepingCapacity: true)
        cachedReports.removeAll(keepingCapacity: true)
        reload()
    }

    private func startLoadCoordinatorIfNeeded() {
        guard loadCoordinator == nil else { return }
        loadCoordinator = Task { [weak self] in
            await self?.runLoadCoordinator()
        }
    }

    /// The pure report, computed on a background thread.
    nonisolated static func aggregate(_ rows: [UsageRow], _ query: UsageQuery) async -> UsageReport {
        await Task.detached(priority: .userInitiated) {
            UsageAggregator.report(rows: rows, query: query)
        }.value
    }

    /// Range / grouping query for this device. `loadLiveProviders()` fills the
    /// provider instances and model types the report uses for attribution.
    private func makeQuery(range: UsageRange) -> UsageQuery {
        var query = UsageQuery(range: range, timeZone: .current, now: Date())
        query.groupBy = groupBy
        query.exactModelId = exactModelIds
        query.firstWeekday = Calendar.current.firstWeekday
        // Pro R19 persists one assistant row per agent-loop iteration, so a
        // missing `scope` does not mean "final reply only" here.
        query.countsLegacyTurnFinalRows = false
        query.countingScope = UsageCountingSettings.shared.scope
        query.loadLiveProviders()
        return query
    }

    func load(generation: Int? = nil) async {
        if let generation {
            // Kept for source compatibility with standalone callers. The
            // coordinator owns normal UI loads; a stale direct call is a no-op.
            await performLoad(generation: generation)
            return
        }
        reload()
        await loadCoordinator?.value
    }

    private func runLoadCoordinator() async {
        while !Task.isCancelled {
            let generation = loadGeneration
            do {
                try await Task.sleep(nanoseconds: reloadDebounceNanoseconds)
            } catch {
                return
            }
            guard generation == loadGeneration else { continue }
            await performLoad(generation: generation)
            // If a tap arrived while the SQL/aggregation was in flight, loop
            // without launching a second worker. The next iteration debounces
            // the latest selection and keeps all database work serialized.
            if generation == loadGeneration {
                isLoading = false
                loadCoordinator = nil
                return
            }
        }
        if loadCoordinator != nil { loadCoordinator = nil }
    }

    private func performLoad(generation: Int) async {
        let query = makeQuery(range: range)
        // [T-usage-page-perf] Only the rows the range can contain are read
        // (inside the ChatStore actor, briefly); parsing and aggregating them
        // runs off that actor, so a running agent's message writes and sync
        // marking no longer queue behind a big history on every range switch.
        let since = UsageAggregator.boundedRangeStart(query)
        let key = ReportCacheKey(range: query.range.rawValue, groupBy: query.groupBy.rawValue,
                                 exactModelIds: query.exactModelId,
                                 sinceMs: query.countingScope.sinceMs,
                                 hideDeletedProviders: query.countingScope.hideDeletedProviders)
        if let cached = cachedReports[key] {
            guard !Task.isCancelled, generation == loadGeneration else { return }
            report = cached
            hasAnyUsage = await resolveHasAnyUsage(result: cached, query: query, generation: generation)
            guard !Task.isCancelled, generation == loadGeneration else { return }
            return
        }
        let rows: [UsageRow]
        if let cached = cachedRows[query.range.rawValue] {
            rows = cached
        } else {
            let fetched = await ChatStore.shared.fetchUsageRows(since: since)
            guard !Task.isCancelled, generation == loadGeneration else { return }
            cachedRows[query.range.rawValue] = fetched
            rows = fetched
        }
        guard !Task.isCancelled, generation == loadGeneration else { return }
        // Build both presentations from one row snapshot. The selected report
        // is published below; the alternate is ready before the next tap, so a
        // provider/model toggle never starts another SQLite read or expensive
        // full-history parse.
        var alternateQuery = query
        alternateQuery.groupBy = query.groupBy == .provider ? .model : .provider
        async let selectedResult = Self.aggregate(rows, query)
        async let alternateResult = Self.aggregate(rows, alternateQuery)
        let (result, alternate) = await (selectedResult, alternateResult)
        guard !Task.isCancelled, generation == loadGeneration else { return }
        // The first-run empty state needs to know whether ANY range has a
        // counted row; ALL answers that directly (no counted row → no range).
        let any = await resolveHasAnyUsage(result: result, query: query, generation: generation)
        guard !Task.isCancelled, generation == loadGeneration else { return }
        cachedReports[key] = result
        let alternateKey = ReportCacheKey(range: alternateQuery.range.rawValue,
                                          groupBy: alternateQuery.groupBy.rawValue,
                                          exactModelIds: alternateQuery.exactModelId,
                                          sinceMs: alternateQuery.countingScope.sinceMs,
                                          hideDeletedProviders: alternateQuery.countingScope.hideDeletedProviders)
        cachedReports[alternateKey] = alternate
        report = result
        hasAnyUsage = any
    }

    private func resolveHasAnyUsage(result: UsageReport, query: UsageQuery, generation: Int) async -> Bool {
        var any = result.range != nil && (result.activeDays > 0 || result.totals.total > 0)
        if query.countingScope != UsageCountingScope() {
            // A period with zero qualifying rows is not a first-run database.
            // Never reuse the unfiltered EXISTS cache for a filtered population.
            any = true
        } else if query.range == .all {
            any = result.range != nil
            if any { cachedHasAnyUsage = true }
        } else if any {
            cachedHasAnyUsage = true
        } else if let cachedHasAnyUsage {
            any = cachedHasAnyUsage
        } else {
            any = await hasAnyUsageAcrossAllTime(generation: generation)
        }
        return any
    }

    /// Share the first all-time check across overlapping loads. Cancelling a
    /// waiter must not launch another full-history SQLite read for the next
    /// fast range tap.
    private func hasAnyUsageAcrossAllTime(generation: Int) async -> Bool {
        if let cachedHasAnyUsage { return cachedHasAnyUsage }
        let result = await ChatStore.shared.hasUsageRows()
        // `hasUsageRows()` mirrors the stored-row validity rules without
        // decoding the whole history. Cache only a positive result; an empty
        // store can acquire its first usage row while this view is alive.
        if result, generation == loadGeneration { cachedHasAnyUsage = true }
        return result
    }
}

// MARK: - Formatting

enum UsageFormat {
    /// "850", "12.4k", "3.1M", "4M", "1.2B" — one format for every number on
    /// the page. A whole value never carries a trailing ".0" (Minis Bot shows
    /// "4M" / "292.6k", not "4.0M" / "292.6k.0").
    static func tokens(_ n: Int64) -> String {
        switch n {
        case 1_000_000_000...: return trimmed(Double(n) / 1_000_000_000) + "B"
        case 1_000_000...: return trimmed(Double(n) / 1_000_000) + "M"
        case 1_000...: return trimmed(Double(n) / 1_000) + "k"
        default: return "\(n)"
        }
    }

    /// One decimal, then drop a trailing ".0".
    private static func trimmed(_ value: Double) -> String {
        let s = String(format: "%.1f", value)
        return s.hasSuffix(".0") ? String(s.dropLast(2)) : s
    }

    /// "93.3%", "100%" — at most one decimal, trailing ".0" removed.
    static func percent(_ x: Double) -> String {
        trimmed(x * 100) + "%"
    }

    static func bucketLabel(_ start: Date, granularity: String?) -> String {
        let f: DateFormatter
        switch granularity {
        case "hour": f = hourFormatter
        case "month": f = monthFormatter
        default: f = dayFormatter
        }
        return f.string(from: start)
    }

    private static let hourFormatter: DateFormatter = {
        let f = DateFormatter()
        f.setLocalizedDateFormatFromTemplate("j")
        return f
    }()
    private static let monthFormatter: DateFormatter = {
        let f = DateFormatter()
        f.setLocalizedDateFormatFromTemplate("yMMM")
        return f
    }()
    private static let dayFormatter: DateFormatter = {
        let f = DateFormatter()
        f.setLocalizedDateFormatFromTemplate("MMMd")
        return f
    }()

    static func providerName(_ key: String) -> String {
        if key == "unknown" { return AppLocalized("Unknown") }
        return ProviderType(rawValue: key)?.displayName ?? key
    }
}

// MARK: - View

struct UsageStatsView: View {
    @StateObject private var vm = UsageStatsViewModel()
    @ObservedObject private var counting = UsageCountingSettings.shared
    @State private var confirmNewPeriod = false
    @State private var selectedBucket: Date?
    @State private var showAllGroups = false

    var body: some View {
        ZStack(alignment: .top) {
            List {
                Section {
                    Picker(LKey("Range"), selection: $vm.range) {
                        Text(LKey("Today")).tag(UsageRange.today)
                        Text(LKey("7 Days")).tag(UsageRange.last7Days)
                        Text(LKey("30 Days")).tag(UsageRange.last30Days)
                        Text(LKey("All")).tag(UsageRange.all)
                    }
                    .pickerStyle(.segmented)
                    .listRowBackground(Color.clear)
                    .listRowInsets(EdgeInsets())
                }

                if !vm.hasAnyUsage {
                    Section {
                        Text(AppLocalized("No usage data yet. Start a conversation to see token statistics here."))
                            .foregroundColor(.secondary)
                    }
                } else if let report = vm.report {
                    if report.totals.total == 0 && report.activeDays == 0 {
                        Section {
                            Text(AppLocalized("No usage in this period"))
                                .foregroundColor(.secondary)
                            if vm.range != .all {
                                Button {
                                    vm.range = .all
                                } label: {
                                    Text(LKey("Show all time"))
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                        .contentShape(Rectangle())
                                }
                                .buttonStyle(.borderless)
                                .id(vm.range)
                            }
                        }
                    } else {
                        overviewSection(report)
                        trendSection(report)
                        groupsSection(report)
                    }
                    notesSection(report)
                }
                countingSection
            }

        }
        .navigationTitle(LKey("Usage"))
        .navigationBarTitleDisplayMode(.inline)
        .task { await vm.load() }
        .onChange(of: vm.range) { _ in selectedBucket = nil; showAllGroups = false }
        .onChange(of: vm.groupBy) { _ in showAllGroups = false }
        .onChange(of: counting.scope) { _ in
            selectedBucket = nil
            showAllGroups = false
            vm.refresh()
        }
        .onReceive(ProviderConfigStore.shared.$config.map { Set($0.instances.map(\.id)) }
            .removeDuplicates().dropFirst()) { _ in vm.refresh() }
        .alert(AppLocalized("Start a new period?"), isPresented: $confirmNewPeriod) {
            Button(AppLocalized("Cancel"), role: .cancel) {}
            Button(AppLocalized("Start a new period")) { counting.setStart(Date()) }
        } message: {
            Text(AppLocalized("Only usage from now on is counted. Nothing is deleted: “Count all usage again” brings the earlier usage back."))
        }
        // Today's range ends at local midnight: a new day, or a new time zone,
        // moves every bucket (design §7.4).
        .onReceive(NotificationCenter.default.publisher(for: .NSCalendarDayChanged)) { _ in vm.refresh() }
        .onReceive(NotificationCenter.default.publisher(for: .NSSystemTimeZoneDidChange)) { _ in vm.refresh() }
    }

    private var countingSection: some View {
        Section {
            Button { confirmNewPeriod = true } label: {
                VStack(alignment: .leading, spacing: 4) {
                    Text(LKey("Start a new period")).foregroundColor(.accentColor)
                    Text(countingSubtitle).font(.caption).foregroundColor(.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            if counting.scope.sinceMs != nil {
                Button(AppLocalized("Count all usage again")) { counting.setStart(nil) }
            }
            Toggle(isOn: Binding(get: { counting.scope.hideDeletedProviders }, set: { counting.setHideDeleted($0) })) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(LKey("Hide deleted providers"))
                    Text(AppLocalized("Leave out usage of providers you removed in Settings → Manage Providers."))
                        .font(.caption).foregroundColor(.secondary)
                }
            }
        } header: {
            Text(LKey("Counting"))
        } footer: {
            Text(AppLocalized("Usage is worked out from your chats each time this page opens. These choices only change what is counted on this device; no chat or figure is deleted."))
        }
    }

    private var countingSubtitle: String {
        guard let ms = counting.scope.sinceMs else {
            return AppLocalized("Count from now on, e.g. at the start of a billing cycle.")
        }
        let date = Date(timeIntervalSince1970: Double(ms) / 1000)
        return String(format: AppLocalized("Counting since %@. Tap to start again from now."),
                      date.formatted(date: .abbreviated, time: .standard))
    }

    // MARK: Overview

    @ViewBuilder
    private func overviewSection(_ r: UsageReport) -> some View {
        let t = r.totals
        Section {
            VStack(alignment: .leading, spacing: 6) {
                Text(LKey("Total tokens"))
                    .font(.subheadline)
                    .foregroundColor(.secondary)
                Text(verbatim: UsageFormat.tokens(t.total))
                    .font(.system(size: 34, weight: .bold, design: .rounded))
                    .monospacedDigit()
                Text(AppLocalized("Non-cached \(UsageFormat.tokens(t.nonCached))"))
                    .font(.subheadline)
                    .foregroundColor(.secondary)
                HStack(spacing: 12) {
                    if let avg = r.dailyAvg {
                        Text(AppLocalized("Daily avg \(UsageFormat.tokens(Int64(avg.rounded())))"))
                    }
                    Text(AppLocalized("Active days \(r.activeDays)/\(r.calendarDays)"))
                }
                .font(.caption)
                .foregroundColor(.secondary)
            }
            .padding(.vertical, 4)
            .accessibilityElement(children: .combine)

            breakdownBar(t)

            // Cache hit rate over cache-reporting rows only; hidden below a 5%
            // basis (design §2.3), and "—" when no row reports a cache.
            let rate = (t.cacheBasis ?? 0) >= 0.05 ? t.hitRate : nil
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(LKey("Cache Hit Rate"))
                Spacer(minLength: 8)
                VStack(alignment: .trailing, spacing: 2) {
                    Text(verbatim: rate.map(UsageFormat.percent) ?? "—")
                        .monospacedDigit()
                    if rate != nil, let basis = t.cacheBasis, basis < 0.995 {
                        Text(AppLocalized("Based on \(UsageFormat.percent(basis)) of input"))
                            .font(.caption2)
                            .foregroundColor(.secondary)
                    }
                }
            }
        }
    }

    private func breakdownBar(_ t: UsageReport.Totals) -> some View {
        let parts: [(key: String, value: Int64, color: Color)] = [
            ("Input", t.input, .blue),
            ("Cache Write", t.cacheWrite, .orange),
            ("Cache Read", t.cacheRead, .blue.opacity(0.35)),
            ("Output", t.output, .green),
        ]
        let total = max(Double(t.total), 1)
        return VStack(alignment: .leading, spacing: 8) {
            GeometryReader { geo in
                HStack(spacing: 1) {
                    ForEach(parts.indices, id: \.self) { i in
                        if parts[i].value > 0 {
                            parts[i].color
                                .frame(width: max(2, geo.size.width * Double(parts[i].value) / total))
                        }
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: 4))
            }
            .frame(height: 10)
            // Legend with values: the split never depends on color alone.
            LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], alignment: .leading, spacing: 4) {
                ForEach(parts.indices, id: \.self) { i in
                    HStack(spacing: 6) {
                        Circle().fill(parts[i].color).frame(width: 8, height: 8)
                        Text(LKey(parts[i].key))
                        Spacer(minLength: 4)
                        Text(verbatim: UsageFormat.tokens(parts[i].value))
                            .monospacedDigit()
                            .foregroundColor(.secondary)
                    }
                    .font(.caption)
                    .accessibilityElement(children: .combine)
                }
            }
        }
        .padding(.vertical, 4)
    }

    // MARK: Trend

    @ViewBuilder
    private func trendSection(_ r: UsageReport) -> some View {
        let selected = selectedBucket.flatMap { s in r.series.first { $0.start == s } }
        let peak = r.series.max { $0.total < $1.total }
        let summary = peak.map {
            AppLocalized("Total \(UsageFormat.tokens(r.totals.total)), highest \(UsageFormat.tokens($0.total)) on \(UsageFormat.bucketLabel($0.start, granularity: r.granularity))")
        } ?? AppLocalized("Total \(UsageFormat.tokens(r.totals.total))")
        Section {
            VStack(alignment: .leading, spacing: 8) {
                Group {
                    if let selected {
                        Text(verbatim: "\(UsageFormat.bucketLabel(selected.start, granularity: r.granularity)) · \(UsageFormat.tokens(selected.total))")
                    } else {
                        Text(verbatim: " ")
                    }
                }
                .font(.caption.weight(.semibold))
                .monospacedDigit()

                UsageTrendChart(series: r.series, granularity: r.granularity, selectedBucket: $selectedBucket)
                    .frame(height: 190)
                    .accessibilityElement(children: .contain)
                    .accessibilityLabel(Text(LKey("Usage trend")))
                    .accessibilityValue(Text(verbatim: summary))
            }
            .padding(.vertical, 4)
        }
    }

    // MARK: Groups

    @ViewBuilder
    private func groupsSection(_ r: UsageReport) -> some View {
        let shown = showAllGroups ? r.groups : Array(r.groups.prefix(8))
        let hidden = r.groups.count - shown.count
        Section {
            Picker(LKey("Group by"), selection: $vm.groupBy) {
                Text(LKey("By provider")).tag(UsageGroupBy.provider)
                Text(LKey("By model")).tag(UsageGroupBy.model)
            }
            .pickerStyle(.segmented)
            if vm.groupBy == .model {
                Toggle(isOn: $vm.exactModelIds) {
                    Text(LKey("Exact model IDs"))
                }
            }
            ForEach(shown, id: \.key) { g in
                groupRow(g, total: r.totals.total)
            }
            if hidden > 0 {
                Button {
                    showAllGroups = true
                } label: {
                    Text(AppLocalized("Other (\(hidden))"))
                }
                .buttonStyle(SettingsRowButtonStyle())
                .listRowInsets(EdgeInsets())
            }
        }
    }

    private func groupLabel(_ g: UsageGroup) -> String {
        if vm.groupBy == .provider { return UsageFormat.providerName(g.key) }
        if vm.exactModelIds, let raw = g.rawIds?.first, !raw.isEmpty { return raw }
        return g.label ?? AppLocalized("Model unknown")
    }

    private func childLabel(_ c: UsageGroup) -> String {
        if vm.groupBy == .model { return UsageFormat.providerName(c.key) }
        switch c.key {
        case "removed": return AppLocalized("Removed instances")
        case "unrecorded": return AppLocalized("Instance not recorded")
        default: return c.label ?? c.key
        }
    }

    @ViewBuilder
    private func groupRow(_ g: UsageGroup, total: Int64) -> some View {
        let share = total > 0 ? Double(g.total) / Double(total) : 0
        let rawIds = vm.groupBy == .model && !vm.exactModelIds ? (g.rawIds ?? []) : []
        let label = VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(verbatim: groupLabel(g)).lineLimit(1)
                Spacer()
                Text(verbatim: UsageFormat.tokens(g.total)).monospacedDigit()
                Text(verbatim: UsageFormat.percent(share))
                    .monospacedDigit()
                    .foregroundColor(.secondary)
                    .frame(minWidth: 40, alignment: .trailing)
            }
            ProgressView(value: min(max(share, 0), 1))
                .progressViewStyle(LinearProgressViewStyle(tint: .accentColor))
                .accessibilityHidden(true)
        }
        .accessibilityElement(children: .combine)
        .accessibilityValue(Text(verbatim: UsageFormat.tokens(g.total) + " · " + UsageFormat.percent(share)))
        if g.children.isEmpty && rawIds.count <= 1 && g.hitRate == nil {
            label
        } else {
            DisclosureGroup {
                if let rate = g.hitRate {
                    CompatLabeledContent(content: {
                        Text(verbatim: UsageFormat.percent(rate)).monospacedDigit()
                    }, label: {
                        Text(LKey("Cache Hit Rate"))
                    })
                }
                ForEach(g.children, id: \.key) { c in
                    CompatLabeledContent(content: {
                        Text(verbatim: UsageFormat.tokens(c.total)).monospacedDigit()
                    }, label: {
                        Text(verbatim: childLabel(c))
                    })
                }
                if rawIds.count > 1 || (rawIds.count == 1 && rawIds[0] != g.label) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(LKey("Raw model IDs"))
                            .font(.caption)
                            .foregroundColor(.secondary)
                        ForEach(rawIds, id: \.self) { id in
                            Text(verbatim: id)
                                .font(.caption.monospaced())
                                .textSelection(.enabled)
                        }
                    }
                }
            } label: {
                label
            }
        }
    }

    // MARK: Notes

    @ViewBuilder
    private func notesSection(_ r: UsageReport) -> some View {
        Section {
            if r.legacyTurnFinalRows > 0 {
                Label(AppLocalized("Older iOS records count only the final reply of each turn, so usage from before this update reads low."),
                      systemImage: "info.circle")
            }
            Text(AppLocalized("Based on chats you still have; deleted chats are not counted."))
            Text(AppLocalized("Excludes background calls such as titles and compaction."))
        }
        .font(.footnote)
        .foregroundColor(.secondary)
    }
}

// MARK: - Bar chart (plain SwiftUI; no Swift Charts dependency)

/// One column per report bucket, proportional to its total. Tapping a column
/// selects it (tap again to clear); the selected bucket's label + total is
/// shown above the chart by `UsageStatsView`. Each column is its own
/// accessibility element carrying the bucket date and exact token count.
private struct UsageTrendChart: View {
    let series: [UsageReport.Bucket]
    let granularity: String?
    @Binding var selectedBucket: Date?

    private let plotHeight: CGFloat = 160

    var body: some View {
        let peak = max(series.map(\.total).max() ?? 0, 1)
        HStack(alignment: .top, spacing: 8) {
            VStack(alignment: .trailing) {
                Text(verbatim: UsageFormat.tokens(peak))
                Spacer(minLength: 0)
                Text(verbatim: UsageFormat.tokens(peak / 2))
                Spacer(minLength: 0)
                Text(verbatim: "0")
            }
            .font(.caption2)
            .foregroundColor(.secondary)
            .monospacedDigit()
            .frame(height: plotHeight)

            VStack(spacing: 6) {
                GeometryReader { geo in
                    HStack(alignment: .bottom, spacing: series.count > 31 ? 1 : 3) {
                        ForEach(series, id: \.start) { b in
                            let isSelected = b.start == selectedBucket
                            let ratio = max(0, min(1, Double(b.total) / Double(peak)))
                            VStack(spacing: 0) {
                                Spacer(minLength: 0)
                                RoundedRectangle(cornerRadius: 2)
                                    .fill(Color.accentColor.opacity(isSelected ? 1 : 0.55))
                                    .frame(height: b.total > 0 ? max(2, plotHeight * CGFloat(ratio)) : 0)
                            }
                            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
                            .contentShape(Rectangle())
                            .onTapGesture {
                                selectedBucket = isSelected ? nil : b.start
                            }
                            .accessibilityElement(children: .ignore)
                            .accessibilityLabel(Text(verbatim: UsageFormat.bucketLabel(b.start, granularity: granularity)))
                            .accessibilityValue(Text(verbatim: UsageFormat.tokens(b.total)))
                            .accessibilityAddTraits(.isButton)
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
                    .overlay(alignment: .top) {
                        Rectangle()
                            .fill(Color.secondary.opacity(0.25))
                            .frame(height: 1)
                    }
                }
                .frame(height: plotHeight)

                axisLabels
            }
        }
    }

    @ViewBuilder
    private var axisLabels: some View {
        HStack(spacing: 4) {
            if let first = series.first {
                Text(verbatim: UsageFormat.bucketLabel(first.start, granularity: granularity))
            }
            Spacer(minLength: 4)
            if series.count >= 3 {
                Text(verbatim: UsageFormat.bucketLabel(series[series.count / 2].start, granularity: granularity))
                Spacer(minLength: 4)
            }
            if series.count >= 2, let last = series.last {
                Text(verbatim: UsageFormat.bucketLabel(last.start, granularity: granularity))
            }
        }
        .font(.caption2)
        .foregroundColor(.secondary)
        .lineLimit(1)
    }
}
