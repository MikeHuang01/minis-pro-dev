import Foundation

/// [T-ios-katex-launch-warmup-hang] Pure decision logic for when the fallback
/// KaTeX renderer may build its `WKWebView`.
///
/// Background: R18 added a launch-time warm-up that, 2 s after start, created a
/// `WKWebView` and inserted it into the app's key window. The 2026-12-22 device
/// crash (crash-20261222-231616.log) shows the app going `active`, the
/// `[KaTeXRenderer] WKWebView attached to window` line landing two seconds
/// later, and a 9797 ms main-thread hang stacking UIKitCore layout under
/// SwiftUI/AttributeGraph. WebKit start-up plus a key-window `insertSubview`
/// is not something a launch/idle background path may do.
///
/// The rule this file encodes, and that `KaTeXRenderer` follows:
///
///   1. A warm-up request NEVER authorizes WebKit. Only a real formula does.
///   2. Even with demand, the first `WKWebView` is created on a later run-loop
///      turn, so the frame that queued the formula does not pay for it.
///   3. Attaching to the window is part of creation and is therefore equally
///      gated: one decision drives both.
///
/// Kept Foundation-only and free of UIKit/WebKit so the executable standalone
/// harness (`R18KaTeXWebViewPolicyTests`) can compile this exact file.
enum KaTeXWebViewPolicy {

    /// Why the renderer might want to construct WebKit.
    enum Trigger: Equatable {
        /// `warmUp()` — launch timing or an idle moment. Never sufficient alone.
        case warmUp
        /// A queued render request, i.e. a formula that is actually on screen.
        case demand
    }

    /// One factory invocation, in the order the renderer performs it.
    enum Action: Equatable {
        /// Do not construct a `WKWebView` on this turn.
        case skip
        /// Queue construction for a subsequent run-loop turn.
        case deferCreation
        /// Construct now (only reachable from a deferred hand-off).
        case createNow
    }

    /// Should `warmUp()` be allowed to start any WebKit work at all?
    ///
    /// Always `false`. Kept as a function rather than a comment so call sites and
    /// tests share one answer, and so re-introducing a launch warm-up has to
    /// delete a test instead of quietly adding a timer.
    static func allowsWebKit(for trigger: Trigger) -> Bool {
        switch trigger {
        case .warmUp: return false
        case .demand: return true
        }
    }

    /// Decide what the renderer should do for `trigger` right now.
    ///
    /// - Parameters:
    ///   - trigger: what asked for the renderer.
    ///   - webViewExists: `webView != nil`.
    ///   - creationAlreadyScheduled: a deferred creation is already pending on
    ///     the main queue. A second schedule would build two WebViews, so the
    ///     duplicate is skipped.
    ///   - demandSeen: a real formula has queued at least once. Guards the
    ///     deferred hand-off: if demand somehow drains before it runs (queue
    ///     cleared, all completions cancelled), WebKit is not built after all.
    ///   - queueIsEmpty: whether a render is still waiting on the deferred turn.
    ///   - runningInsideDeferredHandoff: the deferred block is what is asking.
    static func decide(trigger: Trigger,
                       webViewExists: Bool,
                       creationAlreadyScheduled: Bool,
                       demandSeen: Bool,
                       queueIsEmpty: Bool,
                       runningInsideDeferredHandoff: Bool) -> Action {
        // Already built — nothing to create, the renderer goes straight to
        // `isReady` / rendering.
        guard !webViewExists else { return .skip }

        switch trigger {
        case .warmUp:
            // The whole point of the fix: launch/idle never builds WebKit.
            return .skip

        case .demand:
            // A formula is waiting. Never build on the turn that asked: that
            // turn belongs to SwiftUI's render pass.
            guard !runningInsideDeferredHandoff else {
                // The deferred turn has arrived. Create only if the demand is
                // still real — otherwise the postponement became unnecessary
                // and building an unused WebView is exactly the leak we are
                // avoiding.
                return (demandSeen && !queueIsEmpty) ? .createNow : .skip
            }
            guard demandSeen, !queueIsEmpty else { return .skip }
            return creationAlreadyScheduled ? .skip : .deferCreation
        }
    }
}