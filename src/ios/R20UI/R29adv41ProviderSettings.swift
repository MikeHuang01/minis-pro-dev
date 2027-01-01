import SwiftUI

/// Shared provider sections for ordinary instances and regional WorkBuddy settings.
@MainActor
struct R29adv41ProviderSettings: View {
    let instanceID: String
    @ObservedObject private var store = ProviderConfigStore.shared
    @State private var editingCustomUserAgent = ""
    @State private var originalUserAgent: String?
    @FocusState private var userAgentFocused: Bool
    @State private var responseIdleSeconds = ResponseIdleTimeoutSetting.defaultSeconds
    @State private var responseIdleIsCustom = false
    @State private var responseIdleCustomText = ""

    var body: some View {
        if let instance = store.settingsInstance(for: instanceID) {
            if instance.supportsCustomUserAgent {
                customUserAgentSection(instance)
            }
            if (instance.providerType == .openAI || instance.providerType == .openAIResponses)
                && !(instance.credentialType == .oauth && instance.effectiveCustomBaseURL == nil) {
                responseIdleTimeoutSection(instance)
            }
        }
    }

    private func customUserAgentSection(_ instance: ProviderInstance) -> some View {
        Section {
            TextField(AppLocalized("Default"), text: $editingCustomUserAgent)
                .font(.system(.body, design: .monospaced))
                .compat14TextInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .focused($userAgentFocused)
                .onAppear {
                    let value = instance.customUserAgent ?? ""
                    originalUserAgent = value
                    editingCustomUserAgent = value
                }
                .onChange(of: userAgentFocused) { focused in
                    if !focused { saveCustomUserAgent(instance) }
                }
                .compat14OnSubmit { saveCustomUserAgent(instance) }
                .onDisappear { saveCustomUserAgent(instance) }
        } header: {
            Text(AppLocalized("Custom User-Agent"))
        } footer: {
            Text(AppLocalized("Override the User-Agent header sent to this endpoint. Leave empty to use the Minis default. Useful for relays that only accept specific clients (e.g. \"claude-cli/1.0\")."))
        }
    }

    // MARK: - Response idle timeout [T-sse-idle-timeout]

    private static func responseIdleLabel(_ seconds: Int) -> String {
        switch seconds {
        case 120: return AppLocalized("2 minutes (default)")
        case 300: return AppLocalized("5 minutes")
        case 600: return AppLocalized("10 minutes")
        case 1800: return AppLocalized("30 minutes")
        case 3600: return AppLocalized("60 minutes")
        default: return AppLocalized("\(seconds) seconds")
        }
    }

    /// Picker tag for "Custom…"; never a stored value.
    private static let responseIdleCustomTag = -1

    private func responseIdleTimeoutSection(_ instance: ProviderInstance) -> some View {
        Section {
            Picker(selection: Binding(
                get: { responseIdleIsCustom ? Self.responseIdleCustomTag : responseIdleSeconds },
                set: { picked in
                    if picked == Self.responseIdleCustomTag {
                        responseIdleIsCustom = true
                        responseIdleCustomText = String(responseIdleSeconds)
                    } else {
                        responseIdleIsCustom = false
                        responseIdleSeconds = picked
                        ResponseIdleTimeoutSetting.set(picked, forInstanceId: instance.id)
                    }
                })) {
                ForEach(ResponseIdleTimeoutSetting.presets, id: \.self) { seconds in
                    Text(Self.responseIdleLabel(seconds)).tag(seconds)
                }
                Text(AppLocalized("Custom…")).tag(Self.responseIdleCustomTag)
            } label: {
                Text(AppLocalized("Response idle timeout")).foregroundStyle(.primary)
            }
            .pickerStyle(.menu)
            .tint(Color(UIColor.secondaryLabel))
            .foregroundStyle(.secondary)
            if responseIdleIsCustom {
                HStack {
                    Text(AppLocalized("Seconds (30–3600)"))
                    Spacer()
                    TextField("120", text: $responseIdleCustomText)
                        .keyboardType(.numberPad)
                        .multilineTextAlignment(.trailing)
                        .frame(maxWidth: 100)
                        .compat14OnSubmit { saveCustomResponseIdle(instance) }
                        .onDisappear { saveCustomResponseIdle(instance) }
                        .onChange(of: responseIdleCustomText) { _ in saveCustomResponseIdle(instance) }
                }
            }
        } header: {
            Text(AppLocalized("Response idle timeout"))
        } footer: {
            Text(AppLocalized("How long to wait for the first response, and between pieces of a response, before treating the connection as stalled and retrying. This is not a limit on total generation time: a reply that keeps arriving never times out. Raise it for a local model that needs minutes to process a long context. With a longer value, a connection that really died also takes that long to be noticed. Saved on this device only."))
        }
        .onAppear {
            let stored = ResponseIdleTimeoutSetting.seconds(forInstanceId: instance.id)
            responseIdleSeconds = stored
            responseIdleIsCustom = !ResponseIdleTimeoutSetting.presets.contains(stored)
            responseIdleCustomText = String(stored)
        }
    }

    /// Out-of-range or non-numeric input is not stored; the last valid value stays.
    private func saveCustomResponseIdle(_ instance: ProviderInstance) {
        guard responseIdleIsCustom,
              let typed = Int(responseIdleCustomText.trimmingCharacters(in: .whitespaces)),
              typed >= ResponseIdleTimeoutSetting.minSeconds, typed <= ResponseIdleTimeoutSetting.maxSeconds else { return }
        responseIdleSeconds = typed
        ResponseIdleTimeoutSetting.set(typed, forInstanceId: instance.id)
    }

    private func saveCustomUserAgent(_ instance: ProviderInstance) {
        guard let latest = store.settingsInstance(for: instance.id), latest.supportsCustomUserAgent else { return }
        let current = latest.customUserAgent ?? ""
        let trimmed = editingCustomUserAgent.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let originalUserAgent, current == originalUserAgent, editingCustomUserAgent != originalUserAgent,
              trimmed != current, trimmed.utf8.count <= 512,
              !trimmed.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else { return }
        var updated = latest
        updated.customUserAgent = trimmed.isEmpty ? nil : trimmed
        store.saveSettingsInstance(updated)
        self.originalUserAgent = trimmed
        editingCustomUserAgent = trimmed
    }
}

@MainActor
struct R29adv41ProviderEnabledSection: View {
    let instanceID: String
    @ObservedObject private var store = ProviderConfigStore.shared

    var body: some View {
        if let instance = store.settingsInstance(for: instanceID) {
            Section(header: Text(LKey("Status"))) {
                Toggle(AppLocalized("Enabled"), isOn: Binding(
                    get: { instance.isEnabled },
                    set: { enabled in
                        guard var latest = store.settingsInstance(for: instanceID), latest.isEnabled != enabled else { return }
                        latest.isEnabled = enabled
                        store.saveSettingsInstance(latest)
                    }
                ))
            }
        }
    }
}

/// Per-instance search controls; WorkBuddy has no provider-native search adapter.
@MainActor
struct R29adv41ProviderWebSearchSection: View {
    let instanceID: String
    @ObservedObject private var store = ProviderConfigStore.shared
    @State private var webSearchRefresh = false

    var body: some View {
        if R26Pool.region(instanceID) == nil, R25Buddy.accountID(instanceID) == nil,
           let instance = store.instance(for: instanceID) {
            providerWebSearchSection(instance)
        }
    }

    @ViewBuilder
    private func providerWebSearchSection(_ instance: ProviderInstance) -> some View {
        let _ = webSearchRefresh
        let override = WebSearchSettings.adapterOverride(providerId: instance.id)
        let modelId = store.entries(for: instance.id).first?.model.id
        let adapter = WebSearchService.resolvedAdapter(override: override, instance: instance, modelId: modelId)
        // A provider switch is not an adapter capability. Keep the menu usable
        // when automatic discovery fails, and when the user turned search off.
        let routable = WebSearchSettings.isAdapterRoutable(override: override, instance: instance, modelId: modelId)
        let automatic = override == "automatic" || override.isEmpty
        // An unknown relay is never opted in by discovery. A tap is explicit
        // consent to use its selected protocol at that same configured address.
        let relayAdapter: String? = {
            guard automatic, !routable, instance.isEnabled, instance.credentialType != .oauth,
                  let base = instance.effectiveCustomBaseURL, let url = URL(string: base),
                  url.host != nil, url.scheme?.lowercased() == "https" else { return nil }
            let choice: String
            switch instance.providerType {
            case .openAI: choice = "openaiChat"
            case .openAIResponses: choice = "openaiResponses"
            case .anthropic: choice = "anthropic"
            case .gemini: choice = "gemini"
            default: return nil
            }
            return WebSearchSettings.isAdapterRoutable(override: choice, instance: instance, modelId: modelId) ? choice : nil
        }()
        let adapterAvailable = routable || relayAdapter != nil
        let enabled = routable && WebSearchSettings.isProviderEnabled(providerId: instance.id)
        Section {
            Toggle(AppLocalized("Web Search"), isOn: Binding(
                get: { enabled && adapterAvailable },
                set: { value in
                    if value, let relayAdapter {
                        WebSearchSettings.setAdapterOverride(relayAdapter, providerId: instance.id)
                    }
                    WebSearchSettings.setProviderEnabled(value, providerId: instance.id)
                    webSearchRefresh.toggle()
                }
            ))
            .disabled(!adapterAvailable)
            Picker(selection: Binding(
                get: { automatic ? "automatic" : override },
                set: { value in
                    // Same writer as Search API Settings. Adapter selection must
                    // not override an explicit provider opt-out or the global gate.
                    WebSearchSettings.setAdapterOverride(value, providerId: instance.id)
                    webSearchRefresh.toggle()
                }
            )) {
                Text(automatic
                     ? (routable ? AppLocalized("Automatic") : AppLocalized("Automatic (none)"))
                     : AppLocalized("Automatic")).tag("automatic")
                Text("OpenRouter (web plugin)").tag("openRouter")
                Text("xAI (web_search)").tag("xAI")
                Text("Gemini (googleSearch)").tag("gemini")
                Text("Anthropic (web_search_20250305)").tag("anthropic")
                Text("OpenAI Responses (web_search)").tag("openaiResponses")
                Text("OpenAI Chat (web_search_options)").tag("openaiChat")
                Text("Tavily").tag("tavily")
                Text("Brave Search").tag("brave")
                Text("Exa").tag("exa")
                Text(AppLocalized("Off")).tag("off")
            } label: {
                Text(AppLocalized("Search Adapter")).foregroundStyle(.primary)
            }
            .pickerStyle(.menu)
            .tint(Color(UIColor.secondaryLabel))
            .foregroundStyle(.secondary)
        } header: {
            Text(AppLocalized("Web Search"))
        } footer: {
            VStack(alignment: .leading, spacing: 2) {
                Text(webSearchStatus(instance: instance, adapter: adapter, override: override,
                                     available: routable, enabled: enabled))
                Text(AppLocalized("The adapter that answers the web_search tool for this provider. Automatic picks it from the provider's protocol, address and sign-in; a custom address is checked separately from the provider label. Choose an adapter explicitly for a compatible relay, or turn it off. The Agent Tools Web Search switch is still the global tool switch."))
            }
        }
    }

    private func webSearchStatus(instance: ProviderInstance, adapter: String, override: String,
                                 available: Bool, enabled: Bool) -> String {
        if override == "off" { return AppLocalized("Web Search is disabled for this provider.") }
        guard instance.isEnabled else { return AppLocalized("This provider is disabled.") }
        guard available else {
            if WebSearchPolicy.independentAdapters.contains(adapter) {
                return AppLocalized("Configure the independent Search API and its key in Agent Tools.")
            }
            if override == "automatic" || override.isEmpty {
                switch instance.providerType {
                case .openAIResponses where instance.credentialType == .oauth && instance.effectiveCustomBaseURL == nil:
                    return AppLocalized("Automatic found no search adapter: the direct OpenAI Responses endpoint with Codex sign-in does not support this route. An API key or a compatible custom endpoint may change the result.")
                case .anthropic where instance.credentialType == .oauth && !WebSearchService.hasManualOAuthToken(instance: instance):
                    return AppLocalized("Automatic found no search adapter for this endpoint and sign-in. Claude subscription sign-in cannot use Anthropic web search here; an Anthropic API key or a compatible custom endpoint may change the result.")
                default:
                    return AppLocalized("No automatic match for this configuration. Check the model and credentials or choose a Search API.")
                }
            }
            return AppLocalized("This adapter is not compatible with this provider's protocol or API address. Choose Automatic or a compatible adapter.")
        }
        guard enabled else { return AppLocalized("Web Search is disabled for this provider.") }
        if override == "automatic" || override.isEmpty {
            return String(format: AppLocalized("Automatic — available adapter: %@"), webSearchAdapterTitle(adapter))
        }
        return String(format: AppLocalized("Available adapter: %@"), webSearchAdapterTitle(adapter))
    }

    private func webSearchAdapterTitle(_ adapter: String) -> String {
        switch adapter {
        case "anthropic": return "Anthropic (web_search_20250305)"
        case "openaiResponses": return "OpenAI Responses (web_search)"
        case "openaiChat": return "OpenAI Chat (web_search_options)"
        case "openRouter": return "OpenRouter (web plugin)"
        case "xAI": return "xAI (web_search)"
        case "gemini": return "Gemini (googleSearch)"
        case "tavily": return "Tavily"
        case "brave": return "Brave Search"
        case "exa": return "Exa"
        default: return adapter
        }
    }

}
