import Foundation

/// Lock-protected smooth reveal target with an event stream for idle waiting.
/// The task never polls every tick while caught up: it awaits a new update,
/// finish or cancel event. The shipping task (in StreamingDisplayViewModel)
/// sleeps for `tickMillis` only when there is actually backlog to reveal.
final class R20SmoothTextDrip: @unchecked Sendable {
    static let maxLength = 3000
    static let tickMillis: Double = 45
    static let catchUp: Double = 0.16

    private let lock = NSLock()
    private var target = ""
    private var shownCharacters = 0
    private var finished = false
    private var cancelled = false
    private var suspended = false
    private var revision: UInt64 = 0
    private let continuation: AsyncStream<Void>.Continuation
    let updates: AsyncStream<Void>

    init() {
        var captured: AsyncStream<Void>.Continuation!
        self.updates = AsyncStream<Void>(bufferingPolicy: .bufferingNewest(1)) { captured = $0 }
        self.continuation = captured
    }

    deinit {
        // Release any task suspended on the update stream when the producer
        // drops its last reference without calling finish/cancel.
        continuation.finish()
    }

    func update(_ text: String) {
        lock.lock()
        if cancelled || finished { lock.unlock(); return }
        // A replacement that is not an extension is a new text identity, not a
        // continuation of the previous prefix; restart the reveal for it.
        if !text.hasPrefix(target) { shownCharacters = 0 }
        target = text
        revision &+= 1
        if shownCharacters > target.count { shownCharacters = target.count }
        lock.unlock()
        _ = continuation.yield()
    }

    func finish() {
        lock.lock()
        finished = true
        revision &+= 1
        lock.unlock()
        _ = continuation.yield()
    }

    func cancel() {
        lock.lock()
        cancelled = true
        revision &+= 1
        lock.unlock()
        _ = continuation.yield()
    }

    /// Wakes a consumer waiting on `updates` when its Swift Task is cancelled
    /// without touching the reveal target/cursor. The loop rechecks cancellation.
    func wakeForCancellation() {
        _ = continuation.yield()
    }

    /// Off-screen/background: keep the newest target and cursor but stop
    /// producing reveal ticks. The consumer task suspends on `updates`.
    func suspend() {
        lock.lock()
        guard !suspended else { lock.unlock(); return }
        suspended = true
        revision &+= 1
        lock.unlock()
        _ = continuation.yield()
    }

    func resume() {
        lock.lock()
        guard suspended else { lock.unlock(); return }
        suspended = false
        revision &+= 1
        lock.unlock()
        _ = continuation.yield()
    }

    func read() -> (target: String, shownCharacters: Int, finished: Bool, cancelled: Bool, suspended: Bool, revision: UInt64) {
        lock.lock(); defer { lock.unlock() }
        return (target, shownCharacters, finished, cancelled, suspended, revision)
    }

    /// Advances exactly one reveal tick. Returns the complete prefix to show,
    /// or nil when caught up, cancelled, or waiting for new input.
    func advanceForTick() -> String? {
        lock.lock(); defer { lock.unlock() }
        guard !cancelled, !suspended else { return nil }
        let total = target.count
        let backlog = total - shownCharacters
        guard backlog > 0 else { return nil }
        var step = max(1, Int((Double(backlog) * Self.catchUp).rounded(.up)))
        if finished { step = max(step, (backlog + 7) / 8) }
        shownCharacters = min(total, shownCharacters + step)
        return String(target.prefix(shownCharacters))
    }
}
