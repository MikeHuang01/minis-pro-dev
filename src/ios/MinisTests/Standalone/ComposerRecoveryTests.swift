#!/usr/bin/env swift
// Exercises the shipping recovery policy itself, then pins its SwiftUI wiring.
// Run: swift ComposerRecoveryTests.swift (requires the Swift toolchain).
import Foundation

var failures = 0
func check(_ label: String, _ condition: Bool) {
    print(condition ? "  ✅ \(label)" : "  ❌ \(label)")
    if !condition { failures += 1 }
}

let ios = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
func source(_ relative: String) -> String {
    (try? String(contentsOf: ios.appendingPathComponent(relative), encoding: .utf8)) ?? ""
}
func runProductionPolicy() -> (Int32, String) {
    let implementation = source("Views/Chat/AIChatView/Composer/ComposerRecovery.swift")
    let program = #"""
    import Foundation
    var failures = 0
    func check(_ label: String, _ condition: Bool) {
        print(condition ? "  ✅ \(label)" : "  ❌ \(label)")
        if !condition { failures += 1 }
    }

    // A same-frame/no-callback foreground is healthy once the real bar is
    // measured: reconcile its height, without ever changing host identity.
    var healthy = ComposerRecovery()
    healthy.begin(active: true)
    let healthyToken = healthy.generation
    let originalHost = healthy.hostRevision
    check("a stationary visible composer passes geometric validation",
          ComposerRecovery.isVisible(CGRect(x: 0, y: 720, width: 390, height: 90),
                                     in: CGRect(x: 0, y: 0, width: 390, height: 844)))
    let window = CGRect(x: 0, y: 0, width: 1024, height: 768)
    check("a composer inset by a split-view sidebar remains visible",
          ComposerRecovery.isVisible(CGRect(x: 280, y: 610, width: 744, height: 120), in: window))
    check("a sliding pane with too little visible width is rejected",
          !ComposerRecovery.isVisible(CGRect(x: 600, y: 610, width: 744, height: 120), in: window))
    check("a missing change callback reconciles measured production geometry",
          healthy.next(token: healthyToken, eligible: true, reported: false,
                       measured: 90, protected: false) == .reconcile(90))
    check("measuring never remounts the editor", healthy.hostRevision == originalHost)
    healthy.begin(active: true)
    let callbackToken = healthy.generation
    check("a callback already observed is a no-op, not a remount",
          healthy.next(token: callbackToken, eligible: true, reported: true,
                       measured: nil, protected: false) == .stop)

    // Missing anchor: ask for one layout, remount at most once, stop.
    var lost = ComposerRecovery()
    lost.begin(active: true)
    let lostToken = lost.generation
    check("first absent sample requests layout only",
          lost.next(token: lostToken, eligible: true, reported: false,
                    measured: nil, protected: false) == .requestLayout)
    check("second absent sample remounts at most once",
          lost.next(token: lostToken, eligible: true, reported: false,
                    measured: nil, protected: false) == .remount)
    let lostHost = lost.hostRevision
    check("third absent sample stops without a retry loop",
          lost.next(token: lostToken, eligible: true, reported: false,
                    measured: nil, protected: false) == .exhausted)
    check("exhausted recovery stays exhausted",
          lost.next(token: lostToken, eligible: true, reported: false,
                    measured: nil, protected: false) == .stop)
    check("the only remount advances the host revision once",
          lost.hostRevision == lostHost && lostHost == 1)
    lost.begin(active: true) // a new foreground with the same still-dead host
    let repeatedForeground = lost.generation
    check("repeated foregrounds cannot create a remount loop",
          lost.next(token: repeatedForeground, eligible: true, reported: false,
                    measured: nil, protected: false) == .requestLayout
          && lost.next(token: repeatedForeground, eligible: true, reported: false,
                       measured: nil, protected: false) == .exhausted
          && lost.hostRevision == 1)
    lost.begin(active: true)
    let healed = lost.generation
    check("a fresh geometry callback heals the latch",
          lost.next(token: healed, eligible: true, reported: true,
                    measured: nil, protected: false) == .stop)
    lost.begin(active: true)
    let laterFailure = lost.generation
    check("a new blank episode can spend its single remount",
          lost.next(token: laterFailure, eligible: true, reported: false,
                    measured: nil, protected: false) == .requestLayout
          && lost.next(token: laterFailure, eligible: true, reported: false,
                      measured: nil, protected: false) == .remount
          && lost.hostRevision == 2)

    // Never replace an editor during marked composition or voice capture.
    var editing = ComposerRecovery()
    editing.begin(active: true)
    let editingToken = editing.generation
    _ = editing.next(token: editingToken, eligible: true, reported: false,
                     measured: nil, protected: true)
    check("focused/voice composer is preserved when geometry stays absent",
          editing.next(token: editingToken, eligible: true, reported: false,
                       measured: nil, protected: true) == .exhausted
          && editing.hostRevision == 0)

    // Backgrounding, session transition and search invalidate all late work.
    var lifecycle = ComposerRecovery()
    lifecycle.begin(active: true)
    let oldToken = lifecycle.generation
    lifecycle.begin(active: false)
    check("foreground task becomes invalid on background", !lifecycle.accepts(oldToken, host: 0))
    let backgroundToken = lifecycle.generation
    check("background cannot start recovery work", lifecycle.next(token: backgroundToken,
          eligible: true, reported: false, measured: nil, protected: false) == .stop)
    let beforeHost = lifecycle.hostRevision
    lifecycle.begin(active: true)
    let switchedToken = lifecycle.generation
    check("session transition invalidates old recovery generation",
          !lifecycle.accepts(oldToken, host: beforeHost))
    _ = lifecycle.next(token: switchedToken, eligible: true, reported: false,
                       measured: nil, protected: false)
    _ = lifecycle.next(token: switchedToken, eligible: true, reported: false,
                       measured: nil, protected: false)
    check("a newer layout generation cannot accept an old host callback",
          !lifecycle.accepts(switchedToken, host: beforeHost))
    lifecycle.begin(active: true)
    let measuredToken = lifecycle.generation
    _ = lifecycle.next(token: measuredToken, eligible: true, reported: false,
                       measured: .nan, protected: false)
    check("a delayed independent measurement avoids a second remount",
          lifecycle.next(token: measuredToken, eligible: true, reported: false,
                         measured: 110, protected: true) == .reconcile(110)
          && lifecycle.hostRevision == 1)
    check("zero-size, off-screen and window-external samples are rejected",
          !ComposerRecovery.isVisible(.zero, in: CGRect(x: 0, y: 0, width: 390, height: 844))
          && !ComposerRecovery.isVisible(CGRect(x: 800, y: 0, width: 300, height: 80),
                                         in: CGRect(x: 0, y: 0, width: 390, height: 844)))
    exit(failures == 0 ? 0 : 1)
    """#
    let folder = FileManager.default.temporaryDirectory
        .appendingPathComponent("ComposerRecovery-\(ProcessInfo.processInfo.processIdentifier)")
    do {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("main.swift")
        try (implementation + "\n" + program).write(to: file, atomically: true, encoding: .utf8)
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        task.arguments = ["swift", file.path]
        let pipe = Pipe()
        task.standardOutput = pipe
        task.standardError = pipe
        try task.run()
        let output = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        task.waitUntilExit()
        return (task.terminationStatus, output)
    } catch {
        return (1, "Could not compile/run production recovery policy: \(error)\n")
    }
}

print("1. Shipping pure-Swift recovery policy")
let (policyExit, policyOutput) = runProductionPolicy()
print(policyOutput, terminator: "")
check("production policy harness passed", policyExit == 0
      && policyOutput.components(separatedBy: "✅").count - 1 >= 11)

let inputBar = source("Views/Chat/AIChatView/AIChatView+InputBar.swift")
let view = source("Views/Chat/AIChatView/AIChatView.swift")
let recoveryView = source("Views/Chat/AIChatView/AIChatView+ComposerRecovery.swift")
let runtime = source("Views/Chat/AIChatView/Composer/ComposerRecovery.swift")

print("\n2. Session, focus and SwiftUI wiring")
check("geometry rejects stale generations and leaving sessions before writing",
      inputBar.contains("inputBarRecovery.accepts(token, host: host), !pageLeaveLatch.isLeaving"))
check("stale debounce exits on generation change", inputBar.contains("inputBarRecovery.accepts(token, host: host),\n                              !pageLeaveLatch.isLeaving"))
check("foreground, entry, session, search and voice transitions arm bounded recovery",
      view.contains("restartComposerRecovery(active: scenePhase == .active, reseed: true)")
      && view.contains(".onChange(of: vm.sessionId)")
      && view.contains(".onChange(of: isChatSearchActive)")
      && view.contains(".onChange(of: voiceInputActive)")
      && view.contains(".onChange(of: scenePhase)"))
check("page departure cancels recovery", view.contains("restartComposerRecovery(active: false)"))
check("session capture fences a late probe", recoveryView.contains("session == (vm.sessionId ?? vm.draftId)"))
check("fixed three-stage schedule prevents an unbounded wait", runtime.contains("static let delaysMS: [Double] = [900, 300, 600]"))
check("only recovery remount changes the input subtree identity", inputBar.contains(".id(host)"))
check("input text is still VM-bound and is never rewritten by recovery",
      view.contains("var inputTextBinding: Binding<String>")
      && !recoveryView.contains("vm.inputText =") && !recoveryView.contains("inputTextBinding ="))
check("recovering geometry does not force focus or resign the responder",
      !recoveryView.contains("inputFocused = true") && !recoveryView.contains("endEditing("))

exit(failures == 0 ? 0 : 1)
