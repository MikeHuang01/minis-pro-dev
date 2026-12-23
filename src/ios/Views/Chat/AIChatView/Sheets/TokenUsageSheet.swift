//
//  TokenUsageSheet.swift
//  Minis - chat page (AIChatView)
//
//  Token usage of this session (input / output / cache) and its StatRow.
//
//  Map of the AIChatView files: AIChatView/AIChatView.swift.
//

import AVFoundation
import AVKit
import Combine
import GameController
import PhotosUI
import QuickLook
import QuickLook
import SwiftUI
import UIKit
import UniformTypeIdentifiers
import WebKit

// MARK: - Token Usage Sheet

struct TokenUsageSheet: View {
    @ObservedObject var vm: AIChatViewModel
    @Environment(\.presentationMode) private var presentationMode

    var body: some View {
        CompatNavigationStack {
            List {
                let s = vm.sessionTokenStats
                let searchAttribution = WebSearchService.AttributionStore.snapshot(sessionId: vm.sessionId)
                let cost = UsageCostSnapshot(basis: .reportedSession, input: s.input,
                    cacheRead: s.cacheRead, cacheWrite: s.cacheWrite, output: s.output,
                    independentSearchRequests: searchAttribution?.independentRequests)
                let currentModelId = vm.resolveCurrentEntry()?.model.id
                let reportedModelIds = Set(vm.messages.compactMap { $0.usage?.calibrationModelId })
                let sessionModelId = reportedModelIds.count == 1 ? reportedModelIds.first : currentModelId
                let modelAttributionIsSafe = reportedModelIds.count == 1 && reportedModelIds.first == currentModelId
                let prices = modelAttributionIsSafe ? OfflinePriceCatalog.prices(for: sessionModelId) : nil

                // [T-context-breakdown]
                ContextBreakdownSection(vm: vm)

                Section(header: Text(LKey("Context"))) {
                    StatRow(label: "Context Used", value: formatted(s.context), icon: "text.alignleft")
                    if let window = vm.currentModelContextWindow {
                        StatRow(label: "Context Window", value: formatted(window), icon: "arrow.left.and.right")
                    }
                    if let maxOut = vm.currentModelMaxOutputTokens {
                        StatRow(label: "Max Output", value: formatted(maxOut), icon: "arrow.up.to.line")
                    }
                }

                if let thinkingInfo = vm.currentModelThinkingInfo {
                    Section(header: Text(LKey("Thinking"))) {
                        StatRow(label: "Thinking", value: thinkingInfo.enabled ? "On" : "Off", icon: "lightbulb", customIcon: Image("ThinkingIcon"))
                        if thinkingInfo.enabled {
                            StatRow(label: "Level", value: thinkingInfo.level, icon: "slider.horizontal.3")
                        }
                        StatRow(label: "Supported", value: thinkingInfo.supported ? "Yes" : "No", icon: "checkmark.circle")
                    }
                }

                Section(header: Text(LKey("Tokens (Session Total)"))) {
                    let inputTotal = cost.totalInput
                    StatRow(label: "Input (incl. cache)", value: formatted(inputTotal), icon: "arrow.down.circle")
                    StatRow(label: "Output", value: formatted(s.output), icon: "arrow.up.circle")
                    StatRow(label: "Cost (reported; estimated USD)", value: cost.cost(prices: prices).map { String(format: "%.4f", $0) } ?? "—", icon: "creditcard")
                    if let prices {
                        Text("Offline rate table \(prices.version); model \(sessionModelId ?? "unknown"). Input/cache/output are provider-reported. Missing cache-write or search price is unknown.")
                            .font(.caption).foregroundColor(.secondary)
                    } else {
                        Text(modelAttributionIsSafe
                             ? "No verified offline price for this model; cost is unknown, not zero."
                             : "Session spans models or has incomplete model attribution; cost is unknown, not priced using the current model.")
                            .font(.caption).foregroundColor(.secondary)
                    }
                    if let searchAttribution {
                        StatRow(label: "Independent searches", value: "\(searchAttribution.independentRequests) · budget \(searchAttribution.independentBudget) results", icon: "magnifyingglass")
                        StatRow(label: "Search calls (all adapters)", value: "\(searchAttribution.totalRequests)", icon: "network")
                    } else {
                        StatRow(label: "Independent searches", value: "—", icon: "magnifyingglass")
                    }
                }

                Section(header: Text(LKey("Cache (Session Total)"))) {
                    StatRow(label: "Cache Read", value: formatted(s.cacheRead), icon: "arrow.triangle.2.circlepath")
                    StatRow(label: "Cache Write", value: formatted(s.cacheWrite), icon: "square.and.arrow.down")
                    StatRow(label: "Cache classification", value: "Provider-reported buckets; next-request estimate separate", icon: "info.circle")
                    // [T-ios-token-usage-cache-hit-rate] Cache hit rate = cache read
                    // over total input (incl. cache) — the same denominator as the
                    // "Input (incl. cache)" row above (input + cacheRead + cacheWrite).
                    // Shows how much of this session's input was served from cache.
                    let totalInput = s.input + s.cacheRead + s.cacheWrite
                    if totalInput > 0 && s.cacheRead > 0 {
                        let hitRate = Double(s.cacheRead) / Double(totalInput) * 100
                        StatRow(label: "Cache Hit Rate", value: String(format: "%.1f%%", hitRate), icon: "percent")
                    }
                }

                Section(header: Text(LKey("Speed"))) {
                    let speed = vm.sessionOutputTokensPerSecond
                    StatRow(label: "Output Speed", value: speed > 0 ? String(format: "%.1f tok/s", speed) : "—", icon: "speedometer")
                    // [T-ios-composer-telemetry-ttft] Same figure and unit the
                    // composer strip prints (SessionTelemetry.latency), but
                    // scoped to the latest user turn, not this session's
                    // cumulative streaming time. A missing measurement is an
                    // em dash here, matching "Output Speed" before any stream.
                    let firstToken = vm.sessionFirstTokenLatency
                    StatRow(label: LKey("First Token"),
                            value: firstToken.map { SessionTelemetry.latency($0) } ?? "—",
                            icon: "timer")
                }

                Section(header: Text(LKey("Agent Loop"))) {
                    StatRow(label: "Total Loops", value: "\(s.loopCount)", icon: "repeat")
                    // [T-r15-token-sheet-compactions] Same number as the
                    // composer ring's compaction count, also available here for
                    // a quick glance at how often this session was compacted.
                    StatRow(label: "Compactions", value: "\(vm.sessionCompactionCount)",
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
    }

    private func formatted(_ n: Int) -> String {
        if n >= 1_000_000 { return String(format: "%.1fM", Double(n) / 1_000_000) }
        if n >= 1_000 { return String(format: "%.1fK", Double(n) / 1_000) }
        return "\(n)"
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
            Text(value)
                .foregroundColor(.secondary)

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
                        Text(Self.compact(breakdown.used) + " / " + Self.compact(breakdown.window))
                            .font(.subheadline)
                        Spacer()
                        Text(String(format: "%.0f%%", usedFraction * 100))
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
                        Text(part.title)
                        Spacer()
                        Text(Self.compact(part.tokens)).foregroundColor(.secondary)
                        Text(String(format: "%.1f%%", Double(part.tokens) * 100 / Double(breakdown.window)))
                            .foregroundColor(.secondary)
                            .frame(width: 56, alignment: .trailing)
                    }
                    .font(.footnote)
                }
                HStack {
                    Circle().fill(Color(UIColor.systemGray4)).frame(width: 8, height: 8)
                    Text(AppLocalized("Free space"))
                    Spacer()
                    Text(Self.compact(max(0, breakdown.window - breakdown.used))).foregroundColor(.secondary)
                    Text(String(format: "%.1f%%", (1 - usedFraction) * 100))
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
