import SwiftUI

// [T-p3-agent-callback-cell] Rendering for `<agent_callback>` messages (see
// AgentCallback). The message is a user message as far as the model is
// concerned, but nobody typed it: it is the agent reporting back. So it is
// drawn as a compact, left-aligned callback card — same family as the agent
// block the delegate_task tool shows — rather than as a user bubble. Tapping
// it opens the regular tool sheet (ToolLiveSheet + HelperDetailCard) with a way into the
// child session's transcript.

extension Notification.Name {
    /// Posted by AgentCallbackCellView on tap. `userInfo["callback"]` is the
    /// parsed `AgentCallback`; `userInfo["sessionId"]` the parent session it
    /// belongs to, so only that conversation's host presents the sheet.
    static let openAgentCallback = Notification.Name("openAgentCallback")
    /// Posted to the owning chat when a failed background task is retried.
    static let retryFailedBackgroundTask = Notification.Name("retryFailedBackgroundTask")
}

struct AgentCallbackDetailTarget: Identifiable {
    let id = UUID()
    let callback: AgentCallback
    /// [T-agent-result-display] The callback re-expressed as an agent tool
    /// block so the tap opens the SAME ToolLiveSheet frame every other tool
    /// result uses (HelperDetailCard inside), instead of a bespoke list.
    let block: AssistantBlock
    /// [T-scheduled-task-detail] The chat the card was tapped in. Carried here
    /// so the sheet's content closure needs nothing from the chat view.
    var hostSessionId: String?

    /// [T-scheduled-task-detail] A scheduled fire opens its own task page
    /// (`ScheduledTaskDetailView`) instead of the agent sheet, which read the
    /// fire's `status="running"` as an interrupted agent run.
    var opensScheduledTaskPage: Bool { callback.kind == .scheduled }
    /// [T-background-task-callback] A finished background command opens its
    /// output, not the agent sheet.
    var opensBackgroundOutput: Bool { callback.kind == .background }

    @MainActor init(callback: AgentCallback, hostSessionId: String? = nil) {
        self.callback = callback
        if callback.kind == .progress, let child = callback.childSessionId, let hostSessionId,
           let job = AgentJobRegistry.shared.runningHelperJob(child: child), job.id == callback.jobId,
           case .childOfCurrent(let parent, let toolId) = job.target, parent == hostSessionId,
           let toolId, let vm = ViewModelCache.shared.get(for: parent),
           let real = vm.messages.lazy.flatMap({ $0.blocks }).first(where: {
               $0.toolUseId == toolId && $0.helperChildSessionId == child
           }) {
            self.block = real
        } else {
            self.block = callback.syntheticBlock()
        }
        self.hostSessionId = hostSessionId
    }

    /// A real delegate_task block from the transcript (debug RPC path).
    init(block: AssistantBlock) {
        self.callback = AgentCallback(kind: .finished, jobId: "", childSessionId: block.helperChildSessionId,
                                      title: block.toolSummary ?? "", status: "done", tier: nil, elapsed: nil,
                                      tool: nil, activity: nil, turn: nil, summary: nil, body: "")
        self.block = block
    }
}

extension AgentCallback {
    /// Elapsed "1m02s" / "45s" → seconds.
    var elapsedSeconds: Int? {
        guard let e = elapsed else { return nil }
        if let m = e.range(of: "m") {
            let mins = Int(e[e.startIndex..<m.lowerBound]) ?? 0
            let secs = Int(e[m.upperBound...].replacingOccurrences(of: "s", with: "")) ?? 0
            return mins * 60 + secs
        }
        return Int(e.replacingOccurrences(of: "s", with: ""))
    }

    /// A delegate_task-shaped tool block carrying this callback's payload, in
    /// the JSON dialect HelperBlockInfo / HelperDetailCard already parse.
    func syntheticBlock() -> AssistantBlock {
        // [T-subagent-no-deliverable-status] A finished callback whose body is
        // empty carries no deliverable, exactly like the delegate_task payload
        // case. Reported through the same status so this cell, the tool block
        // and the detail sheet cannot disagree — the envelope is just a second
        // route to the same three renderers.
        let finishedStatus: String = {
            guard status == "done" else { return status }
            return AIChatViewModel.resolvedStatus(
                "completed", result: body.trimmingCharacters(in: .whitespacesAndNewlines))
        }()
        var obj: [String: Any] = [
            "status": kind == .progress ? "running" : finishedStatus,
            "job_id": jobId,
            // [T-subagent-callback-visible] Which interaction produced this
            // card. The detail sheet names it, so a reader can tell a mid-run
            // progress report from the final hand-back or a scheduled firing
            // — the whole point of making these visible.
            "callback_kind": kind.rawValue,
        ]
        if let childSessionId { obj["child_session_id"] = childSessionId }
        if let tier { obj["tier_used"] = tier }
        // [T-agent-model-identity] The same identity keys the delegate_task
        // payload carries, so HelperDetailCard shows one consistent card.
        if let modelIdentity { obj.merge(modelIdentity.payload()) { _, new in new } }
        if let s = elapsedSeconds { obj["elapsed_s"] = s }
        if let summary, !summary.isEmpty { obj["summary"] = summary }
        if kind == .progress {
            obj["last_message"] = body
            if let tool, !tool.isEmpty { obj["tool"] = tool }
            var activity: [String] = []
            if let tool, !tool.isEmpty { activity.append(tool) }
            if let a = self.activity, !a.isEmpty { activity.append(a) }
            if let turn, turn > 0 { activity.append(AppLocalized("Turn") + " \(turn)") }
            obj["activity"] = activity.joined(separator: " · ")
        } else {
            obj["result"] = body
            obj["delivered_as"] = "new turn in this conversation"
        }
        let json = (try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys]))
            .flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
        let toolStatus: ToolBlockStatus = {
            if kind == .progress { return .running }
            // [T-subagent-no-deliverable-status] Keyed off the RESOLVED status,
            // so a `done` callback with an empty body no longer paints the
            // block's own success chrome either.
            switch finishedStatus {
            case "completed": return .success
            case "cancelled": return .cancelled
            default: return .failed(message: AgentCallback.localizedStatus(finishedStatus))
            }
        }()
        let block = AssistantBlock(kind: .delegateTool(title: title), content: json, toolStatus: toolStatus)
        block.toolSummary = title
        block.helperChildSessionId = childSessionId
        if let s = elapsedSeconds { block.toolDuration = TimeInterval(s) }
        return block
    }
}

struct AgentCallbackCellView: View {
    /// Fixed card height so CollectionViewMessageListV3 can precalc the row
    /// without a TextKit measurement (rowHeight = card + 2 × 4pt padding).
    static let cardHeight: CGFloat = 56
    static let rowHeight: CGFloat = cardHeight + 8

    /// [T-agent-callback-card-width] The card's horizontal inset, applied by the
    /// CALLER so it lands OUTSIDE the message list's content-width cap.
    ///
    /// In the regular size class `maxContentWidth` caps a row at 900pt
    /// (AIChatView). The assistant cell pads after that cap
    /// (CollectionViewMessageListV3 :346), so a delegate-tool card fills the
    /// full 900. This card used to pad itself, inside the cap, so it measured
    /// 868 — visibly narrower than the delegate card it reports back to, for no
    /// reason a reader could see. Compact (portrait iPhone) has no cap, so both
    /// forms were identical there and the gap only showed on iPad/landscape.
    static let horizontalInset: CGFloat = 16

    let callback: AgentCallback
    let sessionId: String?
    @EnvironmentObject private var vm: AIChatViewModel
    @State private var retryRevision: UInt = 0

    /// A callback is immutable history: do not write new progress or costs into
    /// the old message. Only subscribe to the originating child's lifecycle.
    private var retryPhase: HelperManualRetry.Phase? {
        _ = retryRevision
        guard callback.kind == .finished,
              HelperBlockInfo.manuallyRetryableStatuses.contains(callback.status),
              let child = callback.childSessionId, !child.isEmpty else { return nil }
        return HelperManualRetry.phase(child: child, previousJob: callback.jobId, parent: sessionId)
    }

    /// Resolve on tap, not on every redraw. A successful retry opens the new
    /// result, not a stale cancellation. Prefer the delivered callback after a
    /// reload; never copy the previous attempt's text into the new attempt.
    private func callbackForDetail() -> AgentCallback {
        guard let phase = retryPhase, let child = callback.childSessionId else { return callback }
        let parent = sessionId ?? vm.sessionId
        switch phase {
        case .ended(let jobId, let status):
            if let delivered = vm.messages.lazy.reversed().compactMap({ $0.agentCallback }).first(where: {
                $0.kind == .finished && $0.jobId == jobId && $0.childSessionId == child
            }) { return delivered }
            if let job = AgentJobRegistry.shared.job(id: jobId), job.target.parentSessionId == parent,
               job.runSessionId == child, job.state.rawValue == status {
                return AgentJobRegistry.completionCallback(for: job, result: job.resultText ?? "")
            }
            return AgentCallback(kind: .finished, jobId: jobId, childSessionId: child, title: callback.title,
                                 status: status, tier: nil, elapsed: nil, tool: nil, activity: nil,
                                 turn: nil, summary: nil, body: phase.label)
        case .starting, .queued, .running:
            let job = AgentJobRegistry.shared.runningHelperJob(child: child)
            guard job?.target.parentSessionId == parent else { return callback }
            return AgentCallback(kind: .progress, jobId: job?.id ?? callback.jobId, childSessionId: child,
                                 title: callback.title, status: "running", tier: job?.modelOrigin,
                                 elapsed: nil, tool: nil, activity: phase.label, turn: nil, summary: nil,
                                 body: "", modelIdentity: job?.modelIdentity, agent: job?.subAgentName)
        }
    }

    private var accent: Color {
        if let phase = retryPhase {
            switch phase {
            case .ended(_, "done"): return .green
            case .ended(_, "cancelled"), .ended(_, "timeout"): return .yellow
            case .ended: return .red
            default: return HelperAccent.color
            }
        }
        // [T-scheduled-task-card] Amber for the scheduler, whatever its status:
        // the colour distinguishes WHO injected the turn, not how it went. An
        // agent callback keeps its status-driven palette (blue running, green
        // done, yellow cancelled/timeout, red otherwise), so the two kinds
        // never collide — a scheduled firing carries `status: "running"`, which
        // would otherwise have painted it the same blue as a running agent.
        if callback.kind == .scheduled { return .orange }
        switch callback.status {
        case "running": return HelperAccent.color
        case "done": return .green
        case "cancelled", "timeout": return .yellow
        default: return .red
        }
    }

    private var icon: String {
        if let phase = retryPhase {
            switch phase {
            case .ended(_, "done"): return "checkmark.circle.fill"
            case .ended(_, "cancelled"): return "xmark.circle.fill"
            case .ended(_, "timeout"): return "clock.badge.exclamationmark"
            case .ended: return "exclamationmark.triangle.fill"
            case .queued: return "clock.fill"
            default: return "arrow.triangle.2.circlepath"
            }
        }
        switch callback.kind {
        case .progress: return "arrow.triangle.2.circlepath"
        // [T-scheduled-task-card] Calendar+clock reads as "this fired on a
        // schedule", clearly apart from the agent glyphs above and below.
        case .scheduled: return "calendar.badge.clock"
        case .background:
            return callback.status == "done" ? "terminal" : "exclamationmark.triangle.fill"
        case .finished:
            switch callback.status {
            case "done": return "checkmark.circle.fill"
            case "cancelled": return "xmark.circle.fill"
            case "timeout": return "clock.badge.exclamationmark"
            default: return "exclamationmark.triangle.fill"
            }
        }
    }

    /// [T-scheduled-cancel-from-card] Whether this card's job is still a live
    /// timer worth offering to cancel.
    ///
    /// Asks the REGISTRY rather than trusting the envelope: the envelope is a
    /// snapshot of one firing and is persisted, so a card re-read from history
    /// would keep claiming the task is live long after it ended. The registry
    /// is the live truth, and after a relaunch it is empty — which is the
    /// honest answer, since the timer is genuinely gone then too.
    private var isCancellable: Bool {
        AgentJobRegistry.shared.isLiveScheduled(jobId: callback.jobId)
    }

    /// [T-scheduled-next-fire] Parse the envelope's `next_fire_at`, ignoring a
    /// value already in the past — a card rendered from history would otherwise
    /// promise a firing that has since happened or been cancelled.
    static func nextFireDate(_ iso: String?) -> Date? {
        guard let iso, !iso.isEmpty,
              let date = ISO8601DateFormatter().date(from: iso),
              date > Date() else { return nil }
        return date
    }

    /// [T-scheduled-task-detail] This fire was the task's last: the envelope
    /// promises no next fire, or nothing was left after it.
    static func isLastFire(_ cb: AgentCallback) -> Bool {
        cb.nextFireAt?.isEmpty ?? true || cb.remaining == 0
    }

    // MARK: - Retry affordance [T-callback-retry-affordance]

    /// The synthetic block to hand the shared retry button, or nil when this
    /// card must not offer a retry.
    ///
    /// Only `.finished` callbacks qualify: `.progress` is a mid-run note,
    /// `.scheduled` is a firing whose retry is a scheduling decision, and
    /// `.background` reports one command's output (`BackgroundTaskOutputSheet`
    /// shows it) — none of them has a sub agent transcript to resume.
    ///
    /// Both the status gate and the `childSessionId` gate are required: a
    /// resume with no child session has nothing to continue, and the shared
    /// gate (`canRetryManually`) already excludes a run that is genuinely still
    /// live in the registry, so this button never sits on a working run.
    ///
    /// `ignoresRetryState` is passed because a card is often rendered from
    /// persisted history: the persisted `retry_state: "automatic"` describes a
    /// backoff that ended with that process, and honouring it here would leave
    /// a permanently un-retryable card — the exact bug the sub agent card just
    /// fixed.
    private var callbackRetryBlock: AssistantBlock? {
        if case .ended(_, "done")? = retryPhase { return nil }
        guard callback.kind == .finished else { return nil }
        guard let childSessionId = callback.childSessionId,
              !childSessionId.isEmpty else { return nil }
        guard HelperBlockInfo.manuallyRetryableStatuses.contains(callback.status) else { return nil }
        let block = callback.syntheticBlock()
        guard HelperBlockInfo.canRetryManually(HelperBlockInfo.parse(block),
                                              hasChildSession: true) else { return nil }
        return block
    }

    private var retryableBackground: Bool {
        callback.kind == .background && callback.status == "failed"
    }

    /// `interrupted` reads as "Resume" (there was real progress to continue);
    /// a failed or timed-out run reads as "Retry". Same distinction the sub
    /// agent card draws.
    private var callbackRetryIsResume: Bool {
        callback.status == "interrupted"
    }

    /// "in 4 min" / "in 2 hr", localized by the system formatter. Reused rather
    /// than hand-rolled — `RelativeDateTimeFormatter` already covers every
    /// locale this app ships (ListSessionsIntent uses it the same way).
    static func relativeLabel(_ date: Date) -> String {
        let f = RelativeDateTimeFormatter()
        f.unitsStyle = .short
        return f.localizedString(for: date, relativeTo: Date())
    }

    /// "<kind> · <title>". [T-in-chat-search] Built by ChatSearchDisplayText,
    /// which also says where the (searched) title starts.
    private var headline: String { ChatSearchDisplayText.callbackHeadline(callback).text }

    /// [T-in-chat-search] Set by the row that hosts this card.
    @Environment(\.chatSearchMessageId) private var searchMessageId

    private var subline: String {
        if let phase = retryPhase { return phase.label }
        // [T-scheduled-task-card] A firing has no status/elapsed worth showing
        // — it just happened. What matters is which run this is and how many
        // remain, which is also what the model is told to steer by.
        if callback.kind == .scheduled {
            var parts: [String] = []
            if let fire = callback.fireIndex, fire > 0 {
                parts.append(String(format: AppLocalized("Run %d"), fire))
            }
            if let remaining = callback.remaining {
                parts.append(String(format: AppLocalized("%d left"), remaining))
            }
            // [T-scheduled-next-fire] Say whether the task is still planned.
            // Without this the card reads as a completed event, and a user has
            // no way to tell a recurring task from a one-shot that is over —
            // the "别让用户以为这条卡片出现后任务就结束了" point.
            if let next = Self.nextFireDate(callback.nextFireAt) {
                parts.append(String(format: AppLocalized("Next %@"), Self.relativeLabel(next)))
            } else if Self.isLastFire(callback) {
                parts.append(AppLocalized("Task complete"))
            }
            // [T-scheduled-task-detail] Otherwise the next fire time has merely
            // passed (a card scrolled back to from history). Saying "Task
            // complete" there was wrong — device run: "Run 1 · 4 left · Task
            // complete" while the task kept firing. Say nothing about it; the
            // detail page shows the live state.
            if let t = callback.triggerLabel, !t.isEmpty { parts.append(t) }
            // A one-shot / on-completion job has neither count; fall back to
            // the first line of the prompt so the card is never just a title.
            if parts.isEmpty {
                let firstLine = callback.body
                    .split(whereSeparator: \.isNewline)
                    .first.map(String.init) ?? ""
                if !firstLine.isEmpty { parts.append(firstLine) }
            }
            return parts.joined(separator: " · ")
        }
        var parts: [String] = [AgentCallback.localizedStatus(callback.status)]
        if let e = callback.elapsed, !e.isEmpty { parts.append(e) }
        // [T-background-task-callback] Last output line, like Claude Code's
        // "Background command … completed" notice.
        if callback.kind == .background {
            if let last = callback.body.split(whereSeparator: \.isNewline).last(where: {
                !$0.trimmingCharacters(in: .whitespaces).isEmpty
            }) {
                parts.append(String(last.prefix(80)))
            }
            return parts.joined(separator: " · ")
        }
        if callback.kind == .progress {
            if let t = callback.tool, !t.isEmpty { parts.append(t) }
            if let turn = callback.turn, turn > 0 { parts.append(AppLocalized("Turn") + " \(turn)") }
        } else if let s = callback.summary, !s.isEmpty {
            parts.append(s)
        }
        return parts.joined(separator: " · ")
    }

    /// [T-claude-agent-row] Claude tool-call style: the same row without the
    /// card — plain icon, headline, "⎿ status" — at the same fixed height.
    private var isClaudeStyle: Bool { ToolCallStyle.current == .claude }

    var body: some View {
        HStack(spacing: 10) {
            if isClaudeStyle {
                Image(systemName: CompatSymbol.resolve(icon))
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundColor(accent)
                    .frame(width: 22)
            } else {
            ZStack {
                Circle().fill(accent.opacity(0.15))
                Image(systemName: CompatSymbol.resolve(icon))
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundColor(accent)
            }
            .frame(width: 30, height: 30)
            }

            VStack(alignment: .leading, spacing: 2) {
                SearchHighlightText(headline,
                                    key: searchMessageId.map { ChatSearchUnitKey(messageId: $0, blockId: nil, field: .title) },
                                    searchOffset: ChatSearchDisplayText.callbackHeadline(callback).titleOffset)
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundColor(ChatColors.primaryText)
                    .lineLimit(1)
                Text(isClaudeStyle ? "⎿ " + subline : subline)
                    .font(.system(size: isClaudeStyle ? 13 : 12))
                    .foregroundColor(ChatColors.secondaryText)
                    .lineLimit(1)
            }
            Spacer(minLength: 4)
            // [T-callback-retry-affordance] A finished callback that reports a
            // failed / timeout / cancelled / interrupted run is the one place a
            // reader most wants "try that again", and it was the one place with
            // no button: the card only opened the detail sheet.
            //
            // This is deliberately NOT `.rerunFromToolBlock`. A callback is not
            // a message-list tool block — `syntheticBlock()` invents an id and
            // carries no `toolUseId` — so that notification would fire at
            // nothing. The resume path is the safe one and is what the sub
            // agent's own card uses: continue the child's existing transcript
            // (`resumeInterruptedHelper`), never re-post a request.
            //
            // Wrapped in a Button with its own tap area so the card's
            // `.onTapGesture` (open detail) never swallows the tap, and placed
            // before the chevron so the row keeps one trailing affordance.
            if let retryBlock = callbackRetryBlock {
                HelperRetryButton(block: retryBlock,
                                  isResume: callbackRetryIsResume,
                                  diameter: 22, parentSessionId: sessionId ?? vm.sessionId)
                    .padding(.trailing, 2)
            }
            if retryableBackground {
                Button {
                    var info: [String: Any] = ["callback": callback]
                    // ChatMessageRow passes sessionId nil; fall back to the
                    // injected view model so only this conversation's
                    // AIChatView handles the retry notification.
                    if let sid = sessionId ?? vm.sessionId, !sid.isEmpty { info["sessionId"] = sid }
                    NotificationCenter.default.post(name: .retryFailedBackgroundTask, object: nil, userInfo: info)
                } label: {
                    ZStack {
                        Circle().fill(accent.opacity(0.18))
                        Image(systemName: CompatSymbol.resolve("arrow.clockwise"))
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundColor(accent)
                    }
                    .frame(width: 22, height: 22)
                    .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .disabled(vm.isProcessing)
                .opacity(vm.isProcessing ? 0.45 : 1)
                .accessibilityLabel(LKey("Retry this step"))
                .accessibilityIdentifier("backgroundTaskRetryButton")
                .padding(.trailing, 2)
            }
            Image(systemName: CompatSymbol.resolve("chevron.right"))
                .font(.system(size: 12, weight: .semibold))
                .foregroundColor(ChatColors.tertiaryText)
        }
        .padding(.horizontal, isClaudeStyle ? 2 : 12)
        .frame(height: Self.cardHeight)
        .background(RoundedRectangle(cornerRadius: 14)
            .fill(isClaudeStyle ? Color.clear : Color(UIColor.secondarySystemBackground)))
        .overlay(RoundedRectangle(cornerRadius: 14)
            .stroke(isClaudeStyle ? Color.clear : accent.opacity(0.25), lineWidth: 1))
        .contentShape(Rectangle())
        .onTapGesture {
            guard retryPhase != .starting, retryPhase != .queued else { return }
            var info: [String: Any] = ["callback": callbackForDetail()]
            if let sid = sessionId ?? vm.sessionId { info["sessionId"] = sid }
            NotificationCenter.default.post(name: .openAgentCallback, object: nil, userInfo: info)
        }
        .onReceive(NotificationCenter.default.publisher(for: AgentJobRegistry.helperRetryChanged)) { notice in
            guard callback.kind == .finished, let id = notice.object as? String,
                  id == callback.childSessionId else { return }
            retryRevision &+= 1
        }
        .contextMenu {
            // [T-scheduled-cancel-from-card] Cancelling a timer required asking
            // the model to run `minis-scheduled delete --id …`; the card the
            // task fired into had no way to stop it. Shown only while the job is
            // actually still live, so a card scrolled back to from history does
            // not offer to cancel something already finished.
            if callback.kind == .scheduled, isCancellable {
                CompatRoleButton(.destructive) {
                    AgentJobRegistry.shared.cancel(jobId: callback.jobId,
                                                   reason: "user cancelled via card",
                                                   silent: false)
                } label: {
                    Label(LKey("Cancel scheduled task"), systemImage: CompatSymbol.resolve("calendar.badge.minus"))
                }
            }
            Button {
                UIPasteboard.general.string = callbackForDetail().body
            } label: {
                // [T-scheduled-task-card] The body of a scheduled firing is
                // the injected prompt, not a result — say so.
                Label(callback.kind == .scheduled
                        ? AppLocalized("Copy prompt")
                        : AppLocalized("Copy result"),
                      systemImage: CompatSymbol.resolve("doc.on.doc"))
            }.disabled(retryPhase?.busy == true)
        }
        // [T-agent-callback-card-width] Horizontal inset deliberately NOT applied
        // here — see `AgentCallbackCellView.horizontalInset` and the call site in
        // ChatMessageViews. Applying it inside the 900pt content cap made the
        // card 868pt while the delegate-tool card beside it, whose cell pads
        // outside the cap, measured the full 900.
        .padding(.vertical, 4)
        .accessibilityIdentifier("agentCallback")
    }
}

// MARK: - Background task output  [T-background-task-callback]

/// What a finished background command printed, opened from its card.
struct BackgroundTaskOutputSheet: View {
    let callback: AgentCallback
    @Environment(\.presentationMode) private var presentationMode

    var body: some View {
        NavigationView {
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 6) {
                        Image(systemName: CompatSymbol.resolve(callback.status == "done" ? "checkmark.circle.fill" : "xmark.circle.fill"))
                            .foregroundColor(callback.status == "done" ? .green : .red)
                        Text(AgentCallback.localizedStatus(callback.status))
                        if let e = callback.elapsed, !e.isEmpty {
                            Text("· " + e).foregroundColor(ChatColors.secondaryText)
                        }
                    }
                    .font(.system(size: 14, weight: .medium))
                    Text(callback.body.isEmpty ? AppLocalized("No output") : callback.body)
                        .font(.system(size: 12, design: .monospaced))
                        .foregroundColor(ChatColors.primaryText)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(12)
                        .background(RoundedRectangle(cornerRadius: 12).fill(Color(UIColor.secondarySystemBackground)))
                        .compatTextSelection()
                }
                .padding(16)
            }
            .navigationBarTitle(Text(callback.title.isEmpty ? AppLocalized("Background task") : callback.title),
                                displayMode: .inline)
            .navigationBarItems(
                leading: Button {
                    UIPasteboard.general.string = callback.body
                } label: {
                    Image(systemName: CompatSymbol.resolve("doc.on.doc"))
                },
                trailing: Button(AppLocalized("Done")) {
                    presentationMode.wrappedValue.dismiss()
                })
        }
        .navigationViewStyle(StackNavigationViewStyle())
    }
}

// MARK: - Running tasks  [T-running-tasks-sheet]

/// What "N running tasks" counts, for ONE conversation: its background shell
/// commands and its sub agents that are really still running.
///
/// The line used to add the app-wide background count to every delegate
/// block of the message still marked running. A block left "running" in
/// history (app killed mid-run) or another conversation's background command
/// kept the line on a finished chat.
@MainActor
enum RunningTasks {
    struct Item: Identifiable {
        enum Kind { case shell, agent, tool }
        let id: String
        let kind: Kind
        let title: String
        let startedAt: Date
        let jobId: String?
        let state: String?
        let sessionId: String?
        let pid: Int32?
        let stop: () -> Void
    }

    /// `includeForeground`: also the turn's own running shell commands (the
    /// sheet lists them so one can be stopped; the "N running tasks" count,
    /// like Claude's, is only about background work).
    static func items(sessionId: String?, includeForeground: Bool = false) -> [Item] {
        CommandTaskRegistry.shared.reclaimExpired()
        let agentSnapshots = AgentJobRegistry.shared.runtimeSnapshots(sessionId: sessionId)
        let agentIDs = Set(agentSnapshots.compactMap(\.agentJobId))
        let childRunSessions = Set(agentSnapshots.compactMap(\.sessionId))
        let directlyScopedCommands = CommandTaskRegistry.shared.runtimeSnapshots(sessionId: sessionId)
        let linkedChildCommands = CommandTaskRegistry.shared.runtimeSnapshots().filter { snapshot in
            snapshot.agentJobId.map { agentIDs.contains($0) } ?? false
        }
        let commandSnapshots = (directlyScopedCommands + linkedChildCommands).reduce(into: [String: RuntimeTaskSnapshot]()) {
            $0[$1.id] = $1
        }.values.sorted { $0.startedAt < $1.startedAt }.filter { snapshot in
            guard let sessionId else { return true }
            return snapshot.sessionId == sessionId
                || (snapshot.sessionId.map { childRunSessions.contains($0) } ?? false)
                || (snapshot.agentJobId.map { agentIDs.contains($0) } ?? false)
        }
        let commandIDs = Set(commandSnapshots.map(\.id))
        var out: [Item] = BackgroundToolRegistry.list(sessionId: sessionId)
            .filter { !commandIDs.contains($0.id) }
            .map { e in
            Item(id: e.id, kind: .shell, title: e.title, startedAt: e.startedAt,
                 jobId: e.id, state: "running", sessionId: e.sessionId, pid: nil,
                 stop: { BackgroundToolRegistry.cancel(e.id) })
        }
        for snapshot in commandSnapshots {
            let commandID = snapshot.id
            out.append(Item(id: "command:\(commandID)", kind: .shell,
                            title: snapshot.title, startedAt: snapshot.startedAt,
                            jobId: commandID, state: snapshot.state,
                            sessionId: snapshot.sessionId, pid: snapshot.pid > 0 ? snapshot.pid : nil,
                            stop: {
                                if BackgroundToolRegistry.contains(commandID) {
                                    BackgroundToolRegistry.cancel(commandID)
                                } else if ForegroundToolRegistry.contains(commandID) {
                                    ForegroundToolRegistry.stop(commandID)
                                } else {
                                    _ = AIChatViewModel.stopShellJob(commandID)
                                }
                            }))
        }
        for snapshot in agentSnapshots where snapshot.isActive {
            let jobId = snapshot.agentJobId ?? snapshot.id
            out.append(Item(id: "agent:\(jobId)", kind: .agent, title: snapshot.title,
                            startedAt: snapshot.startedAt, jobId: jobId,
                            state: snapshot.state, sessionId: snapshot.sessionId, pid: nil,
                            stop: { AgentJobRegistry.shared.cancel(jobId: jobId, reason: "user stopped via running tasks", silent: false) }))
        }
        if includeForeground {
            for e in ForegroundToolRegistry.list(sessionId: sessionId) where !commandIDs.contains(e.id) {
                let id = e.id
                out.append(Item(id: "tool:\(id)", kind: .tool, title: e.title, startedAt: e.startedAt,
                                jobId: id, state: "running", sessionId: e.sessionId, pid: nil,
                                stop: { ForegroundToolRegistry.stop(id) }))
            }
        }
        return out.sorted { $0.startedAt < $1.startedAt }
    }

    static func count(sessionId: String?) -> Int { items(sessionId: sessionId).count }

    /// Opens the list as a half sheet.
    static func presentSheet(sessionId: String?) {
        TopSheetPresenter.present { close in
            RunningTasksSheet(sessionId: sessionId, onClose: close)
        }
    }
}

/// Claude-style list of what is running, each with its own stop button.
struct RunningTasksSheet: View {
    let sessionId: String?
    let onClose: () -> Void
    @State private var items: [RunningTasks.Item] = []
    @State private var now = Date()
    private let tick = Timer.publish(every: 1, on: .main, in: .common).autoconnect()

    var body: some View {
        NavigationView {
            List {
                if items.isEmpty {
                    Text(AppLocalized("No running tasks"))
                        .foregroundColor(ChatColors.secondaryText)
                }
                ForEach(items) { item in
                    HStack(spacing: 10) {
                        Image(systemName: CompatSymbol.resolve(item.kind == .agent ? "person.2" : "terminal"))
                            .font(.system(size: 15))
                            .foregroundColor(.blue)
                            .frame(width: 24)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(verbatim: item.title.isEmpty ? AppLocalized("Background task") : item.title)
                                .font(.system(size: 15))
                                .lineLimit(2)
                            Text(verbatim: (item.kind == .shell ? AppLocalized("Background task")
                                            : item.kind == .tool ? AppLocalized("Running command") : AppLocalized("Sub agent"))
                                     + " · " + ToolGroupRowView.durationText(max(0, now.timeIntervalSince(item.startedAt))))
                                .font(.system(size: 12))
                                .foregroundColor(ChatColors.secondaryText)
                            if let jobId = item.jobId {
                                Text(verbatim: "jobId=\(jobId) state=\(item.state ?? "unknown")")
                                    .font(.system(size: 10, design: .monospaced))
                                    .foregroundColor(ChatColors.secondaryText)
                                    .lineLimit(1)
                            }
                            if let sid = item.sessionId {
                                Text(verbatim: "session=\(sid)\(item.pid.map { " pid=\($0)" } ?? "")")
                                    .font(.system(size: 10, design: .monospaced))
                                    .foregroundColor(ChatColors.secondaryText)
                                    .lineLimit(1)
                            }
                        }
                        Spacer(minLength: 4)
                        Button {
                            item.stop()
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { reload() }
                        } label: {
                            Image(systemName: CompatSymbol.resolve("stop.circle.fill"))
                                .font(.system(size: 22))
                                .foregroundColor(.red)
                        }
                        .buttonStyle(PlainButtonStyle())
                        .accessibilityLabel(Text(AppLocalized("Stop")))
                    }
                    .padding(.vertical, 4)
                }
            }
            .navigationBarTitle(Text(AppLocalized("Running tasks")), displayMode: .inline)
            .navigationBarItems(trailing: Button(AppLocalized("Done")) { onClose() })
        }
        .navigationViewStyle(StackNavigationViewStyle())
        .onAppear { reload() }
        .onReceive(tick) { date in
            now = date
            reload()
        }
    }

    private func reload() {
        items = RunningTasks.items(sessionId: sessionId, includeForeground: true)
    }
}
