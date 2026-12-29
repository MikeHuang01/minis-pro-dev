//
//  ChatStore+SessionCRUD.swift
//  Minis - chat persistence (Agent/Chat)
//
//  ChatStore, creating sessions and the part_flags bitmask (what a message
//  contains) that list previews are computed from.
//
//  Map of the ChatStore files: ChatStore.swift.
//

import Foundation
import SQLite3
import SwiftAnthropic
import UIKit
import os.log

private let memDiagLogger = AppLogger(category: "MemDiag")

extension ChatStore {
    // MARK: - Session CRUD

    /// Compatibility wrapper for older callers. New persistence paths should
    /// use `createSessionChecked` so a failed write never produces a bindable
    /// draft id. nil means the transaction did not commit; no row or memory
    /// state was changed in that case.
    @discardableResult
    func createSession(modelId: String, title: String? = nil, source: String? = nil,
                       parentSessionId: String? = nil, parentToolUseId: String? = nil,
                       memoryEnabled: Bool = true) -> ChatSession {
        do {
            return try createSessionChecked(modelId: modelId, title: title, source: source,
                                            parentSessionId: parentSessionId, parentToolUseId: parentToolUseId,
                                            memoryEnabled: memoryEnabled)
        } catch {
            lastMaintenanceError = error as? R20StorageError
            memDiagLogger.error("[MemDiag] createSession FAILED: \(error.localizedDescription)")
            // Legacy callers have a non-optional return value. The value is
            // deliberately not inserted, and the typed API above is the path
            // for callers that must distinguish failure from a real session.
            return ChatSession(id: "r20-uncommitted-\(UUID().uuidString)", title: nil, category: nil, modelId: modelId, createdAt: Date(), updatedAt: Date(), source: source)
        }
    }

    // MARK: - part_flags (message preview bitmask)

    /// [T-ios-listsessions-part-flags] Bit positions in `messages.part_flags`.
    /// Only text/toolUse are tracked — those are the only types listSessions'
    /// preview picker cares about. mediaRef/toolResult intentionally set no bit
    /// (a user row with only toolResult parts stays flag 0, exactly matching the
    /// old `LIKE '%"type":"text"%'` filter that excluded tool_result-only rows).
    static let partFlagHasText: Int = 1      // bit0
    static let partFlagHasToolUse: Int = 2   // bit1

    /// Compute the part_flags bitmask from a decoded `[ContentPart]` (Swift
    /// write paths). Zero-cost: the caller is already iterating the parts.
    static func partFlags(for parts: [ContentPart]) -> Int {
        var flags = 0
        for part in parts {
            switch part {
            case .text(let s):
                // Match the old SQL: the LIKE only fired on the presence of a
                // text part, regardless of emptiness. Keep that (an empty text
                // part still set the bit under LIKE), so preview selection is
                // byte-for-byte identical.
                _ = s
                flags |= partFlagHasText
            case .toolUse:
                flags |= partFlagHasToolUse
            case .mediaRef, .toolResult:
                break
            }
        }
        return flags
    }

    /// Compute part_flags from a raw parts_json string (iCloud merge/backfill
    /// paths only have the JSON, not a decoded array). Uses the SAME
    /// substring test the old listSessions LIKE patterns used, so the derived
    /// flags exactly reproduce the previous behavior — including the JSON-key-
    /// order robustness of matching just `"type":"text"` / `"type":"toolUse"`.
    static func partFlags(fromPartsJSON json: String) -> Int {
        var flags = 0
        if json.contains("\"type\":\"text\"") { flags |= partFlagHasText }
        if json.contains("\"type\":\"toolUse\"") { flags |= partFlagHasToolUse }
        return flags
    }

    /// SQL expression that computes part_flags for a row in a pure-SQL
    /// INSERT…SELECT (the two remote-backfill paths). `col` is the qualified
    /// parts_json column reference (e.g. "rm.parts_json"). Mirrors
    /// `partFlags(fromPartsJSON:)` exactly, so SQL-inserted rows match Swift-
    /// inserted rows.
    static func partFlagsSQLExpr(_ col: String) -> String {
        "((CASE WHEN \(col) LIKE '%\"type\":\"text\"%' THEN \(partFlagHasText) ELSE 0 END) "
        + "| (CASE WHEN \(col) LIKE '%\"type\":\"toolUse\"%' THEN \(partFlagHasToolUse) ELSE 0 END))"
    }

    /// Total session count via a bare `COUNT(*)` — ~1ms even on a 100k-message
    /// DB, versus `listSessions().count` which runs 4 un-indexable
    /// `parts_json LIKE '%…%'` subqueries per session (~0.5s cold on a large
    /// DB). Callers that only need the number MUST use this: on the
    /// serialized ChatStore actor a full listSessions() head-of-line-blocks
    /// loadSession, which was the ~3s session-open stall
    /// [T-ios-session-coldload-listsessions-block].
    func sessionCount() -> Int {
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db, "SELECT COUNT(*) FROM sessions", -1, &stmt, nil) == SQLITE_OK else { return 0 }
        return sqlite3_step(stmt) == SQLITE_ROW ? Int(sqlite3_column_int64(stmt, 0)) : 0
    }
}
