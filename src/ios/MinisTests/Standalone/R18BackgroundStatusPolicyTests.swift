#!/usr/bin/env swift
// R18.1 E2: state-driven background status timer contracts.
import Foundation

let ios = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
func readIOS(_ rel: String) -> String {
    (try? String(contentsOf: ios.appendingPathComponent(rel), encoding: .utf8)) ?? ""
}
func between(_ s: String, _ a: String, _ b: String) -> String {
    guard let x = s.range(of: a), let y = s.range(of: b, range: x.upperBound..<s.endIndex) else { return "" }
    return String(s[x.lowerBound..<y.lowerBound])
}
var failures = 0
func check(_ label: String, _ ok: Bool) {
    if ok { print("PASS \(label)") } else { print("FAIL \(label)"); failures += 1 }
}
let bg = readIOS("Agent/Chat/AIChatViewModel+BackgroundTask.swift")
let timer = between(bg, "func startBackgroundStatusTimer()", "func stopBackgroundStatusTimer()")
let timerCode = timer.components(separatedBy: "\n")
    .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }
    .joined(separator: "\n")
let end = between(bg, "guard let grant = backgroundTaskSlot.current,", "let remaining = UIApplication.shared.backgroundTimeRemaining")
let lifecycle = readIOS("Agent/Chat/ChatLifecycleSupport.swift")
let app = readIOS("MinisApp.swift")
let hangLogger = readIOS("Debug/StreamingHangLogger.swift")
let viewModel = readIOS("Agent/Chat/AIChatViewModel.swift")
let runner = readIOS("Agent/Jobs/ScheduledJobRunner.swift")
let bka = readIOS("Agent/Background/BackgroundKeepAliveManager.swift")
let cache = readIOS("Agent/Background/CacheKeepAliveManager.swift")
let terminal = readIOS("Views/Rootfs/ISHTerminalView.swift")
let send = readIOS("Agent/Chat/AIChatViewModel+Send.swift")
let composer = readIOS("Views/Chat/AIChatView/Composer/ComposerSurface.swift")
let alwaysOn = readIOS("Views/Chat/AlwaysOnOverlay.swift")

check("timer is created unscheduled and registered exactly once in common modes",
      timerCode.contains("Timer(timeInterval: 5.0, repeats: true)")
      && timerCode.contains("RunLoop.main.add(timer, forMode: .common)")
      && !timerCode.contains("scheduledTimer")
      && !timerCode.contains("RunLoop.current.add"))
check("each new OS background grant re-arms one-shot state and replaces any old timer",
      timer.contains("stopBackgroundStatusTimer()")
      && timer.contains("backgroundStatusWarningSent = false")
      && timer.contains("backgroundStatusDetailLastLogAt = 0"))
check("foreground or ended grant invalidates immediately instead of spinning",
      timer.contains("guard UIApplication.shared.applicationState == .background else {\n                self.stopBackgroundStatusTimer()")
      && timer.contains("guard remaining < 99999 else {\n                // Background task ended — stop timer\n                self.stopBackgroundStatusTimer()"))
check("periodic per-tick status is gated by opt-in detailed diagnostics",
      timer.contains("if AppLogger.isDetailEnabled() {")
      && timer.contains("now - self.backgroundStatusDetailLastLogAt >= 4.5")
      && timer.contains("logger.info(\"[Background] ⏱ remaining:"))
check("near-deadline warning fires once per grant, not on every tick",
      timer.contains("if remaining < 15, !self.backgroundStatusWarningSent {")
      && timer.contains("self.backgroundStatusWarningSent = true")
      && bg.components(separatedBy: "CRITICAL <15s").count - 1 == 1)
check("normal end emits a bounded final status summary before cancelling",
      end.contains("status ended remaining:") && end.contains("backgroundToolStatusSummary()")
      && end.contains("stopBackgroundStatusTimer()"))
check("foreground cancels cached VMs immediately through the cache",
      lifecycle.contains("func stopAllBackgroundStatusTimers()")
      && lifecycle.contains("vm.stopBackgroundStatusTimer()")
      && app.contains("ViewModelCache.shared.stopAllBackgroundStatusTimers()")
      && app.contains("await Task.yield()"))
check("root hang monitor ownership is acquired at most once per process, independent of streaming leases",
      hangLogger.contains("private var processRootAcquired = false")
      && hangLogger.contains("func acquireProcessRootOnce(reason: String) {")
      && hangLogger.contains("guard !self.processRootAcquired else { return }")
      && hangLogger.contains("self.processRootAcquired = true")
      && app.contains("StreamingHangLogger.shared.acquireProcessRootOnce(reason: \"app-launch always-on\")")
      && !app.contains("StreamingHangLogger.shared.acquire(reason:")
      && viewModel.contains("StreamingHangLogger.shared.acquire(reason: \"isProcessing=true")
       && viewModel.contains("StreamingHangLogger.shared.release(reason: \"isProcessing=false"))
check("R19 E2 persists minimal task phases and makes idempotent resume decisions",
      bka.contains("enum TaskCheckpointPhase: String")
      && bka.contains("case running, waiting, suspended, needsConfirmation, failed, completed")
      && bka.contains("enum TaskCheckpointPolicy")
      && bka.contains("operationIsIdempotent")
      && bg.contains("TaskCheckpointStore.put(taskID: sid, phase: .running")
      && bg.contains("TaskCheckpointStore.put(taskID: sid, phase: .suspended")
      && bg.contains("case .interrupted: canResume ? .needsConfirmation : .suspended"))
check("scheduled insurance notifications dedup by job plus planned slot and isolate Run Now",
       runner.contains("identifier(_ jobId: String, plannedAt: Date, manual: Bool = false)")
       && runner.contains("plannedAt: date, manual: manual")
       && runner.contains("cancel(jobId: job.id, plannedAt: plannedAt, manual: manual)"))
check("job-wide insurance cancellation removes every exact-job slot without prefix collisions",
       runner.contains("static func belongsToJob(_ notificationID: String, jobId: String) -> Bool")
       && runner.contains("center.getPendingNotificationRequests")
       && runner.contains("center.getDeliveredNotifications")
       && runner.contains("filter { belongsToJob($0, jobId: jobId) }"))
check("checkpoint eviction sorts by persisted timestamp, not task ID",
        bka.contains("static func oldestTaskID(in values: [String: String]) -> String?")
        && bka.contains("values.keys.min { lhs, rhs in")
        && bka.contains("dropFirst(2).first")
        && bka.contains("return lt == rt ? lhs < rhs : lt < rt")
        && bka.contains("if let oldest = oldestTaskID(in: values) { values.removeValue(forKey: oldest) }")
        && !bka.contains("values.keys.sorted().first"))
check("checkpoint decision gates explicit resume in foreground",
       send.contains("TaskCheckpointStore.resumeDecision(taskID: sid, foreground: true)")
       && send.contains("case .terminal:")
       && send.contains("case .askUser:")
       && send.contains("user's explicit activation"))
check("low power defers warmup and never cancels running work",
      bka.contains("enum LowPowerTierPolicy")
      && bka.contains("static func allowWarmup")
      && bka.contains("static func cancelRunningWork(_ tier: LowPowerTier) -> Bool { false }")
      && bka.contains("if thermalState >= 3 { return .critical }")
      && !bka.contains("batteryLevel < 0.10")
      && composer.contains("allowDecorativeAnimation")
      && alwaysOn.contains("allowDecorativeAnimation")
      && cache.contains("LowPowerTierPolicy.allowWarmup(tier)"))
check("background lease recovery stays observational and separate from expiry",
       bka.contains("struct BackgroundLeaseSnapshot")
       && bka.contains("enum BackgroundLeaseRecovery")
       && bka.contains("foreground &&")
       && app.contains("BackgroundLeaseLedger.shared.reassess()"))
check("terminal burst drain is time-sliced and retains ordered bytes at high watermark",
       terminal.contains("let backpressure = TerminalOutputBackpressure()")
       && terminal.contains("let outputBuffer = TerminalOutputStagingBuffer")
       && terminal.contains("outputBuffer.append(data)")
       && terminal.contains("let slice = buffer.nextReadySlice()")
       && terminal.contains("outputBuffer.setReadyHandler")
       && terminal.contains("diskLimit: backpressure.diskLimit")
       && terminal.contains("output spill failed; retaining queued bytes"))

if failures > 0 { print("R18BackgroundStatusPolicyTests FAILED (\(failures))"); exit(1) }
print("R18BackgroundStatusPolicyTests passed")
