#!/usr/bin/env swift
// R18.1 P2 executable policy harness (Foundation only).
//
// Compiled WITH the shipping `Agent/Chat/DisplayHistoryPolicy.swift` by
// `scripts/r17_run_standalone_tests.sh`:
//   cp src/ios/Agent/Chat/DisplayHistoryPolicy.swift "$tmp/Policy.swift"
//   cp src/ios/MinisTests/Standalone/R18DisplayHistoryPolicyTests.swift "$tmp/main.swift"
//   swiftc "$tmp/Policy.swift" "$tmp/main.swift" -o "$tmp/r181-display-history"
//
// Covers the commit gate (generation / session / fingerprint / running flags)
// and the display-row pagination plan (turn-aligned upward paging). The model
// history is NOT part of this plan: `DisplayHistoryPreparer` always builds it
// from the complete raw array, and this harness asserts that the planner has
// no way to express a model-history window.
import Foundation

var failures = 0
func check(_ name: String, _ condition: Bool) {
    print(condition ? "PASS \(name)" : "FAIL \(name)")
    if !condition { failures += 1 }
}

// 1. Commit gate: only the unchanged identity may commit.
do {
    func accepts(
        generation: UInt64 = 7, currentGeneration: UInt64 = 7,
        sessionId: String? = "s1", currentSessionId: String? = "s1",
        fp: Bool = true, processing: Bool = false, compacting: Bool = false, truncating: Bool = false
    ) -> Bool {
        DisplayHistoryCommitPolicy.accepts(
            generation: generation, currentGeneration: currentGeneration,
            sessionId: sessionId, currentSessionId: currentSessionId,
            fingerprintUnchanged: fp, isProcessing: processing,
            isCompacting: compacting, isTruncatingForRetry: truncating
        )
    }
    check("commit: matching generation/session/fingerprint/idle is accepted", accepts())
    check("commit: session switched away is rejected", !accepts(currentSessionId: "s2"))
    check("commit: session cleared (nil) is rejected", !accepts(currentSessionId: nil))
    check("commit: newer load generation is rejected", !accepts(currentGeneration: 8))
    check("commit: older generation is rejected", !accepts(currentGeneration: 6))
    check("commit: write landed during preparation is rejected", !accepts(fp: false))
    check("commit: running send is rejected", !accepts(processing: true))
    check("commit: compaction is rejected", !accepts(compacting: true))
    check("commit: retry truncation is rejected", !accepts(truncating: true))
    check("commit: prepared session id nil is rejected", !accepts(sessionId: nil, currentSessionId: nil))
}

// 2. Display window plan: last page, upward extension, turn alignment.
do {
    let initial = DisplayHistoryPagePlan.initial(totalRowCount: 200, pageSize: 60)
    check("plan: first screen is the trailing page", initial.loadedStart == 140 && initial.loadedEnd == 200 && initial.loadedCount == 60)
    check("plan: initial page has earlier rows", initial.hasEarlier)
    check("plan: short transcript loads entirely", DisplayHistoryPagePlan.initial(totalRowCount: 12, pageSize: 60).loadedRange == 0..<12)
    check("plan: empty transcript is an empty window", DisplayHistoryPagePlan.initial(totalRowCount: 0, pageSize: 60).loadedCount == 0)
    check("plan: page size is clamped to at least one", DisplayHistoryPagePlan.initial(totalRowCount: 5, pageSize: 0).loadedCount == 1)
    let fullyLoaded = DisplayHistoryPagePlan.initial(totalRowCount: 12, pageSize: 60)
    check("plan: fully loaded window does not page further",
          fullyLoaded.loadingEarlier(rows: Array(repeating: .assistant, count: 12), pageSize: 60) == fullyLoaded)

    // Rows: 0 user, 1 assistant, 2 assistant, 3 user, 4 assistant ... 200 rows.
    var rows: [DisplayHistoryRowKind] = []
    for i in 0..<200 { rows.append(i % 4 == 0 ? .userTurn : .assistant) }
    var plan = DisplayHistoryPagePlan(totalRowCount: 200, loadedStart: 140, loadedCount: 60)
    let p1 = plan.loadingEarlier(rows: rows, pageSize: 60)
    // proposed 80 is a userTurn boundary (80 % 4 == 0) -> stays 80, extends to 200.
    check("plan: upward page extends the same window", p1.loadedStart == 80 && p1.loadedEnd == 200 && p1.loadedCount == 120)
    plan = p1
    let p2 = plan.loadingEarlier(rows: rows, pageSize: 60)
    // proposed 20 is userTurn -> start 20.
    check("plan: second upward page reaches 20", p2.loadedStart == 20 && p2.loadedEnd == 200)
    let p3 = p2.loadingEarlier(rows: rows, pageSize: 60)
    check("plan: final upward page reaches 0 and stops", p3.loadedStart == 0 && p3.loadedEnd == 200 && !p3.hasEarlier)
    check("plan: no duplicate or skipped row across extensions", p3.loadedCount == 200)

    // Assistant rows at a proposed boundary pull the start back to the user turn.
    let boundary = DisplayHistoryPagePlan.turnAlignedStart(81, rows: rows, limit: 140)
    check("plan: proposed boundary inside a turn aligns back to its user turn", boundary == 80)
    let boundary2 = DisplayHistoryPagePlan.turnAlignedStart(83, rows: rows, limit: 140)
    check("plan: alignment works for later assistant rows in the turn", boundary2 == 80)
    // Alignment never moves forward past the current window start.
    let clamped = DisplayHistoryPagePlan.turnAlignedStart(143, rows: rows, limit: 140)
    check("plan: alignment is bounded by the current window start", clamped <= 140)
    // A compact divider is a valid boundary even in the middle of assistant rows.
    var withDivider = rows
    withDivider[82] = .compactDivider
    check("plan: compact divider is a valid page boundary", DisplayHistoryPagePlan.turnAlignedStart(82, rows: withDivider, limit: 140) == 82)
    // No user turn anywhere: walk back to 0 (terminates, never negative).
    check("plan: all-assistant rows align to the beginning", DisplayHistoryPagePlan.turnAlignedStart(10, rows: Array(repeating: .assistant, count: 20), limit: 15) == 0)
    // Out-of-range proposals are clamped.
    check("plan: proposal beyond row count is clamped", DisplayHistoryPagePlan.turnAlignedStart(999, rows: rows, limit: 200) <= 199)
}

// 3. Source-level invariants of the shipping preparation (no LIMIT on model history).
do {
    let root = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
    let prep = root.appendingPathComponent("src/ios/Agent/Chat/DisplayHistoryPreparation.swift")
    if let text = try? String(contentsOf: prep, encoding: .utf8) {
        let code = text.components(separatedBy: "\n")
            .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }
            .joined(separator: "\n")
        check("source: preparation iterates every raw row for model history", text.contains("for raw in rawMessages {") && text.contains("history.append(agentMsg)"))
        check("source: no LIMIT / prefix / suffix truncation on model history", !code.contains("LIMIT") && !code.contains("prefix(") && !code.contains("suffix("))
        check("source: off-main entry uses Task.detached", text.contains("Task.detached(priority: .userInitiated)"))
    } else {
        check("source: DisplayHistoryPreparation.swift readable (run from repo root)", false)
    }
}

print(failures == 0 ? "ALL PASS R18DisplayHistoryPolicyTests" : "FAILURES \(failures)")
exit(failures == 0 ? 0 : 1)
