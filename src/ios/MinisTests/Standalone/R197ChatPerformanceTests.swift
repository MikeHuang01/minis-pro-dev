#!/usr/bin/env swift
// R19.7: chat hot-path performance.
//
// User report: "会话上下文很多，做项目时软件有时卡顿，尤其会话界面".
//
// Three concrete hot spots were found by following the Pro chat call graph, and
// this harness pins each one with a source contract plus an executed micro-
// benchmark (a counted model of the production algorithm, NOT a device run):
//
//   A. AIChatView.body re-scanned `messages × blocks` on EVERY body pass to
//      derive the floating tool preview (`floatingToolPreview`'s flatMap plus
//      `hasAnyToolBlocks`' contains, read four times). Because CachedViewModel
//      forwards every vm.objectWillChange, that ran per streaming tick, per
//      composer keystroke and per scroll-flag write. Replaced by
//      `ToolPreviewMemo`, gated on a monotonic `ToolPreviewStructure` revision.
//
//   B. MessageListV3Coordinator.applySnapshot called
//      `messages.last(where: { $0.role == .assistant })` INSIDE the per-message
//      loop → O(N²) on a long tool-heavy transcript, re-run on every streaming
//      block-count change. Hoisted to one pass.
//
//   C. applySnapshot's seed loop called `messages.first(where: { $0.id == msgId })`
//      once per user row → O(N²). Replaced by an O(N) `messageById` dictionary.
//
// This harness checks the shipping revision block by source contract and
// executes a model of the predicates; it does not
// claim an Xcode/simulator run or a device measurement.
import Foundation

let iosRoot = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
func source(_ relative: String) -> String {
    (try? String(contentsOf: iosRoot.appendingPathComponent(relative), encoding: .utf8)) ?? ""
}
let chatModels = source("Agent/Chat/ChatModels.swift")
let viewModel = source("Agent/Chat/AIChatViewModel.swift")
let snapshot = source("Agent/MessageList/CollectionViewMessageListV3/Coordinator/MessageListV3Coordinator+Snapshot.swift")
let chatView = source("Views/Chat/AIChatView/AIChatView.swift")
let messagesArea = source("Views/Chat/AIChatView/AIChatView+MessagesArea.swift")

var failures = 0
var checks = 0
func check(_ label: String, _ ok: Bool, _ detail: String = "") {
    checks += 1
    if ok { print("PASS \(label)") } else { print("FAIL \(label) \(detail)"); failures += 1 }
}
func between(_ text: String, _ start: String, _ end: String) -> String {
    guard let a = text.range(of: start),
          let b = text.range(of: end, range: a.upperBound..<text.endIndex) else { return "" }
    return String(text[a.lowerBound..<b.lowerBound])
}

// MARK: - A1. ToolPreviewStructure is a marked, Foundation-only block

let structBlock = between(chatModels, "// BEGIN R197 ToolPreviewStructure", "// END R197 ToolPreviewStructure")
check("A1 marker-bounded revision block exists",
      structBlock.contains("enum ToolPreviewStructure") && structBlock.contains("static func bump()"))
check("A1 block is Foundation-only (lock + UInt64, no UI/AppLocalized)",
      structBlock.contains("NSLock") && structBlock.contains("nonisolated(unsafe)")
        && structBlock.contains("static func bump()")
        && !structBlock.contains("import SwiftUI") && !structBlock.contains("import UIKit")
        && !structBlock.contains("AppLocalized("))

// The block is pinned by contract only: it is `enum` state with a lock, so it is
// checked structurally above rather than re-compiled here. The ALGORITHM that
// consumes it is modelled and executed below.
guard !structBlock.isEmpty else { check("A1 extractable", false); exit(1) }

// MARK: - A2. Structural invalidation is wired at the right mutation points

check("A2 ChatMessage.blocks didSet bumps (append/remove/替换全覆盖)",
      between(chatModels, "var blocks: [AssistantBlock] = [] {", "var error: String?")
        .contains("ToolPreviewStructure.bump()"))
let statusSetter = between(chatModels, "var toolStatus: ToolBlockStatus? {", "@Published var progress")
check("A2 toolStatus bumps only on the nil↔non-nil edge",
      statusSetter.contains("ToolPreviewStructure.bump()")
        && statusSetter.contains("(oldValue == nil) != (toolStatus == nil)"))
check("A2 AIChatViewModel.messages assignment bumps on array identity change",
      between(viewModel, "@Published var messages: [ChatMessage] = [] {", "/// [T-in-chat-search]")
        .contains("ToolPreviewStructure.bump()"))
// isCompactedHistory is part of the preview MEMBERSHIP predicate and can be
// flipped in place on an existing message (array identities unchanged).
let compactedSetter = between(chatModels, "var isCompactedHistory = false {", "@Published var isCompactLoading")
check("A2 isCompactedHistory bumps on change (in-place membership flips invalidate the memo)",
      compactedSetter.contains("ToolPreviewStructure.bump()")
        && compactedSetter.contains("oldValue != isCompactedHistory"))

// MARK: - A3. Memo hit path is O(1): reads revision BEFORE walking messages

let memo = between(chatView, "final class ToolPreviewMemo {", "\n// MARK: - Main View")
check("A3 memo exists in shipping source", memo.contains("func toolBlocks(in messages: [ChatMessage]) -> [AssistantBlock]"))
let hitIndex = memo.range(of: "if revision == current { return blocks }")?.lowerBound
let walkIndex = memo.range(of: "for message in messages")?.lowerBound
check("A3 revision check precedes the messages walk (O(1) hit path)",
      hitIndex != nil && walkIndex != nil && hitIndex! < walkIndex!)
check("A3 memo is cached-empty (optional revision), not a sentinel that re-walks empties",
      memo.contains("private var revision: UInt64?") && memo.contains("if revision == current { return blocks }"))
check("A3 both call sites share the memo (no independent re-scan)",
      messagesArea.contains("toolPreviewMemo.toolBlocks(in: vm.messages)")
        && !messagesArea.contains("$0.blocks.contains { $0.toolStatus != nil }")
        && !messagesArea.contains("flatMap { $0.blocks.filter { $0.toolStatus != nil } }"))

let previewGate = between(messagesArea, "private var floatingToolBlocks: [AssistantBlock] {", "\n    }")
let previewHost = between(messagesArea, "var floatingToolPreview: some View {", "// MARK: - Floating Speech Button")
check("A3 disabled and empty previews skip the sole memo lookup",
      previewGate.contains("guard toolStatusBarEnabled, !vm.messages.isEmpty else { return [] }\n        return toolPreviewMemo.toolBlocks(in: vm.messages)")
        && messagesArea.components(separatedBy: "toolPreviewMemo.toolBlocks(").count == 2)
check("A3 overlay layout and toolbar share the gate; completed tools remain visible",
      messagesArea.contains("let hasFloatingPreview = !floatingToolBlocks.isEmpty")
        && previewHost.contains("let allToolBlocks = floatingToolBlocks\n        if !allToolBlocks.isEmpty {")
        && previewHost.contains("FloatingToolBar(toolBlocks: allToolBlocks")
        && !["isProcessing", "isStreaming", "toolPreviewEnabled"].contains(where: {
            previewGate.contains($0) || previewHost.contains($0)
        }))

// A collapsed thumbnail must not hide the history, reserve its inset, or
// rescan snapshots on each published update to the displayed block.
let toolSheet = source("Views/Chat/ToolLiveSheet.swift")
let toolCard = between(toolSheet, "private struct ToolStatusBar: View {", "private func move(to idx: Int)")
let thumbnailMount = between(toolSheet, "private func collapsedBarContent(", "static var toolPreviewBinding:")
let previewMount = between(toolSheet, "private func collapsedBar(", "private func collapsedBarContent(")
check("A3 tool card observes the displayed step and shares the default-on preview preference",
      toolSheet.contains("@AppStorage(\"toolPreviewEnabled\") private var previewSettingEnabled: Bool = true")
        && toolCard.contains("@ObservedObject var block: AssistantBlock")
        && toolCard.contains("case .streaming, .running: live = true")
        && toolCard.contains("let visible = previewSettingEnabled && (live || previewState.isExplicitOpen)"))
check("A3 finished preview has a session toggle and releases its inset when closed",
      toolCard.contains("if previewSettingEnabled && !live {")
        && toolCard.contains("previewState.setOpen(!visible)")
        && !toolCard.contains("previewedID")
        && toolCard.contains(".padding(.leading, visible ? previewInset : 12)")
        && toolCard.contains("if visible { thumbnail().zIndex(1) }"))
check("A3 preview snapshots are resolved outside the per-block update path",
      previewMount.contains("let previewOn = previewSettingEnabled && (previewState.isExplicitOpen || (facts.indices.contains(idx) && facts[idx].isActive))")
        && thumbnailMount.contains("let snapshot = previewOn ? toolSnapshots.first(")
        && thumbnailMount.contains("snapshot: snapshot,") && !toolCard.contains("toolSnapshots.first("))
check("A3 completed tools retain title tap, pager and preview long press",
      toolCard.contains(".onTapGesture { withAnimation { expanded = true } }")
        && toolCard.contains("if toolBlocks.count > 1 {")
        && toolCard.contains("Toggle(isOn: FloatingToolBar.toolPreviewBinding(previewState))"))

// MARK: - B/C. applySnapshot no longer re-scans inside its loops

check("B footer id computed once, outside the per-message loop",
      snapshot.contains("let lastAssistantMessageId = messages.last(where: { $0.role == .assistant })?.id")
        && snapshot.contains("let isLastAssistant = (message.id == lastAssistantMessageId)"))
check("B no per-message last(where:) scan remains",
      !snapshot.contains("let isLastAssistant = (message.id == messages.last(where:"))
check("C seed loop uses an O(N) id→message dictionary",
      snapshot.contains("var messageById: [UUID: ChatMessage] = [:]")
        && snapshot.contains("if let msg = messageById[msgId],"))
check("C the O(N²) first(where:) in the seed loop is gone",
      !snapshot.contains("if let msg = messages.first(where: { $0.id == msgId }),"))

// MARK: - Compiled model of the algorithms (Foundation only)

final class RebuildCounter { var visits = 0 }

// Mirrors ToolPreviewMemo.toolBlocks' predicate exactly.
func collectingToolBlocks(_ messages: [(isAssistant: Bool, isCompacted: Bool, blocks: [Bool])],
                          _ c: RebuildCounter) -> [Int] {
    var found: [Int] = []
    var row = 0
    for m in messages where m.isAssistant && !m.isCompacted {
        for hasTool in m.blocks {
            c.visits += 1
            if hasTool { found.append(row) }
            row += 1
        }
    }
    return found
}

// Revision-gated memo equivalent (same control flow as the shipping class).
final class MemoModel {
    private var revision: UInt64?
    private var blocks: [Int] = []
    func toolBlocks(_ messages: [(isAssistant: Bool, isCompacted: Bool, blocks: [Bool])],
                    revisionNow: UInt64, _ c: RebuildCounter) -> [Int] {
        if revision == revisionNow { return blocks }
        let found = collectingToolBlocks(messages, c)
        revision = revisionNow
        blocks = found
        return found
    }
}

// MARK: - A4. Behavioral exactness of the collected set

let heavy: [(isAssistant: Bool, isCompacted: Bool, blocks: [Bool])] =
    (0..<800).map { i in
        // Assistant turns carry 6 blocks (5 tools + text); user rows carry none;
        // every 40th assistant turn is a compacted-history summary (excluded).
        (isAssistant: i % 2 == 1, isCompacted: (i % 80 == 39),
         blocks: i % 2 == 1 ? [true, true, true, true, true, false] : [])
    }
var expected: [Int] = []
var row = 0
for m in heavy where m.isAssistant && !m.isCompacted {
    for hasTool in m.blocks { if hasTool { expected.append(row) }; row += 1 }
}
let countProbe = RebuildCounter()
let collected = collectingToolBlocks(heavy, countProbe)
check("A4 collected set is exactly the tool-bearing blocks of non-compacted assistant turns",
      collected == expected)
check("A4 exact set has 5 tools per non-compacted assistant turn",
      collected.count == expected.count && collected.count > 0)

// MARK: - A5. Quantified: full scans per body pass, before vs after

// One body pass, BEFORE: floatingToolPreview flatMaps EVERY message×block.
// (hasAnyToolBlocks' contains(where:) early-exits at the first tool; on a
// tool-heavy transcript that is cheap, so the dominant, unavoidable cost is the
// one full flatMap — which we count in full. A tool-free session is exercised
// separately below.)
func beforePass(_ messages: [(isAssistant: Bool, isCompacted: Bool, blocks: [Bool])]) -> Int {
    let c = RebuildCounter()
    _ = collectingToolBlocks(messages, c)          // floatingToolPreview
    return c.visits
}

// Blocks VISITED by the memo's predicate: only non-compacted assistant turns.
let totalBlocks = heavy.reduce(0) { acc, m in
    acc + ((m.isAssistant && !m.isCompacted) ? m.blocks.count : 0)
}
check("A5 one pre-fix body pass scans every preview-eligible block",
      beforePass(heavy) == totalBlocks, "scanned=\(beforePass(heavy)) total=\(totalBlocks)")

let memoModel = MemoModel()
let memoCounter = RebuildCounter()
// Revision is constant across body passes except structural edges: streaming a
// token, typing in the composer and scroll-flag writes change NO structure.
let passCount = 20_000
for _ in 0..<passCount {
    _ = memoModel.toolBlocks(heavy, revisionNow: 7, memoCounter)
}
check("A5 memo does the full walk once, then O(1) per pass",
      memoCounter.visits == totalBlocks, "visits=\(memoCounter.visits) total=\(totalBlocks)")
let beforeVisits = totalBlocks * passCount
let speedup = Double(beforeVisits) / Double(max(memoCounter.visits, 1))
check("A5 ≥1000× fewer block visits across \(passCount) body passes",
      speedup >= 1000, "before=\(beforeVisits) after=\(memoCounter.visits) speedup=\(Int(speedup))×")

// A nil→non-nil edge (new tool appears) bumps the revision and the memo picks
// the new block up on the next read — proving invalidation is complete.
var mutated = heavy
mutated[1].blocks[5] = true                        // the trailing text block gains a tool status
let bumped = RebuildCounter()
let afterEdge = memoModel.toolBlocks(mutated, revisionNow: 8, bumped)
check("A5 nil→non-nil edge invalidates the memo (new block included)",
      afterEdge.count == expected.count + 1 && bumped.visits == totalBlocks)

// isCompactedHistory flipping in place CHANGES MEMBERSHIP without touching the
// messages array, so it must invalidate too: the compacted turn's tools leave
// the preview and the total drops by that turn's tool count.
var compacted = heavy
compacted[3] = (compacted[3].isAssistant, true, compacted[3].blocks)   // 5 tools → excluded
let compactedCounter = RebuildCounter()
let afterCompact = memoModel.toolBlocks(compacted, revisionNow: 9, compactedCounter)
check("A5 isCompactedHistory membership flip invalidates the memo",
      afterCompact.count == expected.count - 5
        && compactedCounter.visits == totalBlocks - compacted[3].blocks.count,
      "after=\(afterCompact.count) expected=\(expected.count - 5) visits=\(compactedCounter.visits) expectedVisits=\(totalBlocks - compacted[3].blocks.count)")

// MARK: - A6. Tool-free long session: memo still O(1) after the first resolve

let noTools: [(isAssistant: Bool, isCompacted: Bool, blocks: [Bool])] =
    (0..<800).map { i in (isAssistant: i % 2 == 1, isCompacted: false,
                          blocks: i % 2 == 1 ? [false, false] : []) }
let emptyModel = MemoModel()
let emptyCounter = RebuildCounter()
let emptyTotal = noTools.reduce(0) { $0 + $1.blocks.count }
for _ in 0..<passCount { _ = emptyModel.toolBlocks(noTools, revisionNow: 3, emptyCounter) }
check("A6 empty result is cached too (no re-walk when the session has no tools)",
      emptyCounter.visits == emptyTotal && collectingToolBlocks(noTools, RebuildCounter()).isEmpty,
      "visits=\(emptyCounter.visits) total=\(emptyTotal)")

// MARK: - B/C quantified: O(N) vs O(N²) revisit counts

final class RevCounter { var units = 0 }

// B: pre-fix — every assistant message re-scans backward for the last assistant
// id. Cost per call is the distance from the END of the array to the last
// assistant row, so a transcript ending on `trailing` non-assistant rows
// (queued prompts, systemInfo, a compact divider) pays O(n × trailing). With no
// trailing rows it degrades to one visit per assistant row — still N redundant
// scans, but NOT quadratic, so it is reported honestly as a small win there and
// a large one for the queued/systemInfo tails a project session accumulates.
func footerOld(_ n: Int, trailing: Int) -> Int {
    let c = RevCounter()
    var roles: [Bool] = (0..<(n - trailing)).map { $0 % 2 == 1 } + Array(repeating: false, count: trailing)
    for i in 0..<n where roles[i] {
        var j = n - 1
        while j >= 0 { c.units += 1; if roles[j] { break }; j -= 1 }
    }
    _ = roles
    return c.units
}
func footerNew(_ n: Int, trailing: Int) -> Int {
    // One backward scan resolves the last assistant id. Count only this extra
    // scan: the per-row id comparison belongs to the existing display loop on
    // BOTH sides and is not part of this before/after delta.
    let roles: [Bool] = (0..<(n - trailing)).map { $0 % 2 == 1 }
        + Array(repeating: false, count: trailing)
    var visits = 0
    for i in stride(from: n - 1, through: 0, by: -1) {
        visits += 1
        if roles[i] { break }
    }
    return visits
}
let nMsg = 600
check("B footer extra scan falls from O(n × trailing) to O(trailing), same per-row work",
      footerOld(nMsg, trailing: 40) > 10 * footerNew(nMsg, trailing: 40),
      "old=\(footerOld(nMsg, trailing: 40)) new=\(footerNew(nMsg, trailing: 40))")
check("B honest baseline: with no trailing rows old was O(n) redundant scans; new is one visit",
      footerOld(nMsg, trailing: 0) > footerNew(nMsg, trailing: 0),
      "old=\(footerOld(nMsg, trailing: 0)) new=\(footerNew(nMsg, trailing: 0))")

// C: pre-fix — every user row linearly searches all messages by id.
func seedOld(_ n: Int) -> Int {
    var units = 0
    for i in 0..<n where i % 2 == 0 {                 // user rows
        var j = 0
        while j < n { units += 1; if j == i { break }; j += 1 }
    }
    return units
}
func seedNew(_ n: Int) -> Int { n }                   // one dictionary build
check("C seed pre-fix is quadratic, post-fix is linear",
      seedOld(nMsg) > 10 * seedNew(nMsg),
      "old=\(seedOld(nMsg)) new=\(seedNew(nMsg))")

print("R197ChatPerformanceTests: \(checks) checks, failures=\(failures)")
print("quantified: tool-preview block visits \(totalBlocks)×\(passCount)=\(beforeVisits) → \(memoCounter.visits) (\(Int(speedup))× fewer)")
print("quantified: footer extra scan visits \(footerOld(nMsg, trailing: 40)) → \(footerNew(nMsg, trailing: 40)) (40 trailing rows); seed scan units \(seedOld(nMsg)) → \(seedNew(nMsg))")
exit(failures == 0 ? 0 : 1)
