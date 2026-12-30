#!/usr/bin/env swift
// Source-level wiring checks for the production R20 streaming display path.
// SwiftUI/UIKit integration remains covered by R20DisplayTests in XCTest.

import Foundation

var failures = 0
var passes = 0
func check(_ name: String, _ condition: Bool) {
    if condition { passes += 1 } else { failures += 1; print("FAIL \(name)") }
}

let here = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
let ios = here.deletingLastPathComponent().deletingLastPathComponent()
let chat = ios.appendingPathComponent("Agent/Chat")
let sse = try String(contentsOf: chat.appendingPathComponent("AIChatViewModel+SSEStream.swift"), encoding: .utf8)
let loop = try String(contentsOf: chat.appendingPathComponent("AIChatViewModel+AgentLoop.swift"), encoding: .utf8)

check("agent loop begins a distinct display generation",
      loop.contains("_ = beginStreamingDisplayRun(sessionHandle: r20SessionHandle)"))
check("SSE captures one run token before event consumption",
      sse.contains("let displayRunToken = await MainActor.run { self.currentDisplayRunToken }"))
check("batch snapshots use token-aware display submission",
      sse.contains("self.submitStreamingTextBlockContent(\n                                runToken: displayRunToken"))
check("tool-boundary terminal text uses identity-safe final commit",
      sse.contains("self.commitStreamingDisplayFinal(\n                                runToken: displayRunToken"))
check("drip closure uses captured block identity and generation",
      sse.contains("runToken: DisplayRunToken, messageId: UUID, blockId: UUID")
      && sse.contains("self.isDisplayTokenCurrent(runToken)"))

print("R20 streaming display wiring: \(passes) passed, \(failures) failed")
exit(failures == 0 ? 0 : 1)
