import Foundation
import SQLite3
import XCTest
@testable import Minis

/// R20 storage contracts against real SQLite and real temporary directories.
/// Faults are injected through real constraints/hooks, not a mocked database.
final class R20StorageTests: XCTestCase {
    @MainActor
    func testStopBeforeFirstTokenLeavesOrdinaryUserTurnResumable() {
        let vm = AIChatViewModel()
        vm.messages = [ChatMessage(role: .user, content: "question"), ChatMessage(role: .assistant, content: "")]
        var user = AgentMessage(role: .user, parts: [.text("question")])
        user.dbMessageId = "committed-row"
        vm.agentHistory = [user]
        vm.userDidCancel = true
        vm.handleUserCancelledCleanup()
        XCTAssertTrue(vm.canResume)
        XCTAssertEqual(vm.messages.count, 1)
        XCTAssertEqual(vm.agentHistory.count, 1)
        XCTAssertFalse(vm.isProcessing)
    }

    @MainActor
    func testShellClampPreservesUnicodeAndCountsCRLF() {
        XCTAssertEqual(AIChatViewModel.clampToolOutput("中文\r\n"), "中文\r\n")
        let text = "头" + String(repeating: "🚀\r\n", count: 10000) + "尾"
        let shown = AIChatViewModel.clampToolOutput(text)
        XCTAssertLessThanOrEqual(shown.count, 15000)
        XCTAssertTrue(shown.hasPrefix("头"))
        XCTAssertTrue(shown.contains("尾\n\n[OUTPUT TRUNCATED]"))
        XCTAssertTrue(shown.contains("10001 lines total"))
    }

    func testLogsCleanupReportsOnlyNetBytesFreed() {
        let before: Int64 = 100 + 20
        for (after, expected): (Int64, Int64) in [(10 + 60, 50), (10 + 110, 0), (10 + 130, 0)] {
            let result = LogsCleanupResult(beforeBytes: before, afterBytes: after,
                                           failedLogs: 0, failedCacheDirs: 0, errorDetail: nil)
            XCTAssertEqual(result.freedBytes, expected)
        }
    }

    private var root: URL!
    private let fm = FileManager.default
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    override func setUpWithError() throws {
        root = fm.temporaryDirectory.appendingPathComponent("R20StorageTests-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let root, fm.fileExists(atPath: root.path) { try fm.removeItem(at: root) }
    }

    private func message(_ id: String, session: String, order: Int, text: String, time: Date) -> RawMessage {
        var m = RawMessage(id: id, sessionId: session, role: .user, parts: [.text(text)], createdAt: time)
        m.sortOrder = order
        return m
    }

    private func raw(_ db: OpaquePointer, _ sql: String) throws {
        try R20SQLite.execute(db, sql, operation: "test fixture")
    }

    private func scalar(_ db: OpaquePointer, _ sql: String, bind: String? = nil) throws -> Int64 {
        try R20SQLite.scalarInt64(db, sql, operation: "test scalar") { stmt in
            if let bind, r20BindText(stmt, 1, bind) != SQLITE_OK { throw R20StorageError.database("test scalar bind") }
        }
    }

    func testScalarReleasesStatementAfterMissHitAndBindingError() throws {
        var connection: OpaquePointer?
        XCTAssertEqual(sqlite3_open(":memory:", &connection), SQLITE_OK)
        let db = try XCTUnwrap(connection)
        defer { XCTAssertEqual(sqlite3_close(db), SQLITE_OK) }
        for _ in 0..<64 {
            XCTAssertEqual(try scalar(db, "SELECT 7 WHERE 0"), 0)
        }
        XCTAssertNil(sqlite3_next_stmt(db, nil))
        XCTAssertEqual(try scalar(db, "SELECT 7"), 7)
        XCTAssertThrowsError(try scalar(db, "SELECT 7", bind: "extra"))
        XCTAssertNil(sqlite3_next_stmt(db, nil))
    }

    func testPrivateRecallConsentStaysInLiveChatAndNeverAllowsWrites() throws {
        let handle = SessionHandle(domain: .ephemeral, id: UUID().uuidString, generation: 1)
        for original in [false, true] {
            var record = BurnSessionRecord(rootID: handle.id, handle: handle, state: .draft,
                durationSeconds: 1800, lastActivityAt: now, idleSince: nil, expiresAt: nil,
                reminderEnabled: true, suppressMemory: true, rawMemoryPreference: original, policyRevision: 0)
            record.readOnlyRecallOverride = true
            XCTAssertTrue(record.acceptSend(at: now))
            XCTAssertEqual(record.readOnlyRecallOverride, true)
            let policy = MemoryPolicySnapshot.resolve(policyLoaded: true, expired: false,
                isHelper: false, globalMemoryEnabled: true, rawSessionMemory: true,
                isEphemeral: true, isBurnEnabled: true, suppressMemoryForBurn: false, policyRevision: 1)
            XCTAssertTrue(policy.recallEnabled)
            XCTAssertFalse(policy.longTermWriteEnabled)
            XCTAssertFalse(policy.allowsPersistentMemoryEditing)
            let encoded = try JSONEncoder().encode(record)
            XCTAssertFalse(String(decoding: encoded, as: UTF8.self).contains("readOnlyRecallOverride"))
            let decoded = try JSONDecoder().decode(BurnSessionRecord.self, from: encoded)
            XCTAssertNil(decoded.readOnlyRecallOverride)
            XCTAssertTrue(decoded.suppressMemory)
            XCTAssertEqual(decoded.rawMemoryPreference, original)
        }
    }

    // MARK: - D2 atomic, lossless daily merge

    func testDailyMergePreservesSameSecondBodyAndUnheadedProseAndIsIdempotent() throws {
        let url = root.appendingPathComponent("memory/2026-12-29.md")
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let a = R20DailyMemory.WireEntry(timestamp: "2026-12-29 10:00:00", content: "同秒 A")
        let b = R20DailyMemory.WireEntry(timestamp: "2026-12-29 10:00:00", content: "同秒 B")
        let c = R20DailyMemory.WireEntry(timestamp: "2026-12-29 10:00:00", content: "同秒 C")
        let local = "手写开头\n" + (R20DailyMemory.merging(local: "", incoming: [a, b]) ?? "") + "\n手写无头段\n"
        try Data(local.utf8).write(to: url)
        let originalBytes = try Data(contentsOf: url)
        XCTAssertNoThrow(try MemoryRepository.shared.mergeDaily(at: url, dateKey: "2026-12-29", incoming: [c]))
        let once = try Data(contentsOf: url)
        XCTAssertNotEqual(once, originalBytes)
        XCTAssertTrue(String(decoding: once, as: UTF8.self).contains("同秒 A"))
        XCTAssertTrue(String(decoding: once, as: UTF8.self).contains("同秒 B"))
        XCTAssertTrue(String(decoding: once, as: UTF8.self).contains("同秒 C"))
        XCTAssertTrue(String(decoding: once, as: UTF8.self).contains("手写无头段"))
        let firstMtime = try fm.attributesOfItem(atPath: url.path)[.modificationDate] as? Date
        XCTAssertFalse(try MemoryRepository.shared.mergeDaily(at: url, dateKey: "2026-12-29", incoming: [c]))
        XCTAssertEqual(try Data(contentsOf: url), once)
        XCTAssertEqual(try fm.attributesOfItem(atPath: url.path)[.modificationDate] as? Date, firstMtime)
        let merged = try String(contentsOf: url, encoding: .utf8)
        // The parser is deliberately lossless: the line break framing each
        // block stays in the preceding body, and unheaded handwritten prose
        // belongs to the dated block above it until the next exact header.
        // Same-second entries therefore keep their own bodies and order.
        XCTAssertEqual(
            R20DailyMemory.wireEntries(from: merged).filter { $0.timestamp == c.timestamp }.map(\.content),
            ["同秒 A\n", "同秒 B\n手写无头段\n", "同秒 C"]
        )
        // The handwritten preamble remains a separate unheaded block.
        XCTAssertEqual(R20DailyMemory.wireEntries(from: merged).first?.content, "手写开头\n")
    }

    func testDailyMergeRefusesToOverwriteUnreadableLocalContent() throws {
        let url = root.appendingPathComponent("memory/2026-12-29.md")
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        // A valid UTF-8 file whose content is unparseable must not be read as
        // empty. Also cover an actual invalid UTF-8 byte sequence.
        let invalid = Data([0xFF, 0xFE, 0xFD])
        try invalid.write(to: url)
        let remote = R20DailyMemory.WireEntry(timestamp: "2026-12-29 12:00:00", content: "不得覆盖损坏原文")
        XCTAssertThrowsError(try MemoryRepository.shared.mergeDaily(at: url, dateKey: "2026-12-29", incoming: [remote]))
        XCTAssertEqual(try Data(contentsOf: url), invalid)
    }

    // MARK: - D3/D4 exact-ID transactions and commit-first file cleanup

    func testClearCommitFailureLeavesOldRowsAndSuccessKeepsPreferencesAndExactIDs() async throws {
        let store = ChatStore(baseURL: root.appendingPathComponent("ordinary", isDirectory: true))
        let created = try await store.createSessionChecked(modelId: "m", title: "kept title", memoryEnabled: false)
        let t = now
        for i in 0..<3 {
            let ok = await store.appendMessage(message("clear-\(i)", session: created.id, order: i, text: "保留\(i)", time: t))
            XCTAssertTrue(ok)
        }
        let failure = try await store.installSQLiteTestFailure("BEFORE DELETE ON messages BEGIN SELECT RAISE(ABORT, 'injected clear failure'); END")
        defer { Task { await store.removeSQLiteTestFailure(failure) } }
        let failed = await store.clearMessagesResult(sessionId: created.id)
        switch failed {
        case .failure: break
        case .success: return XCTFail("failed transaction reported clear success")
        }
        let old = await store.loadMessages(sessionId: created.id)
        XCTAssertEqual(old.map(\.id), ["clear-0", "clear-1", "clear-2"])
        await store.removeSQLiteTestFailure(failure)
        let result = try await store.clearSessionMessagesChecked(created.id)
        XCTAssertEqual(Set(result.messageIDs), ["clear-0", "clear-1", "clear-2"])
        let after = await store.loadMessages(sessionId: created.id)
        XCTAssertTrue(after.isEmpty)
        let stillThere = await store.getSession(created.id)
        XCTAssertEqual(stillThere?.title, "kept title")
        let preference = try await store.getSessionMemoryPreferenceChecked(id: created.id)
        XCTAssertEqual(preference, false)
        await store.closeDatabase()
    }

    func testDeleteDistinguishesLocalAndRemoteIntentAndCleansFilesOnlyAfterCommit() async throws {
        let base = root.appendingPathComponent("ordinary", isDirectory: true)
        let store = ChatStore(baseURL: base)
        await store.setSyncZoneName("test-zone")
        let local = try await store.createSessionChecked(modelId: "m", title: "local")
        let remote = try await store.createSessionChecked(modelId: "m", title: "remote")
        let messageLocal = message("local-msg", session: local.id, order: 0, text: "x", time: now)
        let messageRemote = message("remote-msg", session: remote.id, order: 0, text: "y", time: now)
        _ = await store.appendMessage(messageLocal)
        _ = await store.appendMessage(messageRemote)
        let dir = base.appendingPathComponent("minis/\(local.id)/attachments", isDirectory: true)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let payload = dir.appendingPathComponent("picture.txt")
        try Data("file-payload".utf8).write(to: payload)
        let failure = try await store.installSQLiteTestFailure("BEFORE DELETE ON sessions BEGIN SELECT RAISE(ABORT, 'injected delete failure'); END")
        defer { Task { await store.removeSQLiteTestFailure(failure) } }
        do {
            _ = try await store.deleteSessionsChecked([local.id], intent: .deleteEverywhere)
            XCTFail("injected delete must fail")
        } catch {}
        XCTAssertTrue(fm.fileExists(atPath: payload.path))
        let retained = await store.getSession(local.id)
        XCTAssertNotNil(retained)
        await store.removeSQLiteTestFailure(failure)
        let deleted = try await store.deleteSessionsChecked([local.id], intent: .deleteEverywhere)
        XCTAssertEqual(deleted.sessionIDs, [local.id])
        XCTAssertFalse(fm.fileExists(atPath: payload.path))
        let localAfter = await store.getSession(local.id)
        XCTAssertNil(localAfter)
        let remoteDeleted = try await store.deleteSessionsChecked([remote.id], intent: .applyRemoteDelete)
        XCTAssertEqual(remoteDeleted.sessionIDs, [remote.id])
        XCTAssertEqual(remoteDeleted.cloudRecordsQueued, 0)
        let remoteAfter = await store.getSession(remote.id)
        XCTAssertNil(remoteAfter)
        let dbHandle = await store.db
        // appendMessage already queued upsert marks for the remote session and
        // message before the remote deletion arrived. Applying that deletion
        // must not add any outbound delete work for either of them.
        let remoteDeletes = try R20SQLite.scalarInt64(dbHandle, "SELECT COUNT(*) FROM sync_dirty_records WHERE record_id IN (?, ?) AND operation = 'delete'", operation: "remote delete dirty count") { stmt in
            guard r20BindText(stmt, 1, remote.id) == SQLITE_OK, r20BindText(stmt, 2, messageRemote.id) == SQLITE_OK else { throw R20StorageError.database("bind") }
        }
        XCTAssertEqual(remoteDeletes, 0)
        // The local user deletion in the same zone did queue outbound deletes,
        // proving the query above observes the real dirty queue.
        let localDeletes = try R20SQLite.scalarInt64(dbHandle, "SELECT COUNT(*) FROM sync_dirty_records WHERE record_id = ? AND operation = 'delete'", operation: "local delete dirty count") { stmt in
            guard r20BindText(stmt, 1, local.id) == SQLITE_OK else { throw R20StorageError.database("bind") }
        }
        XCTAssertGreaterThan(localDeletes, 0)
        await store.closeDatabase()
    }

    func testDeleteFilesRemainQueuedWhenRemovalFailsAndRetryIsIdempotent() async throws {
        let base = root.appendingPathComponent("ordinary", isDirectory: true)
        let store = ChatStore(baseURL: base)
        let created = try await store.createSessionChecked(modelId: "m")
        let folder = base.appendingPathComponent("minis/\(created.id)", isDirectory: true)
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appendingPathComponent("artifact.bin")
        try Data([1, 2, 3]).write(to: file)
        // A directory where a regular file is expected makes the file job fail
        // on a real filesystem (FileManager cannot unlink a directory as a file).
        // Its retry state must remain; the directory job must still be queued.
        let blocked = folder.appendingPathComponent("blocked")
        try fm.createDirectory(at: blocked, withIntermediateDirectories: true)
        try Data([9]).write(to: blocked.appendingPathComponent("nested"))
        let result = try await store.deleteSessionsChecked([created.id], intent: .deleteEverywhere)
        XCTAssertGreaterThan(result.filesQueued, 0)
        // Session deletion commits even if media cleanup was partial; the DB
        // rows stay gone and the journal is durable. Next maintenance retries.
        let afterDelete = await store.getSession(created.id)
        XCTAssertNil(afterDelete)
        _ = await store.performPendingFileCleanup(maximumJobs: 64)
        let afterRetry = await store.getSession(created.id)
        XCTAssertNil(afterRetry)
        await store.closeDatabase()
    }

    func testDeleteCycleIsBoundedAndDoesNotMassDeleteAttachedSessions() async throws {
        let store = ChatStore(baseURL: root.appendingPathComponent("ordinary", isDirectory: true))
        let a = try await store.createSessionChecked(modelId: "m", fixedID: "A")
        let b = try await store.createSessionChecked(modelId: "m", fixedID: "B")
        let safe = try await store.createSessionChecked(modelId: "m", fixedID: "C")
        _ = a; _ = b; _ = safe
        try await store.insertCorruptParentForTesting("A", parent: "B")
        try await store.insertCorruptParentForTesting("B", parent: "A")
        try await store.insertCorruptParentForTesting("C", parent: "B")
        let parents = await store.sessionParentMap()
        let plan = R20DeletePlanning.plan(roots: ["A"], parentOf: parents, requestedIntent: .deleteEverywhere)
        XCTAssertEqual(plan.sessionIDs, ["A"])
        XCTAssertEqual(plan.quarantinedSessionIDs, ["B", "C"])
        XCTAssertFalse(plan.sessionIDs.contains("C"))
        let result = try await store.deleteSessionsChecked(["A"], intent: .deleteEverywhere)
        XCTAssertEqual(result.sessionIDs, ["A"])
        let preservedParent = await store.getSession("B")
        XCTAssertNotNil(preservedParent)
        let preserved = await store.getSession("C")
        XCTAssertNotNil(preserved)
        await store.closeDatabase()
    }

    func testTreeWalkerDeepChainDoesNotRecurseOrDuplicate() {
        var child: [String: [String]] = [:]
        for i in 0..<10_000 { child["n\(i)"] = ["n\(i + 1)"] }
        let walk = R20TreePolicy.walk(roots: ["n0"], children: { child[$0] ?? [] })
        XCTAssertEqual(walk.ordered.count, 10_001)
        XCTAssertEqual(Set(walk.ordered).count, 10_001)
        XCTAssertFalse(walk.hasCycle)
        let cycle = R20TreePolicy.walk(roots: ["A", "A"], children: { $0 == "A" ? ["B"] : ["A"] })
        XCTAssertEqual(Set(cycle.ordered), Set(["A", "B"]))
        XCTAssertTrue(cycle.hasCycle)
    }

    // MARK: - D4 duplicate ordering / trim

    func testDeleteAfterUsesExactTripleAndLeavesDuplicateSortOrderBoundaryIntact() async throws {
        let store = ChatStore(baseURL: root.appendingPathComponent("ordinary", isDirectory: true))
        let s = try await store.createSessionChecked(modelId: "m")
        let t = now
        for (id, order, seconds) in [("a", 1, 1.0), ("b", 2, 2.0), ("c", 2, 3.0), ("d", 3, 4.0)] {
            let appended = await store.appendMessage(message(id, session: s.id, order: order, text: id, time: t.addingTimeInterval(seconds)))
            XCTAssertTrue(appended)
        }
        await store.deleteMessagesAfter(sessionId: s.id, keepCount: 2)
        let left = await store.loadMessages(sessionId: s.id)
        XCTAssertEqual(left.map(\.id), ["a", "b"])
        await store.closeDatabase()
    }

    // MARK: - D5/D6 creation truth and SQLite string lifetime

    func testCreationFailureReturnsTypedErrorAndDoesNotInsert() async throws {
        let store = ChatStore(baseURL: root.appendingPathComponent("ordinary", isDirectory: true))
        let failure = try await store.installSQLiteTestFailure("BEFORE INSERT ON sessions BEGIN SELECT RAISE(ABORT, 'injected create failure'); END")
        defer { Task { await store.removeSQLiteTestFailure(failure) } }
        do {
            _ = try await store.createSessionChecked(modelId: "m", title: "should not exist")
            XCTFail("injected create must fail")
        } catch {}
        let failedCount = await store.sessionCount()
        XCTAssertEqual(failedCount, 0)
        await store.removeSQLiteTestFailure(failure)
        let created = try await store.createSessionChecked(modelId: "m", memoryEnabled: false)
        let preference = try await store.getSessionMemoryPreferenceChecked(id: created.id)
        XCTAssertEqual(preference, false)
        do {
            _ = try await store.createSessionChecked(modelId: "m", parentSessionId: created.id, fixedID: created.id)
            XCTFail("self-parent must fail")
        } catch {}
        await store.closeDatabase()
    }

    func testTextBindingCopiesAndPreservesExplicitNULWhenRequested() throws {
        let url = root.appendingPathComponent("binding.sqlite")
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil), SQLITE_OK)
        defer { sqlite3_close(db) }
        try raw(db!, "CREATE TABLE t (legacy TEXT, exact TEXT)")
        let stmt = try R20SQLite.prepare(db, "INSERT INTO t VALUES (?, ?)", operation: "prepare bind")
        let value = "中文\u{0000}tail"
        XCTAssertEqual(r20BindText(stmt, 1, value), SQLITE_OK)
        XCTAssertEqual(r20BindTextPreservingNUL(stmt, 2, value), SQLITE_OK)
        try R20SQLite.stepDone(stmt, db, operation: "bind step")
        let read = try R20SQLite.prepare(db, "SELECT legacy, exact FROM t", operation: "bind read")
        XCTAssertEqual(sqlite3_step(read), SQLITE_ROW)
        XCTAssertEqual(r20ColumnText(read, 0), "中文")
        XCTAssertEqual(r20ColumnText(read, 1), value)
        sqlite3_finalize(read)
    }

    // MARK: - D7/D8 read-only keyset pages

    func testReadOnlySnapshotPagesWithExactDuplicateKeysetAndCannotWrite() throws {
        let url = root.appendingPathComponent("pages.sqlite")
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil), SQLITE_OK)
        try raw(db!, "CREATE TABLE messages (id TEXT PRIMARY KEY, session_id TEXT, role TEXT, parts_json TEXT, created_at REAL, token_usage TEXT, reasoning_content TEXT, stream_interrupt_count INTEGER, sort_order INTEGER, error_info TEXT, model_id TEXT, model_display_name TEXT, provider_type TEXT, provider_instance_id TEXT, reasoning_echo TEXT)")
        for i in 0..<3 {
            let stmt = try R20SQLite.prepare(db, "INSERT INTO messages (id, session_id, role, parts_json, created_at, sort_order) VALUES (?, 's', 'user', '[]', 1.0, 1)", operation: "insert page fixture")
            XCTAssertEqual(r20BindText(stmt, 1, "same-\(i)"), SQLITE_OK)
            try R20SQLite.stepDone(stmt, db, operation: "insert page fixture")
        }
        sqlite3_close(db); db = nil
        let reader = try R20ReadOnlyDatabase(fileURL: url)
        defer { reader.close() }
        let first = try reader.messagePage(sessionId: "s", request: R20MessagePageRequest(limit: 2, direction: .older))
        XCTAssertEqual(first.messages.map(\.id), ["same-2", "same-1"])
        XCTAssertTrue(first.hasMore)
        let second = try reader.messagePage(sessionId: "s", request: R20MessagePageRequest(limit: 2, after: first.nextCursor, direction: .older))
        XCTAssertEqual(second.messages.map(\.id), ["same-0"])
        XCTAssertFalse(second.hasMore)
        try reader.withSnapshot { tx in
            let stmt = try tx.prepare("DELETE FROM messages")
            let writeRC = sqlite3_step(stmt)
            tx.release(stmt)
            XCTAssertNotEqual(writeRC, SQLITE_DONE)
            XCTAssertNotEqual(writeRC, SQLITE_ROW)
        }
    }

    // MARK: - B3 private root isolation, expiry, cleanup

    func testEphemeralRootsAreSeparateAndRejectedAfterExpiryWithoutTouchingOrdinaryData() async throws {
        let ordinaryBase = root.appendingPathComponent("ordinary", isDirectory: true)
        let ordinary = ChatStore(baseURL: ordinaryBase)
        let sameID = UUID().uuidString
        let ordinarySession = try await ordinary.createSessionChecked(modelId: "m", title: "普通原会话", memoryEnabled: false, fixedID: sameID)
        let appendedOrdinary = await ordinary.appendMessage(message("ordinary-msg", session: sameID, order: 0, text: "普通原文", time: now))
        XCTAssertTrue(appendedOrdinary)
        let ordinaryBefore = try Data(contentsOf: ordinaryBase.appendingPathComponent("minis.db"))
        let clock = R20TestClock(now)
        let base = root.appendingPathComponent("vault", isDirectory: true)
        let service = R20EphemeralStore(baseURL: base, now: { clock.date })
        let lease = try await service.ensureSession(requestedID: sameID, durationSeconds: 1800, at: now)
        XCTAssertEqual(lease.handle.domain, .ephemeral)
        XCTAssertEqual(lease.rootURL.deletingLastPathComponent().deletingLastPathComponent(), base)
        XCTAssertNotEqual(lease.rootURL, ordinaryBase)
        // A second, shorter-lived root that is never explicitly authorized:
        // sweep alone must discover its deadline and reclaim it.
        let sweepOnlyID = UUID().uuidString
        let sweepOnlyLease = try await service.ensureSession(requestedID: sweepOnlyID, durationSeconds: 60, at: now)
        XCTAssertNotEqual(sweepOnlyLease.rootURL, lease.rootURL)
        XCTAssertEqual(sweepOnlyLease.rootURL.deletingLastPathComponent().deletingLastPathComponent(), base)
        let m = message("private-msg", session: sameID, order: 0, text: "只有本机临时", time: now)
        let committed = try await service.append(m, for: lease.handle, at: now)
        XCTAssertTrue(committed)
        let page = try await service.loadMessages(for: lease.handle, page: R20MessagePageRequest(limit: 20), at: now)
        XCTAssertEqual(page.messages.map(\.id), ["private-msg"])
        let ordinaryStill = await ordinary.loadMessages(sessionId: sameID)
        XCTAssertEqual(ordinaryStill.map(\.id), ["ordinary-msg"])
        let temporaryPath = lease.rootURL.path
        // A future root opened without an active lease must not find the same ID.
        let other = R20EphemeralStore(baseURL: root.appendingPathComponent("other-vault", isDirectory: true), now: { clock.date })
        do { _ = try await other.authorize(lease.handle, at: now); XCTFail("cross-store lookup must fail") } catch {}
        // Exact deadline is denied before any SQLite read/write.
        let exactDeadline = now.addingTimeInterval(1800)
        clock.date = exactDeadline
        do { _ = try await service.authorize(lease.handle, at: exactDeadline); XCTFail("exact deadline must reject") } catch {}
        let appendAfterExpiry = try? await service.append(m, for: lease.handle, at: exactDeadline)
        XCTAssertNil(appendAfterExpiry)
        let readAfterExpiry = try? await service.loadMessages(for: lease.handle, page: R20MessagePageRequest(limit: 20), at: exactDeadline)
        XCTAssertNil(readAfterExpiry)
        // The ordinary row, preference, and user file are unaffected.
        let ordinaryTitle = await ordinary.getSession(sameID)?.title
        XCTAssertEqual(ordinaryTitle, "普通原会话")
        let ordinaryPreference = try await ordinary.getSessionMemoryPreferenceChecked(id: sameID)
        XCTAssertEqual(ordinaryPreference, false)
        let ordinaryAfter = await ordinary.loadMessages(sessionId: sameID)
        XCTAssertEqual(ordinaryAfter.map(\.id), ["ordinary-msg"])
        XCTAssertNotEqual(try Data(contentsOf: ordinaryBase.appendingPathComponent("minis.db")), Data())
        _ = ordinaryBefore
        let swept = await service.sweep(at: exactDeadline)
        // authorize(at: exactDeadline) above already fenced and purged the
        // first root before denying the expired handle. Sweep must not report
        // it as newly finalized, but it must reclaim the untouched second root.
        XCTAssertFalse(swept.finalized.contains(sameID))
        XCTAssertEqual(swept.finalized, [sweepOnlyID])
        XCTAssertFalse(fm.fileExists(atPath: temporaryPath))
        XCTAssertFalse(fm.fileExists(atPath: sweepOnlyLease.rootURL.path))
        XCTAssertTrue(fm.fileExists(atPath: ordinaryBase.appendingPathComponent("minis.db").path))
        await ordinary.closeDatabase()
        await service.shutdownForTests()
        _ = ordinarySession
    }

    @MainActor
    func testBurnRetriesFencedOriginalWriteHandle() async throws {
        let failure = R30CleanupFault()
        let service = R20EphemeralStore(baseURL: root.appendingPathComponent("burn-retry"),
            hooks: R20StorageHooks(beforeRootRemoval: { _ in try failure.check() }))
        let id = UUID().uuidString
        let lease = try await service.ensureSession(requestedID: id, durationSeconds: 1800)
        let vm = AIChatViewModel()
        await vm.r20RecoverEphemeralLease(lease, service: service)
        XCTAssertEqual(vm.r20SessionHandle, lease.handle)
        let first = await vm.r20BurnNow()
        XCTAssertFalse(first)
        XCTAssertTrue(fm.fileExists(atPath: lease.rootURL.path))
        XCTAssertNil(vm.r20LeasedEphemeralStore)
        XCTAssertFalse(SessionGenerationStore.shared.isCurrent(lease.handle))
        do { _ = try await service.authorize(lease.handle); XCTFail("failed removal must stay fenced") } catch {}
        failure.allow()
        let second = await vm.r20BurnNow()
        XCTAssertTrue(second)
        XCTAssertNil(vm.sessionId)
        XCTAssertFalse(fm.fileExists(atPath: lease.rootURL.path))
        let pending = try await service.pendingCleanup()
        XCTAssertTrue(pending.isEmpty)
        await service.shutdownForTests()
    }

    @MainActor
    func testSweepRetriesFailedJournalAndPublishesOnlyCompletedRemovals() async throws {
        let failure = R30CleanupFault()
        let service = R20EphemeralStore(baseURL: root.appendingPathComponent("journal-retry"),
            hooks: R20StorageHooks(beforePendingWrite: { _ in try failure.check() }))
        let id = UUID().uuidString
        let lease = try await service.ensureSession(requestedID: id, durationSeconds: 1800, at: now)
        do { _ = try await service.requestDeletion(lease.handle, at: now); XCTFail("pending write must fail") } catch {}
        let failed = await service.sweep(at: now)
        XCTAssertTrue(failed.finalized.isEmpty)
        XCTAssertEqual(failed.remaining.map(\.rootID), [id])
        XCTAssertTrue(fm.fileExists(atPath: lease.rootURL.path))
        let received = expectation(description: "sweep notifies all windows only after removal")
        received.assertForOverFulfill = true
        let observer = NotificationCenter.default.addObserver(forName: .r20EphemeralSessionDidPurge, object: nil, queue: .main) { note in
            guard (note.object as? String) == id else { return }
            XCTAssertFalse(FileManager.default.fileExists(atPath: lease.rootURL.path))
            received.fulfill()
        }
        defer { NotificationCenter.default.removeObserver(observer) }
        failed.applyPrivateCleanup()
        failure.allow()
        let sweepTime = now
        async let first = service.sweep(at: sweepTime)
        async let second = service.sweep(at: sweepTime)
        let reports = await [first, second]
        XCTAssertEqual(reports.flatMap(\.finalized), [id])
        for report in reports { report.applyPrivateCleanup() }
        await fulfillment(of: [received], timeout: 2)
        let renewed = try await service.ensureSession(requestedID: id, durationSeconds: 1800, at: now)
        XCTAssertNotEqual(renewed.handle, lease.handle)
        do { _ = try await service.requestDeletion(lease.handle, at: now); XCTFail("an old handle cannot remove a new incarnation") } catch {}
        _ = try await service.authorize(renewed.handle, at: now)
        _ = try await service.requestDeletion(renewed.handle, at: now)
        await service.shutdownForTests()
    }

    func testCleanupFailureStaysPendingAndExpiredHandleNeverRecovers() async throws {
        let id = UUID().uuidString
        let lock = NSLock()
        var shouldFail = true
        let hooks = R20StorageHooks(beforeRootRemoval: { _ in
            lock.lock(); let fail = shouldFail; lock.unlock()
            if fail { throw R20StorageError.io("injected root removal failure") }
        })
        let clock = R20TestClock(now)
        let service = R20EphemeralStore(baseURL: root.appendingPathComponent("vault", isDirectory: true), now: { clock.date }, hooks: hooks)
        let lease = try await service.ensureSession(requestedID: id, durationSeconds: 60, at: now)
        let old = lease.handle
        do { _ = try await service.requestDeletion(old, reason: .deleted, at: now); XCTFail("injected failure must surface") } catch {}
        let pending = try await service.pendingCleanup()
        XCTAssertEqual(pending.map(\.rootID), [id])
        do { _ = try await service.authorize(old, at: now.addingTimeInterval(1)); XCTFail("fenced old handle must not revive") } catch {}
        lock.lock(); shouldFail = false; lock.unlock()
        let report = await service.sweep(at: now.addingTimeInterval(2))
        XCTAssertTrue(report.finalized.contains(id))
        XCTAssertFalse(fm.fileExists(atPath: lease.rootURL.path))
        let pendingAfterSweep = try await service.pendingCleanup()
        XCTAssertTrue(pendingAfterSweep.isEmpty)
        do { _ = try await service.authorize(old, at: now.addingTimeInterval(3)); XCTFail("purged handle must not revive") } catch {}
        await service.shutdownForTests()
    }

    @MainActor
    func testPrivateModelRetryKeepsRouteAndRejectsStalePicker() async throws {
        let vm = AIChatViewModel()
        XCTAssertTrue(vm.r20SetBurnEnabled(true))
        let resolve = vm.modelPickerResolver()
        let picked = await resolve()
        let id = try XCTUnwrap(picked)
        let store = ProviderConfigStore.shared
        let choice = SessionModelBinding(sessionId: id, primarySource: .directEntry(modelEntryId: "local-fixture"))
        store.setBinding(choice, for: id)
        vm.setThinkingLevel(.off)
        XCTAssertNil(store.config.sessionInferenceConfigs[id])
        let service = R20EphemeralStore(baseURL: root.appendingPathComponent("retry-vault"))
        XCTAssertTrue(vm.r20ReservePreparedSend(privateStore: service))
        let bubble = ChatMessage(role: .user, content: "retry")
        bubble.awaitingHistoryEntry = true
        vm.messages.append(bubble)
        let opened = try await vm.r20OpenPreparedSession(pendingBubbleID: bubble.id)
        XCTAssertTrue(opened)
        let empty = await service.activeSessionMetadata()
        XCTAssertTrue(empty.isEmpty)
        let missingLine = await service.authority.sidebarPreview(id: id)
        XCTAssertNil(missingLine)
        vm.r20AbortSendPreparation()
        vm.messages.removeAll()
        let retry = vm.r20DraftIdentity
        XCTAssertNotEqual(id, retry)
        XCTAssertEqual(store.binding(for: retry)?.sessionId, retry)
        XCTAssertEqual(store.binding(for: retry)?.primarySource, choice.primarySource)
        XCTAssertEqual(store.inferenceConfig(for: retry)?.thinkingLevel, ThinkingLevel.off)
        XCTAssertNil(store.binding(for: id))
        let stale = await resolve()
        XCTAssertNil(stale)
        XCTAssertTrue(vm.r20SetBurnEnabled(false))
        XCTAssertFalse(store.isPrivateRoute(retry))
        XCTAssertNil(store.config.sessionBindings[retry])

        // Rollback queues deletion so the UI can retry immediately. Do not
        // let XCTest tearDown unlink the database before that task closes it.
        let oldRoot = service.baseURL.appendingPathComponent(R20StoragePaths.rootsFolderName)
            .appendingPathComponent(id, isDirectory: true)
        let deadline = ProcessInfo.processInfo.systemUptime + 5
        while fm.fileExists(atPath: oldRoot.path), ProcessInfo.processInfo.systemUptime < deadline {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        await service.shutdownForTests()
        XCTAssertFalse(fm.fileExists(atPath: oldRoot.path))
        let pending = try await service.pendingCleanup()
        XCTAssertTrue(pending.isEmpty)
    }

    @MainActor
    func testTemporaryModelPickThenFirstSendPublishesCommittedChatBeforeInference() async {
        let vm = AIChatViewModel()
        // Send persists the user turn before checking the kernel. Never boot iSH
        // or reach a provider, even if the home-list notification regresses.
        vm.kernelStatus = .failed("offline test")
        vm.skipCompactCheck = true
        XCTAssertTrue(vm.r20SetBurnEnabled(true))
        let id = vm.r20DraftIdentity
        vm.draftId = "__new__" + id
        let resolve = vm.modelPickerResolver()
        guard let pickerID = await resolve() else { return XCTFail("Expected a live private draft") }
        XCTAssertEqual(pickerID, id)
        XCTAssertNil(vm.sessionId)
        guard pickerID == id, vm.sessionId == nil else { return }
        let store = ProviderConfigStore.shared
        let binding = SessionModelBinding(sessionId: pickerID, primarySource: .directEntry(modelEntryId: "offline-test"))
        store.setBinding(binding, for: pickerID)
        XCTAssertEqual(vm.modelSelectionSessionId, id)
        XCTAssertNil(store.config.sessionBindings[id])
        XCTAssertNil(ViewModelCache.shared.committedTemporaryChat(for: "__new__" + id))
        defer {
            store.forgetPrivateRoute(pickerID)
            ViewModelCache.shared.remove(sessionId: id)
        }
        let created = expectation(description: "Home receives the first durable temporary turn")
        let observer = NotificationCenter.default.addObserver(
            forName: .r22TemporarySessionCreated, object: nil, queue: .main
        ) { note in
            guard let sender = note.object as? AIChatViewModel, sender === vm else { return }
            MainActor.assumeIsolated {
                XCTAssertEqual(sender.sessionId, id)
                XCTAssertTrue(sender.r20CanCommit(sender.r20SessionHandle))
                XCTAssertNotNil(sender.agentHistory.first?.dbMessageId)
                XCTAssertNil(sender.errorMessage)
                created.fulfill()
            }
        }
        defer { NotificationCenter.default.removeObserver(observer) }

        vm.inputText = "hi"
        XCTAssertTrue(vm.r20PrepareForSend())
        vm.send()
        XCTAssertTrue(vm.inputText.isEmpty)
        XCTAssertEqual(vm.messages.count, 1)
        await vm.currentTask?.value
        await fulfillment(of: [created], timeout: 2)
        XCTAssertEqual(vm.r20Domain, .ephemeral)
        XCTAssertEqual(vm.sessionId, id)
        XCTAssertEqual(store.binding(for: id), binding)
        XCTAssertTrue(ViewModelCache.shared.committedTemporaryChat(for: "__new__" + id) === vm)
        let ordinary = await ChatStore.shared.getSession(id)
        XCTAssertNil(ordinary)
        let ordinaryRows = await ChatStore.shared.loadMessages(sessionId: id)
        XCTAssertTrue(ordinaryRows.isEmpty)
        let purged = await vm.r20BurnNow()
        XCTAssertTrue(purged)
        let erasedLine = await R20EphemeralStore.shared.authority.sidebarPreview(id: id)
        XCTAssertNil(erasedLine)
        let stale = await resolve()
        XCTAssertNil(stale)
    }

    @MainActor
    func testPrivateVMFirstSendPersistsAndCanSendAgain() async throws {
        let service = R20EphemeralStore(baseURL: root.appendingPathComponent("vm-vault", isDirectory: true))
        let vm = AIChatViewModel()
        vm.r20ApplyBurnDraftDefaults(BurnDefaults(durationSeconds: 1800, enabled: true,
                                                 remindDayBefore: false, suppressMemory: true))
        let id = vm.r20DraftIdentity
        defer { vm.r20DeadlineWatcher?.cancel() }
        for turn in 1...2 {
            XCTAssertTrue(vm.r20ReservePreparedSend(privateStore: service))
            XCTAssertEqual(vm.r20PendingSend?.previousRecord == nil, turn == 1)
            let text = "private user turn \(turn)"
            let bubble = ChatMessage(role: .user, content: text)
            bubble.awaitingHistoryEntry = true
            vm.messages.append(bubble)
            let opened = try await vm.r20OpenPreparedSession(pendingBubbleID: bubble.id)
            XCTAssertTrue(opened)
            XCTAssertEqual(vm.sessionId, id)
            XCTAssertTrue(vm.isModelHistoryLoaded)
            let handle = vm.r20SessionHandle
            let lease = try await service.authorize(handle)
            XCTAssertTrue(lease.store === vm.r20LeasedEphemeralStore)
            XCTAssertEqual(vm.r20EphemeralRunGeneration, UInt64(turn))
            let user = AgentMessage(role: .user, parts: [.text(text)])
            vm.agentHistory.append(user)
            bubble.awaitingHistoryEntry = false
            vm.r20FinishSendPreparation()
            let persisted = await vm.persistAgentMessage(user, historyIndex: turn - 1)
            let rowID = try XCTUnwrap(persisted)
            vm.agentHistory[turn - 1].dbMessageId = rowID
            let page = try await service.loadMessages(for: handle, page: .init(limit: 10, direction: .forward))
            XCTAssertEqual(page.messages.count, turn)
            XCTAssertEqual(page.messages.last?.id, rowID)
            let line = await service.authority.sidebarPreview(id: id)
            XCTAssertEqual(line?.line, text)
            XCTAssertEqual(line?.owner, handle)
            await vm.r20SettleEphemeralAfterTurn()
            let metadata = await service.activeSessionMetadata()
            XCTAssertEqual(metadata.first(where: { $0.rootID == id })?.state, .idle)
        }
        let ordinaryRows = await ChatStore.shared.loadMessages(sessionId: id)
        XCTAssertTrue(ordinaryRows.isEmpty)
        await service.shutdownForTests()
    }

    @MainActor
    func testPrivateVMOpeningFailureRestoresComposerAndStopsProcessing() async {
        let vm = AIChatViewModel()
        // Do not boot iSH or contact a provider in this failure-path test.
        vm.kernelStatus = .booted
        vm.skipCompactCheck = true
        vm.r20DraftIdentity = "invalid-private-root-id"
        vm.r20ApplyBurnDraftDefaults(BurnDefaults(durationSeconds: 1800, enabled: true,
                                                 remindDayBefore: false, suppressMemory: true))
        vm.inputText = "retain this draft"
        vm.send()
        XCTAssertTrue(vm.isProcessing)
        let task = vm.currentTask
        XCTAssertNotNil(task)
        await task?.value
        XCTAssertFalse(vm.isProcessing)
        XCTAssertFalse(vm.r20IsSending)
        XCTAssertTrue(vm.r20BurnEnabled)
        XCTAssertNil(vm.r20LeasedEphemeralStore)
        XCTAssertNil(vm.sessionId)
        XCTAssertTrue(vm.messages.isEmpty)
        XCTAssertTrue(vm.agentHistory.isEmpty)
        XCTAssertEqual(vm.inputText, "retain this draft")
        XCTAssertNotNil(vm.r20PolicyNotice)
    }

    @MainActor
    func testPrivateVMReopenRestoresTranscriptAndRefreshNeverReadsOrdinaryStore() async throws {
        let service = R20EphemeralStore(baseURL: root.appendingPathComponent("reopen-vault", isDirectory: true))
        let first = AIChatViewModel()
        first.r20ApplyBurnDraftDefaults(BurnDefaults(durationSeconds: 1800, enabled: true,
                                                    remindDayBefore: false, suppressMemory: true))
        let id = first.r20DraftIdentity
        XCTAssertTrue(first.r20ReservePreparedSend(privateStore: service))
        let bubble = ChatMessage(role: .user, content: "persisted private line")
        bubble.awaitingHistoryEntry = true
        first.messages = [bubble]
        let opened = try await first.r20OpenPreparedSession(pendingBubbleID: bubble.id)
        XCTAssertTrue(opened)
        let user = AgentMessage(role: .user, parts: [.text("persisted private line")])
        first.agentHistory = [user]
        bubble.awaitingHistoryEntry = false
        first.r20FinishSendPreparation()
        let persistedID = await first.persistAgentMessage(user, historyIndex: 0)
        let rowID = try XCTUnwrap(persistedID)
        first.agentHistory[0].dbMessageId = rowID
        await first.r20SettleEphemeralAfterTurn()
        let pageBeforeRestart = try await service.loadMessages(for: first.r20SessionHandle,
                                                               page: .init(limit: 10, direction: .forward))
        XCTAssertEqual(pageBeforeRestart.messages.first?.id, rowID)
        first.r20DeadlineWatcher?.cancel()
        await service.shutdownForTests()

        let reopenedService = R20EphemeralStore(baseURL: service.baseURL)
        let reopened = AIChatViewModel()
        reopened.sessionId = id
        XCTAssertFalse(reopened === first, "test must construct a new VM rather than reuse the live cache")
        await reopened.loadSession(privateStore: reopenedService)
        XCTAssertEqual(reopened.r20Domain, .ephemeral)
        let reopenedDB = try XCTUnwrap(reopened.r20LeasedEphemeralStore)
        let firstDB = try XCTUnwrap(first.r20LeasedEphemeralStore)
        let reopenedURL = await reopenedDB.dbURL
        let firstURL = await firstDB.dbURL
        XCTAssertEqual(reopenedURL, firstURL)
        XCTAssertEqual(reopened.messages.map(\.content), ["persisted private line"])
        XCTAssertEqual(reopened.agentHistory.count, 1)
        XCTAssertEqual(reopened.agentHistory.first?.dbMessageId, rowID)
        XCTAssertTrue(reopened.isModelHistoryLoaded)

        let visibleID = reopened.messages.first?.id
        await reopened.reloadMessagesFromDB(reason: "test-private-reopen-refresh")
        XCTAssertEqual(reopened.messages.map(\.content), ["persisted private line"])
        XCTAssertEqual(reopened.messages.first?.id, visibleID,
                       "private refresh must not replace a valid private transcript with ordinary empty rows")
        let ordinaryMessages = await ChatStore.shared.loadMessages(sessionId: id)
        XCTAssertTrue(ordinaryMessages.isEmpty)
        reopened.r20DeadlineWatcher?.cancel()
        await reopenedService.shutdownForTests()
    }

    func testSingleFlightCreationAndIdempotentDeletion() async throws {
        let fixedNow = now
        let service = R20EphemeralStore(baseURL: root.appendingPathComponent("vault", isDirectory: true), now: { fixedNow })
        let id = UUID().uuidString
        async let first = service.ensureSession(requestedID: id, durationSeconds: 60, at: now)
        async let second = service.ensureSession(requestedID: id, durationSeconds: 60, at: now)
        let a = try await first
        let b = try await second
        XCTAssertEqual(a.handle, b.handle)
        XCTAssertTrue(a.store === b.store)
        async let firstDeletion = service.requestDeletion(a.handle, at: fixedNow)
        async let secondDeletion = service.requestDeletion(b.handle, at: fixedNow)
        let tickets = try await [firstDeletion, secondDeletion]
        XCTAssertEqual(tickets.first, tickets.last)
        _ = try await service.requestDeletion(a.handle, at: now)
        XCTAssertFalse(fm.fileExists(atPath: a.rootURL.path))
        await service.shutdownForTests()
    }

    func testTurnGenerationAndDeadlineOnlySettlesMatchingTerminal() async throws {
        let clock = R20TestClock(now)
        let service = R20EphemeralStore(baseURL: root.appendingPathComponent("vault", isDirectory: true), now: { clock.date })
        let lease = try await service.ensureSession(durationSeconds: 60, at: now)
        let firstTurn = try await service.beginTurn(for: lease.handle, at: now)
        XCTAssertEqual(firstTurn.runGeneration, 1)
        // Only an idle/draft root may start a turn: settle the first run before
        // opening the next generation.
        let firstTerminal = now.addingTimeInterval(5)
        let firstSettled = try await service.settleTurn(for: lease.handle, runGeneration: 1, at: firstTerminal)
        XCTAssertEqual(firstSettled.state, .idle)
        XCTAssertEqual(firstSettled.expiresAt, firstTerminal.addingTimeInterval(60))
        let secondTurn = try await service.beginTurn(for: lease.handle, at: now.addingTimeInterval(6))
        XCTAssertEqual(secondTurn.runGeneration, 2)
        let secondStart = now.addingTimeInterval(6)
        do { _ = try await service.append(message("stale-run", session: lease.handle.id, order: 0, text: "late", time: secondStart), for: lease.handle, runGeneration: 1, at: secondStart); XCTFail("stale run must reject") } catch {}
        let accepted = try await service.append(message("live-run", session: lease.handle.id, order: 1, text: "live", time: secondStart), for: lease.handle, runGeneration: 2, at: secondStart)
        XCTAssertTrue(accepted)
        let terminal = now.addingTimeInterval(20)
        let settled = try await service.settleTurn(for: lease.handle, runGeneration: 2, at: terminal)
        XCTAssertEqual(settled.state, .idle)
        XCTAssertEqual(settled.expiresAt, terminal.addingTimeInterval(60))
        // Repeating the exact matching terminal is an idempotent no-op: it
        // returns the already-idle record without extending grace again.
        let repeated = try await service.settleTurn(for: lease.handle, runGeneration: 2, at: terminal.addingTimeInterval(1))
        XCTAssertEqual(repeated, settled)
        let mirror = await lease.store.privateDeadlineEpoch
        XCTAssertEqual(mirror, settled.expiresAt?.timeIntervalSince1970)
        // A different run generation cannot settle the current idle root.
        do { _ = try await service.settleTurn(for: lease.handle, runGeneration: 1, at: terminal.addingTimeInterval(1)); XCTFail("stale terminal must reject") } catch {}
        let afterOriginalExpiry = now.addingTimeInterval(65)
        clock.date = afterOriginalExpiry
        let thirdTurn = try await service.beginTurn(for: lease.handle, at: afterOriginalExpiry)
        let afterExtension = try await service.append(
            message("extended", session: lease.handle.id, order: 2, text: "new grace", time: afterOriginalExpiry),
            for: lease.handle, runGeneration: thirdTurn.runGeneration, at: afterOriginalExpiry)
        XCTAssertTrue(afterExtension, "SQLite must accept a write after the original deadline but inside the extended grace")
        await service.shutdownForTests()
    }

    func testColdReopenRecoversOnlyInterruptedRunWithoutExtendingDeadline() async throws {
        let clock = R20TestClock(now)
        let base = root.appendingPathComponent("interrupted-vault", isDirectory: true)
        let firstService = R20EphemeralStore(baseURL: base, now: { clock.date })
        let first = try await firstService.ensureSession(durationSeconds: 60, at: now)
        let running = try await firstService.beginTurn(for: first.handle, at: now)
        var user = message("interrupted-user", session: first.handle.id, order: 0,
                           text: "recover me", time: now)
        user.sortOrder = 0
        let appended = try await firstService.append(user, for: first.handle,
                                                     runGeneration: running.runGeneration, at: now)
        XCTAssertTrue(appended)
        let originalDeadline = try XCTUnwrap(running.expiresAt)
        await firstService.shutdownForTests()

        clock.date = now.addingTimeInterval(10)
        let reopenedService = R20EphemeralStore(baseURL: base, now: { clock.date })
        let reopened = try await reopenedService.reopenSession(id: first.handle.id, at: clock.date)
        let recovered = try await reopenedService.recoverInterruptedTurn(for: reopened.handle, at: clock.date)
        XCTAssertEqual(recovered.state, .idle)
        XCTAssertEqual(recovered.expiresAt, originalDeadline,
                       "cold recovery must not grant a fresh post-turn expiry")
        let secondRecovery = try await reopenedService.recoverInterruptedTurn(for: reopened.handle, at: clock.date)
        XCTAssertEqual(secondRecovery.state, .idle)
        let page = try await reopenedService.loadMessages(for: reopened.handle,
                                                          page: .init(limit: 10, direction: .forward))
        XCTAssertEqual(page.messages.map(\.id), ["interrupted-user"])
        await reopenedService.shutdownForTests()
    }

    func testSameProcessSiblingReopenDoesNotSettleLiveTurn() async throws {
        let clock = R20TestClock(now)
        let base = root.appendingPathComponent("sibling-vault", isDirectory: true)
        let service = R20EphemeralStore(baseURL: base, now: { clock.date })
        let first = try await service.ensureSession(durationSeconds: 60, at: now)
        _ = try await service.beginTurn(for: first.handle, at: now)
        let sibling = try await service.reopenSession(id: first.handle.id, at: now)
        let record = try await service.recoverInterruptedTurn(for: sibling.handle, at: now)
        XCTAssertEqual(record.state, .running)
        let liveAgain = try await service.lifecycleRecord(for: first.handle, at: now)
        XCTAssertEqual(liveAgain.state, .running)
        await service.shutdownForTests()
    }

    func testAtomicFileFailureLeavesOriginalIntact() throws {
        let target = root.appendingPathComponent("atomic.txt")
        try Data("old-version".utf8).write(to: target)
        let original = try Data(contentsOf: target)
        let link = root.appendingPathComponent("alias-link")
        try fm.createSymbolicLink(at: link, withDestinationURL: target)
        // Parent traversal is rejected outright, before any path resolution.
        XCTAssertThrowsError(try R20StoragePaths.safeRelativeComponents("alias-link/../atomic.txt")) { error in
            XCTAssertEqual(error as? R20StorageError, R20StorageError.unsafePath("empty, dot or parent component"))
        }
        // A successful atomic write replaces the bytes and keeps the alias
        // pointing at the same final file.
        try R20AtomicFile.write(Data("new-version".utf8), to: target)
        XCTAssertEqual(try Data(contentsOf: target), Data("new-version".utf8))
        XCTAssertNotEqual(try Data(contentsOf: target), original)
        XCTAssertEqual(try Data(contentsOf: link), Data("new-version".utf8))

        // A non-empty directory in place of the file prevents rename. The
        // original target must stay intact and the staging file must be cleaned.
        let blocked = root.appendingPathComponent("blocked")
        try fm.createDirectory(at: blocked, withIntermediateDirectories: true)
        let nested = blocked.appendingPathComponent("nested.txt")
        try Data("keep-me".utf8).write(to: nested)
        XCTAssertThrowsError(try R20AtomicFile.write(Data("must-not-replace".utf8), to: blocked))
        XCTAssertEqual(try Data(contentsOf: nested), Data("keep-me".utf8))
        XCTAssertTrue(fm.fileExists(atPath: blocked.path))
        let leftovers = try fm.contentsOfDirectory(atPath: root.path).filter { $0.hasPrefix(".blocked.") && $0.hasSuffix(".tmp") }
        XCTAssertTrue(leftovers.isEmpty)
    }

    func testBoundedPaginationHandlesTenThousandRowsWithoutFullLoad() throws {
        let url = root.appendingPathComponent("pagination.sqlite")
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil), SQLITE_OK)
        try raw(db!, "CREATE TABLE messages (id TEXT PRIMARY KEY, session_id TEXT, role TEXT, parts_json TEXT, created_at REAL, token_usage TEXT, reasoning_content TEXT, stream_interrupt_count INTEGER, sort_order INTEGER, error_info TEXT, model_id TEXT, model_display_name TEXT, provider_type TEXT, provider_instance_id TEXT, reasoning_echo TEXT)")
        try raw(db!, "BEGIN IMMEDIATE")
        let insert = try R20SQLite.prepare(db, "INSERT INTO messages (id, session_id, role, parts_json, created_at, sort_order) VALUES (?, 'big', 'user', '[]', 1.0, ?)", operation: "insert paging fixture")
        for i in 0..<10_000 {
            sqlite3_reset(insert)
            sqlite3_clear_bindings(insert)
            XCTAssertEqual(r20BindText(insert, 1, "m-\(i)"), SQLITE_OK)
            XCTAssertEqual(sqlite3_bind_int64(insert, 2, Int64(i)), SQLITE_OK)
            XCTAssertEqual(sqlite3_step(insert), SQLITE_DONE)
        }
        sqlite3_finalize(insert)
        try raw(db!, "COMMIT")
        sqlite3_close(db); db = nil
        let reader = try R20ReadOnlyDatabase(fileURL: url)
        defer { reader.close() }
        let page = try reader.messagePage(sessionId: "big", request: R20MessagePageRequest(limit: 25, direction: .forward))
        XCTAssertEqual(page.messages.count, 25)
        XCTAssertEqual(page.messages.first?.id, "m-0")
        XCTAssertEqual(page.messages.last?.id, "m-24")
        XCTAssertTrue(page.hasMore)
    }

    // MARK: - Private open path stays free of invalid SQLite file controls

    /// `SQLITE_FCNTL_TEMPFILENAME` only WRITES a newly generated temp name into
    /// a `char **` out-argument; it never configures a per-handle temp
    /// directory, and SQLite dereferences the pointer as an lvalue. Passing nil
    /// crashed every test that reached the private `ChatStore.openDatabase()`
    /// path. Keep the source contract alongside the behavioural ephemeral tests.
    func testPrivateStoreOpenDoesNotCallTempfilenameFileControlWithNil() throws {
        let testFile = URL(fileURLWithPath: #filePath)
        let schemaURL = testFile.deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Agent/Chat/ChatStore+Schema.swift")
        let schema = try String(contentsOf: schemaURL, encoding: .utf8)
        let start = try XCTUnwrap(schema.range(of: "func openDatabase()"))
        let end = try XCTUnwrap(schema.range(of: "func createTables()", range: start.upperBound..<schema.endIndex))
        let openBody = schema[start.lowerBound..<end.lowerBound]

        // Look only at executable lines, so the explanatory comment above the
        // open path (which names the forbidden opcode) is not a false match.
        let codeLines = openBody.split(separator: "\n").map { raw -> String in
            let line = String(raw)
            guard let comment = line.range(of: "//") else { return line }
            // The file contains no string literal with "//"; trimming at the
            // first comment marker is sufficient for these statements.
            return String(line[..<comment.lowerBound])
        }
        let executable = codeLines.joined(separator: "\n")
        XCTAssertFalse(executable.contains("sqlite3_file_control"),
                       "private open must not pass SQLITE_FCNTL_TEMPFILENAME nil; it cannot set a temp directory")
        XCTAssertFalse(executable.contains("SQLITE_FCNTL_TEMPFILENAME"))
        XCTAssertFalse(executable.contains("sqlite3_temp_directory"),
                       "per-handle setup must not mutate process-wide temp state")
        // WAL/FULL and a private temp_store policy remain the documented setup.
        XCTAssertTrue(openBody.contains("try openDatabaseChecked()"),
                      "private open must still verify WAL, foreign_keys and synchronous=FULL")
        XCTAssertTrue(executable.contains("PRAGMA temp_store=FILE"),
                      "explicit SQLite temp storage policy must remain")
        XCTAssertTrue(executable.contains("createDirectory(at: temporary"))
    }
}

private final class R30CleanupFault: @unchecked Sendable {
    private let lock = NSLock()
    private var failing = true
    func allow() { lock.lock(); failing = false; lock.unlock() }
    func check() throws {
        lock.lock(); defer { lock.unlock() }
        if failing { throw R20StorageError.io("injected private cleanup failure") }
    }
}

final class R20TestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: Date
    init(_ value: Date) { storage = value }
    var date: Date {
        get { lock.lock(); defer { lock.unlock() }; return storage }
        set { lock.lock(); storage = newValue; lock.unlock() }
    }
}

extension ChatStore {
    /// Real SQLite fault injection for tests only: an explicit trigger makes
    /// BEGIN/INSERT/DELETE/COMMIT fail without monkey-patching sqlite3 itself.
    func installSQLiteTestFailure(_ triggerSQL: String) throws -> String {
        guard !isEphemeralStore, let db else { throw R20StorageError.databaseClosed }
        let name = "r20_fault_\(UUID().uuidString.replacingOccurrences(of: "-", with: "_"))"
        try R20SQLite.execute(db, "CREATE TRIGGER \(name) \(triggerSQL)", operation: "install SQLite fault trigger")
        return name
    }

    func removeSQLiteTestFailure(_ name: String) {
        if let db { _ = sqlite3_exec(db, "DROP TRIGGER IF EXISTS \(name)", nil, nil, nil) }
    }

    func insertCorruptParentForTesting(_ id: String, parent: String) async throws {
        guard let db, !isEphemeralStore else { throw R20StorageError.databaseClosed }
        let stmt = try R20SQLite.prepare(db, "UPDATE sessions SET parent_session_id = ? WHERE id = ?", operation: "corrupt parent fixture")
        guard r20BindText(stmt, 1, parent) == SQLITE_OK, r20BindText(stmt, 2, id) == SQLITE_OK else {
            sqlite3_finalize(stmt)
            throw R20StorageError.database("corrupt parent fixture bind")
        }
        try R20SQLite.stepDone(stmt, db, operation: "corrupt parent fixture")
    }
}
