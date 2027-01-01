import SwiftUI

enum R25ContinuityCopy {
    private typealias Policy = R25ContinuityPolicy
    static var title: String { R20UIStrings.text("长对话自动整理", "Long Conversation Cleanup") }
    static var global: String { R20UIStrings.text("全局默认", "Global Default") }
    static var provider: String { R20UIStrings.text("全部模型", "All models") }
    static var off: String { R20UIStrings.text("关闭", "Off") }
    static var inherit: String { R20UIStrings.text("继承上一级", "Inherit") }
    static var appDefault: String { R20UIStrings.text("使用出厂默认", "Use App Default") }
    static var custom: String { R20UIStrings.text("自定义", "Custom") }
    static var reset: String { R20UIStrings.text("恢复默认设置", "Restore Defaults") }

    static func countTitle(_ basis: R25ContinuityPolicy.CountBasis) -> String {
        switch basis {
        case .userRounds: return R20UIStrings.text("用户轮次", "User turns")
        case .estimatedModelRequests: return R20UIStrings.text("模型请求（估算）", "Model requests (estimate)")
        }
    }

    static func summary(_ budget: R25ContinuityPolicy.Budget?) -> String {
        guard let budget, !budget.isOff else { return off }
        var limits: [String] = []
        if let count = budget.countLimit {
            limits.append(countTitle(budget.countBasis) + " · " + count.formatted())
        }
        if let tokens = budget.tokenLimit {
            let start = Int((Double(tokens) * Policy.triggerRatio(budget.preference)).rounded(.up))
            limits.append(R20UIStrings.text("约 ", "About ") + start.formatted() + " Token")
        }
        return limits.joined(separator: R20UIStrings.text(" 或 ", " or "))
    }

    static func status(_ resolution: R25ContinuityPolicy.Resolution?) -> String {
        guard let resolution else { return R20UIStrings.text("使用 Minis Pro 原方案", "Use Minis Pro defaults") }
        let source: String
        switch resolution.scope {
        case .global: source = global
        case .provider: source = provider
        case .model: source = R20UIStrings.text("模型规则", "Model rule")
        case .session: source = R20UIStrings.text("本对话规则", "Conversation rule")
        }
        return summary(resolution.budget) + R20UIStrings.text(" · 来源：", " · From: ") + source
    }
}

struct R25ContinuitySettingsView: View {
    private typealias Copy = R25ContinuityCopy
    @AppStorage(R25LimitHint.detectionKey) private var detection = R25LimitHint.Detection.ask.rawValue
    @State private var target: R25BudgetTarget?
    @ObservedObject private var store = ProviderConfigStore.shared
    @State private var savedRules: [R25BudgetTarget] = []

    private func reloadRules() {
        typealias Policy = R25ContinuityPolicy
        let config = store.config
        var rows: [R25BudgetTarget] = []
        // Preserve legacy user decisions without offering a second global control.
        if Policy.read(.global) != nil {
            rows.append(.init(scope: .global, title: R20UIStrings.text("旧版全局规则", "Legacy default")))
        }
        let names = Dictionary(config.instances.map { ($0.id, $0.label) }, uniquingKeysWith: { first, _ in first })
        for provider in config.instances {
            let scope = Policy.Scope.provider(instanceID: provider.id)
            if Policy.read(scope) != nil { rows.append(.init(scope: scope, title: provider.label)) }
        }
        let keys = Policy.configuredModels()
        if !keys.isEmpty {
            for entry in config.modelEntries where keys.contains(entry.id) {
                let scope = Policy.Scope.model(entryID: entry.id)
                guard let name = names[entry.providerInstanceId], Policy.read(scope) != nil else { continue }
                rows.append(.init(scope: scope, title: name + " · " + entry.model.displayName, providerID: entry.providerInstanceId))
            }
        }
        savedRules = rows
    }

    @State private var showReset = false
    @State private var revision = 0

    var body: some View {
        let _ = revision
        Form {
            Section {
                NavigationLink { R27ProviderRulesList(revision: $revision) } label: {
                    Label(R20UIStrings.text("选择服务商或模型", "Choose a provider or model"), systemImage: "plus.circle")
                        .foregroundColor(.accentColor)
                }
            } header: { Text(R20UIStrings.text("单独设置", "Custom rules")) } footer: {
                Text(R20UIStrings.text("未单独设置时沿用 Minis Pro 原有方案。需要更早整理时，选择整个服务商或其中一个模型。原消息会保留。",
                    "Keep normal Minis Pro behavior unless a rule applies. Choose a provider or model to summarize earlier. Original messages are preserved."))
            }
            if !savedRules.isEmpty {
                Section {
                    ForEach(savedRules) { item in
                        Button { target = item } label: { R25BudgetLabel(target: item, showsChevron: true) }
                            .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                                Button(role: .destructive) {
                                    R25ContinuityPolicy.write(nil, scope: item.scope)
                                    revision += 1
                                } label: { Label(R20UIStrings.text("删除规则", "Remove rule"), systemImage: "trash") }
                            }
                    }
                } header: { Text(R20UIStrings.text("已设置", "Configured")) } footer: {
                    Text(R20UIStrings.text("模型规则优先于服务商。左滑删除后沿用上一级。当前对话可以在 Token 用量中单独设置。",
                        "Model rules take priority over provider rules. Swipe to remove an override. Set conversation rules in Token Usage."))
                }
            }
            Section {
                Picker(R20UIStrings.text("采用服务给出的上限", "Apply reported limits"), selection: $detection) {
                    Text(R20UIStrings.text("仅手动", "Manual only")).tag(R25LimitHint.Detection.manual.rawValue)
                    Text(R20UIStrings.text("先询问", "Ask first")).tag(R25LimitHint.Detection.ask.rawValue)
                    Text(R20UIStrings.text("自动用于下次发送", "Apply on next send")).tag(R25LimitHint.Detection.automatic.rawValue)
                }
            } header: {
                Text(R20UIStrings.text("服务提示超限时", "When the service reports a limit"))
            } footer: {
                Text(R20UIStrings.text("仅在没有生效规则时使用服务明确报告的限制，不发额外请求，也不覆盖已有规则。",
                    "Uses explicit limits reported by the service only when no rule applies. No extra requests are made and existing rules are not replaced."))
            }
            Section {
                Button(Copy.reset, role: .destructive) { showReset = true }
            } footer: {
                Text(R20UIStrings.text("仅重置长对话自动整理，不影响聊天记录或原有上下文容量保护。",
                    "Resets only Long Conversation Cleanup. Chat history and existing context capacity protection are unchanged."))
            }
        }
        .onAppear(perform: reloadRules)
        .onChange(of: revision) { _ in reloadRules() }
        .onChange(of: store.configRevision) { _ in reloadRules() }
        .navigationTitle(Copy.title)
        .navigationBarTitleDisplayMode(.inline)
        .sheet(item: $target) { R25BudgetEditor(target: $0) { revision += 1 } }
        .alert(R20UIStrings.text("恢复默认设置？", "Restore defaults?"), isPresented: $showReset) {
            Button(R20UIStrings.text("取消", "Cancel"), role: .cancel) {}
            Button(Copy.reset, role: .destructive) {
                R25ContinuityPolicy.resetSettings()
                revision += 1
            }
        } message: {
            Text(R20UIStrings.text("清除全局、服务商、模型和所有对话的自动整理规则，将识别模式恢复为「先询问」。默认不提前整理；聊天记录和原有上下文容量保护不受影响。",
                "This removes all global, provider, model, and conversation cleanup rules and resets detection to Ask First. Early cleanup is off by default. Chat history and existing context capacity protection are unchanged."))
        }
    }
}

private struct R27ProviderRulesList: View {
    @ObservedObject private var store = ProviderConfigStore.shared
    @Binding var revision: Int
    @State private var query = ""

    var body: some View {
        let _ = revision
        let providers = store.instances.filter { $0.isEnabled && (query.isEmpty || $0.label.localizedCaseInsensitiveContains(query)) }
        List {
            if providers.isEmpty {
                Text(R20UIStrings.text("没有匹配的已启用服务商", "No matching enabled providers")).foregroundStyle(.secondary)
            }
            ForEach(providers) { instance in
                let item = R25BudgetTarget(scope: .provider(instanceID: instance.id), title: instance.label)
                NavigationLink {
                    R25ProviderRulesView(instance: instance, revision: $revision)
                } label: {
                    R25BudgetLabel(target: item)
                }
            }
        }
        .compatInsetGroupedList()
        .navigationTitle(R20UIStrings.text("服务商与模型", "Providers and Models"))
        .navigationBarTitleDisplayMode(.inline)
        .searchable(text: $query, prompt: R20UIStrings.text("搜索服务商", "Search providers"))
    }
}

private struct R25ProviderRulesView: View {
    private typealias Copy = R25ContinuityCopy
    let instance: ProviderInstance
    @Binding var revision: Int
    @ObservedObject private var store = ProviderConfigStore.shared
    @State private var target: R25BudgetTarget?

    var body: some View {
        let _ = revision
        let entries = store.entries(for: instance.id).filter { !$0.isHidden }
        Form {
            Section {
                row(.init(scope: .provider(instanceID: instance.id), title: Copy.provider))
            } footer: {
                Text(R20UIStrings.text("用于该服务商下没有更具体规则的模型。",
                    "Applies to models from this provider unless a more specific rule overrides it."))
            }
            Section {
                if entries.isEmpty {
                    Text(R20UIStrings.text("没有可见的模型", "No visible models")).foregroundStyle(.secondary)
                }
                ForEach(entries) { entry in
                    row(.init(scope: .model(entryID: entry.id), title: entry.model.displayName, providerID: instance.id))
                }
            } header: {
                Text(R20UIStrings.text("模型规则", "Model Rules"))
            }
        }
        .navigationTitle(instance.label)
        .navigationBarTitleDisplayMode(.inline)
        .sheet(item: $target) { R25BudgetEditor(target: $0) { revision += 1 } }
    }

    private func row(_ item: R25BudgetTarget) -> some View {
        Button { target = item } label: { R25BudgetLabel(target: item, showsChevron: true) }
    }
}

private struct R25BudgetTarget: Identifiable {
    let scope: R25ContinuityPolicy.Scope
    let title: String
    var entryID: String? = nil
    var providerID: String? = nil
    var id: R25ContinuityPolicy.Scope { scope }

    func effective(replacing edit: (scope: R25ContinuityPolicy.Scope, budget: R25ContinuityPolicy.Budget?)? = nil) -> R25ContinuityPolicy.Resolution? {
        switch scope {
        case .global: return R25ContinuityPolicy.effective(replacing: edit)
        case .provider(let id): return R25ContinuityPolicy.effective(providerID: id, replacing: edit)
        case .model(let id): return R25ContinuityPolicy.effective(entryID: id, providerID: providerID, replacing: edit)
        case .session(let id): return R25ContinuityPolicy.effective(sessionID: id, entryID: entryID, providerID: providerID, replacing: edit)
        }
    }

    var coverage: String {
        switch scope {
        case .global: return R20UIStrings.text("没有更具体规则时使用。", "Applies when no more specific rule is set.")
        case .provider: return R20UIStrings.text("仅用于该服务商。模型或本对话规则优先。", "Applies to this provider only. Model and conversation rules take priority.")
        case .model: return R20UIStrings.text("仅用于该模型。本对话规则优先。", "Applies to this model only. Conversation rules take priority.")
        case .session: return R20UIStrings.text("仅用于本对话，优先于其他规则。", "Applies only to this conversation and takes priority over other rules.")
        }
    }
}

private struct R25BudgetLabel: View {
    let target: R25BudgetTarget
    var showsChevron = false

    var body: some View {
        HStack {
            VStack(alignment: .leading, spacing: 4) {
                Text(verbatim: target.title).foregroundStyle(.primary)
                Text(verbatim: R25ContinuityCopy.status(target.effective())).font(.footnote).foregroundStyle(.secondary)
            }
            if showsChevron {
                Spacer()
                Image(systemName: "chevron.right").font(.footnote.weight(.semibold))
                    .foregroundStyle(.tertiary).accessibilityHidden(true)
            }
        }
    }
}

struct R25SessionBudgetRow: View {
    let sessionID: String
    var entry: ModelEntry? = nil
    @State private var target: R25BudgetTarget?
    @State private var revision = 0

    var body: some View {
        let _ = revision
        let item = R25BudgetTarget(scope: .session(sessionID: sessionID), title: R25ContinuityCopy.title,
                                   entryID: entry?.id, providerID: entry?.providerInstanceId)
        Button { target = item } label: {
            Label { R25BudgetLabel(target: item) } icon: {
                Image(systemName: "arrow.triangle.2.circlepath")
            }
        }
        .sheet(item: $target) { R25BudgetEditor(target: $0) { revision += 1 } }
    }
}

struct R25LimitPrompt: View {
    let hint: R25LimitHint
    let close: () -> Void
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(R20UIStrings.text("按服务报告的限制为此模型提前整理？", "Use the reported limits to clean up chats for this model?"))
            Text(R25ContinuityCopy.summary(.init(tokenLimit: hint.tokens, userRoundLimit: hint.turns)))
                .font(.footnote).foregroundColor(.secondary)
            HStack {
                Button(R20UIStrings.text("取消", "Cancel"), action: close)
                Spacer()
                Button(R20UIStrings.text("保存", "Save")) { hint.accept(); close() }
            }.buttonStyle(.borderless)
        }
    }
}

private struct R25BudgetEditor: View {
    private typealias Policy = R25ContinuityPolicy
    private typealias Copy = R25ContinuityCopy
    private enum Mode: Hashable { case inherit, off, customize }
    @Environment(\.dismiss) private var dismiss
    private let target: R25BudgetTarget
    private let onSave: () -> Void
    @State private var mode: Mode
    @State private var draft: Policy.CustomDraft

    init(target: R25BudgetTarget, onSave: @escaping () -> Void) {
        self.target = target
        self.onSave = onSave
        let value = Policy.read(target.scope)
        _mode = State(initialValue: value.map { $0.isOff ? .off : .customize } ?? .inherit)
        _draft = State(initialValue: .init(budget: value))
    }

    private var pendingBudget: Policy.Budget? {
        switch mode {
        case .inherit: return nil
        case .off: return .init()
        case .customize: return draft.budget
        }
    }

    private var valid: Bool { mode != .customize || pendingBudget != nil }

    private var modeExplanation: String {
        switch mode {
        case .inherit where target.scope == .global:
            return R20UIStrings.text("不设全局规则。没有其他规则时，可按识别模式处理服务报告的限制。",
                "No global rule is set. Reported service limits can be used according to the detection mode if no other rule applies.")
        case .inherit:
            return R20UIStrings.text("不设本级规则，沿用上一级的生效规则。", "Use the next applicable rule without setting one here.")
        case .off:
            return R20UIStrings.text("明确关闭提前整理，不继承，也不自动采用服务报告的限制。",
                "Explicitly turns early cleanup off without inheriting or using reported service limits.")
        case .customize:
            return R20UIStrings.text("至少填写一项。两个条件都填写时，达到任一条件即可整理。",
                "Enter at least one limit. If both are set, either condition can trigger cleanup.")
        }
    }

    private var preview: String {
        guard valid else { return R20UIStrings.text("请至少填写一项，且所有已填数值均须在范围内。",
            "Enter at least one limit and keep every entered value within its range.") }
        return Copy.status(target.effective(replacing: (scope: target.scope, budget: pendingBudget)))
    }

    private func save() {
        guard valid else { return }
        Policy.write(pendingBudget, scope: target.scope)
        onSave()
        dismiss()
    }

    var body: some View {
        CompatNavigationStack {
            Form {
                Section {
                    Picker(R20UIStrings.text("规则", "Rule"), selection: $mode) {
                        Text(target.scope == .global ? Copy.appDefault : Copy.inherit).tag(Mode.inherit)
                        Text(Copy.off).tag(Mode.off)
                        Text(Copy.custom).tag(Mode.customize)
                    }
                } footer: {
                    Text(modeExplanation)
                }
                Section {
                    Text(verbatim: preview)
                } header: {
                    Text(R20UIStrings.text("保存后生效的规则", "Effective Rule After Saving"))
                } footer: {
                    Text(target.coverage)
                }
                if mode == .customize {
                    countSection
                    tokenSection
                }
            }
            .navigationTitle(target.title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button(R20UIStrings.text("取消", "Cancel")) { dismiss() } }
                ToolbarItem(placement: .confirmationAction) { Button(R20UIStrings.text("保存", "Save"), action: save).disabled(!valid) }
            }
        }
    }

    private var countSection: some View {
        Section {
            Picker(R20UIStrings.text("计数方式", "Count by"), selection: $draft.countBasis) {
                Text(Copy.countTitle(.userRounds)).tag(Policy.CountBasis.userRounds)
                Text(Copy.countTitle(.estimatedModelRequests)).tag(Policy.CountBasis.estimatedModelRequests)
            }
            numberField(R20UIStrings.text("次数上限", "Count Limit"), value: $draft.count)
        } header: {
            Text(R20UIStrings.text("按次数整理", "Cleanup by Count"))
        } footer: {
            VStack(alignment: .leading, spacing: 4) {
                Text(rangeHint(Policy.countRange))
                if draft.countBasis == .userRounds {
                    Text(R20UIStrings.text("每条用户消息算一轮；发送到达上限的那一轮之前整理。",
                        "Each user message counts as one turn. Cleanup can run before sending the turn that reaches the limit."))
                } else {
                    Text(R20UIStrings.text("按助手响应记录估算；一次工具链可能计多次。达到上限后，下次发送时整理，不作计费用途。",
                        "Estimated from recorded assistant responses. A tool-using turn can count more than once. Cleanup can run on the next send after reaching the limit. This count is not for billing."))
                }
            }
        }
    }

    private var tokenSection: some View {
        Section {
            numberField(R20UIStrings.text("容量（Token）", "Capacity (tokens)"), value: $draft.tokens)
            if !draft.tokens.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                Picker(R20UIStrings.text("何时整理", "When to Clean Up"), selection: $draft.preference) {
                    Text(R20UIStrings.text("省用量 · 70%", "Economy · 70%")).tag(Policy.Preference.cost)
                    Text(R20UIStrings.text("均衡 · 85%", "Balanced · 85%")).tag(Policy.Preference.balanced)
                    Text(R20UIStrings.text("保留细节 · 95%", "Keep detail · 95%")).tag(Policy.Preference.quality)
                }
            }
        } header: {
            Text(R20UIStrings.text("按 Token 用量整理", "Cleanup by Token Usage"))
        } footer: {
            VStack(alignment: .leading, spacing: 4) {
                Text(rangeHint(Policy.tokenRange))
                Text(R20UIStrings.text("用量达到所选比例时可整理。整理可能需要额外模型请求，不会提高服务限额。",
                    "Cleanup can run when usage reaches the selected percentage. It may use an extra model request and does not raise service limits."))
            }
        }
    }

    private func rangeHint(_ range: ClosedRange<Int>) -> String {
        let interval = range.lowerBound.formatted() + "–" + range.upperBound.formatted()
        return R20UIStrings.text("范围：" + interval + "。留空则不使用此条件。",
            "Range: " + interval + ". Leave blank to skip this condition.")
    }

    private func numberField(_ title: String, value: Binding<String>) -> some View {
        HStack {
            Text(verbatim: title)
            TextField(R20UIStrings.text("未设置", "Not set"), text: value)
                .keyboardType(.numberPad).multilineTextAlignment(.trailing)
                .accessibilityLabel(Text(verbatim: title))
        }
    }
}
