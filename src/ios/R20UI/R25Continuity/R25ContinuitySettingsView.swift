import SwiftUI

enum R25ContinuityCopy {
    static var title: String { R20UIStrings.text("长对话自动整理", "Long Conversation Cleanup") }
    static var off: String { R20UIStrings.text("关闭", "Off") }
    static var inherit: String { R20UIStrings.text("继承", "Inherit") }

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
            let percent = Int((R25ContinuityPolicy.triggerRatio(budget.preference) * 100).rounded())
            limits.append(R20UIStrings.text("上下文 Token", "Context tokens") + " · " + percent.formatted() + "% × " + tokens.formatted())
        }
        return limits.joined(separator: " / ")
    }

    static func status(_ resolution: R25ContinuityPolicy.Resolution?, provider: String?, model: String?) -> String {
        guard let resolution else { return R20UIStrings.text("关闭 · 未配置", "Off · Not configured") }
        let source: String
        switch resolution.scope {
        case .global: source = R20UIStrings.text("全局默认", "Global default")
        case .provider: source = provider ?? R20UIStrings.text("服务商", "Provider")
        case .model: source = model ?? R20UIStrings.text("模型", "Model")
        case .session: source = R20UIStrings.text("本对话", "This conversation")
        }
        return summary(resolution.budget) + R20UIStrings.text(" · 来源：", " · From: ") + source
    }
}

struct R25ContinuitySettingsView: View {
    @ObservedObject private var store = ProviderConfigStore.shared
    @AppStorage(R25LimitHint.detectionKey) private var detection = R25LimitHint.Detection.ask.rawValue
    @State private var target: R25BudgetTarget?
    @State private var showExceptions = false
    @State private var showDetection = false
    @State private var revision = 0

    var body: some View {
        let _ = revision
        Form {
            Section {
                budgetRow(.init(scope: .global, title: R20UIStrings.text("全局默认", "Global Default")))
            } footer: {
                Text(R20UIStrings.text("发送时可提前总结旧消息，后续请求改用摘要；本机原消息保留。即使关闭，原有上下文容量保护也照常生效。",
                    "Summarize older messages before sending, then use the summary in later requests. Original messages stay on this device. Turning this off does not change context capacity protection."))
            }
            Section {
                DisclosureGroup(R20UIStrings.text("服务商和模型例外", "Provider and Model Exceptions"), isExpanded: $showExceptions) {
                    if showExceptions {
                        ForEach(store.instances.filter { $0.isEnabled }) { instance in
                            DisclosureGroup {
                                budgetRow(.init(scope: .provider(instanceID: instance.id),
                                    title: R20UIStrings.text("服务商默认", "Provider Default"),
                                    providerID: instance.id, providerName: instance.label))
                                ForEach(store.entries(for: instance.id).filter { !$0.isHidden }) { entry in
                                    budgetRow(.init(scope: .model(entryID: entry.id), title: entry.model.displayName,
                                        entryID: entry.id, modelName: entry.model.displayName,
                                        providerID: instance.id, providerName: instance.label))
                                }
                            } label: { Text(verbatim: instance.label) }
                        }
                    }
                }
            } footer: {
                Text(R20UIStrings.text("优先使用本对话、模型、服务商、全局默认中的第一项设置。选「关闭」不会继承；可在普通对话的 Token 用量中设置本对话例外。",
                    "The first setting found wins: conversation, model, provider, then global default. Off does not inherit. Set a conversation exception in Token Usage for an ordinary chat."))
            }
            Section {
                DisclosureGroup(R20UIStrings.text("服务报告的限制", "Reported Service Limits"), isExpanded: $showDetection) {
                    Picker(R20UIStrings.text("识别明确的服务限制", "Detect Reported Limits"), selection: $detection) {
                        Text(R20UIStrings.text("仅手动", "Manual only")).tag(R25LimitHint.Detection.manual.rawValue)
                        Text(R20UIStrings.text("先询问", "Ask first")).tag(R25LimitHint.Detection.ask.rawValue)
                        Text(R20UIStrings.text("自动用于下次发送", "Apply on next send")).tag(R25LimitHint.Detection.automatic.rawValue)
                    }
                    Text(R20UIStrings.text("仅使用服务明确报告的限制，不发额外请求，也不会覆盖现有设置。",
                        "Uses only explicit limits reported by the service. It makes no extra requests and does not replace existing settings."))
                        .font(.footnote).foregroundColor(.secondary)
                }
            } footer: {
                Text(R20UIStrings.text("不对临时或私域对话、分身、快捷指令和只读对话提前整理。程序自动发送、重试及编辑也不触发。",
                    "No early cleanup for temporary or private chats, helpers, Shortcuts, or read-only chats. Automated sends, retries, and edits do not trigger it either."))
            }
        }
        .navigationTitle(R25ContinuityCopy.title)
        .navigationBarTitleDisplayMode(.inline)
        .sheet(item: $target) { R25BudgetEditor(target: $0) { revision += 1 } }
    }

    private func budgetRow(_ item: R25BudgetTarget) -> some View {
        Button { target = item } label: {
            R25BudgetLabel(title: item.title, status: item.status)
        }
    }
}

private struct R25BudgetTarget: Identifiable {
    let id = UUID()
    let scope: R25ContinuityPolicy.Scope
    let title: String
    var sessionID: String? = nil
    var entryID: String? = nil
    var modelName: String? = nil
    var providerID: String? = nil
    var providerName: String? = nil

    var effective: R25ContinuityPolicy.Resolution? {
        R25ContinuityPolicy.effective(sessionID: sessionID, entryID: entryID, providerID: providerID)
    }

    var status: String { Copy.status(effective, provider: providerName, model: modelName) }
    private typealias Copy = R25ContinuityCopy
}

private struct R25BudgetLabel: View {
    let title: String
    let status: String

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(verbatim: title).foregroundColor(.primary)
            Text(verbatim: status).font(.footnote).foregroundColor(.secondary)
        }
    }
}

struct R25SessionBudgetRow: View {
    let sessionID: String
    var entry: ModelEntry? = nil
    @ObservedObject private var store = ProviderConfigStore.shared
    @State private var target: R25BudgetTarget?
    @State private var revision = 0

    var body: some View {
        let _ = revision
        let item = R25BudgetTarget(scope: .session(sessionID: sessionID), title: R25ContinuityCopy.title,
                                  sessionID: sessionID, entryID: entry?.id, modelName: entry?.model.displayName,
                                  providerID: entry?.providerInstanceId,
                                  providerName: store.instances.first { $0.id == entry?.providerInstanceId }?.label)
        Button { target = item } label: {
            Label { R25BudgetLabel(title: item.title, status: item.status) } icon: {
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
    typealias Policy = R25ContinuityPolicy
    private enum Mode: Hashable { case inherit, off, customize }
    @Environment(\.dismiss) private var dismiss
    private let target: R25BudgetTarget
    private let onSave: () -> Void
    @State private var mode: Mode
    @State private var countBasis: Policy.CountBasis
    @State private var count: String
    @State private var tokens: String
    @State private var preference: Policy.Preference
    @State private var showTokenOptions: Bool

    init(target: R25BudgetTarget, onSave: @escaping () -> Void) {
        self.target = target
        self.onSave = onSave
        let value = Policy.read(target.scope)
        let active = value?.isOff == false
        _mode = State(initialValue: active ? .customize : (value == nil && target.scope != .global ? .inherit : .off))
        _countBasis = State(initialValue: value?.countBasis ?? .userRounds)
        _count = State(initialValue: active ? (value?.countLimit.map { String($0) } ?? "") : "100")
        _tokens = State(initialValue: value?.tokenLimit.map { String($0) } ?? "")
        _preference = State(initialValue: value?.preference ?? .balanced)
        _showTokenOptions = State(initialValue: value?.tokenLimit != nil)
    }

    private var valid: Bool {
        if mode != .customize { return true }
        return (!tokens.isEmpty || !count.isEmpty)
            && (tokens.isEmpty || Int(tokens).map(Policy.tokenRange.contains) == true)
            && (count.isEmpty || Int(count).map(Policy.countRange.contains) == true)
    }

    private func save() {
        guard valid else { return }
        let value: Policy.Budget?
        switch mode {
        case .inherit: value = nil
        case .off: value = .init()
        case .customize:
            value = .init(tokenLimit: Int(tokens), userRoundLimit: countBasis == .userRounds ? Int(count) : nil,
                          estimatedModelRequestLimit: countBasis == .estimatedModelRequests ? Int(count) : nil,
                          preference: preference)
        }
        Policy.write(value, scope: target.scope)
        onSave()
        dismiss()
    }

    var body: some View {
        CompatNavigationStack {
            Form {
                Section {
                    Picker(R25ContinuityCopy.title, selection: $mode) {
                        if target.scope != .global { Text(R25ContinuityCopy.inherit).tag(Mode.inherit) }
                        Text(R25ContinuityCopy.off).tag(Mode.off)
                        Text(R20UIStrings.text("自定义", "Custom")).tag(Mode.customize)
                    }.pickerStyle(.segmented)
                } footer: {
                    Text(target.status)
                }
                if mode == .customize {
                    Section {
                        Picker(R20UIStrings.text("计数方式", "Count by"), selection: $countBasis) {
                            Text(R25ContinuityCopy.countTitle(.userRounds)).tag(Policy.CountBasis.userRounds)
                            Text(R25ContinuityCopy.countTitle(.estimatedModelRequests)).tag(Policy.CountBasis.estimatedModelRequests)
                        }
                        numberField(R20UIStrings.text("次数上限", "Count limit"), example: "100", value: $count)
                    } footer: {
                        if countBasis == .userRounds {
                            Text(R20UIStrings.text("达到轮次上限时，先整理再发送。每条用户消息算一轮；工具结果和系统提示不计。",
                                "Clean up before sending the turn that reaches the limit. Count one per user message; tool results and system notes do not count."))
                        } else {
                            Text(R20UIStrings.text("按上次整理后的助手响应记录估算。工具链一轮可能有多次请求，未留下响应的重试不计。达到上限后，下次发送时可整理。这不是服务商计费或限额计数。",
                                "Estimated from recorded assistant responses since the last cleanup. A tool-using turn can make several requests; retries with no recorded response do not count. Once the limit is reached, cleanup can run on the next send. This is not a provider billing or quota count."))
                        }
                    }
                    Section {
                        DisclosureGroup(R20UIStrings.text("可选 Token 阈值", "Optional Token Threshold"), isExpanded: $showTokenOptions) {
                            numberField(R20UIStrings.text("上下文 Token", "Context tokens"), example: "320000", value: $tokens)
                            if !tokens.isEmpty {
                                Picker(R20UIStrings.text("何时整理", "When to clean up"), selection: $preference) {
                                    Text(R20UIStrings.text("省用量 · 70%", "Economy · 70%")).tag(Policy.Preference.cost)
                                    Text(R20UIStrings.text("均衡 · 85%", "Balanced · 85%")).tag(Policy.Preference.balanced)
                                    Text(R20UIStrings.text("保留细节 · 95%", "Keep detail · 95%")).tag(Policy.Preference.quality)
                                }
                            }
                        }
                    } footer: {
                        Text(R20UIStrings.text("至少填一项。任一阈值达到时，若能缩短上下文则可整理；整理可能需要额外模型请求，不会提高服务限额。",
                            "Enter at least one limit. Either threshold can trigger cleanup if it shortens context. Cleanup may use an extra model request; it does not raise service limits."))
                    }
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

    private func numberField(_ title: String, example: String, value: Binding<String>) -> some View {
        HStack {
            Text(verbatim: title)
            Spacer()
            TextField(example, text: value).keyboardType(.numberPad).multilineTextAlignment(.trailing)
                .accessibilityLabel(Text(verbatim: title))
        }
    }
}
