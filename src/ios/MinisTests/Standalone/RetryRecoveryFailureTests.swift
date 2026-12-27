#!/usr/bin/env swift
// Regression checks for retry's boot/slot early exits.
// Run: swift RetryRecoveryFailureTests.swift
import Foundation

var failures = 0
func check(_ name: String, _ condition: Bool) {
    print(condition ? "PASS \(name)" : "FAIL \(name)")
    if !condition { failures += 1 }
}
let root = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
func source(_ path: String) -> String {
    (try? String(contentsOf: root.appendingPathComponent(path), encoding: .utf8)) ?? ""
}
let send = source("Agent/Chat/AIChatViewModel+Send.swift")
let start = send.range(of: "    func retry() {")
let end = send.range(of: "    /// Resume an interrupted agent loop.")
let retry = (start != nil && end != nil) ? String(send[start!.lowerBound..<end!.lowerBound]) : ""
check("retry body is readable", !retry.isEmpty)
check("retry failure after kernel boot restores resume state and error",
      retry.contains("if case .failed(let msg) = self.kernelStatus {")
      && retry.contains("self.errorMessage = \"Kernel not available: \\(msg)\"\n                self.isProcessing = false\n                self.canResume = true\n                self.endBackgroundProcessing()"))
check("user Stop during slot wait wins and finalizes stopped turn",
      retry.contains("if self.userDidCancel {\n                    self.finishStoppedTurn()\n                    return\n                }"))
check("non-Stop slot wait cancellation restores resume state and explains recovery",
      retry.contains("guard !Task.isCancelled else { return }")
      && retry.contains("self.canResume = true\n                self.errorMessage = AppLocalized(\"Could not start the retry. Tap Resume to continue.\")\n                return"))
check("normal retry still runs the existing assistant row, not a fresh send",
      retry.contains("try await self.runAgentLoop(resumingAt: existingMsgIdx, committedBlocks: existingBlockCount)"))
print(failures == 0 ? "ALL PASSED" : "\(failures) FAILED")
exit(failures == 0 ? 0 : 1)
