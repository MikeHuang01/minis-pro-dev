import Foundation

/// Per-logical-request retry allowance. One instance must be shared by the
/// provider and fallback layer; callers reserve before every physical send.
final class AttemptBudget: @unchecked Sendable {
    static let defaultMaxAttempts = 6
    enum Outcome: Sendable { case direct, retry, emptyResponse, routeChange }
    enum Decision: Equatable, Sendable { case send, exhausted, cancelled, committedTool }

    private let lock = NSLock()
    private var remaining: Int
    private var storedAttempts = 0
    private var storedCommittedTool = false

    var attempts: Int { lock.lock(); defer { lock.unlock() }; return storedAttempts }
    /// Advisory only: transports still reserve atomically immediately before sending.
    var canAttempt: Bool {
        lock.lock(); defer { lock.unlock() }
        return remaining > 0 && !storedCommittedTool
    }

    init(maxAttempts: Int) { remaining = max(1, maxAttempts) }

    /// Create a fresh budget at the start of ONE logical model request. Never
    /// cache this object on a provider/session: successive turns need isolation.
    static func begin(maxAttempts: Int) -> AttemptBudget { AttemptBudget(maxAttempts: maxAttempts) }

    func markToolCommitted() { lock.lock(); storedCommittedTool = true; lock.unlock() }

    func reserve(_ outcome: Outcome, cancelled: Bool = false) -> Decision {
        if cancelled { return .cancelled }
        lock.lock(); defer { lock.unlock() }
        if storedCommittedTool { return .committedTool }
        guard remaining > 0 else { return .exhausted }
        remaining -= 1
        storedAttempts += 1
        return .send
    }
}

/// Structured retry timing policy shared by transports. Retry-After wins over
/// exponential backoff; cancellation is checked by the caller before sleeping.
enum RetryDelayPolicy {
    static func delay(attempt: Int, retryAfter: TimeInterval?, base: TimeInterval = 1,
                      cap: TimeInterval = 30) -> TimeInterval {
        if let retryAfter, retryAfter.isFinite, retryAfter >= 0 { return min(retryAfter, cap) }
        let exponent = min(max(attempt, 1), 21) - 1
        return min(max(base, 0) * pow(2, Double(exponent)), max(cap, 0))
    }
}

/// Allows a top-level fallback request to share a single budget with nested
/// provider calls without changing every provider protocol signature.
enum LogicalRequestBudgetContext {
    @TaskLocal static var current: AttemptBudget?

    /// Scope budget lifetime to one logical request. Cancellation propagates
    /// naturally through the operation; the scope is restored on every exit.
    static func withRequest<T>(maxAttempts: Int, operation: () async throws -> T) async rethrows -> T {
        if current != nil { return try await operation() }
        return try await $current.withValue(AttemptBudget.begin(maxAttempts: maxAttempts), operation: operation)
    }
}
