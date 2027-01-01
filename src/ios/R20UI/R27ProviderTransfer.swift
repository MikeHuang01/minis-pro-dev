import SwiftUI
import UniformTypeIdentifiers

/// A configuration template is not a login transfer. Use an allowlist rather
/// than serializing an authorized instance and trying to scrub credentials.
enum R27ProviderTemplate {
    struct Preview: Sendable {
        let provider: ProviderType
        let modelCount: Int
        fileprivate let json: String
    }

    static func validate(_ data: Data) throws -> String {
        try preview(data).json
    }

    static func preview(_ data: Data) throws -> Preview {
        guard data.count <= R25Transfer.maximumFileBytes,
              let object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let raw = object["providerType"] as? String,
              let type = ProviderType(rawValue: raw), type != .unsupported,
              let name = object["label"] as? String, !name.isEmpty, name.utf8.count <= 256,
              let models = object["models"] as? [[String: Any]], models.count <= 2048,
              models.allSatisfy({ ($0["modelId"] as? String)?.isEmpty == false }),
              let json = String(data: data, encoding: .utf8) else { throw R25Transfer.Failure.invalidDocument }
        return Preview(provider: type, modelCount: models.count, json: json)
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
                    R27AccountImport()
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

/// Dedicated account-add and file-import flow. Importing never signs in or validates credentials.
@MainActor struct R27AccountImport: View {
    static let fileHelp = R20UIStrings.text(
        "支持导入 Minis 服务商配置及兼容的 WorkBuddy 账号凭据导出文件。导入前可预览，已有账号不会被自动覆盖。",
        "Import Minis provider settings and compatible WorkBuddy account credential exports. Preview before import; existing accounts are never automatically replaced.")

    private let region: R25Region?
    @ObservedObject private var store = ProviderConfigStore.shared
    @State private var selectingFile = false
    @State private var isReading = false
    @State private var providerPreview: R27ProviderTemplate.Preview?
    @State private var accountImport: R25Transfer.NewImport?
    @State private var selection: Set<String> = []
    @State private var statusMessage: String?
    @State private var isSaving = false

    init(region: R25Region? = nil) { self.region = region }

    private var visibleAccounts: [R25Transfer.Preview] { accountImport?.preview.accounts ?? [] }
    private var selectableIDs: Set<String> { Set(visibleAccounts.filter { !$0.replacesExisting }.map(\.id)) }

    var body: some View {
        Form {
            if let statusMessage { Section { Text(statusMessage).font(.footnote) } }
            if let region, accountImport == nil, providerPreview == nil {
                R29BuddyLoginRow(region: region) { _ in
                    statusMessage = R20UIStrings.text("已添加到当前区域。请在账号池中勾选要用于新会话的账号。", "Added to this region. Select the account in the pool to use it for new chats.")
                }.disabled(isReading || isSaving)
            }
            Section {
                Button { selectingFile = true } label: {
                    Label(R20UIStrings.text("选择本人导出的 JSON 文件", "Choose Your Exported JSON File"),
                          systemImage: CompatSymbol.resolve("square.and.arrow.down"))
                }
                .disabled(isReading || isSaving)
                if isReading { ProgressView() }
            } footer: { Text(Self.fileHelp) }

            if let providerPreview {
                Section {
                    LabeledContent(R20UIStrings.text("配置类型", "Provider Type"), value: providerPreview.provider.displayName)
                    LabeledContent(R20UIStrings.text("模型设置", "Model Settings"), value: String(providerPreview.modelCount))
                    Text(R20UIStrings.text("配置文件可能含有本人授权和自定义地址。确认导入会将其保存到此设备；请只导入可信的本人文件。", "A configuration may contain your authorization and a custom endpoint. Confirming saves it on this device; only import your own trusted file."))
                        .font(.footnote).foregroundStyle(.secondary)
                    Button(R20UIStrings.text("确认导入服务商配置", "Confirm Provider Import")) {
                        guard !isSaving, store.importInstanceJSON(providerPreview.json) != nil else {
                            statusMessage = R20UIStrings.text("无法导入此配置。", "Could not import this configuration.")
                            return
                        }
                        statusMessage = R20UIStrings.text("服务商已添加。请检查地址与授权。", "Provider added. Review its endpoint and authorization.")
                        self.providerPreview = nil
                        accountImport = nil
                        selection = []
                    }.disabled(isSaving)
                } header: { Text(R20UIStrings.text("检查服务商配置", "Review Provider Configuration")) }
            }

            if let accountImport {
                Section {
                    LabeledContent(R20UIStrings.text("文件内重复", "Duplicates in File"), value: String(accountImport.preview.duplicates))
                    LabeledContent(R20UIStrings.text("不支持的记录", "Unsupported Records"), value: String(accountImport.preview.skipped))
                    if let region {
                        LabeledContent(R20UIStrings.text("导入分区", "Import Region"), value: R26SubscriptionRegionLink.title(for: region))
                    }
                    if accountImport.preview.accounts.isEmpty {
                        Text(R20UIStrings.text("没有匹配的账号。请核对文件和分区。", "No matching accounts. Check the file and region."))
                            .foregroundStyle(.secondary)
                    }
                    if region == nil && !selectableIDs.isEmpty {
                        Button(selection == selectableIDs ? R20UIStrings.text("取消全选", "Deselect All") : R20UIStrings.text("全选可导入账号", "Select All Importable")) {
                            selection = selection == selectableIDs ? [] : selectableIDs
                        }.disabled(isSaving)
                    }
                } footer: {
                    Text(region == nil
                         ? R20UIStrings.text("预览只显示脱敏标识，不显示凭据。已存在的账号会跳过且不覆盖。导入不会登录或验证凭据。", "The preview shows only redacted identifiers, not credentials. Existing accounts are skipped, never replaced. Import does not sign in or verify credentials.")
                         : R20UIStrings.text("预览只显示脱敏标识，请选择一个本人授权账号。已存在的账号会跳过且不覆盖；不会登录或验证凭据。", "The preview shows only redacted identifiers. Select one account you are authorized to use. Existing accounts are skipped; no sign-in or credential verification occurs."))
                }

                ForEach(R25Region.allCases, id: \.self) { group in
                    let rows = visibleAccounts.filter { $0.region == group }
                    if !rows.isEmpty {
                        let available = Set(rows.filter { !$0.replacesExisting }.map { $0.id })
                        Section(R26SubscriptionRegionLink.title(for: group)) {
                            if region == nil && !available.isEmpty {
                                let all = available.isSubset(of: selection)
                                Button(all ? R20UIStrings.text("取消全选本区", "Deselect Region") : R20UIStrings.text("全选本区", "Select Region")) {
                                    if all { selection.subtract(available) } else { selection.formUnion(available) }
                                }.disabled(isSaving)
                            }
                            ForEach(rows) { row in
                                Toggle(isOn: Binding(
                                    get: { selection.contains(row.id) },
                                    set: { selected in
                                        guard !row.replacesExisting && !isSaving else { return }
                                        if region != nil { selection = selected ? [row.id] : [] }
                                        else if selected { selection.insert(row.id) }
                                        else { selection.remove(row.id) }
                                    }
                                )) {
                                    VStack(alignment: .leading, spacing: 3) {
                                        Text(verbatim: row.label)
                                        Text(row.replacesExisting ? R20UIStrings.text("已存在 · 跳过", "Already on This Device · Skipped") : R20UIStrings.text("迁移授权 · 不会自动续期", "Migrated authorization · Does not auto-renew"))
                                            .font(.caption).foregroundStyle(.secondary)
                                    }
                                }.disabled(row.replacesExisting || isSaving)
                            }
                        }
                    }
                }

                if !selectableIDs.isEmpty {
                    Section {
                        Button(R20UIStrings.text("确认导入所选账号", "Confirm Import of Selected Accounts"), action: commitAccounts)
                            .disabled(selection.isEmpty || isSaving)
                    } footer: {
                        Text(R20UIStrings.text("仅将你明确选择的本人授权记录写入本机钥匙串；不会联网、登录或导入 API Key。", "Only the authorization records you explicitly select are written to this device’s Keychain. No network request, sign-in, or API-key import occurs."))
                    }
                }
            }
        }
        .navigationTitle(region == nil ? R20UIStrings.text("从文件导入", "Import from File") : R20UIStrings.text("添加账号", "Add Account"))
        .navigationBarTitleDisplayMode(.inline)
        .fileImporter(isPresented: $selectingFile, allowedContentTypes: [.json], allowsMultipleSelection: false) { result in readFile(result) }
    }

    private func readFile(_ result: Result<[URL], Error>) {
        guard !isReading, !isSaving else { return }
        guard case .success(let urls) = result, let url = urls.first else {
            if case .failure = result { statusMessage = R20UIStrings.text("无法打开所选文件。没有更改账号。", "Could not open the selected file. No accounts were changed.") }
            return
        }
        isReading = true
        statusMessage = nil
        providerPreview = nil
        accountImport = nil
        selection = []
        Task {
            defer { isReading = false }
            do {
                let bytes = try await Task.detached(priority: .userInitiated) { try R25AccountsImportFile.readData(url) }.value
                let provider = try? await Task.detached(priority: .userInitiated) { try R27ProviderTemplate.preview(bytes) }.value
                if let provider {
                    guard region == nil else {
                        statusMessage = R20UIStrings.text("此处仅支持 WorkBuddy 账号迁移文件，不能导入服务商配置。", "This flow accepts WorkBuddy account transfers only, not provider configurations.")
                        return
                    }
                    providerPreview = provider
                    return
                }
                let existing = try await R25Vault.shared.accounts()
                let prepared = try await Task.detached(priority: .userInitiated) { try R25Transfer.prepareNewImport(bytes, existing: existing, region: region) }.value
                accountImport = prepared

            } catch R25Transfer.Failure.fileTooLarge {
                statusMessage = R20UIStrings.text("账号文件超过 4 MiB。", "The account file exceeds 4 MiB.")
            } catch is R25Vault.Failure {
                statusMessage = R20UIStrings.text("无法读取本机账号。没有导入任何内容。", "Could not read local accounts. Nothing was imported.")
            } catch {
                statusMessage = R20UIStrings.text("无法识别此文件。没有更改任何账号。", "This file was not recognized. No accounts were changed.")
            }
        }
    }

    private func commitAccounts() {
        guard let accountImport, !selection.isEmpty, !isSaving else { return }
        let selected = accountImport.selected(selection)
        guard !selected.isEmpty, region == nil || selected.allSatisfy({ $0.region == region }) else { return }
        isSaving = true
        Task {
            defer { isSaving = false }
            do {
                let count = try await R25Vault.shared.insertNew(selected)
                statusMessage = count == 0 ? R20UIStrings.text("所选账号已存在，未覆盖任何账号。", "The selected accounts already exist. None were replaced.") : R20UIStrings.text("已添加账号：", "Accounts added: ") + String(count)
                self.accountImport = nil
                selection = []
            } catch {
                statusMessage = R20UIStrings.text("无法保存导入内容。已有账号未更改，请重试。", "Could not save the import. Existing accounts were not changed. Try again.")
            }
        }
    }
}
