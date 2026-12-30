import Foundation

/// Parses the HTTP `Retry-After` header (delta-seconds or HTTP-date). Values are
/// bounded so a malformed/hostile header cannot park a turn indefinitely.
enum RetryAfterHeader {
    static let maximumDelay: TimeInterval = 24 * 60 * 60

    static func seconds(from response: HTTPURLResponse?, now: Date = Date()) -> TimeInterval? {
        guard let response else { return nil }
        let raw = response.value(forHTTPHeaderField: "Retry-After")
            ?? response.allHeaderFields.first { ($0.key as? String)?.caseInsensitiveCompare("Retry-After") == .orderedSame }
                .map { "\($0.value)" }
        return seconds(raw, now: now)
    }

    static func seconds(_ raw: String?, now: Date = Date()) -> TimeInterval? {
        guard let raw = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else { return nil }
        if let delta = TimeInterval(raw), delta.isFinite, delta >= 0 {
            return min(delta, maximumDelay)
        }
        guard let date = httpDate(raw) else { return nil }
        return min(max(date.timeIntervalSince(now), 0), maximumDelay)
    }

    private static func httpDate(_ raw: String) -> Date? {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "GMT")
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        return formatter.date(from: raw)
    }
}

/// Injectable clock boundary for the shared retry runtime. Production uses
/// `Task.sleep`; tests supply a deterministic fake clock.
protocol RetryClock: Sendable {
    func sleep(seconds: TimeInterval) async throws
}

struct TaskRetryClock: RetryClock {
    func sleep(seconds: TimeInterval) async throws {
        try Task.checkCancellation()
        guard seconds.isFinite, seconds > 0 else { return }
        let bounded = min(seconds, RetryAfterHeader.maximumDelay)
        let nanoseconds = UInt64((bounded * 1_000_000_000).rounded())
        try await Task.sleep(nanoseconds: nanoseconds)
        try Task.checkCancellation()
    }
}

/// Classification and delay rules shared by the fallback, auto-retry and
/// provider-establishment paths. It never changes the attempt budget itself;
/// callers reserve after the cancellable wait and before every physical send.
enum RetryRuntime {
    static let networkJitterFraction = 0.2
    /// A server can request a long cooldown. Keep it honored up to one hour;
    /// cancellation remains immediate because the wait is a cancellable clock.
    static let maximumRetryAfter: TimeInterval = 60 * 60
    /// Bound one logical model request across direct send, retries, empty
    /// reminders and group failover. Six attempts cover one full ladder; the
    /// rest allow a failover member without creating a fresh allowance.
    static let defaultMaxAttempts = 12

    static func isCancellation(_ error: Error) -> Bool {
        if error is CancellationError { return true }
        if let llm = error as? LLMError, llm.isCancellation { return true }
        let nsError = error as NSError
        return nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCancelled
    }

    static func isNetworkFailure(_ error: Error) -> Bool {
        if let llm = error as? LLMError { return llm.isNetworkError }
        let nsError = error as NSError
        return nsError.domain == NSURLErrorDomain && nsError.code != NSURLErrorCancelled
    }

    static func isRetryable(_ error: Error) -> Bool {
        guard !isCancellation(error) else { return false }
        return (error as? LLMError)?.isRetryable == true
    }

    static func retryAfter(of error: Error) -> TimeInterval? {
        (error as? LLMError)?.retryAfter
    }

    /// Preserve the providers' existing error categories; only HTTP 429/5xx
    /// responses that actually carry a usable Retry-After get the new case.
    static func httpError(statusCode: Int, message: String,
                          retryAfter: TimeInterval?) -> LLMError {
        let retryableStatus = statusCode == 429 || (500...599).contains(statusCode)
        if retryableStatus, let retryAfter, retryAfter.isFinite, retryAfter >= 0 {
            return .retryableHTTPError(message: message, statusCode: statusCode, retryAfter: retryAfter)
        }
        if statusCode == 429 { return .rateLimited }
        if retryableStatus { return .transientError(message: message, statusCode: statusCode) }
        return .providerError(message: message)
    }

    /// Delay before the next physical send. `retryIndex` is zero-based among
    /// retries already scheduled after the first failure. Server Retry-After
    /// wins verbatim (bounded); only network failures receive bounded jitter.
    static func delay(after error: Error?, ladder: [TimeInterval], retryIndex: Int,
                      budget: AttemptBudget) -> TimeInterval {
        let index = ladder.isEmpty ? 0 : min(max(retryIndex, 0), ladder.count - 1)
        let base = ladder.isEmpty ? 0 : max(ladder[index].isFinite ? ladder[index] : 0, 0)
        return delay(after: error, nominal: base, budget: budget)
    }

    static func delay(after error: Error?, nominal: TimeInterval,
                      budget: AttemptBudget) -> TimeInterval {
        let base = nominal.isFinite ? max(nominal, 0) : 0
        if let error, let retryAfter = retryAfter(of: error), retryAfter.isFinite, retryAfter >= 0 {
            return min(retryAfter, maximumRetryAfter)
        }
        if let error, isNetworkFailure(error), base > 0 {
            return RetryDelayPolicy.jitteredDelay(
                base,
                fraction: networkJitterFraction,
                randomUnit: budget.nextRandomUnit()
            )
        }
        return base
    }

    static func stopError(for decision: AttemptBudget.Decision) -> Error? {
        switch decision {
        case .send: return nil
        case .exhausted: return RetryRuntimeError.budgetExhausted
        case .committedTool: return RetryRuntimeError.committedTool
        case .cancelled: return CancellationError()
        }
    }

    /// Preserve a budget/tool stop as itself; cancellation wins over any
    /// provider error that happened to race with the user's Stop.
    static func normalizedStop(_ error: Error) -> Error? {
        if let runtimeError = error as? RetryRuntimeError { return runtimeError }
        if isCancellation(error) || Task.isCancelled { return CancellationError() }
        return nil
    }

    /// Honor a server cooldown before a route change. The wait is cancellable
    /// and never consumes an attempt; the next physical send still reserves.
    static func waitBeforeNextSend(after error: Error?, budget: AttemptBudget,
                                   clock: any RetryClock = TaskRetryClock()) async throws {
        guard let seconds = error.flatMap({ retryAfter(of: $0) }), seconds > 0 else { return }
        if budget.isCommittedTool { throw RetryRuntimeError.committedTool }
        guard budget.remainingAttempts > 0 else { throw RetryRuntimeError.budgetExhausted }
        try await clock.sleep(seconds: min(seconds, maximumRetryAfter))
    }

    /// A tool batch that executed is part of committed history. Close the
    /// request budget before the next logical model request can reserve.
    static func markToolsExecuted(_ budget: AttemptBudget) { budget.markToolCommitted() }
}

enum RetryRuntimeError: LocalizedError {
    case budgetExhausted
    case committedTool

    var errorDescription: String? {
        switch self {
        case .budgetExhausted: return "Retry limit reached for this request."
        case .committedTool: return "Tool execution already started; this request cannot be replayed."
        }
    }
}
