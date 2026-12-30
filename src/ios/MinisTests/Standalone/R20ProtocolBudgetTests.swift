import Foundation

private final class FakeRetryClock: RetryClock, @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [TimeInterval] = []
    private var cancelNext = false

    func cancelOnNextSleep() {
        lock.lock(); cancelNext = true; lock.unlock()
    }

    var sleeps: [TimeInterval] {
        lock.lock(); defer { lock.unlock() }; return recorded
    }

    func sleep(seconds: TimeInterval) async throws {
        try Task.checkCancellation()
        lock.lock()
        recorded.append(seconds)
        let shouldCancel = cancelNext
        cancelNext = false
        lock.unlock()
        if shouldCancel { throw CancellationError() }
        try Task.checkCancellation()
    }
}

private final class MockTransport: @unchecked Sendable {
    private let lock = NSLock()
    private var script: [Result<Int, LLMError>]
    private var storedSends: [Int] = []

    init(_ script: [Result<Int, LLMError>]) { self.script = script }

    var sends: [Int] {
        lock.lock(); defer { lock.unlock() }; return storedSends
    }

    func send(_ id: Int) throws -> Int {
        lock.lock()
        storedSends.append(id)
        let next = script.isEmpty
            ? Result<Int, LLMError>.failure(.providerError(message: "mock transport exhausted"))
            : script.removeFirst()
        lock.unlock()
        return try next.get()
    }
}

private struct MockRun {
    var result: Int?
    var failure: String?
    var stop: String?
    var waits: [TimeInterval]
    var sends: [Int]
    var attempts: Int
    var serviceFailures: Int
}

/// Small deterministic driver over the production budget/classification
/// helpers. The real fallback wiring is pinned by the Python/source contract.
private func driveMock(
    _ transport: MockTransport,
    budget: AttemptBudget,
    clock: FakeRetryClock,
    ladder: [TimeInterval]
) async -> MockRun {
    var result: Int?
    var failure: String?
    var stop: String?
    var lastError: LLMError?
    var retryIndex = 0
    while true {
        if let error = lastError {
            guard RetryRuntime.isRetryable(error) else {
                failure = error.errorDescription
                break
            }
            let wait = RetryRuntime.delay(after: error, ladder: ladder, retryIndex: retryIndex, budget: budget)
            do {
                try await clock.sleep(seconds: wait)
            } catch {
                stop = "cancelled"
                break
            }
            retryIndex += 1
        }
        let decision = budget.reserve(budget.attempts == 0 ? .direct : .retry, cancelled: Task.isCancelled)
        if let stopError = RetryRuntime.stopError(for: decision) {
            stop = stopError.localizedDescription
            break
        }
        do {
            result = try transport.send(budget.attempts)
            break
        } catch let error as LLMError {
            if let stopError = RetryRuntime.normalizedStop(error) {
                stop = stopError.localizedDescription
                break
            }
            budget.recordServiceFailure(cancelled: Task.isCancelled)
            lastError = error
        } catch {
            failure = error.localizedDescription
            break
        }
    }
    return MockRun(
        result: result, failure: failure, stop: stop, waits: clock.sleeps,
        sends: transport.sends, attempts: budget.attempts, serviceFailures: budget.serviceFailures
    )
}

@main enum R20ProtocolBudgetTests {
    static func main() async {
        var failed = false
        func check(_ value: Bool, _ name: String) {
            print("\(value ? "PASS" : "FAIL") \(name)")
            if !value { failed = true }
        }
        let budget = AttemptBudget.begin(maxAttempts: 3)
        check(budget.reserve(.direct) == .send, "direct send consumes one")
        check(budget.reserve(.retry) == .send, "retry consumes shared allowance")
        check(budget.reserve(.emptyResponse) == .send, "empty response consumes shared allowance")
        check(budget.reserve(.routeChange) == .exhausted, "route change cannot reset budget")
        check(budget.reserve(.retry, cancelled: true) == .cancelled, "cancel never sends")
        check(RetryDelayPolicy.delay(attempt: 3, retryAfter: nil) == 4, "exponential delay")
        check(RetryDelayPolicy.delay(attempt: 1, retryAfter: 42, cap: 30) == 30, "retry-after capped")

        // Shared allowance across all outcome kinds, including failover and
        // empty-response reminders; cancellation never consumes an attempt.
        let shared = AttemptBudget.begin(maxAttempts: 4, seed: 7)
        check(shared.reserve(.direct) == .send, "shared direct consumes one")
        check(shared.reserve(.retry) == .send, "shared retry consumes one")
        check(shared.reserve(.emptyResponse) == .send, "shared empty reminder consumes one")
        check(shared.reserve(.routeChange) == .send, "shared failover consumes one")
        check(shared.reserve(.routeChange) == .exhausted, "shared failover cannot reset exhausted budget")
        check(shared.attempts == 4 && shared.remainingAttempts == 0, "shared attempt accounting is exact")
        check(shared.recordServiceFailure(cancelled: true) == false && shared.serviceFailures == 0,
              "cancellation is not a service failure")
        check(shared.recordServiceFailure() && shared.serviceFailures == 1, "real failure counted once")

        let cancelBudget = AttemptBudget.begin(maxAttempts: 2)
        check(cancelBudget.reserve(.retry, cancelled: true) == .cancelled, "cancelled send is refused")
        check(cancelBudget.attempts == 0 && cancelBudget.remainingAttempts == 2,
              "cancelled send consumes no allowance")

        let toolBudget = AttemptBudget.begin(maxAttempts: 5, seed: 3)
        check(toolBudget.reserve(.direct) == .send, "tool round starts with a direct send")
        RetryRuntime.markToolsExecuted(toolBudget)
        check([AttemptBudget.Outcome.direct, .retry, .emptyResponse, .routeChange]
            .allSatisfy { toolBudget.reserve($0) == .committedTool },
              "executed tools close every retry/failover/direct replay path")
        check(toolBudget.attempts == 1 && toolBudget.remainingAttempts == 4,
              "blocked replays do not consume allowance")
        let toolClock = FakeRetryClock()
        let committedError: String
        do {
            try await RetryRuntime.waitBeforeNextSend(
                after: LLMError.retryableHTTPError(message: "slow down", statusCode: 429, retryAfter: 20),
                budget: toolBudget, clock: toolClock
            )
            committedError = ""
        } catch {
            committedError = error.localizedDescription
        }
        check(committedError == RetryRuntimeError.committedTool.errorDescription
                && toolClock.sleeps.isEmpty, "committed tools cannot wait for a replay")

        // Retry-After parsing and error classification.
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "GMT")
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        let future = formatter.string(from: now.addingTimeInterval(30))
        let past = formatter.string(from: now.addingTimeInterval(-30))
        check(RetryAfterHeader.seconds(" 7 ", now: now) == 7, "delta Retry-After")
        check(RetryAfterHeader.seconds(future, now: now) == 30, "HTTP-date Retry-After")
        check(RetryAfterHeader.seconds(past, now: now) == 0, "past HTTP-date does not go negative")
        check(RetryAfterHeader.seconds("soon", now: now) == nil, "junk Retry-After is ignored")
        check(RetryAfterHeader.seconds("-5", now: now) == nil, "negative Retry-After is ignored")
        check(RetryAfterHeader.seconds("999999", now: now) == RetryAfterHeader.maximumDelay,
              "Retry-After is bounded")

        let limited = RetryRuntime.httpError(statusCode: 429, message: "slow", retryAfter: 12)
        check(limited.isRetryable && !limited.isFallbackable && limited.retryAfter == 12
                && limited.httpStatusCode == 429, "429 with Retry-After is retryable, not immediate fallback")
        let capacity = RetryRuntime.httpError(statusCode: 503, message: "busy", retryAfter: 7)
        check(capacity.isRetryable && capacity.isServerCapacityTransient && capacity.retryAfter == 7,
              "5xx with Retry-After keeps server-capacity classification")
        check(RetryRuntime.httpError(statusCode: 503, message: "busy", retryAfter: nil).httpStatusCode == 503,
              "5xx without Retry-After keeps transient status")
        check(RetryRuntime.httpError(statusCode: 429, message: "slow", retryAfter: nil).isFallbackable,
              "429 without Retry-After keeps immediate fallback")
        let badRequest = RetryRuntime.httpError(statusCode: 400, message: "bad", retryAfter: 30)
        check(!badRequest.isRetryable && !badRequest.isFallbackable && badRequest.retryAfter == nil,
              "permanent 400 ignores Retry-After for retry decisions")

        // Bounded network jitter is deterministic with an injected seed.
        let jitterBudgetA = AttemptBudget.begin(maxAttempts: 3, seed: 42)
        let jitterBudgetB = AttemptBudget.begin(maxAttempts: 3, seed: 42)
        let network = LLMError.networkError(underlying: URLError(.networkConnectionLost))
        let jitterA = RetryRuntime.delay(after: network, nominal: 10, budget: jitterBudgetA)
        let jitterB = RetryRuntime.delay(after: network, nominal: 10, budget: jitterBudgetB)
        check(jitterA >= 8 && jitterA <= 12 && jitterA == jitterB,
              "network jitter is bounded to +/-20% and deterministic for a seed")
        check(RetryRuntime.delay(after: LLMError.transientError(message: "busy", statusCode: 503),
                                 nominal: 5, budget: jitterBudgetA) == 5,
              "server 5xx uses its ladder without network jitter")
        check(RetryDelayPolicy.jitteredDelay(10, fraction: 0.2, randomUnit: 0) == 8
                && RetryDelayPolicy.jitteredDelay(10, fraction: 0.2, randomUnit: 1) == 12,
              "jitter edges stay bounded")

        // Mock transport: first failure waits before the second physical send.
        let transientClock = FakeRetryClock()
        let transientRun = await driveMock(
            MockTransport([.failure(LLMError.transientError(message: "busy", statusCode: 503)), .success(7)]),
            budget: AttemptBudget.begin(maxAttempts: 4, seed: 1), clock: transientClock, ladder: [3, 5]
        )
        check(transientRun.result == 7 && transientRun.sends == [1, 2]
                && transientRun.waits == [3] && transientRun.attempts == 2
                && transientRun.serviceFailures == 1,
              "first retryable failure waits the first ladder tier instead of resending immediately")

        // 429 Retry-After wins over the ladder, even for a network error.
        let cooldownClock = FakeRetryClock()
        let cooldownRun = await driveMock(
            MockTransport([.failure(limited), .success(5)]),
            budget: AttemptBudget.begin(maxAttempts: 4, seed: 1), clock: cooldownClock, ladder: [3, 5]
        )
        check(cooldownRun.result == 5 && cooldownRun.sends == [1, 2]
                && cooldownRun.waits == [12] && cooldownRun.serviceFailures == 1,
              "Retry-After is honored exactly before the next send")
        let capacityClock = FakeRetryClock()
        let capacityRun = await driveMock(
            MockTransport([.failure(capacity), .success(4)]),
            budget: AttemptBudget.begin(maxAttempts: 4, seed: 1), clock: capacityClock, ladder: [2, 5]
        )
        check(capacityRun.waits == [7] && capacityRun.result == 4,
              "5xx short ladder still honors Retry-After")

        // Network failures get bounded jitter in the physical wait; same seed
        // reproduces the exact wait sequence.
        let networkRunA = await driveMock(
            MockTransport([.failure(network), .failure(network), .success(9)]),
            budget: AttemptBudget.begin(maxAttempts: 4, seed: 99), clock: FakeRetryClock(), ladder: [10, 20]
        )
        let networkRunB = await driveMock(
            MockTransport([.failure(network), .failure(network), .success(9)]),
            budget: AttemptBudget.begin(maxAttempts: 4, seed: 99), clock: FakeRetryClock(), ladder: [10, 20]
        )
        check(networkRunA.result == 9 && networkRunA.sends == [1, 2, 3]
                && networkRunA.waits.count == 2 && networkRunA.waits == networkRunB.waits
                && networkRunA.waits[0] >= 8 && networkRunA.waits[0] <= 12
                && networkRunA.waits[1] >= 16 && networkRunA.waits[1] <= 24,
              "network retries use bounded deterministic jitter and never resend immediately")

        // Cancellation during a cooldown stops immediately, does not send and
        // does not add a service-failure sample.
        let cancelClock = FakeRetryClock()
        cancelClock.cancelOnNextSleep()
        let cancelRun = await driveMock(
            MockTransport([.failure(LLMError.transientError(message: "busy", statusCode: 503)), .success(1)]),
            budget: AttemptBudget.begin(maxAttempts: 4, seed: 1), clock: cancelClock, ladder: [2, 5]
        )
        check(cancelRun.result == nil && cancelRun.stop == "cancelled" && cancelRun.sends == [1]
                && cancelRun.attempts == 1 && cancelRun.serviceFailures == 1 && cancelRun.waits == [2],
              "cancel exits the wait at once and adds no service-failure or attempt")

        // Known permanent errors do not retry on the same route.
        let permanent = LLMError.providerError(message: "400 invalid request")
        let permanentRun = await driveMock(
            MockTransport([.failure(permanent), .success(9)]),
            budget: AttemptBudget.begin(maxAttempts: 4, seed: 1), clock: FakeRetryClock(), ladder: [3, 5]
        )
        check(permanentRun.result == nil && permanentRun.failure == permanent.errorDescription
                && permanentRun.sends == [1] && permanentRun.waits.isEmpty
                && permanentRun.attempts == 1 && permanentRun.serviceFailures == 1,
              "permanent provider error is not retried")

        let mapped = ToolWireIdentity.map(["a|b", "a-b", "x", "x", "x-2"])
        check(mapped["a|b"] != mapped["a-b"], "sanitized collision gets unique wire id")
        check(mapped["x"] != mapped["x-2"], "suffix collision remains unique")
        check(mapped.values.allSatisfy { $0.unicodeScalars.allSatisfy { CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_-").contains($0) } }, "wire ids ASCII legal")
        if failed { exit(1) }
        print("PASS R20ProtocolBudgetTests")
    }
}
