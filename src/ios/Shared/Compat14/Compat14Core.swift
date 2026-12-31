//
//  Compat14Core.swift
//  Source-compatible aliases for iOS 15/16 Foundation, UIKit and WebKit APIs.
//
//  Call sites keep their historical `compat14...` spelling, but the app deploys
//  to iOS 16.0 (AgentWidget 16.2). All `#available(iOS 14/15/16.0, *)`
//  fallbacks have been removed; helpers either forward to the native API or
//  keep a single non-availability-gated implementation.
//
//  Coverage: URLSession async/streaming, Task.sleep(for:), Date formatting,
//  Font monospaced, @FocusState bridge, localization keys, NotificationCenter
//  async notifications, key-window lookup and AVFoundation sync accessors.
//

import Foundation
import Combine
import SwiftUI
import UIKit
import AVFoundation
import WebKit

// MARK: - URLSession async data (iOS 15 `data(for:)` / `data(from:)`)
//
// 59 call sites across ~30 files used `try await URLSession.shared.data(for:)`.
// Rewritten by tools/ios14_migrate.py to `compat14Data(for:)`.
// Cancellation is propagated: cancelling the surrounding Task cancels the
// underlying URLSessionTask, which is what the iOS 15 implementation does.

/// Mutable box used to hand the task from the operation closure to `onCancel`.
/// (`withTaskCancellationHandler` runs `onCancel` concurrently, so the task must
/// be reachable from both sides.)
final class Compat14TaskBox<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var _value: T?
    var value: T? {
        get { lock.lock(); defer { lock.unlock() }; return _value }
        set { lock.lock(); _value = newValue; lock.unlock() }
    }
}

extension URLSession {
    /// `URLSession.data(for:)` alias. The `delegate:` parameter of the native
    /// API is intentionally absent: no call site passes one.
    func compat14Data(for request: URLRequest) async throws -> (Data, URLResponse) {
        let box = Compat14TaskBox<URLSessionDataTask>()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<(Data, URLResponse), Error>) in
                let task = self.dataTask(with: request) { data, response, error in
                    if let error = error {
                        cont.resume(throwing: error)
                        return
                    }
                    guard let data = data, let response = response else {
                        cont.resume(throwing: URLError(.badServerResponse))
                        return
                    }
                    cont.resume(returning: (data, response))
                }
                box.value = task
                task.resume()
            }
        } onCancel: {
            box.value?.cancel()
        }
    }

    /// `URLSession.data(from:)` alias.
    func compat14Data(from url: URL) async throws -> (Data, URLResponse) {
        try await compat14Data(for: URLRequest(url: url))
    }
}

// MARK: - Task.sleep(for: Duration) — Duration itself is iOS 16.
//
// Call sites used `.seconds(x)` / `.milliseconds(x)`. Migration rewrites
//   Task.sleep(for: .milliseconds(250)) -> Task.compat14Sleep(milliseconds: 250)
//   Task.sleep(for: Self.debounce)      -> Task.compat14Sleep(seconds: Self.debounce)
// where the stored `Duration` constant becomes a `Double` of seconds.

extension Task where Success == Never, Failure == Never {
    static func compat14Sleep(seconds: Double) async throws {
        guard seconds > 0 else { return }
        try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
    }

    static func compat14Sleep(milliseconds: Double) async throws {
        try await compat14Sleep(seconds: milliseconds / 1000.0)
    }
}

// MARK: - Date.now — iOS 15 static property.

extension Date {
    /// Replacement for `Date.now` at the handful of call sites that used it.
    static var compat14Now: Date { Date() }
}

// MARK: - Date.formatted(...) — FormatStyle is iOS 15.
//
// The call sites only ever asked for human-readable date/time strings, so the
// compat layer exposes the same call shape backed by DateFormatter. The enums
// deliberately mirror the SDK spellings (`.abbreviated`, `.shortened`, ...) so
// the migration is a pure rename: `.formatted(date:time:)` ->
// `.compat14Formatted(date:time:)`.

enum Compat14DateStyle {
    case none, short, medium, long, full, abbreviated, numeric, omitted

    var formatterStyle: DateFormatter.Style {
        switch self {
        case .none, .omitted: return .none
        case .short: return .short
        case .medium: return .medium
        case .long: return .long
        case .full: return .full
        case .abbreviated: return .medium   // closest: "Oct 25, 2026"
        case .numeric: return .short        // closest: "10/25/26"
        }
    }
}

enum Compat14TimeStyle {
    case none, short, medium, long, full, standard, shortened, omitted

    var formatterStyle: DateFormatter.Style {
        switch self {
        case .none, .omitted: return .none
        case .short: return .short
        case .medium: return .medium
        case .long: return .long
        case .full: return .full
        case .standard: return .medium
        case .shortened: return .short
        }
    }
}

enum Compat14FormatStyle {
    case dateTime, time, hourMinute, hourMinuteSecond
}

extension Date {
    func compat14Formatted(date: Compat14DateStyle, time: Compat14TimeStyle) -> String {
        let df = DateFormatter()
        df.dateStyle = date.formatterStyle
        df.timeStyle = time.formatterStyle
        if df.dateStyle == .none && df.timeStyle == .none { return "" }
        return df.string(from: self)
    }

    func compat14Formatted(_ style: Compat14FormatStyle) -> String {
        let df = DateFormatter()
        switch style {
        case .dateTime:
            df.dateStyle = .medium
            df.timeStyle = .short
        case .time:
            df.dateStyle = .none
            df.timeStyle = .medium
        case .hourMinute:
            df.dateFormat = "HH:mm"
        case .hourMinuteSecond:
            df.dateFormat = "HH:mm:ss"
        }
        return df.string(from: self)
    }
}

// MARK: - Font.monospaced() — iOS 16.
//
// `Font` cannot be introspected, so there is no shim that can transform an
// arbitrary Font. Migration rewrites the (uniform) call shape instead:
//   .font(.caption.monospaced())            -> .font(.system(.caption, design: .monospaced))
//   .font(.caption2.weight(.bold).monospaced())
//                                           -> .font(.system(.caption2, design: .monospaced).weight(.bold))
// The helper below covers the remaining "give me a monospaced variant of a
// Text style" cases where the source style is known at the call site.

extension Font {
    static func compat14Monospaced(_ style: Font.TextStyle, weight: Font.Weight? = nil) -> Font {
        let base = Font.system(style, design: .monospaced)
        return weight.map { base.weight($0) } ?? base
    }
}

// MARK: - .textSelection(.enabled) — iOS 15.
//
// Call sites use the Bool spelling; the native `.textSelection(_:)` modifier
// is available at the iOS 16 floor.

extension View {
    @ViewBuilder
    func compatTextSelection(_ enabled: Bool = true) -> some View {
        if enabled {
            self.textSelection(.enabled)
        } else {
            self.textSelection(.disabled)
        }
    }
}

// MARK: - @FocusState bridge
//
// Call sites still spell the native iOS 15 `@FocusState` bridge
// `.compat14Focused(...)`. The iOS 14-only UIKit responder probe that used to
// back the false branch is gone: the shipping floor is iOS 16.0.

extension View {
    /// Native `@FocusState` bridge for the `Binding<Bool>` call shape.
    @ViewBuilder
    func compat14Focused(_ isFocused: Binding<Bool>) -> some View {
        modifier(Compat15FocusBridge(isFocused: isFocused))
    }
}

struct Compat15FocusBridge: ViewModifier {
    @Binding var isFocused: Bool
    @FocusState private var focused: Bool

    func body(content: Content) -> some View {
        content
            .focused($focused)
            .onAppear {
                guard isFocused else { return }
                DispatchQueue.main.async { focused = true }
            }
            .onChange(of: isFocused) { wanted in
                if focused != wanted { focused = wanted }
            }
            .onChange(of: focused) { has in
                if isFocused != has { isFocused = has }
            }
    }
}

/// First-responder lookup kept for the composer's IME-composition guard.
/// UIKit has no public current-first-responder property, so this walks the
/// connected scenes' windows.
enum Compat14FocusProbe {
    @MainActor
    static func currentFirstResponder() -> UIResponder? {
        for scene in UIApplication.shared.connectedScenes {
            guard let ws = scene as? UIWindowScene else { continue }
            for window in ws.windows {
                if let r = findResponder(in: window) { return r }
            }
        }
        return nil
    }

    @MainActor
    private static func findResponder(in view: UIView) -> UIResponder? {
        if view.isFirstResponder { return view }
        for sub in view.subviews {
            if let r = findResponder(in: sub) { return r }
        }
        return nil
    }
}

/// Bridges `@FocusState`'s `equals:` form onto a Bool binding.
enum Compat14FocusBinding {
    static func isFocused<T: Equatable>(_ selection: Binding<T?>, equals value: T) -> Binding<Bool> {
        Binding(
            get: { selection.wrappedValue == value },
            set: { focused in
                if focused {
                    selection.wrappedValue = value
                } else if selection.wrappedValue == value {
                    selection.wrappedValue = nil
                }
            }
        )
    }
}

// MARK: - WKWebView.callAsyncJavaScript(_:arguments:in:contentWorld:) — iOS 15.
//
// The iOS 14 IIFE + polling fallback was removed at the iOS 16 deployment
// floor. Call sites keep the compat name and run the native async API.
extension WKWebView {
    /// Drop-in for `callAsyncJavaScript(_:arguments:contentWorld:)` with an
    /// empty `arguments` dictionary and `.page` world — the only shape used by
    /// the app. `timeout` is accepted for source compatibility; the native API
    /// is governed by the surrounding Task's cancellation.
    @MainActor
    func compatCallAsyncJavaScript(_ body: String,
                                   timeout _: TimeInterval = 30) async throws -> Any? {
        return try await self.callAsyncJavaScript(body, arguments: [:], contentWorld: .page)
    }
}

// MARK: - Locale.Language.languageCode — iOS 16
//
// iOS 16 exposes `Locale.language` (a `Locale.Language`) with
// `.languageCode`/`.script`/`.region`. Parsing the identifier (rather than the
// deprecated `Locale.languageCode`) keeps the build warning-free.

extension Locale {
    /// Bare language subtag — "en" for "en-US", "zh" for "zh-Hans-CN".
    var compat14LanguageCode: String? {
        // Legacy identifiers use "_" and may carry a "@keyword" suffix.
        var raw = identifier.replacingOccurrences(of: "_", with: "-")
        if let at = raw.firstIndex(of: "@") {
            raw = String(raw[raw.startIndex..<at])
        }
        guard let first = raw.split(separator: "-").first, !first.isEmpty else { return nil }
        let code = String(first).lowercased()
        // "und" (undetermined) is the BCP-47 placeholder; report it as unknown.
        return code == "und" ? nil : code
    }
}

// MARK: - URLSession.bytes(for:) / AsyncBytes.lines — iOS 15
//
// The streaming LLM providers consume every response as `AsyncBytes.lines`:
// one SSE line at a time, delivered while the body is still arriving (token
// streaming depends on that — buffering the whole body would stall the chat
// until the last byte).
//
// `Compat14BytesLoader` is the app's byte-stream transport with an explicit
// response-head deadline. It is retained on iOS 16+ because native
// `URLSession.bytes(for:)` has no caller-supplied open timeout. It is a
// `URLSessionDataDelegate` that splits incoming chunks on `\n` and yields
// complete lines through an `AsyncThrowingStream`. The stream is single-pass,
// exactly like `AsyncBytes`, and cancelling the consumer (breaking out of the
// `for try await`) cancels the task via `onTermination`.
//
// [T-stream-open-timeout] Two hangs used to live in this file, both BEFORE the
// first byte of the body — the window the Chat side's stall watchdog cannot
// cover, because that watchdog is only armed once a provider has RETURNED a
// stream object, and every provider builds that object by awaiting
// `compat14Bytes(for:)` right here:
//   1. `start()`'s head continuation had no cancellation handler, so
//      cancelling the surrounding Task (Stop button, model switch, fallback)
//      left the await suspended for ever;
//   2. `didCompleteWithError` before the head only finished the line stream
//      and never resumed that continuation, so a connection that died while
//      the server was still thinking hung the turn the same way.
// Both are fixed here. `compat14Bytes(for:requestTimeout:)` closes the third
// hole: a server that accepts the request and then never sends a response
// head is now bounded by the same idle timeout the agent loop applies to the
// body afterwards (its `responseIdleTimeout`), instead of by nothing at all.

// BEGIN Compat14BytesStream
struct Compat14AsyncBytes {
    fileprivate let loader: Compat14BytesLoader

    /// The body as `String` lines, without their terminators.
    var lines: Compat14LineSequence { Compat14LineSequence(stream: loader.lineStream) }

    /// Cancel an opened body when the caller stops consuming without waiting
    /// for AsyncSequence termination to propagate. Idempotent in the loader.
    func cancel() { loader.cancelFromOwner() }
}

struct Compat14LineSequence: AsyncSequence {
    typealias Element = String
    let stream: AsyncThrowingStream<String, Error>

    func makeAsyncIterator() -> AsyncThrowingStream<String, Error>.AsyncIterator {
        stream.makeAsyncIterator()
    }
}

final class Compat14BytesLoader: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let request: URLRequest
    private let configuration: URLSessionConfiguration
    /// [T-stream-open-timeout] Deadline for the response HEAD, measured from
    /// the moment the task goes on the wire. nil, or anything <= 0, means no
    /// deadline of our own: the wait is then bounded only by the session's
    /// `timeoutIntervalForRequest`, as it always was.
    private let requestOpenTimeout: TimeInterval?
    /// Optional sliding response-idle deadline. It starts when the request is
    /// put on the wire and resets for each received body-data callback. Nil
    /// preserves the legacy body behaviour.
    private let bodyIdleTimeout: TimeInterval?

    /// Guards every mutable field below. The paths that touch them run on
    /// different threads: the URLSession delegate callbacks (their own
    /// OperationQueue), the deadline (its own DispatchQueue), the cancellation
    /// handler (whichever thread cancels the Task), and the stream's
    /// `onTermination`.
    private let lock = NSLock()
    private var session: URLSession?
    private var task: URLSessionDataTask?
    private var lineBuffer = Data()
    private var responseContinuation: CheckedContinuation<URLResponse, Error>?
    /// True once the head has been handed to the awaiter. Success, the
    /// transport's own error, the deadline and cancellation all funnel through
    /// `resolveHead`, and exactly one of them may win: resuming a
    /// CheckedContinuation twice traps.
    private var headResolved = false
    /// Set by the cancellation handler and re-checked after `start()` has put
    /// the task on the wire — cancellation can land between the two.
    private var cancelRequested = false
    /// True once the transport has been handed to a teardown path, so the
    /// termination callback can never cancel a second time (or cancel a task
    /// that a later request could have reused).
    private var teardownStarted = false
    private var openTimer: DispatchSourceTimer?
    private var bodyIdleTimer: DispatchSourceTimer?
    private var bodyIdleDeadline: DispatchTime?

    let lineStream: AsyncThrowingStream<String, Error>
    private let continuation: AsyncThrowingStream<String, Error>.Continuation

    /// `lineStream` is created in the initialiser (before the task starts) so
    /// data arriving before the first `makeAsyncIterator()` is buffered, not
    /// lost. `self` cannot be captured inside a stored-property initialiser
    /// expression, so the termination handler is attached right after
    /// `super.init()`.
    init(request: URLRequest,
         configuration: URLSessionConfiguration,
         requestOpenTimeout: TimeInterval? = nil,
         bodyIdleTimeout: TimeInterval? = nil) {
        self.request = request
        self.configuration = configuration
        self.requestOpenTimeout = requestOpenTimeout
        self.bodyIdleTimeout = bodyIdleTimeout.flatMap { $0.isFinite && $0 > 0 ? $0 : nil }
        var captured: AsyncThrowingStream<String, Error>.Continuation?
        self.lineStream = AsyncThrowingStream<String, Error> { continuation in
            captured = continuation
        }
        // The build closure above runs synchronously, so the continuation exists.
        self.continuation = captured!
        super.init()
        // `AsyncThrowingStream` itself has no `onTermination` setter — only its
        // continuation does.
        self.continuation.onTermination = { [weak self] _ in
            self?.cancel()
        }
    }

    /// Starts the task and suspends until the response head arrives, so the
    /// caller can inspect the status code before consuming the body — the same
    /// contract as `URLSession.bytes(for:)`.
    ///
    /// [T-stream-open-timeout] Cancelling the surrounding Task cancels the
    /// transport and settles this await with `URLError(.cancelled)`; a
    /// transport that ends before the head settles it with the transport's own
    /// error; and, when `requestOpenTimeout` is positive, a head that never
    /// arrives settles it with `URLError(.timedOut)`.
    func start() async throws -> URLResponse {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<URLResponse, Error>) in
                // The continuation is published, the session built and the task
                // registered inside ONE critical section. Publishing it
                // separately leaves a window in which `cancelOpen`/the deadline
                // resolve the head while it is still unset (the resume would
                // then never happen) and, worse, tear down a transport that did
                // not exist yet — leaking the session and leaving a live task
                // behind a finished await.
                lock.lock()
                if cancelRequested || Task.isCancelled || headResolved {
                    // Cancelled before the transport even existed: nothing to
                    // tear down, just do not start it. Marking the head settled
                    // keeps every later path (deadline, delegate, termination)
                    // from resuming this continuation a second time.
                    //
                    // `headResolved` can only be set here by cancellation: no
                    // delegate callback exists before the task is created. The
                    // `headResolved` arm is therefore the "start() called
                    // twice" guard — the stream is single-pass, exactly like
                    // `AsyncBytes`, and a second start must not open a second
                    // task against an already-delivered head.
                    headResolved = true
                    lock.unlock()
                    continuation.resume(throwing: URLError(.cancelled))
                    return
                }
                responseContinuation = continuation
                let queue = OperationQueue()
                queue.maxConcurrentOperationCount = 1
                let session = URLSession(configuration: configuration, delegate: self, delegateQueue: queue)
                let task = session.dataTask(with: request)
                self.session = session
                self.task = task
                lock.unlock()

                // The opt-in sliding deadline owns request→head and head→body
                // waits as one continuous idle interval. Legacy callers keep
                // using the separate requestOpenTimeout path below.
                startBodyIdleTimer()
                task.resume()

                // Armed after the task is on the wire, so the deadline measures
                // request start → response head and can never fire against a
                // task that has not started yet. Installing it under the lock
                // races cleanly with `resolveHead`, which takes the same lock
                // before it decides: either the head is recorded as settled
                // first (we then drop the timer) or the timer is installed
                // first (resolveHead cancels it).
                guard let timeout = requestOpenTimeout, timeout > 0 else { return }
                let timer = makeOpenTimer(after: timeout)
                lock.lock()
                let headAlreadySettled = headResolved || cancelRequested
                if !headAlreadySettled { openTimer = timer }
                lock.unlock()
                if headAlreadySettled { timer.cancel() }
            }
        } onCancel: {
            cancelOpen(with: URLError(.cancelled))
        }
    }

    // MARK: URLSessionDataDelegate

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest next: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        // Never forward a subscription credential or conversation across a redirect.
        let host = request.url?.host?.lowercased()
        let pinned = host == "copilot.tencent.com" || host == "www.workbuddy.ai"
        completionHandler(pinned ? nil : next)
    }

    func urlSession(_ session: URLSession,
                    dataTask: URLSessionDataTask,
                    didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        // [T-stream-open-timeout] The head is exactly what the deadline was
        // for, so it is disarmed the moment it arrives: the body may then idle
        // for as long as the agent loop's own watchdog allows. `.cancel` when
        // another path (deadline / cancellation) already settled the open means
        // no body should be delivered at all.
        completionHandler(resolveHead(.success(response)) ? .allow : .cancel)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard !data.isEmpty else { return }
        resetBodyIdleTimer()
        lineBuffer.append(data)
        emitBufferedLines()
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        // [T-stream-open-timeout] A task that ends before the response head HAS
        // to settle the open: its error (connection dropped while the server
        // was still thinking, TLS failure, ...) is the outcome the caller is
        // waiting for. Before this, the callback only finished the line stream
        // and left the head continuation suspended for ever. No-op once the
        // head is in.
        _ = resolveHead(.failure(error ?? URLError(.badServerResponse)))
        guard let transport = takeTransport() else { return }
        // A final line without a trailing newline still counts.
        if !lineBuffer.isEmpty, let line = String(data: lineBuffer, encoding: .utf8) {
            self.continuation.yield(line)
        }
        lineBuffer.removeAll()
        if let error = error {
            self.continuation.finish(throwing: error)
        } else {
            self.continuation.finish()
        }
        (transport.session ?? session).finishTasksAndInvalidate()
    }

    // MARK: Internals

    private func emitBufferedLines() {
        while let newline = lineBuffer.firstIndex(of: 0x0A) {
            var lineData = lineBuffer[lineBuffer.startIndex..<newline]
            lineBuffer.removeSubrange(lineBuffer.startIndex...newline)
            if lineData.last == 0x0D { lineData = lineData.dropLast() }
            if let line = String(data: Data(lineData), encoding: .utf8) {
                self.continuation.yield(line)
            }
        }
    }

    private func cancel() {
        cancelOpen(with: URLError(.cancelled))
    }

    fileprivate func cancelFromOwner() { cancel() }

    // MARK: - Response-head resolution & teardown

    /// Hand the outcome of the response-head wait to the awaiter. Exactly once:
    /// the deadline, the delegate, the completion callback, the cancellation
    /// handler and the stream's termination all call this, and only the first
    /// caller resumes the continuation. `false` means somebody else already
    /// settled the open, so the caller must not tear anything down.
    @discardableResult
    private func resolveHead(_ result: Result<URLResponse, Error>) -> Bool {
        let isSuccess: Bool
        if case .success = result { isSuccess = true } else { isSuccess = false }
        lock.lock()
        guard !headResolved else { lock.unlock(); return false }
        headResolved = true
        let continuation = responseContinuation
        responseContinuation = nil
        let timer = openTimer
        openTimer = nil
        let idleTimer = isSuccess ? nil : bodyIdleTimer
        if !isSuccess { bodyIdleTimer = nil; bodyIdleDeadline = nil }
        lock.unlock()
        // One-shot deadline: it covers the head only, never the body.
        timer?.cancel()
        idleTimer?.cancel()
        guard let continuation else { return true }
        switch result {
        case .success(let response):
            continuation.resume(returning: response)
        case .failure(let error):
            continuation.resume(throwing: error)
        }
        return true
    }

    /// Detach the transport so it can be torn down outside the lock.
    /// Exactly once: a second caller gets nothing, which is what makes the
    /// cancellation → `onTermination` → cancellation chain harmless.
    private func takeTransport() -> (task: URLSessionDataTask?, session: URLSession?)? {
        lock.lock()
        guard !teardownStarted else {
            lock.unlock()
            return nil
        }
        teardownStarted = true
        let task = self.task
        let session = self.session
        let idleTimer = bodyIdleTimer
        bodyIdleTimer = nil
        bodyIdleDeadline = nil
        self.task = nil
        self.session = nil
        lock.unlock()
        idleTimer?.cancel()
        return (task, session)
    }

    /// The server accepted the request and then never answered with a response
    /// head. Single shot, so the task is cancelled and the session invalidated
    /// exactly once whatever the delegate does afterwards.
    private func streamOpenTimedOut() {
        guard resolveHead(.failure(URLError(.timedOut))) else { return }
        guard let transport = takeTransport() else { return }
        transport.task?.cancel()
        transport.session?.invalidateAndCancel()
        // Nothing will ever read a body; end the line sequence too so a
        // consumer that started iterating cannot park on it.
        continuation.finish(throwing: URLError(.timedOut))
    }

    private func startBodyIdleTimer() {
        guard let timeout = bodyIdleTimeout else { return }
        lock.lock()
        guard !teardownStarted, bodyIdleTimer == nil else { lock.unlock(); return }
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "minis.compat14.bytes.body-idle"))
        let deadline = DispatchTime.now() + timeout
        bodyIdleDeadline = deadline
        bodyIdleTimer = timer
        timer.setEventHandler { [weak self] in self?.bodyIdleTimerFired() }
        timer.schedule(deadline: deadline, leeway: .milliseconds(20))
        timer.resume()
        lock.unlock()
    }

    private func resetBodyIdleTimer() {
        guard let timeout = bodyIdleTimeout else { return }
        lock.lock()
        // Do not re-arm a GCD timer for every packet. The handler below
        // checks this latest deadline and re-arms only on a stale wake-up.
        if !teardownStarted, bodyIdleTimer != nil { bodyIdleDeadline = DispatchTime.now() + timeout }
        lock.unlock()
    }

    private func bodyIdleTimerFired() {
        lock.lock()
        guard !teardownStarted, let deadline = bodyIdleDeadline else { lock.unlock(); return }
        guard DispatchTime.now().uptimeNanoseconds >= deadline.uptimeNanoseconds else {
            bodyIdleTimer?.schedule(deadline: deadline, leeway: .milliseconds(20))
            lock.unlock()
            return
        }
        // Claim the single terminal outcome under this same lock before
        // cancelling the URLSession task. Its delegate completion callback may
        // race back immediately; after this claim it must not finish the stream
        // a second time or replace the timeout with cancellation.
        teardownStarted = true
        let headContinuation = responseContinuation
        responseContinuation = nil
        headResolved = true
        let task = self.task
        let session = self.session
        self.task = nil
        self.session = nil
        let timer = bodyIdleTimer
        bodyIdleTimer = nil
        bodyIdleDeadline = nil
        lock.unlock()
        timer?.cancel()
        task?.cancel()
        session?.invalidateAndCancel()
        headContinuation?.resume(throwing: URLError(.timedOut))
        continuation.finish(throwing: URLError(.timedOut))
    }

    /// The surrounding Task was cancelled (Stop, model switch, fallback) while
    /// the head was still pending, or the consumer stopped iterating. Before
    /// the cancellation hook existed the await in `start()` had no handler at
    /// all, so the turn hung: the Chat watchdog is only armed once `start()`
    /// has RETURNED a stream object.
    private func cancelOpen(with error: Error) {
        lock.lock()
        cancelRequested = true
        lock.unlock()
        // Not guarded on the head: a cancellation that arrives AFTER the head
        // (Stop while the body is streaming, or a consumer that stopped
        // iterating, which also lands here through `onTermination`) must still
        // tear the transport down — that is what this call has always done.
        // Only the continuation resume inside `resolveHead` is once-only.
        _ = resolveHead(.failure(error))
        guard let transport = takeTransport() else { return }
        transport.task?.cancel()
        transport.session?.invalidateAndCancel()
        continuation.finish(throwing: error)
    }

    /// One-shot deadline source, created already resumed so it can never be
    /// released while suspended (libdispatch traps on that).
    private func makeOpenTimer(after timeout: TimeInterval) -> DispatchSourceTimer {
        let queue = DispatchQueue(label: "minis.compat14.bytes.open-timeout")
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + timeout, leeway: .milliseconds(20))
        timer.setEventHandler { [weak self] in self?.streamOpenTimedOut() }
        timer.resume()
        return timer
    }
}

extension URLSession {
/// `URLSession.bytes(for:delegate:)` alias. The `delegate:` parameter is
/// intentionally absent: no call site passes one.
    func compat14Bytes(for request: URLRequest) async throws -> (Compat14AsyncBytes, URLResponse) {
        try await compat14OpenedBytes(for: request, openTimeout: nil)
    }

    /// [T-stream-open-timeout] `compat14Bytes(for:)` with a deadline on the wait
    /// for the response HEAD (request start → headers); the plain form leaves
    /// that wait to `timeoutIntervalForRequest`.
    ///
    /// This is the window the agent loop could not bound: its stall watchdog
    /// only starts once a provider has RETURNED a stream object, and every
    /// provider builds that object by awaiting this call. A relay that accepted
    /// the connection and then never answered hung the whole turn, with no
    /// watchdog, no retry and no error.
    ///
    /// A non-positive value means "no deadline" (the plain form), so a caller
    /// may pass a setting through unconditionally.
    func compat14Bytes(for request: URLRequest,
                       requestTimeout: TimeInterval) async throws -> (Compat14AsyncBytes, URLResponse) {
        try await compat14OpenedBytes(for: request, openTimeout: requestTimeout)
    }

    /// Opt-in response idle deadline for model streams. Unlike the legacy
    /// open-only deadline, this starts when the request is dispatched and
    /// resets on every received body-data callback, covering the first byte
    /// and each subsequent inter-data gap with one timer.
    func compat14Bytes(for request: URLRequest,
                       idleTimeout: TimeInterval) async throws -> (Compat14AsyncBytes, URLResponse) {
        let loader = Compat14BytesLoader(request: request,
                                         configuration: configuration,
                                         bodyIdleTimeout: idleTimeout)
        let response = try await loader.start()
        return (Compat14AsyncBytes(loader: loader), response)
    }

    /// Shared implementation: a nil (or non-positive) deadline arms no timer.
    private func compat14OpenedBytes(for request: URLRequest,
                                     openTimeout: TimeInterval?) async throws -> (Compat14AsyncBytes, URLResponse) {
        let deadline: TimeInterval? = (openTimeout ?? 0) > 0 ? openTimeout : nil
        let loader = Compat14BytesLoader(request: request,
                                         configuration: configuration,
                                         requestOpenTimeout: deadline)
        let response = try await loader.start()
        return (Compat14AsyncBytes(loader: loader), response)
    }
}
// END Compat14BytesStream

// MARK: - NotificationCenter.notifications(named:) — iOS 15
//
// The async notification sequence is iOS 15; `addObserver` is not. The wrapper
// mirrors the 15 API closely enough for the scheduler's `for await note in seq`
// (including `note.object`), and tears the observer down when the consuming
// task is cancelled — that cancellation is the only reason the scheduler ever
// stops listening.

extension NotificationCenter {
    func compat14Notifications(named name: Notification.Name,
                               object: AnyObject? = nil) -> AsyncStream<Notification> {
        AsyncStream { continuation in
            let token = addObserver(forName: name, object: object, queue: nil) { note in
                continuation.yield(note)
            }
            continuation.onTermination = { [weak self] _ in
                self?.removeObserver(token)
            }
        }
    }
}

// MARK: - Key window — `UIWindowScene.keyWindow` is iOS 15
//
// Every "present from the top-most window" helper uses a connected scene's
// visible/key window, with a non-hidden-window fallback during transitions.

enum Compat14AppWindow {
    /// The key window across all scenes, or the first visible window when no
    /// window claims key status (e.g. during a transition).
    static var key: UIWindow? {
        let windows = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .flatMap { $0.windows }
        return windows.first(where: { $0.isKeyWindow })
            ?? windows.first(where: { !$0.isHidden })
    }
}

// MARK: - UIKeyCommand.wantsPriorityOverSystemBehavior — iOS 15

extension UIKeyCommand {
    /// Marks the command as outranking the system's own bindings (iOS 15+).
    func compat14PrioritizeOverSystem() {
        wantsPriorityOverSystemBehavior = true
    }
}

// MARK: - Decimal formatting — `FormatStyle` is iOS 15
//
// The three decimal shapes used by the quota UI map straight onto
// NumberFormatter.

extension Decimal {
    /// `.number` style with the locale's separators.
    func compat14DecimalString(locale: Locale = .current) -> String {
        let formatter = NumberFormatter()
        formatter.numberStyle = .decimal
        formatter.locale = locale
        return formatter.string(from: self as NSDecimalNumber) ?? "\(self)"
    }

    /// `.currency(code:)` — symbol and minor digits of `code`, no conversion.
    func compat14CurrencyString(code: String, locale: Locale = .current) -> String {
        let formatter = NumberFormatter()
        formatter.numberStyle = .currency
        formatter.currencyCode = code
        formatter.locale = locale
        return formatter.string(from: self as NSDecimalNumber) ?? "\(self)"
    }

    /// `.number.notation(.compactName)` — 1.2K / 3.4M / 5.6B, one decimal.
    func compat14CompactDecimalString(locale: Locale = .current) -> String {
        let value = (self as NSDecimalNumber).doubleValue
        let magnitude = abs(value)
        let divisor: Double
        let suffix: String
        switch magnitude {
        case 1_000_000_000...:
            divisor = 1_000_000_000; suffix = "B"
        case 1_000_000...:
            divisor = 1_000_000; suffix = "M"
        case 1_000...:
            divisor = 1_000; suffix = "K"
        default:
            return compat14DecimalString(locale: locale)
        }
        let formatter = NumberFormatter()
        formatter.numberStyle = .decimal
        formatter.locale = locale
        formatter.maximumFractionDigits = 1
        formatter.minimumFractionDigits = 0
        let scaled = (value / divisor) as NSNumber
        let text = formatter.string(from: scaled) ?? "\(value / divisor)"
        return text + suffix
    }
}

// MARK: - AVAsset metadata — `load(_:)` / `loadTracks(withMediaType:)` are iOS 15
//
// The synchronous accessors are deprecated on 16+ but present all the way back
// to iOS 4; they are what the async loaders are implemented on top of. Kept in
// one place so the call sites stay declarative.

enum Compat14MediaLoader {
    /// `AVAsset.load(.duration)`, or nil when the duration is not usable.
    static func duration(of asset: AVAsset) -> CMTime? {
        let value = asset.duration
        return value.isValid ? value : nil
    }

    /// `AVAsset.load(.tracks)`.
    static func tracks(of asset: AVAsset) -> [AVAssetTrack] {
        asset.tracks
    }

    /// `AVAsset.loadTracks(withMediaType:)`.
    static func tracks(of asset: AVAsset, mediaType: AVMediaType) -> [AVAssetTrack] {
        asset.tracks(withMediaType: mediaType)
    }

    /// `AVAssetTrack.load(.formatDescriptions)`.
    static func formatDescriptions(of track: AVAssetTrack) -> [CMFormatDescription] {
        (track.formatDescriptions as? [CMFormatDescription]) ?? []
    }

    /// `AVAssetTrack.load(.naturalSize)`.
    static func naturalSize(of track: AVAssetTrack) -> CGSize {
        track.naturalSize
    }
}

// MARK: - Publisher.values — iOS 15
//
// `Publisher.values` (an `AsyncPublisher`) is iOS 15. This alias bridges
// through `AsyncStream` + `sink`; the subscription is cancelled when the
// consumer stops (task cancellation, or breaking out of `for await`).

struct Compat14AsyncPublisher<Upstream: Publisher>: AsyncSequence {
    typealias Element = Upstream.Output
    typealias AsyncIterator = AsyncStream<Upstream.Output>.AsyncIterator

    let stream: AsyncStream<Upstream.Output>

    func makeAsyncIterator() -> AsyncStream<Upstream.Output>.AsyncIterator {
        stream.makeAsyncIterator()
    }
}

extension Publisher {
/// `self.values` alias implemented through AsyncStream + sink.
    var compat14Values: Compat14AsyncPublisher<Self> {
        // The subscription lives in a box: `onTermination` is a @Sendable
        // closure, so it may not capture a mutable local.
        let box = Compat14TaskBox<AnyCancellable>()
        let stream = AsyncStream<Self.Output> { continuation in
            box.value = self.sink(
                receiveCompletion: { _ in continuation.finish() },
                receiveValue: { continuation.yield($0) }
            )
            continuation.onTermination = { _ in box.value?.cancel() }
        }
        return Compat14AsyncPublisher(stream: stream)
    }
}
