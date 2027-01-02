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
    @ObservedObject private var store = ProviderConfigStore.shared
    @AppStorage(AgentToolSwitch.webSearch.key) private var globalEnabled = AgentToolSwitch.webSearch.defaultValue
    @State private var override = "automatic"
    @State private var explicitEnabled: Bool?
    @State private var configuredProvider: String?

    private var choice: String {
        if override.isEmpty || override == "automatic" { return "automatic" }
        return WebSearchPolicy.independentAdapters.contains(override) ? override : "off"
    }
    private var adapter: String {
        WebSearchPolicy.regionalAdapter(override: override, configuredProvider: configuredProvider,
                                        explicitEnabled: explicitEnabled)
    }
    private var matchedAdapter: String {
        WebSearchPolicy.regionalAdapter(override: override, configuredProvider: configuredProvider,
                                        explicitEnabled: true)
    }
    private var automaticLabel: String {
        guard choice == "automatic" else { return AppLocalized("Automatic") }
        guard let provider = WebSearchSettings.Provider(rawValue: matchedAdapter) else {
            return R20UIStrings.text("自动（无）", "Automatic (none)")
        }
        return String(format: R20UIStrings.text("自动（%@）", "Automatic (%@)"), provider.title)
    }
    private var providerEnabled: Bool { store.settingsInstance(for: instanceID)?.isEnabled != false }

    private func sync() {
        override = WebSearchSettings.adapterOverride(providerId: instanceID)
        explicitEnabled = WebSearchSettings.explicitProviderEnabled(providerId: instanceID)
        configuredProvider = WebSearchSettings.configuredIndependentProvider
    }

    private func setEnabled(_ enabled: Bool) {
        sync()
        if enabled {
            guard let selected = WebSearchPolicy.regionalActivationOverride(choice: choice, configuredProvider: configuredProvider,
                                                                            globalEnabled: globalEnabled, providerEnabled: providerEnabled) else { return }
            if selected != choice { WebSearchSettings.setAdapterOverride(selected, providerId: instanceID) }
        }
        WebSearchSettings.setProviderEnabled(enabled, providerId: instanceID)
        sync()
    }

    var body: some View {
        Section {
            Toggle(AppLocalized("Web Search"), isOn: Binding(
                get: { globalEnabled && providerEnabled && adapter != "off" }, set: setEnabled
            )).disabled(!globalEnabled || !providerEnabled || configuredProvider == nil || (choice != "off" && matchedAdapter == "off"))
            Picker(AppLocalized("Search Adapter"), selection: Binding(get: { choice }, set: { selected in
                WebSearchSettings.setAdapterOverride(selected, providerId: instanceID)
                // As in provider details, selecting an adapter never overrides an explicit opt-out.
                sync()
            })) {
                Text(automaticLabel).tag("automatic")
                ForEach(WebSearchSettings.Provider.allCases.filter { WebSearchPolicy.independentAdapters.contains($0.rawValue) }) { provider in
                    Text(provider.title).tag(provider.rawValue)
                }
                Text(AppLocalized("Off")).tag("off")
            }
        } header: { Text(AppLocalized("Web Search")) } footer: {
            VStack(alignment: .leading, spacing: 4) {
                if !globalEnabled {
                    Text(R20UIStrings.text("网页搜索总开关已关闭。", "Web Search is turned off in Agent Tools."))
                } else if !providerEnabled {
                    Text(AppLocalized("This provider is disabled."))
                } else if let provider = WebSearchSettings.Provider(rawValue: adapter) {
                    Text(String(format: AppLocalized("Available adapter: %@"), provider.title))
                } else if configuredProvider == nil || (WebSearchPolicy.independentAdapters.contains(choice) && configuredProvider != choice) {
                    Text(R20UIStrings.text("请先配置匹配的独立搜索 API 和密钥。", "Configure a matching independent Search API and key first."))
                }
                Text(R20UIStrings.text("自动模式使用统一设置中的独立搜索 API，不使用 WorkBuddy 账号。搜索来源仍由可用工具设置决定。", "Automatic uses the configured independent Search API, never WorkBuddy credentials. The search source still follows Agent Tools settings."))
            }
        }
        .onAppear { sync() }
        .onChange(of: store.authRevision) { _ in sync() }
    }
}
