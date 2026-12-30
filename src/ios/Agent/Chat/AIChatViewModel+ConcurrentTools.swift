//
//  AIChatViewModel+ConcurrentTools.swift
//  MinisApp
//
//  Concurrent tool execution: dispatches up to `maxConcurrentTools` tool
//  calls in parallel via TaskGroup, waits for all to complete, then
//  returns results ordered to match the original tool_use sequence
//  (Anthropic API requires tool_result order to mirror tool_use order
//  within the same user message).
//
//  Created for T-concurrent-tools 2026-05-25.
//

import Foundation
import UIKit

private let ctLogger = AppLogger(category: "AIChatVM")

// MARK: - [T-tool-title-reminder] Gentle one-time nudge for a missing tool_title

/// Some models skip the `tool_title` argument even though the schema marks it
/// required. The tool still runs, but its card can only show the raw command
/// (e.g. a long `ssh user@… 'cd ~/src/…'` line), which reads poorly.
///
/// The model gets a short, soft `<system-reminder>` appended to the result of
/// a titled tool that came back without a title — not every time: on the 1st,
/// 11th, 21st… such call. The counting and throttling live in
/// `ToolLoopDetector.recordToolTitle` (the loop detector's lock, warning
/// buckets and reset lifecycle); this type only holds the text and the
/// display-side helpers.
///
/// Only the model-facing copy carries it. The live tool card shows the tool's
/// own output, and the reload paths strip it with `stripForDisplay`, so the
/// user never sees the note.
enum ToolTitleReminder {
    /// Unique tag inside the reminder, so detection and stripping never touch
    /// any other `<system-reminder>` (cancel notices, offload stubs, …).
    static let marker = "[minis:tool-title-reminder]"

    static let text = "<system-reminder>\(marker) This is a soft reminder. This tool call has no `tool_title`; please include a short one next time.</system-reminder>"

    /// True when the call has no usable title: absent, not a string, or blank.
    static func isMissingTitle(_ args: [String: Any]) -> Bool {
        guard let title = args["tool_title"] as? String else { return true }
        return title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// Only tools whose schema asks for a title (built-in tools); MCP and other
    /// tools without the parameter are never "missing" one.
    static func declaresTitle(_ parameterNames: some Sequence<String>) -> Bool {
        parameterNames.contains("tool_title")
    }

    /// Append the note to a tool result's content, after the real output.
    static func appending(to content: String) -> String {
        content.isEmpty ? text : content + "\n\n" + text
    }

    private static let displayRe = try! NSRegularExpression(
        pattern: "\\n*<system-reminder>\\[minis:tool-title-reminder\\][\\s\\S]*?</system-reminder>"
    )

    /// The tool output as the user should see it: this note removed, nothing
    /// else touched (other reminders, e.g. a cancel notice, stay).
    static func stripForDisplay(_ text: String) -> String {
        guard text.contains(marker) else { return text }
        let ns = text as NSString
        return displayRe.stringByReplacingMatches(
            in: text, range: NSRange(location: 0, length: ns.length), withTemplate: "")
    }
}
// END ToolTitleReminder

extension AIChatViewModel {

    /// Hard cap on simultaneous in-flight tool executions per agent turn.
    /// 10 is the requested ceiling; iSH itself can fan out further but
    /// concurrent shell forks on the emulator past this start to compete
    /// for emulator scheduling. Defined with the other caps in
    /// `ConcurrencyLimits` ([T-limits-per-parent]).
    static var maxConcurrentTools: Int { ConcurrencyLimits.toolsPerTurn }

    /// Set-typed view of currently-running shell PIDs.
    ///
    /// R18.1 E4: backed by `CommandTaskRegistry`'s per-job snapshots for this
    /// VM's session, so concurrent `shell_execute` calls each keep their own
    /// PID. Falls back to the legacy singular `runningCommandPid` slot for
    /// paths that still write it directly (the `.device` shell, batch-stop
    /// clears). The setter keeps the old single-slot contract so existing
    /// callers (`runningCommandPids.removeAll()`) keep working.
    ///
    /// [T-ios-concurrent-toolcall-dup-id]
    var runningCommandPids: Set<Int32> {
        get {
            let live = CommandTaskRegistry.shared.livePIDs(sessionId: sessionId)
            if !live.isEmpty { return Set(live) }
            return runningCommandPid > 0 ? [runningCommandPid] : []
        }
        set { runningCommandPid = newValue.first ?? 0 }
    }

    /// Mirror the registry's live tasks for this VM onto the legacy
    /// `runningCommandPid` / `commandStartTime` published slots. Main actor
    /// only (the VM is @MainActor). Only clears the slot when it is empty or
    /// its PID was reported by the registry, so a concurrent `.device` shell
    /// that still sets the legacy slot directly is not clobbered.
    func syncRunningCommandSlot() {
        let registry = CommandTaskRegistry.shared
        if let latest = registry.latestActive(sessionId: sessionId) {
            if runningCommandPid != latest.pid { runningCommandPid = latest.pid }
            commandStartTime = latest.startedAt
        } else if runningCommandPid == 0 || registry.ownsPID(runningCommandPid, sessionId: sessionId) {
            if runningCommandPid != 0 { runningCommandPid = 0 }
            commandStartTime = nil
        }
    }

    /// R18.1 E4: stop exactly the shell work one tool call started. Marks only
    /// that job's current entry cancelled and signals only its PID(s) on the
    /// existing serial kill queue (never on the caller's thread). Used by the
    /// single-tool stop path in `ForegroundToolRegistry`; does not affect
    /// sibling jobs. The batch Stop button keeps using
    /// `ISHExecutionCoordinator.stopAllNonisolated`.
    @discardableResult
    nonisolated static func stopShellJob(_ jobId: String) -> Int {
        let targets = CommandTaskRegistry.shared.requestStop(jobId: jobId)
        for target in targets where target.source == .ish {
            ISHExecutionCoordinator.killQueue.async {
                ISHShellExecutor.killProcessGroup(target.pid)
            }
        }
        // R19 E4: single-tool stop now gets the same 3s grace as the batch
        // stop. If the killed iSH command stays blocked in host I/O, the
        // coordinator abandons exactly this job and returns its result.
        // Device/builtin handles are cancelled by the registry handler.
        ISHExecutionCoordinator.armAbandon(jobId: jobId, after: ISHExecutionCoordinator.stopAbandonGrace)
        return targets.count
    }

    /// Tiny actor wrapping the per-turn image budget so concurrent tool
    /// tasks can race-free claim a slot for their image bytes.
    /// `reserveSlot()` returns true iff a slot was claimed; the caller
    /// then attaches `imageData` to its toolResult. False → caller must
    /// substitute a text placeholder.
    actor BatchImageBudget {
        private var remaining: Int
        private(set) var strippedCount: Int = 0

        init(initial: Int) { self.remaining = max(0, initial) }

        /// Claim one image slot. Returns true if granted.
        func reserveSlot() -> Bool {
            if remaining > 0 {
                remaining -= 1
                return true
            }
            strippedCount += 1
            return false
        }

        var strippedSoFar: Int { strippedCount }
    }

    /// Outcome of executing a single tool call. Collected by each child
    /// task and merged in original index order by the outer dispatcher.
    struct ToolExecOutcome {
        let toolId: String
        let toolName: String
        let resultPart: AgentContentPart            // .toolResult(...)
        let snapshotEntry: (toolName: String, snapshot: ToolSnapshot)?
        let snapshotItem: ToolSnapshotItem?
        let cancelled: Bool
    }

    /// Execute a single tool use, returning a self-contained outcome.
    /// All mutations to `messages[msgIdx].blocks[blockIdx]` happen inside
    /// (the VM is @MainActor so this is safe even when invoked from
    /// concurrent child tasks). The outcome carries the toolResult part,
    /// snapshot, and cancellation flag so the dispatcher can collect them
    /// in original tool_use order after every child task completes.
    func executeSingleToolUse(
        tu: StreamResult.ToolEntry,
        msgIdx: Int,
        tools: [AgentToolDefinition],
        searchEntryId: String?,
        batchBudget: BatchImageBudget,
        call: CallKey,
        messageID: UUID
    ) async -> ToolExecOutcome {
        let blockIdx = tu.blockIdx
        let owner = call.batch.turn.handle
        let blockID = messages.indices.contains(msgIdx) && messages[msgIdx].id == messageID
            && messages[msgIdx].blocks.indices.contains(blockIdx) ? messages[msgIdx].blocks[blockIdx].id : nil
        func isLiveBlock() -> Bool {
            guard let blockID, owner == r20SessionHandle, r20CanCommit(owner), messages.indices.contains(msgIdx),
                  messages[msgIdx].id == messageID, messages[msgIdx].blocks.indices.contains(blockIdx) else { return false }
            return messages[msgIdx].blocks[blockIdx].id == blockID
        }

        // [T-perf-cpu-probe] Every tool call in the app funnels through this
        // function, so one pair of samples here covers them all — no per-tool
        // instrumentation to keep in sync as tools are added.
        //
        // `defer` rather than a call before each `return`: this function exits
        // from many places (early cancel checks, per-tool error paths, two
        // catch blocks), and a missed exit would silently drop the "after"
        // sample for exactly the failure cases most worth measuring.
        // [T-perf-cpu-probe] Identify WHICH conversation issued the call, not
        // just which tool ran. A sub agent reports its job id (and its agent
        // name, since several agents can share a tool and the name is what a
        // reader recognises); the main conversation reports its session id.
        // Without this, a `browser_use` line under concurrent sub agents says
        // the tool is expensive but not which agent is spending it.
        let perfJobId: String = {
            if let cfg = helperConfig {
                let name = cfg.subAgentName.isEmpty ? "builtin" : cfg.subAgentName
                return "\(name)#\(cfg.jobId.prefix(8))"
            }
            return "main:\(sessionId?.prefix(8) ?? "none")"
        }()
        let perfStarted = PerfProbe.toolBefore(tool: tu.name, job: perfJobId)
        defer { PerfProbe.toolAfter(tool: tu.name, job: perfJobId, started: perfStarted) }
        // Private mode only exposes tools whose storage can be proven confined
        // to the leased root. This decision is made from the captured call,
        // never from whichever chat becomes visible while a tool is queued.
        if !r20CanCommit(call.batch.turn.handle) {
            return ToolExecOutcome(
                toolId: tu.id, toolName: tu.name,
                resultPart: .toolResult(id: tu.id, name: tu.name,
                                        content: "Error: this conversation is closed, expired or changed generation.", isError: true),
                snapshotEntry: nil, snapshotItem: nil, cancelled: true
            )
        }
        if r20SessionHandle.isEphemeral && !["memory_get", "todo_write"].contains(tu.name) {
            return ToolExecOutcome(
                toolId: tu.id, toolName: tu.name,
                resultPart: .toolResult(id: tu.id, name: tu.name,
                                        content: "Error: this tool is unavailable in temporary chats because it can access data outside the protected conversation.", isError: true),
                snapshotEntry: nil, snapshotItem: nil, cancelled: false
            )
        }
        // [T-crash-breadcrumbs] Tool name only - never its arguments.
        let crumbTool = String(tu.name.prefix(40))
        CrashBreadcrumbs.record("tool.start", detail: crumbTool)
        defer { CrashBreadcrumbs.record("tool.end", detail: crumbTool) }

        // Graceful cancel pre-check: any task that begins after the user
        // tapped Stop short-circuits with a synthetic cancellation result
        // so history stays paired.
        if Task.isCancelled || self.userDidCancel || !isLiveBlock() {
            let cancelContent = "<system-reminder>The user cancelled this operation. The returned result may be incomplete.</system-reminder>"
            if isLiveBlock() {
                messages[msgIdx].blocks[blockIdx].toolStatus = .cancelled
                messages[msgIdx].blocks[blockIdx].content = cancelContent
            }
            let cancelSnap = ToolSnapshot(type: .text, text: cancelContent, mediaRef: nil, duration: nil)
            let item = ToolSnapshotItem(
                id: tu.id, toolName: tu.name, snapshot: cancelSnap,
                mediaResolver: await ChatStore.shared.mediaFileURLResolver()
            )
            return ToolExecOutcome(
                toolId: tu.id, toolName: tu.name,
                resultPart: .toolResult(id: tu.id, name: tu.name, content: cancelContent, isError: true),
                snapshotEntry: (toolName: tu.name, snapshot: cancelSnap),
                snapshotItem: item,
                cancelled: true
            )
        }

        var toolOutput: String = ""
        var toolSuccess: Bool = false
        var toolImageData: Data?
        var toolImageMimeType: String?
        var toolImageLinuxPath: String?
        var toolPageURL: String?
        var cancelledHere = false

        // Loop-detector pre-check: short-circuit when the model is stuck
        // in a runaway pattern (unknown tool spam, no-progress polling, etc).
        let loopPreCheck = toolLoopDetector.check(toolName: tu.name, params: tu.args)
        if loopPreCheck.level == .critical, let blockedMsg = loopPreCheck.message {
            toolOutput = blockedMsg
            toolSuccess = false
            if msgIdx < messages.count, blockIdx < messages[msgIdx].blocks.count {
                messages[msgIdx].blocks[blockIdx].content = blockedMsg
                messages[msgIdx].blocks[blockIdx].toolStatus = .failed(message: "loop blocked")
            }
            toolLoopDetector.record(
                toolName: tu.name, params: tu.args,
                result: nil, errorMessage: blockedMsg, toolCallId: tu.id
            )
            let blockedSnap = ToolSnapshot(type: .text, text: blockedMsg, mediaRef: nil, duration: nil)
            let item = ToolSnapshotItem(
                id: tu.id, toolName: tu.name, snapshot: blockedSnap,
                mediaResolver: await ChatStore.shared.mediaFileURLResolver()
            )
            return ToolExecOutcome(
                toolId: tu.id, toolName: tu.name,
                resultPart: .toolResult(id: tu.id, name: tu.name, content: blockedMsg, isError: true),
                snapshotEntry: (toolName: tu.name, snapshot: blockedSnap),
                snapshotItem: item,
                cancelled: false
            )
        }

        // JSON Repair (T-tool-json-repair b2c4f8a6).
        var toolArgs: [String: Any] = tu.args
        let needsRepair: Bool = {
            guard let toolDef = tools.first(where: { $0.name == tu.name }) else { return false }
            if tu.args.isEmpty && !toolDef.required.isEmpty { return true }
            for field in toolDef.required {
                guard let raw = tu.args[field] else { return true }
                if raw is NSNull { return true }
                if let s = raw as? String,
                   s.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return true }
                if !(raw is String) && !(raw is [Any]) && !(raw is [String: Any]) { return true }
            }
            return false
        }()
        // [T-truncated-args-visibility #119] Tracks whether THIS call's
        // arguments arrived truncated and were glued shut by the repair pass.
        // Non-nil ⇒ the args are not what the model actually emitted.
        var truncationRepairTag: String? = nil
        if needsRepair {
            let rawJoined = tu.inputChunkRing.joined()
            let repairOutcome = Self.repairToolArgs(
                name: tu.name, args: tu.args, rawTail: rawJoined, tools: tools
            )
            if !repairOutcome.repairs.isEmpty {
                AppLogger(category: "ToolPreflight").warning(
                    "[ToolRepair] REPAIRED tool=\(tu.name) id=\(tu.id) strategies=[\(repairOutcome.repairs.joined(separator: ", "))] beforeKeys=[\(tu.args.keys.sorted().joined(separator: ","))] afterKeys=[\(repairOutcome.args.keys.sorted().joined(separator: ","))] rawChars=\(rawJoined.count)"
                )
                toolArgs = repairOutcome.args
                // Only the truncation strategy means "the value itself was cut
                // short". Type-coercion and fuzzy-name repairs fix the SHAPE of
                // a fully-received argument and are not a data-loss signal.
                truncationRepairTag = repairOutcome.repairs.first { $0.hasPrefix("truncation+") }
            }
        }

        // [T-truncated-args-visibility #119] Refuse to execute a WRITE whose
        // argument stream was truncated.
        //
        // The repair pass closes an unterminated JSON string by appending `"}`,
        // which for file_write is indistinguishable from the model having ended
        // `content` right there: the JSON parses, every required field is
        // present, preflight passes, and a HALF file lands on disk while both
        // the UI and the model's tool result report plain success. The user
        // finds a truncated file later; the model, seeing "success", keeps
        // building on it.
        //
        // For writes a partial artifact is strictly worse than none — it is
        // silent corruption of the user's data, and unlike a blocked call it
        // cannot be recovered by simply retrying. Read-only and shell tools
        // keep the existing repair-and-run behaviour: there the repaired call
        // is at worst a wasted round-trip, and refusing them would regress
        // recoveries that work today.
        if let tag = truncationRepairTag,
           tu.name == "file_write" || tu.name == "file_edit" {
            let path = (toolArgs["path"] as? String) ?? (toolArgs["file_path"] as? String) ?? ""
            AppLogger(category: "ToolPreflight").warning(
                "[ToolRepair] REFUSED truncated write tool=\(tu.name) id=\(tu.id) strategy=\(tag) path=\(path)"
            )
            let uiMessage = AppLocalized("Blocked: arguments were truncated in transit")
            let modelMessage = """
            Error: This call was NOT executed. Its argument stream was truncated in transit \
            (repair strategy: \(tag)), so the `content` your client sent was cut short and would \
            have written an incomplete file\(path.isEmpty ? "" : " to \(path)"). Nothing was \
            written to disk — the target file is unchanged.

            The most likely cause is the response hitting its output-token limit mid-argument. \
            Re-issue this write in smaller pieces: write the first part, then append the rest \
            with follow-up calls, rather than repeating the same oversized call.
            """
            if msgIdx < messages.count, blockIdx < messages[msgIdx].blocks.count {
                messages[msgIdx].blocks[blockIdx].content = uiMessage
                messages[msgIdx].blocks[blockIdx].toolStatus = .failed(message: uiMessage)
            }
            toolLoopDetector.record(
                toolName: tu.name, params: tu.args,
                result: nil, errorMessage: modelMessage, toolCallId: tu.id
            )
            let refusedSnap = ToolSnapshot(type: .text, text: modelMessage, mediaRef: nil, duration: nil)
            let item = ToolSnapshotItem(
                id: tu.id, toolName: tu.name, snapshot: refusedSnap,
                mediaResolver: await ChatStore.shared.mediaFileURLResolver()
            )
            return ToolExecOutcome(
                toolId: tu.id, toolName: tu.name,
                resultPart: .toolResult(id: tu.id, name: tu.name, content: modelMessage, isError: true),
                snapshotEntry: (toolName: tu.name, snapshot: refusedSnap),
                snapshotItem: item,
                cancelled: false
            )
        }

        // [T-offload-placeholder-write-guard issue #374] Refuse to execute a
        // WRITE whose payload IS an offload placeholder.
        //
        // offloadContextIfNeeded rewrites a historical file_write's `content`
        // argument in `agentHistory` to the "[CONTEXT OFFLOADED] … saved to: …"
        // stub, to reclaim the tokens. That rewritten tool_use is what the model
        // sees from then on — so a call re-issued from it (a retry, a resumed
        // pending call, the model copying its own earlier call) carries the
        // ~130-char stub where the real file body used to be. Nothing in the
        // write path could tell the difference: the args are complete and
        // well-formed, so the stub landed on disk over the user's real file and
        // was reported as a plain success with a byte count matching the stub.
        //
        // Same reasoning as the truncated-write refusal above: for a write, a
        // wrong artifact is strictly worse than none, and it silently destroys
        // data. Refuse, and tell the model what actually happened so it re-reads
        // the offloaded file instead of repeating the call verbatim. Reads and
        // shell calls are untouched — a stub as a *path* is just a miss.
        if tu.name == "file_write" || tu.name == "file_edit" {
            // Only the fields whose value BECOMES file bytes: file_write's
            // `content` and file_edit's replacement text. A stub in
            // file_edit's `old_string` is merely a search that will not match,
            // which the edit tool already reports clearly.
            let payloadKeys = tu.name == "file_write" ? ["content"] : ["new_string"]
            // Both stub formats, current and legacy — see isOffloadedStub.
            if let offendingKey = payloadKeys.first(where: {
                guard let v = toolArgs[$0] as? String else { return false }
                return Self.isOffloadedStub(v)
            }) {
                let path = (toolArgs["path"] as? String) ?? (toolArgs["file_path"] as? String) ?? ""
                AppLogger(category: "ToolPreflight").warning(
                    "[ToolRepair] REFUSED offload-placeholder write tool=\(tu.name) id=\(tu.id) field=\(offendingKey) path=\(path)"
                )
                let uiMessage = AppLocalized("Blocked: content was offloaded from context")
                let modelMessage = """
                Error: This call was NOT executed. Its `\(offendingKey)` is an offload \
                placeholder, not real content — the original text was moved out of context \
                to free tokens, and only a reference notice survived in the conversation. \
                Writing it would have replaced the file\(path.isEmpty ? "" : " at \(path)") \
                with that notice. Nothing was written to disk — the target file is unchanged.

                Use file_read on the path named inside the placeholder to recover the real \
                content, then re-issue this write with it. Do not resend the placeholder.
                """
                if msgIdx < messages.count, blockIdx < messages[msgIdx].blocks.count {
                    messages[msgIdx].blocks[blockIdx].content = uiMessage
                    messages[msgIdx].blocks[blockIdx].toolStatus = .failed(message: uiMessage)
                }
                toolLoopDetector.record(
                    toolName: tu.name, params: tu.args,
                    result: nil, errorMessage: modelMessage, toolCallId: tu.id
                )
                let refusedSnap = ToolSnapshot(type: .text, text: modelMessage, mediaRef: nil, duration: nil)
                let item = ToolSnapshotItem(
                    id: tu.id, toolName: tu.name, snapshot: refusedSnap,
                    mediaResolver: await ChatStore.shared.mediaFileURLResolver()
                )
                return ToolExecOutcome(
                    toolId: tu.id, toolName: tu.name,
                    resultPart: .toolResult(id: tu.id, name: tu.name, content: modelMessage, isError: true),
                    snapshotEntry: (toolName: tu.name, snapshot: refusedSnap),
                    snapshotItem: item,
                    cancelled: false
                )
            }
        }

        // The argument validator is silent for unknown names. Check the turn's
        // tool set separately so a hidden tool can never reach dispatch.
        let declared = tools.contains(where: { $0.name == tu.name })
        let validation = declared
            ? Self.preflightValidateToolCall(name: tu.name, args: toolArgs, tools: tools)
            : "Unknown tool: this tool was not offered in this turn."
        if let preflightError = validation {
            let chunkRing = tu.inputChunkRing
            AppLogger(category: "ToolPreflight").warning(
                "[ToolPreflight] BLOCKED tool=\(tu.name) id=\(tu.id) reason=\"\(preflightError)\" argsKeys=[\(tu.args.keys.sorted().joined(separator: ","))] chunkCount=\(chunkRing.count) lastChunkChars=\(chunkRing.last?.count ?? 0)"
            )
            // The helper card interprets a plain string as a still-running job.
            let rejectedHelper = !declared && tu.name == SubAgentDefinition.toolName
            let uiMessage = rejectedHelper
                ? Self.jsonString(["ok": false, "status": "rejected", "reason": "tools_disabled",
                                   "detail": Self.toolsDisabledMessage])
                : AppLocalized("Blocked invalid tool call")
            let modelMessage: String
            if rejectedHelper {
                modelMessage = uiMessage
            } else if declared {
                modelMessage = "Error: Tool call rejected before execution. \(preflightError) Correct the arguments before retrying."
            } else {
                modelMessage = "Error: \(preflightError) Nothing was executed. Use only the tools offered for this turn."
            }
            if msgIdx < messages.count, blockIdx < messages[msgIdx].blocks.count {
                messages[msgIdx].blocks[blockIdx].content = uiMessage
                messages[msgIdx].blocks[blockIdx].toolStatus = .failed(message: uiMessage)
            }
            // [T-user-ask-notsent-merge] Fold it into a run of not-sent asks.
            if tu.name == UserAskTool.name { regroupUserAskNotSent(msgIdx: msgIdx) }
            toolLoopDetector.record(
                toolName: tu.name, params: tu.args,
                result: nil, errorMessage: modelMessage, toolCallId: tu.id
            )
            let blockedSnap = ToolSnapshot(type: .text, text: modelMessage, mediaRef: nil, duration: nil)
            let item = ToolSnapshotItem(
                id: tu.id, toolName: tu.name, snapshot: blockedSnap,
                mediaResolver: await ChatStore.shared.mediaFileURLResolver()
            )
            return ToolExecOutcome(
                toolId: tu.id, toolName: tu.name,
                resultPart: .toolResult(id: tu.id, name: tu.name, content: modelMessage, isError: true),
                snapshotEntry: (toolName: tu.name, snapshot: blockedSnap),
                snapshotItem: item,
                cancelled: false
            )
        }

        // [T-permission-v2] One gate for every tool call, before dispatch.
        //
        // 1.x only asked about `apple-*` offloads, and only by looking at the
        // first token — `sh -c '…'` walked straight past it, and shell /
        // file_write / browser_use had no approval at all. Now the call is
        // classified (ToolRiskClassifier), the global mode + category overrides
        // decide the level (spec §5.4), and an unattended run never blocks on a
        // sheet it cannot answer.
        //
        // The running context is part of the decision, not an afterthought:
        // a sub agent inherits its PARENT session's grants, and a programmatic
        // / background run is told "no one can approve this" immediately.
        //
        // The one programmatic origin that still has a user behind it is the
        // answer to a deferred `user_ask` with the app in the foreground — the
        // same exception `computeUserAskExposure()` makes.
        let permissionForeground = UIApplication.shared.applicationState != .background
        let programmaticUserAnswer = programmaticTurnOrigin == .userAskAnswer && !programmaticSilentTurn
        let userIsPresent = permissionForeground
            && (programmaticTurnOrigin == nil || programmaticUserAnswer)
        let permissionContext = PermissionRunContext(
            sessionId: PermissionRunContext.normalizedSessionId(helperConfig?.parentSessionId ?? sessionId),
            isSubAgent: helperConfig != nil,
            canReachUser: helperConfig == nil && userIsPresent
        )
        let permission = await OffloadPermissionManager.shared.evaluate(
            toolName: tu.name, args: toolArgs, context: permissionContext
        )
        if !permission.decision.allowed {
            let modelMessage = permission.decision.message
            let uiMessage = permission.decision.uiMessage.isEmpty
                ? AppLocalized("Blocked by permission settings")
                : permission.decision.uiMessage
            ctLogger.info("[PermissionV2] DENIED tool=\(tu.name) risk=\(permission.decision.risk.rawValue) category=\(permission.decision.category?.rawValue ?? "-")")
            if msgIdx < messages.count, blockIdx < messages[msgIdx].blocks.count {
                messages[msgIdx].blocks[blockIdx].content = uiMessage
                messages[msgIdx].blocks[blockIdx].toolStatus = .failed(message: uiMessage)
            }
            toolLoopDetector.record(
                toolName: tu.name, params: tu.args,
                result: nil, errorMessage: modelMessage, toolCallId: tu.id
            )
            let deniedSnap = ToolSnapshot(type: .text, text: modelMessage, mediaRef: nil, duration: nil)
            let item = ToolSnapshotItem(
                id: tu.id, toolName: tu.name, snapshot: deniedSnap,
                mediaResolver: await ChatStore.shared.mediaFileURLResolver()
            )
            return ToolExecOutcome(
                toolId: tu.id, toolName: tu.name,
                resultPart: .toolResult(id: tu.id, name: tu.name, content: modelMessage, isError: true),
                snapshotEntry: (toolName: tu.name, snapshot: deniedSnap),
                snapshotItem: item,
                cancelled: false
            )
        }

        let argsJson: String = {
            if let data = try? JSONSerialization.data(withJSONObject: toolArgs),
               let str = String(data: data, encoding: .utf8) {
                return str
            }
            return "{}"
        }()

        do {
        if Task.isCancelled || self.userDidCancel || !isLiveBlock() { throw CancellationError() }
        switch tu.name {
        case "web_search":
            guard AgentToolSwitch.webSearch.isEnabled else {
                toolOutput = Self.toolsDisabledMessage
                toolSuccess = false
                break
            }
            let result = await WebSearchService.search(argsJson: argsJson, currentEntryId: searchEntryId,
                                                       sessionId: sessionId)
            toolOutput = result.output
            toolSuccess = result.success
            if msgIdx < messages.count, blockIdx < messages[msgIdx].blocks.count {
                messages[msgIdx].blocks[blockIdx].content = result.output
            }

        case "shell_execute":
            // Validate the original typed values, not a JSON re-encoding that
            // could turn NaN/Infinity into a missing argument/default.
            let timing = try R20ShellTiming(arguments: toolArgs, defaultTimeout: defaultCommandTimeout)
            let command = toolArgs["command"] as? String ?? ""
            let timeout = timing.timeout

            if command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                // [T-r18-c1-log-privacy] No raw args/tool arguments in the
                // warning: parameter NAMES and sizes only. A limited-time
                // detail window may add the key list (never values).
                var argsLog = "[ToolArgsProbe] shell_execute rejected kind=emptyCommand argsChars=\(argsJson.count) argsBytes=\(argsJson.utf8.count) callId=\(tu.id.prefix(12))"
                if AppLogger.isDetailEnabled() {
                    let keys = toolArgs.keys.sorted().prefix(12).joined(separator: ",")
                    argsLog += " argsKeys=[\(keys)]"
                }
                ctLogger.warning(argsLog)
                toolOutput = "Error: Missing required 'command' parameter. Please call shell_execute again with a non-empty `command` field."
                toolSuccess = false
                if msgIdx < messages.count, blockIdx < messages[msgIdx].blocks.count {
                    messages[msgIdx].blocks[blockIdx].content = toolOutput
                }
                break
            }

            // [T-permission-v2] The offload / risk approval already ran in the
            // unified gate above (it unwraps `sh -c`, `env`, pipes, …), so
            // there is deliberately no second check here — two matchers over
            // one decision drift, and that drift was the 1.x bypass.
            // [T-r18-c1-log-privacy] Executable basename + counts only; the
            // command text (URLs, tokens, here-docs) is not written to logs.
            ctLogger.info("[Permissions] shell_execute allowed \(AppLogger.commandSummary(command)) callId=\(tu.id.prefix(12))")

            // Delay execution.
            if timing.delayNanoseconds > 0 {
                toolDelayWaitCount += 1
                defer { toolDelayWaitCount -= 1 }
                guard !commandCancelledByUser, isLiveBlock() else { throw CancellationError() }
                if msgIdx < messages.count, blockIdx < messages[msgIdx].blocks.count {
                    let seconds = Double(timing.delayNanoseconds) / 1_000_000_000
                    messages[msgIdx].blocks[blockIdx].content = "⏳ Waiting \(seconds)s before executing..."
                    scrollToBottomSignal.send()
                }
                try await R20ToolDelayRegistry.shared.wait(owner: ObjectIdentifier(self), nanoseconds: timing.delayNanoseconds)
                guard !commandCancelledByUser, isLiveBlock() else { throw CancellationError() }
            }

            // [T-shell-progress] Live progress state + 2 s heartbeat.
            //
            // The old path showed a single "Executing…" row until the command
            // exited, so a 3-minute `apk add` looked identical to a hang. This
            // state lives on the block (UI only, never in `content`) and is
            // refreshed by two sources: `\r` progress segments from the
            // executor, and this timer, which keeps the elapsed clock moving
            // even when the tool prints nothing at all.
            let progressStart = Date()
            if msgIdx < messages.count, blockIdx < messages[msgIdx].blocks.count {
                messages[msgIdx].blocks[blockIdx].progress = ToolProgressState(startedAt: progressStart)
            }
            let progressHeartbeat = Task { @MainActor [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(nanoseconds: 2_000_000_000)
                    guard !Task.isCancelled, let self else { return }
                    guard isLiveBlock() else { return }
                    guard msgIdx < self.messages.count,
                          blockIdx < self.messages[msgIdx].blocks.count,
                          var p = self.messages[msgIdx].blocks[blockIdx].progress else { return }
                    p.elapsed = Date().timeIntervalSince(progressStart)
                    p.isStalled = Date().timeIntervalSince(p.updatedAt) > 10
                    self.messages[msgIdx].blocks[blockIdx].progress = p
                }
            }
            defer {
                progressHeartbeat.cancel()
                if msgIdx < messages.count, blockIdx < messages[msgIdx].blocks.count {
                    messages[msgIdx].blocks[blockIdx].progress = nil
                }
            }

            // [T-aojit-shell-stats] Counters before the command; the [AOJIT]
            // log line after it reports what this command compiled and how
            // much of it came from AOT images.
            let aojitToken = await AOJITShellStats.begin()
            // R20 S05: capture immutable identity + root, then scan off-main.
            // No other conversation's directory is ever traversed. An incomplete
            // or cancelled scan is deliberately not treated as "no changes".
            // Resolve the immutable owner-scoped root before capture. Never use
            // a cached host path from a previously selected conversation.
            let workspaceRoot = await resolveMinisPath(Self.minisLinuxBaseDir).map { $0.resolvingSymlinksInPath() }
            let workspaceOwnerID = helperConfig?.parentSessionId ?? sessionId ?? ""
            let workspaceGeneration = SessionGenerationStore.shared.current(
                domain: .persistent, id: workspaceOwnerID).generation
            var preSnapshot: R20WorkspaceScanSnapshot? = nil
            if let root = workspaceRoot {
                preSnapshot = await Self.scanMinisFiles(root: root, generation: workspaceGeneration,
                                                        alreadyResolved: true)
            }
            let result: CommandResult
            do {
                var lineBuffer: [String] = []
                var lastFlush = Date.distantPast
                let kMaxStreamingDisplayChars = 30_000
                // [T-ios-flushlines-mainactor] Hop to the main actor before
                // touching `messages`.
                //
                // This closure runs on ISHShellExecutor's reader queue (it is
                // `executeCommand`'s per-line callback), but `messages` is
                // @Published on a @MainActor view model and
                // `scrollToBottomSignal` drives UI. Writing both from a
                // background queue is a data race on SwiftUI state — the kind
                // that corrupts the view graph rather than failing cleanly.
                //
                // The buffer drain stays OUTSIDE the hop and remains
                // synchronous: `lineBuffer` and `lastFlush` belong to the
                // reader queue, and deferring their reset would let the next
                // callback re-read lines this flush already claimed. So the
                // lines are taken here, and only the UI write is hopped.
                //
                // The bounds check moves inside the hop with the access it
                // guards — checking on the reader queue and using the value on
                // the main actor would be checking a snapshot that could have
                // changed by the time it is used.
                let flushLines: () -> Void = { [weak self] in
                    guard let self, !lineBuffer.isEmpty else { return }
                    let joined = lineBuffer.joined(separator: "\n")
                    lineBuffer.removeAll()
                    lastFlush = Date()
                    Task { @MainActor in
                        guard isLiveBlock() else { return }
                        let current = self.messages[msgIdx].blocks[blockIdx].content
                        var newContent: String
                        if current.hasSuffix("Executing...") {
                            newContent = joined
                        } else {
                            newContent = current + "\n" + joined
                        }
                        if newContent.count > kMaxStreamingDisplayChars {
                            newContent = "…[output truncated]…\n" + String(newContent.suffix(kMaxStreamingDisplayChars))
                        }
                        self.messages[msgIdx].blocks[blockIdx].content = newContent
                        self.scrollToBottomSignal.send()
                    }
                }
                // [T-tool-exec-breadcrumb] Durable, written BEFORE the command
                // launches. `[ToolLifecycle] COMPLETED` only lands after a tool
                // returns, so a process killed mid-execution (watchdog SIGKILL,
                // Jetsam, SIGABRT) left no record of what was running. This line
                // is on disk (O_SYNC) before executeCommand is entered, so the
                // last breadcrumb after a kill names the command that was live.
                // Command is truncated — enough to identify it, not enough to
                // bloat the file with a large heredoc.
                #if DEBUG
                CrashReporter.writeToolBreadcrumb(
                    "[ToolExec] STARTING shell_execute id=\(tu.id.prefix(20)) timeout=\(timeout)s commandBytes=\(command.utf8.count)"
                )
                #endif
                // R18.1 E4: tag this tool call's shell execution with its
                // tool-use id. `runRaw` reads `ShellToolTaskContext.jobId` and
                // records the PID/completion under that job in
                // `CommandTaskRegistry`, so concurrent siblings in one session
                // no longer overwrite or clear each other's state.
                result = try await ShellToolTaskContext.$jobId.withValue(tu.id) {
                try await executeCommand(command, timeout: timeout, lineCallback: { [weak self] line in
                    guard let self else { return }
                    let (cleanedLine, capturedURLs) = MinisURLMarker.extract(from: line)
                    if !capturedURLs.isEmpty {
                        Task { @MainActor in
                            for raw in capturedURLs {
                                if let u = URL(string: raw),
                                   MinisOpenURLBroker.isSupportedScheme(u.scheme) {
                                    MinisOpenURLBroker.shared.offer(u)
                                }
                            }
                        }
                    }
                    if cleanedLine.isEmpty && !line.isEmpty { return }
                    lineBuffer.append(cleanedLine)
                    if Date().timeIntervalSince(lastFlush) >= 0.2 {
                        flushLines()
                    }
                }, partialCallback: { [weak self] partial in
                    // `\r` progress segment. Already coalesced to ≤12 Hz by
                    // ISHShellExecutor; hop to the main actor for the write.
                    guard let self else { return }
                    Task { @MainActor in
                        guard isLiveBlock(),
                              var p = self.messages[msgIdx].blocks[blockIdx].progress else { return }
                        ToolProgressParser.apply(partial, to: &p)
                        p.elapsed = Date().timeIntervalSince(progressStart)
                        self.messages[msgIdx].blocks[blockIdx].progress = p
                    }
                })
                }
                flushLines()
            } catch {
                result = CommandResult(output: "Error: \(error.localizedDescription)", exitCode: -1)
            }
            await AOJITShellStats.end(aojitToken, command: command, exitCode: result.exitCode)
            // [T-tool-exec-breadcrumb] Pair for the STARTING line above. The
            // existing `[ToolLifecycle] COMPLETED` covers every tool, but it
            // travels the droppable NSLog pipe; this one shares the STARTING
            // line's durable file so a STARTING with no matching FINISHED is
            // unambiguous evidence that the process died inside this command.
            #if DEBUG
            CrashReporter.writeToolBreadcrumb(
                "[ToolExec] FINISHED shell_execute id=\(tu.id.prefix(20)) exit=\(result.exitCode)"
            )
            #endif
            if msgIdx < messages.count, blockIdx < messages[msgIdx].blocks.count {
                let existingContent = messages[msgIdx].blocks[blockIdx].content
                let hasStreamedContent = !existingContent.isEmpty
                    && !existingContent.hasSuffix("Executing...") && !existingContent.hasPrefix("⏳ Waiting ")
                if !hasStreamedContent {
                    let (cleaned, capturedURLs) = MinisURLMarker.extract(from: result.output)
                    for raw in capturedURLs {
                        if let u = URL(string: raw),
                           MinisOpenURLBroker.isSupportedScheme(u.scheme) {
                            MinisOpenURLBroker.shared.offer(u)
                        }
                    }
                    let resultTrimmed = cleaned.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !resultTrimmed.isEmpty {
                        messages[msgIdx].blocks[blockIdx].content = resultTrimmed
                    }
                }
            }
            if commandCancelledByUser {
                // NOTE: don't reset commandCancelledByUser here under
                // concurrent execution — sibling shell tasks still need
                // the signal to abort their own delay loops. The outer
                // dispatcher resets it once per batch.
                toolOutput = "<system-reminder>The user cancelled this operation. The returned result may be incomplete.</system-reminder>\n" + result.output
                cancelledHere = true
            } else {
                toolOutput = result.output
            }
            toolSuccess = result.exitCode == 0

            // Compare the bounded off-main metadata snapshots. Missing/partial
            // metadata is explicit, never mislabelled as an empty change set.
            var postSnapshot: R20WorkspaceScanSnapshot? = nil
            if let root = workspaceRoot {
                postSnapshot = await Self.scanMinisFiles(root: root, generation: workspaceGeneration,
                                                         alreadyResolved: true)
            }
            let changeSet: R20WorkspaceChangeSet? = {
                guard let pre = preSnapshot, let post = postSnapshot else { return nil }
                return R20WorkspaceChangeSet.compare(before: pre, after: post)
            }()
            if let changeSet, changeSet.isComplete, !changeSet.changed.isEmpty {
                let newOrModified = changeSet.changed
                for relative in newOrModified {
                    let path = Self.minisLinuxBaseDir + "/" + relative
                    guard let hostURL = workspaceRoot?.appendingPathComponent(relative) else { continue }
                    var isDir: ObjCBool = false
                    if FileManager.default.fileExists(atPath: hostURL.path, isDirectory: &isDir), !isDir.boolValue {
                        ensureParentDirsInMetaDB(for: path)
                        ensureFakefsMetadata(for: path, isDirectory: false)
                    }
                }
                toolOutput += "\n\n[minis] New/modified files:"
                for relative in newOrModified.sorted() {
                    let path = Self.minisLinuxBaseDir + "/" + relative
                    if let url = linuxPathToMinisURL(path) {
                        toolOutput += "\n  \(url)"
                    }
                }
            }

            if workspaceRoot == nil || changeSet == nil || changeSet?.isComplete == false {
                // R20 S05: make a failed/capped/expired metadata walk visible.
                // Missing metadata must never be presented as "no files changed".
                ctLogger.warning("[FileScan] incomplete shell file-change snapshot; query metadata skipped")
                toolOutput += "\n\n[minis] File change scan incomplete; new or modified files may be missing."
            }

            let (redactedOut, redactHits) = EnvVarRedactor.redactIfEnabled(toolOutput)
            if redactHits > 0 {
                ctLogger.info("[EnvVarRedact] shell_execute: masked \(redactHits) env-var value(s) in tool result")
            }
            toolOutput = redactedOut

        case "file_read":
            let fileResult: FileToolResult
            do {
                fileResult = try await executeFileRead(from: argsJson)
            } catch {
                fileResult = FileToolResult(output: "Error: \(error.localizedDescription)", success: false)
            }
            if msgIdx < messages.count, blockIdx < messages[msgIdx].blocks.count {
                messages[msgIdx].blocks[blockIdx].content = fileResult.output
            }
            toolOutput = fileResult.output
            toolSuccess = fileResult.success
            if fileResult.success,
               let data = argsJson.data(using: .utf8),
               let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let readPath = dict["path"] as? String,
               let skillId = SkillStore.shared.skillIdFromPath(readPath) {
                await MainActor.run { SkillStore.shared.recordSkillUse(skillId) }
            }

        case "file_write":
            let fileResult: FileToolResult
            do {
                fileResult = try await executeFileWrite(from: argsJson)
            } catch {
                fileResult = FileToolResult(output: "Error: \(error.localizedDescription)", success: false)
            }
            if msgIdx < messages.count, blockIdx < messages[msgIdx].blocks.count {
                messages[msgIdx].blocks[blockIdx].content = fileResult.output
            }
            toolOutput = fileResult.output
            toolSuccess = fileResult.success
            if fileResult.success,
               let data = argsJson.data(using: .utf8),
               let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let writtenPath = dict["path"] as? String,
               writtenPath.contains("/skills/") && writtenPath.hasSuffix("SKILL.md") {
                await MainActor.run { SkillStore.shared.reload() }
            }
            if fileResult.success { await recordArtifact(argsJson: argsJson) }

        case "file_edit":
            let fileResult: FileToolResult
            do {
                fileResult = try await executeFileEdit(from: argsJson)
            } catch {
                fileResult = FileToolResult(output: "Error: \(error.localizedDescription)", success: false)
            }
            if msgIdx < messages.count, blockIdx < messages[msgIdx].blocks.count {
                messages[msgIdx].blocks[blockIdx].content = fileResult.output
            }
            toolOutput = fileResult.output
            toolSuccess = fileResult.success
            if fileResult.success,
               let data = argsJson.data(using: .utf8),
               let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let editedPath = dict["path"] as? String,
               editedPath.contains("/skills/") && editedPath.hasSuffix("SKILL.md") {
                await MainActor.run { SkillStore.shared.reload() }
            }
            if fileResult.success { await recordArtifact(argsJson: argsJson) }

        case "browser_use":
            // [T-tools-master-switch] Not in the schema when off; a request
            // built before the switch flipped can still name it.
            guard AgentToolSwitch.isToolEnabled(tu.name) else {
                toolOutput = Self.toolsDisabledMessage
                toolSuccess = false
                break
            }
            var browserResult: BrowserActionResult
            if let input = BrowserActionInput.parse(from: argsJson) {
                do {
                    browserResult = try await browserTabPool.execute(action: input, owner: sessionId)
                } catch {
                    browserResult = .error(error.localizedDescription)
                }
            } else {
                browserResult = .error("Invalid browser_use input. Required: 'action' parameter.")
            }

            if browserTakeoverActive {
                if let freshResult = await waitForMidActionTakeover() {
                    let originalText = browserResult.text
                    let takeoverNote = "\n[Browser takeover] User manually operated the browser. Screenshot updated."
                    browserResult = BrowserActionResult(
                        text: originalText + takeoverNote,
                        success: browserResult.success,
                        base64Image: freshResult.base64Image,
                        imageFilePath: freshResult.imageFilePath,
                        pageURL: freshResult.pageURL ?? browserResult.pageURL
                    )
                }
            }
            if msgIdx < messages.count, blockIdx < messages[msgIdx].blocks.count {
                messages[msgIdx].blocks[blockIdx].content = browserResult.text
                messages[msgIdx].blocks[blockIdx].imageFilePath = browserResult.imageFilePath
                if let pageURL = browserResult.pageURL {
                    messages[msgIdx].blocks[blockIdx].browserURL = pageURL
                }
            }
            toolOutput = browserResult.text
            toolSuccess = browserResult.success
            toolPageURL = browserResult.pageURL
            if r20CanCommit(call.batch.turn.handle), r20CanUseGenericTools, let b64 = browserResult.base64Image, let data = Data(base64Encoded: b64) {
                let inference = Self.browserUseInferenceImage(data)
                toolImageData = inference.data
                toolImageMimeType = inference.mimeType

                let linuxPath = Self.writeBrowserScreenshotCopy(data, sessionId: sessionId)
                toolImageLinuxPath = linuxPath

                if let minisURL = linuxPathToMinisURL(linuxPath) {
                    toolOutput += "\nminis_url: \(minisURL)"
                }
            }

            if r20CanCommit(call.batch.turn.handle), r20CanUseGenericTools, let fetchData = browserResult.fetchedFileData,
               let fetchName = browserResult.fetchedFileName {
                let sid = sessionId ?? "unknown"
                let persistDir = Self.minisBrowserPersistentDir(for: sid)
                try? FileManager.default.createDirectory(at: persistDir, withIntermediateDirectories: true)
                let persistPath = persistDir.appendingPathComponent(fetchName)
                try? fetchData.write(to: persistPath)

                let linuxPath = "\(Self.minisBrowserLinuxDir)/\(fetchName)"
                if let minisURL = linuxPathToMinisURL(linuxPath) {
                    toolOutput += "\nminis_url: \(minisURL)"
                }
            }

            // [T-browser-download-ux] Surface native WKDownload activity in the
            // tool result so the agent KNOWS a page interaction triggered a
            // download and doesn't re-download the same file via shell
            // curl/wget. WebKit's decideDestination callback can land a beat
            // after the action resolves (navigation-turned-download resumes
            // the continuation first), so if a download is in flight but not
            // yet registered, wait briefly for the filename to be known.
            if let sid = sessionId {
                var downloadReport = BrowserDownloadCenter.shared.agentReport(for: sid)
                if downloadReport == nil,
                   browserTabPool.activeManager?.hasInflightDownloads == true {
                    try? await Task.sleep(nanoseconds: 500_000_000)
                    downloadReport = BrowserDownloadCenter.shared.agentReport(for: sid)
                        ?? "[browser_downloads] This action triggered a native browser file "
                         + "download that is still starting (filename not yet resolved). It will "
                         + "be saved into /var/minis/workspace/ — do NOT re-download it with "
                         + "curl/wget; check the workspace or the next browser_use result instead."
                }
                if let downloadReport {
                    toolOutput += "\n\n" + downloadReport
                }
            }

        case "read_image":
            let pathArg = toolArgs["path"] as? String ?? ""
            let resolvedURL = await resolveMinisPath(pathArg)
            // [T-r18-c1-log-privacy] Path shape only (length / extension /
            // scheme kind); never the model-supplied path or full URL.
            ctLogger.info("[read_image] path \(AppLogger.pathSummary(pathArg)) resolved=\(resolvedURL != nil) resolvedExt=\(resolvedURL?.pathExtension.lowercased() ?? "-") exists=\(resolvedURL.map { FileManager.default.fileExists(atPath: $0.path) } ?? false) callId=\(tu.id.prefix(12))")
            // R18.1 E3: the file read + UIImage decode + ModelImageGate
            // downsample/re-encode is heavy and used to run on the main actor
            // (the diagnostic probe even read the file twice more). It now
            // runs as one off-main unit under the shared `.fileDecode` lease
            // (quota 2, shared with ThumbnailCache decodes); only bytes and
            // dimensions cross back. A cancelled/failed load returns nil and
            // takes the existing failure path below. No lease is held while
            // waiting for the vision-group model or any user input.
            var loadedInference: ReadImageInference?
            if let resolvedURL {
                let loadStart = CFAbsoluteTimeGetCurrent()
                loadedInference = try? await HeavyResourceScheduler.shared.withLease(.fileDecode) {
                    Self.loadReadImageInference(at: resolvedURL)
                }
                let loadMs = Int((CFAbsoluteTimeGetCurrent() - loadStart) * 1000)
                let fileSize = (try? FileManager.default.attributesOfItem(atPath: resolvedURL.path)[.size]) ?? "?"
                ctLogger.info("[read_image] dataReadable=\(loadedInference != nil) fileSize=\(fileSize) gatedMs=\(loadMs) callId=\(tu.id.prefix(12))")
            }

            if let fileURL = resolvedURL, let inference = loadedInference {
                let originalSize = ((try? FileManager.default.attributesOfItem(atPath: fileURL.path)[.size]) as? Int)
                    ?? inference.data.count
                let originalW = inference.originalW
                let originalH = inference.originalH
                let inferenceData = inference.data
                let resizedW = inference.resizedW
                let resizedH = inference.resizedH

                if pathArg.hasPrefix("/var/minis/") {
                    toolImageLinuxPath = pathArg
                } else if pathArg.hasPrefix("minis://") {
                    let tail = String(pathArg.dropFirst("minis://".count))
                    if !tail.isEmpty {
                        toolImageLinuxPath = "/var/minis/\(tail)"
                    }
                }

                var meta = "Image loaded successfully."
                // [T-device-shell] Device mode may have translated a /var/minis
                // namespace to the app container; say so on the first line.
                if let remapNote = DeviceFilePolicy.remapNote(path: pathArg, resolved: resolvedURL) {
                    meta = remapNote + "\n" + meta
                }
                meta += "\nPath: \(pathArg)"
                meta += "\nOriginal: \(originalW)x\(originalH), \(formatBytes(originalSize))"
                if resizedW != originalW || resizedH != originalH {
                    meta += "\nResized for analysis: \(resizedW)x\(resizedH)"
                }
                meta += "\nMIME: \(inference.mimeType)"

                // [T-ios-vision-group #182] Two ways to answer this call.
                //
                // Native-vision models keep the original behaviour exactly:
                // attach the pixels and let the model look at them.
                //
                // A model WITHOUT native vision only reaches this line because a
                // Vision Group is configured (that's the tool-exposure gate), so
                // hand the bytes to that group and return its DESCRIPTION as
                // text. Crucially we then leave `toolImageData` nil: attaching
                // pixels a text-only model can't decode is what the providers
                // silently drop today, and on the OpenAI Chat Completions path
                // they'd be dropped without even a placeholder.
                // [T-ios-vision-group-t264 #182] Optional caller-supplied question
                // about the image. Only load-bearing on the vision-group branch —
                // there it steers the describing model, which is the host model's
                // only way to follow up on a detail it cannot look at itself.
                let visionPrompt = (toolArgs["prompt"] as? String)?
                    .trimmingCharacters(in: .whitespacesAndNewlines)

                // [T-ios-vision-branch-mismatch #182] MUST be the same source the
                // registration used — see `activeModelHasNativeVision`. Reading
                // `selectedModel` here (while the request is built from
                // resolveCurrentEntry) is what made a text-only model fall into
                // the native pixel branch and get metadata instead of a
                // description.
                let nativeVision = self.activeModelHasNativeVision(entryId: searchEntryId)
                if nativeVision {
                    toolImageData = inferenceData
                    toolImageMimeType = inference.mimeType
                    // Native models see the pixels, so the prompt isn't needed to
                    // direct anything — but echo it so the transcript shows what
                    // the model was looking for. Image data is untouched.
                    if let p = visionPrompt, !p.isEmpty {
                        toolOutput = meta + "\nRequested focus: \(p)"
                    } else {
                        toolOutput = meta
                    }
                    toolSuccess = true
                } else {
                    do {
                        // [T-ios-vision-group-attribution #182] Name the model
                        // that is currently reading, live. Previously the card
                        // just said "Reading image <path>…" for however many
                        // seconds the call took, so the user could not tell
                        // which member of the group was working — nor see a
                        // fallback happen. `onAttempt` fires before each
                        // candidate, so a switch is visible as it occurs.
                        let groupLabel = VisionGroupResolver.groupName()
                        let pathForUI = pathArg
                        let outcome = try await VisionGroupResolver.describe(
                            imageData: inferenceData,
                            mimeType: "image/jpeg",
                            customPrompt: visionPrompt,
                            seed: abs(tu.id.hashValue),
                            onAttempt: { [weak self] attempt in
                                guard let self,
                                      msgIdx < self.messages.count,
                                      blockIdx < self.messages[msgIdx].blocks.count else { return }
                                let via = groupLabel.map { " (\($0))" } ?? ""
                                let retry = attempt.index > 1
                                    ? " — attempt \(attempt.index)/\(attempt.total)" : ""
                                self.messages[msgIdx].blocks[blockIdx].content =
                                    "Reading image \(pathForUI) via \(attempt.modelName)\(via)\(retry)…"
                            }
                        )
                        let framed = VisionGroupResolver.framedDescription(
                            outcome,
                            groupName: groupLabel,
                            question: visionPrompt
                        )
                        toolOutput = meta + "\n\n" + framed
                        toolSuccess = true
                        ctLogger.info("[read_image] vision-group described image (\(outcome.description.count) chars) via \(outcome.modelName), priorFailures=\(outcome.priorFailures.count)")
                    } catch {
                        // Deliberately a SUCCESSFUL result carrying failure text:
                        // an errored tool result tends to make models retry in a
                        // loop, whereas this lets the model tell the user plainly.
                        let reason = (error as? VisionGroupResolver.VisionError)?.errorDescription
                            ?? error.localizedDescription
                        toolOutput = meta + "\n\n" + VisionGroupResolver.failureText(reason)
                        toolSuccess = true
                        var failLog = "[read_image] vision-group describe FAILED kind=\(AppLogger.errorKind(error)) reasonChars=\(reason.count) callId=\(tu.id.prefix(12))"
                        if AppLogger.isDetailEnabled() {
                            failLog += " detail=\"\(AppLogger.safeDetail(reason))\""
                        }
                        ctLogger.error(failLog)
                    }
                }

                // The on-screen tool block shows the image itself in BOTH
                // branches — the user can always see what was read, regardless
                // of what the model received.
                if msgIdx < messages.count, blockIdx < messages[msgIdx].blocks.count {
                    messages[msgIdx].blocks[blockIdx].imageFilePath = fileURL.path
                    messages[msgIdx].blocks[blockIdx].content = toolOutput
                }
            } else {
                ctLogger.error("[read_image] FAILED kind=unreadableImage path \(AppLogger.pathSummary(pathArg)) resolved=\(resolvedURL != nil) callId=\(tu.id.prefix(12))")
                // [T-readimage-fail-visible] Say WHICH failure it was. The
                // single "Could not read image … Verify the path exists"
                // text sent models off guessing (caches, delays) when the
                // file simply did not exist yet.
                let fileSize: Int? = resolvedURL.flatMap {
                    (try? FileManager.default.attributesOfItem(atPath: $0.path)[.size]) as? Int
                }
                // [T-device-shell] In device mode a generic sentence is not
                // enough: name the real cause (denied dir / missing file / not
                // an image) and the way forward, instead of retrying blindly.
                // The device policy only speaks when the runtime environment is
                // a device one; the 1.15 diagnostic stays the app-mode answer.
                toolOutput = DeviceFilePolicy.imageReadFailureMessage(path: pathArg)
                    ?? Self.readImageFailureText(pathArg: pathArg,
                                                 resolved: resolvedURL != nil,
                                                 fileSize: fileSize)
                toolSuccess = false
                // The live card and the detail sheet render the block's
                // `content`, which still held the "Reading image <path>…"
                // progress line - so a failure showed no reason at all.
                if msgIdx < messages.count, blockIdx < messages[msgIdx].blocks.count {
                    messages[msgIdx].blocks[blockIdx].content = toolOutput
                }
            }

        case "memory_write":
            guard memoryPolicySnapshot.longTermWriteEnabled else {
                toolOutput = "Error: Writing long-term memory is disabled in this conversation."
                break
            }
            let memResult = await executeMemoryWrite(from: argsJson)
            if msgIdx < messages.count, blockIdx < messages[msgIdx].blocks.count {
                messages[msgIdx].blocks[blockIdx].content = memResult.output
            }
            toolOutput = memResult.output
            toolSuccess = memResult.success

        case FileSearch.toolName:
            // [T-search-files]
            let searchResult = await executeSearchFiles(from: argsJson)
            if msgIdx < messages.count, blockIdx < messages[msgIdx].blocks.count {
                messages[msgIdx].blocks[blockIdx].content = searchResult.output
            }
            toolOutput = searchResult.output
            toolSuccess = searchResult.success

        case TodoPlan.toolName:
            // [T-todo-plan] The block shows the rendered checklist; the model
            // gets a one-line acknowledgement plus the list it just wrote.
            let plan = TodoPlan.parse(argsJson)
            if msgIdx < messages.count, blockIdx < messages[msgIdx].blocks.count {
                messages[msgIdx].blocks[blockIdx].content = plan.rendered
            }
            toolOutput = plan.acknowledgement
            toolSuccess = plan.isValid

        case "memory_get":
            let policy = memoryPolicySnapshot
            guard policy.recallEnabled else {
                toolOutput = "Error: Memory recall is disabled in this conversation."
                break
            }
            let memResult = await executeMemoryGet(from: argsJson)
            guard memoryPolicySnapshot == policy, r20SessionHandle == call.batch.turn.handle else {
                throw CancellationError()
            }
            if msgIdx < messages.count, blockIdx < messages[msgIdx].blocks.count {
                messages[msgIdx].blocks[blockIdx].content = memResult.output
            }
            toolOutput = memResult.output
            toolSuccess = memResult.success

        case UserAskTool.name:
            // [T-user-ask] Waits for the user: card in the chat, a notification
            // with answer actions when backgrounded, wall-clock timeout. A run
            // that does not expose the tool (sub agent, Shortcut, job) gets a
            // plain refusal if the model names it anyway.
            guard userAskExposed else {
                toolOutput = "Error: user_ask is not available in this run."
                toolSuccess = false
                if msgIdx < messages.count, blockIdx < messages[msgIdx].blocks.count {
                    messages[msgIdx].blocks[blockIdx].content = toolOutput
                }
                break
            }
            userAskAskedThisRun = true  // [T-user-ask-fallback]
            let askResult = await executeUserAsk(args: toolArgs, toolUseId: tu.id, msgIdx: msgIdx, blockIdx: blockIdx)
            toolOutput = askResult.output
            toolSuccess = askResult.success

        case SubAgentDefinition.toolName:
            // [T-agents-debug-only] A refusal in the sub-agent result dialect,
            // so HelperBlockInfo renders the block as "Rejected" (a plain
            // string parsed as the `.starting` phase and left a spinner on a
            // call that never ran — Release device run).
            guard AgentToolSwitch.isToolEnabled(tu.name) else {
                toolOutput = Self.jsonString(["ok": false, "status": "rejected", "reason": "tools_disabled",
                                              "detail": Self.toolsDisabledMessage])
                toolSuccess = false
                // The live block reads `content`, not `toolOutput` — the latter
                // only reaches the block via applyToolResults on a session
                // reload. Without this write the row stayed on the "starting"
                // spinner for the rest of the turn and only read "Rejected"
                // after reopening the session. Same as HelperRunner.reject.
                if msgIdx < messages.count, blockIdx < messages[msgIdx].blocks.count {
                    messages[msgIdx].blocks[blockIdx].content = toolOutput
                }
                break
            }
            // [T-sub-agents-v1] One tool, three actions:
            // delegating and inspecting/stopping what was delegated are the
            // same capability, so they share a declaration. `delegate` is the
            // default because it is what the model calls almost every time.
            switch (toolArgs["action"] as? String)?.lowercased() ?? "delegate" {
            case "resume":
                let r = await executeResumeAgents(args: toolArgs)
                if msgIdx < messages.count, blockIdx < messages[msgIdx].blocks.count {
                    messages[msgIdx].blocks[blockIdx].content = r.output
                }
                toolOutput = r.output
                toolSuccess = r.success
            case "status", "steer", "cancel":
                let statusResult = executeAgentStatus(args: toolArgs)
                if msgIdx < messages.count, blockIdx < messages[msgIdx].blocks.count {
                    messages[msgIdx].blocks[blockIdx].content = statusResult.output
                }
                toolOutput = statusResult.output
                toolSuccess = statusResult.success
            default:
                // [T-p1-delegate-task] Runs a sub agent in a hidden child
                // session; wait mode blocks this tool call on it. See
                // HelperRunner.swift.
                let helperResult = await executeDelegateTask(args: toolArgs, toolUseId: tu.id,
                                                             msgIdx: msgIdx, blockIdx: blockIdx)
                toolOutput = helperResult.output
                toolSuccess = helperResult.success
            }

        case ToolDocCatalog.toolName:
            // [T-tool-loading-mode] Documentation lookup. Never mutates the
            // request's `tools`: the returned text is an ordinary tool result,
            // written once into history and replayed byte-identically after
            // that. `fullSchemas: true` renders from the COMPLETE definitions,
            // so the docs cannot drift from what alwaysOn would have sent.
            let docName = (toolArgs["name"] as? String) ?? ""
            let doc = ToolDocCatalog.document(named: docName,
                                               tools: makeAgentTools(searchEntryId: searchEntryId, fullSchemas: true),
                                               manualSections: cliManualSections)
            toolOutput = doc
            toolSuccess = !doc.hasPrefix("Error:")
            if messages.indices.contains(msgIdx),
               messages[msgIdx].blocks.indices.contains(blockIdx) {
                messages[msgIdx].blocks[blockIdx].content = doc
            }

        default:
            toolOutput = "Error: Unknown tool '\(tu.name)'"
            toolSuccess = false
        }
        } catch is CancellationError {
            let cancelContent = "<system-reminder>The user cancelled this operation. The returned result may be incomplete.</system-reminder>"
            let existing = (msgIdx < messages.count && blockIdx < messages[msgIdx].blocks.count)
                ? messages[msgIdx].blocks[blockIdx].content : ""
            toolOutput = existing.isEmpty ? cancelContent : existing + "\n" + cancelContent
            toolSuccess = false
            cancelledHere = true
            if msgIdx < messages.count, blockIdx < messages[msgIdx].blocks.count {
                messages[msgIdx].blocks[blockIdx].toolStatus = .cancelled
            }
        } catch {
            // [T-r18-c1-log-privacy] Error type on the default line; a
            // sanitised, capped description only inside the opt-in detail
            // window (`AppLogger.enableDetail`), which expires on its own.
            var toolErrorLog = "Tool execution threw non-cancellation error kind=\(AppLogger.errorKind(error)) tool=\(tu.name) callId=\(tu.id.prefix(12))"
            if AppLogger.isDetailEnabled() {
                toolErrorLog += " detail=\"\(AppLogger.safeDetail(String(describing: error)))\""
            }
            ctLogger.error(toolErrorLog)
            toolOutput = "Error: \(error.localizedDescription)"
            toolSuccess = false
        }

        // Tail cancel-detection: if Task got cancelled mid-execution.
        if !cancelledHere && Task.isCancelled && self.userDidCancel {
            cancelledHere = true
            toolOutput += "\n<system-reminder>The user cancelled this operation. The returned result may be incomplete.</system-reminder>"
            if msgIdx < messages.count, blockIdx < messages[msgIdx].blocks.count {
                messages[msgIdx].blocks[blockIdx].content = toolOutput
                messages[msgIdx].blocks[blockIdx].toolStatus = .cancelled
            }
        }

        let toolDuration: TimeInterval? = {
            if msgIdx < messages.count, blockIdx < messages[msgIdx].blocks.count,
               let start = messages[msgIdx].blocks[blockIdx].toolStartTime {
                return Date().timeIntervalSince(start)
            }
            return nil
        }()

        // Create snapshot from tool output.
        let snapshot: ToolSnapshot
        switch tu.name {
        case "browser_use":
            // [T-image-gate #412] When the result carried an image to the model,
            // the snapshot stores THAT image (the gate's output): a restart
            // resends the snapshot, and it must be the bytes the live turn sent.
            // The original screenshot stays in browser/ (minis_url) for viewing.
            if let imagePath = (msgIdx < messages.count && blockIdx < messages[msgIdx].blocks.count)
                ? messages[msgIdx].blocks[blockIdx].imageFilePath : nil,
               let imageData = toolImageData ?? (try? Data(contentsOf: URL(fileURLWithPath: imagePath))),
               let sid = sessionId {
                let ref = await Self.saveBrowserSnapshotMedia(
                    imageData: imageData, sessionId: sid, linuxPath: toolImageLinuxPath,
                    mimeType: toolImageData != nil ? (toolImageMimeType ?? "image/jpeg") : "image/jpeg"
                )
                snapshot = ToolSnapshot(type: .image, text: nil, mediaRef: ref, duration: toolDuration)
            } else {
                let lines = toolOutput.components(separatedBy: "\n")
                let lastLines = lines.suffix(20).joined(separator: "\n")
                snapshot = ToolSnapshot(type: .text, text: lastLines, mediaRef: nil, duration: toolDuration)
            }
        case "read_image":
            // [T-image-gate #412] Same as browser_use: the model image when one
            // was sent (a text-only model's vision-group path sends none, and
            // then the snapshot keeps the file read, for display only).
            if let imagePath = (msgIdx < messages.count && blockIdx < messages[msgIdx].blocks.count)
                ? messages[msgIdx].blocks[blockIdx].imageFilePath : nil,
               let imageData = toolImageData ?? (try? Data(contentsOf: URL(fileURLWithPath: imagePath))),
               let sid = sessionId {
                let ref = await Self.saveReadImageSnapshotMedia(
                    imagePath: imagePath, imageData: imageData, sessionId: sid,
                    linuxPath: toolImageLinuxPath
                )
                snapshot = ToolSnapshot(type: .image, text: nil, mediaRef: ref, duration: toolDuration)
            } else {
                snapshot = ToolSnapshot(type: .text, text: toolOutput, mediaRef: nil, duration: toolDuration)
            }
        case "file_write", "file_edit":
            if toolSuccess, let path = toolArgs["path"] as? String,
               let hostURL = await resolveToolWritePath(path).url,
               let preview = try? await FileToolIO.run("Preview file", exclusive: true, url: hostURL, { cancellation in
                    guard !FileToolIO.isCloudBacked(hostURL) else { throw CocoaError(.fileReadUnknown) }
                    return try R20FilePreview.read(hostURL, cancelled: { cancellation.isCancelled })
               }) {
                let text = preview.text + (preview.truncated ? "\n… [file preview truncated]" : "")
                snapshot = ToolSnapshot(type: .text, text: text, mediaRef: nil, duration: toolDuration)
            } else {
                snapshot = ToolSnapshot(type: .text, text: toolOutput, mediaRef: nil, duration: toolDuration)
            }
        default:
            snapshot = ToolSnapshot(type: .text, text: toolOutput, mediaRef: nil, duration: toolDuration)
        }

        let snapshotResolver = await ChatStore.shared.mediaFileURLResolver()
        let snapshotItem = ToolSnapshotItem(
            id: tu.id, toolName: tu.name, snapshot: snapshot, mediaResolver: snapshotResolver
        )

        // Update tool block status and store execution duration.
        if isLiveBlock() {
            let blk = messages[msgIdx].blocks[blockIdx]
            blk.toolDuration = toolDuration
            if cancelledHere {
                blk.toolStatus = .cancelled
            } else if toolSuccess, truncationRepairTag != nil {
                // [T-truncated-args-visibility #119] A repaired call must not
                // render as a clean success — that is exactly the silence the
                // user reported. Surface it with the same weight the blocked
                // path already gets, so "arguments were altered" is visible in
                // the transcript rather than buried in a log line.
                blk.toolStatus = .failed(
                    message: AppLocalized("Arguments truncated in transit — result may be incomplete")
                )
            } else {
                blk.toolStatus = toolSuccess
                    ? .success
                    : .failed(message: R20FilePreview.firstLine(toolOutput))
            }
            // [T-p2-agent-in-toolbar] A delegate_task that returned
            // `status: running` (background mode) is NOT finished from the
            // user's point of view: keep the block `.running` so the floating
            // tool bar / Live Activity treat it as active until the job's
            // completion hook writes the final state.
            if tu.name == SubAgentDefinition.toolName,
               let obj = AIChatViewModel.parseDelegateResult(toolOutput),
               (obj["status"] as? String) == "running" {
                blk.toolStatus = .running
            }
            ctLogger.info("[ToolLifecycle] COMPLETED toolId=\(tu.id.prefix(20)) tool=\(tu.name) sid=\(sessionId?.prefix(8) ?? "nil") appState=\(UIApplication.shared.applicationState == .active ? "fg" : "bg") suspended=\(streamingUIUpdatesSuspended) isProcessing=\(isProcessing) success=\(toolSuccess) duration=\(String(format: "%.1f", toolDuration ?? 0))s")
            scrollToBottomSignal.send()
        }

        // [T-offload-readback-loop] GH#343. Is this result merely the content of
        // a file the offloader itself wrote, fetched back by `file_read`?
        //
        // Decided from the ARGUMENT the call was made with, before the content
        // is looked at — by the time it is content, it is byte-for-byte the
        // original payload and indistinguishable from new material, which is
        // precisely the bug. Only `file_read` performs such a fetch; every
        // other tool reaching the offload store produces genuinely new output.
        let isOffloadReadback: Bool = {
            guard tu.name == "file_read",
                  let path = toolArgs["path"] as? String else { return false }
            return AIChatViewModel.isOffloadStorePath(path)
        }()

        // Compose finalOutput with truncation/offload.
        let maxToolResultLength = Self.kMaxToolResultChars
        var finalOutput: String
        if toolOutput.isEmpty {
            finalOutput = "(no output)"
        } else if toolOutput.count > maxToolResultLength && isOffloadReadback {
            // [T-offload-readback-loop] PATH B of the loop. This branch used to
            // write a SECOND copy of content that is already on disk — the
            // `file_read_<ts>_c-read-*.txt` files observed piling up on device —
            // and hand the model a stub pointing at the new copy, which it read,
            // which produced another copy.
            //
            // Truncate (the 15K cap still protects the context) but do NOT
            // write, and point the model back at the file it already has. Note
            // the tail differs from the normal branch on purpose: telling it to
            // "use file_read to read the complete output" is exactly the advice
            // that starts the cycle over.
            finalOutput = String(toolOutput.prefix(maxToolResultLength))
                + "\n\n[OUTPUT TRUNCATED] Showing the first \(maxToolResultLength) of \(toolOutput.count) chars. "
                + "This content is already stored at the path you just read — it has not been copied "
                + "anywhere new. To see more, call file_read on that same path again with the "
                + "`offset` from the `next_offset=` value in the header above."
            ctLogger.info("♻️[OffloadReadback] file_read id:\(tu.id.prefix(8)) returned offload-store content — truncated WITHOUT writing a second copy")
        } else if toolOutput.count > maxToolResultLength,
                  let offloadResult = await offloadToolOutput(toolOutput, call: call, messageID: messageID) {
            let offloadMinisURL = linuxPathToMinisURL(offloadResult.linuxPath)
            let truncatedBody: String
            if tu.name == "shell_execute" || tu.name == "browser_use" {
                let halfLen = maxToolResultLength / 2
                truncatedBody = String(toolOutput.prefix(halfLen))
                    + "\n\n...\n\n"
                    + String(toolOutput.suffix(halfLen))
            } else {
                truncatedBody = String(toolOutput.prefix(maxToolResultLength))
            }
            finalOutput = truncatedBody
                + "\n\n[OUTPUT TRUNCATED] Full output (\(toolOutput.count) chars) saved to: \(offloadResult.linuxPath)"
                + (offloadMinisURL.map { "\nminis_url: \($0)" } ?? "")
                + "\nUse file_read tool to read the complete output."
        } else {
            // Disk failure is not a reference. Keep the actual output rather
            // than publishing an unreadable artifact or an incomplete JSON body.
            finalOutput = toolOutput
        }

        // Image budget: reserve a slot atomically via the actor. If
        // declined, swap image bytes for a text placeholder.
        if let imgData = toolImageData {
            let granted = await batchBudget.reserveSlot()
            if !granted {
                let placeholder = Self.imagePlaceholderText(data: imgData, originalPath: toolArgs["path"] as? String, snapshotPath: nil)
                if finalOutput.isEmpty || !toolSuccess {
                    finalOutput = placeholder
                } else {
                    finalOutput += "\n\n" + placeholder
                }
                toolImageData = nil
                toolImageMimeType = nil
                ctLogger.info("🖼️ Tool image budget exhausted, stripped image from \(tu.name) id:\(tu.id.prefix(8))")
            }
        }

        // Loop-detector post-record.
        let postCheck = toolLoopDetector.record(
            toolName: tu.name, params: toolArgs,
            result: toolSuccess ? finalOutput : nil,
            errorMessage: toolSuccess ? nil : finalOutput,
            toolCallId: tu.id
        )
        if postCheck.level == .warning, let warningMsg = postCheck.message {
            if finalOutput.isEmpty {
                finalOutput = warningMsg
            } else {
                finalOutput += "\n\n" + warningMsg
            }
        }
        // [T-tool-title-reminder] Same channel as the loop warning above: the
        // detector counts titled calls with no tool_title and hands back the
        // soft reminder on the 1st, 11th, 21st… of them.
        let titleDeclared = tools.first(where: { $0.name == tu.name })
            .map { ToolTitleReminder.declaresTitle($0.parameters.keys) } ?? false
        if toolLoopDetector.recordToolTitle(params: toolArgs, titleDeclared: titleDeclared) != nil {
            finalOutput = ToolTitleReminder.appending(to: finalOutput)
            ctLogger.info("[ToolTitleReminder] \(tu.name) came back without tool_title — soft reminder appended")
        }

        // [T-truncated-args-visibility #119] Tell the MODEL when the call it
        // just got a success for was built from truncated arguments.
        //
        // Writes never reach here (refused above), so this covers the tools we
        // still run repaired — shell_execute, browser_use, file_read, … There
        // the repaired call may well have done the right thing, but the model
        // has no way to know its own arguments were altered, and silently
        // assuming they were intact is how a half-truth propagates downstream.
        // Stating it lets the model verify rather than guess.
        if let tag = truncationRepairTag {
            finalOutput += "\n\n<system-reminder>The argument stream for this call was truncated in "
                + "transit and auto-closed by the client (repair strategy: \(tag)) before execution. "
                + "The arguments actually used may be incomplete — verify the result and re-issue "
                + "the call with complete arguments if anything is missing.</system-reminder>"
        }

        let resultPart = AgentContentPart.toolResult(
            id: tu.id, name: tu.name, content: finalOutput, isError: !toolSuccess,
            imageData: toolImageData, imageMimeType: toolImageMimeType,
            pageURL: toolPageURL, imageLinuxPath: toolImageLinuxPath,
            isOffloadReadback: isOffloadReadback
        )

        #if DEBUG
        ctLogger.debug("Tool result [\(tu.name)] success:\(toolSuccess) bytes:\(finalOutput.utf8.count)")
        #endif

        return ToolExecOutcome(
            toolId: tu.id, toolName: tu.name,
            resultPart: resultPart,
            snapshotEntry: (toolName: tu.name, snapshot: snapshot),
            snapshotItem: snapshotItem,
            cancelled: cancelledHere
        )
    }
}

// MARK: - [T-image-seams] Tool-image steps, callable on their own

/// Moved verbatim out of `executeSingleToolUse` so tests can run the exact code
/// the tool path runs. No behaviour change: same resize, quality, MIME, file
/// names, directories and saveMedia arguments as the inline code they replace.
extension AIChatViewModel {

    /// browser_use: the screenshot bytes the live turn hands the model -
    /// [T-image-gate] ModelImageGate's output, which the tool snapshot also
    /// stores, so a restart resends these same bytes (#412). A screenshot the
    /// gate cannot read goes out as captured; the request gate then replaces
    /// it with a placeholder.
    static func browserUseInferenceImage(_ data: Data) -> (data: Data, mimeType: String) {
        let gated = ModelImageGate.prepare(data, maxBytes: Self.rawBytesForBase64Budget(Self.kPerImageMaxBytes))
        return (gated.data ?? data, gated.mimeType ?? "image/jpeg")
    }

    /// browser_use: writes the ORIGINAL screenshot to the session's browser dir
    /// (the file `minis_url` points at) and returns its Linux path.
    static func writeBrowserScreenshotCopy(_ data: Data, sessionId: String?) -> String {
        let timestamp = Int(Date().timeIntervalSince1970)
        let screenshotFilename = "screenshot_\(timestamp).jpg"
        let sid = sessionId ?? "unknown"
        let persistDir = Self.minisBrowserPersistentDir(for: sid)
        let fm = FileManager.default
        try? fm.createDirectory(at: persistDir, withIntermediateDirectories: true)
        let persistPath = persistDir.appendingPathComponent(screenshotFilename)
        try? data.write(to: persistPath)
        return "\(Self.minisBrowserLinuxDir)/\(screenshotFilename)"
    }

    struct ReadImageInference {
        let data: Data
        let mimeType: String
        let originalW: Int
        let originalH: Int
        let resizedW: Int
        let resizedH: Int
    }

    /// read_image: the bytes the live turn hands the model, plus the sizes the
    /// tool output reports. [T-image-gate] ModelImageGate's output: a file that
    /// already follows the rule goes out as its own bytes (it used to be
    /// re-encoded even when small), anything else converted; the snapshot
    /// stores the same bytes (#412).
    static func readImageInference(fileData: Data, image uiImage: UIImage) -> ReadImageInference {
        let originalW = uiImage.cgImage.map { $0.width } ?? Int(uiImage.size.width)
        let originalH = uiImage.cgImage.map { $0.height } ?? Int(uiImage.size.height)

        let gated = ModelImageGate.prepare(fileData, maxBytes: Self.rawBytesForBase64Budget(Self.kPerImageMaxBytes))
        guard let data = gated.data, let mime = gated.mimeType else {
            // Not usable as an image for the model; the request gate turns it
            // into a visible placeholder.
            return ReadImageInference(data: fileData, mimeType: "image/jpeg",
                                      originalW: originalW, originalH: originalH,
                                      resizedW: originalW, resizedH: originalH)
        }
        return ReadImageInference(data: data, mimeType: mime,
                                  originalW: originalW, originalH: originalH,
                                  resizedW: gated.width, resizedH: gated.height)
    }

    /// R18.1 E3: the heavy half of `read_image` as one off-main unit — read
    /// the file, decode the `UIImage`, then run the same `ModelImageGate`
    /// step as `readImageInference(fileData:image:)`. This helper is
    /// `nonisolated` so it can run inside `HeavyResourceScheduler`'s
    /// `.fileDecode` lease instead of on the main actor; it uses only
    /// nonisolated building blocks (`ModelImageGate` is NSCache + its own
    /// lock, and the two budget helpers below are nonisolated). The
    /// MainActor-isolated `readImageInference` declaration is unchanged for
    /// existing callers/tests. Returns nil when the file is unreadable or not
    /// a decodable image.
    nonisolated static func loadReadImageInference(at fileURL: URL) -> ReadImageInference? {
        guard let fileData = try? Data(contentsOf: fileURL),
              let uiImage = UIImage(data: fileData) else { return nil }
        let originalW = uiImage.cgImage.map { $0.width } ?? Int(uiImage.size.width)
        let originalH = uiImage.cgImage.map { $0.height } ?? Int(uiImage.size.height)
        let gated = ModelImageGate.prepare(fileData, maxBytes: rawBytesForBase64Budget(kPerImageMaxBytes))
        guard let data = gated.data, let mime = gated.mimeType else {
            // Not usable as an image for the model; the request gate turns it
            // into a visible placeholder (same fallback as readImageInference).
            return ReadImageInference(data: fileData, mimeType: "image/jpeg",
                                      originalW: originalW, originalH: originalH,
                                      resizedW: originalW, resizedH: originalH)
        }
        return ReadImageInference(data: data, mimeType: mime,
                                  originalW: originalW, originalH: originalH,
                                  resizedW: gated.width, resizedH: gated.height)
    }

    /// browser_use: the tool snapshot's media file (its mediaRef is what a
    /// reload resends when the result carried an image) - the model image.
    static func saveBrowserSnapshotMedia(imageData: Data, sessionId sid: String, linuxPath: String?,
                                         mimeType: String = "image/jpeg") async -> MediaRef {
        await ChatStore.shared.saveMedia(
            data: imageData, mimeType: mimeType, sessionId: sid,
            originalFileName: "browser_snapshot.jpg", subdir: "browser",
            linuxPath: linuxPath
        )
    }

    /// read_image: the tool snapshot's media file - the model image when one
    /// was sent, else a copy of the file that was read.
    static func saveReadImageSnapshotMedia(imagePath: String, imageData: Data, sessionId sid: String, linuxPath: String?) async -> MediaRef {
        let fileURL = URL(fileURLWithPath: imagePath)
        let mime = Self.detectImageMime(imageData)
        return await ChatStore.shared.saveMedia(
            data: imageData, mimeType: mime, sessionId: sid,
            originalFileName: fileURL.lastPathComponent, subdir: "images",
            linuxPath: linuxPath
        )
    }
}

// BEGIN ReadImageFailureText
extension AIChatViewModel {
    /// [T-readimage-fail-visible] The tool result (and card text) for a
    /// read_image that could not load its file. `resolved` is false when the
    /// path does not map into the sandbox at all; `fileSize` is nil when
    /// nothing exists there.
    nonisolated static func readImageFailureText(pathArg: String, resolved: Bool, fileSize: Int?) -> String {
        guard resolved else {
            return "Error: '\(pathArg)' is not a readable Minis path. Use a path under /var/minis/ (e.g. /var/minis/workspace/chart.png) or a minis:// URL."
        }
        guard let size = fileSize else {
            return "Error: No file at '\(pathArg)'. If a command in this same turn creates it, read it in the next turn after that command has finished."
        }
        if size == 0 {
            return "Error: '\(pathArg)' exists but is empty (0 bytes) - it may still be being written."
        }
        return "Error: '\(pathArg)' exists (\(size) bytes) but is not a decodable image. Supported: PNG, JPEG, HEIC, GIF, WebP, BMP, TIFF."
    }
}
// END ReadImageFailureText

// BEGIN BatchToolOrder
/// [T-batch-read-after-write] Which calls of one tool batch must wait for
/// which. A reader (`read_image`, `file_read`) waits for every writer
/// (`shell_execute`, `file_write`, `file_edit`) that precedes it in the
/// batch. Direct writes to the same path also keep the model's declared order.
enum BatchToolOrder {
    static let writers: Set<String> = ["shell_execute", "file_write", "file_edit"]
    static let readers: Set<String> = ["read_image", "file_read"]
    private static let fileWriters: Set<String> = ["file_write", "file_edit"]

    private static func target(_ path: String?) -> String? {
        guard let path, !path.isEmpty else { return nil }
        // Lexical only: never walk a user-supplied path on the main actor.
        let absolute = path.hasPrefix("/") ? path : "/var/minis/workspace/" + path
        return URL(fileURLWithPath: absolute).standardizedFileURL.path
    }

    static func writersBefore(index: Int, in names: [String], paths: [String?] = []) -> [Int] {
        guard names.indices.contains(index) else { return [] }
        if readers.contains(names[index]) {
            return names[..<index].indices.filter { writers.contains(names[$0]) }
        }
        guard fileWriters.contains(names[index]), paths.count == names.count,
              let destination = target(paths[index]) else { return [] }
        return names[..<index].indices.filter {
            fileWriters.contains(names[$0]) && target(paths[$0]) == destination
        }
    }
}
// END BatchToolOrder

// MARK: - Background long-running tools [T-background-long-tools]

/// What happens to a tool call that takes long (Settings > Tools).
/// `.wait` (default, the original behaviour): the turn waits for it.
/// `.background` (like Claude): a `shell_execute` still running after the
/// threshold is answered with a "moved to the background" result, the model
/// can end its turn, and the finished output arrives as a new message that
/// wakes the agent.
enum LongToolMode: String, CaseIterable {
    case wait
    case background

    static let key = "agent.longToolMode"
    static let thresholdKey = "agent.longToolThreshold"
    static let defaultThreshold: Double = 30

    static var current: LongToolMode {
        UserDefaults.standard.string(forKey: key).flatMap(LongToolMode.init(rawValue:)) ?? .wait
    }

    static var threshold: Double {
        (try? ValidatedToolTiming.timeoutSeconds(from: UserDefaults.standard.object(forKey: thresholdKey),
                                                 default: defaultThreshold)) ?? 0
    }

    /// nil when this call should simply be awaited.
    /// [T-explicit-background-shell] 2s when a shell call sets
    /// `run_in_background: true`, whatever the long-tool setting.
    static func explicitBackgroundThreshold(for tu: AIChatViewModel.StreamResult.ToolEntry) -> Double? {
        guard tu.name == "shell_execute" else { return nil }
        let flag = tu.args["run_in_background"]
        let on = (flag as? Bool) ?? ((flag as? String).map { $0.lowercased() == "true" } ?? false)
        return on ? 2 : nil
    }

    static func backgroundThreshold(for toolName: String) -> Double? {
        guard current == .background, toolName == "shell_execute", threshold > 0 else { return nil }
        return threshold
    }

    /// The task's value if it finishes within `seconds`, else nil. The task
    /// itself keeps running either way.
    static func race<T>(_ task: Task<T, Never>, seconds: Double) async -> T? {
        guard let nanos = try? ValidatedToolTiming.timeoutNanoseconds(from: seconds) else { return await task.value }
        let gate = RaceGate()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (cont: CheckedContinuation<T?, Never>) in
                let timer = Task {
                    do { try await Task.sleep(nanoseconds: nanos) }
                    catch { return }
                    if gate.claim() { cont.resume(returning: nil) }
                }
                Task {
                    let value = await task.value
                    timer.cancel()
                    if gate.claim() { cont.resume(returning: value) }
                }
            }
        } onCancel: {
            task.cancel()
        }
    }
}

/// Lets exactly one of two racers resume a continuation.
final class RaceGate: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false
    func claim() -> Bool {
        lock.lock(); defer { lock.unlock() }
        if done { return false }
        done = true
        return true
    }
}

extension AIChatViewModel {
    /// [T-background-long-tools] Answer a still-running tool call now and
    /// deliver its real result when it ends, as a silent message that starts
    /// a turn on an idle session (or waits behind a running one).
    /// [T-artifacts] Remember a file the agent wrote or edited for the
    /// Artifacts page. Skills and memory are the app's own data, not artifacts.
    func recordArtifact(argsJson: String) async {
        guard let data = argsJson.data(using: .utf8),
              let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let path = dict["path"] as? String, !path.isEmpty,
              !path.hasPrefix("/var/minis/skills/"), !path.hasPrefix("/var/minis/memory/"),
              let url = await resolvePathForDirectRead(path) else { return }
        let sid = sessionId
        await MainActor.run {
            ArtifactStore.shared.record(linuxPath: path, hostURL: url, sessionId: sid)
        }
    }

    func moveToolToBackground(_ task: Task<ToolExecOutcome, Never>,
                              tu: StreamResult.ToolEntry,
                              call: CallKey,
                              afterSeconds: Double) -> ToolExecOutcome {
        let taskId = "bg-" + String(tu.id.suffix(8))
        let startedAt = Date().addingTimeInterval(-afterSeconds)
        ctLogger.info("[BackgroundTool] \(tu.name) \(tu.id.prefix(20)) still running after \(Int(afterSeconds))s, moved to background as \(taskId)")
        BackgroundToolRegistry.insert(tu.id, title: (tu.args["tool_title"] as? String) ?? (tu.args["command"] as? String) ?? tu.name,
                                      sessionId: sessionId, task: task)
        // [T-background-task-callback] Like Claude Code: the model is told it
        // will be notified, and must not set timers / sleep / poll to check.
        let placeholder = """
            <system-reminder>This command is now a background task (task \(taskId), \(Int(afterSeconds))s so far) and keeps running. \
            You will be notified automatically the moment it finishes — inside your next tool result if you are still working, \
            otherwise as a new message. Do NOT sleep, wait, poll, check its output files, or schedule a timer / minis-scheduled job to check on it. \
            Carry on with work that does not depend on it, or end your turn with a short note to the user.\
            </system-reminder>
            """
        Task { @MainActor [weak self] in
            let outcome = await task.value
            BackgroundToolRegistry.remove(tu.id)
            guard let self, self.r20CanCommit(call.batch.turn.handle) else { return }
            var body = ""
            var failed = false
            if case .toolResult(_, _, let content, let isError, _, _, _, _, _) = outcome.resultPart {
                body = content
                failed = isError
            }
            if body.count > 20_000 {
                body = String(body.prefix(10_000)) + "\n…[truncated]…\n" + String(body.suffix(10_000))
            }
            let secs = Int(Date().timeIntervalSince(startedAt))
            let title = (tu.args["tool_title"] as? String) ?? tu.name
            let callback = AgentCallback(
                kind: .background, jobId: taskId, childSessionId: nil, title: title,
                status: outcome.cancelled ? "cancelled" : (failed ? "failed" : "done"),
                tier: nil, elapsed: secs >= 60 ? "\(secs / 60)m\(String(format: "%02d", secs % 60))s" : "\(secs)s",
                tool: tu.id, activity: nil, turn: nil,
                summary: "Background task \(taskId) has finished. Its output follows.", body: body)
            ctLogger.info("[BackgroundTool] \(taskId) finished, delivering (\(body.count) chars, processing=\(self.isProcessing))")
            self.submitProgrammaticPrompt(callback.xml, origin: .job(jobId: taskId), silent: true)
        }
        return ToolExecOutcome(
            toolId: tu.id, toolName: tu.name,
            resultPart: .toolResult(id: tu.id, name: tu.name, content: placeholder, isError: false),
            snapshotEntry: nil, snapshotItem: nil, cancelled: false
        )
    }

    /// [T-background-fold-readable] Turn a `<agent_callback kind="background">`
    /// envelope into the plain text that belongs inside a tool result.
    ///
    /// `takeQueuedBackgroundResults` hands back whole envelopes, but they are
    /// folded into a user-role message that ALSO carries ordinary tool output.
    /// A callback is only recognised (and drawn as a card) when the message
    /// text STARTS with `<agent_callback `, which is never true there — so the
    /// raw XML used to reach the transcript verbatim, and users saw literal
    /// `…</output></agent_callback>` after stopping and resuming a turn.
    ///
    /// What the model needs is the output, which `callback.body` already holds.
    /// Returns the text unchanged when it is not an envelope, so an unexpected
    /// shape degrades to the old behaviour instead of dropping content.
    ///
    /// `nonisolated` because the caller runs inside the agent loop's background
    /// context, outside the `MainActor.run` block that fetched these strings.
    /// `AIChatViewModel` is `@MainActor`, so without this the method would be
    /// main-actor isolated and the call would not compile (the same mistake as
    /// the share extension's `writeJPEG`). It touches no isolated state — only
    /// pure string work plus `AgentCallback`, which is not actor bound.
    nonisolated static func readableBackgroundResult(from text: String) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard AgentCallback.isCallbackText(trimmed),
              let callback = AgentCallback.parse(trimmed) else {
            return text
        }
        var lines: [String] = []
        // A short header: inside a tool result nothing else says where this came
        // from, so a bare output dump would read as if the main command printed it.
        let status = AgentCallback.localizedStatus(callback.status)
        let elapsed = callback.elapsed.map { ", \($0)" } ?? ""
        lines.append("[Background task \(callback.jobId) — \(status)\(elapsed)]")
        if let summary = callback.summary, !summary.isEmpty {
            lines.append(summary)
        }
        lines.append(callback.body)
        return lines.joined(separator: "\n")
    }

    /// [T-background-task-callback] Finished background tasks still waiting
    /// in the queue, taken out so the running loop can hand them to the model
    /// inside the tool result it is about to send — the model learns at once
    /// (e.g. "build succeeded") instead of at the end of its turn.
    @MainActor
    func takeQueuedBackgroundResults() -> [String] {
        var taken: [String] = []
        promptQueue.removeAll { item in
            let text = item.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let cb = AgentCallback.parse(text), cb.kind == .background else { return false }
            taken.append(text)
            silentQueuedPromptIds.remove(item.id)
            return true
        }
        return taken
    }
}

/// [T-background-long-tools] Tool calls moved to the background and not
/// finished yet. Their blocks stay "running": the turn-end safety net and
/// the next send must not close them as cancelled.
enum BackgroundToolRegistry {
    /// [T-running-tasks-sheet] One background task, listed by the
    /// "N running tasks" row and stoppable from there.
    struct Entry: Identifiable {
        let id: String
        let title: String
        let sessionId: String?
        let startedAt: Date
        let cancel: () -> Void
    }

    private static let lock = NSLock()
    private static var entries: [String: Entry] = [:]

    static func insert(_ id: String, title: String = "", sessionId: String? = nil,
                       task: Task<AIChatViewModel.ToolExecOutcome, Never>? = nil) {
        lock.lock()
        entries[id] = Entry(id: id, title: title, sessionId: sessionId, startedAt: Date(),
                            cancel: { task?.cancel() })
        lock.unlock()
    }
    static func remove(_ id: String) { lock.lock(); entries.removeValue(forKey: id); lock.unlock() }
    static func contains(_ id: String?) -> Bool {
        guard let id else { return false }
        lock.lock(); defer { lock.unlock() }
        return entries[id] != nil
    }
    static var count: Int { lock.lock(); defer { lock.unlock() }; return entries.count }
    /// Tasks of one conversation (all when `sessionId` is nil), oldest first.
    static func list(sessionId: String?) -> [Entry] {
        lock.lock(); defer { lock.unlock() }
        return entries.values
            .filter { sessionId == nil || $0.sessionId == nil || $0.sessionId == sessionId }
            .sorted { $0.startedAt < $1.startedAt }
    }
    static func count(sessionId: String?) -> Int { list(sessionId: sessionId).count }
    static func cancel(_ id: String) {
        lock.lock(); let e = entries[id]; lock.unlock()
        e?.cancel()
        // A shell command moved to the background is stopped through the same
        // per-job PID + abandon channel as a foreground one.
        _ = AIChatViewModel.stopShellJob(id)
    }
}

/// [T-stop-single-tool] Shell commands of the running turn, each stoppable on
/// its own from the running-tasks sheet (the rest of the turn carries on and
/// the model sees that command as cancelled).
enum ForegroundToolRegistry {
    struct Entry {
        let id: String
        let title: String
        let sessionId: String?
        let startedAt: Date
        let cancel: () -> Void
    }

    private static let lock = NSLock()
    private static var entries: [String: Entry] = [:]

    static func insert(_ id: String, title: String, sessionId: String?, cancel: @escaping () -> Void) {
        lock.lock()
        entries[id] = Entry(id: id, title: title, sessionId: sessionId, startedAt: Date(), cancel: cancel)
        lock.unlock()
    }
    static func remove(_ id: String) { lock.lock(); entries.removeValue(forKey: id); lock.unlock() }
    static func contains(_ id: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return entries[id] != nil
    }

    /// Commands stopped on their own: the turn goes on without them.
    private static var stoppedAlone: Set<String> = []

    static func stop(_ id: String) {
        lock.lock()
        let e = entries[id]
        if e != nil { stoppedAlone.insert(id) }
        lock.unlock()
        e?.cancel()
    }

    /// True (once) when `id` was cancelled from the sheet, not by Stop.
    static func consumeStoppedAlone(_ id: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return stoppedAlone.remove(id) != nil
    }

    static func list(sessionId: String?) -> [Entry] {
        lock.lock(); defer { lock.unlock() }
        return entries.values
            .filter { sessionId == nil || $0.sessionId == sessionId }
            // A command moved to the background is listed there instead.
            .filter { !BackgroundToolRegistry.contains($0.id) }
            .sorted { $0.startedAt < $1.startedAt }
    }
}
