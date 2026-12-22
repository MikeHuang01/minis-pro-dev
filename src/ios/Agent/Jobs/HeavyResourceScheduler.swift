import Foundation

/// Foundation-only cooperative scheduler for scarce heavy resources.
///
/// Callers must hold a lease only while actively doing work; waiting on child
/// tasks or user input should happen before acquire or after release. The
/// scheduler never runs user code while it is deciding: every `pump` resumes
/// at most the continuations it grants and returns.
///
/// R18.1 E3 concurrency contract (all enforced by the actor, no lock is held
/// across an `await`):
///  - `acquire` is cancellation-aware. A task cancelled before or while it
///    waits leaves the queue without consuming capacity and receives `nil`;
///    its continuation is resumed exactly once (never leaked).
///  - A waiter granted a lease in the same instant its task is cancelled
///    returns the lease through `release`, so `acquire` still returns `nil`
///    and the slot is not lost.
///  - `release` is idempotent and only honours leases this scheduler actually
///    issued. Releasing a lease twice (or a foreign/unknown lease) is a no-op,
///    so `active` can never go below zero.
///  - `setPaused(true)` stops granting. Waiters stay queued; `setPaused(false)`
///    pumps every resource, and a waiter cancelled while paused is skipped.
///  - `withLease` releases on every exit path, including a thrown error and
///    cancellation (it rethrows the operation's error; `CancellationError`
///    when the lease could not be obtained).
actor HeavyResourceScheduler {
    enum Resource: Hashable, Sendable { case network, fileDecode, terminal }
    struct Lease: Sendable {
        fileprivate let id: UUID
        fileprivate let resource: Resource
    }
    /// Read-only view for diagnostics and tests. Values are per-resource
    /// counts; a resource absent from a dictionary is zero.
    struct Snapshot: Sendable, Equatable {
        let active: [Resource: Int]
        let waiting: [Resource: Int]
        let paused: Bool
    }

    /// Shared, lock-protected cancellation flag. `onCancel` runs outside the
    /// actor, so it cannot touch actor state directly; the flag is the
    /// synchronous signal, and the `Task { await cancelWaiter }` hop below is
    /// only needed to wake a suspended waiter early.
    private final class CancellationFlag: @unchecked Sendable {
        private let lock = NSLock()
        private var cancelled = false
        func cancel() { lock.lock(); cancelled = true; lock.unlock() }
        var isCancelled: Bool { lock.lock(); defer { lock.unlock() }; return cancelled }
    }

    private struct Waiter {
        let id: UUID
        let priority: Int
        let enqueued: Date
        let continuation: CheckedContinuation<Lease?, Never>
        let cancellation: CancellationFlag
    }

    static let shared = HeavyResourceScheduler()
    private var limits: [Resource: Int] = [.network: 3, .fileDecode: 2, .terminal: 1]
    private var active: [Resource: Int] = [:]
    /// Lease id -> resource for every lease that is currently outstanding.
    /// A lease is removed here on its first `release`; a second release then
    /// does nothing.
    private var outstanding: [UUID: Resource] = [:]
    private var queues: [Resource: [Waiter]] = [:]
    private var paused = false

    func setLimit(_ limit: Int, for resource: Resource) {
        limits[resource] = max(1, limit)
        pump(resource)
    }

    func setPaused(_ value: Bool) {
        paused = value
        if !value { for r in limits.keys { pump(r) } }
    }

    /// Wait for a lease on `resource`. Returns `nil` when the calling task is
    /// cancelled before a lease is granted; the task's slot is never consumed
    /// in that case.
    func acquire(_ resource: Resource, priority: Int = 0) async -> Lease? {
        if Task.isCancelled { return nil }
        let flag = CancellationFlag()
        let waiterID = UUID()
        let lease: Lease? = await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Lease?, Never>) in
                let waiter = Waiter(id: waiterID, priority: priority, enqueued: Date(),
                                    continuation: continuation, cancellation: flag)
                // The cancellation handler may have run between the entry
                // check and this line. Never enqueue an already-cancelled
                // waiter: nothing would ever resume it.
                if flag.isCancelled {
                    continuation.resume(returning: nil)
                    return
                }
                queues[resource, default: []].append(waiter)
                pump(resource)
            }
        } onCancel: {
            flag.cancel()
            Task { await self.cancelWaiter(id: waiterID, resource: resource) }
        }
        guard let lease else { return nil }
        // Cancellation can win the race with the grant: `pump` resumed us with
        // a lease just before `onCancel` marked the task. Hand the slot back
        // instead of leaking it (or returning a lease nobody will release).
        if Task.isCancelled {
            release(lease)
            return nil
        }
        return lease
    }

    /// Run `operation` while holding a lease on `resource`. The lease is
    /// released on every exit path (normal return, thrown error, cancellation
    /// raised by the operation). If the calling task is cancelled before a
    /// lease is granted, throws `CancellationError` without running
    /// `operation`.
    ///
    /// The operation must not wait on user input or on a child task that
    /// itself needs the same quota: the lease is held for the whole await.
    func withLease<T: Sendable>(
        _ resource: Resource,
        priority: Int = 0,
        operation: @Sendable () async throws -> T
    ) async throws -> T {
        guard let lease = await acquire(resource, priority: priority) else {
            throw CancellationError()
        }
        defer { release(lease) }
        try Task.checkCancellation()
        return try await operation()
    }

    /// Release a lease. Safe to call with `nil`, twice with the same lease, or
    /// with a lease this scheduler never issued: unknown/repeated releases are
    /// ignored and can never drive `active` negative or free another holder's
    /// slot.
    func release(_ lease: Lease?) {
        guard let lease else { return }
        guard let resource = outstanding[lease.id], resource == lease.resource else { return }
        outstanding.removeValue(forKey: lease.id)
        let used = active[lease.resource, default: 0]
        if used > 1 {
            active[lease.resource] = used - 1
        } else {
            active.removeValue(forKey: lease.resource)
        }
        pump(lease.resource)
    }

    /// Read-only diagnostic snapshot. Counts include cancelled waiters only
    /// until the next pump/actor turn processes them; grants never do.
    func snapshot() -> Snapshot {
        var waiting: [Resource: Int] = [:]
        for (resource, queue) in queues where !queue.isEmpty {
            waiting[resource] = queue.count
        }
        return Snapshot(active: active, waiting: waiting, paused: paused)
    }

    // MARK: - Private (actor-isolated)

    /// Remove one waiter whose task was cancelled. If it was already granted,
    /// the lease is not touched here: `acquire`'s post-grant cancellation
    /// check owns returning it. The continuation is resumed outside any lock
    /// (the actor itself is the only synchronization).
    private func cancelWaiter(id: UUID, resource: Resource) {
        guard var q = queues[resource], let index = q.firstIndex(where: { $0.id == id }) else { return }
        let waiter = q.remove(at: index)
        queues[resource] = q.isEmpty ? nil : q
        waiter.continuation.resume(returning: nil)
        // A cancelled waiter never consumed a slot, but pumping here lets a
        // waiter behind it take a slot that was already free (e.g. a limit
        // was raised while the queue was blocked).
        pump(resource)
    }

    private func score(_ waiter: Waiter, now: Date) -> Double {
        Double(waiter.priority) + now.timeIntervalSince(waiter.enqueued) / 10.0
    }

    /// Grant as many leases as the limit allows. Cancelled waiters are
    /// removed and resumed with `nil` before any grant decision, so a
    /// cancelled task can never be handed a lease it will not release.
    /// `paused` blocks all grants; queued waiters are kept as-is.
    private func pump(_ resource: Resource) {
        guard !paused else { return }
        let limit = limits[resource, default: 1]
        while active[resource, default: 0] < limit {
            guard var q = queues[resource], !q.isEmpty else { return }
            var cancelled: [Waiter] = []
            q.removeAll { waiter in
                if waiter.cancellation.isCancelled {
                    cancelled.append(waiter)
                    return true
                }
                return false
            }
            if !cancelled.isEmpty {
                queues[resource] = q.isEmpty ? nil : q
                for waiter in cancelled { waiter.continuation.resume(returning: nil) }
            }
            guard !q.isEmpty else { return }
            let now = Date()
            var bestIndex = 0
            var bestScore = score(q[0], now: now)
            if q.count > 1 {
                for index in 1..<q.count {
                    let candidate = score(q[index], now: now)
                    if candidate > bestScore {
                        bestScore = candidate
                        bestIndex = index
                    }
                }
            }
            let granted = q.remove(at: bestIndex)
            queues[resource] = q.isEmpty ? nil : q
            active[resource, default: 0] += 1
            outstanding[granted.id] = resource
            granted.continuation.resume(returning: Lease(id: granted.id, resource: resource))
        }
    }
}

struct TerminalOutputBackpressure {
    let highWatermark: Int
    let lowWatermark: Int
    let sliceBytes: Int
    init(highWatermark: Int = 256 * 1024, lowWatermark: Int = 64 * 1024, sliceBytes: Int = 16 * 1024) {
        self.highWatermark = max(lowWatermark, highWatermark); self.lowWatermark = max(1, lowWatermark); self.sliceBytes = max(1, sliceBytes)
    }
    func shouldSchedule(bufferedBytes: Int, drainScheduled: Bool) -> Bool { !drainScheduled && bufferedBytes > 0 }
    func nextSlice(from data: Data) -> (Data, Data) {
        guard data.count > sliceBytes else { return (data, Data()) }
        return (Data(data.prefix(sliceBytes)), Data(data.dropFirst(sliceBytes)))
    }
    func canAccept(bufferedBytes: Int) -> Bool { bufferedBytes < highWatermark }
    func shouldResume(bufferedBytes: Int) -> Bool { bufferedBytes <= lowWatermark }
}
