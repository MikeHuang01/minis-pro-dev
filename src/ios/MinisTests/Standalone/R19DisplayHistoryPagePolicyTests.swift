#!/usr/bin/env swift
// R19.2 P2: executable harness for the Database keyset paging policy.
//
// Compiled WITH the shipping Foundation-only `Agent/Chat/DisplayHistoryPolicy.swift`
// by `scripts/r17_run_standalone_tests.sh` (entry to be added by the lead):
//   cp src/ios/Agent/Chat/DisplayHistoryPolicy.swift "$tmp/Policy.swift"
//   cp src/ios/MinisTests/Standalone/R19DisplayHistoryPagePolicyTests.swift "$tmp/main.swift"
//   swiftc "$tmp/Policy.swift" "$tmp/main.swift" -o "$tmp/r19-display-page"
//
// Covers: cursor identity (three-key, tie-safe), turn-boundary classification,
// turn-aligned page starts, page widening budget, and the prepend-merge that
// guarantees a turn is never rendered twice and never dropped.
import Foundation

var failures = 0
func check(_ name: String, _ condition: Bool) {
    print(condition ? "PASS \(name)" : "FAIL \(name)")
    if !condition { failures += 1 }
}

func cursor(_ so: Int, _ id: String = "") -> DisplayHistoryCursor {
    DisplayHistoryCursor(sortOrder: so, createdAt: Double(so) * 10, id: id.isEmpty ? "id-\(so)" : id)
}
func row(_ so: Int, _ role: String, bridge: Bool = false, carrier: Bool = false) -> DisplayHistoryRowDescriptor {
    DisplayHistoryRowDescriptor(cursor: cursor(so), role: role,
                                isInternalBridge: bridge, isInvisibleCarrier: carrier)
}

// 1. Cursor: the triple is the identity, so sort_order ties stay distinct.
do {
    let a = DisplayHistoryCursor(sortOrder: 7, createdAt: 100, id: "a")
    let b = DisplayHistoryCursor(sortOrder: 7, createdAt: 100, id: "b")
    let c = DisplayHistoryCursor(sortOrder: 7, createdAt: 101, id: "a")
    check("cursor: same sort_order with a different id is a different position", a != b)
    check("cursor: same sort_order+id with a different created_at is different", a != c)
    check("cursor: identical triple compares equal",
          a == DisplayHistoryCursor(sortOrder: 7, createdAt: 100, id: "a"))
    // Round-trip through JSON: the cursor travels in debug dumps / paging state.
    let encoded = try? JSONEncoder().encode(a)
    let decoded = encoded.flatMap { try? JSONDecoder().decode(DisplayHistoryCursor.self, from: $0) }
    check("cursor: survives a JSON round-trip unchanged", decoded == a)
}

// 2. Turn-boundary classification.
do {
    check("boundary: a real user row starts a page", DisplayHistoryPagePolicy.isTurnBoundary(row(1, "user")))
    check("boundary: an assistant row does NOT start a page",
          !DisplayHistoryPagePolicy.isTurnBoundary(row(2, "assistant")))
    check("boundary: a tool-result carrier does NOT start a page",
          !DisplayHistoryPagePolicy.isTurnBoundary(row(3, "user", carrier: true)))
    check("boundary: a bridge row does NOT start a page",
          !DisplayHistoryPagePolicy.isTurnBoundary(row(4, "user", bridge: true)))
    check("boundary: an assistant row flagged as carrier still does not start",
          !DisplayHistoryPagePolicy.isTurnBoundary(row(5, "assistant", carrier: true)))
    check("boundary: compactDivider and systemInfo are boundaries",
          DisplayHistoryPagePolicy.isTurnBoundary(row(6, "compactDivider"))
          && DisplayHistoryPagePolicy.isTurnBoundary(row(7, "systemInfo")))
}

// 3. Turn-aligned start over an ASCENDING window.
do {
    // 0 U, 1 A, 2 A, 3 tool-result carrier, 4 U, 5 A
    let rows = [row(0, "user"), row(1, "assistant"), row(2, "assistant"),
                row(3, "user", carrier: true), row(4, "user"), row(5, "assistant")]
    check("align: a start already on a user turn is unchanged",
          DisplayHistoryPagePolicy.turnAlignedStartIndex(in: rows, requestedStart: 4) == 4)
    check("align: a start on an assistant row walks back to its user turn",
          DisplayHistoryPagePolicy.turnAlignedStartIndex(in: rows, requestedStart: 2) == 0)
    check("align: a start on a carrier walks back to the user turn",
          DisplayHistoryPagePolicy.turnAlignedStartIndex(in: rows, requestedStart: 3) == 0)
    check("align: never moves FORWARD past the requested start",
          DisplayHistoryPagePolicy.turnAlignedStartIndex(in: rows, requestedStart: 1) <= 1)
    check("align: all-assistant rows fall back to the beginning",
          DisplayHistoryPagePolicy.turnAlignedStartIndex(
            in: Array(repeating: row(1, "assistant"), count: 6), requestedStart: 5) == 0)
    check("align: empty window is safe",
          DisplayHistoryPagePolicy.turnAlignedStartIndex(in: [], requestedStart: 3) == 0)
    check("align: out-of-range start is clamped and then aligned back to its turn",
          DisplayHistoryPagePolicy.turnAlignedStartIndex(in: rows, requestedStart: 999) == 4)
}

// 4. nextUserTurnIndex + prepend merge (no duplicate turn, no dropped row).
do {
    let current = [row(10, "user"), row(11, "assistant")]
    let older = [row(6, "assistant"), row(7, "user"), row(8, "assistant"), row(9, "assistant")]
    check("nextUserTurn: finds the first visible user row",
          DisplayHistoryPagePolicy.nextUserTurnIndex(in: older, from: 0) == 1)
    check("nextUserTurn: skips carriers",
          DisplayHistoryPagePolicy.nextUserTurnIndex(
            in: [row(1, "user", carrier: true), row(2, "user")], from: 0) == 1)
    check("nextUserTurn: returns count when there is no user row",
          DisplayHistoryPagePolicy.nextUserTurnIndex(
            in: Array(repeating: row(1, "assistant"), count: 3), from: 0) == 3)

    let prepend = DisplayHistoryPagePolicy.rowsToPrepend(olderPage: older, currentWindow: current)
    check("prepend: the whole older page is prepended when there is no overlap",
          prepend.map(\.cursor.sortOrder) == [6, 7, 8, 9])
    check("prepend: an empty older page prepends nothing",
          DisplayHistoryPagePolicy.rowsToPrepend(olderPage: [], currentWindow: current).isEmpty)

    // Overlap: the older page already contains the current window's first row.
    let overlapping = [row(8, "assistant"), row(9, "assistant"), row(10, "user")]
    let trimmed = DisplayHistoryPagePolicy.rowsToPrepend(olderPage: overlapping, currentWindow: current)
    check("prepend: overlap at the current first turn is cut, not duplicated",
          trimmed.map(\.cursor.sortOrder) == [8, 9])
    check("prepend: the current window's first row is never re-added",
          !trimmed.contains { $0.cursor == current[0].cursor })
}

// 5. Read budget widening (bounded).
do {
    check("budget: no compact hint keeps the page budget",
          DisplayHistoryPagePolicy.readBudget(pageRowBudget: 90, compactBoundaryDistance: nil) == 90)
    check("budget: a nearby compact boundary widens the read",
          DisplayHistoryPagePolicy.readBudget(pageRowBudget: 90, compactBoundaryDistance: 40) == 130)
    check("budget: a distant boundary does not widen",
          DisplayHistoryPagePolicy.readBudget(pageRowBudget: 90, compactBoundaryDistance: 5000) == 90)
    check("budget: widening is capped by maxAlignmentLookbackRows",
          DisplayHistoryPagePolicy.readBudget(pageRowBudget: 90, compactBoundaryDistance: 350)
            <= DisplayHistoryPagePolicy.maxAlignmentLookbackRows)
    check("budget: a non-positive distance is ignored",
         DisplayHistoryPagePolicy.readBudget(pageRowBudget: 90, compactBoundaryDistance: 0) == 90)
    check("budget: page budget is clamped to at least one",
          DisplayHistoryPagePolicy.readBudget(pageRowBudget: 0, compactBoundaryDistance: nil) == 1)
}

// 6. Bounded first-screen window over the FULL display array.
do {
    func wrow(_ so: Int, _ boundary: Bool) -> DisplayHistoryPagePolicy.DisplayWindowRow {
        DisplayHistoryPagePolicy.DisplayWindowRow(sourceSortOrder: so, isTurnBoundary: boundary)
    }
    // 40 rows, a user turn every 4th row: 0 U, 1 A, 2 A, 3 A, 4 U, …
    var rows: [DisplayHistoryPagePolicy.DisplayWindowRow] = []
    for i in 0..<40 { rows.append(wrow(i, i % 4 == 0)) }
    check("firstScreen: a short transcript renders everything (start 0)",
          DisplayHistoryPagePolicy.boundedFirstScreenStart(rows: rows, maxRows: 90) == 0)
    let start = DisplayHistoryPagePolicy.boundedFirstScreenStart(rows: rows, maxRows: 10)
    check("firstScreen: a long transcript opens on a user turn", rows[start].isTurnBoundary)
    check("firstScreen: the window covers at least the requested tail budget",
          rows.count - start >= 10)
    check("firstScreen: the window never starts at 0 for a long session",
          start > 0)
    check("firstScreen: empty input is safe",
          DisplayHistoryPagePolicy.boundedFirstScreenStart(rows: [], maxRows: 10) == 0)
    // Every row an assistant: cannot align, so it falls back to the beginning.
    check("firstScreen: all-assistant rows fall back to the beginning",
          DisplayHistoryPagePolicy.boundedFirstScreenStart(
            rows: Array(repeating: wrow(0, false), count: 40), maxRows: 10) == 0)
}

// 7. Older-page overlap test (prepend only if genuinely above the window).
do {
    check("olderPageExtendsAbove: strictly above => true",
          DisplayHistoryPagePolicy.olderPageExtendsAbove(
            olderPage: [row(1, "user"), row(2, "assistant")], firstKeptSortOrder: 3))
    check("olderPageExtendsAbove: overlap at the boundary => false",
          !DisplayHistoryPagePolicy.olderPageExtendsAbove(
            olderPage: [row(1, "user"), row(3, "assistant")], firstKeptSortOrder: 3))
    check("olderPageExtendsAbove: empty page => false",
          !DisplayHistoryPagePolicy.olderPageExtendsAbove(olderPage: [], firstKeptSortOrder: 3))
}

print(failures == 0 ? "ALL PASS R19DisplayHistoryPagePolicyTests" : "FAILURES \(failures)")
exit(failures == 0 ? 0 : 1)
