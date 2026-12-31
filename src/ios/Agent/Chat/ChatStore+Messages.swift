//
//  ChatStore+Messages.swift
//  Minis - chat persistence (Agent/Chat)
//
//  ChatStore, message CRUD: append (single / batch), load, interrupted-tail
//  detection, delete, update parts, delete after a point.
//
//  Map of the ChatStore files: ChatStore.swift.
//

import Foundation
import SQLite3
import SwiftAnthropic
import UIKit
import os.log

private let logger = AppLogger(category: "ChatStore")

/// Convenience used by the R17 D1 Bool adapter and the R19.2 UI call sites.
/// Kept in the app target so `Result.isSuccess` does not depend on XCTest-only
/// helpers (a test-file extension is not compiled into the app).
extension Result {
    var isSuccess: Bool {
        if case .success = self { return true }
        return false
    }
}

/// R17 D1: the single place message parts / usage are encoded before a write.
/// Factored out so the "encoding fails before any SQL runs" contract can be
/// exercised directly with a throwing `Encodable` in tests.
enum R17MessageWriteCoding {
    enum CodingError: Error { case invalidUTF8 }

    static func encodeJSON<T: Encodable>(_ value: T) throws -> String {
        let data = try JSONEncoder().encode(value)
        guard let json = String(data: data, encoding: .utf8) else {
            throw CodingError.invalidUTF8
        }
        return json
    }
}

private struct R17PreparedMessage {
    let message: RawMessage
    let partsJSON: String
    let usageJSON: String?
    let partFlags: Int
}

struct R20PreparedMessage: Sendable {
    let message: RawMessage
    let partsJSON: String
    let usageJSON: String?
    let partFlags: Int
}

enum R20MessageCoding {
    static func prepare(_ messages: [RawMessage]) throws -> [R20PreparedMessage] {
        var prepared: [R20PreparedMessage] = []
        prepared.reserveCapacity(messages.count)
        for message in messages {
            do {
                let partsJSON = try R17MessageWriteCoding.encodeJSON(message.parts)
                let usageJSON: String? = try message.tokenUsage.map { try R17MessageWriteCoding.encodeJSON($0) }
                prepared.append(R20PreparedMessage(message: message, partsJSON: partsJSON, usageJSON: usageJSON, partFlags: ChatStore.partFlags(for: message.parts)))
            } catch {
                throw R20StorageError.invalidArgument("message JSON encoding failed")
            }
        }
        return prepared
    }
}

private struct R17AppendOutcome {
    let committed: Bool
    let changedSessions: Set<String>
    let notifySessions: Set<String>
    static let failed = R17AppendOutcome(committed: false, changedSessions: [], notifySessions: [])
}

private struct R17StoredMessageContent {
    let sessionId: String
    let role: String
    let partsJSON: String?
    let tokenUsageJSON: String?
    let reasoningContent: String?
    let streamInterruptCount: Int
    let errorInfo: String?
    let modelId: String?
    let modelDisplayName: String?
    let providerType: String?
    let providerInstanceId: String?
    let reasoningEchoJSON: String?
}

/// R19.2 P2: one decoded page of display rows plus the metadata the caller
/// needs to decide whether to request an older page.
///
/// `@unchecked Sendable` mirrors `PreparedDisplayHistory`: every field is an
/// immutable value type, they simply predate `Sendable` conformance.
struct DisplayHistoryStorePage: @unchecked Sendable {
    /// Rows in canonical ASCENDING `(sort_order, created_at, id)` order — the
    /// order the UI renders and the order `loadMessages` would have returned
    /// for this slice.
    let messages: [RawMessage]
    /// Descriptors for the SAME rows, index-aligned, used by the pure
    /// `DisplayHistoryPagePolicy` to turn-align the page.
    let descriptors: [DisplayHistoryRowDescriptor]
    /// True when at least one row exists strictly before the oldest returned
    /// row (the caller can ask for another page).
    let hasEarlier: Bool
    /// R19.6 P2: COMPLETE persisted row count of the session (not the page /
    /// window size). Consumers that label a compact divider or a fold boundary
    /// use this / the persisted marker count instead of counting loaded rows.
    let totalRowCount: Int
    /// R19.6 P2: stable keyset anchor of the oldest returned row. Present even
    /// when a single turn exceeds the lookback ceiling and the page had to be
    /// cut mid-turn; the next page keys off this cursor, never a row index.
    let boundaryCursor: DisplayHistoryCursor?
    /// True only when the lookback ceiling cut a single oversized turn before
    /// any visible turn boundary was reached.
    let startsMidTurn: Bool

    init(messages: [RawMessage],
         descriptors: [DisplayHistoryRowDescriptor],
         hasEarlier: Bool,
         totalRowCount: Int = 0,
         boundaryCursor: DisplayHistoryCursor? = nil,
         startsMidTurn: Bool = false) {
        self.messages = messages
        self.descriptors = descriptors
        self.hasEarlier = hasEarlier
        self.totalRowCount = totalRowCount
        self.boundaryCursor = boundaryCursor
        self.startsMidTurn = startsMidTurn
    }
}

/// R19.2 D1: why an in-place `updateMessageParts` did not commit. The Bool
/// wrapper `updateMessageParts` keeps its R17 contract; this typed result lets a
/// caller (edit / tool-part refinement / error stamping) keep the EXACT local
/// change for a local-only replay instead of believing the row was saved.
enum MessagePartsUpdateError: Error, Equatable {
    /// The row does not exist (or the session could not be resolved for it).
    case targetRowMissing
    /// `parts` could not be encoded before any SQL ran.
    case encodingFailed
    /// BEGIN IMMEDIATE / COMMIT / ROLLBACK bookkeeping failed.
    case transactionFailed
    /// prepare / bind / step failed inside the transaction.
    case writeFailed(step: Int32, finalize: Int32, changes: Int32)
    /// The row UPDATE committed nothing, or the same-transaction bookkeeping
    /// (dirty mark, stored-preview recompute) failed and the whole write rolled
    /// back.
    case bookkeepingFailed
}

extension ChatStore {
    // MARK: - Message CRUD

    @discardableResult
    func appendMessage(_ message: RawMessage) -> Bool {
        if isEphemeralStore { return appendProtectedMessages([message]) }
        return appendMessages([message])
    }

    /// Batch-insert multiple messages in a single SQLite transaction.
    /// This reduces disk I/O by coalescing multiple writes into one fsync.
    /// Returns true only after COMMIT; on any failure the transaction is
    /// rolled back and no in-memory state / notification is touched.
    @discardableResult
    func appendMessages(_ messages: [RawMessage]) -> Bool {
        if isEphemeralStore { return appendProtectedMessages(messages) }
        guard !messages.isEmpty else { return true }
        let outcome = performAppendMessages(messages)
        guard outcome.committed else { return false }
        finishCommittedAppendOutcome(outcome)
        return true
    }

    /// State published only after a durable append COMMIT. Ordinary stores keep
    /// the existing sync/prune/notification behavior; a private root has no
    /// sync scheduling or background prune, and never emits ordinary UI hints.
    private func finishCommittedAppendOutcome(_ outcome: R17AppendOutcome) {
        if !outcome.changedSessions.isEmpty {
            noteMessageWrite(sessionIds: outcome.changedSessions, reason: "appendMessages")
        }
        for sessionId in outcome.changedSessions { invalidateSessionListCache(sessionId: sessionId) }
        if !isEphemeralStore {
            for sessionId in outcome.changedSessions {
                pendingSyncSessionIds.insert(sessionId)
                pruneOldMessages(sessionId: sessionId)
            }
            if !outcome.changedSessions.isEmpty { scheduleSyncSendIfNeeded() }
            for sessionId in outcome.notifySessions {
                NotificationCenter.default.post(name: .sessionDidUpdate, object: sessionId)
            }
        } else {
            for id in outcome.changedSessions {
                Task { @MainActor in
                    NotificationCenter.default.post(name: .r24PrivateLineChanged, object: id)
                }
            }
        }
    }

    /// Result-returning ordinary and private append. For ordinary sessions the
    /// existing commit bookkeeping is retained; a failure never reaches the UI
    /// or sync after-COMMIT hooks.
    func appendMessagesResult(_ messages: [RawMessage], expectedHandle: SessionHandle? = nil) -> Result<Void, R20StorageError> {
        if let expectedHandle {
            guard isEphemeralStore, expectedHandle.domain == .ephemeral, !closedForPrivateDomain,
                  SessionGenerationStore.shared.isCurrent(expectedHandle),
                  expectedHandle.generation == (mutationGenerations[expectedHandle.id].map({ $0 + 1 }) ?? expectedHandle.generation) else {
                return .failure(.sessionClosed)
            }
            guard let deadline = privateDeadlineEpoch, deadline.isFinite else { return .failure(.sessionClosed) }
            guard Date().timeIntervalSince1970 < deadline else { return .failure(.expired) }
            for message in messages where message.sessionId != expectedHandle.id { return .failure(.invalidArgument("message belongs to another session")) }
        } else if isEphemeralStore {
            return .failure(.invalidArgument("private append requires an explicit handle"))
        }
        guard !messages.isEmpty else { return .success(()) }
        let outcome = performAppendMessages(messages)
        guard outcome.committed else { return .failure(.database("message append did not commit")) }
        finishCommittedAppendOutcome(outcome)
        return .success(())
    }

    @discardableResult
    private func appendProtectedMessages(_ messages: [RawMessage]) -> Bool {
        guard !closedForPrivateDomain else { return false }
        guard let deadline = privateDeadlineEpoch, deadline.isFinite,
              Date().timeIntervalSince1970 < deadline else { return false }
        let outcome = performAppendMessages(messages)
        guard outcome.committed else { return false }
        finishCommittedAppendOutcome(outcome)
        return true
    }

    /// The transactional half of `appendMessages`. Performs SQLite and
    /// dictionary-backed DB work only; memory mutations, pruning, sync wakeup
    /// and notifications stay in the caller after COMMIT.
    private func performAppendMessages(_ messages: [RawMessage]) -> R17AppendOutcome {
        guard db != nil else {
            logger.error("[Store] appendMessages failed: database is closed")
            return .failed
        }
        // Drop assistant messages that carry no content the model could echo back —
        // a stream that aborts before producing any text or tool_use leaves an
        // assistant row with empty parts. On the next turn DeepSeek/OpenAI-compat
        // servers reject that history with `400 content or tool_calls must be set`.
        let filtered = messages.filter { msg in
            guard msg.role == .assistant else { return true }
            return msg.parts.contains { part in
                switch part {
                case .text(let s): return !s.isEmpty
                case .toolUse, .toolResult, .mediaRef: return true
                }
            }
        }
        guard !filtered.isEmpty else {
            logger.info("[Store] appendMessages: all messages dropped after empty-assistant filter")
            return R17AppendOutcome(committed: true, changedSessions: [], notifySessions: [])
        }
        let firstSid = filtered.first?.sessionId.prefix(8) ?? "?"
        logger.info("[Store] appendMessages enter count=\(filtered.count) dbOpen=true sid=\(firstSid)")

        // Encode and validate the whole batch BEFORE the first SQL statement, so
        // an encoding error cannot leave a half-written batch or touch the DB.
        var prepared: [R17PreparedMessage] = []
        prepared.reserveCapacity(filtered.count)
        for message in filtered {
            do {
                let partsJSON = try R17MessageWriteCoding.encodeJSON(message.parts)
                var usageJSON: String? = nil
                if let usage = message.tokenUsage {
                    usageJSON = try R17MessageWriteCoding.encodeJSON(usage)
                }
                prepared.append(R17PreparedMessage(
                    message: message,
                    partsJSON: partsJSON,
                    usageJSON: usageJSON,
                    // [T-ios-listsessions-part-flags] derived from the parts we just encoded.
                    partFlags: Self.partFlags(for: message.parts)
                ))
            } catch {
                logger.error("[Store] appendMessages encode failed sid=\(message.sessionId.prefix(8)) mid=\(message.id.prefix(8)): \(error)")
                return .failed
            }
        }

        let sql = """
            INSERT INTO messages (id, session_id, role, parts_json, created_at, token_usage, sort_order, reasoning_content, stream_interrupt_count, updated_at, error_info, part_flags, model_id, model_display_name, provider_type, provider_instance_id, reasoning_echo)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
        """

        guard beginWriteTransaction() else { return .failed }

        // Re-check inside the short write transaction, not only at UI entry.
        // A closing/expired private store is rejected before the first INSERT.
        if isEphemeralStore {
            guard !closedForPrivateDomain else {
                rollbackWriteTransaction()
                return .failed
            }
            do {
                guard try Self.privateDeadline(db, sessionId: filtered[0].sessionId) > Date().timeIntervalSince1970 else {
                    rollbackWriteTransaction()
                    return .failed
                }
            } catch {
                rollbackWriteTransaction()
                return .failed
            }
            syncZoneName = ""
        }

        var insertedSessions = Set<String>()
        var notifySessions = Set<String>()
        var succeeded = true

        for item in prepared {
            let message = item.message
            notifySessions.insert(message.sessionId)
            if isEphemeralStore {
                do {
                    guard try Self.privateDeadline(db, sessionId: message.sessionId) > Date().timeIntervalSince1970 else {
                        succeeded = false
                        break
                    }
                } catch {
                    succeeded = false
                    break
                }
            }

            // Duplicate id: same session + same content is an idempotent replay
            // (skip the INSERT); anything else is a real conflict that fails
            // and rolls back the entire batch. Never use INSERT OR REPLACE: it
            // would silently overwrite a different row and change its sort_order.
            var lookupFailed = false
            let existing = fetchStoredMessageContent(id: message.id, failed: &lookupFailed)
            if lookupFailed {
                logger.error("[Store] appendMessages duplicate lookup failed mid=\(message.id.prefix(8))")
                succeeded = false
                break
            }
            if let existing {
                if replayMatches(existing, prepared: item) {
                    logger.info("[Store] appendMessages idempotent replay sid=\(message.sessionId.prefix(8)) mid=\(message.id.prefix(8))")
                    continue
                }
                logger.error("[Store] appendMessages duplicate id with different content mid=\(message.id.prefix(8)) sid=\(message.sessionId.prefix(8))")
                succeeded = false
                break
            }

            guard let sortOrder = nextSortOrderChecked(sessionId: message.sessionId) else {
                logger.error("[Store] appendMessages nextSortOrder failed sid=\(message.sessionId.prefix(8))")
                succeeded = false
                break
            }

            var stmt: OpaquePointer?
            let prepRC = sqlite3_prepare_v2(db, sql, -1, &stmt, nil)
            guard prepRC == SQLITE_OK else {
                let errMsg = String(cString: sqlite3_errmsg(db))
                logger.error("[Store] INSERT prepare failed rc=\(prepRC) sid=\(message.sessionId.prefix(8)) err=\(errMsg)")
                sqlite3_finalize(stmt)
                succeeded = false
                break
            }
            let bindsOK = Self.bindTextChecked(stmt, at: 1, value: message.id)
                && Self.bindTextChecked(stmt, at: 2, value: message.sessionId)
                && Self.bindTextChecked(stmt, at: 3, value: message.role.rawValue)
                && Self.bindTextChecked(stmt, at: 4, value: item.partsJSON)
                && Self.bindDoubleChecked(stmt, at: 5, value: message.createdAt.timeIntervalSince1970)
                && Self.bindOptionalTextChecked(stmt, at: 6, value: item.usageJSON)
                && Self.bindInt64Checked(stmt, at: 7, value: Int64(sortOrder))
                && Self.bindOptionalTextChecked(stmt, at: 8, value: message.reasoningContent)
                && Self.bindInt64Checked(stmt, at: 9, value: Int64(message.streamInterruptCount))
                && Self.bindDoubleChecked(stmt, at: 10, value: message.createdAt.timeIntervalSince1970)
                && Self.bindOptionalTextChecked(stmt, at: 11, value: message.errorInfo)  // [T-error-persist-ios]
                && Self.bindInt64Checked(stmt, at: 12, value: Int64(item.partFlags))  // [T-ios-listsessions-part-flags]
                // [T-token-attribution-snapshot] Written from the message the
                // caller built, which carries the model that actually served
                // the turn. Never re-read from the session here — failover can
                // already have repointed it.
                && Self.bindOptionalTextChecked(stmt, at: 13, value: message.modelId)
                && Self.bindOptionalTextChecked(stmt, at: 14, value: message.modelDisplayName)
                && Self.bindOptionalTextChecked(stmt, at: 15, value: message.providerType)
                && Self.bindOptionalTextChecked(stmt, at: 16, value: message.providerInstanceId)
                // [T-responses-echo-persist]
                && Self.bindOptionalTextChecked(stmt, at: 17, value: message.reasoningEchoJSON)
            guard bindsOK else {
                let errMsg = String(cString: sqlite3_errmsg(db))
                logger.error("[Store] INSERT bind failed sid=\(message.sessionId.prefix(8)) mid=\(message.id.prefix(8)) err=\(errMsg)")
                sqlite3_finalize(stmt)
                succeeded = false
                break
            }
            let stepRC = sqlite3_step(stmt)
            let finRC = sqlite3_finalize(stmt)
            guard stepRC == SQLITE_DONE && finRC == SQLITE_OK else {
                let errMsg = String(cString: sqlite3_errmsg(db))
                logger.error("[Store] INSERT step failed rc=\(stepRC) fin=\(finRC) sid=\(message.sessionId.prefix(8)) mid=\(message.id.prefix(8)) so=\(sortOrder) err=\(errMsg)")
                succeeded = false
                break
            }
            logger.info("[Store] INSERT ok sid=\(message.sessionId.prefix(8)) mid=\(message.id.prefix(8)) so=\(sortOrder) role=\(message.role.rawValue)")

            // [T-ios-listsessions-perf] Fold this message into the session's
            // stored preview while its parts and sort_order are in hand — the
            // work listSessions used to redo for every session on every
            // refresh. Inside the same transaction as the INSERT, so the row
            // and its preview can never disagree after a crash.
            let previewOK = updateStoredPreview(
                sessionId: message.sessionId, parts: message.parts,
                partsJSON: item.partsJSON, role: message.role, sortOrder: sortOrder
            )
            guard previewOK else {
                logger.error("[Store] preview update failed sid=\(message.sessionId.prefix(8)) mid=\(message.id.prefix(8))")
                succeeded = false
                break
            }

            // Always write dirty mark to DB immediately (crash-safe).
            // Private roots have no sync authority: no Message dirty rows are
            // written, including if a stale caller tried to set a sync zone.
            if !isEphemeralStore {
                let messageDirtyOK = markDirty(recordType: "Message", recordId: message.id, scheduleSend: false)
                guard messageDirtyOK else {
                    logger.error("[Store] dirty mark failed for Message mid=\(message.id.prefix(8))")
                    succeeded = false
                    break
                }
            }

            insertedSessions.insert(message.sessionId)
        }

        // Touch + dirty-mark each session whose rows were actually inserted, once.
        if succeeded {
            for sessionId in insertedSessions {
                guard touchSessionChecked(sessionId) else {
                    logger.error("[Store] touchSession failed sid=\(sessionId.prefix(8))")
                    succeeded = false
                    break
                }
                if !isEphemeralStore {
                    guard markDirty(recordType: "Session", recordId: sessionId, scheduleSend: false) else {
                        logger.error("[Store] dirty mark failed for Session sid=\(sessionId.prefix(8))")
                        succeeded = false
                        break
                    }
                }
            }
        }

        // SQLite is the only authority on the result of COMMIT. Do not return
        // a success value when sqlite3_exec(COMMIT) failed (disk full / I/O).
        if succeeded {
            guard commitWriteTransaction() else { return .failed }
            if isEphemeralStore { return R17AppendOutcome(committed: true, changedSessions: [], notifySessions: []) }
            return R17AppendOutcome(committed: true, changedSessions: insertedSessions, notifySessions: notifySessions)
        }
        rollbackWriteTransaction()
        return .failed
    }

    // MARK: - Checked write helpers (R17 D1)

    private func beginWriteTransaction() -> Bool {
        if sqlite3_exec(db, "BEGIN IMMEDIATE TRANSACTION", nil, nil, nil) == SQLITE_OK {
            return true
        }
        logger.error("[Store] BEGIN IMMEDIATE failed rc=\(sqlite3_errcode(db)) err=\(String(cString: sqlite3_errmsg(db)))")
        return false
    }

    private func commitWriteTransaction() -> Bool {
        let rc = sqlite3_exec(db, "COMMIT", nil, nil, nil)
        if rc == SQLITE_OK { return true }
        logger.error("[Store] COMMIT failed rc=\(rc) err=\(String(cString: sqlite3_errmsg(db)))")
        if sqlite3_get_autocommit(db) == 0 {
            rollbackWriteTransaction()
        }
        return false
    }

    private func rollbackWriteTransaction() {
        let rc = sqlite3_exec(db, "ROLLBACK", nil, nil, nil)
        if rc != SQLITE_OK {
            logger.error("[Store] ROLLBACK failed rc=\(rc) err=\(String(cString: sqlite3_errmsg(db)))")
        }
    }

    private func nextSortOrderChecked(sessionId: String) -> Int? {
        let sql = "SELECT COALESCE(MAX(sort_order), -1) + 1 FROM messages WHERE session_id = ?"
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            logger.error("[Store] nextSortOrder prepare failed sid=\(sessionId.prefix(8))")
            return nil
        }
        guard Self.bindTextChecked(stmt, at: 1, value: sessionId) else {
            logger.error("[Store] nextSortOrder bind failed sid=\(sessionId.prefix(8))")
            return nil
        }
        guard sqlite3_step(stmt) == SQLITE_ROW else {
            logger.error("[Store] nextSortOrder step failed sid=\(sessionId.prefix(8))")
            return nil
        }
        return Int(sqlite3_column_int64(stmt, 0))
    }

    private func touchSessionChecked(_ sessionId: String) -> Bool {
        let sql = "UPDATE sessions SET updated_at = ? WHERE id = ?"
        var stmt: OpaquePointer?
        let prepRC = sqlite3_prepare_v2(db, sql, -1, &stmt, nil)
        guard prepRC == SQLITE_OK else {
            logger.error("[Store] touchSession prepare failed rc=\(prepRC) sid=\(sessionId.prefix(8))")
            sqlite3_finalize(stmt)
            return false
        }
        let bindsOK = Self.bindDoubleChecked(stmt, at: 1, value: Date().timeIntervalSince1970)
            && Self.bindTextChecked(stmt, at: 2, value: sessionId)
        guard bindsOK else {
            logger.error("[Store] touchSession bind failed sid=\(sessionId.prefix(8))")
            sqlite3_finalize(stmt)
            return false
        }
        let stepRC = sqlite3_step(stmt)
        let finRC = sqlite3_finalize(stmt)
        if stepRC != SQLITE_DONE || finRC != SQLITE_OK {
            logger.error("[Store] touchSession step failed rc=\(stepRC) fin=\(finRC) sid=\(sessionId.prefix(8))")
            return false
        }
        return true
    }

    private func fetchStoredMessageContent(id: String, failed: inout Bool) -> R17StoredMessageContent? {
        failed = false
        let sql = """
            SELECT session_id, role, parts_json, token_usage, reasoning_content, stream_interrupt_count,
                   error_info, model_id, model_display_name, provider_type, provider_instance_id, reasoning_echo
            FROM messages WHERE id = ?
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            logger.error("[Store] duplicate lookup prepare failed mid=\(id.prefix(8))")
            sqlite3_finalize(stmt)
            failed = true
            return nil
        }
        defer { sqlite3_finalize(stmt) }
        guard Self.bindTextChecked(stmt, at: 1, value: id) else {
            logger.error("[Store] duplicate lookup bind failed mid=\(id.prefix(8))")
            failed = true
            return nil
        }
        let rc = sqlite3_step(stmt)
        if rc == SQLITE_DONE { return nil }
        guard rc == SQLITE_ROW else {
            logger.error("[Store] duplicate lookup step failed rc=\(rc) mid=\(id.prefix(8))")
            failed = true
            return nil
        }
        return R17StoredMessageContent(
            sessionId: Self.colTextOpt(stmt, 0) ?? "",
            role: Self.colTextOpt(stmt, 1) ?? "",
            partsJSON: Self.colTextOpt(stmt, 2),
            tokenUsageJSON: Self.colTextOpt(stmt, 3),
            reasoningContent: Self.colTextOpt(stmt, 4),
            streamInterruptCount: Int(sqlite3_column_int64(stmt, 5)),
            errorInfo: Self.colTextOpt(stmt, 6),
            modelId: Self.colTextOpt(stmt, 7),
            modelDisplayName: Self.colTextOpt(stmt, 8),
            providerType: Self.colTextOpt(stmt, 9),
            providerInstanceId: Self.colTextOpt(stmt, 10),
            reasoningEchoJSON: Self.colTextOpt(stmt, 11)
        )
    }

    /// True only when an existing row with this id is the same logical message
    /// (same session, role, parts and persisted metadata). `sort_order`,
    /// `created_at` and `updated_at` are assigned by the store, not content.
    private func replayMatches(_ stored: R17StoredMessageContent, prepared item: R17PreparedMessage) -> Bool {
        let message = item.message
        guard stored.sessionId == message.sessionId,
              stored.role == message.role.rawValue,
              stored.reasoningContent == message.reasoningContent,
              stored.streamInterruptCount == message.streamInterruptCount,
              stored.errorInfo == message.errorInfo,
              stored.modelId == message.modelId,
              stored.modelDisplayName == message.modelDisplayName,
              stored.providerType == message.providerType,
              stored.providerInstanceId == message.providerInstanceId,
              stored.reasoningEchoJSON == message.reasoningEchoJSON
        else { return false }

        guard let storedPartsJSON = stored.partsJSON,
              let storedPartsData = storedPartsJSON.data(using: .utf8),
              let storedParts = try? JSONDecoder().decode([ContentPart].self, from: storedPartsData),
              storedParts == message.parts
        else { return false }

        if let storedUsageJSON = stored.tokenUsageJSON {
            guard let storedUsageData = storedUsageJSON.data(using: .utf8),
                  let storedUsage = try? JSONDecoder().decode(StoredTokenUsage.self, from: storedUsageData),
                  let messageUsage = message.tokenUsage,
                  storedUsage == messageUsage
            else { return false }
        } else if message.tokenUsage != nil {
            return false
        }
        return true
    }

    /// Diagnostic helper: returns (count, maxSortOrder) for a session. Used to detect
    /// silent write failures where appendMessage returns but the DB row never lands.
    func sessionWriteStats(sessionId: String) -> (count: Int, maxSortOrder: Int) {
        let sql = "SELECT COUNT(*), COALESCE(MAX(sort_order), -1) FROM messages WHERE session_id = ?"
        var stmt: OpaquePointer?
        var count = 0
        var maxSo = -1
        if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK {
            sqlite3_bind_text(stmt, 1, (sessionId as NSString).utf8String, -1, nil)
            if sqlite3_step(stmt) == SQLITE_ROW {
                count = Int(sqlite3_column_int64(stmt, 0))
                maxSo = Int(sqlite3_column_int64(stmt, 1))
            }
        }
        sqlite3_finalize(stmt)
        return (count, maxSo)
    }

    func loadMessages(sessionId: String) -> [RawMessage] {
        let totalStart = CFAbsoluteTimeGetCurrent()
        let sql = """
            SELECT id, session_id, role, parts_json, created_at, token_usage, reasoning_content, stream_interrupt_count, sort_order, error_info, model_id, model_display_name, provider_type, provider_instance_id, reasoning_echo
            FROM messages WHERE session_id = ? ORDER BY sort_order ASC, created_at ASC, id ASC
        """
        var stmt: OpaquePointer?
        var messages: [RawMessage] = []
        var jsonDecodeTime: Double = 0

        let prepareResult = sqlite3_prepare_v2(db, sql, -1, &stmt, nil)
        if prepareResult == SQLITE_OK {
            sqlite3_bind_text(stmt, 1, (sessionId as NSString).utf8String, -1, nil)

            while sqlite3_step(stmt) == SQLITE_ROW {
                let id = String(cString: sqlite3_column_text(stmt, 0))
                let sessId = String(cString: sqlite3_column_text(stmt, 1))
                let roleStr = String(cString: sqlite3_column_text(stmt, 2))
                let partsStr = String(cString: sqlite3_column_text(stmt, 3))
                let createdAt = Date(timeIntervalSince1970: sqlite3_column_double(stmt, 4))
                let usageStr = sqlite3_column_text(stmt, 5).map { String(cString: $0) }

                guard let role = MessageRole(rawValue: roleStr) else { continue }

                let decodeStart = CFAbsoluteTimeGetCurrent()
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
                jsonDecodeTime += CFAbsoluteTimeGetCurrent() - decodeStart

                let reasoningContent = sqlite3_column_text(stmt, 6).map { String(cString: $0) }

                let streamInterruptCount = Int(sqlite3_column_int64(stmt, 7))
                let sortOrder = Int(sqlite3_column_int64(stmt, 8))
                let errorInfo = sqlite3_column_text(stmt, 9).map { String(cString: $0) }  // [T-error-persist-ios]
                var msg = RawMessage(
                    id: id, sessionId: sessId, role: role, parts: parts,
                    createdAt: createdAt, tokenUsage: tokenUsage,
                    reasoningContent: reasoningContent,
                    streamInterruptCount: streamInterruptCount
                )
                msg.sortOrder = sortOrder
                msg.errorInfo = errorInfo
                // [T-token-attribution-snapshot] Hydrated because backup export
                // serializes RawMessage straight through — dropping these here
                // would silently strip attribution from every exported package.
                msg.modelId = sqlite3_column_text(stmt, 10).map { String(cString: $0) }
                msg.modelDisplayName = sqlite3_column_text(stmt, 11).map { String(cString: $0) }
                // [T-responses-echo-persist] Rehydrate the native reasoning
                // head so a reopened session can replay REAL server-minted ids
                // instead of falling back to the id-less placeholder.
                msg.reasoningEchoJSON = sqlite3_column_text(stmt, 14).map { String(cString: $0) }
                msg.providerType = sqlite3_column_text(stmt, 12).map { String(cString: $0) }
                msg.providerInstanceId = sqlite3_column_text(stmt, 13).map { String(cString: $0) }
                messages.append(msg)
            }
        } else {
            let errMsg = sqlite3_errmsg(db).map { String(cString: $0) } ?? "unknown"
            logger.error("[ChatStore.loadMessages] sqlite3_prepare_v2 FAILED for session \(sessionId): \(errMsg) (code=\(prepareResult))")
            // Fallback: try simpler query without newer migration columns
            sqlite3_finalize(stmt)
            stmt = nil
            let fallbackSql = """
                SELECT id, session_id, role, parts_json, created_at, token_usage
                FROM messages WHERE session_id = ? ORDER BY sort_order ASC, created_at ASC, id ASC
            """
            if sqlite3_prepare_v2(db, fallbackSql, -1, &stmt, nil) == SQLITE_OK {
                logger.info("[ChatStore.loadMessages] Fallback query succeeded for session \(sessionId)")
                sqlite3_bind_text(stmt, 1, (sessionId as NSString).utf8String, -1, nil)
                while sqlite3_step(stmt) == SQLITE_ROW {
                    let id = String(cString: sqlite3_column_text(stmt, 0))
                    let sessId = String(cString: sqlite3_column_text(stmt, 1))
                    let roleStr = String(cString: sqlite3_column_text(stmt, 2))
                    let partsStr = String(cString: sqlite3_column_text(stmt, 3))
                    let createdAt = Date(timeIntervalSince1970: sqlite3_column_double(stmt, 4))
                    let usageStr = sqlite3_column_text(stmt, 5).map { String(cString: $0) }

                    guard let role = MessageRole(rawValue: roleStr) else { continue }

                    let decodeStart = CFAbsoluteTimeGetCurrent()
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
                    jsonDecodeTime += CFAbsoluteTimeGetCurrent() - decodeStart

                    messages.append(RawMessage(
                        id: id, sessionId: sessId, role: role, parts: parts,
                        createdAt: createdAt, tokenUsage: tokenUsage,
                        reasoningContent: nil,
                        streamInterruptCount: 0
                    ))
                }
            } else {
                let fallbackErr = sqlite3_errmsg(db).map { String(cString: $0) } ?? "unknown"
                logger.error("[ChatStore.loadMessages] Fallback query ALSO FAILED for session \(sessionId): \(fallbackErr)")
            }
        }
        sqlite3_finalize(stmt)

        let totalElapsed = (CFAbsoluteTimeGetCurrent() - totalStart) * 1000
        let jsonElapsed = jsonDecodeTime * 1000
        // Only report loads that are actually slow. This fired on every
        // loadMessages regardless of duration, and the overwhelming majority are
        // a few milliseconds — noise that buries the outliers worth seeing.
        if totalElapsed > 20 {
            logger.info("[ChatStore.loadMessages] \(sessionId) — \(messages.count) messages in \(String(format: "%.1f", totalElapsed))ms (JSON decode: \(String(format: "%.1f", jsonElapsed))ms, SQL+IO: \(String(format: "%.1f", totalElapsed - jsonElapsed))ms)")
        }

        // DIAG: Detect sortOrder anomalies (duplicates, gaps). Small cost — O(n) scan.
        // loadMessages doesn't populate sortOrder on RawMessage, so re-query it.
        var sortOrders: [Int] = []
        let soSql = "SELECT sort_order FROM messages WHERE session_id = ? ORDER BY sort_order ASC, created_at ASC, id ASC"
        var soStmt: OpaquePointer?
        if sqlite3_prepare_v2(db, soSql, -1, &soStmt, nil) == SQLITE_OK {
            sqlite3_bind_text(soStmt, 1, (sessionId as NSString).utf8String, -1, nil)
            while sqlite3_step(soStmt) == SQLITE_ROW {
                sortOrders.append(Int(sqlite3_column_int64(soStmt, 0)))
            }
        }
        sqlite3_finalize(soStmt)
        if !sortOrders.isEmpty {
            let uniq = Set(sortOrders)
            let dupCount = sortOrders.count - uniq.count
            let minSo = sortOrders.first!
            let maxSo = sortOrders.last!
            let expectedIfDense = maxSo - minSo + 1
            let gaps = expectedIfDense - sortOrders.count
            if dupCount > 0 || gaps > 0 {
                // Count duplicates per sortOrder value
                var counts: [Int: Int] = [:]
                for so in sortOrders { counts[so, default: 0] += 1 }
                let dupSamples = counts.filter { $0.value > 1 }.sorted(by: { $0.key < $1.key }).prefix(20)
                let dupStr = dupSamples.map { "\($0.key)×\($0.value)" }.joined(separator: ",")
                logger.error("[SortOrder] ANOMALY sid=\(sessionId.prefix(8)) count=\(sortOrders.count) uniq=\(uniq.count) dup=\(dupCount) min=\(minSo) max=\(maxSo) gaps=\(gaps)")
                logger.error("[SortOrder] duplicates (first 20): \(dupStr)")
                // Dump first 15 and last 5 sortOrder values to see structure
                let headSO = sortOrders.prefix(15).map(String.init).joined(separator: ",")
                let tailSO = sortOrders.suffix(5).map(String.init).joined(separator: ",")
                logger.error("[SortOrder] head 15: \(headSO)")
                logger.error("[SortOrder] tail 5:  \(tailSO)")
            }
            // The healthy branch used to log an "[SortOrder] OK …" line on every
            // loadMessages — 6,628 lines in a single day (2026-08-11), the
            // largest single source of log noise. The ANOMALY branch above is
            // what carries signal: duplicates and gaps are real data problems.
        }

        return messages
    }

    // MARK: - R19.2 P2: bounded display-history page reads

    /// R19.6 P2: read the COMPLETE local transcript in bounded keyset
    /// segments (fixed SQL LIMIT per query). Same canonical row order and
    /// decode as `loadMessages`, without one unbounded full-table read.
    func loadAllMessagesSegmented(
        sessionId: String,
        segmentRowBudget: Int = DisplayHistoryPagePolicy.defaultRemoteSegmentRows
    ) -> [RawMessage] {
        let budget = max(1, min(segmentRowBudget, DisplayHistoryPagePolicy.maxRemoteSegmentRows))
        var descending: [RawMessage] = []
        var cursor: DisplayHistoryCursor?
        while true {
            let page = readDisplayRowsDescending(sessionId: sessionId, before: cursor, limit: budget)
            guard !page.messages.isEmpty else { break }
            descending.append(contentsOf: page.messages)
            guard page.hasEarlier, let oldest = page.descriptors.last?.cursor else { break }
            cursor = oldest
        }
        return Array(descending.reversed())
    }

    /// R19.6 P2: the canonical LAST persisted row of a session (tail order is
    /// `sort_order, created_at, id`). Used for interrupted-marker detection
    /// without loading or decoding the whole transcript.
    func lastMessageRow(sessionId: String) -> RawMessage? {
        let sql = """
            SELECT \(Self.displayPageColumns)
            FROM messages WHERE session_id = ?
            ORDER BY sort_order DESC, created_at DESC, id DESC
            LIMIT 1
            """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            sqlite3_finalize(stmt)
            return nil
        }
        defer { sqlite3_finalize(stmt) }
        guard Self.bindTextChecked(stmt, at: 1, value: sessionId),
              sqlite3_step(stmt) == SQLITE_ROW else { return nil }
        return Self.decodeDisplayPageRow(stmt)
    }

    /// R19.2 P2: per-process "did we already ensure the paging index" flag.
    ///
    /// A reference box rather than a mutable `static var`: a mutable static on
    /// an actor type is flagged under strict concurrency, and the box is read
    /// only from inside the store's own actor isolation anyway. The index
    /// itself lives in the DB file, so re-running the check after a relaunch is
    /// just one idempotent `CREATE INDEX IF NOT EXISTS`.
    private final class DisplayPagingIndexFlag: @unchecked Sendable {
        var ensured = false
    }
    private static let displayPagingIndexFlag = DisplayPagingIndexFlag()

    /// Idempotently create the composite index the keyset page read seeks on.
    ///
    /// Deliberately NOT in ChatStore+Schema: the task boundary forbids changing
    /// the schema file, and `CREATE INDEX IF NOT EXISTS` against an existing DB
    /// needs no version bump or migration step. It is a pure performance
    /// guarantee — the query is CORRECT without it (the existing
    /// `idx_messages_session` still bounds the scan to one session), so a
    /// failure here only costs time, never rows.
    private func ensureDisplayPagingIndexIfNeeded() {
        guard !Self.displayPagingIndexFlag.ensured else { return }
        Self.displayPagingIndexFlag.ensured = true
        let sql = "CREATE INDEX IF NOT EXISTS idx_msg_sess_sort_created_id ON messages(session_id, sort_order, created_at, id)"
        if sqlite3_exec(db, sql, nil, nil, nil) != SQLITE_OK {
            // Non-fatal: log and keep serving pages on the existing index.
            logger.warning("[DisplayPage] index ensure failed rc=\(sqlite3_errcode(db)) err=\(String(cString: sqlite3_errmsg(db))) — paging still correct, may be slower")
        }
    }

    /// The shared row projection for display paging. Same columns `loadMessages`
    /// hydrates, so a page and a full read produce identical `RawMessage`s.
    /// Kept as a constant so both the tail page and the older-page query can
    /// never drift apart.
    private static let displayPageColumns = """
        id, session_id, role, parts_json, created_at, token_usage, reasoning_content, stream_interrupt_count, sort_order, error_info, model_id, model_display_name, provider_type, provider_instance_id, reasoning_echo
        """

    /// Read the TRAILING display page of a session with a real SQL `LIMIT`, in
    /// the canonical `(sort_order, created_at, id)` order, then turn-align it.
    ///
    /// This is the first-screen read: it touches one bounded set of rows
    /// instead of decoding every `parts_json` of the session. `loadMessages`
    /// remains the complete read used by the model history, export, search and
    /// backup paths — paging never replaces those and never trims `agentHistory`
    /// by itself.
    ///
    /// Turn alignment: if the oldest row in the first read is an assistant row
    /// or tool-result carrier, the read is widened upward (up to
    /// `DisplayHistoryPagePolicy.maxAlignmentLookbackRows` rows) until the page
    /// starts at a visible user turn or reaches the session's first row. This
    /// is what guarantees "never show a reply without the user turn that
    /// opened it" WITHOUT reading the whole session.
    func loadDisplayTailPage(
        sessionId: String,
        pageRowBudget: Int = DisplayHistoryPagePolicy.defaultPageRowBudget
    ) -> DisplayHistoryStorePage {
        var budget = max(1, pageRowBudget)
        let hardLimit = max(budget, DisplayHistoryPagePolicy.maxAlignmentLookbackRows)
        // R19.6 P2: complete persisted total, independent of the page/window
        // size (used by divider / fold labels instead of counting loaded rows).
        let totalCount = displayRowCount(sessionId: sessionId)
        while true {
            let rawPage = readDisplayRowsDescending(sessionId: sessionId, before: nil, limit: budget)
            guard !rawPage.messages.isEmpty else {
                return DisplayHistoryStorePage(messages: [], descriptors: [], hasEarlier: false,
                                               totalRowCount: totalCount, boundaryCursor: nil,
                                               startsMidTurn: false)
            }
            let descriptors = rawPage.descriptors
            // Oldest row = last element of the DESC read.
            let reachedStart = !rawPage.hasEarlier
            let hasBoundary = descriptors.last.map(DisplayHistoryPagePolicy.isTurnBoundary) ?? false
            if hasBoundary || reachedStart || budget >= hardLimit {
                let ascMessages = Array(rawPage.messages.reversed())
                let ascDescriptors = Array(descriptors.reversed())
                let end = DisplayHistoryPagePolicy.pageEnd(
                    oldestRowIsBoundary: hasBoundary,
                    reachedSessionStart: reachedStart,
                    budget: budget,
                    hardLimit: hardLimit
                )
                return DisplayHistoryStorePage(
                    messages: ascMessages,
                    descriptors: ascDescriptors,
                    hasEarlier: rawPage.hasEarlier,
                    totalRowCount: totalCount,
                    boundaryCursor: ascDescriptors.first?.cursor,
                    startsMidTurn: end.isMidTurnSlice
                )
            }
            budget = min(hardLimit, budget * 2)
        }
    }

    /// Read the page of display rows strictly BEFORE `cursor` (exclusive),
    /// bounded by `limit` rows, then turn-align it the same way as the tail
    /// page. Returns `hasEarlier == false` when the page reached the session's
    /// first row.
    ///
    /// Keyset comparison (not OFFSET) is used so a concurrent append or a
    /// prune cannot shift the window and duplicate/skip rows.
    func loadDisplayPageBefore(
        sessionId: String,
        cursor: DisplayHistoryCursor,
        pageRowBudget: Int = DisplayHistoryPagePolicy.defaultPageRowBudget
    ) -> DisplayHistoryStorePage {
        var budget = max(1, pageRowBudget)
        let hardLimit = max(budget, DisplayHistoryPagePolicy.maxAlignmentLookbackRows)
        let totalCount = displayRowCount(sessionId: sessionId)
        while true {
            let rawPage = readDisplayRowsDescending(sessionId: sessionId, before: cursor, limit: budget)
            guard !rawPage.messages.isEmpty else {
                return DisplayHistoryStorePage(messages: [], descriptors: [], hasEarlier: false,
                                               totalRowCount: totalCount, boundaryCursor: nil,
                                               startsMidTurn: false)
            }
            let descriptors = rawPage.descriptors
            let reachedStart = !rawPage.hasEarlier
            let hasBoundary = descriptors.last.map(DisplayHistoryPagePolicy.isTurnBoundary) ?? false
            if hasBoundary || reachedStart || budget >= hardLimit {
                let ascMessages = Array(rawPage.messages.reversed())
                let ascDescriptors = Array(descriptors.reversed())
                let end = DisplayHistoryPagePolicy.pageEnd(
                    oldestRowIsBoundary: hasBoundary,
                    reachedSessionStart: reachedStart,
                    budget: budget,
                    hardLimit: hardLimit
                )
                return DisplayHistoryStorePage(
                    messages: ascMessages,
                    descriptors: ascDescriptors,
                    hasEarlier: rawPage.hasEarlier,
                    totalRowCount: totalCount,
                    boundaryCursor: ascDescriptors.first?.cursor,
                    startsMidTurn: end.isMidTurnSlice
                )
            }
            budget = min(hardLimit, budget * 2)
        }
    }

    /// R19.5 P2: `sort_order` of ONE persisted row, looked up by primary id —
    /// a single indexed scalar read used to project a compact marker's anchor
    /// onto the bounded first screen WITHOUT decoding the session's parts.
    /// Returns nil when the row is gone (orphaned marker anchor).
    /// R19.6 P2: stable `(sort_order, created_at, id)` cursor of ONE persisted
    /// row. Same sort_order AND same timestamp still resolve by the persisted
    /// row id; never assume a single row per timestamp or that the window's
    /// first matching sortOrder is the anchor.
    func messageOrderCursor(sessionId: String, id: String) -> DisplayHistoryCursor? {
        let sql = """
            SELECT sort_order, created_at, id FROM messages
            WHERE session_id = ? AND id = ?
            ORDER BY sort_order ASC, created_at ASC, id ASC LIMIT 1
            """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            sqlite3_finalize(stmt)
            return nil
        }
        defer { sqlite3_finalize(stmt) }
        var ok = Self.bindTextChecked(stmt, at: 1, value: sessionId)
        ok = Self.bindTextChecked(stmt, at: 2, value: id) && ok
        guard ok, sqlite3_step(stmt) == SQLITE_ROW else { return nil }
        guard let idText = sqlite3_column_text(stmt, 2) else { return nil }
        return DisplayHistoryCursor(
            sortOrder: Int(sqlite3_column_int64(stmt, 0)),
            createdAt: sqlite3_column_double(stmt, 1),
            id: String(cString: idText)
        )
    }

    /// Sort order of one persisted row (stable id + created_at tie-break).
    func messageSortOrder(sessionId: String, id: String) -> Int? {
        messageOrderCursor(sessionId: sessionId, id: id)?.sortOrder
    }

    /// Number of display-visible rows in a session (the same filter the UI
    /// applies: role-alternation bridges are not rendered). Cheap COUNT, used by
    /// the list to decide "does this session even need a second page".
    func displayRowCount(sessionId: String) -> Int {
        let sql = "SELECT COUNT(*) FROM messages WHERE session_id = ?"
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return 0 }
        guard Self.bindTextChecked(stmt, at: 1, value: sessionId) else { return 0 }
        guard sqlite3_step(stmt) == SQLITE_ROW else { return 0 }
        return Int(sqlite3_column_int64(stmt, 0))
    }

    /// The full `(sort_order, created_at, id)` cursor of the row with this
    /// sort_order in the session. `sort_order` is not unique (ties are allowed),
    /// so this returns the CANONICAL FIRST row at that sort_order under the
    /// `(created_at, id)` tie-breakers — the same row `ORDER BY` would put first,
    /// which is what a display window's `sourceSortOrder` refers to.
    func displayCursor(sessionId: String, sortOrder: Int) -> DisplayHistoryCursor? {
        displayCursor(sessionId: sessionId, sortOrder: sortOrder, id: nil)
    }

    /// R19.6 P2: resolve the cursor of a display row by its STABLE persisted
    /// id when known, so two rows sharing a sort_order never select each
    /// other's position. Falls back to the canonical first row at sortOrder.
    func displayCursor(sessionId: String, sortOrder: Int, id: String?) -> DisplayHistoryCursor? {
        if let id, !id.isEmpty {
            return messageOrderCursor(sessionId: sessionId, id: id)
        }
        let sql = """
            SELECT sort_order, created_at, id FROM messages
            WHERE session_id = ? AND sort_order = ?
            ORDER BY created_at ASC, id ASC
            LIMIT 1
            """
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return nil }
        var bindsOK = Self.bindTextChecked(stmt, at: 1, value: sessionId)
        bindsOK = Self.bindInt64Checked(stmt, at: 2, value: Int64(sortOrder)) && bindsOK
        guard bindsOK, sqlite3_step(stmt) == SQLITE_ROW else { return nil }
        guard let idText = sqlite3_column_text(stmt, 2) else { return nil }
        return DisplayHistoryCursor(
            sortOrder: Int(sqlite3_column_int64(stmt, 0)),
            createdAt: sqlite3_column_double(stmt, 1),
            id: String(cString: idText)
        )
    }

    #if DEBUG
    // MARK: - R19.2 test seams (DEBUG only)

    /// Force every row of a session to one `sort_order`, to exercise the
    /// keyset tie-breakers with a real tie. Tests only; never called by the app.
    func debugForceSortOrder(sessionId: String, sortOrder: Int) {
        let sql = "UPDATE messages SET sort_order = ? WHERE session_id = ?"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return }
        defer { sqlite3_finalize(stmt) }
        _ = Self.bindInt64Checked(stmt, at: 1, value: Int64(sortOrder))
        _ = Self.bindTextChecked(stmt, at: 2, value: sessionId)
        _ = sqlite3_step(stmt)
        noteMessageWrite(sessionIds: [sessionId], reason: "debugForceSortOrder")
    }

    /// Make `updateMessageParts` fail deterministically, to prove a failed
    /// in-place write keeps the row unchanged and stays replayable. Implemented
    /// with a SQLite trigger that aborts any UPDATE on `messages`; tests must
    /// switch it back off (teardown removes the temp DB anyway).
    func debugMakeMessageWritesFail(_ failing: Bool) {
        let sql = failing
            ? "CREATE TRIGGER IF NOT EXISTS r19_fail_message_update BEFORE UPDATE ON messages BEGIN SELECT RAISE(ABORT, 'r19-injected-failure'); END"
            : "DROP TRIGGER IF EXISTS r19_fail_message_update"
        _ = sqlite3_exec(db, sql, nil, nil, nil)
    }
    #endif

    /// DES C page read (newest → oldest), decoded with the exact same code path
    /// as `loadMessages`. `before == nil` means "the newest page".
    ///
    /// SQL uses a row-value comparison for the three-key cursor:
    ///     (sort_order, created_at, id) < (?, ?, ?)
    /// with `ORDER BY sort_order DESC, created_at DESC, id DESC LIMIT ?`.
    /// SQLite implements this as a range seek on
    /// `idx_messages_session_sort_created_id` (created idempotently in
    /// ChatStore+Messages.open-time helper), so the read stays proportional to
    /// the page, not the transcript.
    private func readDisplayRowsDescending(
        sessionId: String,
        before: DisplayHistoryCursor?,
        limit: Int
    ) -> (messages: [RawMessage], descriptors: [DisplayHistoryRowDescriptor], hasEarlier: Bool) {
        ensureDisplayPagingIndexIfNeeded()
        let sql: String
        if before == nil {
            sql = """
                SELECT \(Self.displayPageColumns)
                FROM messages WHERE session_id = ?
                ORDER BY sort_order DESC, created_at DESC, id DESC
                LIMIT ?
                """
        } else {
            sql = """
                SELECT \(Self.displayPageColumns)
                FROM messages WHERE session_id = ?
                  AND (sort_order, created_at, id) < (?, ?, ?)
                ORDER BY sort_order DESC, created_at DESC, id DESC
                LIMIT ?
                """
        }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            logger.error("[DisplayPage] prepare failed sid=\(sessionId.prefix(8)) err=\(String(cString: sqlite3_errmsg(db)))")
            sqlite3_finalize(stmt)
            return ([], [], false)
        }
        defer { sqlite3_finalize(stmt) }
        var bindsOK = Self.bindTextChecked(stmt, at: 1, value: sessionId)
        var nextIndex: Int32 = 2
        if let before {
            bindsOK = Self.bindInt64Checked(stmt, at: nextIndex, value: Int64(before.sortOrder)) && bindsOK
            nextIndex += 1
            bindsOK = Self.bindDoubleChecked(stmt, at: nextIndex, value: before.createdAt) && bindsOK
            nextIndex += 1
            bindsOK = Self.bindTextChecked(stmt, at: nextIndex, value: before.id) && bindsOK
            nextIndex += 1
        }
        // Ask for one extra row so `hasEarlier` is exact without a COUNT.
        let probeLimit = max(1, limit)
        bindsOK = Self.bindInt64Checked(stmt, at: nextIndex, value: Int64(probeLimit + 1)) && bindsOK
        guard bindsOK else {
            logger.error("[DisplayPage] bind failed sid=\(sessionId.prefix(8)) before=\(before?.id.prefix(8) ?? "nil")")
            return ([], [], false)
        }
        var decoded: [RawMessage] = []
        var descriptors: [DisplayHistoryRowDescriptor] = []
        decoded.reserveCapacity(probeLimit)
        descriptors.reserveCapacity(probeLimit)
        while sqlite3_step(stmt) == SQLITE_ROW {
            guard let raw = Self.decodeDisplayPageRow(stmt) else { continue }
            decoded.append(raw)
            descriptors.append(DisplayHistoryRowDescriptor(
                cursor: DisplayHistoryCursor(
                    sortOrder: raw.sortOrder,
                    createdAt: raw.createdAt.timeIntervalSince1970,
                    id: raw.id
                ),
                role: raw.role.rawValue,
                isInternalBridge: raw.isInternalBridge,
                isInvisibleCarrier: raw.isToolResultOnly || raw.isInternalResultCarrier,
                isInvisibleReminder: Self.isInvisibleUserReminderRow(raw)
            ))
        }
        let hasEarlier = decoded.count > probeLimit
        if hasEarlier {
            decoded.removeLast(decoded.count - probeLimit)
            descriptors.removeLast(descriptors.count - probeLimit)
        }
        return (decoded, descriptors, hasEarlier)
    }

    /// R19.6 P2: user row that renders NO bubble because its whole text is
    /// the app's own `<system-reminder>` note (or it is whitespace-only).
    /// Must not be used as a visible page / turn boundary.
    static func isInvisibleUserReminderRow(_ raw: RawMessage) -> Bool {
        guard raw.role == .user, !raw.isToolResultOnly, !raw.isInternalResultCarrier else { return false }
        var text = ""
        for part in raw.parts {
            if case .text(let s) = part { text += s } else { return false }
        }
        guard !raw.parts.isEmpty else { return false }
        let visible = SystemReminderStripper.userBubbleText(text)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return visible.isEmpty
    }

    /// Decode one `displayPageColumns` row into `RawMessage`. Mirrors the
    /// `loadMessages` decode exactly (same defaults, same optional columns) so a
    /// paged read and a full read are byte-equivalent for the same row.
    private static func decodeDisplayPageRow(_ stmt: OpaquePointer?) -> RawMessage? {
        guard let stmt else { return nil }
        guard let idText = sqlite3_column_text(stmt, 0),
              let sessText = sqlite3_column_text(stmt, 1),
              let roleText = sqlite3_column_text(stmt, 2) else { return nil }
        let id = String(cString: idText)
        let sessId = String(cString: sessText)
        let roleStr = String(cString: roleText)
        guard let role = MessageRole(rawValue: roleStr) else { return nil }
        let partsStr = sqlite3_column_text(stmt, 3).map { String(cString: $0) } ?? "[]"
        let createdAt = Date(timeIntervalSince1970: sqlite3_column_double(stmt, 4))
        let usageStr = sqlite3_column_text(stmt, 5).map { String(cString: $0) }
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
            streamInterruptCount: Int(sqlite3_column_int64(stmt, 7))
        )
        msg.sortOrder = Int(sqlite3_column_int64(stmt, 8))
        msg.errorInfo = sqlite3_column_text(stmt, 9).map { String(cString: $0) }
        msg.modelId = sqlite3_column_text(stmt, 10).map { String(cString: $0) }
        msg.modelDisplayName = sqlite3_column_text(stmt, 11).map { String(cString: $0) }
        msg.providerType = sqlite3_column_text(stmt, 12).map { String(cString: $0) }
        msg.providerInstanceId = sqlite3_column_text(stmt, 13).map { String(cString: $0) }
        msg.reasoningEchoJSON = sqlite3_column_text(stmt, 14).map { String(cString: $0) }
        return msg
    }

    /// [T-ios-session-paused-badge-hardkill] Returns the set of session ids whose
    /// agent loop was left interrupted, derived purely from the persisted message
    /// tail — so it survives a hard kill (jetsam/SIGKILL) where the background-
    /// task expiry handler never ran to push the `.paused` badge.
    ///
    /// Lightweight: fetches ONLY the last message row per session (one query with
    /// a correlated max(sort_order) subquery), not the full history. Applies the
    /// SAME predicate as `AIChatViewModel.loadSession`'s interrupted-agent-loop
    /// detection (kept in sync intentionally):
    ///   - last row is a user message of ALL toolResult parts (tools ran, the
    ///     next model call never happened), OR
    ///   - last row is the synthetic "Continue" stop message, OR
    ///   - last row is an assistant message containing a toolUse (model asked for
    ///     tools that never executed).
    func interruptedSessionIds() -> Set<String> {
        Set(interruptedSessionsWithTailDate().keys)
    }

    /// [T-ios-group-pause-badge-reconcile-stamp] Same scan as
    /// `interruptedSessionIds`, but each id carries the `created_at` of the
    /// interrupted tail message — i.e. WHEN the session was left hanging.
    ///
    /// The badge store needs this because reconcile is the only writer that can
    /// see a session's paused state without having witnessed the interruption:
    /// after a hard kill (or on the first launch after the freshness window
    /// shipped) it restores the marker for sessions interrupted arbitrarily long
    /// ago. Stamping those `Date()` declares a days-old pause "just happened",
    /// which is exactly what kept stale badges lighting their group cards. The
    /// tail's own timestamp is the real entry time and is already in the row we
    /// read, so recovering it costs one extra column, not another query.
    func interruptedSessionsWithTailDate() -> [String: Date] {
        // Last row per session = the message with the maximum (sort_order,
        // created_at, id) ordering used everywhere else. Correlated subquery on
        // sort_order is enough in practice; ties are vanishingly rare and a
        // mis-pick there only changes a transient badge, never data.
        let sql = """
            SELECT session_id, role, parts_json, created_at FROM (
                SELECT m.session_id, m.role, m.parts_json, m.created_at,
                       ROW_NUMBER() OVER (
                           PARTITION BY m.session_id
                           ORDER BY m.sort_order DESC, m.created_at DESC, m.id DESC
                       ) AS rn
                FROM messages m
            ) WHERE rn = 1
        """
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            let err = sqlite3_errmsg(db).map { String(cString: $0) } ?? "unknown"
            logger.error("[ChatStore.interruptedSessionIds] prepare failed: \(err)")
            return [:]
        }

        var result: [String: Date] = [:]
        // A session can have >1 row sharing the max sort_order (tie); take the
        // last one seen, mirroring the ASC ordering's final element.
        var lastBySession: [String: (role: MessageRole, parts: [ContentPart], createdAt: Double)] = [:]
        while sqlite3_step(stmt) == SQLITE_ROW {
            let sid = String(cString: sqlite3_column_text(stmt, 0))
            let roleStr = String(cString: sqlite3_column_text(stmt, 1))
            let partsStr = String(cString: sqlite3_column_text(stmt, 2))
            let createdAt = sqlite3_column_double(stmt, 3)
            guard let role = MessageRole(rawValue: roleStr) else { continue }
            let parts: [ContentPart] = partsStr.data(using: .utf8)
                .flatMap { try? JSONDecoder().decode([ContentPart].self, from: $0) } ?? []
            lastBySession[sid] = (role, parts, createdAt)
        }

        for (sid, entry) in lastBySession {
            if Self.isInterruptedTail(role: entry.role, parts: entry.parts) {
                // created_at of 0 (or a garbage row) would read as 1970 and make
                // the badge permanently stale rather than permanently fresh —
                // the safe direction, but still wrong, so fall back to "now" and
                // let the normal window govern it.
                result[sid] = entry.createdAt > 0
                    ? Date(timeIntervalSince1970: entry.createdAt)
                    : Date()
            }
        }
        logger.info("[ChatStore.interruptedSessionIds] scanned \(lastBySession.count) sessions → \(result.count) interrupted")
        return result
    }

    /// [T-ios-session-paused-badge-hardkill] The interrupted-tail predicate,
    /// factored out so it stays identical to `loadSession`'s inline logic. Keep
    /// the two in sync if either changes.
    static func isInterruptedTail(role: MessageRole, parts: [ContentPart]) -> Bool {
        if role == .user {
            let allToolResults = !parts.isEmpty && parts.allSatisfy {
                if case .toolResult = $0 { return true }; return false
            }
            let isContinueMessage = parts.count == 1 && {
                if case .text(let t) = parts.first,
                   t.contains("The user stopped the previous response") {
                    return true
                }
                return false
            }()
            return allToolResults || isContinueMessage
        } else if role == .assistant {
            let stoppedText = InterruptedTailPolicy.isStoppedText(parts) {
                if case .text(let value) = $0 { return value }; return nil
            }
            return stoppedText || parts.contains {
                if case .toolUse = $0 { return true }; return false
            }
        }
        return false
    }

    func deleteMessages(sessionId: String) {
        if isEphemeralStore {
            let handle = SessionHandle(domain: .ephemeral, id: sessionId, generation: 1)
            guard r20ClearPrivateMessages(sessionId: sessionId, handle: handle) else { return }
            return
        }
        // Ordinary Clear goes through the fenced transactional path. On a
        // failed BEGIN/DELETE/COMMIT the old transcript remains and is reported
        // through lastMaintenanceError; there is no stale empty UI state here.
        switch clearMessagesResult(sessionId: sessionId) {
        case .success: break
        case .failure(let error): lastMaintenanceError = error
        }
    }

    /// Compatibility alias used by the VM integration. Returns true only after
    /// the corresponding SQLite transaction commits. Private clear is scoped to
    /// the injected root and never emits sync tombstones, dirty rows or UI
    /// events. The session row and its raw memory preference remain intact.
    @discardableResult
    func r20ClearMessagesChecked(sessionId: String, handle: SessionHandle) async -> Bool {
        if handle.domain == .ephemeral {
            guard isEphemeralStore, !closedForPrivateDomain, handle.id == sessionId,
                  SessionGenerationStore.shared.isCurrent(handle) else { return false }
            guard let deadline = privateDeadlineEpoch, deadline > Date().timeIntervalSince1970 else { return false }
            return r20ClearPrivateMessages(sessionId: sessionId, handle: handle)
        }
        guard !isEphemeralStore, handle.id == sessionId,
              SessionGenerationStore.shared.isCurrent(handle) else { return false }
        switch clearMessagesResult(sessionId: sessionId) {
        case .success: return true
        case .failure(let error):
            lastMaintenanceError = error
            return false
        }
    }

    /// Private clear only commits an empty transcript for this root. No file or
    /// ordinary-domain lookup is performed. The method is actor-isolated so the
    /// generation/deadline check and SQLite commit have no suspension point.
    private func r20ClearPrivateMessages(sessionId: String, handle: SessionHandle) -> Bool {
        guard let db else { return false }
        do {
            try R20SQLite.withImmediateTransaction(db) { db in
                guard try Self.privateDeadline(db, sessionId: sessionId) > Date().timeIntervalSince1970 else {
                    throw R20StorageError.expired
                }
                let del = try R20SQLite.prepare(db, "DELETE FROM messages WHERE session_id = ?", operation: "private clear messages")
                guard r20BindText(del, 1, sessionId) == SQLITE_OK else { sqlite3_finalize(del); throw R20StorageError.database("private clear bind") }
                try R20SQLite.stepDone(del, db, operation: "private clear messages")
                let dm = try R20SQLite.prepare(db, "DELETE FROM compact_markers WHERE session_id = ?", operation: "private clear markers")
                guard r20BindText(dm, 1, sessionId) == SQLITE_OK else { sqlite3_finalize(dm); throw R20StorageError.database("private clear markers bind") }
                try R20SQLite.stepDone(dm, db, operation: "private clear markers")
                let preview = try R20SQLite.prepare(db, "UPDATE sessions SET preview_text = '', preview_sort_order = NULL WHERE id = ?", operation: "private clear preview")
                guard r20BindText(preview, 1, sessionId) == SQLITE_OK else { sqlite3_finalize(preview); throw R20StorageError.database("private clear preview bind") }
                try R20SQLite.stepDone(preview, db, operation: "private clear preview")
                let fence = try R20SQLite.prepare(db, "INSERT INTO r20_session_fences (session_id, generation) VALUES (?, ?) ON CONFLICT(session_id) DO UPDATE SET generation = MAX(generation, excluded.generation)", operation: "private clear fence")
                guard r20BindText(fence, 1, sessionId) == SQLITE_OK, sqlite3_bind_int64(fence, 2, Int64(clamping: handle.generation)) == SQLITE_OK else {
                    sqlite3_finalize(fence)
                    throw R20StorageError.database("private clear fence bind")
                }
                try R20SQLite.stepDone(fence, db, operation: "private clear fence")
            }
        } catch {
            lastMaintenanceError = error as? R20StorageError
            return false
        }
        invalidateSessionListCache(sessionId: sessionId)
        noteMessageWrite(sessionIds: [sessionId], reason: "r20PrivateClear")
        return true
    }

    /// [T-ios-rerun-from-tool-block-position] Rewrite a single message row's
    /// parts in place. Used by retryFromToolBlock's sub-message cut: when the
    /// re-run anchor is a tool_use that is NOT the first block of its assistant
    /// turn, we keep the earlier blocks and must persist the trimmed parts back
    /// to that exact row (deleteMessagesAfter only drops whole rows after the
    /// boundary; it does not rewrite a kept row). Mirrors appendMessage's
    /// parts_json encoding.
    ///
    /// R17 D1: returns true only after the row UPDATE, dirty mark and preview
    /// recompute all committed together. Any failure (missing row, encode,
    /// prepare/bind/step, COMMIT) rolls back and leaves cache/sync untouched.
    @discardableResult
    func updateMessageParts(messageId: String, parts: [ContentPart]) -> Bool {
        updateMessagePartsReportingFailure(messageId: messageId, parts: parts).isSuccess
    }

    /// R19.2 D1: the same in-place parts rewrite as `updateMessageParts`, but
    /// the caller gets the precise reason a write did not commit. A failed
    /// write mutates NOTHING (row, dirty mark, preview, cache, sync), so the
    /// caller can keep the intended `parts` for a later local-only replay.
    func updateMessagePartsReportingFailure(messageId: String, parts: [ContentPart]) -> Result<Void, MessagePartsUpdateError> {
        // Resolve the session first. A missing row is a failure, not a silent
        // success, and must not invalidate anything.
        guard let previewSession = sessionIdForMessage(messageId) else {
            logger.error("[updateMessageParts] target row not found id=\(messageId.prefix(8))")
            return .failure(.targetRowMissing)
        }
        if isEphemeralStore {
            guard !closedForPrivateDomain, let deadline = privateDeadlineEpoch, deadline > Date().timeIntervalSince1970 else {
                return .failure(.bookkeepingFailed)
            }
        }
        let partsJSON: String
        do {
            partsJSON = try R17MessageWriteCoding.encodeJSON(parts)
        } catch {
            logger.error("[updateMessageParts] encode failed id=\(messageId.prefix(8)): \(error)")
            return .failure(.encodingFailed)
        }
        // [T-ios-listsessions-part-flags] keep the bitmask in lockstep with parts_json.
        let partFlags = Self.partFlags(for: parts)
        // Preserve the old updated_at semantics: stamped when the rewrite runs.
        let updatedAt = Date().timeIntervalSince1970
        let sql = "UPDATE messages SET parts_json = ?, updated_at = ?, part_flags = ? WHERE id = ?"

        guard beginWriteTransaction() else { return .failure(.transactionFailed) }

        var stmt: OpaquePointer?
        let prepRC = sqlite3_prepare_v2(db, sql, -1, &stmt, nil)
        guard prepRC == SQLITE_OK else {
            logger.error("[updateMessageParts] prepare failed rc=\(prepRC) id=\(messageId.prefix(8))")
            sqlite3_finalize(stmt)
            rollbackWriteTransaction()
            return .failure(.writeFailed(step: prepRC, finalize: prepRC, changes: 0))
        }
        let bindsOK = Self.bindTextChecked(stmt, at: 1, value: partsJSON)
            && Self.bindDoubleChecked(stmt, at: 2, value: updatedAt)
            && Self.bindInt64Checked(stmt, at: 3, value: Int64(partFlags))
            && Self.bindTextChecked(stmt, at: 4, value: messageId)
        guard bindsOK else {
            logger.error("[updateMessageParts] bind failed id=\(messageId.prefix(8))")
            sqlite3_finalize(stmt)
            rollbackWriteTransaction()
            return .failure(.writeFailed(step: SQLITE_MISUSE, finalize: SQLITE_MISUSE, changes: 0))
        }
        let stepRC = sqlite3_step(stmt)
        let changedRows = sqlite3_changes(db)
        let finRC = sqlite3_finalize(stmt)
        guard stepRC == SQLITE_DONE && finRC == SQLITE_OK && changedRows > 0 else {
            logger.error("[updateMessageParts] UPDATE failed id=\(messageId.prefix(8)) stepRC=\(stepRC) fin=\(finRC) changes=\(changedRows)")
            rollbackWriteTransaction()
            return .failure(.writeFailed(step: stepRC, finalize: finRC, changes: changedRows))
        }

        // Mark dirty in the SAME transaction so the rewritten row syncs to
        // iCloud only if the parts update commits. Private stores never sync.
        if !isEphemeralStore {
            guard markDirty(recordType: "Message", recordId: messageId, scheduleSend: false) else {
                logger.error("[updateMessageParts] markDirty failed id=\(messageId.prefix(8))")
                rollbackWriteTransaction()
                return .failure(.bookkeepingFailed)
            }
        }
        // [T-ios-listsessions-perf] Rewriting a message's parts can change the
        // preview in either direction (text replaced, or emptied out), so
        // recompute rather than fold forward. Also inside the transaction.
        guard recomputeStoredPreview(sessionId: previewSession) else {
            logger.error("[updateMessageParts] preview recompute failed id=\(messageId.prefix(8)) sid=\(previewSession.prefix(8))")
            rollbackWriteTransaction()
            return .failure(.bookkeepingFailed)
        }
        guard commitWriteTransaction() else { return .failure(.transactionFailed) }

        // R18 P1: this row's parts/updated_at changed in place.
        noteMessageWrite(sessionIds: [previewSession], reason: "updateMessageParts")

        // Post-commit only: cache invalidation and sync scheduling.
        // PER-SESSION: only this message's session changed.
        invalidateSessionListCache(sessionId: previewSession)
        scheduleSyncSendIfNeeded()
        logger.info("[updateMessageParts] id=\(messageId.prefix(8)) parts=\(parts.count) committed")
        return .success(Void())
    }

    /// Delete all message rows AFTER the first `keepCount` rows (ordered by
    /// sort_order). Callers pass `agentHistory.count` meaning "keep the first N
    /// rows"; they do NOT pass a sort_order value.
    ///
    /// [T-19-chat-content-lost-34328] This used to treat `keepCount` directly as
    /// the sort_order cutoff (`DELETE WHERE sort_order >= keepCount`). That is
    /// only correct when sort_order is dense and 0-based (0..count-1). After a
    /// prune drops the oldest rows, min(sort_order) > 0 and the live range
    /// shifts right, so `keepCount` (a row COUNT) no longer equals
    /// `max(sort_order)+1`. A real session hit this: keepCount=2048 while
    /// maxSortOrder=2703 → the old `>= 2048` predicate nuked 656 still-live
    /// recent messages (count 2048→1392) — silent user-data loss on resend/edit.
    ///
    /// Fix: resolve the ACTUAL boundary sort_order = the sort_order of the
    /// keepCount-th row (ascending, 1-based), then delete strictly AFTER it.
    /// This is correct regardless of whether sort_order is dense or shifted.
    func deleteMessagesAfter(sessionId: String, keepCount: Int) {
        // PER-SESSION: truncates one session's tail, changing its preview only.
        invalidateSessionListCache(sessionId: sessionId)
        // [T-ios-listsessions-perf] A truncation can delete the very message
        // the preview came from, so the preview has to move BACKWARDS. The
        // incremental rule only ever moves it forward, so recompute here.
        defer { recomputeStoredPreview(sessionId: sessionId) }
        // DIAG: snapshot state before delete
        let beforeStats = sessionWriteStats(sessionId: sessionId)
        logger.warning("[EditSync] [DeleteAfter] ENTER sid=\(sessionId.prefix(8)) keepCount=\(keepCount) — before: count=\(beforeStats.count) maxSortOrder=\(beforeStats.maxSortOrder)")

        // keepCount <= 0 → keep nothing: delete every row. Use a boundary of
        // Int64.min so `sort_order > boundary` matches all rows.
        // Otherwise resolve the keepCount-th row's sort_order (OFFSET keepCount-1,
        // ascending). If there are <= keepCount rows, the SELECT returns no row
        // and we delete nothing.
        var boundary: (sortOrder: Int64, createdAt: Double, id: String)? = nil  // nil → no row to delete after; keep all
        var deleteAll = false
        if keepCount <= 0 {
            deleteAll = true
        } else {
            // ORDER BY must match loadMessages / the repair canonical order
            // (sort_order ASC, created_at ASC, id ASC). sort_order CAN have
            // duplicates between repairs (remote-merge races; the prune path
            // even documents itself as "immune to sort_order duplicates"), so a
            // single-key sort could pick a different keepCount-th row than the
            // one the caller counted in agentHistory. Tie-breaking on
            // (created_at, id) keeps the boundary row identical to the caller's
            // view. The DELETE below still filters on `sort_order >`, so if the
            // boundary row shares its sort_order with later rows those rows are
            // NOT deleted — i.e. duplicates make truncation conservative (keep
            // more), never destructive.
            let boundarySql = """
                SELECT sort_order, created_at, id FROM messages
                WHERE session_id = ?
                ORDER BY sort_order ASC, created_at ASC, id ASC
                LIMIT 1 OFFSET ?
                """
            var bStmt: OpaquePointer?
            if sqlite3_prepare_v2(db, boundarySql, -1, &bStmt, nil) == SQLITE_OK {
                _ = r20BindText(bStmt, 1, sessionId)
                sqlite3_bind_int64(bStmt, 2, Int64(keepCount - 1))
                if sqlite3_step(bStmt) == SQLITE_ROW, let boundaryID = r20ColumnText(bStmt, 2) {
                    boundary = (sqlite3_column_int64(bStmt, 0), sqlite3_column_double(bStmt, 1), boundaryID)
                }
            }
            sqlite3_finalize(bStmt)
            // No keepCount-th row exists (session has <= keepCount rows): nothing
            // is after the kept set, so there is nothing to delete.
            if boundary == nil {
                logger.warning("[EditSync] [DeleteAfter] DONE sid=\(sessionId.prefix(8)) keepCount=\(keepCount) — session has \(beforeStats.count) rows (<= keepCount), nothing to delete")
                return
            }
        }

        // D4: identify the exact rows beyond the canonical triple boundary and
        // only ever remove that ID set. This includes equal-sort_order rows with
        // a later timestamp or larger ID, and never removes the boundary itself.
        let selectSql = deleteAll
            ? "SELECT id FROM messages WHERE session_id = ? ORDER BY sort_order ASC, created_at ASC, id ASC"
            : "SELECT id FROM messages WHERE session_id = ? AND (sort_order, created_at, id) > (?, ?, ?) ORDER BY sort_order ASC, created_at ASC, id ASC"
        var toDelete: [String] = []
        do {
            let selectStmt = try R20SQLite.prepare(db, selectSql, operation: "delete-after exact ID enumeration")
            guard r20BindText(selectStmt, 1, sessionId) == SQLITE_OK else {
                sqlite3_finalize(selectStmt)
                throw R20StorageError.database("delete-after bind session")
            }
            if let boundary {
                guard sqlite3_bind_int64(selectStmt, 2, boundary.sortOrder) == SQLITE_OK,
                      sqlite3_bind_double(selectStmt, 3, boundary.createdAt) == SQLITE_OK,
                      r20BindText(selectStmt, 4, boundary.id) == SQLITE_OK else {
                    sqlite3_finalize(selectStmt)
                    throw R20StorageError.database("delete-after bind boundary")
                }
            }
            while true {
                let rc = sqlite3_step(selectStmt)
                if rc == SQLITE_ROW {
                    guard let messageID = r20ColumnText(selectStmt, 0) else {
                        sqlite3_finalize(selectStmt)
                        throw R20StorageError.database("delete-after null message id")
                    }
                    toDelete.append(messageID)
                } else {
                    let finish = sqlite3_finalize(selectStmt)
                    guard rc == SQLITE_DONE, finish == SQLITE_OK else {
                        throw R20SQLite.error(db, "delete-after enumeration")
                    }
                    break
                }
            }
        } catch {
            lastMaintenanceError = error as? R20StorageError
            return
        }
        guard !toDelete.isEmpty else { return }
        do {
            try R20SQLite.withImmediateTransaction(db) { db in
                let placeholders = toDelete.map { _ in "?" }.joined(separator: ",")
                let del = try R20SQLite.prepare(db, "DELETE FROM messages WHERE session_id = ? AND id IN (\(placeholders))", operation: "delete-after exact ID removal")
                defer { sqlite3_finalize(del) }
                guard r20BindText(del, 1, sessionId) == SQLITE_OK else { throw R20StorageError.database("delete-after bind session") }
                for (index, id) in toDelete.enumerated() {
                    guard r20BindText(del, Int32(index + 2), id) == SQLITE_OK else { throw R20StorageError.database("delete-after bind id") }
                }
                guard sqlite3_step(del) == SQLITE_DONE else { throw R20SQLite.error(db, "delete-after remove exact IDs") }
                guard Int(sqlite3_changes(db)) == toDelete.count else { throw R20StorageError.database("delete-after affected unexpected row count") }
                for messageID in toDelete {
                    if !isEphemeralStore, !markDirty(recordType: "Message", recordId: messageID, operation: "delete", scheduleSend: false) {
                        throw R20StorageError.database("delete-after dirty mark failed")
                    }
                }
            }
        } catch {
            lastMaintenanceError = error as? R20StorageError
            logger.error("[EditSync] [DeleteAfter] transactional truncate failed: \(error.localizedDescription)")
            return
        }
        invalidateSessionListCache(sessionId: sessionId)
        let previewOK = recomputeStoredPreview(sessionId: sessionId)
        if !previewOK { lastMaintenanceError = .database("delete-after preview recompute failed") }
        if !isEphemeralStore { scheduleSyncSendIfNeeded() }
        let afterStats = sessionWriteStats(sessionId: sessionId)
        noteMessageWrite(sessionIds: [sessionId], reason: "deleteMessagesAfter")
        let boundaryDesc = deleteAll ? "ALL" : String(boundary?.sortOrder ?? -1)
        logger.warning("[EditSync] [DeleteAfter] DONE sid=\(sessionId.prefix(8)) keepCount=\(keepCount) boundary=\(boundaryDesc) deletedRows=\(toDelete.count) after: count=\(afterStats.count) maxSortOrder=\(afterStats.maxSortOrder)")
    }
}
