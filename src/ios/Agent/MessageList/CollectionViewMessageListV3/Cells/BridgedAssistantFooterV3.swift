//
//  BridgedAssistantFooterV3.swift
//  Minis - V3 chat message list (Agent/MessageList/CollectionViewMessageListV3)
//
//  Cell content for the assistant footer row: typing indicator (with the
//  retry marker), error, resume banner, token usage, and its long-press menu.
//  Its height shape is tracked by +BridgeUpdates / +FooterHeight. Hosted by
//  AssistantFooterCellV3.
//
//  File map and split rules: CollectionViewMessageListV3.swift (this folder).
//

import SwiftUI
import UIKit
import Combine
import UniformTypeIdentifiers

/// Footer: typing indicator, error, resume banner, token usage.
/// V3: No GeometryReader. Sheet moved to zero-size overlay to prevent
/// inflated self-sizing from sheet-capable view modifiers.
struct BridgedAssistantFooterV3: View {
    @ObservedObject var message: ChatMessage
    @ObservedObject var bridge: CellStateBridgeV2
    var maxWidth: CGFloat
    /// [T-retry-log-sheet] Which conversation's retry log the marker reads.
    var retryLogKey: String
    /// [T-background-tasks-line] Only the last reply shows the app-wide
    /// background task count.
    var isLastAssistant: Bool = false
    /// [T-background-tasks-line] Last count drawn; a change re-measures the footer.
    @State private var backgroundTasks = 0
    private let backgroundTick = Timer.publish(every: 1, on: .main, in: .common).autoconnect()
    @ObservedObject private var retryLog = RetryLogStore.shared
    @State private var showRetryLog = false
    /// [T-in-chat-search] Highlights for the error line; "Search in Chat".
    @Environment(\.chatSearchHighlights) private var searchHighlights

    // showUsage and usageContentVisible are on bridge, toggled by double-tap on block cells.

    /// [T-ios-typing-indicator-scope] Single source of truth on `ChatMessage`
    /// — see `shouldShowTypingIndicator` for the per-round semantics.
    /// [T-claude-thinking-indicator] Sub agents of this turn still running.
    private var runningDelegations: Int {
        // [T-running-tasks-sheet] This conversation's live tasks only.
        RunningTasks.count(sessionId: retryLogKey)
    }

    private var showsTypingIndicator: Bool {
        bridge.isActiveMessage && message.shouldShowTypingIndicator
    }

    /// [T-thinking-plain] Thinking blocks are hidden (Appearance → Thinking
    /// Style → Not Shown) and the model is reasoning right now: without a
    /// stand-in the reply looks stalled.
    private var showsHiddenThinking: Bool {
        FooterExtras.showsHiddenThinking(message: message, bridge: bridge)
    }

    /// [T-background-tasks-line] Background tools / sub agents still running
    /// after the turn ended, Claude style: a blue line at the bottom.
    private var showsBackgroundTasks: Bool {
        isLastAssistant && !showsTypingIndicator && backgroundTasks > 0
            && ThinkingIndicatorStyle.current == .claude
    }

    /// [T-reply-actions] Copy / read aloud under a finished reply.
    private var showsReplyActions: Bool {
        FooterExtras.showsReplyActions(message: message, isActive: bridge.isActiveMessage)
    }

    /// [T-turn-diff]
    private var showsTurnDiff: Bool {
        TurnDiff.showsSummary(message, isActive: bridge.isActiveMessage)
    }

    /// True when any of the footer's conditional sections will actually
    /// render. When false the footer should collapse to zero height so it
    /// doesn't insert a phantom 4pt gap between the last assistant block
    /// and the next user message.
    private var hasFooterContent: Bool {
        let showTyping = showsTypingIndicator
        let showError = message.error != nil
        let showResume = bridge.canResume && message.error == nil
        let showUsageRow = bridge.showUsage
        return showTyping || showError || showResume || showUsageRow
            || showsHiddenThinking || showsBackgroundTasks || showsTurnDiff || showsReplyActions
    }

    /// Regeneration is limited to a text answer (possibly with reasoning),
    /// never an interrupted turn containing executed tools.
    static func canSafelyRetryPlainReply(_ message: ChatMessage) -> Bool {
        guard message.role == .assistant, !message.blocks.isEmpty else { return false }
        return message.blocks.allSatisfy { block in
                switch block.kind {
                case .text, .thinking: return true
                default: return false
                }
            }
            && message.blocks.contains { block in
                if case .text = block.kind { return block.content.contains { !$0.isWhitespace } }
                return false
            }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            // Typing indicator — "request out, nothing back yet", evaluated per
            // ROUND. See `ChatMessage.shouldShowTypingIndicator`.
            if showsTypingIndicator {
                // [T-retry-log-sheet] A yellow retry marker in front of the
                // indicator, only WHILE a retry is under way (see
                // RetryLogStore.isRetrying). Same line, no extra height, so
                // its appearing needs no footer re-measure.
                HStack(spacing: 6) {
                    if retryLog.isRetrying(key: retryLogKey) {
                        RetryMarkerButton { showRetryLog = true }
                    }
                    if ThinkingIndicatorStyle.current == .claude {
                        // [T-claude-thinking-indicator]
                        ClaudeWorkingIndicator(messageId: message.id,
                                               runningTasks: runningDelegations,
                                               sessionId: retryLogKey,
                                               dissolveOnExit: { [message] in
                                                   // Leaving because the reply text started.
                                                   guard let last = message.blocks.last, case .text = last.kind else { return false }
                                                   return last.content.contains(where: { !$0.isWhitespace })
                                               })
                    } else {
                        TypingIndicator()
                    }
                }
            }

            // [T-thinking-plain] Stand-in for a hidden, streaming thinking block.
            if showsHiddenThinking && !showsTypingIndicator, let thinking = message.blocks.last {
                // Same status line as a visible block's header: time and
                // "almost done thinking".
                ClaudeThinkingHeader(blockId: thinking.id, isStreaming: true, block: thinking)
            }

            // [T-turn-diff] The reply's file changes, once it is done.
            if showsTurnDiff {
                TurnDiffChip(changes: TurnDiff.changes(message.blocks))
                    .padding(.vertical, 4)
            }

            // [T-reply-actions] Claude style: copy and read-aloud icons at the
            // end of a finished reply.
            if showsReplyActions {
                ReplyActionsRow(text: FooterExtras.replyText(message), onReadAloud: bridge.onReadAloud)
            }

            // [T-background-tasks-line]
            if showsBackgroundTasks {
                // [T-running-tasks-sheet] Tap to see and stop them.
                HStack(spacing: 8) {
                    ClaudeSpinner(size: 13, color: .blue)
                    Text(AppLocalized("\(backgroundTasks) running tasks"))
                        .font(.system(size: 13, weight: .medium))
                        .foregroundColor(.blue)
                    Image(systemName: CompatSymbol.resolve("chevron.right"))
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundColor(.blue)
                }
                .contentShape(Rectangle())
                .onTapGesture { RunningTasks.presentSheet(sessionId: retryLogKey) }
            }

            // Inline error
            if let error = message.error {
                inlineError(error)
            }

            // Resume banner
            if bridge.canResume && message.error == nil {
                resumeBanner
            }

            // Token usage
            if bridge.showUsage {
                HStack(spacing: 6) {
                    if let usage = message.usage {
                        usageCapsule(usage)
                            .opacity(bridge.usageContentVisible ? 1 : 0)
                    }
                    Spacer()
                    // [T-usage-capsule-time] The completion clock sits at the
                    // far RIGHT of the row, on its own — not inside the usage
                    // capsule. It answers a different question ("when did this
                    // land") from the capsule's ("what did it cost"), and the
                    // capsule is a variable-width run of numbers, so a time
                    // tacked onto its end drifted horizontally from reply to
                    // reply. Anchored past the Spacer it lines up down the
                    // whole conversation and stays readable as a column.
                    //
                    // Gated on showUsage too, so it reveals and hides with the
                    // capsule rather than lingering on its own after a tap.
                    if bridge.showUsage, let completedAt = message.completedAt {
                        Text(Self.completedAtFormatter.string(from: completedAt))
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundColor(ChatColors.tertiaryText)
                            .opacity(bridge.usageContentVisible ? 1 : 0)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .frame(maxWidth: maxWidth > 0 ? maxWidth : nil, alignment: .leading)
        .frame(maxWidth: .infinity)
        .padding(.horizontal, hasFooterContent ? 16 : 0)
        .padding(.vertical, hasFooterContent ? 2 : 0)
        .environment(\.chatSearchDimmed, message.isCompactedHistory)
        .opacity(message.isCompactedHistory ? 0.5 : 1.0)
        .accessibilityIdentifier("assistantFooter")
        // [T-background-tasks-line] Background work finishes on its own
        // schedule, outside any list update: poll the count and, when it
        // changes, ask the list to re-snapshot (which re-measures footers).
        .onReceive(backgroundTick) { _ in
            let n = isLastAssistant ? runningDelegations : 0
            guard n != backgroundTasks else { return }
            backgroundTasks = n
            NotificationCenter.default.post(name: .messageListNeedsResnapshot, object: nil)
        }
        // Sheet + contextMenu on zero-size overlay so they don't inflate self-sizing.
        // Both .sheet and .contextMenu wrap the view in interaction containers that
        // report inflated heights to systemLayoutSizeFitting, causing height oscillation.
        .overlay(Group {
            Color.clear.frame(width: 0, height: 0)
                // [T-retry-log-sheet] The retry details, on the same zero-size view.
                .sheet(isPresented: $showRetryLog) {
                    RetryLogSheet(key: retryLogKey)
                }
                .contextMenu {
                    Button {
                        let text = message.blocks
                            .filter { if case .text = $0.kind { return true }; return false }
                            .map(\.content).joined(separator: "\n\n")
                        UIPasteboard.general.string = text
                    } label: {
                        Label(LKey("Copy All"), systemImage: CompatSymbol.resolve("doc.on.doc"))
                    }
                    Button {
                        let text = message.blocks
                            .filter { if case .text = $0.kind { return true }; return false }
                            .map(\.content).joined(separator: "\n\n")
                        UIPasteboard.general.string = text
                    } label: {
                        Label(LKey("Copy as Markdown"), systemImage: CompatSymbol.resolve("text.quote"))
                    }
                    if let onReadAloud = bridge.onReadAloud {
                        Button {
                            onReadAloud()
                        } label: {
                            Label(LKey("Read from Start"), systemImage: CompatSymbol.resolve("play.circle"))
                        }
                        // Greyed out while streaming so it can't clash with the
                        // live streaming TTS of the same reply.
                        .disabled(bridge.isStreaming)
                    }
                    if let onShareMessages = bridge.onShareMessages {
                        Button {
                            onShareMessages()
                        } label: {
                            Label(LKey("Share Chat…"), systemImage: CompatSymbol.resolve("square.and.arrow.up"))
                        }
                    }
                    // [T-in-chat-search]
                    if let open = searchHighlights?.openSearch {
                        Button {
                            open(nil)
                        } label: {
                            Label(LKey("Search in Chat"), systemImage: CompatSymbol.resolve("magnifyingglass"))
                        }
                    }
                    if let onForceSync = bridge.onForceSync {
                        Divider()
                        Button {
                            onForceSync()
                        } label: {
                            Label(LKey("Force Sync"), systemImage: CompatSymbol.resolve("arrow.triangle.2.circlepath.icloud"))
                        }
                    }
                    if let onCompact = bridge.onCompact {
                        Divider()
                        // `Button(role:)` is iOS 15 — same action,
                        // only the destructive tint is lost here.
                        Button {
                            onCompact()
                        } label: {
                            Label(LKey("Compact Above"), systemImage: CompatSymbol.resolve("arrow.down.right.and.arrow.up.left"))
                        }
                    }
                }
        })
    }

    // MARK: - Footer sub-views

    @ViewBuilder
    private func inlineError(_ error: String) -> some View {
        HStack(alignment: .center, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: CompatSymbol.resolve("exclamationmark.triangle.fill"))
                    .font(.caption).foregroundColor(.red)
                let shown = message.r32FailedAccountSuffix.map { "WorkBuddy · " + $0 + " " + R20UIStrings.text("授权失败", "authorization failed") } ?? error
                SearchHighlightText(shown, key: ChatSearchUnitKey(messageId: message.id, blockId: nil, field: .footerError))
                    .font(.caption).foregroundColor(.red).lineLimit(message.r32FailedAccountSuffix == nil ? 2 : 1)
            }
            .contentShape(Rectangle())
            .contextMenu {
                Button {
                    UIPasteboard.general.string = error
                } label: {
                    Label(LKey("Copy Error"), systemImage: CompatSymbol.resolve("doc.on.doc"))
                }
            }
            Spacer()
            if bridge.autoRetryAttempt > 0 {
                Text("Retry in \(bridge.autoRetryCountdown)s (\(bridge.autoRetryAttempt)/\(AIChatViewModel.retryDelays.count))")
                    .font(.caption.weight(.semibold)).foregroundColor(.secondary)
                    .padding(.horizontal, 12).padding(.vertical, 6)
                    .background(Color.secondary.opacity(0.12)).clipShape(Capsule())
            } else if let onRetry = bridge.onRetry {
                Button(action: onRetry) {
                    HStack(spacing: 4) {
                        Image(systemName: CompatSymbol.resolve("arrow.clockwise")).font(.caption.weight(.semibold))
                        Text(AppLocalized("Retry")).font(.caption.weight(.semibold))
                    }
                    .foregroundColor(ChatColors.primaryText)
                    .padding(.horizontal, 12).padding(.vertical, 6)
                    .background(ChatColors.primaryText.opacity(0.15)).clipShape(Capsule())
                }
            }
        }
        .padding(10).frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.red.opacity(0.12)).clipShape(RoundedRectangle(cornerRadius: 10))
    }

    private var resumeBanner: some View {
        HStack(alignment: .center, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: CompatSymbol.resolve("pause.circle.fill")).font(.caption).foregroundColor(.orange)
                Text(AppLocalized("Interrupted — tap Resume to continue")).font(.caption).foregroundColor(.secondary)
            }
            Spacer()
            if let onResume = bridge.onResume {
                Button(action: onResume) {
                    HStack(spacing: 4) {
                        Image(systemName: CompatSymbol.resolve("play.fill")).font(.caption.weight(.semibold))
                        Text(AppLocalized("Resume")).font(.caption.weight(.semibold))
                    }
                    .foregroundColor(.white)
                    .padding(.horizontal, 12).padding(.vertical, 6)
                    .background(Color.orange).clipShape(Capsule())
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(AppLocalized("Resume"))
                .accessibilityHint(AppLocalized("Continue the interrupted response"))
            }
            if Self.canSafelyRetryPlainReply(message), let onRetry = bridge.onRetry {
                Button(action: onRetry) {
                    HStack(spacing: 4) {
                        Image(systemName: CompatSymbol.resolve("arrow.clockwise")).font(.caption.weight(.semibold))
                        Text(AppLocalized("Retry")).font(.caption.weight(.semibold))
                    }
                    .foregroundColor(ChatColors.primaryText)
                    .padding(.horizontal, 12).padding(.vertical, 6)
                    .background(ChatColors.primaryText.opacity(0.15)).clipShape(Capsule())
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(AppLocalized("Retry"))
                .accessibilityHint(AppLocalized("Retry this text-only response without repeating tools"))
            }
        }
        // The transparent part of each 44pt hit target already provides most
        // of the vertical margin around the compact, legacy-sized capsules.
        .padding(.horizontal, 10).padding(.vertical, 2)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.orange.opacity(0.08)).clipShape(RoundedRectangle(cornerRadius: 10))
    }

    /// [T-usage-capsule-time] 24-hour HH:mm, locale-pinned.
    ///
    /// `en_US_POSIX` is not cosmetic: a bare `dateFormat = "HH:mm"` is still
    /// resolved against the device locale, and a region on a 12-hour clock
    /// renders it as 12-hour. Static so the DateFormatter alloc is not paid
    /// per message per render pass. Mirrors ChatMessageRow's formatter.
    private static let completedAtFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "HH:mm"
        return f
    }()

    @ViewBuilder
    private func usageCapsule(_ usage: TokenUsage) -> some View {
        HStack(spacing: 4) {
            Image(systemName: CompatSymbol.resolve("speedometer")).font(.system(size: 9))
            Text(usageSummary(usage)).font(.system(size: 10, design: .monospaced))
        }
        .foregroundColor(ChatColors.tertiaryText)
        .padding(.horizontal, 8).padding(.vertical, 3)
        .background(ChatColors.userBubble.opacity(0.6)).clipShape(Capsule())
        .transition(.opacity.combined(with: .scale(scale: 0.8)))
    }

    private func usageSummary(_ u: TokenUsage) -> String {
        var parts: [String] = []
        if u.latestContextTokens > 0 { parts.append("ctx:\(fmtTok(u.latestContextTokens))") }
        parts.append("in:\(fmtTok(u.inputTokens))")
        parts.append("out:\(fmtTok(u.outputTokens))")
        if u.cacheReadTokens > 0 { parts.append("cache:\(fmtTok(u.cacheReadTokens))") }
        if u.cacheCreationTokens > 0 { parts.append("+cache:\(fmtTok(u.cacheCreationTokens))") }
        return parts.joined(separator: " ")
    }
    private func fmtTok(_ c: Int) -> String {
        c >= 1000 ? (c >= 10000 ? "\(c/1000)k" : String(format: "%.1fk", Double(c)/1000)) : "\(c)"
    }
}

/// [T-thinking-plain] Footer predicates shared by the view and its height shape.
enum FooterExtras {
    /// [T-reply-actions] Claude tool-call style, the reply is done and has text.
    static func showsReplyActions(message: ChatMessage, isActive: Bool) -> Bool {
        ToolCallStyle.current == .claude && !isActive && message.role == .assistant
            && message.blocks.contains { block in
                if case .text = block.kind { return block.content.contains { !$0.isWhitespace } }
                return false
            }
    }

    /// The reply's text blocks, as the long-press "Copy All" copies them.
    static func replyText(_ message: ChatMessage) -> String {
        message.blocks
            .filter { if case .text = $0.kind { return true }; return false }
            .map(\.content).joined(separator: "\n\n")
    }

    static func showsHiddenThinking(message: ChatMessage, bridge: CellStateBridgeV2) -> Bool {
        guard ThinkingPlainStyle.hidesThinking, bridge.isActiveMessage,
              let last = message.blocks.last else { return false }
        if case .thinking = last.kind { return true }
        return false
    }
}

/// [T-reply-actions] Copy (two squares, a check for a moment after copying)
/// and read aloud (play), like the icons under a Claude reply.
struct ReplyActionsRow: View {
    let text: String
    let onReadAloud: (() -> Void)?
    @State private var copied = false

    var body: some View {
        HStack(spacing: 20) {
            Button {
                UIPasteboard.general.string = text
                copied = true
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { copied = false }
            } label: {
                Image(systemName: CompatSymbol.resolve(copied ? "checkmark" : "square.on.square"))
                    .font(.system(size: 17))
                    .frame(width: 28, height: 28)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel(AppLocalized("Copy All"))
            if let onReadAloud {
                Button(action: onReadAloud) {
                    Image(systemName: CompatSymbol.resolve("play"))
                        .font(.system(size: 17))
                        .frame(width: 28, height: 28)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel(AppLocalized("Read from Start"))
            }
        }
        .buttonStyle(.plain)
        .foregroundColor(ChatColors.secondaryText)
        .padding(.vertical, 2)
    }
}
