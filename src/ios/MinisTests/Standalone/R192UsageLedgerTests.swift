#!/usr/bin/env swift
// R19.2 N2 usage-ledger executable harness.
//
// Compiles the SHIPPING `UsageLedgerPolicy` / `UsageLedgerEntry` /
// `UsageLedgerTotals` block extracted verbatim from
// `Agent/Usage/UsageLedgerStore.swift` and executes it: run-session
// idempotency, terminal wins over late running snapshots, bucket monotonicity,
// parent-scoped sums, resident-cache exclusion and bounded eviction. Also
// checks the production wiring in `AIChatViewModel+ContextUsage.swift`, the
// notification names used by the observer capture, and that the global Usage
// page still sums SQLite rows only (the ledger must not double-count it).
//
// Foundation-only, standalone; no UIKit, network or billable request.
// Run: swift R192UsageLedgerTests.swift   (needs swift in PATH, macOS/Linux)

import Foundation

var failures = 0
func check(_ label: String, _ condition: Bool) {
    print(condition ? "  PASS \(label)" : "  FAIL \(label)")
    if !condition { failures += 1 }
}

func source(_ relative: String) -> String {
    let root = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    return (try? String(contentsOf: root.appendingPathComponent(relative), encoding: .utf8)) ?? ""
}

func slice(_ text: String, from start: String, to end: String) -> String? {
    guard let a = text.range(of: start),
          let b = text.range(of: end, range: a.upperBound ..< text.endIndex) else { return nil }
    return String(text[a.lowerBound..<b.lowerBound])
}

let ledgerSource = source("Agent/Usage/UsageLedgerStore.swift")
let contextUsageSource = source("Agent/Chat/AIChatViewModel+ContextUsage.swift")
let usageStatsSource = source("Views/Chat/UsageStatsView.swift")
let agentJobsSource = source("Agent/Jobs/AgentJobRegistry.swift")

check("UsageLedgerStore.swift readable", !ledgerSource.isEmpty)
check("AIChatViewModel+ContextUsage.swift readable", !contextUsageSource.isEmpty)
check("UsageStatsView.swift readable", !usageStatsSource.isEmpty)
check("AgentJobRegistry.swift readable", !agentJobsSource.isEmpty)

print("\n[1] N2 wiring — persistent child ledger, zero duplicate counts")
let readsLedger = contextUsageSource.contains("UsageLedgerStore.shared.totals(forParent: sid,")
let excludesResident = contextUsageSource.contains("excludingRunSessionIds: residentRunSessions")
let marksResident = contextUsageSource.contains("residentRunSessions.insert(childId)")
let installsObservers = contextUsageSource.contains("UsageLedgerStore.shared.installObservers()")
check("parent summary reads the persistent ledger and excludes resident runs",
      readsLedger && excludesResident && marksResident && installsObservers)
let observesFinish = ledgerSource.contains("forName: .agentJobDidFinish")
let observesUpdate = ledgerSource.contains("forName: .sessionDidUpdate")
let registryPostsFinish = agentJobsSource.contains("NotificationCenter.default.post(name: .agentJobDidFinish, object: jobId,")
let readsLiveChild = ledgerSource.contains("ViewModelCache.shared.get(for: runId)")
let aggregatesChild = ledgerSource.contains("child.sessionTokenStats")
check("ledger captures on the existing job-finish notification and running message writes",
      observesFinish && observesUpdate && registryPostsFinish && readsLiveChild && aggregatesChild)
let usesAppSupport = ledgerSource.contains("applicationSupportDirectory")
let usesLedgerFile = ledgerSource.contains("\"usage-ledger.json\"")
let boundedCapacity = ledgerSource.contains("static let defaultCapacity = 2000")
let atomicWrite = ledgerSource.contains("options: .atomic")
let trimsOnLoad = ledgerSource.contains("UsageLedgerPolicy.trim(&records, capacity: Self.capacity)")
check("ledger is an independent bounded atomic JSON file in Application Support",
      usesAppSupport && usesLedgerFile && boundedCapacity && atomicWrite && trimsOnLoad)
let usageReadsSQLite = usageStatsSource.contains("ChatStore.shared.fetchUsageStats()")
let usageIgnoresLedger = !usageStatsSource.contains("UsageLedgerStore")
check("global Usage page still reads message rows only and never sums the ledger",
      usageReadsSQLite && usageIgnoresLedger)

print("\n[2] Shipping pure policy source executes")
guard let policySource = slice(ledgerSource, from: "struct UsageLedgerTotals", to: "// END UsageLedgerPolicy") else {
    print("  FAIL could not extract UsageLedgerPolicy from shipping source")
    exit(1)
}

let childTests = #"""
import Foundation

var checks = 0
var failed = 0
func verify(_ condition: Bool, _ label: String) {
    if condition { checks += 1 } else { failed += 1; print("FAIL \(label)") }
}
let t0 = Date(timeIntervalSince1970: 1_000_000)
func entry(_ run: String, parent: String? = "P", job: String = "job", model: String? = "model-x", input: Int = 0, output: Int = 0,
           cacheRead: Int = 0, cacheWrite: Int = 0, status: String = "running",
           updated: Date = t0, finished: Date? = nil) -> UsageLedgerEntry {
    UsageLedgerEntry(parentSessionId: parent, runSessionId: run, jobId: job, model: model,
                     inputTokens: input, outputTokens: output, cacheReadTokens: cacheRead,
                     cacheWriteTokens: cacheWrite, updatedAt: updated, finishedAt: finished, status: status)
}

// 1. Running snapshots replace one row and tokens only move up.
do {
    var rows: [UsageLedgerEntry] = []
    UsageLedgerPolicy.upsert(entry("run-1", input: 100, output: 20, updated: t0), into: &rows)
    UsageLedgerPolicy.upsert(entry("run-1", input: 180, output: 40, cacheRead: 50, updated: t0.addingTimeInterval(1)), into: &rows)
    verify(rows.count == 1, "one row per run session")
    verify(rows[0].inputTokens == 180 && rows[0].outputTokens == 40 && rows[0].cacheReadTokens == 50,
           "newer running snapshot refreshed the row")
    UsageLedgerPolicy.upsert(entry("run-1", input: 120, output: 10, cacheRead: 20, updated: t0.addingTimeInterval(2)), into: &rows)
    verify(rows[0].inputTokens == 180 && rows[0].outputTokens == 40 && rows[0].cacheReadTokens == 50,
           "a stale lower snapshot cannot erase observed tokens")
    verify(rows[0].updatedAt == t0.addingTimeInterval(2), "updatedAt still tracks the latest write")
}

// 2. Terminal writes are idempotent and late running snapshots do not downgrade.
do {
    var rows: [UsageLedgerEntry] = []
    let doneAt = t0.addingTimeInterval(10)
    UsageLedgerPolicy.upsert(entry("run-2", input: 300, output: 70, cacheRead: 30, cacheWrite: 5,
                                   status: "done", updated: doneAt, finished: doneAt), into: &rows)
    UsageLedgerPolicy.upsert(entry("run-2", input: 300, output: 70, cacheRead: 30, cacheWrite: 5,
                                   status: "done", updated: doneAt, finished: doneAt), into: &rows)
    UsageLedgerPolicy.upsert(entry("run-2", input: 300, output: 70, cacheRead: 30, cacheWrite: 5,
                                   status: "done", updated: doneAt, finished: doneAt), into: &rows)
    verify(rows.count == 1, "repeated terminal finishes keep one row")
    let repeated = UsageLedgerPolicy.totals(forParent: "P", in: rows)
    verify(repeated.input == 300 && repeated.output == 70 && repeated.cacheRead == 30 && repeated.cacheWrite == 5,
           "repeated terminal finishes do not double-add")
    UsageLedgerPolicy.upsert(entry("run-2", input: 320, output: 70, status: "running", updated: doneAt.addingTimeInterval(1)), into: &rows)
    verify(rows[0].status == "done" && rows[0].finishedAt == doneAt, "late running snapshot cannot downgrade terminal row")
    verify(rows[0].inputTokens == 320, "late snapshot may only raise a bucket")
    UsageLedgerPolicy.upsert(entry("run-2", input: 310, output: 70, cacheRead: 30, cacheWrite: 5,
                                   status: "done", updated: doneAt.addingTimeInterval(2), finished: doneAt.addingTimeInterval(2)), into: &rows)
    verify(rows[0].status == "done" && rows[0].inputTokens == 320, "a later terminal rewrite keeps the first outcome and max tokens")
}

// 3. Parent-scoped sums, exclusion of resident runs, other parents untouched.
do {
    var rows: [UsageLedgerEntry] = []
    UsageLedgerPolicy.upsert(entry("run-a", parent: "P", input: 10, output: 1, status: "done", finished: t0), into: &rows)
    UsageLedgerPolicy.upsert(entry("run-b", parent: "P", input: 20, output: 2, cacheRead: 3, status: "cancelled", finished: t0), into: &rows)
    UsageLedgerPolicy.upsert(entry("run-c", parent: "Q", input: 999, output: 999, status: "done", finished: t0), into: &rows)
    UsageLedgerPolicy.upsert(entry("run-top", parent: nil, input: 500, output: 500, status: "done", finished: t0), into: &rows)
    let all = UsageLedgerPolicy.totals(forParent: "P", in: rows)
    verify(all.input == 30 && all.output == 3 && all.cacheRead == 3 && all.cacheWrite == 0,
           "only rows whose parent is P are summed")
    let liveCovered = UsageLedgerPolicy.totals(forParent: "P", in: rows, excludingRunSessionIds: ["run-a"])
    verify(liveCovered.input == 20 && liveCovered.output == 2,
           "resident run excluded so cache + ledger never double-count it")
    let other = UsageLedgerPolicy.totals(forParent: "Q", in: rows)
    verify(other.input == 999, "a different parent keeps its own totals")
    let none = UsageLedgerPolicy.totals(forParent: "missing", in: rows)
    verify(none.isEmpty, "unknown parent has zero totals")
}

// 4. Bounded eviction drops oldest terminal rows first, keeps active snapshots.
do {
    var rows: [UsageLedgerEntry] = []
    let cap = 3
    UsageLedgerPolicy.upsert(entry("old-done-1", input: 1, status: "done", updated: t0, finished: t0), into: &rows, capacity: cap)
    UsageLedgerPolicy.upsert(entry("old-done-2", input: 2, status: "done", updated: t0.addingTimeInterval(1), finished: t0.addingTimeInterval(1)), into: &rows, capacity: cap)
    UsageLedgerPolicy.upsert(entry("live-old", input: 3, status: "running", updated: t0.addingTimeInterval(-50)), into: &rows, capacity: cap)
    UsageLedgerPolicy.upsert(entry("live-new", input: 4, status: "running", updated: t0.addingTimeInterval(5)), into: &rows, capacity: cap)
    UsageLedgerPolicy.upsert(entry("new-done", input: 5, status: "done", updated: t0.addingTimeInterval(10), finished: t0.addingTimeInterval(10)), into: &rows, capacity: cap)
    let ids = Set(rows.map(\.runSessionId))
    verify(rows.count == cap, "ledger stays bounded at capacity")
    verify(ids.contains("live-old") && ids.contains("live-new"), "oldest terminal rows are evicted before active running snapshots")
    verify(!ids.contains("old-done-1"), "the very oldest terminal row is gone")
    verify(ids.contains("new-done") || ids.contains("old-done-2"), "newest terminal rows survive")
}

// 5. Negative buckets are clamped; parent metadata survives a later sparse snapshot.
do {
    var rows: [UsageLedgerEntry] = []
    UsageLedgerPolicy.upsert(entry("run-neg", input: -5, output: -1, updated: t0), into: &rows)
    verify(rows[0].inputTokens == 0 && rows[0].outputTokens == 0, "negative tokens clamp to zero")
    UsageLedgerPolicy.upsert(entry("run-neg", job: "", parent: nil, model: nil, input: 7, updated: t0.addingTimeInterval(1)), into: &rows)
    verify(rows[0].parentSessionId == "P" && rows[0].jobId == "job" && rows[0].model == "model-x",
           "missing metadata on a later snapshot is filled from the earlier row")
}

if failed > 0 { exit(1) }
print("PASS: \(checks) production policy checks")
"""#

let temporary = FileManager.default.temporaryDirectory
    .appendingPathComponent("r192-usage-ledger-\(UUID().uuidString)")
try? FileManager.default.createDirectory(at: temporary, withIntermediateDirectories: true)
defer { try? FileManager.default.removeItem(at: temporary) }
let mainURL = temporary.appendingPathComponent("main.swift")
do {
    try ("import Foundation\n" + policySource + "\n" + childTests).write(to: mainURL, atomically: true, encoding: .utf8)
} catch {
    check("write extracted ledger harness: \(error)", false)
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

print("\n\(failures == 0 ? "R192UsageLedgerTests passed" : "R192UsageLedgerTests FAILED (\(failures))")")
exit(failures == 0 ? 0 : 1)
