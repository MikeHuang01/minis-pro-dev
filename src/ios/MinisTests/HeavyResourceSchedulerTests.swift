import XCTest
@testable import Minis

final class HeavyResourceSchedulerTests: XCTestCase {
    func testBackpressureSlicesAndRetainsBytes() {
        let p = TerminalOutputBackpressure(highWatermark: 10, lowWatermark: 4, sliceBytes: 3)
        let input = Data([0, 1, 2, 3, 4, 5, 6])
        let (a, rest) = p.nextSlice(from: input)
        XCTAssertEqual(Array(a), [0, 1, 2])
        let (b, tail) = p.nextSlice(from: rest)
        XCTAssertEqual(Array(b), [3, 4, 5])
        XCTAssertEqual(Array(tail), [6])
        XCTAssertFalse(p.canAccept(bufferedBytes: 10))
        XCTAssertTrue(p.shouldResume(bufferedBytes: 4))
    }

    func testSchedulerReleasesLease() async {
        let scheduler = HeavyResourceScheduler()
        await scheduler.setLimit(1, for: .terminal)
        let first = await scheduler.acquire(.terminal)
        let secondTask = Task { await scheduler.acquire(.terminal) }
        try? await Task.sleep(nanoseconds: 20_000_000)
        XCTAssertFalse(secondTask.isCancelled)
        await scheduler.release(first)
        let second = await secondTask.value
        await scheduler.release(second)
    }
}
