import XCTest
@testable import Minis

final class R30CallTests: XCTestCase {
    func testWaitStartsAfterFinalBufferIsAudible() {
        var clock = R30CallIdleClock(seconds: 120)
        clock.touch(10)
        let a = clock.scheduled()
        let b = clock.scheduled()
        clock.played(a, at: 80)
        XCTAssertEqual(clock.remaining(at: 190), 120)
        clock.played(b, at: 192)
        XCTAssertEqual(clock.remaining(at: 311.9), 0.1, accuracy: 0.001)
        XCTAssertEqual(clock.remaining(at: 312), 0)
    }

    func testInterruptedCallbackCannotFinishNewPlayback() {
        var clock = R30CallIdleClock(seconds: 60)
        let previous = clock.scheduled()
        clock.interrupt(at: 20)
        let current = clock.scheduled()
        clock.played(previous, at: 30)
        XCTAssertEqual(clock.remaining(at: 100), 60)
        clock.played(current, at: 110)
        clock.touch(150)
        XCTAssertEqual(clock.remaining(at: 209), 1)
        XCTAssertEqual(clock.remaining(at: 210), 0)
    }

    func testUnknownTimeoutUsesPreviousDefault() {
        XCTAssertEqual(R30CallIdleClock(seconds: -1).timeout, 120)
        XCTAssertEqual(R30CallIdleClock(seconds: 300).timeout, 300)
    }
}
