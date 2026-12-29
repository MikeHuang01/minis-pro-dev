import Foundation
import SQLite3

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
}
