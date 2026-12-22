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

    // R18.1 E3: cancellation while waiting must resume the waiter with nil,
    // remove it from the queue, and never consume/lose a slot.
    func testCancelledWaiterReturnsNilWithoutConsumingSlot() async {
        let scheduler = HeavyResourceScheduler()
        await scheduler.setLimit(1, for: .fileDecode)
        let held = await scheduler.acquire(.fileDecode)
        let waiter = Task { await scheduler.acquire(.fileDecode) }
        try? await Task.sleep(nanoseconds: 30_000_000)
        waiter.cancel()
        let cancelledLease = await waiter.value
        XCTAssertNil(cancelledLease)
        try? await Task.sleep(nanoseconds: 30_000_000)
        var snapshot = await scheduler.snapshot()
        XCTAssertEqual(snapshot.waiting[.fileDecode] ?? 0, 0)
        XCTAssertEqual(snapshot.active[.fileDecode], 1)
        let next = Task { await scheduler.acquire(.fileDecode) }
        try? await Task.sleep(nanoseconds: 30_000_000)
        await scheduler.release(held)
        let nextLease = await next.value
        XCTAssertNotNil(nextLease)
        snapshot = await scheduler.snapshot()
        XCTAssertEqual(snapshot.active[.fileDecode], 1)
        await scheduler.release(nextLease)
        snapshot = await scheduler.snapshot()
        XCTAssertNil(snapshot.active[.fileDecode])
    }

    // R18.1 E3: releasing a copied lease twice must not drive `active` below
    // zero or free another holder's slot.
    func testReleaseIsIdempotent() async {
        let scheduler = HeavyResourceScheduler()
        await scheduler.setLimit(2, for: .fileDecode)
        let first = await scheduler.acquire(.fileDecode)
        let copy = first
        await scheduler.release(first)
        await scheduler.release(copy)
        await scheduler.release(copy)
        var snapshot = await scheduler.snapshot()
        XCTAssertNil(snapshot.active[.fileDecode])
        let a = await scheduler.acquire(.fileDecode)
        let b = await scheduler.acquire(.fileDecode)
        await scheduler.release(a)
        await scheduler.release(a)
        snapshot = await scheduler.snapshot()
        XCTAssertEqual(snapshot.active[.fileDecode], 1)
        let third = Task { await scheduler.acquire(.fileDecode) }
        try? await Task.sleep(nanoseconds: 30_000_000)
        snapshot = await scheduler.snapshot()
        XCTAssertEqual(snapshot.waiting[.fileDecode], 1)
        await scheduler.release(b)
        let c = await third.value
        XCTAssertNotNil(c)
        await scheduler.release(c)
        await scheduler.release(nil)
    }

    // R18.1 E3: paused keeps waiters queued and unpausing pumps them; a waiter
    // cancelled while paused is skipped.
    func testPauseKeepsWaitersAndUnpausePumps() async {
        let scheduler = HeavyResourceScheduler()
        await scheduler.setLimit(1, for: .terminal)
        await scheduler.setPaused(true)
        let waiter = Task { await scheduler.acquire(.terminal) }
        try? await Task.sleep(nanoseconds: 30_000_000)
        var snapshot = await scheduler.snapshot()
        XCTAssertTrue(snapshot.paused)
        XCTAssertEqual(snapshot.waiting[.terminal], 1)
        XCTAssertNil(snapshot.active[.terminal])
        await scheduler.setPaused(false)
        let lease = await waiter.value
        XCTAssertNotNil(lease)
        await scheduler.release(lease)
        snapshot = await scheduler.snapshot()
        XCTAssertNil(snapshot.active[.terminal])
    }

    // R18.1 E3: withLease must release on throw and on success, and a
    // cancelled caller must not run the operation.
    func testWithLeaseReleasesOnThrowAndCancellation() async {
        struct Boom: Error {}
        let scheduler = HeavyResourceScheduler()
        await scheduler.setLimit(1, for: .fileDecode)
        do {
            _ = try await scheduler.withLease(.fileDecode) { () async throws -> Int in throw Boom() }
            XCTFail("expected the operation error to be rethrown")
        } catch is Boom {
            // expected
        } catch {
            XCTFail("unexpected error: \(error)")
        }
        var snapshot = await scheduler.snapshot()
        XCTAssertNil(snapshot.active[.fileDecode])
        let value = try? await scheduler.withLease(.fileDecode) { 42 }
        XCTAssertEqual(value, 42)
        snapshot = await scheduler.snapshot()
        XCTAssertNil(snapshot.active[.fileDecode])
        let cancelled = Task { () -> String in
            while !Task.isCancelled { try? await Task.sleep(nanoseconds: 5_000_000) }
            do {
                _ = try await scheduler.withLease(.fileDecode) { 1 }
                return "ran"
            } catch is CancellationError {
                return "cancelled"
            } catch {
                return "other"
            }
        }
        cancelled.cancel()
        let outcome = await cancelled.value
        XCTAssertEqual(outcome, "cancelled")
        snapshot = await scheduler.snapshot()
        XCTAssertNil(snapshot.active[.fileDecode])
    }

}
