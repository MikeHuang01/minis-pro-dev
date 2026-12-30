import Foundation
import SQLite3

/// A short-lived, one-shot capability. No transcript, ordinary database row,
/// or shared media is created by taking a snapshot. Use the same connection
/// for both PRAGMA data_version reads: values from different connections are
/// NOT comparable. No SQLite lock is held over an actor hop.
final class R22KeepSnapshot: @unchecked Sendable {
    let handle: SessionHandle
    let count: Int
    fileprivate let target: String
    fileprivate let expiry: Double
    fileprivate let version: Int64
    fileprivate let sourceURL: URL
    private let lock = NSLock()
    private var connection: OpaquePointer?

    fileprivate init(_ db: OpaquePointer, sourceURL: URL, owner: SessionHandle,
                     count: Int, target: String, expiry: Double, version: Int64) {
        self.connection = db
        self.sourceURL = sourceURL
        self.handle = owner
        self.count = count
        self.target = target
        self.expiry = expiry
        self.version = version
    }

    fileprivate func take() throws -> OpaquePointer {
        lock.lock(); defer { lock.unlock() }
        guard let db = connection else { throw R20StorageError.sessionClosed }
        connection = nil
        return db
    }

    fileprivate func validate() throws {
        try Task.checkCancellation()
        guard Date().timeIntervalSince1970 < expiry else { throw R20StorageError.expired }
        guard SessionGenerationStore.shared.isCurrent(handle),
              FileManager.default.fileExists(atPath: sourceURL.path) else { throw R20StorageError.generationStale }
    }

    deinit { if let connection { sqlite3_close(connection) } }
}

// R20 domain routing. Ordinary callers keep using ChatStore.shared. Private
// operations must carry the lease from R20EphemeralStore, never fall back here.
extension ChatStore {
    enum R20WriteResult: Error, Equatable {
        case committed
        case rejected
        case databaseFailure
    }

    /// R20 tool batch commit is a single SQLite transaction. The caller only
    /// publishes the rows and marks confirmations delivered after `.committed`.
    func r20CommitToolBatch(plan: R20ToolBatchPlan,
                            assistant: RawMessage,
                            results: RawMessage) -> R20WriteResult {
        guard let db, plan.accepts(
            assistantSession: assistant.sessionId, assistantID: assistant.id,
            uses: assistant.parts.compactMap { if case .toolUse(let use) = $0 { return use.toolUseId }; return nil },
            resultSession: results.sessionId, resultID: results.id,
            results: results.parts.compactMap { if case .toolResult(let result) = $0 { return result.toolUseId }; return nil }
        ), assistant.id == plan.assistantID, results.id == plan.resultID else { return .rejected }
        guard sqlite3_get_autocommit(db) != 0 else { return .rejected }
        let handle = plan.key.turn.handle
        if handle.domain == .ephemeral {
            guard SessionGenerationStore.shared.isCurrent(handle),
                  isEphemeralStore, !closedForPrivateDomain,
                  handle.id == assistant.sessionId, handle.id == results.sessionId else { return .rejected }
        } else {
            guard !isEphemeralStore, SessionGenerationStore.shared.isCurrent(handle),
                  handle.id == assistant.sessionId, handle.id == results.sessionId else { return .rejected }
        }
        if let committed = mutationGenerations[handle.id], committed != handle.generation { return .rejected }
        var committedPrivatePair = false
        do {
            try R20SQLite.withImmediateTransaction(db) { db in
                // The same durable generation is rechecked in the transaction.
                let storedGeneration = try R20SQLite.scalarInt64(db, "SELECT generation FROM r20_session_fences WHERE session_id = ?", operation: "batch generation lookup") { stmt in
                    guard r20BindText(stmt, 1, handle.id) == SQLITE_OK else { throw R20StorageError.database("batch fence bind") }
                }
                if storedGeneration != 0 && (storedGeneration <= 0 || UInt64(storedGeneration) != handle.generation) { throw R20StorageError.generationStale }
                if isEphemeralStore {
                    let deadline = try Self.privateDeadline(db, sessionId: handle.id)
                    guard Date().timeIntervalSince1970 < deadline else { throw R20StorageError.expired }
                }
                // Check the durable tombstone in the SAME transaction that writes.
                for message in [assistant, results] {
                    let tombstone = try R20SQLite.scalarInt64(
                        db, "SELECT COUNT(*) FROM deleted_session_tombstones WHERE session_id = ?",
                        operation: "R20 batch check tombstone"
                    ) { stmt in
                        guard r20BindText(stmt, 1, message.sessionId) == SQLITE_OK else { throw R20StorageError.database("batch bind tombstone") }
                    }
                    guard tombstone == 0 else { throw R20StorageError.sessionClosed }
                    let exists = try R20SQLite.scalarInt64(
                        db, "SELECT COUNT(*) FROM sessions WHERE id = ?",
                        operation: "R20 batch check session"
                    ) { stmt in
                        guard r20BindText(stmt, 1, message.sessionId) == SQLITE_OK else { throw R20StorageError.database("batch bind session") }
                    }
                    guard exists == 1 else { throw R20StorageError.notFound }
                    guard try !r20BatchRowExists(message.id, in: db) else { throw R20StorageError.database("reserved row already exists") }
                }
                let next = try r20NextBatchSortOrder(sessionId: assistant.sessionId, db: db)
                let append = try R20SQLite.prepare(
                    db,
                    "INSERT INTO messages (id, session_id, role, parts_json, created_at, token_usage, sort_order, reasoning_content, stream_interrupt_count, updated_at, error_info, part_flags, model_id, model_display_name, provider_type, provider_instance_id, reasoning_echo) VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)",
                    operation: "R20 prepare batch append"
                )
                for (offset, message) in [assistant, results].enumerated() {
                    sqlite3_reset(append)
                    sqlite3_clear_bindings(append)
                    guard let encodedParts = Self.r20EncodedJSON(message.parts),
                          r20BindText(append, 1, message.id) == SQLITE_OK,
                          r20BindText(append, 2, message.sessionId) == SQLITE_OK,
                          r20BindText(append, 3, message.role.rawValue) == SQLITE_OK,
                          r20BindText(append, 4, encodedParts) == SQLITE_OK,
                          sqlite3_bind_double(append, 5, message.createdAt.timeIntervalSince1970) == SQLITE_OK,
                          Self.r20BindOptionalText(append, 6, Self.r20StoredUsageJSON(message.tokenUsage)),
                          sqlite3_bind_int64(append, 7, Int64(next + offset)) == SQLITE_OK,
                          Self.r20BindOptionalText(append, 8, message.reasoningContent),
                          sqlite3_bind_int(append, 9, Int32(clamping: message.streamInterruptCount)) == SQLITE_OK,
                          sqlite3_bind_double(append, 10, message.createdAt.timeIntervalSince1970) == SQLITE_OK,
                          Self.r20BindOptionalText(append, 11, message.errorInfo),
                          sqlite3_bind_int64(append, 12, Int64(Self.partFlags(for: message.parts))) == SQLITE_OK,
                          Self.r20BindOptionalText(append, 13, message.modelId),
                          Self.r20BindOptionalText(append, 14, message.modelDisplayName),
                          Self.r20BindOptionalText(append, 15, message.providerType),
                          Self.r20BindOptionalText(append, 16, message.providerInstanceId),
                          Self.r20BindOptionalText(append, 17, message.reasoningEchoJSON) else {
                        sqlite3_finalize(append)
                        throw R20StorageError.database("R20 bind batch row")
                    }
                    guard sqlite3_step(append) == SQLITE_DONE else {
                        sqlite3_finalize(append)
                        throw R20StorageError.database("R20 step batch row")
                    }
                }
                sqlite3_finalize(append)
                guard sqlite3_changes(db) > 0 else { throw R20StorageError.database("batch affected no rows") }
                if isEphemeralStore { try r20UpdatePrivatePairPreview(assistant: assistant, results: results, db: db, firstSortOrder: next) }
                committedPrivatePair = true
            }
            if committedPrivatePair {
                let id = assistant.sessionId
                invalidateSessionListCache(sessionId: id)
                noteMessageWrite(sessionIds: [id], reason: "r20CommitToolBatch")
                if !isEphemeralStore { scheduleSyncSendIfNeeded() }
            }
            return .committed
        } catch {
            return .databaseFailure
        }
    }

    /// Update the denormalized preview in the same private transaction as the
    /// pair. Ordinary preview code is not routed through private media/UI paths.
    private func r20UpdatePrivatePairPreview(assistant: RawMessage, results: RawMessage, db: OpaquePointer, firstSortOrder base: Int) throws {
        var text = ""
        for (offset, message) in [assistant, results].enumerated() {
            let json = try Self.r20EncodedJSON(message.parts) ?? "[]"
            let extracted = extractTextFromPartsJSON(json) ?? ""
            if !extracted.isEmpty {
                if !text.isEmpty { text += "\n" }
                text += extracted
            }
            let sql = "UPDATE sessions SET preview_text = ?, preview_sort_order = ? WHERE id = ? AND (preview_sort_order IS NULL OR ? >= preview_sort_order OR preview_sort_order > (SELECT MAX(sort_order) FROM messages WHERE session_id = ?))"
            let stmt = try R20SQLite.prepare(db, sql, operation: "private batch preview")
            guard r20BindText(stmt, 1, text) == SQLITE_OK,
                  sqlite3_bind_int64(stmt, 2, Int64(base + offset)) == SQLITE_OK,
                  r20BindText(stmt, 3, message.sessionId) == SQLITE_OK,
                  sqlite3_bind_int64(stmt, 4, Int64(base + offset)) == SQLITE_OK,
                  r20BindText(stmt, 5, message.sessionId) == SQLITE_OK else {
                sqlite3_finalize(stmt)
                throw R20StorageError.database("bind private batch preview")
            }
            try R20SQLite.stepDone(stmt, db, operation: "private batch preview")
        }
    }

    private func r20BatchRowExists(_ id: String, in db: OpaquePointer) throws -> Bool {
        try R20SQLite.scalarInt64(db, "SELECT COUNT(*) FROM messages WHERE id = ?", operation: "R20 reserved id") { stmt in
            guard r20BindText(stmt, 1, id) == SQLITE_OK else { throw R20StorageError.database("batch bind reserved id") }
        } != 0
    }

    private func r20NextBatchSortOrder(sessionId: String, db: OpaquePointer) throws -> Int {
        let value = try R20SQLite.scalarInt64(db, "SELECT COALESCE(MAX(sort_order), -1) + 1 FROM messages WHERE session_id = ?", operation: "R20 batch order") { stmt in
            guard r20BindText(stmt, 1, sessionId) == SQLITE_OK else { throw R20StorageError.database("batch bind order") }
        }
        guard value >= 0, value < Int64(Int32.max) else { throw R20StorageError.database("batch order exhausted") }
        return Int(value)
    }

    private static func r20EncodedJSON<T: Encodable>(_ value: T) -> String? {
        guard let data = try? JSONEncoder().encode(value) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    private static func r20StoredUsageJSON(_ usage: StoredTokenUsage?) -> String? {
        guard let usage else { return nil }
        return r20EncodedJSON(usage)
    }

    private static func r20BindOptionalText(_ stmt: OpaquePointer?, _ index: Int32, _ value: String?) -> Bool {
        if let value { return r20BindText(stmt, index, value) == SQLITE_OK }
        return sqlite3_bind_null(stmt, index) == SQLITE_OK
    }

    /// Durable private-only mirror of the absolute deadline. The public actor
    /// calls setPrivateDeadline after its authority accepted the new value.
    nonisolated static func privateDeadline(_ db: OpaquePointer?, sessionId: String) throws -> Double {
        let stmt = try R20SQLite.prepare(db, "SELECT expires_at FROM r20_private_session WHERE session_id = ?", operation: "private deadline lookup")
        defer { sqlite3_finalize(stmt) }
        guard r20BindText(stmt, 1, sessionId) == SQLITE_OK else { throw R20StorageError.database("private deadline bind") }
        let rc = sqlite3_step(stmt)
        guard rc == SQLITE_ROW else { throw R20StorageError.sessionClosed }
        let value = sqlite3_column_double(stmt, 0)
        guard value.isFinite, value > 0 else { throw R20StorageError.sessionClosed }
        return value
    }

    func setPrivateDeadline(_ deadline: Date, for handle: SessionHandle) throws {
        guard isEphemeralStore, !closedForPrivateDomain, handle.domain == .ephemeral else { throw R20StorageError.sessionClosed }
        guard let db else { throw R20StorageError.databaseClosed }
        let epoch = deadline.timeIntervalSince1970
        guard epoch.isFinite, epoch > 0 else { throw R20StorageError.invalidArgument("invalid private deadline") }
        try R20SQLite.withImmediateTransaction(db) { db in
            guard try Self.privateDeadline(db, sessionId: handle.id) > 0 else { throw R20StorageError.expired }
            let stmt = try R20SQLite.prepare(db, "UPDATE r20_private_session SET expires_at = ? WHERE session_id = ?", operation: "update private deadline")
            guard sqlite3_bind_double(stmt, 1, epoch) == SQLITE_OK,
                  r20BindText(stmt, 2, handle.id) == SQLITE_OK else {
                sqlite3_finalize(stmt)
                throw R20StorageError.database("bind private deadline")
            }
            try R20SQLite.stepDone(stmt, db, operation: "update private deadline")
            guard sqlite3_changes(db) == 1 else { throw R20StorageError.notFound }
        }
        privateDeadlineEpoch = epoch
    }

    /// Commit-acknowledged presenter generation for this root's clear/delete
    /// fence. The actor mirrors it into the durable private lifecycle record;
    /// no late callback for an older generation is authorized afterwards.
    func committedPrivateWriteGeneration(sessionId: String) -> UInt64? {
        guard isEphemeralStore, let db, !closedForPrivateDomain else { return nil }
        guard let raw = try? R20SQLite.scalarInt64(db, "SELECT generation FROM r20_session_fences WHERE session_id = ?", operation: "read committed private generation", bind: { stmt in
            guard r20BindText(stmt, 1, sessionId) == SQLITE_OK else { throw R20StorageError.database("private generation bind") }
        }), raw > 0 else { return nil }
        return UInt64(raw)
    }

    // MARK: - Explicit, user-confirmed transition to an ordinary conversation

    /// Reserve an ordinary UUID in the PRIVATE store only. Reopening this
    /// source after a crash cannot create a second ordinary copy. A conflicting
    /// UUID is rejected, never treated as proof that another import succeeded.
    func r22KeepSnapshot(for handle: SessionHandle) throws -> R22KeepSnapshot {
        guard isEphemeralStore, handle.isEphemeral, !closedForPrivateDomain, let db,
              SessionGenerationStore.shared.isCurrent(handle), !closingMutationSessions.contains(handle.id),
              let deadline = privateDeadlineEpoch, deadline > Date().timeIntervalSince1970,
              try Self.privateDeadline(db, sessionId: handle.id) == deadline,
              !R20StoragePaths.isSymbolicLink(dbURL) else { throw R20StorageError.sessionClosed }
        try Task.checkCancellation()
        let destination = try R20SQLite.withImmediateTransaction(db) { conn -> String in
            try R20SQLite.execute(conn, "CREATE TABLE IF NOT EXISTS r22_keep_destination (slot INTEGER PRIMARY KEY CHECK(slot=1), id TEXT NOT NULL)", operation: "prepare keep destination")
            let read = try R20SQLite.prepare(conn, "SELECT id FROM r22_keep_destination WHERE slot=1", operation: "read keep destination")
            defer { sqlite3_finalize(read) }
            switch sqlite3_step(read) {
            case SQLITE_ROW:
                guard let value = r20ColumnText(read, 0), UUID(uuidString: value) != nil,
                      value.lowercased() != handle.id.lowercased() else { throw R20StorageError.sessionClosed }
                return value
            case SQLITE_DONE:
                let id = UUID().uuidString
                let insert = try R20SQLite.prepare(conn, "INSERT INTO r22_keep_destination(slot,id) VALUES(1,?)", operation: "reserve keep destination")
                guard r20BindText(insert, 1, id) == SQLITE_OK else {
                    sqlite3_finalize(insert); throw R20StorageError.database("keep destination binding")
                }
                try R20SQLite.stepDone(insert, conn, operation: "reserve keep destination")
                return id
            default: throw R20StorageError.database("keep destination lookup")
            }
        }
        var reader: OpaquePointer?
        guard sqlite3_open_v2(dbURL.path, &reader, SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX, nil) == SQLITE_OK,
              let source = reader else {
            if let reader { sqlite3_close(reader) }
            throw R20StorageError.databaseClosed
        }
        do {
            let version = try R20SQLite.scalarInt64(source, "PRAGMA data_version", operation: "keep version")
            let count = try Self.r22Count(source, table: "messages", id: handle.id)
            guard count > 0, version > 0 else { throw R20StorageError.notFound }
            return R22KeepSnapshot(source, sourceURL: dbURL, owner: handle, count: count,
                                   target: destination, expiry: deadline, version: version)
        } catch {
            sqlite3_close(source)
            throw error
        }
    }

    private static func r22Count(_ db: OpaquePointer, table: String, id: String) throws -> Int {
        let count = try R20SQLite.scalarInt64(db, "SELECT COUNT(*) FROM \(table) WHERE session_id=?", operation: "count keep rows") { stmt in
            guard r20BindText(stmt, 1, id) == SQLITE_OK else { throw R20StorageError.database("keep count binding") }
        }
        return Int(count)
    }

    /// Copy the SQLite values, not UI bubbles or a decoded/re-encoded message.
    /// This retains unknown JSON keys, model attribution, error rows, reasoning
    /// echoes, hidden tool carriers, sort order and nullable modification dates.
    private func r22CopyRows(_ snapshot: R22KeepSnapshot, source: OpaquePointer,
                             target: OpaquePointer, markers: Bool,
                             messageIDs: inout [String: String]) throws -> Int {
        let kind = markers ? "CompactMarker" : "Message"
        let table = markers ? "compact_markers" : "messages"
        let columns = markers
            ? "id,session_id,summary,first_kept_sort_order,compacted_count,created_at,ui_boundary_sort_order,boundary_message_id,first_kept_message_id,last_compacted_message_id,version"
            : "id,session_id,role,parts_json,created_at,token_usage,sort_order,reasoning_content,stream_interrupt_count,updated_at,error_info,part_flags,model_id,model_display_name,provider_type,provider_instance_id,reasoning_echo"
        let order = markers ? "created_at,id" : "sort_order,created_at,id"
        let read = try R20SQLite.prepare(source, "SELECT \(columns) FROM \(table) WHERE session_id=? ORDER BY \(order)", operation: "read keep rows")
        defer { sqlite3_finalize(read) }
        guard r20BindText(read, 1, snapshot.handle.id) == SQLITE_OK else { throw R20StorageError.database("keep source binding") }
        let fields = sqlite3_column_count(read)
        let params = Array(repeating: "?", count: Int(fields)).joined(separator: ",")
        let write = try R20SQLite.prepare(target, "INSERT INTO \(table) (\(columns)) VALUES (\(params))", operation: "insert keep rows")
        defer { sqlite3_finalize(write) }
        var count = 0
        var pending = Set<String>()
        var previousPosition: (order: Int64, created: Double)?
        let decoder = JSONDecoder()
        while true {
            try snapshot.validate()
            let rc = sqlite3_step(read)
            if rc == SQLITE_DONE { break }
            guard rc == SQLITE_ROW, let old = r20ColumnText(read, 0), !old.isEmpty else { throw R20StorageError.database("keep source row") }
            let new = UUID().uuidString
            guard sqlite3_reset(write) == SQLITE_OK, sqlite3_clear_bindings(write) == SQLITE_OK,
                  r20BindText(write, 1, new) == SQLITE_OK, r20BindText(write, 2, snapshot.target) == SQLITE_OK else {
                throw R20StorageError.database("keep IDs")
            }
            for column in 2..<fields {
                let index = column + 1
                if markers, (7...9).contains(column), sqlite3_column_type(read, column) != SQLITE_NULL {
                    guard let oldAnchor = r20ColumnText(read, column), let mapped = messageIDs[oldAnchor],
                          r20BindText(write, index, mapped) == SQLITE_OK else { throw R20StorageError.database("keep dangling marker") }
                } else {
                    guard let value = sqlite3_column_value(read, column), sqlite3_bind_value(write, index, value) == SQLITE_OK else {
                        throw R20StorageError.database("keep row value")
                    }
                }
            }
            if !markers {
                // IDs break ties in the persisted ordering. Re-keying two rows
                // tied on both other columns could silently reverse a tool pair.
                let order = sqlite3_column_int64(read, 6)
                let created = sqlite3_column_double(read, 4)
                guard created.isFinite,
                      previousPosition?.order != order || previousPosition?.created != created else {
                    throw R20StorageError.database("keep ambiguous message order")
                }
                previousPosition = (order, created)
                guard let roleText = r20ColumnText(read, 2), let role = MessageRole(rawValue: roleText),
                      let json = r20ColumnText(read, 3), let parts = try? decoder.decode([ContentPart].self, from: Data(json.utf8)),
                      messageIDs[old] == nil else { throw R20StorageError.database("keep malformed message") }
                if role == .assistant, !pending.isEmpty { throw R20StorageError.database("keep incomplete tool batch") }
                for part in parts {
                    switch part {
                    case .text: break
                    case .mediaRef: throw R20StorageError.invalidArgument("private media cannot be transferred")
                    case .toolUse(let use):
                        guard role == .assistant, !use.toolUseId.isEmpty, pending.insert(use.toolUseId).inserted else {
                            throw R20StorageError.database("keep duplicate tool call")
                        }
                    case .toolResult(let result):
                        guard role == .user, pending.remove(result.toolUseId) != nil,
                              result.mediaRef == nil, result.snapshot?.mediaRef == nil else {
                            throw R20StorageError.invalidArgument("incomplete or media-bearing tool result")
                        }
                    }
                }
                guard sqlite3_bind_int64(write, 12, Int64(Self.partFlags(for: parts))) == SQLITE_OK else {
                    throw R20StorageError.database("keep flags")
                }
                messageIDs[old] = new
            }
            guard sqlite3_step(write) == SQLITE_DONE, sqlite3_changes(target) == 1,
                  markDirty(recordType: kind, recordId: new, scheduleSend: false) else { throw R20StorageError.database("keep row insertion") }
            count += 1
        }
        guard pending.isEmpty else { throw R20StorageError.database("keep unfinished tool batch") }
        return count
    }

    /// The caller owns explicit consent, the idle lease and post-commit source
    /// deletion. No source row or file is deleted here, even on COMMIT failure.
    func r22Keep(snapshot: R22KeepSnapshot, modelID: String, memoryEnabled: Bool) throws -> String {
        guard !isEphemeralStore, let db, snapshot.handle.isEphemeral,
              !modelID.utf8.contains(0), !snapshot.target.isEmpty else { throw R20StorageError.sessionClosed }
        try snapshot.validate()
        let source = try snapshot.take()
        defer { sqlite3_close(source) }
        // A reserved lock freezes edits through destination COMMIT. No await,
        // no lock held while waiting for confirmation, no ATTACH or raw WAL copy.
        try R20SQLite.execute(source, "BEGIN IMMEDIATE", operation: "freeze keep source")
        defer { sqlite3_exec(source, "ROLLBACK", nil, nil, nil) }
        guard try R20SQLite.scalarInt64(source, "PRAGMA data_version", operation: "keep version check") == snapshot.version,
              try R20SQLite.scalarInt64(source, "SELECT COUNT(*) FROM sessions WHERE id=? AND parent_session_id IS NULL", operation: "verify keep source", bind: { stmt in
                  guard r20BindText(stmt, 1, snapshot.handle.id) == SQLITE_OK else { throw R20StorageError.database("keep session source binding") }
              }) == 1,
              try Self.privateDeadline(source, sessionId: snapshot.handle.id) == snapshot.expiry else {
            throw R20StorageError.generationStale
        }
        let id = snapshot.target
        let markerCount = try Self.r22Count(source, table: "compact_markers", id: snapshot.handle.id)
        try R20SQLite.withImmediateTransaction(db) { target in
            try snapshot.validate()
            let check = try Self.r22Count(target, table: "deleted_session_tombstones", id: id)
            guard check == 0 else { throw R20StorageError.sessionClosed }
            let create = try R20SQLite.prepare(target, "INSERT INTO sessions (id,model_id,created_at,updated_at,memory_enabled) VALUES(?,?,?,?,?)", operation: "keep session")
            let now = Date().timeIntervalSince1970
            guard r20BindText(create, 1, id) == SQLITE_OK, r20BindText(create, 2, modelID) == SQLITE_OK,
                  sqlite3_bind_double(create, 3, now) == SQLITE_OK, sqlite3_bind_double(create, 4, now) == SQLITE_OK,
                  sqlite3_bind_int(create, 5, memoryEnabled ? 1 : 0) == SQLITE_OK else {
                sqlite3_finalize(create); throw R20StorageError.database("keep session binding")
            }
            try R20SQLite.stepDone(create, target, operation: "keep session insert")
            var map: [String: String] = [:]
            guard try r22CopyRows(snapshot, source: source, target: target, markers: false, messageIDs: &map) == snapshot.count,
                  try r22CopyRows(snapshot, source: source, target: target, markers: true, messageIDs: &map) == markerCount,
                  try Self.r22Count(target, table: "messages", id: id) == snapshot.count,
                  try Self.r22Count(target, table: "compact_markers", id: id) == markerCount,
                  recomputeStoredPreview(sessionId: id),
                  markDirty(recordType: "Session", recordId: id, scheduleSend: false) else { throw R20StorageError.database("keep verification") }
            try snapshot.validate()
        }
        invalidateSessionListCache()
        noteMessageWrite(sessionIds: [id], reason: "keep")
        scheduleSyncSendIfNeeded()
        return id
    }
}
