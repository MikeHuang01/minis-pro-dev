import Foundation
import SQLite3
import os.log

private let logger = AppLogger(category: "ChatStore")

/// Failures the D4 restore write reports as THROWS rather than folding into a
/// `RestoreOutcome` case.
///
/// Kept separate from `RestoreOutcome` on purpose: D2/D3 rework that enum in
/// parallel, and a `throws` path needs no new case here. Integration only has
/// to catch this and count it (see `BackupImporter.importChats`).
enum BackupRestoreWriteError: LocalizedError {
    case sessionRunning(String)
    case sqlite(String)

    var errorDescription: String? {
        switch self {
        case .sessionRunning(let sid):
            return "Session \(sid.prefix(8)) is running; restore skipped it"
        case .sqlite(let what):
            return "Restore write failed: \(what)"
        }
    }
}

// MARK: - D4 · Backup-fidelity store API
//
// Three things live here, all in one place so the exporter and the importer
// share exactly one definition of each:
//
//  1. `loadMessagesForBackup(sessionId:)` — the DEDICATED export query. It is
//     `loadMessages` plus the two columns the normal load path has no use for
//     but a faithful backup must not lose:
//       * `messages.updated_at` — the real modification time, which
//         `updateMessageParts` bumps on every in-place edit. `loadMessages`
//         doesn't select it, which is why the old exporter could only write
//         `createdAt` and an edit inside the same second was invisible to a
//         later restore.
//       * `messages.error_info` — read only so the caller can see it exists;
//         it is deliberately NOT put on the wire (device-local semantics).
//     Ordering matches `loadMessages` exactly — `(sort_order, created_at, id)`
//     — so export order and restore order are the same total order.
//
//  2. `restoreMessageFromBackup(...)` — the D4 restore write. It is a true
//     UPDATE/INSERT column list, NOT `INSERT OR REPLACE`:
//       * every column the package carries is written;
//       * `error_info` is never in either statement, so a local row keeps its
//         existing value and a newly inserted row gets NULL (the schema's
//         "no error" state);
//       * `reasoning_echo` is written only when the package value passed the
//         gate; otherwise the local value survives untouched;
//       * `updated_at` and `sort_order` always come from the package.
//     Idempotent by the same LWW key the caller computes from
//     `BackupMessageRecord.resolvedUpdatedAt`.
//
//  3. `messageRowState(id:)` — a small read used by tests and by the restore
//     report to prove what actually landed (updated_at, error_info,
//     reasoning_echo), rather than trusting the in-memory value.

extension ChatStore {

    /// One row of the backup export query.
    struct BackupMessageRow {
        let message: RawMessage
        /// True modification time (`messages.updated_at`), nil when the column
        /// is NULL on a row that predates the migration.
        let updatedAt: Date?
        /// Present only so the caller can log/compare; never exported.
        let errorInfo: String?
    }

    /// Dedicated export read. Never used by the UI path, so adding columns here
    /// cannot change rendering.
    func loadMessagesForBackup(sessionId: String) -> [BackupMessageRow] {
        let sql = """
            SELECT id, session_id, role, parts_json, created_at, token_usage,
                   reasoning_content, stream_interrupt_count, sort_order,
                   error_info, model_id, model_display_name, provider_type,
                   provider_instance_id, reasoning_echo, updated_at
            FROM messages WHERE session_id = ?
            ORDER BY sort_order ASC, created_at ASC, id ASC
        """
        var stmt: OpaquePointer?
        var rows: [BackupMessageRow] = []
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            let err = sqlite3_errmsg(db).map { String(cString: $0) } ?? "unknown"
            logger.error("[ChatStore.loadMessagesForBackup] prepare FAILED sid=\(sessionId.prefix(8)): \(err)")
            sqlite3_finalize(stmt)
            return []
        }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, (sessionId as NSString).utf8String, -1, nil)

        while sqlite3_step(stmt) == SQLITE_ROW {
            let id = String(cString: sqlite3_column_text(stmt, 0))
            let sessId = String(cString: sqlite3_column_text(stmt, 1))
            let roleStr = String(cString: sqlite3_column_text(stmt, 2))
            let partsStr = String(cString: sqlite3_column_text(stmt, 3))
            let createdAt = Date(timeIntervalSince1970: sqlite3_column_double(stmt, 4))
            let usageStr = sqlite3_column_text(stmt, 5).map { String(cString: $0) }
            guard let role = MessageRole(rawValue: roleStr) else { continue }

            let parts: [ContentPart]
            if let data = partsStr.data(using: .utf8) {
                parts = (try? JSONDecoder().decode([ContentPart].self, from: data)) ?? []
            } else {
                parts = []
            }
            let tokenUsage: StoredTokenUsage?
            if let usageData = usageStr?.data(using: .utf8) {
                tokenUsage = try? JSONDecoder().decode(StoredTokenUsage.self, from: usageData)
            } else {
                tokenUsage = nil
            }

            var msg = RawMessage(
                id: id, sessionId: sessId, role: role, parts: parts,
                createdAt: createdAt, tokenUsage: tokenUsage,
                reasoningContent: sqlite3_column_text(stmt, 6).map { String(cString: $0) },
                streamInterruptCount: Int(sqlite3_column_int64(stmt, 7)))
            msg.sortOrder = Int(sqlite3_column_int64(stmt, 8))
            msg.errorInfo = sqlite3_column_text(stmt, 9).map { String(cString: $0) }
            msg.modelId = sqlite3_column_text(stmt, 10).map { String(cString: $0) }
            msg.modelDisplayName = sqlite3_column_text(stmt, 11).map { String(cString: $0) }
            msg.providerType = sqlite3_column_text(stmt, 12).map { String(cString: $0) }
            msg.providerInstanceId = sqlite3_column_text(stmt, 13).map { String(cString: $0) }
            msg.reasoningEchoJSON = sqlite3_column_text(stmt, 14).map { String(cString: $0) }

            let updatedAt: Date? = sqlite3_column_type(stmt, 15) == SQLITE_NULL
                ? nil
                : Date(timeIntervalSince1970: sqlite3_column_double(stmt, 15))
            rows.append(BackupMessageRow(message: msg,
                                         updatedAt: updatedAt,
                                         errorInfo: msg.errorInfo))
        }
        return rows
    }

    /// Row state AFTER a restore write — the ground truth a test or report
    /// should assert on. Returns nil when no row exists.
    struct MessageRowState: Equatable {
        let updatedAt: Date?
        let errorInfo: String?
        let reasoningEchoJSON: String?
        let sortOrder: Int
        let partsJSON: String
    }

    func messageRowState(id: String) -> MessageRowState? {
        let sql = """
            SELECT updated_at, error_info, reasoning_echo, sort_order, parts_json
            FROM messages WHERE id = ?
        """
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return nil }
        sqlite3_bind_text(stmt, 1, (id as NSString).utf8String, -1, nil)
        guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
        func text(_ i: Int32) -> String? {
            sqlite3_column_text(stmt, i).map { String(cString: $0) }
        }
        let updatedAt: Date? = sqlite3_column_type(stmt, 0) == SQLITE_NULL
            ? nil : Date(timeIntervalSince1970: sqlite3_column_double(stmt, 0))
        return MessageRowState(updatedAt: updatedAt,
                               errorInfo: text(1),
                               reasoningEchoJSON: text(2),
                               sortOrder: Int(sqlite3_column_int64(stmt, 3)),
                               partsJSON: text(4) ?? "")
    }

    /// D4 restore write. See the file header for the exact field policy.
    ///
    /// - Parameters:
    ///   - updatedAt: the LWW key, already resolved by the caller from the
    ///     package (`BackupMessageRecord.resolvedUpdatedAt`). Never "now".
    ///   - reasoningEchoJSON: the ALREADY-VALIDATED echo
    ///     (`BackupMessageRecord.validatedReasoningEchoForRestore`). `nil` means
    ///     "the package has nothing safe to contribute" → a local value is
    ///     preserved; on INSERT the column is left NULL.
    func restoreMessageFromBackup(id: String, sessionId: String, role: String,
                                  partsJson: String, createdAt: Date,
                                  tokenUsageJson: String?, sortOrder: Int,
                                  reasoningContent: String?, streamInterruptCount: Int,
                                  updatedAt: Date,
                                  modelId: String?, modelDisplayName: String?,
                                  providerType: String?, providerInstanceId: String?,
                                  reasoningEchoJSON: String?) throws -> RestoreOutcome {
        // Single tested write path shared with D2/D3's permission and dirty-mark
        // checks. The SQL lives in restoreMessage: one UPSERT lists the real
        // fields, never touches error_info, and uses COALESCE for the optional
        // reasoning echo so an absent/untrusted package value cannot erase a
        // valid local echo. This wrapper only translates enum failures into
        // throws for the D5 streaming caller.
        let outcome = restoreMessage(
            id: id, sessionId: sessionId, role: role, partsJson: partsJson,
            createdAt: createdAt, tokenUsageJson: tokenUsageJson, sortOrder: sortOrder,
            reasoningContent: reasoningContent, streamInterruptCount: streamInterruptCount,
            updatedAt: updatedAt, modelId: modelId, modelDisplayName: modelDisplayName,
            providerType: providerType, providerInstanceId: providerInstanceId,
            reasoningEchoJSON: reasoningEchoJSON)
        switch outcome {
        case .skippedRunning:
            throw BackupRestoreWriteError.sessionRunning(sessionId)
        case .failed(let reason):
            throw BackupRestoreWriteError.sqlite(reason)
        default:
            return outcome
        }
    }

#if DEBUG
    // MARK: - Test seams
    //
    // These exist ONLY so the D4 fidelity tests can reproduce, byte-for-byte,
    // what `updateMessageParts` and the error-persist path do to a row without
    // instantiating a view model. They are not called from app code.

    /// Mirrors `updateMessageParts`'s row effect: rewrite `parts_json` and set
    /// `updated_at` to `date`, leaving every device-local column alone.
    func rewritePartsForTesting(messageId: String, partsJSON: String,
                                updatedAt date: Date) -> Bool {
        let sql = "UPDATE messages SET parts_json = ?, updated_at = ?, part_flags = \(Self.partFlagsSQLExpr("?1")) WHERE id = ?"
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return false }
        sqlite3_bind_text(stmt, 1, (partsJSON as NSString).utf8String, -1, nil)
        sqlite3_bind_double(stmt, 2, date.timeIntervalSince1970)
        sqlite3_bind_text(stmt, 3, (messageId as NSString).utf8String, -1, nil)
        return sqlite3_step(stmt) == SQLITE_DONE
    }

    /// Mirrors what the error-persist path writes to `messages.error_info`.
    func setErrorInfoForTesting(messageId: String, text: String?) -> Bool {
        let sql = "UPDATE messages SET error_info = ? WHERE id = ?"
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return false }
        bindOptionalText(stmt, index: 1, value: text)
        sqlite3_bind_text(stmt, 2, (messageId as NSString).utf8String, -1, nil)
        return sqlite3_step(stmt) == SQLITE_DONE
    }
#endif
}
