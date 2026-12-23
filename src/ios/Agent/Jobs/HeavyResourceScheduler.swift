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

/// FIFO staging for the terminal's main-queue output callback. Memory usage is
/// bounded by `memoryLimit`; later bytes spill to a private temporary file
/// until all earlier in-memory bytes have been consumed. Data is always treated
/// as opaque bytes so UTF-8, ANSI and terminal control sequences remain intact.
final class TerminalOutputStagingBuffer {
    private let lock = NSLock()
    private let memoryLimit: Int
    private let sliceBytes: Int
    private var memory = Data()
    private var spillURL: URL?
    private var spillHandle: FileHandle?
    private var spillReadOffset: UInt64 = 0
    private var spillWriteOffset: UInt64 = 0
    private var fallbackMemory = Data()
    private var readFailed = false

    init(memoryLimit: Int = 256 * 1024, sliceBytes: Int = 16 * 1024) {
        self.memoryLimit = max(1, memoryLimit)
        self.sliceBytes = max(1, sliceBytes)
    }

    deinit { closeAndRemoveSpill() }

    var bufferedByteCount: Int {
        lock.lock(); defer { lock.unlock() }
        return memory.count + Int(spillWriteOffset - spillReadOffset) + fallbackMemory.count
    }

    var residentByteCount: Int {
        lock.lock(); defer { lock.unlock() }
        return memory.count + fallbackMemory.count
    }

    var spilledByteCount: Int {
        lock.lock(); defer { lock.unlock() }
        return Int(spillWriteOffset - spillReadOffset)
    }

    var didLastReadFail: Bool {
        lock.lock(); defer { lock.unlock() }
        return readFailed
    }

    /// A spill I/O failure is reported to the caller. The failed bytes are
    /// retained in fallback memory rather than silently lost; this exceptional
    /// path can exceed the normal memory cap, which is safer than corrupting a
    /// terminal session. Successful spooling keeps resident memory at or below
    /// the configured cap; disk usage follows the unconsumed output backlog.
    @discardableResult
    func append(_ data: Data) -> Bool {
        guard !data.isEmpty else { return false }
        lock.lock(); defer { lock.unlock() }
        // Once fallback mode is entered after a spool I/O failure, keep later
        // bytes behind the failed tail instead of inserting them into the
        // spool ahead of it.
        if !fallbackMemory.isEmpty {
            fallbackMemory.append(data)
            return true
        }
        var offset = 0
        if spillHandle == nil, fallbackMemory.isEmpty, memory.count < memoryLimit {
            let count = min(data.count, memoryLimit - memory.count)
            memory.append(data.prefix(count))
            offset = count
        }
        guard offset < data.count else { return false }
        let tail = Data(data.dropFirst(offset))
        var written = 0
        do {
            try ensureSpillFile()
            guard let spillHandle else { throw CocoaError(.fileWriteUnknown) }
            try spillHandle.seekToEnd()
            while written < tail.count {
                let end = min(tail.count, written + sliceBytes)
                try spillHandle.write(contentsOf: tail.subdata(in: written..<end))
                spillWriteOffset += UInt64(end - written)
                written = end
            }
            return false
        } catch {
            fallbackMemory.append(contentsOf: tail.dropFirst(written))
            return true
        }
    }

    func nextSlice() -> Data {
        lock.lock(); defer { lock.unlock() }
        readFailed = false
        if !memory.isEmpty {
            let count = min(sliceBytes, memory.count)
            let slice = Data(memory.prefix(count))
            memory.removeFirst(count)
            return slice
        }
        if spillReadOffset < spillWriteOffset, let spillURL,
           let reader = try? FileHandle(forReadingFrom: spillURL) {
            defer { try? reader.close() }
            do {
                try reader.seek(toOffset: spillReadOffset)
                let count = min(UInt64(sliceBytes), spillWriteOffset - spillReadOffset)
                guard let slice = try reader.read(upToCount: Int(count)), !slice.isEmpty else {
                    // Keep offsets unchanged on read failure; the queue is not
                    // silently advanced and the caller can log/diagnose it.
                    readFailed = true
                    return Data()
                }
                spillReadOffset += UInt64(slice.count)
                if spillReadOffset == spillWriteOffset { closeAndRemoveSpill() }
                return slice
            } catch {
                readFailed = true
                return Data()
            }
        }
        if !fallbackMemory.isEmpty {
            let count = min(sliceBytes, fallbackMemory.count)
            let slice = Data(fallbackMemory.prefix(count))
            fallbackMemory.removeFirst(count)
            return slice
        }
        return Data()
    }

    private func ensureSpillFile() throws {
        guard spillHandle == nil else { return }
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("minis-terminal-\(UUID().uuidString).spool")
        guard FileManager.default.createFile(atPath: url.path, contents: nil) else {
            throw CocoaError(.fileWriteUnknown)
        }
        do {
            spillHandle = try FileHandle(forWritingTo: url)
            spillURL = url
            spillReadOffset = 0
            spillWriteOffset = 0
        } catch {
            try? FileManager.default.removeItem(at: url)
            throw error
        }
    }

    private func closeAndRemoveSpill() {
        try? spillHandle?.close()
        spillHandle = nil
        if let spillURL { try? FileManager.default.removeItem(at: spillURL) }
        spillURL = nil
        spillReadOffset = 0
        spillWriteOffset = 0
    }
}
