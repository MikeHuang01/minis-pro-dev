import Foundation
import SQLite3

/// One leased private database. `handle` is the presenter's current write
/// epoch; the durable lifecycle generation stays private to the service so a
/// committed Clear does not invalidate the root's pending cleanup ticket.
struct R20EphemeralLease: @unchecked Sendable {
    let handle: SessionHandle
    let rootURL: URL
    let store: ChatStore
    let createdAt: Date
    let expiresAt: Date
}

struct R20MessageCursor: Codable, Equatable, Sendable {
    let sortOrder: Int
    /// Exact stored REAL value, never a rounded display time. Two rows can
    /// share a sort order and millisecond; keyset pagination must retain both.
    let createdAt: Double
    let id: String

    init(sortOrder: Int, createdAt: Date, id: String) {
        self.sortOrder = sortOrder
        self.createdAt = createdAt.timeIntervalSince1970
        self.id = id
    }
}

struct R20MessagePageRequest: Equatable, Sendable {
    enum Direction: Equatable, Sendable {
        case older
        case newer
        case forward
    }
    var limit: Int
    var after: R20MessageCursor?
    var direction: Direction

    init(limit: Int = 40, after: R20MessageCursor? = nil, direction: Direction = .older) {
        self.limit = limit
        self.after = after
        self.direction = direction
    }
}

struct R20MessagePage: Equatable, Sendable {
    let messages: [RawMessage]
    let nextCursor: R20MessageCursor?
    let hasMore: Bool
}

/// Single-flight lifecycle and exclusive writer for private session roots.
/// Each root owns a separate directory and ChatStore/SQLite handle. Every
/// operation checks both the current write epoch and the durable absolute
/// deadline. No ordinary-store fallback exists.
actor R20EphemeralStore {
    static let shared = R20EphemeralStore(baseURL: R20StoragePaths.defaultEphemeralBase())

    nonisolated let baseURL: URL
    nonisolated let authority: EphemeralSessionAuthority
    private let now: @Sendable () -> Date

    private struct ActiveRoot {
        var lease: R20EphemeralLease
        var record: R20EphemeralRecord
        let lifecycleGeneration: UInt64
        var writeHandle: SessionHandle
        var activeOperations: Int = 0
        var closing = false
        var closeWaiters: [CheckedContinuation<Void, Never>] = []
        var committedRunGeneration: UInt64 = 0
        var interruptedRun = false
    }

    private var active: [String: ActiveRoot] = [:]
    private var creating: [String: Task<R20EphemeralLease, Error>] = [:]
    /// Only a process-local optimization. The durable pending file is checked
    /// before access and sweep discovers pending work across launches.
    private var closedRootIDs = Set<String>()
    private var pendingFinalization: [String: R20CleanupEntry] = [:]
    private var purgedLifecycleGenerations: [String: UInt64] = [:]
    private var retiredWriteGenerations: [String: UInt64] = [:]
    private var provisionalWriteHandle: SessionHandle?
    // NOTE: one process-wide manager may serve several independent VM
    // connections. Never require their VM-local generation registry values to
    // be identical across those connections; only this root's durable epoch
    // and explicit write handles fence storage.

    init(
        baseURL: URL,
        now: @escaping @Sendable () -> Date = { Date() },
        hooks: R20StorageHooks = R20StorageHooks()
    ) {
        self.baseURL = baseURL.standardizedFileURL
        self.now = now
        self.authority = EphemeralSessionAuthority(baseURL: baseURL, now: now, hooks: hooks)
    }

    // MARK: - Creation and lease installation

    /// Coalesces simultaneous callers for the same id into one task/connection.
    /// A lease is published only after its private root is validated, SQLite is
    /// protected/opened, the root row and deadline are committed, and the VM's
    /// generation registry agrees with the private record.
    func ensureSession(
        requestedID: String? = nil,
        durationSeconds: TimeInterval,
        at suppliedNow: Date? = nil
    ) async throws -> R20EphemeralLease {
        let time = suppliedNow ?? now()
        let id = requestedID ?? UUID().uuidString
        guard R20StoragePaths.canonicalID(id) != nil else {
            throw R20StorageError.invalidArgument("requested root id must be a canonical UUID")
        }
        if let existingTask = creating[id] { return try await existingTask.value }
        if let root = active[id] {
            guard !root.closing else {
                throw R20StorageError.sessionClosed
            }
            _ = try await authorize(root.writeHandle, at: time)
            guard let refreshed = active[id], !refreshed.closing else { throw R20StorageError.sessionClosed }
            return refreshed.lease
        }
        if closedRootIDs.contains(id) || pendingFinalization[id] != nil { throw R20StorageError.sessionClosed }
        let task = Task<R20EphemeralLease, Error> {
            try await self.createAndInstallLease(requestedID: id, durationSeconds: durationSeconds, at: time)
        }
        creating[id] = task
        defer { creating[id] = nil }
        return try await task.value
    }

    /// Reopen only an existing indexed root; a stale sidebar UUID cannot
    /// create an empty replacement or reset its deadline.
    func reopenSession(id: String, at suppliedNow: Date? = nil) async throws -> R20EphemeralLease {
        guard R20StoragePaths.canonicalID(id) != nil else { throw R20StorageError.notFound }
        let time = suppliedNow ?? now()
        if let task = creating[id] { return try await task.value }
        if let root = active[id] {
            guard !root.closing else { throw R20StorageError.sessionClosed }
            if root.record.state == .running {
                return R20EphemeralLease(handle: root.writeHandle, rootURL: root.lease.rootURL,
                                         store: root.lease.store, createdAt: root.lease.createdAt,
                                         expiresAt: root.lease.expiresAt)
            }
            return try await authorize(root.writeHandle, at: time)
        }
        guard !closedRootIDs.contains(id), pendingFinalization[id] == nil else { throw R20StorageError.sessionClosed }
        let task = Task<R20EphemeralLease, Error> {
            let records = try await authority.activeRecords(at: time)
            guard let record = records.first(where: { $0.rootID == id }) else { throw R20StorageError.notFound }
            let handle = SessionHandle(domain: .ephemeral, id: id, generation: record.generation)
            let root = try await authority.authorize(handle, at: time)
            return try await installLease(root, id: id, at: time)
        }
        creating[id] = task
        defer { creating[id] = nil }
        return try await task.value
    }

    private func createAndInstallLease(requestedID id: String, durationSeconds: TimeInterval, at time: Date) async throws -> R20EphemeralLease {
        let rootLease = try await authority.prepareNewSession(requestedID: id, durationSeconds: durationSeconds, at: time)
        return try await installLease(rootLease, id: id, at: time)
    }

    private func installLease(_ rootLease: R20EphemeralRootLease, id: String, at time: Date) async throws -> R20EphemeralLease {
        let lifecycleGeneration = rootLease.handle.generation
        let lifecycleHandle = rootLease.handle
        let store = await ChatStore.ephemeral(baseURL: rootLease.rootURL, handle: lifecycleHandle)
        do {
            let session: ChatSession
            if rootLease.isNew {
                let initial = try await authority.record(for: lifecycleHandle, at: time)
                guard let deadline = initial.expiresAt else { throw R20StorageError.expired }
                session = try await store.createSessionChecked(
                    modelId: "", title: nil, source: nil,
                    parentSessionId: nil, parentToolUseId: nil,
                    memoryEnabled: true, fixedID: id, privateExpiresAt: deadline
                )
            } else if let existing = try await store.getSessionChecked(id: id) {
                session = existing
            } else {
                throw R20StorageError.notFound
            }
            guard session.id == id else { throw R20StorageError.database("private session identity mismatch") }
            guard let record = try? await authority.record(for: lifecycleHandle, at: time),
                  let deadline = record.expiresAt, time < deadline else { throw R20StorageError.expired }
            guard record.writeGeneration > 0 else { throw R20StorageError.generationStale }
            // A persisted root reopened after relaunch may carry a higher write
            // epoch than the fresh process registry. Align the fresh registry
            // upward to the durable epoch. If the same process advanced its
            // registry after an interrupted Clear, commit that new epoch
            // upward here so the root remains usable; old callbacks stay dead.
            var registry = SessionGenerationStore.shared.current(domain: .ephemeral, id: id).generation
            var alignedRecord = record
            while registry < record.writeGeneration {
                let advanced = SessionGenerationStore.shared.advance(domain: .ephemeral, id: id).generation
                guard advanced > registry else { throw R20StorageError.generationStale }
                registry = advanced
            }
            if registry > record.writeGeneration {
                alignedRecord = try await authority.syncWriteGeneration(registry, for: lifecycleHandle)
            }
            let writeHandle = SessionHandle(domain: .ephemeral, id: id, generation: registry)
            if rootLease.isNew {
                // createSessionChecked already duplicated the durable deadline.
            } else {
                try await store.setPrivateDeadline(deadline, for: writeHandle)
            }
            let lease = R20EphemeralLease(handle: writeHandle, rootURL: rootLease.rootURL, store: store, createdAt: time, expiresAt: deadline)
            guard closedRootIDs.isEmpty || !closedRootIDs.contains(id) else { throw R20StorageError.sessionClosed }
            var reopened = ActiveRoot(lease: lease, record: alignedRecord, lifecycleGeneration: lifecycleGeneration, writeHandle: writeHandle)
            if alignedRecord.state == .running {
                // The active map is process-local. Reopening an interrupted
                // running root must seed the committed run epoch from the
                // durable record so the recovery path can settle it exactly
                // once; a fresh run still replaces it only via beginTurn.
                reopened.committedRunGeneration = alignedRecord.runGeneration
                reopened.interruptedRun = !rootLease.isNew
            }
            active[id] = reopened
            return lease
        } catch {
            await store.closeDatabase()
            // A transient read/open error must not schedule existing history
            // for deletion. Failed initialization of a new root still does.
            guard rootLease.isNew else { throw error }
            _ = try? await authority.beginClosing(handle: lifecycleHandle, reason: .creationFailed, at: time)
            if let ticket = (try? await authority.pendingCleanup())?.first(where: { $0.rootID == id && $0.generation == lifecycleGeneration }) {
                pendingFinalization[id] = ticket
            }
            closedRootIDs.insert(id)
            throw error
        }
    }

    // MARK: - Authorization and generation barriers

    /// Returns a lease only for the exact root incarnation and current write
    /// epoch, before the absolute deadline. An expired handle is denied before
    /// cleanup is attempted. Durable write-generation lag is not bypassed here:
    /// only `withStore` may settle an epoch already committed by its body.
    func authorize(_ handle: SessionHandle, at suppliedNow: Date? = nil) async throws -> R20EphemeralLease {
        guard handle.domain == .ephemeral else { throw R20StorageError.invalidArgument("wrong domain for private store") }
        let time = suppliedNow ?? now()
        guard var root = active[handle.id], !root.closing else {
            if closedRootIDs.contains(handle.id) || pendingFinalization[handle.id] != nil { throw R20StorageError.sessionClosed }
            if let retired = retiredWriteGenerations[handle.id], retired >= handle.generation { throw R20StorageError.generationStale }
            if let purged = purgedLifecycleGenerations[handle.id], purged >= handle.generation { throw R20StorageError.generationStale }
            throw R20StorageError.notFound
        }
        guard handle == root.writeHandle, provisionalWriteHandle != handle else { throw R20StorageError.generationStale }
        let lifecycleHandle = SessionHandle(domain: .ephemeral, id: handle.id, generation: root.lifecycleGeneration)
        guard SessionGenerationStore.shared.isCurrent(root.writeHandle) else { throw R20StorageError.generationStale }
        if let deadline = root.record.expiresAt, time >= deadline {
            try await requestDeletionInternal(rootID: handle.id, lifecycleGeneration: root.lifecycleGeneration, reason: .expired, at: time, handleError: true)
            throw R20StorageError.expired
        }
        do {
            // Re-check after every suspension. The VM-local registry is not
            // used for storage reads because two independent VMs can hold
            // separate copies of a root; their explicit handles, the durable
            // deadline and the actor's write fence are authoritative here.
            guard let after = active[handle.id], !after.closing,
                  after.lifecycleGeneration == root.lifecycleGeneration,
                  after.writeHandle == root.writeHandle,
                  !(after.record.expiresAt.map { time >= $0 } ?? false) else {
                throw R20StorageError.sessionClosed
            }
            root = after
            return root.lease
        } catch let error as R20StorageError {
            if error == .expired {
                try? await requestDeletionInternal(rootID: handle.id, lifecycleGeneration: root.lifecycleGeneration, reason: .expired, at: time, handleError: false)
            }
            throw error
        } catch {
            throw R20StorageError.io("private deadline authority unavailable")
        }
    }

    /// Closure state for the VM presentation guard. It never opens or grants
    /// access. A committed Clear moves the presenter epoch and retires older
    /// callbacks while keeping the same root's cleanup logic usable.
    func isRetiredForR20(_ handle: SessionHandle) -> Bool {
        if handle.domain != .ephemeral { return false }
        if closedRootIDs.contains(handle.id) || pendingFinalization[handle.id] != nil { return true }
        if let retired = retiredWriteGenerations[handle.id], retired >= handle.generation { return true }
        if let root = active[handle.id] {
            let isLifecycleRetired = root.lifecycleGeneration != handle.generation
            let isOlderWrite = root.writeHandle.generation != handle.generation
            return root.closing || isOlderWrite && !isLifecycleRetired
                || isLifecycleRetired && isOlderWrite
        }
        if let purged = purgedLifecycleGenerations[handle.id], purged >= handle.generation { return true }
        return false
    }

    /// Authoritative private lifecycle record for a live write handle. Used
    /// after a relaunch to restore the UI's deadline and memory preference and
    /// to settle any run that died with the previous process.
    func lifecycleRecord(for handle: SessionHandle, at suppliedNow: Date? = nil) async throws -> R20EphemeralRecord {
        _ = try await authorize(handle, at: suppliedNow)
        guard let root = active[handle.id], root.writeHandle == handle, !root.closing else {
            throw R20StorageError.sessionClosed
        }
        return root.record
    }

    /// Recover only a run loaded from disk, not one owned by another live VM.
    /// Reuse the original deadline rather than giving a crashed run more time.
    func recoverInterruptedTurn(for handle: SessionHandle, at time: Date) async throws -> R20EphemeralRecord {
        let record = try await lifecycleRecord(for: handle, at: time)
        guard record.state == .running, let root = active[handle.id], root.interruptedRun,
              let deadline = record.expiresAt else { return record }
        var recovered = record
        recovered.state = .idle
        recovered.idleSince = record.lastActivityAt
        recovered.expiresAt = deadline
        recovered.updatedAt = time
        let lifecycle = SessionHandle(domain: .ephemeral, id: handle.id, generation: root.lifecycleGeneration)
        let stored = try await authority.persistInterruptedRecovery(recovered, for: lifecycle, at: time)
        try await withStore(for: handle, at: time) { store, _ in
            try await store.setPrivateDeadline(deadline, for: handle)
            return true
        }
        guard var current = active[handle.id], current.writeHandle == handle,
              current.lifecycleGeneration == root.lifecycleGeneration,
              current.interruptedRun, !current.closing else {
            throw R20StorageError.sessionClosed
        }
        current.record = stored
        current.interruptedRun = false
        current.lease = R20EphemeralLease(handle: current.writeHandle, rootURL: current.lease.rootURL,
                                          store: current.lease.store, createdAt: current.lease.createdAt, expiresAt: deadline)
        // Re-read after the async SQLite write and mutate only this root's
        // lifecycle fields. Never write back a pre-await snapshot that could
        // clear concurrent closing state or lose the active-operation count.
        active[handle.id] = current
        return stored
    }

    func leasedStore(for handle: SessionHandle, at suppliedNow: Date? = nil) async throws -> ChatStore {
        try await authorize(handle, at: suppliedNow).store
    }

    /// Serialized critical section: deletion cannot reclaim files or close the
    /// database while the body is in flight. A new, registry-current write
    /// epoch may be proposed for a private Clear; it is promoted durably only
    /// after the body succeeds and its SQLite generation fence committed.
    func withStore<T: Sendable>(
        for handle: SessionHandle,
        at suppliedNow: Date? = nil,
        _ body: @Sendable (ChatStore, R20EphemeralLease) async throws -> T
    ) async throws -> T {
        let time = suppliedNow ?? now()
        let root = try await authorizeForClearOrCurrent(handle, at: time)
        let previousProvisional = provisionalWriteHandle
        if handle != root.writeHandle { provisionalWriteHandle = handle }
        active[handle.id]?.activeOperations += 1
        defer {
            provisionalWriteHandle = previousProvisional
            if var current = active[handle.id], current.lifecycleGeneration == root.lifecycleGeneration {
                current.activeOperations -= 1
                if current.closing && current.activeOperations == 0 {
                    let waiters = current.closeWaiters
                    current.closeWaiters.removeAll()
                    for waiter in waiters { waiter.resume() }
                }
                // Always publish the decremented counter. A non-closing root has
                // no waiter to wake, but losing this write-back leaks the count
                // and makes a later expiry wait forever for an operation that
                // already finished.
                active[handle.id] = current
            }
        }
        let isProvisional = handle != root.writeHandle
        do {
            let result = try await body(root.lease.store, root.lease)
            if isProvisional, root.record.state != .running {
                // The successor epoch becomes current even when Clear's SQLite
                // transaction failed: old callbacks stay invalidated while a
                // retry can use the same current write handle and the original
                // transcript remains intact. Only an already-committed fence
                // is mirrored here, or the registry-current proposed epoch.
                _ = try await reconcileWriteEpoch(for: handle, rootID: handle.id, lifecycleGeneration: root.lifecycleGeneration, store: root.lease.store)
            }
            return result
        } catch {
            if isProvisional, root.record.state != .running,
               active[handle.id]?.lifecycleGeneration == root.lifecycleGeneration,
               !(active[handle.id]?.closing ?? true) {
                _ = try? await reconcileWriteEpoch(for: handle, rootID: handle.id, lifecycleGeneration: root.lifecycleGeneration, store: root.lease.store)
            }
            throw error
        }
    }

    /// Preflight for a serialized critical section. The exact current epoch is
    /// the normal path. A one-shot provisional successor is allowed only for
    /// the registry-current write handle advanced by Clear. `authorize` rejects
    /// that successor until a durable SQLite fence commits and is reconciled.
    private func authorizeForClearOrCurrent(_ handle: SessionHandle, at time: Date) async throws -> ActiveRoot {
        guard handle.domain == .ephemeral else { throw R20StorageError.invalidArgument("wrong domain for private store") }
        guard let root = active[handle.id], !root.closing else { throw R20StorageError.sessionClosed }
        if handle == root.writeHandle {
            _ = try await authorize(handle, at: time)
            guard let after = active[handle.id], after.lifecycleGeneration == root.lifecycleGeneration, after.writeHandle == handle, !after.closing else {
                throw R20StorageError.sessionClosed
            }
            return after
        }
        // A provisional successor must be strictly newer, registry-current,
        // and for the still-live root. It cannot authorize any method other
        // than withStore; the store still requires its own SQLite fence before
        // its Clear commits. Normal appends reject this pending successor.
        guard root.record.state != .running,
              handle.generation > root.writeHandle.generation,
              SessionGenerationStore.shared.isCurrent(handle),
              handle.id == root.writeHandle.id else { throw R20StorageError.generationStale }
        guard let deadline = root.record.expiresAt, time < deadline else {
            _ = try? await requestDeletionInternal(rootID: handle.id, lifecycleGeneration: root.lifecycleGeneration, reason: .expired, at: time, handleError: false)
            throw R20StorageError.expired
        }
        let lifecycle = SessionHandle(domain: .ephemeral, id: handle.id, generation: root.lifecycleGeneration)
        let current = try await authority.record(for: lifecycle, at: time)
        guard current.phase == .active, current.generation == root.lifecycleGeneration,
              let after = active[handle.id], after.lifecycleGeneration == root.lifecycleGeneration,
              after.writeHandle == root.writeHandle, !after.closing else {
            throw R20StorageError.sessionClosed
        }
        return after
    }

    /// Post-body durable fence reconciliation. A boolean false means the body
    /// did not commit the successor clear; the old epoch remains current.
    private func reconcileWriteEpoch(for proposed: SessionHandle, rootID: String, lifecycleGeneration: UInt64, store: ChatStore) async throws -> Bool {
        let committed = await store.committedPrivateWriteGeneration(sessionId: rootID)
        guard let root = active[rootID], root.lifecycleGeneration == lifecycleGeneration else {
            return false
        }
        // Even when SQLite rolled back its fence, the presenter registry has
        // retired the old callback epoch. Promote only that exact registry-
        // current successor, never an arbitrary stale generation. SQLite's
        // old rows stay intact when the clear failed; a retry uses the new
        // epoch and commits its own SQLite fence.
        let nextGeneration = max(committed ?? 0, proposed.generation)
        if nextGeneration == root.writeHandle.generation { return true }
        guard nextGeneration > root.record.writeGeneration,
              root.record.state != .running,
              committed ?? 0 <= proposed.generation,
              SessionGenerationStore.shared.isCurrent(SessionHandle(domain: .ephemeral, id: rootID, generation: nextGeneration)) else {
            throw R20StorageError.generationStale
        }
        let lifecycle = SessionHandle(domain: .ephemeral, id: rootID, generation: lifecycleGeneration)
        let updated = try await authority.syncWriteGeneration(nextGeneration, for: lifecycle)
        guard var after = active[rootID], after.lifecycleGeneration == lifecycleGeneration, !after.closing else {
            throw R20StorageError.sessionClosed
        }
        let newHandle = SessionHandle(domain: .ephemeral, id: rootID, generation: nextGeneration)
        after.record = updated
        after.writeHandle = newHandle
        after.lease = R20EphemeralLease(handle: after.lease.handle, rootURL: after.lease.rootURL, store: after.lease.store, createdAt: after.lease.createdAt, expiresAt: updated.expiresAt ?? after.lease.expiresAt)
        retiredWriteGenerations[rootID] = max(retiredWriteGenerations[rootID] ?? 0, root.writeHandle.generation)
        active[rootID] = after
        return true
    }

    /// Runs a read on an independent read-only SQLite connection. Cancellation
    /// interrupts progress steps without blocking the main actor's writer.
    func readSnapshot<T: Sendable>(
        for handle: SessionHandle,
        at suppliedNow: Date? = nil,
        _ body: @escaping @Sendable (R20ReadOnlyDatabase, R20EphemeralLease) throws -> T
    ) async throws -> T {
        let lease = try await authorize(handle, at: suppliedNow)
        return try await withCancellableRead(for: handle, at: suppliedNow) { reader in
            try body(reader, lease)
        }
    }

    private func withCancellableRead<T: Sendable>(
        for handle: SessionHandle,
        at suppliedNow: Date?,
        _ body: @escaping @Sendable (R20ReadOnlyDatabase) throws -> T
    ) async throws -> T {
        guard let root = active[handle.id], root.writeHandle == handle, !root.closing,
              root.record.expiresAt.map({ (suppliedNow ?? now()) < $0 }) ?? false else { throw R20StorageError.expired }
        let reader = try R20ReadOnlyDatabase(fileURL: root.lease.rootURL.appendingPathComponent("minis.db"))
        active[handle.id]?.activeOperations += 1
        defer {
            if var current = active[handle.id], current.lifecycleGeneration == root.lifecycleGeneration {
                current.activeOperations -= 1
                if current.closing && current.activeOperations == 0 {
                    let waiters = current.closeWaiters
                    current.closeWaiters.removeAll()
                    for waiter in waiters { waiter.resume() }
                }
                // Publish every decrement, closing or not; otherwise a finished
                // read leaves activeOperations at one and expiry/finalization
                // blocks on closeWaiters that nothing will ever resume.
                active[handle.id] = current
            }
        }
        let task = Task.detached(priority: .userInitiated) { () throws -> T in
            defer { reader.close() }
            return try body(reader)
        }
        let cancellation = Task<Void, Never> {
            while !Task.isCancelled {
                do { try await Task.sleep(nanoseconds: 10_000_000) } catch { break }
                if Task.isCancelled {
                    reader.cancel()
                    break
                }
            }
        }
        return try await withTaskCancellationHandler {
            defer { cancellation.cancel() }
            return try await task.value
        } onCancel: {
            reader.cancel()
            task.cancel()
        }
    }

    // MARK: - Private content and bounded pages

    /// Appends one message for an exact private write handle. When a run
    /// generation is supplied, it must equal the active committed turn; a late
    /// packet from an earlier turn is rejected without entering SQLite.
    @discardableResult
    func append(_ message: RawMessage, for handle: SessionHandle, runGeneration: UInt64? = nil, at suppliedNow: Date? = nil) async throws -> Bool {
        let time = suppliedNow ?? now()
        return try await withStore(for: handle, at: time) { store, lease in
            guard message.sessionId == handle.id else { throw R20StorageError.invalidArgument("message belongs to another session") }
            guard let root = await self.active[handle.id], root.writeHandle == lease.handle, !root.closing else { throw R20StorageError.sessionClosed }
            if let runGeneration {
                guard runGeneration > 0, runGeneration == root.committedRunGeneration,
                      root.record.state == .running else { throw R20StorageError.generationStale }
            } else {
                guard root.record.state == .draft || root.record.state == .idle || root.record.state == .running else {
                    throw R20StorageError.sessionClosed
                }
            }
            return try await store.appendMessageChecked(message, expectedHandle: handle, at: time)
        }
    }

    func loadMessages(for handle: SessionHandle, page: R20MessagePageRequest, at suppliedNow: Date? = nil) async throws -> R20MessagePage {
        guard page.limit > 0, page.limit <= 500 else { throw R20StorageError.invalidArgument("page limit must be 1...500") }
        let lease = try await authorize(handle, at: suppliedNow)
        return try await withCancellableRead(for: lease.handle, at: suppliedNow) { reader in
            try reader.messagePage(sessionId: lease.handle.id, request: page)
        }
    }

    func session(for handle: SessionHandle, at suppliedNow: Date? = nil) async throws -> ChatSession? {
        try await withStore(for: handle, at: suppliedNow) { store, _ in
            try await store.getSessionChecked(id: handle.id)
        }
    }

    func activeLeases(at suppliedNow: Date? = nil) async -> [R20EphemeralLease] {
        let time = suppliedNow ?? now()
        return active.values.compactMap { root in
            guard !root.closing, root.record.expiresAt.map({ time < $0 }) ?? false else { return nil }
            return root.lease
        }.sorted { ($0.createdAt, $0.handle.id) > ($1.createdAt, $1.handle.id) }
    }

    /// Content-free lifecycle metadata for the private sidebar entries. Never
    /// includes message text, title, model binding, uploads or paths.
    func activeSessionMetadata(at suppliedNow: Date? = nil) async -> [R20EphemeralRecord] {
        (try? await authority.sidebarRecords(at: suppliedNow)) ?? []
    }

    // MARK: - Turn and deadline state machine

    /// Advances a turn's absolute deadline. A running turn may settle later;
    /// a draft's first-send period may move; an idle conversation can only use
    /// the absolute value to shorten its expiry. Extension while idle must pass
    /// through `changeDuration(seconds:)`, anchored at its original idleSince.
    @discardableResult
    func updateExpiresAt(_ deadline: Date, for handle: SessionHandle, at suppliedNow: Date? = nil) async throws -> R20EphemeralRecord {
        let time = suppliedNow ?? now()
        let lease = try await authorize(handle, at: time)
        guard time < deadline else {
            try await requestDeletion(handle, reason: .expired, at: time)
            throw R20StorageError.expired
        }
        guard let root = active[handle.id], root.writeHandle == lease.handle, !root.closing,
              root.record.phase == .active, root.record.state == .draft || root.record.state == .running || root.record.state == .idle else {
            throw R20StorageError.sessionClosed
        }
        if root.record.state == .idle, let existing = root.record.expiresAt, deadline > existing {
            throw R20StorageError.invalidArgument("idle extension must use changeDuration anchored at idleSince")
        }
        let lifecycle = SessionHandle(domain: .ephemeral, id: handle.id, generation: root.lifecycleGeneration)
        let updated = try await authority.setExpiresAt(deadline, for: lifecycle, at: time)
        guard var after = active[handle.id], after.lifecycleGeneration == root.lifecycleGeneration, !after.closing else {
            throw R20StorageError.sessionClosed
        }
        do {
            try await after.lease.store.setPrivateDeadline(deadline, for: handle)
        } catch {
            active[handle.id]?.closing = true
            await after.lease.store.closeDatabase()
            throw error
        }
        guard var currentRoot = active[handle.id], currentRoot.lifecycleGeneration == root.lifecycleGeneration, !currentRoot.closing else {
            throw R20StorageError.sessionClosed
        }
        currentRoot.record = updated
        currentRoot.lease = R20EphemeralLease(handle: currentRoot.lease.handle, rootURL: currentRoot.lease.rootURL, store: currentRoot.lease.store, createdAt: currentRoot.lease.createdAt, expiresAt: deadline)
        active[handle.id] = currentRoot
        return updated
    }

    /// Opens a durable run epoch for a live private root. `runGeneration` must
    /// be supplied to `append` and `settleTurn`; only the matching terminal can
    /// enter idle and start the full post-turn grace deadline.
    @discardableResult
    func beginTurn(for handle: SessionHandle, at suppliedNow: Date? = nil) async throws -> R20EphemeralRecord {
        let time = suppliedNow ?? now()
        guard let root = try? await authorize(handle, at: time), root.handle == handle else { throw R20StorageError.generationStale }
        guard let lifecycleGeneration = active[handle.id]?.lifecycleGeneration else { throw R20StorageError.sessionClosed }
        let lifecycle = SessionHandle(domain: .ephemeral, id: handle.id, generation: lifecycleGeneration)
        let updated = try await authority.beginTurn(lifecycle, at: time)
        guard var after = active[handle.id], after.writeHandle == handle, !after.closing else { throw R20StorageError.sessionClosed }
        after.record = updated
        after.committedRunGeneration = updated.runGeneration
        after.interruptedRun = false
        active[handle.id] = after
        return updated
    }

    /// Called once at a committed terminal. Repeating the exact matching idle
    /// settle is a no-op. Any stale run generation or second lifecycle change
    /// is rejected without extending grace.
    @discardableResult
    func settleTurn(for handle: SessionHandle, runGeneration: UInt64, at suppliedNow: Date? = nil) async throws -> R20EphemeralRecord {
        let time = suppliedNow ?? now()
        guard let root = try? await authorize(handle, at: time), root.handle == handle else { throw R20StorageError.generationStale }
        guard let lifecycleGeneration = active[handle.id]?.lifecycleGeneration else { throw R20StorageError.sessionClosed }
        let lifecycle = SessionHandle(domain: .ephemeral, id: handle.id, generation: lifecycleGeneration)
        if let current = active[handle.id], !current.closing, current.record.state == .idle,
           current.record.runGeneration == runGeneration, current.committedRunGeneration == runGeneration {
            return current.record
        }
        let updated = try await authority.settleTurn(lifecycle, runGeneration: runGeneration, at: time)
        guard let live = active[handle.id], live.writeHandle == handle, !live.closing,
              live.committedRunGeneration == runGeneration, let deadline = updated.expiresAt else {
            throw R20StorageError.generationStale
        }
        // An acknowledged idle deadline must also be the one SQLite checks
        // in the next append. Otherwise the next turn loses the new grace.
        try await live.lease.store.setPrivateDeadline(deadline, for: handle)
        guard var after = active[handle.id], after.writeHandle == handle, !after.closing,
              after.committedRunGeneration == runGeneration else { throw R20StorageError.generationStale }
        after.record = updated
        after.lease = R20EphemeralLease(handle: handle, rootURL: live.lease.rootURL, store: live.lease.store,
                                       createdAt: live.lease.createdAt, expiresAt: deadline)
        after.interruptedRun = false
        active[handle.id] = after
        return updated
    }

    /// Changes an idle/draft duration anchored at existing idleSince. Running
    /// turns use updateExpiresAt with their terminal deadline, never this API.
    @discardableResult
    func changeDuration(seconds: TimeInterval, for handle: SessionHandle, at suppliedNow: Date? = nil) async throws -> R20EphemeralRecord {
        let time = suppliedNow ?? now()
        let lease = try await authorize(handle, at: time)
        guard let root = active[handle.id], root.writeHandle == lease.handle, !root.closing,
              root.record.state == .draft || root.record.state == .idle else { throw R20StorageError.sessionClosed }
        let lifecycle = SessionHandle(domain: .ephemeral, id: handle.id, generation: root.lifecycleGeneration)
        let updated = try await authority.changeIdleDuration(lifecycle, seconds: seconds, at: time)
        guard var after = active[handle.id], after.lifecycleGeneration == root.lifecycleGeneration, !after.closing, let deadline = updated.expiresAt else {
            throw R20StorageError.sessionClosed
        }
        do {
            try await after.lease.store.setPrivateDeadline(deadline, for: handle)
        } catch {
            active[handle.id]?.closing = true
            await after.lease.store.closeDatabase()
            throw error
        }
        guard var currentRoot = active[handle.id], currentRoot.lifecycleGeneration == root.lifecycleGeneration, !currentRoot.closing else {
            throw R20StorageError.sessionClosed
        }
        currentRoot.record = updated
        currentRoot.lease = R20EphemeralLease(handle: currentRoot.writeHandle, rootURL: currentRoot.lease.rootURL, store: currentRoot.lease.store, createdAt: currentRoot.lease.createdAt, expiresAt: deadline)
        active[handle.id] = currentRoot
        return updated
    }

    // MARK: - Fencing, closing and reclamation

    /// Fences the captured handle synchronously, waits for in-flight critical
    /// sections to end, closes SQLite, and reclaims only this root's verified
    /// directory. Retrying a failed/complete deletion is idempotent for the
    /// same root; a stale handle cannot delete a newly created incarnation.
    @discardableResult
    func requestDeletion(_ handle: SessionHandle, reason: R20CleanupReason = .deleted, at suppliedNow: Date? = nil) async throws -> R20CleanupEntry {
        guard handle.domain == .ephemeral else { throw R20StorageError.invalidArgument("wrong domain for private store") }
        let time = suppliedNow ?? now()
        if let root = active[handle.id] {
            guard !root.closing else { throw R20StorageError.sessionClosed }
            guard handle == root.writeHandle else { throw R20StorageError.generationStale }
            return try await requestDeletionInternal(rootID: handle.id, lifecycleGeneration: root.lifecycleGeneration, reason: reason, at: time, handleError: true)
        }
        if let retired = retiredWriteGenerations[handle.id], retired >= handle.generation {
            var ticket = pendingFinalization[handle.id]
            if ticket == nil {
                ticket = (try? await authority.pendingCleanup())?.first(where: { $0.rootID == handle.id })
            }
            if let ticket { return ticket }
        }
        if let ticket = pendingFinalization[handle.id], ticket.generation == handle.generation || ticket.generation == handle.generation - 1 {
            return ticket
        }
        if purgedLifecycleGenerations[handle.id].map({ $0 >= handle.generation }) == true {
            return R20CleanupEntry(rootID: handle.id, generation: handle.generation, reason: reason, enqueuedAt: time)
        }
        throw R20StorageError.generationStale
    }

    @discardableResult
    private func requestDeletionInternal(rootID: String, lifecycleGeneration: UInt64, reason: R20CleanupReason, at time: Date, handleError: Bool) async throws -> R20CleanupEntry {
        guard var root = active[rootID], root.lifecycleGeneration == lifecycleGeneration else {
            if let ticket = pendingFinalization[rootID], ticket.generation == lifecycleGeneration { return ticket }
            if active[rootID] != nil { throw R20StorageError.generationStale }
            return R20CleanupEntry(rootID: rootID, generation: lifecycleGeneration, reason: reason, enqueuedAt: time)
        }
        let lifecycleHandle = SessionHandle(domain: .ephemeral, id: rootID, generation: lifecycleGeneration)
        let writeHandle = root.writeHandle
        // Fence before any await. New withStore requests are now rejected.
        root.closing = true
        active[rootID] = root
        let ticket: R20CleanupEntry
        do {
            ticket = try await authority.beginClosing(handle: lifecycleHandle, reason: reason, at: time)
            pendingFinalization[rootID] = ticket
        } catch {
            closedRootIDs.insert(rootID)
            if active[rootID]?.activeOperations == 0 {
                await closeAndDiscard(rootID: rootID, lifecycleGeneration: lifecycleGeneration)
            }
            if handleError { throw error }
            return R20CleanupEntry(rootID: rootID, generation: lifecycleGeneration, reason: reason, enqueuedAt: time)
        }
        if active[rootID]?.activeOperations ?? 0 > 0 {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                active[rootID]?.closeWaiters.append(continuation)
            }
        }
        await closeAndDiscard(rootID: rootID, lifecycleGeneration: lifecycleGeneration)
        do {
            try await authority.finalizeCleanup(ticket, at: time)
            if active[rootID]?.lifecycleGeneration == lifecycleGeneration { active[rootID] = nil }
            pendingFinalization[rootID] = nil
            closedRootIDs.remove(rootID)
            purgedLifecycleGenerations[rootID] = max(purgedLifecycleGenerations[rootID] ?? 0, lifecycleGeneration)
            retiredWriteGenerations[rootID] = max(retiredWriteGenerations[rootID] ?? 0, writeHandle.generation)
            if handleError { pendingFinalization.removeValue(forKey: rootID) }
        } catch {
            closedRootIDs.insert(rootID)
            if handleError { throw error }
        }
        return ticket
    }

    private func closeAndDiscard(rootID: String, lifecycleGeneration: UInt64) async {
        guard let root = active[rootID], root.lifecycleGeneration == lifecycleGeneration, root.activeOperations == 0 else { return }
        await root.lease.store.closeDatabase()
        // Keep the closed, fenced root until the durable pending file and
        // directory are both reclaimed. A later pass can retry idempotently.
    }

    /// Detects deadlines before returning control and reclaims every private
    /// pending root. Only the private roots directory and its content-free
    /// index are inspected; ordinary DB/media/backup roots are never touched.
    @discardableResult
    func sweep(at suppliedNow: Date? = nil) async -> R20SweepReport {
        let time = suppliedNow ?? now()
        var report = R20SweepReport()
        do {
            let excluding = Set(active.values.filter { !$0.closing && ($0.record.expiresAt.map { time < $0 } ?? false) }.map(\.lease.handle.id))
            let plan = try await authority.planCleanup(at: time, excludingRoots: excluding)
            report.deniedExpired = plan.expired
            for entry in plan.tickets {
                let live = active[entry.rootID]
                if let root = live, root.lifecycleGeneration == entry.generation {
                    // Fence live root before awaiting its active critical section.
                    active[entry.rootID]?.closing = true
                    if root.activeOperations > 0 {
                        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                            active[entry.rootID]?.closeWaiters.append(continuation)
                        }
                    }
                    await closeAndDiscard(rootID: entry.rootID, lifecycleGeneration: entry.generation)
                }
                do {
                    try await authority.finalizeCleanup(entry, at: time)
                    if active[entry.rootID]?.lifecycleGeneration == entry.generation { active[entry.rootID] = nil }
                    let retired = max(active[entry.rootID]?.writeHandle.generation ?? 0, SessionGenerationStore.shared.current(domain: .ephemeral, id: entry.rootID).generation)
                    pendingFinalization[entry.rootID] = nil
                    purgedLifecycleGenerations[entry.rootID] = max(purgedLifecycleGenerations[entry.rootID] ?? 0, entry.generation)
                    retiredWriteGenerations[entry.rootID] = max(retiredWriteGenerations[entry.rootID] ?? 0, retired)
                    closedRootIDs.remove(entry.rootID)
                    report.finalized.append(entry.rootID)
                } catch {
                    report.remaining.append(entry)
                    report.failed[entry.rootID] = error.localizedDescription
                    closedRootIDs.insert(entry.rootID)
                }
            }
        } catch {
            report.failed["index"] = error.localizedDescription
        }
        return report
    }

    func pendingCleanup() async throws -> [R20CleanupEntry] {
        try await authority.pendingCleanup()
    }

    /// Test/runtime shutdown hook. Closing live handles is not reclamation:
    /// unfinished roots remain fenced or become durable pending cleanup for
    /// the next `sweep`.
    func shutdownForTests() async {
        for (_, root) in active { await root.lease.store.closeDatabase() }
        active.removeAll()
    }
}
