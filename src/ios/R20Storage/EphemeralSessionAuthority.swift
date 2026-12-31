import Foundation

// Content-free private-domain authority. The only durable metadata here is a
// root id, generation, lifecycle state and an absolute deadline. Titles,
// messages, summaries, tool output and file names never enter this index.
// The authority owns directory creation and whole-root reclamation; it never
// opens SQLite. The actor wrapper owns the single ChatStore/SQLite connection.

enum R20EphemeralPhase: String, Codable, Sendable {
    case active
    case closing
    case purged
}

enum R20CleanupReason: String, Codable, Sendable {
    case expired
    case deleted
    case interrupted
    case orphan
    case creationFailed
}

struct R20EphemeralRecord: Codable, Equatable, Sendable {
    let rootID: String
    var generation: UInt64
    var phase: R20EphemeralPhase
    var expiresAt: Date?
    var createdAt: Date
    var updatedAt: Date
    var state: BurnLifecycleState = .draft
    var durationSeconds: TimeInterval = BurnPreferences.defaultDurationSeconds
    var runGeneration: UInt64 = 0
    var idleSince: Date?
    var lastActivityAt: Date?
    var suppressMemory: Bool = true
    var rawMemoryPreference: Bool = true
    var policyRevision: UInt64 = 0
    /// Presenter/VM write epoch. Unlike `generation`, which identifies this
    /// root incarnation for cleanup, this advances on clear/delete intent and
    /// never changes the lifecycle generation used by pending tickets.
    var writeGeneration: UInt64 = 1

    private enum CodingKeys: String, CodingKey {
        case rootID, generation, phase, expiresAt, createdAt, updatedAt, state
        case durationSeconds, runGeneration, idleSince, lastActivityAt
        case suppressMemory, rawMemoryPreference, policyRevision
        case writeGeneration
    }

    init(rootID: String, generation: UInt64, phase: R20EphemeralPhase, expiresAt: Date?, createdAt: Date, updatedAt: Date) {
        self.rootID = rootID
        self.generation = generation
        self.phase = phase
        self.expiresAt = expiresAt
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        rootID = try c.decode(String.self, forKey: .rootID)
        generation = try c.decode(UInt64.self, forKey: .generation)
        phase = try c.decode(R20EphemeralPhase.self, forKey: .phase)
        expiresAt = try c.decodeIfPresent(Date.self, forKey: .expiresAt)
        createdAt = try c.decode(Date.self, forKey: .createdAt)
        updatedAt = try c.decode(Date.self, forKey: .updatedAt)
        state = try c.decodeIfPresent(BurnLifecycleState.self, forKey: .state) ?? .draft
        durationSeconds = try c.decodeIfPresent(TimeInterval.self, forKey: .durationSeconds) ?? BurnPreferences.defaultDurationSeconds
        runGeneration = try c.decodeIfPresent(UInt64.self, forKey: .runGeneration) ?? 0
        idleSince = try c.decodeIfPresent(Date.self, forKey: .idleSince)
        lastActivityAt = try c.decodeIfPresent(Date.self, forKey: .lastActivityAt)
        suppressMemory = try c.decodeIfPresent(Bool.self, forKey: .suppressMemory) ?? true
        rawMemoryPreference = try c.decodeIfPresent(Bool.self, forKey: .rawMemoryPreference) ?? true
        policyRevision = try c.decodeIfPresent(UInt64.self, forKey: .policyRevision) ?? 0
        writeGeneration = try c.decodeIfPresent(UInt64.self, forKey: .writeGeneration) ?? generation
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(rootID, forKey: .rootID)
        try c.encode(generation, forKey: .generation)
        try c.encode(phase, forKey: .phase)
        try c.encodeIfPresent(expiresAt, forKey: .expiresAt)
        try c.encode(createdAt, forKey: .createdAt)
        try c.encode(updatedAt, forKey: .updatedAt)
        try c.encode(state, forKey: .state)
        try c.encode(durationSeconds, forKey: .durationSeconds)
        try c.encode(runGeneration, forKey: .runGeneration)
        try c.encodeIfPresent(idleSince, forKey: .idleSince)
        try c.encodeIfPresent(lastActivityAt, forKey: .lastActivityAt)
        try c.encode(suppressMemory, forKey: .suppressMemory)
        try c.encode(rawMemoryPreference, forKey: .rawMemoryPreference)
        try c.encode(policyRevision, forKey: .policyRevision)
        try c.encode(writeGeneration, forKey: .writeGeneration)
    }
}

struct R20EphemeralRootLease: Equatable, Sendable {
    let handle: SessionHandle
    let rootURL: URL
    /// True only when this call created the indexed root and must create its
    /// first session row. Existing roots are opened, never overwritten.
    let isNew: Bool
}

struct R20CleanupEntry: Codable, Equatable, Sendable {
    let rootID: String
    let generation: UInt64
    let reason: R20CleanupReason
    let enqueuedAt: Date
}

/// Fault points for deterministic filesystem failure tests. Production uses the
/// empty initializer. Hooks are called only on the authority actor.
struct R20StorageHooks: Sendable {
    var beforeRecordWrite: (@Sendable (URL) throws -> Void)?
    var beforePendingWrite: (@Sendable (URL) throws -> Void)?
    var beforeRootRemoval: (@Sendable (URL) throws -> Void)?
    var beforeRootCreation: (@Sendable (URL) throws -> Void)?

    init(
        beforeRecordWrite: (@Sendable (URL) throws -> Void)? = nil,
        beforePendingWrite: (@Sendable (URL) throws -> Void)? = nil,
        beforeRootRemoval: (@Sendable (URL) throws -> Void)? = nil,
        beforeRootCreation: (@Sendable (URL) throws -> Void)? = nil
    ) {
        self.beforeRecordWrite = beforeRecordWrite
        self.beforePendingWrite = beforePendingWrite
        self.beforeRootRemoval = beforeRootRemoval
        self.beforeRootCreation = beforeRootCreation
    }
}

struct R20SweepReport: Equatable, Sendable {
    var finalized: [String] = []
    var remaining: [R20CleanupEntry] = []
    var failed: [String: String] = [:]
    var deniedExpired: [String] = []
}

/// Pure manager for private root ownership, deadline denial, and durable cleanup
/// intent. It has no ordinary ChatStore reference and no API that accepts a
/// persistent-domain lookup fallback.
actor EphemeralSessionAuthority {
    let baseURL: URL
    private let now: @Sendable () -> Date
    private let hooks: R20StorageHooks
    private let fm = FileManager.default

    init(
        baseURL: URL,
        now: @escaping @Sendable () -> Date = { Date() },
        hooks: R20StorageHooks = R20StorageHooks()
    ) {
        self.baseURL = baseURL.standardizedFileURL
        self.now = now
        self.hooks = hooks
    }

    private var rootsURL: URL { baseURL.appendingPathComponent(R20StoragePaths.rootsFolderName, isDirectory: true) }
    private var indexURL: URL { baseURL.appendingPathComponent(R20StoragePaths.indexFolderName, isDirectory: true) }
    private var recordsURL: URL { indexURL.appendingPathComponent("sessions", isDirectory: true) }
    private var pendingURL: URL { indexURL.appendingPathComponent("pending", isDirectory: true) }

    private func recordURL(_ id: String) -> URL { recordsURL.appendingPathComponent("\(id).json") }
    private func pendingURL(_ id: String) -> URL { pendingURL.appendingPathComponent("\(id).json") }
    private func rootURL(_ id: String) -> URL { rootsURL.appendingPathComponent(id, isDirectory: true) }

    private func ensureLayout() throws {
        for directory in [baseURL, rootsURL, indexURL, recordsURL, pendingURL] {
            try R20PlatformSecurity.hardenDirectory(directory, fm: fm)
        }
    }

    private func encode<T: Encodable>(_ value: T) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .millisecondsSince1970
        return try encoder.encode(value)
    }

    private func decode<T: Decodable>(_ type: T.Type, at url: URL) throws -> T {
        let data = try Data(contentsOf: url)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .millisecondsSince1970
        return try decoder.decode(type, from: data)
    }

    private func writeRecord(_ record: R20EphemeralRecord) throws {
        let url = recordURL(record.rootID)
        try hooks.beforeRecordWrite?(url)
        let data = try encode(record)
        try R20AtomicFile.write(data, to: url, fm: fm)
    }

    private func readRecord(_ id: String) throws -> R20EphemeralRecord? {
        let url = recordURL(id)
        guard fm.fileExists(atPath: url.path) else { return nil }
        do {
            let record = try decode(R20EphemeralRecord.self, at: url)
            guard record.rootID == id else { throw R20StorageError.unsafePath("record id mismatch") }
            return record
        } catch let error as R20StorageError {
            throw error
        } catch {
            throw R20StorageError.io("unreadable private lifecycle record")
        }
    }

    private func readPending(_ id: String) throws -> R20CleanupEntry? {
        let url = pendingURL(id)
        guard fm.fileExists(atPath: url.path) else { return nil }
        do {
            let entry = try decode(R20CleanupEntry.self, at: url)
            guard entry.rootID == id else { throw R20StorageError.unsafePath("pending id mismatch") }
            return entry
        } catch let error as R20StorageError {
            throw error
        } catch {
            throw R20StorageError.io("unreadable pending cleanup entry")
        }
    }

    private func writePending(_ entry: R20CleanupEntry) throws {
        let url = pendingURL(entry.rootID)
        try hooks.beforePendingWrite?(url)
        try R20AtomicFile.write(try encode(entry), to: url, fm: fm)
    }

    private func normalizedRoot(_ id: String) throws -> URL {
        guard R20StoragePaths.canonicalID(id) != nil else {
            throw R20StorageError.unsafePath("root id is not a canonical UUID")
        }
        let url = rootURL(id).standardizedFileURL
        let expected = rootsURL.standardizedFileURL.appendingPathComponent(id, isDirectory: true).standardizedFileURL
        guard url.path == expected.path, R20StoragePaths.isDescendant(url, of: rootsURL) else {
            throw R20StorageError.unsafePath("root is outside the private roots directory")
        }
        return url
    }

    // MARK: - Creation and deadline checks

    /// Creates (or, for an idempotent retry of the same id, returns) an active
    /// root. No database exists yet at return; the wrapper opens it and creates
    /// the session row before publishing the lease.
    func prepareNewSession(
        requestedID: String? = nil,
        durationSeconds: TimeInterval,
        at suppliedNow: Date? = nil
    ) throws -> R20EphemeralRootLease {
        try ensureLayout()
        let time = suppliedNow ?? now()
        let id = requestedID ?? UUID().uuidString
        guard R20StoragePaths.canonicalID(id) != nil else {
            throw R20StorageError.invalidArgument("requested root id must be a canonical UUID")
        }
        guard let duration = BurnPreferences.validatedDuration(durationSeconds),
              let deadline = BurnDeadlinePolicy.deadline(lastActivityAt: time, durationSeconds: duration) else {
            throw R20StorageError.invalidArgument("duration must be finite and positive")
        }
        let root = try normalizedRoot(id)
        if let record = try readRecord(id) {
            switch record.phase {
            case .active:
                guard record.generation <= UInt64(Int64.max), record.expiresAt.map({ time < $0 }) ?? true else {
                    _ = try? beginClosing(handle: SessionHandle(domain: .ephemeral, id: id, generation: record.generation), reason: .expired, at: time)
                    throw R20StorageError.expired
                }
                // A closing record is never adopted. A pending entry written
                // before a crash in the record update is authoritative too.
                if let pending = try readPending(id) {
                    if pending.generation == record.generation, pending.reason == .creationFailed,
                       record.phase == .active {
                        try finalizeCleanup(pending, at: time)
                        // The failed generation is now purged; fall through to
                        // allocate the next generation below.
                    } else {
                        throw R20StorageError.sessionClosed
                    }
                } else {
                    // An already-active id is single-flight; the first creator
                    // owns its duration and preferences. Never reset its deadline.
                    return R20EphemeralRootLease(handle: SessionHandle(domain: .ephemeral, id: id, generation: record.generation), rootURL: root, isNew: false)
                }
            case .closing:
                throw R20StorageError.sessionClosed
            case .purged:
                guard record.generation < UInt64.max else { throw R20StorageError.generationStale }
            }
        }
        guard !fm.fileExists(atPath: root.path) else {
            // An unindexed directory is never adopted as a new conversation.
            let entry = R20CleanupEntry(rootID: id, generation: 1, reason: .orphan, enqueuedAt: time)
            try? writePending(entry)
            throw R20StorageError.unsafePath("unindexed root already exists")
        }
        let existing = try readRecord(id)
        guard existing == nil || existing?.phase == .purged else {
            throw R20StorageError.sessionClosed
        }
        let previousGeneration = existing?.generation ?? 0
        guard previousGeneration < UInt64.max else { throw R20StorageError.generationStale }
        let generation = previousGeneration + 1
        try hooks.beforeRootCreation?(root)
        do {
            try R20PlatformSecurity.hardenDirectory(root, fm: fm)
            let media = root.appendingPathComponent("minis", isDirectory: true)
            try R20PlatformSecurity.hardenDirectory(media, fm: fm)
        } catch {
            try? fm.removeItem(at: root)
            throw error
        }
        var record = R20EphemeralRecord(rootID: id, generation: generation, phase: .active, expiresAt: deadline, createdAt: time, updatedAt: time)
        // Keep the lease's own duration: settleTurn anchors the post-turn
        // grace deadline on this value rather than on the default preset.
        record.durationSeconds = duration
        record.writeGeneration = max(1, SessionGenerationStore.shared.current(domain: .ephemeral, id: id).generation)
        do {
            try writeRecord(record)
        } catch {
            // Best effort durable intent. Even when this write also fails, the
            // unindexed root is found by the startup orphan scan.
            let entry = R20CleanupEntry(rootID: id, generation: generation, reason: .creationFailed, enqueuedAt: time)
            try? writePending(entry)
            try? fm.removeItem(at: root)
            throw error
        }
        return R20EphemeralRootLease(handle: SessionHandle(domain: .ephemeral, id: id, generation: generation), rootURL: root, isNew: true)
    }

    /// Read-only preflight used before opening a handle or changing a deadline.
    func authorize(_ handle: SessionHandle, at suppliedNow: Date? = nil) throws -> R20EphemeralRootLease {
        guard handle.domain == .ephemeral else { throw R20StorageError.invalidArgument("ephemeral store rejects persistent handles") }
        try ensureLayout()
        let time = suppliedNow ?? now()
        let root = try normalizedRoot(handle.id)
        guard let record = try readRecord(handle.id) else { throw R20StorageError.notFound }
        guard record.generation == handle.generation else { throw R20StorageError.generationStale }
        guard record.phase == .active, try readPending(handle.id) == nil else {
            throw R20StorageError.sessionClosed
        }
        if let deadline = record.expiresAt, time >= deadline {
            // Deny the caller first. Persisting closing/pending is cleanup, not
            // a precondition for the denial: a damaged index cannot re-open it.
            _ = try? beginClosing(handle: handle, reason: .expired, at: time)
            throw R20StorageError.expired
        }
        return R20EphemeralRootLease(handle: handle, rootURL: root, isNew: false)
    }

    /// Starts a new committed-send epoch. Only an idle/draft root with a live
    /// deadline can enter running. The returned generation fences every late
    /// write from earlier turns; only a matching settled turn may idle it.
    func beginTurn(_ handle: SessionHandle, at suppliedNow: Date? = nil) throws -> R20EphemeralRecord {
        let time = suppliedNow ?? now()
        _ = try authorize(handle, at: time)
        guard var record = try readRecord(handle.id), record.generation == handle.generation,
              record.phase == .active, record.state == .draft || record.state == .idle,
              record.runGeneration < UInt64.max else { throw R20StorageError.sessionClosed }
        record.runGeneration += 1
        record.state = .running
        record.lastActivityAt = time
        record.idleSince = nil
        record.updatedAt = time
        try writeRecord(record)
        return record
    }

    /// Ends exactly one committed turn. A wrong runGeneration or already-idle
    /// record is a no-op; streaming/tool intermediate packets never call this.
    @discardableResult
    func settleTurn(_ handle: SessionHandle, runGeneration: UInt64, at suppliedNow: Date? = nil) throws -> R20EphemeralRecord {
        let time = suppliedNow ?? now()
        _ = try authorize(handle, at: time)
        guard var record = try readRecord(handle.id), record.generation == handle.generation,
              record.phase == .active, record.state == .running,
              record.runGeneration == runGeneration,
              let deadline = BurnDeadlinePolicy.deadline(lastActivityAt: time, durationSeconds: record.durationSeconds) else {
            throw R20StorageError.sessionClosed
        }
        record.state = .idle
        record.lastActivityAt = time
        record.idleSince = time
        record.expiresAt = deadline
        record.updatedAt = time
        try writeRecord(record)
        return record
    }

    /// Close a run whose owning process disappeared. Preserve its original
    /// absolute deadline; recovery must not restart the full grace period.
    func persistInterruptedRecovery(_ recovered: R20EphemeralRecord,
                                    for handle: SessionHandle,
                                    at suppliedNow: Date? = nil) throws -> R20EphemeralRecord {
        let time = suppliedNow ?? now()
        try ensureLayout()
        guard handle.domain == .ephemeral,
              var current = try readRecord(handle.id),
              current.generation == handle.generation,
              current.phase == .active, current.state == .running,
              recovered.rootID == current.rootID,
              recovered.generation == current.generation,
              recovered.runGeneration == current.runGeneration,
              recovered.state == .idle,
              let deadline = current.expiresAt, time < deadline,
              recovered.expiresAt == deadline else {
            throw R20StorageError.sessionClosed
        }
        current.state = .idle
        current.idleSince = current.lastActivityAt
        current.expiresAt = deadline
        current.updatedAt = time
        try writeRecord(current)
        return current
    }

    /// An idle root may change its duration anchored at the original idleSince.
    /// This is refused while running or after expiry, and never revives a close.
    @discardableResult
    func changeIdleDuration(_ handle: SessionHandle, seconds: TimeInterval, at suppliedNow: Date? = nil) throws -> R20EphemeralRecord {
        let time = suppliedNow ?? now()
        _ = try authorize(handle, at: time)
        guard let duration = BurnPreferences.validatedDuration(seconds),
              var record = try readRecord(handle.id), record.generation == handle.generation,
              record.phase == .active, record.state == .draft || record.state == .idle else {
            throw R20StorageError.invalidArgument("invalid duration or non-idle session")
        }
        let anchor: Date
        if record.state == .idle, let idleSince = record.idleSince { anchor = idleSince } else { anchor = time }
        guard let deadline = BurnDeadlinePolicy.deadline(lastActivityAt: anchor, durationSeconds: duration) else {
            throw R20StorageError.invalidArgument("invalid duration")
        }
        record.durationSeconds = duration
        record.expiresAt = deadline
        record.updatedAt = time
        if record.state == .draft { record.lastActivityAt = time }
        try writeRecord(record)
        return record
    }

    /// A running turn can move a future deadline, but an expired or closing
    /// generation can never be revived by a late response.
    @discardableResult
    func setExpiresAt(_ deadline: Date, for handle: SessionHandle, at suppliedNow: Date? = nil) throws -> R20EphemeralRecord {
        let time = suppliedNow ?? now()
        _ = try authorize(handle, at: time)
        guard time < deadline else {
            _ = try beginClosing(handle: handle, reason: .expired, at: time)
            throw R20StorageError.expired
        }
        guard var record = try readRecord(handle.id), record.generation == handle.generation, record.phase == .active else {
            throw R20StorageError.generationStale
        }
        record.expiresAt = deadline
        record.updatedAt = time
        do {
            try writeRecord(record)
        } catch {
            // In-memory SQLite state is not extended if the durable authority
            // did not accept the new deadline.
            throw error
        }
        return record
    }

    func record(for handle: SessionHandle, at suppliedNow: Date? = nil) throws -> R20EphemeralRecord {
        guard handle.domain == .ephemeral else { throw R20StorageError.invalidArgument("wrong domain") }
        try ensureLayout()
        guard let record = try readRecord(handle.id) else { throw R20StorageError.notFound }
        guard record.generation == handle.generation else { throw R20StorageError.generationStale }
        if let deadline = record.expiresAt, (suppliedNow ?? now()) >= deadline {
            _ = try? beginClosing(handle: handle, reason: .expired, at: suppliedNow ?? now())
            throw R20StorageError.expired
        }
        return record
    }

    /// Promote the presenter write epoch after a committed clear. The root's
    /// lifecycle `generation` (used by pending cleanup tickets) is unchanged.
    /// Never moves backwards; stale generations can never be promoted.
    @discardableResult
    func syncWriteGeneration(_ requested: UInt64, for lifecycleHandle: SessionHandle) throws -> R20EphemeralRecord {
        guard lifecycleHandle.domain == .ephemeral, requested > 0 else { throw R20StorageError.generationStale }
        try ensureLayout()
        guard var record = try readRecord(lifecycleHandle.id),
              record.generation == lifecycleHandle.generation, record.phase == .active else {
            throw R20StorageError.generationStale
        }
        guard requested >= record.writeGeneration else { throw R20StorageError.generationStale }
        if requested == record.writeGeneration { return record }
        record.writeGeneration = requested
        record.updatedAt = now()
        try writeRecord(record)
        return record
    }

    // MARK: - Durable close intent and reclamation

    /// Writes the content-free cleanup entry before changing lifecycle state.
    /// Therefore a crash or a later record-write failure cannot restore access:
    /// authorize rejects any root with a pending entry.
    @discardableResult
    func beginClosing(handle: SessionHandle, reason: R20CleanupReason, at suppliedNow: Date? = nil) throws -> R20CleanupEntry {
        guard handle.domain == .ephemeral else { throw R20StorageError.invalidArgument("wrong domain") }
        try ensureLayout()
        let time = suppliedNow ?? now()
        _ = try normalizedRoot(handle.id)
        guard let original = try readRecord(handle.id) else { throw R20StorageError.notFound }
        guard original.generation == handle.generation else { throw R20StorageError.generationStale }
        if original.phase == .purged, try readPending(handle.id) == nil {
            return R20CleanupEntry(rootID: handle.id, generation: handle.generation, reason: reason, enqueuedAt: time)
        }
        let entry: R20CleanupEntry
        if let existing = try readPending(handle.id) {
            guard existing.generation == original.generation else { throw R20StorageError.generationStale }
            entry = existing
        } else {
            entry = R20CleanupEntry(rootID: handle.id, generation: handle.generation, reason: reason, enqueuedAt: time)
            do {
                try writePending(entry)
            } catch {
                // An expired root is still denied by authorize's deadline check;
                // a user deletion reports this failure so the caller can retry.
                throw error
            }
        }
        if original.phase != .closing && original.phase != .purged {
            var closing = original
            closing.phase = .closing
            closing.updatedAt = time
            do {
                try writeRecord(closing)
            } catch {
                // Pending is already durable and denies access. Keep it.
                throw error
            }
        }
        return entry
    }

    /// Removes exactly one validated private root, then records that it was
    /// purged and clears the pending entry. Failures leave pending intact.
    func finalizeCleanup(_ entry: R20CleanupEntry, at suppliedNow: Date? = nil) throws {
        try ensureLayout()
        let time = suppliedNow ?? now()
        let root = try normalizedRoot(entry.rootID)
        guard let record = try readRecord(entry.rootID), record.generation == entry.generation else {
            throw R20StorageError.generationStale
        }
        if fm.fileExists(atPath: root.path) {
            if R20StoragePaths.isSymbolicLink(root) {
                throw R20StorageError.unsafePath("private root became a symbolic link")
            }
            try hooks.beforeRootRemoval?(root)
            do {
                try fm.removeItem(at: root)
            } catch {
                throw R20StorageError.io("cannot remove private root: \(error.localizedDescription)")
            }
        }
        var purged = record
        purged.phase = .purged
        purged.expiresAt = nil
        purged.updatedAt = time
        try writeRecord(purged)
        let pending = pendingURL(entry.rootID)
        if fm.fileExists(atPath: pending.path) {
            do {
                try fm.removeItem(at: pending)
            } catch {
                throw R20StorageError.io("purged root still has a pending marker")
            }
        }
    }

    func pendingCleanup() throws -> [R20CleanupEntry] {
        try ensureLayout()
        let names = try fm.contentsOfDirectory(at: pendingURL, includingPropertiesForKeys: [.isRegularFileKey], options: [.skipsHiddenFiles])
        var entries: [R20CleanupEntry] = []
        for url in names.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) where url.pathExtension == "json" {
            let id = url.deletingPathExtension().lastPathComponent
            guard R20StoragePaths.canonicalID(id) != nil, let entry = try readPending(id) else { continue }
            entries.append(entry)
        }
        return entries
    }

    /// Produces work only. The actor wrapper must close any matching live
    /// SQLite handle before calling finalizeCleanup.
    func planCleanup(at suppliedNow: Date? = nil, excludingRoots: Set<String> = []) throws -> (tickets: [R20CleanupEntry], expired: [String]) {
        try ensureLayout()
        let time = suppliedNow ?? now()
        var tickets: [R20CleanupEntry] = []
        var expired: [String] = []
        var seen = Set<String>()
        let recordFiles = try fm.contentsOfDirectory(at: recordsURL, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])
        for url in recordFiles.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) where url.pathExtension == "json" {
            let id = url.deletingPathExtension().lastPathComponent
            guard R20StoragePaths.canonicalID(id) != nil else { continue }
            guard let record = try readRecord(id) else { continue }
            if record.phase == .active, let deadline = record.expiresAt, time >= deadline {
                if excludingRoots.contains(id) { continue }
                let handle = SessionHandle(domain: .ephemeral, id: id, generation: record.generation)
                let ticket = try beginClosing(handle: handle, reason: .expired, at: time)
                tickets.append(ticket)
                expired.append(id)
                seen.insert(id)
            } else if record.phase == .closing {
                if excludingRoots.contains(id) { continue }
                let handle = SessionHandle(domain: .ephemeral, id: id, generation: record.generation)
                if let existing = try readPending(id) {
                    tickets.append(existing)
                } else {
                    tickets.append(try beginClosing(handle: handle, reason: .interrupted, at: time))
                }
                seen.insert(id)
            }
        }
        for entry in try pendingCleanup() where !seen.contains(entry.rootID) {
            if excludingRoots.contains(entry.rootID) { continue }
            // Repair interruptions between the two journal writes made by build 30.
            if entry.reason == .orphan, entry.generation == 1, try readRecord(entry.rootID) == nil {
                _ = try normalizedRoot(entry.rootID)
                try writeRecord(R20EphemeralRecord(rootID: entry.rootID, generation: 1, phase: .closing,
                                                   expiresAt: nil, createdAt: entry.enqueuedAt, updatedAt: time))
            }
            tickets.append(entry)
            seen.insert(entry.rootID)
        }
        // A root directory without an active/closing record is not addressable.
        let rootDirs = try fm.contentsOfDirectory(at: rootsURL, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles])
        for url in rootDirs.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
            let id = url.lastPathComponent
            guard R20StoragePaths.canonicalID(id) != nil, !excludingRoots.contains(id), !seen.contains(id) else { continue }
            let record = try readRecord(id)
            guard record == nil || record?.phase == .purged else { continue }
            let entry = R20CleanupEntry(rootID: id, generation: record?.generation ?? 1, reason: .orphan, enqueuedAt: time)
            if record == nil {
                // A root that never received a record has no lifecycle row yet;
                // create a closing record before removing its directory.
                let orphan = R20EphemeralRecord(rootID: id, generation: 1, phase: .closing, expiresAt: nil, createdAt: time, updatedAt: time)
                try writeRecord(orphan)
                try writePending(entry)
            } else {
                try writePending(entry)
            }
            tickets.append(entry)
            seen.insert(id)
        }
        return (tickets, expired)
    }

    /// Content-free active records, newest first. Used only for explicit
    /// same-domain aggregation, never copied into ordinary previews.
    // Cache only positive evidence for this lifetime of a private root.
    // A first write can still fail after the deadline index has been created.
    private var visibleRoots: [String: Date] = [:]

    struct SidebarPreview: Sendable {
        let id: String
        let line: String
        let deadline: Date
        let owner: SessionHandle
    }

    /// Actor-serialized with expiry/deletion; no lease creation, deadline
    /// change, ordinary database access or plaintext cache.
    func sidebarPreview(id: String) -> SidebarPreview? {
        guard !Task.isCancelled, R20StoragePaths.canonicalID(id) != nil,
              let record = try? readRecord(id), record.phase == .active,
              record.state != .closing, record.state != .purged,
              let deadline = record.expiresAt, deadline > now() else { return nil }
        let lifecycle = SessionHandle(domain: .ephemeral, id: id, generation: record.generation)
        let owner = SessionGenerationStore.shared.current(domain: .ephemeral, id: id)
        guard owner.generation <= record.writeGeneration,
              let root = try? authorize(lifecycle).rootURL, !R20StoragePaths.isSymbolicLink(root) else { return nil }
        let url = root.appendingPathComponent("minis.db")
        guard !R20StoragePaths.isSymbolicLink(url), R20StoragePaths.isDescendant(url, of: root),
              let db = try? R20ReadOnlyDatabase(fileURL: url) else { return nil }
        defer { db.close() }
        guard let line = try? db.sidebarLine(sessionID: id), !Task.isCancelled,
              deadline > now(), SessionGenerationStore.shared.isCurrent(owner) else { return nil }
        return SidebarPreview(id: id, line: line, deadline: deadline, owner: owner)
    }

    func sidebarRecords(at suppliedNow: Date? = nil) throws -> [R20EphemeralRecord] {
        let records = try activeRecords(at: suppliedNow)
        var confirmed: [String: Date] = [:]
        for record in records {
            let id = record.rootID
            if visibleRoots[id] == record.createdAt { confirmed[id] = record.createdAt; continue }
            guard let root = try? normalizedRoot(id), !R20StoragePaths.isSymbolicLink(root) else { continue }
            let url = root.appendingPathComponent("minis.db")
            guard !R20StoragePaths.isSymbolicLink(url), R20StoragePaths.isDescendant(url, of: root),
                  let db = try? R20ReadOnlyDatabase(fileURL: url) else { continue }
            defer { db.close() }
            if (try? db.hasCommittedMessage(sessionID: id)) == true { confirmed[id] = record.createdAt }
        }
        visibleRoots = confirmed
        return records.filter { confirmed[$0.rootID] == $0.createdAt }
    }

    func activeRecords(at suppliedNow: Date? = nil) throws -> [R20EphemeralRecord] {
        try ensureLayout()
        let time = suppliedNow ?? now()
        var out: [R20EphemeralRecord] = []
        // A malformed journal must hide its own row, not every healthy chat.
        // Enumerate pending names once; do not decode a second time per row.
        let pending = Set(try fm.contentsOfDirectory(atPath: pendingURL.path))
        let files = try fm.contentsOfDirectory(at: recordsURL, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])
        for url in files where url.pathExtension == "json" {
            let id = url.deletingPathExtension().lastPathComponent
            guard R20StoragePaths.canonicalID(id) != nil, !pending.contains(url.lastPathComponent),
                  let record = try? readRecord(id), record.phase == .active,
                  let deadline = record.expiresAt, time < deadline else { continue }
            out.append(record)
        }
        return out.sorted { ($0.updatedAt, $0.rootID) > ($1.updatedAt, $1.rootID) }
    }
}
