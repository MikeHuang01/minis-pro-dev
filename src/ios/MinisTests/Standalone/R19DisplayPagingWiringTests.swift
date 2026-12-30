#!/usr/bin/env swift
// R19.2 P2: source-contract checks for the V3 list's DB-backed up-scroll and
// bounded first-screen window.
//
// The list is UIKit/SwiftUI, so this gate pins the wiring invariants that make
// paging safe. Executable policy coverage lives in
// `R19DisplayHistoryPagePolicyTests`; real-SQLite coverage lives in the
// simulator XCTest `MinisTests/R19DisplayHistoryPagingTests`.
//
// Run from repo root: swift src/ios/MinisTests/Standalone/R19DisplayPagingWiringTests.swift
import Foundation

let ios = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
func readIOS(_ rel: String) -> String {
    (try? String(contentsOf: ios.appendingPathComponent(rel), encoding: .utf8)) ?? ""
}
func code(_ text: String) -> String {
    text.components(separatedBy: "\n")
        .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }
        .joined(separator: "\n")
}
var failures = 0
func check(_ label: String, _ ok: Bool) {
    if ok { print("PASS \(label)") } else { print("FAIL \(label)"); failures += 1 }
}

let scroll = code(readIOS("Agent/MessageList/CollectionViewMessageListV3/Coordinator/MessageListV3Coordinator+ScrollViewDelegate.swift"))
let snap = code(readIOS("Agent/MessageList/CollectionViewMessageListV3/Coordinator/MessageListV3Coordinator+Snapshot.swift"))
let coord = readIOS("Agent/MessageList/CollectionViewMessageListV3/Coordinator/MessageListV3Coordinator.swift")
let vmDisplay = code(readIOS("Agent/Chat/AIChatViewModel+DisplayHistory.swift"))
let stability = code(readIOS("R20Display/ScrollStabilityPolicy.swift"))

check("up-scroll delegates to a DB page loader (not an in-memory slice only)",
      scroll.contains("requestOlderDisplayPageFromDB(scrollView: scrollView, vm: vm)"))

check("the DB loader reads an older page from the cursor via ChatStore",
      scroll.contains("vm.loadOlderDisplayPageFromDB(before: cursor)"))

check("a page read is single-flight (no burst of concurrent reads)",
      scroll.contains("guard !displayHistoryPageLoadInFlight else { return }")
      && scroll.contains("displayHistoryPageLoadInFlight = true"))

check("a page is applied only when its generation + session still match",
      scroll.contains("self.displayHistoryPageLoadGeneration == generation")
      && scroll.contains("self.vm === vm"))

check("DB pages are PREPENDED above the window, never replacing it",
      coord.contains("var displayHistoryOlderPages: [[ChatMessage]]")
      && scroll.contains("self.displayHistoryOlderPages.append(page)")
      && scroll.contains("let page = loaded.messages.filter { !$0.isInternalBridge }")
      && snap.contains("for page in displayHistoryOlderPages.reversed() { displayMessages.append(contentsOf: page) }")
      && scroll.contains("self.applySnapshot(messages: vm.messages, caller: \"displayHistoryOlderPageDB\")"))

check("the viewport anchor is preserved across a prepend",
      scroll.contains("func viewportAnchor(") && scroll.contains("func restoreViewport(")
      && scroll.contains("let anchor = self.viewportAnchor(scrollView: scrollView)")
      && scroll.contains("cv.layoutAttributesForItem(at:")
      && scroll.contains("self.applyR20ViewportCorrection(anchor: anchor, in: cv)")
      && scroll.contains("dataSource?.indexPath(for: item)")
      && scroll.contains("ScrollViewportAnchorPolicy.correction(")
      && scroll.contains("ScrollViewportAnchorPolicy.shouldApply(")
      && scroll.contains("cv.contentOffset.y = correction.targetOffsetY")
      && stability.contains("min(max(chosen.minY - anchor.screenOffset, lower), maxOffsetY)")
      && stability.contains("abs(correction.targetOffsetY - currentOffsetY) >= 0.5"))
check("a rendered row's cursor uses its persisted id and follows local/remote ownership",
      scroll.contains("vm.displayCursorForRenderedRow(\n                            sortOrder: firstSort, sourceMessageId: sourceMessageId")
      && vmDisplay.contains("func displayCursorForRenderedRow(sortOrder: Int, sourceMessageId: String?) async -> DisplayHistoryCursor?")
      && vmDisplay.contains("ChatStore.shared.displayCursor(\n            sessionId: sid, sortOrder: sortOrder, id: sourceMessageId")
      && vmDisplay.contains("ChatStore.shared.remoteMessageOrderCursor(\n                sessionId: sid, deviceId: deviceId, id: sourceMessageId"))
check("a cursor lookup cannot overwrite a cursor already advanced by an older page",
      !snap.contains("await vm.displayCursorForRenderedRow(")
      && scroll.contains("let first = displayHistoryOlderPages.last?.first ?? snapshotMessages.first")
      && scroll.contains("guard self.displayHistoryPageLoadGeneration == generation else { return }")
      && scroll.contains("self.displayHistoryOldestCursor = resolved"))
check("recomputing the window invalidates both cursor lookups and in-flight older reads",
      snap.contains("else if !samePrefix || previousCount != transcript.count")
      && snap.contains("transcript[i].id == displayHistoryRowIDs[i]")
      && snap.components(separatedBy: "displayHistoryOldestCursor = nil\n                displayHistoryExhausted = false\n                displayHistoryPageLoadGeneration = UUID()\n                displayHistoryPageLoadInFlight = false").count == 2)
check("the DB result anchors the current reader after the await and never repins a replaced session",
      scroll.contains("vm.sessionId == requestedSession, !vm.isLoadingSession")
      && scroll.components(separatedBy: "await vm.loadOlderDisplayPageFromDB(before: cursor)").last?.contains("let anchor = self.viewportAnchor") == true
      && scroll.contains("self.scrollMode != .autoScrolling")
      && snap.contains("if let idx = snapshot.indexOfItem(item)"))

check("an in-memory fallback exists and never truncates vm.messages",
      scroll.contains("func loadEarlierDisplayPageInMemory(")
      && scroll.contains("applySnapshot(messages: vm.messages, caller: \"displayHistoryEarlier\")"))

check("the first screen is a bounded, turn-aligned window over the full array",
      snap.contains("messages.count - max(1, displayHistoryPageSize)")
      && snap.contains("DisplayHistoryPagePlan.turnAlignedStart(proposed, rows: rowKinds, limit: messages.count)")
      && snap.contains("let windowMessages = Array(transcript[pagePlan.loadedRange])"))

check("prepended DB pages are dropped when the window is recomputed from a new tail",
      snap.contains("displayHistoryOlderPages.removeAll()"))

check("a session switch invalidates loaded pages and the in-flight generation",
      snap.contains("displayHistoryPageLoadGeneration = UUID()")
      && snap.contains("let samePrefix = displayHistoryPageSessionId == vm.sessionId"))

check("rendered rows = prepended pages + window, and live-id pruning tracks them",
      snap.contains("displayMessages.append(contentsOf: windowMessages)")
      && snap.contains("let messages = displayMessages")
      && snap.contains("snapshotMessages = displayMessages")
      && snap.contains("let liveIds = Set(displayMessages.map(\\.id))"))

check("the page bridge builds ChatMessages via the SAME merge pass and never touches agentHistory",
      vmDisplay.contains("Self.buildDisplayMessages(")
      && vmDisplay.contains("func loadOlderDisplayPageFromDB(")
      && !vmDisplay.contains("agentHistory ="))

if failures > 0 {
    print("R19DisplayPagingWiringTests FAILED (\(failures))")
    exit(1)
}
print("R19DisplayPagingWiringTests passed")
