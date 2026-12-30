import Foundation

/// Per-logical-request retry allowance. One instance must be shared by the
/// provider and fallback layer; callers reserve before every physical send.
final class AttemptBudget: @unchecked Sendable {
    enum Outcome: Sendable { case direct, retry, emptyResponse, routeChange }
    enum Decision: Equatable, Sendable { case send, exhausted, cancelled, committedTool }

    private let lock = NSLock()
    private var remaining: Int
    private var storedAttempts = 0
    private var storedServiceFailures = 0
    private var storedCommittedTool = false
    private var jitterState: UInt64

    var attempts: Int { lock.lock(); defer { lock.unlock() }; return storedAttempts }
    /// Real service failures only. Cancellation is deliberately excluded.
    var serviceFailures: Int { lock.lock(); defer { lock.unlock() }; return storedServiceFailures }
    var remainingAttempts: Int { lock.lock(); defer { lock.unlock() }; return max(0, remaining) }
    var isCommittedTool: Bool { lock.lock(); defer { lock.unlock() }; return storedCommittedTool }

    init(maxAttempts: Int, seed: UInt64? = nil) {
        remaining = max(1, maxAttempts)
        jitterState = seed ?? UInt64.random(in: UInt64.min...UInt64.max)
    }

    /// Create a fresh budget at the start of ONE logical model request. Never
    /// cache this object on a provider/session: successive turns need isolation.
    static func begin(maxAttempts: Int, seed: UInt64? = nil) -> AttemptBudget {
        AttemptBudget(maxAttempts: maxAttempts, seed: seed)
    }

    /// Close this allowance permanently. Returns false if already closed.
    @discardableResult
    func markToolCommitted() -> Bool {
        lock.lock(); defer { lock.unlock() }
        let wasOpen = !storedCommittedTool
        storedCommittedTool = true
        return wasOpen
    }

    /// A cancelled send never consumes allowance. A tool batch that was already
    /// executed closes the budget for good, so no retry/failover can replay it.
    func reserve(_ outcome: Outcome, cancelled: Bool = false) -> Decision {
        if cancelled { return .cancelled }
        lock.lock(); defer { lock.unlock() }
        if storedCommittedTool { return .committedTool }
        guard remaining > 0 else { return .exhausted }
        remaining -= 1
        storedAttempts += 1
        return .send
    }

    /// Record a real failed service attempt. A cancellation observed while
    /// waiting or unwinding must call this with `cancelled: true` (or not call
    /// it at all), so it never turns into a service-failure sample.
    @discardableResult
    func recordServiceFailure(cancelled: Bool = false) -> Bool {
        if cancelled { return false }
        lock.lock(); storedServiceFailures += 1; lock.unlock()
        return true
    }

    /// Deterministic SplitMix64 stream for bounded network jitter. Production
    /// budgets get an unpredictable seed; tests inject a fixed one.
    func nextRandomUnit() -> Double {
        lock.lock(); defer { lock.unlock() }
        jitterState &+= 0x9E37_79B9_7F4A_7C15
        var value = jitterState
        value = (value ^ (value >> 30)) &* 0xBF58_476D_1CE4_E5B9
        value = (value ^ (value >> 27)) &* 0x94D0_49BB_1331_11EB
        value ^= value >> 31
        return Double(value >> 11) / 9_007_199_254_740_992.0
    }
}

/// Structured retry timing policy shared by transports. Retry-After wins over
/// exponential backoff; cancellation is checked by the caller before sleeping.
enum RetryDelayPolicy {
    static func delay(attempt: Int, retryAfter: TimeInterval?, base: TimeInterval = 1,
                      cap: TimeInterval = 30, jitterFraction: Double = 0,
                      randomUnit: Double = 0.5) -> TimeInterval {
        let maximum = cap.isFinite ? max(cap, 0) : 0
        if let retryAfter, retryAfter.isFinite, retryAfter >= 0 { return min(retryAfter, maximum) }
        let safeBase = base.isFinite ? max(base, 0) : 0
        let exponent = min(max(attempt - 1, 0), 20)
        let raw = min(safeBase * pow(2, Double(exponent)), maximum)
        guard raw.isFinite else { return maximum }
        return min(jitteredDelay(raw, fraction: jitterFraction, randomUnit: randomUnit), maximum)
    }

    /// Symmetric bounded jitter around a chosen delay. `randomUnit` is clamped
    /// to [0, 1]; Retry-After never passes through this function.
    static func jitteredDelay(_ delay: TimeInterval, fraction: Double = 0.2,
                              randomUnit: Double = 0.5,
                              cap: TimeInterval? = nil) -> TimeInterval {
        let safeDelay = delay.isFinite ? max(delay, 0) : 0
        let safeFraction = fraction.isFinite ? min(max(fraction, 0), 1) : 0
        let unit = randomUnit.isFinite ? min(max(randomUnit, 0), 1) : 0.5
        let factor = 1 + safeFraction * (2 * unit - 1)
        let value = max(safeDelay * factor, 0)
        if let cap, cap.isFinite { return min(value, max(cap, 0)) }
        return value
    }
}

/// Allows a top-level fallback request to share a single budget with nested
/// provider calls without changing every provider protocol signature.
enum LogicalRequestBudgetContext {
    @TaskLocal static var current: AttemptBudget?

    /// Scope budget lifetime to one logical request. Cancellation propagates
    /// naturally through the operation; the scope is restored on every exit.
    static func withRequest<T>(maxAttempts: Int, operation: () async throws -> T) async rethrows -> T {
        try await $current.withValue(AttemptBudget.begin(maxAttempts: maxAttempts), operation: operation)
    }

    /// Bind an already-created logical-request budget for nested provider
    /// establishment retries. The outer fallback layer owns its lifetime.
    static func withBudget<T>(_ budget: AttemptBudget, operation: () async throws -> T) async rethrows -> T {
        try await $current.withValue(budget, operation: operation)
    }
}
