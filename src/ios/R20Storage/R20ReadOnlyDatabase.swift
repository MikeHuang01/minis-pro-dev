import Foundation
import SQLite3

/// Independent read-only SQLite connection. Used for snapshots, bounded pages,
/// visible-text projections and cancellable search; it never shares the
/// ChatStore writer handle or creates an ordinary-database fallback.
final class R20ReadOnlyDatabase: @unchecked Sendable {
    private let lock = NSLock()
    private var db: OpaquePointer?
    private var cancelled = false
    private var activeStatements = Set<OpaquePointer>()

    init(fileURL: URL) throws {
        var handle: OpaquePointer?
        let rc = sqlite3_open_v2(fileURL.path, &handle, SQLITE_OPEN_READONLY | SQLITE_OPEN_FULLMUTEX, nil)
        guard rc == SQLITE_OK, let handle else {
            sqlite3_close(handle)
            throw R20StorageError.database("open read-only snapshot (rc=\(rc))")
        }
        self.db = handle
        sqlite3_busy_timeout(handle, 250)
        sqlite3_exec(handle, "PRAGMA query_only=ON", nil, nil, nil)
        sqlite3_progress_handler(handle, 512, { context in
            guard let context else { return 0 }
            let reader = Unmanaged<R20ReadOnlyDatabase>.fromOpaque(context).takeUnretainedValue()
            reader.lock.lock()
            let stop = reader.cancelled
            reader.lock.unlock()
            return stop ? 1 : 0
        }, Unmanaged.passUnretained(self).toOpaque())
    }

    deinit { close() }

    func cancel() {
        lock.lock()
        cancelled = true
        lock.unlock()
    }

    func close() {
        lock.lock()
        defer { lock.unlock() }
        cancelled = true
        if let db {
            for stmt in activeStatements { sqlite3_finalize(stmt) }
            activeStatements.removeAll()
            sqlite3_close(db)
            self.db = nil
        }
    }

    /// Store a fresh preview/version for a message snapshot in an explicitly
    /// injected ordinary root only. Search projections never include private
    /// rows; the R20SearchIndex API rejects ephemeral handles before this point.
    private func checkCancelled() throws {
        lock.lock()
        let stop = cancelled
        lock.unlock()
        if stop { throw R20StorageError.cancelled }
        if Task.isCancelled { throw R20StorageError.cancelled }
    }

    fileprivate func statement(_ sql: String) throws -> (OpaquePointer, OpaquePointer) {
        try checkCancelled()
        lock.lock()
        guard let db, !cancelled else {
            lock.unlock()
            throw R20StorageError.cancelled
        }
        var stmt: OpaquePointer?
        let rc = sqlite3_prepare_v2(db, sql, -1, &stmt, nil)
        guard rc == SQLITE_OK, let stmt else {
            let error = R20SQLite.error(db, "read prepare")
            sqlite3_finalize(stmt)
            lock.unlock()
            throw error
        }
        activeStatements.insert(stmt)
        lock.unlock()
        return (db, stmt)
    }

    private func finish(_ stmt: OpaquePointer) {
        sqlite3_finalize(stmt)
        lock.lock()
        activeStatements.remove(stmt)
        lock.unlock()
    }

    /// Short-lived read transaction gives every page a consistent snapshot.
    /// WAL writers may continue; the snapshot holds only the read mark.
    func withSnapshot<T>(_ body: (R20ReadTransaction) throws -> T) throws -> T {
        let (db, begin) = try statement("BEGIN DEFERRED")
        guard sqlite3_step(begin) == SQLITE_DONE else {
            let error = R20SQLite.error(db, "begin snapshot")
            finish(begin)
            throw error
        }
        finish(begin)
        let transaction = R20ReadTransaction(reader: self, db: db)
        do {
            let result = try body(transaction)
            try transaction.end()
            return result
        } catch {
            try? transaction.end()
            throw error
        }
    }

    fileprivate func stepRow(_ stmt: OpaquePointer, _ db: OpaquePointer) throws -> Bool {
        try checkCancelled()
        let rc = sqlite3_step(stmt)
        if rc == SQLITE_ROW { return true }
        if rc == SQLITE_DONE { return false }
        if rc == SQLITE_INTERRUPT { throw R20StorageError.cancelled }
        throw R20StorageError.database("read step")
    }

    fileprivate func release(_ stmt: OpaquePointer) { finish(stmt) }

    /// Project only the existing, transactionally maintained preview. Never
    /// decode tool arguments, reasoning, attachments or a conversation page.
    func sidebarLine(sessionID: String) throws -> String? {
        try withSnapshot { tx -> String? in
            let sql = "SELECT substr(preview_text,1,128) FROM sessions WHERE id = ? AND preview_sort_order IS NOT NULL LIMIT 1"
            let stmt = try tx.prepare(sql)
            defer { tx.release(stmt) }
            guard r20BindText(stmt, 1, sessionID) == SQLITE_OK, try tx.next(stmt),
                  let text = r20ColumnText(stmt, 0) else { return nil }
            let line = text.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
            return line.isEmpty ? nil : line
        }
    }

    /// Prove a first row committed without decoding any transcript bytes.
    func hasCommittedMessage(sessionID: String) throws -> Bool {
        try withSnapshot { tx in
            let stmt = try tx.prepare("SELECT 1 FROM messages WHERE session_id = ? LIMIT 1")
            defer { tx.release(stmt) }
            guard r20BindText(stmt, 1, sessionID) == SQLITE_OK else {
                throw R20StorageError.database("bind private sidebar session")
            }
            return try tx.next(stmt)
        }
    }

    /// Keyset-paginated raw rows. The comparison uses the exact persisted REAL
    /// timestamp, not a rounded display time, and never uses OFFSET.
    func messagePage(sessionId: String, request: R20MessagePageRequest) throws -> R20MessagePage {
        guard request.limit > 0, request.limit <= 500 else { throw R20StorageError.invalidArgument("page limit must be 1...500") }
        return try withSnapshot { tx in
            let columns = "id, session_id, role, parts_json, created_at, token_usage, reasoning_content, stream_interrupt_count, sort_order, error_info, model_id, model_display_name, provider_type, provider_instance_id, reasoning_echo"
            let order: String
            let condition: String
            let bindCursor: Bool
            switch request.direction {
            case .older:
                order = "sort_order DESC, created_at DESC, id DESC"
                condition = request.after == nil ? "" : "AND (sort_order, created_at, id) < (?, ?, ?)"
                bindCursor = request.after != nil
            case .newer:
                order = "sort_order ASC, created_at ASC, id ASC"
                condition = request.after == nil ? "" : "AND (sort_order, created_at, id) > (?, ?, ?)"
                bindCursor = request.after != nil
            case .forward:
                order = "sort_order ASC, created_at ASC, id ASC"
                condition = request.after == nil ? "" : "AND (sort_order, created_at, id) > (?, ?, ?)"
                bindCursor = request.after != nil
            }
            let sql = "SELECT \(columns) FROM messages WHERE session_id = ? \(condition) ORDER BY \(order) LIMIT ?"
            let stmt = try tx.prepare(sql)
            defer { tx.release(stmt) }
            guard r20BindText(stmt, 1, sessionId) == SQLITE_OK else { throw R20StorageError.database("bind private page session") }
            if bindCursor, let cursor = request.after {
                guard sqlite3_bind_int64(stmt, 2, Int64(cursor.sortOrder)) == SQLITE_OK,
                      sqlite3_bind_double(stmt, 3, cursor.createdAt) == SQLITE_OK,
                      r20BindText(stmt, 4, cursor.id) == SQLITE_OK else {
                    throw R20StorageError.database("bind private page cursor")
                }
            }
            let limitIndex: Int32 = bindCursor ? 5 : 2
            guard sqlite3_bind_int64(stmt, limitIndex, Int64(request.limit + 1)) == SQLITE_OK else {
                throw R20StorageError.database("bind private page limit")
            }
            var messages: [RawMessage] = []
            var hasMore = false
            while try tx.next(stmt) {
                if messages.count == request.limit { hasMore = true; break }
                guard let id = r20ColumnText(stmt, 0),
                      let sid = r20ColumnText(stmt, 1),
                      let roleText = r20ColumnText(stmt, 2),
                      let partsText = r20ColumnText(stmt, 3),
                      let role = MessageRole(rawValue: roleText) else { continue }
                let createdAt = Date(timeIntervalSince1970: sqlite3_column_double(stmt, 4))
                let usage: StoredTokenUsage? = r20ColumnText(stmt, 5).flatMap { text in
                    guard let data = text.data(using: .utf8) else { return nil }
                    return try? JSONDecoder().decode(StoredTokenUsage.self, from: data)
                }
                let parts: [ContentPart] = (try? JSONDecoder().decode([ContentPart].self, from: Data(partsText.utf8))) ?? []
                var message = RawMessage(id: id, sessionId: sid, role: role, parts: parts, createdAt: createdAt, tokenUsage: usage, reasoningContent: r20ColumnText(stmt, 6), streamInterruptCount: Int(sqlite3_column_int64(stmt, 7)))
                message.sortOrder = Int(sqlite3_column_int64(stmt, 8))
                message.errorInfo = r20ColumnText(stmt, 9)
                message.modelId = r20ColumnText(stmt, 10)
                message.modelDisplayName = r20ColumnText(stmt, 11)
                message.providerType = r20ColumnText(stmt, 12)
                message.providerInstanceId = r20ColumnText(stmt, 13)
                message.reasoningEchoJSON = r20ColumnText(stmt, 14)
                messages.append(message)
            }
            let next = messages.last.map { R20MessageCursor(sortOrder: $0.sortOrder, createdAt: $0.createdAt, id: $0.id) }
            return R20MessagePage(messages: messages, nextCursor: next, hasMore: hasMore)
        }
    }
}

/// Only alive inside `R20ReadOnlyDatabase.withSnapshot`. It rejects further
/// reads after end, so a row pointer cannot escape its transaction.
final class R20ReadTransaction {
    private unowned let reader: R20ReadOnlyDatabase
    private let db: OpaquePointer
    private var ended = false

    init(reader: R20ReadOnlyDatabase, db: OpaquePointer) {
        self.reader = reader
        self.db = db
    }

    func prepare(_ sql: String) throws -> OpaquePointer {
        guard !ended else { throw R20StorageError.database("read transaction already ended") }
        return try reader.statement(sql).1
    }

    func next(_ stmt: OpaquePointer) throws -> Bool {
        guard !ended else { throw R20StorageError.database("read transaction already ended") }
        return try reader.stepRow(stmt, db)
    }

    func release(_ stmt: OpaquePointer) {
        reader.release(stmt)
    }

    func end() throws {
        guard !ended else { return }
        ended = true
        var stmt: OpaquePointer?
        let rc = sqlite3_prepare_v2(db, "COMMIT", -1, &stmt, nil)
        if rc == SQLITE_OK, let stmt {
            let step = sqlite3_step(stmt)
            sqlite3_finalize(stmt)
            if step != SQLITE_DONE { throw R20StorageError.database("end read snapshot") }
        } else {
            sqlite3_finalize(stmt)
            throw R20StorageError.database("prepare end read snapshot")
        }
    }
}
