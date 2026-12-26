//
//  ToolLiveSheet.swift
//  MinisApp
//
//  Expandable live tool preview — the floating toolbar above the input
//  bar plus the full-screen sheet that shows tool arguments, streaming
//  shell output, file edits/writes, browser snapshots, memory edits and
//  image tools with full scrubbing and zoom. Extracted from
//  AIChatView.swift so the chat view can focus on message layout.
//

import Combine
import SwiftUI
import UIKit
import WebKit

/// Detects http(s) URLs in a line of shell output and returns an
/// AttributedString with each URL marked as a `.link` plus single
/// underline. Tapping one routes through the SwiftUI `\.openURL`
/// environment — callers override that to present MinisLinkPreviewView.
///
/// Uses NSDataDetector (the same engine UITextView uses for its built-in
/// link detection) so it handles URLs with or without surrounding
/// punctuation, trailing commas, etc.
private let _shellURLDetector: NSDataDetector? = {
    try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue)
}()

/// Maximum characters allowed on a single rendered line. CoreText's glyph
/// fallback loop is super-linear in line length, so one pathological line
/// (e.g. `cat`-ing a minified file or a binary) can hang the main thread
/// long enough to trip the 10s scene-update watchdog (0x8BADF00D).
private let _maxRenderedLineLength = 2000

/// Strips ANSI CSI/OSC escape sequences and replaces control characters
/// (except `\n` and `\t`) with U+FFFD. Also hard-wraps any line longer
/// than `_maxRenderedLineLength` so per-line layout stays bounded.
///
/// Shell tool output can legitimately contain ANSI color codes, NUL bytes,
/// partial UTF-8 and absurdly long single lines — feeding that directly
/// into `Text` / `NSAttributedString` can hang CoreText for many seconds.
fileprivate func sanitizeForDisplay(_ text: String) -> String {
    guard !text.isEmpty else { return text }

    var out = String()
    out.reserveCapacity(text.count)
    var i = text.unicodeScalars.startIndex
    let end = text.unicodeScalars.endIndex
    let scalars = text.unicodeScalars

    while i < end {
        let s = scalars[i]
        let v = s.value

        // ANSI escape: ESC (0x1B) followed by either '[' (CSI) or ']' (OSC)
        // or a single-char sequence. Swallow the whole thing.
        if v == 0x1B {
            let next = scalars.index(after: i)
            if next < end {
                let n = scalars[next].value
                if n == 0x5B { // '[' — CSI: ESC [ ... final-byte (0x40..0x7E)
                    var j = scalars.index(after: next)
                    while j < end {
                        let c = scalars[j].value
                        j = scalars.index(after: j)
                        if c >= 0x40 && c <= 0x7E { break }
                    }
                    i = j
                    continue
                } else if n == 0x5D { // ']' — OSC: ESC ] ... BEL or ESC \
                    var j = scalars.index(after: next)
                    while j < end {
                        let c = scalars[j].value
                        if c == 0x07 { // BEL
                            j = scalars.index(after: j)
                            break
                        }
                        if c == 0x1B { // ESC — check for ST (ESC \)
                            let k = scalars.index(after: j)
                            if k < end && scalars[k].value == 0x5C {
                                j = scalars.index(after: k)
                                break
                            }
                        }
                        j = scalars.index(after: j)
                    }
                    i = j
                    continue
                } else {
                    // Two-char escape (e.g. ESC M, ESC =) — drop both.
                    i = scalars.index(after: next)
                    continue
                }
            }
            // Lone trailing ESC — drop.
            i = next
            continue
        }

        // Keep \n (0x0A) and \t (0x09); drop/replace other C0 and DEL.
        if (v < 0x20 && v != 0x0A && v != 0x09) || v == 0x7F {
            // Silently drop \r to avoid double line breaks from CRLF.
            if v != 0x0D {
                out.unicodeScalars.append(Unicode.Scalar(0xFFFD)!)
            }
            i = scalars.index(after: i)
            continue
        }

        // C1 control block (0x80..0x9F) — rare but CoreText fallback-heavy.
        if v >= 0x80 && v <= 0x9F {
            out.unicodeScalars.append(Unicode.Scalar(0xFFFD)!)
            i = scalars.index(after: i)
            continue
        }

        out.unicodeScalars.append(s)
        i = scalars.index(after: i)
    }

    // Hard-wrap any line longer than the cap. We measure in UTF-16 code
    // units (what CoreText ultimately consumes) to stay cheap and safe
    // against grapheme-cluster walks on huge strings.
    var needsWrap = false
    var run = 0
    for u in out.utf16 {
        if u == 0x0A {
            run = 0
        } else {
            run += 1
            if run > _maxRenderedLineLength { needsWrap = true; break }
        }
    }
    guard needsWrap else { return out }

    var wrapped = String()
    wrapped.reserveCapacity(out.count)
    for line in out.split(separator: "\n", omittingEmptySubsequences: false) {
        if line.utf16.count <= _maxRenderedLineLength {
            wrapped.append(contentsOf: line)
        } else {
            // Break on grapheme boundaries so we don't split a cluster.
            var col = 0
            for ch in line {
                let w = ch.utf16.count
                if col + w > _maxRenderedLineLength {
                    wrapped.append("\n")
                    col = 0
                }
                wrapped.append(ch)
                col += w
            }
        }
        wrapped.append("\n")
    }
    if !out.hasSuffix("\n") { wrapped.removeLast() }
    return wrapped
}

/// Shell output line with http(s) URLs picked out.
///
/// [ios14] `AttributedString` is iOS 15, so this returns a `Text` built from
/// runs instead. `Text` cannot carry a `.link` run before iOS 15, so URLs stay
/// underlined and tinted but are no longer tappable, and the
/// `openURL`/`environment` handling in this file is simply never triggered from
/// here. Everything else — the http(s)-only filter that stops NSDataDetector
/// from linking path fragments such as "/Users/…/github.com/OpenMinis/…", the
/// duplicate-URL handling and the ordering — is unchanged.
fileprivate func attributedShellLine(_ text: String) -> Text {
    let text = sanitizeForDisplay(text)
    guard !text.isEmpty else { return Text(verbatim: text) }
    guard let detector = _shellURLDetector else { return Text(verbatim: text) }
    let ns = text as NSString
    let matches = detector.matches(in: text, range: NSRange(location: 0, length: ns.length))
    guard !matches.isEmpty else { return Text(verbatim: text) }

    var result = Text(verbatim: "")
    var cursor = 0
    for m in matches {
        guard let url = m.url,
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else { continue }
        let matched = ns.substring(with: m.range)
        let lower = matched.lowercased()
        guard lower.hasPrefix("http://") || lower.hasPrefix("https://") else { continue }
        guard m.range.location >= cursor else { continue }
        let prefix = ns.substring(with: NSRange(location: cursor, length: m.range.location - cursor))
        if !prefix.isEmpty { result = result + Text(verbatim: prefix) }
        result = result + Text(verbatim: matched).foregroundColor(Color.compatCyan).underline()
        cursor = m.range.location + m.range.length
    }
    if cursor < ns.length {
        result = result + Text(verbatim: ns.substring(from: cursor))
    }
    return result
}

/// [T-ios-tool-sheet-watchdog] Shared tuning for lazily-revealed tool output.
/// One source of truth for the sheet's own textContent window and the
/// LazyRevealChunks component below — the two must agree on chunk size.
fileprivate enum LazyRenderTuning {
    /// Lines per chunk — must match chunkedLines' default.
    static let chunkLines = 40
    /// Initial reveal: ~200 lines = 5 chunks.
    static let initialChunks = 5
    /// Each subsequent batch: 200 more lines = 5 chunks.
    static let batchChunks = 5
    /// Byte cap for the initial reveal — clamps the initial chunk count so a
    /// few very long lines (< 200 lines but > 10KB) still load incrementally.
    static let initialByteCap = 10 * 1024

    /// Initial number of chunks to reveal: min(initialChunks, count), further
    /// clamped so the revealed text stays under `initialByteCap`.
    static func initialRevealCount(_ chunks: [(id: Int, text: String)]) -> Int {
        guard !chunks.isEmpty else { return 0 }
        var count = 0
        var bytes = 0
        for chunk in chunks.prefix(initialChunks) {
            bytes += chunk.text.utf8.count
            count += 1
            if bytes >= initialByteCap { break }
        }
        return max(1, count)
    }
}

/// [T-ios-tool-sheet-watchdog] Self-contained lazily-revealed chunk list with
/// a "Load more / Load all" footer.
///
/// Several render paths in this sheet (generic text snapshot, browser result
/// with and without screenshot, file/memory editor cards, JS script card,
/// diff halves) used to hand the COMPLETE tool output to Text in one pass. A
/// ~50KB mixed-script result then spends >10s inside CoreText glyph encoding
/// and per-run font fallback on the main thread, and FrontBoard kills the app
/// with 0x8BADF00D — five such .ips were captured on 2026-08-30 alone. The
/// textContent path already had a reveal window (`revealedChunkCount`) but
/// none of its siblings did. This view packages the same window so every path
/// can share it; reveal state lives here, so several cards inside one sheet
/// never fight over a single counter.
///
/// `resetKey` must change when the displayed block changes (pass `block.id`)
/// so next/prev navigation re-collapses to the initial window.
private struct LazyRevealChunks<ChunkView: View>: View {
    let chunks: [(id: Int, text: String)]
    let resetKey: UUID
    @ViewBuilder let chunkView: (String) -> ChunkView

    @State private var revealed: Int = 0
    @State private var revealedFor: UUID?

    var body: some View {
        Group {
            ForEach(Array(chunks.prefix(max(revealed, 1))), id: \.id) { chunk in
                chunkView(chunk.text)
            }
            if revealed < chunks.count {
                footer
            }
        }
        .onAppear { resetIfNeeded() }
        .onChange(of: resetKey) { _ in resetIfNeeded() }
    }

    private func resetIfNeeded() {
        guard revealedFor != resetKey else { return }
        revealedFor = resetKey
        revealed = LazyRenderTuning.initialRevealCount(chunks)
    }

    private var footer: some View {
        let remaining = chunks.count - revealed
        let nextBatch = min(LazyRenderTuning.batchChunks, remaining)
        return HStack(spacing: 16) {
            Button {
                revealed = min(revealed + LazyRenderTuning.batchChunks, chunks.count)
            } label: {
                Label("Load more (\(nextBatch * LazyRenderTuning.chunkLines) lines)", systemImage: CompatSymbol.resolve("chevron.down"))
                    .font(.system(size: 13, weight: .medium))
            }
            Button {
                revealed = chunks.count
            } label: {
                Text(AppLocalized("Load all"))
                    .font(.system(size: 13, weight: .medium))
            }
        }
        .padding(.vertical, 12)
        .frame(maxWidth: .infinity)
        // Auto-load when the footer scrolls into view so the user can just
        // keep scrolling to reveal more without tapping.
        .onAppear {
            revealed = min(revealed + LazyRenderTuning.batchChunks, chunks.count)
        }
    }
}

/// The floating toolbar: collapsed shows thumbnail + status bar + snapshot chips, expanded opens a full-screen live sheet.
struct FloatingToolBar: View {
    let toolBlocks: [AssistantBlock]
    var toolSnapshots: [ToolSnapshotItem] = []
    var browserPool: BrowserTabPool?
    var onBrowserTakeover: (() -> Void)?
    var onTakeoverDone: (() -> Void)?
    @State private var selectedIdx: Int? = nil
    /// [T-agent-follow-change] Which sub agent the bar is following, and when
    /// it was last allowed to change.
    ///
    /// Sub agents run their own tool loops in parallel, and each step of each
    /// loop is a candidate to show. Following every one of them made the bar
    /// flick between three agents several times a second — unreadable, and
    /// nothing stayed up long enough to read. So a switch BETWEEN agents is
    /// rate-limited: once the bar moves to an agent it stays for
    /// `agentFollowWindow`, and whatever changed most recently when that
    /// window closes is what it moves to next. Updates from the agent it is
    /// already showing pass through immediately — that is the same agent's
    /// preview refreshing, not a switch.
    @State private var followedAgentId: UUID?
    @State private var followedAt: Date = .distantPast
    @State private var lastAgentActivity: [UUID: String] = [:]
    /// The most recent agent the window turned away, applied once it closes.
    @State private var pendingAgentId: UUID?
    private static let agentFollowWindow: TimeInterval = 5
    /// [T-agent-follow-expiry] How long the bar stays on a sub agent after its
    /// last activity before falling back to the newest tool.
    ///
    /// Following an agent is meant to show what it is doing NOW. Once it stops
    /// producing activity — because it finished, or because it is between
    /// turns — holding the bar there strands the preview on a task that is
    /// over while newer tools run underneath it. One minute is the cap on how
    /// long any single sub agent may hold the bar: long enough to read what it
    /// was doing, bounded so a quiet agent cannot own the preview.
    /// No timer backs this. The expiry is a comparison against `now` inside
    /// `displayedIdx`, so it cannot double-schedule, cannot leak, and has
    /// nothing to cancel — the state it reads (`followedAt`) has exactly one
    /// writer. The one edge it does have is the clock: `now` only advances
    /// while some agent runs (the TimelineView in `body`), so if the LAST
    /// agent finishes inside the window, the tick stops and the comparison
    /// freezes. `Self.isActive` in the same condition covers that — a
    /// finished agent fails the running check regardless of the clock, so the
    /// bar still falls through on the next repaint.
    private static let agentFocusExpiry: TimeInterval = 60

    /// [T-agent-manual-hold] When the user last picked a tool with the arrows.
    /// A manual choice suppresses auto-follow for `manualHoldSeconds` so the
    /// bar stops sliding out from under someone who is reading it; after that
    /// the automatic rule takes over again.
    @State private var selectedAt: Date = .distantPast
    private static let manualHoldSeconds: TimeInterval = 60
    @State private var expanded = false
    /// [T-agent-thumbnail-accent] The sub agent's currently running tool, when
    /// its tile was tapped. Presented as its own sheet so the child's block and
    /// browser pool are what the sheet sees.
    @State private var childToolTarget: ChildToolTarget?
    /// [T-agent-inner-tool-front] Observed so the bar redraws the moment a sub
    /// agent moves to a different tool.
    ///
    /// `sessionToolInfo` is @Published and updated by the child's own loop, so
    /// the preview follows the child's work by event rather than by polling —
    /// no timer, and no lag between the child switching tools and the tile
    /// showing it. (The 1 Hz TimelineView below stays: the 5-second hold rule
    /// is driven by elapsed time, which no event announces.)
    @ObservedObject private var activity = SessionActivityTracker.shared
    @AppStorage("toolPreviewEnabled") private var toolPreviewEnabled: Bool = true
    // [T-p2-agent-in-toolbar] A tool that just finished stays on top for a
    // few seconds so its result is seen, then the bar falls back to the
    // background agent block that is still running (kept `.running` by
    // HelperRunner's mirror), showing the user that work continues.
    //
    // Stateless on purpose: this view does not observe every block, so an
    // `onChange` keyed on block statuses missed the transition (device run
    // 19:56). The hold is derived from the finished block's own start time
    // + duration against a clock that ticks only while an agent is running.
    /// The clock the hold rule reads. Fed by a TimelineView while an agent
    /// runs (see `body`); a plain `Date()` otherwise. It used to be @State
    /// driven by a Timer publisher, but that publisher is a stored property
    /// recreated on every parent rebuild, so its ticks never reached the
    /// on-screen instance (device run 20:02: the log said held=1, the bar
    /// showed the agent).
    var now = Date()
    private static let holdSeconds: TimeInterval = 5

    private static func isActive(_ b: AssistantBlock) -> Bool {
        if case .streaming = b.toolStatus { return true }
        if case .running = b.toolStatus { return true }
        return false
    }

    /// [T-toolbar-published-read-uaf] Plain-value snapshot of the block fields
    /// this bar's layout math needs.
    ///
    /// Reading a `@Published` property goes through `Published.access`, which
    /// messages the ENCLOSING ObservableObject to register the dependency —
    /// `objc_msgSend` on `objectWillChange`. `AssistantBlock` is a `final
    /// class`, so when the agent loop drops a block (blocks are removed and
    /// reassigned in ~100 places across AIChatViewModel, none of them actor
    /// isolated) that publisher can be gone while this body is mid-evaluation,
    /// and the message lands on a freed object — the crash was inside
    /// `Published.access` → `objc_msgSend` → `objc_class::isInitialized`, with
    /// a garbage isa, reached from `runningAgentIdx`.
    ///
    /// Reading each field ONCE into a struct, before any of the index math
    /// runs, means the derivation below touches no publisher at all. It also
    /// makes the math consistent: it previously re-read `kind`/`toolStatus`
    /// several times per body pass and could see them change mid-computation.
    private struct BlockFacts {
        let id: UUID
        let isAgent: Bool
        let isActive: Bool
        let toolStartTime: Date?
        let toolDuration: TimeInterval?
        let helperChildSessionId: String?
    }

    /// Snapshot taken once per body evaluation. Cheap — a handful of scalar
    /// reads per block, no allocation beyond the array itself.
    private var blockFacts: [BlockFacts] {
        toolBlocks.map { b in
            let kind = b.kind
            let status = b.toolStatus
            let isActive: Bool = {
                if case .streaming = status { return true }
                if case .running = status { return true }
                return false
            }()
            var isAgent = false
            if case .delegateTool = kind { isAgent = true }
            return BlockFacts(
                id: b.id,
                isAgent: isAgent,
                isActive: isActive,
                toolStartTime: b.toolStartTime,
                toolDuration: b.toolDuration,
                helperChildSessionId: b.helperChildSessionId
            )
        }
    }

    /// Index of the last agent block that is still running, if any.
    private var runningAgentIdx: Int? { runningAgentIdx(in: blockFacts) }

    /// [T-composer-typing-lag] `facts:` variants let one body pass share a
    /// single snapshot. Each `blockFacts` walks every tool block of the session
    /// and reads several `@Published` fields; the bar used to take 3–5 such
    /// snapshots per render, and it re-renders with its parent on every
    /// keystroke (iOS 16 trace: FloatingToolBar 6.8% of the main thread while
    /// typing, `Published.subscript.getter` 5.1%).
    private func runningAgentIdx(in facts: [BlockFacts]) -> Int? {
        facts.lastIndex { $0.isAgent && $0.isActive }
    }

    /// The most recently finished non-agent tool whose completion is less
    /// than `holdSeconds` old — only meaningful while an agent still runs.
    private func recentlyFinishedIdx(in facts: [BlockFacts]) -> Int? {
        guard facts.contains(where: { $0.isAgent && $0.isActive }) else { return nil }
        return facts.indices.last { i in
            let b = facts[i]
            guard !b.isActive, let start = b.toolStartTime, let dur = b.toolDuration else { return false }
            return now.timeIntervalSince(start.addingTimeInterval(dur)) < Self.holdSeconds
        }
    }

    private var displayedIdx: Int { displayedIdx(in: blockFacts) }

    private func displayedIdx(in facts: [BlockFacts]) -> Int {
        // [T-agent-manual-hold] A manual pick wins outright, but only for a
        // minute. Previously it won forever: once the user touched an arrow
        // the bar never auto-followed again for the life of the view, which
        // silently disabled the whole live preview. Expiring it keeps both
        // halves — read in peace now, live updates later.
        if let idx = selectedIdx, idx < toolBlocks.count,
           now.timeIntervalSince(selectedAt) < Self.manualHoldSeconds {
            return idx
        }
        // [T-agent-inner-tool-front] Live work a level down outranks the
        // 5-second hold. That hold exists so a tool THIS conversation just
        // finished is seen before a background agent takes the bar back
        // (8f09afa45); it was never meant to sit on top of an agent that is
        // mid-tool right now — and because it only skips `isActive` blocks, a
        // just-finished AGENT triggered it too and hid a sibling doing real
        // work. Ordering it after this rule keeps both behaviours.
        //
        // [T-agent-follow-change] Whichever sub agent just changed activity is
        // what the bar shows. Resolved from the block id each time rather than
        // held as an index, so a delegation arriving mid-run cannot re-point
        // the bar at someone else.
        //
        // [T-agent-follow-release] …but only while that agent is still running.
        // `followedAgentId` was previously honoured for as long as the block
        // existed, and nothing ever cleared it, so the FIRST agent the bar
        // followed held the bar for the life of the view: a finished agent
        // outranked a tool running right now, and the three fallbacks below
        // became unreachable. Reported as a failed agent ("no deliverable")
        // sitting on the bar for minutes while the pager counted up around it —
        // the count grows because new tool blocks keep being appended to the
        // session while this pointer stays frozen on the dead one.
        //
        // The staleness check belongs HERE rather than only in the 1 Hz tick:
        // that tick runs only while some agent is running, so when the LAST
        // agent finishes it stops firing — which is exactly the reported case.
        // `tickFollow` still drops the id so the state does not linger, but
        // this guard is what makes the bar correct the moment it repaints.
        // [T-agent-follow-expiry] Two conditions now, not one: the followed
        // agent must still be running AND have moved within the last 15s.
        // "Still running" alone was not enough — an agent that is alive but
        // idle (between turns, or waiting on a long tool) kept the bar on a
        // preview that had stopped changing, which is the same stranding the
        // running-check was added to fix, one state further along.
        // [T-toolbar-published-read-uaf] Same snapshot as above — no
        // `@Published` reads inside the index math.
        if let followed = followedAgentId,
           let idx = facts.firstIndex(where: { $0.id == followed }),
           facts[idx].isActive,
           now.timeIntervalSince(followedAt) < Self.agentFocusExpiry {
            return idx
        }
        if let held = recentlyFinishedIdx(in: facts) { return held }
        if let activeIdx = facts.lastIndex(where: { $0.isActive }) { return activeIdx }
        // [T-agent-follow-expiry] Nothing running: the NEWEST block wins.
        //
        // This used to land on the last SUB AGENT instead, so that reopening a
        // chat with three finished agents did not point at a plain tool nobody
        // was looking at. But it also meant that when a fan-out ended, the bar
        // stayed on the last agent for good — the reported "preview and index
        // stuck on the final sub agent after the task finished". The newest
        // block is the honest answer to "what happened last" in both cases,
        // and after a fan-out the agents ARE the newest blocks, so the reason
        // the old rule existed is satisfied without pinning.
        return toolBlocks.count - 1
    }

    private var displayedIsAgent: Bool {
        guard let block = displayedBlock else { return false }
        if case .delegateTool = block.kind { return true }
        return false
    }

    /// [T-toolbar-published-read-uaf] Optional, and bounds-checked.
    ///
    /// `displayedIdx` ends with `toolBlocks.count - 1`, which is **-1** for an
    /// empty array — an out-of-bounds trap. The bar is only built when
    /// `allToolBlocks` is non-empty, but that check happens in the parent's
    /// body, one SwiftUI evaluation earlier: the agent loop can clear the
    /// blocks in between (`messages[i].blocks = …` / `removeAll` run from many
    /// non-isolated sites), and a `selectedIdx` captured before a truncation is
    /// stale in the same way.
    private var displayedBlock: AssistantBlock? {
        let idx = displayedIdx
        guard toolBlocks.indices.contains(idx) else { return nil }
        return toolBlocks[idx]
    }

    private static let thumbnailWidth: CGFloat = 100

    /// The snapshot corresponding to the currently displayed tool block, matched by ID.
    private var displayedSnapshot: ToolSnapshotItem? {
        guard let blockId = displayedBlock?.toolUseId else { return nil }
        return toolSnapshots.first(where: { $0.id == blockId })
    }

    /// [T-agent-follow-change] Each sub agent's current activity, keyed by its
    /// block id. Per-agent rather than one combined string, so the handler can
    /// tell WHICH agent moved — a combined one only says that something did.
    private var agentActivity: [UUID: String] {
        var out: [UUID: String] = [:]
        // [T-toolbar-published-read-uaf] Snapshot, not live `@Published` reads.
        for b in blockFacts {
            guard b.isAgent, let child = b.helperChildSessionId,
                  let info = activity.sessionToolInfo[child] else { continue }
            out[b.id] = "\(info.toolName):\(info.toolStatus)"
        }
        return out
    }

    /// Flattened for `onChange`, which needs an Equatable value.
    private var agentActivityStamp: String {
        agentActivity.map { "\($0.key):\($0.value)" }.sorted().joined(separator: "|")
    }

    /// [T-agent-follow-change] Point the bar at whichever sub agent just moved,
    /// subject to the 5-second window. Called on every activity change.
    private func followLatestAgent() {
        let current = agentActivity
        var moved: [UUID] = []
        for (id, act) in current where lastAgentActivity[id] != act {
            moved.append(id)
            lastAgentActivity[id] = act
        }
        guard let latest = moved.last else { return }
        // The agent already on the bar refreshing itself is not a switch — it
        // is that agent's own preview updating, which the tile does anyway.
        if latest == followedAgentId { return }
        let waited = Date().timeIntervalSince(followedAt)
        guard followedAgentId == nil || waited >= Self.agentFollowWindow else {
            // Held back. Remember it and re-check when the window closes: a
            // busy agent may not produce another event for a while, and
            // without this the bar could sit on a stale agent long after the
            // window expired.
            pendingAgentId = latest
            return
        }
        // [T-agent-follow-flash] A switch has to be worth a second of the
        // user's attention. Two sub agents of the same fan-out routinely carry
        // the SAME title — the model names them after the shared job, and the
        // bar shows that title — so moving between them repainted an
        // identical-looking bar every few seconds: on screen a one-second
        // flash with nothing to read, and no way to tell it apart from a
        // rendering glitch. Measured: two children alternating produced three
        // "switches" in six seconds, all rendering the same string.
        //
        // Compare what the user will actually SEE, not the identity behind it.
        // Same title means stay put; the tile keeps live-updating either way,
        // so nothing is lost by not moving the pointer.
        let currentTitle = followedAgentId.flatMap { id in
            toolBlocks.first { $0.id == id }?.toolSummary
        }
        let nextTitle = toolBlocks.first { $0.id == latest }?.toolSummary
        if let currentTitle, let nextTitle, currentTitle == nextTitle { return }
        followedAgentId = latest
        followedAt = Date()
        pendingAgentId = nil
    }

    /// [T-agent-follow-change] One second of follow bookkeeping: pick up any
    /// activity change since the last tick, then release a deferred switch
    /// whose window has closed. Ordered this way so a change arriving during
    /// the window is recorded before the release reads `pendingAgentId`.
    private func tickFollow() {
        dropStaleFollow()
        followLatestAgent()
        releaseDeferredFollow()
    }

    /// [T-agent-follow-release] Forget an agent that has stopped running (or
    /// whose block is gone), so the bar is free to follow someone else.
    ///
    /// Without this the id survives as `@State` for the life of the view and
    /// keeps winning in `displayedIdx`. Also clears a deferred switch that has
    /// gone stale while it waited out the window — releasing it later would
    /// point the bar at an agent that finished in the meantime.
    private func dropStaleFollow() {
        let stillRunning: (UUID) -> Bool = { id in
            guard let idx = toolBlocks.firstIndex(where: { $0.id == id }) else { return false }
            return Self.isActive(toolBlocks[idx])
        }
        if let followed = followedAgentId, !stillRunning(followed) {
            followedAgentId = nil
        }
        if let pending = pendingAgentId, !stillRunning(pending) {
            pendingAgentId = nil
        }
    }

    /// Release a switch the window deferred.
    private func releaseDeferredFollow() {
        guard let pending = pendingAgentId,
              Date().timeIntervalSince(followedAt) >= Self.agentFollowWindow else { return }
        let currentTitle = followedAgentId.flatMap { id in
            toolBlocks.first { $0.id == id }?.toolSummary
        }
        let nextTitle = toolBlocks.first { $0.id == pending }?.toolSummary
        // Same rule as the immediate path: a deferred switch that would look
        // identical is not worth taking when the window finally opens.
        if let currentTitle, let nextTitle, currentTitle == nextTitle {
            pendingAgentId = nil
            return
        }
        followedAgentId = pending
        followedAt = Date()
        pendingAgentId = nil
    }

    var body: some View {
        let facts = blockFacts
        Group {
            if runningAgentIdx(in: facts) != nil {
                // 1 Hz re-evaluation while any agent runs. This tick is also
                // what drives the follow decision — see below. Each tick takes
                // a fresh snapshot: block states move between ticks.
                Compat14TimelineView(.periodic(from: Date(), by: 1)) { ctx in
                    collapsedBar(now: ctx.date)
                        .onChange(of: ctx.date) { _ in tickFollow() }
                }
            } else {
                collapsedBar(now: Date(), facts: facts)
            }
        }
        // [T-agent-follow-change] The follow decision is driven by the 1 Hz
        // tick above, NOT by `onChange(of: agentActivityStamp)`.
        //
        // `onChange` compares its value only when the body it is attached to
        // is re-evaluated. This view observes the tracker, but the part of the
        // body that reads `sessionToolInfo` sits inside the TimelineView
        // closure, so SwiftUI had no reason to re-evaluate the OUTER body when
        // a child changed tools — and the comparison never happened. On device
        // that showed up starkly: two agents produced ~20 activity changes over
        // 92 seconds and `[follow]` fired exactly once. Meanwhile the tile kept
        // redrawing (it reads the tracker directly), so the preview text moved
        // while the choice of agent stood still — "the preview I just switched
        // to gets overwritten by another agent's summary".
        //
        // The tick already runs exactly when it matters (only while an agent is
        // running) and is immune to how SwiftUI schedules re-evaluation, so a
        // change can be missed for at most one second.
        .onAppear { lastAgentActivity = agentActivity }
        .sheet(isPresented: $expanded) {
            // [T-agent-tool-sheet-unified] An agent block is a tool like any
            // other: the same ToolLiveSheet (HelperDetailCard inside), which
            // links on to the full-screen transcript page.
            ToolLiveSheet(
                toolBlocks: toolBlocks,
                initialIdx: displayedIdx,
                toolSnapshots: toolSnapshots,
                browserPool: browserPool,
                onBrowserTakeover: onBrowserTakeover,
                onTakeoverDone: onTakeoverDone
            )
        }
        .sheet(item: $childToolTarget) { target in
            // The sub agent shares the parent's browser pool by design, so the
            // live page and its takeover control work unchanged here.
            ToolLiveSheet(
                toolBlocks: [target.block],
                initialIdx: 0,
                toolSnapshots: toolSnapshots,
                browserPool: browserPool,
                onBrowserTakeover: onBrowserTakeover,
                onTakeoverDone: onTakeoverDone
            )
            .environment(\.chatSessionId, target.sessionId)
        }
    }

    /// [T-agent-thumbnail-accent] A tile showing a tool the SUB AGENT is
    /// running opens that tool's live sheet — the child's browser page with its
    /// takeover control — instead of the parent's tool sheet.
    ///
    /// The tile is already displaying the child's work, so opening the parent's
    /// sheet showed a different tool than the one just tapped. The child's
    /// blocks live in its own view model, which is why this reaches through
    /// ViewModelCache rather than using `toolBlocks`.
    private func openTool(_ block: AssistantBlock) {
        guard case .delegateTool = block.kind else {
            withAnimation { expanded = true }
            return
        }
        let log = AppLogger(category: "ToolLiveSheet")
        guard let childId = block.helperChildSessionId else {
            log.info("[agent-tap] no childId — opening the agent sheet")
            withAnimation { expanded = true }
            return
        }
        guard let childVM = ViewModelCache.shared.get(for: childId) else {
            log.info("[agent-tap] child \(childId.prefix(8)) has no live VM — opening the agent sheet")
            withAnimation { expanded = true }
            return
        }
        guard let live = liveChildToolBlock(childSessionId: childId) else {
            // Between tools, starting up, or finished: the agent's own sheet is
            // the right destination then — there is no tool to show.
            log.info("[agent-tap] child \(childId.prefix(8)) has no running tool — opening the agent sheet")
            withAnimation { expanded = true }
            return
        }
        log.info("[agent-tap] child \(childId.prefix(8)) running a tool — opening its live view")
        childToolTarget = ChildToolTarget(sessionId: childId, block: live.block)
    }

}

/// [T-agent-inner-tool-front] The tool block a sub agent is executing right
/// now, or nil when it is between tools / starting / finished.
///
/// Scans newest-first: `.reversed()` on `messages` alone still walks each
/// message's blocks forward, which would return the FIRST active block of the
/// newest message rather than the one the agent is on now.
@MainActor
func liveChildToolBlock(childSessionId: String?) -> (block: AssistantBlock, snapshot: ToolSnapshotItem?)? {
    guard let childSessionId, let vm = ViewModelCache.shared.get(for: childSessionId) else { return nil }
    for msg in vm.messages.reversed() {
        for b in msg.blocks.reversed() where b.toolStatus != nil {
            switch b.toolStatus {
            case .streaming, .running:
                // The child's own snapshots — the parent's array is keyed by
                // the parent's tool ids and would never match.
                return (b, vm.toolSnapshots.first { $0.id == b.toolUseId })
            default: continue
            }
        }
    }
    return nil
}

extension FloatingToolBar {
    /// The collapsed bar, evaluated against an explicit clock.
    ///
    /// [T-toolbar-collapsed-bounds] Bounds-checked like `displayedBlock`: the
    /// parent only builds the bar for a non-empty list, but that check is one
    /// SwiftUI evaluation earlier, and the agent loop can clear the blocks in
    /// between. An out-of-range index renders nothing instead of trapping.
    fileprivate func collapsedBar(now: Date) -> some View {
        collapsedBar(now: now, facts: blockFacts)
    }

    private func collapsedBar(now: Date, facts: [BlockFacts]) -> some View {
        var copy = self
        copy.now = now
        let idx = copy.displayedIdx(in: facts)
        return Group {
            if copy.toolBlocks.indices.contains(idx) {
                collapsedBarContent(block: copy.toolBlocks[idx], idx: idx)
            }
        }
    }

    private func collapsedBarContent(block: AssistantBlock, idx: Int) -> some View {
        // Resolve once here, not on every streamed output update that redraws
        // the observed ToolStatusBar. A disabled preview skips the lookup.
        let snapshot = toolPreviewEnabled ? toolSnapshots.first(where: { $0.id == block.toolUseId }) : nil
        return ToolStatusBar(
            block: block,
            toolBlocks: toolBlocks,
            displayedIdx: idx,
            expanded: $expanded,
            selectedIdx: $selectedIdx,
            selectedAt: $selectedAt,
            previewEnabled: toolPreviewEnabled,
            previewInset: Self.thumbnailWidth + 18
        ) {
            AnyView(
                ToolPreviewThumbnail(
                    block: block,
                    snapshot: snapshot,
                    browserPool: browserPool,
                    onTap: { openTool(block) }
                )
                // [T-tool-preview-longpress-close] Long-press offers to turn the
                // preview off. Mounted here, not inside ToolPreviewThumbnail,
                // because that view renders itself again for a sub agent's
                // inner tool and the menus would nest.
                .compatContextMenuPreviewShape(RoundedRectangle(cornerRadius: 8))
                .contextMenu {
                    CompatRoleButton(.destructive) {
                        Self.closeToolPreview()
                    } label: {
                        Label(LKey("Close Preview Window"), systemImage: CompatSymbol.resolve("eye.slash"))
                    }
                }
                .offset(x: 10)
            )
        }
        .animation(.easeInOut(duration: 0.15), value: idx)
    }

    /// Turns the preview off and says where to turn it back on. Static and
    /// writing UserDefaults directly, so the menu action captures no view
    /// (see [T-ios-crash-objectdestroy-composer-uaf]); every
    /// `@AppStorage("toolPreviewEnabled")` reader refreshes from the store.
    /// Menu toggle for the status bar's long-press. Read when the menu opens,
    /// so the checkmark always matches the setting; turning it off goes
    /// through `closeToolPreview()` for the same where-to-re-enable toast.
    static var toolPreviewBinding: Binding<Bool> {
        Binding(
            get: { (UserDefaults.standard.object(forKey: "toolPreviewEnabled") as? Bool) ?? true },
            set: { on in
                if on { UserDefaults.standard.set(true, forKey: "toolPreviewEnabled") } else { closeToolPreview() }
            })
    }

    /// [T-tool-bar-close] The bar above the composer, on/off
    /// (Appearance > Tool Status Bar > Show Status Bar). Default on.
    nonisolated static let toolBarKey = "toolStatusBarEnabled"

    static func closeToolBar() {
        UserDefaults.standard.set(false, forKey: toolBarKey)
        MinisToast.show(AppLocalized("Status bar closed. You can turn it back on in Settings > Appearance."),
                        duration: 3.2, systemImage: CompatSymbol.resolve("xmark.rectangle"))
    }

    static func closeToolPreview() {
        UserDefaults.standard.set(false, forKey: "toolPreviewEnabled")
        MinisToast.show(AppLocalized("Preview window closed. You can turn it back on in Settings > Appearance."),
                        duration: 3.2, systemImage: CompatSymbol.resolve("eye.slash"))
    }
}

/// Tappable URL capsule that copies to clipboard and shows a brief "Copied" tooltip.
private struct CopyableURLCapsule: View {
    let url: String
    @State private var showCopied = false

    var body: some View {
        Text(showCopied ? "Copied!" : url)
            .font(.system(size: 12, weight: showCopied ? .semibold : .regular))
            .foregroundColor(showCopied ? Color.white : Color(white: 0.35))
            .lineLimit(1)
            .truncationMode(.middle)
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(showCopied ? Color.green : Color(white: 0.85))
            .clipShape(Capsule())
            .animation(.easeInOut(duration: 0.2), value: showCopied)
            .onTapGesture {
                UIPasteboard.general.string = url
                showCopied = true
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                    showCopied = false
                }
            }
    }
}

/// Full-screen live sheet — layout with a nav bar, live content, and bottom status/navigation.
struct ToolLiveSheet: View {
    let toolBlocks: [AssistantBlock]
    @State var currentIdx: Int
    var toolSnapshots: [ToolSnapshotItem] = []
    var browserPool: BrowserTabPool?
    var onBrowserTakeover: (() -> Void)?
    var onTakeoverDone: (() -> Void)?
    @Environment(\.presentationMode) private var presentationMode
    @Environment(\.chatSessionId) private var sessionId

    /// [T-helper-retry-affordance] True for an agent block whose run this sheet
    /// can resume: interrupted (the app lost it), failed, timed out or
    /// cancelled.
    ///
    /// It used to be interrupted-only, on the reasoning that a finished or
    /// cancelled run "ended by decision". A cancellation is a decision the user
    /// can revisit, and a failure or a timeout is precisely what a retry is
    /// for — and the card in the transcript already offers the button for
    /// those states, so the sheet has to agree with it
    /// (`HelperBlockInfo.canRetryManually` is the single list).
    private func canRetryAgent(_ b: AssistantBlock) -> Bool {
        guard case .delegateTool = b.kind else { return false }
        let hasChild = b.helperChildSessionId != nil
            || (AIChatViewModel.parseDelegateResult(b.content)?["child_session_id"] is String)
        return HelperBlockInfo.canRetryManually(HelperBlockInfo.parse(b), hasChildSession: hasChild)
    }

    /// [T-sub-agents-resume] Resume the run behind an agent block — the same
    /// call the card's refresh makes, so the two surfaces cannot diverge.
    private func resumeAgent(from b: AssistantBlock) {
        let childId = b.helperChildSessionId
            ?? (AIChatViewModel.parseDelegateResult(b.content)?["child_session_id"] as? String)
        guard let childId, let sid = sessionId,
              let parent = ViewModelCache.shared.get(for: sid) else { return }
        AppLogger(category: "ToolLiveSheet").info("[agent] resume/retry tapped child=\(childId.prefix(8))")
        presentationMode.wrappedValue.dismiss()
        Task { @MainActor in
            if let why = await parent.resumeInterruptedHelper(childSessionId: childId) {
                AppLogger(category: "ToolLiveSheet").warning("[agent] resume refused — \(why)")
            }
        }
    }

    @State private var browserSnapshot: UIImage?
    /// [R19.5] Async-decoded images for the full tool sheet: the block's
    /// `imageFilePath` and the current image snapshot's mediaRef.
    @State private var toolImage: UIImage?
    @State private var snapshotImage: UIImage?
    /// [R19.6 P6] Cache-only small bitmaps shown immediately (before the
    /// full-resolution async load lands) so an uncached open is never a blank
    /// frame: cached preview first, otherwise the existing fast text card.
    @State private var toolPreviewImage: UIImage?
    @State private var snapshotPreviewImage: UIImage?
    /// Bumped on `ThumbnailCache.didChangeNotification` so the image load tasks
    /// re-run and replace a stale displayed bitmap.
    @State private var imageCacheTick = 0
    @State private var snapshotTimer: Timer?
    @State private var showTerminal = false
    /// [T-rerun-append-only] Failed-step retry asks first, then appends a fresh
    /// AI turn; it never rewinds or deletes the existing transcript.
    @State private var showRetryConfirmation = false

    @State private var navCopyDone = false
    /// Incremented when the current block publishes changes, forcing SwiftUI to re-render.
    @State private var blockUpdateTick = 0
    /// Unified secondary-sheet state. A single `.sheet(item:)` routes both the
    /// browser takeover and the tapped-URL link preview through one modifier,
    /// sidestepping SwiftUI's "only one .sheet per view" limitation when
    /// ToolLiveSheet is itself hosted inside a sheet.
    @State private var activeSheet: ActiveSecondarySheet?
    /// The sheet that was last presented through `activeSheet`, remembered so
    /// `onDismiss` (which runs after `activeSheet` is already nil) can tell
    /// which one closed. [T-agent-transcript-halfsheet]
    @State private var lastPresentedSheet: ActiveSecondarySheet?

    /// Describes which secondary sheet is currently presented on top of
    /// ToolLiveSheet. Cases are mutually exclusive by construction — each is
    /// opened by a different, single tap.
    enum ActiveSecondarySheet: Identifiable {
        case takeoverBrowser
        case linkPreview(URL)
        /// [T-agent-transcript-halfsheet] The agent's live conversation,
        /// stacked on top of this tool sheet so closing it comes back here.
        case agentTranscript(HelperSheetTarget)

        var id: String {
            switch self {
            case .takeoverBrowser: return "takeoverBrowser"
            case .linkPreview(let url): return "linkPreview:\(url.absoluteString)"
            case .agentTranscript(let t): return "agentTranscript:\(t.id)"
            }
        }
    }
    @StateObject private var resourceMonitor = SystemResourceMonitor()

    /// [T-ios-tool-result-lazy-render] Number of 40-line chunks currently
    /// revealed in the non-live (detail) text view. Large tool results
    /// (e.g. a big memory_get / file read) used to render every chunk eagerly
    /// inside a plain VStack+ForEach — a ScrollView does NOT virtualize a
    /// VStack, so all N Text views laid out at once and the sheet janked on
    /// open. We now reveal an initial batch (~200 lines / 10KB, whichever is
    /// fewer) and append `lazyRenderBatchChunks` more each time the user
    /// reaches the bottom or taps "Load more". Reset to the initial batch
    /// whenever the displayed block changes. Live streaming output is
    /// unaffected (it already caps via liveChunkedLines).
    @State private var revealedChunkCount: Int = 0
    /// The block id `revealedChunkCount` was last initialized for, so switching
    /// blocks (next/prev tool) re-collapses to the initial batch.
    @State private var revealedForBlockId: UUID?

    /// Aliases into the shared tuning (see LazyRenderTuning) so the sheet's
    /// own textContent window and LazyRevealChunks can never drift apart.
    private static let lazyRenderChunkLines = LazyRenderTuning.chunkLines
    private static let lazyRenderInitialChunks = LazyRenderTuning.initialChunks
    private static let lazyRenderBatchChunks = LazyRenderTuning.batchChunks
    private static let lazyRenderInitialByteCap = LazyRenderTuning.initialByteCap

    init(toolBlocks: [AssistantBlock], initialIdx: Int, toolSnapshots: [ToolSnapshotItem] = [], browserPool: BrowserTabPool?,
         onBrowserTakeover: (() -> Void)? = nil, onTakeoverDone: (() -> Void)? = nil) {
        self.toolBlocks = toolBlocks
        self._currentIdx = State(initialValue: initialIdx)
        self.toolSnapshots = toolSnapshots
        self.browserPool = browserPool
        self.onBrowserTakeover = onBrowserTakeover
        self.onTakeoverDone = onTakeoverDone
    }

    /// Get snapshot for the current block (matched by toolUseId).
    ///
    /// [T-ios-toollivesheet-newest-snapshot] `last`, not `first`: the array can
    /// hold several snapshots for one tool_use id (a re-run, or a tool that
    /// snapshots more than once), and they are appended in order. Taking the
    /// first handed back the OLDEST — so when a tool finished and the view
    /// switched from live output to the snapshot, the content could visibly
    /// revert to an earlier run.
    private var currentSnapshot: ToolSnapshotItem? {
        guard let blockId = block.toolUseId else { return nil }
        return toolSnapshots.last(where: { $0.id == blockId })
    }

    private var block: AssistantBlock {
        let idx = min(currentIdx, toolBlocks.count - 1)
        guard idx >= 0 else { return AssistantBlock(kind: .text, content: "") }
        return toolBlocks[idx]
    }

    private var isLive: Bool {
        guard !toolBlocks.isEmpty else { return false }
        if case .streaming = block.toolStatus { return true }
        if case .running = block.toolStatus { return true }
        return false
    }

    /// [T-step-timestamp v2 aa8b1128] Human-readable elapsed-or-final
    /// duration for the current block. Pulls block.toolDuration when the
    /// tool has finished (set in runStreamProcessing on tool result),
    /// otherwise computes live elapsed from `started`. Format matches
    /// the cross-platform contract:
    ///   < 60s        → "3s"
    ///   60-3600s     → "2m30s"
    ///   ≥ 3600s      → "1h12m"
    /// While still running the live value is suffixed "…".
    private func durationLabel(started: Date) -> String {
        let secs: TimeInterval
        let stillRunning: Bool
        if let dur = block.toolDuration {
            secs = dur
            stillRunning = false
        } else {
            secs = max(0, Date().timeIntervalSince(started))
            stillRunning = isLive
        }
        return MinisStepTimestampFormatter.duration(seconds: secs, stillRunning: stillRunning)
    }

    var body: some View {
        VStack(spacing: 0) {
            // Top nav bar
            sheetNavBar

            Divider().foregroundColor(Color(white: 0.2))

            // Content area — `blockUpdateTick` dependency ensures live refresh
            let _ = blockUpdateTick
            liveContent
                .frame(maxWidth: .infinity, maxHeight: .infinity)

            // Bottom bar: tool info + navigation
            bottomBar
        }
        // On iPad `.sheet` is presented as a form sheet that sizes itself to
        // the content's ideal size. The inner VStack has no intrinsic height
        // (liveContent uses `maxHeight: .infinity`), so without an explicit
        // size the form sheet clamps to a default and clips the nav / bottom
        // bars. Pin the body to the full form sheet bounds so SwiftUI can
        // distribute space between the fixed chrome and the flexible content.
        // On iPhone `.infinity` just fills the sheet detent as before.
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(ComputerViewStyle.current == .cards
                    ? Color(UIColor.systemBackground) : Color(UIColor.systemGroupedBackground))
        .onAppear {
            startBrowserTimer()
            if isLive && isCurrentShell { resourceMonitor.start() }
            MinisOpenURLBroker.shared.toolSheetVisible = true
        }
        .onDisappear {
            stopBrowserTimer()
            resourceMonitor.stop()
            MinisOpenURLBroker.shared.toolSheetVisible = false
        }
        // Auto-present an in-app browser preview when a shell tool emits an
        // OSC MinisOpenURL marker while this sheet is visible.
        //
        // Only intercepts http/https/about: URLs — `minis://` chat-resource
        // previews (images, markdown, QuickLook, ...) are left for
        // AIChatView to handle since this sheet cannot host file previews.
        //
        // `.dropFirst()` skips the current value that `@Published` delivers
        // to new subscribers on first attach — without it, opening the
        // sheet after a previous OSC capture would immediately re-present
        // a stale URL.
        .onReceive(MinisOpenURLBroker.shared.$pendingURL.dropFirst().compactMap { $0 }) { url in
            guard MinisOpenURLBroker.isWebScheme(url.scheme) else { return }
            activeSheet = .linkPreview(url)
            MinisOpenURLBroker.shared.consume()
        }
        .onChange(of: isLive) { live in
            if live && isCurrentShell { resourceMonitor.start() } else { resourceMonitor.stop() }
        }
        .onReceive(block.objectWillChange) { _ in
            blockUpdateTick += 1
        }
        .compatDragIndicator(.hidden)
        .compatAlert(
            AppLocalized("Retry this step?"),
            isPresented: $showRetryConfirmation,
            message: AppLocalized("Ask the assistant to retry only this failed step using the failure reason. All earlier steps and history stay intact.")) {

            CompatAlertAction(AppLocalized("Cancel"), role: .cancel) {

            }
            CompatAlertAction(AppLocalized("Retry")) {
                retryFailedTool()
            }
        }
        // Tapping a URL in shell output (underlined via attributedShellLine)
        // routes through `activeSheet` so it shares one `.sheet(item:)`
        // modifier with the browser takeover below.
        .compatOpenURL(CompatOpenURLAction { url in
            if let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" {
                activeSheet = .linkPreview(url)
                return .handled
            }
            return .systemAction
        })
        // Unified secondary-sheet presentation. SwiftUI only reliably presents
        // one `.sheet` per view, and ToolLiveSheet is itself hosted inside a
        // sheet — so we collapse the browser takeover and the URL preview
        // into a single `.sheet(item:)` driven by `activeSheet`. The two
        // cases are mutually exclusive by construction (takeover = button tap,
        // link preview = URL tap).
        .sheet(item: $activeSheet, onDismiss: {
            // [T-agent-transcript-halfsheet] `onTakeoverDone` resumes a paused
            // browser-takeover continuation in the agent loop. It must not fire
            // when the agent transcript closes — nothing was taken over, and
            // resuming would release a continuation that belongs to a real
            // takeover. The link preview keeps its existing behaviour.
            let closed = lastPresentedSheet
            lastPresentedSheet = nil
            if case .agentTranscript = closed { return }
            onTakeoverDone?()
        }) { sheet in
            switch sheet {
            case .takeoverBrowser:
                if let pool = browserPool {
                    BrowserSheetView(pool: pool, isAgentBusy: false)
                }
            case .linkPreview(let url):
                MinisLinkPreviewView(url: url, browserPool: browserPool)
            case .agentTranscript(let target):
                HelperTranscriptPage(target: target)
                    .helperTranscriptSheetStyle()
            }
        }
        .onChange(of: activeSheet?.id) { _ in
            if let s = activeSheet { lastPresentedSheet = s }
            // [T-agent-transcript-diag] Pairs with HelperTranscriptPage's
            // appear/load lines: a field report of "tapped, screen dimmed,
            // nothing appeared" needs to show which step never happened.
            AppLogger(category: "ToolLiveSheet").info("[agent] nested sheet → \(activeSheet.map { String(describing: $0).prefix(40) } ?? "none")")
        }
        // [R19.5] Tool/read_image/snapshot images load asynchronously through
        // ThumbnailCache instead of synchronous UIImage(contentsOfFile:) in body.
        .compatTask(id: toolImageLoadKey) {
            await loadToolImagesIfNeeded()
        }
        .onReceive(NotificationCenter.default.publisher(for: ThumbnailCache.didChangeNotification)) { _ in
            imageCacheTick &+= 1
        }
    }

    /// Identity of the images this sheet currently shows.
    private var toolImageLoadKey: String {
        let path = block.imageFilePath ?? ""
        let snapshotRef = currentSnapshot?.snapshot.mediaRef?.relativePath ?? ""
        return "\(block.id.uuidString)|\(path)|\(snapshotRef)|\(imageCacheTick)"
    }

    /// [R19.5] Decode the block screenshot / current snapshot image off-main
    /// through ThumbnailCache (full resolution for the detail view, coalesced
    /// and under the `.fileDecode` lease).
    @MainActor
    private func loadToolImagesIfNeeded() async {
        let toolURL: URL? = block.imageFilePath.flatMap { path -> URL? in
            path.isEmpty ? nil : URL(fileURLWithPath: path)
        }
        let snapshotURL: URL? = {
            guard let snap = currentSnapshot, case .image = snap.snapshot.type,
                  let ref = snap.snapshot.mediaRef else { return nil }
            return snap.mediaResolver(ref)
        }()
        // [R19.6 P6] Synchronous cache-only lookup: an already-decoded small
        // bitmap is shown at once while the full-resolution decode is queued.
        // A miss leaves the fast text card in place (no synchronous decode).
        toolPreviewImage = toolURL.flatMap { cachedSharedThumbnail(for: $0) }
        snapshotPreviewImage = snapshotURL.flatMap { cachedSharedThumbnail(for: $0) }
        toolImage = nil
        snapshotImage = nil
        if let toolURL {
            let image = await loadSharedFullImage(for: toolURL)
            guard !Task.isCancelled else { return }
            toolImage = image
            if image != nil { toolPreviewImage = nil }
        }
        if let snapshotURL {
            let image = await loadSharedFullImage(for: snapshotURL)
            guard !Task.isCancelled else { return }
            snapshotImage = image
            if image != nil { snapshotPreviewImage = nil }
        }
    }

    private var isCurrentShell: Bool {
        if case .shellTool = block.kind { return true }
        return false
    }

    // MARK: - Retry a failed call [T-tool-failure-surface]

    /// The block on screen failed and can be run again.
    ///
    /// Agents and questions are excluded on purpose: an agent block has the
    /// child-session resume next door in the same bar, and a question was
    /// answered rather than executed, so there is nothing to re-run.
    private var canRetryFailedTool: Bool {
        guard case .failed = block.toolStatus else { return false }
        // Match the inline capsule: do not offer a destructive rewind while
        // another agent-loop turn is still active.
        let isProcessing = sessionId.flatMap { ViewModelCache.shared.get(for: $0)?.isProcessing } ?? false
        guard !isProcessing else { return false }
        switch block.kind {
        case .delegateTool, .userAskTool, .text, .thinking, .info:
            return false
        default:
            return block.toolUseId?.isEmpty == false
        }
    }

    /// The same route the capsule's refresh and the long-press "Re-run From
    /// Here" use: the sheet closes, and the agent loop re-runs from this call,
    /// keeping everything before it and dropping what came after. One retry
    /// mechanism for the whole app — `retryFromToolBlock` also refuses while a
    /// turn is in flight, so a press during a stream cannot corrupt it.
    private func retryFailedTool() {
        guard canRetryFailedTool, let sid = sessionId,
              let vm = ViewModelCache.shared.get(for: sid) else { return }
        // [T-rerun-append-only] The presenter's block is the real transcript
        // block. The view model appends a user retry turn and keeps every
        // existing block/message/history row.
        if case .rejected = vm.retryFailedToolStepAppended(blockId: block.id) { return }
        presentationMode.wrappedValue.dismiss()
    }

    // MARK: - Top nav bar: X + title + device icon

    private var sheetNavBar: some View {
        VStack(spacing: 0) {
            HStack {
                Button { presentationMode.wrappedValue.dismiss() } label: {
                    Image(systemName: CompatSymbol.resolve("xmark"))
                        .font(.system(size: ComputerViewStyle.current == .cards ? 17 : 14,
                                      weight: ComputerViewStyle.current == .cards ? .medium : .semibold))
                        .foregroundColor(ChatColors.primaryText)
                        .frame(width: ComputerViewStyle.current == .cards ? 44 : 32,
                               height: ComputerViewStyle.current == .cards ? 44 : 32)
                        .background(Circle().fill(ComputerViewStyle.current == .cards
                                                  ? Color(UIColor.secondarySystemBackground) : ChatColors.secondaryBg))
                        .overlay(Circle().stroke(Color(UIColor.separator).opacity(ComputerViewStyle.current == .cards ? 0.4 : 0), lineWidth: 0.5))
                }
                .buttonStyle(.plain)

                Spacer()

                // [T-step-timestamp v3 aa8b1128] Sheet nav bar reverted to a
                // single-line title. The HH:mm:ss · duration line was moved
                // out to the step pill's trailing column (under the
                // elapsed-duration "5s" text) so it lives next to where the
                // user is already scanning timing info.
                Text(AppLocalized("Minis Computer"))
                    .font(.system(size: ComputerViewStyle.current == .cards ? 18 : 15, weight: .semibold))

                Spacer()

                // [T-tool-failure-surface] Retry, next to the title of the
                // sheet that shows the failure: this is where the full error
                // is on screen, so it is where "do it again" belongs. Before
                // it, the sheet was a dead end — read why the call broke, then
                // close it and go hunt for the capsule.
                if canRetryFailedTool {
                    Button { showRetryConfirmation = true } label: {
                        Image(systemName: CompatSymbol.resolve("arrow.clockwise"))
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundColor(.red)
                            .frame(width: 32, height: 32)
                            .background(ChatColors.secondaryBg)
                            .clipShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(LKey("Retry this step"))
                    .accessibilityIdentifier("toolSheetRetryButton")
                }

                if isLive, onBrowserTakeover != nil, case .browserTool = block.kind {
                    Button {
                        onBrowserTakeover?()
                        activeSheet = .takeoverBrowser
                    } label: {
                        ZStack {
                            Image(systemName: CompatSymbol.resolve("hand.point.up.left"))
                                .font(.system(size: 13, weight: .semibold))
                                .offset(x: -2, y: -1)
                            Image(systemName: CompatSymbol.resolve("globe"))
                                .font(.system(size: 8, weight: .bold))
                                .offset(x: 5, y: 5)
                        }
                        .foregroundColor(ChatColors.primaryText)
                        .frame(width: 32, height: 32)
                        .background(ChatColors.secondaryBg)
                        .clipShape(Circle())
                    }
                } else if case .browserTool = block.kind, browserPool != nil {
                    Button { activeSheet = .takeoverBrowser } label: {
                        toolIcon
                            .font(.system(size: 14))
                            .foregroundColor(ChatColors.primaryText)
                            .frame(width: 32, height: 32)
                            .background(ChatColors.secondaryBg)
                            .clipShape(Circle())
                    }
                } else if case .fileWriteTool = block.kind {
                    Button {
                        let text = block.streamingFileContent
                            ?? extractWriteContent()
                            ?? block.content
                        UIPasteboard.general.string = text
                        navCopyDone = true
                        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { navCopyDone = false }
                    } label: {
                        Image(systemName: CompatSymbol.resolve(navCopyDone ? "checkmark" : "doc.on.doc"))
                            .font(.system(size: 14))
                            .foregroundColor(navCopyDone ? Color.green : ChatColors.primaryText)
                            .frame(width: 32, height: 32)
                            .background(ChatColors.secondaryBg)
                            .clipShape(Circle())
                    }
                } else if case .fileReadTool = block.kind {
                    Button {
                        UIPasteboard.general.string = block.content
                        navCopyDone = true
                        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { navCopyDone = false }
                    } label: {
                        Image(systemName: CompatSymbol.resolve(navCopyDone ? "checkmark" : "doc.on.doc"))
                            .font(.system(size: 14))
                            .foregroundColor(navCopyDone ? Color.green : ChatColors.primaryText)
                            .frame(width: 32, height: 32)
                            .background(ChatColors.secondaryBg)
                            .clipShape(Circle())
                    }
                } else if case .fileEditTool = block.kind {
                    Button {
                        let editStrings = extractEditStrings()
                        let text = editStrings.map { "OLD:\n\($0.oldString)\n\nNEW:\n\($0.newString)" } ?? block.content
                        UIPasteboard.general.string = text
                        navCopyDone = true
                        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { navCopyDone = false }
                    } label: {
                        Image(systemName: CompatSymbol.resolve(navCopyDone ? "checkmark" : "doc.on.doc"))
                            .font(.system(size: 14))
                            .foregroundColor(navCopyDone ? Color.green : ChatColors.primaryText)
                            .frame(width: 32, height: 32)
                            .background(ChatColors.secondaryBg)
                            .clipShape(Circle())
                    }
                } else if case .readImageTool = block.kind {
                    Button {
                        if let img = toolImage ?? snapshotImage ?? toolPreviewImage ?? snapshotPreviewImage {
                            UIPasteboard.general.image = img
                        }
                        navCopyDone = true
                        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { navCopyDone = false }
                    } label: {
                        Image(systemName: CompatSymbol.resolve(navCopyDone ? "checkmark" : "doc.on.doc"))
                            .font(.system(size: 14))
                            .foregroundColor(navCopyDone ? Color.green : ChatColors.primaryText)
                            .frame(width: 32, height: 32)
                            .background(ChatColors.secondaryBg)
                            .clipShape(Circle())
                    }
                } else if case .memoryTool = block.kind {
                    Button {
                        let text = memoryWriteContentFromArgs() ?? block.content
                        UIPasteboard.general.string = text
                        navCopyDone = true
                        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { navCopyDone = false }
                    } label: {
                        Image(systemName: CompatSymbol.resolve(navCopyDone ? "checkmark" : "doc.on.doc"))
                            .font(.system(size: 14))
                            .foregroundColor(navCopyDone ? Color.green : ChatColors.primaryText)
                            .frame(width: 32, height: 32)
                            .background(ChatColors.secondaryBg)
                            .clipShape(Circle())
                    }
                } else if case .delegateTool = block.kind {
                    // [T-helper-retry-affordance] Offered for every state the
                    // transcript card's own refresh covers, so the two surfaces
                    // cannot disagree about whether a run can come back.
                    if canRetryAgent(block) {
                        Button { resumeAgent(from: block) } label: {
                            Image(systemName: CompatSymbol.resolve("arrow.clockwise"))
                                .font(.system(size: 14, weight: .semibold))
                                .foregroundColor(HelperAccent.color)
                                .frame(width: 32, height: 32)
                                .background(ChatColors.secondaryBg)
                                .clipShape(Circle())
                        }
                        .accessibilityLabel(Text(AppLocalized("Resume sub agent", comment: "VoiceOver label for the button that restarts an interrupted or failed sub agent")))
                    }
                    // [T-agent-detail-buttons] An agent block has no shell
                    // command to prefill; its top-right action is the child's
                    // live conversation, behind a chat-bubble glyph.
                    Button {
                        // [T-subagent-link-survives-reload] Last resort: the live
                        // job that this block started, by tool_use id.
                        let childId = block.helperChildSessionId
                            ?? (AIChatViewModel.parseDelegateResult(block.content)?["child_session_id"] as? String)
                            ?? block.toolUseId.flatMap { AgentJobRegistry.shared.childSessionId(forToolUseId: $0) }
                        AppLogger(category: "ToolLiveSheet").info("[agent] transcript button tapped child=\(childId?.prefix(8) ?? "nil") linked=\(block.helperChildSessionId != nil) tool=\(block.toolUseId?.prefix(12) ?? "nil")")
                        guard let childId else {
                            AppLogger(category: "ToolLiveSheet").warning("[agent] transcript button: no child session for tool=\(block.toolUseId?.prefix(12) ?? "nil") — nothing to open")
                            return
                        }
                        // [T-agent-transcript-halfsheet] Stack the transcript ON
                        // TOP of this tool sheet, so closing it returns here.
                        //
                        // This used to dismiss this sheet and have the chat page
                        // present a full-screen cover, which is exactly what
                        // users hit: going "back" landed on the chat, not on the
                        // tool sheet they had opened it from.
                        //
                        // The earlier nested attempt failed because the cover was
                        // attached to a view inside the per-block content, which
                        // is torn down whenever a running agent's block
                        // re-renders. `activeSheet` is ToolLiveSheet's own
                        // root-level @State and its `.sheet(item:)` sits on the
                        // root of the body, so a block re-render cannot reach it.
                        let title = block.toolSummary ?? block.toolDescription
                        activeSheet = .agentTranscript(HelperSheetTarget(id: childId, title: title))
                    } label: {
                        Image(systemName: CompatSymbol.resolve("text.bubble"))
                            .font(.system(size: 14))
                            .foregroundColor(ChatColors.primaryText)
                            .frame(width: 32, height: 32)
                            .background(ChatColors.secondaryBg)
                            .clipShape(Circle())
                    }
                    .accessibilityLabel(LKey("Open live agent conversation"))
                    .accessibilityIdentifier("agentTranscriptButton")
                } else {
                    Button { showTerminal = true } label: {
                        toolIcon
                            .font(.system(size: 14))
                            .foregroundColor(ChatColors.primaryText)
                            .frame(width: 32, height: 32)
                            .background(ChatColors.secondaryBg)
                            .clipShape(Circle())
                    }
                }
            }

        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(Color(UIColor.systemBackground))
        .fullScreenCover(isPresented: $showTerminal) {
            CompatNavigationStack {
                // Pre-fill the shell command the tool is currently running,
                // WITHOUT a trailing newline — the user can review/edit and
                // press Enter themselves (intentional, not auto-run).
                ISHTerminalView(
                    sessionId: sessionId,
                    showCloseButton: true,
                    initCommand: terminalPrefillCommand
                )
            }
        }
    }

    /// Command to pre-fill in the terminal when the top-right terminal button
    /// is tapped. Only shell_execute tools carry a runnable command; all other
    /// tool kinds fall through to no pre-fill so the terminal just opens on a
    /// fresh prompt.
    private var terminalPrefillCommand: String? {
        if case .shellTool(let cmd) = block.kind, !cmd.isEmpty {
            return cmd
        }
        return nil
    }

    /// Tool name + truncated parameters for the nav bar subtitle.
    private var navToolDetail: String {
        switch block.kind {
        case .text, .thinking:
            return ""
        case .shellTool(let cmd):
            return "shell_execute(\(truncateParam(cmd)))"
        case .fileReadTool(let path):
            return "file_read(\(truncateParam(path)))"
        case .fileWriteTool(let path):
            return "file_write(\(truncateParam(path)))"
        case .fileEditTool(let path):
            return "file_edit(\(truncateParam(path)))"
        case .browserTool(let action):
            return "browser_use(\(truncateParam(action)))"
        case .readImageTool(let path):
            return "read_image(\(truncateParam(path)))"
        case .memoryTool(let action):
            return "\(truncateParam(action))"
        case .userAskTool:
            return "user_ask"
        case .delegateTool(let title):
            return "delegate_task(\(truncateParam(title)))"
        case .info:
            return ""
        }
    }

    private func truncateParam(_ s: String) -> String {
        s.count > 100 ? String(s.prefix(100)) + "..." : s
    }

    @ViewBuilder
    private var toolIcon: some View {
        switch block.kind {
        case .shellTool: Image(systemName: CompatSymbol.resolve("terminal"))
        case .fileReadTool: Image(systemName: CompatSymbol.resolve("doc.text"))
        case .fileWriteTool: Image(systemName: CompatSymbol.resolve("doc.text.fill"))
        case .fileEditTool: Image(systemName: CompatSymbol.resolve("square.and.pencil"))
        case .browserTool: Image(systemName: CompatSymbol.resolve("globe"))
        case .readImageTool: Image(systemName: CompatSymbol.resolve("photo"))
        case .memoryTool: Image(systemName: CompatSymbol.resolve("brain.head.profile"))
        case .delegateTool: Image(systemName: CompatSymbol.resolve(HelperAccent.icon))
        case .userAskTool: Image(systemName: CompatSymbol.resolve("questionmark.bubble"))
        case .info: Image(systemName: CompatSymbol.resolve("arrow.triangle.2.circlepath"))
        case .text: Image(systemName: CompatSymbol.resolve("text.alignleft"))
        case .thinking: Image("ThinkingIcon")
        }
    }

    // MARK: - Live content area

    @ViewBuilder
    private var liveContent: some View {
        if case .userAskTool = block.kind {
            // [T-user-ask-thumbnail] The same digest as the tile, never the
            // raw stream placeholder or the result JSON.
            UserAskSummaryView(block: block, compact: false)
        } else if isLive {
            // Currently executing — show live content
            switch block.kind {
            case .browserTool: browserContent
            case .fileWriteTool:
                let liveText = block.streamingFileContent.flatMap { $0.isEmpty ? nil : $0 } ?? block.content
                fileEditorContent(liveText, isStreaming: true)
            case .fileEditTool:
                fileDiffContent(isStreaming: true)
            case .fileReadTool: fileEditorContent(block.content)
            case .readImageTool:
                // [T-readimage-fail-visible] Same card as the completed view,
                // so "reading…" and a failure reason sit in a framed card.
                if let img = toolImage ?? snapshotImage ?? toolPreviewImage ?? snapshotPreviewImage {
                    browserResultContent(image: img, text: block.content)
                } else {
                    readImageResultContent(block.content)
                }
            case .memoryTool:
                let content = memoryWriteContentFromArgs() ?? block.content
                memoryEditorContent(content, action: memoryActionName(), isStreaming: true)
            case .delegateTool:
                HelperDetailCard(block: block)
            default: textContent
            }
        } else if case .delegateTool = block.kind {
            // A helper's persisted snapshot is the result JSON — never show it raw.
            HelperDetailCard(block: block)
        } else if let output = failedToolOutput {
            // Failure output must win over a file/screenshot snapshot. Showing
            // the current file (or only a six-line diff footer) hid the error
            // the user came here to read. This existing card reveals all text
            // lazily, including the error/output fields of structured results.
            snapshotTextContent(output)
        } else if case .shellTool(let cmd) = block.kind,
                  cmd == "web_search",
                  let sources = WebSearchSources.parse(block.content) {
            webSearchSourcesContent(sources)
        } else if let snap = currentSnapshot {
            // Completed with a persisted snapshot — render it
            snapshotContent(snap)
        } else {
            // Fallback to block content
            switch block.kind {
            case .browserTool:
                if let img = toolImage ?? snapshotImage ?? toolPreviewImage ?? snapshotPreviewImage {
                    browserResultContent(image: img, text: block.content)
                } else {
                    browserTextResultContent(block.content)
                }
            case .readImageTool:
                if let img = toolImage ?? snapshotImage ?? toolPreviewImage ?? snapshotPreviewImage {
                    browserResultContent(image: img, text: block.content)
                } else {
                    readImageResultContent(block.content)
                }
            case .fileEditTool:
                fileDiffContent()
            case .fileWriteTool(let path), .fileReadTool(let path):
                // Try reading actual file content from disk
                let hostURL = RootfsManager.shared.dataPath.appendingPathComponent(String(path.dropFirst()))
                let diskContent = (try? String(contentsOf: hostURL, encoding: .utf8)) ?? ""
                if !diskContent.isEmpty {
                    fileEditorContent(diskContent, toolResult: block.content)
                } else {
                    fileEditorContent(block.content)
                }
            case .memoryTool:
                let content = memoryWriteContentFromArgs() ?? block.content
                memoryEditorContent(content, action: memoryActionName(), resultText: block.content)
            case .delegateTool:
                HelperDetailCard(block: block)
            default:
                textContent
            }
        }
    }

    /// Preserve both diagnostics when the status carries a different error
    /// than the tool result. Empty-output failures must not open a blank sheet.
    private var failedToolOutput: String? {
        guard case .failed(let message) = block.toolStatus else { return nil }
        let diagnostic = message.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !block.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return diagnostic.isEmpty ? AppLocalized("Tool Failed") : message
        }
        // Some tools persist an envelope instead of plain text. Prefer the
        // model-visible error/output fields, not the JSON wrapper itself.
        if block.content.utf8.count <= 65_536,
           let data = block.content.data(using: .utf8),
           let result = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
            let error = result["error"] as? String
                ?? ((result["error"] as? [String: Any])?["message"] as? String)
            let output = result["output"] as? String
            let fields = [error, output].compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
            if !fields.isEmpty {
                var combined = fields.joined(separator: "\n\n")
                if !diagnostic.isEmpty, !combined.contains(diagnostic) {
                    combined = message + "\n\n" + combined
                }
                return combined
            }
        }
        if !diagnostic.isEmpty, !block.content.contains(diagnostic) {
            return message + "\n\n" + block.content
        }
        return block.content
    }

    /// Render a persisted snapshot (image or text).
    @ViewBuilder
    private func snapshotContent(_ item: ToolSnapshotItem) -> some View {
        switch item.snapshot.type {
        case .image:
            if item.snapshot.mediaRef != nil {
                if let img = snapshotImage ?? toolImage ?? snapshotPreviewImage ?? toolPreviewImage {
                    browserResultContent(image: img, text: block.content)
                } else {
                    textContent
                }
            } else {
                textContent
            }
        case .text:
            if case .fileWriteTool = block.kind, let text = item.snapshot.text, !text.isEmpty {
                fileEditorContent(text, toolResult: block.content)
            } else if case .fileEditTool = block.kind {
                fileDiffContent()
            } else if case .fileReadTool = block.kind, let text = item.snapshot.text, !text.isEmpty {
                fileEditorContent(text)
            } else if case .memoryTool = block.kind {
                let content = memoryWriteContentFromArgs() ?? item.snapshot.text ?? block.content
                memoryEditorContent(content, action: memoryActionName(), resultText: block.content)
            } else if case .browserTool = block.kind, let text = item.snapshot.text, !text.isEmpty {
                browserTextResultContent(text)
            } else if case .readImageTool = block.kind {
                readImageResultContent(item.snapshot.text.flatMap { $0.isEmpty ? nil : $0 } ?? block.content)
            } else if let text = item.snapshot.text, !text.isEmpty {
                snapshotTextContent(text)
            } else {
                textContent
            }
        }
    }

    /// Combined browser result: action capsules + screenshot image + result text card.
    private func browserResultContent(image: UIImage, text: String) -> some View {
        let action: String = {
            if case .browserTool(let a) = block.kind { return a }
            return ""
        }()
        let url: String = resolvedBrowserURL
        let script: String? = browserScriptFromArgs()

        return ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                // Action + URL capsules
                if !action.isEmpty || !url.isEmpty {
                    HStack(spacing: 8) {
                        if !action.isEmpty {
                            Text(action)
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundColor(.white)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 5)
                                .background(Color.blue)
                                .clipShape(Capsule())
                        }
                        if !url.isEmpty {
                            CopyableURLCapsule(url: url)
                        }
                    }
                    .padding(.horizontal, 12)
                    .padding(.top, 12)
                }

                // JS script card for execute_js
                if let script {
                    jsScriptCard(script)
                }

                // Screenshot — shadowed card matching read_image style.
                // Use .scaledToFit + frame(maxWidth:.infinity) so the image
                // shrinks to the container width regardless of its intrinsic
                // pixel size; previously a GeometryReader-based explicit
                // .frame(width:height:) sometimes ended up applying a
                // proposed-size that was larger than the visible viewport,
                // leaving the right edge clipped.
                Image(uiImage: image)
                    .resizable()
                    .scaledToFit()
                    .frame(maxWidth: .infinity)
                    .clipShape(RoundedRectangle(cornerRadius: 10))
                    .overlay(RoundedRectangle(cornerRadius: 10)
                        .stroke(Color(UIColor.separator).opacity(0.5), lineWidth: 0.5))
                    .shadow(color: .black.opacity(0.18), radius: 8, x: 0, y: 3)
                    .contextMenu {
                        Button { UIPasteboard.general.image = image } label: {
                            Label(LKey("Copy Image"), systemImage: CompatSymbol.resolve("doc.on.doc"))
                        }
                    }
                    .padding(.horizontal, 12)
                    .padding(.top, action.isEmpty && url.isEmpty ? 12 : 0)

                    // Result text — file editor style card
                    if !text.isEmpty {
                        VStack(spacing: 0) {
                            // Title bar
                            HStack(spacing: 6) {
                                Image(systemName: CompatSymbol.resolve("globe"))
                                    .font(.system(size: 12))
                                    .foregroundColor(Color(UIColor.secondaryLabel))
                                Text(AppLocalized("Result"))
                                    .font(.system(size: 13, weight: .medium))
                                    .foregroundColor(Color(UIColor.label))
                                    .lineLimit(1)
                            }
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 10)
                            .background(Color(UIColor { $0.userInterfaceStyle == .dark ? UIColor(white: 0.13, alpha: 1) : UIColor(white: 0.92, alpha: 1) }))

                            Divider()

                            // Result content — chunked + windowed, and now
                            // sanitized: this path used to feed raw text
                            // (ANSI codes, unbounded line length) straight
                            // into CoreText.
                            VStack(alignment: .leading, spacing: 0) {
                                LazyRevealChunks(chunks: Self.chunkedLines(text), resetKey: block.id) { t in
                                    Text(t)
                                        .font(.system(size: 13, design: .monospaced))
                                        .foregroundColor(Color(UIColor.label))
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                        .padding(.horizontal, 14)
                                }
                            }
                            .compatTextSelection(.enabled)
                            .padding(.vertical, 14)
                        }
                        .background(Color(UIColor { $0.userInterfaceStyle == .dark ? UIColor(white: 0.10, alpha: 1) : UIColor(white: 0.94, alpha: 1) }))
                        .clipShape(RoundedRectangle(cornerRadius: 10))
                        .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color(UIColor { $0.userInterfaceStyle == .dark ? UIColor(white: 0.25, alpha: 1) : UIColor(white: 0.82, alpha: 1) }), lineWidth: 0.5))
                        .padding(.horizontal, 12)
                    }
            }
            .padding(.bottom, 16)
        }
    }

    /// Browser text-only result: action + URL capsules + file-editor-style result card.
    private func browserTextResultContent(_ text: String) -> some View {
        let action: String = {
            if case .browserTool(let a) = block.kind { return a }
            return ""
        }()
        let url: String = resolvedBrowserURL
        let script: String? = browserScriptFromArgs()

        return ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                // Action + URL capsules
                if !action.isEmpty || !url.isEmpty {
                    HStack(spacing: 8) {
                        if !action.isEmpty {
                            Text(action)
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundColor(.white)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 5)
                                .background(Color.blue)
                                .clipShape(Capsule())
                        }
                        if !url.isEmpty {
                            CopyableURLCapsule(url: url)
                        }
                    }
                    .padding(.horizontal, 12)
                    .padding(.top, 12)
                }

                // JS script card for execute_js
                if let script {
                    jsScriptCard(script)
                }

                // Result text — file editor style card
                if !text.isEmpty {
                    VStack(spacing: 0) {
                        // Title bar
                        HStack(spacing: 6) {
                            Image(systemName: CompatSymbol.resolve("globe"))
                                .font(.system(size: 12))
                                .foregroundColor(Color(UIColor.secondaryLabel))
                            Text(AppLocalized("Result"))
                                .font(.system(size: 13, weight: .medium))
                                .foregroundColor(Color(UIColor.label))
                                .lineLimit(1)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 10)
                        .background(Color(UIColor { $0.userInterfaceStyle == .dark ? UIColor(white: 0.13, alpha: 1) : UIColor(white: 0.92, alpha: 1) }))

                        Divider()

                        // Result content — chunked + windowed (was one Text
                        // holding the whole result).
                        VStack(alignment: .leading, spacing: 0) {
                            LazyRevealChunks(chunks: Self.chunkedLines(text), resetKey: block.id) { t in
                                Text(t)
                                    .font(.system(size: 13, design: .monospaced))
                                    .foregroundColor(Color(UIColor.label))
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .padding(.horizontal, 14)
                            }
                        }
                        .compatTextSelection(.enabled)
                        .padding(.vertical, 14)
                    }
                    .background(Color(UIColor { $0.userInterfaceStyle == .dark ? UIColor(white: 0.10, alpha: 1) : UIColor(white: 0.94, alpha: 1) }))
                    .clipShape(RoundedRectangle(cornerRadius: 10))
                    .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color(UIColor { $0.userInterfaceStyle == .dark ? UIColor(white: 0.25, alpha: 1) : UIColor(white: 0.82, alpha: 1) }), lineWidth: 0.5))
                    .padding(.horizontal, 12)
                }
            }
            .padding(.bottom, 16)
        }
    }

    /// Zoomable image: fits width, supports pinch-to-zoom and drag.
    private func zoomableImage(_ img: UIImage) -> some View {
        ZoomableImageView(image: img)
    }

    /// Rendered snapshot text (last N lines of tool output).
    private func snapshotTextContent(_ text: String) -> some View {
        GeometryReader { geo in
            let cardWidth = geo.size.width - 24 // 12pt horizontal padding each side
            let cardMinHeight = cardWidth * 3.0 / 4.0
            Group {
                if case .shellTool(let cmd) = block.kind {
                    // Shell: command header + chunked output. Chunking avoids the
                    // SwiftUI `Text` soft-truncation ceiling on long output.
                    let cmdPrefix = "$ \(cmd)\n"
                    let output = text.hasPrefix(cmdPrefix) ? String(text.dropFirst(cmdPrefix.count)) : text
                    let chunks = Self.chunkedLines(output.isEmpty ? " " : output)
                    if ComputerViewStyle.current == .cards {
                    ScrollView {
                        // [T-claude-tool-detail] Labelled cards, as in the live view.
                        VStack(alignment: .leading, spacing: 10) {
                            Text(AppLocalized("Command"))
                                .font(.system(size: 15))
                                .foregroundColor(.secondary)
                            Text(verbatim: cmd)
                                .font(.system(size: 14, design: .monospaced))
                                .foregroundColor(.primary)
                                .compatTextSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(14)
                                .modifier(ComputerCardSurface())
                            Text(AppLocalized("Output"))
                                .font(.system(size: 15))
                                .foregroundColor(.secondary)
                                .padding(.top, 8)
                            VStack(alignment: .leading, spacing: 0) {
                                LazyRevealChunks(chunks: chunks, resetKey: block.id) { text in
                                    attributedShellLine(text)
                                        .font(.system(size: 14, design: .monospaced))
                                        .foregroundColor(.primary)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                        .padding(.horizontal, 14)
                                }
                            }
                            .compatTextSelection(.enabled)
                            .padding(.vertical, 14)
                            .frame(maxWidth: .infinity, minHeight: cardMinHeight * 0.6, alignment: .topLeading)
                            .modifier(ComputerCardSurface())
                        }
                        .padding(.horizontal, 16)
                        .padding(.top, 14)
                        .padding(.bottom, 16)
                    }
                    } else {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 0) {
                            Text("$ \(cmd)")
                                .font(.system(size: 13, weight: .bold, design: .monospaced))
                                .foregroundColor(.white)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.horizontal, 14)
                                .padding(.top, 14)

                            LazyRevealChunks(chunks: chunks, resetKey: block.id) { text in
                                attributedShellLine(text)
                                    .font(.system(size: 13, design: .monospaced))
                                    .foregroundColor(accentColor)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .padding(.horizontal, 14)
                            }
                        }
                        .compatTextSelection(.enabled)
                        .padding(.bottom, 14)
                        .frame(maxWidth: .infinity, minHeight: cardMinHeight, alignment: .topLeading)
                        .background(Color.black)
                        .clipShape(RoundedRectangle(cornerRadius: 10))
                        .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color(UIColor { $0.userInterfaceStyle == .dark ? UIColor(white: 0.25, alpha: 1) : UIColor(white: 0.82, alpha: 1) }), lineWidth: 0.5))
                        .padding(.horizontal, 12)
                        .padding(.top, 12)
                        .padding(.bottom, 16)
                    }
                    }
                } else {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 0) {
                            if !contentHeader.isEmpty {
                                Text(contentHeader)
                                    .font(.system(size: 12, weight: .medium))
                                    .foregroundColor(ChatColors.secondaryText)
                                    .padding(.horizontal, 16)
                                    .padding(.top, 16)
                                    .padding(.bottom, 8)
                                    .frame(maxWidth: .infinity, alignment: .center)
                            }

                            // [T-ios-tool-sheet-watchdog] Chunked + windowed:
                            // this generic snapshot path is where any tool
                            // without a dedicated renderer lands, so a 50KB
                            // subagent result used to be one giant Text.
                            VStack(alignment: .leading, spacing: 0) {
                                LazyRevealChunks(chunks: Self.chunkedLines(text.isEmpty ? " " : text), resetKey: block.id) { t in
                                    Text(t)
                                        // [T-tool-doc-contrast] 15pt + extra leading and a
                                        // scheme-adaptive label colour in BOTH styles. The
                                        // classic card is no longer a near-black slab, so
                                        // kind accent colours would be low-contrast in light mode.
                                        .font(.system(size: ComputerViewStyle.current == .cards ? 14 : 15, design: .monospaced))
                                        .foregroundColor(ChatColors.documentCardText)
                                        .lineSpacing(3)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                        .padding(.horizontal, 14)
                                }
                            }
                            .frame(maxWidth: .infinity, minHeight: cardMinHeight, alignment: .topLeading)
                            .compatTextSelection(.enabled)
                            .padding(.vertical, 14)
                            .modifier(ComputerTextCardStyle())
                        }
                        .padding(.bottom, 16)
                    }
                }
            }
        }
    }

    /// Minimal info stub for file_read in snapshot view — avoids duplicating content already shown in chat.
    private func fileReadInfoView(fileName: String, charCount: Int) -> some View {
        HStack(spacing: 6) {
            Image(systemName: CompatSymbol.resolve("doc.text"))
                .font(.system(size: 12))
                .foregroundColor(Color(UIColor.secondaryLabel))
            Text(fileName)
                .font(.system(size: 13, weight: .medium))
                .foregroundColor(Color(UIColor.label))
                .lineLimit(1)
            Text("(\(Self.formatCharCount(charCount)))")
                .font(.system(size: 11))
                .foregroundColor(Color(UIColor.tertiaryLabel))
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }

    /// Editor-style preview for file_read / file_write tool results.
    /// - Parameter fileContent: The actual file content to display in the editor.
    /// - Parameter toolResult: Optional tool result info (minis_url etc.) shown below the editor.
    // MARK: - File Edit Diff Helpers

    /// Extracts `old_string` and `new_string` from the tool input args JSON for file_edit.
    private func extractEditStrings() -> (oldString: String, newString: String)? {
        guard let json = block.toolInputArgs,
              let data = json.data(using: .utf8),
              let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let old = dict["old_string"] as? String,
              let new = dict["new_string"] as? String else { return nil }
        return (old, new)
    }

    /// Extract the written file content from toolInputArgs for file_write blocks.
    private func extractWriteContent() -> String? {
        guard let json = block.toolInputArgs,
              let data = json.data(using: .utf8),
              let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let content = dict["content"] as? String else { return nil }
        return content
    }

    /// Diff-style card for file_edit results showing removed lines (red) and added lines (green).
    private func fileDiffContent(isStreaming: Bool = false) -> some View {
        let filePath: String = {
            if case .fileEditTool(let p) = block.kind { return p }
            return "file"
        }()
        let fileName = (filePath as NSString).lastPathComponent
        let editStrings = extractEditStrings()
        let oldText = editStrings?.oldString ?? block.streamingFileContent ?? ""
        let newText = editStrings?.newString ?? ""
        let hasEditData = editStrings != nil || (block.streamingFileContent != nil && !(block.streamingFileContent?.isEmpty ?? true))
        let toolResult = isStreaming ? nil : block.content

        // Compute size label for title bar (just byte size, not the result message)
        let sizeLabel: String = {
            if isStreaming { return "streaming…" }
            let totalBytes = oldText.utf8.count + newText.utf8.count
            return Self.formatBytes(totalBytes)
        }()

        // Parse replacement count from tool result (e.g. "Edited /root/test.txt (1 replacement, 234 bytes)")
        let resultDetail: String? = {
            guard let result = toolResult, !result.isEmpty else { return nil }
            // Extract parenthesized detail like "(1 replacement, 234 bytes)"
            if let range = result.range(of: #"\(([^)]+)\)"#, options: .regularExpression) {
                return String(result[range])
            }
            return nil
        }()

        return Group {
            if hasEditData {
                GeometryReader { geo in
                    let cardWidth = geo.size.width - 24 // 12pt horizontal padding each side
                    let cardMinHeight = cardWidth * 3.0 / 4.0
                    ScrollView {
                        VStack(alignment: .leading, spacing: 0) {
                            // Diff card
                            VStack(spacing: 0) {
                            // Title bar — filename + byte size only
                            HStack(spacing: 6) {
                                Image(systemName: CompatSymbol.resolve("square.and.pencil"))
                                    .font(.system(size: 12))
                                    .foregroundColor(.orange)
                                Text(fileName)
                                    .font(.system(size: 13, weight: .medium))
                                    .foregroundColor(Color(UIColor.label))
                                    .lineLimit(1)
                                Text("(\(sizeLabel))")
                                    .font(.system(size: 11))
                                    .foregroundColor(isStreaming ? Color.orange.opacity(0.8) : Color(UIColor.tertiaryLabel))
                                    .lineLimit(1)
                            }
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 10)
                            .background(Color(UIColor { $0.userInterfaceStyle == .dark ? UIColor(white: 0.13, alpha: 1) : UIColor(white: 0.92, alpha: 1) }))

                            Divider()

                            // Diff body — lines are flush against each other
                            // and against the title divider so the red/green
                            // bands read as a continuous ribbon. `spacing: 0`
                            // on the outer VStack drops the SwiftUI default
                            // line spacing; the per-line backgrounds own all
                            // the visible padding.
                            VStack(alignment: .leading, spacing: 0) {
                                // Removed lines (red)
                                if !oldText.isEmpty {
                                    let oldChunks = Self.chunkedDiffLines(oldText, prefix: "- ")
                                    LazyRevealChunks(chunks: oldChunks, resetKey: block.id) { text in
                                        Text(text)
                                            .font(.system(size: 13, design: .monospaced))
                                            .foregroundColor(Color(UIColor { $0.userInterfaceStyle == .dark ? UIColor(red: 1, green: 0.4, blue: 0.4, alpha: 1) : UIColor(red: 0.8, green: 0.1, blue: 0.1, alpha: 1) }))
                                            .frame(maxWidth: .infinity, alignment: .leading)
                                            .padding(.horizontal, 14)
                                            .padding(.vertical, 2)
                                            .background(Color(UIColor { $0.userInterfaceStyle == .dark ? UIColor(red: 0.3, green: 0.08, blue: 0.08, alpha: 1) : UIColor(red: 1, green: 0.9, blue: 0.9, alpha: 1) }))
                                    }
                                }
                                // Added lines (green)
                                if !newText.isEmpty {
                                    let newChunks = Self.chunkedDiffLines(newText, prefix: "+ ")
                                    LazyRevealChunks(chunks: newChunks, resetKey: block.id) { text in
                                        Text(text)
                                            .font(.system(size: 13, design: .monospaced))
                                            .foregroundColor(Color(UIColor { $0.userInterfaceStyle == .dark ? UIColor(red: 0.4, green: 1, blue: 0.4, alpha: 1) : UIColor(red: 0.1, green: 0.6, blue: 0.1, alpha: 1) }))
                                            .frame(maxWidth: .infinity, alignment: .leading)
                                            .padding(.horizontal, 14)
                                            .padding(.vertical, 2)
                                            .background(Color(UIColor { $0.userInterfaceStyle == .dark ? UIColor(red: 0.08, green: 0.2, blue: 0.08, alpha: 1) : UIColor(red: 0.9, green: 1, blue: 0.9, alpha: 1) }))
                                    }
                                }
                            }
                            .compatTextSelection(.enabled)

                            // Result info section (inside the card, separated by divider).
                            // Spacer pushes the footer to the bottom of the card when
                            // the diff body is shorter than cardMinHeight. Keep both the
                            // Spacer and the Divider inside `if !isStreaming` so the
                            // streaming layout (no footer) is unchanged.
                            if !isStreaming {
                                Spacer(minLength: 0)
                                Divider()

                                // Status-aware footer: success → "Edited <path> (1 replacement, …)";
                                // failed → "Failed to edit <path>" + full error message from
                                // toolResult (e.g. "old_string not found … First 20 lines: …");
                                // cancelled → "Cancelled".
                                let (label, labelColor): (String, Color) = {
                                    switch block.toolStatus {
                                    case .failed:    return (AppLocalized("Failed to edit"), .red)
                                    case .cancelled: return (AppLocalized("Cancelled"),     .orange)
                                    default:         return (AppLocalized("Edited"),        Color(UIColor.label))
                                    }
                                }()
                                let isFailure: Bool = {
                                    if case .failed = block.toolStatus { return true }
                                    if case .cancelled = block.toolStatus { return true }
                                    return false
                                }()
                                VStack(alignment: .leading, spacing: 4) {
                                    HStack(spacing: 4) {
                                        Text(label)
                                            .font(.system(size: 13, weight: .semibold))
                                            .foregroundColor(labelColor)
                                        Text(filePath)
                                            .font(.system(size: 12, design: .monospaced))
                                            .foregroundColor(Color(UIColor.secondaryLabel))
                                            .lineLimit(1)
                                            .truncationMode(.middle)
                                        Spacer()
                                    }
                                    if isFailure, let errText = toolResult, !errText.isEmpty {
                                        // Show the model-visible error text so the user
                                        // sees the same explanation the agent is acting on.
                                        // Trim leading "Error: " prefix to avoid the redundant
                                        // "Failed to edit … Error: …" stacking, and cap at 6
                                        // lines to keep the card height bounded.
                                        Text(Self.trimmedErrorMessage(errText))
                                            .font(.system(size: 12, design: .monospaced))
                                            .foregroundColor(Color(UIColor.secondaryLabel))
                                            .lineLimit(6)
                                            .frame(maxWidth: .infinity, alignment: .leading)
                                            .compatTextSelection(.enabled)
                                    } else if let detail = resultDetail {
                                        Text(detail)
                                            .font(.system(size: 12))
                                            .foregroundColor(Color(UIColor.tertiaryLabel))
                                    }
                                }
                                .padding(.horizontal, 14)
                                .padding(.vertical, 10)
                            }
                        }
                            .frame(maxWidth: .infinity, minHeight: cardMinHeight, maxHeight: .infinity, alignment: .topLeading)
                            .background(Color(UIColor { $0.userInterfaceStyle == .dark ? UIColor(white: 0.10, alpha: 1) : UIColor(white: 0.94, alpha: 1) }))
                            .clipShape(RoundedRectangle(cornerRadius: 10))
                            .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color(UIColor { $0.userInterfaceStyle == .dark ? UIColor(white: 0.25, alpha: 1) : UIColor(white: 0.82, alpha: 1) }), lineWidth: 0.5))
                            .padding(.horizontal, 12)
                            .padding(.top, 12)
                        }
                        .padding(.bottom, 16)
                    }
                }
            } else {
                fileEditorContent(block.content)
            }
        }
    }

    // MARK: - Memory Tool Helpers

    /// Extracts the `content` field from the tool input args JSON for memory_write.
    private func memoryWriteContentFromArgs() -> String? {
        guard let argsJson = block.toolInputArgs,
              let data = argsJson.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let content = obj["content"] as? String else { return nil }
        return content
    }

    /// Returns the action name from the memoryTool kind (e.g. "memory_write", "memory_get").
    private func memoryActionName() -> String {
        if case .memoryTool(let action) = block.kind { return action }
        return "memory"
    }

    // MARK: - Browser Helper Methods

    /// Resolves the browser URL for the current block. Checks (in order):
    /// 1. `browserURL` on the block (set at runtime or restored from persisted `pageURL`)
    /// 2. `url` field in persisted `toolInputArgs` (for navigate/new_tab/fetch)
    /// 3. Inherited from the nearest preceding browser block that has a URL
    ///
    /// Returns an empty string for any block that is not a browser tool —
    /// otherwise other tool kinds (e.g. `readImageTool`) that reuse
    /// `browserResultContent` for their image+text rendering would pick up
    /// an unrelated URL from a previous browser step and display it above
    /// the read-image result.
    private var resolvedBrowserURL: String {
        guard case .browserTool = block.kind else { return "" }
        if let url = block.browserURL, !url.isEmpty { return url }
        // Try extracting url from this block's args
        if let url = extractURLFromArgs(block) { return url }
        // Inherit from preceding browser block
        let idx = min(currentIdx, toolBlocks.count - 1)
        if idx > 0 {
            for i in stride(from: idx - 1, through: 0, by: -1) {
                let prev = toolBlocks[i]
                if let url = prev.browserURL, !url.isEmpty { return url }
                if let url = extractURLFromArgs(prev) { return url }
            }
        }
        return ""
    }

    private func extractURLFromArgs(_ blk: AssistantBlock) -> String? {
        guard let json = blk.toolInputArgs,
              let data = json.data(using: .utf8),
              let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let url = dict["url"] as? String,
              !url.isEmpty else { return nil }
        return url
    }

    /// Extracts the `script` field from the tool input args JSON for execute_js.
    private func browserScriptFromArgs() -> String? {
        guard let json = block.toolInputArgs,
              let data = json.data(using: .utf8),
              let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let script = dict["script"] as? String,
              !script.isEmpty else { return nil }
        return script
    }

    /// Code card showing the JS script content for execute_js actions.
    private func jsScriptCard(_ script: String) -> some View {
        VStack(spacing: 0) {
            // Title bar
            HStack(spacing: 6) {
                Image(systemName: CompatSymbol.resolve("chevron.left.forwardslash.chevron.right"))
                    .font(.system(size: 11))
                    .foregroundColor(.orange.opacity(0.7))
                Text(AppLocalized("JavaScript"))
                    .font(.system(size: 13, weight: .medium))
                    .foregroundColor(.orange)
                    .lineLimit(1)
                Spacer()
                Text(Self.formatBytes(script.utf8.count))
                    .font(.system(size: 11))
                    .foregroundColor(Color(UIColor.tertiaryLabel))
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .background(Color(UIColor { $0.userInterfaceStyle == .dark ? UIColor(white: 0.13, alpha: 1) : UIColor(white: 0.92, alpha: 1) }))

            Divider()

            // Script content — chunked + windowed; execute_js scripts are
            // usually small but nothing bounds them.
            VStack(alignment: .leading, spacing: 0) {
                LazyRevealChunks(chunks: Self.chunkedLines(script), resetKey: block.id) { t in
                    Text(t)
                        .font(.system(size: 12, design: .monospaced))
                        .foregroundColor(Color(UIColor.label))
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 12)
                }
            }
            .compatTextSelection(.enabled)
            .padding(.vertical, 12)
        }
        .background(Color(UIColor { $0.userInterfaceStyle == .dark ? UIColor(white: 0.10, alpha: 1) : UIColor(white: 0.94, alpha: 1) }))
        .clipShape(RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color(UIColor { $0.userInterfaceStyle == .dark ? UIColor(white: 0.25, alpha: 1) : UIColor(white: 0.82, alpha: 1) }), lineWidth: 0.5))
        .padding(.horizontal, 12)
    }

    /// Editor-style card for memory tool content, matching `fileEditorContent` visual style.
    private func memoryEditorContent(_ memoryContent: String, action: String, resultText: String? = nil, isStreaming: Bool = false) -> some View {
        let byteCount = memoryContent.utf8.count
        let sizeLabel = isStreaming
            ? "\(Self.formatBytes(byteCount)) received"
            : Self.formatBytes(byteCount)

        return ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                VStack(spacing: 0) {
                    // Title bar
                    HStack(spacing: 6) {
                        Image(systemName: CompatSymbol.resolve("brain.head.profile"))
                            .font(.system(size: 12))
                            .foregroundColor(.pink.opacity(0.6))
                        Text(action)
                            .font(.system(size: 13, weight: .medium))
                            .foregroundColor(.pink)
                            .lineLimit(1)
                        Text("(\(sizeLabel))")
                            .font(.system(size: 11))
                            .foregroundColor(isStreaming ? Color.orange.opacity(0.8) : .pink.opacity(0.5))
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 10)
                    .background(Color(UIColor { $0.userInterfaceStyle == .dark ? UIColor(white: 0.13, alpha: 1) : UIColor(white: 0.92, alpha: 1) }))

                    Divider()

                    // Memory content body. Streaming keeps the full live tail
                    // (liveChunkedLines already caps at 500 lines); completed
                    // views get the reveal window.
                    VStack(alignment: .leading, spacing: 0) {
                        if isStreaming {
                            ForEach(Self.liveChunkedLines(memoryContent.isEmpty ? " " : memoryContent), id: \.id) { chunk in
                                Text(chunk.text)
                                    .font(.system(size: 13, design: .monospaced))
                                    .foregroundColor(.pink.opacity(0.85))
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .padding(.horizontal, 14)
                            }
                        } else {
                            LazyRevealChunks(chunks: Self.chunkedLines(memoryContent.isEmpty ? " " : memoryContent), resetKey: block.id) { text in
                                Text(text)
                                    .font(.system(size: 13, design: .monospaced))
                                    .foregroundColor(.pink.opacity(0.85))
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .padding(.horizontal, 14)
                            }
                        }
                    }
                    .compatTextSelection(.enabled)
                    .padding(.vertical, 14)
                }
                .background(Color(UIColor { $0.userInterfaceStyle == .dark ? UIColor(white: 0.10, alpha: 1) : UIColor(white: 0.94, alpha: 1) }))
                .clipShape(RoundedRectangle(cornerRadius: 10))
                .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color(UIColor { $0.userInterfaceStyle == .dark ? UIColor(white: 0.25, alpha: 1) : UIColor(white: 0.82, alpha: 1) }), lineWidth: 0.5))
                .padding(.horizontal, 12)
                .padding(.top, 12)
            }
            .padding(.bottom, 16)
        }
    }

    /// [T-readimage-fail-visible] read_image without an image to show: still
    /// reading, or failed. Same framed card as `fileEditorContent` (title
    /// bar, divider, monospaced body, rounded 0.5pt border, path footer) - it
    /// used to fall through to the generic text view, a bare line of tinted
    /// text with no container, and on a failure that line was the stale
    /// "Reading image …" progress text rather than the reason.
    private func readImageResultContent(_ text: String) -> some View {
        let path: String = {
            if case .readImageTool(let p) = block.kind { return p }
            return ""
        }()
        let fileName = path.isEmpty ? "image" : (path as NSString).lastPathComponent
        let failed: Bool = {
            if case .failed = block.toolStatus { return true }
            return false
        }()
        let body = text.isEmpty ? " " : text

        return ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                VStack(spacing: 0) {
                    // Title bar
                    HStack(spacing: 6) {
                        Image(systemName: CompatSymbol.resolve(failed ? "exclamationmark.triangle.fill" : "photo"))
                            .font(.system(size: 12))
                            .foregroundColor(failed ? Color.red : Color(UIColor.secondaryLabel))
                        Text(fileName)
                            .font(.system(size: 13, weight: .medium))
                            .foregroundColor(Color(UIColor.label))
                            .lineLimit(1)
                        if failed {
                            Text("Failed")
                                .font(.system(size: 11))
                                .foregroundColor(Color.red.opacity(0.9))
                        }
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 10)
                    .background(Color(UIColor { $0.userInterfaceStyle == .dark ? UIColor(white: 0.13, alpha: 1) : UIColor(white: 0.92, alpha: 1) }))

                    Divider()

                    Text(body)
                        .font(.system(size: 13, design: .monospaced))
                        .foregroundColor(failed ? Color.red : Color(UIColor.label))
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 14)
                        .compatTextSelection(.enabled)
                }
                .background(Color(UIColor { $0.userInterfaceStyle == .dark ? UIColor(white: 0.10, alpha: 1) : UIColor(white: 0.94, alpha: 1) }))
                .clipShape(RoundedRectangle(cornerRadius: 10))
                .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color(UIColor { $0.userInterfaceStyle == .dark ? UIColor(white: 0.25, alpha: 1) : UIColor(white: 0.82, alpha: 1) }), lineWidth: 0.5))
                .padding(.horizontal, 12)
                .padding(.top, 12)

                if !path.isEmpty {
                    HStack(spacing: 6) {
                        Image(systemName: CompatSymbol.resolve("info.circle"))
                            .font(.system(size: 12))
                            .foregroundColor(Color(UIColor.secondaryLabel))
                        Text(path)
                            .font(.system(size: 12, design: .monospaced))
                            .foregroundColor(Color(UIColor.label))
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 10)
                    .background(Color(UIColor { $0.userInterfaceStyle == .dark ? UIColor(white: 0.15, alpha: 1) : UIColor(white: 0.95, alpha: 1) }))
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                    .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color(UIColor { $0.userInterfaceStyle == .dark ? UIColor(white: 0.25, alpha: 1) : UIColor(white: 0.82, alpha: 1) }), lineWidth: 0.5))
                    .padding(.horizontal, 12)
                    .padding(.top, 8)
                }
            }
            .padding(.bottom, 16)
        }
    }

    private func fileEditorContent(_ fileContent: String, toolResult: String? = nil, isStreaming: Bool = false) -> some View {
        let fileName: String = {
            if case .fileWriteTool(let p) = block.kind { return (p as NSString).lastPathComponent }
            if case .fileEditTool(let p) = block.kind { return (p as NSString).lastPathComponent }
            if case .fileReadTool(let p) = block.kind { return (p as NSString).lastPathComponent }
            return "file"
        }()
        let isRead = { if case .fileReadTool = block.kind { return true }; return false }()
        let byteCount = fileContent.utf8.count
        let sizeLabel = isStreaming
            ? "\(Self.formatBytes(byteCount)) received"
            : Self.formatBytes(byteCount)

        let chunks = isStreaming
            ? Self.liveChunkedLines(fileContent.isEmpty ? " " : fileContent)
            : Self.chunkedLines(fileContent.isEmpty ? " " : fileContent)

        return ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                // Editor card
                VStack(spacing: 0) {
                    // Title bar
                    HStack(spacing: 6) {
                        Image(systemName: CompatSymbol.resolve(isRead ? "doc.text" : "doc.text.fill"))
                            .font(.system(size: 12))
                            .foregroundColor(Color(UIColor.secondaryLabel))
                        Text(fileName)
                            .font(.system(size: 13, weight: .medium))
                            .foregroundColor(Color(UIColor.label))
                            .lineLimit(1)
                        Text("(\(sizeLabel))")
                            .font(.system(size: 11))
                            .foregroundColor(isStreaming ? Color.orange.opacity(0.8) : Color(UIColor.tertiaryLabel))
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 10)
                    .background(Color(UIColor { $0.userInterfaceStyle == .dark ? UIColor(white: 0.13, alpha: 1) : UIColor(white: 0.92, alpha: 1) }))

                    Divider()

                    // File content — chunked rendering. Streaming keeps the
                    // live tail (already capped at 500 lines); completed
                    // views get the reveal window.
                    VStack(alignment: .leading, spacing: 0) {
                        if isStreaming {
                            ForEach(chunks, id: \.id) { chunk in
                                Text(chunk.text)
                                    .font(.system(size: 13, design: .monospaced))
                                    .foregroundColor(Color(UIColor.label))
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .padding(.horizontal, 14)
                            }
                        } else {
                            LazyRevealChunks(chunks: chunks, resetKey: block.id) { text in
                                Text(text)
                                    .font(.system(size: 13, design: .monospaced))
                                    .foregroundColor(Color(UIColor.label))
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .padding(.horizontal, 14)
                            }
                        }
                    }
                    .compatTextSelection(.enabled)
                    .padding(.vertical, 14)
                }
                .background(Color(UIColor { $0.userInterfaceStyle == .dark ? UIColor(white: 0.10, alpha: 1) : UIColor(white: 0.94, alpha: 1) }))
                .clipShape(RoundedRectangle(cornerRadius: 10))
                .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color(UIColor { $0.userInterfaceStyle == .dark ? UIColor(white: 0.25, alpha: 1) : UIColor(white: 0.82, alpha: 1) }), lineWidth: 0.5))
                .padding(.horizontal, 12)
                .padding(.top, 12)

                // File info tips — shown for completed file_write / file_read
                let footerPath: String? = {
                    if isStreaming { return nil }
                    if case .fileWriteTool(let p) = block.kind { return p }
                    if case .fileReadTool(let p) = block.kind { return p }
                    return nil
                }()
                if let fullPath = footerPath {
                    HStack(spacing: 6) {
                        Image(systemName: CompatSymbol.resolve("info.circle"))
                            .font(.system(size: 12))
                            .foregroundColor(Color(UIColor.secondaryLabel))
                        Text(fullPath)
                            .font(.system(size: 12, design: .monospaced))
                            .foregroundColor(Color(UIColor.label))
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Spacer(minLength: 4)
                        Text(sizeLabel)
                            .font(.system(size: 12, design: .monospaced))
                            .foregroundColor(Color(UIColor.tertiaryLabel))
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 10)
                    .background(Color(UIColor { $0.userInterfaceStyle == .dark ? UIColor(white: 0.15, alpha: 1) : UIColor(white: 0.95, alpha: 1) }))
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                    .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color(UIColor { $0.userInterfaceStyle == .dark ? UIColor(white: 0.25, alpha: 1) : UIColor(white: 0.82, alpha: 1) }), lineWidth: 0.5))
                    .padding(.horizontal, 12)
                    .padding(.top, 8)
                }
            }
            .padding(.bottom, 16)
        }
    }

    private static func formatCharCount(_ count: Int) -> String {
        if count < 1000 { return "\(count) chars" }
        if count < 1_000_000 { return String(format: "%.1fK chars", Double(count) / 1000.0) }
        return String(format: "%.1fM chars", Double(count) / 1_000_000.0)
    }

    private static func formatBytes(_ bytes: Int) -> String {
        if bytes < 1024 { return "\(bytes) B" }
        if bytes < 1024 * 1024 { return String(format: "%.1f KB", Double(bytes) / 1024.0) }
        return String(format: "%.1f MB", Double(bytes) / (1024.0 * 1024.0))
    }

    /// Strip the `Error: ` prefix that the file_edit handler injects so the
    /// footer doesn't read "Failed to edit … Error: …". Trims trailing
    /// whitespace too. Preserves the trailing "First 20 lines:" body so the
    /// user has the same context the model sees.
    private static func trimmedErrorMessage(_ raw: String) -> String {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.hasPrefix("Error: ") { s.removeFirst("Error: ".count) }
        return s
    }

    /// Splits text into chunks of `chunkSize` lines for virtualized rendering.
    private static func chunkedLines(_ text: String, chunkSize: Int = 40) -> [(id: Int, text: String)] {
        let sanitized = sanitizeForDisplay(text)
        let allLines = sanitized.split(separator: "\n", omittingEmptySubsequences: false)
        return stride(from: 0, to: max(allLines.count, 1), by: chunkSize).map { i in
            let end = min(i + chunkSize, allLines.count)
            return (i, allLines[i..<end].joined(separator: "\n"))
        }
    }

    /// [T-ios-tool-result-lazy-render] Initial number of chunks to reveal for a
    /// given chunk list: min(lazyRenderInitialChunks, count), further clamped so
    /// the revealed text stays under `lazyRenderInitialByteCap` — covers the case
    /// of a few very long lines that fit in < 5 chunks but exceed 10KB.
    private static func initialRevealCount(_ chunks: [(id: Int, text: String)]) -> Int {
        guard !chunks.isEmpty else { return 0 }
        var count = 0
        var bytes = 0
        for chunk in chunks.prefix(lazyRenderInitialChunks) {
            bytes += chunk.text.utf8.count
            count += 1
            if bytes >= lazyRenderInitialByteCap { break }
        }
        return max(1, count)
    }

    /// "Load more" / "Load all" footer shown under a partially-revealed result.
    /// Tapping bumps `revealedChunkCount`; the bottom sentinel also auto-bumps
    /// when it scrolls into view so reaching the end keeps loading without a tap.
    @ViewBuilder
    private func loadMoreFooter(totalChunks: Int) -> some View {
        if revealedChunkCount < totalChunks {
            let remaining = totalChunks - revealedChunkCount
            let nextBatch = min(Self.lazyRenderBatchChunks, remaining)
            HStack(spacing: 16) {
                Button {
                    revealedChunkCount = min(revealedChunkCount + Self.lazyRenderBatchChunks, totalChunks)
                } label: {
                    Label("Load more (\(nextBatch * Self.lazyRenderChunkLines) lines)", systemImage: CompatSymbol.resolve("chevron.down"))
                        .font(.system(size: 13, weight: .medium))
                }
                Button {
                    revealedChunkCount = totalChunks
                } label: {
                    Text(AppLocalized("Load all"))
                        .font(.system(size: 13, weight: .medium))
                }
            }
            .padding(.vertical, 12)
            .frame(maxWidth: .infinity)
            // Auto-load when this footer scrolls into view so the user can just
            // keep scrolling to reveal more without tapping.
            .onAppear {
                revealedChunkCount = min(revealedChunkCount + Self.lazyRenderBatchChunks, totalChunks)
            }
        }
    }

    /// Reset / initialize the revealed window for the currently displayed block.
    private func resetRevealWindow(for chunks: [(id: Int, text: String)]) {
        guard revealedForBlockId != block.id else { return }
        revealedForBlockId = block.id
        revealedChunkCount = Self.initialRevealCount(chunks)
    }

    /// Like chunkedLines but caps visible output at ~500 lines during live streaming.
    private static func liveChunkedLines(_ text: String, chunkSize: Int = 40, maxLines: Int = 500) -> [(id: Int, text: String)] {
        let sanitized = sanitizeForDisplay(text)
        let allLines = sanitized.split(separator: "\n", omittingEmptySubsequences: false)
        let start = allLines.count > maxLines ? allLines.count - maxLines : 0
        let visibleLines = allLines[start...]
        return stride(from: 0, to: max(visibleLines.count, 1), by: chunkSize).map { i in
            let sliceStart = visibleLines.startIndex + i
            let sliceEnd = min(sliceStart + chunkSize, visibleLines.endIndex)
            return (start + i, visibleLines[sliceStart..<sliceEnd].joined(separator: "\n"))
        }
    }

    /// Splits diff text into chunks with a per-line prefix (e.g. "- " or "+ ") for lazy rendering.
    private static func chunkedDiffLines(_ text: String, prefix: String, chunkSize: Int = 40) -> [(id: Int, text: String)] {
        let sanitized = sanitizeForDisplay(text)
        let allLines = sanitized.components(separatedBy: "\n")
        return stride(from: 0, to: max(allLines.count, 1), by: chunkSize).map { i in
            let end = min(i + chunkSize, allLines.count)
            let chunk = allLines[i..<end].map { line in prefix + line }.joined(separator: "\n")
            return (i, chunk)
        }
    }

    /// Render completed native-search sources in this existing detail scroll
    /// view rather than the chat cell. This keeps the message list's row
    /// measurement/reuse unchanged while preserving source URLs in each card.
    private func webSearchSourcesContent(_ sources: WebSearchSources.Parsed) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            if !sources.body.isEmpty {
                Text(verbatim: sources.body)
                    .font(.system(size: 14))
                    .foregroundColor(.primary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(14)
                    .modifier(ComputerCardSurface())
            }
            Text(AppLocalized("Sources"))
                .font(.system(size: 15, weight: .semibold))
                .foregroundColor(.secondary)
                .padding(.top, sources.body.isEmpty ? 0 : 4)
            ForEach(Array(sources.entries.enumerated()), id: \.offset) { _, source in
                Link(destination: source.url) {
                    HStack(spacing: 10) {
                        Image(systemName: CompatSymbol.resolve("globe"))
                            .font(.system(size: 14, weight: .medium))
                            .foregroundColor(accentColor)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(verbatim: source.displayTitle)
                                .font(.system(size: 14, weight: .medium))
                                .foregroundColor(.primary)
                                .lineLimit(2)
                                .multilineTextAlignment(.leading)
                            Text(verbatim: source.domain)
                                .font(.system(size: 11))
                                .foregroundColor(.secondary)
                                .lineLimit(1)
                            Text(verbatim: source.url.absoluteString)
                                .font(.system(size: 10, design: .monospaced))
                                .foregroundColor(.secondary.opacity(0.85))
                                .lineLimit(2)
                        }
                        Spacer(minLength: 0)
                        Image(systemName: CompatSymbol.resolve("arrow.up.right"))
                            .font(.system(size: 11, weight: .medium))
                            .foregroundColor(.secondary)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 9)
                    .modifier(ComputerCardSurface())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, 14)
        .padding(.bottom, 16)
    }

    private var textContent: some View {
        GeometryReader { geo in
            let cardWidth = geo.size.width - 24 // 12pt horizontal padding each side
            let cardMinHeight = cardWidth * 3.0 / 4.0
            ScrollViewReader { proxy in
            ScrollView {
                if case .shellTool(let cmd) = block.kind {
                    // Shell: command header + chunked output (cap at 500 lines while streaming)
                    // [T-ios-toollivesheet-dup-command] Strip the `$ cmd\n`
                    // prefix before chunking. `block.content` already opens with
                    // it, and the header below renders it again — so during
                    // streaming the command appeared twice, once as the header
                    // and once as the first output line. `snapshotTextContent`
                    // already stripped it; this path did not.
                    let cmdPrefix = "$ \(cmd)\n"
                    let displayContent = block.content.hasPrefix(cmdPrefix)
                        ? String(block.content.dropFirst(cmdPrefix.count))
                        : block.content
                    let allChunks = isLive
                        ? Self.liveChunkedLines(displayContent.isEmpty ? " " : displayContent)
                        : Self.chunkedLines(displayContent.isEmpty ? " " : displayContent)
                    // [T-ios-tool-result-lazy-render] In the detail (non-live)
                    // view reveal only an initial window and grow on scroll.
                    let chunks = isLive ? allChunks : Array(allChunks.prefix(max(revealedChunkCount, 1)))
                    if ComputerViewStyle.current == .cards {
                    // [T-claude-tool-detail] Same look as the tool detail:
                    // labelled, rounded cards instead of a black terminal.
                    VStack(alignment: .leading, spacing: 10) {
                        Text(AppLocalized("Command"))
                            .font(.system(size: 15))
                            .foregroundColor(.secondary)
                        Text(verbatim: cmd)
                            .font(.system(size: 14, design: .monospaced))
                            .foregroundColor(.primary)
                            .compatTextSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(14)
                            .modifier(ComputerCardSurface())
                        HStack {
                            Text(AppLocalized("Output"))
                                .font(.system(size: 15))
                                .foregroundColor(.secondary)
                            Spacer()
                            if isLive {
                                HStack(spacing: 10) {
                                    Text(resourceMonitor.formattedCPU)
                                    Text(resourceMonitor.formattedMem())
                                }
                                .font(.system(size: 11, weight: .medium, design: .monospaced))
                                .foregroundColor(.secondary)
                            }
                        }
                        .padding(.top, 8)
                        VStack(alignment: .leading, spacing: 0) {
                            ForEach(chunks, id: \.id) { chunk in
                                attributedShellLine(chunk.text)
                                    .font(.system(size: 14, design: .monospaced))
                                    .foregroundColor(.primary)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .padding(.horizontal, 14)
                            }

                            if !isLive {
                                loadMoreFooter(totalChunks: allChunks.count)
                            }

                            Color.clear.frame(height: 1).id("end")
                        }
                        .onAppear { if !isLive { resetRevealWindow(for: allChunks) } }
                        .compatTextSelection(.enabled)
                        .padding(.vertical, 14)
                        .frame(maxWidth: .infinity, minHeight: cardMinHeight * 0.6, alignment: .topLeading)
                        .modifier(ComputerCardSurface())
                    }
                    .padding(.horizontal, 16)
                    .padding(.top, 14)
                    .padding(.bottom, 16)
                    } else {
                    VStack(alignment: .leading, spacing: 0) {
                        Text("$ \(cmd)")
                            .font(.system(size: 13, weight: .bold, design: .monospaced))
                            .foregroundColor(.white)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 14)
                            .padding(.top, 14)

                        ForEach(chunks, id: \.id) { chunk in
                            attributedShellLine(chunk.text)
                                .font(.system(size: 13, design: .monospaced))
                                .foregroundColor(accentColor)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.horizontal, 14)
                        }

                        if !isLive {
                            loadMoreFooter(totalChunks: allChunks.count)
                        }

                        Color.clear.frame(height: 1).id("end")
                    }
                    .onAppear { if !isLive { resetRevealWindow(for: allChunks) } }
                    .compatTextSelection(.enabled)
                    .padding(.bottom, isLive ? 24 : 14)
                    .frame(maxWidth: .infinity, minHeight: cardMinHeight, alignment: .topLeading)
                    .background(Color.black)
                    .overlay(Group {
                        if isLive {
                            HStack(spacing: 12) {
                                Text(resourceMonitor.formattedCPU)
                                    .foregroundColor(.green)
                                Text(resourceMonitor.formattedMem())
                                    .foregroundColor(.green)
                            }
                            .font(.system(size: 11, weight: .medium, design: .monospaced))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 5)
                            .background(Color(white: 0.08))
                        }
                    }, alignment: .bottom)
                    .clipShape(RoundedRectangle(cornerRadius: 10))
                    .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color(UIColor { $0.userInterfaceStyle == .dark ? UIColor(white: 0.25, alpha: 1) : UIColor(white: 0.82, alpha: 1) }), lineWidth: 0.5))
                    .padding(.horizontal, 12)
                    .padding(.top, 12)
                    .padding(.bottom, 16)
                    }
                } else {
                    // Non-shell: header + chunked content card
                    VStack(alignment: .leading, spacing: 0) {
                        if !contentHeader.isEmpty {
                            Text(contentHeader)
                                .font(.system(size: 12, weight: .medium))
                                .foregroundColor(ChatColors.secondaryText)
                                .padding(.horizontal, 16)
                                .padding(.top, 16)
                                .padding(.bottom, 8)
                                .frame(maxWidth: .infinity, alignment: .center)
                        }

                        let allChunks = isLive
                            ? Self.liveChunkedLines(block.content.isEmpty ? " " : block.content)
                            : Self.chunkedLines(block.content.isEmpty ? " " : block.content)
                        // [T-ios-tool-result-lazy-render] Reveal an initial
                        // window in the detail view; grow on scroll / tap.
                        let chunks = isLive ? allChunks : Array(allChunks.prefix(max(revealedChunkCount, 1)))
                        VStack(alignment: .leading, spacing: 0) {
                            ForEach(chunks, id: \.id) { chunk in
                                Text(chunk.text)
                                    // [T-tool-doc-contrast] Same adaptive document style as the
                                    // snapshot path; classic was 13pt accent-coloured text on
                                    // hardcoded `Color(white: 0.12)`.
                                    .font(.system(size: ComputerViewStyle.current == .cards ? 14 : 15, design: .monospaced))
                                    .foregroundColor(ChatColors.documentCardText)
                                    .lineSpacing(3)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .padding(.horizontal, 14)
                            }
                            if !isLive {
                                loadMoreFooter(totalChunks: allChunks.count)
                            }
                            Color.clear.frame(height: 1).id("end")
                        }
                        .onAppear { if !isLive { resetRevealWindow(for: allChunks) } }
                        .compatTextSelection(.enabled)
                        .padding(.vertical, 14)
                        .frame(maxWidth: .infinity, minHeight: cardMinHeight * (ComputerViewStyle.current == .cards ? 0.6 : 1), alignment: .topLeading)
                        .modifier(ComputerTextCardStyle())
                    }
                    .padding(.bottom, 16)
                }
            }
            .onChange(of: block.content.count) { _ in
                if isLive {
                    proxy.scrollTo("end", anchor: .bottom)
                }
            }
            // [T-ios-tool-result-lazy-render] Switching to another tool block
            // (next/prev) re-collapses the lazy window to its initial batch.
            .onChange(of: block.id) { _ in
                guard !isLive else { return }
                let chunks = Self.chunkedLines(block.content.isEmpty ? " " : block.content)
                revealedForBlockId = block.id
                revealedChunkCount = Self.initialRevealCount(chunks)
            }
            }
        }
    }

    private var browserContent: some View {
        let action: String = {
            if case .browserTool(let a) = block.kind { return a }
            return ""
        }()
        let url: String = resolvedBrowserURL
        let script: String? = browserScriptFromArgs()

        return VStack(spacing: 0) {
            if let img = browserSnapshot ?? toolImage ?? toolPreviewImage {
                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        // Action + URL capsules
                        if !action.isEmpty || !url.isEmpty {
                            HStack(spacing: 8) {
                                if !action.isEmpty {
                                    Text(action)
                                        .font(.system(size: 12, weight: .semibold))
                                        .foregroundColor(.white)
                                        .padding(.horizontal, 10)
                                        .padding(.vertical, 5)
                                        .background(Color.blue)
                                        .clipShape(Capsule())
                                }
                                if !url.isEmpty {
                                    CopyableURLCapsule(url: url)
                                }
                            }
                            .padding(.horizontal, 12)
                            .padding(.top, 12)
                        }

                        // JS script card for execute_js
                        if let script {
                            jsScriptCard(script)
                        }

                        // Live screenshot — shadowed card. Use scaledToFit +
                        // frame(maxWidth:.infinity) instead of a GeometryReader-
                        // computed explicit frame: the latter could over-propose
                        // the image size during sheet animation on Mac Catalyst /
                        // iPad and let the right edge clip outside the viewport.
                        Image(uiImage: img)
                            .resizable()
                            .scaledToFit()
                            .frame(maxWidth: .infinity)
                            .clipShape(RoundedRectangle(cornerRadius: 10))
                            .overlay(RoundedRectangle(cornerRadius: 10)
                                .stroke(Color(UIColor.separator).opacity(0.5), lineWidth: 0.5))
                            .shadow(color: .black.opacity(0.18), radius: 8, x: 0, y: 3)
                            .contextMenu {
                                Button { UIPasteboard.general.image = img } label: {
                                    Label(LKey("Copy Image"), systemImage: CompatSymbol.resolve("doc.on.doc"))
                                }
                            }
                            .padding(.horizontal, 12)
                    }
                    .padding(.bottom, 16)
                }
            } else {
                VStack(spacing: 0) {
                    // Action + URL capsules pinned to top
                    if !action.isEmpty || !url.isEmpty {
                        HStack(spacing: 8) {
                            if !action.isEmpty {
                                Text(action)
                                    .font(.system(size: 12, weight: .semibold))
                                    .foregroundColor(.white)
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 5)
                                    .background(Color.blue)
                                    .clipShape(Capsule())
                            }
                            if !url.isEmpty {
                                CopyableURLCapsule(url: url)
                            }
                        }
                        .padding(.horizontal, 12)
                        .padding(.top, 12)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    // JS script card for execute_js (no screenshot yet)
                    if let script {
                        jsScriptCard(script)
                            .padding(.top, 12)
                    }
                    Spacer()
                    VStack(spacing: 8) {
                        Image(systemName: CompatSymbol.resolve("globe"))
                            .font(.system(size: 32))
                            .foregroundColor(ChatColors.tertiaryText)
                        Text(AppLocalized("Loading..."))
                            .font(.system(size: 13))
                            .foregroundColor(ChatColors.tertiaryText)
                    }
                    Spacer()
                }
            }
        }
        // [R19.5] `block.imageFilePath` is loaded asynchronously into
        // `toolImage` by `loadToolImagesIfNeeded`; no synchronous decode here.
    }

    // MARK: - Bottom bar: tool status + navigation

    private var bottomBar: some View {
        VStack(spacing: 0) {
            Divider()

            // Tool info row
            HStack(spacing: 8) {
                statusIcon
                VStack(alignment: .leading, spacing: 1) {
                    Text(toolTitle)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundColor(ChatColors.primaryText)
                        .lineLimit(1)
                    Text(toolSubtitle)
                        .font(.system(size: 11))
                        .foregroundColor(ChatColors.secondaryText)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                Spacer()
                // [T-step-timestamp v3-fix aa8b1128] Trailing column in the
                // detail-view bottom bar: duration on top, the step's
                // HH:mm:ss start time on a smaller / lighter line right
                // beneath it. This is where the user goes to inspect a
                // single step, so the timestamp lives here instead of on
                // every pill in the message list.
                let dur = block.toolDuration ?? currentSnapshot?.snapshot.duration
                if dur != nil || block.toolStartTime != nil {
                    VStack(alignment: .trailing, spacing: 1) {
                        if let dur {
                            Text(Self.formatDuration(dur))
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundColor(ChatColors.tertiaryText)
                        }
                        if let started = block.toolStartTime {
                            Text(MinisStepTimestampFormatter.string(from: started))
                                .font(.system(size: 9, design: .monospaced))
                                .foregroundColor(ChatColors.tertiaryText.opacity(0.75))
                        }
                    }
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)

            // Navigation row: |< ... Live ... >|
            HStack {
                Button {
                    if currentIdx > 0 { withAnimation { currentIdx -= 1 } }
                } label: {
                    Image(systemName: CompatSymbol.resolve("backward.end.fill"))
                        .font(.system(size: 18))
                        .foregroundColor(currentIdx > 0 ? ChatColors.primaryText : ChatColors.tertiaryText)
                }
                .disabled(currentIdx <= 0)

                Spacer()

                if isLive {
                    HStack(spacing: 4) {
                        Circle()
                            .fill(.green)
                            .frame(width: 7, height: 7)
                        Text(AppLocalized("Live"))
                            .font(.system(size: 13, weight: .medium))
                            .foregroundColor(ChatColors.primaryText)
                    }
                } else {
                    Text("\(currentIdx + 1) / \(toolBlocks.count)")
                        .font(.system(size: 13, weight: .medium, design: .monospaced))
                        .foregroundColor(ChatColors.secondaryText)
                }

                Spacer()

                Button {
                    if currentIdx < toolBlocks.count - 1 { withAnimation { currentIdx += 1 } }
                } label: {
                    Image(systemName: CompatSymbol.resolve("forward.end.fill"))
                        .font(.system(size: 18))
                        .foregroundColor(currentIdx < toolBlocks.count - 1 ? ChatColors.primaryText : ChatColors.tertiaryText)
                }
                .disabled(currentIdx >= toolBlocks.count - 1)
            }
            .padding(.horizontal, 24)
            .padding(.vertical, 12)
        }
        .background(Color(UIColor.systemBackground))
    }

    // MARK: - Helpers

    @ViewBuilder
    private var statusIcon: some View {
        switch block.toolStatus {
        case .streaming, .running:
            ProgressView()
                .scaleEffect(0.7)
                .frame(width: 20, height: 20)
        case .success:
            Image(systemName: CompatSymbol.resolve("checkmark.circle.fill"))
                .font(.system(size: 18))
                .foregroundColor(.green)
        case .failed:
            Image(systemName: CompatSymbol.resolve("xmark.circle.fill"))
                .font(.system(size: 18))
                .foregroundColor(.red)
        case .cancelled:
            Image(systemName: CompatSymbol.resolve("stop.circle.fill"))
                .font(.system(size: 18))
                .foregroundColor(.yellow)
        case nil:
            EmptyView()
        }
    }

    private var toolTitle: String {
        switch block.kind {
        case .shellTool: return "Minis is using Shell"
        case .fileReadTool: return "Minis is reading File"
        case .fileWriteTool: return "Minis is using Editor"
        case .fileEditTool: return "Minis is editing File"
        case .browserTool: return "Minis is using Browser"
        case .readImageTool: return "Minis is reading Image"
        case .memoryTool: return "Minis is using Memory"
        case .delegateTool: return "Minis is using an Agent"
        case .userAskTool: return "Minis is asking you"
        case .info: return "Minis Pro"
        case .text: return "Minis Pro"
        case .thinking: return "Minis Pro"
        }
    }

    private var toolSubtitle: String {
        let raw = if let s = block.toolSummary, !s.isEmpty { s } else { block.toolDescription }
        return raw.replacingOccurrences(of: "\n", with: " ")
    }

    private var contentHeader: String {
        switch block.kind {
        case .shellTool(let cmd): return cmd
        case .fileReadTool(let p): return (p as NSString).lastPathComponent
        case .fileWriteTool(let p): return (p as NSString).lastPathComponent
        case .fileEditTool(let p): return (p as NSString).lastPathComponent
        case .browserTool(let a): return a
        case .readImageTool(let p): return (p as NSString).lastPathComponent
        case .memoryTool(let a): return a
        default: return ""
        }
    }

    private var accentColor: Color {
        switch block.kind {
        case .shellTool: return .green
        case .fileReadTool: return .primary
        case .fileWriteTool: return .blue
        case .fileEditTool: return .orange
        case .browserTool: return .blue
        case .readImageTool: return .purple
        case .memoryTool: return .pink
        case .delegateTool: return HelperAccent.color
        case .userAskTool: return .accentColor
        case .info: return .secondary
        case .text: return .primary
        case .thinking: return .blue
        }
    }

    private static func formatDuration(_ dur: TimeInterval) -> String {
        if dur < 1 { return String(format: "%.1fs", dur) }
        if dur < 60 { return String(format: "%.0fs", dur) }
        let mins = Int(dur) / 60
        let secs = Int(dur) % 60
        return "\(mins)m \(secs)s"
    }

    // MARK: - Browser snapshot timer

    private func startBrowserTimer() {
        guard case .browserTool = block.kind else { return }
        takeBrowserSnapshot()
        let timer = Timer.scheduledTimer(withTimeInterval: 3, repeats: true) { _ in
            takeBrowserSnapshot()
        }
        snapshotTimer = timer
    }

    private func stopBrowserTimer() {
        snapshotTimer?.invalidate()
        snapshotTimer = nil
    }

    private func takeBrowserSnapshot() {
        guard let manager = browserPool?.activeManager else { return }
        Task { @MainActor in
            let config = WKSnapshotConfiguration()
            if let img = try? await manager.webView.takeSnapshot(configuration: config) {
                browserSnapshot = img
            }
        }
    }
}

/// Small preview thumbnail for the collapsed state.
private struct ToolPreviewThumbnail: View {
    @ObservedObject var block: AssistantBlock
    var snapshot: ToolSnapshotItem?
    var browserPool: BrowserTabPool?
    var onTap: () -> Void
    @State private var browserSnapshot: UIImage?
    @State private var snapshotThumbnail: UIImage?
    /// [R19.6 P6] Re-run the thumbnail task when the shared cache invalidates.
    @State private var thumbnailCacheTick = 0
    @State private var snapshotTimer: Timer?
    @StateObject private var resourceMonitor = SystemResourceMonitor()

    /// True while the SUB AGENT IS RUNNING A TOOL — any tool, not just the
    /// browser.
    ///
    /// Deliberately not "is a delegate block": an agent that is starting up or
    /// has finished needs no marking, and its own thumbnail is already
    /// unmistakable. What needs marking is a tile standing for work happening
    /// one level down — the tap goes to that child's tool, not to the parent's.
    /// Keyed on the child having a live tool at all, because the earlier
    /// `== "browser_use"` test left the glow off for every other tool the
    /// child runs (shell_execute, text, file_read …), which is most of them.
    private var isSubAgentTool: Bool {
        // Same question the preview asks: is this agent inside a tool right
        // now. One source of truth, so the ring and the content never disagree.
        guard case .delegateTool = block.kind else { return false }
        return liveChildToolBlock(childSessionId: block.helperChildSessionId) != nil
    }

    private var isLive: Bool {
        if case .streaming = block.toolStatus { return true }
        if case .running = block.toolStatus { return true }
        return false
    }

    var body: some View {
        Group {
            // [T-agent-thumbnail-json] An agent block always renders through
            // its own thumbnail: its tool_result is a JSON payload (and the
            // wait→background conversion persists one as a text snapshot),
            // which the generic text-snapshot branch below would print raw.
            if case .delegateTool = block.kind {
                // [T-agent-inner-tool-front] One preview per sub agent, whose
                // CONTENT follows its state: while it is inside a tool, show
                // that tool exactly as the parent's own tools are shown (the
                // live browser page for browser_use, snapshot/diff/text for the
                // rest); otherwise — starting, between tools, finished — its
                // own card. The agent shares the parent's browser pool, so the
                // live page needs nothing extra here.
                if let inner = liveChildToolBlock(childSessionId: block.helperChildSessionId) {
                    ToolPreviewThumbnail(block: inner.block, snapshot: inner.snapshot,
                                         browserPool: browserPool, onTap: onTap)
                } else {
                    HelperThumbnailView(block: block)
                }
            } else if case .userAskTool = block.kind {
                // [T-user-ask-thumbnail] Its own tile, ahead of the snapshot
                // branches: the persisted snapshot is the result JSON, and the
                // live content is the "Tool: user_ask" stream placeholder.
                UserAskSummaryView(block: block, compact: true)
            } else if let snapshot, let snapshotImage = loadSnapshotImage(snapshot) {
                Image(uiImage: snapshotImage)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
                    .frame(width: 100, height: 65)
                    .clipped()
            } else if let snapshot, case .text = snapshot.snapshot.type, let text = snapshot.snapshot.text {
                if case .fileEditTool = block.kind {
                    diffPreview
                } else {
                    snapshotTextPreview(text)
                }
            } else {
                switch block.kind {
                case .browserTool:
                    browserPreview
                case .fileEditTool:
                    diffPreview
                default:
                    textPreview
                }
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 8))
        // [T-agent-thumbnail-accent] A sub agent's tile is marked as one
        // whatever it happens to be showing. The agent block's preview swaps to
        // the live browser page while the child is inside browser_use, and that
        // branch used to look exactly like the parent's own browser tool — same
        // frame, same neutral hairline — so the one tile whose tap goes
        // somewhere else was the one tile you could not identify.
        //
        // The gradient reaches in from the edges rather than tinting the whole
        // tile: the preview underneath is the content, and a flat wash over a
        // live page or a text snapshot would hurt legibility for no gain.
        .compatOverlay {
            if isSubAgentTool {
                // A ring hugging the edge, not a wash over the tile: an inset
                // stroke blurred just enough to read as a glow. At ~6pt on a
                // 100x65 tile it covers about a tenth of the area and leaves
                // the preview underneath legible.
                RoundedRectangle(cornerRadius: 8)
                    .strokeBorder(HelperAccent.color.opacity(0.55), lineWidth: 6)
                    .blur(radius: 4)
                    // The blur spreads past the corner radius; clip it back to
                    // the tile so the glow stays inside and the rounded corners
                    // are not smeared square.
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                    .allowsHitTesting(false)
            }
        }
        // The sub agent marker is the inner glow alone — the tile keeps the
        // same hairline every other tool has. A violet border on top of the
        // glow read as an alert rather than an accent.
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .stroke(Color(UIColor.separator).opacity(0.4), lineWidth: 0.5)
        )
        .overlay(Group {
            if isLive && isShell {
                Text("\(resourceMonitor.formattedCPU)  \(resourceMonitor.formattedMem(compact: true))")
                    .font(.system(size: 5, weight: .medium, design: .monospaced))
                    .foregroundColor(Color.white.opacity(0.8))
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 2)
                    .background(Color.black.opacity(0.6))
                    .clipShape(UnevenRoundedShape(bottomLeadingRadius: 8, bottomTrailingRadius: 8))
            }
        }, alignment: .bottom)
        .shadow(color: .black.opacity(0.3), radius: 10, x: 0, y: 3)
        .contentShape(Rectangle())
        .onTapGesture(perform: onTap)
        .onAppear {
            if isLive && isShell { resourceMonitor.start() }
        }
        .onDisappear { resourceMonitor.stop() }
        .onChange(of: isLive) { live in
            if live && isShell { resourceMonitor.start() } else { resourceMonitor.stop() }
        }
        // [R19.5] Snapshot thumbnails are decoded asynchronously through
        // ThumbnailCache (never synchronously in `body`); a mediaRef change
        // re-runs the task.
        .compatTask(id: snapshotThumbnailLoadID) {
            await loadSnapshotThumbnailIfNeeded()
        }
        .onReceive(NotificationCenter.default.publisher(for: ThumbnailCache.didChangeNotification)) { _ in
            thumbnailCacheTick &+= 1
        }
    }

    /// Text preview from snapshot data (persisted last N lines).
    private func snapshotTextPreview(_ text: String) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(previewHeader)
                .font(.system(size: 6, weight: .bold, design: isShell ? .monospaced : .default))
                .foregroundColor(isShell ? .white : .white.opacity(0.45))
                .lineLimit(1)
                .padding(.horizontal, 4)
                .padding(.top, 4)
                .padding(.bottom, 1)

            Text(lastLines(text, count: 12))
                .font(.system(size: 4, design: .monospaced))
                .foregroundColor(accentColor.opacity(0.85))
                .lineLimit(12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 4)
                .padding(.bottom, 3)
        }
        .frame(width: 100, height: 65, alignment: .topLeading)
        .clipped()
        .background(Color(red: 0.12, green: 0.12, blue: 0.14))
    }

    /// Load image from a snapshot's mediaRef.
    private func loadSnapshotImage(_ item: ToolSnapshotItem) -> UIImage? {
        guard case .image = item.snapshot.type,
              let ref = item.snapshot.mediaRef else { return nil }
        _ = ref
        return snapshotThumbnail
    }

    /// Identity of what `snapshotThumbnail` should show; empty when the current
    /// snapshot is not an image.
    private var snapshotThumbnailLoadID: String {
        guard let snapshot, case .image = snapshot.snapshot.type,
              let ref = snapshot.snapshot.mediaRef else { return "" }
        return "\(block.id.uuidString)|\(ref)|\(thumbnailCacheTick)"
    }

    /// [R19.5] Load the snapshot image at 200px (100pt x 2x) through the shared
    /// cache. The old synchronous decode inside `body` is gone.
    @MainActor
    private func loadSnapshotThumbnailIfNeeded() async {
        guard let snapshot, case .image = snapshot.snapshot.type,
              let ref = snapshot.snapshot.mediaRef else {
            snapshotThumbnail = nil
            return
        }
        let url = snapshot.mediaResolver(ref)
        let image = await loadSharedThumbnail(for: url, maxSize: 200)
        guard !Task.isCancelled else { return }
        snapshotThumbnail = image
    }

    private var textPreview: some View {
        let displayText: String = {
            let isFileStreamKind: Bool = {
                if case .fileWriteTool = block.kind { return true }
                if case .fileEditTool = block.kind { return true }
                return false
            }()
            if isFileStreamKind, let liveContent = block.streamingFileContent, !liveContent.isEmpty {
                return liveContent
            }
            return block.content
        }()
        return VStack(alignment: .leading, spacing: 0) {
            Text(previewHeader)
                .font(.system(size: 6, weight: .bold, design: isShell ? .monospaced : .default))
                .foregroundColor(isShell ? .white : .white.opacity(0.45))
                .lineLimit(1)
                .padding(.horizontal, 4)
                .padding(.top, 4)
                .padding(.bottom, 1)

            Text(lastLines(displayText, count: 12))
                .font(.system(size: 4, design: .monospaced))
                .foregroundColor(accentColor.opacity(0.85))
                .lineLimit(12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 4)
                .padding(.bottom, 3)
        }
        .frame(width: 100, height: 65, alignment: .topLeading)
        .clipped()
        .background(Color(red: 0.12, green: 0.12, blue: 0.14))
    }

    /// Diff-style mini preview for file_edit thumbnails.
    private var diffPreview: some View {
        let editStrings: (oldString: String, newString: String)? = {
            guard let json = block.toolInputArgs,
                  let data = json.data(using: .utf8),
                  let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let old = dict["old_string"] as? String,
                  let new = dict["new_string"] as? String else { return nil }
            return (old, new)
        }()
        let oldText = editStrings?.oldString ?? block.streamingFileContent ?? ""
        let newText = editStrings?.newString ?? ""

        return VStack(alignment: .leading, spacing: 0) {
            Text(previewHeader)
                .font(.system(size: 6, weight: .bold))
                .foregroundColor(.white.opacity(0.45))
                .lineLimit(1)
                .padding(.horizontal, 4)
                .padding(.top, 4)
                .padding(.bottom, 1)

            if !oldText.isEmpty {
                Text(lastLines(oldText, count: 6).split(separator: "\n", omittingEmptySubsequences: false).map { "- " + $0 }.joined(separator: "\n"))
                    .font(.system(size: 4, design: .monospaced))
                    .foregroundColor(Color(red: 1, green: 0.4, blue: 0.4).opacity(0.85))
                    .lineLimit(6)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 4)
            }
            if !newText.isEmpty {
                Text(lastLines(newText, count: 6).split(separator: "\n", omittingEmptySubsequences: false).map { "+ " + $0 }.joined(separator: "\n"))
                    .font(.system(size: 4, design: .monospaced))
                    .foregroundColor(Color(red: 0.4, green: 1, blue: 0.4).opacity(0.85))
                    .lineLimit(6)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 4)
            }
        }
        .frame(width: 100, height: 65, alignment: .topLeading)
        .clipped()
        .background(Color(red: 0.12, green: 0.12, blue: 0.14))
    }

    private var browserPreview: some View {
        Group {
            if let img = browserSnapshot {
                Image(uiImage: img)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
                    .frame(width: 100, height: 65)
                    .clipped()
            } else {
                ZStack {
                    Color(red: 0.12, green: 0.12, blue: 0.14)
                    Image(systemName: CompatSymbol.resolve("globe"))
                        .font(.system(size: 16))
                        .foregroundColor(.white.opacity(0.2))
                }
                .frame(width: 100, height: 65)
            }
        }
        .onAppear {
            startBrowserTimer()
            loadThumbnailIfNeeded()
        }
        .onDisappear { stopBrowserTimer() }
        .onChange(of: block.imageFilePath) { _ in
            loadThumbnailIfNeeded(force: true)
        }
    }

    /// [R19.5] Load a small thumbnail for the tool capsule preview through
    /// ThumbnailCache (2x display size: 200px longest edge). Never blocks the
    /// main thread; a live WKWebView snapshot still wins when one arrives.
    private func loadThumbnailIfNeeded(force: Bool = false) {
        guard let path = block.imageFilePath else { return }
        if !force, browserSnapshot != nil { return }
        let url = URL(fileURLWithPath: path)
        Task { @MainActor in
            let thumb = await loadSharedThumbnail(for: url, maxSize: 200)
            guard !Task.isCancelled, let thumb, self.block.imageFilePath == path else { return }
            browserSnapshot = thumb
        }
    }

    private func startBrowserTimer() {
        takeBrowserSnapshot()
        let timer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { _ in
            takeBrowserSnapshot()
        }
        snapshotTimer = timer
    }

    private func stopBrowserTimer() {
        snapshotTimer?.invalidate()
        snapshotTimer = nil
    }

    private func takeBrowserSnapshot() {
        guard let manager = browserPool?.activeManager else { return }
        Task { @MainActor in
            let config = WKSnapshotConfiguration()
            if let img = try? await manager.webView.takeSnapshot(configuration: config) {
                browserSnapshot = img
            }
        }
    }

    private var previewHeader: String {
        switch block.kind {
        case .shellTool(let cmd): return cmd.isEmpty ? "$ shell" : "$ \(cmd)"
        case .fileReadTool(let p):
            let name = (p as NSString).lastPathComponent
            return (!p.isEmpty && name != "/" && name.contains(".")) ? name : AppLocalized("Read file")
        case .fileWriteTool(let p):
            let name = (p as NSString).lastPathComponent
            return (!p.isEmpty && name != "/" && name.contains(".")) ? name : AppLocalized("Write file")
        case .fileEditTool(let p):
            let name = (p as NSString).lastPathComponent
            return (!p.isEmpty && name != "/" && name.contains(".")) ? name : AppLocalized("Edit file")
        case .browserTool(let a): return a
        case .readImageTool(let p):
            let name = (p as NSString).lastPathComponent
            return (!p.isEmpty && name != "/" && name.contains(".")) ? name : AppLocalized("Read image")
        case .memoryTool(let a): return a
        case .userAskTool: return AppLocalized("Question for you")
        default: return ""
        }
    }

    private var isShell: Bool {
        if case .shellTool = block.kind { return true }
        return false
    }

    private var accentColor: Color {
        switch block.kind {
        case .shellTool: return .green
        case .fileReadTool: return Color.compatCyan
        case .fileWriteTool: return .blue
        case .fileEditTool: return .orange
        case .browserTool: return .blue
        case .readImageTool: return .purple
        case .memoryTool: return .pink
        case .delegateTool: return HelperAccent.color
        case .userAskTool: return .accentColor
        case .info: return .secondary
        case .text: return .primary
        case .thinking: return .blue
        }
    }

    private func lastLines(_ text: String, count: Int) -> String {
        let lines = text.components(separatedBy: "\n")
        return lines.suffix(count).joined(separator: "\n")
    }
}

/// Bottom status bar: status icon + description + counter + expand chevron.
/// Background for the collapsed floating tool-status bar.
///
/// iOS 26+: Liquid Glass. This bar floats over the live message list, so the
/// material has real, moving content to sample — the case glass is actually for,
/// and the opposite of `FolderSurface`, which had to fall back to a sampled
/// constant precisely because it had nothing but flat list background behind it.
///
/// The hairline stroke and the hand-rolled shadow are both dropped on the glass
/// path: the material renders its own edge and shadow, and stacking the old ones
/// on top reads as a dark halo plus a doubled border (same finding as the FAB and
/// composer conversions). Earlier systems use the composer surface with a
/// fine keyline and a single soft shadow behind the shape, not each glyph.
///
/// The bar's content (status icon, title, pager) is *inside* the modified view,
/// not `.overlay`-ed on it — `.glassEffect` composites the material above the
/// view it modifies, so an overlay would be painted under the glass and vanish.
/// That was the FAB regression; keeping the content as the modifier's `content`
/// is what avoids it here.
private struct ToolStatusBarSurface: ViewModifier {
    private var shape: RoundedRectangle {
        RoundedRectangle(cornerRadius: 12, style: .continuous)
    }

    func body(content: Content) -> some View {
        if #available(iOS 26.0, *) {
            content.glassEffect(.regular, in: shape)
        } else {
            content
                .background(shape.fill(ChatColors.inputBg)
                    .shadow(color: .black.opacity(0.08), radius: 6, x: 0, y: 2))
                .overlay(shape.strokeBorder(ChatColors.inputBorder.opacity(0.35), lineWidth: 0.5)
                    .allowsHitTesting(false))
        }
    }
}

private struct ToolStatusBar: View {
    @ObservedObject var block: AssistantBlock
    let toolBlocks: [AssistantBlock]
    let displayedIdx: Int
    @Binding var expanded: Bool
    @Binding var selectedIdx: Int?
    /// [T-agent-manual-hold] Stamped when the user picks with the arrows, so
    /// the owner can expire the manual choice after a minute.
    @Binding var selectedAt: Date
    let previewEnabled: Bool
    let previewInset: CGFloat
    let thumbnail: () -> AnyView
    @State private var previewedID: UUID? = nil

    var body: some View {
        // Observe only the displayed block. A status change is not a change
        // to the history list, and must not force a second history scan.
        let live: Bool
        switch block.toolStatus {
        case .streaming, .running: live = true
        default: live = false
        }
        let visible = previewEnabled && (live || previewedID == block.id)
        return ZStack(alignment: .bottomLeading) {
            statusRow(live: live, visible: visible)
                .zIndex(0)
            // Keep the tile in front even during an animated pager change.
            if visible { thumbnail().zIndex(1) }
        }
        .onChange(of: block.id) { _ in previewedID = nil }
        .onChange(of: live) { _ in previewedID = nil }
        .onChange(of: previewEnabled) { enabled in
            previewedID = enabled && !live ? block.id : nil
        }
    }

    private func statusRow(live: Bool, visible: Bool) -> some View {
        let title = displayTitle
        return HStack(spacing: 2) {
            HStack(spacing: 6) {
                statusIcon

                // [T-step-timestamp v2 aa8b1128] Inline HH:mm:ss prefix removed
                // — see ToolLiveSheet.sheetNavBar for the new "start +
                // elapsed" display, surfaced only inside the tapped-open
                // detail sheet so the always-visible status bar stays clean.

                Text(title)
                    .font(.footnote)
                    .foregroundColor(ChatColors.secondaryText)
                    .lineLimit(1)
                    .truncationMode(.tail)

                Spacer(minLength: 1)
            }
            // [T-tool-preview-longpress-close] Long-press toggles the preview
            // window — the only in-place way to bring it back once closed.
            // Only the status/title area carries the menu: the pager arrows
            // own a long-press of their own (jump to the end), and a menu over
            // them would fire on the same hold. The preview is an opaque card
            // because the bar's glass does not survive the lift snapshot.
            .contentShape(Rectangle())
            .onTapGesture { withAnimation { expanded = true } }
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(.isButton)
            .compatContextMenu {
                Toggle(isOn: FloatingToolBar.toolPreviewBinding) {
                    Label(LKey("Tool Preview Window"), systemImage: CompatSymbol.resolve("rectangle.inset.topleft.filled"))
                }
                // [T-tool-bar-close] Hide the whole bar.
                CompatRoleButton(.destructive) {
                    FloatingToolBar.closeToolBar()
                } label: {
                    Label(LKey("Close Status Bar"), systemImage: CompatSymbol.resolve("xmark.rectangle"))
                }
            } preview: {
                MessageContextMenuPreview(text: title)
            }

            if previewEnabled && !live {
                Button {
                    previewedID = visible ? nil : block.id
                } label: {
                    Image(systemName: CompatSymbol.resolve(visible ? "eye.slash" : "eye"))
                        .font(.footnote)
                        .foregroundColor(ChatColors.secondaryText)
                        .frame(width: 30, height: 28)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Text(visible ? AppLocalized("Close Preview Window") : AppLocalized("Tool Preview Window")))
            }

            if toolBlocks.count > 1 {
                HStack(spacing: 2) {
                    // [T-tool-pager-longpress] Tap steps one, long-press jumps
                    // to the end. A conversation routinely runs past a hundred
                    // tool calls (reported at 61/109), and reaching either end
                    // by tapping meant dozens of taps.
                    pagerButton(
                        glyph: "chevron.left",
                        enabled: displayedIdx > 0,
                        step: { move(to: (selectedIdx ?? displayedIdx) - 1) },
                        jump: { move(to: 0) })

                    // [T-tool-pager-label] The pager walks every tool block in
                    // the CONVERSATION — a browser, not a progress bar. A rule
                    // and a wrench glyph used to sit here saying so; both were
                    // dropped as visual noise (they cost width on a one-line
                    // bar and the glyph named nothing a reader could act on).
                    // The accessibility label is now the only place that
                    // spells out what the count means, so it has to stay.
                    Text("\(displayedIdx + 1)/\(toolBlocks.count)")
                        .font(.system(size: 11, weight: .medium, design: .monospaced))
                        .foregroundColor(ChatColors.secondaryText)
                        .accessibilityLabel(
                            AppLocalized("Tool call") + " \(displayedIdx + 1) / \(toolBlocks.count)")

                    pagerButton(
                        glyph: "chevron.right",
                        enabled: displayedIdx < toolBlocks.count - 1,
                        step: { move(to: (selectedIdx ?? displayedIdx) + 1) },
                        jump: { move(to: toolBlocks.count - 1) })
                }
            }
        }
        .padding(.leading, visible ? previewInset : 12)
        .padding(.trailing, 12)
        .padding(.vertical, 5)
        .frame(minHeight: 38)
        .frame(maxWidth: .infinity)
        .modifier(ToolStatusBarSurface())
    }

    /// [T-tool-pager-longpress] The one place the pager's manual selection is
    /// written, so a step and a jump cannot drift apart.
    ///
    /// Clamped rather than guarded: every caller already computes an in-range
    /// target and the buttons are disabled at the ends, but a clamp here means
    /// no future caller can walk the index out of bounds.
    private func move(to idx: Int) {
        guard !toolBlocks.isEmpty else { return }
        let target = min(max(idx, 0), toolBlocks.count - 1)
        guard target != displayedIdx else { return }
        withAnimation {
            selectedIdx = target
            // [T-agent-manual-hold] Stamping this is what suppresses auto-follow
            // for the next minute — a jump is a manual pick like any other, so
            // it must not skip the stamp or the bar would slide out from under
            // the user immediately after they arrived.
            selectedAt = Date()
        }
    }

    /// [T-tool-pager-longpress] One pager arrow: tap steps, long-press jumps to
    /// that end.
    ///
    /// Raw gestures on the glyph rather than a `Button` + `simultaneousGesture`.
    /// A Button's own tap and an attached long press both fire on a long hold,
    /// so the jump would land with a stray one-step move on top of it;
    /// `onTapGesture` and `onLongPressGesture` on the same view are mutually
    /// exclusive — the tap only completes if the press ends before the
    /// long-press threshold.
    ///
    /// The trade of losing `Button` is that `.disabled` no longer suppresses
    /// input for us (it gates Buttons and controls, not bare gesture
    /// modifiers), so `enabled` is checked INSIDE both handlers. That is the
    /// out-of-range guard: at either end the arrow is inert, not clamping to
    /// where it already sits. `move(to:)` clamps as well, so the index cannot
    /// go out of bounds even if this check were ever dropped.
    @ViewBuilder
    private func pagerButton(glyph: String,
                             enabled: Bool,
                             step: @escaping () -> Void,
                             jump: @escaping () -> Void) -> some View {
        Image(systemName: CompatSymbol.resolve(glyph))
            .font(.system(size: 10, weight: .semibold))
            .foregroundColor(enabled ? ChatColors.primaryText : ChatColors.tertiaryText)
            .frame(width: 20, height: 20)
            .contentShape(Rectangle())
            .onTapGesture { if enabled { step() } }
            .onLongPressGesture(minimumDuration: 0.4) {
                guard enabled else { return }
                // Light, matching the codebase's other confirmatory long-press
                // (FileBrowserView's copy-path). The jump moves the bar a long
                // way with no travel to watch, so the tick is what tells the
                // user it took.
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                jump()
            }
            .accessibilityAddTraits(.isButton)
            .compatAccessibilityRespondsToUserInteraction(enabled)
    }

    @ViewBuilder
    private var statusIcon: some View {
        switch block.toolStatus {
        case .streaming, .running:
            ProgressView()
                .scaleEffect(0.6)
                .frame(width: 16, height: 16)
        case .success:
            Image(systemName: CompatSymbol.resolve("checkmark.circle.fill"))
                .font(.system(size: 15))
                .foregroundColor(.green)
        case .failed:
            Image(systemName: CompatSymbol.resolve("xmark.circle.fill"))
                .font(.system(size: 15))
                .foregroundColor(.red)
        case .cancelled:
            Image(systemName: CompatSymbol.resolve("stop.circle.fill"))
                .font(.system(size: 15))
                .foregroundColor(.yellow)
        case nil:
            EmptyView()
        }
    }

    private var displayTitle: String {
        if let s = block.toolSummary, !s.isEmpty { return s }
        return block.toolDescription
    }
}

// MARK: - Step Timestamp Formatter

/// [T-step-timestamp aa8b1128] Shared HH:mm:ss formatter for the "this
/// step started at..." annotation that lives on every tool capsule and
/// on the bottom Tool Status Bar. Single static instance so we don't
/// pay the DateFormatter alloc on every recompose. Locale-independent
/// numeric format ("posix" + HH:mm:ss) so a CJK locale renders the same
/// glyphs as an English locale.
enum MinisStepTimestampFormatter {
    private static let formatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "HH:mm:ss"
        return f
    }()

    static func string(from date: Date) -> String {
        formatter.string(from: date)
    }

    /// [T-step-timestamp v2 aa8b1128] Short "elapsed-or-final duration"
    /// label for the tool detail header. Format:
    ///   < 60s   → "3s"
    ///   < 1h    → "2m30s" (drops the seconds suffix when seconds == 0)
    ///   ≥ 1h    → "1h12m"
    /// When `stillRunning` is true the result is suffixed "…" so the
    /// header reads "12s…" while the tool is in flight.
    /// Negative values clamp to 0; non-finite values render as "0s".
    static func duration(seconds: TimeInterval, stillRunning: Bool = false) -> String {
        let safe = (seconds.isFinite && seconds > 0) ? seconds : 0
        let totalSecs = Int(safe.rounded())
        let base: String
        if totalSecs < 60 {
            base = "\(totalSecs)s"
        } else if totalSecs < 3600 {
            let m = totalSecs / 60
            let s = totalSecs % 60
            base = s == 0 ? "\(m)m" : "\(m)m\(s)s"
        } else {
            let h = totalSecs / 3600
            let m = (totalSecs % 3600) / 60
            base = m == 0 ? "\(h)h" : "\(h)h\(m)m"
        }
        return stillRunning ? "\(base)…" : base
    }
}

/// [T-agent-thumbnail-accent] A sub agent's live tool, addressed by the child
/// session it belongs to. `Identifiable` on the block's id so `.sheet(item:)`
/// re-presents when the child moves on to a different tool.
struct ChildToolTarget: Identifiable {
    let sessionId: String
    let block: AssistantBlock
    var id: String { block.toolUseId ?? block.id.uuidString }
}

// MARK: - Claude-style tool detail [T-claude-tool-detail]

/// What a tap on a tool call opens: the call laid out like the Claude app's
/// tool detail — a close button and the tool's name, then "Description",
/// "Command" (or path / arguments) and "Output" as rounded, monospaced,
/// copyable cards. Follows a running call live. The full "Minis Computer"
/// view stays one tap away (top right) and is still what opens directly for
/// the tools whose detail is a live surface (browser, sub agents, questions).
struct ToolDetailRouter: View {
    let data: ToolSheetPresenter.SheetData
    let onBrowserTakeover: (() -> Void)?
    let onTakeoverDone: (() -> Void)?
    @State private var showComputer = false

    static func needsComputer(_ block: AssistantBlock) -> Bool {
        // Failed calls need the full output surface; the Claude diff/image
        // preview can otherwise replace the actual failure with current state.
        if case .failed = block.toolStatus { return true }
        switch block.kind {
        case .browserTool, .delegateTool, .userAskTool: return true
        default: return false
        }
    }

    var body: some View {
        if showComputer || ToolDetailStyle.current == .minis || Self.needsComputer(data.block) {
            ToolLiveSheet(
                toolBlocks: data.toolBlocks,
                initialIdx: data.toolBlocks.firstIndex(where: { $0.id == data.block.id }) ?? 0,
                toolSnapshots: data.toolSnapshots,
                browserPool: data.browserPool,
                onBrowserTakeover: onBrowserTakeover,
                onTakeoverDone: onTakeoverDone
            )
        } else {
            // Half height first, like the call list; drag up for full screen.
            ClaudeToolDetailSheet(block: data.block) { showComputer = true }
                .compatDetents([.medium, .large])
                .compatDragIndicator(.visible)
        }
    }
}

struct ClaudeToolDetailSheet: View {
    @ObservedObject var block: AssistantBlock
    let onOpenComputer: () -> Void
    @Environment(\.presentationMode) private var presentationMode
    @Environment(\.chatSessionId) private var sessionId
    @State private var showRetryConfirmation = false
    @State private var outputImage: UIImage?
    /// [R19.6 P6] Cache-only preview shown while the full-resolution read_image output decodes.
    @State private var outputPreviewImage: UIImage?
    @State private var imageCacheTick = 0

    /// Only a real failed tool_use in an idle turn can be retried here.
    private var canRetryFailedTool: Bool {
        guard case .failed = block.toolStatus, block.toolUseId?.isEmpty == false else { return false }
        switch block.kind {
        case .delegateTool, .userAskTool, .text, .thinking, .info: return false
        default: break
        }
        let isProcessing = sessionId.flatMap { ViewModelCache.shared.get(for: $0)?.isProcessing } ?? false
        return !isProcessing
    }

    private func retryFailedTool() {
        guard canRetryFailedTool, let sid = sessionId,
              let vm = ViewModelCache.shared.get(for: sid) else { return }
        // [T-rerun-append-only] Same append-only AI retry as the capsule and
        // the Minis Computer sheet; no rewind of the transcript.
        if case .rejected = vm.retryFailedToolStepAppended(blockId: block.id) { return }
        presentationMode.wrappedValue.dismiss()
    }

    /// One SwiftUI Text this long already costs noticeable layout time; the
    /// copy button still copies everything.
    static let maxShownChars = 30_000

    private var title: String {
        // [T-claude-skill-mcp]
        if let mcp = ToolCallMeaning.mcpCall(block) {
            return mcp.server.isEmpty ? "MCP" : "MCP · \(mcp.server)"
        }
        if ToolCallMeaning.skillID(block) != nil { return AppLocalized("Skill") }
        switch block.kind {
        case .shellTool: return "Bash"
        case .fileReadTool: return "Read"
        case .fileWriteTool: return "Write"
        case .fileEditTool: return "Edit"
        case .readImageTool: return "Read Image"
        case .memoryTool: return "Memory"
        case .browserTool: return "Browser"
        case .delegateTool: return "Agent"
        default: return AppLocalized("Tool")
        }
    }

    private var descriptionText: String? {
        if let s = block.toolSummary?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty { return s }
        switch block.kind {
        case .shellTool, .fileReadTool, .fileWriteTool, .fileEditTool, .readImageTool:
            return nil  // the input card below already says it
        default:
            let d = block.toolDescription
            return d.isEmpty ? nil : d
        }
    }

    private var inputArgs: [String: Any]? {
        guard let json = block.toolInputArgs, let data = json.data(using: .utf8) else { return nil }
        return try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    }

    /// (label, text) for the input card.
    private var inputCard: (String, String)? {
        switch block.kind {
        case .shellTool(let cmd):
            let c = cmd.isEmpty ? block.toolDescription : cmd
            return c.isEmpty ? nil : (AppLocalized("Command"), c)
        case .fileWriteTool(let p), .fileEditTool(let p):
            return p.isEmpty ? nil : (AppLocalized("File"), p)
        case .fileReadTool(let p), .readImageTool(let p):
            return p.isEmpty ? nil : (AppLocalized("Path"), p)
        default:
            guard let json = block.toolInputArgs, !json.isEmpty else { return nil }
            if let obj = inputArgs,
               let pretty = try? JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted, .sortedKeys]),
               let text = String(data: pretty, encoding: .utf8) {
                return (AppLocalized("Arguments"), text)
            }
            return (AppLocalized("Arguments"), json)
        }
    }

    private var outputText: String {
        var text = block.content
        if case .shellTool(let cmd) = block.kind {
            let prefix = "$ \(cmd)\n"
            if text.hasPrefix(prefix) { text = String(text.dropFirst(prefix.count)) }
        }
        if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
           let failureMessage {
            text = failureMessage.isEmpty ? AppLocalized("Tool Failed") : failureMessage
        }
        return text
    }

    /// [T-claude-edit-row] The numbered diff for a file edit / write.
    private var numberedDiff: [NumberedDiffLine]? {
        switch block.kind {
        case .fileEditTool(let path):
            guard let old = inputArgs?["old_string"] as? String,
                  let new = inputArgs?["new_string"] as? String else { return nil }
            return NumberedDiffLine.build(old: old, new: new, fileText: Self.readFile(path))
        case .fileWriteTool:
            guard let written = block.streamingFileContent ?? (inputArgs?["content"] as? String),
                  !written.isEmpty else { return nil }
            return NumberedDiffLine.build(old: "", new: written, fileText: nil, startLine: 1)
        default:
            return nil
        }
    }

    /// The file as it is now, to place the edit and show context around it.
    /// Linux paths live under the rootfs; device paths are read directly.
    static func readFile(_ path: String) -> String? {
        guard !path.isEmpty else { return nil }
        let linux = RootfsManager.shared.dataPath.appendingPathComponent(String(path.drop(while: { $0 == "/" })))
        for url in [linux, URL(fileURLWithPath: path)] {
            if let data = try? Data(contentsOf: url), data.count < 4_000_000,
               let text = String(data: data, encoding: .utf8) { return text }
        }
        return nil
    }

    private var isRunning: Bool {
        switch block.toolStatus {
        case .streaming, .running: return true
        default: return false
        }
    }

    private var failureMessage: String? {
        if case .failed(let message) = block.toolStatus { return message }
        return nil
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            ScrollView {
                VStack(alignment: .leading, spacing: 22) {
                    statusRow
                    if let d = descriptionText {
                        section(AppLocalized("Description")) {
                            Text(d)
                                .font(.system(size: 16))
                                .foregroundColor(.primary)
                                .compatTextSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(14)
                                .modifier(DetailCardSurface())
                        }
                    }
                    if let card = inputCard {
                        section(card.0) { DetailCodeCard(text: card.1) }
                    }
                    if failureMessage != nil {
                        // Do not substitute a successful-looking diff/image for
                        // a failed call's actual output. The Minis sheet behind
                        // the computer button also keeps the full lazy output.
                        section(AppLocalized("Output")) { DetailCodeCard(text: outputText) }
                    } else if let diff = numberedDiff {
                        // [T-claude-edit-row] The change itself, numbered like an editor.
                        section(AppLocalized("Output")) { NumberedDiffCard(lines: diff) }
                    } else if case .readImageTool = block.kind,
                       let img = outputImage ?? outputPreviewImage {
                        section(AppLocalized("Output")) {
                            Image(uiImage: img)
                                .resizable()
                                .scaledToFit()
                                .clipShape(RoundedRectangle(cornerRadius: 14))
                        }
                    } else if !outputText.isEmpty {
                        section(AppLocalized("Output")) { DetailCodeCard(text: outputText) }
                    }
                }
                .padding(.horizontal, 18)
                .padding(.top, 6)
                .padding(.bottom, 28)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(UIColor.systemBackground))
        // [R19.5] read_image output through ThumbnailCache (full resolution,
        // `.fileDecode` lease) instead of synchronous UIImage(contentsOfFile:).
        .compatTask(id: detailOutputImageLoadID) {
            await loadOutputImageIfNeeded()
        }
        .onReceive(NotificationCenter.default.publisher(for: ThumbnailCache.didChangeNotification)) { _ in
            imageCacheTick &+= 1
        }
        .compatAlert(
            AppLocalized("Retry this step?"),
            isPresented: $showRetryConfirmation,
            message: AppLocalized("Ask the assistant to retry only this failed step using the failure reason. All earlier steps and history stay intact.")) {

            CompatAlertAction(AppLocalized("Cancel"), role: .cancel) {

            }
            CompatAlertAction(AppLocalized("Retry")) {
                retryFailedTool()
            }
        }
    }

    private var detailOutputImageLoadID: String {
        "\(block.id.uuidString)|\(block.imageFilePath ?? "")|\(imageCacheTick)"
    }

    @MainActor
    private func loadOutputImageIfNeeded() async {
        guard case .readImageTool = block.kind, let path = block.imageFilePath,
              !path.isEmpty else {
            outputImage = nil
            outputPreviewImage = nil
            return
        }
        let url = URL(fileURLWithPath: path)
        // [R19.6 P6] Cached small bitmap first; otherwise the output text card.
        outputPreviewImage = cachedSharedThumbnail(for: url)
        outputImage = nil
        let image = await loadSharedFullImage(for: URL(fileURLWithPath: path))
        guard !Task.isCancelled else { return }
        outputImage = image
        if image != nil { outputPreviewImage = nil }
    }

    private var header: some View {
        ZStack {
            Text(title)
                .font(.system(size: 18, weight: .semibold))
                .lineLimit(1)
                .padding(.horizontal, 64)
            HStack {
                Button { presentationMode.wrappedValue.dismiss() } label: {
                    Image(systemName: CompatSymbol.resolve("xmark"))
                        .font(.system(size: 17, weight: .medium))
                        .foregroundColor(.primary)
                        .frame(width: 44, height: 44)
                        .background(Circle().fill(Color(UIColor.secondarySystemBackground)))
                        .overlay(Circle().stroke(Color(UIColor.separator).opacity(0.4), lineWidth: 0.5))
                }
                .buttonStyle(.plain)
                .accessibilityLabel(AppLocalized("Close"))
                Spacer()
                if canRetryFailedTool {
                    Button { showRetryConfirmation = true } label: {
                        Image(systemName: CompatSymbol.resolve("arrow.clockwise"))
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundColor(.red)
                            .frame(width: 44, height: 44)
                            .background(Circle().fill(Color(UIColor.secondarySystemBackground)))
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(LKey("Retry this step"))
                    .accessibilityIdentifier("toolDetailRetryButton")
                }
                Button(action: onOpenComputer) {
                    Image(systemName: CompatSymbol.resolve("desktopcomputer"))
                        .font(.system(size: 16, weight: .medium))
                        .foregroundColor(.primary)
                        .frame(width: 44, height: 44)
                        .background(Circle().fill(Color(UIColor.secondarySystemBackground)))
                }
                .buttonStyle(.plain)
                .accessibilityLabel(AppLocalized("Minis Computer"))
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, 14)
        .padding(.bottom, 10)
    }

    @ViewBuilder
    private var statusRow: some View {
        if isRunning {
            HStack(spacing: 8) {
                ProgressView()
                Text(AppLocalized("Running"))
                    .font(.system(size: 14))
                    .foregroundColor(.secondary)
            }
        } else if let message = failureMessage {
            Text(message.isEmpty ? AppLocalized("Tool Failed") : message)
                .font(.system(size: 14))
                .foregroundColor(.red)
                .compatTextSelection(.enabled)
        } else if let duration = block.toolDuration {
            Text(ToolGroupRowView.durationText(duration))
                .font(.system(size: 14))
                .foregroundColor(.secondary)
        }
    }

    private func section<Content: View>(_ label: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(label)
                .font(.system(size: 15))
                .foregroundColor(.secondary)
            content()
        }
    }
}

/// Rounded card surface shared by the detail cards.
private struct DetailCardSurface: ViewModifier {
    func body(content: Content) -> some View {
        content
            .background(RoundedRectangle(cornerRadius: 14).fill(Color(UIColor.secondarySystemBackground)))
            .overlay(RoundedRectangle(cornerRadius: 14).stroke(Color(UIColor.separator).opacity(0.35), lineWidth: 0.5))
    }
}

/// Monospaced, selectable text with a copy button in the top right corner.
private struct DetailCodeCard: View {
    let text: String
    @State private var copied = false

    var body: some View {
        let shown = text.count > ClaudeToolDetailSheet.maxShownChars
            ? String(text.prefix(ClaudeToolDetailSheet.maxShownChars)) + "\n…"
            : text
        ZStack(alignment: .topTrailing) {
            Text(verbatim: shown)
                // [T-tool-doc-contrast] Slightly larger type / looser leading for
                // long READMEs and tool output; surface + text are system adaptive.
                .font(.system(size: 15, design: .monospaced))
                .foregroundColor(ChatColors.documentCardText)
                .lineSpacing(4)
                .compatTextSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.vertical, 14)
                .padding(.leading, 14)
                .padding(.trailing, 44)
            Button {
                UIPasteboard.general.string = text
                copied = true
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { copied = false }
            } label: {
                Image(systemName: CompatSymbol.resolve(copied ? "checkmark" : "doc.on.doc"))
                    .font(.system(size: 15))
                    .foregroundColor(copied ? .green : .secondary)
                    .frame(width: 40, height: 40)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(AppLocalized("Copy"))
        }
        .modifier(DetailCardSurface())
    }
}

/// An edit's old and new text as removed / added lines.
private struct DetailDiffCard: View {
    let old: String
    let new: String

    var body: some View {
        let removed = old.components(separatedBy: "\n").prefix(1500)
        let added = new.components(separatedBy: "\n").prefix(1500)
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(removed.enumerated()), id: \.offset) { _, line in
                diffLine("- " + line, color: .red)
            }
            ForEach(Array(added.enumerated()), id: \.offset) { _, line in
                diffLine("+ " + line, color: .green)
            }
        }
        .padding(.vertical, 10)
        .compatTextSelection(.enabled)
        .modifier(DetailCardSurface())
    }

    private func diffLine(_ text: String, color: Color) -> some View {
        Text(verbatim: text)
            .font(.system(size: 13, design: .monospaced))
            .foregroundColor(color)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 14)
            .padding(.vertical, 1)
            .background(color.opacity(0.08))
    }
}


/// [T-claude-tool-detail] Card surface for the Minis Computer view, matching
/// the tool detail's cards.
private struct ComputerCardSurface: ViewModifier {
    func body(content: Content) -> some View {
        content
            .background(RoundedRectangle(cornerRadius: 14).fill(Color(UIColor.secondarySystemBackground)))
            .clipShape(RoundedRectangle(cornerRadius: 14))
            .overlay(RoundedRectangle(cornerRadius: 14).stroke(Color(UIColor.separator).opacity(0.35), lineWidth: 0.5))
    }
}


/// [T-claude-tool-detail] Which view a tap on a tool call opens (Settings →
/// Appearance → Tool Calls): the original Minis Computer, or the Claude-style
/// detail with the Minis Computer behind its top-right button.
enum ToolDetailStyle: String, CaseIterable {
    case minis
    case claude

    static let key = "chat.toolDetailStyle"

    static var current: ToolDetailStyle {
        UserDefaults.standard.string(forKey: key).flatMap(ToolDetailStyle.init(rawValue:)) ?? .minis
    }
}

/// [T-claude-tool-detail] The Minis Computer's look: the original black
/// terminal and dark cards, or light rounded cards matching the tool detail.
enum ComputerViewStyle: String, CaseIterable {
    case classic
    case cards

    static let key = "chat.computerViewStyle"

    static var current: ComputerViewStyle {
        UserDefaults.standard.string(forKey: key).flatMap(ComputerViewStyle.init(rawValue:)) ?? .classic
    }
}

/// The non-shell text card in either Minis Computer style.
private struct ComputerTextCardStyle: ViewModifier {
    func body(content: Content) -> some View {
        if ComputerViewStyle.current == .cards {
            content
                .modifier(ComputerCardSurface())
                .padding(.horizontal, 16)
        } else {
            // [T-tool-doc-contrast] Was `Color(white: 0.12)` in both appearances:
            // fine for the dark directory/terminal look, unreadable in light mode
            // (black label text on a near-black card). Follow the system scheme.
            content
                .background(RoundedRectangle(cornerRadius: 10).fill(ChatColors.documentCardBg))
                .clipShape(RoundedRectangle(cornerRadius: 10))
                .overlay(RoundedRectangle(cornerRadius: 10).stroke(ChatColors.documentCardBorder, lineWidth: 0.5))
                .padding(.horizontal, 12)
        }
    }
}


// MARK: - Numbered diff [T-claude-edit-row]

struct NumberedDiffLine: Identifiable {
    enum Kind { case context, added, removed }
    let id: Int
    let number: Int?
    let kind: Kind
    let text: String

    static let contextLines = 3
    static let maxLines = 2000

    /// Lines for an edit that replaced `old` with `new`. With the current file
    /// text the edit is located (where `new` now sits) and shown with line
    /// numbers and a few lines of context; without it, unnumbered.
    static func build(old: String, new: String, fileText: String?, startLine: Int? = nil) -> [NumberedDiffLine] {
        let oldLines = old.isEmpty ? [] : old.components(separatedBy: "\n")
        let newLines = new.isEmpty ? [] : new.components(separatedBy: "\n")
        var start = startLine
        var fileLines: [String] = []
        if start == nil, let fileText, !new.isEmpty, let range = fileText.range(of: new) {
            start = fileText[..<range.lowerBound].components(separatedBy: "\n").count
            fileLines = fileText.components(separatedBy: "\n")
        }
        var out: [NumberedDiffLine] = []
        func add(_ number: Int?, _ kind: Kind, _ text: String) {
            guard out.count < maxLines else { return }
            out.append(NumberedDiffLine(id: out.count, number: number, kind: kind, text: text))
        }
        if let s = start, !fileLines.isEmpty {
            let before = max(1, s - contextLines)
            for n in before..<s where n - 1 < fileLines.count { add(n, .context, fileLines[n - 1]) }
        }
        for (i, line) in oldLines.enumerated() { add(start.map { $0 + i }, .removed, line) }
        for (i, line) in newLines.enumerated() { add(start.map { $0 + i }, .added, line) }
        if let s = start, !fileLines.isEmpty {
            let afterStart = s + newLines.count
            let afterEnd = min(fileLines.count, afterStart + contextLines - 1)
            if afterStart <= afterEnd {
                for n in afterStart...afterEnd { add(n, .context, fileLines[n - 1]) }
            }
        }
        return out
    }
}

/// Editor-like diff: line numbers, green "+" rows with a bar on the left,
/// red "-" rows, plain context rows.
struct NumberedDiffCard: View {
    let lines: [NumberedDiffLine]
    @State private var copied = false

    var body: some View {
        let width = CGFloat(max(2, String(lines.compactMap(\.number).max() ?? 0).count)) * 9 + 14
        VStack(alignment: .leading, spacing: 0) {
            ForEach(lines) { line in
                HStack(alignment: .top, spacing: 8) {
                    Text(verbatim: line.number.map { (line.kind == .context ? "" : (line.kind == .added ? "+" : "-")) + String($0) }
                         ?? (line.kind == .added ? "+" : line.kind == .removed ? "-" : ""))
                        .foregroundColor(.secondary)
                        .frame(width: width + 8, alignment: .trailing)
                    Text(verbatim: line.text.isEmpty ? " " : line.text)
                        .foregroundColor(.primary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .font(.system(size: 13, design: .monospaced))
                .padding(.vertical, 2)
                .padding(.trailing, 10)
                .background(background(line.kind))
                .overlay(Rectangle().fill(bar(line.kind)).frame(width: 3), alignment: .leading)
            }
        }
        .padding(.vertical, 6)
        .compatTextSelection(.enabled)
        .background(RoundedRectangle(cornerRadius: 14).fill(Color(UIColor.secondarySystemBackground)))
        .clipShape(RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).stroke(Color(UIColor.separator).opacity(0.35), lineWidth: 0.5))
    }

    private func background(_ kind: NumberedDiffLine.Kind) -> Color {
        switch kind {
        case .added: return Color.green.opacity(0.12)
        case .removed: return Color.red.opacity(0.12)
        case .context: return .clear
        }
    }

    private func bar(_ kind: NumberedDiffLine.Kind) -> Color {
        switch kind {
        case .added: return .green
        case .removed: return .red
        case .context: return .clear
        }
    }
}

// MARK: - Turn diff [T-turn-diff]

/// The files a reply changed (successful file_edit / file_write calls),
/// grouped by path in first-touched order. Shown at the end of the reply in
/// the Claude tool-call style as "Diff +N -M"; a tap lists every change.
enum TurnDiff {
    struct FileChange: Identifiable {
        var id: String { path }
        let path: String
        var blocks: [AssistantBlock]
        var added: Int
        var removed: Int
    }

    private static func changedPath(_ block: AssistantBlock) -> String? {
        guard case .success = block.toolStatus else { return nil }
        switch block.kind {
        case .fileEditTool(let p), .fileWriteTool(let p): return p.isEmpty ? nil : p
        default: return nil
        }
    }

    /// Cheap check for the snapshot (no argument parsing).
    static func hasChanges(_ blocks: [AssistantBlock]) -> Bool {
        blocks.contains { changedPath($0) != nil }
    }

    /// Whether `message` shows the diff summary at its end.
    static func showsSummary(_ message: ChatMessage, isActive: Bool) -> Bool {
        ToolCallStyle.current == .claude && !isActive && hasChanges(message.blocks)
    }

    static func changes(_ blocks: [AssistantBlock]) -> [FileChange] {
        var order: [String] = []
        var byPath: [String: FileChange] = [:]
        for block in blocks {
            guard let path = changedPath(block) else { continue }
            let counts = EditDiffStats.counts(block)
            if var change = byPath[path] {
                change.blocks.append(block)
                change.added += counts.added
                change.removed += counts.removed
                byPath[path] = change
            } else {
                order.append(path)
                byPath[path] = FileChange(path: path, blocks: [block], added: counts.added, removed: counts.removed)
            }
        }
        return order.compactMap { byPath[$0] }
    }

    /// Numbered diff lines for one change call. Main actor: reads the file
    /// through the detail sheet's helper.
    @MainActor
    static func lines(_ block: AssistantBlock) -> [NumberedDiffLine] {
        let args = EditDiffStats.args(block)
        switch block.kind {
        case .fileEditTool(let path):
            return NumberedDiffLine.build(old: args?["old_string"] as? String ?? "",
                                          new: args?["new_string"] as? String ?? "",
                                          fileText: ClaudeToolDetailSheet.readFile(path))
        case .fileWriteTool:
            let written = block.streamingFileContent ?? (args?["content"] as? String) ?? ""
            return NumberedDiffLine.build(old: "", new: written, fileText: nil, startLine: 1)
        default:
            return []
        }
    }
}

/// "Diff  +138 -116" — the reply's file changes in one chip.
struct TurnDiffChip: View {
    let changes: [TurnDiff.FileChange]

    var body: some View {
        let added = changes.reduce(0) { $0 + $1.added }
        let removed = changes.reduce(0) { $0 + $1.removed }
        Button {
            let snapshot = changes
            TopSheetPresenter.present { close in
                TurnDiffSheet(changes: snapshot, onClose: close)
            }
        } label: {
            HStack(spacing: 8) {
                Text(AppLocalized("Diff"))
                    .foregroundColor(ChatColors.primaryText)
                Text(verbatim: "+\(added)")
                    .foregroundColor(.green)
                Text(verbatim: "-\(removed)")
                    .foregroundColor(.red)
            }
            .font(.system(size: 14, weight: .medium))
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .background(Capsule().fill(Color(UIColor.systemBackground)))
            .overlay(Capsule().stroke(Color(UIColor.separator).opacity(0.5), lineWidth: 0.5))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(AppLocalized("Diff"))
    }
}

/// Every file a reply changed, each with its numbered diffs.
struct TurnDiffSheet: View {
    let changes: [TurnDiff.FileChange]
    let onClose: () -> Void

    var body: some View {
        let added = changes.reduce(0) { $0 + $1.added }
        let removed = changes.reduce(0) { $0 + $1.removed }
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Button(action: onClose) {
                    Image(systemName: CompatSymbol.resolve("xmark"))
                        .font(.system(size: 16, weight: .medium))
                        .foregroundColor(.primary)
                        .frame(width: 40, height: 40)
                        .background(Circle().fill(Color(UIColor.secondarySystemBackground)))
                }
                .buttonStyle(.plain)
                .accessibilityLabel(AppLocalized("Close"))
                VStack(alignment: .leading, spacing: 2) {
                    Text(AppLocalized("Diff"))
                        .font(.system(size: 17, weight: .semibold))
                    HStack(spacing: 6) {
                        Text(AppLocalized("\(changes.count) files"))
                            .foregroundColor(.secondary)
                        Text(verbatim: "+\(added)").foregroundColor(.green)
                        Text(verbatim: "-\(removed)").foregroundColor(.red)
                    }
                    .font(.system(size: 13))
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 16)
            .padding(.top, 16)
            .padding(.bottom, 8)

            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    ForEach(changes) { change in
                        VStack(alignment: .leading, spacing: 8) {
                            HStack(spacing: 6) {
                                Text(verbatim: (change.path as NSString).lastPathComponent)
                                    .font(.system(size: 14, weight: .semibold, design: .monospaced))
                                    .foregroundColor(.primary)
                                    .lineLimit(1)
                                Text(verbatim: (change.path as NSString).deletingLastPathComponent)
                                    .font(.system(size: 12, design: .monospaced))
                                    .foregroundColor(.secondary)
                                    .lineLimit(1)
                                    .truncationMode(.head)
                                Spacer(minLength: 4)
                                Text(verbatim: "+\(change.added)").foregroundColor(.green)
                                Text(verbatim: "-\(change.removed)").foregroundColor(.red)
                            }
                            .font(.system(size: 13, weight: .medium))
                            ForEach(change.blocks, id: \.id) { block in
                                let lines = TurnDiff.lines(block)
                                if !lines.isEmpty {
                                    NumberedDiffCard(lines: lines)
                                }
                            }
                        }
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
            }
        }
        .background(Color(UIColor.systemBackground).edgesIgnoringSafeArea(.all))
    }
}
