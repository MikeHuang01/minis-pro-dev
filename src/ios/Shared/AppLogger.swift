import Foundation

struct AppLogger {
    let category: String

    init(subsystem: String = "com.openminis.app", category: String) {
        self.category = category
    }

    // MARK: - Log level

    /// [T-ios-log-verbose-tier] How much detail reaches the log file.
    ///
    /// Three tiers with three DIFFERENT lifetimes — the distinction that
    /// matters is not "how chatty" but "who is it for and when does it exist":
    ///
    ///   * `.debug`   — purely local debugging. Compiled OUT of Release
    ///                  entirely (`#if DEBUG`), so it can never reach a user's
    ///                  device no matter what the runtime setting says.
    ///   * `.verbose` — high-frequency traces that ARE wanted on a real device
    ///                  when chasing something (per-syscall fs traces, per-render
    ///                  tool lifecycle, per-request session traces). Present in
    ///                  Release but OFF by default; the user turns it on for a
    ///                  reproduction run and back off afterwards.
    ///   * `.info`    — the default. Ordinary operational record.
    ///
    /// Why this exists: two daily logs measured 775 MB and 171 MB. Six
    /// statements produced 73% and 99% of them respectively — all of them
    /// per-event traces that had been raised to `.info` for one investigation
    /// and never lowered again. One of them alone sustained 140 lines/second
    /// on an otherwise idle day, every line saying nothing had happened.
    /// `.debug` was not a usable home for them (it vanishes in Release, which
    /// is exactly where the traces are needed), so they had nowhere to go but
    /// `.info`. `.verbose` is that missing home.
    enum Level: Int, Comparable, CaseIterable {
        case verbose = 0
        case info    = 1

        static func < (a: Level, b: Level) -> Bool { a.rawValue < b.rawValue }

        var displayName: String {
            switch self {
            case .verbose: return "Verbose"
            case .info:    return "Info"
            }
        }
    }

    private static let levelKey = "logging.level"

    /// The active threshold. A call is emitted when its own level is >= this.
    ///
    /// Read on every log call, so it is cached in memory rather than hitting
    /// UserDefaults each time — at 140 lines/second a defaults read per line
    /// is itself a cost worth avoiding.
    nonisolated(unsafe) private static var cachedLevel: Level = {
        // Absent key → .info. `object(forKey:)` rather than `integer(forKey:)`
        // because the latter returns 0 for "not set", and 0 is `.verbose` —
        // a missing key would silently enable the firehose.
        guard let raw = UserDefaults.standard.object(forKey: levelKey) as? Int,
              let lvl = Level(rawValue: raw) else { return .info }
        return lvl
    }()

    private static let levelLock = NSLock()

    static var level: Level {
        get {
            levelLock.lock(); defer { levelLock.unlock() }
            return cachedLevel
        }
        set {
            levelLock.lock()
            cachedLevel = newValue
            levelLock.unlock()
            UserDefaults.standard.set(newValue.rawValue, forKey: levelKey)
        }
    }

    /// True when `.verbose` output is currently being recorded.
    ///
    /// Exposed so a caller can skip EXPENSIVE work that exists only to build a
    /// verbose message (walking a history, formatting a table). `verbose(_:)`
    /// already avoids the string interpolation itself via `@autoclosure`; this
    /// is for the cases where the argument is not the only cost.
    static var isVerboseEnabled: Bool { level <= .verbose }

    // MARK: - Detail diagnostics window [T-r18-c1-detail-window]

    /// Key holding the wall-clock expiry of the opt-in "detailed diagnostics"
    /// window. Off by default; once enabled it expires on its own (no timer,
    /// no wakeup) so a forgotten toggle cannot leave verbose payloads in every
    /// exported log forever.
    static let detailExpiryKey = "logging.detail.expiresAt"
    static let defaultDetailWindow: TimeInterval = 10 * 60

    /// True while detailed (still producer-side sanitised) payloads may be
    /// logged. `.verbose` implies it; otherwise only inside the time window.
    static func isDetailEnabled(at now: Date = Date(), defaults: UserDefaults = .standard) -> Bool {
        if level <= .verbose { return true }
        guard let expiry = defaults.object(forKey: detailExpiryKey) as? Double else { return false }
        return now.timeIntervalSince1970 < expiry
    }

    /// Turn on detailed diagnostics for `seconds` (default 10 minutes).
    @discardableResult
    static func enableDetail(for seconds: TimeInterval = defaultDetailWindow,
                             now: Date = Date(),
                             defaults: UserDefaults = .standard) -> Date {
        let expiry = now.addingTimeInterval(max(0, seconds))
        defaults.set(expiry.timeIntervalSince1970, forKey: detailExpiryKey)
        return expiry
    }

    static func disableDetail(defaults: UserDefaults = .standard) {
        defaults.removeObject(forKey: detailExpiryKey)
    }

    // MARK: - Coalesced success / no-change traces [T-r18-c1-log-noise]
    //
    // Explicit allow-list (never a regex over arbitrary lines). Only `.info`
    // lines starting with one of these tags are eligible; warnings, errors,
    // notices, migrations and user-diagnostic lines are never held or dropped.
    //
    //   [Store] INSERT ok                  ChatStore+Messages.swift:237 (per row)
    //   [ReloadTrace] SKIP-LOAD            VM+Persistence.swift:164 (no change)
    //   [ModelList] refresh outcome        ProviderConfigStore.swift:2965
    //   [ModelList] refreshAllModelsIfNeeded: SKIP   ProviderConfigStore.swift:3122/3128
    //
    // The policy lives in the logger so those call sites need no edit; the
    // first event is written immediately, repeats inside the window are
    // counted, and the next written line reports how many were folded. No
    // timer and no pending buffer: a crash right after an event still has its
    // first line, and `.verbose` writes every event as before.
    static let coalescedInfoTags: [String] = [
        "[Store] INSERT ok ",
        "[ReloadTrace] SKIP-LOAD ",
        "[ModelList] refresh outcome ",
        "[ModelList] refreshAllModelsIfNeeded: SKIP",
    ]
    static let coalesceWindow: TimeInterval = 10

    private struct CoalesceState {
        var windowStart: TimeInterval
        var folded: Int
    }

    private static let coalesceLock = NSLock()
    nonisolated(unsafe) private static var coalesceStates: [String: CoalesceState] = [:]
    /// Monotonic clock; internal so the standalone test can pin the window.
    nonisolated(unsafe) static var coalesceClock: () -> TimeInterval = {
        ProcessInfo.processInfo.systemUptime
    }

    /// Returns the line to write, or nil when this repeat is folded into the
    /// next written line for the same `(category, tag)`.
    static func coalescedInfoMessage(_ message: String,
                                     category: String,
                                     now: TimeInterval,
                                     window: TimeInterval = coalesceWindow) -> String? {
        guard let tag = coalescedInfoTags.first(where: { message.hasPrefix($0) }) else { return message }
        let key = category + "|" + tag
        coalesceLock.lock()
        defer { coalesceLock.unlock() }
        guard var state = coalesceStates[key] else {
            coalesceStates[key] = CoalesceState(windowStart: now, folded: 0)
            return message
        }
        if now - state.windowStart < window {
            state.folded += 1
            coalesceStates[key] = state
            return nil
        }
        let folded = state.folded
        coalesceStates[key] = CoalesceState(windowStart: now, folded: 0)
        guard folded > 0 else { return message }
        return "\(message) [coalesced: +\(folded) repeats in \(Int(window))s]"
    }

    /// Test hook: forget all coalescing windows.
    static func resetCoalescingForTesting() {
        coalesceLock.lock()
        coalesceStates.removeAll()
        coalesceLock.unlock()
    }

    // MARK: - Producer-side safe summaries [T-r18-c1-log-privacy]
    //
    // Logged at the point where a URL / tool argument / error is produced, so
    // verbose or debug rows cannot carry raw query strings, full parameters or
    // keys even before the export-time `LogRedaction.sanitizeForExport` runs.

    /// URL shape only: scheme, host, extension, path length and whether a
    /// query / fragment exists. Never the path, query values or fragment.
    static func urlSummary(_ url: URL) -> String {
        let scheme = url.scheme?.lowercased() ?? "-"
        let host = url.host ?? "-"
        let ext = url.pathExtension.lowercased()
        let queryItems = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.count ?? 0
        return "scheme=\(scheme) host=\(host) ext=\(ext.isEmpty ? "-" : ext) pathChars=\(url.path.count) queryItems=\(queryItems) hasQuery=\(url.query != nil) hasFragment=\(url.fragment != nil)"
    }

    /// A tool-supplied path reduced to its length, extension and scheme kind.
    static func pathSummary(_ raw: String) -> String {
        let ext = (raw as NSString).pathExtension.lowercased()
        let kind = raw.lowercased().hasPrefix("minis://") ? "minis" : (raw.hasPrefix("/") ? "absolute" : "relative")
        return "chars=\(raw.count) ext=\(ext.isEmpty ? "-" : ext) kind=\(kind)"
    }

    /// A shell command reduced to executable basename and argument count. The
    /// executable is omitted when the first token could be an assignment or
    /// other arbitrary text (e.g. `TOKEN=…`) so no argument value is logged.
    static func commandSummary(_ command: String) -> String {
        let tokens = command.split(whereSeparator: { $0 == " " || $0 == "\t" || $0 == "\n" })
        let first = tokens.first.map(String.init) ?? ""
        let safeExecutable = !first.isEmpty && first.count <= 32 && !first.contains("=")
            && first.allSatisfy { $0.isLetter || $0.isNumber || $0 == "_" || $0 == "-" || $0 == "." || $0 == "/" }
        let exe = safeExecutable ? (first as NSString).lastPathComponent : "-"
        return "chars=\(command.count) args=\(max(0, tokens.count - 1)) exe=\(exe)"
    }

    static func errorKind(_ error: Error) -> String {
        String(describing: type(of: error))
    }

    /// Sanitised one-line detail for the opt-in detail window: tokens, auth
    /// headers and http(s) query strings scrubbed, newlines flattened, capped.
    static func safeDetail(_ text: String, limit: Int = 160) -> String {
        let oneLine = LogRedaction.sanitizeForExport(text)
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
        return oneLine.count <= limit ? oneLine : String(oneLine.prefix(limit)) + "…"
    }

    // [T-ios-log-noise-reduction] DEBUG is suppressed in Release builds so
    // diagnostic chatter (agentHistory dumps, per-record sync traces, etc.)
    // downgraded to `.debug()` adds zero cost / zero noise to shipped logs,
    // while staying available to developers running a Debug build. Use
    // `@autoclosure` so the message string isn't even built in Release —
    // the interpolation cost is skipped entirely, not just the NSLog.
    func debug(_ message: @autoclosure () -> String) {
        #if DEBUG
        log("DEBUG", message())
        #endif
    }
    /// High-frequency trace. Present in Release but only recorded while the
    /// log level is `.verbose` — see `Level`.
    ///
    /// `@autoclosure` for the same reason `debug` uses it: when the level is
    /// `.info` (the default) the message is never built, so an unrecorded
    /// verbose call costs one integer comparison rather than a string
    /// interpolation. That matters here more than anywhere else, since these
    /// are precisely the calls that fire hundreds of times a second.
    func verbose(_ message: @autoclosure () -> String) {
        guard Self.level <= .verbose else { return }
        log("VERBOSE", message())
    }

    // [T-r18-c1-log-autoclosure] All levels are `@autoclosure` so a future /
    // caller-side gate can skip building the message; existing call syntax is
    // unchanged. `.info` additionally folds the allow-listed high-frequency
    // success / no-change traces while the level is the default `.info`.
    func info(_ message: @autoclosure () -> String) {
        let text = message()
        guard Self.level > .verbose else {
            log("INFO", text)
            return
        }
        if let line = Self.coalescedInfoMessage(text, category: category, now: Self.coalesceClock()) {
            log("INFO", line)
        }
    }
    func notice(_ message: @autoclosure () -> String)   { log("NOTICE", message()) }
    func warning(_ message: @autoclosure () -> String)  { log("WARN", message()) }
    func error(_ message: @autoclosure () -> String)    { log("ERROR", message()) }
    func critical(_ message: @autoclosure () -> String) { log("CRIT", message()) }
    func fault(_ message: @autoclosure () -> String)    { log("FAULT", message()) }

    private func log(_ level: String, _ message: String) {
        // [T-ios27-scene-create-watchdog] Inside a dispatch_once this call must
        // not be allowed to block — see `deferDuringCriticalInit`.
        if Self.deferDuringCriticalInit {
            Self.enqueueDeferred(category: category, level: level, message: message)
            return
        }
        emit(level, message)
    }

    private func emit(_ level: String, _ message: String) {
        NSLog("[%@] [%@] %@", category, level, message)
        // VERBOSE reaches the file too — it is gated at the call site by the
        // level check, so anything arriving here was explicitly asked for.
        if level == "VERBOSE" || level == "INFO" || level == "WARN" || level == "ERROR" {
            let ts = Date().compat14Formatted(.hourMinuteSecond)
            let line = "[\(ts)] [\(category)] \(message)"
            CrashReporter.shared.appendLog(line)
        }
    }

    // MARK: - Deferred logging during one-time initialization
    //
    // [T-ios27-scene-create-watchdog] An iPhone 15 Pro on iOS 27.0 (24A437)
    // was SIGKILLed by the `scene-create` watchdog after exhausting the 10 s
    // wall-clock allowance, with only 0.161 s of application CPU — blocked,
    // not busy. The symbolicated deadlock:
    //
    //   thread 9 (background QoS)  holds the dispatch_once for ChatStore.shared
    //     ChatStore.init -> createTables -> iCloudLogger.info
    //       -> NSLog -> (iOS 27 libtrace) -> NSNotificationCenter post
    //         -> -[NSOperation waitUntilFinished]     ← parked here
    //   main thread                waits for that same once token
    //     ContentView.body -> ChatStore.shared -> _dispatch_once_wait
    //
    // On iOS 27 the os_log/NSLog state-request path can take a notification
    // round trip (thread 10 in the report sat in
    // `___os_state_request_for_self_block_invoke` inside a blocked
    // dispatch_sync). A log line that used to cost microseconds can therefore
    // stall arbitrarily — and any stall inside a dispatch_once is inherited by
    // every thread that later touches that singleton, including the main
    // thread during scene creation.
    //
    // The rule this enforces: code running inside a one-time initializer never
    // calls into the system logging stack. Lines are appended to a small
    // in-memory buffer and flushed once initialization has returned, so the
    // diagnostics are preserved without the lock inversion.

    // Deferral state is THREAD-LOCAL, not process-global.
    //
    // The hazard being guarded is "this thread is inside a dispatch_once and
    // must not touch the logging stack" — a property of one thread, never of
    // the process. A global flag would also silence every OTHER thread for the
    // duration, which reorders their log lines and, worse, loses them outright
    // if the app crashes inside the window. Crash-window logs are exactly the
    // ones an investigation needs. The 512-line cap is per-thread for the same
    // reason: one busy thread must not consume another's budget.
    private static let deferralDepthKey = "com.openminis.applogger.deferralState"

    private final class DeferralBox {
        var depth = 0
        var buffer: [(String, String, String)] = []
    }

    private static var deferralBox: DeferralBox? {
        Thread.current.threadDictionary[deferralDepthKey] as? DeferralBox
    }

    private static func deferralBoxCreating() -> DeferralBox {
        if let existing = deferralBox { return existing }
        let box = DeferralBox()
        Thread.current.threadDictionary[deferralDepthKey] = box
        return box
    }

    private static var deferDuringCriticalInit: Bool {
        (deferralBox?.depth ?? 0) > 0
    }

    private static func enqueueDeferred(category: String, level: String, message: String) {
        guard let box = deferralBox else { return }
        // Bounded: a runaway initializer must not turn a logging problem into a
        // memory problem. 512 lines is far more than any init emits.
        if box.buffer.count < 512 {
            box.buffer.append((category, level, message))
        }
    }

    /// Run `body` with logging buffered rather than emitted.
    ///
    /// Use ONLY around one-time initialization that other threads can block on
    /// (a `static let` singleton's initializer, a `dispatch_once` body). The
    /// buffered lines are flushed after `body` returns, on a background queue
    /// so the flush itself cannot stall the caller either.
    ///
    /// Re-entrant: nested calls share one buffer and only the outermost flushes.
    static func withDeferredLogging<T>(_ body: () throws -> T) rethrows -> T {
        let box = deferralBoxCreating()
        box.depth += 1

        defer {
            box.depth -= 1
            let shouldFlush = box.depth == 0
            let pending = shouldFlush ? box.buffer : []
            if shouldFlush {
                box.buffer.removeAll(keepingCapacity: false)
                Thread.current.threadDictionary.removeObject(forKey: deferralDepthKey)
            }

            if !pending.isEmpty {
                // Off the caller's thread on purpose: the caller may still be
                // holding the once token, and the whole point is that nothing
                // holding it touches the logging stack.
                DispatchQueue.global(qos: .utility).async {
                    for (category, level, message) in pending {
                        AppLogger(category: category).emit(level, message)
                    }
                }
            }
        }

        return try body()
    }
}
