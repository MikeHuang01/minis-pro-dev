import XCTest
@testable import Minis

final class R30FloatingTests: XCTestCase {
    func testOnlyAnOrdinarySessionCanKeepAPreview() {
        let ordinary = SessionHandle(id: "chat")
        XCTAssertTrue(R30WindowRules.allows(ordinary, enabled: true, restricted: false))
        XCTAssertFalse(R30WindowRules.allows(ordinary, enabled: true, restricted: true))
        XCTAssertFalse(R30WindowRules.allows(ordinary, enabled: false, restricted: false))
        for handle in [SessionHandle(domain: .ephemeral, id: "chat"), SessionHandle(id: "draft:123"), SessionHandle(id: "")] {
            XCTAssertFalse(R30WindowRules.allows(handle, enabled: true, restricted: false))
        }
    }

    func testPullHonorsDirectionAndDistance() {
        for offset in [CGSize(width: 1, height: -160), CGSize(width: -110, height: 90), CGSize(width: 0, height: 30)] {
            XCTAssertLessThan(R30WindowRules.pull(offset), R30WindowRules.threshold)
        }
        XCTAssertGreaterThanOrEqual(R30WindowRules.pull(CGSize(width: 8, height: 80)), R30WindowRules.threshold)
    }

    func testGeometryLeavesRoomForComposerAndKeyboard() throws {
        let size = CGSize(width: 320, height: 360)
        let bubble = CGSize(width: 174, height: 56)
        let rect = try XCTUnwrap(R30WindowRules.bounds(size: size, bubble: bubble, top: 50, bottom: 126))
        let edge = R30WindowRules.clamp(CGPoint(x: -10, y: 650), to: rect)
        XCTAssertEqual(edge.x, bubble.width / 2 + 10)
        XCTAssertEqual(edge.y + bubble.height / 2, size.height - 126 - 10)
        XCTAssertNil(R30WindowRules.bounds(size: size, bubble: bubble, top: 50, bottom: 290))
    }

    @MainActor func testReplaceRestoreAndDeleteWithoutCrossingSessions() {
        let registry = R30WindowRegistry.shared
        let a = SessionHandle(id: UUID().uuidString)
        let b = SessionHandle(id: UUID().uuidString)
        defer { registry.remove(sessionID: a.id); registry.remove(sessionID: b.id) }
        let source = R30WindowSource.image(URL(fileURLWithPath: "/fixture.png"))
        let first = R30WindowItem(owner: a, source: source)
        let replacement = R30WindowItem(owner: a, source: source)
        let second = R30WindowItem(owner: b, source: source)
        registry.park(first)
        registry.park(second)
        registry.park(replacement)
        XCTAssertTrue(first.closed)
        XCTAssertFalse(second.closed)
        XCTAssertTrue(replacement.minimized)
        registry.restore(replacement)
        XCTAssertFalse(replacement.minimized)
        registry.observe(replacement)
        registry.remove(sessionID: a.id)
        XCTAssertTrue(replacement.closed)
        XCTAssertFalse(second.closed)
        XCTAssertTrue(registry.windows.contains { $0 === second })
    }
}
