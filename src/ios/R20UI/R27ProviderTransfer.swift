import SwiftUI
import UniformTypeIdentifiers

/// A configuration template is not a login transfer. Use an allowlist rather
/// than serializing an authorized instance and trying to scrub credentials.
enum R27ProviderTemplate {
    static func validate(_ data: Data) throws -> String {
        guard data.count <= R25Transfer.maximumFileBytes,
              let object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let raw = object["providerType"] as? String,
              let type = ProviderType(rawValue: raw), type != .unsupported,
              let name = object["label"] as? String, !name.isEmpty, name.utf8.count <= 256,
              let models = object["models"] as? [[String: Any]], models.count <= 2048,
              models.allSatisfy({ ($0["modelId"] as? String)?.isEmpty == false }),
              let json = String(data: data, encoding: .utf8) else { throw R25Transfer.Failure.invalidDocument }
        return json
    }

    static func export(_ instance: ProviderInstance, entries: [ModelEntry]) throws -> Data {
        let models = entries.map { entry -> [String: Any] in
            var row: [String: Any] = ["modelId": entry.baseModel.id, "displayName": entry.model.displayName,
                                      "isHidden": entry.isHidden, "isCustom": entry.isCustom]
            row["contextWindow"] = entry.model.contextWindow
            row["maxOutputTokens"] = entry.model.maxOutputTokens
            row["supportsReasoning"] = entry.model.supportsReasoning
            row["modalityOverride"] = entry.model.modalityOverride?.rawValue
            return row
        }
        let obj: [String: Any] = ["providerType": instance.providerType.rawValue, "label": instance.label,
                                  "credentialType": instance.credentialType.rawValue, "models": models]
        let data = try JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted, .sortedKeys])
        _ = try validate(data)
        return data
    }
}

@MainActor struct R27ProviderTransfer: View {
    enum Mode: String, Identifiable {
        case importFile, exportFile
        var id: Self { self }
    }
    let mode: Mode
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var store = ProviderConfigStore.shared
    @State private var saving = false
    @State private var notice: String?
    @State private var document: R25AccountsExportDocument?

    var body: some View {
        CompatNavigationStack {
            Group {
                if mode == .importFile {
                    R25AccountsView(start: "import")
                } else {
                    exportList
                }
            }
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button(AppLocalized("Done")) { dismiss() } } }
        }
    }

    private var exportList: some View {
        Form {
            if let notice { Text(notice).font(.footnote) }
            Section {
                ForEach(R25Region.allCases, id: \.self) { region in
                    NavigationLink { R25AccountsView(region: region, start: "export") } label: {
                        Text(R26SubscriptionRegionLink.title(for: region))
                    }
                }
            } header: { Text(R20UIStrings.text("号池", "Account pools")) }
            let available = store.instances.filter {
                $0.providerType != .unsupported && R26Pool.region($0.id) == nil && R25Buddy.accountID($0.id) == nil
            }
            Section {
                if available.isEmpty {
                    Text(R20UIStrings.text("没有可导出的普通服务商。WorkBuddy 请从导出菜单选区。", "No providers to export. For WorkBuddy, select a region in Export."))
                }
                ForEach(available) { instance in
                    Button(instance.label) {
                        do {
                            let data = try R27ProviderTemplate.export(instance, entries: store.entries(for: instance.id))
                            document = R25AccountsExportDocument(data: data)
                            saving = true
                        } catch { notice = R20UIStrings.text("无法导出此配置。", "Unable to export configuration.") }
                    }
                }
            } header: { Text(R20UIStrings.text("选择服务商", "Choose a provider")) } footer: {
                Text(R20UIStrings.text("导出名称、类型和模型设置，不含密钥、登录授权、请求头或地址。导入后请重新配置地址并授权。", "Exports names, types and model settings only. Re-enter the endpoint and sign in after import."))
            }
        }
        .navigationTitle(R20UIStrings.text("导出", "Export"))
        .navigationBarTitleDisplayMode(.inline)
        .fileExporter(isPresented: $saving, document: document, contentType: .json, defaultFilename: "Minis-provider") { result in
            document = nil
            if case .failure = result { notice = R20UIStrings.text("文件未保存。", "File not saved.") }
        }
    }
}
