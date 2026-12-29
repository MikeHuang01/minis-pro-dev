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
      scroll.contains("self.displayHistoryOlderPages = loaded.messages + self.displayHistoryOlderPages")
      && scroll.contains("self.applySnapshot(messages: vm.messages, caller: \"displayHistoryOlderPageDB\")"))

check("the viewport anchor is preserved across a prepend",
      scroll.contains("func viewportAnchor(") && scroll.contains("func restoreViewport(")
      && scroll.contains("let anchor = self.viewportAnchor(scrollView: scrollView)")
      && scroll.contains("cv.layoutAttributesForItem(at:")
      && scroll.contains("let target = attributes.frame.minY - anchor.1")
      && scroll.contains("if target.isFinite, abs(target - scrollView.contentOffset.y) > 0.5 {")
      && scroll.contains("scrollView.contentOffset.y = min(max(target, minOff), maxOff)"))
check("a rendered row's cursor uses its persisted id and follows local/remote ownership",
      scroll.contains("vm.displayCursorForRenderedRow(\n                            sortOrder: firstSort, sourceMessageId: sourceMessageId")
      && vmDisplay.contains("func displayCursorForRenderedRow(sortOrder: Int, sourceMessageId: String?) async -> DisplayHistoryCursor?")
      && vmDisplay.contains("ChatStore.shared.displayCursor(\n            sessionId: sid, sortOrder: sortOrder, id: sourceMessageId")
      && vmDisplay.contains("ChatStore.shared.remoteMessageOrderCursor(\n                sessionId: sid, deviceId: deviceId, id: sourceMessageId"))
check("a cursor lookup cannot overwrite a cursor already advanced by an older page",
      snap.contains("let sourceMessageId = firstWindowRow.sourceMessageId")
      && snap.contains("self.vm === vm, vm.sessionId == cursorSessionId,\n                              self.displayHistoryOldestCursor == nil")
      && snap.contains("self.displayHistoryOldestCursor = resolved"))
check("recomputing the window invalidates both cursor lookups and in-flight older reads",
      snap.components(separatedBy: "displayHistoryPageLoadGeneration = UUID()").count == 3
      && snap.components(separatedBy: "displayHistoryPageLoadInFlight = false").count == 3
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
      snap.contains("DisplayHistoryPagePolicy.boundedFirstScreenStart(")
      && snap.contains("let windowMessages = Array(messages[pagePlan.loadedRange])"))

check("prepended DB pages are dropped when the window is recomputed from a new tail",
      snap.contains("displayHistoryOlderPages.removeAll()"))

check("a session switch invalidates loaded pages and the in-flight generation",
      snap.contains("displayHistoryPageLoadGeneration = UUID()")
      && snap.contains("displayHistoryPageSessionId != vm.sessionId"))

check("rendered rows = prepended pages + window, and live-id pruning tracks them",
      snap.contains("displayHistoryOlderPages + windowMessages")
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
