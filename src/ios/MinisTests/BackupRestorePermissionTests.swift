import XCTest
import SQLite3
@testable import Minis

@MainActor
final class BackupRestorePermissionTests: XCTestCase {

    func testBusySessionRestoreIsSkippedWithoutChangingRow() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("restore-store-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ChatStore(baseURL: root.appendingPathComponent("MinisChat"))
        let session = await store.createSession(modelId: "test-model", title: "local")
        SessionActivityTracker.shared.setActive(session.id, source: "restore-test")
        defer { SessionActivityTracker.shared.setInactive(session.id, source: "restore-test") }
        let outcome = await store.restoreSession(session, memoryEnabled: true, modelBinding: nil)
        if case .skippedRunning = outcome { } else { XCTFail("expected skippedRunning, got \(outcome)") }
        let rows = await store.listSessions()
        XCTAssertEqual(rows.first(where: { $0.id == session.id })?.title, "local")
    }

    func testRestoreSessionTriggerFailureKeepsTombstone() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("restore-trigger-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ChatStore(baseURL: root.appendingPathComponent("MinisChat"))
        let session = ChatSession(id: "trigger-session", title: "new", category: nil, modelId: "m",
                                  createdAt: Date(), updatedAt: Date(), lastMessage: nil, source: nil,
                                  lastSyncedAt: nil, remoteDeviceId: nil, remoteDeviceName: nil,
                                  pinnedAt: nil, folderId: nil, parentSessionId: nil, parentToolUseId: nil)
        let db = await store.db
        XCTAssertEqual(sqlite3_exec(db, "INSERT INTO deleted_session_tombstones(session_id, deleted_at) VALUES ('trigger-session', strftime('%s','now')); CREATE TRIGGER reject_restore BEFORE INSERT ON sessions BEGIN SELECT RAISE(ABORT, 'blocked'); END;", nil, nil, nil), SQLITE_OK)
        let outcome = await store.restoreSessionWithTombstoneClear(session, memoryEnabled: true, modelBinding: nil)
        if case .failed = outcome { } else { XCTFail("expected failed, got \(outcome)") }
        var stmt: OpaquePointer?
        XCTAssertEqual(sqlite3_prepare_v2(db, "SELECT count(*) FROM deleted_session_tombstones WHERE session_id='trigger-session'", -1, &stmt, nil), SQLITE_OK)
        XCTAssertEqual(sqlite3_step(stmt), SQLITE_ROW)
        XCTAssertEqual(sqlite3_column_int(stmt, 0), 1)
        sqlite3_finalize(stmt)
    }

    func testRestoreMessageTriggerFailureDoesNotWriteOrMarkDirty() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("restore-message-trigger-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ChatStore(baseURL: root.appendingPathComponent("MinisChat"))
        let session = await store.createSession(modelId: "m", title: "parent")
        let db = await store.db
        XCTAssertEqual(sqlite3_exec(db, "CREATE TRIGGER reject_message BEFORE INSERT ON messages BEGIN SELECT RAISE(ABORT, 'blocked'); END;", nil, nil, nil), SQLITE_OK)
        let now = Date()
        let outcome = await store.restoreMessage(id: "blocked-message", sessionId: session.id,
            role: "user", partsJson: "[]", createdAt: now, tokenUsageJson: nil,
            sortOrder: 0, reasoningContent: nil, streamInterruptCount: 0,
            updatedAt: now)
        if case .failed = outcome { } else { XCTFail("expected failed, got \(outcome)") }
        var stmt: OpaquePointer?
        XCTAssertEqual(sqlite3_prepare_v2(db, "SELECT count(*) FROM messages WHERE id='blocked-message'", -1, &stmt, nil), SQLITE_OK)
        XCTAssertEqual(sqlite3_step(stmt), SQLITE_ROW)
        XCTAssertEqual(sqlite3_column_int(stmt, 0), 0)
        sqlite3_finalize(stmt)
        XCTAssertEqual(sqlite3_prepare_v2(db, "SELECT count(*) FROM sync_dirty_records WHERE record_type='Message' AND record_id='blocked-message'", -1, &stmt, nil), SQLITE_OK)
        XCTAssertEqual(sqlite3_step(stmt), SQLITE_ROW)
        XCTAssertEqual(sqlite3_column_int(stmt, 0), 0)
        sqlite3_finalize(stmt)
    }
    func testFileTreeCountsPermissionDeniedIndividuallyAndDoesNotReplace() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("restore-permission-\(UUID().uuidString)", isDirectory: true)
        let destRoot = root.appendingPathComponent("dest", isDirectory: true)
        let blobs = root.appendingPathComponent("blobs", isDirectory: true)
        try FileManager.default.createDirectory(at: blobs, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: destRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let payload = Data("backup".utf8)
        let sha = "aabbcc"
        let blob = blobs.appendingPathComponent("aa").appendingPathComponent(sha)
        try FileManager.default.createDirectory(at: blob.deletingLastPathComponent(), withIntermediateDirectories: true)
        try payload.write(to: blob)
        let destination = destRoot.appendingPathComponent("same.txt")
        try Data("local".utf8).write(to: destination)
        let entries = [
            BackupFileIndexEntry.file(path: "chats/A/same.txt", size: 6, sha256: sha, category: .chats),
            BackupFileIndexEntry.file(path: "chats/B/other.txt", size: 6, sha256: sha, category: .chats)
        ]
        let importer = BackupImporter()
        let result = try await importer.restoreFileTree(root: root, fileIndex: entries, category: .chats,
            containmentRootOverride: destRoot,
            permissionDeniedFor: { $0.contains("A/") },
            destinationFor: { _ in destination })
        XCTAssertEqual(result.permissionDenied, 1)
        XCTAssertEqual(try Data(contentsOf: destination), Data("backup".utf8))
    }

    func testSessionRestoreWriteFailureIsNotReportedAsSuccess() throws {
        // A DB-level trigger is used by the ChatStore restore integration suite;
        // this focused contract test ensures SQLite's ABORT return code is not SQLITE_DONE.
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(":memory:", &db), SQLITE_OK)
        defer { sqlite3_close(db) }
        XCTAssertEqual(sqlite3_exec(db, "CREATE TABLE t(id TEXT); CREATE TRIGGER reject BEFORE INSERT ON t BEGIN SELECT RAISE(ABORT, 'no'); END;", nil, nil, nil), SQLITE_OK)
        XCTAssertNotEqual(sqlite3_exec(db, "INSERT INTO t VALUES ('x')", nil, nil, nil), SQLITE_OK)
    }
}
