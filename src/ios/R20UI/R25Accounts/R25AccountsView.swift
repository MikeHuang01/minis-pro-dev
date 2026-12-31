import Foundation
import SwiftUI
import UniformTypeIdentifiers

@MainActor
struct R25AccountsView: View {
    @State private var accounts: [R25Account] = []
    private let region: R25Region
    private let start: String
    @State private var segment = 0
    @State private var modelQuery = ""
    @State private var detailEntry: ModelEntry?
    @State private var editingAlias: R25Account?
    @State private var aliasDraft = ""
    @State private var showingAliasEditor = false
    @State private var members: Set<String> = []
    @State private var policy: R26Pool.Policy = .roundRobin
    @State private var preferred: String?
    @ObservedObject private var store = ProviderConfigStore.shared
    @State private var confirmingBatch = false
    @State private var batchRunning = false
    @State private var directoryTask: Task<Void, Never>?
    @State private var balanceTask: Task<Void, Never>?
    @AppStorage("r26.workbuddy.autoMetadata") private var autoMetadata = false
    @State private var catalogErrors: [String: String] = [:]
    @State private var balanceErrors: [String: String] = [:]
    @State private var attemptedAutoRefresh: [String: TimeInterval] = [:]
    @State private var testResults: [String: TestResult] = [:]
    private struct TestResult {
        let date = Date()
        let passed: Bool
        let message: String
    }
    @State private var editingKey: R25Account?
    @State private var replacementKey = ""
    @State private var showingKeyEditor = false
    @State private var updatingFromFile: R25Account?
    @State private var replacementAccount: R25Account?
    @State private var confirmingUpdate = false
    @State private var testTask: Task<Void, Never>?

    init(region: R25Region = .cn, start: String = "accounts") {
        self.region = region
        self.start = start
    }

    private var regionalAccounts: [R25Account] { accounts.filter { $0.region == region } }
    @State private var newUID = ""
    @State private var newLabel = ""
    @State private var newKey = ""
    @State private var pendingDelete: R25Account?
    @State private var confirmingDelete = false
    @State private var writingAccounts = false
    @State private var status: String?

    @State private var catalogs: [String: [LLMModel]] = [:]
    @State private var balances: [String: String] = [:]

    private struct Cached<Value> {
        let value: Value
        private let expires = ProcessInfo.processInfo.systemUptime + 15 * 60
        var fresh: Value? { ProcessInfo.processInfo.systemUptime < expires ? value : nil }
    }
    // Process-local metadata only. Neither cache contains an account or its credentials.
    private static var catalogCache: [String: Cached<[LLMModel]>] = [:]
    private static var balanceCache: [String: Cached<String>] = [:]
    private static func pruneCaches() {
        catalogCache = catalogCache.filter { $0.value.fresh != nil }
        balanceCache = balanceCache.filter { $0.value.fresh != nil }
    }
    @State private var busyAccounts: Set<String> = []

    @State private var choosingImport = false
    @State private var readingImport = false
    @State private var showImportPreview = false
    @State private var imported: [R25Account] = []
    @State private var importPreview: R25Transfer.ImportPreview?
    @State private var importSelection: Set<String> = []
    @State private var importError: String?

    @State private var confirmingExport = false
    @State private var exporting = false
    @State private var exportSelection: Set<String> = []
    @State private var exportDocument: R25AccountsExportDocument?
    @State private var exportError: String?

    private var exportable: [R25Account] {
        regionalAccounts.filter { account in
            !account.isAPIKey && account.transferDomain.flatMap(R25Transfer.region(ofDomain:)) == account.region
        }
    }

    var body: some View {
        Form {
            if let status { Section { Text(status).font(.footnote) } }
            switch start {
            case "add": addKeySection
            case "import": importPage
            case "export": exportPage
            default:
                Picker(t("配置", "Configuration"), selection: $segment) {
                    Text(t("账号", "Accounts")).tag(0)
                    Text(t("模型", "Models")).tag(1)
                    Text(t("配置", "Settings")).tag(2)
                }.pickerStyle(.segmented)
                switch segment {
                case 1: modelPage
                case 2: poolSection
                default: accountPage
                }
            }
        }
        .navigationTitle(pageTitle)
        .navigationBarTitleDisplayMode(.inline)
        .task { await reload() } // Local Keychain only.
        .fileImporter(isPresented: $choosingImport, allowedContentTypes: [.json], allowsMultipleSelection: false) { result in
            acceptImport(result)
        }
        .sheet(isPresented: $showImportPreview, onDismiss: clearImport) { importSheet }
        .alert(t("导出明文凭据？", "Export plaintext credentials?"), isPresented: $confirmingExport) {
            Button(t("取消", "Cancel"), role: .cancel) {}
            Button(t("继续保存", "Continue to Save"), role: .destructive, action: prepareExport)
        } message: { Text(t("文件未加密，仅包含所选迁移账号。请妥善保管。", "The file is unencrypted and includes only the selected migration accounts. Keep it private.")) }
        .confirmationDialog(t("批量测试账号？", "Test accounts in this region?"), isPresented: $confirmingBatch, titleVisibility: .visible) {
            Button(t("测试全部账号", "Test all accounts"), action: testBatch)
            Button(t("取消", "Cancel"), role: .cancel) {}
        } message: { Text(t("将逐个向此区账号发送一条短测试提示，可能消耗额度。", "This sends one short test prompt per account, in sequence. It may use credits.")) }
        .alert(t("更新 API Key", "Update API key"), isPresented: $showingKeyEditor) {
            SecureField(t("新 API Key", "New API key"), text: $replacementKey)
            Button(t("保存", "Save"), action: updateKey)
            Button(t("取消", "Cancel"), role: .cancel) { editingKey = nil; replacementKey = "" }
        }
        .alert(t("替换此账号的本机授权？", "Replace local authorization for this account?"), isPresented: $confirmingUpdate) {
            Button(t("取消", "Cancel"), role: .cancel) { replacementAccount = nil }
            Button(t("更新授权", "Update Authorization"), action: replaceFromFile)
        } message: { Text(t("仅替换文件中匹配此分区和账号的授权，不会导入其他账号。", "Only authorization matching this region and account is replaced. Other accounts are not imported.")) }
        .alert(t("编辑本机别名", "Edit Local Alias"), isPresented: $showingAliasEditor) {
            TextField(t("别名", "Alias"), text: $aliasDraft)
            Button(t("保存", "Save"), action: saveAlias)
            Button(t("取消", "Cancel"), role: .cancel) { editingAlias = nil; aliasDraft = "" }
        } message: { Text(t("不要输入手机号、邮箱或凭据。", "Do not enter a phone number, email, or credentials.")) }
        .sheet(item: $detailEntry) { ModelEntryDetailSheet(entry: $0) }
        .onDisappear { testTask?.cancel(); balanceTask?.cancel(); directoryTask?.cancel() }
        .fileExporter(isPresented: $exporting, document: exportDocument, contentType: .json, defaultFilename: "workbuddy-accounts") { result in
            switch result {
            case .success: status = t("已导出明文账号文件。请妥善保管。", "Plaintext account export completed. Keep the file secure.")
            case .failure: status = t("无法保存导出文件。", "The export file could not be saved.")
            }
            exportDocument = nil
        }
        .onChange(of: exporting) { isPresented in if !isPresented { exportDocument = nil } }
        .alert(t("从本机删除此账号？", "Delete this account from this device?"), isPresented: $confirmingDelete, presenting: pendingDelete) { account in
            Button(t("删除账号", "Delete account"), role: .destructive) { deleteAccount(account) }
            Button(t("取消", "Cancel"), role: .cancel) { pendingDelete = nil }
        } message: { _ in
            Text(t("已有模型绑定将保留，但无法继续使用此账号。", "Existing model bindings are kept, but can no longer use this account."))
        }
    }

    private var addKeySection: some View {
        Section {
            LabeledContent(t("分区", "Region"), value: regionTitle(region))
            if let portal = URL(string: region == .cn ? "https://www.workbuddy.cn/profile/keys" : "https://www.workbuddy.ai/profile/keys") {
                Link(destination: portal) {
                    Label(R20UIStrings.text("前往官网管理 API Key", "Manage API keys on the official site"), systemImage: "safari")
                }
            }
            TextField(t("本机账号 ID", "Local account ID"), text: $newUID)
                .textInputAutocapitalization(.never).autocorrectionDisabled()
            TextField(t("本机别名（选填）", "Display label (optional)"), text: $newLabel)
            SecureField(t("API Key", "API key"), text: $newKey)
                .textInputAutocapitalization(.never).autocorrectionDisabled()
            Button(t("添加账号", "Add account"), action: addAccount)
                .disabled(writingAccounts || !R25Account.validUID(R25Account.normalizedUID(newUID)) || !R25Account.validToken(trimmed(newKey)))
        } header: {
            Text(t("添加 API Key", "Add API key"))
        } footer: {
            Text(t("请使用不含秘密的本机账号 ID。API Key 仅保存在本机，不会导出；保存不会联网。", "Choose a local account ID, not a secret. Keys stay on this device and are never exported. Saving does not contact the service."))
        }
    }

    private var pageTitle: String {
        let title: String
        switch start {
        case "add": title = t("添加账号", "Add Account")
        case "import": title = t("导入账号", "Import Accounts")
        case "export": title = t("导出账号", "Export Accounts")
        default: title = t("账号与模型", "Accounts & Models")
        }
        return start == "import" ? title : regionTitle(region) + " · " + title
    }

    private var importPage: some View {
        Section {
            Button { choosingImport = true } label: {
                Label(t("选择迁移 JSON", "Choose Migration JSON"), systemImage: "square.and.arrow.down")
            }.disabled(readingImport || writingAccounts)
            if readingImport { ProgressView() }
        } footer: {
            Text(t("导入的登录授权可能与其他设备共用。为避免影响其他设备，本机不会自动续期。到期后请在账号详情更新授权。可分区或全选，不覆盖已有账号。", "Imported sign-ins may be shared with another device. They will not renew automatically. Update authorization in account details when needed. Existing accounts are preserved."))
        }
    }

    @ViewBuilder private var accountPage: some View {
        if regionalAccounts.isEmpty {
            Section {
                NavigationLink { R25AccountsView(region: region, start: "add") } label: {
                    Label(t("添加账号", "Add Account"), systemImage: "plus")
                }
                NavigationLink { R25AccountsView(region: region, start: "import") } label: {
                    Label(t("导入账号", "Import Accounts"), systemImage: "square.and.arrow.down")
                }
            }
        } else {
            let ids = Set(regionalAccounts.map(\.id))
            Section {
                HStack {
                    Text(t("账号池 · ", "Pool · ") + String(ids.intersection(members).count) + " / " + String(ids.count))
                    Spacer()
                    Button(ids.isSubset(of: members) ? t("取消全选", "Deselect all") : t("全选", "Select all")) {
                        members = ids.isSubset(of: members) ? [] : ids
                        R26Pool.setMembers(members, region: region)
                        preferred = R26Pool.preferred(region)
                    }.buttonStyle(.borderless).disabled(writingAccounts)
                }
            } footer: {
                Text(t("勾选可用于新会话的账号。测试会发送短消息，可能消耗积分。", "Select accounts for new conversations. Tests send a short message and may cost credits."))
            }
            ForEach(regionalAccounts) { accountSection($0) }
            accountActions
        }
    }

    private var poolSection: some View {
        Section {
            Picker(t("分配方式", "Assignment"), selection: $policy) {
                Text(t("轮换", "Round Robin")).tag(R26Pool.Policy.roundRobin)
                Text(t("智能", "Smart")).tag(R26Pool.Policy.smart)
                Text(t("手选", "Manual")).tag(R26Pool.Policy.manual)
            }.onChange(of: policy) { R26Pool.setPolicy($0, region: region) }
            if policy == .manual {
                Picker(t("手选账号", "Manual Account"), selection: $preferred) {
                    Text(t("未选择", "Not selected")).tag(nil as String?)
                    ForEach(regionalAccounts.filter { members.contains($0.id) }) { account in
                        Text(safeLabel(account)).tag(Optional(account.id))
                    }
                }.onChange(of: preferred) { R26Pool.setPreferred($0, region: region) }
            }
            Toggle(t("按需自动刷新余额和目录", "Automatically Refresh Balance & Catalog On Demand"), isOn: $autoMetadata)
        } header: { Text(t("账号池", "Account Pool")) }
        footer: { Text(t("只有明确加入的账号才会用于新会话。开启自动刷新后，仅在查看账号时读取过期目录和余额。", "Only accounts you explicitly include can be used for new conversations. With auto-refresh on, stale metadata refreshes only when viewing accounts.")) }
    }

    private var accountActions: some View {
        Section {
            if regionalAccounts.contains(where: { !$0.isAPIKey }) {
                Button(t("刷新此区所有余额", "Refresh All Balances in This Region"), action: refreshAllBalances)
                    .disabled(balanceTask != nil || testTask != nil || !busyAccounts.isEmpty || writingAccounts)
            }
            Button(t("批量测试", "Batch Test")) { confirmingBatch = true }
                .disabled(testTask != nil || balanceTask != nil || !busyAccounts.isEmpty || writingAccounts)
            if batchRunning || balanceTask != nil { ProgressView() }
        }
    }

    private func accountSummary(_ account: R25Account, disabled: Bool) -> some View {
        let id = account.id
        let result = testResults[id]
        let expired = account.expiresAt.map { $0 <= Date() } ?? false
        let label = expired ? t("已过期", "Expired") : (result?.message ?? t("未测试", "Not tested"))
        let color: Color = expired ? .red : (result.map { $0.passed ? Color.green : Color.orange } ?? .secondary)
        return VStack(alignment: .leading, spacing: 6) {
            HStack {
                Button {
                    if members.contains(id) { members.remove(id) } else { members.insert(id) }
                    R26Pool.setMembers(members, region: region)
                    preferred = R26Pool.preferred(region)
                } label: {
                    Image(systemName: members.contains(id) ? "checkmark.circle.fill" : "circle")
                        .font(.title3).frame(minWidth: 32, minHeight: 38)
                }.buttonStyle(.borderless).disabled(disabled)
                    .accessibilityLabel(members.contains(id) ? t("移出账号池", "Remove from pool") : t("加入账号池", "Add to pool"))
                Text(verbatim: Self.safeAlias(account) ?? String(id.prefix(8)).uppercased()).font(.headline).lineLimit(2)
                Spacer(minLength: 4)
                if !account.isAPIKey {
                    Text(verbatim: balances[id] ?? "—").font(.body.weight(.semibold)).monospacedDigit()
                        .accessibilityLabel(t("积分 ", "Credits ") + (balances[id] ?? "—"))
                }
            }
            HStack {
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 5) {
                        Circle().fill(color).frame(width: 8, height: 8).accessibilityHidden(true)
                        Text(label)
                        if let result { Text(result.date, style: .time) }
                    }
                    Text(account.isAPIKey ? "API Key" : authorization(account.expiresAt))
                }.font(.caption).foregroundStyle(.secondary)
                Spacer()
                if busyAccounts.contains(id) { ProgressView() }
                else {
                    Button(t("测试", "Test")) { startTest([account], batch: false) }
                        .buttonStyle(.bordered).disabled(expired || disabled || testTask != nil)
                }
            }
        }
    }

    private func accountSection(_ account: R25Account) -> some View {
        let disabled = directoryTask != nil || writingAccounts || batchRunning || balanceTask != nil || busyAccounts.contains(account.id)
        return Section {
            accountSummary(account, disabled: disabled)
            if let message = balanceErrors[account.id] { Text(message).font(.footnote).foregroundStyle(.secondary) }
            if let message = catalogErrors[account.id] { Text(message).font(.footnote).foregroundStyle(.secondary) }
            DisclosureGroup(t("账号详情与操作", "Account Details & Actions")) {
                LabeledContent(t("账号", "Account"), value: safeLabel(account))
                LabeledContent(t("凭据来源", "Credential Source"), value: account.isAPIKey ? "API Key" : t("迁移文件", "Migration File"))
                LabeledContent(t("授权", "Authorization"), value: authorization(account.expiresAt))
                if !account.isAPIKey {
                    Button(t("刷新余额", "Refresh Balance")) { Task { await refreshBalance(account, force: true) } }.disabled(disabled)
                }
                Button(t("刷新模型目录", "Refresh Model Catalog")) { Task { await refreshCatalog(account, force: true) } }.disabled(disabled)
                if let catalog = catalogs[account.id] {
                    LabeledContent(t("目录模型", "Catalog Models"), value: String(catalog.count))
                }
                Button(t("编辑本机别名", "Edit Local Alias")) {
                    editingAlias = account
                    aliasDraft = Self.safeAlias(account) ?? ""
                    showingAliasEditor = true
                }.disabled(disabled)
                Button(t("更新授权", "Update Authorization")) {
                    if account.isAPIKey {
                        editingKey = account
                        replacementKey = ""
                        showingKeyEditor = true
                    } else {
                        updatingFromFile = account
                        choosingImport = true
                    }
                }.disabled(disabled || readingImport)
                Button(t("删除本机账号", "Delete Local Account"), role: .destructive) {
                    pendingDelete = account
                    confirmingDelete = true
                }.disabled(disabled)
            }
        }.task(id: autoMetadata) {
                guard autoMetadata, directoryTask == nil, !writingAccounts, testTask == nil, balanceTask == nil,
                      !busyAccounts.contains(account.id) else { return }
                let now = ProcessInfo.processInfo.systemUptime
                if let last = attemptedAutoRefresh[account.id], now - last < 15 * 60 { return }
                attemptedAutoRefresh[account.id] = now
                await refreshCatalog(account, force: false)
                if !Task.isCancelled { await refreshBalance(account, force: false) }
        }

    }

    private var regionalModels: [LLMModel] {
        var byID: [String: LLMModel] = [:]
        for entry in store.entries(for: R26Pool.instanceID(region)) where validModelID(entry.model.id) {
            byID[entry.model.id] = entry.model
        }
        for account in regionalAccounts {
            for model in catalogs[account.id, default: []] where byID[model.id] == nil { byID[model.id] = model }
        }
        return byID.values.filter { safeModel($0) }.sorted { $0.id < $1.id }
    }

    private var modelPage: some View {
        let entries = store.entries(for: R26Pool.instanceID(region))
        let byID = Dictionary(entries.map { ($0.model.id, $0) }, uniquingKeysWith: { first, _ in first })
        let query = trimmed(modelQuery)
        let models = regionalModels.filter {
            query.isEmpty || $0.id.localizedCaseInsensitiveContains(query) || $0.displayName.localizedCaseInsensitiveContains(query)
        }
        let support = catalogs.values.reduce(into: [String: Int]()) { counts, models in
            for model in models { counts[model.id, default: 0] += 1 }
        }
        return Section {
            if directoryTask != nil {
                HStack { ProgressView(); Spacer(); Button(t("停止刷新", "Stop refreshing")) { directoryTask?.cancel() } }
            } else {
                Button { refreshDirectories() } label: {
                    Label(t("刷新本区模型", "Refresh regional models"), systemImage: "arrow.clockwise")
                }.disabled(regionalAccounts.isEmpty || writingAccounts || !busyAccounts.isEmpty || balanceTask != nil || testTask != nil)
            }
            ForEach(regionalAccounts.filter { catalogErrors[$0.id] != nil }) { account in
                Text(safeLabel(account) + " · " + (catalogErrors[account.id] ?? "")).font(.caption).foregroundStyle(.secondary)
            }
            TextField(t("搜索模型", "Search Models"), text: $modelQuery)
                .textInputAutocapitalization(.never).autocorrectionDisabled()
            if models.isEmpty {
                Text(query.isEmpty ? t("请先在账号页查看模型目录。", "Load a model catalog from the Accounts tab first.") : t("没有匹配的模型。", "No matching models.")).foregroundStyle(.secondary)
            }
            ForEach(models) { model in
                HStack {
                    Button {
                        if let entry = byID[model.id] { detailEntry = entry }
                        else { status = t("请先启用这个模型，再查看详情。", "Enable this model to open its details.") }
                    } label: {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(model.displayName)
                            if model.displayName != model.id { Text(model.id).font(.caption).foregroundStyle(.secondary) }
                            Text(t("已加载目录中支持的账号：", "Accounts supporting this model in loaded catalogs: ") + String(support[model.id, default: 0]))
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }.buttonStyle(.borderless)
                    Toggle(t("启用 ", "Enable ") + model.displayName, isOn: Binding(
                        get: { byID[model.id].map { !$0.isHidden } ?? false },
                        set: { value in
                            if store.setRegionalModel(model, region: region, enabled: value) == nil {
                                status = t("未能保存模型设置。", "The model setting could not be saved.")
                            }
                        }
                    )).labelsHidden()
                }
            }
            R26ManualModelRow(region: region, accounts: regionalAccounts)
        } header: { Text(t("分区模型", "Regional Models")) }
        footer: { Text(t("同分区的相同模型只显示一次。关闭模型不会删除已有会话绑定。", "Each model appears once per region. Disabling a model does not delete existing conversation bindings.")) }
    }

    private var importableIDs: Set<String> {
        Set((importPreview?.accounts ?? []).filter { !$0.replacesExisting }.map(\.id))
    }

    private var importSheet: some View {
        NavigationStack {
            List {
                if let preview = importPreview {
                    Section {
                        LabeledContent(t("文件内重复", "Duplicates in File"), value: String(preview.duplicates))
                        LabeledContent(t("不支持的记录", "Unsupported Records"), value: String(preview.skipped))
                        if preview.accounts.isEmpty { Text(t("文件中没有可识别的账号。", "No recognized accounts in this file.")) }
                        if !importableIDs.isEmpty {
                            Button(importSelection == importableIDs ? t("取消全选", "Deselect All") : t("全选可导入账号", "Select All Importable")) {
                                importSelection = importSelection == importableIDs ? [] : importableIDs
                            }.disabled(writingAccounts)
                        }
                        if let importError { Text(importError).foregroundStyle(.red) }
                    } footer: { Text(t("已存在的账号将跳过。列表仅显示脱敏标识。", "Existing accounts are skipped. This list shows only redacted identifiers.")) }
                    ForEach(R25Region.allCases, id: \.self) { group in
                        let rows = preview.accounts.filter { $0.region == group }
                        let selectable = Set(rows.filter { !$0.replacesExisting }.map(\.id))
                        if !rows.isEmpty {
                            Section(regionTitle(group)) {
                                if !selectable.isEmpty {
                                    let allSelected = selectable.isSubset(of: importSelection)
                                    Button(allSelected ? t("取消全选此区", "Deselect This Region") : t("全选此区", "Select This Region")) {
                                        if allSelected { importSelection.subtract(selectable) }
                                        else { importSelection.formUnion(selectable) }
                                    }.disabled(writingAccounts)
                                }
                                ForEach(rows) { row in
                                    Toggle(isOn: selectionBinding(row.id, selection: $importSelection)) {
                                        VStack(alignment: .leading) {
                                            Text(t("迁移账号", "Migration Account") + " · " + String(row.id.prefix(8)).uppercased())
                                            Text(row.replacesExisting ? t("已存在 · 跳过", "Already on This Device · Skipped") : authorization(row.expiresAt))
                                                .font(.caption).foregroundStyle(.secondary)
                                        }
                                    }.disabled(row.replacesExisting || writingAccounts)
                                }
                            }
                        }
                    }
                }
            }
            .navigationTitle(t("检查导入内容", "Review Import"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(t("取消", "Cancel")) { showImportPreview = false }.disabled(writingAccounts)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(t("导入", "Import"), action: commitImport).disabled(importSelection.isEmpty || writingAccounts)
                }
            }
        }.interactiveDismissDisabled(writingAccounts)
    }

    @ViewBuilder private var exportPage: some View {
        Section {
            Label(t("导出的 JSON 包含明文访问令牌和刷新令牌。请勿分享或保存到共享位置，迁移完成后删除文件。API Key 不会导出。", "The JSON contains plaintext access and refresh tokens. Do not share it or save it to a shared location; delete it after transfer. API keys are never exported."), systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange)
            if let exportError { Text(exportError).foregroundStyle(.red) }
        }
        Section(regionTitle(region)) {
            if exportable.isEmpty { Text(t("此分区没有可导出的迁移账号。", "No migration accounts can be exported from this region.")).foregroundStyle(.secondary) }
            ForEach(exportable) { account in
                Toggle(safeLabel(account), isOn: selectionBinding(account.id, selection: $exportSelection))
            }
            Button(t("导出所选账号", "Export Selected Accounts")) { confirmingExport = true }
                .disabled(exportSelection.isEmpty || exporting)
        }
    }

    private func reload() async {
        do {
            accounts = try await R25Vault.shared.accounts().filter { $0.region == region }
            if start != "add" && start != "import" && start != "export" {
                policy = R26Pool.policy(region)
                members = R26Pool.members(region)
                preferred = R26Pool.preferred(region)
                restoreCache()
            }
        } catch { status = t("无法读取本机账号。请在设备解锁后重试。", "Could not read local accounts. Unlock this device and try again.") }
    }

    private func addAccount() {
        let uid = R25Account.normalizedUID(newUID)
        let key = trimmed(newKey)
        guard !writingAccounts, R25Account.validUID(uid), R25Account.validToken(key) else { return }
        let scalars = trimmed(newLabel).unicodeScalars.filter {
            !CharacterSet.controlCharacters.contains($0) && $0.properties.generalCategory != .format
        }.prefix(64)
        let label = String(String.UnicodeScalarView(Array(scalars)))
        guard !uid.contains(key), !label.contains(key) else {
            status = t("请勿在账号 ID 或别名中填写 API Key。", "Do not put the API key in the account ID or display label.")
            return
        }
        let account = R25Account(region: region, uid: uid, label: label, accessToken: key, refreshToken: nil, expiresAt: nil, isAPIKey: true)
        guard label.isEmpty || Self.validAlias(label, for: account) else {
            status = t("请输入不含手机号、邮箱或凭据的别名。", "Use an alias without a phone number, email, or credentials.")
            return
        }
        writingAccounts = true
        Task {
            defer { writingAccounts = false }
            do {
                let count = try await R25Vault.shared.insertNew([account])
                if count == 0 {
                    status = t("此分区已存在同 ID 账号。原账号未更改。", "An account with this ID already exists in this region. It was not changed.")
                    return
                }
                newUID = ""
                newLabel = ""
                newKey = ""
                status = t("账号已保存在本机。", "Account saved on this device.")
                await reload()
            } catch { status = t("无法保存账号。已有账号未更改。", "Account could not be saved. Existing accounts were not changed.") }
        }
    }

    private func acceptImport(_ result: Result<[URL], Error>) {
        let updateTarget = updatingFromFile
        updatingFromFile = nil
        guard !readingImport, !writingAccounts else { return }
        guard case .success(let urls) = result, let url = urls.first else {
            if case .failure = result { status = t("无法打开账号文件。", "Could not open the account file.") }
            return
        }
        readingImport = true
        clearImport()
        Task {
            defer { readingImport = false }
            do {
                let existing = try await R25Vault.shared.accounts()
                let (candidates, preview) = try await Task.detached(priority: .userInitiated) {
                    try R25AccountsImportFile.read(url, existing: existing, updateID: updateTarget?.id)
                }.value
                if let updateTarget {
                    guard let match = candidates.first(where: { $0.id == updateTarget.id && $0.region == region }) else {
                        status = t("文件中没有匹配当前账号和分区的授权。", "This file has no authorization matching the current account and region.")
                        return
                    }
                    replacementAccount = match
                    confirmingUpdate = true
                } else {
                    imported = candidates
                    importPreview = preview
                    showImportPreview = true
                }
            } catch R25Transfer.Failure.fileTooLarge {
                status = t("账号文件超过 4 MiB。", "The account file is larger than 4 MiB.")
            } catch is R25Vault.Failure {
                status = t("无法读取本机账号。没有导入任何账号。", "Could not read local accounts. No account was imported.")
            } catch {
                status = t("无法读取迁移文件。没有更改任何账号。", "Could not read this migration file. No accounts were changed.")
            }
        }
    }

    private func commitImport() {
        guard !writingAccounts, importPreview != nil else { return }
        let allowed = importableIDs
        let selected = imported.filter { allowed.contains($0.id) && importSelection.contains($0.id) }
        guard !selected.isEmpty else { return }
        writingAccounts = true
        importError = nil
        Task {
            defer { writingAccounts = false }
            do {
                let count = try await R25Vault.shared.insertNew(selected)
                status = count == 0
                    ? t("所选账号已存在，未导入任何账号。", "No accounts imported. The selected accounts already exist.")
                    : t("已导入账号：", "Accounts imported:") + " \(count)/\(selected.count). " + t("已有账号未更改。", "Existing accounts were preserved.")
                showImportPreview = false
                await reload()
            } catch { importError = t("无法保存导入内容。已有账号未更改，请重试。", "Import could not be saved. Existing accounts were not changed. Try again.") }
        }
    }

    private func clearImport() {
        imported = []
        importPreview = nil
        importSelection = []
        importError = nil
    }

    private func prepareExport() {
        let selected = exportable.filter { exportSelection.contains($0.id) }
        guard !selected.isEmpty, !exporting else { return }
        exportError = nil
        do {
            exportDocument = R25AccountsExportDocument(data: try R25Transfer.encode(selected))
            exporting = true
        } catch { exportError = t("无法准备导出。没有写入文件。", "Could not prepare the export. No file was written.") }
    }

    private func updateKey() {
        let key = trimmed(replacementKey)
        let account = editingKey
        editingKey = nil
        replacementKey = ""
        guard var account, account.isAPIKey, !writingAccounts else { return }
        guard R25Account.validToken(key), !account.uid.contains(key), !account.label.contains(key) else {
            status = t("请输入有效的 API Key。不要在账号 ID 或标签中保存密钥。", "Enter a valid API key. Do not store the key in the account ID or label.")
            return
        }
        account.accessToken = key
        replaceAuthorization(account)
    }

    private func replaceFromFile() {
        let account = replacementAccount
        replacementAccount = nil
        guard let account else { return }
        replaceAuthorization(account)
    }

    private func replaceAuthorization(_ account: R25Account) {
        guard !writingAccounts, !busyAccounts.contains(account.id), !batchRunning else { return }
        writingAccounts = true
        Task {
            defer { writingAccounts = false }
            do {
                try await R25Vault.shared.replaceExisting(account)
                clearAccountResults(account.id)
                status = t("已更新本机授权。", "Local authorization updated.")
                await reload()
            } catch { status = t("无法更新此账号的本机授权。", "Could not update local authorization for this account.") }
        }
    }

    private func deleteAccount(_ account: R25Account) {
        pendingDelete = nil
        guard !writingAccounts, !busyAccounts.contains(account.id), !batchRunning else { return }
        writingAccounts = true
        Task {
            defer { writingAccounts = false }
            do {
                try await R25Vault.shared.remove(id: account.id)
                // Keep legacy provider entries so existing bindings are not silently removed.
                members = R26Pool.members(region)
                if members.remove(account.id) != nil { R26Pool.setMembers(members, region: region) }
                if R26Pool.preferred(region) == account.id { R26Pool.setPreferred(nil, region: region) }
                clearAccountResults(account.id)
                status = t("已删除本机账号。", "Local account deleted.")
                await reload()
            } catch { status = t("无法删除本机账号。", "Could not delete this local account.") }
        }
    }

    private func restoreCache() {
        catalogs = Dictionary(regionalAccounts.compactMap { account in
            Self.catalogCache[account.id]?.fresh.map { (account.id, $0) }
        }, uniquingKeysWith: { first, _ in first })
        balances = Dictionary(regionalAccounts.compactMap { account in
            Self.balanceCache[account.id]?.fresh.map { (account.id, $0) }
        }, uniquingKeysWith: { first, _ in first })
    }

    private func clearAccountResults(_ id: String) {
        R26Pool.invalidateAccountMetadata(id)
        Self.catalogCache[id] = nil
        Self.balanceCache[id] = nil
        catalogs[id] = nil
        balances[id] = nil
        testResults[id] = nil
        catalogErrors[id] = nil
        balanceErrors[id] = nil
        attemptedAutoRefresh[id] = nil
    }

    private func loadCatalog(_ account: R25Account, force: Bool = false) async throws -> [LLMModel] {
        if !force, let cached = Self.catalogCache[account.id]?.fresh {
            catalogs[account.id] = cached
            return cached
        }
        var seen: Set<String> = []
        let fetched = try await R25Buddy.catalog(account)
        try Task.checkCancellation()
        let safe = fetched.filter { safeModel($0) && seen.insert($0.id).inserted }
        guard !safe.isEmpty else { throw R25Buddy.Failure.noModels }
        Self.pruneCaches()
        Self.catalogCache[account.id] = Cached(value: safe)
        catalogs[account.id] = safe
        R26Pool.recordCatalog(Set(safe.map(\.id)), accountID: account.id)
        return safe
    }

    private func refreshCatalog(_ account: R25Account, force: Bool) async {
        guard !writingAccounts, !batchRunning, balanceTask == nil, busyAccounts.insert(account.id).inserted else { return }
        defer { busyAccounts.remove(account.id) }
        do {
            _ = try await loadCatalog(account, force: force)
            catalogErrors[account.id] = nil
        } catch {
            if !Task.isCancelled { catalogErrors[account.id] = R25Buddy.userMessage(error) }
        }
    }

    private func refreshDirectories() {
        guard directoryTask == nil else { return }
        let candidates = regionalAccounts
        directoryTask = Task {
            defer { directoryTask = nil }
            for account in candidates {
                if Task.isCancelled { break }
                await refreshCatalog(account, force: true)
            }
        }
    }

    private func refreshAllBalances() {
        let candidates = regionalAccounts.filter { !$0.isAPIKey }
        guard directoryTask == nil, balanceTask == nil, testTask == nil, !writingAccounts, busyAccounts.isEmpty, !candidates.isEmpty else { return }
        balanceTask = Task {
            defer { balanceTask = nil }
            for account in candidates {
                if Task.isCancelled { break }
                await refreshBalance(account, force: true)
            }
        }
    }

    private func refreshBalance(_ account: R25Account, force: Bool) async {
        guard !account.isAPIKey, !writingAccounts, !batchRunning, busyAccounts.insert(account.id).inserted else { return }
        defer { busyAccounts.remove(account.id) }
        if !force, let cached = Self.balanceCache[account.id]?.fresh { balances[account.id] = cached; return }
        do {
            let reported = try await R25Buddy.balance(account)
            try Task.checkCancellation()
            let formatter = NumberFormatter()
            formatter.numberStyle = .decimal
            let amount = formatter.number(from: reported)?.doubleValue
            let value: String
            if let amount, amount.isFinite, amount >= 0, !containsCredential(reported, of: account) {
                value = reported
                R26Pool.recordBalance(amount, accountID: account.id)
            } else {
                value = t("不可用", "Unavailable")
            }
            Self.pruneCaches()
            balances[account.id] = value
            Self.balanceCache[account.id] = Cached(value: value)
            balanceErrors[account.id] = nil
        } catch {
            if !Task.isCancelled { balanceErrors[account.id] = R25Buddy.userMessage(error) }
        }
    }

    private func testBatch() { startTest(regionalAccounts, batch: true) }

    private func startTest(_ candidates: [R25Account], batch: Bool) {
        guard directoryTask == nil, testTask == nil, balanceTask == nil, !writingAccounts, !candidates.isEmpty,
              candidates.allSatisfy({ !busyAccounts.contains($0.id) }) else { return }
        batchRunning = batch
        testTask = Task {
            defer { batchRunning = false; testTask = nil }
            for account in candidates {
                if Task.isCancelled { break }
                await testAccount(account)
            }
        }
    }

    private func testAccount(_ account: R25Account) async {
        guard busyAccounts.insert(account.id).inserted else { return }
        testResults[account.id] = nil
        defer { busyAccounts.remove(account.id) }
        do {
            let catalog = try await loadCatalog(account)
            guard let model = catalog.first(where: {
                ($0.modalityOverride ?? $0.capabilities.supportedModalities).isSuperset(of: .textOnly)
            }) else {
                throw R25Buddy.Failure.noModels
            }
            try Task.checkCancellation()
            // Fixed route; no publishing, pool allocation, transcript, or session binding.
            let provider = OpenAIProvider(apiKey: "", model: model, customBaseURL: R25Buddy.base(account.region), appendV1Suffix: false)
            provider.providerInstanceId = R25Buddy.instanceID(account)
            let started = ProcessInfo.processInfo.systemUptime
            let stream = try await provider.streamMessage(messages: [LLMMessage(role: .user, content: "Reply OK.")],
                systemPrompt: nil, maxTokens: 16, temperature: nil)
            var sample = QuickTestTextSample()
            for try await chunk in stream {
                try Task.checkCancellation()
                sample.receive(chunk, at: ProcessInfo.processInfo.systemUptime - started)
            }
            try Task.checkCancellation()
            sample.finish()
            let elapsed = ProcessInfo.processInfo.systemUptime - started
            guard !trimmed(sample.text).isEmpty else {
                testResults[account.id] = TestResult(passed: false, message: t("模型未返回文字。", "The model did not return text."))
                return
            }
            testResults[account.id] = TestResult(passed: true, message: t("可用 · ", "Available · ") + String(format: "%.1f s", elapsed))
        } catch {
            if !Task.isCancelled { testResults[account.id] = TestResult(passed: false, message: R25Buddy.userMessage(error)) }
        }
    }

    private func validModelID(_ value: String) -> Bool {
        !value.isEmpty && value.utf8.count <= 256 && !value.unicodeScalars.contains {
            CharacterSet.whitespacesAndNewlines.contains($0) || CharacterSet.controlCharacters.contains($0) || $0.properties.generalCategory == .format
        }
    }

    private func selectionBinding(_ id: String, selection: Binding<Set<String>>) -> Binding<Bool> {
        Binding(get: { selection.wrappedValue.contains(id) }, set: { isSelected in
            if isSelected { selection.wrappedValue.insert(id) } else { selection.wrappedValue.remove(id) }
        })
    }

    private func containsCredential(_ value: String, of account: R25Account) -> Bool {
        [account.accessToken, account.refreshToken].compactMap { $0 }.contains { !$0.isEmpty && value.contains($0) }
    }

    static func accountLabel(_ account: R25Account) -> String {
        let kind = account.isAPIKey ? "API Key" : R20UIStrings.text("迁移账号", "Migration Account")
        return (safeAlias(account) ?? kind) + " · " + String(account.id.prefix(8)).uppercased()
    }

    private func safeLabel(_ account: R25Account) -> String { Self.accountLabel(account) }

    private static func safeAlias(_ account: R25Account) -> String? {
        validAlias(account.label, for: account) ? account.label : nil
    }

    private static func validAlias(_ name: String, for account: R25Account) -> Bool {
        let sensitive: [String?] = [account.uid, account.accessToken, account.refreshToken, account.transferUIN]
        guard !name.isEmpty, name.unicodeScalars.count <= 64,
              !name.contains("@"), !name.contains("＠"), !name.contains("://"),
              !name.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) || $0.properties.generalCategory == .format }),
              name.compare(account.uid, options: .caseInsensitive) != .orderedSame,
              !sensitive.dropFirst().compactMap({ $0 }).contains(where: { !$0.isEmpty && name.localizedCaseInsensitiveContains($0) })
        else { return false }
        // Reject phone-like sequences without suppressing short ordinals in ordinary nicknames.
        return name.range(of: "[0-9０-９](?:[ .()\u{00A0}–—-]*[0-9０-９]){6}", options: .regularExpression) == nil
    }

    private func saveAlias() {
        let name = trimmed(aliasDraft)
        let account = editingAlias
        editingAlias = nil
        aliasDraft = ""
        guard let account, !writingAccounts, !batchRunning, !busyAccounts.contains(account.id) else { return }
        guard name.isEmpty || Self.validAlias(name, for: account) else {
            status = t("请输入不含手机号、邮箱或凭据的别名。", "Use an alias without a phone number, email, or credentials.")
            return
        }
        writingAccounts = true
        Task {
            defer { writingAccounts = false }
            do {
                try await R25Vault.shared.rename(id: account.id, label: name)
                status = t("已保存本机别名。", "Local alias saved.")
                await reload()
            } catch { status = t("无法保存别名。", "Could not save the alias.") }
        }
    }

    private func safeModel(_ model: LLMModel) -> Bool {
        validModelID(model.id) && (1...256).contains(model.displayName.utf8.count)
            && !model.displayName.unicodeScalars.contains { CharacterSet.controlCharacters.contains($0) || $0.properties.generalCategory == .format }
            && !regionalAccounts.contains { containsCredential(model.id, of: $0) || containsCredential(model.displayName, of: $0) }
    }

    private func authorization(_ expiresAt: Date?) -> String {
        guard let expiresAt else { return t("已保存在本机，未验证", "Saved locally — not verified") }
        if expiresAt <= Date() { return t("已过期", "Expired") }
        return t("到期：", "Expires:") + " " + expiresAt.formatted(date: .abbreviated, time: .shortened)
    }

    private func regionTitle(_ region: R25Region) -> String {
        region == .cn ? t("国内版", "China") : t("国际版", "Global")
    }

    private func t(_ zh: String, _ en: String) -> String { R20UIStrings.text(zh, en) }

    private func trimmed(_ value: String) -> String { value.trimmingCharacters(in: .whitespacesAndNewlines) }
}

private enum R25AccountsImportFile {
    // Called on a detached task. Copy at most the transfer limit plus one sentinel byte.
    static func read(_ url: URL, existing: [R25Account], updateID: String?) throws -> ([R25Account], R25Transfer.ImportPreview) {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        let limit = R25Transfer.maximumFileBytes
        var data = Data()
        while let chunk = try file.read(upToCount: min(64 * 1024, limit + 1 - data.count)), !chunk.isEmpty {
            data.append(chunk)
            guard data.count <= limit else { throw R25Transfer.Failure.fileTooLarge }
        }
        let preview = try R25Transfer.inspectImport(data, existing: existing)
        let newIDs = Set(preview.accounts.filter { !$0.replacesExisting }.map(\.id))
        return (try R25Transfer.decode(data).filter { account in
            !account.isAPIKey && (updateID.map { $0 == account.id } ?? newIDs.contains(account.id))
        }, preview)
    }
}

private struct R25AccountsExportDocument: FileDocument {
    static var readableContentTypes: [UTType] { [.json] }
    let data: Data

    init(data: Data) { self.data = data }

    init(configuration: ReadConfiguration) throws {
        guard let data = configuration.file.regularFileContents else { throw R25Transfer.Failure.invalidDocument }
        self.data = data
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: data)
    }
}
