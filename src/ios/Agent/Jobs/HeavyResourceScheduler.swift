import Foundation
import Dispatch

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
///  - [R19.2 E3] Background leases (`background: true`, e.g. backup/restore
///    bulk file I/O) have their own per-resource quota. With the default
///    limits (network 3, fileDecode 2, terminal 1) at least one slot stays
///    available for foreground work whenever a resource has more than one
///    slot; a foreground waiter is preferred over an equally-aged background
///    waiter and aging promotes old background work so it cannot starve.
actor HeavyResourceScheduler {
    enum Resource: Hashable, Sendable { case network, fileDecode, terminal }
    struct Lease: Sendable {
        fileprivate let id: UUID
        fileprivate let resource: Resource
        fileprivate let background: Bool
    }
    /// Read-only view for diagnostics and tests. Values are per-resource
    /// counts; a resource absent from a dictionary is zero.
    struct Snapshot: Sendable, Equatable {
        let active: [Resource: Int]
        let waiting: [Resource: Int]
        let paused: Bool
        let backgroundActive: [Resource: Int]
        let backgroundWaiting: [Resource: Int]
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
        let background: Bool
        let enqueued: Date
        let continuation: CheckedContinuation<Lease?, Never>
        let cancellation: CancellationFlag
    }

    private struct Outstanding {
        let resource: Resource
        let background: Bool
    }

    static let shared = HeavyResourceScheduler()
    private var limits: [Resource: Int] = [.network: 3, .fileDecode: 2, .terminal: 1]
    /// Maximum number of background holders per resource. Absent ⇒ derived
    /// from the resource's total limit: one slot is reserved for foreground
    /// work when the limit is above one.
    private var backgroundLimits: [Resource: Int] = [.network: 2, .fileDecode: 1, .terminal: 1]
    private var active: [Resource: Int] = [:]
    private var activeBackground: [Resource: Int] = [:]
    /// Lease id -> resource for every lease that is currently outstanding.
    /// A lease is removed here on its first `release`; a second release then
    /// does nothing.
    private var outstanding: [UUID: Outstanding] = [:]
    private var queues: [Resource: [Waiter]] = [:]
    private var paused = false

    func setLimit(_ limit: Int, for resource: Resource) {
        let newLimit = max(1, limit)
        limits[resource] = newLimit
        let currentBackgroundLimit = backgroundLimits[resource] ?? Self.defaultBackgroundLimit(for: newLimit)
        backgroundLimits[resource] = max(1, min(currentBackgroundLimit, newLimit))
        pump(resource)
    }

    /// Set how many slots background leases may occupy. Clamped to at least
    /// one and at most the resource's total limit. Raising it only happens at
    /// the caller's explicit request (tests / a future low-memory mode).
    func setBackgroundLimit(_ limit: Int, for resource: Resource) {
        let total = limits[resource, default: 1]
        backgroundLimits[resource] = max(1, min(limit, total))
        pump(resource)
    }

    /// One slot is reserved for foreground work when a resource has room for
    /// both classes; a single-slot resource necessarily shares its one slot.
    private static func defaultBackgroundLimit(for limit: Int) -> Int {
        limit > 1 ? max(1, limit - 1) : 1
    }

    func setPaused(_ value: Bool) {
        paused = value
        if !value { for r in limits.keys { pump(r) } }
    }

    /// Wait for a lease on `resource`. Returns `nil` when the calling task is
    /// cancelled before a lease is granted; the task's slot is never consumed
    /// in that case.
    func acquire(_ resource: Resource, priority: Int = 0, background: Bool = false) async -> Lease? {
        if Task.isCancelled { return nil }
        let flag = CancellationFlag()
        let waiterID = UUID()
        let lease: Lease? = await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Lease?, Never>) in
                let waiter = Waiter(id: waiterID, priority: priority, background: background, enqueued: Date(),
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
    func withLease<T>(
        _ resource: Resource,
        priority: Int = 0,
        background: Bool = false,
        operation: @Sendable () async throws -> T
    ) async throws -> T {
        guard let lease = await acquire(resource, priority: priority, background: background) else {
            throw CancellationError()
        }
        defer { release(lease) }
        try Task.checkCancellation()
        return try await operation()
    }

    /// [R19.6 E3] Run BLOCKING work (blocking cgo RPC, `tar`/`unzip` style
    /// unpack, file copies) on a background GCD queue while holding a lease.
    ///
    /// `withLease` alone runs `operation` on the caller's executor; if that is
    /// a Swift-concurrency cooperative thread, a long blocking call occupies a
    /// pool thread and starves unrelated async work. Here the blocking body is
    /// dispatched to `DispatchQueue.global`, so the cooperative pool is free
    /// while the lease is held and while the body runs. The lease is released
    /// on every exit path (success, throw, cancellation of the calling task).
    /// The blocking body itself cannot be interrupted mid-call; callers pass
    /// their own cancellation predicate (`isCancelled`/handle) to the work.
    func withLeaseOffloading<T>(
        _ resource: Resource,
        priority: Int = 0,
        background: Bool = false,
        operation: @escaping @Sendable () throws -> T
    ) async throws -> T {
        try await withLease(resource, priority: priority, background: background) {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<T, Error>) in
                DispatchQueue.global(qos: background ? .utility : .userInitiated).async {
                    continuation.resume(with: Result { try operation() })
                }
            }
        }
    }

    // MARK: - [R19.6 E3] Synchronous bridges for legacy blocking call sites

    /// Synchronously acquire a lease for work that MUST run on the calling
    /// thread (the dedicated iSH boot thread, GCD worker closures, synchronous
    /// helpers). Blocks ONLY the calling thread until the actor grants (or
    /// refuses) a lease; the actor runs on the cooperative pool and is never
    /// blocked by this wait. NEVER call on the main thread — main-thread code
    /// must use `acquire`/`withLease` from an async context.
    static func acquireBlocking(_ resource: Resource, priority: Int = 0,
                                background: Bool = false) -> Lease? {
        precondition(!Thread.isMainThread,
                     "HeavyResourceScheduler.acquireBlocking must not run on the main thread")
        let semaphore = DispatchSemaphore(value: 0)
        let box = BlockingLeaseBox()
        Task.detached(priority: .userInitiated) {
            let lease = await HeavyResourceScheduler.shared.acquire(resource, priority: priority,
                                                                   background: background)
            box.set(lease)
            semaphore.signal()
        }
        semaphore.wait()
        return box.get()
    }

    /// Release a lease obtained from `acquireBlocking` and wait until the actor
    /// has processed the release, so a following acquisition observes the freed
    /// slot deterministically. Safe with `nil` (no-op) and idempotent. NEVER
    /// call on the main thread.
    static func releaseBlocking(_ lease: Lease?) {
        guard let lease else { return }
        precondition(!Thread.isMainThread,
                     "HeavyResourceScheduler.releaseBlocking must not run on the main thread")
        let semaphore = DispatchSemaphore(value: 0)
        Task.detached(priority: .userInitiated) {
            await HeavyResourceScheduler.shared.release(lease)
            semaphore.signal()
        }
        semaphore.wait()
    }

    /// Release a lease. Safe to call with `nil`, twice with the same lease, or
    /// with a lease this scheduler never issued: unknown/repeated releases are
    /// ignored and can never drive `active` negative or free another holder's
    /// slot.
    func release(_ lease: Lease?) {
        guard let lease else { return }
        guard let issued = outstanding[lease.id], issued.resource == lease.resource else { return }
        outstanding.removeValue(forKey: lease.id)
        let used = active[lease.resource, default: 0]
        if used > 1 {
            active[lease.resource] = used - 1
        } else {
            active.removeValue(forKey: lease.resource)
        }
        if issued.background {
            let usedBackground = activeBackground[lease.resource, default: 0]
            if usedBackground > 1 {
                activeBackground[lease.resource] = usedBackground - 1
            } else {
                activeBackground.removeValue(forKey: lease.resource)
            }
        }
        pump(lease.resource)
    }

    /// Read-only diagnostic snapshot. Counts include cancelled waiters only
    /// until the next pump/actor turn processes them; grants never do.
    func snapshot() -> Snapshot {
        var waiting: [Resource: Int] = [:]
        var backgroundWaiting: [Resource: Int] = [:]
        for (resource, queue) in queues where !queue.isEmpty {
            waiting[resource] = queue.count
            let background = queue.filter(\.background).count
            if background > 0 { backgroundWaiting[resource] = background }
        }
        return Snapshot(active: active, waiting: waiting, paused: paused,
                        backgroundActive: activeBackground, backgroundWaiting: backgroundWaiting)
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

    /// Higher wins. Explicit priority first, then a small foreground bonus
    /// (a background waiter overtakes a fresh foreground one after waiting
    /// about five seconds), then aging so an old waiter is promoted.
    private func score(_ waiter: Waiter, now: Date) -> Double {
        Double(waiter.priority) + now.timeIntervalSince(waiter.enqueued) / 10.0
            + (waiter.background ? 0.0 : 0.5)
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
            let backgroundLimit = max(1, min(backgroundLimits[resource] ?? Self.defaultBackgroundLimit(for: limit), limit))
            let usedBackground = activeBackground[resource, default: 0]
            var bestIndex: Int?
            var bestScore = -Double.infinity
            for index in q.indices {
                let candidate = q[index]
                // A background waiter is ineligible once its quota is full; it
                // stays queued and a foreground waiter can still use the
                // reserved slot below. If every waiter is an ineligible
                // background one, return so the remaining capacity stays free.
                if candidate.background, usedBackground >= backgroundLimit { continue }
                let candidateScore = score(candidate, now: now)
                if candidateScore > bestScore {
                    bestScore = candidateScore
                    bestIndex = index
                }
            }
            guard let bestIndex else { return }
            let granted = q.remove(at: bestIndex)
            queues[resource] = q.isEmpty ? nil : q
            active[resource, default: 0] += 1
            if granted.background { activeBackground[resource, default: 0] += 1 }
            outstanding[granted.id] = Outstanding(resource: resource, background: granted.background)
            granted.continuation.resume(returning: Lease(id: granted.id, resource: resource,
                                                         background: granted.background))
        }
    }
}

/// Lock-protected hand-off for `HeavyResourceScheduler.acquireBlocking`.
private final class BlockingLeaseBox: @unchecked Sendable {
    private let lock = NSLock()
    private var value: HeavyResourceScheduler.Lease?

    func set(_ lease: HeavyResourceScheduler.Lease?) {
        lock.lock(); value = lease; lock.unlock()
    }

    func get() -> HeavyResourceScheduler.Lease? {
        lock.lock(); defer { lock.unlock() }
        return value
    }
}

struct TerminalOutputBackpressure {
    let highWatermark: Int
    let lowWatermark: Int
    let sliceBytes: Int
    /// [R19.5 E4] Hard cap on bytes staged outside the front memory window
    /// (read-ahead + spool ring + pending writes) for one terminal.
    let diskLimit: Int
    init(highWatermark: Int = 256 * 1024, lowWatermark: Int = 64 * 1024, sliceBytes: Int = 16 * 1024,
         diskLimit: Int = 64 * 1024 * 1024) {
        let slice = max(1, sliceBytes)
        self.highWatermark = max(lowWatermark, highWatermark)
        self.lowWatermark = max(1, lowWatermark)
        self.sliceBytes = slice
        self.diskLimit = max(slice, diskLimit)
    }
    func shouldSchedule(bufferedBytes: Int, drainScheduled: Bool) -> Bool { !drainScheduled && bufferedBytes > 0 }
    func nextSlice(from data: Data) -> (Data, Data) {
        guard data.count > sliceBytes else { return (data, Data()) }
        return (Data(data.prefix(sliceBytes)), Data(data.dropFirst(sliceBytes)))
    }
    func canAccept(bufferedBytes: Int) -> Bool { bufferedBytes < highWatermark }
    func shouldResume(bufferedBytes: Int) -> Bool { bufferedBytes <= lowWatermark }
}

/// [R19.5 E4] Bounded FIFO staging for terminal output with asynchronous,
/// serial disk I/O and a hard per-terminal staging cap.
///
/// Producer side (`append`) never performs disk I/O on its caller: bytes fill
/// the front `memory` window first and everything beyond it is copied into a
/// pending buffer handled by a private serial utility queue. That queue owns
/// the spool ring file and a bounded read-ahead buffer. The main-thread drain
/// (`nextReadySlice`) only copies bytes already in memory, so neither callback
/// direction touches the disk on the main thread. The legacy `nextSlice()`
/// waits for the I/O queue and is kept for tests / non-main callers.
///
/// The spool is a ring file whose unconsumed backlog (read-ahead + ring +
/// pending writes) never exceeds `diskLimit` (64 MiB by default), so one
/// terminal cannot grow the temporary directory without bound. If a fast
/// producer outruns the consumer, the OLDEST spooled bytes are dropped —
/// never bytes still in the front memory window — and `droppedByteCount` /
/// `didDropOutput` record the loss so the UI can log it. Off-main producers
/// can use `appendWithBackpressure` to wait for space instead of overflowing.
/// The main thread never waits (it also drains, so blocking there would
/// deadlock).
///
/// [R19.6 E4] Producer backpressure now starts one layer earlier: the iSH TTY
/// driver (`ish_tty_write` in ISHKernel.m) hands output to a bounded byte
/// queue (`ISHTTYOutputQueue.h`, 2 MiB ring / 1 MiB high watermark) and guest
/// writers on their own worker threads BLOCK there until the main-queue drain
/// frees space (main-thread / echo / O_NONBLOCK writers never wait and use the
/// driver's drop-oldest path). This staging buffer therefore normally sees
/// only the short main-queue burst; its 64 MiB spool + drop-oldest + counters
/// remain as the second, hard safety boundary and as the fallback for
/// non-iSH producers that append directly.
///
/// A spool I/O failure keeps the failed bytes in fallback memory in order
/// after the already-spooled bytes (same safety-first contract as before).
/// Bytes are opaque and returned in exact append order during normal
/// operation, so UTF-8 / emoji / ANSI sequences split across slices reassemble
/// unchanged.
final class TerminalOutputStagingBuffer {
    private let memoryLimit: Int
    private let sliceBytes: Int
    private let diskLimit: Int
    private let readAheadLimit: Int
    /// R20 S03: fallback/pending memory is a hard cap, not an unbounded
    /// substitute for a failed spool file. The oldest fallback bytes are
    /// dropped and counted, and a gap marker is emitted before newer output.
    private let fallbackLimit: Int
    private let condition = NSCondition()
    private let ioQueue = DispatchQueue(label: "com.openminis.terminal-output-staging.io", qos: .utility)
    private var memory = Data()
    private var readAhead = Data()
    private var pendingWrites = Data()
    private var fallbackMemory = Data()
    /// Short gap markers generated when fallback bytes were dropped. They are
    /// counted against the same fallback budget and drained before fallback.
    private var gapNotices = Data()
    private var gapNoticesScheduled = 0
    private var spillURL: URL?
    private var spillHandle: FileHandle?
    private var spoolStarted = false
    /// Absolute ring positions. Unread ring bytes are [readAbs, writtenAbs).
    private var readAbs: UInt64 = 0
    private var writtenAbs: UInt64 = 0
    private var readFailed = false
    private var writeFailed = false
    private var droppedBytes = 0
    private var ioQueueScheduled = false
    private var notifyScheduled = false
    /// R20 S03: disk failure must not turn notifyReady→scheduleDrain→nextSlice
    /// into an immediate hot retry loop. Consecutive I/O failures enter a
    /// breaker; one delayed retry (100/500/2000 ms) is armed at a time.
    private var ioFailureStreak = 0
    private var breakerUntil: Date?
    private var retryScheduled = false
    private var fallbackGapPending = false
    private var fallbackDroppedBytes = 0
    private var onReady: (() -> Void)?

    init(memoryLimit: Int = 256 * 1024, sliceBytes: Int = 16 * 1024,
         diskLimit: Int = 64 * 1024 * 1024, fallbackLimit: Int = 512 * 1024) {
        let memory = max(1, memoryLimit)
        let slice = max(1, sliceBytes)
        let cap = max(slice, diskLimit)
        self.memoryLimit = memory
        self.sliceBytes = slice
        self.diskLimit = cap
        self.readAheadLimit = max(slice, min(slice * 4, cap / 2))
        self.fallbackLimit = max(slice, fallbackLimit)
    }

    deinit { closeAndRemoveSpillLocked() }

    // MARK: - Diagnostics

    var bufferedByteCount: Int {
        condition.lock(); defer { condition.unlock() }
        return memory.count + fallbackMemory.count + gapNotices.count + spilledByteCountLocked()
    }

    /// Front memory + exceptional fallback only; read-ahead is bounded by
    /// `readAheadLimit` and is accounted as staged output, not resident cap.
    var residentByteCount: Int {
        condition.lock(); defer { condition.unlock() }
        return memory.count + fallbackMemory.count + gapNotices.count
    }

    var spilledByteCount: Int {
        condition.lock(); defer { condition.unlock() }
        return spilledByteCountLocked()
    }

    var didLastReadFail: Bool {
        condition.lock(); defer { condition.unlock() }
        return readFailed
    }

    var didLastWriteFail: Bool {
        condition.lock(); defer { condition.unlock() }
        return writeFailed
    }

    var didDropOutput: Bool {
        condition.lock(); defer { condition.unlock() }
        return droppedBytes > 0
    }

    var droppedByteCount: Int {
        condition.lock(); defer { condition.unlock() }
        return droppedBytes + fallbackDroppedBytes
    }

    /// Bytes discarded specifically because the bounded fallback window was
    /// full after a spool write failure.
    var fallbackDroppedByteCount: Int {
        condition.lock(); defer { condition.unlock() }
        return fallbackDroppedBytes
    }

    /// True while the single delayed retry is waiting for its backoff.
    var isIOBreakerOpen: Bool {
        condition.lock(); defer { condition.unlock() }
        if let until = breakerUntil { return until.timeIntervalSinceNow > 0 }
        return ioFailureStreak > 0
    }

    /// Invoked on the main queue when read-ahead bytes become ready or a
    /// background read fails. Must not retain this buffer strongly.
    func setReadyHandler(_ handler: (() -> Void)?) {
        condition.lock(); onReady = handler; condition.unlock()
    }

    // MARK: - Producer

    /// Non-blocking append; never performs disk I/O on the calling thread.
    /// Returns `true` when the buffer is in the spill-failure fallback path
    /// (bytes retained in fallback memory). A background I/O failure is
    /// reported through `didLastWriteFail` and the ready handler.
    @discardableResult
    func append(_ data: Data) -> Bool {
        guard !data.isEmpty else { return false }
        condition.lock(); defer { condition.unlock() }
        if writeFailed || !fallbackMemory.isEmpty {
            appendFallbackLocked(data)
            return true
        }
        var offset = 0
        if spillHandle == nil, !spoolStarted, memory.count < memoryLimit {
            let count = min(data.count, memoryLimit - memory.count)
            memory.append(data.prefix(count))
            offset = count
        }
        guard offset < data.count else { return false }
        appendSpoolLocked(Data(data.dropFirst(offset)))
        return false
    }

    /// Off-main producer throttle: waits while the spool backlog is above the
    /// 75% watermark, then appends. Returns false on timeout. On the main
    /// thread it never blocks (main also drains) and uses bounded drop-oldest.
    @discardableResult
    func appendWithBackpressure(_ data: Data, timeout: TimeInterval = 5) -> Bool {
        guard !data.isEmpty else { return true }
        guard !Thread.isMainThread else {
            _ = append(data)
            return true
        }
        let deadline = Date().addingTimeInterval(max(0, timeout))
        condition.lock()
        let low = diskLimit * 3 / 4
        while spilledByteCountLocked() > low && !writeFailed {
            if !condition.wait(until: deadline) { condition.unlock(); return false }
        }
        if writeFailed || !fallbackMemory.isEmpty {
            appendFallbackLocked(data)
            condition.broadcast()
            condition.unlock()
            return true
        }
        var offset = 0
        if spillHandle == nil, !spoolStarted, memory.count < memoryLimit {
            let count = min(data.count, memoryLimit - memory.count)
            memory.append(data.prefix(count))
            offset = count
        }
        if offset < data.count { appendSpoolLocked(Data(data.dropFirst(offset))) }
        condition.unlock()
        return true
    }

    private func appendSpoolLocked(_ data: Data) {
        var tail = data
        if tail.count > diskLimit {
            let drop = tail.count - diskLimit
            droppedBytes += drop
            tail = Data(tail.suffix(diskLimit))
        }
        let projected = spilledByteCountLocked() + tail.count
        if projected > diskLimit { dropOldestSpoolLocked(projected - diskLimit) }
        pendingWrites.append(tail)
        spoolStarted = true
        scheduleIOLocked()
    }

    /// Must be called with `condition` held. Keeps pending+fallback memory
    /// bounded; the front memory window is never dropped. A marker is emitted
    /// once when the window first loses bytes so the consumer can display a
    /// gap instead of silently stitching unrelated output together.
    private func appendFallbackLocked(_ data: Data) {
        var tail = data
        let room = fallbackLimit
        if tail.count > room {
            let drop = tail.count - room
            fallbackDroppedBytes += drop
            droppedBytes += drop
            tail = Data(tail.suffix(room))
        }
        if fallbackMemory.count + tail.count > room {
            let overflow = fallbackMemory.count + tail.count - room
            fallbackMemory.removeFirst(min(overflow, fallbackMemory.count))
            fallbackDroppedBytes += overflow
            droppedBytes += overflow
            fallbackGapPending = true
            if !fallbackMemory.isEmpty, overflow > 0 {
                let marker = Data("[output gap: terminal spool unavailable, older bytes omitted]\n".utf8)
                if gapNotices.count + marker.count <= room {
                    gapNotices.append(marker)
                    gapNoticesScheduled += 1
                } else {
                    fallbackMemory.removeFirst(min(marker.count, fallbackMemory.count))
                }
            }
        }
        fallbackMemory.append(tail)
    }

    private func retryDelay(seconds: Int) -> TimeInterval {
        switch ioFailureStreak {
        case 1: return 0.1
        case 2: return 0.5
        default: return 2.0
        }
    }

    /// Drop the oldest spooled bytes: read-ahead first (already removed from
    /// the ring), then the unread ring range, then unwritten pending bytes.
    /// Front `memory` is never part of the spool order ahead of nothing.
    private func dropOldestSpoolLocked(_ count: Int) {
        var remaining = count
        let fromReadAhead = min(remaining, readAhead.count)
        if fromReadAhead > 0 {
            readAhead.removeFirst(fromReadAhead)
            remaining -= fromReadAhead
        }
        let ringUnread = Int(writtenAbs - readAbs)
        let fromRing = min(remaining, ringUnread)
        if fromRing > 0 {
            readAbs += UInt64(fromRing)
            remaining -= fromRing
        }
        let fromPending = min(remaining, pendingWrites.count)
        if fromPending > 0 {
            pendingWrites.removeFirst(fromPending)
            remaining -= fromPending
        }
        droppedBytes += count - remaining
    }

    // MARK: - Consumer

    /// Non-blocking main-thread drain step: returns the next ready slice from
    /// memory / read-ahead / fallback, or empty while the serial I/O queue is
    /// still preparing spool bytes (the ready handler fires when it lands).
    func nextReadySlice() -> Data {
        condition.lock(); defer { condition.unlock() }
        let slice = popReadyLocked()
        if !slice.isEmpty {
            condition.broadcast()
            return slice
        }
        if hasSpoolWorkLocked() && !writeFailed && !readFailed { scheduleIOLocked() }
        return Data()
    }

    /// Blocking compatibility read (tests / non-main callers). Waits for the
    /// background I/O queue; never use from the main-thread terminal drain.
    func nextSlice() -> Data {
        condition.lock(); defer { condition.unlock() }
        while true {
            let slice = popReadyLocked()
            if !slice.isEmpty {
                condition.broadcast()
                return slice
            }
            if !hasSpoolWorkLocked() && fallbackMemory.isEmpty && gapNotices.isEmpty { return Data() }
            if hasSpoolWorkLocked() && !writeFailed && !readFailed { scheduleIOLocked() }
            // I/O breaker is armed with a single delayed retry. Wait on the
            // condition so normal callers drain fallback bytes without
            // immediately re-entering scheduleIOLocked on every iteration.
            let waitUntil = Date().addingTimeInterval(0.5)
            if !condition.wait(until: waitUntil) {
                if !hasSpoolWorkLocked() && fallbackMemory.isEmpty && gapNotices.isEmpty { return Data() }
                // Retry is owned by the delayed I/O queue; return any ready
                // fallback output so callers can make progress.
                let next = popReadyLocked()
                if !next.isEmpty { return next }
            }
        }
    }

    private func popReadyLocked() -> Data {
        if !memory.isEmpty {
            let count = min(sliceBytes, memory.count)
            let slice = Data(memory.prefix(count))
            memory.removeFirst(count)
            if hasSpoolWorkLocked() && readAhead.count < readAheadLimit { scheduleIOLocked() }
            return slice
        }
        if !readAhead.isEmpty {
            let count = min(sliceBytes, readAhead.count)
            let slice = Data(readAhead.prefix(count))
            readAhead.removeFirst(count)
            if hasSpoolWorkLocked() && readAhead.count < readAheadLimit { scheduleIOLocked() }
            if readAhead.isEmpty && pendingWrites.isEmpty && writtenAbs == readAbs {
                closeAndRemoveSpillLocked()
            }
            return slice
        }
        if hasSpoolWorkLocked() {
            scheduleIOLocked()
            return Data()
        }
        if !fallbackMemory.isEmpty {
            if !gapNotices.isEmpty {
                let count = min(sliceBytes, gapNotices.count)
                let slice = Data(gapNotices.prefix(count))
                gapNotices.removeFirst(count)
                return slice
            }
            let count = min(sliceBytes, fallbackMemory.count)
            let slice = Data(fallbackMemory.prefix(count))
            fallbackMemory.removeFirst(count)
            if fallbackGapPending {
                fallbackGapPending = false
                // When the gap was appended to gapNotices, serve the slice as
                // usual; only a gap caused by an oversized single append has
                // no separate marker yet.
                if gapNoticesScheduled > 0 {
                    gapNoticesScheduled -= 1
                } else {
                    var gap = Data("[output gap: terminal spool unavailable, older bytes omitted]\n".utf8)
                    gap = Data(gap.prefix(min(max(count, sliceBytes), gap.count)))
                    return gap + slice
                }
            }
            return slice
        }
        closeAndRemoveSpillLocked()
        return Data()
    }

    private func spilledByteCountLocked() -> Int {
        readAhead.count + Int(writtenAbs - readAbs) + pendingWrites.count
    }

    private func hasSpoolWorkLocked() -> Bool {
        writtenAbs > readAbs || !pendingWrites.isEmpty
    }

    // MARK: - Serial background I/O

    private func scheduleIOLocked() {
        guard !ioQueueScheduled else { return }
        if let until = breakerUntil, until.timeIntervalSinceNow > 0 {
            if !retryScheduled {
                retryScheduled = true
                let delay = until.timeIntervalSinceNow
                ioQueue.asyncAfter(deadline: .now() + delay) { [weak self] in
                    guard let self else { return }
                    self.condition.lock()
                    self.retryScheduled = false
                    self.breakerUntil = nil
                    if self.ioQueueScheduled {
                        self.condition.unlock()
                        return
                    }
                    self.ioQueueScheduled = true
                    // Clear failure flags only for the delayed retry, never
                    // from the consumer path. Keep a read-only failure's
                    // fallback intact until the retry actually succeeds.
                    self.writeFailed = false
                    self.readFailed = false
                    self.condition.unlock()
                    self.drainIO()
                }
            }
            return
        }
        ioQueueScheduled = true
        ioQueue.async { [weak self] in self?.drainIO() }
    }

    /// One worker pass: flush pending writes in bounded chunks, prefetch from
    /// the ring while there is read-ahead room, then publish readiness. Disk
    /// calls happen only here. The condition is held per chunk so the main
    /// thread's memory copies can interleave.
    private func drainIO() {
        var readyToNotify = false
        while true {
            condition.lock()
            if let until = breakerUntil, until.timeIntervalSinceNow > 0 {
                ioQueueScheduled = false
                condition.unlock()
                scheduleRetryOnIOQueue()
                return
            }
            if !writeFailed, !pendingWrites.isEmpty {
                // Bound each lock hold to one small write (default 16 KiB) so
                // main-thread memory copies never wait on a large disk chunk.
                let chunkSize = min(diskLimit, max(4096, min(sliceBytes, 64 * 1024)))
                let n = min(chunkSize, pendingWrites.count)
                let chunk = Data(pendingWrites.prefix(n))
                do {
                    try ensureSpillFileLocked()
                    try writeRingLocked(chunk, at: writtenAbs)
                    pendingWrites.removeFirst(n)
                    writtenAbs += UInt64(n)
                    ioFailureStreak = 0
                    breakerUntil = nil
                } catch {
                    writeFailed = true
                    ioFailureStreak += 1
                    breakerUntil = Date().addingTimeInterval(retryDelay(seconds: ioFailureStreak))
                    readFailed = false
                    if !pendingWrites.isEmpty {
                        appendFallbackLocked(pendingWrites)
                        pendingWrites.removeAll(keepingCapacity: false)
                    }
                    readyToNotify = true
                }
            }
            let available = Int(writtenAbs - readAbs)
            let room = readAheadLimit - readAhead.count
            if available > 0, room > 0 {
                let n = min(available, room)
                do {
                    let data = try readRingLocked(count: n)
                    readAhead.append(data)
                    readAbs += UInt64(n)
                    readFailed = false
                    ioFailureStreak = 0
                    breakerUntil = nil
                    readyToNotify = true
                } catch {
                    readFailed = true
                    ioFailureStreak += 1
                    breakerUntil = Date().addingTimeInterval(retryDelay(seconds: ioFailureStreak))
                    readyToNotify = true
                }
            }
            let moreWrites = !writeFailed && !pendingWrites.isEmpty
            let moreReads = Int(writtenAbs - readAbs) > 0 && readAhead.count < readAheadLimit && !readFailed
            if !moreWrites && !moreReads {
                ioQueueScheduled = false
            }
            if pendingWrites.isEmpty && writtenAbs == readAbs && readAhead.isEmpty {
                closeAndRemoveSpillLocked()
            }
            condition.broadcast()
            condition.unlock()
            if !moreWrites && !moreReads {
                if writeFailed || readFailed {
                    scheduleRetryOnIOQueue()
                }
                if readyToNotify { notifyReady() }
                return
            }
        }
    }

    /// Must be called without `condition` held. Arms at most one delayed retry
    /// on the serial I/O queue; the consumer can drain ready fallback bytes
    /// meanwhile, and calling nextReadySlice cannot create another attempt.
    private func scheduleRetryOnIOQueue() {
        condition.lock()
        if retryScheduled {
            condition.unlock()
            return
        }
        retryScheduled = true
        let delay = max(0.02, breakerUntil?.timeIntervalSinceNow ?? 0.1)
        condition.unlock()
        ioQueue.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self else { return }
            self.condition.lock()
            self.retryScheduled = false
            if self.ioQueueScheduled {
                self.condition.unlock()
                return
            }
            self.breakerUntil = nil
            self.ioQueueScheduled = true
            self.writeFailed = false
            self.readFailed = false
            self.condition.unlock()
            self.drainIO()
        }
    }

    private func notifyReady() {
        condition.lock()
        let handler = onReady
        if notifyScheduled || handler == nil { condition.unlock(); return }
        notifyScheduled = true
        condition.unlock()
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.condition.lock()
            self.notifyScheduled = false
            let handler = self.onReady
            self.condition.unlock()
            handler?()
        }
    }

    private func ensureSpillFileLocked() throws {
        guard spillHandle == nil else { return }
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("minis-terminal-\(UUID().uuidString).spool")
        guard FileManager.default.createFile(atPath: url.path, contents: nil) else {
            throw CocoaError(.fileWriteUnknown)
        }
        do {
            spillHandle = try FileHandle(forUpdating: url)
            spillURL = url
            readAbs = 0
            writtenAbs = 0
        } catch {
            try? FileManager.default.removeItem(at: url)
            throw error
        }
    }

    /// Writes `data` into the ring at `start`, wrapping at `diskLimit`.
    private func writeRingLocked(_ data: Data, at start: UInt64) throws {
        guard let handle = spillHandle else { throw CocoaError(.fileWriteUnknown) }
        let capacity = UInt64(diskLimit)
        var offset = 0
        while offset < data.count {
            let position = (start + UInt64(offset)) % capacity
            let room = Int(capacity - position)
            let count = min(data.count - offset, room)
            try handle.seek(toOffset: position)
            try handle.write(contentsOf: data.subdata(in: offset..<(offset + count)))
            offset += count
        }
    }

    /// Reads up to `count` bytes starting at `readAbs`, wrapping at
    /// `diskLimit`. Offsets are advanced only after a complete read.
    private func readRingLocked(count: Int) throws -> Data {
        guard let handle = spillHandle else { throw CocoaError(.fileReadUnknown) }
        let capacity = UInt64(diskLimit)
        var out = Data()
        out.reserveCapacity(count)
        var offset = 0
        while offset < count {
            let position = (readAbs + UInt64(offset)) % capacity
            let room = Int(capacity - position)
            let want = min(count - offset, room)
            try handle.seek(toOffset: position)
            var got = 0
            while got < want {
                guard let chunk = try handle.read(upToCount: want - got), !chunk.isEmpty else {
                    throw CocoaError(.fileReadUnknown)
                }
                out.append(chunk)
                got += chunk.count
            }
            offset += got
        }
        return out
    }

    private func closeAndRemoveSpillLocked() {
        try? spillHandle?.close()
        spillHandle = nil
        if let spillURL { try? FileManager.default.removeItem(at: spillURL) }
        spillURL = nil
        readAbs = 0
        writtenAbs = 0
        spoolStarted = false
    }
}
