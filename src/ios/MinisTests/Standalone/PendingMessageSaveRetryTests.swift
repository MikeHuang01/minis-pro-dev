#!/usr/bin/env swift
// R18.1 D1: source-contract checks for the explicit, local-only retry path.
// The shipping view model needs UIKit/SwiftUI, so this gate pins the exact
// invariants that make the retry safe. Real SQLite failure injection belongs
// to the simulator XCTest lane; this harness runs on the macOS standalone gate.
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

let vm = readIOS("Agent/Chat/AIChatViewModel.swift")
let persistence = readIOS("Agent/Chat/AIChatViewModel+Persistence.swift")
let banners = readIOS("Views/Chat/AIChatView/AIChatView+Banners.swift")
let catalog = readIOS("Localizable.xcstrings")
let persistBody = section(persistence, from: "func persistAgentMessage(_ msg: AgentMessage, historyIndex: Int? = nil", to: "func retryPendingMessageSave() async {")
let retryBody = code(section(persistence, from: "func retryPendingMessageSave() async {", to: "/// [T-error-persist-ios] Persist (or clear"))
let codePersist = code(persistBody)

check("pending failure stores the exact encoded row and its stable id",
      vm.contains("let raw: RawMessage") && vm.contains("let historyIndex: Int?")
      && vm.contains("let sessionGeneration: UInt64") && vm.contains("var isRetrying = false")
      && codePersist.contains("pendingMessageSaveFailure = PendingMessageSaveFailure(sessionId: raw.sessionId, sessionGeneration: sessionGeneration, raw: raw, historyIndex: idx)"))
check("only a committed append is considered persisted",
      codePersist.contains("let appended = await ChatStore.shared.appendMessage(raw)")
      && codePersist.contains("guard appended else {"))
check("the failed row is captured only in the append-failure branch",
      occurrences("pendingMessageSaveFailure = PendingMessageSaveFailure", in: codePersist) == 1
      && occurrences("pendingMessageSaveFailure = PendingMessageSaveFailure", in: code(persistence)) == 1)
check("retry reuses pending.raw and never rebuilds or sends it",
      retryBody.contains("await ChatStore.shared.appendMessage(pending.raw)")
      && !retryBody.contains("buildRawMessage")
      && !retryBody.contains("send(") && !retryBody.contains("sendMessage")
      && !retryBody.contains("URLSession") && !retryBody.contains("AIClient"))
check("a second tap cannot start a concurrent retry",
      retryBody.contains("!pending.isRetrying else { return }")
      && retryBody.contains("pending.isRetrying = true")
      && occurrences("await ChatStore.shared.appendMessage(pending.raw)", in: retryBody) == 1)
check("retry rejects another session or a stale session generation",
      retryBody.contains("pending.sessionId == sessionId")
      && retryBody.contains("pending.sessionGeneration == sessionGeneration")
      && retryBody.contains("sessionGeneration == generation")
      && occurrences("sessionGeneration == generation", in: retryBody) >= 3)
check("post-await completion is identity-checked before writing baseline or clearing",
      occurrences("pendingMessageSaveFailure?.raw.id == identity else { return }", in: retryBody) == 3)
check("a failed retry preserves the row, bumping attempts and leaving a retry button",
      retryBody.contains("guard ok else {") && retryBody.contains("pending.isRetrying = false")
      && retryBody.contains("pending.attempts += 1")
      && retryBody.contains("Message not saved — kept in chat. Retry failed.")
      && retryBody.contains("pendingMessageSaveFailure = pending"))
check("successful retry assigns the original id to the exact history entry, not by a role guess",
      retryBody.contains("if let idx = pending.historyIndex, agentHistory.indices.contains(idx) {")
      && retryBody.contains("agentHistory[idx].dbMessageId = pending.raw.id")
      && retryBody.contains("pendingMessageSaveFailure = nil"))
check("historyIndex is explicit in persist signature and existing call sites use their real index",
      persistBody.contains("historyIndex: Int? = nil")
      && codePersist.contains("if let historyIndex, agentHistory.indices.contains(historyIndex)")
      && codePersist.contains("agentHistory[historyIndex].dbMessageId == nil")
      && codePersist.contains("agentHistory[historyIndex].role == msg.role")
      && readIOS("Agent/Chat/AIChatViewModel+AgentLoop.swift").contains("persistAgentMessage(assistantMessage, historyIndex:")
      && readIOS("Agent/Chat/AIChatViewModel+Send.swift").contains("persistAgentMessage(userMessage, historyIndex:")
      && readIOS("Agent/Chat/AIChatViewModel+PromptQueue.swift").contains("persistAgentMessage(queueAgentMsg, historyIndex:"))
check("switching sessions bumps generation and drops the old session failure",
      vm.contains("sessionGeneration &+= 1") && vm.contains("pendingMessageSaveFailure = nil"))
check("chat UI exposes a dedicated retry button wired only to retryPendingMessageSave",
      banners.contains("if let pending = vm.pendingMessageSaveFailure {")
      && banners.contains("Task { await vm.retryPendingMessageSave() }")
      && banners.contains(".disabled(pending.isRetrying)")
      && banners.contains("Text(LKey(\"Retry Save\"))")
      && banners.contains("Text(LKey(pending.message))"))
check("new banner keys have en and Simplified/Traditional Chinese catalog entries",
      ["Message not saved — kept in chat", "Message not saved — kept in chat. Retry failed.", "Retry Save", "Retry saving message"]
        .allSatisfy { catalog.contains("\"\($0)\" : {") && catalog.contains("zh-Hans") && catalog.contains("zh-Hant") })

if failures > 0 {
    print("PendingMessageSaveRetryTests FAILED (\(failures))")
    exit(1)
}
print("PendingMessageSaveRetryTests passed")
