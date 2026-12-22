#!/usr/bin/env swift
// [T-ios-katex-launch-warmup-hang] Executable harness for the shipping
// `KaTeXWebViewPolicy` — the pure decision logic that decides when the fallback
// KaTeX renderer may construct/attach its WKWebView.
//
// WHY THIS EXISTS: the 2026-12-22 device crash
// (crash-20261222-231616.log) shows the app going `active` at 23:16:14, the
// `[KaTeXRenderer] WKWebView attached to window` line at 23:16:16, and a
// 9797 ms main-thread hang whose stack is UIKitCore layout under
// SwiftUI/AttributeGraph. R18's launch warm-up (2 s post-launch timer →
// `setupWebView()` → `attachToWindow`) is exactly that shape.
//
// This harness compiles the SHIPPING policy file (copied beside a generated
// main.swift by scripts/r17_run_standalone_tests.sh), so a change that lets a
// warm-up create WebKit fails here rather than on a device.
//
// Run: swift R18KaTeXWebViewPolicyTests.swift
import Foundation

var failures = 0
func check(_ label: String, _ value: Bool) {
    print(value ? "PASS \(label)" : "FAIL \(label)")
    if !value { failures += 1 }
}

// MARK: - 1. Warm-up never authorizes WebKit

check("warmUp never allows WebKit at all",
      KaTeXWebViewPolicy.allowsWebKit(for: .warmUp) == false)
check("a real formula does allow WebKit",
      KaTeXWebViewPolicy.allowsWebKit(for: .demand) == true)

// The launch shape: warm-up with nothing else going on must be a skip, never
// a defer and certainly never a create.
check("warmUp with no existing WebView is a no-op",
      KaTeXWebViewPolicy.decide(trigger: .warmUp,
                                webViewExists: false,
                                creationAlreadyScheduled: false,
                                demandSeen: false,
                                queueIsEmpty: true,
                                runningInsideDeferredHandoff: false) == .skip)
// A warm-up that races a real render must still not create: the demand path
// owns construction, so the timer cannot smuggle in a second WebView.
check("warmUp never defers even when a formula is queued",
      KaTeXWebViewPolicy.decide(trigger: .warmUp,
                                webViewExists: false,
                                creationAlreadyScheduled: false,
                                demandSeen: true,
                                queueIsEmpty: false,
                                runningInsideDeferredHandoff: false) == .skip)
check("warmUp never creates inside a deferred hand-off either",
      KaTeXWebViewPolicy.decide(trigger: .warmUp,
                                webViewExists: false,
                                creationAlreadyScheduled: true,
                                demandSeen: true,
                                queueIsEmpty: false,
                                runningInsideDeferredHandoff: true) == .skip)

// MARK: - 2. Demand defers; it does not build on the asking turn

check("first formula defers WebKit instead of building it inline",
      KaTeXWebViewPolicy.decide(trigger: .demand,
                                webViewExists: false,
                                creationAlreadyScheduled: false,
                                demandSeen: true,
                                queueIsEmpty: false,
                                runningInsideDeferredHandoff: false) == .deferCreation)
check("a second request during the defer does not schedule a duplicate",
      KaTeXWebViewPolicy.decide(trigger: .demand,
                                webViewExists: false,
                                creationAlreadyScheduled: true,
                                demandSeen: true,
                                queueIsEmpty: false,
                                runningInsideDeferredHandoff: false) == .skip)
check("the deferred turn builds once the demand is real",
      KaTeXWebViewPolicy.decide(trigger: .demand,
                                webViewExists: false,
                                creationAlreadyScheduled: false,
                                demandSeen: true,
                                queueIsEmpty: false,
                                runningInsideDeferredHandoff: true) == .createNow)
check("the deferred turn does nothing if the queue drained meanwhile",
      KaTeXWebViewPolicy.decide(trigger: .demand,
                                webViewExists: false,
                                creationAlreadyScheduled: false,
                                demandSeen: true,
                                queueIsEmpty: true,
                                runningInsideDeferredHandoff: true) == .skip)
// demandSeen false is the "no formula ever asked" case — this is what a
// relaunched warm-up timer looks like if it forgets to check demand.
check("demand without a seen request does not defer",
      KaTeXWebViewPolicy.decide(trigger: .demand,
                                webViewExists: false,
                                creationAlreadyScheduled: false,
                                demandSeen: false,
                                queueIsEmpty: false,
                                runningInsideDeferredHandoff: false) == .skip)
check("demand without a seen request does not create later either",
      KaTeXWebViewPolicy.decide(trigger: .demand,
                                webViewExists: false,
                                creationAlreadyScheduled: false,
                                demandSeen: false,
                                queueIsEmpty: false,
                                runningInsideDeferredHandoff: true) == .skip)

// MARK: - 3. An existing WebView is never rebuilt

check("an existing WebView short-circuits every trigger",
      [KaTeXWebViewPolicy.Trigger.warmUp, .demand].allSatisfy { trigger in
          KaTeXWebViewPolicy.decide(trigger: trigger,
                                    webViewExists: true,
                                    creationAlreadyScheduled: false,
                                    demandSeen: true,
                                    queueIsEmpty: false,
                                    runningInsideDeferredHandoff: true) == .skip
      })

print(failures == 0 ? "ALL PASSED" : "\(failures) FAILED")
exit(failures == 0 ? 0 : 1)