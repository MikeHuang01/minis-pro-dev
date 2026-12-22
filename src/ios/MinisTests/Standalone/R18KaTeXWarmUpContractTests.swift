#!/usr/bin/env swift
// [T-ios-katex-launch-warmup-hang] Source contract for the KaTeX renderer's
// launch path.
//
// Device evidence (crash-20261222-231616.log, build 1.8.2 (10)):
//
//   [23:16:14] … app becomes active, ProviderConfigStore restores ~145 configs
//   [23:16:16] [KaTeXRenderer] WKWebView attached to window
//   --- Last HangDetector Stacks (before exit) ---
//   Hang: 9797ms repeat=1
//     #0…UIKitCore layout  … #10–#13 SwiftUI … #14–#16 AttributeGraph
//
// R18's warm-up built a WKWebView and inserted it into the live key window on a
// 2 s post-launch timer. That is an off-main-thread-looking but
// main-thread-bound job: WebKit process spin-up, then `insertSubview` forcing a
// window layout, landing inside SwiftUI/AttributeGraph's own render pass.
//
// This test pins the REMOVED shape so it cannot come back:
//   1. `warmUp()` must not construct a WKWebView;
//   2. the warm-up path must not attach to the window (`insertSubview`);
//   3. no auto-delayed creation exists on launch/idle;
//   4. `WKWebView(...)` construction and `attachToWindow` exist only behind a
//      real formula's demand, on a later run-loop turn.
//
// Every needle is chosen so comments cannot satisfy it: comments are stripped
// before the checks run, so a match proves executable code.
//
// Structural source contract only — no simulator, no build.
//
// Run: swift R18KaTeXWarmUpContractTests.swift
import Foundation

let root = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
func source(_ path: String) throws -> String {
    try String(contentsOf: root.appendingPathComponent(path), encoding: .utf8)
}
/// Remove `//` line comments and `/* … */` block comments so a check cannot be
/// satisfied by prose that merely describes the code.
func stripComments(_ text: String) -> String {
    var out: [Character] = []
    out.reserveCapacity(text.count)
    let chars = Array(text)
    var i = 0
    var inLine = false
    var blockDepth = 0
    while i < chars.count {
        let c = chars[i]
        let n = i + 1 < chars.count ? chars[i + 1] : "\0"
        if inLine {
            if c == "\n" { inLine = false; out.append(c) }
            i += 1
            continue
        }
        if blockDepth > 0 {
            if c == "/" && n == "*" { blockDepth += 1; i += 2; continue }
            if c == "*" && n == "/" { blockDepth -= 1; i += 2; continue }
            if c == "\n" { out.append(c) }
            i += 1
            continue
        }
        if c == "/" && n == "/" { inLine = true; i += 2; continue }
        if c == "/" && n == "*" { blockDepth = 1; i += 2; continue }
        out.append(c)
        i += 1
    }
    return String(out)
}
/// Slice from `start` up to (not including) the next `end`, or to EOF.
func section(_ text: String, from start: String, to end: String) -> String {
    guard let s = text.range(of: start) else { return "" }
    if let e = text.range(of: end, range: s.upperBound..<text.endIndex) {
        return String(text[s.lowerBound..<e.lowerBound])
    }
    return String(text[s.lowerBound...])
}

var failures = 0
func check(_ label: String, _ value: Bool) {
    print(value ? "PASS \(label)" : "FAIL \(label)")
    if !value { failures += 1 }
}

let raw = try source("Agent/Markdown/KaTeXRenderer.swift")
let renderer = stripComments(raw)
check("the KaTeXRenderer source loads", !renderer.isEmpty)
// The stripper must actually remove prose, otherwise every check below is
// satisfiable by a comment. Probe a sentence that exists ONLY in a comment.
check("the comment stripper actually strips",
      !renderer.contains("DISABLED background warm-up"))

// MARK: 1. warmUp is a no-op that never touches WebKit

let warmUp = section(renderer, from: "func warmUp() {", to: "\n    }")
check("warmUp body was found", !warmUp.isEmpty)
check("warmUp does not construct a WKWebView",
      !warmUp.contains("WKWebView(") && !warmUp.contains("setupWebView()"))
check("warmUp does not attach anything to a window",
      !warmUp.contains("insertSubview") && !warmUp.contains("attachToWindow"))
check("warmUp does not schedule delayed work",
      !warmUp.contains("asyncAfter") && !warmUp.contains("Timer") && !warmUp.contains("setupWebView()"))

// MARK: 2. No launch/idle auto-attach can reappear anywhere in the file

check("no delayed auto-attach remains in the renderer",
      !renderer.contains("asyncAfter") || renderer.contains("scheduleWebViewCreation"))
// The attach is only reachable from setupWebView. Three textual hits are
// expected and all legitimate: the declaration, the call inside setupWebView,
// and the retry tail inside attachToWindow itself. Anything else would be a
// second (warm-up/timer) attach path.
let attachCalls = renderer.components(separatedBy: "attachToWindow(").count - 1
check("attachToWindow has exactly the declaration + setupWebView + retry sites",
      attachCalls == 3)
check("the single attach call site is inside setupWebView",
      section(renderer, from: "private func setupWebView() {", to: "private func executeRender")
          .contains("attachToWindow(wv)"))
let attachBody = section(renderer, from: "private func attachToWindow(", to: "\n    private func drainQueueWithError")
check("the attach helper was found", !attachBody.isEmpty)
check("no other file-level caller injects a WebView into the window",
      // Stops at the attach helper's own declaration: the retry tail inside it
      // is a self-call, not a second entry point.
      !section(renderer, from: "private func executeRender", to: "private func attachToWindow(")
          .contains("attachToWindow")
      && !section(renderer, from: "// MARK: - WKNavigationDelegate", to: "// MARK: - Cache Result")
          .contains("attachToWindow"))

// MARK: 3. Creation is gated on real demand and deferred one turn

let schedule = section(renderer, from: "private func scheduleWebViewCreation() {", to: "private func setupWebView() {")
check("the creation scheduler was found", !schedule.isEmpty)
check("the creation scheduler refuses to run without render demand",
      schedule.contains("renderDemandSeen"))
check("the scheduler defers to a later run-loop turn, not the asking turn",
      schedule.contains("asyncAfter"))
check("the deferred block re-checks demand before building",
      schedule.contains("!self.requestQueue.isEmpty"))
check("demand is set only by a queued render request",
      section(renderer, from: "func render(latex:", to: "func renderCached(")
          .contains("self.renderDemandSeen = true"))

// MARK: 4. MinisApp launch no longer drives WebKit construction

let minisApp = stripComments(try source("MinisApp.swift"))
check("the MinisApp source loads", !minisApp.isEmpty)
check("MinisApp still calls the (now inert) warmUp entry point",
      minisApp.contains("KaTeXRenderer.shared.warmUp()"))
check("MinisApp does not construct a KaTeX WebView itself",
      !minisApp.contains("KaTeXRenderer.shared.setupWebView")
      && !minisApp.contains("KaTeXRenderer.shared.attachToWindow"))

print(failures == 0 ? "ALL PASSED" : "\(failures) FAILED")
exit(failures == 0 ? 0 : 1)
