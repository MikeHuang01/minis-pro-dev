import Foundation
import XCTest
@testable import Minis

final class R20MemoryContractTests: XCTestCase {
    func testCloudRoundTripOfUnheadedRemoteAndSameSecondBlocks() throws {
        let local = "<!-- 2026-03-04 17:00:00 -->\nA\n<!-- 2026-03-04 17:00:00 -->\nB"
        let remote = "手写前言\r\n<!-- 2026-03-04 17:00:00 -->\r\nC\r\n"
        let bytes = try JSONEncoder().encode(R20DailyMemory.wireEntries(from: remote))
        let entries = try JSONDecoder().decode([R20DailyMemory.WireEntry].self, from: bytes)
        let merged = try XCTUnwrap(R20DailyMemory.merging(local: local, incoming: entries))
        XCTAssertTrue(merged.hasPrefix(local))
        XCTAssertEqual(R20DailyMemory.wireEntries(from: merged).map { $0.content.trimmingCharacters(in: .newlines) }, ["A", "B", "手写前言", "C"])
        XCTAssertNil(R20DailyMemory.merging(local: merged, incoming: entries))
        XCTAssertNil(R20DailyMemory.merging(local: merged, incoming: R20DailyMemory.wireEntries(from: merged)))
    }

    func testEmptyMalformedCommentAndCRLFKeepBodyAndNeverTrap() {
        let text = "<!-- -->\r\n苹果\r\n<!-- 2026-03-04 17:00:00 -->\r\n正文 🍎\r\n"
        let entries = R20DailyMemory.wireEntries(from: text)
        XCTAssertEqual(entries.count, 2)
        XCTAssertTrue(entries[0].content.contains("<!-- -->"))
        XCTAssertTrue(entries[0].content.contains("苹果"))
        XCTAssertEqual(entries[1].timestamp, "2026-03-04 17:00:00")
        XCTAssertTrue(entries[1].content.contains("🍎"))
    }

    func testOrdinaryCommentAndFirstUnheadedParagraphArePreserved() {
        let body = "Manual text\n<!-- an ordinary comment -->\nmore\n"
        let entries = R20DailyMemory.wireEntries(from: body)
        XCTAssertEqual(entries.count, 1)
        XCTAssertEqual(entries[0].content, body)
    }

    func testHugeSingleLineUsesBoundedHeaderPathAndDoesNotDropBody() {
        let huge = String(repeating: "😀", count: 500_000) + " needle"
        let entries = R20DailyMemory.wireEntries(from: huge)
        XCTAssertEqual(entries.count, 1)
        XCTAssertEqual(entries[0].content.utf8.count, huge.utf8.count)
        XCTAssertEqual(entries[0].content, huge)
    }

    func testSameSecondDifferentContentsMergeAndRepeatIdempotently() throws {
        let local = "<!-- 2026-03-04 17:00:00 -->\nA\n\n<!-- 2026-03-04 17:00:00 -->\nB\n"
        let remote = [R20DailyMemory.WireEntry(timestamp: "2026-03-04 17:00:00", content: "C\n")]
        let first = try XCTUnwrap(R20DailyMemory.merging(local: local, incoming: remote))
        XCTAssertTrue(first.contains("A")); XCTAssertTrue(first.contains("B")); XCTAssertTrue(first.contains("C"))
        XCTAssertNil(R20DailyMemory.merging(local: first, incoming: remote))
    }

    func testInvalidAndOldDateHeadersRemainLossless() {
        XCTAssertNil(R20DailyMemory.header(in: Data("<!-- -->".utf8)))
        XCTAssertNil(R20DailyMemory.header(in: Data("<!-- 2026-02-30 -->".utf8)))
        XCTAssertNotNil(R20DailyMemory.header(in: Data("<!-- 2025/12/08 13:45 -->".utf8)))
        XCTAssertNotNil(R20DailyMemory.header(in: Data("<!-- 2025-12-08 -->".utf8)))
    }

    func testMergeKeepsLocalDuplicatesAndExactBytes() throws {
        let local = "free first\r\n<!-- 2026-03-04 17:00:00 -->\r\nA  \r\n\r\n"
        let incoming = [
            R20DailyMemory.WireEntry(timestamp: "", content: "free first\r\n"),
            R20DailyMemory.WireEntry(timestamp: "2026-03-04 17:00:00", content: "A  \r\n")
        ]
        XCTAssertNil(R20DailyMemory.merging(local: local, incoming: incoming))
        XCTAssertEqual(R20DailyMemory.merging(local: "", incoming: [incoming[0]])?.contains("free first"), true)
    }

    func testRepositoryNoOpDoesNotTouchModificationDate() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let file = root.appendingPathComponent("2026-03-04.md")
        let text = "<!-- 2026-03-04 17:00:00 -->\nA\n"
        try Data(text.utf8).write(to: file)
        let before = try MemoryRepository.fileVersion(file)
        let changed = try MemoryRepository.shared.mergeDaily(at: file, dateKey: "2026-03-04",
            incoming: [R20DailyMemory.WireEntry(timestamp: "2026-03-04 17:00:00", content: "A\n")])
        let after = try MemoryRepository.fileVersion(file)
        XCTAssertFalse(changed)
        XCTAssertEqual(before, after)
        XCTAssertThrowsError(try MemoryRepository.shared.mergeDaily(at: file, dateKey: "2026-02-30", incoming: []))
    }
}
