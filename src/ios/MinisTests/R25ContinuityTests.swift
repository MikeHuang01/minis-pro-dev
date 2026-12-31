import Foundation
import XCTest
@testable import Minis

final class R25ContinuityTests: XCTestCase {
    private typealias Policy = R25ContinuityPolicy

    func testScopesUseMostSpecificOverrideAndPreserveExplicitOff() throws {
        let suite = "R25ContinuityTests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        func resolve() -> Policy.Budget? {
            Policy.resolve(sessionID: "chat", entryID: "service/model", providerID: "service", defaults: defaults)
        }
        XCTAssertNil(resolve())
        Policy.write(.init(tokenLimit: 320_000), scope: .global, defaults: defaults)
        XCTAssertEqual(resolve()?.tokenLimit, 320_000)
        Policy.write(.init(userRoundLimit: 100), scope: .provider(instanceID: "service"), defaults: defaults)
        XCTAssertEqual(resolve()?.userRoundLimit, 100)
        XCTAssertNil(resolve()?.tokenLimit)
        Policy.write(.init(tokenLimit: 200_000, preference: .quality), scope: .model(entryID: "service/model"), defaults: defaults)
        XCTAssertEqual(resolve()?.tokenLimit, 200_000)
        XCTAssertEqual(resolve()?.preference, .quality)
        Policy.write(.init(), scope: .session(sessionID: "chat"), defaults: defaults)
        XCTAssertEqual(resolve(), .init())
        XCTAssertFalse(Policy.shouldCompact(measuredTokens: 900_000, realUserRoundsAfterMarker: 300, budget: resolve()))
        Policy.write(nil, scope: .session(sessionID: "chat"), defaults: defaults)
        XCTAssertEqual(resolve()?.tokenLimit, 200_000)
        XCTAssertEqual(Policy.resolve(sessionID: nil, entryID: "other/model", providerID: "other", defaults: defaults)?.tokenLimit, 320_000)
    }

    func testThresholdsUseSeparateTokenPreferenceAndNextUserTurn() {
        let cases: [(Policy.Preference, Int)] = [(.cost, 224_000), (.balanced, 272_000), (.quality, 304_000)]
        for (preference, threshold) in cases {
            let budget = Policy.Budget(tokenLimit: 320_000, userRoundLimit: 100, preference: preference)
            XCTAssertFalse(Policy.shouldCompact(measuredTokens: threshold - 1, realUserRoundsAfterMarker: 98, budget: budget))
            XCTAssertTrue(Policy.shouldCompact(measuredTokens: threshold, realUserRoundsAfterMarker: 98, budget: budget))
            XCTAssertTrue(Policy.shouldCompact(measuredTokens: 0, realUserRoundsAfterMarker: 99, budget: budget))
        }
        XCTAssertEqual(Policy.Budget(tokenLimit: 100_000_000, userRoundLimit: 100_000).userRoundLimit, 100_000)
        XCTAssertNil(Policy.Budget(tokenLimit: 1_023, userRoundLimit: 1).tokenLimit)
        XCTAssertNil(Policy.Budget(tokenLimit: 1_023, userRoundLimit: 1).userRoundLimit)
    }

    @MainActor
    func testRoundsUseRawHistoryAfterMarkerAndExcludeSyntheticRows() {
        func message(_ id: String, _ parts: [AgentContentPart], role: AgentMessage.Role = .user) -> AgentMessage {
            var result = AgentMessage(role: role, parts: parts)
            result.dbMessageId = id
            return result
        }
        let history = [
            message("u1", [.text("First user turn")]),
            message("a1", [.text("Reply")], role: .assistant),
            message("tool", [.toolResult(id: "call", name: "test", content: "done", isError: false)]),
            message("note", [.text("<system-reminder> background notice </system-reminder>")]),
            message("u2", [.text("Second user turn")]),
        ]
        func marker(last: String?, first: String? = nil, version: Int = 2) -> CompactMarker {
            .init(id: "marker", sessionId: "chat", summary: "Summary", firstKeptSortOrder: 0,
                  compactedCount: 1, createdAt: Date(timeIntervalSince1970: 0), uiBoundarySortOrder: nil,
                  boundaryMessageId: nil, firstKeptMessageId: first, lastCompactedMessageId: last, version: version)
        }
        XCTAssertEqual(Policy.realUserRoundsAfterMarker(history, marker: nil), 2)
        XCTAssertEqual(Policy.realUserRoundsAfterMarker(history, marker: marker(last: "u1")), 1)
        XCTAssertEqual(Policy.realUserRoundsAfterMarker(history, marker: marker(last: "u2")), 0)
        XCTAssertEqual(Policy.realUserRoundsAfterMarker(history, marker: marker(last: nil, first: "u2", version: 1)), 1)
        XCTAssertEqual(Policy.realUserRoundsAfterMarker(history, marker: marker(last: "missing")), 0)
    }
}
