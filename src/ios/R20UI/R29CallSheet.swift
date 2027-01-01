import SwiftUI

/// Never infer the audio endpoint from a chat relay. Starting a call is explicit.
@MainActor struct R29CallSheet: View {
    @ObservedObject var vm: AIChatViewModel
    let owner: SessionHandle
    @Environment(\.dismiss) private var dismiss
    @State private var session: R29LiveVoiceSession?
    @State private var model = "gpt-realtime"
    @ObservedObject private var store = ProviderConfigStore.shared

    private var providers: [ProviderInstance] {
        store.instances.filter {
            $0.isEnabled && $0.providerType == .openAI && $0.credentialType == .apiKey &&
            !$0.azureMode && $0.effectiveCustomBaseURL == nil && $0.hasAnyCredential
        }
    }
    private var allowed: Bool { vm.r20SessionHandle == owner && !vm.r20WillUsePrivateStorage && !vm.isHelper && vm.remoteDeviceId == nil }
    private func t(_ zh: String, _ en: String) -> String { R20UIStrings.text(zh, en) }

    var body: some View {
        CompatNavigationStack {
            Group {
                if !allowed {
                    Text(t("会话已切换", "Conversation changed"))
                } else if let session {
                    R29LiveVoicePanel(session: session) { text in
                        guard allowed, !text.isEmpty, vm.editingMessageIndex == nil else { return }
                        vm.inputText += (vm.inputText.isEmpty ? "" : "\n") + text
                        dismiss()
                    }
                } else {
                    Form {
                        Section {
                            Picker(t("实时通话模型", "Voice call model"), selection: $model) {
                                Text("GPT Realtime").tag("gpt-realtime")
                                Text("GPT Realtime Mini").tag("gpt-realtime-mini")
                            }
                        }
                        Section {
                            if providers.isEmpty {
                                Text(t("请先在 AI 服务商中添加使用 API 密钥的官方 OpenAI 服务商。", "Add an official OpenAI provider with an API key first."))
                            }
                            ForEach(providers, id: \.id) { item in
                                Button {
                                    guard allowed, session == nil else { return }
                                    session = R29LiveVoiceSession(instanceID: item.id, model: model)
                                } label: { Label(item.label, systemImage: "phone.fill") }
                            }
                        } header: { Text(t("选择服务商并开始通话", "Select a provider to call")) } footer: {
                            Text(t("通话音频会发送至 OpenAI 并按用量计费。不会上传已有聊天记录；交回的文字会先放入输入框，确认后再发送。", "Audio is sent to OpenAI and billed by usage. Existing chat history is not sent. Review the transferred text in the composer before sending."))
                        }
                    }
                }
            }
            .navigationTitle(t("实时通话", "Voice call"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(t("关闭", "Close")) { session?.stop(); dismiss() }
                }
            }
        }
        .onDisappear { session?.stop() }
        .onChange(of: allowed) { if !$0 { session?.stop(); dismiss() } }
    }
}
