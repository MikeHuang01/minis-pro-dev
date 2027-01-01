import SwiftUI

/// WorkBuddy uses the same instance settings as ordinary providers where supported.
struct R28AdvancedSections: View {
    let region: R25Region

    var body: some View {
        let instanceID = R26Pool.instanceID(region)
        ProviderNetworkRouteSection(instanceId: instanceID)
        R29RegionalSearch(instanceID: instanceID)
        R29adv41ProviderSettings(instanceID: instanceID)
        R29adv41ProviderEnabledSection(instanceID: instanceID)
    }
}

/// The subscription grants chat access, not the right to forward account tokens to a search API.
@MainActor private struct R29RegionalSearch: View {
    let instanceID: String
    @State private var choice = "automatic"
    @State private var enabled = false
    @State private var configured = false
    @State private var settings = false
    private func sync() {
        let stored = WebSearchSettings.adapterOverride(providerId: instanceID)
        choice = WebSearchPolicy.independentAdapters.contains(stored) ? stored : "automatic"
        configured = WebSearchSettings.isConfigured && WebSearchSettings.provider.rawValue == choice
        enabled = WebSearchSettings.isProviderEnabled(providerId: instanceID)
    }
    var body: some View {
        Section {
            Toggle(AppLocalized("Web Search"), isOn: Binding(get: { enabled && configured && choice != "automatic" }, set: { on in
                WebSearchSettings.setProviderEnabled(on, providerId: instanceID)
                sync()
            })).disabled(!configured || choice == "automatic")
            Picker(AppLocalized("Search Adapter"), selection: Binding(get: { choice }, set: { selected in
                WebSearchSettings.setAdapterOverride(selected, providerId: instanceID)
                WebSearchSettings.setProviderEnabled(false, providerId: instanceID)
                sync()
            })) {
                Text(AppLocalized("Automatic (none)")).tag("automatic")
                Text("Tavily").tag("tavily")
                Text("Brave Search").tag("brave")
                Text("Exa").tag("exa")
            }.pickerStyle(.menu)
            if !configured {
                Button(R20UIStrings.text("配置独立搜索 API", "Configure Search API")) { settings = true }
            }
        } header: { Text(AppLocalized("Web Search")) } footer: {
            Text(R20UIStrings.text("请选用与独立搜索密钥匹配的适配器。搜索不会使用 WorkBuddy 账号；总开关在可用工具中。", "Use the adapter matching your independent search key. WorkBuddy credentials are not used. The main switch is in Agent Tools."))
        }.onAppear { sync() }
        .sheet(isPresented: $settings, onDismiss: { sync() }) { CompatNavigationStack { WebSearchSettingsView() } }
    }
}
