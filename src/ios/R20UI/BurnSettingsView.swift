import SwiftUI

struct BurnSettingsView: View {
    @State private var preferences = BurnPreferences.load()

    var body: some View {
        Form {
            Section {
                BurnDurationPicker(value: preferences.lastDurationSeconds) { duration in
                    update(\.lastDurationSeconds, duration)
                }
            } footer: {
                Text(R20UIStrings.text("记住上次选择；默认时长仅用于后续新对话。", "Remembers your last choice. This default applies only to future chats."))
            }
            Section {
                Toggle(R20UIStrings.text("新会话默认开启", "Enable for new chats"), isOn: binding(\.enabledForNew))
                Toggle(R20UIStrings.text("提前一天提醒", "Remind me one day before"), isOn: binding(\.remindDayBefore))
            } footer: {
                Text(R20UIStrings.text("不为一天或更短的时长补发即时提醒。仅影响此设备上的后续新对话。", "No immediate reminder is sent for durations of one day or less. Applies only to future chats on this device."))
            }
            Section {
                Toggle(R20UIStrings.text("在这些会话中关闭记忆", "Turn off memory in these chats"), isOn: binding(\.suppressMemory))
            } footer: {
                Text(R20UIStrings.text("关闭此设置后，可按原授权只读参考记忆。已有记忆可能随请求发给模型；不会保存本次记忆。阅后即焚仅删除此设备上的临时对话，不会删除已发送给模型的内容。", "If you turn this off, existing memory may be read under your current permissions and sent to the model. New memories are not saved. Burn after reading deletes the temporary chat on this device; it cannot delete anything already sent to the model."))
            }
        }
        .navigationTitle(R20UIStrings.burnTitle)
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { preferences = BurnPreferences.load() }
    }

    private func update<T>(_ key: WritableKeyPath<BurnPreferences, T>, _ value: T) {
        // Merge with the latest device preferences rather than overwriting an
        // unrelated value selected by another app scene.
        var latest = BurnPreferences.load()
        latest[keyPath: key] = value
        latest.save()
        preferences = latest
    }

    private func binding(_ key: WritableKeyPath<BurnPreferences, Bool>) -> Binding<Bool> {
        Binding(get: { preferences[keyPath: key] }, set: { update(key, $0) })
    }
}

struct BurnDurationPicker: View {
    let value: TimeInterval
    var title = R20UIStrings.text("默认时长", "Default duration")
    var valueColor: Color = .secondary
    let onSelect: (TimeInterval) -> Void
    @State private var editing = false
    @State private var minutes = ""

    private var customDuration: TimeInterval? {
        guard let value = Int(minutes.trimmingCharacters(in: .whitespacesAndNewlines)) else { return nil }
        return BurnPreferences.validatedDuration(Double(value) * 60)
    }

    var body: some View {
        Menu {
            ForEach(BurnPreferences.presetDurations, id: \.self) { duration in
                Button { onSelect(duration) } label: {
                    if value == duration {
                        Label(R20UIStrings.duration(duration), systemImage: "checkmark")
                    } else {
                        Text(R20UIStrings.duration(duration))
                    }
                }
            }
            Button {
                minutes = String(Int(ceil(value / 60)))
                editing = true
            } label: {
                Label(R20UIStrings.text("自定义…", "Custom…"), systemImage: "pencil")
            }
        } label: {
            HStack {
                Text(title).foregroundColor(.primary)
                Spacer(minLength: 8)
                Text(R20UIStrings.duration(value)).foregroundColor(valueColor)
                Image(systemName: "chevron.up.chevron.down").font(.caption2).foregroundColor(valueColor)
            }
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .accessibilityLabel(Text(title))
        .accessibilityValue(Text(R20UIStrings.duration(value)))
        .alert(R20UIStrings.text("自定义时长", "Custom duration"), isPresented: $editing) {
            TextField(R20UIStrings.text("分钟", "Minutes"), text: $minutes).keyboardType(.numberPad)
            Button(AppLocalized("Cancel"), role: .cancel) {}
            Button(AppLocalized("Save")) {
                if let customDuration { onSelect(customDuration) }
            }.disabled(customDuration == nil)
        } message: {
            Text(R20UIStrings.text("输入 1 到 525,600 分钟。", "Enter 1 to 525,600 minutes."))
        }
    }
}
