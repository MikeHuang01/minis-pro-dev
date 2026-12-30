#!/usr/bin/env swift
// [T-r18.1-e3e4] R18.1 E3/E4 executable harness.
//
// Foundation-only, standalone. Two halves:
//
//  1. Compiles the SHIPPING `HeavyResourceScheduler.swift` and
//     `CommandTaskRegistry.swift` as-is (no copy, no mock) together with the
//     embedded `main.swift` harness and executes it: cancellation while
//     waiting/before acquiring, pause/unpause, priority + FIFO, idempotent
//     release, withLease error/cancellation release, and per-job registry
//     isolation, stale-generation rejection, stop targeting, session scoping.
//  2. Source contracts for the real wiring sites (ThumbnailCache,
//     read_image, runRaw, single-tool stop, batch stop) and pbxproj
//     registration so none of them can silently drift.
//
// Not a compile check of the iOS app and not a device test.
// Run: swift R181E3E4TaskSchedulerTests.swift   (needs swiftc; macOS/Linux)

import Foundation

var failures = 0
func check(_ label: String, _ condition: Bool) {
    print(condition ? "  ✅ \(label)" : "  ❌ \(label)")
    if !condition { failures += 1 }
}

func source(_ relative: String) -> String {
    let root = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    return (try? String(contentsOf: root.appendingPathComponent(relative), encoding: .utf8)) ?? ""
}

func run(_ executable: String, _ arguments: [String]) -> (Int32, String) {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: executable)
    process.arguments = arguments
    let pipe = Pipe()
    process.standardOutput = pipe
    process.standardError = pipe
    do { try process.run() } catch { return (-1, "\(error)") }
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    return (process.terminationStatus, String(decoding: data, as: UTF8.self))
}

let schedulerSource = source("Agent/Jobs/HeavyResourceScheduler.swift")
let registrySource = source("Agent/Jobs/CommandTaskRegistry.swift")
let thumbnailSource = source("Shared/ThumbnailCache.swift")
let minisMediaSource = source("Views/Chat/MinisMediaViews.swift")
let imageAttachmentSource = source("Views/Chat/Markdown/Attachments/ImageAttachment.swift")
let videoAttachmentSource = source("Views/Chat/Markdown/Attachments/VideoAttachment.swift")
let fileToolsSource = source("Agent/Chat/AIChatViewModel+FileTools.swift")
let mediaHelperSource = source("Views/Chat/Markdown/Media/NativeMediaImageCache.swift")
let chatInputSource = source("Views/Chat/ChatInputBar.swift")
let toolLiveSheetSource = source("Views/Chat/ToolLiveSheet.swift")
let linkAndDropSource = source("Views/Chat/AIChatView/AIChatView+LinkAndDrop.swift")
let imagePreviewSource = source("Views/Chat/Media/ImagePreview.swift")
let videoPlayerSource = source("Views/Chat/Media/VideoPlayer.swift")
let helperBlockSource = source("Views/Chat/HelperBlockView.swift")
let artifactsSource = source("Views/ContentView/ArtifactsGallery.swift")
let markdownRendererSource = source("Views/Chat/Markdown/Rendering/MarkdownNSRenderer.swift")
let attachmentViewsSource = source("Views/Chat/Markdown/TextKit/SelectableMarkdownTextView+AttachmentViews.swift")
let markdownRenderSource = source("Views/Chat/MarkdownRenderView.swift")
let concurrentToolsSource = source("Agent/Chat/AIChatViewModel+ConcurrentTools.swift")
let ishCommandSource = source("Agent/Chat/AIChatViewModel+ISHCommand.swift")
let coordinatorSource = source("Agent/ISH/ISHExecutionCoordinator.swift")
let agentJobsSource = source("Agent/Jobs/AgentJobRegistry.swift")
let toolSheetSource = source("Views/Chat/AgentCallbackCellView.swift")
let openAISource = source("Providers/OpenAI/OpenAIProvider.swift")
let anthropicAgentSource = source("Providers/Anthropic/AnthropicAgentProvider.swift")
let geminiSource = source("Providers/Gemini/GeminiProvider.swift")
let antigravitySource = source("Providers/Antigravity/AntigravityProvider.swift")
let backgroundTaskSource = source("Agent/Chat/AIChatViewModel+BackgroundTask.swift")
let agentLoopSource = source("Agent/Chat/AIChatViewModel+AgentLoop.swift")
let pbxprojSource = source("Minis.xcodeproj/project.pbxproj")
let terminalViewSource = source("Views/Rootfs/ISHTerminalView.swift")

if schedulerSource.isEmpty || registrySource.isEmpty {
    print("❌ cannot read shipping scheduler/registry sources"); exit(1)
}

// ---------------------------------------------------------------------------
// Harness: shipping actor + shipping registry, compiled and executed.
// ---------------------------------------------------------------------------

let harness = #"""
import Foundation

var fails = 0
func expect(_ label: String, _ condition: Bool) {
    print(condition ? "RESULT pass \(label)" : "RESULT fail \(label)")
    if !condition { fails += 1 }
}
func sleepMs(_ ms: UInt64) async { try? await Task.sleep(nanoseconds: ms * 1_000_000) }
struct Boom: Error {}

// 1. Quota: one lease active, the next waits for release.
do {
    let s = HeavyResourceScheduler()
    await s.setLimit(1, for: .terminal)
    let first = await s.acquire(.terminal)
    expect("first lease granted", first != nil)
    var snap = await s.snapshot()
    expect("one active terminal lease", snap.active[.terminal] == 1 && snap.waiting[.terminal] == nil)
    let waiter = Task { await s.acquire(.terminal) }
    await sleepMs(40)
    snap = await s.snapshot()
    expect("second requester waits (not granted, not cancelled)", snap.active[.terminal] == 1 && snap.waiting[.terminal] == 1)
    await s.release(first)
    let second = await waiter.value
    expect("release wakes the waiter", second != nil)
    await s.release(second)
    snap = await s.snapshot()
    expect("idle again", snap.active[.terminal] == nil && snap.waiting[.terminal] == nil)
}

// 2. Cancellation while waiting: waiter removed, slot never consumed/lost.
do {
    let s = HeavyResourceScheduler()
    await s.setLimit(1, for: .fileDecode)
    let held = await s.acquire(.fileDecode)
    let cancelled = Task { await s.acquire(.fileDecode) }
    await sleepMs(40)
    cancelled.cancel()
    let cancelledLease = await cancelled.value
    expect("cancelled waiter returns nil", cancelledLease == nil)
    await sleepMs(40)
    var snap = await s.snapshot()
    expect("cancelled waiter removed from queue", snap.waiting[.fileDecode] == nil && snap.active[.fileDecode] == 1)
    let next = Task { await s.acquire(.fileDecode) }
    await sleepMs(40)
    await s.release(held)
    let nextLease = await next.value
    expect("slot is not lost after cancellation", nextLease != nil)
    snap = await s.snapshot()
    expect("only one active after the next grant", snap.active[.fileDecode] == 1)
    await s.release(nextLease)
    snap = await s.snapshot()
    expect("cancelled waiter never received a lease to release", snap.active[.fileDecode] == nil)
}

// 3. Cancelled before acquire: nil immediately, nothing enqueued/active.
do {
    let s = HeavyResourceScheduler()
    let task = Task { () -> HeavyResourceScheduler.Lease? in
        while !Task.isCancelled { await sleepMs(5) }
        return await s.acquire(.network)
    }
    task.cancel()
    let lease = await task.value
    expect("cancelled-before-acquire returns nil", lease == nil)
    let snap = await s.snapshot()
    expect("nothing enqueued or active", snap.active[.network] == nil && snap.waiting[.network] == nil)
}

// 4. Pause blocks grants; unpause pumps every queued waiter; cancelled while
//    paused is skipped and does not consume the slot.
do {
    let s = HeavyResourceScheduler()
    await s.setLimit(1, for: .terminal)
    await s.setPaused(true)
    let waiter = Task { await s.acquire(.terminal) }
    await sleepMs(40)
    var snap = await s.snapshot()
    expect("paused: requester waits, nothing granted", snap.paused && snap.waiting[.terminal] == 1 && snap.active[.terminal] == nil)
    await s.setPaused(false)
    let lease = await waiter.value
    expect("unpause pumps the queued waiter", lease != nil)
    await s.release(lease)
    snap = await s.snapshot()
    expect("idle after paused grant released", snap.active[.terminal] == nil)

    await s.setPaused(true)
    let first = Task { await s.acquire(.terminal) }
    let second = Task { await s.acquire(.terminal) }
    await sleepMs(40)
    first.cancel()
    let firstLease = await first.value
    expect("waiter cancelled while paused returns nil", firstLease == nil)
    await s.setPaused(false)
    let secondLease = await second.value
    expect("next waiter is granted after unpause", secondLease != nil)
    snap = await s.snapshot()
    expect("cancelled-while-paused waiter consumed no slot", snap.active[.terminal] == 1 && snap.waiting[.terminal] == nil)
    await s.release(secondLease)
}

// 5. release is idempotent and cannot free another holder's slot.
do {
    let s = HeavyResourceScheduler()
    await s.setLimit(2, for: .fileDecode)
    let a = await s.acquire(.fileDecode)
    let aCopy = a
    await s.release(a)
    await s.release(aCopy)
    await s.release(aCopy)
    var snap = await s.snapshot()
    expect("double release never drives active below zero", snap.active[.fileDecode] == nil)
    let x = await s.acquire(.fileDecode)
    let y = await s.acquire(.fileDecode)
    await s.release(x)
    await s.release(x)
    snap = await s.snapshot()
    expect("duplicate release leaves the other holder's slot active", snap.active[.fileDecode] == 1 && snap.waiting[.fileDecode] == nil)
    let third = Task { await s.acquire(.fileDecode) }
    await sleepMs(40)
    snap = await s.snapshot()
    // The one legitimate release freed exactly one slot, so the waiter is
    // granted and the two active holders are y plus the waiter. A duplicate
    // release must not have opened a third slot.
    expect("one released slot is reused without freeing y's slot", snap.active[.fileDecode] == 2 && snap.waiting[.fileDecode] == nil)
    await s.release(y)
    let z = await third.value
    expect("waiter received a real lease", z != nil)
    await s.release(z)
    snap = await s.snapshot()
    expect("both real releases return the resource to idle", snap.active[.fileDecode] == nil)
    await s.release(nil)
    // A lease from a different scheduler is not honoured by this one.
    let other = HeavyResourceScheduler()
    let foreign = await other.acquire(.fileDecode)
    let stillHeld = await s.acquire(.fileDecode)
    await s.release(foreign)
    snap = await s.snapshot()
    expect("foreign lease release is a no-op here", snap.active[.fileDecode] == 1)
    await s.release(stillHeld)
    await other.release(foreign)
}

// 6. Priority + FIFO tie-break.
actor OrderLog {
    private var items: [String] = []
    func add(_ value: String) { items.append(value) }
    func all() -> [String] { items }
}
do {
    let s = HeavyResourceScheduler()
    await s.setLimit(1, for: .network)
    let hold = await s.acquire(.network)
    let log = OrderLog()
    let low = Task {
        if let lease = await s.acquire(.network, priority: 0) {
            await log.add("low-old")
            await s.release(lease)
        }
    }
    await sleepMs(40)
    let high = Task {
        if let lease = await s.acquire(.network, priority: 5) {
            await log.add("high")
            await s.release(lease)
        }
    }
    await sleepMs(40)
    let low2 = Task {
        if let lease = await s.acquire(.network, priority: 0) {
            await log.add("low-new")
            await s.release(lease)
        }
    }
    await sleepMs(40)
    await s.release(hold)
    var order: [String] = []
    for _ in 0..<200 {
        order = await log.all()
        if order.count == 3 { break }
        await sleepMs(10)
    }
    expect("priority first, then FIFO among equal priority", order == ["high", "low-old", "low-new"])
    _ = await low.value
    _ = await high.value
    _ = await low2.value
}

// 7. withLease: releases on throw, on success, and skips operation when the
//    task is cancelled before a lease is granted.
do {
    let s = HeavyResourceScheduler()
    await s.setLimit(1, for: .fileDecode)
    var caughtBoom = false
    do {
        _ = try await s.withLease(.fileDecode) { () async throws -> Int in throw Boom() }
    } catch is Boom {
        caughtBoom = true
    } catch {
        caughtBoom = false
    }
    expect("withLease rethrows the operation error", caughtBoom)
    var snap = await s.snapshot()
    expect("lease released after throwing operation", snap.active[.fileDecode] == nil)
    let value = try? await s.withLease(.fileDecode) { 42 }
    expect("withLease returns the operation value", value == 42)
    snap = await s.snapshot()
    expect("lease released after success", snap.active[.fileDecode] == nil)
    let cancelledTask = Task { () -> String in
        while !Task.isCancelled { await sleepMs(5) }
        do {
            _ = try await s.withLease(.fileDecode) { 1 }
            return "ran"
        } catch is CancellationError {
            return "cancelled"
        } catch {
            return "other"
        }
    }
    cancelledTask.cancel()
    let outcome = await cancelledTask.value
    expect("withLease throws CancellationError without running the operation", outcome == "cancelled")
    snap = await s.snapshot()
    expect("no slot consumed by the cancelled withLease", snap.active[.fileDecode] == nil)
}

// 8. CommandTaskRegistry: per-job isolation, PID ownership, late callbacks.
// 7b. [R19.5 E4] TerminalOutputStagingBuffer: serial background I/O, hard
//     disk cap, drop-oldest marking, exact byte order across slices.
do {
    let staging = TerminalOutputStagingBuffer(memoryLimit: 4, sliceBytes: 3, diskLimit: 64)
    let input = Data((0..<37).map(UInt8.init))
    expect("terminal staging accepts append without fallback", staging.append(input) == false)
    expect("terminal front memory respects its cap", staging.residentByteCount == 4)
    expect("terminal spooled byte count is reported immediately", staging.spilledByteCount > 0)
    var output = Data()
    let deadline = Date().addingTimeInterval(3)
    while staging.bufferedByteCount > 0 && Date() < deadline {
        let slice = staging.nextReadySlice()
        if slice.isEmpty { await sleepMs(1); continue }
        expect("terminal slice size is bounded", slice.count <= 3)
        output.append(slice)
    }
    expect("terminal staging preserves exact byte order", output == input && staging.droppedByteCount == 0)
    expect("terminal staging reports no I/O failure on normal drain",
           !staging.didLastReadFail && !staging.didLastWriteFail)

    let flood = TerminalOutputStagingBuffer(memoryLimit: 2, sliceBytes: 4, diskLimit: 16)
    let floodInput = Data((0..<40).map(UInt8.init))
    expect("flood append enters normal staging", flood.append(floodInput) == false)
    expect("flood drops oldest spooled bytes and marks it",
           flood.didDropOutput && flood.droppedByteCount == 22)
    expect("flood bounds staged backlog to memory + diskLimit", flood.bufferedByteCount <= 18)
    var kept = Data()
    let floodDeadline = Date().addingTimeInterval(3)
    while flood.bufferedByteCount > 0 && Date() < floodDeadline {
        let slice = flood.nextReadySlice()
        if slice.isEmpty { await sleepMs(1); continue }
        kept.append(slice)
    }
    expect("flood retains front memory then newest spooled tail",
           kept == Data(floodInput.prefix(2)) + Data(floodInput.dropFirst(24)))

    let emoji = TerminalOutputStagingBuffer(memoryLimit: 2, sliceBytes: 2, diskLimit: 64)
    let controls = Data([0x1b, 0x5b, 0x36, 0x6e]) + Data("🌊🐋".utf8)
    expect("ANSI + emoji append enters normal staging", emoji.append(controls) == false)
    var emojiOut = Data()
    let emojiDeadline = Date().addingTimeInterval(3)
    while emoji.bufferedByteCount > 0 && Date() < emojiDeadline {
        let slice = emoji.nextReadySlice()
        if slice.isEmpty { await sleepMs(1); continue }
        emojiOut.append(slice)
    }
    expect("ANSI + emoji bytes survive slicing unchanged", emojiOut == controls)

    expect("main-thread appendWithBackpressure never blocks",
           flood.appendWithBackpressure(Data([1, 2]), timeout: 0.01))
    let legacy = TerminalOutputStagingBuffer(memoryLimit: 2, sliceBytes: 2, diskLimit: 64)
    _ = legacy.append(Data([9, 8, 7, 6, 5, 4]))
    var legacyOut = Data()
    while legacy.bufferedByteCount > 0 {
        let slice = legacy.nextSlice()
        if slice.isEmpty { break }
        legacyOut.append(slice)
    }
    expect("legacy blocking nextSlice drains exact content",
           legacyOut == Data([9, 8, 7, 6, 5, 4]))
}

// 8. CommandTaskRegistry: per-job isolation, PID ownership, late callbacks.
do {
    let r = CommandTaskRegistry(retentionLimit: 8)
    let t0 = Date(timeIntervalSince1970: 1000)
    let a = r.begin(jobId: "jobA", sessionId: "S1", at: t0)
    let b = r.begin(jobId: "jobB", sessionId: "S1", at: t0.addingTimeInterval(1))
    expect("two jobs coexist in one session", r.activeSnapshots(sessionId: "S1").count == 2)
    expect("spawn A accepted", r.recordSpawn(a, pid: 101) == .accepted)
    expect("spawn B accepted", r.recordSpawn(b, pid: 202) == .accepted)
    expect("livePIDs lists both jobs", r.livePIDs(sessionId: "S1") == [101, 202])
    expect("latestActive projects the newest running job", r.latestActive(sessionId: "S1")?.pid == 202)
    expect("finish A accepted", r.finish(a, state: .completed, exitCode: 0, at: t0.addingTimeInterval(2)))
    let sa = r.snapshot(for: a)
    let sb = r.snapshot(for: b)
    expect("A completed; B still running with its own PID", sa?.state == .completed && sa?.pid == 101 && sb?.state == .running && sb?.pid == 202)
    expect("another job's finish does not touch B", r.snapshot(jobId: "jobB")?.state == .running)
    expect("late duplicate finish for A ignored", r.finish(a, state: .failed, at: t0.addingTimeInterval(3)) == false)
    expect("A stays completed", r.snapshot(for: a)?.state == .completed)
    expect("livePIDs now only B", r.livePIDs(sessionId: "S1") == [202])

    // A late generation-B run: old key callbacks must be rejected.
    let bOld = b
    let bNew = r.begin(jobId: "jobB", sessionId: "S1", at: t0.addingTimeInterval(4))
    expect("new generation supersedes the old one", bNew.generation == bOld.generation + 1)
    expect("old B entry closed as cancelled", r.snapshot(for: bOld)?.state == .cancelled)
    expect("stale spawn ignored (no kill decision)", r.recordSpawn(bOld, pid: 999) == .ignored)
    expect("stale finish ignored", r.finish(bOld, state: .completed, exitCode: 1) == false)
    expect("current B untouched by stale callbacks", r.snapshot(for: bNew)?.state == .running && r.snapshot(for: bNew)?.pid == 0)
    expect("current-generation spawn accepted", r.recordSpawn(bNew, pid: 303) == .accepted)

    // Stop targets only this job's PID.
    let targets = r.requestStop(jobId: "jobB", at: t0.addingTimeInterval(5))
    expect("requestStop returns only B's live PID", targets == [CommandProcessTarget(jobId: "jobB", pid: 303)])
    expect("B is cancelled", r.snapshot(jobId: "jobB")?.state == .cancelled)
    expect("late finish after stop ignored", r.finish(bNew, state: .completed, exitCode: 0) == false)
    expect("no other job was touched", r.snapshot(for: a)?.state == .completed)
    expect("stop is idempotent (second request empty)", r.requestStop(jobId: "jobB").isEmpty)

    // Stop before spawn: the late PID is not adopted and is flagged for kill.
    let c = r.begin(jobId: "jobC", sessionId: "S1", at: t0.addingTimeInterval(6))
    expect("stop before spawn returns no PID", r.requestStop(jobId: "jobC").isEmpty)
    expect("spawn after stop is killImmediately", r.recordSpawn(c, pid: 404) == .killImmediately)
    expect("cancelled C adopts no PID", r.snapshot(for: c)?.pid == 0 && r.snapshot(for: c)?.state == .cancelled)
    expect("repeat spawn-after-stop is also killImmediately (PID never adopted)", r.recordSpawn(c, pid: 404) == .killImmediately)

    // Session scoping: sibling workspaces/agents are separate.
    let d = r.begin(jobId: "jobD", sessionId: "S2", at: t0.addingTimeInterval(7))
    expect("spawn D accepted", r.recordSpawn(d, pid: 505) == .accepted)
    expect("livePIDs respects the issuing session", r.livePIDs(sessionId: "S2") == [505] && r.livePIDs(sessionId: "S1").isEmpty)
    let e = r.begin(jobId: "jobE", sessionId: "S1", at: t0.addingTimeInterval(8))
    expect("spawn E accepted", r.recordSpawn(e, pid: 606) == .accepted)
    let stopped = r.requestStopAll(sessionId: "S1")
    expect("requestStopAll only touches its session", stopped == 1 && r.snapshot(for: e)?.state == .cancelled && r.snapshot(for: d)?.state == .running)
    expect("other session's live PID survives", r.livePIDs(sessionId: "S2") == [505])

    // clearPID (timeout / abandon reported pid 0) keeps the task running.
    expect("clearPID drops the live PID", r.clearPID(d) == true)
    expect("task still running after clearPID", r.snapshot(for: d)?.state == .running && r.snapshot(for: d)?.pid == 0)
    expect("clearPID again is a no-op", r.clearPID(d) == false)

    // ownsPID lets the legacy slot clear only PIDs this registry reported.
    let f = r.begin(jobId: "jobF", sessionId: "S1")
    expect("spawn F accepted", r.recordSpawn(f, pid: 707) == .accepted)
    _ = r.finish(f, state: .completed, exitCode: 3)
    expect("finished snapshot keeps exit code", r.snapshot(for: f)?.exitCode == 3)
    expect("ownsPID remembers a finished PID for its own session only", r.ownsPID(707, sessionId: "S1") && !r.ownsPID(707, sessionId: "S2"))
    expect("ownsPID rejects unknown PIDs", !r.ownsPID(9999, sessionId: "S1"))

    // Zero / negative PIDs are never adopted.
    let g = r.begin(jobId: "jobG", sessionId: "S1")
    expect("pid 0 ignored", r.recordSpawn(g, pid: 0) == .ignored && r.snapshot(for: g)?.pid == 0)
    _ = r.finish(g, state: .failed)
    expect("unknown key ignored", r.finish(CommandTaskKey(jobId: "nope", generation: 1), state: .completed) == false)

    // Retention bounds terminal history but never evicts running work.
    let rr = CommandTaskRegistry(retentionLimit: 3)
    let live = rr.begin(jobId: "live", sessionId: "S")
    _ = rr.recordSpawn(live, pid: 808)
    for i in 0..<6 {
        let k = rr.begin(jobId: "r\(i)", sessionId: "S")
        _ = rr.finish(k, state: .completed, exitCode: 0)
    }
    let snaps = rr.snapshots()
    expect("terminal history bounded by retention limit", snaps.count <= 4 && snaps.filter { $0.state == .completed }.count <= 3)
    expect("running task is never pruned", snaps.contains { $0.jobId == "live" && $0.state == .running && $0.pid == 808 })
}

// 9. Single-job grace, timeout reclamation and cancellation-handler isolation.
do {
    final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var value = 0
        func increment() { lock.lock(); value += 1; lock.unlock() }
        var count: Int { lock.lock(); defer { lock.unlock() }; return value }
    }
    let r = CommandTaskRegistry(retentionLimit: 8)
    let t0 = Date(timeIntervalSince1970: 2000)
    let aStops = Counter()
    let bStops = Counter()
    let a = r.begin(jobId: "cancel-A", sessionId: "A", source: .device, at: t0)
    let b = r.begin(jobId: "cancel-B", sessionId: "B", source: .builtin, at: t0)
    r.attachCancellation(a) { aStops.increment() }
    r.attachCancellation(b) { bStops.increment() }
    _ = r.requestStop(jobId: "cancel-A", at: t0, grace: 3)
    expect("only A cancellation handler runs", aStops.count == 1 && bStops.count == 0)
    expect("stopping snapshot exposes job/source/state", r.runtimeSnapshots(sessionId: "A", at: t0).first?.state == "cancelled")
    expect("grace reclaim marks only stopped A abandoned", r.reclaimExpired(at: t0.addingTimeInterval(4)) == 1
           && r.snapshot(for: a)?.state == .abandoned && r.snapshot(for: b)?.state == .running)
    let timed = r.begin(jobId: "timeout", sessionId: "A", timeout: 5, at: t0)
    expect("timeout reclaim closes an expired running entry", r.reclaimExpired(at: t0.addingTimeInterval(6)) == 1
           && r.snapshot(for: timed)?.state == .timedOut)
}

print(fails == 0 ? "HARNESS_OK" : "HARNESS_FAILURES=\(fails)")
exit(fails == 0 ? 0 : 1)
"""#

let temporary = FileManager.default.temporaryDirectory
    .appendingPathComponent("r181-e3e4-\(UUID().uuidString)")
try FileManager.default.createDirectory(at: temporary, withIntermediateDirectories: true)
defer { try? FileManager.default.removeItem(at: temporary) }

let schedulerURL = temporary.appendingPathComponent("HeavyResourceScheduler.swift")
let registryURL = temporary.appendingPathComponent("CommandTaskRegistry.swift")
let mainURL = temporary.appendingPathComponent("main.swift")
let binaryURL = temporary.appendingPathComponent("harness")
try schedulerSource.write(to: schedulerURL, atomically: true, encoding: .utf8)
try registrySource.write(to: registryURL, atomically: true, encoding: .utf8)
try harness.write(to: mainURL, atomically: true, encoding: .utf8)

print("1. HeavyResourceScheduler + CommandTaskRegistry — shipping code, executed")
let compile = run("/usr/bin/xcrun", ["swiftc", "-suppress-warnings",
                                     schedulerURL.path, registryURL.path, mainURL.path,
                                     "-o", binaryURL.path])
if compile.0 != 0 {
    print("❌ harness compile failed\n\(compile.1)")
    failures += 1
} else {
    let execution = run(binaryURL.path, [])
    var ok = execution.0 == 0
    for line in execution.1.split(separator: "\n") {
        if line.hasPrefix("RESULT pass ") {
            check("harness: \(line.dropFirst(12))", true)
        } else if line.hasPrefix("RESULT fail ") {
            check("harness: \(line.dropFirst(12))", false)
            ok = false
        } else if line.hasPrefix("HARNESS_FAILURES") || line.hasPrefix("error:") || line.hasPrefix("Fatal") {
            print("  ℹ️ \(line)")
        }
    }
    if !ok { print("  ❌ harness exited \(execution.0)\n\(execution.1)") }
}

// ---------------------------------------------------------------------------
// 2. Wiring and registration contracts.
// ---------------------------------------------------------------------------

print("\n2. E3 real wiring sites")
check("ThumbnailCache gates decode with the shared fileDecode lease",
      thumbnailSource.contains("HeavyResourceScheduler.shared.withLease(.fileDecode)")
      && thumbnailSource.contains("self.finishDecode(path: path, key: key")
      && thumbnailSource.contains("operation.addExecutionBlock"))
check("read_image runs read+decode+gate off-main under the fileDecode lease",
      concurrentToolsSource.contains("HeavyResourceScheduler.shared.withLease(.fileDecode) {\n                    Self.loadReadImageInference(at: resolvedURL)")
      && concurrentToolsSource.contains("nonisolated static func loadReadImageInference(at fileURL: URL)")
      && concurrentToolsSource.contains("static func readImageInference(fileData: Data, image uiImage: UIImage)"))
check("read_image no longer reads/decodes on the main actor before the lease",
      !concurrentToolsSource.contains("let dataOK = (try? Data(contentsOf: resolvedURL)) != nil")
      && !concurrentToolsSource.contains("let uiOK = (try? Data(contentsOf: resolvedURL)).flatMap"))
check("thumbnail decode lease is limited to the synchronous decode (no await inside)",
      !thumbnailSource.contains("withLease(.fileDecode) {\n                    await"))
check("real chat image/video/tile paths decode through ThumbnailCache (not an orphan component)",
      imageAttachmentSource.contains("ThumbnailCache.shared.loadThumbnail(")
      && imageAttachmentSource.contains("ThumbnailCache.shared.loadRemoteThumbnail(")
      && imageAttachmentSource.contains("displayTargetPixels(forFileAt: fileURL, screenScale: screenScale)")
      && videoAttachmentSource.contains("ThumbnailCache.shared.loadThumbnail(")
      && videoAttachmentSource.contains("ThumbnailCache.shared.loadRemoteThumbnail(")
      && !videoAttachmentSource.contains("AVAssetImageGenerator(asset: asset)")
      && minisMediaSource.contains("loadSharedThumbnail(")
      && mediaHelperSource.contains("func loadSharedThumbnail(for url: URL, maxSize: CGFloat = 400) async -> UIImage?")
      && mediaHelperSource.contains("func loadSharedImage(source: String, maxSize: CGFloat = 2048) async -> UIImage?"))
check("remaining chat media consumers use the shared helpers (no direct image decode)",
      chatInputSource.contains("loadSharedThumbnail(for: url, maxSize: 256)")
      && chatInputSource.contains("loadSharedImage(source: meta.minisURL, maxSize: 2048)")
      && toolLiveSheetSource.contains("loadSharedThumbnail(for: url, maxSize: 200)")
      && toolLiveSheetSource.contains("loadSharedFullImage(for: URL(fileURLWithPath: path))")
      && !toolLiveSheetSource.contains("UIImage(contentsOfFile: ")
      && linkAndDropSource.contains("loadSharedImage(source: canonical, maxSize: 2048)")
      && imagePreviewSource.contains("loadSharedFullImage(for: url)")
      && videoPlayerSource.contains("loadSharedThumbnail(for: fileURL, maxSize: 400)")
      && helperBlockSource.contains("loadSharedFullImage(for: URL(fileURLWithPath: path))")
      && artifactsSource.contains("loadSharedThumbnail(for: url, maxSize: 400)"))
check("remote images download/decode under network + fileDecode leases and revalidate same-URL updates",
      thumbnailSource.contains("HeavyResourceScheduler.shared.withLease(.network)")
      && thumbnailSource.contains("URLSession.shared.data(for: request)")
      && thumbnailSource.contains("Self.downsample(data: data, maxPixelSize: target)")
      && thumbnailSource.contains("If-None-Match")
      && thumbnailSource.contains("If-Modified-Since")
      && thumbnailSource.contains("func noteRemoteResourceChanged(at url: URL)"))
check("video poster overwrite invalidates and rebuilds the cached attachment view",
      videoAttachmentSource.contains("func invalidateThumbnail()")
      && videoAttachmentSource.contains("var needsViewRebuild: Bool = false")
      && markdownRendererSource.contains("cached.invalidateThumbnail()")
      && attachmentViewsSource.contains("videoAttach.needsViewRebuild")
      && markdownRenderSource.contains("videoAttach.needsViewRebuild"))
check("ThumbnailCache keys requests by caller fingerprint and app-side write generation",
      thumbnailSource.contains("fingerprint: String?, maxSize: CGFloat = 400")
      && thumbnailSource.contains("let key = cacheKey(path: path, maxSize: maxSize, fingerprint: fingerprint)")
      && thumbnailSource.contains("func writeGeneration(for path: String) -> UInt64")
      && minisMediaSource.contains("ThumbnailCache.shared.writeGeneration(for: path)"))
check("file_write / file_edit success invalidate thumbnails for the resolved host path",
      fileToolsSource.components(separatedBy: "ThumbnailCache.shared.noteFileRewritten(at: hostURL.path)").count - 1 == 2
      && fileToolsSource.components(separatedBy: "MinisMediaCache.shared.invalidateFingerprint(for: hostURL.path)").count - 1 == 2)
check("LLM streaming/HTTP establishment uses the shared network lease",
      openAISource.contains("HeavyResourceScheduler.shared.withLease(.network)")
      && anthropicAgentSource.contains("HeavyResourceScheduler.shared.withLease(.network)")
      && geminiSource.contains("HeavyResourceScheduler.shared.withLease(.network)")
      && antigravitySource.contains("HeavyResourceScheduler.shared.withLease(.network)"))
check("shell execution uses terminal lease after tool permission/delay paths",
      ishCommandSource.contains("HeavyResourceScheduler.shared.withLease(.terminal)")
      && ishCommandSource.contains("executeCommandHoldingTerminalLease"))

print("\n3. E4 per-job state wiring")
check("shell tool publishes its block-scoped job id, not the reusable provider id",
      concurrentToolsSource.contains("ShellToolTaskContext.$jobId.withValue(tu.jobID)")
      && !concurrentToolsSource.contains("ShellToolTaskContext.$jobId.withValue(tu.id)")
      && concurrentToolsSource.contains("try await executeCommand(command, timeout: timeout, lineCallback:"))
check("runRaw begins a registry entry under the VM's own session id",
      ishCommandSource.contains("jobId: commandJobId, sessionId: self.sessionId, source: .ish")
      && ishCommandSource.contains("timeout: effectiveTimeout"))
check("pidCallback records spawn per job and kills a spawn-after-stop PID only",
      ishCommandSource.contains("var disposition = CommandTaskRegistry.shared.recordSpawn(taskKey, pid: pid)")
      && ishCommandSource.contains("if disposition == .accepted, Task.isCancelled {")
      && ishCommandSource.contains("if disposition == .killImmediately {")
      && ishCommandSource.contains("ISHExecutionCoordinator.cancelExecution(executionId)")
      && !ishCommandSource.contains("ISHShellExecutor.killProcessGroup(pid)"))
check("runRaw finishes only its own entry on both success and throw",
      ishCommandSource.contains("CommandTaskRegistry.shared.finish(taskKey, state: .timedOut, exitCode: result.exitCode)")
      && ishCommandSource.contains("CommandTaskRegistry.shared.markAbandoned(taskKey)")
      && ishCommandSource.contains("CommandTaskRegistry.shared.finish(taskKey, state: cancelled ? .cancelled : .failed)"))
check("legacy runningCommandPid slot is projected from per-job live snapshots",
      concurrentToolsSource.contains("CommandTaskRegistry.shared.livePIDs(sessionId: sessionId)")
      && concurrentToolsSource.contains("func syncRunningCommandSlot()")
      && ishCommandSource.contains("self?.syncRunningCommandSlot()"))
check("single-tool stop cancels the task and signals only that job's PID",
      agentLoopSource.contains("let jobID = tu.jobID")
      && agentLoopSource.contains("_ = AIChatViewModel.stopShellJob(jobID)")
      && concurrentToolsSource.contains("nonisolated static func stopShellJob(_ jobId: String) -> Int")
      && concurrentToolsSource.contains("let targets = CommandTaskRegistry.shared.requestStop(jobId: jobId)"))
check("single-job stop arms coordinator grace and abandon by jobId",
      coordinatorSource.contains("func armAbandon(jobId: String")
      && coordinatorSource.contains("jobId: String? = nil")
      && concurrentToolsSource.contains("ISHExecutionCoordinator.armAbandon(jobId: jobId, after: 0)")
      && !concurrentToolsSource.contains("ISHShellExecutor.killProcessGroup(target.pid)"))
check("batch stop still clears the legacy slot and closes registry entries for this VM",
      backgroundTaskSource.contains("CommandTaskRegistry.shared.requestStopAll(sessionId: sessionId)")
      && backgroundTaskSource.contains("runningCommandPids.removeAll()")
      && backgroundTaskSource.contains("ISHExecutionCoordinator.stopAllNonisolated(sessionId: sid, ownerId: sessionId)"))
check("legacy guarded batch-stop predicates kept verbatim",
      backgroundTaskSource.contains("guard !runningCommandPids.isEmpty || shellRunning || toolDelayWaitActive || browserLoading else {")
      && backgroundTaskSource.contains("if !runningCommandPids.isEmpty || shellRunning {"))
check("device/builtin/probe shell paths report registry PIDs and cancellation handles",
      ishCommandSource.contains("onSpawn: box.spawned")
      && ishCommandSource.contains("CommandTaskRegistry.shared.attachCancellation(key) { handle.cancel() }")
      && ishCommandSource.contains("source: .probe"))
check("AgentJobRegistry links run sessions and provides read-only snapshots",
      agentJobsSource.contains("CommandTaskRegistry.shared.linkAgentJob(jobId: jobId, runSessionId: sid)")
      && agentJobsSource.contains("func runtimeSnapshots(sessionId: String? = nil, includeTerminal: Bool = false)"))
check("running tasks UI shows unified job/session/status snapshots and target stop",
      toolSheetSource.contains("CommandTaskRegistry.shared.runtimeSnapshots(sessionId: sessionId)")
      && toolSheetSource.contains("jobId=\\(jobId) state=")
      && toolSheetSource.contains("AIChatViewModel.stopShellJob(commandID)"))

print("\n3b. [R19.5 E4] terminal output staging: async I/O + bounded spool")
check("terminal output callback no longer drains via synchronous nextSlice()",
      !terminalViewSource.contains("outputBuffer.nextSlice()")
      && terminalViewSource.contains("buffer.nextReadySlice()")
      && terminalViewSource.contains("setReadyHandler"))
check("terminal view passes the per-terminal disk cap and logs overflow",
      terminalViewSource.contains("diskLimit: backpressure.diskLimit")
      && terminalViewSource.contains("backpressure.diskLimit")
      && terminalViewSource.contains("droppedByteCount"))
check("staging buffer exposes bounded off-main producer backpressure + explicit drop markers",
      schedulerSource.contains("func appendWithBackpressure(")
      && schedulerSource.contains("var didDropOutput: Bool")
      && schedulerSource.contains("var droppedByteCount: Int")
      && schedulerSource.contains("ioQueue.async")
      && schedulerSource.contains("diskLimit: Int = 64 * 1024 * 1024"))

print("\n4. Project registration")
check("CommandTaskRegistry.swift is registered in app Sources, file refs and group",
      pbxprojSource.contains("E5AJR0006 /* CommandTaskRegistry.swift in Sources */ = {isa = PBXBuildFile; fileRef = E5AJR0016 /* CommandTaskRegistry.swift */; };")
      && pbxprojSource.contains("E5AJR0016 /* CommandTaskRegistry.swift */ = {isa = PBXFileReference;")
      && pbxprojSource.contains("E5AJR0016 /* CommandTaskRegistry.swift */,")
      && pbxprojSource.contains("E5AJR0006 /* CommandTaskRegistry.swift in Sources */,"))
check("HeavyResourceScheduler registration is intact",
      pbxprojSource.contains("E5AJR0005 /* HeavyResourceScheduler.swift in Sources */")
      && pbxprojSource.contains("E5AJR0015 /* HeavyResourceScheduler.swift */"))

print("\n\(failures == 0 ? "✅ ALL PASSED" : "❌ \(failures) FAILURE(S)")")
exit(failures == 0 ? 0 : 1)
