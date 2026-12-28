#!/usr/bin/env swift
// [T-helper-safe-resume-retry] Regression checks for safe sub-agent retry.
//
// The app is iOS-only. This standalone test mirrors the pure retry classifier
// cases and checks that production routing resumes the existing child session,
// bounds automatic retries, persists retry state, and exposes a manual action.
// Run on macOS: swift HelperSafeResumeRetryTests.swift
import Foundation

let iosRoot = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
func source(_ rel: String) -> String {
    (try? String(contentsOf: iosRoot.appendingPathComponent(rel), encoding: .utf8)) ?? ""
}
var failures = 0
func check(_ label: String, _ condition: Bool) {
    print(condition ? "  ✅ \(label)" : "  ❌ \(label)")
    if !condition { failures += 1 }
}

// Port of HelperRunner.isTransientHelperFailure's public decision contract.
func retryable(_ status: String, _ error: String?, userCancelled: Bool = false,
               stoppedForTimeout: Bool = false) -> Bool {
    if status == "cancelled" || status == "completed" || status == "rejected"
        || (userCancelled && !stoppedForTimeout) { return false }
    let s = (error ?? "").lowercased()
    if ["user stop", "user cancelled", "user canceled", "401", "403", "unauthorized",
        "forbidden", "api key", "credential", "authentication"].contains(where: s.contains) { return false }
    for code in 400...499 where code != 408 && code != 425 && code != 429 {
        if s.contains("\(code)") { return false }
    }
    if status == "timeout" && stoppedForTimeout { return true }
    return ["timeout", "timed out", "429", "rate limit", "too many requests", "503", "502", "504",
            "529", "overload", "service unavailable", "408", "425", "network", "connection reset",
            "connection lost", "offline", "temporarily unavailable", "-1001", "-1005"]
        .contains(where: s.contains)
}

check("runner timeout may safely resume the existing child", retryable("timeout", nil, userCancelled: true, stoppedForTimeout: true))
check("429 / rate limit is transient", retryable("failed", "HTTP 429: rate limit"))
check("503 / overloaded is transient", retryable("failed", "503 service unavailable"))
check("network interruption is transient", retryable("failed", "connection reset by peer"))
check("401 auth is never automatically retried", !retryable("failed", "401 unauthorized"))
check("permanent 400 is not retried", !retryable("failed", "HTTP 400 bad request"))
check("user cancellation is not retried", !retryable("cancelled", "cancelled", userCancelled: true))
check("user stop is not classified as runner timeout", !retryable("failed", "user stop", userCancelled: true))
check("a completed child does not auto-resume", !retryable("completed", ""))

let runner = source("Agent/Jobs/HelperRunner.swift")
let registry = source("Agent/Jobs/AgentJobRegistry.swift")
let view = source("Views/Chat/HelperBlockView.swift")
let model = source("Agent/Jobs/HelperModelIdentity.swift")
let loop = source("Agent/Chat/AIChatViewModel+AgentLoop.swift")
check("production classifier excludes auth and permanent 4xx", runner.contains("nonisolated static func isTransientHelperFailure")
      && runner.contains("for code in 400...499 where code != 408 && code != 425 && code != 429"))
check("auto retry is capped at two and backs off", runner.contains("maxAutomaticHelperRetries = 2")
      && runner.contains("helperRetryDelaySeconds(after: nextAttempt)"))
let resumeImpl = runner.range(of: "func resumeInterruptedHelper(childSessionId childId:")
    .map { String(runner[$0.lowerBound...]) } ?? ""
check("retry reuses child transcript rather than creating a new delegation", resumeImpl.contains("child.submitProgrammaticPrompt(Self.helperResumeNotice")
      && runner.contains("child.submitProgrammaticPrompt(Self.helperResumeNotice")
      && !resumeImpl.contains("createSession("))
check("resume path has per-child reentrancy claim", registry.contains("claimHelperResume(childSessionId:")
      && runner.contains("guard registry.claimHelperResume(childSessionId: childId)"))
check("retryability and attempt count persist into payload", runner.contains("payload[\"retryable\"] =")
      && runner.contains("payload[\"automatic_retry_attempt\"] =")
      && runner.contains("payload[\"retry_state\"] = \"automatic\""))
check("helper card exposes the shared safe resume action for terminal failures",
      view.contains("HelperBlockInfo.canRetryHelper(info, block: block, childId: helperChildId)")
      && view.contains("Retry sub agent"))

// [T-helper-retry-affordance] Every way a run can end badly now offers the
// refresh — the card only offered it for a retryable failed/timeout run, so a
// cancelled or lost run had no way back. The button still runs through the ONE
// resume path (child transcript continued, one claim per child); nothing here
// re-sends a request. A genuinely live run never gets a refresh button (the
// resume entry point would no-op); past 80% of its time budget it gets a gray
// notice instead. A stalled run — still reads running, no live registry job —
// does get the refresh.
let sheet = source("Views/Chat/ToolLiveSheet.swift")
let capsule = source("Views/Chat/AssistantBlockView.swift")
let planner = source("Agent/MessageList/ToolFoldPlanner.swift")
check("one status list covers failed, timeout, cancelled and interrupted",
      view.contains("static let manuallyRetryableStatuses: Set<String> = [")
      && ["\"interrupted\"", "\"failed\"", "\"timeout\"", "\"cancelled\""].allSatisfy { view.contains($0) })
check("neither retryable nor a persisted automatic-retry marker gates the manual button",
      !view.contains("guard info.retryable") && !view.contains("info.retryState != \"automatic\"")
      && view.contains("guard hasChildSession else { return false }"))
check("a genuinely live running helper gets the gray 80% budget hint, never a fake refresh",
      view.contains("static func runningTimeHint(for block: AssistantBlock, info: HelperBlockInfo) -> String?")
      && view.contains("elapsed * 5 >= budgetMin * 60 * 4")
      && view.contains("AppLocalized(\"Over 80 percent of its time budget used — still running\")")
      && view.contains("!isStalledRun(info, childId: helperChildId) else { return nil }")
      && view.contains("static func canStopHelper(block: AssistantBlock, childId: String?) -> Bool")
      && view.contains("static func canRetryHelper(_ info: HelperBlockInfo, block: AssistantBlock,")
      && view.contains("if HelperBlockInfo.canStopHelper(block: block, childId: childId) {"))
check("a stale .starting block gets a documented 45-second grace and tool-start anchor",
      view.contains("static let startingStallAfter: TimeInterval = 45")
      && view.contains("guard let startedAt = block.toolStartTime else {")
      && view.contains("now.timeIntervalSince(startedAt) >= startingStallAfter"))
check("a stuck run reconciles to a terminal failed payload from the visible card",
      view.contains("static func reconcileStalledRun(_ info: HelperBlockInfo, block: AssistantBlock,")
      && view.contains("let terminalStatus = missingRunningJob ? \"interrupted\" : \"failed\"")
      && view.contains("\"status\": terminalStatus")
      && view.contains("block.toolStatus = .failed(message: reason)")
      && view.contains(".compatTask(id: block.id)")
      && view.contains("HelperBlockInfo.reconcileStalledRun("))
check("the UI budget uses HelperRunner's recorded/requested/default minutes plus its wrap-up grace",
      view.contains("static func helperTimeout(for block: AssistantBlock) -> TimeInterval?")
      && view.contains("return TimeInterval(minutes * 60) + AIChatViewModel.helperWrapUpGraceSeconds")
      && view.contains("let liveJob = liveHelperJob(for: block, childId: childId)")
      && view.contains("liveJob?.startedAt ?? block.toolStartTime"))
check("Stop is real and routed through the sibling-aware registry, with a child-process fallback",
      view.contains("static func stopHelper(block: AssistantBlock, childId: String?) -> Bool")
      && view.contains("stopSubAgentByUser(")
      && view.contains("AgentJobRegistry.shared.cancel(jobId: job.id")
      && view.contains("ViewModelCache.shared.get(for: childId)?.isProcessing == true")
      && view.contains("_ = HelperBlockInfo.stopHelper(block: block, childId: childId)"))
check("no fake Stop for pending jobs: only a running registry job with child id or processing child is stoppable",
      view.contains("if job?.state == .pending { return false }")
      && view.contains("job.state == .running && job.runSessionId != nil")
      && view.contains("return hasLiveHelperProcess(childId: childId)")
      && view.contains("guard !hasLiveHelperJob(for: block, childId: childId)")
      && view.contains("setup job is not stoppable yet (no child VM), so no button is shown"))
check("timeout payload keeps only observed child/tool identity and does not invent elapsed or turns",
      view.contains("payload[\"child_session_id\"] = childId")
      && view.contains("payload[\"parent_tool_use_id\"] = toolUseId")
      && !view.contains("payload[\"elapsed_s\"] =")
      && !view.contains("payload[\"turns\"] ="))
check("the refresh circle is shared by the classic card and the Claude-style agent row",
      view.contains("struct HelperRetryButton: View")
      && view.contains("CompatSymbol.resolve(\"arrow.clockwise\")")
      && view.contains("struct ClaudeAgentRow: View")
      && view.contains("HelperRetryButton(block: block, isResume: info.isInterrupted, diameter: 22)"))
check("the card's button continues the child transcript, with no second retry channel",
      view.contains("HelperBlockInfo.canRetryHelper(info, block: block, childId: helperChildId)")
      && view.contains("let why = await parent.resumeInterruptedHelper(childSessionId: childId, expectedJobId: expectedJob, manual: true)")
      && !view.contains("createSession("))
check("the detail sheet offers the same states, from the same rule",
      sheet.contains("HelperBlockInfo.canRetryManually(HelperBlockInfo.parse(b), hasChildSession: hasChild)")
      && sheet.contains("HelperRetryButton(block: block, isResume: HelperBlockInfo.parse(block).isInterrupted")
      && !sheet.contains("parent.resumeInterruptedHelper("))
let callbackCard = source("Views/Chat/AgentCallbackCellView.swift")
check("retry follows the child across recycled callback cards, not the synthetic block UUID",
      callbackCard.contains("HelperManualRetry.phase(child: child, previousJob: callback.jobId")
      && callbackCard.contains("id == callback.childSessionId") && callbackCard.contains("callbackForDetail()")
      && callbackCard.contains("if let phase = retryPhase { return phase.label }")
      && view.contains("registry.beginManualHelperStart(child)") && view.contains("defer { registry.endManualHelperStart(child) }")
      && view.contains("ProgressView().controlSize(.small)") && view.contains(".disabled(resuming || complete)"))
check("accepted start, queue handoff and terminal delivery all notify without polling",
      registry.contains("if job.wasResumed, let sid = sessionId { notifyHelperRetry(sid) }")
      && registry.contains("if job.wasResumed, let sid = job.runSessionId { notifyHelperRetry(sid) }")
      && registry.contains("drainingHelperStarts.insert(child)") && registry.contains("self.drainingHelperStarts.remove(child)"))
check("one press cannot silently chain paid retries or send into an empty or stale transcript",
      resumeImpl.contains("child.isModelHistoryLoaded, !child.agentHistory.isEmpty")
      && resumeImpl.contains("currentChild.parentSessionId == parentSid, currentChild.parentToolUseId == toolUseId")
      && resumeImpl.contains("if registry.queuedHelperResume(childId) { return nil }")
      && resumeImpl.contains("if !manual, registry.hasManualHelperStart(childId) { return nil }")
      && resumeImpl.contains("latest.jobId != expectedJobId") && runner.contains("!finished.isManualHelperRetry && canRetry")
      && resumeImpl.contains("job.isManualHelperRetry = manual")
      && resumeImpl.contains("if manual, SubAgentTerminationStore.shared.record(for: childId)?.reason == .completed")
      && runner.contains("do not repeat completed side effects"))
check("a failed tool call is retried through the append-only AI retry turn",
      capsule.contains("vm.retryFailedToolStepAppended(blockId: block.id)")
      && sheet.contains("vm.retryFailedToolStepAppended(blockId: block.id)"))
check("a failed call names itself beside the capsule and in the fold summary",
      capsule.contains("static func failureReason(_ block: AssistantBlock) -> String?")
      && planner.contains("static func failedCallName(in blocks: ArraySlice<AssistantBlock>) -> String?"))
check("fallback transition stores source identity and is formatted from/to", model.contains("model_fallback_from_entry_id")
      && model.contains("static func formatFallbackTransition(from: String, to: String, template: String)"))
check("chat fallback notice uses from/to localization key", loop.contains("Switched from %@ to %@ after a rate limit or error"))
check("a refused auto-resume restores manual retry affordance", runner.contains("markHelperRetryReadyForManualRetry(toolUseId: toolUseId)")
      && runner.contains("updated.removeValue(forKey: \"retry_state\")"))

let identityTests = source("MinisTests/HelperModelIdentityTests.swift")
check("unit test covers fallback source payload recovery and legacy nil", identityTests.contains("testFallbackTransitionPreservesSourceAndGroupAcrossPayloadRecovery")
      && identityTests.contains("testLegacyPayloadDefaultsFallbackSourceToNil"))

print(failures == 0 ? "\n✅ ALL PASSED" : "\n❌ \(failures) FAILED")
exit(failures == 0 ? 0 : 1)
