import XCTest
@testable import Minis

/// R18.1 E4: per-job command task snapshots. Kept in the normal XCTest target
/// (which also picks up new files under MinisTests) and mirrored by the
/// executable standalone harness `Standalone/R181E3E4TaskSchedulerTests.swift`.
final class CommandTaskRegistryTests: XCTestCase {
    func testSiblingJobsStayIsolated() {
        let registry = CommandTaskRegistry(retentionLimit: 8)
        let a = registry.begin(jobId: "jobA", sessionId: "S1")
        let b = registry.begin(jobId: "jobB", sessionId: "S1")
        XCTAssertEqual(registry.recordSpawn(a, pid: 101), .accepted)
        XCTAssertEqual(registry.recordSpawn(b, pid: 202), .accepted)
        XCTAssertTrue(registry.finish(a, state: .completed, exitCode: 0))
        XCTAssertEqual(registry.snapshot(jobId: "jobA")?.state, .completed)
        XCTAssertEqual(registry.snapshot(jobId: "jobB")?.state, .running)
        XCTAssertEqual(registry.snapshot(jobId: "jobB")?.pid, 202)
        XCTAssertFalse(registry.finish(a, state: .failed), "duplicate finish must be ignored")
    }

    func testLateCallbacksFromOlderGenerationAreRejected() {
        let registry = CommandTaskRegistry(retentionLimit: 8)
        let oldB = registry.begin(jobId: "jobB", sessionId: "S1")
        XCTAssertEqual(registry.recordSpawn(oldB, pid: 202), .accepted)
        let newB = registry.begin(jobId: "jobB", sessionId: "S1")
        XCTAssertGreaterThan(newB.generation, oldB.generation)
        XCTAssertEqual(registry.snapshot(for: oldB)?.state, .cancelled)
        XCTAssertEqual(registry.recordSpawn(oldB, pid: 999), .ignored)
        XCTAssertFalse(registry.finish(oldB, state: .completed, exitCode: 1))
        XCTAssertEqual(registry.snapshot(for: newB)?.state, .running)
        XCTAssertEqual(registry.snapshot(for: newB)?.pid, 0)
        XCTAssertEqual(registry.recordSpawn(newB, pid: 303), .accepted)
    }

    func testStopTargetsOnlyTheJobsCurrentPID() {
        let registry = CommandTaskRegistry(retentionLimit: 8)
        let a = registry.begin(jobId: "jobA", sessionId: "S1")
        let b = registry.begin(jobId: "jobB", sessionId: "S1")
        XCTAssertEqual(registry.recordSpawn(a, pid: 101), .accepted)
        XCTAssertEqual(registry.recordSpawn(b, pid: 202), .accepted)
        XCTAssertEqual(registry.requestStop(jobId: "jobB"),
                       [CommandProcessTarget(jobId: "jobB", pid: 202)])
        XCTAssertEqual(registry.snapshot(jobId: "jobB")?.state, .cancelled)
        XCTAssertEqual(registry.snapshot(jobId: "jobA")?.state, .running)
        XCTAssertTrue(registry.requestStop(jobId: "jobB").isEmpty, "second stop is idempotent")
        XCTAssertFalse(registry.finish(b, state: .completed), "late finish after stop is ignored")
    }

    func testStopBeforeSpawnFlagsTheLatePIDForKill() {
        let registry = CommandTaskRegistry(retentionLimit: 8)
        let c = registry.begin(jobId: "jobC", sessionId: "S1")
        XCTAssertTrue(registry.requestStop(jobId: "jobC").isEmpty)
        XCTAssertEqual(registry.recordSpawn(c, pid: 404), .killImmediately)
        XCTAssertEqual(registry.snapshot(for: c)?.pid, 0)
        XCTAssertEqual(registry.snapshot(for: c)?.state, .cancelled)
    }

    func testSessionScopingAndBatchStop() {
        let registry = CommandTaskRegistry(retentionLimit: 8)
        let d = registry.begin(jobId: "jobD", sessionId: "S2")
        let e = registry.begin(jobId: "jobE", sessionId: "S1")
        XCTAssertEqual(registry.recordSpawn(d, pid: 505), .accepted)
        XCTAssertEqual(registry.recordSpawn(e, pid: 606), .accepted)
        XCTAssertEqual(registry.livePIDs(sessionId: "S2"), [505])
        XCTAssertEqual(registry.livePIDs(sessionId: "S1"), [606])
        XCTAssertEqual(registry.requestStopAll(sessionId: "S1"), 1)
        XCTAssertEqual(registry.snapshot(for: e)?.state, .cancelled)
        XCTAssertEqual(registry.snapshot(for: d)?.state, .running)
        XCTAssertEqual(registry.livePIDs(sessionId: "S2"), [505])
        XCTAssertTrue(registry.clearPID(d))
        XCTAssertEqual(registry.snapshot(for: d)?.state, .running)
        XCTAssertEqual(registry.snapshot(for: d)?.pid, 0)
    }

    func testRetentionKeepsRunningWork() {
        let registry = CommandTaskRegistry(retentionLimit: 3)
        let live = registry.begin(jobId: "live", sessionId: "S")
        XCTAssertEqual(registry.recordSpawn(live, pid: 808), .accepted)
        for i in 0..<6 {
            let k = registry.begin(jobId: "r\(i)", sessionId: "S")
            XCTAssertTrue(registry.finish(k, state: .completed, exitCode: 0))
        }
        let snapshots = registry.snapshots()
        XCTAssertLessThanOrEqual(snapshots.count, 4)
        XCTAssertTrue(snapshots.contains { $0.jobId == "live" && $0.state == .running && $0.pid == 808 })
    }

    func testSingleJobAbandonGraceAndHandlerIsolation() {
        let registry = CommandTaskRegistry(retentionLimit: 8)
        let t0 = Date(timeIntervalSince1970: 2_000)
        let calls = LockedCalls()
        let a = registry.begin(jobId: "A", sessionId: "S1", source: .device, at: t0)
        let b = registry.begin(jobId: "B", sessionId: "S2", source: .builtin, at: t0)
        registry.attachCancellation(a) { calls.add("A") }
        registry.attachCancellation(b) { calls.add("B") }

        XCTAssertTrue(registry.recordSpawn(a, pid: 101) == .accepted)
        XCTAssertTrue(registry.recordSpawn(b, pid: 202) == .accepted)
        XCTAssertEqual(registry.requestStop(jobId: "A", at: t0, grace: 3),
                       [CommandProcessTarget(jobId: "A", pid: 101, source: .device)])
        XCTAssertEqual(calls.values, ["A"])
        XCTAssertEqual(registry.snapshot(for: b)?.state, .running)
        XCTAssertEqual(registry.runtimeSnapshots(sessionId: "S1", at: t0).first?.state, "cancelled")
        XCTAssertEqual(registry.reclaimExpired(at: t0.addingTimeInterval(4)), 1)
        XCTAssertEqual(registry.snapshot(for: a)?.state, .abandoned)
        XCTAssertEqual(registry.snapshot(for: b)?.state, .running)
    }

    func testTimeoutReclaimAndLateCallbacksCannotReplaceNewGeneration() {
        let registry = CommandTaskRegistry(retentionLimit: 8)
        let t0 = Date(timeIntervalSince1970: 3_000)
        let old = registry.begin(jobId: "reused", sessionId: "S", timeout: 5, at: t0)
        XCTAssertTrue(registry.recordSpawn(old, pid: 303) == .accepted)
        XCTAssertEqual(registry.reclaimExpired(at: t0.addingTimeInterval(6)), 1)
        XCTAssertEqual(registry.snapshot(for: old)?.state, .timedOut)

        let current = registry.begin(jobId: "reused", sessionId: "S", at: t0.addingTimeInterval(7))
        XCTAssertFalse(registry.finish(old, state: .completed, exitCode: 0))
        XCTAssertEqual(registry.recordSpawn(old, pid: 999), .ignored)
        XCTAssertEqual(registry.snapshot(for: current)?.state, .running)
        XCTAssertEqual(registry.snapshot(for: current)?.pid, 0)
    }

    func testStopBeforeSpawnKeepsBackendCancellationChannel() {
        let registry = CommandTaskRegistry(retentionLimit: 4)
        let calls = LockedCalls()
        let key = registry.begin(jobId: "queued", sessionId: "S", source: .builtin)
        registry.attachCancellation(key) { calls.add("cancel") }
        XCTAssertTrue(registry.requestStop(jobId: "queued").isEmpty)
        XCTAssertEqual(calls.values, ["cancel"])
        XCTAssertEqual(registry.recordSpawn(key, pid: 404), .killImmediately)
    }

    private final class LockedCalls: @unchecked Sendable {
        private let lock = NSLock()
        private var storage: [String] = []
        func add(_ value: String) { lock.lock(); storage.append(value); lock.unlock() }
        var values: [String] { lock.lock(); defer { lock.unlock() }; return storage }
    }
}
