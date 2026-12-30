//
//  ChatStore+Search.swift
//  Minis - chat persistence (Agent/Chat)
//
//  ChatStore, session search: searchSessions over titles and message text,
//  and the hit-line / snippet helpers for search results.
//
//  Map of the ChatStore files: ChatStore.swift.
//

import Foundation
import SQLite3
import SwiftAnthropic
import UIKit
import os.log

private let logger = AppLogger(category: "ChatStore")

// [T-search-multi-keyword] A search box entry is a list of keywords separated
// by whitespace, and a session is a result when ANY of them is found (OR): in
// its title, or in a message field the user can see. One keyword behaves
// exactly as the whole-string search did before.
// Pure (strings in, strings out) so the split, the escaping, the SQL and the
// highlight ranges are tested without the store.
// Kept byte-identical with MinisTests/Standalone/SearchHitLineTests.swift.
// BEGIN searchKeywords
enum SearchKeywords {
    /// Keywords past this many are ignored: each one adds a LIKE per message.
    static let maxTerms = 10

    /// The keywords of `query`: split on any whitespace (runs of it, tabs,
    /// newlines, the full-width space), empties dropped, a keyword repeated
    /// in another letter case kept once. Empty for a blank query.
    static func terms(_ query: String) -> [String] {
        var seen = Set<String>()
        var out: [String] = []
        for piece in query.split(whereSeparator: \.isWhitespace) {
            let term = String(piece)
            guard seen.insert(term.lowercased()).inserted else { continue }
            out.append(term)
            if out.count == maxTerms { break }
        }
        return out
    }

    /// `%term%` for LIKE ... ESCAPE '\': `%` and `_` in the keyword are
    /// matched as themselves, not as wildcards ("100%" used to match
    /// "1000 items", "a_b" matched "axb").
    static func likePattern(_ term: String) -> String {
        var escaped = ""
        for ch in term {
            if ch == "\\" || ch == "%" || ch == "_" { escaped.append("\\") }
            escaped.append(ch)
        }
        return "%\(escaped)%"
    }

    /// `(column LIKE ?1 ESCAPE '\' OR column LIKE ?2 ESCAPE '\' ...)`: the
    /// column holds any of the `termCount` patterns bound to ?1...?n.
    static func anyLike(_ column: String, termCount: Int) -> String {
        "(" + (1...max(1, termCount)).map { "\(column) LIKE ?\($0) ESCAPE '\\'" }.joined(separator: " OR ") + ")"
    }

    // [T-search-visible-only] SQL condition: message `m` holds one of the
    // patterns in a field the user can see - a text part, a tool call's input
    // or a tool's output. `parts_json LIKE` alone also matched opaque fields
    // (tool-call ids, Gemini thought signatures - random base64 in which a
    // short case-insensitive keyword like "gpt" turns up by chance), listing
    // sessions that never mention the keyword. The plain LIKE stays first as
    // the cheap prefilter; json_each only runs on its survivors.
    static func visibleHitClause(termCount n: Int) -> String {
        """
        \(anyLike("m.parts_json", termCount: n)) AND EXISTS (
            SELECT 1 FROM json_each(m.parts_json) p
            WHERE (json_extract(p.value, '$.type') = 'text' AND \(anyLike("json_extract(p.value, '$.value')", termCount: n)))
               OR (json_extract(p.value, '$.type') = 'toolUse' AND \(anyLike("json_extract(p.value, '$.value.input')", termCount: n)))
               OR (json_extract(p.value, '$.type') = 'toolResult' AND \(anyLike("json_extract(p.value, '$.value.output')", termCount: n))))
        """
    }

    // [T-search-visible-only] Sessions whose title matches, or holding a
    // message that shows a keyword in a visible field, with the newest such
    // message (SQLite's bare column beside MAX() is that row's).
    static func visibleSQL(termCount n: Int) -> String {
        """
        WITH newest AS (
            SELECT m.session_id, m.parts_json, MAX(m.sort_order)
            FROM messages m
            WHERE \(visibleHitClause(termCount: n))
            GROUP BY m.session_id)
        SELECT s.id, s.title, s.model_id, s.created_at, s.updated_at, s.category, n.parts_json
        FROM sessions s
        LEFT JOIN newest n ON n.session_id = s.id
        WHERE \(anyLike("s.title", termCount: n)) OR n.session_id IS NOT NULL
        ORDER BY s.updated_at DESC
        """
    }

    // Pre-JSON1 fallback: raw-JSON LIKE, as before. Rows it lists without a
    // visible line are still dropped by the caller.
    static func legacySQL(termCount n: Int) -> String {
        """
        SELECT DISTINCT s.id, s.title, s.model_id, s.created_at, s.updated_at, s.category,
               (SELECT m2.parts_json FROM messages m2
                WHERE m2.session_id = s.id AND \(anyLike("m2.parts_json", termCount: n))
                ORDER BY m2.sort_order DESC LIMIT 1)
        FROM sessions s
        LEFT JOIN messages m ON m.session_id = s.id
        WHERE \(anyLike("s.title", termCount: n)) OR \(anyLike("m.parts_json", termCount: n))
        GROUP BY s.id
        ORDER BY s.updated_at DESC
        """
    }

    /// The newest matching messages of one session (its id is bound after
    /// the patterns, to ?n+1).
    static func olderSQL(termCount n: Int, visibleOnly: Bool) -> String {
        """
        SELECT m.parts_json FROM messages m
        WHERE m.session_id = ?\(n + 1) AND \(visibleOnly ? visibleHitClause(termCount: n) : anyLike("m.parts_json", termCount: n))
        ORDER BY m.sort_order DESC LIMIT 20
        """
    }

    /// The first keyword, in the order typed, that occurs in `text`, with
    /// where it first occurs. Case-insensitive.
    static func firstHit(in text: String, terms: [String]) -> (range: Range<String.Index>, term: String)? {
        for term in terms where !term.isEmpty {
            if let range = text.range(of: term, options: .caseInsensitive) { return (range, term) }
        }
        return nil
    }

    /// Every occurrence of every keyword in `text`, in text order, with
    /// overlapping and touching occurrences joined ("gpt" and "gpt-5" in
    /// "GPT-5" are one range). What a row highlights.
    static func hitRanges(in text: String, terms: [String]) -> [Range<String.Index>] {
        var found: [Range<String.Index>] = []
        for term in terms where !term.isEmpty {
            var from = text.startIndex
            while from < text.endIndex,
                  let range = text.range(of: term, options: .caseInsensitive, range: from..<text.endIndex) {
                found.append(range)
                from = range.upperBound > range.lowerBound ? range.upperBound : text.index(after: range.lowerBound)
            }
        }
        found.sort { $0.lowerBound < $1.lowerBound }
        var merged: [Range<String.Index>] = []
        for range in found {
            if let last = merged.last, range.lowerBound <= last.upperBound {
                merged[merged.count - 1] = last.lowerBound..<max(last.upperBound, range.upperBound)
            } else {
                merged.append(range)
            }
        }
        return merged
    }
}
// END searchKeywords

extension ChatStore {
    /// Search sessions by keyword across title and message text content.
    /// Returns matching sessions with the line of the newest matching message
    /// that holds the keyword (if a message matched).
    struct SearchResult {
        let session: ChatSession
        /// [T-search-hit-line] The line of the newest matching message that
        /// holds the query, windowed around the hit (see searchHitLine), or
        /// nil when no message shows the query (title-only match, or a hit
        /// inside JSON structure the user never sees).
        let matchSnippet: String?
        /// Whether the title matched the query.
        let titleMatched: Bool
    }

    // [T-search-hit-line] The line of `text` holding the first
    // case-insensitive hit of a keyword, cut to at most `maxLength` characters
    // that keep the hit visible: up to `lead` characters of context before
    // it, the rest after, "…" marking every cut. nil when `text` contains
    // none of `terms`. A search result shows THIS instead of the session's
    // generic preview, so the user sees where the keyword was found.
    // [T-search-multi-keyword] With several keywords the line is the one of
    // the first keyword (in the order typed) that occurs at all; the row then
    // highlights every keyword that falls inside the window.
    // Kept byte-identical with MinisTests/Standalone/SearchHitLineTests.swift.
    // BEGIN searchHitLine
    static func searchHitLine(in text: String, terms: [String], maxLength: Int = 90, lead: Int = 18) -> String? {
        guard let found = SearchKeywords.firstHit(in: text, terms: terms) else { return nil }
        let hit = found.range
        let q = found.term
        let lineStart = text[..<hit.lowerBound].lastIndex(where: \.isNewline).map { text.index(after: $0) }
            ?? text.startIndex
        let lineEnd = text[hit.upperBound...].firstIndex(where: \.isNewline) ?? text.endIndex
        let line = Array(text[lineStart..<lineEnd])
        let hitStart = text.distance(from: lineStart, to: hit.lowerBound)
        let hitLength = text.distance(from: hit.lowerBound, to: hit.upperBound)
        var from = 0
        var to = line.count
        if line.count > maxLength {
            // Always `lead` characters before the hit, even near the line's
            // end: the row shows two lines, so a window that back-fills to
            // maxLength before a late hit pushes the keyword out of view.
            from = max(0, hitStart - lead)
            to = min(line.count, max(from + maxLength, hitStart + hitLength))
        }
        var window = String(line[from..<to])
        // Trim the window's own edge whitespace, but never into the hit.
        let body = window.trimmingCharacters(in: .whitespaces)
        if body.range(of: q, options: .caseInsensitive) != nil { window = body }
        return (from > 0 ? "…" : "") + window + (to < line.count ? "…" : "")
    }
    // END searchHitLine

    func searchSessions(query: String) async -> [SearchResult] {
        guard !isEphemeralStore, !closedForPrivateDomain, let db,
              !SearchKeywords.terms(query).isEmpty, !Task.isCancelled else { return [] }
        let defaults = UserDefaults.standard
        var indexed = !defaults.bool(forKey: "R21DisableSearchIndex")
        if indexed {
            do {
                let rebuild = defaults.bool(forKey: "R21RebuildSearchIndex")
                try ChatSearchReader.install(on: db, rebuild: rebuild)
                if rebuild { defaults.removeObject(forKey: "R21RebuildSearchIndex") }
                // Never make the first query wait for a whole history backfill.
                // One small batch covers normal edits; larger imports are drained
                // in the background while searches use the pre-index path.
                if try ChatSearchReader.refreshBatch(on: db) {
                    indexed = false
                    Task(priority: .utility) { await ChatSearchBackfill.shared.drain(self) }
                }
            } catch { indexed = false }
        }
        guard !Task.isCancelled else { return [] }
        let url = dbURL, useIndex = indexed
        let worker = Task.detached(priority: .userInitiated) {
            ChatSearchReader.read(url: url, query: query, indexed: useIndex)
        }
        return await withTaskCancellationHandler(operation: { await worker.value }, onCancel: { worker.cancel() })
    }

    fileprivate func refreshSearchBatch() throws -> Bool {
        guard !isEphemeralStore, !closedForPrivateDomain, let db,
              !UserDefaults.standard.bool(forKey: "R21DisableSearchIndex") else { return false }
        return try ChatSearchReader.refreshBatch(on: db)
    }
}

private actor ChatSearchBackfill {
    static let shared = ChatSearchBackfill()
    private var active = Set<ObjectIdentifier>()

    func drain(_ store: ChatStore) async {
        let key = ObjectIdentifier(store)
        guard active.insert(key).inserted else { return }
        defer { active.remove(key) }
        while !Task.isCancelled, (try? await store.refreshSearchBatch()) == true {
            await Task.yield()
        }
    }
}

private struct ChatSearchReader {
    typealias SearchResult = ChatStore.SearchResult
    let db: OpaquePointer

    static func read(url: URL, query: String, indexed: Bool) -> [SearchResult] {
        var handle: OpaquePointer?
        defer { sqlite3_close(handle) }
        guard sqlite3_open_v2(url.path, &handle, SQLITE_OPEN_READONLY | SQLITE_OPEN_FULLMUTEX, nil) == SQLITE_OK,
              let db = handle, !Task.isCancelled else { return [] }
        sqlite3_busy_timeout(db, 250)
        sqlite3_progress_handler(db, 512, { _ in Task.isCancelled ? 1 : 0 }, nil)
        #if DEBUG
        // PROFILE's final argument is elapsed nanoseconds, not the SQL text.
        // Never expand or log the statement: bindings contain user data.
        sqlite3_trace_v2(db, UInt32(SQLITE_TRACE_PROFILE), { _, _, pointer, duration in
            guard let pointer, let duration else { return 0 }
            let scans = sqlite3_stmt_status(OpaquePointer(pointer), SQLITE_STMTSTATUS_FULLSCAN_STEP, 1)
            let ns = duration.load(as: Int64.self)
            if ns >= 10_000_000 { logger.info("[Search] read ns=\(ns) fullscan=\(scans)") }
            return 0
        }, nil)
        #endif
        let reader = Self(db: db)
        if indexed, let hits = try? reader.projectedSearch(terms: SearchKeywords.terms(query)) {
            return Task.isCancelled ? [] : hits
        }
        guard !Task.isCancelled else { return [] }
        let hits = reader.searchSessions(query: query)
        return Task.isCancelled ? [] : hits
    }

    private enum Failure: Error { case unavailable }

    private static func execute(_ db: OpaquePointer, _ sql: String) throws {
        guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else { throw Failure.unavailable }
    }

    private static func prepare(_ db: OpaquePointer, _ sql: String) throws -> OpaquePointer {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { throw Failure.unavailable }
        return stmt
    }

    static func install(on db: OpaquePointer, rebuild: Bool) throws {
        if !rebuild, let stmt = try? prepare(db, "SELECT doc FROM r21_search_docs LIMIT 0") {
            sqlite3_finalize(stmt)
            return
        }
        try execute(db, "SAVEPOINT search_install")
        do {
            try execute(db, ChatSearchSchema.reset)
            try execute(db, ChatSearchSchema.install)
            try execute(db, ChatSearchSchema.triggers)
            // Probe both the extension and the tokenizer, not the OS version.
            if sqlite3_exec(db, "CREATE VIRTUAL TABLE r21_search_text USING fts5(body,tokenize='trigram')", nil, nil, nil) != SQLITE_OK {
                try execute(db, "CREATE TABLE r21_search_text(doc INTEGER PRIMARY KEY, body TEXT NOT NULL)")
            }
            try execute(db, "RELEASE search_install")
        } catch {
            try? execute(db, "ROLLBACK TO search_install; RELEASE search_install")
            throw error
        }
    }

    static func refreshBatch(on db: OpaquePointer) throws -> Bool {
        let pending = try prepare(db, """
            SELECT d.doc,d.kind,CASE d.kind WHEN 0 THEN coalesce(s.title,'') ELSE m.parts_json END,
                   coalesce(s.id,m.id) FROM r21_search_docs d
            LEFT JOIN sessions s ON d.kind=0 AND s.id=d.source
            LEFT JOIN messages m ON d.kind=1 AND m.id=d.source
            WHERE d.dirty=1 ORDER BY d.doc LIMIT 32
            """)
        defer { sqlite3_finalize(pending) }
        try execute(db, "SAVEPOINT search_batch")
        do {
            var rows: [(Int64, String?)] = []
            var bytes = 0
            while bytes < 512 * 1024 {
                let rc = sqlite3_step(pending)
                if rc == SQLITE_DONE { break }
                guard rc == SQLITE_ROW, !Task.isCancelled else { throw Failure.unavailable }
                let id = sqlite3_column_int64(pending, 0)
                guard sqlite3_column_type(pending, 3) != SQLITE_NULL else { rows.append((id,nil)); continue }
                bytes += Int(sqlite3_column_bytes(pending, 2))
                let raw = String(cString: sqlite3_column_text(pending, 2))
                rows.append((id, sqlite3_column_int(pending, 1) == 0 ? raw : projection(raw)))
            }
            sqlite3_reset(pending)
            if !rows.isEmpty {
                let remove = try prepare(db, "DELETE FROM r21_search_text WHERE rowid=?1")
                defer { sqlite3_finalize(remove) }
                let insert = try prepare(db, "INSERT INTO r21_search_text(rowid,body) VALUES(?1,?2)")
                defer { sqlite3_finalize(insert) }
                let clean = try prepare(db, "UPDATE r21_search_docs SET dirty=0 WHERE doc=?1")
                defer { sqlite3_finalize(clean) }
                let purge = try prepare(db, "DELETE FROM r21_search_docs WHERE doc=?1")
                defer { sqlite3_finalize(purge) }
                for (id, text) in rows {
                    for stmt in (text == nil ? [remove, purge] : [remove, insert, clean]) {
                        sqlite3_reset(stmt)
                        sqlite3_bind_int64(stmt, 1, id)
                        if stmt == insert, let text {
                            guard sqlite3_bind_text(stmt, 2, text, -1, searchBindTransient) == SQLITE_OK else { throw Failure.unavailable }
                        }
                        guard sqlite3_step(stmt) == SQLITE_DONE else { throw Failure.unavailable }
                    }
                }
            }
            // A full batch may have more work. Check the partial index so a
            // search at the exact boundary need not take the legacy path.
            var more = false
            if !rows.isEmpty {
                let remaining = try prepare(db, "SELECT 1 FROM r21_search_docs WHERE dirty=1 LIMIT 1")
                defer { sqlite3_finalize(remaining) }
                let status = sqlite3_step(remaining)
                guard status == SQLITE_ROW || status == SQLITE_DONE else { throw Failure.unavailable }
                more = status == SQLITE_ROW
            }
            try execute(db, "RELEASE search_batch")
            return more
        } catch {
            sqlite3_reset(pending)
            try? execute(db, "ROLLBACK TO search_batch; RELEASE search_batch")
            throw error
        }
    }

    private static func visible(_ raw: String) -> String {
        var t = RawMessage.stripSystemReminders(raw)
        while let start = t.range(of: "<user-attached-files>") {
            let end = t.range(of: "</user-attached-files>", range: start.upperBound..<t.endIndex)?.upperBound ?? t.endIndex
            t.removeSubrange(start.lowerBound..<end)
        }
        return RawMessage.stripAttachmentMarkers(t)
    }

    private static func projection(_ raw: String) -> String {
        guard let parts = try? JSONDecoder().decode([ContentPart].self, from: Data(raw.utf8)) else { return "" }
        var fields: [String] = []
        for part in parts {
            switch part {
            case .text(let text): fields.append(visible(text))
            case .toolUse(let call): fields += (toolInputStrings(call.input) + [call.input]).map(visible)
            case .toolResult(let result): fields.append(visible(result.output))
            default: break
            }
        }
        return fields.joined(separator: "\n").replacingOccurrences(of: "\0", with: "\n")
    }

    private static func searchHitLine(in text: String, terms: [String]) -> String? {
        ChatStore.searchHitLine(in: text, terms: terms)
    }

    private func projectedSearch(terms: [String]) throws -> [SearchResult] {
        // A dirty source means a writer committed between refresh and this
        // read. Never publish stale rows or miss a newly inserted message.
        let version = try Self.prepare(db, "PRAGMA data_version")
        defer { sqlite3_finalize(version) }
        func revision() throws -> Int64 {
            defer { sqlite3_reset(version) }
            guard sqlite3_step(version) == SQLITE_ROW else { throw Failure.unavailable }
            return sqlite3_column_int64(version, 0)
        }
        let start = try revision()
        let state = try Self.prepare(db, """
            SELECT sql FROM sqlite_master WHERE name='r21_search_text'
            AND NOT EXISTS (SELECT 1 FROM r21_search_docs WHERE dirty=1)
            """)
        defer { sqlite3_finalize(state) }
        guard sqlite3_step(state) == SQLITE_ROW else { throw Failure.unavailable }
        let virtual = String(cString: sqlite3_column_text(state, 0)).contains("VIRTUAL TABLE")
        sqlite3_reset(state)
        // Short or mixed OR queries must scan the visible projection. MATCH
        // can only return terms containing at least three Unicode scalars.
        let match = virtual && terms.allSatisfy { $0.unicodeScalars.count >= 3 && !$0.utf8.contains(0) }
        let predicate = match ? "r21_search_text MATCH ?1" : SearchKeywords.anyLike("body", termCount: terms.count)
        let next = match ? 2 : terms.count + 1
        let stmt = try Self.prepare(db, """
            WITH page AS (
                SELECT rowid AS doc FROM r21_search_text WHERE \(predicate) AND rowid > ?\(next)
                ORDER BY rowid LIMIT 128
            )
            SELECT p.doc,s.id,s.title,s.model_id,s.created_at,s.updated_at,s.category,
                   m.parts_json,m.sort_order,m.created_at,m.id
            FROM page p JOIN r21_search_docs d ON d.doc=p.doc
            LEFT JOIN messages m ON d.kind=1 AND m.id=d.source
            JOIN sessions s ON s.id=CASE d.kind WHEN 0 THEN d.source ELSE m.session_id END
            ORDER BY p.doc
            """)
        defer { sqlite3_finalize(stmt) }
        if match {
            let expression = terms.map { "\"" + $0.replacingOccurrences(of: "\"", with: "\"\"") + "\"" }.joined(separator: " OR ")
            sqlite3_bind_text(stmt, 1, expression, -1, Self.searchBindTransient)
        } else { Self.bindSearchPatterns(terms, to: stmt) }
        var results: [String: SearchResult] = [:]
        var newest: [String: (Int64, Double, String)] = [:]
        var cursor: Int64 = 0
        while true {
            sqlite3_bind_int64(stmt, Int32(next), cursor)
            var count = 0
            while true {
                guard !Task.isCancelled else { throw Failure.unavailable }
                let rc = sqlite3_step(stmt)
                if rc == SQLITE_DONE { break }
                guard rc == SQLITE_ROW else { throw Failure.unavailable }
                count += 1
                cursor = sqlite3_column_int64(stmt, 0)
                let id = String(cString: sqlite3_column_text(stmt, 1))
                let title = sqlite3_column_text(stmt, 2).map { String(cString: $0) }
                let titleHit = title.map { SearchKeywords.firstHit(in: $0, terms: terms) != nil } ?? false
                var snippet: String?
                if let message = sqlite3_column_text(stmt, 10) {
                    let key = (sqlite3_column_int64(stmt, 8), sqlite3_column_double(stmt, 9), String(cString: message))
                    if let best = newest[id], best >= key { continue }
                    snippet = searchSnippet(fromPartsJSON: String(cString: sqlite3_column_text(stmt, 7)), terms: terms)
                    guard snippet != nil else { continue }
                    newest[id] = key
                } else if !titleHit || results[id] != nil { continue }
                let session = ChatSession(id: id, title: title,
                    category: sqlite3_column_text(stmt, 6).map { String(cString: $0) },
                    modelId: String(cString: sqlite3_column_text(stmt, 3)),
                    createdAt: Date(timeIntervalSince1970: sqlite3_column_double(stmt, 4)),
                    updatedAt: Date(timeIntervalSince1970: sqlite3_column_double(stmt, 5)), lastMessage: snippet)
                results[id] = SearchResult(session: session, matchSnippet: snippet, titleMatched: titleHit)
            }
            sqlite3_reset(stmt)
            guard try revision() == start else { throw Failure.unavailable }
            if count < 128 { break }
        }
        return results.values.sorted(by: Self.newestFirst)
    }

    private static func newestFirst(_ a: SearchResult, _ b: SearchResult) -> Bool {
        (a.session.updatedAt, a.session.createdAt, a.session.id) > (b.session.updatedAt, b.session.createdAt, b.session.id)
    }

    /// [T-search-hit-line] The display line for a matched message: the first
    /// hit in its visible text, then in its tool calls' inputs, then in their
    /// outputs. Tool hits are prefixed with 🔧 (and the tool name where the
    /// part carries it) so the user can tell a hit in a command or its
    /// output from one in the conversation. Markdown syntax is stripped from
    /// the line when that keeps a hit intact. nil when no part shows any
    /// keyword — `parts_json LIKE` also matches JSON keys and escapes.
    private func searchSnippet(fromPartsJSON json: String, terms: [String]) -> String? {
        guard let data = json.data(using: .utf8),
              let parts = try? JSONDecoder().decode([ContentPart].self, from: data) else { return nil }
        func readable(_ line: String) -> String {
            let plain = MarkdownStripper.plainText(line, inlinePassCap: MarkdownStripper.inlinePassCap)
                .trimmingCharacters(in: .whitespaces)
            return SearchKeywords.firstHit(in: plain, terms: terms) != nil ? plain : line
        }
        for part in parts {
            guard case .text(var t) = part else { continue }
            // visible applies RawMessage.stripSystemReminders(t) and strips <user-attached-files>.
            t = Self.visible(t)
            if let line = Self.searchHitLine(in: t, terms: terms) { return readable(line) }
        }
        for part in parts {
            guard case .toolUse(let tu) = part else { continue }
            // Search the input's string values (what the tool card shows), so
            // the line is real text rather than escaped JSON ("…\\n4. …");
            // the raw JSON only as a last resort (a hit in a key name).
            for text in Self.toolInputStrings(tu.input) + [tu.input] {
                if let line = Self.searchHitLine(in: Self.visible(text), terms: terms) { return "🔧 \(tu.name): \(line)" }
            }
        }
        for part in parts {
            guard case .toolResult(let tr) = part,
                  let line = Self.searchHitLine(in: Self.visible(tr.output), terms: terms) else { continue }
            return "🔧 \(line)"
        }
        return nil
    }

    /// [T-search-visible-only] The string values of a tool call's JSON input,
    /// depth-first, keys in sorted order for determinism. Empty when the
    /// input is not JSON.
    // Kept byte-identical with MinisTests/Standalone/SearchHitLineTests.swift.
    // BEGIN toolInputStrings
    static func toolInputStrings(_ input: String) -> [String] {
        guard let data = input.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]) else { return [] }
        var out: [String] = []
        func walk(_ v: Any) {
            if let s = v as? String { out.append(s) }
            else if let a = v as? [Any] { a.forEach(walk) }
            else if let d = v as? [String: Any] { for k in d.keys.sorted() { if let x = d[k] { walk(x) } } }
        }
        walk(obj)
        return out
    }
    // END toolInputStrings

    /// [T-search-hit-line] When the newest matching message shows nothing
    /// (its hit was in JSON structure), look further back through a few more
    /// matching messages for a line that does.
    private func olderSearchSnippet(sessionId: String, terms: [String], visibleOnly: Bool) -> String? {
        let sql = SearchKeywords.olderSQL(termCount: terms.count, visibleOnly: visibleOnly)
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return nil }
        Self.bindSearchPatterns(terms, to: stmt)
        sqlite3_bind_text(stmt, Int32(terms.count + 1), sessionId, -1, Self.searchBindTransient)
        var first = true
        while sqlite3_step(stmt) == SQLITE_ROW {
            // The newest one was already tried by the caller.
            if first { first = false; continue }
            guard let json = sqlite3_column_text(stmt, 0).map({ String(cString: $0) }) else { continue }
            if let snippet = searchSnippet(fromPartsJSON: json, terms: terms) { return snippet }
        }
        return nil
    }

    // SQLITE_TRANSIENT: SQLite copies each pattern, so the temporary string
    // backing it may go away before the statement steps.
    private static let searchBindTransient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    /// [T-search-multi-keyword] Bind keyword k's LIKE pattern to ?k (1-based).
    private static func bindSearchPatterns(_ terms: [String], to stmt: OpaquePointer?) {
        for (i, term) in terms.enumerated() {
            sqlite3_bind_text(stmt, Int32(i + 1), SearchKeywords.likePattern(term), -1, searchBindTransient)
        }
    }

    func searchSessions(query: String) -> [SearchResult] {
        // [T-search-multi-keyword] Whitespace separates keywords; a session
        // matching ANY of them is a result. Nothing but whitespace: no search.
        let terms = SearchKeywords.terms(query)
        guard !terms.isEmpty else { return [] }
        let visibleSQL = SearchKeywords.visibleSQL(termCount: terms.count)
        let legacySQL = SearchKeywords.legacySQL(termCount: terms.count)
        var stmt: OpaquePointer?
        var results: [SearchResult] = []
        var visibleOnly = true
        if sqlite3_prepare_v2(db, visibleSQL, -1, &stmt, nil) != SQLITE_OK {
            logger.warning("[Search] visible-field query unavailable — raw-JSON fallback")
            sqlite3_finalize(stmt)
            stmt = nil
            visibleOnly = false
            guard sqlite3_prepare_v2(db, legacySQL, -1, &stmt, nil) == SQLITE_OK else {
                sqlite3_finalize(stmt)
                return []
            }
        }
        Self.bindSearchPatterns(terms, to: stmt)

        // [T-search-hit-line] Bound the look-further-back work: each attempt
        // decodes up to 20 messages on this actor. Results are newest first,
        // so the budget goes to the rows users see.
        var fallbackBudget = 40
        var dropped = 0
        while sqlite3_step(stmt) == SQLITE_ROW {
            let id = String(cString: sqlite3_column_text(stmt, 0))
            let title = sqlite3_column_text(stmt, 1).map { String(cString: $0) }
            let modelId = String(cString: sqlite3_column_text(stmt, 2))
            let createdAt = Date(timeIntervalSince1970: sqlite3_column_double(stmt, 3))
            let updatedAt = Date(timeIntervalSince1970: sqlite3_column_double(stmt, 4))
            let category = sqlite3_column_text(stmt, 5).map { String(cString: $0) }
            let matchedPartsJSON = sqlite3_column_text(stmt, 6).map { String(cString: $0) }

            let titleMatched = title.map { SearchKeywords.firstHit(in: $0, terms: terms) != nil } ?? false
            // [T-search-hit-line] The line that actually holds a keyword,
            // not the matched message's generic preview (which often did
            // not contain it, so nothing could be highlighted).
            var snippet = matchedPartsJSON.flatMap { searchSnippet(fromPartsJSON: $0, terms: terms) }
            if snippet == nil, matchedPartsJSON != nil, fallbackBudget > 0 {
                fallbackBudget -= 1
                snippet = olderSearchSnippet(sessionId: id, terms: terms, visibleOnly: visibleOnly)
            }
            // [T-search-visible-only] Every result must show why it is one:
            // a highlighted title or a line holding a keyword. A session whose
            // only hits are in text the user never sees (a <system-reminder>,
            // an opaque field on the legacy path) is not a result.
            guard titleMatched || snippet != nil else {
                dropped += 1
                continue
            }

            let session = ChatSession(
                id: id, title: title, category: category, modelId: modelId,
                createdAt: createdAt, updatedAt: updatedAt, lastMessage: snippet
            )
            results.append(SearchResult(session: session, matchSnippet: snippet, titleMatched: titleMatched))
        }
        sqlite3_finalize(stmt)
        if dropped > 0 {
            logger.info("[Search] dropped \(dropped) session(s) with no visible hit (visibleOnly=\(visibleOnly), budgetLeft=\(fallbackBudget))")
        }
        return results.sorted(by: Self.newestFirst)
    }
}
