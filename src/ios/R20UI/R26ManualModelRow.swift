import SwiftUI

@MainActor struct R26ManualModelRow: View {
    let region: R25Region
    let accounts: [R25Account]
    @State private var selectedID = ""
    @State private var input = ""
    @State private var status: String?

    private var modelID: String { input.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var valid: Bool {
        let value = modelID
        guard !value.isEmpty, value.utf8.count <= 256, !value.contains("://"),
              !value.unicodeScalars.contains(where: { CharacterSet.whitespacesAndNewlines.contains($0) ||
                  CharacterSet.controlCharacters.contains($0) || $0.properties.generalCategory == .format }) else { return false }
        return !accounts.contains { account in
            value == account.uid || value == account.transferUIN ||
            [account.accessToken, account.refreshToken].compactMap { $0 }.contains { value.contains($0) }
        }
    }

    var body: some View {
        DisclosureGroup {
            Picker(R20UIStrings.text("使用账号", "Account"), selection: $selectedID) {
                Text(R20UIStrings.text("请选择", "Choose")).tag("")
                ForEach(accounts.filter { R26Pool.members(region).contains($0.id) }) { account in
                    Text(verbatim: R25AccountsView.accountLabel(account)).tag(account.id)
                }
            }
            TextField(AppLocalized("Model ID"), text: $input)
                .textInputAutocapitalization(.never).autocorrectionDisabled()
            Text(R20UIStrings.text("只列出已加入账号池的账号。请填写服务商提供的模型 ID，不要输入密钥。添加不代表测试通过。", "Choose a pool member and enter a model ID, never a key. This does not test the model."))
                .font(.footnote).foregroundStyle(.secondary)
            Button(R20UIStrings.text("添加并启用", "Add and enable")) {
                guard valid, R26Pool.members(region).contains(selectedID),
                      accounts.contains(where: { $0.id == selectedID && R26Pool.isLocallyUsable($0, region: region) }),
                      R26Pool.addManualModel(modelID, accountID: selectedID) else {
                    status = R20UIStrings.text("请检查账号和模型 ID。", "Check the account and model ID.")
                    return
                }
                let model = LLMModel(id: modelID, displayName: modelID, provider: "OpenAI", modalityOverride: .textOnly)
                guard let saved = ProviderConfigStore.shared.setRegionalModel(model, region: region, enabled: true), !saved.isHidden else {
                    status = R20UIStrings.text("模型未能保存。", "The model could not be saved.")
                    return
                }
                input = ""
                status = R20UIStrings.text("已启用，尚未验证。可在模型详情中快速测试。", "Enabled but unverified. Run a quick test in model details.")
            }.disabled(!valid || selectedID.isEmpty)
            if let status { Text(status).font(.footnote).foregroundStyle(.secondary) }
        } label: {
            Text(R20UIStrings.text("添加自定义模型", "Add Custom Model")).foregroundColor(.accentColor)
        }
    }
}
