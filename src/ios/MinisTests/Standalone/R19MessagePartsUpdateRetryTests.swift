#!/usr/bin/env swift
// R19.2 D1: source-contract checks for the in-place parts-update failure
// retention + LOCAL-ONLY retry path.
//
// The shipping view model needs UIKit/SwiftUI, so this gate pins the exact
// invariants that make the retry safe. The real SQLite failure injection lives
// in the simulator XCTest lane (`MinisTests/R19DisplayHistoryPagingTests`).
//
// Run from repo root: swift src/ios/MinisTests/Standalone/R19MessagePartsUpdateRetryTests.swift
import Foundation

let ios = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
func readIOS(_ rel: String) -> String {
    (try? String(contentsOf: ios.appendingPathComponent(rel), encoding: .utf8)) ?? ""
}
func section(_ text: String, from start: String, to end: String) -> String {
    guard let a = text.range(of: start),
          let b = text.range(of: end, range: a.upperBound..<text.endIndex) else { return "" }
    return String(text[a.lowerBound..<b.lowerBound])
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
func occurrences(_ needle: String, in text: String) -> Int {
    text.components(separatedBy: needle).count - 1
}

let messagesStore = readIOS("Agent/Chat/ChatStore+Messages.swift")
let vm = readIOS("Agent/Chat/AIChatViewModel.swift")
let persistence = readIOS("Agent/Chat/AIChatViewModel+Persistence.swift")
let banners = readIOS("Views/Chat/AIChatView/AIChatView+Banners.swift")
let helperRunner = readIOS("Agent/Jobs/HelperRunner.swift")
let rerun = readIOS("Agent/Chat/AIChatViewModel+Rerun.swift")
let userAsk = readIOS("Agent/Chat/UserAskCenter.swift")

let typedUpdate = code(section(messagesStore,
    from: "func updateMessagePartsReportingFailure(messageId: String, parts: [ContentPart]) -> Result<Void, MessagePartsUpdateError> {",
    to: "/// Delete all message rows AFTER the first `keepCount` rows"))
let boolWrapper = code(section(messagesStore,
    from: "func updateMessageParts(messageId: String, parts: [ContentPart]) -> Bool {",
    to: "/// R19.2 D1: the same in-place parts rewrite"))
let noteBody = code(section(persistence,
    from: "func notePendingMessagePartsFailure(",
    to: "/// Replay every retained in-place parts rewrite"))
let retryBody = code(section(persistence,
    from: "func retryPendingMessagePartsUpdate() async {",
    to: "/// [T-error-persist-ios] Persist (or clear"))
let cleanRetry = retryBody.components(separatedBy: "\n")
    .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }
    .joined(separator: "\n")

check("R17 Bool wrapper is preserved as a thin adapter over the typed call",
      boolWrapper.contains("func updateMessageParts(messageId: String, parts: [ContentPart]) -> Bool {")
      && boolWrapper.contains("updateMessagePartsReportingFailure(messageId: messageId, parts: parts).isSuccess")
      && occurrences("func updateMessageParts(messageId: String, parts: [ContentPart]) -> Bool", in: code(messagesStore)) == 1)

check("typed failure reasons cover missing row / encoding / transaction / write / bookkeeping",
      messagesStore.contains("case targetRowMissing")
      && messagesStore.contains("case encodingFailed")
      && messagesStore.contains("case transactionFailed")
      && messagesStore.contains("case writeFailed(step: Int32, finalize: Int32, changes: Int32)")
      && messagesStore.contains("case bookkeepingFailed"))

check("a failed write rolls back and mutates nothing observable",
      typedUpdate.contains("rollbackWriteTransaction()")
      && occurrences("rollbackWriteTransaction()", in: typedUpdate) >= 4
      // The only cache/sync side effects sit AFTER `commitWriteTransaction()`.
      && typedUpdate.contains("guard commitWriteTransaction() else { return .failure(.transactionFailed) }")
      && typedUpdate.contains("noteMessageWrite(sessionIds: [previewSession], reason: \"updateMessageParts\")"))

check("pending in-place failures are coalesced per message id, not per arrival",
      vm.contains("struct PendingMessagePartsUpdate")
      && vm.contains("@Published var pendingMessagePartsUpdates: [PendingMessagePartsUpdate] = []")
      && noteBody.contains("pendingMessagePartsUpdates.firstIndex(where: { $0.messageId == messageId })")
      && noteBody.contains("pendingMessagePartsUpdates[duplicate] = updated"))

check("the pending ring is bounded and eviction is explicit (never silent)",
      vm.contains("static let pendingMessagePartsUpdateLimit = 24")
      && noteBody.contains("pendingMessagePartsUpdates.count >= Self.pendingMessagePartsUpdateLimit")
      && noteBody.contains("logger.warning(\"[D1] pending parts-update ring full"))

check("retry replays the exact captured parts and never rebuilds or re-sends",
      retryBody.contains("updateMessagePartsReportingFailure(")
      && retryBody.contains("messageId: active.messageId, parts: active.parts")
      && !retryBody.contains("buildRawMessage")
      && !retryBody.contains("URLSession")
      && !retryBody.contains("AIClient")
      && !retryBody.contains("agentHistory"))

check("retry re-checks session + generation after every await",
      retryBody.contains("sessionId == targetSession, sessionGeneration == generation")
      && occurrences("sessionGeneration == generation", in: retryBody) >= 2
      && retryBody.contains("$0.sessionId == targetSession && $0.sessionGeneration == generation"))

check("a second tap cannot start a concurrent replay",
      retryBody.contains("!pendingMessagePartsUpdates[current].isRetrying else { return }")
      && retryBody.contains("active.isRetrying = true"))

check("a failed replay keeps the row queued and bumps attempts",
      retryBody.contains("case .failure(let error):")
      && retryBody.contains("failed.isRetrying = false")
      && retryBody.contains("failed.attempts += 1")
      && retryBody.contains("pendingMessagePartsUpdates[settled] = failed"))

check("a successful replay clears the row and refreshes the reload baseline",
      retryBody.contains("pendingMessagePartsUpdates.removeAll { $0.messageId == identity }")
      && retryBody.contains("lastKnownMessageFingerprint = fingerprint"))

// The pinned session-switch `didSet` block is left byte-identical (an existing
// CI contract fixes its text), so stale entries are excluded by PROJECTION and
// by the retry loop's own session+generation guards instead of by clearing.
check("session switch cannot surface or replay another session's in-place failure",
      vm.contains("var pendingMessagePartsUpdateForCurrentSession: PendingMessagePartsUpdate?")
      && vm.contains("$0.sessionId == sid && $0.sessionGeneration == sessionGeneration")
      && retryBody.contains("$0.sessionId == targetSession && $0.sessionGeneration == generation"))

check("every real updateMessageParts caller handles the typed failure",
      helperRunner.contains("updateMessagePartsReportingFailure(")
      && helperRunner.contains("notePendingMessagePartsFailure(")
      && rerun.contains("updateMessagePartsReportingFailure(")
      && rerun.contains("notePendingMessagePartsFailure(")
      && userAsk.contains("updateMessagePartsReportingFailure(")
      && userAsk.contains("notePendingMessagePartsFailure("))

check("the banner surfaces the in-place failure with a local-only retry button",
      banners.contains("let pendingEdit = vm.pendingMessagePartsUpdateForCurrentSession")
      && banners.contains("Task { await vm.retryPendingMessagePartsUpdate() }")
      && banners.contains(".disabled(pendingEdit.isRetrying || vm.isRetryingAnyPendingMessagePartsUpdate)"))

check("no new localization keys were introduced (existing keys reused)",
      vm.contains("var message: String = \"Message not saved — kept in chat\"")
      && banners.contains("Text(LKey(pendingEdit.message))")
      && banners.contains("Text(LKey(\"Retry Save\"))"))

if failures > 0 {
    print("R19MessagePartsUpdateRetryTests FAILED (\(failures))")
    exit(1)
}
print("R19MessagePartsUpdateRetryTests passed")
