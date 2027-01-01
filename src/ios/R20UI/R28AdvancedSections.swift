import SwiftUI

/// Regional settings use the same store as the actual model requests.
struct R28AdvancedSections: View {
    let region: R25Region
    @ObservedObject private var store = ProviderConfigStore.shared
    @State private var showSearch = false
    @State private var customUA = ""
    @State private var idleSeconds = ResponseIdleTimeoutSetting.defaultSeconds
    @State private var customIdle = false
    @State private var customIdleText = ""

    var body: some View {
        let id = R26Pool.instanceID(region)
        ProviderNetworkRouteSection(instanceId: id)
        Section {
            if let instance = store.instance(for: id) {
                if instance.supportsCustomUserAgent {
                    HStack {
                        Text(AppLocalized("Custom User-Agent"))
                        TextField(AppLocalized("Default"), text: $customUA)
                            .multilineTextAlignment(.trailing)
                            .compat14TextInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .onAppear { customUA = instance.customUserAgent ?? "" }
                            .compat14OnSubmit { saveCustomUA(id) }
                            .onDisappear { saveCustomUA(id) }
                    }
                }
                idleTimeoutPicker(instance).onAppear { loadIdleTimeout(instance) }
            }
            Button { showSearch = true } label: {
                HStack {
                    Text(R20UIStrings.text("网页搜索", "Web Search")).foregroundStyle(.primary)
                    Spacer()
                    Text(R20UIStrings.text("全局设置", "Global Settings")).foregroundStyle(.secondary)
                    Image(systemName: "chevron.right").font(.caption).foregroundStyle(.tertiary)
                }
            }
            .sheet(isPresented: $showSearch) {
                CompatNavigationStack { WebSearchSettingsView() }
            }
        } header: {
            Text(R20UIStrings.text("高级设置", "Advanced"))
        } footer: {
            Text(R20UIStrings.text("网页搜索使用 Minis 的工具设置。响应空闲超时仅限制等待响应的时间，不限制任务总时长。", "Web search uses Minis tool settings. The idle timeout limits waiting for a response, not total task duration."))
        }
    }

    private func idleTimeoutPicker(_ instance: ProviderInstance) -> some View {
        Group {
            Picker(selection: Binding(
                get: { customIdle ? -1 : idleSeconds },
                set: { value in
                    if value == -1 {
                        customIdle = true
                        customIdleText = String(idleSeconds)
                    } else {
                        customIdle = false
                        idleSeconds = value
                        ResponseIdleTimeoutSetting.set(value, forInstanceId: instance.id)
                    }
                }
            )) {
                ForEach(ResponseIdleTimeoutSetting.presets, id: \.self) { value in
                    Text(idleLabel(value)).tag(value)
                }
                Text(AppLocalized("Custom…")).tag(-1)
            } label: {
                Text(AppLocalized("Response idle timeout")).foregroundStyle(.primary)
            }
            .pickerStyle(.menu)
            .tint(Color(UIColor.secondaryLabel))
            .foregroundStyle(.secondary)

            if customIdle {
                HStack {
                    Text(AppLocalized("Seconds (30–3600)"))
                    Spacer()
                    TextField("120", text: $customIdleText)
                        .keyboardType(.numberPad)
                        .multilineTextAlignment(.trailing)
                        .frame(maxWidth: 100)
                        .onChange(of: customIdleText) { _ in saveCustomIdle(instance) }
                        .onDisappear { saveCustomIdle(instance) }
                }
            }
        }
    }

    private func loadIdleTimeout(_ instance: ProviderInstance) {
        idleSeconds = ResponseIdleTimeoutSetting.seconds(forInstanceId: instance.id)
        customIdle = !ResponseIdleTimeoutSetting.presets.contains(idleSeconds)
        customIdleText = String(idleSeconds)
    }

    private func saveCustomIdle(_ instance: ProviderInstance) {
        guard customIdle, let value = Int(customIdleText.trimmingCharacters(in: .whitespaces)),
              value >= ResponseIdleTimeoutSetting.minSeconds, value <= ResponseIdleTimeoutSetting.maxSeconds else { return }
        idleSeconds = value
        ResponseIdleTimeoutSetting.set(value, forInstanceId: instance.id)
    }

    private func saveCustomUA(_ instanceID: String) {
        guard let instance = store.instance(for: instanceID), instance.supportsCustomUserAgent else { return }
        let value = customUA.trimmingCharacters(in: .whitespacesAndNewlines)
        guard value.utf8.count <= 512, !value.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else { return }
        guard value != (instance.customUserAgent ?? "") else { return }
        var updated = instance
        updated.customUserAgent = value.isEmpty ? nil : value
        store.updateInstance(updated)
    }

    private func idleLabel(_ seconds: Int) -> String {
        switch seconds {
        case 120: return AppLocalized("2 minutes (default)")
        case 300: return AppLocalized("5 minutes")
        case 600: return AppLocalized("10 minutes")
        case 1800: return AppLocalized("30 minutes")
        case 3600: return AppLocalized("60 minutes")
        default: return AppLocalized("\(seconds) seconds")
        }
    }
}
