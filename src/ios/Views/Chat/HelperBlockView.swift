import SwiftUI

// [T-p2-helper-block-render] Dedicated rendering for a `delegate_task` block.
// The generic tool capsule / thumbnail / live sheet all print `block.content`,
// which for a helper is the live progress line and then the result JSON —
// correct data, wrong presentation. This file owns the three surfaces:
//   • `HelperBlockView`      — the inline block in the parent transcript
//   • `HelperThumbnailView`  — the floating tool bar's 100×65 preview
//   • `HelperDetailCard`     — the tool live sheet's content area
// All three read `HelperBlockInfo`, the single parser for both content shapes.

/// What a helper block's content currently says, in structured form.
struct HelperBlockInfo {
    enum Phase {
        case starting
        /// `tool` is the child's own tool currently executing (shell_execute,
        /// browser_use …), shown with its icon so the agent block reads like
        /// any other tool that is mid-flight. [T-agent-inner-tool-status]
        case running(tool: String?, activity: String, clock: String)
        case finished(status: String, tier: String?, model: String?, elapsedSeconds: Int?,
                      summary: String, escalation: Bool, background: Bool, childSessionId: String?)
    }
    let title: String
    let phase: Phase
    /// [T-agent-model-identity] tier / resolved / effective model. Live from
    /// the block while the agent runs (HelperRunner mirrors the child's
    /// confirmed model into it), from the persisted payload after a reload.
    let model: HelperModelIdentity?
    /// [T-sub-agents-v1] Sub agent display name, when the run used a custom one.
    /// nil for the built-in, so an ordinary delegation's block is unchanged.
    let agent: String?
    /// [T-subagent-error-surface] Short attribution for a failed run ("Rate
    /// limited"), when the error text could be classified. nil otherwise —
    /// the card then keeps the plain "Failed".
    let errorKind: String?
    /// The child's raw error text, for the detail sheet. Never shown on the
    /// card: it can be a paragraph, and the card has room for a label.
    let errorDetail: String?
    let retryable: Bool
    let retryState: String?
    let retryAttempt: Int

    init(title: String, phase: Phase, model: HelperModelIdentity? = nil, agent: String? = nil,
         errorKind: String? = nil, errorDetail: String? = nil, retryable: Bool = false,
         retryState: String? = nil, retryAttempt: Int = 0) {
        self.title = title; self.phase = phase; self.model = model; self.agent = agent
        self.errorKind = errorKind; self.errorDetail = errorDetail
        self.retryable = retryable; self.retryState = retryState; self.retryAttempt = retryAttempt
    }

    /// [T-subagent-error-surface] What the status chip should read. A failed
    /// run names its cause when one could be attributed, because "Failed"
    /// alone tells the user nothing they can act on — a rate limit, a dead
    /// network and a context overflow need three different responses.
    var statusText: String {
        guard case .finished(let status, _, _, _, _, _, _, _) = phase else {
            return HelperBlockInfo.statusLabel("running")
        }
        if retryState == "automatic" { return AppLocalized("Safely retrying") }
        if status == "failed", let kind = errorKind { return kind }
        return HelperBlockInfo.statusLabel(status)
    }

    /// The built-in's name is suppressed: showing "General Sub Agent" on every
    /// ordinary delegation would be noise, and the block already reads "Agent".
    static func customAgentName(_ raw: String?) -> String? {
        guard let n = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !n.isEmpty else { return nil }
        return n == AppLocalized("General Sub Agent") ? nil : n
    }

    static func parse(_ block: AssistantBlock) -> HelperBlockInfo {
        let title: String = {
            if let s = block.toolSummary, !s.isEmpty { return s }
            if case .delegateTool(let t) = block.kind, !t.isEmpty { return t }
            return AppLocalized("Agent")
        }()
        let content = block.content.trimmingCharacters(in: .whitespacesAndNewlines)

        // Result JSON (wait mode result, background start/finish, rejection).
        if let obj = AIChatViewModel.parseDelegateResult(content) {
            // The live value carries every confirmation the payload has and
            // more (a running block's payload is the start snapshot).
            let model = block.helperModel ?? HelperModelIdentity(payload: obj)
            var status = (obj["status"] as? String) ?? "unknown"
            if status == "running" {
                // The persisted tool_result says "running"; the block's live
                // status says whether the job is still alive. After an app
                // restart the job is gone (registry is in-memory), so the
                // honest reading is "interrupted", not "running forever".
                if case .running = block.toolStatus {
                    // A progress callback carries the live tool/activity.
                    let activity = (obj["activity"] as? String).flatMap { $0.isEmpty ? nil : $0 }
                        ?? AppLocalized("running in background")
                    let tool = (obj["tool"] as? String).flatMap { $0.isEmpty ? nil : $0 }
                    return HelperBlockInfo(title: title, phase: .running(tool: tool, activity: activity, clock: ""),
                                           model: model, agent: block.helperAgentName)
                }
                status = "interrupted"
            }
            // [T-sub-agents-queue-orphan] Same reasoning one state earlier.
            // A delegation waiting for a slot exists ONLY in the registry's
            // in-memory queue — unlike an interrupted run it has no child
            // session and no persisted args, so after a restart there is
            // nothing left to start it and nothing to rebuild it from. Left
            // as "Queued" it would spin forever with no button and no way
            // out. Reported as its own state so the parent model reads it as
            // work that never happened and re-delegates.
            //
            // [T-subagent-control-not-lost] Never for a control call. The
            // producer no longer flags those, but a block flagged by an
            // earlier build keeps `helperQueueLost` for the life of the object,
            // so the read side has to agree or the contradictory badge would
            // survive on screen until the session is reloaded.
            if status == "queued", block.helperQueueLost, !isControlOnly(block) {
                status = "queue_lost"
            }
            let result = (obj["result"] as? String) ?? (obj["detail"] as? String) ?? ""
            let firstLine = result.split(whereSeparator: \.isNewline).first.map(String.init) ?? ""
            let summary = firstLine.count > 140 ? String(firstLine.prefix(140)) + "…" : firstLine
            return HelperBlockInfo(title: title, phase: .finished(
                status: status,
                tier: obj["tier_used"] as? String,
                model: obj["model_used"] as? String,
                elapsedSeconds: (obj["elapsed_s"] as? Int) ?? (obj["elapsed_s"] as? Double).map(Int.init),
                summary: summary,
                escalation: (obj["escalation_requested"] as? Bool) ?? false,
                background: obj["delivered_as"] != nil,
                childSessionId: obj["child_session_id"] as? String), model: model,
                agent: block.helperAgentName ?? (obj["agent"] as? String),
                errorKind: obj["error_kind"] as? String,
                errorDetail: obj["error_detail"] as? String,
                retryable: (obj["retryable"] as? Bool) ?? false,
                retryState: obj["retry_state"] as? String,
                retryAttempt: (obj["automatic_retry_attempt"] as? Int) ?? 0)
        }

        // Progress line: "◐ Helper · <title> · [tool ·] [status ·] m:ss"
        if content.hasPrefix("◐") {
            var parts = content.components(separatedBy: " · ")
            if parts.count >= 2 { parts.removeFirst(2) }     // icon+label, title
            let clock = parts.last.flatMap { $0.contains(":") && $0.count <= 6 ? $0 : nil } ?? ""
            if !clock.isEmpty { parts.removeLast() }
            // First remaining part is the child's tool name when it looks
            // like one (progressLine puts it right after the title).
            var tool: String? = nil
            if let first = parts.first, Self.looksLikeToolName(first) {
                tool = first
                parts.removeFirst()
            }
            let activity = parts.joined(separator: " · ")
            return HelperBlockInfo(title: title, phase: .running(tool: tool, activity: activity, clock: clock),
                                   model: block.helperModel, agent: block.helperAgentName)
        }
        return HelperBlockInfo(title: title, phase: .starting, model: block.helperModel,
                               agent: block.helperAgentName)
    }

    /// The tier chip text: the tier that ran, with the requested one in
    /// front when the resolver degraded it ("sub → primary").
    static func tierLabel(_ model: HelperModelIdentity?, fallback: String?) -> String? {
        guard let used = model?.tierUsed ?? fallback else { return nil }
        if let model, model.tierDegraded, let req = model.tierRequested { return "\(req) → \(used)" }
        return used
    }

    /// [T-sub-agents-control-hidden] True for a `subagent_task` call that only
    /// INSPECTED or STEERED other runs — status, steer, cancel, resume.
    ///
    /// Those calls produce no work of their own: they are the model reading or
    /// nudging its own sub agents, and rendering each as a block puts rows in
    /// the transcript that the user cannot act on and did not ask for. The
    /// delegation itself still renders — that one represents real work.
    ///
    /// Detected from the RESULT rather than the arguments, because the block is
    /// what survives a reload and the arguments are not kept on it. Each
    /// control action returns a shape no delegation ever does.
    /// [T-subagent-control-row] One line describing a control call, for the
    /// compact row that replaces the hidden cell. nil when the block is not a
    /// control call.
    ///
    /// Reads the same two sources as `isControlOnly`: the call's own arguments
    /// when the block still has them, else the result's shape.
    static func controlSummary(_ block: AssistantBlock) -> String? {
        guard isControlOnly(block) else { return nil }
        let obj = AIChatViewModel.parseDelegateResult(block.content)
        var action: String?
        if let raw = block.toolInputArgs,
           let d = raw.data(using: .utf8),
           let args = try? JSONSerialization.jsonObject(with: d) as? [String: Any] {
            action = (args["action"] as? String)?.lowercased()
        }
        // Fall back to the result's shape for a reloaded block.
        if action == nil, let obj {
            if obj["agents"] != nil { action = "status" }
            else if obj["child_session_ids"] != nil { action = "resume" }
            else if obj["job_id"] != nil { action = "steer" }
        }
        switch action {
        case "status":
            // The count is what makes the line worth reading — "checked on 3"
            // says something "checked on sub agents" does not.
            if let agents = obj?["agents"] as? [Any] {
                return String(format: AppLocalized("Checked %d sub agent(s)"), agents.count)
            }
            return AppLocalized("Checked sub agent status")
        case "resume":
            if let ids = obj?["child_session_ids"] as? [Any] {
                return String(format: AppLocalized("Resumed %d sub agent(s)"), ids.count)
            }
            return AppLocalized("Resumed a sub agent")
        case "steer":
            return AppLocalized("Sent a course correction")
        case "cancel":
            return AppLocalized("Stopped a sub agent")
        default:
            return AppLocalized("Sub agent control")
        }
    }

    /// [T-subagent-control-capsule] What the parent SENT with a control call —
    /// the steer text, the ids it resumed — for the detail sheet.
    ///
    /// The result JSON records what came back; only the arguments record what
    /// went out, and for a steer that text is the entire content of the
    /// interaction. Without it the sheet could say a correction was sent but
    /// never what it said.
    static func controlPayload(_ block: AssistantBlock) -> String? {
        guard isControlOnly(block), let raw = block.toolInputArgs,
              let d = raw.data(using: .utf8),
              let args = try? JSONSerialization.jsonObject(with: d) as? [String: Any]
        else { return nil }
        if let m = (args["message"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
           !m.isEmpty {
            return m
        }
        if let ids = args["child_session_ids"] as? [String], !ids.isEmpty {
            return ids.map { String($0.prefix(8)) }.joined(separator: "\n")
        }
        if let cid = args["child_session_id"] as? String, !cid.isEmpty {
            return String(cid.prefix(8))
        }
        return nil
    }

    static func isControlOnly(_ block: AssistantBlock) -> Bool {
        guard case .delegateTool = block.kind else { return false }
        // The call's own `action` when the arguments are on the block: the
        // direct answer to "was this a control call". A control call's effect
        // lands on the block of the run it acted on (resume writes through the
        // child's parentToolUseId), so its own block would only be a duplicate
        // row for work shown elsewhere.
        if let raw = block.toolInputArgs,
           let d = raw.data(using: .utf8),
           let args = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
           let action = (args["action"] as? String)?.lowercased() {
            return action != "delegate"
        }
        // Fallback for a reloaded block whose arguments were not kept: infer
        // from the result's shape.
        guard let obj = AIChatViewModel.parseDelegateResult(block.content) else { return false }
        // A delegation ALWAYS carries child_session_id — it is the run it
        // started. Control calls never do. Testing that first is what keeps a
        // resumed delegation visible: its result also has a `resumed` key (the
        // marker saying the run was interrupted midway), and keying on that
        // hid the very block the user had just resumed. Bridged JSON booleans
        // also read as Int, so `resumed is Int` matched `resumed: true`.
        if obj["child_session_id"] is String { return false }
        if obj["agents"] != nil { return true }                  // action=status
        if obj["child_session_ids"] != nil { return true }        // action=resume
        if let s = obj["status"] as? String, s == "queued", obj["job_id"] != nil { return true }  // steer
        if let r = obj["reason"] as? String,
           ["already_finished", "child_not_running"].contains(r) { return true }
        return false
    }

    static func looksLikeToolName(_ s: String) -> Bool {
        !s.isEmpty && s.count <= 32 && s.allSatisfy { $0.isLetter && $0.isLowercase || $0 == "_" || $0.isNumber }
    }

    var isRunning: Bool {
        switch phase {
        case .starting, .running: return true
        case .finished: return false
        }
    }

    /// [T-helper-retry-affordance] A run the app lost mid-flight: it reports
    /// "interrupted" because the process that owned it is gone. It is resumed
    /// rather than retried, and is one of the states the refresh covers.
    var isInterrupted: Bool {
        if case .finished(let status, _, _, _, _, _, _, _) = phase { return status == "interrupted" }
        return false
    }

    static func statusLabel(_ status: String) -> String {
        switch status {
        case "completed": return AppLocalized("Done")
        // [T-subagent-no-deliverable-status] The loop ended cleanly but wrote
        // no final answer. Deliberately NOT "Failed": nothing broke, and the
        // transcript is intact — there is simply nothing to hand back.
        case "no_deliverable": return AppLocalized("No result")
        case "cancelled": return AppLocalized("Cancelled")
        case "timeout": return AppLocalized("Timed out")
        case "failed": return AppLocalized("Failed")
        case "rejected": return AppLocalized("Rejected")
        case "interrupted": return AppLocalized("Interrupted")
        case "queued": return AppLocalized("Queued")
        case "queue_lost": return AppLocalized("Never started")
        // [T-subagent-unknown-status-label] Never surface the raw token.
        // A payload with no `status` key (a start/progress snapshot that was
        // never overwritten by the final JSON) fell through to here and put
        // the literal string "unknown" on screen in red — an internal value
        // leaking into the UI, and one that reads as an error when all it
        // means is that the app cannot tell. Anything unrecognised is reported
        // as not-known rather than as failure.
        default: return AppLocalized("Status unknown")
        }
    }

    static func statusColor(_ status: String) -> Color {
        switch status {
        case "completed": return .green
        // [T-subagent-no-deliverable-status] Warning, not error: the run is
        // recoverable by re-delegating with a narrower task or a bigger
        // budget — the same "needs attention, nothing is broken" reading as
        // timeout/interrupted, which is the closest existing neighbour.
        case "no_deliverable": return .yellow
        case "cancelled", "timeout", "interrupted": return .yellow
        // Waiting its turn, not a problem — the accent, not a warning colour.
        case "queued": return HelperAccent.color
        // Never ran and never will — the same "needs attention, not broken"
        // yellow that interrupted uses.
        case "queue_lost": return .yellow
        // [T-subagent-error-surface] A run that genuinely failed IS red. It
        // used to fall through to the neutral default below, so a real error
        // looked the same as "the app cannot tell how this ended" — and with
        // an empty result it was reclassified to the yellow "No result", which
        // reads as "nothing to hand back" rather than "something broke".
        case "failed": return .red
        // [T-subagent-unknown-status-label] Neutral, not red. Red asserts the
        // run failed; an unrecognised or missing status only says the app does
        // not know how it ended, and the transcript may well be intact. Use
        // the same secondary grey the rest of the card's chrome uses so it
        // reads as "no information" rather than "error".
        default: return ChatColors.secondaryText
        }
    }

    static func elapsedLabel(_ seconds: Int) -> String {
        seconds >= 60 ? "\(seconds / 60)m \(seconds % 60)s" : "\(seconds)s"
    }

    // MARK: - Retry affordance [T-helper-retry-affordance]

    /// The finished statuses whose card offers the manual refresh button.
    ///
    /// `cancelled` belongs here even though the runner never retries it by
    /// itself: a cancellation is a decision the user can revisit, and the
    /// button resumes the existing child transcript (see
    /// `HelperRunner.resumeInterruptedHelper`) instead of re-sending whatever
    /// was cancelled. `no_deliverable` deliberately stays out — nothing broke
    /// there, and a retry would re-run a loop that already ended cleanly.
    static let manuallyRetryableStatuses: Set<String> = [
        "interrupted", "failed", "timeout", "cancelled",
    ]

    /// Whether `info` should offer the refresh button, given whether there is a
    /// child session left to resume.
    ///
    /// The only gate is honesty: with no child session there is no transcript
    /// to continue (a lost queue entry, a delegation refused before it
    /// started), so no button. Otherwise every finished status in
    /// `manuallyRetryableStatuses` offers it.
    ///
    /// The payload's `retryable` flag is NOT consulted. That flag answers "may
    /// the APP retry this on its own?", and its boundary (transient timeout /
    /// rate limit / 503 only) is about automatic replay. A press is the user
    /// deciding, which is allowed for every status here — including the auth
    /// and permanent-4xx failures that never auto-retry.
    ///
    /// `retry_state == "automatic"` is NOT a gate either. That marker is
    /// persisted with the failure payload so the card can read "Safely
    /// retrying" during the automatic backoff; nothing removes it if the app
    /// is killed, if the parent view model is evicted before the delayed task
    /// fires, or if the process merely restarts. Gating on it left a card
    /// reading "Safely retrying" forever with no way out. While a backoff is
    /// genuinely pending a press is still safe: both the automatic task and
    /// the button end at `claimHelperResume`, and whichever does not get the
    /// claim either finds the job already live (no-op) or is refused with
    /// "already being resumed", which re-enables the button.
    static func canRetryManually(_ info: HelperBlockInfo, hasChildSession: Bool) -> Bool {
        guard hasChildSession else { return false }
        // A timeout detected by the UI may race with a still-live child. Keep
        // Retry hidden until the real Stop path ends that run; otherwise
        // resumeInterruptedHelper would simply refuse the active child.
        guard info.retryState != "ui_timeout_waiting_stop" else { return false }
        guard case .finished(let status, _, _, _, _, _, _, _) = info.phase else { return false }
        return manuallyRetryableStatuses.contains(status)
    }

    /// Startup gets a generous grace period: resolving the model, creating a
    /// child session and loading its transcript normally take seconds, while
    /// 45 seconds catches a wedged launch without flagging a slow device.
    static let startingStallAfter: TimeInterval = 45

    /// A helper block is active only after the tool invocation leaves its
    /// argument-streaming state. Background `delegate_task` returns a successful
    /// tool_result containing `status: running`, so `.success` is valid here too.
    private static func helperInvocationStarted(_ block: AssistantBlock) -> Bool {
        switch block.toolStatus {
        case .some(.running), .some(.success): return true
        case .some(.streaming), .some(.failed), .some(.cancelled), .none: return false
        }
    }

    /// The time available for a child to produce a result is the same budget
    /// HelperRunner enforces, plus its documented wrap-up turn grace. Keep the
    /// UI backstop aligned with that policy rather than inventing another limit.
    static func helperTimeout(for block: AssistantBlock) -> TimeInterval? {
        guard let minutes = budgetMinutes(for: block), minutes > 0 else { return nil }
        return TimeInterval(minutes * 60) + AIChatViewModel.helperWrapUpGraceSeconds
    }

    /// A registry record is matched first by the child session, then by the
    /// parent tool-use id. The latter covers the short `.pending` interval
    /// before HelperRunner has attached a child session id to the job.
    @MainActor
    static func hasLiveHelperJob(for block: AssistantBlock, childId: String? = nil) -> Bool {
        liveHelperJob(for: block, childId: childId) != nil
    }

    /// The exact active helper job for a block, including its pending period
    /// before a child session is attached to the job.
    @MainActor
    static func liveHelperJob(for block: AssistantBlock, childId: String? = nil) -> AgentJob? {
        AgentJobRegistry.shared.list().first { job in
            guard job.state == .running || job.state == .pending,
                  case .childOfCurrent(_, let parentToolUseId) = job.target else { return false }
            if let childId, job.runSessionId == childId { return true }
            return block.toolUseId != nil && parentToolUseId == block.toolUseId
        }
    }

    /// Whether the child itself is still processing. This is a second source
    /// of truth for the brief interval where the job registry was lost or has
    /// not yet received its loop-end notification; Stop remains real there,
    /// and Retry is suppressed because `resumeInterruptedHelper` would no-op.
    @MainActor
    static func hasLiveHelperProcess(childId: String?) -> Bool {
        guard let childId else { return false }
        return ViewModelCache.shared.get(for: childId)?.isProcessing == true
    }

    /// [T-helper-retry-affordance] A block that still reads as active but has
    /// no live child job behind it. A missing registry job is enough to mark a
    /// running block as interrupted; `.starting` gets the 45-second launch
    /// grace because model resolution/session loading can briefly precede
    /// registry registration. A timed-out startup is stalled even if a job
    /// record still exists, so the UI can surface the real Stop control.
    @MainActor
    static func isStalledRun(_ info: HelperBlockInfo, block: AssistantBlock,
                             childId: String?, now: Date = Date()) -> Bool {
        // `.streaming` means the model is still emitting tool arguments; it is
        // not a launched helper and must not age into a false timeout. Background
        // delegates do have `.success` tool status while their JSON says running.
        guard info.isRunning, helperInvocationStarted(block) else { return false }
        let hasJob = hasLiveHelperJob(for: block, childId: childId)
        let hasProcess = hasLiveHelperProcess(childId: childId)
        if case .starting = info.phase {
            guard let startedAt = block.toolStartTime else {
                // Reloaded active records do not retain `toolStartTime`. When
                // the registry also has no backing job, this is an orphan,
                // not a fresh launch — reconciliation will finish it below.
                return !hasJob && !hasProcess
            }
            return now.timeIntervalSince(startedAt) >= startingStallAfter && !hasJob && !hasProcess
        }
        return !hasJob && !hasProcess
    }

    /// Convert an orphaned or over-budget card to a terminal failure, so it
    /// cannot spin forever as "starting" / "running". A live timed-out child
    /// remains stoppable; a missing registry entry is only failed when the VM
    /// itself is no longer processing. No guessed elapsed/turn counts are
    /// written into the payload (the detail digest only shows observed facts).
    @MainActor
    @discardableResult
    static func reconcileStalledRun(_ info: HelperBlockInfo, block: AssistantBlock,
                                    childId: String?, now: Date = Date()) -> Bool {
        if !info.isRunning {
            // Keep Retry hidden only while the timed-out work can still be
            // stopped. Once it is truly gone, release the marker and let the
            // normal manual safe-resume gate decide whether Retry is possible.
            guard info.retryState == "ui_timeout_waiting_stop",
                  !hasLiveHelperJob(for: block, childId: childId),
                  !hasLiveHelperProcess(childId: childId),
                  var payload = AIChatViewModel.parseDelegateResult(block.content) else { return false }
            payload.removeValue(forKey: "retry_state")
            guard let data = try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys]),
                  let json = String(data: data, encoding: .utf8) else { return false }
            block.content = json
            return true
        }
        // Do not timeout a delegate_tool while its input arguments are still
        // streaming from the model. The helper begins only after that block
        // transitions to `.running` and HelperRunner is entered.
        guard helperInvocationStarted(block) else { return false }
        let isStarting: Bool = { if case .starting = info.phase { return true }; return false }()
        let liveJob = liveHelperJob(for: block, childId: childId)
        let hasLiveJob = liveJob != nil
        // Running jobs use the registry's actual start time. On a reloaded
        // transcript, an orphaned `.running` result may have no in-memory tool
        // timestamp; absence of its registry job is still sufficient evidence
        // to finish it as interrupted without inventing an elapsed duration.
        let start = isStarting ? block.toolStartTime : (liveJob?.startedAt ?? block.toolStartTime)
        let elapsed = start.map { now.timeIntervalSince($0) }
        let startupTimedOut = isStarting && (elapsed.map { $0 >= startingStallAfter } ?? false)
        let runTimedOut = !isStarting && (helperTimeout(for: block).flatMap { budget in
            elapsed.map { $0 >= budget }
        } ?? false)
        let hasLiveProcess = hasLiveHelperProcess(childId: childId)
        // Missing registry records mean a running child was lost. A `.starting`
        // block gets its same 45-second launch grace before a missing job is
        // treated as evidence; an extant but over-budget job becomes a failed
        // card with a real Stop action rather than remaining "starting".
        let missingJobExpired = !hasLiveJob && (isStarting
            ? (elapsed.map { $0 >= startingStallAfter } ?? true)
            : true)
        // A pending job is still in asynchronous setup and cannot be cancelled
        // by the registry's existing child-stop API. The card may report that
        // startup exceeded its grace, but it shows no Stop until there is an
        // actual running job/process; Retry remains gated on every live job.
        guard missingJobExpired || startupTimedOut || runTimedOut else { return false }

        let didTimeOut = startupTimedOut || runTimedOut
        let missingRunningJob = missingJobExpired && !isStarting && !didTimeOut
        // A vanished registry record after a confirmed run is interruption,
        // not a fabricated execution failure. A startup/budget expiry is a
        // timeout; other orphaned starts use the generic failure label.
        let terminalStatus = missingRunningJob ? "interrupted" : "failed"
        let reason = didTimeOut ? AppLocalized("Timed out")
            : (missingRunningJob ? AppLocalized("Interrupted") : AppLocalized("Failed"))
        var payload = AIChatViewModel.parseDelegateResult(block.content) ?? [:]
        payload.merge([
            "ok": false,
            "status": terminalStatus,
            "error_kind": reason,
            "error_detail": reason,
            "retryable": false,
            "ui_timeout_reconciled": didTimeOut,
        ]) { _, new in new }
        // Keep reconciliation alive while any registry job remains. A `.pending`
        // setup job is not stoppable yet (no child VM), so no button is shown;
        // if it reaches `.running`, the next refresh reveals the real Stop
        // action. This marker also blocks Retry while resume would be a no-op.
        if hasLiveJob || hasLiveProcess {
            payload["retry_state"] = "ui_timeout_waiting_stop"
        }
        if let childId { payload["child_session_id"] = childId }
        if let toolUseId = block.toolUseId { payload["parent_tool_use_id"] = toolUseId }
        if let data = try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys]),
           let json = String(data: data, encoding: .utf8) {
            block.content = json
            block.toolStatus = .failed(message: reason)
            return true
        }
        return false
    }

    /// A stop is offered only when its registry or child-process action can
    /// reach something live. In particular, `.starting` without either is
    /// reconciled to a terminal state instead of showing a decorative button.
    @MainActor
    static func canStopHelper(block: AssistantBlock, childId: String?) -> Bool {
        let job = liveHelperJob(for: block, childId: childId)
        // The runner's `.pending` phase includes uninterruptible async setup.
        // Even if the child VM has just started, cancelling it here can race
        // with `markRunning` and produce a ghost job, so do not surface Stop.
        if job?.state == .pending { return false }
        if let job { return job.state == .running && job.runSessionId != nil }
        // Registry-missing child process: direct cancel is the only real action.
        return hasLiveHelperProcess(childId: childId)
    }

    /// Retry must not be offered while ANY real registry job remains active,
    /// including pending setup: the shared resume path refuses that child.
    @MainActor
    static func canRetryHelper(_ info: HelperBlockInfo, block: AssistantBlock,
                               childId: String?) -> Bool {
        guard !hasLiveHelperJob(for: block, childId: childId),
              !hasLiveHelperProcess(childId: childId) else { return false }
        return canRetryManually(info, hasChildSession: childId != nil)
    }

    /// Reuse the registry's sibling-aware user-stop path when the child session
    /// exists. Before that point, cancel the actual pending registry job and
    /// mute the parent callback so a late result cannot restart the delegation.
    @MainActor
    @discardableResult
    static func stopHelper(block: AssistantBlock, childId: String?) -> Bool {
        let job = liveHelperJob(for: block, childId: childId)
        // Match visibility gate: no cancellation API owns the asynchronous
        // pre-running setup task, and cancelling the child there races with
        // the runner's next `markRunning` call.
        if job?.state == .pending { return false }
        let resolvedChildId = childId ?? job?.runSessionId
        if let resolvedChildId {
            let stopped = AgentJobRegistry.shared.stopSubAgentByUser(
                childSessionId: resolvedChildId, reason: "user stopped this sub agent")
            if stopped > 0 { return true }
            if let child = ViewModelCache.shared.get(for: resolvedChildId), child.isProcessing {
                child.cancel()
                if let job {
                    AgentJobRegistry.shared.cancel(jobId: job.id,
                                                  reason: "user stopped this sub agent", silent: true)
                }
                return true
            }
        }
        // A pending job without a child VM cannot be stopped by the existing
        // cancellation APIs. Do not render a button that would be a no-op.
        guard let job, job.state == .running, job.runSessionId != nil else { return false }
        if case .childOfCurrent(let parentId, _) = job.target {
            ViewModelCache.shared.get(for: parentId)?.muteDelegationResults(reason: "user stopped this sub agent")
        }
        AgentJobRegistry.shared.cancel(jobId: job.id, reason: "user stopped this sub agent", silent: true)
        return true
    }

    /// Seconds represented by a running card's "m:ss" clock. nil when the clock
    /// is absent or malformed — a duration is never guessed.
    static func elapsedSeconds(fromRunningClock clock: String) -> Int? {
        let parts = clock.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 2,
              let minutes = Int(parts[0]), let seconds = Int(parts[1]),
              minutes >= 0, seconds >= 0, seconds < 60 else { return nil }
        return minutes * 60 + seconds
    }

    /// Minutes this run was given, by the detail card's rule: the payload's
    /// recorded `budget_minutes` first, then the delegation's requested
    /// `max_minutes` clamped like the runner, then the runner's default. nil
    /// when neither a recorded value nor the original arguments are present.
    static func budgetMinutes(for block: AssistantBlock) -> Int? {
        let args = SubAgentTaskArgs.parse(block.toolInputArgs)
        let recorded: Int? = {
            guard let v = AIChatViewModel.parseDelegateResult(block.content)?["budget_minutes"] else { return nil }
            return (v as? Int) ?? (v as? Double).map { Int($0) }
        }()
        return SubAgentTimeBudget.minutes(recorded: recorded, requested: args?.maxMinutes, hasArgs: args != nil,
                                          defaultMinutes: AIChatViewModel.helperDefaultMinutes,
                                          maxMinutes: AIChatViewModel.helperMaxMinutes)
    }

    /// [T-helper-retry-affordance] The gray, non-interactive notice shown for a
    /// **live** running helper that has used at least 80% of its time budget:
    /// "Over 80 percent of its time budget used — still running".
    ///
    /// This is the honest answer to "the run is taking long, can I retry?": the
    /// card cannot restart a live job (the safe resume entry point refuses a
    /// running/pending child), so it says the run is running long instead of
    /// offering a button that does nothing. A stalled run gets the refresh
    /// button; a finished run gets its status. Not shown while `.starting`, or
    /// when either the elapsed time or the budget is unknown.
    static func runningTimeHint(for block: AssistantBlock, info: HelperBlockInfo) -> String? {
        guard case .running(_, _, let clock) = info.phase,
              let elapsed = elapsedSeconds(fromRunningClock: clock),
              let budgetMin = budgetMinutes(for: block), budgetMin > 0,
              elapsed * 5 >= budgetMin * 60 * 4 else { return nil }
        return AppLocalized("Over 80 percent of its time budget used — still running")
    }
}

/// Shared accent for every helper surface (capsule, sheet header, block).
enum HelperAccent {
    /// [T-agent-accent-color] Electric violet — reads as "AI / tech" without
    /// colliding with the app's semantic hues (red = stop/error, green =
    /// done, yellow = warning/timeout, system blue = thinking). Slightly
    /// deeper in light mode for contrast on the light card, lifted in dark
    /// mode so it stays luminous on near-black.
    static let color = Color(UIColor { tc in
        tc.userInterfaceStyle == .dark
            ? UIColor(red: 0.64, green: 0.52, blue: 1.00, alpha: 1)   // #A385FF
            : UIColor(red: 0.45, green: 0.30, blue: 0.93, alpha: 1)   // #734DED
    })
    /// Glyph with its own circular background — for places that draw the
    /// icon bare (detail header, tool sheet nav bar). [T-agent-icon]
    static let icon = "person.2.circle.fill"
    /// Plain glyph for places that already sit it on a filled circle.
    static let glyph = "person.2.fill"

    /// [T-agent-toolname-display] A wire tool name made presentable:
    /// `shell_execute` -> "Shell execute", `browser-use` -> "Browser use".
    ///
    /// Only for display. Every lookup (icons, matching) keeps using the raw
    /// name — this is the last step before the text reaches a label.
    static func displayName(forTool name: String) -> String {
        let spaced = name.replacingOccurrences(of: "_", with: " ")
                         .replacingOccurrences(of: "-", with: " ")
        guard let first = spaced.first else { return spaced }
        return first.uppercased() + spaced.dropFirst()
    }

    /// SF Symbol for a child's tool name — the same vocabulary
    /// ToolLiveSheet.toolIcon uses for the parent's own blocks.
    static func symbol(forTool name: String) -> String {
        switch name {
        case "shell_execute": return "terminal"
        case "file_read", "read_file": return "doc.text"
        case "file_write", "write_file": return "doc.text.fill"
        case "file_edit", "edit_file": return "square.and.pencil"
        case "browser_use": return "globe"
        case "read_image": return "photo"
        case "memory": return "brain.head.profile"
        case SubAgentDefinition.toolName: return glyph
        case "web_search": return "magnifyingglass"
        default: return "wrench.and.screwdriver"
        }
    }
}

// MARK: - Manual retry control [T-helper-retry-affordance]

/// The one UI-side entry point for a manual sub agent retry.
///
/// It resolves the child session behind a block (the live in-memory link
/// first, then the id carried by the persisted result JSON), rebuilds the
/// parent view model if it was evicted, and hands off to
/// `AIChatViewModel.resumeInterruptedHelper`. That function claims the child
/// (`AgentJobRegistry.claimHelperResume`), refuses concurrent resumptions, and
/// continues the existing child transcript — nothing here re-sends the
/// original delegation or any HTTP request.
///
/// A press is offered for `failed`, `timeout`, `cancelled` and `interrupted`
/// regardless of the payload's `retryable` flag: that flag describes the APP's
/// automatic-retry policy (transient failures only, at most twice, 2s/5s
/// backoff). A press is the user deciding to try again — including after an
/// auth failure, a permanent 4xx, or a cancellation they want to revisit.
enum HelperManualRetry {
    enum Phase: Equatable {
        case starting, queued, running, ended(job: String, status: String)

        var busy: Bool {
            if case .ended = self { return false }
            return true
        }

        var label: String {
            switch self {
            case .starting: return AppLocalized("Starting…")
            case .queued: return AppLocalized("Queued")
            case .running: return AppLocalized("Retrying") + " · " + AppLocalized("Running")
            case .ended(_, let status):
                if status == "done" { return AppLocalized("Retry complete") }
                if status == "interrupted" { return AppLocalized("Interrupted") }
                return AgentCallback.localizedStatus(status)
            }
        }
    }

    /// The XML envelope and synthetic blocks are historical snapshots. Resolve
    /// their newer attempt by child ID, not the synthetic block's random UUID.
    /// Never turn a persisted `running` record into a phantom live job.
    @MainActor static func phase(child: String, previousJob: String?, parent: String?) -> Phase? {
        let registry = AgentJobRegistry.shared
        if registry.queuedHelperResume(child) { return .queued }
        if let job = registry.runningHelperJob(child: child), parent == nil || job.target.parentSessionId == parent {
            return .running
        }
        if registry.startingHelperResume(child) { return .starting }
        guard let record = SubAgentTerminationStore.shared.record(for: child),
              parent == nil || record.parentSessionId == parent,
              record.jobId != previousJob || record.reason == .completed else { return nil }
        let status: String
        switch record.reason {
        case .completed: status = "done"
        case .timeout: status = "timeout"
        case .cancelled: status = "cancelled"
        case .toolError, .modelError: status = "failed"
        case .interrupted, .running: status = "interrupted"
        }
        return .ended(job: record.jobId, status: status)
    }

    /// Child session this block belongs to. A live block carries the link in
    /// memory; a reloaded one only has the result JSON.
    static func childSessionId(of block: AssistantBlock) -> String? {
        block.helperChildSessionId
            ?? (AIChatViewModel.parseDelegateResult(block.content)?["child_session_id"] as? String)
    }

    /// - Returns: nil when the resume started (or the job is already live), or
    ///   a short reason it was refused.
    @MainActor
    static func resume(childId: String, expectedParent: String?, expectedJob: String?) async -> String? {
        // The parent id comes from the CHILD SESSION ROW, not from the
        // environment: each cell is its own UIHostingConfiguration, a fresh
        // SwiftUI hierarchy that AIChatView's .environment does not reach
        // (see CollectionViewMessageListV3's note on that), so
        // @Environment(\.chatSessionId) would be nil here and the button
        // would silently do nothing.
        guard let child = await ChatStore.shared.getSession(childId),
              let parentSid = child.parentSessionId,
              expectedParent == nil || expectedParent == parentSid,
              await ChatStore.shared.sessionExists(id: parentSid) else {
            AppLogger(category: "HelperBlockView").warning("[agent] retry: no parent for child \(childId.prefix(8))")
            return "no parent conversation for that sub agent"
        }
        // getOrCreate, not get: the parent's view model may have been evicted
        // since the app relaunched, and the retry has to work from a transcript
        // the user is looking at either way.
        let (parent, fresh) = ViewModelCache.shared.getOrCreate(for: parentSid)
        if fresh { await parent.loadSession() }
        guard parent.sessionId == parentSid, parent.remoteDeviceId == nil, !Task.isCancelled else {
            return "the conversation changed"
        }
        let why = await parent.resumeInterruptedHelper(childSessionId: childId, expectedJobId: expectedJob, manual: true)
        return why
    }
}

/// [T-helper-retry-affordance] The refresh circle: `arrow.clockwise` in the
/// helper accent colour. Shared by the classic helper card and the compact
/// Claude-style agent row so both offer the same action for the same states
/// through `HelperManualRetry`.
struct HelperRetryButton: View {
    let block: AssistantBlock
    /// True for an `interrupted` run ("Resume sub agent"), false for a failed,
    /// timed-out or cancelled one ("Retry sub agent").
    let isResume: Bool
    var diameter: CGFloat = 24
    var parentSessionId: String? = nil
    var onStarted: (() -> Void)? = nil

    /// Set the moment the button is tapped so it cannot be pressed twice while
    /// the resume is in flight. The registry's per-child claim is the real
    /// guard; this is only the drawing state.
    @State private var revision: UInt = 0

    private var phase: HelperManualRetry.Phase? {
        _ = revision
        guard let child = HelperManualRetry.childSessionId(of: block) else { return nil }
        return HelperManualRetry.phase(child: child,
                                       previousJob: AIChatViewModel.parseDelegateResult(block.content)?["job_id"] as? String,
                                       parent: parentSessionId)
    }

    var body: some View {
        let current = phase
        let resuming = current?.busy == true
        let complete: Bool = { if case .ended(_, "done")? = current { return true }; return false }()
        Button { retry() } label: {
            ZStack {
                Circle().fill(complete ? Color.green : HelperAccent.color.opacity(resuming ? 0.12 : 1))
                    .frame(width: diameter, height: diameter)
                if resuming {
                    ProgressView().controlSize(.small).tint(HelperAccent.color)
                } else {
                    Image(systemName: complete ? "checkmark" : CompatSymbol.resolve("arrow.clockwise"))
                        .font(.system(size: diameter * 0.46, weight: .bold))
                        .foregroundColor(.white)
                }
            }
            .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .disabled(resuming || complete)
        .accessibilityLabel(Text((resuming || complete) ? (current?.label ?? "") : AppLocalized(isResume ? "Resume sub agent" : "Retry sub agent")))
        .accessibilityIdentifier("helperRetryButton")
        .onReceive(NotificationCenter.default.publisher(for: AgentJobRegistry.helperRetryChanged)) { notice in
            guard let child = notice.object as? String, child == HelperManualRetry.childSessionId(of: block) else { return }
            revision &+= 1
        }
    }

    private func retry() {
        guard let child = HelperManualRetry.childSessionId(of: block) else { return }
        let registry = AgentJobRegistry.shared
        let last = SubAgentTerminationStore.shared.record(for: child)
        guard last?.reason != .completed else {
            MinisToast.show(AppLocalized("This sub agent has already finished."))
            return
        }
        guard registry.beginManualHelperStart(child) else { return }
        let expectedJob = last?.jobId ?? (AIChatViewModel.parseDelegateResult(block.content)?["job_id"] as? String)
        Task { @MainActor in
            defer { registry.endManualHelperStart(child) }
            let why = await HelperManualRetry.resume(childId: child, expectedParent: parentSessionId, expectedJob: expectedJob)
            if let why {
                AppLogger(category: "HelperBlockView").warning("[agent] retry refused — \(why)")
                MinisToast.show(AppLocalized("Could not restart this sub agent. Check the conversation and model, then try again."))
            } else {
                onStarted?()
            }
        }
    }
}

// MARK: - Inline block

struct HelperBlockView: View {
    @ObservedObject var block: AssistantBlock
    @Binding var detailBlock: AssistantBlock?
    @State private var pulse = false

    private var info: HelperBlockInfo { HelperBlockInfo.parse(block) }

    /// Child session behind this card: the live in-memory link first, then the
    /// id carried by the persisted result JSON. Same lookup the retry uses.
    private var helperChildId: String? { HelperManualRetry.childSessionId(of: block) }

    /// [T-in-chat-search] Set by the list cell; lets the title and status
    /// line carry search highlights.
    @Environment(\.chatSearchMessageId) private var searchMessageId

    /// [T-sub-agents-badge] The card's top-left chip: the generic label while
    /// the delegation starts up, the sub agent's own name once it is running.
    /// Both the built-in and a custom definition are named — the built-in's
    /// display name is a real name the user chose to see, not noise.
    private func badgeLabel(_ info: HelperBlockInfo) -> String {
        guard let n = info.agent?.trimmingCharacters(in: .whitespacesAndNewlines), !n.isEmpty else {
            return AppLocalized("Agent")
        }
        return n == SubAgentDefinition.builtInName ? AppLocalized("General Sub Agent") : n
    }

    var body: some View {
        let info = self.info
        // [T-agent-block-height] ~25% taller than the first cut (46 → 58 pt)
        // with the extra going into line spacing, not just padding — the
        // two text lines sat too tight against each other.
        HStack(alignment: .center, spacing: 12) {
            leadingIcon(info)
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 6) {
                    // [T-sub-agents-badge] Generic "Agent" while the
                    // delegation is starting; the sub agent's own name once
                    // the child is confirmed running. Named too early the
                    // badge would appear and then change, which reads as a
                    // glitch — HelperRunner sets the name at `markRunning`.
                    Text(badgeLabel(info))
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundColor(HelperAccent.color)
                        .padding(.horizontal, 5).padding(.vertical, 1)
                        .background(HelperAccent.color.opacity(0.15))
                        .clipShape(Capsule())
                    SearchHighlightText(info.title, blockId: block.id, field: .title, messageId: searchMessageId)
                        .font(.system(size: 13, weight: .medium))
                        .foregroundColor(ChatColors.primaryText)
                        .lineLimit(1)
                }
                secondLine(info)
                // [T-helper-retry-affordance] A genuinely live run gets a gray
                // notice instead of a refresh button once it has used 80% of
                // its time budget; see `runningTimeHint`.
                if let hint = runningTimeHint(info) {
                    Text(hint)
                        .font(.system(size: 10))
                        .foregroundColor(ChatColors.tertiaryText)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("helperRunningTimeHint")
                }
            }
            Spacer(minLength: 4)
            // [T-helper-retry-affordance] The trailing control slot, one
            // primary action at a time. A run that still reads "running" but
            // has no live job behind it is stalled, and offers the refresh
            // beside Stop; a LIVE run deliberately offers no refresh (the
            // resume entry point would no-op) and shows the gray budget hint
            // above instead. A finished run offers the refresh alone when it
            // has a child transcript to continue. Once a retry starts the
            // block turns .running and the control slot follows it.
            if info.isRunning {
                if isStalledRun(info, childId: helperChildId), helperChildId != nil {
                    retryControl(info)
                }
                if canStopHelper(childId: helperChildId) {
                    stopControl(helperChildId)
                }
            } else if canStopHelper(childId: helperChildId) {
                // A time-budget backstop may have marked the card failed while
                // the child is still unwinding. Stop stays available until the
                // registry/process is actually gone; Retry stays hidden then.
                stopControl(helperChildId)
            } else if HelperBlockInfo.canRetryHelper(info, block: block, childId: helperChildId) {
                retryControl(info)
            }
            Image(systemName: CompatSymbol.resolve("chevron.right"))
                .font(.system(size: 11, weight: .semibold))
                .foregroundColor(ChatColors.tertiaryText)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .background(HelperAccent.color.opacity(0.07))
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .stroke(HelperAccent.color.opacity(0.35), lineWidth: 0.8)
        )
        .contentShape(RoundedRectangle(cornerRadius: 12))
        .onTapGesture { detailBlock = block }
        .onAppear { pulse = true }
        // Keep the card's state reconciled while it is visible. A five-second
        // cadence is responsive enough for the launch grace and run budget,
        // without adding a per-second timer to every transcript cell.
        .compatTask(id: block.id) {
            while !Task.isCancelled {
                let keepReconciling = await MainActor.run {
                    _ = HelperBlockInfo.reconcileStalledRun(
                        HelperBlockInfo.parse(block), block: block, childId: helperChildId)
                    let current = HelperBlockInfo.parse(block)
                    return current.isRunning || current.retryState == "ui_timeout_waiting_stop"
                }
                guard keepReconciling else { return }
                try? await Task.sleep(nanoseconds: 5_000_000_000)
            }
        }
        .accessibilityIdentifier("assistantDelegateBlock")
    }

    /// [T-helper-retry-affordance] A run whose block still says "running" but
    /// which nothing is driving any more — the process that owned the job is
    /// gone or the job was dropped. The criterion lives in
    /// `HelperBlockInfo.isStalledRun` so this card and `ClaudeAgentRow` agree:
    /// no `.running` / `.pending` registry job with this child session id.
    /// A genuinely live run returns false and gets the gray budget hint.
    @MainActor
    private func isStalledRun(_ info: HelperBlockInfo, childId: String?) -> Bool {
        HelperBlockInfo.isStalledRun(info, block: block, childId: childId)
    }

    @MainActor
    private func canStopHelper(childId: String?) -> Bool {
        HelperBlockInfo.canStopHelper(block: block, childId: childId)
    }

    /// [T-helper-retry-affordance] The gray long-running notice, ONLY for a
    /// genuinely live run: a stalled run gets the refresh button instead, and
    /// a finished run gets its status text. See
    /// `HelperBlockInfo.runningTimeHint` for the 80%-of-budget rule.
    @MainActor
    private func runningTimeHint(_ info: HelperBlockInfo) -> String? {
        guard info.isRunning,
              !isStalledRun(info, childId: helperChildId) else { return nil }
        return HelperBlockInfo.runningTimeHint(for: block, info: info)
    }

    /// [T-helper-block-stop-button] Classic stop-recording look: red disc with
    /// a white rounded square cut out of it.
    private func stopControl(_ childId: String?) -> some View {
        Button {
            // [T-sub-agents-stop-silent] Go through the registry, not
            // straight to the child's `cancel()`. Stopping the child
            // alone leaves the job running, so the backstop observer
            // (`sessionLoopDidEnd`) finishes it — with `then` intact,
            // which posts a "cancelled" callback into the parent. The
            // parent then reads a failed sub-task and re-delegates it,
            // which is exactly the restart the user pressed Stop to
            // prevent. Cancelling through the registry stops the child
            // AND drops that callback in one step.
            // [T-stop-sibling-subagent] Cancel the whole sibling set,
            // not just this child. A turn that fanned out into several
            // agents keeps running if only one is stopped: the siblings
            // report in, the parent reads a completed sub-task and
            // delegates a fresh one — the user pressed Stop and watched
            // a new agent start (real case 2026-09-07 19:59:08).
            // Mute + cancel siblings live in the registry, shared with
            // the child's own page ([T-subagent-stop-from-own-page]).
            _ = HelperBlockInfo.stopHelper(block: block, childId: childId)
        } label: {
            ZStack {
                Circle().fill(Color.red).frame(width: 24, height: 24)
                RoundedRectangle(cornerRadius: 2).fill(Color.white).frame(width: 9, height: 9)
            }
            .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(LKey("Stop agent"))
        .accessibilityIdentifier("helperStopButton")
    }

    /// [T-helper-retry-affordance] The refresh: resume the run the card is
    /// showing. "Retry" for a run that ended badly, "Resume" for one the app
    /// lost mid-flight — the same call either way, because both continue the
    /// existing child transcript ([T-sub-agents-resume]). The circle itself is
    /// shared with `ClaudeAgentRow`; only its diameter differs.
    private func retryControl(_ info: HelperBlockInfo) -> some View {
        HelperRetryButton(block: block, isResume: info.isInterrupted, diameter: 24)
    }

    @ViewBuilder
    private func leadingIcon(_ info: HelperBlockInfo) -> some View {
        ZStack {
            Circle().fill(HelperAccent.color.opacity(0.15)).frame(width: 34, height: 34)
            if info.isRunning {
                ReattachingSpinner(size: 15, lineWidth: 2, color: HelperAccent.color)
            } else if case .finished(let status, _, _, _, _, _, _, _) = info.phase {
                // Queued is not a failure — it is waiting its turn, and an
                // exclamation mark read as something having gone wrong. Pause
                // matches the accent colour `statusColor` already gives it.
                Image(systemName: CompatSymbol.resolve(Self.finishedGlyph(status)))
                    .font(.system(size: 13, weight: .bold))
                    .foregroundColor(HelperBlockInfo.statusColor(status))
            } else {
                Image(systemName: CompatSymbol.resolve(HelperAccent.glyph)).font(.system(size: 13)).foregroundColor(HelperAccent.color)
            }
        }
    }

    /// Glyph for a block that is no longer running: done, waiting, or wrong.
    private static func finishedGlyph(_ status: String) -> String {
        switch status {
        case "completed": return "checkmark"
        // [T-subagent-no-deliverable-status] Spelled out rather than left to
        // `default`: this status must never drift back to a checkmark, and the
        // whole point of the fix is that the glyph disagrees with "done".
        case "no_deliverable": return "exclamationmark"
        case "queued": return "pause.fill"
        // Not paused — it will never resume on its own.
        case "queue_lost": return "exclamationmark"
        default: return "exclamationmark"
        }
    }

    @ViewBuilder
    private func secondLine(_ info: HelperBlockInfo) -> some View {
        switch info.phase {
        case .starting:
            Text(AppLocalized("starting")).font(.system(size: 11)).foregroundColor(ChatColors.secondaryText)
        case .running(let tool, let activity, let clock):
            HStack(spacing: 6) {
                if let tool {
                    HStack(spacing: 3) {
                        Image(systemName: CompatSymbol.resolve(HelperAccent.symbol(forTool: tool))).font(.system(size: 10, weight: .semibold))
                        Text(HelperAccent.displayName(forTool: tool)).font(.system(size: 11, weight: .semibold))
                    }
                    .foregroundColor(HelperAccent.color)
                    .lineLimit(1)
                    .fixedSize()
                }
                // [T-agent-inline-activity-first] No model name on this line
                // while the agent runs: what it is DOING is the useful part,
                // and the model text was squeezing it to an ellipsis on a
                // 3-agent screen ("Browser use · Cl…t 5 · 读取 iPho… · 0:49").
                // The model stays one tap away on the detail card, and the
                // finished row below still shows it — there the activity is
                // over and the space is free.
                Group {
                    if activity.isEmpty {
                        Text(AppLocalized("working…"))
                    } else {
                        SearchHighlightText(activity, blockId: block.id, field: .activity, messageId: searchMessageId)
                    }
                }
                .font(.system(size: 11)).foregroundColor(ChatColors.secondaryText).lineLimit(1)
                if !clock.isEmpty {
                    Text(clock).font(.system(size: 11, design: .monospaced)).foregroundColor(ChatColors.tertiaryText)
                        .fixedSize()
                }
            }
        case .finished(let status, let tier, _, let elapsed, _, let escalation, let background, _):
            // [T-helper-block-height] One line, like .starting and .running:
            // the block must not grow when the run finishes (the result
            // summary lives in the detail card / transcript, not here).
            // [T-agent-model-identity] Status, tier and elapsed are fixed;
            // the model text is the one flexible member and truncates in
            // the middle, so "Done · primary · … · 8s" always fits one line.
            HStack(spacing: 6) {
                SearchHighlightText(info.statusText, blockId: block.id, field: .activity, messageId: searchMessageId)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundColor(HelperBlockInfo.statusColor(status))
                    .fixedSize()
                // [T-sub-agents-badge] No agent chip here: the badge above
                // already names the agent for the whole card, and repeating it
                // after "Done" only crowded out the model name — which is the
                // one thing this line exists to show.
                if let tier = HelperBlockInfo.tierLabel(info.model, fallback: tier) {
                    Text(tier)
                        .font(.system(size: 9, weight: .semibold, design: .monospaced))
                        .padding(.horizontal, 4).padding(.vertical, 1)
                        .background(ChatColors.secondaryBg)
                        .clipShape(Capsule())
                        .fixedSize()
                }
                if let model = info.model, let line = model.compactLine() {
                    Text(line)
                        .font(.system(size: 11))
                        .foregroundColor(model.hasEffective ? ChatColors.secondaryText : ChatColors.tertiaryText)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .layoutPriority(-1)
                }
                if let elapsed {
                    Text(HelperBlockInfo.elapsedLabel(elapsed))
                        .font(.system(size: 11, design: .monospaced)).foregroundColor(ChatColors.tertiaryText)
                        .fixedSize()
                }
                if escalation {
                    Image(systemName: CompatSymbol.resolve("arrow.up.circle")).font(.system(size: 11)).foregroundColor(.orange)
                }
                if background {
                    Image(systemName: CompatSymbol.resolve("arrow.turn.down.left")).font(.system(size: 10)).foregroundColor(ChatColors.tertiaryText)
                }
            }
        }
    }
}

// MARK: - Floating bar thumbnail (100×65)

struct HelperThumbnailView: View {
    @ObservedObject var block: AssistantBlock

    var body: some View {
        let info = HelperBlockInfo.parse(block)
        // [T-agent-model-identity] One extra 6 pt line — "tier · model" —
        // in every phase; the title gives up its second line to make room,
        // so the 100×65 frame never clips.
        let modelLine: String? = {
            var parts: [String] = []
            if let t = HelperBlockInfo.tierLabel(info.model, fallback: { if case .finished(_, let tier, _, _, _, _, _, _) = info.phase { return tier }; return nil }()) {
                parts.append(t)
            }
            // A long tier ("sub → primary") leaves less room: shorten the
            // model itself rather than let the whole line truncate mid-tier.
            let tierLen = parts.first?.count ?? 0
            if let m = info.model?.thumbnailLine(max: tierLen > 8 ? 11 : 16) { parts.append(m) }
            return parts.isEmpty ? nil : parts.joined(separator: " · ")
        }()
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 3) {
                Image(systemName: CompatSymbol.resolve(HelperAccent.glyph)).font(.system(size: 7, weight: .bold))
                Text(AppLocalized("Agent")).font(.system(size: 6, weight: .bold))
            }
            .foregroundColor(HelperAccent.color)
            Text(info.title).font(.system(size: 7, weight: .semibold)).foregroundColor(.white)
                .lineLimit(modelLine == nil ? 2 : 1)
            Spacer(minLength: 0)
            switch info.phase {
            case .starting:
                Text(AppLocalized("starting")).font(.system(size: 6)).foregroundColor(.white.opacity(0.7))
            case .running(let tool, let activity, let clock):
                if let tool {
                    HStack(spacing: 2) {
                        Image(systemName: CompatSymbol.resolve(HelperAccent.symbol(forTool: tool))).font(.system(size: 6, weight: .bold))
                        Text(HelperAccent.displayName(forTool: tool)).font(.system(size: 6, weight: .semibold))
                    }
                    .foregroundColor(HelperAccent.color)
                    .lineLimit(1)
                }
                Text([activity, clock].filter { !$0.isEmpty }.joined(separator: " · "))
                    .font(.system(size: 6)).foregroundColor(.white.opacity(0.7)).lineLimit(1)
            case .finished(let status, _, _, let elapsed, _, _, _, _):
                Text([info.statusText, elapsed.map(HelperBlockInfo.elapsedLabel) ?? ""]
                        .filter { !$0.isEmpty }.joined(separator: " · "))
                    .font(.system(size: 6, weight: .semibold)).foregroundColor(HelperBlockInfo.statusColor(status))
                    .lineLimit(1)
            }
            if let modelLine {
                // [T-subagent-ui-honesty] A pinned group that could not be
                // routed gets a glyph here: at 6 pt there is no room for words,
                // and the model name alone made an ignored pin look like a
                // working one. The detail sheet carries the sentence.
                HStack(spacing: 2) {
                    if info.model?.modelGroupUnavailable == true {
                        Image(systemName: CompatSymbol.resolve("exclamationmark.triangle.fill"))
                            .font(.system(size: 6, weight: .bold))
                            .foregroundColor(.yellow.opacity(0.9))
                    }
                    Text(modelLine)
                        .font(.system(size: 6, design: .monospaced))
                        .foregroundColor(info.model?.hasEffective == true ? .white.opacity(0.85) : .white.opacity(0.6))
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                .accessibilityElement(children: .combine)
                .accessibilityLabel(
                    info.model?.modelGroupUnavailable == true
                        ? "\(modelLine) — " + AppLocalized("Pinned group unavailable — ran on the conversation's model")
                        : modelLine
                )
            }
        }
        .padding(5)
        .frame(width: 100, height: 65, alignment: .topLeading)
        .background(Color(white: 0.12))
    }
}

// MARK: - Tool live sheet content

// [T-agent-detail-card-container] Content of the tool sheet for an agent
// block — the SAME frame every other tool result gets (ToolLiveSheet nav bar
// + bottom bar) and the same card language inside: a title bar with its
// own background, a divider, and rounded, stroked content cards, exactly
// like fileEditorContent / browserContent. Cards, top to bottom:
//   1. header card — icon, task title, status · tier · elapsed in the bar;
//      a few key/value lines (model, times, delivery) in the body;
//   2. summary chips — tool calls and their outcome, turns, tokens, time left
//      of the budget ([T-subagent-detail-rich], SubAgentRunDetail.swift);
//   3. task card — what it was asked to do, and the context it was given,
//      each collapsed to a few lines;
//   4. current-tool card (running only) — the child's executing tool with
//      its icon, and what it is doing;
//   5. recent-tool-calls card — the last few calls with status and duration;
//   6. latest-screenshot card — the child's most recent browser/image
//      snapshot, when its session holds one;
//   7. latest-output card (running) / result card — what it last said, or
//      the deliverable, as Markdown;
//   8. actions card (running only) — a course correction, and Stop;
//   (the live conversation is reached from the sheet's top-right chat-bubble button).
// Used both for a delegate_task block reached inside ToolLiveSheet and for
// a tapped agent callback cell (synthetic block, see AgentCallbackDetailTarget).
struct HelperDetailCard: View {
    @ObservedObject var block: AssistantBlock
    @State private var latestImagePath: String?
    /// [R19.5] Latest screenshot decoded asynchronously through ThumbnailCache
    /// (never synchronous UIImage(contentsOfFile:) in `body`).
    @State private var latestScreenshotImage: UIImage?
    /// [T-subagent-detail-rich] What the child's session shows of the run;
    /// nil until that session has been read (and when there is none).
    @State private var digest: SubAgentRunDigest?
    @State private var clock = SubAgentRunClock()
    @State private var now = Date()

    private var childId: String? {
        block.helperChildSessionId
            ?? (AIChatViewModel.parseDelegateResult(block.content)?["child_session_id"] as? String)
    }

    private struct ResultCopyButton: View {
        let text: () -> String?
        @State private var copyToken: UUID?

        var body: some View {
            let copied = copyToken != nil
            Button {
                guard let value = text(), !value.isEmpty else { return }
                UIPasteboard.general.string = value
                let token = UUID()
                copyToken = token
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [feedback = $copyToken] in
                    if feedback.wrappedValue == token { feedback.wrappedValue = nil }
                }
            } label: {
                Image(systemName: CompatSymbol.resolve(copied ? "checkmark" : "doc.on.doc"))
                    .font(.system(size: 11, weight: .medium))
                    .foregroundColor(copied ? HelperAccent.color : Color(UIColor.secondaryLabel))
                    .frame(width: 24, height: 22)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(AppLocalized(key: copied ? "Copied" : "Copy result"))
        }
    }

    var body: some View {
        let info = HelperBlockInfo.parse(block)
        let result = Self.resultText(block)
        let taskArgs = SubAgentTaskArgs.parse(block.toolInputArgs)
        let budget = budgetMinutes(taskArgs)
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                headerCard(info, args: taskArgs, budgetMinutes: budget)

                // [T-subagent-detail-rich] How much it has done, at a glance.
                let remaining: TimeInterval? = {
                    guard info.isRunning, let budget, let started = clock.startedAt else { return nil }
                    return SubAgentTimeBudget.remaining(budgetMinutes: budget, startedAt: started, now: now)
                }()
                if let digest, !digest.isEmpty || remaining != nil {
                    SubAgentStatChips(digest: digest, remaining: remaining,
                                      budgetMinutes: info.isRunning ? budget : nil)
                        .padding(.horizontal, 2)
                }

                if let taskArgs {
                    SubAgentTaskCard(args: taskArgs)
                }

                if case .running(let tool, let activity, _) = info.phase, tool != nil || !activity.isEmpty {
                    AgentDetailCard(title: AppLocalized("Current tool"),
                                    icon: tool.map(HelperAccent.symbol(forTool:)) ?? "wrench.and.screwdriver") {
                        VStack(alignment: .leading, spacing: 6) {
                            if let tool {
                                HStack(spacing: 6) {
                                    Image(systemName: CompatSymbol.resolve(HelperAccent.symbol(forTool: tool))).font(.system(size: 13, weight: .semibold))
                                    Text(HelperAccent.displayName(forTool: tool)).font(.system(size: 14, weight: .semibold))
                                }
                                .foregroundColor(HelperAccent.color)
                            }
                            if !activity.isEmpty {
                                Text(activity).font(.system(size: 13)).foregroundColor(Color(UIColor.label))
                                    .compatTextSelection(.enabled)
                            }
                        }
                    }
                }

                if let digest, digest.total > 0 {
                    SubAgentToolTimelineCard(digest: digest)
                }

                if latestImagePath != nil, let img = latestScreenshotImage {
                    AgentDetailCard(title: AppLocalized("Latest screenshot"), icon: "photo") {
                        Image(uiImage: img)
                            .resizable()
                            .scaledToFit()
                            .clipShape(RoundedRectangle(cornerRadius: 6))
                            .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color(UIColor.separator).opacity(0.5), lineWidth: 0.5))
                    }
                }

                // [T-subagent-error-surface] The full error, for a run that
                // failed. The card upstairs has room only for the short kind;
                // this is where the actual message lives, which is what a
                // "why did it fail" question needs.
                if let detail = info.errorDetail, !detail.isEmpty {
                    AgentDetailCard(title: AppLocalized("Error"),
                                    icon: "exclamationmark.octagon") {
                        Text(detail)
                            .font(.system(size: 13, design: .monospaced))
                            .foregroundColor(Color(UIColor.label))
                            .compatTextSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }

                // [T-subagent-control-capsule] What the parent sent. Only
                // meaningful for a control call — a delegation's task text is
                // already the card's title.
                if let payload = HelperBlockInfo.controlPayload(block) {
                    AgentDetailCard(title: AppLocalized("Sent to the sub agent"),
                                    icon: "arrow.up.message") {
                        SelectableMarkdownView(markdown: payload)
                    }
                }

                let isFinished: Bool = { if case .finished = info.phase { return true }; return false }()
                // [T-subagent-detail-rich] While it runs the block carries a
                // progress line, not a message; what the sub agent last wrote
                // is in its own session.
                if !isFinished, (result ?? "").isEmpty, let latest = digest?.latestText {
                    AgentDetailCard(title: AppLocalized("Latest output"), icon: "text.bubble",
                                    trailing: { ResultCopyButton { digest?.latestText } }) {
                        SubAgentCollapsibleText(text: latest)
                    }
                }
                let resultTitle = isFinished ? AppLocalized("Result") : AppLocalized("Last message")
                // [T-subagent-no-deliverable-status] A sealed checkmark on the
                // Result card asserts "this is the delivered work". When the
                // card's own body says no deliverable was returned, that glyph
                // contradicts the text directly under it — the same mismatch
                // the status badge had. Use the warning glyph in that case.
                let resultIcon: String = {
                    guard isFinished else { return "text.bubble" }
                    return (result ?? "").isEmpty ? "exclamationmark.triangle" : "checkmark.seal"
                }()
                if isFinished || !(result ?? "").isEmpty {
                    AgentDetailCard(title: resultTitle, icon: resultIcon,
                                    trailing: {
                                        if let result, !result.isEmpty {
                                            ResultCopyButton { Self.resultText(block) }
                                        }
                                    }) {
                        if let result, !result.isEmpty {
                            SelectableMarkdownView(markdown: result)
                        } else {
                            Text(AppLocalized("No deliverable was returned"))
                                .font(.system(size: 13))
                                .foregroundColor(Color(UIColor.secondaryLabel))
                        }
                    }
                }

                // [T-subagent-detail-rich] Steer or stop, only while there
                // is a run to act on.
                if info.isRunning, let childId {
                    SubAgentActionsCard(childSessionId: childId, canSteer: clock.jobIsLive)
                }

                // [T-agent-detail-buttons] The live conversation is reached
                // from the sheet's top-right chat-bubble button; no second
                // entry at the bottom.
            }
            .padding(.horizontal, 12)
            .padding(.top, 12)
            .padding(.bottom, 16)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        // [T-subagent-detail-rich] Read now, then every 3 s while it runs.
        //
        // A loop in the view's task, not a Timer held by the struct: this
        // view is rebuilt whenever the block changes, and a running block
        // changes every second (its clock). A `Timer.publish` property is
        // created anew with each rebuild and `onReceive` re-subscribes to the
        // new one, so a 3 s (before: 5 s) timer never lived long enough to
        // fire - seen on a device as a timeline frozen at the moment the card
        // was opened while "Current tool" moved on. The task belongs to the
        // view's identity and survives the rebuilds.
        .compatTask(id: childId) {
            await loadChildFacts()
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 3_000_000_000)
                if Task.isCancelled { break }
                if HelperBlockInfo.parse(block).isRunning { await loadChildFacts() }
            }
        }
        // The run ending is a change of the block, not of the timer: read the
        // final figures once more so the chips and the timeline are complete.
        .onChange(of: info.isRunning) { running in
            if !running { Task { await loadChildFacts() } }
        }
        // [R19.5] Decode the child's latest screenshot through ThumbnailCache;
        // the fingerprint id also refreshes when the file is overwritten.
        .compatTask(id: latestScreenshotImageLoadID) {
            await loadLatestScreenshotIfNeeded()
        }
    }

    private var latestScreenshotImageLoadID: String {
        guard let path = latestImagePath else { return "" }
        return minisMediaCacheKey(for: path)
    }

    @MainActor
    private func loadLatestScreenshotIfNeeded() async {
        guard let path = latestImagePath, !path.isEmpty else {
            latestScreenshotImage = nil
            return
        }
        let image = await loadSharedFullImage(for: URL(fileURLWithPath: path))
        guard !Task.isCancelled else { return }
        latestScreenshotImage = image
    }

    /// The minutes the run was given: its own start record when the block
    /// holds one, else the delegation's argument clamped as the runner does.
    private func budgetMinutes(_ args: SubAgentTaskArgs?) -> Int? {
        let recorded: Int? = {
            guard let v = AIChatViewModel.parseDelegateResult(block.content)?["budget_minutes"] else { return nil }
            return (v as? Int) ?? (v as? Double).map { Int($0) }
        }()
        return SubAgentTimeBudget.minutes(recorded: recorded, requested: args?.maxMinutes, hasArgs: args != nil,
                                          defaultMinutes: AIChatViewModel.helperDefaultMinutes,
                                          maxMinutes: AIChatViewModel.helperMaxMinutes)
    }

    // MARK: Header card

    @ViewBuilder
    private func headerCard(_ info: HelperBlockInfo, args: SubAgentTaskArgs?, budgetMinutes: Int?) -> some View {
        let rows = metaRows(info, args: args, budgetMinutes: budgetMinutes)
        AgentDetailCard(title: info.title, icon: HelperAccent.icon, iconTint: HelperAccent.color,
                        trailing: { statusTrailing(info) },
                        bodyPadding: rows.isEmpty ? 0 : 12) {
            if !rows.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(Array(rows.enumerated()), id: \.offset) { _, r in
                        HStack(alignment: .top, spacing: 8) {
                            Text(r.0).font(.system(size: 12)).foregroundColor(Color(UIColor.secondaryLabel))
                                .lineLimit(1).minimumScaleFactor(0.8)
                                .frame(width: 84, alignment: .leading)
                            // [T-subagent-row-wrap] The value used to be a bare
                            // Text in this HStack: with the fixed 84pt label
                            // column, a long value — the fallback transition
                            // ("Switched from X to Y after a rate limit or
                            // error", where X and Y each carry model, provider
                            // and group) is the worst case — was laid out on one
                            // line and clipped at the card's trailing edge, so
                            // the user saw only its first half plus a "…" and
                            // could not read which model actually served the
                            // turn. Wrapping is the honest layout for a row
                            // whose value is data, not a fixed label: up to
                            // three lines, full height, still single-column.
                            Text(r.1).font(.system(size: 12, design: r.mono ? .monospaced : .default))
                                .foregroundColor(Color(UIColor.label))
                                .lineLimit(3)
                                .fixedSize(horizontal: false, vertical: true)
                                .compatTextSelection(.enabled)
                            // [T-subagent-thinking-badge] Same pill the main
                            // conversation's nav bar puts beside its model, so
                            // "what reasoning is this running at" reads the same
                            // way in both places. Not tappable here: the level
                            // was decided when the run started and changing it
                            // now would not affect the run.
                            if let level = r.badge {
                                HStack(spacing: 2) {
                                    Image("ThinkingIcon")
                                        .resizable()
                                        .frame(width: 6, height: 6)
                                        .opacity(level.isEnabled ? 1.0 : 0.4)
                                    Text(level.displayName)
                                        .font(.system(size: 8, weight: .medium))
                                }
                                .foregroundColor(ChatColors.secondaryText)
                                .padding(.horizontal, 4)
                                .padding(.vertical, 1)
                                .background(Capsule().fill(Color.secondary.opacity(0.10)))
                            }
                        }
                    }
                }
            }
        }
    }

    /// Status · tier · elapsed, right-aligned in the title bar.
    @ViewBuilder
    private func statusTrailing(_ info: HelperBlockInfo) -> some View {
        HStack(spacing: 6) {
            switch info.phase {
            case .starting:
                Text(AppLocalized("starting")).font(.system(size: 11, weight: .semibold)).foregroundColor(HelperAccent.color)
            case .running(_, _, let clock):
                ReattachingSpinner(size: 11, lineWidth: 1.6, color: HelperAccent.color)
                Text(AppLocalized("running")).font(.system(size: 11, weight: .semibold)).foregroundColor(HelperAccent.color)
                if !clock.isEmpty {
                    Text(clock).font(.system(size: 11, design: .monospaced)).foregroundColor(Color(UIColor.tertiaryLabel))
                }
            case .finished(let status, let tier, _, let elapsed, _, _, _, _):
                Text(info.statusText)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundColor(HelperBlockInfo.statusColor(status))
                if let tier = HelperBlockInfo.tierLabel(info.model, fallback: tier) {
                    Text(tier)
                        .font(.system(size: 9, weight: .semibold, design: .monospaced))
                        .padding(.horizontal, 5).padding(.vertical, 1)
                        .background(HelperAccent.color.opacity(0.15))
                        .foregroundColor(HelperAccent.color)
                        .clipShape(Capsule())
                }
                if let elapsed {
                    Text(HelperBlockInfo.elapsedLabel(elapsed))
                        .font(.system(size: 11, design: .monospaced)).foregroundColor(Color(UIColor.tertiaryLabel))
                }
            }
        }
    }

    /// Secondary facts, one short line each: model, tools, turns, tokens,
    /// escalation, delivery. Nothing here competes with the result.
    private func metaRows(_ info: HelperBlockInfo, args: SubAgentTaskArgs?,
                          budgetMinutes: Int?) -> [(String, String, mono: Bool, badge: ThinkingLevel?)] {
        var rows: [(String, String, mono: Bool, badge: ThinkingLevel?)] = []
        // [T-subagent-callback-visible] Lead with WHAT this was and WHICH run
        // it belongs to. A transcript can hold several reports from several
        // agents; without these two the cards are indistinguishable once the
        // conversation has scrolled on.
        let payload = AIChatViewModel.parseDelegateResult(block.content)
        if let kind = payload?["callback_kind"] as? String {
            let label: String
            switch kind {
            case "progress": label = AppLocalized("Progress report")
            case "finished": label = AppLocalized("Final result")
            case "scheduled": label = AppLocalized("Scheduled run")
            default: label = kind
            }
            rows.append((AppLocalized("Interaction"), label, mono: false, badge: nil))
        }
        if let job = payload?["job_id"] as? String, !job.isEmpty {
            rows.append((AppLocalized("Job"), String(job.prefix(8)), mono: true, badge: nil))
        }
        // [T-subagent-thinking-badge] The level this run actually used rides
        // the model row as a pill rather than taking a row of its own: it
        // qualifies the model, the way the main conversation's nav bar shows
        // it beside the model name.
        let ranAt: ThinkingLevel? = (payload?["thinking_level"] as? String)
            .flatMap { ThinkingLevel.parse($0) }
            .flatMap { $0.isEnabled ? $0 : nil }
        rows.append(contentsOf: Self.modelRows(info, thinking: ranAt))
        // [T-subagent-detail-rich] When it ran, as far as the app remembers
        // (the registry is in memory; after a restart only the elapsed time
        // in the title bar is left).
        if let started = clock.startedAt {
            rows.append((AppLocalized("Started"), Self.clockFormatter.string(from: started), mono: true, badge: nil))
        }
        if let finished = clock.finishedAt, !info.isRunning {
            rows.append((AppLocalized("Finished"), Self.clockFormatter.string(from: finished), mono: true, badge: nil))
        }
        if let budgetMinutes {
            rows.append((AppLocalized("Time budget"),
                         String(format: AppLocalized("%lld min"), budgetMinutes), mono: false, badge: nil))
        }
        var deliveryShown = false
        if case .finished(_, _, _, _, _, let escalation, let background, _) = info.phase {
            if escalation { rows.append((AppLocalized("Escalation"), AppLocalized("The agent asked for a stronger model"), mono: false, badge: nil)) }
            if background {
                rows.append((AppLocalized("Delivery"), AppLocalized("Result posted as a new message"), mono: false, badge: nil))
                deliveryShown = true
            }
        }
        // How the result comes back and whether it reports on the way, as the
        // delegation asked. Background is the runner's default.
        if let args {
            if !deliveryShown {
                rows.append((AppLocalized("Delivery"),
                             args.wait == true ? AppLocalized("The conversation waits for the result")
                                               : AppLocalized("Result arrives as a new message"),
                             mono: false, badge: nil))
            }
            if let level = args.progressReport, level != "none" {
                rows.append((AppLocalized("Progress report"),
                             level == "frequent" ? AppLocalized("Frequent (every 15 s when something changed)")
                                                 : AppLocalized("Moderate (every 60 s)"),
                             mono: false, badge: nil))
            }
        }
        if let summary = Self.runSummary(block) {
            // The chips and the timeline already show tools / turns / tokens
            // from the child's session; the payload's own line is the
            // fallback for a run whose session could not be read.
            let chipsCoverIt = !(digest?.isEmpty ?? true)
            for part in summary.components(separatedBy: " · ") {
                let t = part.trimmingCharacters(in: .whitespaces)
                if t.hasPrefix("tools ") { if !chipsCoverIt { rows.append((AppLocalized("Tools"), String(t.dropFirst(6)), mono: true, badge: nil)) } }
                else if t.hasPrefix("turns ") { if !chipsCoverIt { rows.append((AppLocalized("Turns"), String(t.dropFirst(6)), mono: true, badge: nil)) } }
                else if t.hasPrefix("tokens ") { if !chipsCoverIt { rows.append((AppLocalized("Tokens"), String(t.dropFirst(7)), mono: true, badge: nil)) } }
                else if !t.isEmpty { rows.append((AppLocalized("Summary"), t, mono: false, badge: nil)) }
            }
        }
        return rows
    }

    /// [T-agent-model-identity] The three identity facts, one row each, in
    /// full — this is the only surface with room to spell them out:
    ///   Model tier      primary            /  sub → primary
    ///   Resolved model  Anthropic (53) · Claude Sonnet 5 (claude-sonnet-5)
    ///   Effective model claude-sonnet-5 · same as resolved · from response
    ///   Fallback        Anthropic (53) · Claude Sonnet 5 → OpenRouter · Sonnet 5
    /// A pre-identity payload (only `model_used`) still shows its one line.
    static func modelRows(_ info: HelperBlockInfo,
                          thinking: ThinkingLevel? = nil) -> [(String, String, mono: Bool, badge: ThinkingLevel?)] {
        var rows: [(String, String, mono: Bool, badge: ThinkingLevel?)] = []
        guard let model = info.model else {
            if case .finished(_, let tier, let used, _, _, _, _, _) = info.phase {
                if let tier { rows.append((AppLocalized("Model tier"), tier, mono: true, badge: nil)) }
                if let used, !used.isEmpty { rows.append((AppLocalized("Model"), used, mono: false, badge: nil)) }
            }
            return rows
        }
        if let tier = HelperBlockInfo.tierLabel(model, fallback: nil) {
            rows.append((AppLocalized("Model tier"), tier, mono: true, badge: nil))
        }
        // [T-subagent-model-strategy] Two lines, in the order a person asks
        // the question: WHAT WAS IT TOLD TO USE, then WHAT DID IT ACTUALLY RUN
        // ON. This replaces "Resolved model" / "Effective model", which named
        // two stages of our own resolution pipeline and asked the reader to
        // compare them — including a "same as resolved" note that only meant
        // "nothing went wrong", and a from-response/from-request provenance
        // tag that is a detail of how we learned the model, not something the
        // reader has any use for.
        if let strategy = model.strategyLabel {
            rows.append((AppLocalized("Model strategy"), strategy, mono: false, badge: nil))
        }
        if let actual = model.actualModelLabel {
            rows.append((AppLocalized("Actual model"), actual, mono: false, badge: thinking))
        } else {
            // Nothing has served a turn yet, and no strategy entry to name.
            rows.append((AppLocalized("Actual model"),
                         info.isRunning ? AppLocalized("Starting…") : AppLocalized("Not reported"),
                         mono: false, badge: thinking))
        }
        // The exceptions stay visible — these are the cases where the model
        // that ran is NOT the one the strategy picked, which is exactly when a
        // reader needs to be told rather than left to compare two ids.
        if let transition = model.fallbackTransition {
            rows.append((AppLocalized("Switched"),
                         HelperModelIdentity.formatFallbackTransition(
                            from: transition.from, to: transition.to,
                            template: AppLocalized("Switched from %@ to %@ after a rate limit or error")),
                         mono: false, badge: nil))
        }
        // [T-subagent-ui-honesty] The pin did not apply. Stated as its own row
        // rather than folded into "Resolved model", because the resolved model
        // IS the parent's — the surprising part is not which model ran but that
        // the user's choice was silently dropped.
        if model.modelGroupUnavailable {
            rows.append((AppLocalized("Model group"),
                         AppLocalized("Pinned group unavailable — ran on the conversation's model"),
                         mono: false, badge: nil))
        }
        return rows
    }

    /// 24-hour clock time, locale-pinned (a bare "HH:mm:ss" still follows a
    /// 12-hour region setting).
    private static let clockFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "HH:mm:ss"
        return f
    }()

    // MARK: Child session facts

    /// [T-subagent-detail-rich] Everything the card reads from the child's
    /// session: the run digest (tool calls, turns, tokens, latest text), the
    /// run's clock, and its most recent browser / image snapshot. Loads the
    /// child VM the way the transcript page does, so it works after a restart
    /// too.
    @MainActor
    private func loadChildFacts() async {
        now = Date()
        clock = SubAgentRunClock.read(childSessionId: childId, block: block)
        guard let childId else { latestImagePath = nil; digest = nil; return }
        // [T-vmcache-pools] Still the child pool: opening a child to read a
        // thumbnail must not move it into the user's own budget.
        let (vm, fresh) = ViewModelCache.shared.getOrCreate(for: childId, kind: .child)
        if fresh || vm.messages.isEmpty { await vm.loadSession() }
        let read = SubAgentRunDigest.make(child: vm)
        if read != digest { digest = read }
        for msg in vm.messages.reversed() where msg.role == .assistant {
            for b in msg.blocks.reversed() {
                if let path = b.imageFilePath, !path.isEmpty, FileManager.default.fileExists(atPath: path) {
                    latestImagePath = path
                    return
                }
            }
        }
        latestImagePath = nil
    }

    // MARK: Payload helpers

    /// The agent's final text (or, for a progress payload, its last message).
    static func resultText(_ block: AssistantBlock) -> String? {
        guard let obj = AIChatViewModel.parseDelegateResult(block.content) else {
            let c = block.content.trimmingCharacters(in: .whitespacesAndNewlines)
            return c.hasPrefix("◐") ? nil : c
        }
        return (obj["result"] as? String) ?? (obj["last_message"] as? String) ?? (obj["detail"] as? String)
    }

    /// "Summary: …" run line with its label stripped, when the payload has one.
    static func runSummary(_ block: AssistantBlock) -> String? {
        guard let s = AIChatViewModel.parseDelegateResult(block.content)?["summary"] as? String,
              !s.isEmpty else { return nil }
        return s.hasPrefix("Summary: ") ? String(s.dropFirst(9)) : s
    }
}

/// The card container shared by the agent detail: title bar (icon + title +
/// trailing) on its own background, divider, body — same colours, radius and
/// stroke as ToolLiveSheet.fileEditorContent.
struct AgentDetailCard<Trailing: View, Content: View>: View {
    let title: String
    let icon: String
    var iconTint: Color = Color(UIColor.secondaryLabel)
    var trailing: () -> Trailing
    var bodyPadding: CGFloat = 12
    @ViewBuilder var content: () -> Content

    init(title: String, icon: String, iconTint: Color = Color(UIColor.secondaryLabel),
         @ViewBuilder trailing: @escaping () -> Trailing,
         bodyPadding: CGFloat = 12,
         @ViewBuilder content: @escaping () -> Content) {
        self.title = title; self.icon = icon; self.iconTint = iconTint
        self.trailing = trailing; self.bodyPadding = bodyPadding; self.content = content
    }

    private static var barBg: Color { Color(UIColor { $0.userInterfaceStyle == .dark ? UIColor(white: 0.13, alpha: 1) : UIColor(white: 0.92, alpha: 1) }) }
    private static var cardBg: Color { Color(UIColor { $0.userInterfaceStyle == .dark ? UIColor(white: 0.10, alpha: 1) : UIColor(white: 0.94, alpha: 1) }) }
    private static var stroke: Color { Color(UIColor { $0.userInterfaceStyle == .dark ? UIColor(white: 0.25, alpha: 1) : UIColor(white: 0.82, alpha: 1) }) }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                Image(systemName: CompatSymbol.resolve(icon))
                    .font(.system(size: 12))
                    .foregroundColor(iconTint)
                Text(title)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundColor(Color(UIColor.label))
                    .lineLimit(1)
                Spacer(minLength: 6)
                trailing()
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .background(Self.barBg)

            if bodyPadding > 0 {
                Divider()
                content()
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(bodyPadding)
            }
        }
        .background(Self.cardBg)
        .clipShape(RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(Self.stroke, lineWidth: 0.5))
    }
}

extension AgentDetailCard where Trailing == EmptyView {
    init(title: String, icon: String, iconTint: Color = Color(UIColor.secondaryLabel),
         bodyPadding: CGFloat = 12,
         @ViewBuilder content: @escaping () -> Content) {
        self.init(title: title, icon: icon, iconTint: iconTint, trailing: { EmptyView() },
                  bodyPadding: bodyPadding, content: content)
    }
}

struct ReattachingSpinner: View {
    var size: CGFloat = 14
    var lineWidth: CGFloat = 2
    var color: Color = .accentColor

    var body: some View {
        Compat14TimelineView(.animation) { ctx in
            let t = ctx.date.timeIntervalSinceReferenceDate
            let angle = t.truncatingRemainder(dividingBy: 1.0) * 360
            Circle()
                .trim(from: 0, to: 0.72)
                .stroke(color, style: StrokeStyle(lineWidth: lineWidth, lineCap: .round))
                .rotationEffect(.degrees(angle))
                .frame(width: size, height: size)
        }
        .accessibilityLabel(LKey("running"))
    }
}

// MARK: - Claude-style agent rows [T-claude-agent-row]

/// A sub agent in the Claude tool-call style: plain rows instead of the card.
///
///     ✳ Agent  Start the background patrol
///       ⎿ Running · reading logs · 0:42
///
/// A tap opens the same detail as the card; Stop stays while it runs. The
/// refresh circle follows the same rules as the classic card
/// ([T-helper-retry-affordance]): offered for a failed, timed-out, cancelled
/// or interrupted run, and for a run that only LOOKS running while the
/// registry holds no live job for it — never for a genuinely live run.
struct ClaudeAgentRow: View {
    @ObservedObject var block: AssistantBlock
    @Binding var detailBlock: AssistantBlock?

    private var info: HelperBlockInfo { HelperBlockInfo.parse(block) }

    /// Child session behind this row: the live in-memory link first, then the
    /// id carried by the persisted result JSON.
    private var childId: String? { HelperManualRetry.childSessionId(of: block) }

    /// [T-helper-retry-affordance] Same gray long-running notice as the
    /// classic card, only for a run that still has a live job behind it.
    @MainActor
    private func runningTimeHint(_ info: HelperBlockInfo) -> String? {
        guard info.isRunning,
              !HelperBlockInfo.isStalledRun(info, block: block, childId: childId) else { return nil }
        return HelperBlockInfo.runningTimeHint(for: block, info: info)
    }

    private func statusLine(_ info: HelperBlockInfo) -> (text: String, color: Color) {
        switch info.phase {
        case .starting:
            return (AppLocalized("starting"), ChatColors.secondaryText)
        case .running(_, let activity, let clock):
            let parts = [activity.isEmpty ? AppLocalized("working…") : activity, clock].filter { !$0.isEmpty }
            return (parts.joined(separator: " · "), ChatColors.secondaryText)
        case .finished(let status, _, _, let elapsed, _, _, _, _):
            var parts = [info.statusText]
            if let elapsed { parts.append(ToolGroupRowView.durationText(TimeInterval(elapsed))) }
            let color = status == "completed" ? ChatColors.secondaryText : HelperBlockInfo.statusColor(status)
            return (parts.joined(separator: " · "), color)
        }
    }

    var body: some View {
        let info = self.info
        let status = statusLine(info)
        HStack(alignment: .top, spacing: 10) {
            Group {
                if info.isRunning {
                    ClaudeSpinner(size: 13, color: HelperAccent.color)
                } else {
                    Image(systemName: CompatSymbol.resolve("person.2"))
                        .font(.system(size: 14))
                        .foregroundColor(ChatColors.secondaryText)
                }
            }
            .frame(width: 22, height: 20)
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(AppLocalized("Agent"))
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundColor(ChatColors.primaryText)
                    Text(verbatim: info.title)
                        .font(.system(size: 15))
                        .foregroundColor(ChatColors.secondaryText)
                        .lineLimit(1)
                    Image(systemName: CompatSymbol.resolve("chevron.right"))
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundColor(ChatColors.tertiaryText)
                }
                HStack(alignment: .top, spacing: 4) {
                    Text(verbatim: "⎿")
                        .foregroundColor(ChatColors.tertiaryText)
                    Text(verbatim: status.text)
                        .foregroundColor(status.color)
                        .lineLimit(1)
                        .runningTextSweep(info.isRunning)
                }
                .font(.system(size: 13))
                // [T-helper-retry-affordance] A live run that has used 80% of
                // its time budget says so in gray instead of offering a
                // refresh that would be a no-op.
                if let hint = runningTimeHint(info) {
                    Text(hint)
                        .font(.system(size: 11))
                        .foregroundColor(ChatColors.tertiaryText)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("helperRunningTimeHint")
                }
            }
            Spacer(minLength: 4)
            if info.isRunning {
                // [T-helper-retry-affordance] Only a stalled run (still reads
                // running, no live registry job) offers the refresh; a live
                // one keeps just Stop and the gray budget hint above.
                if HelperBlockInfo.isStalledRun(info, block: block, childId: childId), childId != nil {
                    HelperRetryButton(block: block, isResume: false, diameter: 22)
                }
                if HelperBlockInfo.canStopHelper(block: block, childId: childId) {
                    helperStopControl(childId)
                }
            } else if HelperBlockInfo.canStopHelper(block: block, childId: childId) {
                helperStopControl(childId)
            } else if HelperBlockInfo.canRetryHelper(info, block: block, childId: childId) {
                // [T-helper-retry-affordance] failed / timeout / cancelled /
                // interrupted — the same status list and the same safe resume
                // call as the classic card, through `HelperRetryButton`.
                HelperRetryButton(block: block, isResume: info.isInterrupted, diameter: 22)
            }
        }
        .padding(.horizontal, 2)
        .padding(.vertical, 6)
        .contentShape(Rectangle())
        .onTapGesture { detailBlock = block }
        .compatTask(id: block.id) {
            while !Task.isCancelled {
                let keepReconciling = await MainActor.run {
                    _ = HelperBlockInfo.reconcileStalledRun(
                        HelperBlockInfo.parse(block), block: block, childId: childId)
                    let current = HelperBlockInfo.parse(block)
                    return current.isRunning || current.retryState == "ui_timeout_waiting_stop"
                }
                guard keepReconciling else { return }
                try? await Task.sleep(nanoseconds: 5_000_000_000)
            }
        }
        .accessibilityAddTraits(.isButton)
    }

    private func helperStopControl(_ childId: String?) -> some View {
        Button {
            _ = HelperBlockInfo.stopHelper(block: block, childId: childId)
        } label: {
            ZStack {
                Circle().fill(Color.red).frame(width: 22, height: 22)
                RoundedRectangle(cornerRadius: 2).fill(Color.white).frame(width: 8, height: 8)
            }
            .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(AppLocalized("Stop"))
        .accessibilityIdentifier("helperStopButton")
    }
}

/// A sub agent control call (status / steer / cancel / resume) in the Claude
/// tool-call style: one plain line, like the other tool rows.
struct ClaudeAgentControlRow: View {
    @ObservedObject var block: AssistantBlock
    let summary: String
    @Binding var detailBlock: AssistantBlock?

    private var isRunning: Bool {
        switch block.toolStatus {
        case .streaming, .running: return true
        default: return false
        }
    }

    var body: some View {
        HStack(spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: CompatSymbol.resolve("slider.horizontal.3"))
                    .font(.system(size: 16))
                    .frame(width: 22)
                Text(verbatim: summary)
                    .font(.system(size: 15))
                    .lineLimit(1)
                    .runningTextSweep(isRunning)
                if isRunning { ProgressView().compatControlSize(.mini) }
                Image(systemName: CompatSymbol.resolve("chevron.right"))
                    .font(.system(size: 12, weight: .semibold))
            }
            .foregroundColor(ChatColors.secondaryText)
            .padding(.horizontal, 2)
            .frame(height: 36)
            .contentShape(Rectangle())
            .onTapGesture { detailBlock = block }
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(.isButton)
            Spacer(minLength: 0)
        }
    }
}
