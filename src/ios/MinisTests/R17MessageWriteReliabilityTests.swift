import XCTest
import Foundation
import SQLite3
@testable import Minis

/// R17 D1 — message writes must not report failure as success.
///
/// Every test uses a real temporary `ChatStore(baseURL:)` backed by a real
/// SQLite file, plus triggers / PRAGMA query_only to make writes fail at a
/// chosen statement. We assert BOTH the return value and the observable state:
/// rows, session updated_at, stored preview, dirty records,
/// pendingSyncSessionIds, session-list cache bookkeeping and the post-commit
/// `.sessionDidUpdate` notification.
///
/// Run in Xcode (MinisTests is a file-system-synchronized group, so this file
/// is auto-included; do not move it into Standalone):
///   xcodebuild test -project src/ios/Minis.xcodeproj -scheme Minis \
///     -destination 'platform=iOS Simulator,name=iPhone 16' \
///     -only-testing:MinisTests/R17MessageWriteReliabilityTests
@MainActor
final class R17MessageWriteReliabilityTests: XCTestCase {

    // MARK: - Fixtures / recorders

    private final class SessionUpdateRecorder: @unchecked Sendable {
        private let lock = NSLock()
        private var counts: [String: Int] = [:]

        func record(_ object: Any?) {
            guard let sid = object as? String else { return }
            lock.lock()
            defer { lock.unlock() }
            counts[sid, default: 0] += 1
        }

        func count(for sessionId: String) -> Int {
            lock.lock()
            defer { lock.unlock() }
            return counts[sessionId] ?? 0
        }

        func reset() {
            lock.lock()
            defer { lock.unlock() }
            counts.removeAll()
        }
    }

    private struct MessageRow: Equatable {
        let sessionId: String
        let role: String
        let partsJSON: String
        let sortOrder: Int
        let createdAt: Double
        let updatedAt: Double
        let partFlags: Int
    }

    private struct SessionRow: Equatable {
        let updatedAt: Double
        let previewText: String?
        let previewSortOrder: Int?
    }

    private struct CacheSnapshot: Equatable {
        let needsFullRebuild: Bool
        let dirtySessionIds: Set<String>
    }

    private struct ThrowingEncodable: Encodable {
        struct Boom: Error {}
        func encode(to encoder: Encoder) throws { throw Boom() }
    }

    private var root: URL!
    private var store: ChatStore!
    private var recorder: SessionUpdateRecorder!
    private var notificationToken: NSObjectProtocol?
    private let zoneName = "r17-d1-test-zone"
    private let fixedDate = Date(timeIntervalSince1970: 1_700_000_000)

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("r17-d1-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        store = ChatStore(baseURL: root.appendingPathComponent("MinisChat", isDirectory: true))
        await store.setSyncZoneName(zoneName)
        let box = SessionUpdateRecorder()
        recorder = box
        notificationToken = NotificationCenter.default.addObserver(
            forName: .sessionDidUpdate, object: nil, queue: nil
        ) { [weak box] note in
            box?.record(note.object)
        }
    }

    override func tearDown() async throws {
        if let token = notificationToken {
            NotificationCenter.default.removeObserver(token)
        }
        notificationToken = nil
        recorder = nil
        store = nil
        if let root {
            try? FileManager.default.removeItem(at: root)
        }
    }

    // MARK: - Fixture helpers

    private func makeSession(_ title: String = "r17") async -> String {
        let session = await store.createSession(modelId: "r17-test-model", title: title)
        return session.id
    }

    private func message(
        _ id: String,
        _ sessionId: String,
        role: MessageRole = .user,
        text: String,
        at date: Date? = nil
    ) -> RawMessage {
        RawMessage(
            id: id,
            sessionId: sessionId,
            role: role,
            parts: [.text(text)],
            createdAt: date ?? fixedDate
        )
    }

    private func execSQL(_ sql: String) async -> Bool {
        guard let db = await store.db else { return false }
        return sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK
    }

    private func queryInt(_ sql: String, text: String? = nil) async -> Int {
        guard let db = await store.db else { return -1 }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            sqlite3_finalize(stmt)
            return -1
        }
        defer { sqlite3_finalize(stmt) }
        if let text {
            guard sqlite3_bind_text(stmt, 1, (text as NSString).utf8String, -1, nil) == SQLITE_OK else { return -1 }
        }
        guard sqlite3_step(stmt) == SQLITE_ROW else { return -1 }
        return Int(sqlite3_column_int64(stmt, 0))
    }

    private func messageRow(_ id: String) async -> MessageRow? {
        guard let db = await store.db else { return nil }
        let sql = "SELECT session_id, role, parts_json, sort_order, created_at, COALESCE(updated_at, -1), part_flags FROM messages WHERE id = ?"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            sqlite3_finalize(stmt)
            return nil
        }
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_bind_text(stmt, 1, (id as NSString).utf8String, -1, nil) == SQLITE_OK,
              sqlite3_step(stmt) == SQLITE_ROW else { return nil }
        return MessageRow(
            sessionId: String(cString: sqlite3_column_text(stmt, 0)),
            role: String(cString: sqlite3_column_text(stmt, 1)),
            partsJSON: String(cString: sqlite3_column_text(stmt, 2)),
            sortOrder: Int(sqlite3_column_int64(stmt, 3)),
            createdAt: sqlite3_column_double(stmt, 4),
            updatedAt: sqlite3_column_double(stmt, 5),
            partFlags: Int(sqlite3_column_int64(stmt, 6))
        )
    }

    private func sessionRow(_ id: String) async -> SessionRow? {
        guard let db = await store.db else { return nil }
        let sql = "SELECT updated_at, preview_text, preview_sort_order FROM sessions WHERE id = ?"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            sqlite3_finalize(stmt)
            return nil
        }
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_bind_text(stmt, 1, (id as NSString).utf8String, -1, nil) == SQLITE_OK,
              sqlite3_step(stmt) == SQLITE_ROW else { return nil }
        let previewText = sqlite3_column_text(stmt, 1).map { String(cString: $0) }
        let previewSortOrder: Int? = sqlite3_column_type(stmt, 2) != SQLITE_NULL
            ? Int(sqlite3_column_int64(stmt, 2)) : nil
        return SessionRow(
            updatedAt: sqlite3_column_double(stmt, 0),
            previewText: previewText,
            previewSortOrder: previewSortOrder
        )
    }

    private func sortOrders(_ sessionId: String) async -> [Int] {
        let messages = await store.loadMessages(sessionId: sessionId)
        return messages.map { $0.sortOrder }
    }

    private func messageCount(_ sessionId: String) async -> Int {
        await queryInt("SELECT COUNT(*) FROM messages WHERE session_id = ?", text: sessionId)
    }

    private func totalDirty() async -> Int {
        await queryInt("SELECT COUNT(*) FROM sync_dirty_records")
    }

    private func dirtyCount(recordId: String) async -> Int {
        await queryInt("SELECT COUNT(*) FROM sync_dirty_records WHERE record_id = ?", text: recordId)
    }

    private func pendingIds() async -> Set<String> {
        await store.pendingSyncSessionIds
    }

    private func cacheSnapshot() async -> CacheSnapshot {
        let full = await store.sessionListNeedsFullRebuild
        let dirty = await store.dirtySessionIds
        return CacheSnapshot(needsFullRebuild: full, dirtySessionIds: dirty)
    }

    private func clearDirty() async {
        let ok = await execSQL("DELETE FROM sync_dirty_records")
        XCTAssertTrue(ok, "could not clear sync_dirty_records")
    }

    private func createRejectTrigger(
        _ name: String,
        on table: String,
        event: String,
        whenClause: String? = nil
    ) async {
        let whenPart = whenClause.map { " WHEN \($0)" } ?? ""
        let sql = "CREATE TRIGGER \(name) BEFORE \(event) ON \(table)\(whenPart) BEGIN SELECT RAISE(ABORT, 'r17 test reject'); END"
        let ok = await execSQL(sql)
        XCTAssertTrue(ok, "could not create trigger: \(sql)")
    }

    private func dropTrigger(_ name: String) async {
        let ok = await execSQL("DROP TRIGGER IF EXISTS \(name)")
        XCTAssertTrue(ok, "could not drop trigger \(name)")
    }

    // MARK: - Encoding helper

    /// ContentPart / StoredTokenUsage are plain Codable values and cannot throw
    /// from JSONEncoder in practice, so the encoding-failure branch is covered
    /// through the same helper `appendMessages` / `updateMessageParts` call,
    /// using a real throwing Encodable.
    func testMessageWriteCodingThrowsForFailingEncodable() throws {
        XCTAssertThrowsError(try R17MessageWriteCoding.encodeJSON(ThrowingEncodable()))
        let encoded = try R17MessageWriteCoding.encodeJSON([ContentPart.text("ok")])
        XCTAssertFalse(encoded.isEmpty)
    }

    // MARK: - appendMessages: failure atomicity

    func testBatchTriggerFailureRollsBackEarlierRowsAndRetryWritesEachRowOnce() async {
        let sid = await makeSession("batch-fail")
        let baseline = message("baseline", sid, text: "baseline")
        let baselineOK = await store.appendMessages([baseline])
        XCTAssertTrue(baselineOK)
        await clearDirty()
        recorder.reset()

        let rowBefore = await messageRow("baseline")
        let sessionBefore = await sessionRow(sid)
        let pendingBefore = await pendingIds()
        XCTAssertNotNil(rowBefore)
        XCTAssertNotNil(sessionBefore)

        await createRejectTrigger("r17_reject_bad_insert", on: "messages", event: "INSERT", whenClause: "NEW.id = 'bad'")

        let batch = [
            message("good-1", sid, text: "first"),
            message("bad", sid, text: "second"),
            message("after-bad", sid, text: "third")
        ]
        let failed = await store.appendMessages(batch)
        XCTAssertFalse(failed, "a mid-batch INSERT failure must return false")

        let countAfterFailure = await messageCount(sid)
        let rowAfter = await messageRow("baseline")
        let sessionAfter = await sessionRow(sid)
        let dirtyAfter = await totalDirty()
        let pendingAfter = await pendingIds()
        XCTAssertEqual(countAfterFailure, 1, "earlier rows of the failed batch must be rolled back")
        XCTAssertEqual(rowAfter, rowBefore, "existing row must be untouched")
        XCTAssertEqual(sessionAfter, sessionBefore, "session updated_at / preview must be untouched")
        XCTAssertEqual(dirtyAfter, 0, "no dirty records may survive a rollback")
        XCTAssertEqual(pendingAfter, pendingBefore, "pendingSyncSessionIds must be untouched before COMMIT")
        XCTAssertEqual(recorder.count(for: sid), 0, "no success notification on failure")
        let badRow = await messageRow("bad")
        XCTAssertNil(badRow)

        // Connection must remain usable after ROLLBACK; retry inserts each row once.
        await dropTrigger("r17_reject_bad_insert")
        let retried = await store.appendMessages(batch)
        XCTAssertTrue(retried)
        let countAfterRetry = await messageCount(sid)
        let orders = await sortOrders(sid)
        let sessionFinal = await sessionRow(sid)
        let dirtyFinal = await totalDirty()
        let pendingFinal = await pendingIds()
        XCTAssertEqual(countAfterRetry, 4, "baseline + 3 batch rows, no duplicates on retry")
        XCTAssertEqual(orders, [0, 1, 2, 3], "sort_order must increase in-transaction without duplicates")
        XCTAssertEqual(sessionFinal?.previewText, "third")
        XCTAssertEqual(sessionFinal?.previewSortOrder, 3)
        XCTAssertGreaterThan(dirtyFinal, 0)
        XCTAssertTrue(pendingFinal.contains(sid))
        XCTAssertEqual(recorder.count(for: sid), 1, "exactly one success notification after COMMIT")
    }

    func testForeignKeyConstraintFailureRollsBackEarlierRowInBatch() async {
        let sid = await makeSession("fk-fail")
        let sessionBefore = await sessionRow(sid)
        recorder.reset()

        let batch = [
            message("good", sid, text: "ok"),
            message("orphan", "r17-session-that-does-not-exist", text: "no parent")
        ]
        let failed = await store.appendMessages(batch)
        XCTAssertFalse(failed)

        let countAfter = await messageCount(sid)
        let rowAfter = await messageRow("good")
        let sessionAfter = await sessionRow(sid)
        let dirtyAfter = await totalDirty()
        let pendingAfter = await pendingIds()
        XCTAssertEqual(countAfter, 0)
        XCTAssertNil(rowAfter)
        XCTAssertEqual(sessionAfter, sessionBefore)
        XCTAssertEqual(dirtyAfter, 0)
        XCTAssertFalse(pendingAfter.contains(sid))
        XCTAssertEqual(recorder.count(for: sid), 0)

        let retried = await store.appendMessages([message("good", sid, text: "ok")])
        XCTAssertTrue(retried)
        let countAfterRetry = await messageCount(sid)
        XCTAssertEqual(countAfterRetry, 1)
        XCTAssertEqual(recorder.count(for: sid), 1)
    }

    func testReadOnlyInsertFailureLeavesStateAndRecoversWhenWritableAgain() async {
        let sid = await makeSession("readonly")
        let baselineOK = await store.appendMessages([message("m0", sid, text: "baseline")])
        XCTAssertTrue(baselineOK)
        await clearDirty()
        recorder.reset()

        let rowBefore = await messageRow("m0")
        let sessionBefore = await sessionRow(sid)
        let pendingBefore = await pendingIds()
        XCTAssertNotNil(rowBefore)
        XCTAssertNotNil(sessionBefore)

        let readOnlyOn = await execSQL("PRAGMA query_only = ON")
        XCTAssertTrue(readOnlyOn)

        let failed = await store.appendMessages([message("m1", sid, text: "second")])
        XCTAssertFalse(failed, "INSERT on a read-only connection must return false")

        let countAfter = await messageCount(sid)
        let rowAfter = await messageRow("m0")
        let sessionAfter = await sessionRow(sid)
        let dirtyAfter = await totalDirty()
        let pendingAfter = await pendingIds()
        XCTAssertEqual(countAfter, 1)
        XCTAssertEqual(rowAfter, rowBefore)
        XCTAssertEqual(sessionAfter, sessionBefore)
        XCTAssertEqual(dirtyAfter, 0)
        XCTAssertEqual(pendingAfter, pendingBefore)
        XCTAssertEqual(recorder.count(for: sid), 0)

        let readOnlyOff = await execSQL("PRAGMA query_only = OFF")
        XCTAssertTrue(readOnlyOff)
        let retried = await store.appendMessages([message("m1", sid, text: "second")])
        XCTAssertTrue(retried, "the same connection/store must be writable again after a failed INSERT")
        let countAfterRetry = await messageCount(sid)
        let orders = await sortOrders(sid)
        let sessionFinal = await sessionRow(sid)
        XCTAssertEqual(countAfterRetry, 2)
        XCTAssertEqual(orders, [0, 1])
        XCTAssertEqual(sessionFinal?.previewText, "second")
        XCTAssertEqual(recorder.count(for: sid), 1)
    }

    func testAppendRollsBackWhenPreviewWriteIsRejected() async {
        let sid = await makeSession("preview-reject")
        let sessionBefore = await sessionRow(sid)
        recorder.reset()

        await createRejectTrigger("r17_reject_preview_update", on: "sessions", event: "UPDATE", whenClause: "NEW.id = '\(sid)'")
        let failed = await store.appendMessages([message("m1", sid, text: "hello")])
        XCTAssertFalse(failed)

        let countAfter = await messageCount(sid)
        let sessionAfter = await sessionRow(sid)
        let dirtyAfter = await totalDirty()
        let pendingAfter = await pendingIds()
        XCTAssertEqual(countAfter, 0, "the message row must roll back with its failed preview write")
        XCTAssertEqual(sessionAfter, sessionBefore)
        XCTAssertEqual(dirtyAfter, 0)
        XCTAssertFalse(pendingAfter.contains(sid))
        XCTAssertEqual(recorder.count(for: sid), 0)

        await dropTrigger("r17_reject_preview_update")
        let retried = await store.appendMessages([message("m1", sid, text: "hello")])
        XCTAssertTrue(retried)
        let countAfterRetry = await messageCount(sid)
        let sessionFinal = await sessionRow(sid)
        XCTAssertEqual(countAfterRetry, 1)
        XCTAssertEqual(sessionFinal?.previewText, "hello")
        XCTAssertEqual(recorder.count(for: sid), 1)
    }

    func testAppendRollsBackWhenDirtyWriteIsRejected() async {
        let sid = await makeSession("dirty-reject")
        let sessionBefore = await sessionRow(sid)
        recorder.reset()

        await createRejectTrigger("r17_reject_dirty_insert", on: "sync_dirty_records", event: "INSERT")
        let failed = await store.appendMessages([message("m1", sid, text: "hello")])
        XCTAssertFalse(failed)

        let countAfter = await messageCount(sid)
        let sessionAfter = await sessionRow(sid)
        let dirtyAfter = await totalDirty()
        let pendingAfter = await pendingIds()
        XCTAssertEqual(countAfter, 0)
        XCTAssertEqual(sessionAfter, sessionBefore)
        XCTAssertEqual(dirtyAfter, 0)
        XCTAssertFalse(pendingAfter.contains(sid))
        XCTAssertEqual(recorder.count(for: sid), 0)

        await dropTrigger("r17_reject_dirty_insert")
        let retried = await store.appendMessages([message("m1", sid, text: "hello")])
        XCTAssertTrue(retried)
        let countAfterRetry = await messageCount(sid)
        let dirtyFinal = await dirtyCount(recordId: "m1")
        XCTAssertEqual(countAfterRetry, 1)
        XCTAssertGreaterThan(dirtyFinal, 0, "message dirty mark must be written once the transaction can commit")
        XCTAssertEqual(recorder.count(for: sid), 1)
    }

    // MARK: - appendMessages: success contract

    func testFreshSchemaCreatesTablesBeforeAddingSyncAndFolderColumns() async {
        // A new ChatStore starts with an empty SQLite file. `addColumnIfMissing`
        // on an absent table silently does nothing, so migrations for tables
        // created later in createTables() must run after their CREATE TABLE.
        let dirtyColumns = await queryInt("SELECT COUNT(*) FROM pragma_table_info('sync_dirty_records') WHERE name IN ('priority', 'created_at')")
        let deviceColumns = await queryInt("SELECT COUNT(*) FROM pragma_table_info('sync_devices') WHERE name = 'upload_types'")
        let folderColumns = await queryInt("SELECT COUNT(*) FROM pragma_table_info('folders') WHERE name IN ('pinned_at', 'description')")
        XCTAssertEqual(dirtyColumns, 2)
        XCTAssertEqual(deviceColumns, 1)
        XCTAssertEqual(folderColumns, 2)

        let sid = await makeSession("fresh-schema")
        let appended = await store.appendMessages([message("fresh-schema-message", sid, text: "usable")])
        XCTAssertTrue(appended)
        let dirty = await dirtyCount(recordId: "fresh-schema-message")
        XCTAssertGreaterThan(dirty, 0)
    }

    func testSuccessfulAppendAssignsIncreasingSortOrdersAndNotifiesAfterCommit() async {
        let sid = await makeSession("success")
        let sessionBefore = await sessionRow(sid)
        recorder.reset()

        let firstBatchOK = await store.appendMessages([
            message("m0", sid, text: "first"),
            message("m1", sid, text: "second"),
            message("m2", sid, text: "third")
        ])
        XCTAssertTrue(firstBatchOK)

        let ordersAfterFirst = await sortOrders(sid)
        let sessionAfterFirst = await sessionRow(sid)
        let pendingAfterFirst = await pendingIds()
        XCTAssertEqual(ordersAfterFirst, [0, 1, 2])
        XCTAssertEqual(sessionAfterFirst?.previewText, "third")
        XCTAssertEqual(sessionAfterFirst?.previewSortOrder, 2)
        if let before = sessionBefore, let after = sessionAfterFirst {
            XCTAssertGreaterThan(after.updatedAt, before.updatedAt)
        } else {
            XCTFail("session row missing")
        }
        XCTAssertTrue(pendingAfterFirst.contains(sid))
        XCTAssertEqual(recorder.count(for: sid), 1)

        for id in ["m0", "m1", "m2", sid] {
            let dirty = await dirtyCount(recordId: id)
            XCTAssertGreaterThan(dirty, 0, "expected dirty record for \(id)")
        }

        let secondBatchOK = await store.appendMessages([
            message("m3", sid, text: "fourth"),
            message("m4", sid, text: "fifth")
        ])
        XCTAssertTrue(secondBatchOK)
        let ordersFinal = await sortOrders(sid)
        let sessionFinal = await sessionRow(sid)
        XCTAssertEqual(ordersFinal, [0, 1, 2, 3, 4])
        XCTAssertEqual(sessionFinal?.previewText, "fifth")
        XCTAssertEqual(sessionFinal?.previewSortOrder, 4)
        XCTAssertEqual(recorder.count(for: sid), 2, "one notification per successful call")
    }

    func testEmptyAssistantFilterSemanticsArePreserved() async {
        let sid = await makeSession("empty-assistant")
        let sessionBefore = await sessionRow(sid)
        recorder.reset()

        let empty = RawMessage(id: "empty", sessionId: sid, role: .assistant, parts: [], createdAt: fixedDate)
        let blank = RawMessage(id: "blank", sessionId: sid, role: .assistant, parts: [.text("")], createdAt: fixedDate)
        let droppedOK = await store.appendMessages([empty, blank])
        XCTAssertTrue(droppedOK, "an all-dropped batch is still a successful no-op")

        let countAfterDrop = await messageCount(sid)
        let sessionAfterDrop = await sessionRow(sid)
        let dirtyAfterDrop = await totalDirty()
        let pendingAfterDrop = await pendingIds()
        XCTAssertEqual(countAfterDrop, 0)
        XCTAssertEqual(sessionAfterDrop, sessionBefore)
        XCTAssertEqual(dirtyAfterDrop, 0)
        XCTAssertFalse(pendingAfterDrop.contains(sid))
        XCTAssertEqual(recorder.count(for: sid), 0)

        let mixedOK = await store.appendMessages([empty, message("u1", sid, text: "hi")])
        XCTAssertTrue(mixedOK)
        let countAfterMixed = await messageCount(sid)
        let orders = await sortOrders(sid)
        let sessionFinal = await sessionRow(sid)
        XCTAssertEqual(countAfterMixed, 1)
        XCTAssertEqual(orders, [0])
        XCTAssertEqual(sessionFinal?.previewText, "hi")
        XCTAssertEqual(recorder.count(for: sid), 1)
    }

    // MARK: - appendMessages: duplicate ids

    func testDuplicateIdSameContentIsIdempotentAndDifferentContentFails() async {
        let sid = await makeSession("duplicate")
        let raw = message("dup-1", sid, text: "hello")
        let firstOK = await store.appendMessages([raw])
        XCTAssertTrue(firstOK)
        let rowBefore = await messageRow("dup-1")
        let sessionBefore = await sessionRow(sid)
        let dirtyBefore = await totalDirty()
        let pendingBefore = await pendingIds()
        let notificationsBefore = recorder.count(for: sid)
        XCTAssertNotNil(rowBefore)

        // Replay: same id, same session, same content -> success, no duplicate row,
        // no column changes, no extra dirty marks / pending ids.
        let replayOK = await store.appendMessages([raw])
        XCTAssertTrue(replayOK)
        let countAfterReplay = await messageCount(sid)
        let rowAfterReplay = await messageRow("dup-1")
        let sessionAfterReplay = await sessionRow(sid)
        let dirtyAfterReplay = await totalDirty()
        let pendingAfterReplay = await pendingIds()
        XCTAssertEqual(countAfterReplay, 1)
        XCTAssertEqual(rowAfterReplay, rowBefore)
        XCTAssertEqual(sessionAfterReplay, sessionBefore)
        XCTAssertEqual(dirtyAfterReplay, dirtyBefore)
        XCTAssertEqual(pendingAfterReplay, pendingBefore)
        XCTAssertEqual(recorder.count(for: sid), notificationsBefore + 1, "an idempotent replay is still a successful call")

        // Same id, same session, different content -> failure, original preserved.
        let changed = message("dup-1", sid, text: "changed")
        recorder.reset()
        let conflictOK = await store.appendMessages([changed])
        XCTAssertFalse(conflictOK)
        let countAfterConflict = await messageCount(sid)
        let rowAfterConflict = await messageRow("dup-1")
        let sessionAfterConflict = await sessionRow(sid)
        let dirtyAfterConflict = await totalDirty()
        let pendingAfterConflict = await pendingIds()
        XCTAssertEqual(countAfterConflict, 1)
        XCTAssertEqual(rowAfterConflict, rowBefore)
        XCTAssertEqual(sessionAfterConflict, sessionBefore)
        XCTAssertEqual(dirtyAfterConflict, dirtyBefore)
        XCTAssertEqual(pendingAfterConflict, pendingBefore)
        XCTAssertEqual(recorder.count(for: sid), 0, "no success notification for a conflicting duplicate")

        // Same id, same content, different session -> failure, neither side changes.
        let otherSid = await makeSession("duplicate-other-session")
        let otherSessionBefore = await sessionRow(otherSid)
        let crossSession = message("dup-1", otherSid, text: "hello")
        let crossOK = await store.appendMessages([crossSession])
        XCTAssertFalse(crossOK)
        let otherCount = await messageCount(otherSid)
        let otherSessionAfter = await sessionRow(otherSid)
        let originalAfterCross = await messageRow("dup-1")
        let dirtyAfterCross = await totalDirty()
        let pendingAfterCross = await pendingIds()
        XCTAssertEqual(otherCount, 0)
        XCTAssertEqual(otherSessionAfter, otherSessionBefore)
        XCTAssertEqual(originalAfterCross, rowBefore)
        XCTAssertEqual(dirtyAfterCross, dirtyBefore)
        XCTAssertEqual(pendingAfterCross, pendingBefore)
        XCTAssertEqual(recorder.count(for: otherSid), 0)

        // Retrying the original after failures is still an idempotent replay: one row.
        let retryOriginalOK = await store.appendMessages([raw])
        XCTAssertTrue(retryOriginalOK)
        let countFinal = await messageCount(sid)
        XCTAssertEqual(countFinal, 1, "retry must never create a second row")
    }

    func testIntraBatchDuplicatesAreIdempotentOrRollBackTheWholeBatch() async {
        let sameSid = await makeSession("dup-in-batch-same")
        let same = message("same-id", sameSid, text: "hello")
        recorder.reset()
        let sameOK = await store.appendMessages([same, same])
        XCTAssertTrue(sameOK)
        let sameCount = await messageCount(sameSid)
        let sameOrders = await sortOrders(sameSid)
        let sameDirty = await dirtyCount(recordId: "same-id")
        let sameNotifications = recorder.count(for: sameSid)
        XCTAssertEqual(sameCount, 1)
        XCTAssertEqual(sameOrders, [0])
        XCTAssertGreaterThan(sameDirty, 0)
        XCTAssertEqual(sameNotifications, 1, "one notification per touched session even if the id repeats")

        let conflictSid = await makeSession("dup-in-batch-conflict")
        let conflictSessionBefore = await sessionRow(conflictSid)
        // Isolate the rollback assertion from the dirty rows left by the
        // successful sub-case above; only this failed batch's writes matter.
        await clearDirty()
        recorder.reset()
        let conflictOK = await store.appendMessages([
            message("dup-id", conflictSid, text: "first"),
            message("dup-id", conflictSid, text: "second")
        ])
        XCTAssertFalse(conflictOK)
        let conflictCount = await messageCount(conflictSid)
        let conflictSessionAfter = await sessionRow(conflictSid)
        let conflictDirty = await totalDirty()
        let conflictPending = await pendingIds()
        XCTAssertEqual(conflictCount, 0, "the earlier row with the same id must be rolled back too")
        XCTAssertEqual(conflictSessionAfter, conflictSessionBefore)
        XCTAssertEqual(conflictDirty, 0)
        XCTAssertFalse(conflictPending.contains(conflictSid))
        XCTAssertEqual(recorder.count(for: conflictSid), 0)
    }

    // MARK: - updateMessageParts

    func testUpdateMessagePartsMissingRowReturnsFalseWithoutSideEffects() async {
        let sid = await makeSession("update-missing")
        let appendOK = await store.appendMessages([message("m0", sid, text: "original")])
        XCTAssertTrue(appendOK)
        await clearDirty()
        recorder.reset()

        let rowBefore = await messageRow("m0")
        let sessionBefore = await sessionRow(sid)
        let pendingBefore = await pendingIds()
        let cacheBefore = await cacheSnapshot()

        let updated = await store.updateMessageParts(messageId: "r17-missing-id", parts: [.text("new")])
        XCTAssertFalse(updated, "target row missing must return false")

        let rowAfter = await messageRow("m0")
        let sessionAfter = await sessionRow(sid)
        let dirtyAfter = await totalDirty()
        let pendingAfter = await pendingIds()
        let cacheAfter = await cacheSnapshot()
        XCTAssertEqual(rowAfter, rowBefore)
        XCTAssertEqual(sessionAfter, sessionBefore)
        XCTAssertEqual(dirtyAfter, 0, "missing target must not mark any dirty record")
        XCTAssertEqual(pendingAfter, pendingBefore)
        XCTAssertEqual(cacheAfter, cacheBefore, "missing target must not invalidate the session-list cache")
        XCTAssertEqual(recorder.count(for: sid), 0)
    }

    func testUpdateMessagePartsTriggerRejectionLeavesRowPreviewAndDirtyUntouched() async {
        let sid = await makeSession("update-trigger")
        let appendOK = await store.appendMessages([message("m0", sid, text: "original")])
        XCTAssertTrue(appendOK)
        await clearDirty()
        recorder.reset()

        let rowBefore = await messageRow("m0")
        let sessionBefore = await sessionRow(sid)
        let pendingBefore = await pendingIds()
        let cacheBefore = await cacheSnapshot()
        XCTAssertNotNil(rowBefore)

        await createRejectTrigger("r17_reject_message_update", on: "messages", event: "UPDATE", whenClause: "NEW.id = 'm0'")
        let failed = await store.updateMessageParts(messageId: "m0", parts: [.text("changed")])
        XCTAssertFalse(failed)

        let rowAfterFailure = await messageRow("m0")
        let sessionAfterFailure = await sessionRow(sid)
        let dirtyAfterFailure = await totalDirty()
        let pendingAfterFailure = await pendingIds()
        let cacheAfterFailure = await cacheSnapshot()
        XCTAssertEqual(rowAfterFailure, rowBefore, "parts_json / updated_at / part_flags must be rolled back")
        XCTAssertEqual(sessionAfterFailure, sessionBefore, "preview must not change when the UPDATE is rejected")
        XCTAssertEqual(dirtyAfterFailure, 0, "no dirty mark may remain after rollback")
        XCTAssertEqual(pendingAfterFailure, pendingBefore)
        XCTAssertEqual(cacheAfterFailure, cacheBefore)
        XCTAssertEqual(recorder.count(for: sid), 0)

        // Drop the trigger: the same store must still be able to update, and
        // updated_at moves to the rewrite time (not created_at).
        await dropTrigger("r17_reject_message_update")
        let retried = await store.updateMessageParts(messageId: "m0", parts: [.text("changed")])
        XCTAssertTrue(retried)

        let rowAfterSuccess = await messageRow("m0")
        let sessionAfterSuccess = await sessionRow(sid)
        let dirtyAfterSuccess = await totalDirty()
        let loaded = await store.loadMessages(sessionId: sid)
        XCTAssertNotNil(rowAfterSuccess)
        if let before = rowBefore, let after = rowAfterSuccess {
            XCTAssertTrue(after.partsJSON.contains("changed"))
            XCTAssertFalse(after.partsJSON.contains("original"))
            XCTAssertEqual(after.partFlags, 1, "text-only parts must set partFlagHasText (bit 0)")
            XCTAssertGreaterThan(after.updatedAt, before.updatedAt)
            XCTAssertEqual(after.createdAt, before.createdAt, "created_at must not be rewritten by updateMessageParts")
            XCTAssertEqual(after.sortOrder, before.sortOrder)
        }
        let expectedParts: [ContentPart] = [.text("changed")]
        XCTAssertEqual(loaded.first?.parts ?? [], expectedParts)
        XCTAssertEqual(sessionAfterSuccess?.previewText, "changed")
        XCTAssertEqual(sessionAfterSuccess?.previewSortOrder, 0)
        XCTAssertEqual(sessionAfterSuccess?.updatedAt, sessionBefore?.updatedAt, "updateMessageParts does not touch sessions.updated_at")
        XCTAssertGreaterThan(dirtyAfterSuccess, 0)
        let messageDirty = await dirtyCount(recordId: "m0")
        XCTAssertGreaterThan(messageDirty, 0)
        XCTAssertEqual(recorder.count(for: sid), 0, "updateMessageParts has never posted a notification")
    }

    func testUpdateMessagePartsPreviewRejectRollsBackRowUpdateAndDirtyMark() async {
        let sid = await makeSession("update-preview-reject")
        let appendOK = await store.appendMessages([message("m0", sid, text: "original")])
        XCTAssertTrue(appendOK)
        await clearDirty()
        recorder.reset()

        let rowBefore = await messageRow("m0")
        let sessionBefore = await sessionRow(sid)
        let pendingBefore = await pendingIds()
        let cacheBefore = await cacheSnapshot()

        await createRejectTrigger("r17_reject_preview_on_update", on: "sessions", event: "UPDATE", whenClause: "NEW.id = '\(sid)'")
        let failed = await store.updateMessageParts(messageId: "m0", parts: [.text("changed")])
        XCTAssertFalse(failed, "a rejected preview recompute must fail the whole update")

        let rowAfterFailure = await messageRow("m0")
        let sessionAfterFailure = await sessionRow(sid)
        let dirtyAfterFailure = await totalDirty()
        let pendingAfterFailure = await pendingIds()
        let cacheAfterFailure = await cacheSnapshot()
        XCTAssertEqual(rowAfterFailure, rowBefore, "the message UPDATE must be rolled back when the preview write fails")
        XCTAssertEqual(sessionAfterFailure, sessionBefore)
        XCTAssertEqual(dirtyAfterFailure, 0, "the dirty mark written earlier in the transaction must be rolled back")
        XCTAssertEqual(pendingAfterFailure, pendingBefore)
        XCTAssertEqual(cacheAfterFailure, cacheBefore)
        XCTAssertEqual(recorder.count(for: sid), 0)

        await dropTrigger("r17_reject_preview_on_update")
        let retried = await store.updateMessageParts(messageId: "m0", parts: [.text("changed")])
        XCTAssertTrue(retried)
        let rowAfterSuccess = await messageRow("m0")
        let sessionAfterSuccess = await sessionRow(sid)
        let dirtyAfterSuccess = await totalDirty()
        XCTAssertNotEqual(rowAfterSuccess, rowBefore)
        XCTAssertEqual(sessionAfterSuccess?.previewText, "changed")
        XCTAssertGreaterThan(dirtyAfterSuccess, 0)
    }

    func testUpdateMessagePartsDirtyRejectRollsBackRowAndPreview() async {
        let sid = await makeSession("update-dirty-reject")
        let appendOK = await store.appendMessages([message("m0", sid, text: "original")])
        XCTAssertTrue(appendOK)
        await clearDirty()
        recorder.reset()

        let rowBefore = await messageRow("m0")
        let sessionBefore = await sessionRow(sid)
        let pendingBefore = await pendingIds()
        let cacheBefore = await cacheSnapshot()

        await createRejectTrigger("r17_reject_dirty_on_update", on: "sync_dirty_records", event: "INSERT")
        let failed = await store.updateMessageParts(messageId: "m0", parts: [.text("changed")])
        XCTAssertFalse(failed)

        let rowAfterFailure = await messageRow("m0")
        let sessionAfterFailure = await sessionRow(sid)
        let dirtyAfterFailure = await totalDirty()
        let pendingAfterFailure = await pendingIds()
        let cacheAfterFailure = await cacheSnapshot()
        XCTAssertEqual(rowAfterFailure, rowBefore)
        XCTAssertEqual(sessionAfterFailure, sessionBefore)
        XCTAssertEqual(dirtyAfterFailure, 0)
        XCTAssertEqual(pendingAfterFailure, pendingBefore)
        XCTAssertEqual(cacheAfterFailure, cacheBefore)
        XCTAssertEqual(recorder.count(for: sid), 0)

        await dropTrigger("r17_reject_dirty_on_update")
        let retried = await store.updateMessageParts(messageId: "m0", parts: [.text("changed")])
        XCTAssertTrue(retried)
        let rowAfterSuccess = await messageRow("m0")
        let sessionAfterSuccess = await sessionRow(sid)
        let dirtyAfterSuccess = await totalDirty()
        XCTAssertNotEqual(rowAfterSuccess, rowBefore)
        XCTAssertEqual(sessionAfterSuccess?.previewText, "changed")
        XCTAssertGreaterThan(dirtyAfterSuccess, 0)
    }
}
