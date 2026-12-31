//
//  TokenUsageSheet.swift
//  Minis - chat page (AIChatView)
//
//  Token usage of this session (input / output / cache) and its StatRow.
//
//  Map of the AIChatView files: AIChatView/AIChatView.swift.
//
//  R19.2: every label / value goes through AppLocalized / LKey (zh-Hans + all
//  other locales). The estimated cost now resolves its rates from
//  PriceCatalogStore: user custom > live models.dev > built-in verified seed;
//  unknown stays "—". The R19 cost formula (UsageCostSnapshot) is unchanged.
//

import AVFoundation
import AVKit
import Combine
import GameController
import PhotosUI
import QuickLook
import SwiftUI
import UIKit
import UniformTypeIdentifiers
import WebKit

// MARK: - Token Usage Sheet

struct TokenUsageSheet: View {
    @ObservedObject var vm: AIChatViewModel
    @ObservedObject private var priceStore: PriceCatalogStore
    @Environment(\.presentationMode) private var presentationMode

    init(vm: AIChatViewModel) {
        self.vm = vm
        _priceStore = ObservedObject(wrappedValue: PriceCatalogStore.shared)
    }

    var body: some View {
        CompatNavigationStack {
            List {
                let s = vm.sessionTokenStats
                let searchAttribution = WebSearchService.AttributionStore.snapshot(sessionId: vm.sessionId)
                let cost = UsageCostSnapshot(basis: .reportedSession, input: s.input,
                    cacheRead: s.cacheRead, cacheWrite: s.cacheWrite, output: s.output,
                    independentSearchRequests: searchAttribution?.independentRequests)
                let currentEntry = vm.resolveCurrentEntry()
                let currentModelId = currentEntry?.model.id
                let hasVisibleAssistantOutputWithoutUsage = vm.messages.contains { message in
                    message.role == .assistant && message.usage == nil
                        && (!message.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                            || !message.blocks.isEmpty)
                }
                let attributedModelIds = Set(vm.messages.compactMap { $0.usage?.calibrationModelId })
                let usageMessages = vm.messages.filter { $0.role == .assistant && $0.usage != nil }
                let allUsageMessagesHaveModelId = !usageMessages.isEmpty
                    && usageMessages.allSatisfy { $0.usage?.calibrationModelId != nil }
                let sessionModelId = attributedModelIds.count == 1 ? attributedModelIds.first : currentModelId
                // A missing calibration id means legacy/unattributed, not a
                // distinct model. It must not by itself turn a known single-
                // model session into a cross-model session. If we do have an
                // attributed model, require it to match the selected entry;
                // multiple known ids remain ambiguous.
                // Read-only lookup of the provider instance behind the current
                // (or reported) model — used only to pick the right price key.
                let currentInstance: ProviderInstance? = currentEntry.flatMap {
                    ProviderConfigStore.shared.instance(for: $0.providerInstanceId)
                }
                let sessionHasNoConflictingModelAttribution = attributedModelIds.count <= 1
                    && (attributedModelIds.first == nil || attributedModelIds.first == currentModelId)
                // calibrationModelId records a model id, not provider identity.
                // Missing IDs do not imply cross-model use, but they are not
                // enough evidence for a provider-specific bill either.
                let ambiguousProvider = currentEntry.map { active in
                    ProviderConfigStore.shared.modelEntries.contains {
                        $0.model.id == active.model.id && $0.providerInstanceId != active.providerInstanceId
                    }
                } ?? true
                // Child totals include evicted runs from the ledger. The parent
                // transcript alone cannot establish their provider or price.
                let hasChildUsage = s.input != vm.sessionInputTokens || s.output != vm.sessionOutputTokens
                    || s.cacheRead != vm.sessionCacheReadTokens || s.cacheWrite != vm.sessionCacheWriteTokens
                let modelAttributionIsSafe = sessionHasNoConflictingModelAttribution
                    && allUsageMessagesHaveModelId && attributedModelIds.count == 1
                    && currentInstance != nil && !ambiguousProvider && !hasChildUsage
                let resolvedPrice: ResolvedPriceQuote? = modelAttributionIsSafe
                    ? priceStore.resolvePrice(modelId: sessionModelId, instance: currentInstance)
                    : nil
                let prices: UsageCostSnapshot.Prices? = resolvedPrice?.usagePrices()

                // [T-context-breakdown]
                ContextBreakdownSection(vm: vm)

                Section(header: Text(LKey("Context"))) {
                    let measuredCurrentContext = vm.contextUsage?.usedTokens ?? 0
                    StatRow(label: LKey("Estimated Current Context"),
                            value: measuredCurrentContext > 0 ? formatted(measuredCurrentContext) : "—",
                            icon: "text.alignleft")
                    StatRow(label: LKey("Latest Reported Context"),
                            value: s.context > 0 ? formatted(s.context) : "—",
                            icon: "chart.bar.xaxis")
                    if let window = vm.currentModelContextWindow {
                        StatRow(label: LKey("Context Window"), value: formatted(window), icon: "arrow.left.and.right")
                    }
                    if let maxOut = vm.currentModelMaxOutputTokens {
                        StatRow(label: LKey("Max Output"), value: formatted(maxOut), icon: "arrow.up.to.line")
                    }
                }

                if let thinkingInfo = vm.currentModelThinkingInfo {
                    Section(header: Text(LKey("Thinking"))) {
                        StatRow(label: LKey("Thinking"),
                                value: thinkingInfo.enabled ? AppLocalized("On") : AppLocalized("Off"),
                                icon: "lightbulb", customIcon: Image("ThinkingIcon"))
                        if thinkingInfo.enabled {
                            StatRow(label: LKey("Level"), value: thinkingInfo.level, icon: "slider.horizontal.3")
                        }
                        StatRow(label: LKey("Supported"),
                                value: thinkingInfo.supported ? AppLocalized("Yes") : AppLocalized("No"),
                                icon: "checkmark.circle")
                    }
                }

                Section(header: Text(LKey("Tokens (Session Total)"))) {
                    let inputTotal = cost.totalInput
                    StatRow(label: LKey("Input (incl. cache)"),
                            value: usageBucketValue(inputTotal, hasUnreportedOutput: hasVisibleAssistantOutputWithoutUsage),
                            icon: "arrow.down.circle")
                    StatRow(label: LKey("Output"),
                            value: usageBucketValue(s.output, hasUnreportedOutput: hasVisibleAssistantOutputWithoutUsage),
                            icon: "arrow.up.circle")
                    let costValue = hasVisibleAssistantOutputWithoutUsage
                        ? nil : cost.cost(prices: prices)
                    let currency = resolvedPrice?.quote.currency ?? ""
                    let costText = costValue.map { "\(PriceCatalogFormat.amount($0)) \(currency)" } ?? "—"
                    StatRow(label: LKey("Cost (reported; estimated)"), value: costText, icon: "creditcard")
                    if hasVisibleAssistantOutputWithoutUsage {
                        Text(LKey("Only reported usage is included; visible assistant output without usage is unknown, not zero."))
                            .font(.caption2)
                            .foregroundColor(.secondary)
                    }
                    if hasChildUsage {
                        Text(R20UIStrings.text("含子任务用量，无法按当前模型单价估算总费用。",
                                               "Includes child runs. The current model rate cannot price the total."))
                            .font(.caption).foregroundColor(.secondary)
                    } else {
                        priceNote(resolved: resolvedPrice, modelAttributionIsSafe: modelAttributionIsSafe,
                                  sessionHasNoConflictingModelAttribution: sessionHasNoConflictingModelAttribution)
                    }
                    if let searchAttribution {
                        StatRow(label: LKey("Independent searches"),
                                value: AppLocalized("\(searchAttribution.independentRequests) · budget \(searchAttribution.independentBudget) results"),
                                icon: "magnifyingglass")
                        StatRow(label: LKey("Search calls (all adapters)"),
                                value: "\(searchAttribution.totalRequests)", icon: "network")
                    } else {
                        StatRow(label: LKey("Independent searches"), value: "—", icon: "magnifyingglass")
                    }
                    NavigationLink {
                        PriceSettingsSheet(
                            prefillProvider: currentInstance?.label ?? "",
                            prefillModelId: sessionModelId ?? "",
                            previewInstance: currentInstance,
                            previewModelId: sessionModelId)
                    } label: {
                        Label {
                            Text(LKey("Price settings"))
                        } icon: {
                            Image(systemName: "tag")
                        }
                    }
                }

                Section(header: Text(LKey("Cache (Session Total)"))) {
                    StatRow(label: LKey("Cache Read"),
                            value: usageBucketValue(s.cacheRead, hasUnreportedOutput: hasVisibleAssistantOutputWithoutUsage),
                            icon: "arrow.triangle.2.circlepath")
                    StatRow(label: LKey("Cache Write"),
                            value: usageBucketValue(s.cacheWrite, hasUnreportedOutput: hasVisibleAssistantOutputWithoutUsage),
                            icon: "square.and.arrow.down")
                    Label {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(LKey("Cache classification"))
                            Text(AppLocalized("Provider-reported buckets; next-request estimate separate"))
                                .font(.caption2)
                                .foregroundColor(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    } icon: {
                        Image(systemName: CompatSymbol.resolve("info.circle"))
                    }
                    // [T-ios-token-usage-cache-hit-rate] Cache hit rate = cache read
                    // over total input (incl. cache) — the same denominator as the
                    // "Input (incl. cache)" row above (input + cacheRead + cacheWrite).
                    // Shows how much of this session's input was served from cache.
                    let totalInput = s.input + s.cacheRead + s.cacheWrite
                    if totalInput > 0 && s.cacheRead > 0 {
                        let hitRate = Double(s.cacheRead) / Double(totalInput) * 100
                        StatRow(label: LKey("Cache Hit Rate"), value: String(format: "%.1f%%", hitRate), icon: "percent")
                    }
                }

                Section(header: Text(LKey("Speed"))) {
                    let speed = vm.displayOutputTokensPerSecond
                    StatRow(label: LKey("Output Speed"), value: speed > 0 ? String(format: "%.1f tok/s", speed) : "—", icon: "speedometer")
                    // [T-ios-composer-telemetry-ttft] Same figure and unit the
                    // composer strip prints (SessionTelemetry.latency), but
                    // scoped to the latest user turn, not this session's
                    // cumulative streaming time. A missing measurement is an
                    // em dash here, matching "Output Speed" before any stream.
                    let firstToken = vm.displayFirstTokenLatency
                    StatRow(label: LKey("First Token"),
                            value: firstToken.map { SessionTelemetry.latency($0) } ?? "—",
                            icon: "timer")
                }

                if R25ContinuityPolicy.allowsEarlyCompaction(isPrivate: vm.r20WillUsePrivateStorage, isHelper: vm.isHelper,
                    isShortcut: vm.sessionSource == "shortcut", isReadOnly: vm.remoteDeviceId != nil),
                   let id = vm.sessionId, !id.isEmpty {
                    Section {
                        if let entry = currentEntry, let region = R26Pool.region(entry.providerInstanceId) {
                            R26SessionAccountRow(region: region, modelID: entry.baseModel.id, sessionID: id).id(entry.id)
                        }
                        R25SessionBudgetRow(sessionID: id, entry: currentEntry)
                        if let hint = vm.r25LimitHint, hint.sessionID == id, hint.entryID == currentEntry?.id {
                            R25LimitPrompt(hint: hint) { vm.r25LimitHint = nil }
                        }
                    }
                }
                Section(header: Text(LKey("Agent Loop"))) {
                    StatRow(label: LKey("Estimated interactions"), value: "\(s.loopCount)", icon: "repeat")
                    Text(LKey("Estimate based on assistant messages and tool blocks; not provider request count."))
                        .font(.caption2)
                        .foregroundColor(.secondary)
                    // [T-r15-token-sheet-compactions] Same number as the
                    // composer ring's compaction count, also available here for
                    // a quick glance at how often this session was compacted.
                    StatRow(label: LKey("Compactions"), value: "\(vm.sessionCompactionCount)",
                            icon: "arrow.down.right.and.arrow.up.left")
                }
            }
            .navigationTitle(LKey("Session Token Usage"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .compatTopBarTrailing) {
                    Button(AppLocalized("Done")) { presentationMode.wrappedValue.dismiss() }
                }
            }
        }
        .compatTask {
            await priceStore.refreshOnAppear()
        }
    }

    /// Explains where the estimate's rates came from, or why the cost is "—".
    @ViewBuilder
    private func priceNote(resolved: ResolvedPriceQuote?, modelAttributionIsSafe: Bool,
                           sessionHasNoConflictingModelAttribution: Bool) -> some View {
        if let resolved {
            VStack(alignment: .leading, spacing: 3) {
                Text(verbatim: PriceCatalogFormat.sourceLabel(resolved) + " · " + PriceCatalogFormat.quoteLine(resolved.quote))
                    .font(.caption)
                    .foregroundColor(.secondary)
                if let at = resolved.updatedAt {
                    Text(AppLocalized("Updated \(PriceCatalogFormat.timestamp(at))"))
                        .font(.caption2)
                        .foregroundColor(.secondary)
                }
                Text(LKey("Estimated from reported tokens at these per-1M-token rates. Missing rates or search prices stay unknown, not zero."))
                    .font(.caption2)
                    .foregroundColor(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        } else {
            Text(modelAttributionIsSafe
                 ? AppLocalized("No published price for this model; cost is unknown, not zero. Add a custom price to estimate it.")
                 : (sessionHasNoConflictingModelAttribution
                    ? AppLocalized("Model attribution is incomplete for a provider-specific price; cost is unknown, not zero.")
                    : AppLocalized("Session spans models or has conflicting model attribution; cost is unknown, not priced using the current model.")))
                .font(.caption)
                .foregroundColor(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func formatted(_ n: Int) -> String {
        if n >= 1_000_000 { return String(format: "%.1fM", Double(n) / 1_000_000) }
        if n >= 1_000 { return String(format: "%.1fK", Double(n) / 1_000) }
        return "\(n)"
    }

    private func usageBucketValue(_ value: Int, hasUnreportedOutput: Bool) -> String {
        value > 0 ? formatted(value) : (hasUnreportedOutput ? "—" : "0")
    }
}

private struct StatRow: View {
    let label: LocalizedStringKey
    let value: String
    let icon: String
    var customIcon: Image?

    var body: some View {
        HStack {
            if let customIcon {
                Label {
                    Text(label)
                } icon: {
                    customIcon
                        .resizable()
                        .frame(width: 14, height: 14)
                }
            } else {
                Label(label, systemImage: CompatSymbol.resolve(icon))
            }
            Spacer()
            Text(verbatim: value)
                .foregroundColor(.secondary)
                .multilineTextAlignment(.trailing)

        }
    }
}

// MARK: - [T-context-breakdown] What fills the context window

/// One coloured bar plus a row per category, estimated from the parts the
/// app itself sends (system prompt halves, tool schemas) and the last
/// reported total; "Messages" is the remainder.
struct ContextBreakdownSection: View {
    @ObservedObject var vm: AIChatViewModel

    private struct Part: Identifiable {
        let id: String
        let title: String
        let tokens: Int
        let color: Color
    }

    private var parts: (items: [Part], used: Int, window: Int)? {
        guard let usage = vm.contextUsage, usage.windowTokens > 0 else { return nil }
        let sid = vm.helperConfig?.parentSessionId ?? vm.sessionId ?? ""
        let skills = sid.isEmpty ? "" : (SkillStore.shared.skillPromptFragment(for: sid) ?? "")
        let mcp = sid.isEmpty ? "" : (MCPStore.shared.systemPromptSnippet(for: sid) ?? "")
        let rules = sid.isEmpty ? "" : (AIChatViewModel.projectRulesFragment(for: sid) ?? "")
        let skillTokens = ContextSizeMeter.estimateTokens(skills)
        let mcpTokens = ContextSizeMeter.estimateTokens(mcp)
        let rulesTokens = ContextSizeMeter.estimateTokens(rules)
        let dynamicTokens = ContextSizeMeter.estimateTokens(vm.frozenDynamicPrompt)
        let memoryTokens = max(0, dynamicTokens - skillTokens - mcpTokens - rulesTokens)
        let promptTokens = ContextSizeMeter.estimateTokens(vm.stableSystemPrompt)
        let toolTokens = ContextSizeMeter.estimateFixedTokens(systemPrompt: "", tools: vm.makeAgentTools())
        let fixed = promptTokens + toolTokens + skillTokens + mcpTokens + rulesTokens + memoryTokens
        let messages = max(0, usage.usedTokens - fixed)
        let items = [
            Part(id: "messages", title: AppLocalized("Messages"), tokens: messages, color: .blue),
            Part(id: "tools", title: AppLocalized("System tools"), tokens: toolTokens, color: .orange),
            Part(id: "prompt", title: AppLocalized("System prompt"), tokens: promptTokens, color: .yellow),
            Part(id: "mcp", title: AppLocalized("MCP server instructions"), tokens: mcpTokens, color: .green),
            Part(id: "skills", title: AppLocalized("Skills"), tokens: skillTokens, color: .purple),
            Part(id: "memory", title: AppLocalized("Memory & project rules"), tokens: memoryTokens + rulesTokens, color: .pink),
        ]
        return (items, max(usage.usedTokens, fixed), usage.windowTokens)
    }

    var body: some View {
        if let breakdown = parts {
            Section(header: Text(LKey("Context Window")),
                    footer: Text(AppLocalized("Estimated from what Minis sends with every request; Messages is the rest of the last reported total."))) {
                let usedFraction = min(1, Double(breakdown.used) / Double(breakdown.window))
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text(verbatim: Self.compact(breakdown.used) + " / " + Self.compact(breakdown.window))
                            .font(.subheadline)
                        Spacer()
                        Text(verbatim: String(format: "%.0f%%", usedFraction * 100))
                            .font(.subheadline)
                            .foregroundColor(.secondary)
                    }
                    GeometryReader { proxy in
                        HStack(spacing: 0) {
                            ForEach(breakdown.items) { part in
                                part.color
                                    .frame(width: proxy.size.width * CGFloat(part.tokens) / CGFloat(breakdown.window))
                            }
                            Color(UIColor.systemGray5)
                        }
                    }
                    .frame(height: 8)
                    .clipShape(Capsule())
                }
                .padding(.vertical, 4)
                ForEach(breakdown.items) { part in
                    HStack {
                        Circle().fill(part.color).frame(width: 8, height: 8)
                        Text(verbatim: part.title)
                        Spacer()
                        Text(verbatim: Self.compact(part.tokens)).foregroundColor(.secondary)
                        Text(verbatim: String(format: "%.1f%%", Double(part.tokens) * 100 / Double(breakdown.window)))
                            .foregroundColor(.secondary)
                            .frame(width: 56, alignment: .trailing)
                    }
                    .font(.footnote)
                }
                HStack {
                    Circle().fill(Color(UIColor.systemGray4)).frame(width: 8, height: 8)
                    Text(AppLocalized("Free space"))
                    Spacer()
                    Text(verbatim: Self.compact(max(0, breakdown.window - breakdown.used))).foregroundColor(.secondary)
                    Text(verbatim: String(format: "%.1f%%", (1 - usedFraction) * 100))
                        .foregroundColor(.secondary)
                        .frame(width: 56, alignment: .trailing)
                }
                .font(.footnote)
            }
        }
    }

    private static func compact(_ value: Int) -> String {
        if value >= 1_000_000 { return String(format: "%.1fM", Double(value) / 1_000_000) }
        if value >= 1_000 { return String(format: "%.1fk", Double(value) / 1_000) }
        return "\(value)"
    }
}
