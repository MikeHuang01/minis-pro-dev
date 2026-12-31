import SwiftUI

/// Edit one complete override at a time. The live chat never sees partial keystrokes.
struct R25ContinuitySettingsView: View {
    @ObservedObject private var store = ProviderConfigStore.shared
    @AppStorage(R25LimitHint.detectionKey) private var detection = R25LimitHint.Detection.ask.rawValue
    @State private var target: R25BudgetTarget?

    var body: some View {
        Form {
            Section {
                Picker(R20UIStrings.text("识别明确的服务限制", "Detect reported limits"), selection: $detection) {
                    Text(R20UIStrings.text("仅手动", "Manual only")).tag("manual")
                    Text(R20UIStrings.text("先询问", "Ask first")).tag("ask")
                    Text(R20UIStrings.text("自动用于下次发送", "Apply on next send")).tag("automatic")
                }
                Button(AppLocalized("Default budget")) {
                    target = .init(scope: .global, title: AppLocalized("Default budget"))
                }
            } footer: {
                Text(AppLocalized("Leave budgets off for normal services. A conversation overrides its model, then the provider, then the default. Original context settings still apply."))
            }
            ForEach(store.instances.filter { $0.isEnabled }) { instance in
                Section {
                    Button(AppLocalized("Provider budget")) {
                        target = .init(scope: .provider(instanceID: instance.id), title: instance.label)
                    }
                    DisclosureGroup(AppLocalized("Model overrides")) {
                        ForEach(store.entries(for: instance.id).filter { !$0.isHidden }) { entry in
                            Button {
                                target = .init(scope: .model(entryID: entry.id), title: entry.model.displayName)
                            } label: {
                                Text(verbatim: entry.model.displayName).foregroundColor(.primary)
                            }
                        }
                    }
                } header: { Text(verbatim: instance.label) }
            }
        }
        .navigationTitle(AppLocalized("Smart Continuity"))
        .navigationBarTitleDisplayMode(.inline)
        .sheet(item: $target) { R25BudgetEditor(target: $0) }
    }
}

struct R25BudgetTarget: Identifiable {
    let id = UUID()
    let scope: R25ContinuityPolicy.Scope
    let title: String
}

struct R25SessionBudgetRow: View {
    let sessionID: String
    @State private var target: R25BudgetTarget?
    var body: some View {
        Button {
            target = .init(scope: .session(sessionID: sessionID), title: AppLocalized("This conversation"))
        } label: {
            Label(AppLocalized("Smart Continuity"), systemImage: "arrow.triangle.2.circlepath")
        }
        .sheet(item: $target) { R25BudgetEditor(target: $0) }
    }
}

struct R25LimitPrompt: View {
    let hint: R25LimitHint
    let close: () -> Void
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(R20UIStrings.text("为此模型启用智能续接？", "Use this model’s reported limits?"))
            if let n = hint.tokens { Text("Token: " + String(n)) }
            if let n = hint.turns { Text(AppLocalized("User turns") + ": " + String(n)) }
            HStack {
                Button(AppLocalized("Cancel"), action: close)
                Spacer()
                Button(AppLocalized("Save")) { hint.accept(); close() }
            }.buttonStyle(.borderless)
        }
    }
}

private struct R25BudgetEditor: View {
    typealias Policy = R25ContinuityPolicy
    private enum Mode: Hashable { case inherit, off, customize }
    @Environment(\.dismiss) private var dismiss
    private let target: R25BudgetTarget
    @State private var mode: Mode
    @State private var tokens: String
    @State private var rounds: String
    @State private var preference: Policy.Preference

    init(target: R25BudgetTarget) {
        self.target = target
        let value = Policy.read(target.scope)
        let hasBudget = value?.tokenLimit != nil || value?.userRoundLimit != nil
        _mode = State(initialValue: hasBudget ? .customize : (value == nil && target.scope != .global ? .inherit : .off))
        _tokens = State(initialValue: value?.tokenLimit.map { String($0) } ?? "")
        _rounds = State(initialValue: value?.userRoundLimit.map { String($0) } ?? "")
        _preference = State(initialValue: value?.preference ?? .balanced)
    }

    private var valid: Bool {
        if mode != .customize { return true }
        let t = Int(tokens) ?? 0, r = Int(rounds) ?? 0
        return (!tokens.isEmpty || !rounds.isEmpty) && (tokens.isEmpty || (1024...100_000_000).contains(t))
            && (rounds.isEmpty || (2...100_000).contains(r))
    }

    private func save() {
        guard valid else { return }
        let value: Policy.Budget?
        switch mode {
        case .inherit: value = nil
        case .off: value = .init(tokenLimit: nil, userRoundLimit: nil, preference: .balanced)
        case .customize: value = .init(tokenLimit: Int(tokens), userRoundLimit: Int(rounds), preference: preference)
        }
        Policy.write(value, scope: target.scope)
        dismiss()
    }

    var body: some View {
        CompatNavigationStack {
            Form {
                Picker(AppLocalized("Smart Continuity"), selection: $mode) {
                    if target.scope != .global { Text(AppLocalized("Inherit")).tag(Mode.inherit) }
                    Text(AppLocalized("Off")).tag(Mode.off)
                    Text(AppLocalized("Custom")).tag(Mode.customize)
                }.pickerStyle(.segmented)
                if mode == .customize {
                    Section {
                        HStack { Text(AppLocalized("Context tokens")); Spacer()
                            TextField("320000", text: $tokens).keyboardType(.numberPad).multilineTextAlignment(.trailing) }
                        HStack { Text(AppLocalized("User turns")); Spacer()
                            TextField("100", text: $rounds).keyboardType(.numberPad).multilineTextAlignment(.trailing) }
                    } footer: {
                        Text(AppLocalized("Enter one or both limits. For 320K enter 320000. Tool results are not user turns. These budgets only trigger earlier compaction; they do not change service quotas."))
                    }
                    Section {
                        Picker(AppLocalized("Compaction preference"), selection: $preference) {
                            Text(AppLocalized("Economy")).tag(Policy.Preference.cost)
                            Text(AppLocalized("Balanced")).tag(Policy.Preference.balanced)
                            Text(AppLocalized("Keep detail")).tag(Policy.Preference.quality)
                        }.pickerStyle(.segmented)
                    } footer: {
                        Text(AppLocalized("Economy starts earlier. Keep detail waits longer before summarizing. Full local history is retained."))
                    }
                }
            }
            .navigationTitle(target.title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button(AppLocalized("Cancel")) { dismiss() } }
                ToolbarItem(placement: .confirmationAction) { Button(AppLocalized("Save"), action: save).disabled(!valid) }
            }
        }
    }
}
