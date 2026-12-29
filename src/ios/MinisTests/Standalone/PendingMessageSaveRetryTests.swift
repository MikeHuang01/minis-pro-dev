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
let privacy = readIOS("Agent/Chat/AIChatViewModel+R20Privacy.swift")
let banners = readIOS("Views/Chat/AIChatView/AIChatView+Banners.swift")
let catalog = readIOS("Localizable.xcstrings")
let persistBody = section(persistence, from: "func persistAgentMessage(_ msg: AgentMessage, historyIndex: Int? = nil", to: "func retryPendingMessageSave() async {")
let retryBody = code(section(persistence, from: "func retryPendingMessageSave() async {", to: "/// [T-error-persist-ios] Persist (or clear"))
let codePersist = code(persistBody)
let persistRawBody = code(section(privacy, from: "func r20PersistRaw(", to: "func r20EphemeralWriteStats("))
check("late writes do not mutate a rebound session's retry queue or baseline",
      codePersist.contains("let saveGeneration = sessionGeneration")
      && codePersist.contains("guard raw.sessionId == sid else { return nil }")
      && occurrences("guard sessionId == sid, sessionGeneration == saveGeneration else { return nil }", in: codePersist) == 2)

check("pending failure stores the exact encoded row and its stable id",
      vm.contains("let raw: RawMessage") && vm.contains("let historyIndex: Int?")
      && vm.contains("let sessionGeneration: UInt64") && vm.contains("var isRetrying = false")
      && codePersist.contains("let failure = PendingMessageSaveFailure(sessionId: raw.sessionId, sessionGeneration: sessionGeneration, raw: raw, historyIndex: idx)")
      && codePersist.contains("pendingMessageSaveFailures.append(failure)"))
check("only a committed append is considered persisted in the owning domain",
      codePersist.contains("let appended: Bool")
      && codePersist.contains("appended = try await region.append(raw, for: r20ExpectedHandle, runGeneration: r20EphemeralRunGeneration)")
      && codePersist.contains("appended = await ChatStore.shared.appendMessage(raw)")
      && codePersist.contains("if let region = r20Region {\n            guard r20CanCommit(r20ExpectedHandle), await region.isRetiredForR20(r20ExpectedHandle) == false else { return nil }\n        }")
      && codePersist.contains("guard appended else {")
      && persistRawBody.contains("guard expected == captured, r20CanCommit(captured),")
      && persistRawBody.contains("raw.sessionId == captured.id else { return false }")
      && persistRawBody.contains("return await ChatStore.shared.appendMessage(raw)")
      && persistRawBody.contains("guard r20EphemeralRunGeneration > 0 else { return false }")
      && persistRawBody.contains("return try await store.append(raw, for: captured, runGeneration: r20EphemeralRunGeneration, at: Date())")
      && !persistRawBody.contains("ChatStore.shared.appendMessage(raw) }"))
check("multiple failed rows are queued in order and same-id failures replace rather than duplicate",
      codePersist.contains("if let duplicate = pendingMessageSaveFailures.firstIndex(where: { $0.raw.id == raw.id }) {")
      && codePersist.contains("pendingMessageSaveFailures[duplicate] = failure")
      && codePersist.contains("pendingMessageSaveFailures.append(failure)")
      && occurrences("pendingMessageSaveFailure = PendingMessageSaveFailure", in: code(persistence)) == 0)
check("retry iterates the current session's pending raw rows and never rebuilds or sends them",
      retryBody.contains("for pending in targets {")
      && retryBody.contains("pendingMessageSaveFailures.firstIndex(where: { $0.raw.id == pending.raw.id })")
      && retryBody.contains("await r20PersistRaw(active.raw, expected: r20SessionHandle)")
      && !retryBody.contains("buildRawMessage")
      && !retryBody.contains("send(") && !retryBody.contains("sendMessage")
      && !retryBody.contains("URLSession") && !retryBody.contains("AIClient"))
check("a second tap cannot start a concurrent retry",
      retryBody.contains("!pendingMessageSaveFailures[current].isRetrying else { return }")
      && retryBody.contains("active.isRetrying = true")
      && retryBody.contains("!targets.isEmpty else { return }")
      && occurrences("await r20PersistRaw(active.raw, expected: r20SessionHandle)", in: retryBody) == 1)
check("retry rejects another session or a stale session generation",
      retryBody.contains("sessionId == targetSession, sessionGeneration == generation")
      && retryBody.contains("$0.sessionId == targetSession && $0.sessionGeneration == generation")
      && occurrences("sessionGeneration == generation", in: retryBody) >= 3)
check("post-await completion is identity-checked by raw id before writing baseline or clearing",
      occurrences("pendingMessageSaveFailures.firstIndex(where: { $0.raw.id == identity })", in: retryBody) == 1
      && occurrences("pendingMessageSaveFailures.contains(where: { $0.raw.id == identity })", in: retryBody) == 1
      && retryBody.contains("pendingMessageSaveFailures.removeAll { $0.raw.id == identity }"))
check("a failed retry preserves the row, bumping attempts and leaving a retry button",
      retryBody.contains("guard ok else {") && retryBody.contains("failed.isRetrying = false")
      && retryBody.contains("failed.attempts += 1")
      && retryBody.contains("Message not saved — kept in chat. Retry failed.")
      && retryBody.contains("pendingMessageSaveFailures[settled] = failed")
      && retryBody.contains("continue"))
check("successful retry assigns the original id to the exact history entry, not by a role guess",
      retryBody.contains("if let idx = active.historyIndex, agentHistory.indices.contains(idx),")
      && retryBody.contains("agentHistory[idx].dbMessageId = identity")
      && retryBody.contains("agentHistory[idx].dbMessageId == nil")
      && retryBody.contains("pendingMessageSaveFailures.removeAll { $0.raw.id == identity }"))
check("historyIndex is explicit in persist signature and existing call sites use their real index",
      persistBody.contains("historyIndex: Int? = nil")
      && codePersist.contains("if let historyIndex, agentHistory.indices.contains(historyIndex)")
      && codePersist.contains("agentHistory[historyIndex].dbMessageId == nil")
      && codePersist.contains("agentHistory[historyIndex].role == msg.role")
      && readIOS("Agent/Chat/AIChatViewModel+AgentLoop.swift").contains("persistAgentMessage(assistantMessage, historyIndex:")
      && readIOS("Agent/Chat/AIChatViewModel+Send.swift").contains("persistAgentMessage(userMessage, historyIndex:")
      && readIOS("Agent/Chat/AIChatViewModel+PromptQueue.swift").contains("persistAgentMessage(queueAgentMsg, historyIndex:"))
check("switching sessions bumps generation and drops the old session failure",
      vm.contains("@Published var pendingMessageSaveFailures: [PendingMessageSaveFailure] = []")
      && vm.contains("sessionGeneration &+= 1") && vm.contains("pendingMessageSaveFailures.removeAll()"))
check("chat UI exposes a dedicated retry button wired only to retryPendingMessageSave",
      banners.contains("if let pending = vm.pendingMessageSaveFailure {")
      && banners.contains("Task { await vm.retryPendingMessageSave() }")
      && banners.contains(".disabled(pending.isRetrying || vm.isRetryingAnyPendingMessageSave)")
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
