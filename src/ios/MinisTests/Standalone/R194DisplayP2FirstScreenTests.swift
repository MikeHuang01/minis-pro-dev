#!/usr/bin/env swift
// R19.4 P2: executable policy + source-contract harness for the two-phase,
// bounded-first-screen session load.
//
// Compiled WITH the shipping Foundation-only `Agent/Chat/DisplayHistoryPolicy.swift`
// (same pattern as `R18DisplayHistoryPolicyTests` / `R19DisplayHistoryPagePolicyTests`):
//   cp src/ios/Agent/Chat/DisplayHistoryPolicy.swift "$tmp/Policy.swift"
//   cp src/ios/MinisTests/Standalone/R194DisplayP2FirstScreenTests.swift "$tmp/main.swift"
//   swiftc "$tmp/Policy.swift" "$tmp/main.swift" -o "$tmp/r194-display-p2"
//   "$tmp/r194-display-p2"
//
// What this pins:
//   1. R19.4 pure window-projection policy used to slice a complete (compacted)
//      display array back to the bounded first-screen window.
//   2. The shared commit gate still rejects stale / busy / wrong-session loads
//      (the new Phase A preview and the Phase B model-only commit both use it).
//   3. Source contracts of the shipping wiring:
//        Phase A = loadDisplayTailPage -> display-only off-main drafts -> gated
//                  bounded `messages` commit (no full decode before first paint);
//        Phase B = full loadMessages -> MODEL-ONLY off-main conversion ->
//                  complete agentHistory / token sums / tool snapshots BEFORE
//                  loadSession() returns; `messages` stays the bounded window.
//        Compacted sessions keep the proven full-array Phase 2.5 marker math
//        and slice the marked array back to the window.
//        V3 Coordinator accepts the preview only through the gated, weak-checked
//        `hasCommittedDisplayPreview` (never a blanket isLoadingSession bypass).
import Foundation

var failures = 0
func check(_ name: String, _ condition: Bool) {
    print(condition ? "PASS \(name)" : "FAIL \(name)")
    if !condition { failures += 1 }
}

// MARK: - 1. Bounded window projection over a complete display array

do {
    typealias Span = DisplayHistoryPagePolicy.DisplayRowSpan
    // Complete array: [user 0] [assistant 1..3] [assistant 4..5 folded across
    // the page boundary] [user 6] [assistant 7..9]
    let rows: [Span] = [
        Span(firstSortOrder: 0),
        Span(firstSortOrder: 1, lastSortOrder: 3),
        Span(firstSortOrder: 4, lastSortOrder: 5),
        Span(firstSortOrder: 6),
        Span(firstSortOrder: 7, lastSortOrder: 9),
    ]
    check("window: a row starting exactly at the boundary begins the window",
          DisplayHistoryPagePolicy.windowStartIndex(in: rows, firstSortOrder: 6) == 3)
    check("window: boundary inside a folded assistant row keeps that row (tail blocks not dropped)",
          DisplayHistoryPagePolicy.windowStartIndex(in: rows, firstSortOrder: 4) == 2)
    check("window: boundary in the middle of a continuation range still maps to the folded row",
          DisplayHistoryPagePolicy.windowStartIndex(in: rows, firstSortOrder: 5) == 2)
    check("window: rows entirely above the boundary are dropped",
          DisplayHistoryPagePolicy.windowStartIndex(in: rows, firstSortOrder: 6).map { $0 > 0 } == true)
    check("window: session start (0) begins at the first row",
          DisplayHistoryPagePolicy.windowStartIndex(in: rows, firstSortOrder: 0) == 0)
    check("window: no row reaches the boundary -> nil (caller keeps the array)",
          DisplayHistoryPagePolicy.windowStartIndex(in: rows, firstSortOrder: 99) == nil)
    check("window: empty array -> nil", DisplayHistoryPagePolicy.windowStartIndex(in: [], firstSortOrder: 0) == nil)

    // Divider adjacency. `isDivider` rows never anchor the window.
    let withDivider: [Span] = [
        Span(firstSortOrder: 0),
        Span(firstSortOrder: 1, lastSortOrder: 2),
        Span(firstSortOrder: 3, isDivider: true),
        Span(firstSortOrder: 4, lastSortOrder: 8),
        Span(firstSortOrder: 9),
    ]
    let kept = DisplayHistoryPagePolicy.windowStartIndex(in: withDivider, firstSortOrder: 5)
    check("window: a divider is never itself a window start", kept != 2)
    check("window: a folded row after the divider is the first kept row", kept == 3)
    check("window: divider immediately above the first kept row stays at the top of the slice",
          kept.map { DisplayHistoryPagePolicy.windowIncludesLeadingDivider(in: withDivider, firstKept: $0) } == true)
    let keptLater = DisplayHistoryPagePolicy.windowStartIndex(in: withDivider, firstSortOrder: 9)
    check("window: a divider above dropped rows is not included",
          keptLater == 4 && DisplayHistoryPagePolicy.windowIncludesLeadingDivider(in: withDivider, firstKept: 4) == false)
    check("window: a divider at index 0 is not included", DisplayHistoryPagePolicy.windowIncludesLeadingDivider(in: withDivider, firstKept: 0) == false)
    check("window: the divider-only array has no non-divider start",
          DisplayHistoryPagePolicy.windowStartIndex(in: [Span(firstSortOrder: 1, isDivider: true)], firstSortOrder: 0) == nil)

    // Default-range rows (single raw row) behave exactly as before.
    let singles: [Span] = (0..<5).map { Span(firstSortOrder: $0) }
    check("window: single-row spans keep the tail from the boundary",
          DisplayHistoryPagePolicy.windowStartIndex(in: singles, firstSortOrder: 3) == 3)
}

// MARK: - 2. Shared commit gate (Phase A preview + Phase B model commit)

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

// MARK: - 3. Source contracts of the shipping wiring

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
    return String(text[a.lowerBound..<b.upperBound])
}

let persistence = readIOS("Agent/Chat/AIChatViewModel+Persistence.swift")
let persistenceCode = code(persistence)
let vmDisplayRaw = readIOS("Agent/Chat/AIChatViewModel+DisplayHistory.swift")
let vmDisplay = code(vmDisplayRaw)
let preparation = readIOS("Agent/Chat/DisplayHistoryPreparation.swift")
let preparationCode = code(preparation)
let snapshot = readIOS("Agent/MessageList/CollectionViewMessageListV3/Coordinator/MessageListV3Coordinator+Snapshot.swift")
let bindings = readIOS("Agent/MessageList/CollectionViewMessageListV3/Coordinator/MessageListV3Coordinator+Bindings.swift")
let scroll = readIOS("Agent/MessageList/CollectionViewMessageListV3/Coordinator/MessageListV3Coordinator+ScrollViewDelegate.swift")

check("sources readable",
      !persistence.isEmpty && !vmDisplay.isEmpty && !preparation.isEmpty && !snapshot.isEmpty && !bindings.isEmpty && !scroll.isEmpty)

// --- Phase A / Phase B ordering inside loadSession ---
do {
    let load = between(persistence, "func loadSession() async {", "// MARK: - R19.4 P2: bounded first-screen display (Phase A)")
    check("loadSession: Phase A preview helper is called before the complete loadMessages read",
          load.range(of: "prepareBoundedDisplayPreviewIfStillCurrent(") != nil
          && load.range(of: "rawMessages = await ChatStore.shared.loadMessages(sessionId: sessionId)") != nil
          && load.range(of: "prepareBoundedDisplayPreviewIfStillCurrent(")!.lowerBound
            < load.range(of: "rawMessages = await ChatStore.shared.loadMessages(sessionId: sessionId)")!.lowerBound)
    check("loadSession: Phase B model-only preparation comes after the complete raw read and before Phase 2",
          load.range(of: "preparedModelHistoryIfStillCurrent(") != nil
          && load.range(of: "rawMessages = await ChatStore.shared.loadMessages(sessionId: sessionId)")!.lowerBound
            < load.range(of: "preparedModelHistoryIfStillCurrent(")!.lowerBound
          && load.range(of: "preparedModelHistoryIfStillCurrent(")!.lowerBound
            < load.range(of: "// Phase 2: build agent history FIRST")!.lowerBound)
    check("loadSession: remote sessions keep the complete read and never use the local tail pager",
          load.contains("if remoteDeviceId == nil {") && load.contains("loadRemoteMessages(sessionId: sessionId, deviceId: remoteDeviceId)"))
    check("loadSession: complete agentHistory is still committed from EVERY raw row",
          load.contains("for (rawIndex, raw) in rawMessages.enumerated() {")
          && load.contains("let agentMsg = loadedAgentMessages[rawIndex]")
          && load.contains("loadedHistory.append(agentMsg)")
          && load.contains("agentHistory = loadedHistory"))
    check("loadSession: token sums still walk every raw assistant row",
          load.contains("for raw in rawMessages where raw.role == .assistant {"))
    check("loadSession: full tool snapshots still come from every raw row",
          load.contains("let loadedSnapshots = Self.collectToolSnapshots(from: rawMessages, resolver: resolver)"))
    check("loadSession: model-only path is chosen only when a bounded window exists and no compact marker is present",
          load.contains("let usesBoundedModelOnlyHistory = boundedWindow != nil && compactMarkerForLoad == nil"))
    check("loadSession: compact marker still runs the full-array Phase 2.5 code",
          load.contains("if let marker = compactMarker {") && load.contains("[Compact] ━━━ Phase 2.5: restore (Phase B id-first) ━━━"))
    check("loadSession: a compacted session slices the marked array back to the bounded window",
          load.contains("if let window = boundedWindow, compactMarker != nil {")
          && load.contains("loadedUIMessages = Self.boundedDisplayWindowSlice("))
    check("loadSession: bounded window is what gets assigned to vm.messages",
          load.contains("messages = loadedUIMessages"))
    check("loadSession: preview-committed UI is reused with in-place anchors, otherwise the window is rebuilt",
          load.contains("if let committedUI = window.committedUI {")
          && load.contains("Self.stampBoundedWindowAnchors(")
          && load.contains("Self.buildBoundedDisplayWindow("))
}

// --- Phase A helper: bounded read, off-main display drafts, gated commit only ---
do {
    let helperStart = persistence.range(of: "private func prepareBoundedDisplayPreviewIfStillCurrent(")
    let helperEnd = persistence.range(of: "private static func buildBoundedDisplayWindow(", range: helperStart!.upperBound..<persistence.endIndex)
    let helper = String(persistence[helperStart!.lowerBound..<helperEnd!.lowerBound])
    check("phaseA: reads ONE tail page via loadDisplayTailPage",
          helper.contains("await ChatStore.shared.loadDisplayTailPage(")
          && helper.contains("pageRowBudget: DisplayHistoryPagePolicy.defaultPageRowBudget"))
    check("phaseA: converts ONLY the page's rows, display side only, off the main actor",
          helper.contains("DisplayHistoryPreparer.prepareDisplayDraftsOffMain(")
          && helper.contains("rawMessages: page.messages")
          && !helper.contains("loadMessages("))
    check("phaseA: never touches the model transcript",
          !helper.contains("agentHistory") && !helper.contains("prepareModelHistory"))
    check("phaseA: commit is behind the shared generation/session/fingerprint/idle gate",
          helper.contains("DisplayHistoryCommitPolicy.accepts(")
          && helper.contains("fingerprintAfter == loadedFingerprint")
          && helper.contains("generation: generation,")
          && helper.contains("currentGeneration: generationNow,")
          && helper.contains("isProcessing: isProcessing,")
          && helper.contains("isCompacting: isCompacting,")
          && helper.contains("isTruncatingForRetry: isTruncatingForRetry"))
    check("phaseA: a stale snapshot commits nothing",
          helper.range(of: "guard stillCurrent else {") != nil
          && helper.range(of: "guard stillCurrent else {")!.lowerBound < helper.range(of: "messages = ui")!.lowerBound)
    check("phaseA: preview is marked for the coordinator BEFORE messages is published",
          helper.range(of: "DisplayFirstScreenPreviewTracker.shared.markCommitted(") != nil
          && helper.range(of: "messages = ui") != nil
          && helper.range(of: "DisplayFirstScreenPreviewTracker.shared.markCommitted(")!.lowerBound
            < helper.range(of: "messages = ui")!.lowerBound)
    check("phaseA: snapshots + official row ids are committed with the preview",
          helper.contains("toolSnapshots = snapshots")
          && helper.contains("loadedDisplayRowIds = Set(ui.map { $0.id })"))
    check("phaseA: buildDisplayMessages is called on the page's raw rows only",
          helper.contains("rawMessages: state.rawMessages,")
          && helper.contains("displayDrafts: state.displayDrafts,"))
}

// --- Phase B model-only preparation (DisplayHistory.swift + Preparation.swift) ---
do {
    let modelGateStart = vmDisplay.range(of: "func preparedModelHistoryIfStillCurrent(")
    let modelGateEnd = vmDisplayRaw.range(of: "// MARK: - R19.2 P2: DB-backed display pages", range: modelGateStart!.upperBound..<vmDisplayRaw.endIndex)
    let modelGate = String(vmDisplayRaw[modelGateStart!.lowerBound..<modelGateEnd!.lowerBound])
    check("modelGate: prepares the complete model history off-main (model-only)",
          modelGate.contains("DisplayHistoryPreparer.prepareModelHistoryOffMain(")
          && modelGate.contains("rawMessages: rawMessages"))
    check("modelGate: re-checks generation / session / fingerprint / idle flags after the await",
          modelGate.contains("sessionMessageFingerprint(")
          && modelGate.contains("fingerprintAfter == loadedFingerprint")
          && modelGate.contains("DisplayHistoryCommitPolicy.accepts(")
          && modelGate.contains("generation: generation,")
          && modelGate.contains("currentGeneration: generationNow,")
          && modelGate.contains("isProcessing: isProcessing,")
          && modelGate.contains("isCompacting: isCompacting,")
          && modelGate.contains("isTruncatingForRetry: isTruncatingForRetry"))
    check("modelGate: stale model preparation abandons + defers/reloads instead of committing",
          modelGate.contains("guard stillCurrent else {") && modelGate.contains("pendingSyncReloadOnIdle = true"))
    check("modelGate: logs rows and agent count for the complete model history",
          modelGate.contains("agent=\\(prepared.agentMessages.count)"))

    let modelStart = preparation.range(of: "static func prepareModelHistory(")
    let modelEnd = preparation.range(of: "static func prepareDisplayDrafts(", range: modelStart!.upperBound..<preparation.endIndex)
    let modelBody = String(preparation[modelStart!.lowerBound..<modelEnd!.lowerBound])
    check("prep: model-only pass iterates EVERY raw row and stamps dbMessageId",
          modelBody.contains("for raw in rawMessages {")
          && modelBody.contains("var agentMsg = raw.toAgentMessage(mediaResolver: resolver)")
          && modelBody.contains("agentMsg.dbMessageId = raw.id")
          && modelBody.contains("history.append(agentMsg)"))
    check("prep: model-only pass builds no display drafts and no full display array",
          !modelBody.contains("toDisplayDraft") && !modelBody.contains("displayDrafts"))
    check("prep: model-only pass is on a detached utility-priority task",
          preparation.contains("static func prepareModelHistoryOffMain(")
          && between(preparation, "static func prepareModelHistoryOffMain(", "static func prepareDisplayDrafts(")
               .contains("Task.detached(priority: .utility)"))
    check("prep: display-draft pass is display-only (no AgentMessage conversion)",
          !between(preparation, "static func prepareDisplayDrafts(", "static func prepareDisplayDraftsOffMain(")
               .contains("toAgentMessage"))
    check("prep: existing full prepare still walks every row with no truncation in code",
          preparation.contains("for raw in rawMessages {") && preparation.contains("history.append(agentMsg)")
          && !preparationCode.contains("LIMIT") && !preparationCode.contains("prefix(") && !preparationCode.contains("suffix("))
}

// --- Preview tracker + computed gate (DisplayHistory.swift) ---
do {
    check("tracker: hasCommittedDisplayPreview requires isLoadingSession + sessionId",
          vmDisplay.contains("var hasCommittedDisplayPreview: Bool {")
          && vmDisplay.contains("guard isLoadingSession, let sid = sessionId else { return false }"))
    check("tracker: eligibility is scoped to the current generation and the exact VM identity",
          between(vmDisplay, "var hasCommittedDisplayPreview: Bool {", "\n    }\n")
               .contains("generation: DisplayHistoryLoadTracker.shared.current(for: self)")
          && vmDisplay.contains("return entry.vm === vm && entry.sessionId == sessionId && entry.generation == generation")
          && vmDisplay.contains("weak var vm: AIChatViewModel?"))
    check("tracker: a new load / invalidate / forget clears any preview",
          vmDisplay.components(separatedBy: "DisplayFirstScreenPreviewTracker.shared.clear(for: vm)").count - 1 >= 3)
    check("display helpers: model commit never assigns the model history (it lives in Persistence)",
          !vmDisplay.contains("agentHistory ="))
    check("display helpers: DB up-scroll still uses the keyset page read + shared merge pass",
          vmDisplay.contains("await ChatStore.shared.loadDisplayPageBefore(")
          && vmDisplay.contains("Self.buildDisplayMessages(")
          && vmDisplay.contains("func loadOlderDisplayPageFromDB("))
    check("display helpers: DB up-scroll page applies the same display-only post passes",
          vmDisplay.contains("Self.finalizeOrphanedToolBlocks(in: ui)")
          && vmDisplay.contains("for msg in ui where msg.role == .assistant {"))
}

// --- V3 Coordinator gates (bounded preview only) ---
do {
    check("coordinator: applySnapshot admits a still-loading VM only via hasCommittedDisplayPreview",
          snapshot.contains("guard let vm, !vm.isLoadingSession || vm.hasCommittedDisplayPreview else { return }"))
    check("coordinator: binding 1 defers messages during a load unless the preview is committed",
          bindings.contains("if self.vm?.isLoadingSession == true, !vm.hasCommittedDisplayPreview {"))
    check("coordinator: rebind applies a committed preview during a still-running load",
          bindings.contains("if !newVM.isLoadingSession || newVM.hasCommittedDisplayPreview {"))
    check("coordinator: no blanket removal of the isLoadingSession gates elsewhere",
          scroll.contains("let vm, displayHistoryPagePlan != nil, !vm.isLoadingSession,")
          && bindings.contains("vm.$isLoadingSession"))
    check("coordinator: the older-page DB prepend path is untouched",
          scroll.contains("self.displayHistoryOlderPages = loaded.messages + self.displayHistoryOlderPages")
          && scroll.contains("self.applySnapshot(messages: vm.messages, caller: \"displayHistoryOlderPageDB\")"))
    check("coordinator: the bounded-render window over the loaded array is still applied",
          snapshot.contains("DisplayHistoryPagePolicy.boundedFirstScreenStart(")
          && snapshot.contains("let windowMessages = Array(messages[pagePlan.loadedRange])"))
}

// --- Compiled policy helpers are actually what the app slice calls ---
check("wiring: app window slice uses the compiled windowStartIndex / leading-divider policy",
      persistence.contains("DisplayHistoryPagePolicy.windowStartIndex(")
      && persistence.contains("DisplayHistoryPagePolicy.windowIncludesLeadingDivider(")
      && persistence.contains("DisplayHistoryPagePolicy.DisplayRowSpan("))

_ = persistenceCode
if failures > 0 {
    print("R194DisplayP2FirstScreenTests FAILED (\(failures) failures)")
    exit(1)
}
print("ALL PASS R194DisplayP2FirstScreenTests")
exit(0)
