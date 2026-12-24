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

    func testTerminalStagingSpillsAndDrainsExactByteOrder() {
        let staging = TerminalOutputStagingBuffer(memoryLimit: 4, sliceBytes: 3)
        let input = Data((0..<37).map(UInt8.init))
        XCTAssertFalse(staging.append(input))
        XCTAssertEqual(staging.residentByteCount, 4)
        XCTAssertGreaterThan(staging.spilledByteCount, 0)
        var output = Data()
        while staging.bufferedByteCount > 0 {
            let slice = staging.nextSlice()
            XCTAssertFalse(slice.isEmpty)
            XCTAssertLessThanOrEqual(slice.count, 3)
            output.append(slice)
        }
        XCTAssertEqual(output, input)
        XCTAssertEqual(staging.spilledByteCount, 0)
    }

    func testTerminalStagingAppendsBehindExistingSpill() {
        let staging = TerminalOutputStagingBuffer(memoryLimit: 2, sliceBytes: 2)
        let first = Data([0x1b, 0x5b, 0x36, 0x6e]) // ESC[6n, keep control bytes opaque
        let second = Data([0xf0, 0x9f, 0x8c, 0x9f]) // UTF-8 emoji bytes
        XCTAssertFalse(staging.append(first))
        XCTAssertFalse(staging.append(second))
        var output = Data()
        while staging.bufferedByteCount > 0 { output.append(staging.nextSlice()) }
        XCTAssertEqual(output, first + second)
    }

    func testInsuranceNotificationJobMatchUsesBoundaryNotPrefix() {
        XCTAssertTrue(JobInsuranceNotification.belongsToJob("job-abc", jobId: "abc"))
        XCTAssertTrue(JobInsuranceNotification.belongsToJob("job-abc-123", jobId: "abc"))
        XCTAssertTrue(JobInsuranceNotification.belongsToJob("job-abc-manual-123", jobId: "abc"))
        // `job-abc-next-123` is a valid slot identifier for the job literally
        // named `abc-next` (the slot is the trailing 123). The boundary guard
        // is that the shorter job `abc` must not claim it; job names are
        // arbitrary strings, so syntax alone cannot distinguish a job named
        // `abc-next` from `abc` plus a non-slot suffix.
        XCTAssertTrue(JobInsuranceNotification.belongsToJob("job-abc-next-123", jobId: "abc-next"))
        XCTAssertFalse(JobInsuranceNotification.belongsToJob("job-abc-next-123", jobId: "abc"))
    }

    func testCheckpointEvictionSelectionUsesOldestTimestampAndStableTieBreak() {
        let values = [
            "z-new": "running|1|30",
            "b-old": "suspended|1|10",
            "a-old": "waiting|0|10",
            "invalid": "failed|1|bad"
        ]
        XCTAssertEqual(TaskCheckpointStore.oldestTaskID(in: values), "a-old")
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
        // Limit is 2 and only `b` is still held (a was released once and the
        // duplicate release must be a no-op), so `third` is admitted at once.
        XCTAssertEqual(snapshot.active[.fileDecode], 2)
        XCTAssertNil(snapshot.waiting[.fileDecode])
        let c = await third.value
        XCTAssertNotNil(c)
        await scheduler.release(b)
        snapshot = await scheduler.snapshot()
        XCTAssertEqual(snapshot.active[.fileDecode], 1, "releasing b must leave c's slot alone")
        await scheduler.release(c)
        snapshot = await scheduler.snapshot()
        XCTAssertNil(snapshot.active[.fileDecode])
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
