import SwiftUI
import UIKit

// MARK: - AI Data Sharing Consent

private let aiDataSharingConsentKey = "aiDataSharingConsentAccepted"

/// Full-screen consent view shown before the user can add their first AI provider.
struct AIDataSharingConsentView: View {
    var onAccept: () -> Void
    var onDecline: () -> Void

    var body: some View {
        CompatNavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    VStack(alignment: .leading, spacing: 8) {
                        Label(LKey("AI Data Sharing Notice"), systemImage: CompatSymbol.resolve("hand.raised.fill"))
                            .font(.title2.bold())
                        Text(AppLocalized("Please review how your data is handled before adding an AI provider."))
                            .font(.subheadline)
                            .foregroundColor(.secondary)
                    }

                    GroupBox {
                        VStack(alignment: .leading, spacing: 12) {
                            Text(AppLocalized("We Do Not Collect Your Data"))
                                .font(.headline)
                            Text(AppLocalized("Minis does not operate any server and does not collect, store, or process any of your personal data. All data stays on your device."))
                                .font(.subheadline)
                                .foregroundColor(.secondary)
                            Text(AppLocalized("However, when you add a third-party AI provider and use it for conversations, the following data may be sent directly from your device to that provider's servers:"))
                                .font(.subheadline)
                                .foregroundColor(.secondary)

                            VStack(alignment: .leading, spacing: 6) {
                                dataItem("Your chat messages and conversation history")
                                dataItem("Files, images, and documents you attach or share")
                                dataItem("System information you authorize (calendar, health, contacts, etc.) when using agent features")
                            }
                        }
                    }

                    GroupBox {
                        VStack(alignment: .leading, spacing: 12) {
                            Text(AppLocalized("Third-Party AI Providers"))
                                .font(.headline)
                            Text(AppLocalized("Depending on which provider you configure, your data will be sent directly to one or more of the following third-party services:"))
                                .font(.subheadline)
                                .foregroundColor(.secondary)

                            VStack(alignment: .leading, spacing: 8) {
                                providerRow("Anthropic", description: "Claude models (anthropic.com)", color: .purple)
                                providerRow("OpenAI", description: "GPT and o-series models (openai.com)", color: .green)
                                providerRow("Google", description: "Gemini models (google.com)", color: .blue)
                                providerRow("OpenRouter", description: "Multi-provider routing (openrouter.ai)", color: Color.compatCyan)
                                providerRow("Custom Endpoints", description: "Self-hosted or third-party compatible APIs you configure", color: .gray)
                            }

                            Text(AppLocalized("Each provider has its own privacy policy and terms of service that govern how they handle your data."))
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }
                    }

                    GroupBox {
                        VStack(alignment: .leading, spacing: 12) {
                            Text(AppLocalized("Your Control"))
                                .font(.headline)

                            VStack(alignment: .leading, spacing: 6) {
                                dataItem("API keys and tokens are stored only in the iOS Keychain on your device and are never sent to us")
                                dataItem("Data is sent only to the specific provider you choose for each conversation")
                                dataItem("You can remove any provider and its credentials at any time from Settings")
                                dataItem("No data is shared with Minis or any other party beyond the provider you select")
                            }
                        }
                    }

                    Link(AppLocalized("Read our full Privacy Policy"), destination: URL(string: "https://openminis.github.io/privacy-policy.html")!)
                        .font(.footnote)

                    Spacer(minLength: 80)
                }
                .padding()
            }
            .compatSafeAreaInset(edge: .bottom) {
                VStack(spacing: 10) {
                    Button {
                        UserDefaults.standard.set(true, forKey: aiDataSharingConsentKey)
                        onAccept()
                    } label: {
                        Text(AppLocalized("I Understand & Agree"))
                            .font(.body.weight(.semibold))
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(Compat14BorderedProminentButtonStyle())
                    .compatControlSize(.large)

                    CompatRoleButton(.cancel, AppLocalized("Cancel")) {
                        onDecline()
                    }
                    .font(.body)
                }
                .padding()
                .compatBackground(CompatMaterial.bar)
            }
        }
    }

    private func dataItem(_ text: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Text(AppLocalized("•"))
                .foregroundColor(.secondary)
            Text(text)
                .font(.subheadline)
        }
    }

    private func providerRow(_ name: String, description: String, color: Color) -> some View {
        HStack(spacing: 10) {
            Circle()
                .fill(color)
                .frame(width: 8, height: 8)
            VStack(alignment: .leading, spacing: 1) {
                Text(name)
                    .font(.subheadline.weight(.medium))
                Text(description)
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
        }
    }
}

/// Flow to add a new provider instance: pick type → credential → enter key/OAuth → done.
struct AddProviderView: View {
    @ObservedObject private var store = ProviderConfigStore.shared
    @Environment(\.presentationMode) private var presentationMode

    @State private var selectedType: ProviderType?
    @State private var selectedCredential: ProviderCredential?
    @State private var apiKeyInput = ""
    @State private var showApiKeyPlaintext = false
    @State private var labelInput = ""
    /// True once the user has manually edited the label. We use this to
    /// stop `defaultLabel(for:)` from clobbering a label the user just
    /// typed (often a Chinese / non-ASCII name) when they go back and
    /// re-tap the provider-type row. The user report
    /// `T-provider-name-chinese` originated from this footgun:
    /// users perceived the new-instance label as "ASCII only" because
    /// re-touching the provider type silently overwrote whatever they
    /// had typed.
    @State private var labelEdited = false
    @State private var selectedPreset: R31ProviderPreset?
    @State private var presetEndpoint: R31ProviderPreset.Endpoint?
    @State private var isLocalPreset = false
    @State private var voiceTemplateBaseURL = ""
    @State private var voiceTemplateNote: String?
    /// True when the configure step was entered via a Voice Chat Provider
    /// template (credential picker was skipped). Back should then return
    /// straight to the type list, not to a credential step the user never saw.
    @State private var enteredViaVoiceTemplate = false
    /// [T-ios-voice-provider-title] Vendor name to show in the configure step's
    /// title, supplied by the step that opened it. Nil means "the provider type
    /// is the vendor", and the title falls back to `selectedType.displayName`.
    @State private var configuringVendorName: String?
    @State private var customBaseURLInput = ""
    @State private var appendV1SuffixInput = true
    @State private var useResponsesAPI = false
    @State private var manualOAuthTokenInput = ""
    @State private var isSaving = false
    @State private var errorMessage: String?
    @State private var pendingInstanceId = UUID().uuidString
    @State private var pendingOAuthDone = false
    @State private var oauthMaskedToken: String?
    private struct DeviceLoginAttempt: Identifiable {
        let id = UUID().uuidString
        let isCopilot: Bool
    }
    @State private var deviceLogin: DeviceLoginAttempt?
    @State private var oauthAuthTime: Date?
    @State private var showDataSharingConsent = false
    @State private var transfer: R27ProviderTransfer.Mode?
    // [T-add-provider-unsaved-exit-confirm]
    @State private var showUnsavedExitDialog = false
    @State private var browserAttempt: String?
    @State private var oauthTask: Task<Void, Never>?
    @State private var oauthTimeoutTask: Task<Void, Never>?

    private var isAuthorizing: Bool { browserAttempt != nil }

    /// Whether the data-sharing consent has been accepted (persisted in UserDefaults).
    private var consentAccepted: Bool {
        UserDefaults.standard.bool(forKey: aiDataSharingConsentKey)
    }

    private enum Step { case type, preset, credential, configure }
    private var currentStep: Step {
        if selectedType == nil { return selectedPreset == nil ? .type : .preset }
        if selectedCredential == nil { return .credential }
        return .configure
    }

    @ViewBuilder
    private var steppedContent: some View {
        Group {
            if selectedType == nil {
                if let preset = selectedPreset {
                    presetOptionsSection(preset)
                } else {
                    typePickerSection
                }
            } else if selectedCredential == nil {
                credentialPickerSection
            } else {
                configureSection
            }
        }
        .transition(.asymmetric(
            insertion: .move(edge: .trailing).combined(with: .opacity),
            removal: .move(edge: .leading).combined(with: .opacity)
        ))
        .id(currentStep)
    }

    // [T-add-provider-unsaved-exit-confirm] Whether the user has typed /
    // authorized anything that would be silently lost on exit. Prefilled
    // defaults don't count: the label only counts once the user edited it,
    // and appendV1Suffix / Responses-API toggles alone carry no secret.
    private var hasUnsavedInput: Bool {
        if pendingOAuthDone { return true }
        if !apiKeyInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return true }
        if !manualOAuthTokenInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return true }
        if labelEdited && !labelInput.trimmingCharacters(in: .whitespaces).isEmpty { return true }
        if usesPresetForm {
            let seededBase = isLocalPreset ? "" : (presetEndpoint?.baseURL ?? voiceTemplateBaseURL)
            return trimmedBaseInput != seededBase
        }
        if !trimmedBaseInput.isEmpty { return true }
        return false
    }

    /// Whether the current input is complete enough that "Save & Exit" can
    /// perform a real save (mirrors the enabled conditions of the visible
    /// save buttons for the three credential paths).
    /// [T-empty-key-compat-endpoints] An empty API key is a valid input when the
    /// instance targets a third-party OpenAI/Anthropic-compatible endpoint
    /// (custom base URL filled in): ollama / LM Studio / LiteLLM / private
    /// relays commonly need no key. Mirrors ProviderInstance.allowsEmptyAPIKey —
    /// OAuth flows and official endpoints keep requiring a credential.
    private var emptyKeyAllowedForCurrentInput: Bool {
        guard selectedCredential == .apiKey, !trimmedBaseInput.isEmpty,
              let type = selectedType else { return false }
        if usesPresetForm { return isLocalPreset }
        switch type {
        case .openAI, .openAIResponses, .anthropic:
            return true
        default:
            return false
        }
    }

    private var trimmedBaseInput: String {
        customBaseURLInput.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var trimmedKeyInput: String {
        apiKeyInput.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var usesPresetForm: Bool { presetEndpoint != nil || enteredViaVoiceTemplate }

    private var presetBaseForSave: String? {
        if let endpoint = presetEndpoint {
            return endpoint.normalizedBase(trimmedBaseInput, local: isLocalPreset)
        }
        guard enteredViaVoiceTemplate else { return nil }
        return R31ProviderPreset.checkedURL(trimmedBaseInput, allowHTTP: false)?.string
    }

    private var canSaveAPIKey: Bool {
        guard selectedCredential == .apiKey, !isSaving,
              !trimmedKeyInput.isEmpty || emptyKeyAllowedForCurrentInput else { return false }
        guard usesPresetForm else { return true }
        guard let base = presetBaseForSave else { return false }
        // Do not send a local server token over unencrypted HTTP.
        return !isLocalPreset || R31ProviderPreset.canUseLocalKey(trimmedKeyInput, at: base)
    }

    private var canSaveCurrentInput: Bool {
        pendingOAuthDone || canSaveAPIKey || !manualOAuthTokenInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private func saveCurrentInputAndExit() {
        if pendingOAuthDone {
            saveOAuthInstance()
        } else if canSaveAPIKey {
            saveApiKeyInstance()
        } else if !manualOAuthTokenInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            saveManualOAuthInstance()
        }
    }

    /// Exit intent chokepoint: confirm when input would be lost, else leave.
    private func requestExit() {
        cancelBrowserAuthorization()
        if hasUnsavedInput {
            showUnsavedExitDialog = true
        } else {
            cleanupAndDismiss()
        }
    }

    var body: some View {
        List {
            steppedContent
        }
        .compatInsetGroupedList()
        .animation(.spring(response: 0.35, dampingFraction: 0.88), value: currentStep)
        .navigationTitle(navigationTitle)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .compatTopBarLeading) {
                if currentStep == .type {
                    Button(AppLocalized("Cancel")) { requestExit() }
                } else {
                    Button(AppLocalized("Back")) { goBack() }
                }
            }
            // [T-add-provider-unsaved-exit-confirm] Explicit close affordance
            // on the in-flow steps (the leading slot is taken by Back there).
            // Paired with interactiveDismissDisabled below: the pull-down
            // gesture bounces instead of silently discarding, and this button
            // is the visible path to the save/discard choice — the same
            // pattern as Mail's compose sheet.
            ToolbarItem(placement: .compatTopBarTrailing) {
                if currentStep != .type {
                    Button {
                        requestExit()
                    } label: {
                        Image(systemName: CompatSymbol.resolve("xmark"))
                    }
                    .accessibilityLabel(Text(AppLocalized("Cancel")))
                }
            }
        }
        // Block the interactive pull-down while input would be lost; exits
        // then go through requestExit()'s confirmation.
        .compat14InteractiveDismissDisabled(hasUnsavedInput || isAuthorizing)
        .compatConfirmationDialog(
            AppLocalized("You have unsaved provider settings."),
            isPresented: $showUnsavedExitDialog,
            titleVisibility: .visible) {
            if canSaveCurrentInput {

                CompatAlertAction(AppLocalized("Save & Exit")) {
                    saveCurrentInputAndExit()

                }}

            CompatAlertAction(AppLocalized("Discard Changes"), role: .destructive) {
                cleanupAndDismiss()

            }
            CompatAlertAction(AppLocalized("Keep Editing"), role: .cancel) {

            }
        }
        .sheet(isPresented: $showDataSharingConsent) {
            AIDataSharingConsentView(
                onAccept: {
                    showDataSharingConsent = false
                },
                onDecline: {
                    showDataSharingConsent = false
                    cleanupAndDismiss()
                }
            )
            .compat14InteractiveDismissDisabled()
        }
        .sheet(item: $deviceLogin) { attempt in
            // Use each device-code sheet's explicit Cancel so its poll is cancelled.
            Group {
                if attempt.isCopilot {
                    CopilotDeviceLoginSheet(instanceId: attempt.id) { finishDeviceLogin(attempt, success: $0) }
                } else {
                    KimiDeviceLoginSheet(instanceId: attempt.id) { finishDeviceLogin(attempt, success: $0) }
                }
            }
            .compat14InteractiveDismissDisabled()
        }
        .sheet(item: $transfer) { R27ProviderTransfer(mode: $0) }
        .onAppear {
            if !consentAccepted && store.instances.isEmpty {
                showDataSharingConsent = true
            }
        }
    }

    /// [T-provider-key-paste-button] Read the clipboard ourselves instead of
    /// relying on the system edit menu.
    ///
    /// The API-key field declares `.textContentType(.oneTimeCode)` so AutoFill
    /// stops treating the surrounding form as a login form, which also means
    /// iOS puts its own one-time-code affordance in the edit menu instead of the
    /// ordinary Paste item. This button is the route that does not depend on
    /// any of that.
    ///
    /// Trims whitespace/newlines the same way `saveApiKeyInstance` does, so a
    /// key copied with a trailing newline pastes cleanly. Also accepts a
    /// clipboard that only has a URL (some apps put an `sk-…` string there as a
    /// link), and ignores an empty clipboard rather than clearing the field.
    private func pasteFromClipboard() {
        let pb = UIPasteboard.general
        var candidate = pb.string ?? ""
        if candidate.isEmpty, let url = pb.url?.absoluteString {
            candidate = url
        }
        let trimmed = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            errorMessage = AppLocalized("Nothing to paste — the clipboard is empty.")
            return
        }
        apiKeyInput = trimmed
    }

    private var navigationTitle: String {
        if selectedType != nil, selectedCredential != nil {
            // [T-ios-voice-provider-title] Render the name the CALLER supplied;
            // never re-derive it from the provider type here.
            //
            // `selectedType` is the wire PROTOCOL, not the vendor. Every voice
            // vendor in VoiceProviderTemplate.all — ElevenLabs, Deepgram,
            // Azure TTS — speaks the OpenAI-compatible API, so they all carry
            // `providerType: .openAI` and `type.displayName` reported "OpenAI"
            // for all of them: the sheet said "Configure OpenAI" over a form
            // labelled ElevenLabs with an api.elevenlabs.io base URL.
            //
            // Switching on the vendor here would only move the guess inside
            // this view and would need editing for every vendor added later.
            // The step that KNOWS which vendor was tapped sets
            // `configuringDisplayName` instead, and this just renders it.
            return AppLocalized("Configure \(configuringDisplayName)")
        } else if selectedType != nil {
            return AppLocalized("Auth Method")
        } else if let preset = selectedPreset {
            return preset.displayName
        }
        return AppLocalized("Add Provider")
    }

    /// Vendor name for the configure step's title, set by whichever step
    /// advanced into it. Falls back to the provider type's own display name,
    /// which is correct whenever the type IS the vendor (the plain
    /// "Add Provider" path, where the user picked OpenAI/Anthropic/… directly).
    private var configuringDisplayName: String {
        if let explicit = configuringVendorName, !explicit.isEmpty {
            return explicit
        }
        return selectedType?.displayName ?? ""
    }

    // MARK: - Step 1: Pick Provider Type

    private var visibleProviderTypes: [ProviderType] {
        ProviderType.allCases.filter {
            // [T-copilot-provider] The kill switch. Hiding the entry here is
            // [T-copilot-row-consent-only] Copilot is a plain row, like every
            // other OAuth provider here (Claude Code, Codex, xAI, Kimi Code):
            // tap it and the sign-in sheet opens on its consent page, which
            // must be accepted before any request is made.
            //
            // It used to be hidden behind a `copilotProviderEnabled` opt-in
            // switch as well. That was removed: the switch and the consent page
            // carried the SAME warning, so the user read it twice and tapped
            // twice to reach one result, and the switch's own section occupied a
            // permanent block of this screen to control the visibility of a
            // single row. The row's subtitle already states "unofficial — use at
            // your own risk", and `CopilotDeviceLoginSheet`'s consent page is
            // the gate that actually matters, since it stands between the user
            // and the first network call.
            return $0 != .openAIResponses && $0 != .antigravity
                && !$0.isUnsupported
        }
    }

    @ViewBuilder
    private var typePickerSection: some View {
        Section {
            ForEach(visibleProviderTypes, id: \.self) { type in
                Button {
                    resetAPIKeyDraft()
                    selectedType = type
                    if !labelEdited { labelInput = defaultLabel(for: type) }
                } label: {
                    HStack(spacing: 12) {
                        providerIcon(type)
                            .frame(width: 32, height: 32)
                            .background(providerColor(type).opacity(0.12))
                            .clipShape(RoundedRectangle(cornerRadius: 8))

                        VStack(alignment: .leading, spacing: 2) {
                            Text(providerPickerLabel(type))
                                .font(.body.weight(.medium))
                                .foregroundColor(Color(UIColor.label))
                            Text(type.pickerSubtitle)
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }

                        Spacer()

                        Image(systemName: CompatSymbol.resolve("chevron.right"))
                            .font(.caption)
                            .foregroundColor(Color(UIColor.tertiaryLabel))
                    }
                }
                .buttonStyle(SettingsRowButtonStyle())
                .listRowInsets(EdgeInsets())
            }
        } header: {
            Text(AppLocalized("Choose Provider"))
        } footer: {
            VStack(alignment: .leading, spacing: 4) {
                Text(AppLocalized("You can add multiple instances of the same provider (e.g. work and personal accounts)."))
                Text(AppLocalized("OpenAI and Anthropic also work with compatible third-party endpoints — set a custom API Base URL after choosing the matching protocol."))
            }
        }

        Section {
            ForEach(R25Region.allCases, id: \.self) { region in
                NavigationLink { AnyView(R27AccountImport(region: region)) } label: {
                    HStack(spacing: 12) {
                        Image(systemName: CompatSymbol.resolve(region == .cn ? "person.2.fill" : "globe"))
                            .foregroundColor(.blue).frame(width: 32, height: 32)
                            .background(Color.blue.opacity(0.12))
                            .clipShape(RoundedRectangle(cornerRadius: 8))
                        VStack(alignment: .leading, spacing: 2) {
                            Text(R26SubscriptionRegionLink.title(for: region))
                                .font(.body.weight(.medium)).foregroundColor(Color(UIColor.label))
                            Text(R20UIStrings.text("添加 WorkBuddy 订阅账号", "Add a WorkBuddy subscription account"))
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }.accessibilityElement(children: .combine)
                }
            }
        } header: { Text(R20UIStrings.text("号池", "Account pools")) }

        cloudPresetSection
        localPresetSection
        voiceProviderSection

        Section {
            Button { transfer = .importFile } label: {
                Label(R20UIStrings.text("从文件导入", "Import from File"), systemImage: "square.and.arrow.down")
            }
            Button { transfer = .exportFile } label: {
                Label(R20UIStrings.text("导出", "Export"), systemImage: "square.and.arrow.up")
            }
        } footer: {
            Text(R27AccountImport.fileHelp)
        }
    }

    private var cloudPresetSection: some View {
        Section {
            ForEach(R31ProviderPreset.cloud) { preset in
                presetRow(preset, local: false)
            }
        } header: {
            Text(R20UIStrings.text("云端服务商", "Cloud Providers"))
        } footer: {
            Text(R20UIStrings.text("兼容范围因模型和地区而异。选择协议和地区后，使用该端点对应的密钥。", "Compatibility varies by model and region. Choose a protocol and region, then use a key for that endpoint."))
        }
    }

    @MainActor
    private var localPresetSection: some View {
        Section {
            ForEach(R31ProviderPreset.local) { preset in
                presetRow(preset, local: true)
            }
            NavigationLink { R29TinyASRView() } label: {
                providerChoiceRow("TinyASR",
                                  subtitle: R20UIStrings.text("本机离线语音识别设置", "On-device speech recognition settings"),
                                  symbol: "mic", tint: .green, chevron: false)
            }
        } header: {
            Text(R20UIStrings.text("本地服务与本机识别", "Local Servers & On-Device Speech"))
        } footer: {
            Text(R20UIStrings.text("Ollama 和 LM Studio 需在你自己的设备上运行。Minis 不会在手机上启动它们。", "Run Ollama or LM Studio on your own device. Minis does not start them on this iPhone."))
        }
    }

    private func presetRow(_ preset: R31ProviderPreset, local: Bool) -> some View {
        Button {
            clearPresetDraft()
            selectedPreset = preset
            isLocalPreset = local
            if preset.endpoints.count == 1, preset.voiceTemplateID == nil, let endpoint = preset.endpoints.first {
                applyPreset(preset, endpoint: endpoint)
            }
        } label: {
            let singleEndpoint = preset.endpoints.count == 1 && preset.voiceTemplateID == nil
            providerChoiceRow(preset.displayName,
                              subtitle: local ? R20UIStrings.text("自有服务器 · OpenAI 兼容", "Your server · OpenAI-compatible")
                                  : (singleEndpoint ? preset.endpoints.first?.title ?? "" : R20UIStrings.text("选择协议、地区或语音", "Choose a protocol, region or voice service")),
                              symbol: local ? "desktopcomputer" : "cloud", tint: local ? .green : .blue)
        }
        .buttonStyle(SettingsRowButtonStyle())
        .listRowInsets(EdgeInsets())
    }

    private func presetOptionsSection(_ preset: R31ProviderPreset) -> some View {
        Section {
            ForEach(preset.endpoints) { endpoint in
                Button { applyPreset(preset, endpoint: endpoint) } label: {
                    providerChoiceRow(endpoint.title, subtitle: endpoint.baseURL, symbol: "globe", tint: .blue)
                }
                .buttonStyle(SettingsRowButtonStyle())
                .listRowInsets(EdgeInsets())
            }
            if let voice = VoiceProviderTemplate.all.first(where: { $0.id == preset.voiceTemplateID }) {
                voiceTemplateRow(voice, name: R20UIStrings.text("原生语音", "Native Voice"))
            }
        } header: {
            Text(R20UIStrings.text("选择端点", "Choose Endpoint"))
        } footer: {
            VStack(alignment: .leading, spacing: 4) {
                Text(R20UIStrings.text("每个端点使用单独的新配置；不会读取已有密钥。", "Each endpoint uses a new configuration. Existing keys are not reused."))
                if preset.id == "dashscope" {
                    Text(R20UIStrings.text("其他地区请填写控制台提供的区域或工作空间地址。", "For other regions, enter the regional or workspace URL from your console."))
                }
            }
        }
    }

    private var voiceProviderSection: some View {
        let combinedIDs = Set(R31ProviderPreset.cloud.compactMap { $0.voiceTemplateID })
        let templates = VoiceProviderTemplate.all.filter { !combinedIDs.contains($0.id) }
        return Section {
            ForEach(templates) { voice in
                voiceTemplateRow(voice, name: voice.name)
            }
        } header: {
            Text(AppLocalized("Voice Chat Providers"))
        } footer: {
            Text(R20UIStrings.text("MiniMax、百炼、豆包和 MiMo 的原生语音入口已合并到各自的云端服务商。", "Find native voice options for MiniMax, Alibaba Model Studio, Doubao and MiMo under their cloud provider rows."))
        }
    }

    private func voiceTemplateRow(_ template: VoiceProviderTemplate, name: String) -> some View {
        Button { applyVoiceTemplate(template) } label: {
            providerChoiceRow(name, subtitle: template.capability, symbol: template.symbol, tint: template.tint)
        }
        .buttonStyle(SettingsRowButtonStyle())
        .listRowInsets(EdgeInsets())
    }

    private func providerChoiceRow(_ title: String, subtitle: String, symbol: String, tint: Color, chevron: Bool = true) -> some View {
        HStack(spacing: 12) {
            Image(systemName: CompatSymbol.resolve(symbol))
                .font(.body)
                .foregroundColor(tint)
                .frame(width: 32, height: 32)
                .background(tint.opacity(0.12))
                .clipShape(RoundedRectangle(cornerRadius: 8))
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.body.weight(.medium)).foregroundColor(Color(UIColor.label))
                Text(subtitle).font(.caption).foregroundColor(.secondary)
            }
            Spacer()
            if chevron {
                Image(systemName: CompatSymbol.resolve("chevron.right"))
                    .font(.caption)
                    .foregroundColor(Color(UIColor.tertiaryLabel))
            }
        }
        .accessibilityElement(children: .combine)
    }

    private func resetAPIKeyDraft() {
        apiKeyInput = ""
        manualOAuthTokenInput = ""
        customBaseURLInput = ""
        showApiKeyPlaintext = false
        appendV1SuffixInput = true
        useResponsesAPI = false
        errorMessage = nil
    }

    private func clearPresetDraft(keepPicker: Bool = false) {
        resetAPIKeyDraft()
        selectedType = nil
        selectedCredential = nil
        configuringVendorName = nil
        enteredViaVoiceTemplate = false
        voiceTemplateBaseURL = ""
        voiceTemplateNote = nil
        presetEndpoint = nil
        labelInput = ""
        labelEdited = false
        if !keepPicker {
            selectedPreset = nil
            isLocalPreset = false
        }
    }

    private func applyPreset(_ preset: R31ProviderPreset, endpoint: R31ProviderPreset.Endpoint) {
        resetAPIKeyDraft()
        presetEndpoint = endpoint
        selectedType = endpoint.format.type
        selectedCredential = .apiKey
        configuringVendorName = preset.displayName
        labelInput = preset.displayName
        if let region = endpoint.region, let englishRegion = endpoint.englishRegion {
            labelInput += " · " + R20UIStrings.text(region, englishRegion)
        }
        customBaseURLInput = isLocalPreset ? "" : endpoint.baseURL
        appendV1SuffixInput = endpoint.appendV1Suffix
    }

    /// Native voice uses the existing adapter template, not the cloud text endpoint.
    private func applyVoiceTemplate(_ template: VoiceProviderTemplate) {
        resetAPIKeyDraft()
        selectedType = template.providerType
        selectedCredential = .apiKey
        configuringVendorName = template.name
        labelInput = template.name
        labelEdited = false
        customBaseURLInput = template.baseURL
        voiceTemplateBaseURL = template.baseURL
        voiceTemplateNote = template.note
        appendV1SuffixInput = template.appendV1
        enteredViaVoiceTemplate = true
    }

    // MARK: - Step 2: Pick Credential Type

    private var credentialPickerSection: some View {
        Group {
            Section {
                if let type = selectedType {
                    let creds = availableCredentials(for: type)
                    ForEach(creds, id: \.self) { cred in
                        Button {
                            selectedCredential = cred
                        } label: {
                            HStack(spacing: 12) {
                                Image(systemName: CompatSymbol.resolve(cred == .apiKey ? "key" : "person.badge.shield.checkmark"))
                                    .font(.body)
                                    .frame(width: 28)
                                    .foregroundColor(Color(UIColor.label))

                                VStack(alignment: .leading, spacing: 2) {
                                    Text(cred == .apiKey ? "API Key" : "OAuth")
                                        .font(.body.weight(.medium))
                                        .foregroundColor(Color(UIColor.label))
                                    Text(credentialDescription(type: type, credential: cred))
                                        .font(.caption)
                                        .foregroundColor(.secondary)
                                }

                                Spacer()

                                Image(systemName: CompatSymbol.resolve("chevron.right"))
                                    .font(.caption)
                                    .foregroundColor(Color(UIColor.tertiaryLabel))
                            }
                        }
                        .buttonStyle(SettingsRowButtonStyle())
                        .listRowInsets(EdgeInsets())
                    }
                }
            } header: {
                Text(AppLocalized("Authentication"))
            }

            // "Responses API" is now integrated as API Format picker in Step 3
        }
    }

    // MARK: - Step 3: Configure

    private var configureSection: some View {
        Group {
            Section(header: Text(LKey("Label"))) {
                TextField(AppLocalized("Provider label"), text: Binding(
                    get: { labelInput },
                    set: { labelInput = $0; labelEdited = true }
                ))
                .keyboardType(.default)
                .textContentType(.nickname)
                .autocorrectionDisabled()
                .compat14TextInputAutocapitalization(.words)
            }

            if selectedCredential == .apiKey {
                apiKeySection
            } else {
                oauthSection
            }

            if let error = errorMessage {
                Section {
                    Text(error)
                        .font(.caption)
                        .foregroundColor(.red)
                        .compatTextSelection(.enabled)
                }
            }
        }
    }

    private var apiKeySection: some View {
        Group {
            Section {
                    HStack {
                        if showApiKeyPlaintext {
                            TextField(keyPlaceholder, text: $apiKeyInput)
                                .font(.system(.body, design: .monospaced))
                                // [T-provider-label-keyboard] Same opt-out as the
                                // SecureField below — the plaintext branch is the
                                // SAME field, so leaving it undeclared would let
                                // AutoFill re-attach the moment the user taps the
                                // eye toggle.
                                .textContentType(.oneTimeCode)
                                .compat14TextInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                        } else {
                            SecureField(keyPlaceholder, text: $apiKeyInput)
                                // [T-provider-label-keyboard] Opt the credential
                                // field OUT of AutoFill's password association.
                                //
                                // An undeclared SecureField carries `.password`
                                // semantics, which makes iOS treat the enclosing
                                // form as a login form and go looking for the
                                // matching USERNAME field. It picks the nearest
                                // preceding text field — here that is "Label" —
                                // and hangs the "密码 / Password" AutoFill bar on
                                // it, which is what the user sees and reports as
                                // "the Label field opens a password keyboard".
                                //
                                // The earlier attempt at this fixed the wrong end:
                                // `.textContentType(.none)` on the Label field does
                                // NOT opt out of being chosen as the username half
                                // of a pair — the association is driven by the
                                // password field, so the declaration has to go
                                // here. `.oneTimeCode` is the reliable "this is a
                                // credential, but not a saveable account password"
                                // marker: it suppresses the strong-password /
                                // save-to-Keychain flow and the username pairing,
                                // while SecureField keeps doing the masking.
                                .textContentType(.oneTimeCode)
                        }
                        Button {
                            showApiKeyPlaintext.toggle()
                        } label: {
                            Image(systemName: CompatSymbol.resolve(showApiKeyPlaintext ? "eye.slash" : "eye"))
                                .foregroundColor(.secondary)
                        }
                        .buttonStyle(.plain)
                        // [T-provider-key-paste-button] An explicit Paste button,
                        // because the system one is unreliable on this exact
                        // field: it declares `.textContentType(.oneTimeCode)`
                        // (see below) so AutoFill treats it as a one-time-code
                        // box, and iOS then puts its own "paste from Messages"
                        // affordance in the edit menu instead of the plain Paste
                        // item. Long-pressing shows the paste banner but inserts
                        // nothing — reported as "粘贴弹了提示但是没有用".
                        //
                        // Reading UIPasteboard directly does not depend on the
                        // field being the first responder or on AutoFill's menu,
                        // so it works regardless of what the system decided to
                        // offer.
                        Button {
                            pasteFromClipboard()
                        } label: {
                            Image(systemName: CompatSymbol.resolve("doc.on.clipboard"))
                                .foregroundColor(.secondary)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(AppLocalized("Paste"))
                    }
                } header: {
                    Text(isLocalPreset ? R20UIStrings.text("API 密钥（可选）", "API Key (Optional)") : AppLocalized("API Key"))
                } footer: {
                    if usesPresetForm {
                        Text(R20UIStrings.text("请使用该服务和地区的密钥。保存只写入钥匙串；刷新或使用模型时才会发送到配置的端点。", "Use a key for this service and region. Saving only stores it in Keychain; model refresh or use sends it to the configured endpoint."))
                    } else {
                        Text(AppLocalized("Your key is stored securely in the iOS Keychain and never leaves the device."))
                    }
                }

            if selectedType != .antigravity {
                customBaseURLSection
            }

            // Presets use the format selected with their endpoint, never detection or a second picker.
            if !usesPresetForm, selectedType == .openAI || selectedType == .openAIResponses {
                Section {
                    Picker(AppLocalized("API Format"), selection: $useResponsesAPI) {
                        Text(AppLocalized("Chat Completions")).tag(false)
                        Text(AppLocalized("Responses API")).tag(true)
                    }
                } footer: {
                    Text(useResponsesAPI
                        ? "Uses /v1/responses endpoint format. Required for some Responses-API-only services."
                        : "Standard /v1/chat/completions format. Compatible with most OpenAI-compatible services.")
                }
            }

            Section {
                Button {
                    saveApiKeyInstance()
                } label: {
                    HStack {
                        Spacer()
                        if isSaving {
                            ProgressView()
                                .compatControlSize(.small)
                        } else {
                            Text(AppLocalized("Add Provider"))
                                .font(.body.weight(.semibold))
                        }
                        Spacer()
                    }
                }
                .disabled(!canSaveAPIKey)
            } footer: {
                if usesPresetForm {
                    Text(R20UIStrings.text("保存不会联网。请在服务商详情页刷新模型，或手动添加模型 ID。", "Saving does not connect. In provider details, refresh models or add a model ID manually."))
                }
            }
        }
    }

    @ViewBuilder
    private var oauthSection: some View {
        Section {
            if pendingOAuthDone {
                HStack {
                    Image(systemName: CompatSymbol.resolve("checkmark.circle.fill"))
                        .foregroundColor(.green)
                    Text(AppLocalized("Authenticated"))
                        .font(.body.weight(.medium))
                }

                if let masked = oauthMaskedToken {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(AppLocalized("Token"))
                            .font(.caption)
                            .foregroundColor(.secondary)
                        Text(masked)
                            .font(.system(.caption, design: .monospaced))
                            .foregroundColor(.secondary)
                    }
                }

                if let authTime = oauthAuthTime {
                    HStack {
                        Text(AppLocalized("Authorized"))
                            .font(.caption)
                            .foregroundColor(.secondary)
                        Spacer()
                        Text(authTime, style: .date)
                            .font(.caption)
                            .foregroundColor(.secondary)
                        Text(authTime, style: .time)
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                }
            } else {
                Button {
                    if selectedType == .kimiCode || selectedType == .githubCopilot {
                        errorMessage = nil
                        deviceLogin = DeviceLoginAttempt(isCopilot: selectedType == .githubCopilot)
                    } else {
                        startOAuth()
                    }
                } label: {
                    HStack {
                        Spacer()
                        if isAuthorizing { ProgressView() }
                        Text(oauthSignInLabel)
                            .font(.body.weight(.semibold))
                        Spacer()
                    }
                }
                .disabled(isAuthorizing)
                if isAuthorizing {
                    Button(R20UIStrings.text("取消登录", "Cancel Sign-In"), role: .cancel) {
                        cancelBrowserAuthorization()
                    }
                }
            }
        } header: {
            Text(AppLocalized("OAuth"))
        }

        // Manual OAuth entry — available for all providers (supports proxy services, Coding Plan tokens, etc.)
        //
        // [T-copilot-oauth-only] …except Copilot, which is excluded for the same
        // reason Antigravity is: its factory branch never looks the token up.
        // Most providers read the `manual-oauth-token` Keychain entry this block
        // writes; `makeCopilotProvider` does not — it wires `oauthTokenProvider`
        // to the session-token minter unconditionally. So a token pasted here was
        // stored, shown as a configured credential, and then ignored on every
        // request. There is also no token a user could paste: the credential is
        // minted from a GitHub OAuth token and lives ~25 minutes.
        if selectedType != .antigravity, selectedType != .githubCopilot, !pendingOAuthDone, !isAuthorizing {
            Section {
                TextField(defaultBaseURL, text: $customBaseURLInput)
                    .font(.system(.body, design: .monospaced))
                    .foregroundColor(.secondary)
                    .compat14TextInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .keyboardType(.URL)

                SecureField(AppLocalized("Bearer Token"), text: $manualOAuthTokenInput)
                    .font(.system(.body, design: .monospaced))
                    // [T-provider-label-keyboard] Same AutoFill opt-out as the
                    // API Key field — this SecureField is in the same form as
                    // the Label field and would otherwise trigger the identical
                    // username/password pairing.
                    .textContentType(.oneTimeCode)

                Button {
                    saveManualOAuthInstance()
                } label: {
                    HStack {
                        Spacer()
                        Text(AppLocalized("Add Provider"))
                            .font(.body.weight(.semibold))
                        Spacer()
                    }
                }
                .disabled(manualOAuthTokenInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            } header: {
                Text(AppLocalized("Or Configure Manually"))
            } footer: {
                Text(AppLocalized("For third-party Coding Plans (e.g. MiniMax, Kimi) or compatible proxy endpoints, enter the API base URL and bearer token manually."))
            }
        }

        if pendingOAuthDone {
            Section {
                Button {
                    saveOAuthInstance()
                } label: {
                    HStack {
                        Spacer()
                        Text(AppLocalized("Save Provider"))
                            .font(.body.weight(.semibold))
                        Spacer()
                    }
                }
            }
        }
    }

    // MARK: - Custom Base URL Section

    private var customBaseURLSection: some View {
        Section {
            TextField(presetEndpoint?.baseURL ?? defaultBaseURL, text: Binding(
                get: { customBaseURLInput },
                set: { newBase in
                    guard newBase != customBaseURLInput else { return }
                    // An edited address may be a different recipient. Require the
                    // user to enter that destination’s key after choosing the URL.
                    if usesPresetForm {
                        apiKeyInput = ""
                        showApiKeyPlaintext = false
                    }
                    customBaseURLInput = newBase
                }
            ))
                .font(.system(.body, design: .monospaced))
                .foregroundColor(.secondary)
                .compat14TextInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .keyboardType(.URL)

            if !usesPresetForm, selectedType != .gemini {
                Toggle(AppLocalized("Auto Append \"/v1\""), isOn: $appendV1SuffixInput)
            }
            if !usesPresetForm, let type = selectedType,
               let detected = ProviderEndpointDetector.resolve(
                   chosen: (type == .openAI && useResponsesAPI) ? .openAIResponses : type,
                   baseURL: customBaseURLInput) {
                // [T-provider-endpoint-detect]
                Label(AppLocalized("Detected a \(detected.type.displayName)-compatible endpoint; the provider will be created in that format."),
                      systemImage: CompatSymbol.resolve("wand.and.stars"))
                    .font(.footnote)
                    .foregroundColor(.blue)
            }
        } header: {
            Text(usesPresetForm ? R20UIStrings.text("API 基础地址", "API Base URL") : AppLocalized("Custom API Base (Optional)"))
        } footer: {
            if enteredViaVoiceTemplate {
                VStack(alignment: .leading, spacing: 4) {
                    Text(AppLocalized("The voice service endpoint URL."))
                    if let voiceTemplateNote { Text(voiceTemplateNote) }
                }
            } else if let endpoint = presetEndpoint {
                VStack(alignment: .leading, spacing: 4) {
                    Text(endpoint.title)
                    if isLocalPreset {
                        Text(R20UIStrings.text("填入你自己的服务器地址。未填路径时默认使用 /v1；如需密钥，请使用 HTTPS。", "Enter your own server URL. A bare server URL uses /v1; use HTTPS if a key is needed."))
                    } else if endpoint.format == .messages {
                        Text(R20UIStrings.text("使用该服务的 HTTPS 地址；应用会加上 /v1/messages。", "Use the service’s HTTPS base URL. The app adds /v1/messages."))
                    } else {
                        Text(R20UIStrings.text("使用该服务的 HTTPS 基础地址，保留版本路径；保存后按所选接口路径拼接。", "Use the HTTPS base URL with its version path; saving preserves it for the selected API route."))
                    }
                    if !trimmedBaseInput.isEmpty && presetBaseForSave == nil {
                        Text(R20UIStrings.text("地址无效，或与所选协议不符。", "The URL is invalid or conflicts with the selected protocol.")).foregroundColor(.red)
                    } else if isLocalPreset, let base = presetBaseForSave, !R31ProviderPreset.canUseLocalKey(trimmedKeyInput, at: base) {
                        Text(R20UIStrings.text("只有 HTTPS 地址可使用密钥。", "An API key requires an HTTPS address.")).foregroundColor(.red)
                    }
                }
            } else if selectedType == .gemini {
                Text(AppLocalized("Leave empty to use the default Google endpoint. Enter the full base URL including version path."))
            } else {
                Text(appendV1SuffixInput
                     ? "Leave empty to use the default endpoint. \"/v1\" is appended automatically — enter the base host only."
                     : "The URL is used verbatim. Include the full path up to (but not including) the endpoint.")
            }
        }
    }

    private var defaultBaseURL: String {
        switch selectedType {
        case .anthropic: return "https://api.anthropic.com"
        case .openAI: return "https://api.openai.com"
        case .gemini: return "https://generativelanguage.googleapis.com/v1beta"
        case .openRouter: return "https://openrouter.ai/api/v1"
        case .openAIResponses: return "https://api.openai.com"
        case .xAI: return "https://api.x.ai/v1"
        case .kimiCode: return "https://api.kimi.com/coding"
        case .githubCopilot: return CopilotConstants.apiBaseURL
        default: return "https://api.example.com"
        }
    }

    // MARK: - Actions

    private func saveApiKeyInstance() {
        guard canSaveAPIKey, let type = selectedType else { return }
        let trimmedKey = trimmedKeyInput
        let trimmedLabel = labelInput.trimmingCharacters(in: .whitespaces)
        let trimmedBase = trimmedBaseInput

        // Map OpenAI + Responses API format to .openAIResponses provider type
        var effectiveType: ProviderType = (type == .openAI && useResponsesAPI) ? .openAIResponses : type

        isSaving = true
        var base = usesPresetForm ? presetBaseForSave : (trimmedBase.isEmpty ? nil : trimmedBase)
        // [T-provider-endpoint-detect] The URL decides the format when it names
        // one (e.g. an Anthropic-compatible endpoint saved as OpenAI-compatible).
        if !usesPresetForm, let detected = ProviderEndpointDetector.resolve(chosen: effectiveType, baseURL: base) {
            effectiveType = detected.type
            base = detected.baseURL
        }
        let instance = ProviderInstance(
            label: trimmedLabel.isEmpty ? (configuringVendorName ?? defaultLabel(for: effectiveType)) : trimmedLabel,
            providerType: effectiveType,
            credentialType: .apiKey,
            customBaseURL: base,
            appendV1Suffix: appendV1SuffixInput
        )
        // Nothing to store for a keyless endpoint — and never write an empty
        // string to the Keychain (hasAnyCredential treats empty as absent).
        if !trimmedKey.isEmpty {
            ProviderKeychainHelper.saveAPIKey(trimmedKey, instanceId: instance.id)
        }
        if usesPresetForm {
            store.addInstance(instance, refreshModelsOnAdd: false)
        } else {
            store.addInstance(instance)
        }
        isSaving = false
        presentationMode.wrappedValue.dismiss()
    }

    private func saveOAuthInstance() {
        guard let type = selectedType else { return }
        let trimmedLabel = labelInput.trimmingCharacters(in: .whitespaces)

        let instance = ProviderInstance(
            id: pendingInstanceId,
            label: trimmedLabel.isEmpty ? defaultLabel(for: type) : trimmedLabel,
            providerType: type,
            credentialType: .oauth
        )
        store.addInstance(instance)
        presentationMode.wrappedValue.dismiss()
    }

    private func saveManualOAuthInstance() {
        guard let type = selectedType else { return }
        let trimmedToken = manualOAuthTokenInput.components(separatedBy: .whitespacesAndNewlines).joined()
        let trimmedLabel = labelInput.trimmingCharacters(in: .whitespaces)
        let trimmedBase = customBaseURLInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedToken.isEmpty else { return }

        let instance = ProviderInstance(
            id: pendingInstanceId,
            label: trimmedLabel.isEmpty ? defaultLabel(for: type) : trimmedLabel,
            providerType: type,
            credentialType: .oauth,
            customBaseURL: trimmedBase.isEmpty ? nil : trimmedBase,
            appendV1Suffix: appendV1SuffixInput
        )
        ProviderKeychainHelper.saveOAuthString(trimmedToken, instanceId: instance.id, account: "manual-oauth-token")
        store.addInstance(instance)
        presentationMode.wrappedValue.dismiss()
    }

    @MainActor
    private func startOAuth() {
        guard !isAuthorizing, let type = selectedType else { return }
        // Other entry points share these native managers. Do not start over
        // while a cancelled attempt is still unwinding its token exchange.
        guard !isBrowserLoginRunning(type) else {
            errorMessage = R20UIStrings.text("登录正在结束。请稍后重试。", "Sign-in is still closing. Try again shortly.")
            return
        }
        let attempt = UUID().uuidString
        browserAttempt = attempt
        errorMessage = nil
        oauthTask = Task { @MainActor in
            do {
                try Task.checkCancellation()
                switch type {
                case .anthropic: try await ClaudeOAuthManager.shared.login(instanceId: attempt)
                case .gemini: try await GeminiOAuthManager.shared.login(instanceId: attempt)
                case .openAI: try await CodexOAuthManager.shared.login(instanceId: attempt)
                case .antigravity: try await AntigravityOAuthManager.shared.login(instanceId: attempt)
                case .openRouter: try await OpenRouterOAuthManager.shared.login(instanceId: attempt)
                case .xAI: try await XAIOAuthManager.shared.login(instanceId: attempt)
                case .openAIResponses, .kimiCode, .githubCopilot, .unsupported:
                    finishBrowserAuthorization()
                    return
                }
                guard browserAttempt == attempt else {
                    Self.deletePendingAuthorization(instanceId: attempt, type: type)
                    return
                }
                acceptAuthorization(instanceId: attempt, type: type)
                finishBrowserAuthorization()
            } catch {
                Self.deletePendingAuthorization(instanceId: attempt, type: type)
                guard browserAttempt == attempt else { return }
                finishBrowserAuthorization()
                if error is CancellationError { return }
                if let providerError = error as? LLMError, case .providerError(let message) = providerError {
                    if message == OAuthCallbackServer.cancellationMessage { return }
                    if message == OAuthCallbackServer.timeoutMessage {
                        showAuthorizationTimeout()
                        return
                    }
                }
                errorMessage = error.localizedDescription
            }
        }
        oauthTimeoutTask = Task { @MainActor in
            // Bound the full attempt, including the exchange after a redirect.
            do { try await Task.sleep(nanoseconds: 300_000_000_000) } catch { return }
            guard browserAttempt == attempt else { return }
            cancelBrowserAuthorization()
            showAuthorizationTimeout()
        }
    }

    @MainActor
    private func isBrowserLoginRunning(_ type: ProviderType) -> Bool {
        switch type {
        case .anthropic: return ClaudeOAuthManager.shared.isAuthenticating
        case .gemini: return GeminiOAuthManager.shared.isAuthenticating
        case .openAI: return CodexOAuthManager.shared.isAuthenticating
        case .antigravity: return AntigravityOAuthManager.shared.isAuthenticating
        case .openRouter: return OpenRouterOAuthManager.shared.isAuthenticating
        case .xAI: return XAIOAuthManager.shared.isAuthenticating
        case .openAIResponses, .kimiCode, .githubCopilot, .unsupported: return false
        }
    }

    private func finishBrowserAuthorization() {
        browserAttempt = nil
        oauthTimeoutTask?.cancel()
        oauthTimeoutTask = nil
        oauthTask = nil
    }

    private func cancelBrowserAuthorization() {
        oauthTask?.cancel()
        finishBrowserAuthorization()
    }

    private func showAuthorizationTimeout() {
        errorMessage = R20UIStrings.text("登录已超时。请重试。", "Sign-in timed out. Try again.")
    }

    private func finishDeviceLogin(_ attempt: DeviceLoginAttempt, success: Bool) {
        let type: ProviderType = attempt.isCopilot ? .githubCopilot : .kimiCode
        guard deviceLogin?.id == attempt.id, selectedType == type else {
            if pendingInstanceId != attempt.id {
                Self.deletePendingAuthorization(instanceId: attempt.id, type: type)
            }
            return
        }
        deviceLogin = nil
        if success {
            acceptAuthorization(instanceId: attempt.id, type: type)
        } else {
            Self.deletePendingAuthorization(instanceId: attempt.id, type: type)
        }
    }

    private func acceptAuthorization(instanceId: String, type: ProviderType) {
        pendingInstanceId = instanceId
        oauthAuthTime = Date()
        oauthMaskedToken = loadMaskedToken(type: type)
        pendingOAuthDone = true
    }

    /// Loads the access token from Keychain and masks the middle third.
    private func loadMaskedToken(type: ProviderType) -> String? {
        let token: String?
        switch type {
        case .anthropic:
            token = ProviderKeychainHelper.loadOAuthToken(instanceId: pendingInstanceId, as: ClaudeTokenStorage.self)?.accessToken
        case .gemini:
            token = ProviderKeychainHelper.loadOAuthToken(instanceId: pendingInstanceId, as: GeminiTokenStorage.self)?.accessToken
        case .openAI:
            token = ProviderKeychainHelper.loadOAuthToken(instanceId: pendingInstanceId, as: CodexTokenStorage.self)?.accessToken
        case .antigravity:
            token = ProviderKeychainHelper.loadOAuthToken(instanceId: pendingInstanceId, as: AntigravityTokenStorage.self)?.accessToken
        case .openRouter:
            // OpenRouter OAuth produces a permanent API key, not an OAuth token
            token = ProviderKeychainHelper.loadAPIKey(instanceId: pendingInstanceId)
        case .openAIResponses:
            token = nil // API key only, no OAuth
        case .xAI:
            token = ProviderKeychainHelper.loadOAuthToken(instanceId: pendingInstanceId, as: XAITokenStorage.self)?.accessToken
        case .kimiCode:
            token = ProviderKeychainHelper.loadOAuthToken(instanceId: pendingInstanceId, as: KimiTokenStorage.self)?.accessToken
        case .githubCopilot:
            // The GitHub token is the credential worth showing; the session
            // token is derived and rotates every ~25 minutes.
            token = ProviderKeychainHelper.loadOAuthToken(instanceId: pendingInstanceId, as: CopilotTokenStorage.self)?.githubToken
        case .unsupported:
            token = nil // free / unsupported — no token
        }
        guard let t = token, !t.isEmpty else { return nil }
        return ClaudeOAuthManager.maskToken(t)
    }

    private func goBack() {
        cancelBrowserAuthorization()
        if usesPresetForm || currentStep == .preset {
            let hasOptions = (selectedPreset?.endpoints.count ?? 0) > 1 || selectedPreset?.voiceTemplateID != nil
            clearPresetDraft(keepPicker: usesPresetForm && hasOptions)
            return
        }
        if selectedCredential != nil {
            // If we started OAuth but haven't saved, clean up the pending token
            if selectedCredential == .oauth && pendingOAuthDone {
                Self.deletePendingAuthorization(instanceId: pendingInstanceId, type: selectedType)
                pendingOAuthDone = false
                oauthMaskedToken = nil
                oauthAuthTime = nil
                pendingInstanceId = UUID().uuidString
            }
            selectedCredential = nil
            resetAPIKeyDraft()
        } else {
            selectedType = nil
            selectedCredential = nil
        }
    }

    private func cleanupAndDismiss() {
        cancelBrowserAuthorization()
        if pendingOAuthDone {
            Self.deletePendingAuthorization(instanceId: pendingInstanceId, type: selectedType)
        }
        presentationMode.wrappedValue.dismiss()
    }

    private static func deletePendingAuthorization(instanceId: String, type: ProviderType?) {
        ProviderKeychainHelper.deleteOAuthToken(instanceId: instanceId)
        ProviderKeychainHelper.deleteOAuthString(instanceId: instanceId, account: "oauth-email")
        ProviderKeychainHelper.deleteOAuthString(instanceId: instanceId, account: "oauth-gcp-project")
        ProviderKeychainHelper.deleteOAuthString(instanceId: instanceId, account: "oauth-base-url")
        ProviderKeychainHelper.deleteOAuthString(instanceId: instanceId, account: "manual-oauth-token")
        if type == .openRouter {
            ProviderKeychainHelper.deleteAPIKey(instanceId: instanceId)
        }
    }

    // MARK: - Helpers

    private var oauthSignInLabel: String {
        guard let type = selectedType else { return AppLocalized("Sign In") }
        switch type {
        case .anthropic: return AppLocalized("Sign in with Claude")
        case .gemini: return AppLocalized("Sign in with Google")
        case .openAI: return AppLocalized("Sign in with OpenAI")
        case .antigravity: return AppLocalized("Sign in with Google")
        case .openRouter: return AppLocalized("Sign in with OpenRouter")
        case .openAIResponses: return AppLocalized("Sign In") // Not reachable — API key only
        case .xAI: return AppLocalized("Sign in with xAI")
        case .kimiCode: return AppLocalized("Sign in with Kimi Code")
        case .githubCopilot: return AppLocalized("Sign in with GitHub")
        case .unsupported: return AppLocalized("Sign In")
        }
    }

    private var keyPlaceholder: String {
        if usesPresetForm { return AppLocalized("API Key") }
        guard let type = selectedType else { return "API Key" }
        switch type {
        case .anthropic: return "sk-ant-..."
        case .gemini: return "Gemini API Key..."
        case .openAI: return "sk-..."
        case .antigravity: return "API Key..."
        case .openRouter: return "sk-or-..."
        case .openAIResponses: return "sk-..."
        case .xAI: return "xai-..."
        case .kimiCode: return "" // OAuth only
        case .githubCopilot: return "" // OAuth only
        case .unsupported: return ""
        }
    }

    private func providerPickerLabel(_ type: ProviderType) -> String {
        switch type {
        case .anthropic: return AppLocalized("Anthropic / Compatible API")
        case .openAI:    return AppLocalized("OpenAI / Compatible API")
        case .gemini:    return type.displayName
        case .antigravity: return type.displayName
        case .openRouter: return "OpenRouter"
        case .openAIResponses: return "Responses API"
        case .xAI: return "xAI (Grok)"
        case .kimiCode: return "Kimi Code"
        case .githubCopilot: return "GitHub Copilot"
        case .unsupported: return AppLocalized("Unsupported")
        }
    }

    private func defaultLabel(for type: ProviderType) -> String {
        let existingCount = store.instances.filter { $0.providerType == type }.count
        if existingCount == 0 {
            return type.displayName
        }
        return "\(type.displayName) \(existingCount + 1)"
    }

    private func availableCredentials(for type: ProviderType) -> [ProviderCredential] {
        switch type {
        case .antigravity:
            return [.oauth]
        // [T-copilot-oauth-only] Copilot has no API-key form. There is no key a
        // user can obtain for `api.githubcopilot.com`: the only credential is a
        // short-lived session token minted from a GitHub OAuth token, which is
        // why `makeCopilotProvider` wires `oauthTokenProvider` unconditionally
        // and never reads `credentialType`, and why the model fetch is a single
        // `case (.githubCopilot, _)` OAuth branch.
        //
        // Falling into the `default` below offered an "Or configure manually"
        // Base URL + Bearer Token block that could never work — anything typed
        // there was ignored by the factory. Offering a credential the provider
        // cannot use is worse than offering none: it looks like the supported
        // path and fails with no explanation.
        case .githubCopilot:
            return [.oauth]
        case .openAIResponses, .gemini:
            return [.apiKey]
        default:
            return [.apiKey, .oauth]
        }
    }

    private func credentialDescription(type: ProviderType, credential: ProviderCredential) -> String {
        switch (type, credential) {
        case (.openAI, .apiKey):
            return AppLocalized("Supports OpenAI official API and third-party services like OpenRouter, MiniMax, etc.")
        case (.openAIResponses, .apiKey):
            return AppLocalized("Use an API key for a Responses API endpoint")
        case (_, .apiKey):
            return AppLocalized("Use an API key from your \(type.displayName) account")
        case (.anthropic, .oauth):
            return AppLocalized("Sign in with your Claude account")
        case (.gemini, .oauth):
            return AppLocalized("Sign in with Google for Cloud Code Assist")
        case (.openAI, .oauth):
            return AppLocalized("Sign in with OpenAI Codex")
        case (.antigravity, .oauth):
            return AppLocalized("Sign in with Google for Antigravity Cloud Code")
        case (.openRouter, .oauth):
            return AppLocalized("Sign in with your OpenRouter account")
        case (.openAIResponses, .oauth):
            return "" // Not reachable — API key only
        case (.xAI, .oauth):
            return AppLocalized("Sign in with your SuperGrok / X Premium+ subscription. xAI may restrict API access on some plans — if you hit HTTP 403, switch to an API key.")
        case (.kimiCode, .oauth):
            return AppLocalized("Sign in with your Kimi Code / Coding Plan subscription.")
        case (.kimiCode, .apiKey):
            return AppLocalized("Use a Kimi Coding API key.")
        case (.githubCopilot, _):
            // [T-copilot-provider] The risk warning belongs where the user
            // decides, not only inside the sign-in sheet.
            return AppLocalized("Unofficial integration. Using it may get your GitHub Copilot account restricted — use at your own risk.")
        case (.unsupported, _):
            return AppLocalized("This provider isn't supported in this app version.")
        }
    }

    @ViewBuilder
    private func providerIcon(_ type: ProviderType) -> some View {
        switch type {
        case .anthropic:
            Image(systemName: CompatSymbol.resolve("sparkles"))
                .foregroundColor(.purple)
        case .gemini:
            Image(systemName: CompatSymbol.resolve("diamond"))
                .foregroundColor(.blue)
        case .openAI:
            Image(systemName: CompatSymbol.resolve("circle.hexagongrid"))
                .foregroundColor(.green)
        case .antigravity:
            Image(systemName: CompatSymbol.resolve("ant"))
                .foregroundColor(.orange)
        case .openRouter:
            Image(systemName: CompatSymbol.resolve("arrow.triangle.branch"))
                .foregroundColor(Color.compatCyan)
        case .openAIResponses:
            Image(systemName: CompatSymbol.resolve("arrow.trianglehead.2.counterclockwise"))
                .foregroundColor(Color.compatMint)
        case .xAI:
            Image(systemName: CompatSymbol.resolve("x.circle"))
                .foregroundColor(.gray)
        case .kimiCode:
            Image(systemName: CompatSymbol.resolve("moon.stars"))
                .foregroundColor(Color(UIColor.systemIndigo))
        case .githubCopilot:
            Image(systemName: CompatSymbol.resolve("chevron.left.forwardslash.chevron.right"))
                .foregroundColor(.primary)
        case .unsupported:
            Image(systemName: CompatSymbol.resolve("questionmark.circle"))
                .foregroundColor(.gray)
        }
    }

    private func providerColor(_ type: ProviderType) -> Color {
        switch type {
        case .anthropic: return .purple
        case .gemini: return .blue
        case .openAI: return .green
        case .antigravity: return .orange
        case .openRouter: return Color.compatCyan
        case .openAIResponses: return Color.compatMint
        case .xAI: return .gray
        case .kimiCode: return Color(UIColor.systemIndigo)
        case .githubCopilot: return .primary
        case .unsupported: return .gray
        }
    }
}
