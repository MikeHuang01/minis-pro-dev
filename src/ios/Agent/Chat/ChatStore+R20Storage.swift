import Foundation
import SQLite3

/// Full-row, single-transaction ordinary mutations with typed outcomes. This is
/// deliberately in the ChatStore write scope: the old Bool/discardable APIs stay
/// available as adapters, while VM and tests can see a failed BEGIN/COMMIT.
enum R20MutationIntent: String, Codable, Sendable {
    case clear
    case deleteEverywhere
    case applyRemoteDelete
    case expireLocal
}

struct R20DeletionPlan: Equatable, Sendable {
    let intent: R20MutationIntent
    let rootID: String
    let sessionIDs: [String]
    let messageIDs: [String]
    let markerIDs: [String]
    let relativeFiles: [String]
    let quarantinedSessionIDs: [String]

    var fileRecordIDs: [(sessionID: String, relativePath: String)] {
        relativeFiles.compactMap { combined in
            guard let separator = combined.firstIndex(of: "\0") else { return nil }
            return (String(combined[..<separator]), String(combined[combined.index(after: separator)...]))
        }
    }

    var isEmpty: Bool { sessionIDs.isEmpty && messageIDs.isEmpty && markerIDs.isEmpty && relativeFiles.isEmpty }
}

/// Durable content-free cleanup job. File names are stored as ordinary records
/// only in the ordinary database after a successful delete transaction; no
/// private-domain path or content is inserted into this table.
struct R20FileCleanupJob: Equatable, Sendable {
    let id: Int64
    let sessionID: String
    let relativePath: String
    let isDirectory: Bool
    let attempts: Int
    let createdAt: Double
}

struct R20SessionDeletionReport: Equatable, Sendable {
    let intent: R20MutationIntent
    let sessionIDs: [String]
    let messageIDs: [String]
    let markerIDs: [String]
    let filesQueued: Int
    /// Number of roots whose files were actually reclaimed by the immediate
    /// post-COMMIT pass. Remaining jobs stay in `r20_pending_file_cleanup`.
    let directoriesRemoved: Int
    let quarantinedSessionIDs: [String]
    let cloudRecordsQueued: Int
}

/// Small synchronous generation fence for storage commits. Callers advance on
/// clear/delete; every conditional SQL write checks the same generation in its
/// transaction. UI checks alone are not a durable write barrier.
actor R20SessionMutationGate {
    private var generation: UInt64 = 1
    private var closing = false

    func handle(for id: String, domain: SessionDomain = .persistent) -> SessionHandle {
        SessionHandle(domain: domain, id: id, generation: generation)
    }

    func beginClose() -> UInt64 {
        closing = true
        if generation < UInt64.max { generation += 1 }
        return generation
    }

    func beginClear() -> UInt64 {
        if generation < UInt64.max { generation += 1 }
        return generation
    }

    func isCurrent(_ handle: SessionHandle) -> Bool {
        !closing && handle.generation == generation
    }

    func reopen() {
        guard closing else { return }
        closing = false
        if generation < UInt64.max { generation += 1 }
    }
}

enum R20DeletePlanning {
    /// Turns a parent map into a bounded, de-duplicated deletion set. A cycle is
    /// quarantined and its incoming edge is not expanded: only explicitly
    /// requested nodes plus their acyclic descendants are included. This is an
    /// intentionally conservative policy for corrupt data, not an orphan sweep.
    static func plan(roots: [String], parentOf: [String: String], requestedIntent: R20MutationIntent) -> R20DeletionPlan {
        var children: [String: [String]] = [:]
        for (child, parent) in parentOf where !child.isEmpty && !parent.isEmpty {
            children[parent, default: []].append(child)
        }
        for key in children.keys { children[key]?.sort() }
        let walk = R20TreePolicy.walk(roots: roots, children: { children[$0] ?? [] })
        var badNodes = Set(walk.backEdges)
        var reachableFromBackEdges = Set<String>()
        for backEdge in walk.backEdges {
            let nested = R20TreePolicy.walk(roots: [backEdge], children: { children[$0] ?? [] })
            reachableFromBackEdges.formUnion(nested.ordered)
        }
        // A cycle participant is excluded unless directly requested by the user.
        // Direct roots remain deletable, but recursive expansion stops at cycle
        // members so corrupt A→B→A never mass-deletes an unrelated attached tree.
        let requested = Set(roots.filter { !$0.isEmpty })
        let safeRoots = walk.ordered.filter { requested.contains($0) || (!badNodes.contains($0) && !reachableFromBackEdges.contains($0)) }
        let safeWalk = R20TreePolicy.walk(roots: safeRoots, children: { node in
            (children[node] ?? []).filter { child in
                !reachableFromBackEdges.contains(child) || requested.contains(child)
            }
        })
        let ids = Array(Set(safeWalk.ordered)).sorted()
        let quarantine = Array(reachableFromBackEdges.subtracting(requested)).sorted()
        return R20DeletionPlan(intent: requestedIntent, rootID: roots.first ?? "", sessionIDs: ids, messageIDs: [], markerIDs: [], relativeFiles: [], quarantinedSessionIDs: quarantine)
    }
}

extension ChatStore {
    // MARK: - Checked schema / protected files

    func openDatabaseChecked() throws {
        guard let db else { throw R20StorageError.databaseClosed }
        let rc = sqlite3_exec(db, "PRAGMA journal_mode=WAL", nil, nil, nil)
        guard rc == SQLITE_OK else { throw R20SQLite.error(db, "enable WAL") }
        try R20SQLite.execute(db, "PRAGMA foreign_keys=ON", operation: "enable foreign keys")
        try R20SQLite.execute(db, "PRAGMA synchronous=FULL", operation: "set synchronous")
        let foreign = try R20SQLite.scalarInt64(db, "PRAGMA foreign_keys", operation: "verify foreign keys")
        guard foreign == 1 else { throw R20StorageError.database("foreign_keys is not active") }
    }

    /// Protect DB, WAL, SHM and temporary files before the first private write.
    /// A failure closes the database; there is no fallback to ordinary storage.
    func hardenPrivateFiles() throws {
        guard isEphemeralStore else { throw R20StorageError.invalidArgument("not a private root") }
        let candidates = [dbURL, dbURL.appendingPathExtension("wal"), dbURL.appendingPathExtension("shm"), dbURL.appendingPathExtension("journal")]
        #if os(iOS)
        try R20PlatformSecurity.hardenDirectory(dbURL.deletingLastPathComponent())
        for url in candidates where FileManager.default.fileExists(atPath: url.path) {
            try R20PlatformSecurity.harden(url)
        }
        #endif
        let parent = dbURL.deletingLastPathComponent()
        let temporary = parent.appendingPathComponent("tmp", isDirectory: true)
        try R20PlatformSecurity.hardenDirectory(temporary)
        let probe = temporary.appendingPathComponent("write-probe-\(UUID().uuidString)")
        do {
            try Data([0x52, 0x32, 0x30]).write(to: probe, options: .atomic)
            #if os(iOS)
            try R20PlatformSecurity.harden(probe)
            #endif
            try FileManager.default.removeItem(at: probe)
        } catch {
            try? FileManager.default.removeItem(at: probe)
            throw R20StorageError.securityAttribute("private temporary write probe failed")
        }
    }

    /// Scoped media URL. Never resolves a media path outside this store's own
    /// base URL; the path grammar rejects traversal and absolute paths.
    nonisolated func scopedMediaURL(relativePath: String) throws -> URL {
        let components = try R20StoragePaths.safeRelativeComponents(relativePath)
        let candidate = components.reduce(minisBaseURL) { $0.appendingPathComponent($1) }
        guard R20StoragePaths.isDescendant(candidate, of: minisBaseURL) else {
            throw R20StorageError.unsafePath("media path escapes store root")
        }
        return candidate
    }

    // MARK: - Creation

    /// The only creation implementation with a truthful result. The legacy
    /// `createSession` wrapper returns the same generated value only on success
    /// and returns nil when the transaction did not commit.
    func createSessionChecked(
        modelId: String, title: String? = nil, source: String? = nil,
        parentSessionId: String? = nil, parentToolUseId: String? = nil,
        memoryEnabled: Bool = true, fixedID: String? = nil,
        privateExpiresAt: Date? = nil
    ) throws -> ChatSession {
        guard let db else { throw R20StorageError.databaseClosed }
        if !isEphemeralStore, let fixedID,
           R20PrivateRootLocator.mayBelongToPrivateDomain(id: fixedID) {
            throw R20StorageError.invalidArgument("ordinary store cannot claim a private or ambiguous root id")
        }
        if isEphemeralStore, closedForPrivateDomain { throw R20StorageError.sessionClosed }
        let now = Date()
        let id = fixedID ?? UUID().uuidString
        var session = ChatSession(id: id, title: title, category: nil, modelId: modelId, createdAt: now, updatedAt: now, source: source)
        session.parentSessionId = parentSessionId
        session.parentToolUseId = parentToolUseId
        if isEphemeralStore {
            // Private stores never get a sync zone or dirty rows; domain is
            // captured by the actual injected root, not a SQL column.
            syncZoneName = ""
        }
        var committedGeneration: UInt64?
        try R20SQLite.withImmediateTransaction(db) { db in
            // Database fence is authoritative; in-memory generation state is
            // not mutated until the enclosing transaction commits.
            if let parentSessionId {
                // Validate parent existence and acyclicity inside the same
                // transaction. A child arriving before its parent through sync
                // goes through the remote merge, not this local create API.
                guard parentSessionId != id else { throw R20StorageError.unsafePath("self-parent") }
                let exists = try R20SQLite.scalarInt64(db, "SELECT COUNT(*) FROM sessions WHERE id = ?", operation: "check parent exists") { stmt in
                    guard r20BindText(stmt, 1, parentSessionId) == SQLITE_OK else { throw R20StorageError.database("bind parent id") }
                }
                guard exists == 1 else { throw R20StorageError.invalidArgument("parent session does not exist") }
                var ancestor: String? = parentSessionId
                var seen = Set<String>([id])
                while let cursor = ancestor, !cursor.isEmpty {
                    guard seen.insert(cursor).inserted else { throw R20StorageError.unsafePath("parent cycle") }
                    let next = try Self.r20OptionalParent(db, id: cursor)
                    if next == id { throw R20StorageError.unsafePath("parent cycle") }
                    ancestor = next
                }
            }
            let previousGeneration = try R20SQLite.scalarInt64(db, "SELECT generation FROM r20_session_fences WHERE session_id = ?", operation: "create fence lookup", bind: { stmt in
                guard r20BindText(stmt, 1, id) == SQLITE_OK else { throw R20StorageError.database("create fence bind") }
            })
            if previousGeneration > 0 {
                let maxGeneration = max(previousGeneration, Int64(clamping: mutationGenerations[id] ?? 1))
                guard maxGeneration < Int64.max else { throw R20StorageError.generationStale }
                let fence = try R20SQLite.prepare(db, "INSERT INTO r20_session_fences (session_id, generation) VALUES (?, ?) ON CONFLICT(session_id) DO UPDATE SET generation = excluded.generation", operation: "create generation fence")
                guard r20BindText(fence, 1, id) == SQLITE_OK, sqlite3_bind_int64(fence, 2, maxGeneration + 1) == SQLITE_OK else {
                    sqlite3_finalize(fence)
                    throw R20StorageError.database("create generation bind")
                }
                try R20SQLite.stepDone(fence, db, operation: "create generation fence")
                committedGeneration = UInt64(maxGeneration + 1)
            }
            let stmt = try R20SQLite.prepare(db, "INSERT INTO sessions (id, title, model_id, created_at, updated_at, source, memory_enabled, parent_session_id, parent_tool_use_id) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)", operation: "create session prepare")
            do {
                guard r20BindText(stmt, 1, id) == SQLITE_OK,
                      r20BindText(stmt, 3, session.modelId) == SQLITE_OK,
                      sqlite3_bind_double(stmt, 4, now.timeIntervalSince1970) == SQLITE_OK,
                      sqlite3_bind_double(stmt, 5, now.timeIntervalSince1970) == SQLITE_OK,
                      sqlite3_bind_int(stmt, 7, memoryEnabled ? 1 : 0) == SQLITE_OK else {
                    sqlite3_finalize(stmt)
                    throw R20StorageError.database("create session bind")
                }
                func bindOptional(_ index: Int32, _ value: String?) throws {
                    if let value {
                        guard r20BindText(stmt, index, value) == SQLITE_OK else { throw R20StorageError.database("create session bind optional") }
                    } else {
                        guard sqlite3_bind_null(stmt, index) == SQLITE_OK else { throw R20StorageError.database("create session bind null") }
                    }
                }
                try bindOptional(2, session.title)
                try bindOptional(6, source)
                try bindOptional(8, parentSessionId)
                try bindOptional(9, parentToolUseId)
            } catch {
                sqlite3_finalize(stmt)
                throw error
            }
            try R20SQLite.stepDone(stmt, db, operation: "create session insert")
            guard sqlite3_changes(db) == 1 else { throw R20StorageError.database("create session affected no row") }
            let roundTrip = try R20SQLite.scalarInt64(db, "SELECT COUNT(*) FROM sessions WHERE id = ? AND memory_enabled = ?", operation: "verify created session") { stmt in
                guard r20BindText(stmt, 1, id) == SQLITE_OK, sqlite3_bind_int(stmt, 2, memoryEnabled ? 1 : 0) == SQLITE_OK else {
                    throw R20StorageError.database("verify created session bind")
                }
            }
            guard roundTrip == 1 else { throw R20StorageError.database("created session did not round-trip") }
            if isEphemeralStore {
                guard let privateExpiresAt, privateExpiresAt.timeIntervalSince1970.isFinite else {
                    throw R20StorageError.sessionClosed
                }
                let deadline = privateExpiresAt.timeIntervalSince1970
                guard deadline > now.timeIntervalSince1970 else { throw R20StorageError.expired }
                let policy = try R20SQLite.prepare(db, "INSERT INTO r20_private_session (session_id, expires_at) VALUES (?, ?)", operation: "register private deadline")
                guard r20BindText(policy, 1, id) == SQLITE_OK,
                      sqlite3_bind_double(policy, 2, deadline) == SQLITE_OK else {
                    sqlite3_finalize(policy)
                    throw R20StorageError.database("bind private deadline")
                }
                try R20SQLite.stepDone(policy, db, operation: "register private deadline")
            }
        }
        if let committedGeneration { mutationGenerations[id] = committedGeneration }
        if isEphemeralStore {
            if let privateExpiresAt { privateDeadlineEpoch = privateExpiresAt.timeIntervalSince1970 }
        }
        invalidateSessionListCache()
        return session
    }

    private static func r20OptionalParent(_ db: OpaquePointer?, id: String) throws -> String? {
        let stmt = try R20SQLite.prepare(db, "SELECT parent_session_id FROM sessions WHERE id = ?", operation: "parent cycle probe")
        defer { sqlite3_finalize(stmt) }
        guard r20BindText(stmt, 1, id) == SQLITE_OK else { throw R20StorageError.database("parent probe bind") }
        let rc = sqlite3_step(stmt)
        if rc == SQLITE_DONE { return nil }
        guard rc == SQLITE_ROW else { throw R20SQLite.error(db, "parent probe step") }
        return r20ColumnText(stmt, 0)
    }

    func getSessionChecked(id: String) throws -> ChatSession? {
        guard let db else { throw R20StorageError.databaseClosed }
        let stmt = try R20SQLite.prepare(db, "SELECT id, title, model_id, created_at, updated_at, category, source, pinned_at, folder_id, parent_session_id, parent_tool_use_id FROM sessions WHERE id = ?", operation: "get session")
        defer { sqlite3_finalize(stmt) }
        guard r20BindText(stmt, 1, id) == SQLITE_OK else { throw R20StorageError.database("get session bind") }
        let rc = sqlite3_step(stmt)
        if rc == SQLITE_DONE { return nil }
        guard rc == SQLITE_ROW else { throw R20SQLite.error(db, "get session step") }
        guard let rowID = r20ColumnText(stmt, 0), let model = r20ColumnText(stmt, 2) else { throw R20StorageError.database("session row missing required fields") }
        var session = ChatSession(id: rowID, title: r20ColumnText(stmt, 1), category: r20ColumnText(stmt, 5), modelId: model, createdAt: Date(timeIntervalSince1970: sqlite3_column_double(stmt, 3)), updatedAt: Date(timeIntervalSince1970: sqlite3_column_double(stmt, 4)), source: r20ColumnText(stmt, 6))
        if sqlite3_column_type(stmt, 7) != SQLITE_NULL { session.pinnedAt = Date(timeIntervalSince1970: sqlite3_column_double(stmt, 7)) }
        session.folderId = r20ColumnText(stmt, 8)
        session.parentSessionId = r20ColumnText(stmt, 9)
        session.parentToolUseId = r20ColumnText(stmt, 10)
        return session
    }

    /// Truthful raw preference result. Missing row is nil, not default-on.
    func getSessionMemoryPreferenceChecked(id: String) throws -> Bool? {
        guard let db else { throw R20StorageError.databaseClosed }
        let stmt = try R20SQLite.prepare(db, "SELECT memory_enabled FROM sessions WHERE id = ?", operation: "read memory preference")
        defer { sqlite3_finalize(stmt) }
        guard r20BindText(stmt, 1, id) == SQLITE_OK else { throw R20StorageError.database("memory preference bind") }
        let rc = sqlite3_step(stmt)
        if rc == SQLITE_DONE { return nil }
        guard rc == SQLITE_ROW else { throw R20SQLite.error(db, "memory preference step") }
        return sqlite3_column_int(stmt, 0) != 0
    }

    /// Updates the raw session preference (not the device-wide effective gate).
    /// No sync, UI or cache mutation runs unless the write transaction commits.
    func setMemoryEnabledChecked(sessionId: String, enabled: Bool) throws {
        guard let db else { throw R20StorageError.databaseClosed }
        if !isEphemeralStore, R20PrivateRootLocator.mayBelongToPrivateDomain(id: sessionId) {
            throw R20StorageError.invalidArgument("ordinary store cannot mutate private or ambiguous session identity")
        }
        if isEphemeralStore, closedForPrivateDomain { throw R20StorageError.sessionClosed }
        var committed = false
        try R20SQLite.withImmediateTransaction(db) { db in
            if isEphemeralStore {
                let deadline = try Self.privateDeadline(db, sessionId: sessionId)
                guard deadline > Date().timeIntervalSince1970 else { throw R20StorageError.expired }
            }
            let stmt = try R20SQLite.prepare(db, "UPDATE sessions SET memory_enabled = ? WHERE id = ?", operation: "update memory preference")
            do {
                guard sqlite3_bind_int(stmt, 1, enabled ? 1 : 0) == SQLITE_OK,
                      r20BindText(stmt, 2, sessionId) == SQLITE_OK else {
                    sqlite3_finalize(stmt)
                    throw R20StorageError.database("update memory preference bind")
                }
            } catch { sqlite3_finalize(stmt); throw error }
            try R20SQLite.stepDone(stmt, db, operation: "update memory preference")
            guard sqlite3_changes(db) == 1 else { throw R20StorageError.notFound }
            committed = true
        }
        guard committed else { throw R20StorageError.database("preference write not committed") }
        invalidateSessionListCache(sessionId: sessionId)
    }

    // MARK: - Protected message append

    /// All-or-nothing checked append. A private store never calls markDirty or
    /// emits ordinary notifications. The ordinary implementation still uses
    /// existing atomic message/dirty/preview bookkeeping and only updates memory
    /// after SQLite COMMIT. No raw history is pruned by this entry point.
    func appendMessageChecked(_ message: RawMessage, expectedHandle: SessionHandle, at suppliedNow: Date = Date()) async throws -> Bool {
        guard isEphemeralStore, !closedForPrivateDomain,
              expectedHandle.domain == .ephemeral, expectedHandle.id == message.sessionId,
              SessionGenerationStore.shared.isCurrent(expectedHandle) else {
            throw R20StorageError.generationStale
        }
        guard let deadline = privateDeadlineEpoch, deadline.isFinite else { throw R20StorageError.sessionClosed }
        guard Date().timeIntervalSince1970 < deadline else { throw R20StorageError.expired }
        switch appendMessagesResult([message], expectedHandle: expectedHandle) {
        case .success: return true
        case .failure(let error): throw error
        }
    }

    /// Metadata counterpart to the checked append for the VM's rollback
    /// baseline. A closed, retired or foreign private store returns no facts
    /// and cannot trigger the ordinary actor's read path.
    func r20WriteStats(for handle: SessionHandle) async -> (count: Int, maxSortOrder: Int)? {
        guard isEphemeralStore, !closedForPrivateDomain,
              handle.domain == .ephemeral,
              SessionGenerationStore.shared.isCurrent(handle),
              let db else { return nil }
        do {
            let count = try R20SQLite.scalarInt64(db, "SELECT COUNT(*) FROM messages WHERE session_id = ?", operation: "private write count") { stmt in
                guard r20BindText(stmt, 1, handle.id) == SQLITE_OK else { throw R20StorageError.database("private write count bind") }
            }
            let maxOrder = try R20SQLite.scalarInt64(db, "SELECT COALESCE(MAX(sort_order), -1) FROM messages WHERE session_id = ?", operation: "private write max order") { stmt in
                guard r20BindText(stmt, 1, handle.id) == SQLITE_OK else { throw R20StorageError.database("private write order bind") }
            }
            let deadline = try Self.privateDeadline(db, sessionId: handle.id)
            guard Date().timeIntervalSince1970 < deadline else { return nil }
            return (Int(count), Int(maxOrder))
        } catch { return nil }
    }
}
