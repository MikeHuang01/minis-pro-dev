#!/usr/bin/env swift
// R19.5 P2: executable policy + source-contract harness for the LAZY model
// history (bounded first screen + on-demand complete model transcript).
//
// Compiled WITH the shipping Foundation-only `Agent/Chat/DisplayHistoryPolicy.swift`
// (same pattern as `R18DisplayHistoryPolicyTests` / `R19DisplayHistoryPagePolicyTests`):
//   cp src/ios/Agent/Chat/DisplayHistoryPolicy.swift "$tmp/Policy.swift"
//   cp src/ios/MinisTests/Standalone/R194DisplayP2FirstScreenTests.swift "$tmp/main.swift"
//   swiftc "$tmp/Policy.swift" "$tmp/main.swift" -o "$tmp/r194-display-p2"
//   "$tmp/r194-display-p2"
//
// What this pins:
//   1. The shared commit gate used by the bounded first-screen preview and by
//      the lazy full commit (unchanged semantics: generation / session /
//      fingerprint / idle flags).
//   2. `loadSession` itself NEVER decodes the complete session or builds
//      agentHistory: its local path is bounded tail page -> display-only drafts
//      -> gated preview commit -> light tail -> start background ensure.
//   3. The complete model history is loaded by `ensureModelHistoryLoaded()`
//      (single-flight) -> `performFullModelHistoryLoad` (complete loadMessages
//      + model-only off-main conversion + fingerprint retry) ->
//      `commitFullModelHistory` (agentHistory from every row, full snapshots,
//      token sums, pending thought signatures, baselines, marker, canResume,
//      context usage / calibration / tier).
//   4. A compact marker is projected on the first screen from a single indexed
//      sortOrder lookup (never a full parts decode) and healed during the full
//      load when its anchor is orphaned.
//   5. Every synchronous entry point that mutates/reads the model history is
//      gated (deferred replay through `deferUntilModelHistoryReady` /
//      `deferSendUntilModelHistoryReady` / programmatic deferral) and every
//      async compaction path awaits `ensureModelHistoryLoaded`.
import Foundation

var failures = 0
func check(_ name: String, _ condition: Bool) {
    print(condition ? "PASS \(name)" : "FAIL \(name)")
    if !condition { failures += 1 }
}

// MARK: - 1. Shared commit gate (preview + full model commit)

do {
    func accepts(
        generation: UInt64 = 3, currentGeneration: UInt64 = 3,
        sessionId: String? = "s1", currentSessionId: String? = "s1",
        fp: Bool = true, processing: Bool = false, compacting: Bool = false, truncating: Bool = false
    ) -> Bool {
        DisplayHistoryCommitPolicy.accepts(
            generation: generation, currentGeneration: currentGeneration,
            sessionId: sessionId, currentSessionId: currentSessionId,
            fingerprintUnchanged: fp, isProcessing: processing,
            isCompacting: compacting, isTruncatingForRetry: truncating
        )
    }
    check("gate: unchanged idle snapshot is accepted", accepts())
    check("gate: a newer load generation rejects the older commit", !accepts(currentGeneration: 4))
    check("gate: a switched session rejects the commit", !accepts(currentSessionId: "s2"))
    check("gate: a completed write (fingerprint change) rejects the commit", !accepts(fp: false))
    check("gate: a running send rejects the commit", !accepts(processing: true))
    check("gate: compaction rejects the commit", !accepts(compacting: true))
    check("gate: retry truncation rejects the commit", !accepts(truncating: true))
}

// A first-turn Stop previously disappeared on the first full-history commit.
// Exercise the shipping predicate with both the legacy wire marker and negatives.
do {
    let marker = "<system-reminder>The user stopped this response. Content may be incomplete.</system-reminder>"
    func stopped(_ parts: [String?]) -> Bool {
        InterruptedTailPolicy.isStoppedText(parts) { $0 }
    }
    check("stop: interrupted plain answer survives full history load", stopped(["44. 愚", marker]))
    check("stop: multiple visible text parts survive", stopped(["43. 水滴石穿", "44. 愚", marker]))
    check("stop: no completed answer acquires a Resume button", !stopped(["44. 愚公移山"]) && !stopped(["a", "b"]))
    check("stop: quoting marker inline or before other text is not a Stop", !stopped(["Quote: " + marker]) && !stopped([marker, "done"]))
    check("stop: no placeholder or tool is mistaken for text", !stopped([]) && !stopped([marker]) && !stopped(["", marker]) && !stopped([nil, marker]))
}

// MARK: - 2. Source contracts of the shipping wiring

let ios = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
func readIOS(_ rel: String) -> String {
    if let s = try? String(contentsOf: ios.appendingPathComponent(rel), encoding: .utf8), !s.isEmpty {
        return s
    }
    // This harness is copied to a temporary main.swift and compiled with
    // DisplayHistoryPolicy.swift (the Foundation-only policy needs the app
    // target's other types otherwise). `#filePath` then points at /tmp, not at
    // src/ios — resolve from the repository root the CI gate runs in.
    var dir = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
    for _ in 0..<8 {
        let candidate = dir.appendingPathComponent("src/ios").appendingPathComponent(rel)
        if let s = try? String(contentsOf: candidate, encoding: .utf8), !s.isEmpty { return s }
        dir.deleteLastPathComponent()
    }
    return ""
}
func code(_ text: String) -> String {
    text.components(separatedBy: "\n")
        .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }
        .joined(separator: "\n")
}
func between(_ text: String, _ start: String, _ end: String) -> String {
    guard let a = text.range(of: start), let b = text.range(of: end, range: a.upperBound..<text.endIndex) else { return "" }
    return String(text[a.lowerBound..<b.lowerBound])
}

let persistence = readIOS("Agent/Chat/AIChatViewModel+Persistence.swift")
let persistenceCode = code(persistence)
let vmDisplay = code(readIOS("Agent/Chat/AIChatViewModel+DisplayHistory.swift"))
let preparation = readIOS("Agent/Chat/DisplayHistoryPreparation.swift")
let preparationCode = code(preparation)
let send = readIOS("Agent/Chat/AIChatViewModel+Send.swift")
let rerun = readIOS("Agent/Chat/AIChatViewModel+Rerun.swift")
let compaction = readIOS("Agent/Chat/AIChatViewModel+Compaction.swift")
let userAsk = readIOS("Agent/Chat/AIChatViewModel+UserAsk.swift")
let programmatic = readIOS("Agent/Chat/AIChatViewModel+ProgrammaticPrompt.swift")
let backgroundTask = readIOS("Agent/Chat/AIChatViewModel+BackgroundTask.swift")
let debugDumps = readIOS("Agent/Chat/AIChatViewModel+DebugDumps.swift")
let chatStoreMessages = readIOS("Agent/Chat/ChatStore+Messages.swift")
let debugRPC = readIOS("Debug/DebugRPCProviderChat.swift")
let offloadBridge = readIOS("NativeOffloads/SessionsOffloadBridge.swift")

check("sources readable",
      !persistence.isEmpty && !vmDisplay.isEmpty && !preparation.isEmpty && !send.isEmpty
      && !rerun.isEmpty && !compaction.isEmpty && !programmatic.isEmpty && !chatStoreMessages.isEmpty)

// --- loadSession: NO full model-history work before it returns (local path) ---
do {
    let load = between(persistence, "func loadSession(privateStore: R20EphemeralStore = .shared) async {", "    /// R19.5 P2: light, non-model-history tail of a session load")
    check("loadSession: body found", !load.isEmpty)
    check("loadSession: never calls loadMessages or prepares the model transcript itself",
          !load.contains("loadMessages(")
          && !load.contains("prepareModelHistory")
          && !load.contains("prepareOffMain(")
          && !load.contains("agentHistory ="))
    check("loadSession: reads ONE bounded display tail page via Phase A",
          load.contains("prepareBoundedDisplayPreviewIfStillCurrent(")
          && load.contains("sessionMessageFingerprint("))
    check("loadSession: installs the lazy state and starts the background full load",
          load.contains("LazyModelHistoryRegistry.shared.reset(")
          && load.contains("if remoteId == nil { startModelHistoryLoad() }"))
    check("R19.6: remote read-only sessions use the SAME bounded Phase A, never a sync full load",
          load.contains("let remoteId = remoteDeviceId")
          && load.contains("deviceId: remoteId")
          && !load.contains("ensureModelHistoryLoaded(reason: \"loadSessionRemote\")")
          && !persistence.contains("loadRemoteMessages(")
          && !persistence.contains("prepareOffMain("))
    check("loadSession: light tail does not read agentHistory",
          !between(persistence, "private func finishSessionLoadPresentationLightweight(", "// MARK: - R19.5 P2: lazy full model history")
              .contains("agentHistory"))
    let phaseA = between(persistence, "private func prepareBoundedDisplayPreviewIfStillCurrent(", "/// R19.5 P2: build the bounded window's display messages from its OWN raw")
    check("phaseA: nested loadMessages/prepareOffMain/agentHistory are absent",
          !phaseA.isEmpty && !phaseA.contains("loadMessages(") && !phaseA.contains("prepareOffMain(") && !phaseA.contains("agentHistory"))
    check("phaseA: reads ONE tail page via loadDisplayTailPage and converts ONLY its rows off-main",
          (phaseA.contains("await ChatStore.shared.loadDisplayTailPage(")
            && phaseA.contains("await ChatStore.shared.loadRemoteDisplayTailPage("))
          && phaseA.contains("DisplayHistoryPreparer.prepareDisplayDraftsOffMain(")
          && phaseA.contains("rawMessages: page.messages"))
    check("R19.6: phaseA carries the complete persisted total and mid-turn slice flag",
          phaseA.contains("totalPersistedRowCount: page.totalRowCount")
          && phaseA.contains("pageStartsMidTurn: page.startsMidTurn"))
    check("phaseA: commit is behind the shared generation/session/fingerprint/idle gate",
          phaseA.contains("DisplayHistoryCommitPolicy.accepts(")
          && phaseA.contains("fingerprintAfter == loadedFingerprint")
          && phaseA.contains("generation: generation,")
          && phaseA.contains("currentGeneration: generationNow,")
          && phaseA.contains("isProcessing: isProcessing,")
          && phaseA.contains("isCompacting: isCompacting,")
          && phaseA.contains("isTruncatingForRetry: isTruncatingForRetry"))
    check("phaseA: a stale snapshot commits nothing (guard precedes messages = ui)",
          phaseA.range(of: "guard stillCurrent else {") != nil
          && phaseA.range(of: "messages = ui") != nil
          && phaseA.range(of: "guard stillCurrent else {")!.lowerBound < phaseA.range(of: "messages = ui")!.lowerBound)
    check("phaseA: preview marker is registered BEFORE messages is published",
          phaseA.range(of: "DisplayFirstScreenPreviewTracker.shared.markCommitted(") != nil
          && phaseA.range(of: "DisplayFirstScreenPreviewTracker.shared.markCommitted(")!.lowerBound
            < phaseA.range(of: "messages = ui")!.lowerBound)
}

// --- ensureModelHistoryLoaded: single-flight + lazy state ---
do {
    let ensureStart = persistence.range(of: "func ensureModelHistoryLoaded(reason: String = \"ensure\") async -> Bool {")
    let ensureEnd = persistence.range(of: "    /// R19.5 P2: starts the background full-history load", range: ensureStart!.upperBound..<persistence.endIndex)
    let ensure = String(persistence[ensureStart!.lowerBound..<ensureEnd!.lowerBound])
    check("ensure: fast path drains pending replays and returns when loaded",
          ensure.contains("state.loaded")
          && ensure.contains("registry.drainPending(for: self, sessionId: sessionId, ok: true)")
          && ensure.contains("return true"))
    check("ensure: single-flight joins an in-flight loadTask",
          ensure.contains("let task = state.loadTask")
          && ensure.contains("return await task.value"))
    check("ensure: creates one MainActor Task -> performFullModelHistoryLoad -> finish",
          ensure.contains("Task { @MainActor [weak self]")
          && ensure.contains("performFullModelHistoryLoad(")
          && ensure.contains("LazyModelHistoryRegistry.shared.finish("))
    check("ensure: registry keeps weak vm identity, loaded flag, loadTask, window and pending queue",
          persistence.contains("weak var vm: AIChatViewModel?")
          && persistence.contains("var loaded: Bool = false")
          && persistence.contains("var loadTask: Task<Bool, Never>?")
          && persistence.contains("var window: BoundedDisplayWindowState?")
          && persistence.contains("var actions: [(Bool) -> Void] = []"))
    check("ensure: deferral helpers queue replays and wait out phase A before ensuring",
          persistence.contains("func deferUntilModelHistoryReady(")
          && persistence.contains("func deferSendUntilModelHistoryReady(")
          && persistence.contains("func deferProgrammaticPromptUntilModelHistoryReady(")
          && persistence.contains("while self.isLoadingSession, self.sessionId == expectedSessionId {")
          && persistence.contains("guard self.sessionId == expectedSessionId, !self.isLoadingSession else { return }")
          && !persistence.contains("waited < 400"))
    check("R19.6 audit: search/history dedupe never collapses legitimate identical messages by content",
          vmDisplay.contains("existing.id == msg.id")
          && !vmDisplay.contains("existing.content == msg.content"))
    check("ensure: clearChat path resets to loaded-empty with a new generation",
          persistence.contains("func resetLazyModelHistoryAfterClear()")
          && persistence.contains("LazyModelHistoryRegistry.shared.resetCleared(for: self, sessionId: sessionId, generation: newGeneration)"))
}

// --- performFullModelHistoryLoad: complete load + model-only conversion + retry ---
do {
    let performStart = persistence.range(of: "private func performFullModelHistoryLoad(sessionId: String, generation: UInt64, reason: String) async -> Bool {")
    let performEnd = persistence.range(of: "    /// R19.5 P2: the ONE atomic commit of the complete model state.", range: performStart!.upperBound..<persistence.endIndex)
    let perform = String(persistence[performStart!.lowerBound..<performEnd!.lowerBound])
    check("perform: reads the COMPLETE local transcript and converts model-only off-main",
          perform.contains("await ChatStore.shared.loadMessages(sessionId: sessionId)")
          && perform.contains("DisplayHistoryPreparer.prepareModelHistoryOffMain(")
          && perform.contains("rawMessages: rawMessages, mediaBaseURL: mediaBaseURL"))
    check("R19.6: remote on-demand ensure reads bounded segments, no full loadRemoteMessages",
          perform.contains("loadAllRemoteMessagesSegmented(")
          && !perform.contains("loadRemoteMessages(")
          && perform.contains("logLabel: deviceId != nil ? \"remote-lazy\" : \"local-lazy\""))
    check("perform: fingerprint gate + bounded retry when a writer lands mid-load",
          perform.contains("let fingerprintAfter = await ChatStore.shared.sessionMessageFingerprint(sessionId: sessionId, deviceId: deviceId)")
          && perform.contains("guard fingerprintAfter == loadedFingerprint else { continue }")
          && perform.contains("while attempts < 3 {"))
    check("perform: generation/session/idle guards before AND after the off-main awaits",
          perform.components(separatedBy: "DisplayHistoryLoadTracker.shared.current(for: self) == generation").count - 1 >= 2
          && perform.contains("guard self.sessionId == sessionId"))
    check("perform: never builds a full display array (only the bounded window / raw-suffix fallback)",
          !perform.contains("buildDisplayMessages(")
          && perform.contains("Self.buildBoundedDisplayWindow(")
          && perform.contains("fallbackWindowStartIndex("))
    check("perform: commits through the single commitFullModelHistory",
          perform.contains("return await commitFullModelHistory("))
}

// --- commitFullModelHistory: complete model state, every row ---
do {
    let commitStart = persistence.range(of: "private func commitFullModelHistory(")
    let commitEnd = persistence.range(of: "    // MARK: - R19.5 P2: compact marker projection on the bounded window", range: commitStart!.upperBound..<persistence.endIndex)
    let commit = String(persistence[commitStart!.lowerBound..<commitEnd!.lowerBound])
    check("commit: iterates EVERY raw row into loadedHistory and assigns agentHistory = loadedHistory",
          commit.contains("for (rawIndex, raw) in rawMessages.enumerated() {")
          && commit.contains("let agentMsg = agentMessages[rawIndex]")
          && commit.contains("loadedHistory.append(agentMsg)")
          && commit.contains("agentHistory = loadedHistory"))
    check("commit: token sums walk every persisted assistant row",
          commit.contains("for raw in rawMessages where raw.role == .assistant {")
          && commit.contains("sessionInputTokens = inTokens")
          && commit.contains("sessionCacheWriteTokens = cacheWriteTokens"))
    check("commit: full tool snapshots + pending thought signatures from every raw row",
          commit.contains("let loadedSnapshots = Self.collectToolSnapshots(from: rawMessages, resolver: resolver)")
          && commit.contains("pendingThoughtSignatures = [:]")
          && commit.contains("pendingThoughtSignatures[tu.toolUseId] = ToolCallMetadata(thoughtSignature: sig)"))
    check("commit: marker + count + refresh baselines + unread baseline",
          commit.contains("self.sessionCompactionCount = await ChatStore.shared.compactMarkerCount(sessionId: sessionId)")
          && commit.contains("self.cachedLatestMarker = marker")
          && commit.contains("lastKnownMessageFingerprint = loadedFingerprint")
          && commit.contains("lastKnownDbSortOrder = rawMessages.last?.sortOrder ?? 0")
          && commit.contains("lastKnownDbCount = rawMessages.count")
          && commit.contains("lastKnownDbOrderHash = Self.computeOrderHash(of: rawMessages)")
          && commit.contains("lastBadgedAssistantTurnCount = loadedHistory.reduce(0)"))
    check("commit: canResume + context usage + calibration + tier reset run on the COMPLETE history",
          commit.contains("recheckCanResumeFromHistory()")
          && commit.contains("publishContextUsage()")
          && commit.contains("if seedContextCalibration() {")
          && commit.contains("publishMeasuredContextUsage()")
          && commit.contains("contextTierTracker.reset(to: contextUsage?.tier ?? .normal)"))
    check("commit: re-checks generation/session/idle flags before mutating",
          commit.contains("guard self.sessionId == sessionId,")
          && commit.contains("DisplayHistoryLoadTracker.shared.current(for: self) == generation,")
          && commit.contains("!isProcessing, !isCompacting, !isTruncatingForRetry else { return false }"))
}

// --- compact marker: cursor lookup on first screen, heal on full load ---
do {
    let projection = between(persistence, "private func compactProjectionForFirstScreen(", "/// Apply a resolved compact marker to the BOUNDED window")
    check("marker: first-screen projection uses the page in hand, else ONE indexed sortOrder lookup",
          projection.contains("rawPage.first(where: { $0.id == lcmId })")
          && projection.contains("ChatStore.shared.messageOrderCursor(sessionId: sessionId, id: msgId)")
          && projection.contains("ChatStore.shared.remoteMessageOrderCursor(")
          && !projection.contains("loadMessages(")
          && !projection.contains("agentHistory"))
    check("marker: v2 / compactAll place the divider after the anchor, legacy compactBefore before it",
          projection.contains("dividerAfterAnchor: true") && projection.contains("dividerAfterAnchor: false"))
    let resolve = between(persistence, "private func resolveMarkerForFullLoad(", "/// First-screen projection: resolve the marker's anchor")
    check("marker: full load heals an orphaned anchor by createdAt + rewrites the marker",
          resolve.contains("Self.anchorByCreatedAt(")
          && resolve.contains("Self.rewriteMarkerForHeal(")
          && resolve.contains("await ChatStore.shared.updateCompactMarker(healed)"))
    let apply = between(persistence, "private static func applyingCompactProjection(", "/// Start index of the fallback bounded window")
    check("marker: projection inserts the divider in the window and grays only rows before it",
          apply.contains("let insertIdx = projection.dividerAfterAnchor ? uiIdx + 1 : uiIdx")
          && apply.contains("result.insert(divider, at: insertIdx)")
          && apply.contains("for i in 0..<insertIdx where result[i].role != .systemInfo {")
           && apply.contains("String(format: AppLocalized(\"%lld messages compacted\"), Int64(marker.compactedCount))"))
    check("R19.6 marker: stable persisted id resolves the UI anchor before the sort range",
          apply.contains("$0.sourceMessageId == anchorId")
          && apply.contains("projection.anchorMessageId")
          && !apply.contains("content: \"\\(insertIdx) messages compacted\""))
    check("marker: phaseA resolves marker + projection and applies it before finalize/commit",
          between(persistence, "private func prepareBoundedDisplayPreviewIfStillCurrent(", "/// R19.5 P2: build the bounded window's display messages from its OWN raw")
              .contains("await ChatStore.shared.latestCompactMarker(sessionId: sessionId)")
          && between(persistence, "private func prepareBoundedDisplayPreviewIfStillCurrent(", "/// R19.5 P2: build the bounded window's display messages from its OWN raw")
              .contains("Self.applyingCompactProjection("))
    check("marker: ChatStore carries the single-row sortOrder lookup",
          chatStoreMessages.contains("func messageSortOrder(sessionId: String, id: String) -> Int?")
          && chatStoreMessages.contains("func messageOrderCursor(sessionId: String, id: String) -> DisplayHistoryCursor?")
          && chatStoreMessages.contains("ORDER BY sort_order ASC, created_at ASC, id ASC LIMIT 1"))
}

// --- Phase B/full path does not force a full display build for compacted sessions ---
do {
    let entries = [
        between(persistence, "private func performFullModelHistoryLoad(", "    /// R19.5 P2: the ONE atomic commit of the complete model state."),
    ].joined(separator: "\n")
    check("full load: local compacted sessions reuse/re-project the bounded window (no full display array)",
          entries.contains("if let committedUI = window.committedUI, !projectionChanged {")
          && entries.contains("Self.buildBoundedDisplayWindow(")
          && entries.contains("Self.applyingCompactProjection(")
          && !entries.contains("DisplayHistoryPreparer.prepareOffMain("))
    check("R19.6 full load: no caller of the full display preparation remains in Persistence",
          persistence.components(separatedBy: "preparedDisplayHistoryIfStillCurrent(").count - 1 == 0)
}

// --- model-only preparation (DisplayHistoryPreparation.swift) ---
do {
    let modelStart = preparation.range(of: "static func prepareModelHistory(")
    let modelEnd = preparation.range(of: "static func prepareDisplayDrafts(", range: modelStart!.upperBound..<preparation.endIndex)
    let modelBody = String(preparation[modelStart!.lowerBound..<modelEnd!.lowerBound])
    check("prep: model-only pass iterates EVERY raw row + stamps dbMessageId",
          modelBody.contains("for raw in rawMessages {")
          && modelBody.contains("var agentMsg = raw.toAgentMessage(mediaResolver: resolver)")
          && modelBody.contains("agentMsg.dbMessageId = raw.id")
          && modelBody.contains("history.append(agentMsg)"))
    check("prep: model-only pass builds no display drafts", !modelBody.contains("toDisplayDraft") && !modelBody.contains("displayDrafts"))
    check("prep: model-only pass is detached at utility priority",
          between(preparation, "static func prepareModelHistoryOffMain(", "static func prepareDisplayDrafts(")
              .contains("Task.detached(priority: .utility)"))
    let draftBody = between(preparation, "static func prepareDisplayDrafts(", "static func prepareDisplayDraftsOffMain(")
    check("prep: display-draft pass converts display only (no AgentMessage)",
          draftBody.contains("toDisplayDraft") && !draftBody.contains("toAgentMessage"))
    check("prep: original full prepare still walks every row, no truncation in code",
          preparation.contains("for raw in rawMessages {") && preparation.contains("history.append(agentMsg)")
          && !preparationCode.contains("LIMIT") && !preparationCode.contains("prefix(") && !preparationCode.contains("suffix("))
}

// --- consumers: every synchronous mutation entry is gated ---
do {
    let sendFn = between(send, "func send(overrideText: String? = nil) {", "settlePendingStop(before: \"send\")")
    check("consumer send: deferred-send gate precedes settlePendingStop / context checks",
          sendFn.contains("if deferSendUntilModelHistoryReady(overrideText: overrideText) { return }"))
    check("consumer retry/resume/resumeUnansweredUserTurn: gated before any history mutation",
          between(send, "func retry() {", "settlePendingStop(before: \"retry\")")
              .contains("deferUntilModelHistoryReady({ [weak self] in self?.retry() })")
          && between(send, "func resume() {", "settlePendingStop(before: \"resume\")")
              .contains("deferUntilModelHistoryReady({ [weak self] in self?.resume() }, onFailure:")
          && between(send, "func resumeUnansweredUserTurn(afterHiddenNudge: Bool = false) {", "settlePendingStop(before: \"resumeUnansweredUserTurn\")")
              .contains("deferUntilModelHistoryReady({ [weak self] in self?.resumeUnansweredUserTurn(afterHiddenNudge: afterHiddenNudge) })"))
    check("consumer rerun: retryFromMessage / deleteFromMessage / retryFromToolBlock gated at the top",
          between(rerun, "func retryFromMessage(_ messageId: UUID, replacementAttachments: [InputAttachment]? = nil) {", "settlePendingStop(before: \"retryFromMessage\")")
              .contains("deferUntilModelHistoryReady(")
          && between(rerun, "func deleteFromMessage(_ messageId: UUID) {", "settlePendingStop(before: \"deleteFromMessage\")")
              .contains("deferUntilModelHistoryReady(")
          && between(rerun, "func retryFromToolBlock(blockId: UUID) {", "settlePendingStop(before: \"retryFromToolBlock\")")
              .contains("deferUntilModelHistoryReady("))
    check("consumer compact: compactAll / compactAndSend deferred, compactBefore awaits ensure",
          between(compaction, "func compactAll() {", "guard !isProcessing else {")
              .contains("deferUntilModelHistoryReady({ [weak self] in self?.compactAll() })")
          && between(compaction, "func compactAndSend() {", "showCompactBeforeSendPrompt = false")
              .contains("deferUntilModelHistoryReady({ [weak self] in self?.compactAndSend() })")
          && compaction.contains("guard await ensureModelHistoryLoaded(reason: \"compactBefore\") else {")
          && between(compaction, "func compactBefore(_ chatMessageId: UUID, includesBoundary: Bool = false,", "let compactMeasuredBefore = measureOutboundContextTokens()")
              .contains("ensureModelHistoryLoaded(reason: \"compactBefore\")"))
    check("consumer revertCompact: awaits ensure before reading cachedLatestMarker and again before measuring after loadSession",
          compaction.range(of: "func revertCompact() async {") != nil
          && between(compaction, "func revertCompact() async {", "guard let marker = cachedLatestMarker else {")
              .contains("guard await ensureModelHistoryLoaded(reason: \"revertCompact\") else { return }")
          && between(compaction, "await loadSession()", "publishMeasuredContextUsage()")
              .contains("_ = await ensureModelHistoryLoaded(reason: \"revertCompactAfterLoad\")"))
    let prepareAsk = between(userAsk, "func prepareUserAskRetryDraft(leadToolUseId: String) async -> Bool {", "inputText = AppLocalized(Self.userAskRetryDraftKey)")
    check("consumer user_ask: await full history and revalidate before creating a draft, never append a hidden turn",
          prepareAsk.contains("guard await ensureModelHistoryLoaded(reason: \"prepareUserAskRetryDraft\")")
          && prepareAsk.contains("sessionId == sid, sessionGeneration == generation")
          && prepareAsk.contains("refreshUserAskRetryable()")
          && !userAsk.contains("RawMessage.userAskRetryNudgeText"))
    check("R19.6 consumer programmatic prompt: deferred prompt returns .queued, never an early .sent",
          between(programmatic, "if isCompacting {", "// Registered before the hand-off: once send()/enqueuePrompt() accept")
              .contains("deferProgrammaticPromptUntilModelHistoryReady(")
          && between(programmatic, "if isCompacting {", "// Registered before the hand-off: once send()/enqueuePrompt() accept")
              .contains("return .queued")
          && !between(programmatic, "if isCompacting {", "// Registered before the hand-off: once send()/enqueuePrompt() accept")
              .contains("return .sent"))
    check("consumer programmatic turn wait: waits for the deferred prompt's acceptance flip before the completion rule",
          between(programmatic, "func awaitProgrammaticTurn(queuedPromptId: UUID?) async -> Bool {", "let states = Publishers.CombineLatest($isProcessing, $promptQueue)")
              .contains("while !isProcessing,")
          && between(programmatic, "func awaitProgrammaticTurn(queuedPromptId: UUID?) async -> Bool {", "let states = Publishers.CombineLatest($isProcessing, $promptQueue)")
              .contains("hasPendingProgrammaticPrompt()"))
    check("consumer clearChat: resets lazy state before removing messages/agentHistory",
          between(backgroundTask, "func clearChat() {", "messages.removeAll()")
              .contains("resetLazyModelHistoryAfterClear()"))
    check("consumer debug dumps: pairing dump refuses to print a partial transcript",
          between(debugDumps, "func dumpHistoryPairing(_: String) {", "for message in agentHistory {")
              .contains("guard isModelHistoryLoaded else { return }")
          && debugDumps.contains("uses.subtracting(results).count")
          && debugDumps.contains("results.subtracting(uses).count")
          && !debugDumps.contains("message.content"))
    check("R19.6 consumer debug RPC: waits for idle + complete history; throws instead of partial",
          debugRPC.contains("waitForDebugRPCIdle(")
          && debugRPC.contains("ensureCompleteHistoryForDebugRPC(")
          && debugRPC.contains("throw DebugRPCErr(-32000, \"complete model history unavailable")
          && debugRPC.contains("if vm.isProcessing || vm.isCompacting || vm.isTruncatingForRetry {"))
    check("consumer CLI offload bridge: fresh load awaits ensure before send/retry",
          offloadBridge.components(separatedBy: "await vm.ensureModelHistoryLoaded(reason: \"offloadBridge\")").count - 1 == 2)
    check("R19.6 consumer reload SKIP path: interrupted tail rechecked from persisted tail row",
          persistence.contains("await recheckCanResumeFromPersistedTail(sessionId: sessionId)")
          && chatStoreMessages.contains("func lastMessageRow(sessionId: String) -> RawMessage?")
          && readIOS("Agent/Chat/ChatStore+SyncRemoteSessions.swift").contains("func lastRemoteMessageRow(sessionId: String, deviceId: String) -> RawMessage?")
          && chatStoreMessages.contains("ROW_NUMBER() OVER ("))
}

// --- preview tracker / coordinator from R19.4 still scoped ---
do {
    check("coordinator: applySnapshot admits a still-loading VM only via hasCommittedDisplayPreview",
          readIOS("Agent/MessageList/CollectionViewMessageListV3/Coordinator/MessageListV3Coordinator+Snapshot.swift")
              .contains("guard let vm, !vm.isLoadingSession || vm.hasCommittedDisplayPreview else { return }"))
    check("display helpers: model commit never assigns the model history; DB up-scroll path intact",
          !vmDisplay.contains("agentHistory =")
          && vmDisplay.contains("await ChatStore.shared.loadDisplayPageBefore(")
          && vmDisplay.contains("Self.buildDisplayMessages("))
}

_ = persistenceCode
if failures > 0 {
    print("R194DisplayP2FirstScreenTests FAILED (\(failures) failures)")
    exit(1)
}
print("ALL PASS R194DisplayP2FirstScreenTests")
exit(0)
