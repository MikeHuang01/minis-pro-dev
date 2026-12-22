//
//  ChatStore+RefreshFingerprint.swift
//  Minis - chat persistence (Agent/Chat)
//
//  R18 P1: the store side of the sync-refresh gate.
//
//  Map of the ChatStore files: ChatStore.swift.
//
//  What this replaces
//  ==================
//  `AIChatViewModel.reloadMessagesFromDB` used to call `loadMessages` — which
//  decodes every row's `parts_json` and `token_usage` — purely to answer "did
//  anything change?". When something had, it called `loadSession()`, which read
//  and decoded the SAME bodies again. A no-op sync poke therefore cost one full
//  decode batch and a real change cost two.
//
//  `sessionMessageFingerprint` answers the same question with one aggregate
//  query: COUNT / MAX / SUM over `sort_order`, `updated_at`, `length(parts_json)`
//  and two rowid-weighted products. No `RawMessage`, no `JSONDecoder`, no
//  per-row `String`. Zero body decodes when nothing changed; the single real
//  reload in `loadSession()` remains the only batch when something did.
//
//  Why the revision counter AND the aggregates
//  ===========================================
//  `messageWriteRevision` is bumped by every message write in this actor
//  (`noteMessageWrite`), which is the precise signal. The aggregates are the
//  safety net: a write path that forgets to bump it — or data written by
//  another process/build while this one was suspended — still changes
//  count/length/updated_at/rowid weighting and forces the reload. Both are
//  compared by `SessionRefreshGate`.
//
//  The counter is in-memory only. That is deliberate and safe: the baseline is
//  also in-memory (on the view model), so both start together in a process. It
//  does not need to survive a relaunch, and it does not need a schema
//  migration.
//

import Foundation
import SQLite3
import SwiftAnthropic
import UIKit
import os.log

private let logger = AppLogger(category: "ChatStore")

extension ChatStore {

    // MARK: - Revision counter

    /// Bump the store-wide message-write revision. Call once per committed
    /// message write (append batch, in-place parts/error/updated_at rewrite,
    /// delete, truncation, prune, sort-order repair, remote merge, restore,
    /// compact-marker write). Cheap: one in-memory increment.
    ///
    /// - Parameters:
    ///   - sessionIds: sessions whose message content changed; diagnostic only.
    ///     The revision is store-wide so a caller that cannot name the session
    ///     (bulk delete, session cascade) still invalidates everything.
    ///   - reason: short tag for the debug trace.
    func noteMessageWrite(sessionIds: Set<String> = [], reason: String) {
        messageWriteRevision &+= 1
        // Debug only: this fires on every persisted iteration of a turn.
        logger.debug("[RefreshFingerprint] rev=\(messageWriteRevision) reason=\(reason) sessions=\(sessionIds.count)")
    }

    // MARK: - Fingerprint

    /// Aggregate, body-free description of one session's stored messages.
    ///
    /// `deviceId == nil` reads `messages`; otherwise the same aggregates over
    /// `remote_messages` for that device (that table has no `updated_at`, so
    /// `created_at` carries the change signal instead). The query never selects
    /// `parts_json` itself — only its length.
    ///
    /// Any SQL failure returns `nil` so the caller falls back to the legacy
    /// probe-and-load path instead of mistaking "cannot see the data" for
    /// "nothing changed".
    func sessionMessageFingerprint(sessionId: String, deviceId: String?) -> SessionMessageFingerprint? {
        let isRemote = deviceId != nil
        let sql: String
        if isRemote {
            sql = """
                SELECT COUNT(*), COALESCE(MAX(sort_order), -1),
                       COALESCE(SUM(sort_order + 1), 0),
                       COALESCE(SUM(CAST(created_at * 1000.0 AS INTEGER)), 0),
                       COALESCE(SUM(LENGTH(parts_json)), 0),
                       COALESCE(SUM((rowid + 1) * LENGTH(parts_json)), 0),
                       COALESCE(SUM((rowid + 1) * (sort_order + 1)), 0)
                FROM remote_messages WHERE session_id = ? AND device_id = ?
            """
        } else {
            sql = """
                SELECT COUNT(*), COALESCE(MAX(sort_order), -1),
                       COALESCE(SUM(sort_order + 1), 0),
                       COALESCE(SUM(CAST(updated_at * 1000.0 AS INTEGER)), 0),
                       COALESCE(SUM(LENGTH(parts_json)), 0),
                       COALESCE(SUM((rowid + 1) * LENGTH(parts_json)), 0),
                       COALESCE(SUM((rowid + 1) * (sort_order + 1)), 0)
                FROM messages WHERE session_id = ?
            """
        }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            logger.error("[RefreshFingerprint] prepare failed sid=\(sessionId.prefix(8)) remote=\(isRemote)")
            return nil
        }
        defer { sqlite3_finalize(stmt) }
        guard Self.bindTextChecked(stmt, at: 1, value: sessionId) else {
            logger.error("[RefreshFingerprint] bind failed sid=\(sessionId.prefix(8))")
            return nil
        }
        if let deviceId, !Self.bindTextChecked(stmt, at: 2, value: deviceId) {
            logger.error("[RefreshFingerprint] device bind failed sid=\(sessionId.prefix(8))")
            return nil
        }
        guard sqlite3_step(stmt) == SQLITE_ROW else {
            logger.error("[RefreshFingerprint] step failed sid=\(sessionId.prefix(8))")
            return nil
        }
        return SessionMessageFingerprint(
            revision: isRemote ? 0 : messageWriteRevision,
            messageCount: Int(sqlite3_column_int64(stmt, 0)),
            maxSortOrder: Int(sqlite3_column_int64(stmt, 1)),
            sortOrderSum: sqlite3_column_int64(stmt, 2),
            updatedAtMilliSum: sqlite3_column_int64(stmt, 3),
            partsLengthSum: sqlite3_column_int64(stmt, 4),
            partsLengthWeighted: sqlite3_column_int64(stmt, 5),
            rowSortOrderProduct: sqlite3_column_int64(stmt, 6)
        )
    }
}