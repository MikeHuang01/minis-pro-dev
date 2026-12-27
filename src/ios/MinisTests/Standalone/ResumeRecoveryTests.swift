#!/usr/bin/env swift
// Regression coverage for interrupted-turn recovery and compact divider text.
// Run from macOS with: swift ResumeRecoveryTests.swift
import Foundation

var failures = 0
func check(_ label: String, _ ok: Bool) {
    print(ok ? "  ✅ \(label)" : "  ❌ \(label)")
    if !ok { failures += 1 }
}
let iosRoot = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
func source(_ rel: String) -> String {
    (try? String(contentsOf: iosRoot.appendingPathComponent(rel), encoding: .utf8)) ?? ""
}
let send = source("Agent/Chat/AIChatViewModel+Send.swift")
let compact = source("Agent/Chat/AIChatViewModel+Compaction.swift")
let persistence = source("Agent/Chat/AIChatViewModel+Persistence.swift")
let resume = send.range(of: "func resume() {").flatMap { start in
    send.range(of: "func resumeUnansweredUserTurn(", range: start.lowerBound..<send.endIndex)
        .map { String(send[start.lowerBound..<$0.lowerBound]) }
} ?? ""
check("resume source files readable", !send.isEmpty && !compact.isEmpty && !persistence.isEmpty)
check("resume still requires idle interrupted turn", resume.contains("guard !isProcessing, canResume else"))
check("duplicate tap is logged without duplicate mutation", resume.contains("[Resume] ignored: processing=")
      && resume.range(of: "guard !isProcessing, canResume else")!.lowerBound < resume.range(of: "canResume = false")!.lowerBound)
check("missing/unsupported transcript tails surface an error", resume.contains("no message to resume")
      && resume.contains("cannot be resumed from its current message"))
check("slot cancellation restores the resume affordance", resume.contains("guard let slotLease = await self.acquireSessionSlot(resumeSid) else {")
      && resume.contains("self.canResume = true\n                self.errorMessage = AppLocalized(\"Could not start the interrupted task."))
check("user Stop wins during resume slot wait", resume.contains("if self.userDidCancel {\n                    self.finishStoppedTurn()\n                    return\n                }")
      && resume.contains("guard !Task.isCancelled else { return }"))
check("kernel failure leaves the interrupted task resumable", resume.contains("self.errorMessage = \"Kernel not available: \\(msg)\"\n                self.isProcessing = false\n                self.canResume = true"))
check("loop failure surfaces error and preserves retry", resume.contains("self.canResume = true\n                    self.errorMessage = displayDesc"))
check("normal no-content resume return stays recoverable", resume.contains("runAgentLoop(resumingAt: existingMsgIdx, committedBlocks: existingBlockCount)")
      && resume.contains("The interrupted task produced no new content. Tap Resume to try again.")
      && resume.contains("self.canResume = true"))
check("only terminal checkpoint is bypassed for unanswered user tail",
      resume.contains("let unansweredUserTail = messages.last?.role == .user")
      && resume.contains("case .terminal where unansweredUserTail:")
      && resume.contains("case .terminal:")
      && resume.contains("case .askUser:")
      && resume.contains("case .leaveSuspended:")
      && resume.contains("resumeUnansweredUserTurn()"))
check("pending user_ask blocks explicit resume with an explanation",
      resume.contains("UserAskCenter.shared.hasPendingAsk(inSession: sid)")
      && resume.contains("Answer the pending question before continuing this task."))
check("resume UI is wired from footer through coordinator to VM",
      source("Views/Chat/AIChatView/AIChatView+MessagesArea.swift").contains("onResume: { vm.resume();")
      && source("Agent/MessageList/CollectionViewMessageListV3/Coordinator/MessageListV3Coordinator+BridgeUpdates.swift").contains("bridge.onResume = (isLast && self.onResume != nil)")
      && source("Agent/MessageList/CollectionViewMessageListV3/Cells/BridgedAssistantFooterV3.swift").contains("Button(action: onResume)"))
let footer = source("Agent/MessageList/CollectionViewMessageListV3/Cells/BridgedAssistantFooterV3.swift")
check("resume control is at least 44pt high with accessible target",
      footer.contains(".padding(.horizontal, 12).padding(.vertical, 11)")
      && footer.contains(".accessibilityHint(AppLocalized(\"Continue the interrupted response\"))"))
check("new compaction divider uses localized 64-bit count", compact.contains("String(format: AppLocalized(\"%lld messages compacted\"), Int64(marker.compactedCount))"))
check("reloaded compaction divider uses localized 64-bit count", persistence.contains("String(format: AppLocalized(\"%lld messages compacted\"), Int64(marker.compactedCount))"))
print(failures == 0 ? "ALL PASSED" : "❌ \(failures) FAILED")
exit(failures == 0 ? 0 : 1)
