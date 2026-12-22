import Foundation

/// Per streaming window, correlate the existing [MainStall] run-loop probes
/// and severe-stall stacks with actual UI work. No periodic view-tree walks,
/// retained chat bodies or Markdown dumps, even when a stall fires.
final class StreamingHangLogger {

    static let shared = StreamingHangLogger()

    private let logger = AppLogger(category: "HangDetector")
    private let queue = DispatchQueue(label: "com.openminis.app.StreamingHangLogger")
    private var refCount: Int = 0
    /// Process-lifetime root ownership. SwiftUI may call the root's onAppear
    /// again after a hierarchy rebuild; only the first call may acquire.
    private var processRootAcquired = false
    private var flushTimer: DispatchSourceTimer?

    // [T-diag-log-noise] Retuned 2026-08-11. This is a backstop monitor, not a
    // profiler: it earns its keep by catching the rare severe stall in the
    // field, so it is tuned for signal per line rather than completeness.
    // Previous settings produced 888 [StreamHang] lines in a single day, each
    // hit emitting dozens of stack frames — enough volume to bury the events
    // actually worth reading (and to cost real I/O while streaming).

    /// Cap each event's frame list when writing to the log so a single deep
    /// stack doesn't bloat one line into multiple KB. 20 frames still reaches
    /// well past the app→framework boundary that identifies a stall's owner.
    private let maxFramesPerEvent: Int = 20
    /// Flush cadence. Raised from 2s: these are batched writes of an already
    /// bounded buffer, so a longer interval costs nothing but far fewer wakeups.
    private let flushIntervalSeconds: Int = 10
    /// `HangDetector.start` threshold — captures stacks for hangs >= this.
    /// Raised from 1000ms: sub-2s stalls are common enough during heavy
    /// streaming to be noise, while >= 2s is unambiguously user-visible.
    private let thresholdMs: Double = 2000

    // All mutable state is confined to `queue`. One aggregate per 10 seconds
    // of active streaming plus the final partial window, not per-token logs.
    private var windowStart: TimeInterval = 0
    private var applied = 0
    private var assigned = 0
    private var finalized = 0
    private var peakAttributedLength = 0

    private func resetWindow(at now: TimeInterval) {
        windowStart = now
        applied = 0
        assigned = 0
        finalized = 0
        peakAttributedLength = 0
    }

    private init() {}

    func acquire(reason: String) {
        queue.async {
            self.acquireLocked(reason: reason)
        }
    }

    /// One-time per-process owner for the always-on launch monitor. Repeated
    /// root onAppear calls are idempotent and never inflate the refcount.
    /// Streaming continues to use paired acquire/release leases.
    func acquireProcessRootOnce(reason: String) {
        queue.async {
            guard !self.processRootAcquired else { return }
            self.processRootAcquired = true
            self.acquireLocked(reason: reason)
        }
    }

    private func acquireLocked(reason: String) {
        self.refCount += 1
        if self.refCount == 1 {
            let started = HangDetector.start(withThresholdMs: self.thresholdMs)
            self.resetWindow(at: ProcessInfo.processInfo.systemUptime)
            self.logger.info("[StreamHang] start reason=\(reason) started=\(started) thresholdMs=\(HangDetector.thresholdMs)")
            self.startFlushTimerLocked()
        }
    }

    func release(reason: String) {
        queue.async {
            self.refCount = max(0, self.refCount - 1)
            if self.refCount == 0 {
                self.flushEventsLocked(label: "final")
                HangDetector.stop()
                self.flushTimer?.cancel()
                self.flushTimer = nil
                self.logger.info("[StreamHang] stop reason=\(reason)")
            }
        }
    }

    func recordStreamingFlush(finalFlush: Bool) {
        queue.async {
            guard self.refCount > 0 else { return }
            self.applied += 1
            if finalFlush { self.finalized += 1 }
        }
    }

    func recordAssignedText(attrLen: Int) {
        queue.async {
            guard self.refCount > 0 else { return }
            self.assigned += 1
            self.peakAttributedLength = max(self.peakAttributedLength, attrLen)
        }
    }

    private func startFlushTimerLocked() {
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + .seconds(flushIntervalSeconds),
                   repeating: .seconds(flushIntervalSeconds),
                   leeway: .milliseconds(200))
        t.setEventHandler { [weak self] in
            self?.flushEventsLocked(label: "tick")
        }
        t.resume()
        flushTimer = t
    }

    private func flushEventsLocked(label: String) {
        let events = HangDetector.dumpLast(0, clear: true)
        let now = ProcessInfo.processInfo.systemUptime
        let seconds = max(0.001, now - windowStart)
        if applied > 0 || assigned > 0 || !events.isEmpty {
            let rate = String(format: "%.2f", Double(applied) / seconds)
            let duration = String(format: "%.2f", seconds)
            let peak = Int(events.map { $0.durationMs }.max() ?? 0)
            logger.info("[StreamPerf] \(label) windowSeconds=\(duration) applied=\(self.applied) appliedHz=\(rate) final=\(self.finalized) assignments=\(self.assigned) maxAttrLen=\(self.peakAttributedLength) severeStalls=\(events.count) maxSevereMs=\(peak)")
        }
        resetWindow(at: now)
        guard !events.isEmpty else { return }
        let cat = "HangDetector"
        let lvl = "WARN"
        let mgr = LoggingManager.shared
        mgr.writeRawLine(category: cat, level: lvl, message: "[StreamHang] \(label) round=\(AIChatViewModel.currentDiagRound()) hangs=\(events.count) thresholdMs=\(HangDetector.thresholdMs)")

        for (i, event) in events.enumerated() {
            let dur = String(format: "%.0f", event.durationMs)
            let ts = String(format: "%.3f", event.timestamp)
            let act = event.runLoopActivity
            mgr.writeRawLine(category: cat, level: lvl, message: "[StreamHang] event #\(i) duration=\(dur)ms timestamp=\(ts) runLoopActivity=\(act) frames=\(event.frames.count)")
            let limit = min(event.frames.count, maxFramesPerEvent)
            for j in 0..<limit {
                let frame = event.frames[j]
                let sym = frame.symbol ?? "??"
                let img = frame.imageName ?? "??"
                let off = String(format: "0x%lx", frame.imageOffset)
                mgr.writeRawLine(category: cat, level: lvl, message: "[StreamHang]   #\(i) [\(String(format: "%2d", j))] \(sym) + \(off)  (\(img))")
            }
            if event.frames.count > maxFramesPerEvent {
                mgr.writeRawLine(category: cat, level: lvl, message: "[StreamHang]   #\(i) … \(event.frames.count - maxFramesPerEvent) more frames elided")
            }
        }

        // TEMP(2026-05-13): fsync immediately so the dump is on disk before a
        // subsequent watchdog SIGKILL can drop it. Remove together with
        // writeRawLine once dumps are confirmed to land reliably.
        mgr.flush()

        persistHangSnapshotToDisk(events)
    }

    private func persistHangSnapshotToDisk(_ events: [HangEvent]) {
        var lines: [String] = []
        let df = DateFormatter()
        df.dateFormat = "HH:mm:ss.SSS"
        for (i, event) in events.enumerated() {
            let dur = String(format: "%.0f", event.durationMs)
            let ts = Date(timeIntervalSince1970: event.timestamp)
            lines.append("Hang #\(i): \(dur)ms at \(df.string(from: ts)) repeat=\(event.repeatCount)")
            let limit = min(event.frames.count, 20)
            for j in 0..<limit {
                let frame = event.frames[j]
                let sym = frame.symbol ?? ""
                let img = frame.imageName ?? "?"
                let off = String(format: "0x%lx", frame.imageOffset)
                lines.append("  #\(j) \(img) +\(off) \(sym)")
            }
        }
        let text = lines.joined(separator: "\n")
        try? text.write(to: CrashReporter.hangSnapshotURL, atomically: true, encoding: .utf8)
    }
}
