//
//  ChatStore+StoredPreview.swift
//  Minis - chat persistence (Agent/Chat)
//
//  ChatStore, the persisted session preview: updating / recomputing the
//  stored list preview when messages change, so listSessions need not decode
//  messages.
//
//  Map of the ChatStore files: ChatStore.swift.
//

import Foundation
import SQLite3
import SwiftAnthropic
import UIKit
import os.log

private let previewLogger = AppLogger(category: "ChatStore")

extension ChatStore {
    // MARK: - Persisted session preview [T-ios-listsessions-perf]

    /// Apply a freshly-written message to its session's stored preview.
    ///
    /// The rule reproduces exactly what listSessions used to derive by
    /// re-reading both candidate rows on every refresh: the latest ASSISTANT
    /// message with text or a tool_use wins, UNLESS the latest USER text
    /// message is strictly newer by sort_order (the user has just sent
    /// something the assistant has not answered yet). Ties go to the
    /// assistant, matching the old `uo > ao` comparison.
    ///
    /// Applied incrementally, that becomes: overwrite the stored preview when
    /// this message's sort_order is >= the stored one (it is at least as
    /// recent), and additionally require that a user message not displace an
    /// assistant message at the SAME sort_order. Because sort_order increases
    /// monotonically per session, a message arriving now always has the
    /// highest sort_order in its session, so the common path is a plain
    /// overwrite — the comparison only matters for out-of-order arrivals from
    /// an iCloud merge.
    ///
    /// Messages carrying no displayable part (a tool_result, an empty
    /// assistant row) leave the stored preview alone: they are exactly the
    /// rows the old SQL's part_flags filter excluded.
    @discardableResult
    func updateStoredPreview(
        sessionId: String, parts: [ContentPart], partsJSON: String,
        role: MessageRole, sortOrder: Int
    ) -> Bool {
        let flags = Self.partFlags(for: parts)
        // Assistant rows qualify on text OR tool_use; user rows on text only.
        let qualifies = role == .assistant
            ? (flags & (Self.partFlagHasText | Self.partFlagHasToolUse)) != 0
            : (flags & Self.partFlagHasText) != 0
        guard qualifies else { return true }

        // `partsJSON` is the string the caller just bound into the INSERT —
        // reuse it rather than encoding `parts` a second time per message.
        guard let preview = extractTextFromPartsJSON(partsJSON) else { return true }

        // `>=` for an assistant row (it wins ties), `>` for a user row (it must
        // be strictly newer to displace the assistant).
        // A stored position above every row of the session is stale (an older
        // repair renumbered the rows below it) and loses to any new message.
        let comparison = role == .assistant ? ">=" : ">"
        let sql = SessionOrderRules.storedPreviewUpdateSQL(comparison: comparison)
        var stmt: OpaquePointer?
        let prepRC = sqlite3_prepare_v2(db, sql, -1, &stmt, nil)
        guard prepRC == SQLITE_OK else {
            previewLogger.error("[updateStoredPreview] prepare failed rc=\(prepRC) sid=\(sessionId.prefix(8))")
            sqlite3_finalize(stmt)
            return false
        }
        let bindsOK = Self.bindTextChecked(stmt, at: 1, value: preview)
            && Self.bindInt64Checked(stmt, at: 2, value: Int64(sortOrder))
            && Self.bindTextChecked(stmt, at: 3, value: sessionId)
            && Self.bindInt64Checked(stmt, at: 4, value: Int64(sortOrder))
            && Self.bindTextChecked(stmt, at: 5, value: sessionId)
        guard bindsOK else {
            previewLogger.error("[updateStoredPreview] bind failed sid=\(sessionId.prefix(8))")
            sqlite3_finalize(stmt)
            return false
        }
        let stepRC = sqlite3_step(stmt)
        let finRC = sqlite3_finalize(stmt)
        if stepRC != SQLITE_DONE || finRC != SQLITE_OK {
            previewLogger.error("[updateStoredPreview] step failed rc=\(stepRC) fin=\(finRC) sid=\(sessionId.prefix(8))")
            return false
        }
        return true
    }

    /// Recompute one session's preview from its messages the way listSessions
    /// always has, and store it. Used for the NULL fallback (rows written
    /// before the column existed) and after a delete, where the winning
    /// message may have been the one removed and the preview must move
    /// BACKWARDS — something the incremental rule deliberately cannot do.
    @discardableResult
    func recomputeStoredPreview(sessionId: String) -> Bool {
        let asstMask = Self.partFlagHasText | Self.partFlagHasToolUse
        let userMask = Self.partFlagHasText
        let sql = """
            SELECT
              (SELECT m.parts_json FROM messages m
                WHERE m.session_id = ? AND m.role = 'assistant'
                  AND (m.part_flags & \(asstMask)) != 0
                ORDER BY m.sort_order DESC LIMIT 1),
              (SELECT m.parts_json FROM messages m
                WHERE m.session_id = ? AND m.role = 'user'
                  AND (m.part_flags & \(userMask)) != 0
                ORDER BY m.sort_order DESC LIMIT 1),
              (SELECT m.sort_order FROM messages m
                WHERE m.session_id = ? AND m.role = 'assistant'
                  AND (m.part_flags & \(asstMask)) != 0
                ORDER BY m.sort_order DESC LIMIT 1),
              (SELECT m.sort_order FROM messages m
                WHERE m.session_id = ? AND m.role = 'user'
                  AND (m.part_flags & \(userMask)) != 0
                ORDER BY m.sort_order DESC LIMIT 1)
            """
        var stmt: OpaquePointer?
        var preview: String?
        var order: Int?
        let prepRC = sqlite3_prepare_v2(db, sql, -1, &stmt, nil)
        guard prepRC == SQLITE_OK else {
            previewLogger.error("[recomputeStoredPreview] prepare failed rc=\(prepRC) sid=\(sessionId.prefix(8))")
            sqlite3_finalize(stmt)
            return false
        }
        var bindsOK = true
        for i in 1...4 {
            if !Self.bindTextChecked(stmt, at: Int32(i), value: sessionId) { bindsOK = false }
        }
        guard bindsOK else {
            previewLogger.error("[recomputeStoredPreview] bind failed sid=\(sessionId.prefix(8))")
            sqlite3_finalize(stmt)
            return false
        }
        let stepRC = sqlite3_step(stmt)
        guard stepRC == SQLITE_ROW || stepRC == SQLITE_DONE else {
            previewLogger.error("[recomputeStoredPreview] step failed rc=\(stepRC) sid=\(sessionId.prefix(8))")
            sqlite3_finalize(stmt)
            return false
        }
        if stepRC == SQLITE_ROW {
            let asstRaw = Self.colTextOpt(stmt, 0)
            let userRaw = Self.colTextOpt(stmt, 1)
            let asstOrder: Int? = sqlite3_column_type(stmt, 2) != SQLITE_NULL
                ? Int(sqlite3_column_int64(stmt, 2)) : nil
            let userOrder: Int? = sqlite3_column_type(stmt, 3) != SQLITE_NULL
                ? Int(sqlite3_column_int64(stmt, 3)) : nil
            let asstText = asstRaw.flatMap { extractTextFromPartsJSON($0) }
            let userText = userRaw.flatMap { extractTextFromPartsJSON($0) }
            switch (asstText, userText) {
            case let (a?, u?):
                if let ao = asstOrder, let uo = userOrder, uo > ao {
                    preview = u; order = uo
                } else {
                    preview = a; order = asstOrder
                }
            case let (a?, nil): preview = a; order = asstOrder
            case let (nil, u?): preview = u; order = userOrder
            default: break
            }
        }
        sqlite3_finalize(stmt)
        // Empty-string sentinel rather than NULL when nothing is displayable —
        // NULL means "never computed" and would re-trigger the slow backfill
        // path on every refresh. See the backfill write in listSessions.
        return storePreview(sessionId: sessionId, text: preview ?? "", sortOrder: order)
    }

    /// The session a message belongs to, or nil if the row is gone.
    func sessionIdForMessage(_ messageId: String) -> String? {
        let sql = "SELECT session_id FROM messages WHERE id = ?"
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return nil }
        sqlite3_bind_text(stmt, 1, (messageId as NSString).utf8String, -1, nil)
        guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
        let sid = Self.colText(stmt, 0)
        return sid.isEmpty ? nil : sid
    }

    /// Unconditional write of the preview pair (used by the recompute paths,
    /// which have already decided the winner).
    @discardableResult
    func storePreview(sessionId: String, text: String?, sortOrder: Int?) -> Bool {
        let sql = "UPDATE sessions SET preview_text = ?, preview_sort_order = ? WHERE id = ?"
        var stmt: OpaquePointer?
        let prepRC = sqlite3_prepare_v2(db, sql, -1, &stmt, nil)
        guard prepRC == SQLITE_OK else {
            previewLogger.error("[storePreview] prepare failed rc=\(prepRC) sid=\(sessionId.prefix(8))")
            sqlite3_finalize(stmt)
            return false
        }
        var bindsOK = Self.bindOptionalTextChecked(stmt, at: 1, value: text)
        if let sortOrder {
            bindsOK = Self.bindInt64Checked(stmt, at: 2, value: Int64(sortOrder)) && bindsOK
        } else {
            bindsOK = (sqlite3_bind_null(stmt, 2) == SQLITE_OK) && bindsOK
        }
        bindsOK = Self.bindTextChecked(stmt, at: 3, value: sessionId) && bindsOK
        guard bindsOK else {
            previewLogger.error("[storePreview] bind failed sid=\(sessionId.prefix(8))")
            sqlite3_finalize(stmt)
            return false
        }
        let stepRC = sqlite3_step(stmt)
        let finRC = sqlite3_finalize(stmt)
        if stepRC != SQLITE_DONE || finRC != SQLITE_OK {
            previewLogger.error("[storePreview] step failed rc=\(stepRC) fin=\(finRC) sid=\(sessionId.prefix(8))")
            return false
        }
        return true
    }
}
