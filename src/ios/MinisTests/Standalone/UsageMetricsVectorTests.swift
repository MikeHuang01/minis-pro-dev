// [T-usage-metrics] Executable harness for the ported usage aggregation layer.
//
// Extracts the shipping Foundation-only `// BEGIN UsageReport … // END
// UsageReport` block from Agent/Chat/ChatStore+UsageStats.swift and runs the
// 44 shared OpenMinis vectors (src/shared/usage/usage_test_vectors.json) from
// Fixtures/usage_test_vectors.json against it:
//   • parse_stored  (S01–S02) — lenient stored-JSON parsing
//   • model_key     (M01)     — merge-key / exact-ID key normalisation
//   • report        (R01–R26) — totals, non-cached, hit rate + basis, daily
//                               average over calendar days, active days,
//                               range boundaries, DST, buckets, provider/model
//                               grouping, exact-ID mode, instance children.
// No network, no database, no UI. Pro R19's StoredTokenUsage lacks the
// optional cacheReported/copied/scope/reasoningTokens keys, but the parser is
// lenient over stored JSON text, so the shipped code is exercised as-is.
//
// Run: cd src/ios/MinisTests/Standalone && swift UsageMetricsVectorTests.swift
// (or `swift src/ios/MinisTests/Standalone/UsageMetricsVectorTests.swift` from
// the repo root). Needs `swift` in PATH.

import Foundation

var failures = 0
func check(_ label: String, _ ok: Bool) {
    if ok { print("  ✅ \(label)") } else { print("  ❌ \(label)"); failures += 1 }
}

let standaloneDir = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
let iosRoot = standaloneDir.deletingLastPathComponent().deletingLastPathComponent()
let storeSource = (try? String(contentsOf: iosRoot.appendingPathComponent("Agent/Chat/ChatStore+UsageStats.swift"), encoding: .utf8)) ?? ""
let vectorsURL = standaloneDir.appendingPathComponent("Fixtures/usage_test_vectors.json")

check("ChatStore+UsageStats.swift readable", !storeSource.isEmpty)
check("usage_test_vectors.json readable", (try? Data(contentsOf: vectorsURL)) != nil)

guard let begin = storeSource.range(of: "// BEGIN UsageReport"),
      let end = storeSource.range(of: "// END UsageReport", range: begin.upperBound..<storeSource.endIndex) else {
    print("❌ could not locate BEGIN/END UsageReport markers")
    exit(1)
}
let pureBlock = String(storeSource[begin.upperBound..<end.lowerBound])
check("pure block has no UIKit / ChatStore / ProviderConfigStore dependency",
      !pureBlock.contains("ProviderConfigStore") && !pureBlock.contains("ChatStore.") && !pureBlock.contains("UIKit"))
check("existing fetchUsageStats/fetchMostUsedModelId retained for callers",
      storeSource.contains("func fetchUsageStats() -> [UsageRecord]")
      && storeSource.contains("func fetchMostUsedModelId(since date: Date) -> String?")
      && storeSource.contains("func fetchUsageRows(since: Date? = nil) -> [UsageRow]")
      && storeSource.contains("func loadLiveProviders(from store: ProviderConfigStore = .shared)"))
check("Pro page opts out of the legacy final-reply heuristic (every iteration row counts)",
      storeSource.contains("var countsLegacyTurnFinalRows = true")
      && (try? String(contentsOf: iosRoot.appendingPathComponent("Views/Chat/UsageStatsView.swift"), encoding: .utf8))?.contains("query.countsLegacyTurnFinalRows = false") == true)

let childSource = #"""
import Foundation

var checks = 0
var failed = 0
func expect(_ ok: Bool, _ label: String) {
    if ok { checks += 1 } else { failed += 1; print("FAIL \(label)") }
}

func isoDate(_ s: String) -> Date? {
    let f = ISO8601DateFormatter()
    f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    if let d = f.date(from: s) { return d }
    f.formatOptions = [.withInternetDateTime]
    return f.date(from: s)
}
func num(_ v: Any?) -> Double? {
    guard let n = v as? NSNumber else { return nil }
    return n.doubleValue
}
func int64(_ v: Any?) -> Int64? {
    guard let n = v as? NSNumber else { return nil }
    return n.int64Value
}
func int(_ v: Any?) -> Int? {
    guard let n = v as? NSNumber else { return nil }
    return n.intValue
}
func isNull(_ v: Any?) -> Bool { v == nil || v is NSNull }
/// The shared vectors name the week start symbolically ("monday"); the
/// shipping query stores it as Calendar.firstWeekday (1 = Sunday … 7 =
/// Saturday). Translate both forms so a symbolic option is never silently
/// replaced by the runner's own locale.
func firstWeekdayNumber(_ value: Any?) -> Int? {
    if let n = value as? Int { return n }
    guard let s = value as? String else { return nil }
    switch s.lowercased() {
    case "sunday": return 1
    case "monday": return 2
    case "tuesday": return 3
    case "wednesday": return 4
    case "thursday": return 5
    case "friday": return 6
    case "saturday": return 7
    default: return nil
    }
}

let args = CommandLine.arguments
guard args.count > 1,
      let data = FileManager.default.contents(atPath: args[1]),
      let obj = try? JSONSerialization.jsonObject(with: data),
      let root = obj as? [String: Any],
      let cases = root["cases"] as? [[String: Any]] else {
    print("FAIL cannot load vectors")
    exit(1)
}

var reportCases = 0
var parseCases = 0
var keyCases = 0

// Exercise the shipping aggregation, not a separate test implementation.
do {
    let noon = isoDate("2026-03-08T12:00:00Z")!
    let boundary = Int64(noon.timeIntervalSince1970 * 1000)
    var query = UsageQuery(range: .today, timeZone: TimeZone(identifier: "America/New_York")!, now: noon)
    query.liveInstances = ["live": (type: "openai", name: "same name")]
    func fixture(_ id: String?, _ offset: Int64, _ json: String = "{\"inputTokens\":10}") -> UsageRow {
        UsageRow(atMs: boundary + offset, sessionId: "s", modelId: "same model", sessionModelId: nil,
                 modelDisplayName: nil, providerType: "openai", providerInstanceId: id, usageText: json)
    }
    let rows = [fixture("live", -1), fixture("live", 0), fixture("gone", 1, "{\"cacheReadTokens\":90}"),
                fixture(nil, 2), fixture("", 3), fixture("live", 4, "{\"inputTokens\":5,\"copied\":true}"),
                fixture("gone", 5, "bad json")]
    func verifyScope(_ expected: Int64, _ label: String) {
        let report = UsageAggregator.report(rows: rows, query: query)
        expect(report.totals.total == expected && report.groups.reduce(Int64(0)) { $0 + $1.total } == expected,
               "scope: groups and totals " + label)
        expect(report.series.count == 23 && report.series.reduce(Int64(0)) { $0 + $1.total } == expected,
               "scope: local DST buckets " + label)
        expect(UsageAggregator.todayTotal(rows: rows, query: query) == expected, "scope: widget and home " + label)
    }
    verifyScope(130, "default")
    query.countingScope.sinceMs = boundary
    verifyScope(120, "inclusive cutoff")
    expect(UsageAggregator.boundedRangeStart(query) == noon, "scope: SQL starts at the period cutoff")
    query.countingScope.hideDeletedProviders = true
    verifyScope(30, "only known removed instances excluded")
    expect(UsageAggregator.report(rows: rows, query: query).totals.hitDen == 0,
           "scope: excluded cache rows do not affect cohorts")
    query.groupBy = .model
    verifyScope(30, "model grouping")
    query.countingScope.sinceMs = nil
    verifyScope(40, "restore all time without changing provider filter")
    query.liveInstances["gone"] = (type: "openai", name: "same name")
    verifyScope(130, "restored provider")
    query.range = .all
    query.countingScope.sinceMs = boundary + 100
    expect(UsageAggregator.report(rows: rows, query: query).range == nil, "scope: empty new period")
}

for c in cases {
    let kind = c["kind"] as? String ?? ""
    let name = c["name"] as? String ?? "?"

    if kind == "parse_stored" {
        parseCases += 1
        guard let records = c["records"] as? [Any],
              let expected = (c["expected"] as? [String: Any])?["results"] as? [[String: Any]],
              records.count == expected.count else { expect(false, "\(name): shape"); continue }
        for (i, rec) in records.enumerated() {
            let text: String?
            if let s = rec as? String {
                text = s
            } else if let o = rec as? [String: Any],
                      let d = try? JSONSerialization.data(withJSONObject: o) {
                text = String(data: d, encoding: .utf8)
            } else {
                text = nil
            }
            let exp = expected[i]
            let valid = (exp["valid"] as? Bool) ?? false
            switch UsageMetrics.parseStored(text) {
            case .row(let r):
                expect(valid, "\(name)[\(i)]: expected invalid but parsed")
                guard valid else { continue }
                expect(r.input == (int(exp["input"]) ?? -1), "\(name)[\(i)]: input")
                expect(r.cacheRead == (int(exp["cacheRead"]) ?? -1), "\(name)[\(i)]: cacheRead")
                expect(r.cacheWrite == (int(exp["cacheWrite"]) ?? -1), "\(name)[\(i)]: cacheWrite")
                expect(r.output == (int(exp["output"]) ?? -1), "\(name)[\(i)]: output")
                if isNull(exp["reasoning"]) { expect(r.reasoning == nil, "\(name)[\(i)]: reasoning nil") }
                else { expect(r.reasoning == int(exp["reasoning"]), "\(name)[\(i)]: reasoning") }
                if isNull(exp["cacheReported"]) { expect(r.cacheReported == nil, "\(name)[\(i)]: cacheReported nil") }
                else { expect(r.cacheReported == (exp["cacheReported"] as? Bool), "\(name)[\(i)]: cacheReported") }
                expect(r.copied == ((exp["copied"] as? Bool) ?? false), "\(name)[\(i)]: copied")
            default:
                expect(!valid, "\(name)[\(i)]: expected valid row")
            }
        }
    } else if kind == "model_key" {
        keyCases += 1
        guard let keys = (c["expected"] as? [String: Any])?["keys"] as? [[String: Any]] else { expect(false, "\(name): shape"); continue }
        for (i, k) in keys.enumerated() {
            guard let id = k["id"] as? String, let key = k["key"] as? String, let exact = k["exactKey"] as? String else { continue }
            expect(UsageMetrics.modelKey(id) == key, "\(name)[\(i)]: modelKey(\(id)) = \(UsageMetrics.modelKey(id)), expected \(key)")
            expect(UsageMetrics.exactModelKey(id) == exact, "\(name)[\(i)]: exactKey(\(id))")
        }
    } else if kind == "report" {
        reportCases += 1
        let records = c["records"] as? [[String: Any]] ?? []
        var rows: [UsageRow] = []
        for rec in records {
            let at = isoDate(rec["at"] as? String ?? "") ?? Date(timeIntervalSince1970: 0)
            let atMs = Int64((at.timeIntervalSince1970 * 1000).rounded())
            var usageText: String?
            if let u = rec["usage"] as? [String: Any], let d = try? JSONSerialization.data(withJSONObject: u) {
                usageText = String(data: d, encoding: .utf8)
            } else if let s = rec["usage"] as? String {
                usageText = s
            }
            rows.append(UsageRow(
                atMs: atMs,
                sessionId: rec["session"] as? String ?? "",
                modelId: rec["modelId"] as? String,
                sessionModelId: rec["sessionModelId"] as? String,
                modelDisplayName: rec["modelDisplayName"] as? String,
                providerType: rec["providerType"] as? String,
                providerInstanceId: rec["providerInstanceId"] as? String,
                usageText: usageText))
        }
        let o = c["options"] as? [String: Any] ?? [:]
        let rangeName = o["range"] as? String ?? ""
        let range: UsageRange
        switch rangeName {
        case "TODAY": range = .today
        case "LAST_7_DAYS": range = .last7Days
        case "LAST_30_DAYS": range = .last30Days
        default: range = .all
        }
        let tz = TimeZone(identifier: o["timezone"] as? String ?? "UTC") ?? TimeZone(secondsFromGMT: 0)!
        let now = isoDate(o["now"] as? String ?? "") ?? Date(timeIntervalSince1970: 0)
        var q = UsageQuery(range: range, timeZone: tz, now: now)
        q.groupBy = (o["groupBy"] as? String) == "model" ? .model : .provider
        q.exactModelId = (o["exactModelId"] as? Bool) ?? false
        q.firstWeekday = firstWeekdayNumber(o["firstWeekday"]) ?? Calendar.current.firstWeekday
        if let arr = o["liveInstances"] as? [[String: Any]] {
            for inst in arr {
                if let id = inst["id"] as? String {
                    q.liveInstances[id] = (type: inst["providerType"] as? String ?? "unknown",
                                           name: inst["name"] as? String ?? "")
                }
            }
        }
        if let arr = o["liveModels"] as? [[String: Any]] {
            for m in arr {
                if let id = m["id"] as? String {
                    q.liveModels.append((id: id, type: m["providerType"] as? String ?? "unknown"))
                }
            }
        } else if let m = o["liveModels"] as? [String: Any], let id = m["id"] as? String {
            q.liveModels.append((id: id, type: m["providerType"] as? String ?? "unknown"))
        }

        let r = UsageAggregator.report(rows: rows, query: q)
        let e = c["expected"] as? [String: Any] ?? [:]

        if let er = e["range"] as? [String: Any] {
            expect(r.range != nil, "\(name): range present")
            if let g = r.range {
                expect(abs(g.start.timeIntervalSince1970 - (isoDate(er["start"] as? String ?? "")?.timeIntervalSince1970 ?? -1)) < 0.001, "\(name): range.start")
                expect(abs(g.end.timeIntervalSince1970 - (isoDate(er["end"] as? String ?? "")?.timeIntervalSince1970 ?? -1)) < 0.001, "\(name): range.end")
            }
        } else {
            expect(r.range == nil, "\(name): range nil")
        }
        expect(r.granularity == (e["granularity"] as? String), "\(name): granularity = \(r.granularity ?? "nil")")
        if let es = e["skipped"] as? [String: Any] {
            expect(r.skipped.copied == (int(es["copied"]) ?? -1), "\(name): skipped.copied \(r.skipped.copied)")
            expect(r.skipped.invalid == (int(es["invalid"]) ?? -1), "\(name): skipped.invalid \(r.skipped.invalid)")
            expect(r.skipped.noUsage == (int(es["noUsage"]) ?? -1), "\(name): skipped.noUsage \(r.skipped.noUsage)")
        }
        if let et = e["totals"] as? [String: Any] {
            let t = r.totals
            expect(t.input == (int64(et["input"]) ?? -1), "\(name): totals.input \(t.input)")
            expect(t.cacheRead == (int64(et["cacheRead"]) ?? -1), "\(name): totals.cacheRead \(t.cacheRead)")
            expect(t.cacheWrite == (int64(et["cacheWrite"]) ?? -1), "\(name): totals.cacheWrite \(t.cacheWrite)")
            expect(t.output == (int64(et["output"]) ?? -1), "\(name): totals.output \(t.output)")
            expect(t.total == (int64(et["total"]) ?? -1), "\(name): totals.total \(t.total)")
            expect(t.nonCached == (int64(et["nonCached"]) ?? -1), "\(name): totals.nonCached \(t.nonCached)")
            expect(t.hitNum == (int64(et["hitNum"]) ?? -1), "\(name): totals.hitNum")
            expect(t.hitDen == (int64(et["hitDen"]) ?? -1), "\(name): totals.hitDen")
            if isNull(et["reasoning"]) { expect(t.reasoning == nil, "\(name): totals.reasoning nil") }
            else { expect(t.reasoning == int64(et["reasoning"]), "\(name): totals.reasoning \(String(describing: t.reasoning))") }
            expect(t.reasoningComplete == ((et["reasoningComplete"] as? Bool) ?? false), "\(name): totals.reasoningComplete")
            if isNull(et["hitRate"]) { expect(t.hitRate == nil, "\(name): totals.hitRate nil") }
            else if let x = num(et["hitRate"]) { expect(t.hitRate != nil && abs(t.hitRate! - x) < 0.00001, "\(name): totals.hitRate \(String(describing: t.hitRate))") }
            if isNull(et["cacheBasis"]) { expect(t.cacheBasis == nil, "\(name): totals.cacheBasis nil") }
            else if let x = num(et["cacheBasis"]) { expect(t.cacheBasis != nil && abs(t.cacheBasis! - x) < 0.00001, "\(name): totals.cacheBasis") }
        }
        expect(r.activeDays == (int(e["activeDays"]) ?? -1), "\(name): activeDays \(r.activeDays)")
        expect(r.sessions == (int(e["sessions"]) ?? -1), "\(name): sessions \(r.sessions)")
        expect(r.calendarDays == (int(e["calendarDays"]) ?? -1), "\(name): calendarDays \(r.calendarDays)")
        if isNull(e["dailyAvg"]) { expect(r.dailyAvg == nil, "\(name): dailyAvg nil") }
        else if let x = num(e["dailyAvg"]) { expect(r.dailyAvg != nil && abs(r.dailyAvg! - x) < 0.00001, "\(name): dailyAvg \(String(describing: r.dailyAvg))") }
        if let es = e["series"] as? [[String: Any]] {
            expect(r.series.count == es.count, "\(name): series.count \(r.series.count) != \(es.count)")
            for (i, x) in es.enumerated() where i < r.series.count {
                let want = isoDate(x["start"] as? String ?? "")?.timeIntervalSince1970 ?? -1
                expect(abs(r.series[i].start.timeIntervalSince1970 - want) < 0.001, "\(name): series[\(i)].start")
                expect(r.series[i].total == (int64(x["total"]) ?? -1), "\(name): series[\(i)].total \(r.series[i].total)")
            }
        }
        if let se = e["seriesEnd"] as? String {
            let want = isoDate(se)?.timeIntervalSince1970 ?? -1
            expect(r.seriesEnd != nil && abs(r.seriesEnd!.timeIntervalSince1970 - want) < 0.001, "\(name): seriesEnd")
        }

        func checkGroup(_ g: UsageGroup, _ eg: [String: Any], _ path: String) {
            expect(g.key == (eg["key"] as? String ?? "\u{0}"), "\(path).key got \(g.key)")
            let label = eg["label"] as? String
            expect(g.label == label, "\(path).label got \(g.label ?? "nil"), expected \(label ?? "nil")")
            expect(g.total == (int64(eg["total"]) ?? -1), "\(path).total got \(g.total)")
            if eg["hitNum"] != nil { expect(g.hitNum == (int64(eg["hitNum"]) ?? -1), "\(path).hitNum") }
            if eg["hitDen"] != nil { expect(g.hitDen == (int64(eg["hitDen"]) ?? -1), "\(path).hitDen") }
            if !isNull(eg["hitRate"]), let x = num(eg["hitRate"]) {
                expect(g.hitRate != nil && abs(g.hitRate! - x) < 0.00001, "\(path).hitRate got \(String(describing: g.hitRate))")
            }
            if let raws = eg["rawIds"] as? [String] {
                expect((g.rawIds ?? []) == raws, "\(path).rawIds got \(g.rawIds ?? [])")
            } else {
                expect(g.rawIds == nil, "\(path).rawIds unexpected \(g.rawIds ?? [])")
            }
            if let ch = eg["children"] as? [[String: Any]] {
                expect(g.children.count == ch.count, "\(path).children.count got \(g.children.count), expected \(ch.count)")
                for (i, x) in ch.enumerated() where i < g.children.count {
                    checkGroup(g.children[i], x, "\(path).children[\(i)]")
                }
            } else {
                expect(g.children.isEmpty, "\(path).children unexpected")
            }
        }
        let egroups = e["groups"] as? [[String: Any]] ?? []
        expect(r.groups.count == egroups.count, "\(name): groups.count \(r.groups.count) != \(egroups.count)")
        for (i, x) in egroups.enumerated() where i < r.groups.count {
            checkGroup(r.groups[i], x, "\(name): groups[\(i)]")
        }
    }
}

expect(reportCases == 26, "26 report vectors present (got \(reportCases))")
expect(parseCases == 2, "2 parse_stored vectors present (got \(parseCases))")
expect(keyCases == 1, "1 model_key vector present (got \(keyCases))")
expect(cases.count == 44, "44 shared vectors total (got \(cases.count))")

if failed > 0 {
    print("FAIL: \(failed) of \(checks) checks failed")
    exit(1)
}
print("PASS: \(checks) assertions across \(cases.count) shared usage vectors")
"""#

let temporary = FileManager.default.temporaryDirectory
    .appendingPathComponent("usage-metrics-vectors-\(UUID().uuidString)")
try? FileManager.default.createDirectory(at: temporary, withIntermediateDirectories: true)
defer { try? FileManager.default.removeItem(at: temporary) }
let mainURL = temporary.appendingPathComponent("main.swift")
let child = "import Foundation\n" + pureBlock + "\n" + childSource
do {
    try child.write(to: mainURL, atomically: true, encoding: .utf8)
} catch {
    check("write extracted vector harness: \(error)", false)
    exit(1)
}

let process = Process()
process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
process.arguments = ["swift", mainURL.path, vectorsURL.path]
do {
    try process.run()
    process.waitUntilExit()
    check("shipping UsageReport block compiles and passes the 44 shared vectors", process.terminationStatus == 0)
} catch {
    check("launch swift child harness: \(error)", false)
}

print("\n\(failures == 0 ? "UsageMetricsVectorTests passed" : "UsageMetricsVectorTests FAILED (\(failures))")")
exit(failures == 0 ? 0 : 1)
