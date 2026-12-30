#!/usr/bin/env swift
// [T-shell-stop-abandon] + [T-ish-bind-host-op-unlocked]
//
// Field report 2026-10-02 (iPhone 17 Pro, app backgrounded, phone locked): a
// shell tool running `rm` / `cp` on a bind mount of Surge's iCloud folder
// hung 20+ minutes. Stop did nothing, the 900 s timeout did nothing, and no
// other guest process could start.
//
//   - fakefs called the host unlink() for a bind-mounted path while holding
//     the global meta.db lock; the File Provider blocked it, so the whole
//     guest queued behind that lock (deps/ish fs/fake.c).
//   - Stop only signalled and kept waiting for an exit a task blocked in a
//     host syscall cannot produce; the timeout ran its blocking kill BEFORE
//     handing back a result, on the serial killQueue.
//   - The stop button gated on a single pid slot that the first tap clears.
//
// Run: swift ShellStopAbandonTests.swift
import Foundation

var failures = 0
func check(_ label: String, _ cond: Bool) {
    print(cond ? "  ✅ \(label)" : "  ❌ \(label) — expected true, got false")
    if !cond { failures += 1 }
}
let iosRoot = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
func source(_ rel: String) -> String {
    (try? String(contentsOf: iosRoot.appendingPathComponent(rel), encoding: .utf8)) ?? ""
}
func flat(_ s: String) -> String {
    s.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
}

let coord = source("Agent/ISH/ISHExecutionCoordinator.swift")
let vm = source("Agent/Chat/AIChatViewModel+BackgroundTask.swift")
let fake = (try? String(contentsOf: iosRoot.appendingPathComponent("../../deps/ish/fs/fake.c"), encoding: .utf8)) ?? ""

print("▶️  1. Stop abandons a command that does not exit")
let executor = source("iSH/ISHShellExecutor.m")
let device = source("Agent/Chat/AIChatViewModel+ISHCommand.swift")
let body = flat(coord)
check("register before launch, even if spawn is blocked",
      body.range(of: "Self.registerAbandon(myId") != nil && body.components(separatedBy: "Self.registerAbandon(myId").last!.contains("ISHShellExecutor.executeExecutable("))
check("stop, completion and launch failure share one locked claim and unregister",
      body.contains("guard gate.claim() else { return false } Self.unregisterAbandon(myId)")
      && body.components(separatedBy: "guard claimResume() else { return }").count == 4
      && body.contains("finished = true lock.unlock() timer.cancel()"))
check("stopped result includes the ring, reason and termination",
      body.contains("let partial = gate.token.snapshot()") && body.contains("[Stopped by user;")
      && body.contains("termination: timedOut ? .timedOut : .abandonedAfterStop"))
check("task cancellation addresses exactly one UUID, even during launch",
      body.contains("onCancel: { Self.cancelExecution(myId)") && body.contains("let entry = abandonHandlers[id]")
      && body.contains("if Task.isCancelled { finishStopped(false); return }")
      && executor.contains("if ([jobToken isStopped]) return ISHShellExecutorErrorCancelled;"))
check("the original context owns reader shutdown, independent of blocked signals",
      executor.contains("ctx.isCompleted = YES;") && executor.contains("dispatch_async(signals, ^{ [self signalContext:ctx]; });")
      && executor.contains("[self finalizeContext:ctx exitCode:-1 error:ISHShellExecutorErrorTimeout];")
      && executor.contains("if (_activeExecutions[@(ctx.guestPid)] == ctx)"))
check("session stop snapshots scoped handlers, single-job timers capture generation before delay",
      body.contains("let pending = abandonEntries(sessionId: sessionId, ownerId: ownerId) for entry in pending { entry.abandon() }")
      && body.contains("let entries = abandonHandlers.values.filter { $0.jobId == jobId } abandonLock.unlock() guard !entries.isEmpty else { return } DispatchQueue.global"))
check("abandon scoping follows the kill's owner rule (an entry without an owner belongs to its key)",
      coord.contains("(ownerId == nil || (e.ownerId ?? e.sessionId) == ownerId)"))

print("\n▶️  2. The timeout cannot be held back by a blocked kill")
check("timeout is scheduled off killQueue", body.contains("DispatchSource.makeTimerSource(queue: .global(qos: .utility))")
      && body.contains("gate.timer.schedule(deadline: .now() + effectiveTimeout)") && !body.contains("Self.killQueue.asyncAfter"))
if let resume = body.range(of: "continuation.resume(returning: ISHCommandResult(output: output, exitCode: -1"),
   let kill = body.range(of: "gate.token.stop()") {
    check("timeout hands back its result before kill", resume.lowerBound < kill.lowerBound)
} else { check("timeout body found", false) }
check("guest task and group identities checked on TERM and escalation",
      executor.contains("rootTask != ctx.guestTask") && executor.contains("still->group != ctx.guestGroup"))
check("both EOFs and exit converge; the last reader can cancel the drain timer",
      executor.contains("if (!ctx.exitSeen || !ctx.stdoutEOF || !ctx.stderrEOF) return;")
      && executor.contains("dispatch_source_cancel(ctx.drainTimer)"))
check("host EOF is not exit; deferred signals require positive ownership",
      device.contains("if eof { usleep(20_000); continue }") && device.contains("guard result == 0 else { return }")
      && device.contains("Self.reapLater(pid, phase: .terminate)") && !device.contains("kill(-target, SIGKILL)"))

print("\n▶️  3. The stop button asks the coordinator, not just the pid slot")
check("a second tap still stops: guard includes the coordinator's running commands",
      vm.contains("ISHExecutionCoordinator.hasStoppableCommand(sessionId: $0, ownerId: sessionId)")
      && vm.contains("guard !runningCommandPids.isEmpty || shellRunning || toolDelayWaitActive || browserLoading else {")
      && vm.contains("if !runningCommandPids.isEmpty || shellRunning {"))
check("a tap with nothing to stop is logged, not silent",
      vm.contains("⏹️ stopCurrentCommand — nothing to stop"))

print("\n▶️  4. fakefs: bind-mount host calls run outside the meta.db lock")
if fake.isEmpty {
    print("  ⚠️  deps/ish/fs/fake.c not found — skipped")
} else {
    func body(_ name: String) -> String {
        guard let r = fake.range(of: "static int \(name)(") else { return "" }
        let rest = fake[r.lowerBound...]
        guard let end = rest.range(of: "\n}\n") else { return "" }
        return String(rest[..<end.upperBound])
    }
    for (fn, call) in [("fakefs_unlink", "if (via_bind && unlink(host_abs) < 0)"),
                       ("fakefs_rmdir", "if (via_bind && rmdir(host_abs) < 0)"),
                       ("fakefs_mkdir", "if (via_bind && mkdir(host_abs, 0777) < 0)"),
                       ("fakefs_rename", "if (src_bind && rename(host_src, host_dst) < 0)")] {
        let b = body(fn)
        if let host = b.range(of: call), let lock = b.range(of: "db_begin_write(fs);") {
            check("\(fn): host call before db_begin_write", host.lowerBound < lock.lowerBound)
        } else {
            check("\(fn): host call and lock found", false)
        }
    }
    let stat = body("fakefs_stat")
    if let commit = stat.range(of: "release fs->lock before touching the host (File Provider paths). */\n        db_commit(fs);"),
       let host = stat.range(of: "if (stat(host_stat_path, &real_stat) < 0)") {
        check("fakefs_stat: lock released before the host stat on a bind path", commit.lowerBound < host.lowerBound)
    } else {
        check("fakefs_stat: release + host stat found", false)
    }
}

print(failures == 0 ? "\n✅ ALL PASSED" : "\n❌ \(failures) FAILED")
exit(failures == 0 ? 0 : 1)
