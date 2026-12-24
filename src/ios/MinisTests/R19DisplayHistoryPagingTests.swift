import XCTest
import Foundation
import SQLite3
@testable import Minis

/// R19.2 P2/D1 — real-SQLite tests for display-history paging and in-place
/// parts-update failure retention.
///
/// Every test uses a real temporary `ChatStore(baseURL:)` backed by a real
/// SQLite file, so the keyset SQL, the turn-aligning read, and the injected
/// write failure are exercised against actual storage — not a mock.
///
/// Run in Xcode (MinisTests is a file-system-synchronized group, so this file
/// is auto-included; do not move it into Standalone):
///   xcodebuild test -project src/ios/Minis.xcodeproj -scheme Minis \
///     -destination 'platform=iOS Simulator,name=iPhone 16' \
///     -only-testing:MinisTests/R19DisplayHistoryPagingTests
@MainActor
final class R19DisplayHistoryPagingTests: XCTestCase {

    private var root: URL!
    private var store: ChatStore!

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("r19-p2-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        store = ChatStore(baseURL: root.appendingPathComponent("MinisChat", isDirectory: true))
        await store.setSyncZoneName("r19-p2-zone")
    }

    override func tearDown() async throws {
        store = nil
        if let root { try? FileManager.default.removeItem(at: root) }
    }

    private func makeSession() async -> String {
        let session = await store.createSession(modelId: "r19-test-model", title: "r19")
        return session.id
    }

    private func message(
        _ id: String, _ sessionId: String,
        role: MessageRole = .user,
        parts: [ContentPart],
        createdAt: Date = Date(timeIntervalSince1970: 1_700_000_000)
    ) -> RawMessage {
        RawMessage(id: id, sessionId: sessionId, role: role, parts: parts, createdAt: createdAt)
    }

    /// Append `count` rows shaped U, A, A, R (repeating) so most pages start
    /// mid-turn unless the store aligns them.
    private func seedTurns(_ sessionId: String, count: Int) async throws {
        var batch: [RawMessage] = []
        for i in 0..<count {
            let id = String(format: "m%03d", i)
            let base = Date(timeIntervalSince1970: 1_700_000_000 + Double(i))
            switch i % 4 {
            case 0:
                batch.append(message(id, sessionId, role: .user,
                                     parts: [.text("user \(i)")], createdAt: base))
            case 1, 2:
                batch.append(message(id, sessionId, role: .assistant,
                                     parts: [.text("assistant \(i)")], createdAt: base))
            default:
                batch.append(message(id, sessionId, role: .user,
                                     parts: [.toolResult(ToolResult(
                                        toolUseId: "t\(i)", output: "r", success: true,
                                        mediaRef: nil, snapshot: nil, pageURL: nil, status: "success"))],
                                     createdAt: base))
            }
        }
        let ok = await store.appendMessages(batch)
        XCTAssertTrue(ok, "seed append must commit")
    }

    // MARK: - Paging

    func testTailPageIsBoundedAndTurnAligned() async throws {
        let sid = await makeSession()
        try await seedTurns(sid, count: 40)

        let page = await store.loadDisplayTailPage(sessionId: sid, pageRowBudget: 12)
        XCTAssertFalse(page.messages.isEmpty, "tail page must not be empty")
        XCTAssertLessThanOrEqual(page.messages.count, DisplayHistoryPagePolicy.maxAlignmentLookbackRows)
        let oldest = try XCTUnwrap(page.descriptors.first)
        XCTAssertTrue(DisplayHistoryPagePolicy.isTurnBoundary(oldest),
                      "tail page must start on a user turn, got role=\(oldest.role)")
        XCTAssertTrue(page.hasEarlier, "a 40-row session must report earlier rows")
        // Ascending order is what the UI needs.
        XCTAssertEqual(page.messages.map(\.sortOrder), page.messages.map(\.sortOrder).sorted())
    }

    func testOlderPageContinuesAboveWithoutDuplicatesOrGaps() async throws {
        let sid = await makeSession()
        try await seedTurns(sid, count: 40)

        let tail = await store.loadDisplayTailPage(sessionId: sid, pageRowBudget: 12)
        let tailOldest = try XCTUnwrap(tail.descriptors.first?.cursor)
        let older = await store.loadDisplayPageBefore(sessionId: sid, cursor: tailOldest, pageRowBudget: 12)
        XCTAssertFalse(older.messages.isEmpty)
        let olderNewest = try XCTUnwrap(older.messages.last)

        XCTAssertLessThan(olderNewest.sortOrder, tail.messages.first!.sortOrder)
        let olderIds = Set(older.messages.map(\.id))
        let tailIds = Set(tail.messages.map(\.id))
        XCTAssertTrue(olderIds.isDisjoint(with: tailIds), "pages must not overlap")

        var seen = olderIds.union(tailIds)
        var cursor = older.descriptors.first?.cursor
        var guardCount = 0
        while let c = cursor, guardCount < 25 {
            let next = await store.loadDisplayPageBefore(sessionId: sid, cursor: c, pageRowBudget: 12)
            if next.messages.isEmpty { break }
            seen.formUnion(next.messages.map(\.id))
            cursor = next.descriptors.first?.cursor
            guardCount += 1
        }
        XCTAssertEqual(seen.count, 40, "paging every page must reach every row exactly once")
    }

    func testShortSessionReturnsEverythingInOnePage() async throws {
        let sid = await makeSession()
        try await seedTurns(sid, count: 3)
        let page = await store.loadDisplayTailPage(sessionId: sid, pageRowBudget: 90)
        XCTAssertEqual(page.messages.count, 3)
        XCTAssertFalse(page.hasEarlier)
    }

    func testEmptySessionYieldsEmptyPage() async throws {
        let sid = await makeSession()
        let page = await store.loadDisplayTailPage(sessionId: sid)
        XCTAssertTrue(page.messages.isEmpty)
        XCTAssertFalse(page.hasEarlier)
    }

    func testSortOrderTiesAreStableAcrossPages() async throws {
        let sid = await makeSession()
        var batch: [RawMessage] = []
        for i in 0..<10 {
            batch.append(message("tie-\(i)", sid, role: i % 2 == 0 ? .user : .assistant,
                                 parts: [.text("tie \(i)")],
                                 createdAt: Date(timeIntervalSince1970: 1_700_000_000 + Double(i))))
        }
        let ok = await store.appendMessages(batch)
        XCTAssertTrue(ok)
        await store.debugForceSortOrder(sessionId: sid, sortOrder: 5)

        let full = await store.loadMessages(sessionId: sid)
        let tail = await store.loadDisplayTailPage(sessionId: sid, pageRowBudget: 4)
        let cursor = try XCTUnwrap(tail.descriptors.first?.cursor)
        let older = await store.loadDisplayPageBefore(sessionId: sid, cursor: cursor, pageRowBudget: 4)

        let union = Set(tail.messages.map(\.id)).union(older.messages.map(\.id))
        XCTAssertFalse(union.isEmpty)
        XCTAssertTrue(Set(full.map(\.id)).isSuperset(of: union))
        XCTAssertTrue(Set(tail.messages.map(\.id)).isDisjoint(with: Set(older.messages.map(\.id))))
    }

    func testPagedRowsMatchFullLoadForSameSlice() async throws {
        let sid = await makeSession()
        try await seedTurns(sid, count: 30)
        let full = await store.loadMessages(sessionId: sid)
        let tail = await store.loadDisplayTailPage(sessionId: sid, pageRowBudget: 10)
        let fullTail = Array(full.suffix(tail.messages.count))
        XCTAssertEqual(tail.messages.map(\.id), fullTail.map(\.id))
        XCTAssertEqual(tail.messages.map(\.parts), fullTail.map(\.parts))
        XCTAssertEqual(tail.messages.map(\.sortOrder), fullTail.map(\.sortOrder))
    }

    // MARK: - D1: updateMessageParts failure retention

    func testPartsUpdateSucceedsAndIsReportedAsSuccess() async throws {
        let sid = await makeSession()
        try await seedTurns(sid, count: 4)
        let loaded = await store.loadMessages(sessionId: sid)
        let target = try XCTUnwrap(loaded.first)
        let result = await store.updateMessagePartsReportingFailure(
            messageId: target.id, parts: [.text("rewritten")]
        )
        XCTAssertTrue(result.isSuccess)
        let after = await store.loadMessages(sessionId: sid).first { $0.id == target.id }
        XCTAssertEqual(after?.parts, [.text("rewritten")])
    }

    func testPartsUpdateOnMissingRowFailsWithoutSideEffects() async throws {
        let sid = await makeSession()
        try await seedTurns(sid, count: 4)
        let before = await store.loadMessages(sessionId: sid)
        let result = await store.updateMessagePartsReportingFailure(
            messageId: "does-not-exist", parts: [.text("x")]
        )
        XCTAssertEqual(result.failureError, .targetRowMissing)
        let after = await store.loadMessages(sessionId: sid)
        XCTAssertEqual(after.map(\.id), before.map(\.id))
    }

    func testPartsUpdateFailureKeepsRowUnchangedAndIsReplayable() async throws {
        let sid = await makeSession()
        try await seedTurns(sid, count: 4)
        let loaded = await store.loadMessages(sessionId: sid)
        let target = try XCTUnwrap(loaded.first)

        await store.debugMakeMessageWritesFail(true)
        let failed = await store.updateMessagePartsReportingFailure(
            messageId: target.id, parts: [.text("intended")]
        )
        XCTAssertFalse(failed.isSuccess, "write must report failure while failing")
        await store.debugMakeMessageWritesFail(false)

        let unchanged = await store.loadMessages(sessionId: sid).first { $0.id == target.id }
        XCTAssertEqual(unchanged?.parts, target.parts, "a failed update must not partially write")

        let retried = await store.updateMessagePartsReportingFailure(
            messageId: target.id, parts: [.text("intended")]
        )
        XCTAssertTrue(retried.isSuccess)
        let after = await store.loadMessages(sessionId: sid).first { $0.id == target.id }
        XCTAssertEqual(after?.parts, [.text("intended")])
    }

    func testBoolWrapperKeepsR17Contract() async throws {
        let sid = await makeSession()
        try await seedTurns(sid, count: 2)
        let loaded = await store.loadMessages(sessionId: sid)
        let target = try XCTUnwrap(loaded.first)
        let miss = await store.updateMessageParts(messageId: "missing", parts: [.text("x")])
        XCTAssertFalse(miss)
        let hit = await store.updateMessageParts(messageId: target.id, parts: [.text("ok")])
        XCTAssertTrue(hit)
    }
}

// MARK: - Test-only accessors

private extension Result {
    var isSuccess: Bool { if case .success = self { return true }; return false }
    var failureError: Failure? { if case .failure(let e) = self { return e }; return nil }
}
