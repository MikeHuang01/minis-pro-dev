import SwiftUI
import Combine

/// [T-tool-group-collapse] Settings switch for folding runs of tool calls.
/// Read straight from UserDefaults rather than through @AppStorage: the
/// reader is a per-block view rebuilt constantly, and one KVO observer per
/// block buys nothing — flipping the switch applies on the next render.
enum ToolGroupCollapse {
    static let defaultsKey = "chat.collapseToolRuns"
    static var isEnabled: Bool { UserDefaults.standard.bool(forKey: defaultsKey) }
}

// MARK: - Assistant Block View (individual block — isolated invalidation)

struct AssistantBlockView: View {
    @ObservedObject var block: AssistantBlock
    @ObservedObject var message: ChatMessage
    let isActiveMessage: Bool
    var commandStartTime: Date?
    var onStop: (() -> Void)?
    var onTapBlank: ((CGPoint) -> Void)?
    /// [#414] Asked at tap time whether this block is the text block the usage
    /// capsule sits under; when set, blank taps only count in its last lines.
    var blankTapEligible: (() -> Bool)? = nil
    var onShareMessages: (() -> Void)?
    /// [T-selection-menu-minis-tts] Selection-menu read-aloud hooks, plumbed
    /// down to SelectableMarkdownView (nil for non-text or streaming contexts).
    var onReadAloud: (() -> Void)?
    var onSpeakText: ((String) -> Void)?
    var browserPool: BrowserTabPool?
    var toolSnapshots: [ToolSnapshotItem] = []
    @Binding var highlightedBlockId: UUID?
    @Binding var detailBlock: AssistantBlock?
    private var isHighlighted: Bool { highlightedBlockId == block.id }
    /// [T-tool-group-collapse] Expanded state of the folded run this block
    /// owns (only meaningful on the first block of a run).
    @State private var isToolRunExpanded = false

    var body: some View {
        Group {
            // [T-tool-group-collapse] With the feature on, the FIRST block of a
            // run of consecutive tool calls renders the whole run (summary row +
            // optional detail rows); every other block in the run renders
            // nothing, so the run occupies one row instead of N.
            if ToolGroupCollapse.isEnabled, let run = toolRun, run.blocks.count > 1 {
                if run.isFirst { toolRunRow(run) }
            } else {
                blockBody
            }
        }
    }

    @ViewBuilder
    private var blockBody: some View {
        switch block.kind {
        case .text:
            if !block.content.isEmpty {
                textBlockView
                    .padding(.vertical, 2)
                    .background(
                        RoundedRectangle(cornerRadius: 8)
                            .fill(ChatColors.accent.opacity(isHighlighted ? 0.10 : 0))
                    )
            }
        case .thinking:
            ThinkingBlockView(
                block: block,
                isStreaming: isActiveMessage && message.blocks.last?.id == block.id
            )
            .padding(.vertical, 2)
        case .shellTool:
            if ToolCallStyle.current == .claude, ToolCallMeaning.isTodo(block) {
                ClaudeTodoRow(block: block)
            } else if ToolCallStyle.current == .claude, let skill = ToolCallMeaning.skillName(block) {
                ClaudeSkillRow(block: block, name: skill, detailBlock: $detailBlock)
            } else {
            ToolCapsuleView(block: block, icon: "terminal", accentColor: .green,
                            commandStartTime: commandStartTime, onStop: onStop, browserPool: browserPool,
                            toolSnapshots: toolSnapshots, detailBlock: $detailBlock)
            }
        case .fileReadTool:
            if ToolCallStyle.current == .claude, let skill = ToolCallMeaning.skillName(block) {
                ClaudeSkillRow(block: block, name: skill, detailBlock: $detailBlock)
            } else {
                ToolCapsuleView(block: block, icon: "doc.text", accentColor: Color.compatCyan,
                                commandStartTime: commandStartTime, onStop: onStop,
                                toolSnapshots: toolSnapshots, detailBlock: $detailBlock)
            }
        case .fileWriteTool:
            if ToolCallStyle.current == .claude {
                ClaudeEditRow(block: block, detailBlock: $detailBlock)
            } else {
                ToolCapsuleView(block: block, icon: "doc.text.fill", accentColor: .blue,
                                commandStartTime: commandStartTime, onStop: onStop,
                                toolSnapshots: toolSnapshots, detailBlock: $detailBlock)
            }
        case .fileEditTool:
            if ToolCallStyle.current == .claude {
                ClaudeEditRow(block: block, detailBlock: $detailBlock)
            } else {
                ToolCapsuleView(block: block, icon: "square.and.pencil", accentColor: .orange,
                                commandStartTime: commandStartTime, onStop: onStop,
                                toolSnapshots: toolSnapshots, detailBlock: $detailBlock)
            }
        case .browserTool:
            ToolCapsuleView(block: block, icon: "globe", accentColor: .blue,
                            commandStartTime: commandStartTime, onStop: onStop, browserPool: browserPool,
                            toolSnapshots: toolSnapshots, detailBlock: $detailBlock)
        case .readImageTool:
            ToolCapsuleView(block: block, icon: "photo", accentColor: .purple,
                            commandStartTime: commandStartTime, onStop: onStop,
                            toolSnapshots: toolSnapshots, detailBlock: $detailBlock)
        case .memoryTool:
            ToolCapsuleView(block: block, icon: "brain.head.profile", accentColor: .pink,
                            commandStartTime: commandStartTime, onStop: onStop,
                            toolSnapshots: toolSnapshots, detailBlock: $detailBlock)
        case .userAskTool:
            // [T-user-ask] The interactive question card.
            UserAskCardView(block: block)
        case .delegateTool:
            if ToolCallStyle.current == .claude {
                // [T-claude-agent-row] Plain rows in the Claude tool-call style.
                if let summary = HelperBlockInfo.controlSummary(block) {
                    ClaudeAgentControlRow(block: block, summary: summary, detailBlock: $detailBlock)
                } else {
                    ClaudeAgentRow(block: block, detailBlock: $detailBlock)
                }
            } else if HelperBlockInfo.controlSummary(block) != nil {
                // [T-subagent-control-capsule] A status / steer / cancel /
                // resume call is the model operating on its own sub agents —
                // a tool call like any other, so it gets the ordinary tool
                // capsule rather than a bespoke row.
                //
                // The first cut was a centred grey line. It read as a section
                // divider rather than an action, said nothing about WHAT was
                // sent, could not be opened, and its own vertical padding made
                // it taller than the capsules around it. The shared capsule
                // fixes all four at once: same metrics as every other tool, a
                // tappable detail sheet carrying the full arguments and result,
                // and the sub agent accent so it still reads as agent work.
                ToolCapsuleView(block: block, icon: "slider.horizontal.3",
                                accentColor: HelperAccent.color,
                                commandStartTime: commandStartTime, onStop: onStop,
                                toolSnapshots: toolSnapshots, detailBlock: $detailBlock)
            } else {
                // [T-p2-helper-block-render] Own view: status / tier / elapsed /
                // summary instead of the generic capsule's raw content.
                HelperBlockView(block: block, detailBlock: $detailBlock)
            }
        case .info:
            // Reason lines (⚠️, the middle elided past nine) then the final
            // switched line. [T-in-chat-search] Shared with the search, which
            // must see exactly these lines.
            let lines = ChatSearchDisplayText.infoLines(block.content)
            let displayReasons = lines.reasons
            let switchedLine = lines.switched
            VStack(alignment: .leading, spacing: 3) {
                ForEach(Array(displayReasons.enumerated()), id: \.offset) { i, line in
                    SearchHighlightText(line, blockId: block.id, field: .line(i), messageId: message.id)
                        .font(.system(size: 10))
                        .foregroundColor(ChatColors.primaryText.opacity(0.45))
                        .lineLimit(2)
                }
                if let switchedLine {
                    HStack(spacing: 5) {
                        Image(systemName: CompatSymbol.resolve("arrow.triangle.2.circlepath"))
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundColor(.orange.opacity(0.8))
                        SearchHighlightText(switchedLine, blockId: block.id, field: .title, messageId: message.id)
                            .font(.system(size: 11, weight: .medium))
                            .foregroundColor(ChatColors.primaryText.opacity(0.75))
                            .lineLimit(2)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .background(Color.orange.opacity(0.08))
            .clipShape(RoundedRectangle(cornerRadius: 8))
            .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.orange.opacity(0.14), lineWidth: 0.5))
            .contextMenu {
                Button {
                    UIPasteboard.general.string = block.content
                } label: {
                    Label(LKey("Copy Error"), systemImage: CompatSymbol.resolve("doc.on.doc"))
                }
            }
        }
    }

    @ViewBuilder
    private var textBlockView: some View {
        markdownView
    }

    private var markdownView: some View {
        SelectableMarkdownView(
            markdown: block.content,
            cachedContent: block.cachedMarkdown,
            cachedAttributedString: block.cachedAttributedString,
            messageId: message.id,
            blockId: block.id,
            onTapBlank: onTapBlank,
            blankTapEligible: blankTapEligible,
            onShareMessages: onShareMessages,
            onReadAloud: onReadAloud,
            onSpeakText: onSpeakText
        )
        .fixedSize(horizontal: false, vertical: true)
        .modifier(MinisOpenURLHandler())
    }

    // MARK: - Tool-run folding  [T-tool-group-collapse]

    /// One run of consecutive tool blocks, as seen from a block inside it.
    private struct ToolRun {
        let isFirst: Bool
        let blocks: [AssistantBlock]
    }

    /// The run of consecutive tool blocks this block belongs to, or nil when
    /// this block is not a tool call at all.
    private var toolRun: ToolRun? {
        guard block.toolStatus != nil else { return nil }
        let all = message.blocks
        guard let idx = all.firstIndex(where: { $0.id == block.id }) else { return nil }
        var start = idx
        while start > 0 && all[start - 1].toolStatus != nil { start -= 1 }
        var end = idx
        while end + 1 < all.count && all[end + 1].toolStatus != nil { end += 1 }
        return ToolRun(isFirst: idx == start, blocks: Array(all[start...end]))
    }

    @ViewBuilder
    private func toolRunRow(_ run: ToolRun) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Button {
                withAnimation(.easeInOut(duration: 0.16)) { isToolRunExpanded.toggle() }
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: CompatSymbol.resolve("square.stack.3d.up"))
                        .font(.system(size: 11, weight: .medium))
                        .foregroundColor(.secondary)
                    Text(toolRunSummary(run))
                        .font(.system(size: 12, weight: .medium))
                        .foregroundColor(ChatColors.primaryText.opacity(0.8))
                        .lineLimit(1)
                    Spacer(minLength: 0)
                    Image(systemName: CompatSymbol.resolve(isToolRunExpanded ? "chevron.up" : "chevron.down"))
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundColor(.secondary)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(ChatColors.primaryText.opacity(0.05))
                .clipShape(Capsule())
                .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text(toolRunSummary(run)))

            if isToolRunExpanded {
                VStack(alignment: .leading, spacing: 3) {
                    ForEach(run.blocks) { b in
                        Button { detailBlock = b } label: {
                            HStack(spacing: 8) {
                                Image(systemName: CompatSymbol.resolve(toolRunIcon(b)))
                                    .font(.system(size: 10))
                                    .foregroundColor(.secondary)
                                    .frame(width: 16)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(toolRunTitle(b))
                                        .font(.system(size: 12))
                                        .foregroundColor(ChatColors.primaryText)
                                        .lineLimit(1)
                                    if case .failed = b.toolStatus {
                                        Text(ToolFoldPlanner.wireName(b))
                                            .font(.system(size: 11, weight: .medium))
                                            .foregroundColor(.red)
                                        Text(ToolCapsuleView.failureReason(b) ?? AppLocalized("Tool Failed"))
                                            .font(.system(size: 11))
                                            .foregroundColor(.red)
                                            .lineLimit(1)
                                    }
                                }
                                Spacer(minLength: 0)
                                if let d = b.toolDuration, d >= 0.1 {
                                    Text(String(format: "%.1fs", d))
                                        .font(.system(size: 10, design: .monospaced))
                                        .foregroundColor(.secondary)
                                }
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .padding(.horizontal, 10)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// "运行了 N 个工具 · 12.3s" — the elapsed half is dropped when no block
    /// reported a duration (fast, non-shell tools).
    private func toolRunSummary(_ run: ToolRun) -> String {
        var text = String(format: AppLocalized("%d tool calls"), run.blocks.count)
        let total = run.blocks.reduce(0.0) { $0 + ($1.toolDuration ?? 0) }
        if total >= 0.1 { text += String(format: " · %.1fs", total) }
        return text
    }

    private func toolRunTitle(_ b: AssistantBlock) -> String {
        if let summary = b.toolSummary, !summary.isEmpty { return summary }
        return b.toolDescription
    }

    private func toolRunIcon(_ b: AssistantBlock) -> String {
        switch b.kind {
        case .shellTool:     return "terminal"
        case .fileReadTool:  return "doc.text"
        case .fileWriteTool: return "doc.text.fill"
        case .fileEditTool:  return "square.and.pencil"
        case .browserTool:   return "globe"
        case .readImageTool: return "photo"
        case .memoryTool:    return "brain.head.profile"
        case .delegateTool:  return "slider.horizontal.3"
        case .userAskTool:   return "questionmark.bubble"
        case .text, .thinking, .info: return "wrench.and.screwdriver"
        }
    }

}

// MARK: - Shimmer Overlay (continuous diagonal shine via offset animation)

/// A diagonal shimmer band that sweeps from top-leading to bottom-trailing.
/// Uses a single stable gradient with an animated offset rather than rebuilding
/// gradient stops every frame — avoids a CAGradientLayer colorspace teardown
/// race during CATransaction flush (EXC_BAD_ACCESS at encode_colorspace).
struct ShimmerOverlay: View {
    @Environment(\.colorScheme) private var colorScheme
    @State private var offsetX: CGFloat = -1.0

    private var peakOpacity: CGFloat {
        colorScheme == .light ? 0.75 : 0.25
    }

    private func bell(_ x: CGFloat) -> CGFloat {
        exp(-4.5 * x * x)
    }

    private var stableStops: [Gradient.Stop] {
        let stepCount = 12
        let bandRadius: CGFloat = 0.40
        let center: CGFloat = 0.5
        var stops: [Gradient.Stop] = []
        stops.append(.init(color: .white.opacity(0), location: 0))
        for i in 0...stepCount {
            let frac = CGFloat(i) / CGFloat(stepCount)
            let pos = center - bandRadius + frac * bandRadius * 2.0
            let dist = (pos - center) / bandRadius
            let alpha = bell(dist) * peakOpacity
            stops.append(.init(color: .white.opacity(Double(alpha)), location: pos))
        }
        stops.append(.init(color: .white.opacity(0), location: 1))
        return stops
    }

    var body: some View {
        GeometryReader { geo in
            let diag = geo.size.width + geo.size.height
            Rectangle()
                .fill(
                    LinearGradient(
                        stops: stableStops,
                        startPoint: UnitPoint(x: 0, y: 1),
                        endPoint: UnitPoint(x: 1, y: 0)
                    )
                )
                .frame(width: diag, height: geo.size.height)
                .offset(x: offsetX * geo.size.width)
                .onAppear {
                    withAnimation(
                        .linear(duration: 2.8)
                        .repeatForever(autoreverses: false)
                    ) {
                        offsetX = 1.0
                    }
                }
        }
        .clipped()
    }
}

// MARK: - Tool Capsule View (unified pill for all tool types)

struct ToolCapsuleView: View {
    @ObservedObject var block: AssistantBlock
    let icon: String
    let accentColor: Color
    var commandStartTime: Date?
    var onStop: (() -> Void)?
    var browserPool: BrowserTabPool?
    var toolSnapshots: [ToolSnapshotItem] = []
    @Binding var detailBlock: AssistantBlock?
    @State private var dotsActive = false
    /// [T-tool-bg-suspended-hint] Drives the background-suspension info alert.
    @State private var showBgHintAlert = false
    /// [T-ios-memory-write-revoke] Confirmation + result alerts for undoing a
    /// memory_write straight from the tool capsule's long-press menu.
    @State private var showRevokeMemoryAlert = false
    @State private var revokeMemoryResult: String?
    @State private var showRevokeMemoryResultAlert = false
    /// [T-rerun-append-only] Confirmation before asking the model to retry a
    /// failed step; nothing is rewound, the retry is a new appended turn.
    @State private var showRetryConfirmation = false
    @ObservedObject private var keepAlive = BackgroundKeepAliveManager.shared

    /// Show the yellow ⓘ hint only when this tool was flagged as background-
    /// suspended AND enhanced background isn't already effective (nothing to
    /// suggest if it's on). Mirrors the BackgroundInterruptionTracker gate.
    private var showBgSuspendedHint: Bool {
        block.wasBackgroundSuspended && !keepAlive.enhancedBackgroundEffective
    }
    /// [T-bka-continued-hint] The ⓘ is about a slow continued-task period,
    /// not a suspension (read when the published flag re-renders the view).
    private var bgHintRanSlowly: Bool {
        ContinuedRunHintStore.blockIds.contains(block.id)
    }
    /// [T-ios-retry-hide-when-processing] Used to suppress the "Re-run From
    /// Here" long-press menu item while the agent loop is busy — tapping it
    /// mid-run would corrupt the in-flight processing state.
    @EnvironmentObject private var vm: AIChatViewModel

    /// [T-ios-memory-write-revoke] Whether this block is a `memory_write` that
    /// carries input args at all — the cheap check that decides whether the Undo
    /// menu item is offered. Deliberately does NOT parse the JSON: this feeds
    /// `ToolMenuKey`, which is rebuilt on every eager body pass, and re-running
    /// `JSONSerialization` there is exactly the per-frame work the menu gate
    /// exists to avoid. Other tools and `memory_get` never match.
    private var isRevocableMemoryWrite: Bool {
        guard case .memoryTool(let action) = block.kind, action == "memory_write" else { return false }
        guard let args = block.toolInputArgs else { return false }
        return !args.isEmpty
    }

    /// The text this block wrote to memory. Parsed lazily — only when the menu
    /// item is actually tapped — same treatment as `toolDetailsClipboard`.
    /// Nil when the args carry no non-empty `content` (e.g. a malformed or
    /// still-streaming tool call), which the confirm action treats as a no-op.
    private var memoryWriteContent: String? {
        guard case .memoryTool(let action) = block.kind, action == "memory_write" else { return nil }
        return MemoryWriteRevoker.writtenContent(fromToolInputArgs: block.toolInputArgs)
    }

    /// Display text: prefer LLM-generated toolSummary, fall back to toolDescription.
    /// [T-subagent-control-capsule] A control call describes itself from the
    /// action it performed ("Resumed 2 sub agent(s)"), which is the whole
    /// point of the row. Its `tool_title` names the RUN it acted on, so
    /// preferring the summary here would label three different operations
    /// on the same sub agent identically.
    /// [T-in-chat-search] Defined once in ChatSearchDisplayText, which the
    /// search reads too.
    private var displayText: String {
        ChatSearchDisplayText.toolCapsule(block)
    }

    /// [T-in-chat-search] The message this capsule belongs to (set by the
    /// list cell), so its line can carry search highlights.
    @Environment(\.chatSearchMessageId) private var searchMessageId
    @Environment(\.chatSearchHighlights) private var searchHighlights

    /// [T-ios-tool-bubble-longpress-menu] Human-readable, paste-back-able
    /// dump of this tool call + its result for the "Copy Tool Details"
    /// menu action. Pulls tool name from the block kind, the input JSON
    /// from toolInputArgs (pretty-printed when it parses), and the result
    /// text + status from the block's content / toolStatus (with the
    /// snapshot text as a fallback source).
    private var toolDetailsClipboard: String {
        // Tool name from the block kind.
        let toolName: String
        switch block.kind {
        case .shellTool:     toolName = "shell_execute"
        case .fileReadTool:  toolName = "file_read"
        case .fileWriteTool: toolName = "file_write"
        case .fileEditTool:  toolName = "file_edit"
        case .browserTool:   toolName = "browser_use"
        case .readImageTool: toolName = "read_image"
        case .memoryTool:    toolName = "memory"
        case .delegateTool:  toolName = SubAgentDefinition.toolName
        case .userAskTool:   toolName = UserAskTool.name
        case .text, .thinking, .info: toolName = "unknown"
        }

        // Pretty-print the input JSON when possible; otherwise emit raw.
        let inputBlock: String
        if let raw = block.toolInputArgs, !raw.isEmpty {
            if let data = raw.data(using: .utf8),
               let obj = try? JSONSerialization.jsonObject(with: data),
               let pretty = try? JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted, .sortedKeys]),
               let prettyStr = String(data: pretty, encoding: .utf8) {
                inputBlock = prettyStr
            } else {
                inputBlock = raw
            }
        } else {
            inputBlock = "(no input captured)"
        }

        // Result text: prefer the live block content, fall back to the
        // snapshot text matched by toolUseId.
        var resultText = block.content
        if resultText.isEmpty, let tuId = block.toolUseId,
           let snap = toolSnapshots.first(where: { $0.id == tuId }) {
            resultText = snap.snapshot.text ?? ""
        }
        let hasScreenshot = block.imageFilePath != nil
            || (block.toolUseId.flatMap { tuId in toolSnapshots.first(where: { $0.id == tuId }) }?.snapshot.type == .image)

        // Status string.
        let statusStr: String
        switch block.toolStatus {
        case .success:   statusStr = "success"
        case .failed:    statusStr = "failed"
        case .cancelled: statusStr = "cancelled"
        case .running:   statusStr = "running"
        case .streaming: statusStr = "streaming"
        case .none:      statusStr = "unknown"
        }

        var resultMeta = "(\(resultText.count) chars, \(statusStr)"
        if hasScreenshot { resultMeta += ", screenshot" }
        resultMeta += ")"

        return """
        ## Tool Call
        name: \(toolName)
        id: \(block.toolUseId ?? "(none)")
        input:
        \(inputBlock)

        ## Tool Result
        \(resultMeta)
        \(resultText)
        """
    }

    private var isStreaming: Bool {
        if case .streaming = block.toolStatus { return true }
        return false
    }

    private var isActive: Bool {
        switch block.toolStatus {
        case .streaming, .running: return true
        default: return false
        }
    }

    /// One short token for the pill: "62% · 1.1 MB/s", or "12s" for commands
    /// that never report a percentage (apk, silent daemons).
    static func compactProgress(_ p: ToolProgressState) -> String {
        var bits: [String] = []
        if let f = p.fraction { bits.append("\(Int(f * 100))%") }
        if let rate = p.rateBytesPerSec, rate > 0 {
            bits.append(ByteCountFormatter.string(fromByteCount: Int64(rate), countStyle: .file) + "/s")
        }
        if bits.isEmpty { bits.append(String(format: "%.0fs", p.elapsed)) }
        return bits.joined(separator: " · ")
    }

    var body: some View {
        HStack {
            HStack(spacing: 8) {
                // Status indicator / icon
                statusOrIcon

                // Description text with bouncing dots during streaming
                HStack(spacing: 0) {
                    SearchHighlightText(displayText, blockId: block.id, field: .body, messageId: searchMessageId)
                        .font(.system(size: 13, weight: .medium))
                        // [T-subagent-control-capsule] Sub agent control calls
                        // title in the accent, every other tool in the normal
                        // text colour.
                        //
                        // Elsewhere the accent lives only on the icon, which is
                        // enough when the title names a file or a command — the
                        // text itself is the content. A control call's title IS
                        // the operation ("Sent a course correction"), and it
                        // belongs to the sub agent world the purple identifies;
                        // leaving it in the default colour made these read as
                        // ordinary tool calls that happened to have a purple
                        // glyph, which is what the report is about.
                        .foregroundColor(isSubAgentControl ? accentColor : ChatColors.primaryText)
                        .lineLimit(1)
                    if isStreaming {
                        ForEach(0..<3, id: \.self) { i in
                            Text(AppLocalized("."))
                                .font(.system(size: 13, weight: .medium))
                                .foregroundColor(ChatColors.primaryText)
                                .offset(y: dotsActive ? -2 : 1)
                                .animation(.easeInOut(duration: 0.35)
                                        .repeatForever(autoreverses: true)
                                        .delay(Double(i) * 0.12),
                                        value: dotsActive)
                        }
                    }
                }
                .lineLimit(1)

                // Execution duration (shown after completion). The HH:mm:ss
                // start time is surfaced inside the detail view's bottom bar
                // (ToolLiveSheet.bottomBar) instead of here — the inline
                // pill list stays clean.
                if let dur = durationText {
                    Text(dur)
                        .font(.system(size: 11, weight: .regular, design: .monospaced))
                        .foregroundColor(ChatColors.tertiaryText)
                }

                // [T-shell-progress] Compact live progress in the pill.
                //
                // The full bar lives in the detail sheet; here one short token
                // is enough to answer "is it moving?". Deliberately NOT drawn
                // from `content`: a progress bar must not enter the transcript.
                if let p = block.progress, isActive {
                    Text(Self.compactProgress(p))
                        .font(.system(size: 11, weight: .regular, design: .monospaced))
                        .foregroundColor(p.isStalled ? Color.orange : ChatColors.tertiaryText)
                        .lineLimit(1)
                }

                // Stop button for running commands
                if case .running = block.toolStatus {
                    Button {
                        onStop?()
                    } label: {
                        // Visual: 10×10 red square unchanged. Hit area enlarged to
                        // 24×24 via an expanded contentShape, while the negative
                        // padding pins the *layout* footprint back to 18×18 so the
                        // capsule width/height is identical to before.
                        RoundedRectangle(cornerRadius: 2)
                            .fill(.red)
                            .frame(width: 10, height: 10)
                            .frame(width: 24, height: 24)
                            .contentShape(Rectangle())
                            .padding(-3)
                    }
                    .buttonStyle(.plain)
                }

                // [T-tool-failure-surface-inline] How the call ENDED, folded
                // into the capsule's own row instead of floating beside it.
                //
                // The first cut drew the reason + refresh as two separate chips
                // OUTSIDE the pill, so a failed call read as three unrelated
                // objects ("capsule … red text … circle"). A tool call and why
                // it broke are one fact, so they now share the pill's
                // background: `icon · call · │ reason ⟳`. The rule that decides
                // which statuses carry a note (and what a cancellation says)
                // lives in `inlineStatusNote`, so the pill and the fold row
                // agree instead of each re-deriving "is this a failure?".
                if isFailedTool || isCancelledTool, let note = Self.inlineStatusNote(block) {
                    Rectangle()
                        .fill(statusNoteColor.opacity(0.35))
                        .frame(width: 1, height: 14)
                    Text(note)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundColor(statusNoteColor)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        // Yields width to the call's own title before it
                        // truncates: the call is what identifies the row.
                        .layoutPriority(-1)
                        .frame(maxWidth: 170, alignment: .leading)
                        .accessibilityLabel(Text(note))
                }
                // The refresh circle, now INSIDE the pill at its trailing end.
                if isFailedTool {
                    retryToolButton
                }
            }
            .padding(.horizontal, 12)
            .frame(height: 36)
            .background(Color(UIColor.systemGray6))
            .clipShape(Capsule())
            .overlay(
                Group {
                    if isActive {
                        ShimmerOverlay()
                            .clipShape(Capsule())
                            .allowsHitTesting(false)
                    }
                }
            )
            .overlay(
                Capsule()
                    .stroke(ChatColors.toolBorder, lineWidth: 0.5)
            )
            // [T-shell-progress] Thin determinate bar along the capsule's
            // bottom edge. Only when a fraction is known; an indeterminate
            // shimmer would fight the existing active-state ShimmerOverlay.
            .overlay(Group {
                if let p = block.progress, isActive, let f = p.fraction {
                    GeometryReader { geo in
                        Capsule()
                            .fill(Color.accentColor.opacity(0.75))
                            .frame(width: max(2, geo.size.width * CGFloat(f)), height: 2)
                            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
                    }
                    .clipShape(Capsule())
                    .allowsHitTesting(false)
                }
            }, alignment: .bottom)
            .contentShape(Capsule())
            .onTapGesture {
                detailBlock = block
            }
            .contextMenu {
                // [T-ios-msg-contextmenu-recursion-crash] Gate the eager menu
                // tree behind an Equatable key so this tool cell's body churn
                // during `gh`/shell streaming doesn't rebuild + re-diff the menu
                // subtree every frame (part of the deep ContextMenuModifier
                // recursion in incident 98E8805F). `toolDetailsClipboard` is read
                // lazily at TAP time, so the key only tracks structure: the tool
                // (blockId), whether the Re-run branch is shown (isProcessing),
                // and whether the memory-Undo branch is shown. All three are
                // cheap reads — the expensive payloads (clipboard dump, written
                // memory text) are built at tap time, never in the key.
                EquatableMenuGate(key: ToolMenuKey(
                    blockId: block.id,
                    isProcessing: vm.isProcessing,
                    canRevokeMemoryWrite: isRevocableMemoryWrite,
                    canSearchInChat: searchHighlights?.openSearch != nil
                )) {
                    // [T-ios-tool-bubble-longpress-menu]
                    Button {
                        UIPasteboard.general.string = toolDetailsClipboard
                    } label: {
                        Label(LKey("Copy Tool Details"), systemImage: CompatSymbol.resolve("doc.on.doc"))
                    }
                    // [T-in-chat-search] Read at tap time, like the clipboard dump.
                    if let open = searchHighlights?.openSearch {
                        Button {
                            open(nil)
                        } label: {
                            Label(LKey("Search in Chat"), systemImage: CompatSymbol.resolve("magnifyingglass"))
                        }
                    }
                    // [T-ios-retry-hide-when-processing] Only expose the
                    // destructive Re-run action when the agent loop is idle.
                    // Re-running mid-stream would tear down an in-flight turn
                    // and confuse downstream state — hide both the divider and
                    // the button as a group so the menu doesn't leave a
                    // trailing separator with nothing under it.
                    if !vm.isProcessing {
                        Divider()
                        CompatRoleButton(.destructive) {
                            // Re-run the whole assistant turn that owns this
                            // tool_use. Routed via notification so we don't have
                            // to thread a vm closure through the 4-layer cell
                            // hosting chain — AIChatView's RerunFromToolBlockListener
                            // maps blockId → owning assistant msg → preceding user
                            // msg → vm.retryFromMessage.
                            NotificationCenter.default.post(
                                name: .rerunFromToolBlock,
                                object: nil,
                                userInfo: ["blockId": block.id]
                            )
                        } label: {
                            Label(LKey("Re-run From Here"), systemImage: CompatSymbol.resolve("arrow.clockwise"))
                        }
                    }
                    // [T-ios-memory-write-revoke] Undo the daily-log entry this
                    // memory_write produced, without a detour through
                    // Memories in Session → detail sheet. Only appears for a
                    // memory_write that carries input args.
                    if isRevocableMemoryWrite {
                        Divider()
                        CompatRoleButton(.destructive) {
                            showRevokeMemoryAlert = true
                        } label: {
                            Label(LKey("Undo This Memory Write"), systemImage: CompatSymbol.resolve("trash.slash"))
                        }
                    }
                }
                .equatable()
            }
            // [T-tool-bg-suspended-hint] Yellow ⓘ just outside the capsule's
            // trailing edge when this tool was likely suspended by the OS in the
            // background. Tapping shows an alert offering to enable enhanced
            // background (deep-links to Settings → Permissions → Background).
            if showBgSuspendedHint {
                Button {
                    showBgHintAlert = true
                } label: {
                    Image(systemName: CompatSymbol.resolve("info.circle.fill"))
                        .font(.system(size: 15))
                        .foregroundColor(.yellow)
                }
                .buttonStyle(.plain)
                .padding(.leading, 6)
                .accessibilityLabel(Text(AppLocalized("Background suspension info")))
            }
            Spacer(minLength: 0)
        }
        .compatAlert(
            bgHintRanSlowly
                ? AppLocalized("Ran slowly in the background")
                : AppLocalized("Task may have been paused"),
            isPresented: $showBgHintAlert,
            message: bgHintRanSlowly
                 // Deliberately mechanism-free (no audio / continued-task
                 // wording): App Review reads this text.
                 ? AppLocalized("This tool ran slowly in the background. Turning on Enhanced Background helps background tasks run faster.")
                 : AppLocalized("This tool may have been paused by the system while running in the background. Enable enhanced background execution to improve background task reliability.")) {

            CompatAlertAction(AppLocalized("Go Enable")) {
                // Deep-link to Settings → Permissions → Background, nudging the
                // recommended rows ON — they highlight only while still OFF
                // (= minis://settings/background?focus=…:true,…:true). Location
                // Tracking is included too: it is the background heartbeat that
                // keeps the Live Activity refreshing.
                DeepLinkCoordinator.shared.setFocus(
                    rawQueryValue: BackgroundInterruptionTracker.enableFocusQuery)
                DeepLinkCoordinator.shared.pendingSettingsTarget = .background

            }
            CompatAlertAction(AppLocalized("Maybe Later"), role: .cancel) {

            }
        }
        // [T-ios-memory-write-revoke] Mirrors the Revoke Memory confirmation in
        // SessionMemoryView: confirm, then report the outcome in place — the
        // user stays in the transcript, no navigation. The bubble itself is
        // left alone; only the underlying daily-log file changed.
        .compatAlert(
            AppLocalized("Revoke Memory"),
            isPresented: $showRevokeMemoryAlert,
            message: AppLocalized("Remove this memory entry from the daily log? This cannot be undone.")) {

            CompatAlertAction(AppLocalized("Cancel"), role: .cancel) {

            }
            CompatAlertAction(AppLocalized("Revoke"), role: .destructive) {
                // The menu item is gated on the cheap enum+args check, so the
                // `content` parse can still come back empty here (malformed or
                // still-streaming args). Report that rather than failing silently.
                if let written = memoryWriteContent {
                    revokeMemoryResult = MemoryWriteRevoker.revoke(writtenContent: written)
                } else {
                    revokeMemoryResult = AppLocalized("No written content to revoke.")
                }
                showRevokeMemoryResultAlert = true

            }
        }
        .compatAlert(revokeMemoryResult ?? "", isPresented: $showRevokeMemoryResultAlert) {

            CompatAlertAction(AppLocalized("OK")) {

            }
        }
        .compatAlert(
            AppLocalized("Retry this step?"),
            isPresented: $showRetryConfirmation,
            message: AppLocalized("Ask the assistant to retry only this failed step using the failure reason. All earlier steps and history stay intact.")) {

            CompatAlertAction(AppLocalized("Cancel"), role: .cancel) {

            }
            CompatAlertAction(AppLocalized("Retry")) {
                retryToolCall()
            }
        }
        .onChange(of: isStreaming) { streaming in
            dotsActive = streaming
        }
        .onAppear {
            if isStreaming {
                dotsActive = true
            }
        }
    }

    // MARK: - Status / Icon

    // MARK: - Failure surface [T-tool-failure-surface]

    /// The call ended in failure (not a cancellation, not a stop): the capsule
    /// then names the reason and offers a retry, both INSIDE the pill.
    private var isFailedTool: Bool {
        if case .failed = block.toolStatus { return true }
        return false
    }

    /// [T-tool-failure-surface-inline] The call was cancelled — the user's Stop,
    /// a sibling Stop, or turn cleanup. It is NOT a failure (`.failed`) and gets
    /// no retry, but it does get a one-word reason so "Cancelled" stops being an
    /// unexplained terminal state. Kept apart from `isFailedTool` on purpose:
    /// the old surface only handled `.failed`, which is exactly why a cancelled
    /// call said nothing at all.
    private var isCancelledTool: Bool {
        if case .cancelled = block.toolStatus { return true }
        return false
    }

    /// The colour the inline note wears: red for a real failure, the same
    /// warning yellow the capsule's own icon uses for a cancellation.
    private var statusNoteColor: Color {
        isFailedTool ? .red : .yellow
    }

    /// [T-tool-failure-surface-inline] The one short note the pill shows for a
    /// call that ended badly: the reason for a failure, or — for a cancellation
    /// — WHAT was cancelled and how we know, so "已取消" alone is not the whole
    /// story.
    ///
    /// It prefers the block's own reported text (which names the cause) and
    /// only falls back to a generic localized word when the block carries none
    /// (a turn-cleanup cancel writes no output, so there is nothing to quote).
    /// The word itself is decided by `endingNote(block:)` so the fold row and
    /// this pill cannot disagree.
    static func inlineStatusNote(_ block: AssistantBlock) -> String? {
        endingNote(block: block)
    }

    /// [T-tool-failure-surface-inline] The reason string for a call that ended
    /// without success — shared by the pill and the fold row.
    ///
    /// `.failed`: the tool's own first error line (see `failureReason`), else
    /// "Tool Failed". `.cancelled`: the cancellation text the loop wrote into
    /// `content` (a user Stop leaves a system-reminder naming the operation; a
    /// turn-cleanup cancel leaves nothing) with the markup stripped, else the
    /// generic "Cancelled". Nil for any other status.
    static func endingNote(block: AssistantBlock) -> String? {
        switch block.toolStatus {
        case .failed:
            return failureReason(block) ?? AppLocalized("Tool Failed")
        case .cancelled:
            return cancelledReason(block) ?? AppLocalized("Cancelled")
        default:
            return nil
        }
    }

    /// [T-tool-failure-surface-inline] Why a call was cancelled, read from the
    /// only place that records it: the block's `content`.
    ///
    /// The loop writes one known marker when a call is stopped mid-flight —
    /// `<system-reminder>The user cancelled this operation. The returned result
    /// may be incomplete.</system-reminder>` (see `AIChatViewModel+ConcurrentTools`
    /// precheck / CancellationError / tail-cancel paths). We map THAT marker to
    /// the localized "Stopped" so the pill distinguishes "you stopped it" from
    /// a silent turn-cleanup cancel, without leaking the English system text
    /// into a localised UI. A turn-cleanup cancel writes no marker and any
    /// other content is the call's own (partial) output, not a reason — both
    /// return nil, so the caller shows the plain "Cancelled". We never invent a
    /// cause we cannot read.
    static func cancelledReason(_ block: AssistantBlock) -> String? {
        let content = block.content.lowercased()
        if content.contains("user cancelled this operation")
            || content.contains("user canceled this operation")
            || content.contains("this response was cancelled")
            || content.contains("this response was canceled") {
            return AppLocalized("Stopped")
        }
        return nil
    }

    /// The first line of the failure output — the error as the tool reported
    /// it ("bash: foo: command not found", "HTTP 503 service unavailable").
    ///
    /// One line on purpose: the capsule row is 36 pt and may not grow, and the
    /// full output is one tap away in the detail sheet. nil for an empty
    /// result, so a silent failure adds no blank red line.
    static func failureReason(_ block: AssistantBlock) -> String? {
        // Structured tool results often start with "{". Prefer their error or
        // output field, not that brace, while leaving the full payload intact
        // for ToolLiveSheet. Bound JSON parsing on transcript render paths.
        if block.content.utf8.count <= 65_536,
           let data = block.content.data(using: .utf8),
           let result = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
            let error = result["error"] as? String
                ?? (result["error"] as? [String: Any])?["message"] as? String
            for text in [error, result["output"] as? String, result["message"] as? String].compactMap({ $0 }) {
                if let first = text.split(whereSeparator: \.isNewline).first(where: {
                    !$0.trimmingCharacters(in: .whitespaces).isEmpty
                }) {
                    let line = first.trimmingCharacters(in: .whitespaces)
                    return line.count > 140 ? String(line.prefix(140)) + "…" : line
                }
            }
        }
        for raw in block.content.split(whereSeparator: \.isNewline) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.isEmpty { continue }
            return line.count > 140 ? String(line.prefix(140)) + "…" : line
        }
        // Some preflight/history failures have only a status diagnostic.
        if case .failed(let message) = block.toolStatus {
            let line = message.split(whereSeparator: \.isNewline)
                .first(where: { !$0.trimmingCharacters(in: .whitespaces).isEmpty })
                .map { $0.trimmingCharacters(in: .whitespaces) } ?? ""
            if !line.isEmpty { return line.count > 140 ? String(line.prefix(140)) + "…" : line }
        }
        return nil
    }

    /// Retry is offered only where it can actually work: the call has a
    /// `tool_use` id to anchor the re-run on, and the agent loop is idle — the
    /// same gate the long-press "Re-run From Here" item uses, because
    /// re-running tears down the turn from that point ([T-ios-retry-hide-when-processing]).
    private var retryToolEnabled: Bool {
        isFailedTool && !vm.isProcessing && (block.toolUseId?.isEmpty == false)
    }

    /// [T-rerun-append-only] Ask the model to retry only this failed step.
    /// This is append-only — the previous transcript, including the failed
    /// step and anything after it, is kept intact. The destructive
    /// "Re-run From Here" long-press action keeps its explicit rewind.
    private func retryToolCall() {
        guard retryToolEnabled else { return }
        _ = vm.retryFailedToolStepAppended(blockId: block.id)
    }

    /// The refresh circle a failed call carries, matching the sub agent card's
    /// retry affordance (HelperBlockView) so "this broke, press to retry"
    /// reads the same everywhere.
    private var retryToolButton: some View {
        Button { showRetryConfirmation = true } label: {
            ZStack {
                Circle()
                    .fill(Color.red.opacity(retryToolEnabled ? 0.15 : 0.07))
                    .frame(width: 20, height: 20)
                Image(systemName: CompatSymbol.resolve("arrow.clockwise"))
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundColor(retryToolEnabled ? .red : Color.red.opacity(0.35))
            }
            .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .disabled(!retryToolEnabled)
        // Inside the pill now: a small leading gap, never extra side padding
        // that would make the capsule wider than its 36 pt row.
        .padding(.leading, 2)
        .accessibilityLabel(LKey("Retry this step"))
        .accessibilityIdentifier("toolRetryButton")
    }

    @ViewBuilder
    private var statusOrIcon: some View {
        Image(systemName: CompatSymbol.resolve(icon))
            .font(.system(size: 13))
            .foregroundColor(iconColor)
    }

    private var iconColor: Color {
        switch block.toolStatus {
        // [T-subagent-control-capsule] A sub agent control call keeps its
        // accent when it succeeds, instead of turning the universal green.
        //
        // Green answers "did this tool work", which every other capsule needs
        // because they are all the same colour once finished. These are the
        // exception: their accent is what says "this was the model operating
        // on its sub agents", and that identity is exactly what the reader is
        // scanning for in a transcript full of tool calls — a succeeded
        // control call rendered green was indistinguishable from a shell
        // command. Failure and cancellation still override, since those must
        // read as problems before they read as anything else.
        case .success where isSubAgentControl: return accentColor
        case .success: return .green
        case .failed: return .red
        case .cancelled: return .yellow
        default: return accentColor
        }
    }

    /// True for a status / steer / resume / cancel call on a sub agent.
    /// `isControlOnly`, not `controlSummary`: same answer, and this is read on
    /// every body pass of every tool capsule — no point building a localized
    /// label only to compare it against nil.
    private var isSubAgentControl: Bool { HelperBlockInfo.isControlOnly(block) }

    /// Formatted execution duration (e.g. "1.2s", "45s", "2m 10s").
    private var durationText: String? {
        guard let dur = block.toolDuration else { return nil }
        if dur < 1 { return String(format: "%.1fs", dur) }
        if dur < 60 { return String(format: "%.0fs", dur) }
        let mins = Int(dur) / 60
        let secs = Int(dur) % 60
        return "\(mins)m \(secs)s"
    }

}



// MARK: - Tool Group Row (folded run of tool calls)

/// [T-fold-consecutive-tools] The one line that stands in for a folded run of
/// tool calls: "› Ran 5 tools", then a red "1 failed" / grey "1 cancelled"
/// when any member ended that way. Deliberately light — no fill, border or
/// icons — so it reads as a quiet summary between two replies rather than
/// another capsule. Type breakdown and durations live on the member capsules,
/// visible once the row is expanded.
///
/// Tapping posts `.toolGroupToggled` (object: `firstBlockId`) instead of
/// calling back into the list: the list owns the expanded state and the
/// height invalidation, the same split the thinking block uses.
struct ToolGroupRowView: View {
    let firstBlockId: UUID
    let toolCount: Int
    let failedCount: Int
    let cancelledCount: Int
    /// [T-fold-tool-duration] Summed execution time of the folded calls.
    var duration: TimeInterval? = nil
    let isExpanded: Bool
    /// [T-claude-tool-style] Shell calls among the folded tools, for the
    /// Claude style's "Ran N commands, used M tools". nil draws "Ran N tools".
    var commandCount: Int? = nil
    var style: ToolCallStyle = .classic
    /// [T-claude-tool-style] The run's latest call; while it runs the line
    /// shows it ("Running: ls -la"), then the next one as it starts.
    var currentStep: AssistantBlock? = nil
    /// [T-claude-rich-fold] What the run did by kind: "Read 2 files, edited 1
    /// file, ran 3 commands" plus the edits' +added / -removed lines.
    var summary: ToolFoldSummary? = nil
    /// [T-tool-failure-surface] Which call failed ("shell_execute · npm i"),
    /// from `ToolFoldPlanner.failedCallName(in:)`. The line used to say
    /// "1 failed" and stop there, so the one thing the reader wants — the name
    /// — was only available by opening the run.
    var failedToolName: String? = nil
    /// [T-tool-failure-surface] Which call was CANCELLED ("shell_execute · npm
    /// run dev"), from `ToolFoldPlanner.cancelledCallName(in:)`. The same
    /// complaint as `failedToolName`: "1 cancelled" said how many but never
    /// which call, so a stopped call could not be found without opening the run.
    var cancelledToolName: String? = nil

    /// Fixed so the list can estimate the row exactly (see
    /// `estimateItemHeight`), with no first-measure correction.
    static var rowHeight: CGFloat { ToolCallStyle.current == .claude ? 40 : 28 }

    private var title: String {
        if let summary, !summary.text.isEmpty { return summary.text }
        if style == .claude, let commands = commandCount {
            let others = max(0, toolCount - commands)
            if commands > 0, others > 0 { return AppLocalized("Ran \(commands) commands, used \(others) tools") }
            if commands > 0 { return AppLocalized("Ran \(commands) commands") }
            return AppLocalized("Used \(others) tools")
        }
        return AppLocalized("Ran \(toolCount) tools")
    }

    /// [T-claude-rich-fold] The summary line's leading icon.
    private var claudeIcon: String { summary?.icon ?? "list.bullet" }
    private var failedText: String { AppLocalized("\(failedCount) failed") }
    private var cancelledText: String { AppLocalized("\(cancelledCount) cancelled") }
    private var durationText: String? { duration.map(Self.durationText) }

    /// The tool capsule's own duration format ("0.4s", "45s", "2m 10s"), so
    /// the total reads like the per-call times it adds up.
    static func durationText(_ dur: TimeInterval) -> String {
        if dur < 1 { return String(format: "%.1fs", dur) }
        if dur < 60 { return String(format: "%.0fs", dur) }
        let mins = Int(dur) / 60
        let secs = Int(dur) % 60
        return "\(mins)m \(secs)s"
    }

    private var accessibilityText: String {
        var parts = [title]
        if let durationText { parts.append(durationText) }
        if failedCount > 0 { parts.append(failedText) }
        if failedCount > 0, let failedToolName { parts.append(failedToolName) }
        if cancelledCount > 0 { parts.append(cancelledText) }
        if cancelledCount > 0, let cancelledToolName { parts.append(cancelledToolName) }
        return parts.joined(separator: ", ")
    }

    var body: some View {
        if style == .claude {
            claudeBody
        } else {
            classicBody
        }
    }

    /// [T-claude-tool-style] List icon, summary, chevron; a tap opens the
    /// sheet listing each call (`.toolGroupSheetRequested`).
    private var claudeBody: some View {
        HStack(spacing: 0) {
            HStack(spacing: 10) {
                if toolCount == 1, let currentStep {
                    // [T-claude-single-call] One call is shown as itself, like
                    // Claude: ">_ Ran <what it did> ›" — not "Ran 1 command".
                    ToolGroupSingleCall(block: currentStep)
                    // A one-call Claude fold uses the special compact row
                    // above; keep the same failure attribution as multi-call
                    // folds instead of silently dropping the failed count/name.
                    if failedCount > 0 {
                        Text(failedText)
                            .font(.system(size: 13))
                            .foregroundColor(.red)
                        if let failedToolName {
                            Text(verbatim: failedToolName)
                                .font(.system(size: 13))
                                .foregroundColor(.red.opacity(0.85))
                        }
                    }
                    // [T-tool-failure-surface] Same for a cancelled single call:
                    // name which call was stopped, not just that one was.
                    if cancelledCount > 0 {
                        Text(cancelledText)
                            .font(.system(size: 13))
                            .foregroundColor(.yellow)
                        if let cancelledToolName {
                            Text(verbatim: cancelledToolName)
                                .font(.system(size: 13))
                                .foregroundColor(.yellow.opacity(0.85))
                        }
                    }
                } else {
                Image(systemName: CompatSymbol.resolve(claudeIcon))
                    .font(.system(size: 15, weight: .regular))
                    .frame(width: 22)
                Text(title)
                    .font(.system(size: 15))
                    .truncationMode(.tail)
                if let summary, summary.added + summary.removed > 0 {
                    DiffStatText(added: summary.added, removed: summary.removed)
                        .fixedSize()
                }
                if let currentStep {
                    ToolGroupCurrentStep(block: currentStep)
                }
                if failedCount > 0 {
                    Text(failedText)
                        .font(.system(size: 13))
                        .foregroundColor(.red)
                    if let failedToolName {
                        Text(verbatim: failedToolName)
                            .font(.system(size: 13))
                            .foregroundColor(.red.opacity(0.85))
                    }
                }
                // [T-tool-failure-surface] A cancelled run names its call too:
                // "1 cancelled · shell_execute · npm run dev" — which call was
                // stopped, not just that one was.
                if cancelledCount > 0 {
                    Text(cancelledText)
                        .font(.system(size: 13))
                        .foregroundColor(.yellow)
                    if let cancelledToolName {
                        Text(verbatim: cancelledToolName)
                            .font(.system(size: 13))
                            .foregroundColor(.yellow.opacity(0.85))
                    }
                }
                }
                Image(systemName: CompatSymbol.resolve("chevron.right"))
                    .font(.system(size: 12, weight: .semibold))
            }
            .foregroundColor(ChatColors.secondaryText)
            .lineLimit(1)
            .padding(.horizontal, 2)
            .frame(height: Self.rowHeight)
            .contentShape(Rectangle())
            .onTapGesture {
                NotificationCenter.default.post(name: .toolGroupSheetRequested, object: firstBlockId)
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(accessibilityText)
            .accessibilityHint(AppLocalized("Shows each tool call"))
            .accessibilityAddTraits(.isButton)
            Spacer(minLength: 0)
        }
    }

    private var classicBody: some View {
        HStack(spacing: 0) {
            HStack(spacing: 5) {
                Image(systemName: CompatSymbol.resolve("chevron.right"))
                    .font(.system(size: 10, weight: .semibold))
                    .rotationEffect(.degrees(isExpanded ? 90 : 0))
                Text(title)
                if let durationText {
                    Text(verbatim: "·")
                    Text(verbatim: durationText)
                }
                if failedCount > 0 {
                    Text(verbatim: "·")
                    Text(failedText).foregroundColor(.red)
                    if let failedToolName {
                        Text(verbatim: failedToolName)
                            .foregroundColor(.red.opacity(0.85))
                            .truncationMode(.tail)
                    }
                }
                if cancelledCount > 0 {
                    Text(verbatim: "·")
                    Text(cancelledText)
                    if let cancelledToolName {
                        Text(verbatim: cancelledToolName)
                            .foregroundColor(.yellow.opacity(0.85))
                            .truncationMode(.tail)
                    }
                }
            }
            .font(.system(size: 13))
            .foregroundColor(ChatColors.secondaryText)
            .lineLimit(1)
            .padding(.horizontal, 4)
            .frame(height: Self.rowHeight)
            .contentShape(Rectangle())
            .onTapGesture {
                // Classic folds expand into real assistant-block rows. A
                // failed ToolCapsuleView then supplies the one-line cause and
                // opens the same ToolLiveSheet on tap; Claude folds use the
                // dedicated ToolGroupSheet path above.
                NotificationCenter.default.post(name: .toolGroupToggled, object: firstBlockId)
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(accessibilityText)
            .accessibilityHint(isExpanded ? AppLocalized("Hides the tool calls") : AppLocalized("Shows each tool call"))
            .accessibilityAddTraits(.isButton)
            Spacer(minLength: 0)
        }
    }
}

/// [T-claude-tool-style] The call a Claude-style summary line is on right now.
/// Observes the block itself, so the line follows its status without the
/// list re-configuring the row. Shows nothing once the call has finished.
/// [T-claude-single-call] The only call of a Claude-style fold, drawn as
/// itself: its own icon, "Ran" / "Running" / "Read" …, and what it did.
struct ToolGroupSingleCall: View {
    @ObservedObject var block: AssistantBlock

    private var isFileChange: Bool {
        switch block.kind {
        case .fileWriteTool, .fileEditTool: return true
        default: return false
        }
    }

    private var isRunning: Bool {
        switch block.toolStatus {
        case .streaming, .running: return true
        default: return false
        }
    }

    private var isFailed: Bool {
        if case .failed = block.toolStatus { return true }
        return false
    }

    var body: some View {
        Image(systemName: CompatSymbol.resolve(ToolCallIcon.symbol(block)))
            .font(.system(size: 15, weight: .regular))
            .frame(width: 22)
        HStack(spacing: 10) {
            Text(verbatim: ToolCallIcon.verb(block))
                .font(.system(size: 15))
                .foregroundColor(isFailed ? .red : ChatColors.secondaryText)
                .fixedSize()
            Text(verbatim: ToolCallIcon.detail(block))
                .font(.system(size: 15))
                .truncationMode(.tail)
        }
        // [T-claude-running-sweep] The sweep has to hang off the text row
        // itself: a `.modifier` chained after an `if` block in a ViewBuilder
        // has no expression to attach to, and the compiler reads the leading
        // dot as a member of the `View` protocol instead ("instance member
        // 'runningTextSweep' cannot be used on type 'View'"). Applying it
        // before the rich-fold branch also keeps it on the row while running,
        // which is the only time it draws anything.
        .runningTextSweep(isRunning)
        // [T-claude-rich-fold] A single edit shows its +added / -removed.
        if !isRunning, !isFailed, isFileChange {
            let c = EditDiffStats.counts(block)
            DiffStatText(added: c.added, removed: c.removed).fixedSize()
        }
        if isRunning {
            ProgressView().compatControlSize(.mini)
        }
    }
}

struct ToolGroupCurrentStep: View {
    @ObservedObject var block: AssistantBlock

    private var isRunning: Bool {
        switch block.toolStatus {
        case .streaming, .running: return true
        default: return false
        }
    }

    var body: some View {
        if isRunning {
            HStack(spacing: 5) {
                Text(verbatim: "·")
                ProgressView()
                    .compatControlSize(.mini)
                Text(AppLocalized("Running: \((block.toolSummary?.isEmpty == false ? block.toolSummary : nil) ?? block.toolDescription)"))
                    .font(.system(size: 13))
                    .truncationMode(.tail)
                    .runningTextSweep(true)
            }
        }
    }
}

extension Notification.Name {
    static let thinkingBlockToggled = Notification.Name("thinkingBlockToggled")
    /// [T-fold-consecutive-tools] Posted by `ToolGroupRowView` on tap.
    /// `object` is the group's first folded block id (UUID); the message list
    /// flips that group's expanded state and re-lays it out.
    static let toolGroupToggled = Notification.Name("toolGroupToggled")
    /// [T-claude-tool-style] Posted by the Claude-style `ToolGroupRowView` on
    /// tap; `object` is the group's first folded block id. The message list
    /// presents `ToolGroupSheet` for that run.
    static let toolGroupSheetRequested = Notification.Name("toolGroupSheetRequested")
    /// Posted when a long-press selection menu's "Add to Chat Input" action
    /// fires. userInfo["text"] is the selected text to append. The active
    /// chat's AIChatView listens and forwards to `vm.appendToInputText`.
    static let chatInputAppendRequested = Notification.Name("chatInputAppendRequested")
    /// Posted when an inline media attachment (image / video thumbnail /
    /// audio waveform) finishes async loading and its intrinsic content
    /// size changes. The collection view listens and invalidates self-sizing
    /// caches so cells re-measure. notification.object is the source URL
    /// string (for logging only — handler invalidates all visible cells).
    /// [T-attachment-size-invalidate 2026-05-21]
    static let minisAttachmentSizeChanged = Notification.Name("minisAttachmentSizeChanged")
    /// Posted from a tool capsule's long-press menu "Re-run from here".
    /// userInfo["blockId"] is the AssistantBlock.id (UUID) of the tapped
    /// tool_use. The active AIChatView listens, maps the block to its
    /// owning assistant message, finds the preceding user message, and
    /// re-runs the agent loop from there. [T-ios-tool-bubble-longpress-menu]
    static let rerunFromToolBlock = Notification.Name("rerunFromToolBlock")
}

/// Listens for `.rerunFromToolBlock` and drives the re-run. Extracted into
/// its own ViewModifier (like ChatInputAppendListener) to keep AIChatView's
/// body within the Swift type-checker budget. [T-ios-tool-bubble-longpress-menu]
///
/// "Re-run from here" semantics (block boundary —
/// T-ios-rerun-from-tool-block-position): re-run from the exact point this
/// tool_use was about to be issued. retryFromToolBlock keeps the blocks
/// BEFORE the target tool_use within its assistant turn, drops the target
/// block + later blocks in that turn + all later messages (rewriting the
/// trimmed assistant row in the DB), then re-runs the agent loop. If the
/// target is the first block with nothing preceding it, that path degrades
/// to a preceding-user-message truncation automatically.
struct RerunFromToolBlockListener: ViewModifier {
    let vm: AIChatViewModel

    func body(content: Content) -> some View {
        content.onReceive(NotificationCenter.default.publisher(for: .rerunFromToolBlock)) { note in
            guard let blockId = note.userInfo?["blockId"] as? UUID else { return }
            vm.retryFromToolBlock(blockId: blockId)
            vm.forceScrollToBottom.send()
        }
    }
}

/// View-modifier wrapper around the `chatInputAppendRequested` listener.
/// Extracted out of AIChatView.body because that body sits at the Swift
/// type-checker's expression budget and inlining another `.onReceive` block
/// trips the "compiler unable to type-check this expression in reasonable
/// time" diagnostic.
/// Listens for `.dismissAllImmersivePresentations` and calls the host
/// view's clear method. Extracted into its own modifier so AIChatView's
/// body type stays demangleable — adding the onReceive directly to body
/// trips the Swift type-checker timeout (same class of issue as the
/// 2026-04-17 inputBar / 2026-05-24 attachmentMenu blow-ups).
struct DismissImmersiveCoversListener: ViewModifier {
    let onDismiss: () -> Void

    func body(content: Content) -> some View {
        content.onReceive(NotificationCenter.default.publisher(for: .dismissAllImmersivePresentations)) { _ in
            onDismiss()
        }
    }
}

struct ChatInputAppendListener: ViewModifier {
    let vm: AIChatViewModel
    @Binding var inputFocused: Bool

    func body(content: Content) -> some View {
        content.onReceive(NotificationCenter.default.publisher(for: .chatInputAppendRequested)) { note in
            guard let text = note.userInfo?["text"] as? String else { return }
            vm.appendToInputText(text)
            // Focus the composer + pop the keyboard so the user can
            // immediately continue typing after a long-press → Add to Chat
            // Input. Independent of the post-reply auto-pop Settings
            // toggle (#354 / eb6d8164) — that gate is for *passive*
            // moments (reply finished, scroll, etc.); this is a direct
            // user gesture and should always focus. (T-add-to-input-focus)
            //
            // Async hop so the inputText `didSet` settles into the
            // composer's TextField before the focus binding flips —
            // without it the keyboard occasionally pops first and the
            // text appears mid-animation.
            DispatchQueue.main.async {
                inputFocused = true
            }
        }
    }
}

// MARK: - Thinking Block View

/// [T-thinkperf-release-displaylink] Retired hitch monitor.
///
/// This was a CADisplayLink that ticked at 60fps for the entire life of an
/// expanded, streaming thinking block, logging frame gaps > 100ms plus a
/// per-second frame summary. It was pure instrumentation for
/// T-thinking-stream-jank: nothing ever read it but its own log lines.
///
/// It has been removed rather than `#if DEBUG`-gated, for two reasons:
///
///  1. It shipped. The originating commit (7573e28b8) called it "cheap enough
///     to stay on in Debug" but never gated it, so every Release build ran the
///     display link in the field. A 60fps timer's cost is not its tick body
///     (85ms of main-thread CPU across a 209s Time Profiler trace, 2026-08-11)
///     but the main-thread wake-up it forces every frame, which keeps the CPU
///     out of idle. `stop()` only began a 25s grace window, so it kept ticking
///     for 18s after the stream ended — observed at 172-190s while the app was
///     otherwise idle at ~15ms/s. That is the shape of a battery complaint,
///     and a CPU-percentage view hides it.
///  2. A display link perturbs exactly what it claims to measure: holding the
///     frame pipeline active changes the frame timing being sampled.
///
/// The jank it was built to investigate was diagnosed and fixed (the follow
/// trigger moved from per-delta to flush pace). Should that work resume, prefer
/// Instruments over a permanent in-app probe on a per-frame path.
///
/// The type is kept as an inert stub so call sites stay put and no behaviour
/// depends on whether a probe happens to be compiled in.
@MainActor
final class ThinkingHitchMonitor {
    static let shared = ThinkingHitchMonitor()

    /// Retained so `ThinkingBlockView` keeps compiling; nothing reads it.
    var bodyEvalCount = 0
    var contentLenProvider: (() -> Int)?

    func start(owner: UUID) {}
    func stop(owner: UUID) {}
}

/// [T-thinking-autoexpand-toggle-longpress] "Expand Thinking While Streaming"
/// (Settings > Appearance > Deep Thinking), also offered on a thinking block's
/// long-press menu. One owner for the key and its default.
enum ThinkingAutoExpand {
    static let key = "chat.autoExpandThinking"
    static var isOn: Bool { (UserDefaults.standard.object(forKey: key) as? Bool) ?? true }

    /// Menu toggle. `get` runs when the menu opens, so the checkmark is never
    /// stale and no cell has to observe the setting. `liveBlock` is asked at
    /// tap time for the thinking block streaming right now (nil otherwise).
    static func binding(liveBlock: @escaping () -> AssistantBlock?) -> Binding<Bool> {
        Binding(get: { isOn }, set: { set($0, liveBlock: liveBlock()) })
    }

    /// Saves the setting and applies it to the block streaming right now, so
    /// the change is visible at once — unless the user already opened or
    /// closed that block by hand, which always wins (same rule as the
    /// auto-expand and auto-collapse in ThinkingBlockView).
    static func set(_ on: Bool, liveBlock: AssistantBlock?) {
        UserDefaults.standard.set(on, forKey: key)
        guard let b = liveBlock, !b.thinkingUserToggled, b.isThinkingExpanded != on else { return }
        if on { b.flushThinkingBuffer() }
        b.isThinkingExpanded = on
        // The cell caches its height by width; re-measure for the new state
        // (the post the auto-collapse path needs too — see below).
        NotificationCenter.default.post(name: .thinkingBlockToggled, object: b.id)
    }
}

struct ThinkingBlockView: View {
    @ObservedObject var block: AssistantBlock
    let isStreaming: Bool

    // [T-thinking-scroll-followback GH#125] Per-view follow state. Reset on
    // cell reuse / re-entry is fine — a fresh view simply follows again.
    @State private var thinkingUserScrolledAway = false
    @State private var lastThinkingDragAt: Date = .distantPast
    @State private var frozenThinkingContent: String? = nil
    /// [T-thinking-expand-stuck-height] Body height (capped like the
    /// ScrollView) last reported to the list, so a streaming expanded block
    /// asks for a re-measure once per line of growth, not per flush.
    @State private var lastReportedBodyHeight: CGFloat = 0

    /// The expanded body's height cap (the ScrollView's maxHeight).
    static let bodyMaxHeight: CGFloat = 300
    /// Growth that triggers a re-measure: about one 13pt line with spacing.
    static let bodyRemeasureStep: CGFloat = 20

    /// Bind to block.isThinkingExpanded so state survives cell reuse and triggers cell re-sizing.
    private var isExpanded: Binding<Bool> {
        Binding(
            get: { block.isThinkingExpanded },
            set: { block.isThinkingExpanded = $0 }
        )
    }

    /// [T-thinking-full-view] Whole reasoning text, for the full-screen
    /// reader. The streaming buffer can run ahead of `content` (content is
    /// windowed for rendering), so take whichever is longer.
    private var fullThinkingText: String {
        let buffered = block.thinkingContentBuffer
        return buffered.count > block.content.count ? buffered : block.content
    }

    init(block: AssistantBlock, isStreaming: Bool) {
        self.block = block
        self.isStreaming = isStreaming
        // Auto-expand-on-stream is handled in `.onAppear` (gated by block.id)
        // rather than from `init`. Mutating @Published from a SwiftUI view
        // initializer fires for every cell-reuse pass and was reaching the
        // wrong block when the cell was being recycled between an earlier
        // (frozen) thinking block and the currently-streaming one — manifesting
        // as "tap an old thinking block, see the streaming block's content."
    }

    /// [T-thinking-inline-full] Above this the inline text keeps the tail: one
    /// SwiftUI Text that long costs seconds of layout in a list cell.
    static let fullInlineMaxChars = 60_000

    @ViewBuilder
    private var fullInlineBody: some View {
        let text = fullThinkingText
        let isTruncated = text.count > Self.fullInlineMaxChars
        let shown: String = isTruncated ? String(text.suffix(Self.fullInlineMaxChars)) : text
        VStack(alignment: .leading, spacing: 8) {
            if isTruncated {
                Text("Showing last \(shown.count / 1000)K of \(text.count / 1000)K characters", comment: "Thinking window truncation hint")
                    .font(.system(size: 11))
                    .foregroundColor(.secondary)
            }
            Text(shown)
                .font(.system(size: 13))
                .foregroundColor(ChatColors.tertiaryText)
                .lineSpacing(3)
                .compatTextSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
            HStack(spacing: 16) {
                Button {
                    UIPasteboard.general.string = fullThinkingText
                } label: {
                    Label(AppLocalized("Copy All"), systemImage: CompatSymbol.resolve("doc.on.doc"))
                }
                Button {
                    // Close the whole block, like tapping its header. Clearing
                    // only the full-text flag dropped back to the 300pt
                    // expanded body, so "Collapse" removed just these buttons
                    // and the text stayed open.
                    block.thinkingUserToggled = true
                    block.isThinkingFullyExpanded = false
                    block.isThinkingExpanded = false
                    NotificationCenter.default.post(name: .thinkingBlockToggled, object: block.id)
                } label: {
                    Label(AppLocalized("Collapse Thinking"), systemImage: CompatSymbol.resolve("chevron.up"))
                }
                Spacer()
            }
            .buttonStyle(.plain)
            .font(.system(size: 12, weight: .medium))
            .foregroundColor(ThinkingPlainStyle.accent.opacity(0.7))
        }
        .padding(.horizontal, 12)
        .padding(.bottom, 10)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            // Header
            HStack(spacing: 6) {
                if ThinkingIndicatorStyle.current == .claude {
                    // [T-claude-thinking-indicator] "Thinking… 8s" while it
                    // streams, "Thought for 12s" once it is done.
                    ClaudeThinkingHeader(blockId: block.id, isStreaming: isStreaming, block: block)
                } else {
                    Image("ThinkingIcon")
                        .resizable()
                        .frame(width: 14, height: 14)
                        .foregroundColor(ThinkingPlainStyle.accent)
                    Text(AppLocalized("Deep Thinking"))
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundColor(ThinkingPlainStyle.accent)
                    if isStreaming {
                        ProgressView()
                            .compatControlSize(.mini)
                            .compatTint(ThinkingPlainStyle.accent)
                    }
                }
                Spacer()
                // [T-thinking-count-beside-chevron] The character count sits at
                // the RIGHT end, tight against the chevron, matching Android
                // (ChatAssistantMessageUI.kt: weight(1f) → count → 4dp → icon).
                //
                // It used to sit immediately after the title, on the left of the
                // spacer, so the two platforms disagreed. The 4pt gap is the
                // HStack's own `spacing: 6` overridden locally — the enclosing
                // spacing would otherwise put 6pt here and the number would not
                // read as belonging to the chevron.
                HStack(spacing: 4) {
                    if block.content.count > 0 || block.thinkingContentBuffer.count > 0 {
                        let charCount = max(block.content.count, block.thinkingContentBuffer.count)
                        Text(charCount > 1000 ? "\(charCount / 1000)K" : "\(charCount)")
                            .font(.system(size: 11, weight: .medium, design: .monospaced))
                            .foregroundColor(ThinkingPlainStyle.accent.opacity(0.6))
                    }
                    if ThinkingExpandStyle.current == .inline {
                        ThinkingExpandButton(block: block)
                    } else {
                        ThinkingSheetButton(text: { fullThinkingText })
                    }
                    Image(systemName: CompatSymbol.resolve(isExpanded.wrappedValue ? "chevron.up" : "chevron.down"))
                        .font(.system(size: 11, weight: .medium))
                        .foregroundColor(ThinkingPlainStyle.accent.opacity(0.5))
                }
            }
            .padding(.horizontal, ThinkingPlainStyle.isOn ? 2 : 12)
            .padding(.vertical, ThinkingPlainStyle.isOn ? 6 : 10)
            .contentShape(Rectangle())
            .onTapGesture {
                // Mark before flipping so any concurrent stream-end collapse
                // observer in this view sees `thinkingUserToggled = true`
                // and bails out instead of stomping the user's choice.
                // The collection view's cached height is invalidated by the
                // `onChange(of: isThinkingExpanded)` observer below — single
                // source of truth so the auto-collapse path stays in sync.
                AppLogger(category: "ThinkingCollapse").info("[ThinkingCollapse] tap block=\(block.id.uuidString.prefix(8)) wasExpanded=\(isExpanded.wrappedValue) streaming=\(isStreaming) contentLen=\(block.content.count)")
                block.thinkingUserToggled = true
                if !isExpanded.wrappedValue {
                    block.flushThinkingBuffer()
                } else {
                    block.isThinkingFullyExpanded = false
                }
                isExpanded.wrappedValue.toggle()
            }

            // [T-thinking-inline-full] Whole text, in the message itself.
            // Otherwise: content only visible when expanded, windowed to the tail
            // to prevent UI freeze on very long thinking (T-thinking-render-perf-ios).
            if isExpanded.wrappedValue, block.isThinkingFullyExpanded, !isStreaming,
               ThinkingExpandStyle.current == .inline {
                fullInlineBody
            } else if isExpanded.wrappedValue, !block.content.isEmpty {
                // [T-thinking-stream-window] While STREAMING, shrink the tail
                // window 8000 → 2000: every flush re-lays-out the whole Text
                // on the main thread, and an 8K plain-text relayout per flush
                // is the reported "5K starts to lag, 10K unusable" jank (the
                // hitch cost scales with the WINDOW, not the total). Reading
                // the live tail only needs the recent context; the full 8K
                // window comes back the moment streaming ends.
                let windowSize = isStreaming ? 2000 : 8000
                let total = block.content.count
                let isTruncated = total > windowSize
                let displayContent: String = frozenThinkingContent ?? {
                    // [T-thinkperf-release-displaylink] The slice timing and
                    // body-eval counter that used to wrap this closure are gone.
                    // It runs on EVERY body evaluation of an expanded thinking
                    // block, so it paid two CFAbsoluteTimeGetCurrent calls per
                    // eval to feed a counter only ThinkPerf's own log lines read.
                    // The question it existed to answer — do body re-evals track
                    // per-token contentUpdateSeq rather than the flush? — was
                    // answered (they did) and fixed.
                    guard isTruncated else { return block.content }
                    let startIdx = block.content.index(block.content.endIndex, offsetBy: -windowSize)
                    let cleanStart = block.content[startIdx...].firstIndex(of: "\n")
                        .map { block.content.index(after: $0) } ?? startIdx
                    return String(block.content[cleanStart...])
                }()

                ScrollViewReader { proxy in
                    ScrollView {
                        VStack(alignment: .leading, spacing: 0) {
                            if isTruncated {
                                Text("Showing last \(displayContent.count / 1000)K of \(total / 1000)K characters", comment: "Thinking window truncation hint")
                                    .font(.system(size: 11))
                                    .foregroundColor(.secondary)
                                    .padding(.horizontal, 12)
                                    .padding(.bottom, 4)
                            }
                            // [T-thinking-stream-jank] textSelection(.enabled)
                            // makes SwiftUI Text substantially more expensive
                            // per layout; selecting text that is actively
                            // moving is useless anyway — enable it only once
                            // streaming finished.
                            let thinkingText = Text(displayContent)
                                .font(.system(size: 13))
                                .foregroundColor(ChatColors.tertiaryText)
                                .lineSpacing(3)
                            Group {
                                if isStreaming {
                                    thinkingText
                                } else {
                                    thinkingText.compatTextSelection(.enabled)
                                }
                            }
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.horizontal, 12)
                                .padding(.bottom, 10)
                                .id("thinkingBottom")
                        }
                        // [T-thinking-expand-stuck-height] Report the body's
                        // natural height so the list can grow the cell with it.
                        .background(GeometryReader { g in
                            Color.clear.preference(key: ThinkingBodyHeightKey.self, value: g.size.height)
                        })
                    }
                    .frame(maxHeight: Self.bodyMaxHeight)
                    .onPreferenceChange(ThinkingBodyHeightKey.self) { height in
                        remeasureIfGrown(height)
                    }
                    // [T-thinking-scroll-followback GH#125] User-intent gate,
                    // Android parity (ChatAssistantMessageUI.kt): mark
                    // scrolled-away ONLY when a real finger drag moved the view
                    // off the bottom — programmatic scrollTo offsets must not
                    // set it, or follow would permanently disarm. Deployment
                    // target is iOS 16 (no onScrollPhaseChange), so "real drag"
                    // = a simultaneous DragGesture seen within the last 350ms.
                    // A downward drag inside the box means "show me earlier
                    // text" — that IS the scrolled-away intent, and unlike a
                    // geometry probe it cannot be spoofed by our own
                    // programmatic scrollTo (which fires no gesture). An
                    // upward drag (heading back toward the tail) re-arms
                    // following, as does the stream ending.
                    .simultaneousGesture(
                        DragGesture(minimumDistance: 6)
                            .onEnded { value in
                                lastThinkingDragAt = Date()
                                if value.translation.height > 12 {
                                    if !thinkingUserScrolledAway {
                                        thinkingUserScrolledAway = true
                                        frozenThinkingContent = displayContent
                                        AppLogger(category: "ThinkPerf").info("[ThinkPerf] user scrolled away (dy=\(Int(value.translation.height))) — follow paused, content frozen at \(displayContent.count) chars")
                                    }
                                } else if value.translation.height < -12, thinkingUserScrolledAway {
                                    thinkingUserScrolledAway = false
                                    frozenThinkingContent = nil
                                    AppLogger(category: "ThinkPerf").info("[ThinkPerf] user scrolled back (dy=\(Int(value.translation.height))) — following resumed")
                                }
                            }
                    )
                    // [T-thinking-stream-jank] Follow the tail at FLUSH pace
                    // (content updates every 0.3s), not per token. The old
                    // trigger was the per-delta contentUpdateSeq — with it
                    // @Published, an expanded block re-ran body + an animated
                    // scrollTo for every delta (~60-105/s measured); the flush
                    // pace is ~3-4/s for the same visual result.
                    .onChange(of: block.content.count) { len in
                        guard isStreaming, !thinkingUserScrolledAway else { return }
                        // [T-thinkperf-release-displaylink] Removed: this fired on
                        // every content flush of a streaming thinking block, and
                        // building the interpolated string cost more than the log
                        // call. The two scroll-gesture lines above stay — they
                        // fire once per user drag, not per flush.
                        // Animated follow only for short content — animating a
                        // long text's scroll re-lays-out every frame of the
                        // 0.15s animation; a jump is one layout.
                        if len > 3000 {
                            proxy.scrollTo("thinkingBottom", anchor: .bottom)
                        } else {
                            withAnimation(.linear(duration: 0.15)) {
                                proxy.scrollTo("thinkingBottom", anchor: .bottom)
                            }
                        }
                    }
                    .onChange(of: isStreaming) { streaming in
                        if !streaming {
                            thinkingUserScrolledAway = false
                            frozenThinkingContent = nil
                        }
                    }
                }
            }
        }
        // [T-thinking-stream-jank] Hitch monitor runs while this block is
        // EXPANDED — streaming or static. The refined report says the jank is
        // tied to the expanded state itself (collapse instantly recovers), so
        // the monitor must also capture expanded-static interactions (list
        // scrolling, new messages arriving) to compare against collapsed.
        .compatTask(id: isExpanded.wrappedValue) {
            if isExpanded.wrappedValue {
                ThinkingHitchMonitor.shared.contentLenProvider = { [weak block] in
                    block?.thinkingContentBuffer.count ?? -1
                }
                ThinkingHitchMonitor.shared.start(owner: block.id)
            } else {
                ThinkingHitchMonitor.shared.stop(owner: block.id)
            }
        }
        .onDisappear {
            ThinkingHitchMonitor.shared.stop(owner: block.id)
        }
        .modifier(ThinkingBlockChrome(plain: ThinkingPlainStyle.isOn))
        .compatTask(id: block.id) {
            // One-shot per-block auto-expand. Runs when this cell first hosts
            // a given thinking block (block.id is stable across content
            // updates) and only flips state if the user hasn't taken control.
            // [T-thinking-auto-expand-toggle] Gated on the Appearance setting
            // (default ON = historical behavior). When the user turned it off,
            // new streaming thinking blocks stay collapsed; a manual tap still
            // expands them (and sets thinkingUserToggled, so nothing here
            // fights the user either way).
            if ThinkingAutoExpand.isOn, isStreaming, !block.thinkingUserToggled, !block.isThinkingExpanded {
                block.isThinkingExpanded = true
            }
        }
        .onChange(of: isStreaming) { streaming in
            // Auto-collapse when streaming for THIS block ends, but only if
            // the user hasn't manually toggled it. Without the user-touched
            // gate, the streaming-end transition stomped a tap the user did
            // on an earlier thinking block while a later one was still live.
            if !streaming, !block.thinkingUserToggled {
                AppLogger(category: "ThinkingCollapse").info("[ThinkingCollapse] auto-collapse block=\(block.id.uuidString.prefix(8)) streaming→false userToggled=false contentLen=\(block.content.count)")
                block.isThinkingExpanded = false
                // [T-ios-thinking-autocollapse-no-post] Post the invalidation
                // HERE rather than relying on the `.onChange(of:)` below.
                //
                // Field evidence (2026-08-13 device log): `auto-collapse` fired
                // 6 times while `[ThinkingCollapse] post` fired 0 times. The
                // observer never ran, because this write happens inside another
                // `onChange` handler in the same view update — SwiftUI compares
                // `isThinkingExpanded` before and after that update as a whole,
                // and the write is not observed as a transition. A manual tap is
                // its own update, which is why tapping to collapse always worked
                // and only the stream-end auto-collapse left a gap.
                //
                // Without the post, `SelfSizingCell`'s width-keyed dedup keeps
                // answering with the EXPANDED height (the cache the
                // `.thinkingBlockToggled` receiver exists to clear), so the pill
                // draws collapsed inside a frame still sized for the expanded
                // body — the blank strip under the first thinking block.
                //
                // Posting from both places is safe: the receiver only clears
                // caches and reconfigures, and a duplicate notification
                // re-measures to the same height.
                NotificationCenter.default.post(name: .thinkingBlockToggled,
                                                object: block.id)
            } else if !streaming {
                AppLogger(category: "ThinkingCollapse").info("[ThinkingCollapse] stream-end-skip block=\(block.id.uuidString.prefix(8)) userToggled=\(block.thinkingUserToggled) currentlyExpanded=\(block.isThinkingExpanded)")
                // [T-thinking-inline-full] The windowed box gives way to the
                // full body now: re-measure.
                if block.isThinkingExpanded, block.isThinkingFullyExpanded {
                    NotificationCenter.default.post(name: .thinkingBlockToggled, object: block.id)
                }
            }
        }
        .onChange(of: block.isThinkingExpanded) { newValue in
            // [T-thinking-expand-stuck-height] A fresh expansion re-arms the
            // growth reporting below.
            if !newValue { lastReportedBodyHeight = 0 }
            // Single source of truth for cell-height invalidation: fires
            // for BOTH manual taps and the stream-end auto-collapse path
            // above. Previously only the tap gesture posted this, so when
            // a long thinking block auto-collapsed at stream end, the
            // UICollectionView kept the expanded cell height (~300pt) and
            // rendered a tall empty gap below the pill — see 2026-05-17
            // screenshot bug.
            AppLogger(category: "ThinkingCollapse").info("[ThinkingCollapse] post block=\(block.id.uuidString.prefix(8)) expanded=\(newValue) userToggled=\(block.thinkingUserToggled) streaming=\(isStreaming)")
            NotificationCenter.default.post(name: .thinkingBlockToggled,
                                            object: block.id)
        }
    }
}

extension ThinkingBlockView {
    /// [T-thinking-expand-stuck-height] Grow the list cell with a STREAMING,
    /// expanded thinking body.
    ///
    /// Field report: with "Expand Thinking While Streaming" on, a new thinking
    /// block looked collapsed — chevron up, no text. Reproduced on device
    /// (log: `post … expanded=true streaming=true`, then `POST … frameH=40.0
    /// delta=0.0`): the auto-expand fires as the block appears, when its text
    /// is still empty, so the body is not rendered and the cell measures at
    /// the 40pt header height. The list then serves that cached height — the
    /// only re-measure trigger was `.thinkingBlockToggled`, sent on
    /// expand/collapse — so the body stayed clipped while the text streamed
    /// in, until the user collapsed and re-expanded it. A block expanded by
    /// hand while its text was still short froze the same way.
    ///
    /// So while streaming, report the body's natural height and request a
    /// re-measure (the same notification, which clears both height caches and
    /// reconfigures the cell) whenever it has grown by about a line, and once
    /// more when it reaches the ScrollView cap. After the cap the cell no
    /// longer changes, so the requests stop; a long block costs ~15 of them.
    /// Not while static: a finished block's height only changes on a toggle,
    /// which already posts.
    func remeasureIfGrown(_ naturalHeight: CGFloat) {
        guard isStreaming, isExpanded.wrappedValue,
              let shown = Self.remeasureHeight(natural: naturalHeight, lastReported: lastReportedBodyHeight)
        else { return }
        lastReportedBodyHeight = shown
        NotificationCenter.default.post(name: .thinkingBlockToggled, object: block.id)
    }

    // Kept byte-identical with MinisTests/Standalone/ThinkingExpandHeightTests.swift.
    // BEGIN remeasureHeight
    /// The capped body height to report, or nil when the cell need not be
    /// re-measured: the first visible height, each ~line of growth, and the
    /// moment the cap is reached — never again once capped.
    static func remeasureHeight(natural: CGFloat, lastReported: CGFloat,
                                cap: CGFloat = bodyMaxHeight, step: CGFloat = bodyRemeasureStep) -> CGFloat? {
        let shown = min(natural, cap)
        let firstReport = lastReported == 0 && shown > 0
        let grownALine = shown - lastReported >= step
        let reachedCap = shown >= cap && lastReported < cap
        return (firstReport || grownALine || reachedCap) ? shown : nil
    }
    // END remeasureHeight
}

/// [T-thinking-expand-stuck-height] Natural height of an expanded thinking
/// body (inside its ScrollView), read by `ThinkingBlockView`.
private struct ThinkingBodyHeightKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = max(value, nextValue()) }
}

// MARK: - Typing Indicator

struct TypingIndicator: View {
    @State private var dotOffsets: [Bool] = [false, false, false]
    /// Live Soul name so the indicator reads "<custom name> is thinking…" when
    /// the user has renamed the assistant in Soul settings. Updates via
    /// `.soulMdChanged` Notification — same wiring used by `AssistantSoulName`.
    @State private var soulName: String = {
        let n = SoulStore.cachedMetadata.name.trimmingCharacters(in: .whitespacesAndNewlines)
        return n.isEmpty ? "Minis Pro" : n
    }()

    var body: some View {
        // The thinking-level entry is in the composer's bottom row; do not
        // duplicate it beside this status label.
        HStack(spacing: 0) {
            Text("\(soulName) is thinking")
            ForEach(0..<3, id: \.self) { i in
                Text(AppLocalized("."))
                    .offset(y: dotOffsets[i] ? -3 : 1)
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .soulMdChanged)) { _ in
            let n = SoulStore.cachedMetadata.name.trimmingCharacters(in: .whitespacesAndNewlines)
            soulName = n.isEmpty ? "Minis Pro" : n
        }
        .font(.system(size: 15, weight: .medium))
        .foregroundColor(ChatColors.tertiaryText)
        .padding(.top, 0)
        .onAppear {
            for i in 0..<3 {
                withAnimation(
                    .easeInOut(duration: 0.4)
                        .repeatForever(autoreverses: true)
                        .delay(Double(i) * 0.15)
                ) {
                    dotOffsets[i] = true
                }
            }
        }
    }
}

// MARK: - Claude-style working indicator [T-claude-thinking-indicator]

/// How "the assistant is working" is drawn (Settings → Appearance, under Tool
/// Call Style). Minis: "<name> is thinking...". Claude: the Claude app's
/// spinner — three orange dots turning, a rotating verb ("Working…"), the
/// turn's elapsed time and the number of sub agents still running.
enum ThinkingIndicatorStyle: String, CaseIterable {
    case minis
    case claude

    static let key = "chat.thinkingIndicatorStyle"

    static var current: ThinkingIndicatorStyle {
        UserDefaults.standard.string(forKey: key).flatMap(ThinkingIndicatorStyle.init(rawValue:)) ?? .minis
    }

    /// [T-working-persists] Appearance switch, default off (original
    /// behaviour: the line hides while a tool runs).
    static let persistsKey = "chat.workingIndicatorPersists"
    static var persistsThroughTools: Bool {
        current == .claude && UserDefaults.standard.bool(forKey: persistsKey)
    }

    /// [T-status-wave-text] Status words rise in letter by letter (on top of
    /// the existing blur/flip transition). Default off.
    ///
    /// [T-setting-scope-gating] Appearance hides this switch and the particle
    /// one below unless the indicator style is Claude, so the getters must be
    /// gated the same way `persistsThroughTools` above is. Without the gate a
    /// value the user set in Claude style kept animating the Minis-style
    /// thinking line after they switched back — a hidden switch that still
    /// worked, which reads as "changing that setting does nothing" and then
    /// as a surprise when the style is switched again.
    static let waveTextKey = "chat.statusWaveText"
    static var waveText: Bool {
        current == .claude && UserDefaults.standard.bool(forKey: waveTextKey)
    }

    /// [T-thinking-dissolve] When thinking ends and the reply starts, the
    /// status line breaks into particles. Default off.
    ///
    /// Gated on the Claude style for the same reason as `waveText`: the switch
    /// is only rendered there.
    static let dissolveKey = "chat.thinkingDissolve"
    static var dissolve: Bool {
        current == .claude && UserDefaults.standard.bool(forKey: dissolveKey)
    }
}

/// When each turn (message) and each thinking block started and ended, in
/// memory, for the elapsed time and "Thought for 12s". A cell can be recycled
/// many times during one turn; the clock must not restart with it.
enum WorkingClock {
    private static var starts: [UUID: Date] = [:]
    private static var ends: [UUID: Date] = [:]

    static func start(_ id: UUID) -> Date {
        if let d = starts[id] { return d }
        let now = Date()
        starts[id] = now
        return now
    }

    static func end(_ id: UUID) {
        if starts[id] != nil, ends[id] == nil { ends[id] = Date() }
    }

    static func duration(_ id: UUID) -> TimeInterval? {
        guard let s = starts[id], let e = ends[id] else { return nil }
        return e.timeIntervalSince(s)
    }
}

/// Claude's spinner: three dots on a small triangle, turning and pulsing.
struct ClaudeSpinner: View {
    var size: CGFloat = 16
    var color: Color = ClaudeSpinner.orange
    static let orange = Color(red: 0.85, green: 0.47, blue: 0.34)
    /// [T-claude-spinner-random] Each spinner starts somewhere random in the
    /// loop and plays the moves in its own order, so a new "thinking" does
    /// not always open on the same move.
    @State private var start = CGFloat.random(in: 0..<1)
    @State private var phase: CGFloat = 0
    @State private var order = Array(0..<SpinnerWaveShape.moveCount).shuffled()

    var body: some View {
        // [T-claude-spinner-wave] Three dots that cycle through four moves —
        // an eased orbit that gathers and spreads, a hopping wave, a spinning
        // triangle that breathes, and a figure-eight juggle — each melting
        // into the next. One phase drives one animatable Shape, so it runs at
        // display rate on iOS 14 too (no TimelineView).
        SpinnerWaveShape(phase: phase, order: order)
            .fill(color)
            .frame(width: size * 1.15, height: size * 1.15)
            .onAppear {
                phase = start
                withAnimation(.linear(duration: SpinnerWaveShape.loopSeconds).repeatForever(autoreverses: false)) {
                    phase = start + 1
                }
            }
            .accessibilityHidden(true)
    }
}

/// The three dots of `ClaudeSpinner` at loop position `phase` (0…1).
private struct SpinnerWaveShape: Shape {
    var phase: CGFloat
    /// Which move plays in each slot of the loop.
    var order: [Int] = Array(0..<SpinnerWaveShape.moveCount)

    static let moveSeconds: Double = 1.6
    static let moveCount = 4
    static var loopSeconds: Double { moveSeconds * Double(moveCount) }
    /// Last share of each move spent blending into the next one.
    static let blendShare: CGFloat = 0.25

    var animatableData: CGFloat {
        get { phase }
        set { phase = newValue }
    }

    /// One dot: position in a unit box (−1…1, y down) and a size factor.
    private struct Dot { var x: CGFloat; var y: CGFloat; var s: CGFloat }

    private static let twoPi = 2 * CGFloat.pi

    private static func smooth(_ x: CGFloat) -> CGFloat {
        let t = min(1, max(0, x))
        return t * t * (3 - 2 * t)
    }

    /// Move `k` at local time `u` (one move = 1). Defined for any u, so the
    /// blend can read the next move at u − 1.
    private static func pose(_ k: Int, _ u: CGFloat, _ i: Int) -> Dot {
        let third = CGFloat(i) / 3
        switch k {
        case 0:
            // Orbit, fast through the middle of the turn; gathers and spreads.
            let angle = twoPi * (u - 0.08 * sin(twoPi * u)) + twoPi * third - .pi / 2
            let r = 0.32 + 0.4 * (0.5 + 0.5 * cos(2 * twoPi * u))
            let pulse = 0.5 + 0.5 * sin(3 * twoPi * u - twoPi * third)
            return Dot(x: cos(angle) * r, y: sin(angle) * r, s: 0.75 + 0.35 * pulse)
        case 1:
            // A row hopping in a wave, two hops each.
            let hop = smooth(max(0, sin(2 * twoPi * u - CGFloat(i) * 0.9)))
            return Dot(x: (CGFloat(i) - 1) * 0.62, y: 0.25 - 0.6 * hop, s: 0.82 + 0.3 * hop)
        case 2:
            // A triangle spinning back the other way, breathing in and out.
            let angle = -twoPi * u / 3 + twoPi * third - .pi / 2
            let r = 0.45 + 0.25 * sin(2 * twoPi * u)
            let s = 0.8 + 0.3 * (0.5 - 0.5 * sin(2 * twoPi * u))
            return Dot(x: cos(angle) * r, y: sin(angle) * r, s: s)
        default:
            // Juggled along a figure eight; the "nearer" dot is larger.
            let t = twoPi * (u + third)
            return Dot(x: 0.72 * sin(t), y: 0.38 * sin(2 * t), s: 0.8 + 0.28 * cos(t))
        }
    }

    func path(in rect: CGRect) -> Path {
        var path = Path()
        let side = min(rect.width, rect.height)
        let reach = side * 0.36
        let base = side * 0.24
        // Loop position (the phase may run from a random start past 1).
        let loop = phase - floor(phase)
        let t = loop * CGFloat(Self.moveCount)
        let k = min(Self.moveCount - 1, max(0, Int(t)))
        let u = t - CGFloat(k)
        let next = (k + 1) % Self.moveCount
        let w = Self.smooth((u - (1 - Self.blendShare)) / Self.blendShare)
        let move = order.indices.contains(k) ? order[k] : k
        let nextMove = order.indices.contains(next) ? order[next] : next
        for i in 0..<3 {
            let a = Self.pose(move, u, i)
            let b = Self.pose(nextMove, u - 1, i)
            let x = a.x + (b.x - a.x) * w
            let y = a.y + (b.y - a.y) * w
            let d = base * (a.s + (b.s - a.s) * w)
            let c = CGPoint(x: rect.midX + x * reach, y: rect.midY + y * reach)
            path.addEllipse(in: CGRect(x: c.x - d / 2, y: c.y - d / 2, width: d, height: d))
        }
        return path
    }
}

/// [T-claude-running-sweep] While a call runs, a translucent band sweeps
/// left to right through its text, over and over — Claude's "in progress"
/// look for a running tool line.
private struct RunningTextSweep: ViewModifier {
    let active: Bool
    @State private var phase: CGFloat = 0

    @ViewBuilder
    func body(content: Content) -> some View {
        if active {
            content
                .mask(
                    GeometryReader { g in
                        let w = max(g.size.width, 1)
                        LinearGradient(
                            gradient: Gradient(stops: [
                                .init(color: .black, location: 0),
                                .init(color: .black, location: 0.42),
                                .init(color: .black.opacity(0.2), location: 0.5),
                                .init(color: .black, location: 0.58),
                                .init(color: .black, location: 1)
                            ]),
                            startPoint: .leading, endPoint: .trailing)
                        .frame(width: w * 3)
                        .offset(x: -2 * w + phase * 2 * w)
                    }
                )
                .onAppear {
                    phase = 0
                    withAnimation(.linear(duration: 1.6).repeatForever(autoreverses: false)) {
                        phase = 1
                    }
                }
        } else {
            content
        }
    }
}

extension View {
    func runningTextSweep(_ active: Bool) -> some View {
        modifier(RunningTextSweep(active: active))
    }
}

/// [T-claude-status-motion] Appear / disappear by sharpening out of a blur,
/// like the status words in the Claude app.
private struct BlurFadeModifier: ViewModifier {
    let progress: CGFloat

    func body(content: Content) -> some View {
        content
            .blur(radius: (1 - progress) * 6)
            .opacity(Double(progress))
            .scaleEffect(0.94 + 0.06 * progress, anchor: .leading)
    }
}

extension AnyTransition {
    static var blurFade: AnyTransition {
        .modifier(active: BlurFadeModifier(progress: 0), identity: BlurFadeModifier(progress: 1))
    }
}

/// [T-deep-thinking-indicator] The model-is-reasoning animation: a violet
/// four-point spark that turns and twinkles, with two small glints blinking
/// beside it. Deliberately unlike `ClaudeSpinner` (orange dots = the turn is
/// working), so streaming reasoning reads as its own state.
struct DeepThinkingSpinner: View {
    var size: CGFloat = 14
    var color: Color = DeepThinkingSpinner.violet
    static let violet = Color(red: 0.49, green: 0.42, blue: 0.95)
    @State private var start = CGFloat.random(in: 0..<1)
    @State private var phase: CGFloat = 0

    var body: some View {
        ThinkingSparkShape(phase: phase)
            .fill(color)
            .frame(width: size * 1.15, height: size * 1.15)
            .onAppear {
                phase = start
                withAnimation(.linear(duration: 1.8).repeatForever(autoreverses: false)) {
                    phase = start + 1
                }
            }
            .accessibilityHidden(true)
    }
}

private struct ThinkingSparkShape: Shape {
    var phase: CGFloat

    var animatableData: CGFloat {
        get { phase }
        set { phase = newValue }
    }

    func path(in rect: CGRect) -> Path {
        var path = Path()
        let twoPi = 2 * CGFloat.pi
        let side = min(rect.width, rect.height)
        let center = CGPoint(x: rect.midX, y: rect.midY)
        // Half a turn per loop: the star has four-fold symmetry, so it loops.
        let rotation = CGFloat.pi * phase
        let pulse = 0.5 + 0.5 * sin(2 * twoPi * phase)
        let outer = side * 0.36 * (0.72 + 0.28 * pulse)
        let inner = side * 0.1
        for k in 0..<8 {
            let a = rotation + CGFloat(k) * .pi / 4 - .pi / 2
            let r = k.isMultiple(of: 2) ? outer : inner
            let p = CGPoint(x: center.x + cos(a) * r, y: center.y + sin(a) * r)
            if k == 0 { path.move(to: p) } else { path.addLine(to: p) }
        }
        path.closeSubpath()
        // Two glints at the corners, blinking out of step with each other.
        for (offset, corner) in [(CGFloat(0), CGPoint(x: 0.82, y: -0.78)), (CGFloat(0.5), CGPoint(x: -0.8, y: 0.8))] {
            let blink = max(0, sin(twoPi * (2 * phase + offset)))
            let d = side * 0.16 * blink
            guard d > 0.3 else { continue }
            let c = CGPoint(x: center.x + corner.x * side * 0.42, y: center.y + corner.y * side * 0.42)
            path.addEllipse(in: CGRect(x: c.x - d / 2, y: c.y - d / 2, width: d, height: d))
        }
        return path
    }
}

/// [T-claude-spinner-wave] A highlight that sweeps across the status verb,
/// like Claude's shimmering "Thinking…".
struct ClaudeShimmerText: View {
    let text: String
    var color: Color = ClaudeSpinner.orange
    @State private var sweep = false

    var body: some View {
        base
            .foregroundColor(color)
            .overlay(
                GeometryReader { g in
                    LinearGradient(
                        gradient: Gradient(colors: [Color.white.opacity(0), Color.white.opacity(0.65), Color.white.opacity(0)]),
                        startPoint: .leading, endPoint: .trailing
                    )
                    .frame(width: max(24, g.size.width * 0.45))
                    .offset(x: sweep ? g.size.width : -max(24, g.size.width * 0.45))
                }
                .mask(Text(verbatim: text))
                .allowsHitTesting(false)
            )
            .onAppear {
                sweep = false
                withAnimation(.easeInOut(duration: 1.7).repeatForever(autoreverses: false)) {
                    sweep = true
                }
            }
    }

    /// [T-status-wave-text] Letter by letter when enabled; the caller's
    /// blur/flip transition between words still applies around it.
    @ViewBuilder
    private var base: some View {
        if ThinkingIndicatorStyle.waveText {
            WaveInText(text: text)
        } else {
            Text(verbatim: text)
        }
    }
}

/// [T-status-wave-text] Claude's status words: each character rises from
/// below in turn with a small spring swing. Re-runs whenever the view is
/// re-created (callers key it with `.id(text)`).
struct WaveInText: View {
    let text: String
    @State private var revealed = 0

    var body: some View {
        let chars = Array(text)
        HStack(spacing: 0) {
            ForEach(Array(chars.enumerated()), id: \.offset) { i, ch in
                Text(verbatim: String(ch))
                    .opacity(i < revealed ? 1 : 0)
                    .offset(y: i < revealed ? 0 : 9)
                    .rotationEffect(.degrees(i < revealed ? 0 : -14), anchor: .bottomLeading)
            }
        }
        .onAppear {
            revealed = 0
            for i in 0..<chars.count {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.045 * Double(i)) {
                    withAnimation(.spring(response: 0.38, dampingFraction: 0.55)) {
                        revealed = max(revealed, i + 1)
                    }
                }
            }
        }
    }
}

/// The footer line while a turn waits on the model, Claude style.
struct ClaudeWorkingIndicator: View {
    let messageId: UUID
    let runningTasks: Int
    /// [T-running-tasks-sheet] Whose tasks the tap lists.
    var sessionId: String? = nil
    /// [T-thinking-dissolve] Asked when the line goes away: true when it is
    /// leaving because the reply text started (then it dissolves).
    var dissolveOnExit: (() -> Bool)? = nil
    @State private var verbFrame: CGRect = .zero
    @State private var shownVerb = ""
    @State private var now = Date()
    @State private var verbIndex = Int.random(in: 0..<ClaudeWorkingIndicator.verbs.count)
    private let tick = Timer.publish(every: 1, on: .main, in: .common).autoconnect()

    /// Shown in the app's language (AppLocalized keys, zh-Hans in the catalog).
    static var verbs: [String] {
        [AppLocalized("verb.working"), AppLocalized("verb.thinking"), AppLocalized("verb.pondering"),
         AppLocalized("verb.synthesizing"), AppLocalized("verb.considering"), AppLocalized("verb.reasoning"),
         AppLocalized("verb.musing"), AppLocalized("verb.brewing"), AppLocalized("verb.mulling"),
         AppLocalized("verb.percolating")]
    }

    var body: some View {
        let elapsed = max(0, Int(now.timeIntervalSince(WorkingClock.start(messageId))))
        HStack(spacing: 10) {
            ClaudeSpinner(size: 16)
            HStack(spacing: 4) {
                // [T-claude-status-motion] A new verb blurs in over the old
                // one; the seconds roll like Claude's counter.
                let verb = (elapsed >= 60 ? AppLocalized("verb.stillWorking") : Self.verbs[verbIndex % Self.verbs.count]) + "…"
                ClaudeShimmerText(text: verb)
                    .id(verb)
                    .transition(.blurFade)
                    .trackDissolveFrame($verbFrame)
                    .onAppear { shownVerb = verb }
                if elapsed >= 3 {
                    Text(verbatim: "· \(ToolGroupRowView.durationText(TimeInterval(elapsed)))")
                        .foregroundColor(ChatColors.tertiaryText)
                        .compat14ContentTransition(.numericText())
                        .transition(.blurFade)
                }
                if runningTasks > 0 {
                    Text(verbatim: "·")
                        .foregroundColor(ChatColors.tertiaryText)
                    Text(AppLocalized("\(runningTasks) running tasks"))
                        .foregroundColor(.blue)
                        .compat14ContentTransition(.numericText())
                        .transition(.blurFade)
                        // [T-running-tasks-sheet]
                        .onTapGesture { RunningTasks.presentSheet(sessionId: sessionId) }
                }
            }
            .lineLimit(1)
        }
        .font(.system(size: 15, weight: .regular))
        // [T-stop-single-tool] Tap the line to see what is running and stop
        // any one of it.
        .contentShape(Rectangle())
        .onTapGesture { RunningTasks.presentSheet(sessionId: sessionId) }
        .onDisappear {
            // [T-thinking-dissolve]
            guard ThinkingIndicatorStyle.dissolve, dissolveOnExit?() == true else { return }
            ParticleDissolve.fire(text: shownVerb, font: .systemFont(ofSize: 15),
                                  color: UIColor(ClaudeSpinner.orange), at: verbFrame)
        }
        .onReceive(tick) { date in
            // Explicit: the list cell disables implicit animations.
            withAnimation(.easeInOut(duration: 0.35)) {
                now = date
                // A new verb every few seconds, like the Claude app.
                if Int(date.timeIntervalSince1970) % 4 == 0 {
                    verbIndex = (verbIndex + 1) % Self.verbs.count
                }
            }
        }
    }
}

/// [T-claude-compacting] Shown while the conversation is being compacted
/// (automatically near the context limit, or by hand), in the Claude style.
struct ClaudeCompactingRow: View {
    @State private var start = Date()
    @State private var now = Date()
    private let tick = Timer.publish(every: 1, on: .main, in: .common).autoconnect()

    var body: some View {
        let elapsed = max(0, Int(now.timeIntervalSince(start)))
        HStack(spacing: 10) {
            ClaudeSpinner(size: 16)
            HStack(spacing: 4) {
                ClaudeShimmerText(text: AppLocalized("Compacting conversation…"))
                if elapsed >= 2 {
                    Text(verbatim: "· \(ToolGroupRowView.durationText(TimeInterval(elapsed)))")
                        .foregroundColor(ChatColors.tertiaryText)
                        .compat14ContentTransition(.numericText())
                        .transition(.blurFade)
                }
            }
            .lineLimit(1)
            Spacer(minLength: 0)
        }
        .font(.system(size: 15, weight: .regular))
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .onReceive(tick) { date in
            withAnimation(.easeInOut(duration: 0.35)) { now = date }
        }
        .accessibilityElement(children: .combine)
    }
}

/// [T-claude-thinking-indicator] The thinking block's title in the Claude style.
struct ClaudeThinkingHeader: View {
    let blockId: UUID
    let isStreaming: Bool
    /// [T-thinking-almost-done] The block itself, to watch its text grow.
    var block: AssistantBlock? = nil
    @State private var now = Date()
    /// Length of the reasoning text at the last tick, and when it last grew.
    @State private var lastLength = 0
    @State private var lastGrowth = Date()
    /// [T-claude-status-motion] Follows `isStreaming` inside an explicit
    /// animation, so "Thinking…" blurs into "Thought for Ns".
    @State private var shownStreaming: Bool? = nil
    /// [T-thinking-dissolve] Where "Thinking…" sits, for its dissolve.
    @State private var thinkingFrame: CGRect = .zero
    private let tick = Timer.publish(every: 1, on: .main, in: .common).autoconnect()

    /// [T-thinking-almost-done] "· Almost done thinking…" (Claude's wording):
    /// the reasoning has been going for 3s+ and has stopped growing for 1.5s
    /// while the block is still the live one, which is what the stream looks
    /// like just before the model switches from reasoning to its answer.
    private var isAlmostDone: Bool {
        guard isStreaming, lastLength > 0 else { return false }
        let elapsed = now.timeIntervalSince(WorkingClock.start(blockId))
        return elapsed >= 3 && now.timeIntervalSince(lastGrowth) >= 1.5
    }

    private var currentLength: Int {
        guard let block else { return 0 }
        return max(block.content.count, block.thinkingContentBuffer.count)
    }

    var body: some View {
        let streaming = shownStreaming ?? isStreaming
        HStack(spacing: 6) {
            if streaming {
                // [T-deep-thinking-indicator] The model's reasoning has its own
                // look (violet twinkling spark), distinct from the orange
                // "working" dots of the turn footer.
                DeepThinkingSpinner(size: 14)
                    .transition(.blurFade)
                let elapsed = max(0, Int(now.timeIntervalSince(WorkingClock.start(blockId))))
                ClaudeShimmerText(text: AppLocalized("verb.thinking") + "…", color: DeepThinkingSpinner.violet)
                    .transition(.blurFade)
                    .trackDissolveFrame($thinkingFrame)
                if elapsed >= 1 {
                    Text(verbatim: "\(elapsed)s")
                        .foregroundColor(DeepThinkingSpinner.violet)
                        .compat14ContentTransition(.numericText())
                        .transition(.blurFade)
                }
                if isAlmostDone {
                    Text(verbatim: "· " + AppLocalized("Almost done thinking…"))
                        .foregroundColor(ChatColors.secondaryText)
                        .transition(.blurFade)
                }
            } else if let d = WorkingClock.duration(blockId) {
                Text(AppLocalized("Thought for \(max(1, Int(d.rounded())))s"))
                    .foregroundColor(ChatColors.secondaryText)
                    .compat14ContentTransition(.numericText())
                    .transition(.blurFade)
            } else {
                Text(AppLocalized("Thought"))
                    .foregroundColor(ChatColors.secondaryText)
                    .transition(.blurFade)
            }
        }
        // [T-thinking-almost-done] Lighter, like Claude's status line.
        .font(.system(size: 13, weight: .regular))
        .lineLimit(1)
        .onAppear { if isStreaming { _ = WorkingClock.start(blockId) } }
        .onChange(of: isStreaming) { streaming in
            if streaming { _ = WorkingClock.start(blockId) } else { WorkingClock.end(blockId) }
            // [T-thinking-dissolve] Thinking is over: "Thinking…" breaks up.
            if !streaming, ThinkingIndicatorStyle.dissolve {
                ParticleDissolve.fire(text: AppLocalized("verb.thinking") + "…", font: .systemFont(ofSize: 13),
                                      color: UIColor(DeepThinkingSpinner.violet), at: thinkingFrame)
            }
            withAnimation(.easeInOut(duration: 0.4)) { shownStreaming = streaming }
        }
        .onReceive(tick) { date in
            guard isStreaming else { return }
            let length = currentLength
            withAnimation(.easeInOut(duration: 0.35)) {
                if length != lastLength {
                    lastLength = length
                    lastGrowth = date
                }
                now = date
            }
        }
    }
}

// MARK: - Thinking Level Sheet

struct ThinkingLevelSheetView: View {
    let currentLevel: ThinkingLevel
    let availableLevels: [ThinkingLevel]
    /// Opt-in appearance for the composer's native grouped strength picker.
    /// Existing model-picker callers retain their original layout by default.
    let usesComposerStyle: Bool
    let onSelect: (ThinkingLevel) -> Void
    @Environment(\.presentationMode) private var presentationMode

    init(currentLevel: ThinkingLevel,
         availableLevels: [ThinkingLevel],
         usesComposerStyle: Bool = false,
         onSelect: @escaping (ThinkingLevel) -> Void) {
        self.currentLevel = currentLevel
        self.availableLevels = availableLevels
        self.usesComposerStyle = usesComposerStyle
        self.onSelect = onSelect
    }

    /// Off owns its own group and must not be duplicated by a caller's list.
    private var enabledLevels: [ThinkingLevel] {
        availableLevels.filter { $0 != .off }
    }

    var body: some View {
        CompatNavigationStack {
            if usesComposerStyle {
                pickerList
                    .toolbar {
                        ToolbarItem(placement: .compatTopBarTrailing) {
                            Button(AppLocalized("Done")) {
                                presentationMode.wrappedValue.dismiss()
                            }
                        }
                    }
            } else {
                // Preserve the original layout for SessionModelPicker and
                // any other existing caller.
                pickerList
            }
        }
    }

    /// Shared native grouped list. The Done item is attached by `body` only
    /// for the composer presentation: `ToolbarContentBuilder.buildIf` needs
    /// iOS 16, while this app still deploys to iOS 15.
    private var pickerList: some View {
        List {
                if usesComposerStyle {
                    Section {
                        thinkingRow(level: .off, isSelected: !currentLevel.isEnabled)
                    }
                    if !enabledLevels.isEmpty {
                        Section {
                            ForEach(enabledLevels, id: \.self) { level in
                                thinkingRow(level: level, isSelected: currentLevel == level)
                            }
                        }
                    }
                } else {
                    thinkingRow(level: .off, isSelected: !currentLevel.isEnabled)
                    Section {
                        ForEach(availableLevels, id: \.self) { level in
                            thinkingRow(level: level, isSelected: currentLevel == level)
                        }
                    }
                }
        }
        .modifier(ThinkingLevelListStyle(grouped: usesComposerStyle))
        .navigationTitle(LKey("Thinking Intensity"))
        .navigationBarTitleDisplayMode(.inline)
    }

    private func thinkingRow(level: ThinkingLevel, isSelected: Bool) -> some View {
        // [T-r11-thinking-icon] Every row draws the same bulb-with-sparkle
        // `ThinkingIcon` asset as the composer control (user feedback: the
        // plain SF Symbol `lightbulb` from R10 was not the wanted icon). The
        // native inset-grouped list, regular/secondary unselected rows,
        // semibold/primary selected row and blue checkmark all stay as R10.
        return Button {
            onSelect(level)
        } label: {
            HStack(spacing: 12) {
                Image("ThinkingIcon")
                    .renderingMode(.template)
                    .resizable()
                    .scaledToFit()
                    .frame(width: 16, height: 16)
                    .foregroundColor(isSelected ? .primary : .secondary)
                    .frame(width: 20, alignment: .center)
                    .accessibilityHidden(true)
                Text(level.displayName)
                    .font(.body.weight(isSelected ? .semibold : .regular))
                    .foregroundColor(isSelected ? .primary : .secondary)
                Spacer(minLength: 8)
                if isSelected {
                    Image(systemName: CompatSymbol.resolve("checkmark"))
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundColor(.blue)
                        .accessibilityHidden(true)
                }
            }
            .contentShape(Rectangle())
        }
        .modifier(ThinkingLevelRowInteraction(composerStyle: usesComposerStyle, isSelected: isSelected))
    }
}

private struct ThinkingLevelRowInteraction: ViewModifier {
    let composerStyle: Bool
    let isSelected: Bool

    @ViewBuilder
    func body(content: Content) -> some View {
        if composerStyle {
            content
                .buttonStyle(.plain)
                .accessibilityElement(children: .combine)
                .accessibilityAddTraits(isSelected ? .isSelected : [])
        } else {
            // Retain the existing button style and accessibility tree for
            // SessionModelPicker and other legacy callers.
            content
        }
    }
}

private struct ThinkingLevelListStyle: ViewModifier {
    let grouped: Bool

    @ViewBuilder
    func body(content: Content) -> some View {
        if grouped {
            content.listStyle(InsetGroupedListStyle())
        } else {
            content
        }
    }
}

// MARK: - Tool Copy Button


/// [T-thinking-full-view] Shows the whole thinking text. [T-thinking-inline-full]
/// It used to open a full-screen reader sheet; users asked for the text to open
/// in the message instead (iPad iOS 14.7 report), so it now expands the block in
/// place with no height cap. While streaming it only expands the block: the
/// full body is for finished text (the live tail keeps the windowed box).
private struct ThinkingExpandButton: View {
    @ObservedObject var block: AssistantBlock

    var body: some View {
        Button {
            block.thinkingUserToggled = true
            block.flushThinkingBuffer()
            let full = !(block.isThinkingExpanded && block.isThinkingFullyExpanded)
            block.isThinkingFullyExpanded = full
            if !full {
                // Leaving the full text closes the block, same as "Collapse".
                block.isThinkingExpanded = false
                NotificationCenter.default.post(name: .thinkingBlockToggled, object: block.id)
            } else if !block.isThinkingExpanded {
                // The expand observer posts the re-measure.
                block.isThinkingExpanded = true
            } else {
                NotificationCenter.default.post(name: .thinkingBlockToggled, object: block.id)
            }
        } label: {
            Image(systemName: CompatSymbol.resolve(block.isThinkingExpanded && block.isThinkingFullyExpanded
                ? "arrow.down.right.and.arrow.up.left"
                : "arrow.up.left.and.arrow.down.right"))
                .font(.system(size: 10, weight: .semibold))
                .foregroundColor(ThinkingPlainStyle.accent.opacity(0.55))
                .frame(width: 22, height: 22)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(LKey("View full thinking"))
    }
}

/// The blue card around a thinking block; the plain style draws none.
private struct ThinkingBlockChrome: ViewModifier {
    let plain: Bool

    @ViewBuilder
    func body(content: Content) -> some View {
        if plain {
            content
        } else {
            content
                .background(Color.blue.opacity(0.06))
                .clipShape(RoundedRectangle(cornerRadius: 12))
                .overlay(
                    RoundedRectangle(cornerRadius: 12)
                        .stroke(Color.blue.opacity(0.15), lineWidth: 0.5)
                )
        }
    }
}

/// [T-thinking-plain] Settings → Appearance → Deep Thinking → "Thinking
/// Blocks": the original blue card, plain (gray header and text on the message
/// background, like Claude), or hidden (no thinking row in the list at all).
enum ThinkingPlainStyle: String, CaseIterable {
    case card
    case plain
    case hidden

    static let key = "chat.thinkingBlockStyle"
    /// The build-48 on/off switch; true there means `.plain`.
    static let legacyKey = "chat.thinkingPlainStyle"

    static var current: ThinkingPlainStyle {
        if let raw = UserDefaults.standard.string(forKey: key), let style = ThinkingPlainStyle(rawValue: raw) {
            return style
        }
        return UserDefaults.standard.bool(forKey: legacyKey) ? .plain : .card
    }
    static var isOn: Bool { current != .card }
    static var hidesThinking: Bool { current == .hidden }
    /// Header, count, chevron and button color.
    static var accent: Color { isOn ? ChatColors.secondaryText : .blue }
}

/// [T-thinking-inline-full] Where "view full thinking" opens (Settings →
/// Appearance → Deep Thinking): the original full-screen reader sheet, or the
/// block itself expanded in the message.
enum ThinkingExpandStyle: String, CaseIterable {
    case sheet
    case inline

    static let key = "chat.thinkingExpandStyle"

    static var current: ThinkingExpandStyle {
        UserDefaults.standard.string(forKey: key).flatMap(ThinkingExpandStyle.init(rawValue:)) ?? .sheet
    }
}

/// [T-thinking-full-view] Full-screen reader + one-tap copy for a long thinking
/// block (the `.sheet` style). Its own view so the sheet's presentation state
/// never touches the block's expand/collapse flag, which drives the cell's
/// cached height.
private struct ThinkingSheetButton: View {
    /// Evaluated when the sheet opens / the copy button is tapped, so a block
    /// that is still streaming shows its latest text rather than a snapshot.
    let text: () -> String

    var body: some View {
        Button {
            Self.present(text: text)
        } label: {
            Image(systemName: CompatSymbol.resolve("arrow.up.left.and.arrow.down.right"))
                .font(.system(size: 10, weight: .semibold))
                .foregroundColor(ThinkingPlainStyle.accent.opacity(0.55))
                .frame(width: 22, height: 22)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(LKey("View full thinking"))
    }

    /// Presented from UIKit, not a SwiftUI `.sheet` on this button: the button
    /// lives in a list cell whose hosting tree (and `@State`) is recycled and
    /// whose transactions disable animations, so the `.sheet` often never
    /// appeared — the tap did nothing.
    @MainActor
    static func present(text: @escaping () -> String) {
        let full = text()
        TopSheetPresenter.present { close in
            ThinkingFullTextSheet(text: full, onClose: close)
        }
    }
}

/// Presents a SwiftUI view as a sheet from the top-most view controller —
/// for buttons inside list cells, where a SwiftUI `.sheet` is unreliable.
/// iOS 15+: half height first, drag up for full screen.
enum TopSheetPresenter {
    @MainActor
    static func present<Content: View>(_ content: (_ close: @escaping () -> Void) -> Content) {
        let scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .first { $0.activationState == .foregroundActive }
            ?? UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        var top = scene?.windows.first(where: \.isKeyWindow)?.rootViewController
        while let presented = top?.presentedViewController { top = presented }
        guard let top else { return }
        weak var hostRef: UIViewController?
        let host = UIHostingController(rootView: content { hostRef?.dismiss(animated: true) })
        hostRef = host
        if let sheet = host.sheetPresentationController {
            sheet.detents = [.medium(), .large()]
            sheet.prefersGrabberVisible = true
        }
        top.present(host, animated: true)
    }
}

/// The full-text reader opened by `ThinkingSheetButton`.
private struct ThinkingFullTextSheet: View {
    let text: String
    let onClose: () -> Void

    var body: some View {
        CompatNavigationStack {
            ScrollView {
                Text(text)
                    .font(.system(size: 13))
                    .compatTextSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(16)
            }
            .navigationTitle(LKey("Deep Thinking"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .compatTopBarLeading) {
                    Button(AppLocalized("Copy All")) {
                        UIPasteboard.general.string = text
                    }
                }
                ToolbarItem(placement: .compatTopBarTrailing) {
                    Button(AppLocalized("Done"), action: onClose)
                }
            }
        }
    }
}

private struct ToolCopyButton: View {
    var accentColor: Color = .green
    let content: () -> String
    @State private var copied = false

    var body: some View {
        Button {
            UIPasteboard.general.string = content()
            copied = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                copied = false
            }
        } label: {
            Image(systemName: CompatSymbol.resolve(copied ? "checkmark" : "doc.on.doc"))
                .font(.system(size: 11))
                .frame(width: 16, height: 16)
                .foregroundColor(copied ? accentColor : accentColor.opacity(0.4))
        }
        .animation(.easeInOut(duration: 0.15), value: copied)
    }
}


// MARK: - Claude-style edit row [T-claude-edit-row]

/// Lines removed / added by a file_edit or file_write call, from its arguments.
enum EditDiffStats {
    static func args(_ block: AssistantBlock) -> [String: Any]? {
        guard let json = block.toolInputArgs, let data = json.data(using: .utf8) else { return nil }
        return try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    }

    static func lineCount(_ text: String) -> Int {
        text.isEmpty ? 0 : text.components(separatedBy: "\n").count
    }

    static func counts(_ block: AssistantBlock) -> (added: Int, removed: Int) {
        let a = args(block)
        switch block.kind {
        case .fileEditTool:
            return (lineCount(a?["new_string"] as? String ?? ""), lineCount(a?["old_string"] as? String ?? ""))
        case .fileWriteTool:
            let written = block.streamingFileContent ?? (a?["content"] as? String) ?? ""
            return (lineCount(written), 0)
        default:
            return (0, 0)
        }
    }
}

/// "Edited AIChatViewModel.swift  +14 -0  ›" — a file change as its own row in
/// the Claude tool-call style (not folded with the other calls). A tap opens
/// the call's detail, where the Claude detail style shows the numbered diff.
struct ClaudeEditRow: View {
    @ObservedObject var block: AssistantBlock
    @Binding var detailBlock: AssistantBlock?

    private var path: String {
        switch block.kind {
        case .fileEditTool(let p), .fileWriteTool(let p): return p
        default: return ""
        }
    }

    private var isRunning: Bool {
        switch block.toolStatus {
        case .streaming, .running: return true
        default: return false
        }
    }

    private var isFailed: Bool {
        if case .failed = block.toolStatus { return true }
        return false
    }

    private var verb: String {
        if isRunning { return AppLocalized("Editing") }
        if case .fileWriteTool = block.kind { return AppLocalized("Wrote") }
        return AppLocalized("Edited")
    }

    var body: some View {
        let counts = EditDiffStats.counts(block)
        let name = (path as NSString).lastPathComponent
        HStack(spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: CompatSymbol.resolve("pencil"))
                    .font(.system(size: 16))
                    .frame(width: 22)
                Text(verbatim: verb + " " + (name.isEmpty ? path : name))
                    .font(.system(size: 15))
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .runningTextSweep(isRunning)
                if isRunning {
                    ProgressView().compatControlSize(.mini)
                } else if isFailed {
                    Text(AppLocalized("Tool Failed"))
                        .font(.system(size: 13))
                        .foregroundColor(.red)
                } else {
                    HStack(spacing: 0) {
                        Text(verbatim: "+\(counts.added)")
                            .foregroundColor(.green)
                            .padding(.horizontal, 6).padding(.vertical, 2)
                            .background(Color.green.opacity(0.15))
                        Text(verbatim: "-\(counts.removed)")
                            .foregroundColor(.red)
                            .padding(.horizontal, 6).padding(.vertical, 2)
                            .background(Color.red.opacity(0.15))
                    }
                    .font(.system(size: 13, weight: .medium, design: .monospaced))
                    .clipShape(RoundedRectangle(cornerRadius: 6))
                }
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

// MARK: - Tool call icons [T-tool-call-icons]

/// An SF Symbol for one tool call. Shell commands get one by what they run
/// (git, a package manager, the network, files, search …) instead of the same
/// terminal glyph for everything. CompatSymbol.resolve supplies a fallback on
/// systems that lack a symbol.
enum ToolCallIcon {
    static func symbol(_ block: AssistantBlock) -> String {
        if ToolCallMeaning.isMCP(block) { return "puzzlepiece.extension" }
        if ToolCallMeaning.skillID(block) != nil { return "book.closed" }
        switch block.kind {
        case .shellTool(let raw):
            return shellSymbol(raw.isEmpty ? block.toolDescription : raw)
        case .fileReadTool: return "eye"
        case .fileWriteTool: return "doc.badge.plus"
        case .fileEditTool: return "square.and.pencil"
        case .browserTool: return "globe"
        case .readImageTool: return "photo"
        case .memoryTool: return "brain.head.profile"
        case .delegateTool: return "person.2"
        case .userAskTool: return "questionmark.bubble"
        default: return "wrench.and.screwdriver"
        }
    }

    /// "Ran" / "Read" / "Edited" …, or the call's state while it runs or
    /// after it failed.
    static func verb(_ block: AssistantBlock) -> String {
        switch block.toolStatus {
        case .streaming, .running: return AppLocalized("Running")
        case .failed: return AppLocalized("Tool Failed")
        case .cancelled: return AppLocalized("Cancelled")
        default: break
        }
        if ToolCallMeaning.isMCP(block) { return AppLocalized("Used MCP") }
        if ToolCallMeaning.skillID(block) != nil { return AppLocalized("Loaded skill") }
        switch block.kind {
        case .shellTool: return AppLocalized("Ran")
        case .fileReadTool, .readImageTool: return AppLocalized("Read")
        case .fileWriteTool: return AppLocalized("Wrote")
        case .fileEditTool: return AppLocalized("Edited")
        case .browserTool: return AppLocalized("Browsed")
        default: return AppLocalized("Used tool")
        }
    }

    /// What the call was about: MCP server · tool, the skill, or its summary.
    @MainActor
    static func detail(_ block: AssistantBlock) -> String {
        if let mcp = ToolCallMeaning.mcpCall(block) {
            return [mcp.server, mcp.tool].filter { !$0.isEmpty }.joined(separator: " · ")
        }
        if let skill = ToolCallMeaning.skillName(block) { return skill }
        // [T-claude-rich-fold] File calls name their file, like Claude.
        switch block.kind {
        case .fileReadTool(let p), .fileWriteTool(let p), .fileEditTool(let p), .readImageTool(let p):
            let name = (p as NSString).lastPathComponent
            if !name.isEmpty { return name }
        default: break
        }
        return (block.toolSummary?.isEmpty == false ? block.toolSummary : nil) ?? block.toolDescription
    }

    /// The program a command line runs: the first word of its first segment,
    /// skipping `cd …`, `sudo`, `env`, `time` and VAR=value prefixes.
    static func program(_ command: String) -> String {
        let segments = command.components(separatedBy: CharacterSet(charactersIn: "&;|\n"))
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        for segment in segments {
            var words = segment.split(separator: " ").map(String.init)
            while let first = words.first,
                  ["sudo", "env", "time", "nohup", "exec", "timeout"].contains(first)
                    || first.contains("=") || Int(first) != nil {
                words.removeFirst()
            }
            guard let first = words.first else { continue }
            if first == "cd" || first == "export" || first == "set" || first == "source" || first == "." { continue }
            return (first as NSString).lastPathComponent.lowercased()
        }
        return ""
    }

    static func shellSymbol(_ command: String) -> String {
        let p = program(command)
        switch p {
        case "git", "gh": return "arrow.triangle.branch"
        case "python", "python3", "node", "deno", "bun", "ruby", "perl", "php", "lua", "swift", "go", "java", "kotlin":
            return "curlybraces"
        case "pip", "pip3", "npm", "pnpm", "yarn", "npx", "apk", "apt", "apt-get", "brew", "cargo", "gem", "conda", "uv":
            return "shippingbox"
        case "curl", "wget", "ping", "ssh", "scp", "rsync", "nc", "dig", "nslookup", "ifconfig", "ip", "netstat", "traceroute":
            return "network"
        case "ls", "tree", "find", "du", "df", "stat", "file", "realpath", "pwd":
            return "folder"
        case "cat", "head", "tail", "less", "more", "bat", "wc", "nl", "diff", "cmp":
            return "doc.plaintext"
        case "grep", "rg", "ag", "awk", "sed", "jq", "sort", "uniq", "cut", "tr", "xargs":
            return "magnifyingglass"
        case "rm", "rmdir", "shred":
            return "trash"
        case "mkdir", "touch", "cp", "mv", "ln", "chmod", "chown", "install":
            return "doc.on.doc"
        case "tar", "zip", "unzip", "gzip", "gunzip", "7z", "xz", "bzip2":
            return "archivebox"
        case "ps", "top", "htop", "kill", "killall", "pkill", "pgrep", "free", "uptime", "uname", "lsof":
            return "cpu"
        case "make", "cmake", "gcc", "g++", "clang", "cc", "ld", "ninja", "meson", "xcodebuild", "swiftc", "javac", "rustc", "tsc":
            return "hammer"
        case "echo", "printf", "cowsay", "figlet":
            return "text.alignleft"
        case "docker", "podman", "kubectl":
            return "cube.box"
        case "ffmpeg", "ffprobe", "convert", "magick", "sox", "yt-dlp":
            return "film"
        case "sqlite3", "mysql", "psql", "redis-cli", "mongo":
            return "cylinder.split.1x2"
        case "date", "sleep", "cal", "watch":
            return "clock"
        case "open", "say", "pbcopy", "pbpaste", "minis-device":
            return "iphone"
        default:
            if p.hasPrefix("minis-") { return "sparkles" }
            return "terminal"
        }
    }
}

// MARK: - Fold summary [T-claude-rich-fold]

/// What one folded run did, counted by kind, for the Claude-style summary.
struct ToolFoldSummary: Equatable {
    var read = 0
    var wrote = 0
    var edited = 0
    var commands = 0
    var browsed = 0
    var mcp = 0
    var other = 0
    var added = 0
    var removed = 0

    init<C: Collection>(_ blocks: C) where C.Element == AssistantBlock {
        for block in blocks where block.toolStatus != nil {
            if ToolCallMeaning.isMCP(block) { mcp += 1; continue }
            switch block.kind {
            case .fileReadTool, .readImageTool: read += 1
            case .fileWriteTool:
                wrote += 1
                let c = EditDiffStats.counts(block); added += c.added; removed += c.removed
            case .fileEditTool:
                edited += 1
                let c = EditDiffStats.counts(block); added += c.added; removed += c.removed
            case .shellTool: commands += 1
            case .browserTool: browsed += 1
            default: other += 1
            }
        }
    }

    /// "Read 2 files, edited 1 file, ran 3 commands".
    var text: String {
        var parts: [String] = []
        if read > 0 { parts.append(AppLocalized("Read \(read) files")) }
        if edited > 0 { parts.append(AppLocalized("Edited \(edited) files")) }
        if wrote > 0 { parts.append(AppLocalized("Wrote \(wrote) files")) }
        if commands > 0 { parts.append(AppLocalized("Ran \(commands) commands")) }
        if browsed > 0 { parts.append(AppLocalized("Browsed \(browsed) pages")) }
        if mcp > 0 { parts.append(AppLocalized("Used \(mcp) MCP tools")) }
        if other > 0 { parts.append(AppLocalized("Used \(other) tools")) }
        return parts.joined(separator: AppLocalized("list.separator"))
    }

    /// The kind that stands for the run: one kind only gets its own icon.
    var icon: String {
        let kinds = [read, wrote + edited, commands, browsed, mcp, other].filter { $0 > 0 }.count
        guard kinds == 1 else { return "list.bullet" }
        if read > 0 { return "eye" }
        if wrote + edited > 0 { return "square.and.pencil" }
        if commands > 0 { return "terminal" }
        if browsed > 0 { return "globe" }
        if mcp > 0 { return "puzzlepiece.extension" }
        return "wrench.and.screwdriver"
    }
}

/// "+40 -3" — added lines in blue, removed in red.
struct DiffStatText: View {
    let added: Int
    let removed: Int

    var body: some View {
        HStack(spacing: 4) {
            Text(verbatim: "+\(added)").foregroundColor(.blue)
            Text(verbatim: "-\(removed)").foregroundColor(.red)
        }
        .font(.system(size: 13, weight: .medium, design: .monospaced))
    }
}

// MARK: - Skill and MCP calls [T-claude-skill-mcp]

/// What a tool call really is, for the Claude tool-call style: reading a
/// skill's SKILL.md is "loading a skill", and a `minis-mcp-cli call` command
/// is an MCP tool call, not a shell command.
enum ToolCallMeaning {
    /// The skill id when this block reads a SKILL.md. Safe off the main actor.
    ///
    /// [T-skill-row-robust] The row used to vanish whenever the read did not
    /// look exactly like `file_read /var/minis/skills/<id>/SKILL.md`: a path
    /// with `//` or `./`, a lower-case `skill.md`, a path still streaming in
    /// the tool description, or the model loading it with `cat`/`head`/`sed`
    /// through shell_execute. All of those are loading a skill too.
    static func skillID(_ block: AssistantBlock) -> String? {
        switch block.kind {
        case .fileReadTool(let path):
            return skillID(inPath: path.isEmpty ? block.toolDescription : path)
        case .shellTool(let raw):
            let command = raw.isEmpty ? block.toolDescription : raw
            // A single read of one SKILL.md, nothing else in the command.
            guard command.count < 300, !command.contains("&&"), !command.contains(";"),
                  !command.contains("|"), !command.contains(">") else { return nil }
            let words = command.split(whereSeparator: { $0 == " " || $0 == "\t" || $0 == "\n" }).map(String.init)
            guard let first = words.first,
                  ["cat", "head", "sed", "less", "more", "tail"].contains((first as NSString).lastPathComponent),
                  let pathWord = words.last(where: { $0.lowercased().hasSuffix("skill.md") || $0.lowercased().hasSuffix("skill.md'") || $0.lowercased().hasSuffix("skill.md\"") })
            else { return nil }
            return skillID(inPath: pathWord.trimmingCharacters(in: CharacterSet(charactersIn: "'\"")))
        default:
            return nil
        }
    }

    static func skillID(inPath raw: String) -> String? {
        var path = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        while path.contains("//") { path = path.replacingOccurrences(of: "//", with: "/") }
        path = path.replacingOccurrences(of: "/./", with: "/")
        let marker = "/var/minis/skills/"
        guard let r = path.range(of: marker), path.lowercased().hasSuffix("/skill.md") else { return nil }
        let id = String(path[r.upperBound...].dropLast("/SKILL.md".count))
        guard !id.isEmpty, !id.contains("/") else { return nil }
        return id
    }

    /// The skill's display name when this block reads a SKILL.md.
    @MainActor
    static func skillName(_ block: AssistantBlock) -> String? {
        guard let id = skillID(block) else { return nil }
        let name = SkillStore.shared.skills.first(where: { $0.id == id })?.name ?? id
        return name.isEmpty ? id : name
    }

    /// (server, tool) when this block runs `minis-mcp-cli call|tools|info`.
    static func mcpCall(_ block: AssistantBlock) -> (server: String, tool: String)? {
        guard case .shellTool(let raw) = block.kind else { return nil }
        let command = raw.isEmpty ? block.toolDescription : raw
        let words = command.split(whereSeparator: { $0 == " " || $0 == "\t" }).map(String.init)
        guard let start = words.firstIndex(where: { ($0 as NSString).lastPathComponent == "minis-mcp-cli" }),
              start + 1 < words.count else { return nil }
        let sub = words[start + 1]
        let server = start + 2 < words.count ? words[start + 2] : ""
        switch sub {
        case "call":
            let tool = start + 3 < words.count ? words[start + 3] : ""
            return (server, tool)
        case "tools", "info", "ping":
            return (server, sub)
        case "list":
            return ("", "list")
        default:
            return nil
        }
    }

    static func isMCP(_ block: AssistantBlock) -> Bool { mcpCall(block) != nil }

    /// [T-claude-todo-row] A `todo_write` call: drawn as the checklist itself.
    static func isTodo(_ block: AssistantBlock) -> Bool {
        if case .shellTool(let raw) = block.kind { return raw == TodoPlan.toolName }
        return false
    }
}

/// [T-claude-todo-row] Claude Code's task list: "Update Todos" then
/// "⎿ ☐ / ☒ item" lines, the done ones struck through and the current one bold.
struct ClaudeTodoRow: View {
    @ObservedObject var block: AssistantBlock

    private struct Line: Identifiable {
        let id: Int
        let text: String
        let state: Int  // 0 pending, 1 in progress, 2 done
    }

    private var lines: [Line] {
        // A reloaded block holds the model-facing acknowledgement, not the
        // checklist: rebuild it from the call's own arguments then.
        var source = block.content
        if !source.contains("✅"), !source.contains("🔄"), !source.contains("⬜️"), !source.contains("⬜"),
           let args = block.toolInputArgs {
            source = TodoPlan.parse(args).rendered
        }
        var out: [Line] = []
        for raw in source.components(separatedBy: .newlines) {
            let t = raw.trimmingCharacters(in: .whitespaces)
            let state: Int
            let body: String
            if t.hasPrefix("✅") { state = 2; body = String(t.dropFirst()) }
            else if t.hasPrefix("🔄") { state = 1; body = String(t.dropFirst()) }
            else if t.hasPrefix("⬜️") { state = 0; body = String(t.dropFirst()) }
            else if t.hasPrefix("⬜") { state = 0; body = String(t.dropFirst()) }
            else { continue }
            out.append(Line(id: out.count, text: body.trimmingCharacters(in: .whitespaces), state: state))
        }
        return out
    }

    var body: some View {
        let items = lines
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 10) {
                Image(systemName: CompatSymbol.resolve("checklist"))
                    .font(.system(size: 16))
                    .frame(width: 22)
                Text(verbatim: AppLocalized("Update Todos")
                        + (items.isEmpty ? "" : " · \(items.filter { $0.state == 2 }.count)/\(items.count)"))
                    .font(.system(size: 15))
            }
            .foregroundColor(ChatColors.secondaryText)
            ForEach(items) { item in
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(verbatim: item.id == 0 ? "⎿" : " ")
                        .font(.system(size: 13))
                        .foregroundColor(ChatColors.tertiaryText)
                        .frame(width: 14, alignment: .leading)
                    Image(systemName: CompatSymbol.resolve(item.state == 2 ? "checkmark.square.fill" : "square"))
                        .font(.system(size: 13))
                        .foregroundColor(item.state == 2 ? .green : (item.state == 1 ? ChatColors.primaryText : ChatColors.secondaryText))
                    Text(verbatim: item.text)
                        .font(.system(size: 14, weight: item.state == 1 ? .semibold : .regular))
                        .strikethrough(item.state == 2, color: ChatColors.tertiaryText)
                        .foregroundColor(item.state == 2 ? ChatColors.tertiaryText
                                         : (item.state == 1 ? ChatColors.primaryText : ChatColors.secondaryText))
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.leading, 10)
            }
        }
        .padding(.horizontal, 2)
        .padding(.vertical, 4)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// "Loaded skill <name>  ›" — a skill read as its own row in the Claude style.
struct ClaudeSkillRow: View {
    @ObservedObject var block: AssistantBlock
    let name: String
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
                Image(systemName: CompatSymbol.resolve("book.closed"))
                    .font(.system(size: 16))
                    .frame(width: 22)
                Text(verbatim: AppLocalized("Loaded skill") + " " + name)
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

// MARK: - Particle dissolve  [T-thinking-dissolve]

/// When thinking ends and the reply starts, the status words break into
/// particles that drift up and scatter (like deleting a message in iMessage).
///
/// The line itself leaves the list at once (its cell shrinks), so the effect
/// is drawn on the window: the text is re-rendered into a bitmap at the frame
/// it last occupied, its opaque pixels become small layers, and those fly
/// off left to right. Nothing in the list waits for it.
@MainActor
enum ParticleDissolve {
    static func fire(text: String, font: UIFont, color: UIColor, at frame: CGRect) {
        guard ThinkingIndicatorStyle.dissolve, !text.isEmpty,
              frame.width > 4, frame.height > 4,
              let window = UIApplication.shared.connectedScenes
                .compactMap({ $0 as? UIWindowScene })
                .flatMap(\.windows).first(where: \.isKeyWindow),
              window.bounds.intersects(frame) else { return }

        // Render the words as they looked.
        let attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: color]
        let textSize = (text as NSString).size(withAttributes: attrs)
        let size = CGSize(width: min(frame.width, ceil(textSize.width) + 2), height: max(frame.height, ceil(textSize.height)))
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let image = UIGraphicsImageRenderer(size: size, format: format).image { _ in
            (text as NSString).draw(at: CGPoint(x: 0, y: (size.height - textSize.height) / 2), withAttributes: attrs)
        }
        guard let cg = image.cgImage,
              let data = cg.dataProvider?.data,
              let bytes = CFDataGetBytePtr(data) else { return }
        let bpr = cg.bytesPerRow
        let bpp = cg.bitsPerPixel / 8
        guard bpp >= 4 else { return }

        let container = CALayer()
        container.frame = CGRect(origin: frame.origin, size: size)
        window.layer.addSublayer(container)

        let step = 2
        var count = 0
        for y in stride(from: 0, to: cg.height, by: step) {
            for x in stride(from: 0, to: cg.width, by: step) {
                let o = y * bpr + x * bpp
                // Alpha is last or first depending on the bitmap; take the max
                // of both ends so either layout works.
                let alpha = max(bytes[o + 3], bytes[o])
                guard alpha > 70 else { continue }
                count += 1
                if count > 900 { break }
                let p = CALayer()
                p.frame = CGRect(x: CGFloat(x), y: CGFloat(y), width: 1.8, height: 1.8)
                p.cornerRadius = 0.9
                p.backgroundColor = color.cgColor
                container.addSublayer(p)

                // Left to right, like the iMessage sweep.
                let delay = Double(x) / Double(max(1, cg.width)) * 0.35 + Double.random(in: 0...0.08)
                let dx = CGFloat.random(in: -22...38)
                let dy = CGFloat.random(in: -34 ... -6)
                let duration = Double.random(in: 0.55...0.9)
                let move = CABasicAnimation(keyPath: "position")
                move.toValue = CGPoint(x: p.position.x + dx, y: p.position.y + dy)
                let fade = CABasicAnimation(keyPath: "opacity")
                fade.toValue = 0
                let shrink = CABasicAnimation(keyPath: "transform.scale")
                shrink.toValue = CGFloat.random(in: 0.2...0.6)
                let group = CAAnimationGroup()
                group.animations = [move, fade, shrink]
                group.duration = duration
                group.beginTime = CACurrentMediaTime() + delay
                group.timingFunction = CAMediaTimingFunction(name: .easeOut)
                group.fillMode = .both
                group.isRemovedOnCompletion = false
                p.add(group, forKey: "dissolve")
            }
            if count > 900 { break }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
            container.removeFromSuperlayer()
        }
    }
}

extension View {
    /// [T-thinking-dissolve] Remembers where this text sits on screen so it
    /// can dissolve there after it is gone.
    func trackDissolveFrame(_ frame: Binding<CGRect>) -> some View {
        compatOnGeometryChange(for: CGRect.self) { $0.globalFrame } action: { frame.wrappedValue = $0 }
    }
}
