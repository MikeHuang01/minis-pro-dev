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
        var reason: String? = nil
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
    @State private var pendingDelete: R25Account?
    @State private var confirmingDelete = false
    @State private var expandedAccounts: Set<String> = []
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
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
    private enum AccountOperation: Equatable { case catalog, balance, testCatalog, testModel }
    @State private var accountOperations: [String: AccountOperation] = [:]
    @State private var accountRefreshTasks: [String: Task<Void, Never>] = [:]
    private var regionBusy: Bool { directoryTask != nil || balanceTask != nil || testTask != nil || writingAccounts }
    private var accountsBusy: Bool { !accountOperations.isEmpty || !accountRefreshTasks.isEmpty }
    private func accountBusy(_ id: String) -> Bool { accountOperations[id] != nil || accountRefreshTasks[id] != nil }

    @State private var choosingImport = false
    @State private var readingImport = false
    @State private var showImportPreview = false
    @State private var imported: [R25Account] = []
    @State private var importLabels: [String: String] = [:]
    @State private var importPreview: R25Transfer.ImportPreview?
    @State private var importSelection: Set<String> = []
    @State private var importError: String?
    @State private var pendingProvider: String?
    @State private var confirmProvider = false
    private var singleImport: Bool { start == "accounts" }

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
        .alert(t("导入此 Minis 服务商？", "Import this Minis provider?"), isPresented: $confirmProvider) {
            Button(AppLocalized("Cancel"), role: .cancel) { pendingProvider = nil }
            Button(AppLocalized("Import")) {
                defer { pendingProvider = nil }
                if let pendingProvider, store.importInstanceJSON(pendingProvider) != nil {
                    status = t("已添加服务商，请核对地址与授权。", "Provider added. Verify the endpoint and authorization.")
                } else { status = t("导入失败。", "Import failed.") }
            }
        } message: {
            Text(t("配置可能包含授权和自定义地址。仅导入本人可信的配置。", "Configurations can include credentials and endpoints. Import only your own trusted file."))
        }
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
        .onDisappear {
            testTask?.cancel()
            balanceTask?.cancel()
            directoryTask?.cancel()
            for task in accountRefreshTasks.values { task.cancel() }
        }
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
        } message: { account in
            Text(safeLabel(account) + "\n\n" + t("已有模型绑定将保留，但无法继续使用此账号。", "Existing model bindings are kept, but can no longer use this account."))
        }
    }


    private var pageTitle: String {
        let title: String
        switch start {
        case "import": title = t("从文件导入", "Import from File")
        case "export": title = t("导出账号", "Export Accounts")
        default: return "WorkBuddy · " + regionTitle(region)
        }
        return start == "import" ? title : regionTitle(region) + " · " + title
    }

    private var importPage: some View {
        Section {
            Button { choosingImport = true } label: {
                Label(t("选择 JSON 文件", "Choose JSON File"), systemImage: "square.and.arrow.down")
            }.disabled(readingImport || writingAccounts)
            if readingImport { ProgressView() }
        } footer: {
            Text(t("支持 Minis 服务商配置和 dsh-connect-workbuddy 导出的账号。导入前先核对；已有号池账号不覆盖。迁移授权不会自动续期。", "Imported sign-ins may be shared with another device. They will not renew automatically. Update authorization in account details when needed. Existing accounts are preserved."))
        }
    }

    @ViewBuilder private var accountPage: some View {
        if regionalAccounts.isEmpty {
            Text(t("本区还没有账号。可在下方从迁移文件单独导入。", "No accounts in this region. Import one from a transfer file below."))
                .foregroundStyle(.secondary)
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
        Section {
            Button { choosingImport = true } label: {
                Label(t("单独导入账号", "Import One Account"), systemImage: "person.badge.plus")
            }.disabled(regionBusy || accountsBusy || readingImport)
            if readingImport { ProgressView() }
            if !exportable.isEmpty {
                NavigationLink { AnyView(R25AccountsView(region: region, start: "export")) } label: {
                    Label(t("导出账号", "Export Accounts"), systemImage: "square.and.arrow.up").foregroundColor(.accentColor)
                }
            }
        } footer: {
            Text(t("从 WorkBuddy 迁移文件选择本区一个账号。导入授权不会自动续期。批量迁移请用“从文件导入”。", "Choose one account in this region. Imported sign-ins do not renew automatically. Use Import from File for batches."))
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
        footer: { Text(t("只有明确加入的账号才会用于新会话。开启自动刷新后，仅在展开账号详情时刷新过期的目录和余额。", "Only accounts you explicitly include can be used for new conversations. Auto-refresh checks stale catalogs and balances when you open account details.")) }
    }

    private var accountActions: some View {
        Section {
            if regionalAccounts.contains(where: { !$0.isAPIKey }) {
                refreshRow(t("本区余额", "Regional Balances"),
                           actionLabel: t("刷新此区所有余额", "Refresh All Regional Balances"),
                           running: balanceTask != nil, disabled: regionBusy || accountsBusy, action: refreshAllBalances)
            }
            Button(t("批量测试", "Batch Test")) { confirmingBatch = true }
                .disabled(regionBusy || accountsBusy)
        }
    }

    private func refreshRow(_ title: String, value: String? = nil, actionLabel: String,
                            running: Bool, disabled: Bool, cancel: (() -> Void)? = nil,
                            action: @escaping () -> Void) -> some View {
        let layout = dynamicTypeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 4))
            : AnyLayout(HStackLayout(spacing: 8))
        return HStack(spacing: 8) {
            layout {
                Text(title).fixedSize(horizontal: false, vertical: true)
                if let value {
                    if !dynamicTypeSize.isAccessibilitySize { Spacer(minLength: 4) }
                    Text(verbatim: value).monospacedDigit().foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityElement(children: .combine)
            if running, let cancel {
                Button(action: cancel) {
                    Image(systemName: CompatSymbol.resolve("xmark.circle")).frame(minWidth: 44, minHeight: 44)
                }.buttonStyle(.borderless).accessibilityLabel(t("停止刷新", "Stop Refreshing"))
            }
            if running {
                ProgressView().frame(minWidth: 44, minHeight: 44)
                    .accessibilityLabel(t("正在刷新", "Refreshing"))
            } else {
                Button(action: action) {
                    Image(systemName: CompatSymbol.resolve("arrow.clockwise")).frame(minWidth: 44, minHeight: 44)
                }.buttonStyle(.borderless).disabled(disabled).accessibilityLabel(actionLabel)
            }
        }
    }

    private func accountSummary(_ account: R25Account, disabled: Bool) -> some View {
        let id = account.id
        let result = testResults[id]
        let expired = account.expiresAt.map { $0 <= Date() } ?? false
        let operation = accountOperations[id]
        let testing = operation == .testCatalog || operation == .testModel
        let label: String
        switch operation {
        case .testCatalog: label = t("正在加载模型目录…", "Loading model catalog…")
        case .testModel: label = t("正在请求模型…", "Sending model request…")
        default: label = expired ? t("授权已过期", "Authorization expired") : (result?.message ?? t("未测试", "Not tested"))
        }
        let color: Color = expired ? .red : (result.map { $0.passed ? Color.green : Color.orange } ?? .secondary)
        let layout = dynamicTypeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8))
            : AnyLayout(HStackLayout(alignment: .center, spacing: 8))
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
                Text(verbatim: Self.safeAlias(account) ?? String(id.prefix(8)).uppercased())
                    .font(.headline).fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 4)
            }
            layout {
                VStack(alignment: .leading, spacing: 4) {
                    if !account.isAPIKey {
                        Text(authorization(account.expiresAt)).foregroundStyle(expired ? Color.red : Color.secondary)
                    }
                    Label(label, systemImage: "circle.fill")
                        .labelStyle(TestStateLabelStyle(color: testing ? .secondary : color))
                        .fixedSize(horizontal: false, vertical: true)
                    if !testing, let result {
                        if let reason = result.reason { Text(reason).fixedSize(horizontal: false, vertical: true) }
                        Text(result.date, style: .time)
                            .accessibilityLabel(t("测试时间", "Test time"))
                            .accessibilityValue(Text(result.date, style: .time))
                    }
                }.font(.caption).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                if testing { ProgressView().accessibilityHidden(true) }
                else {
                    Button(t("测试", "Test")) { startTest([account]) }
                        .buttonStyle(.bordered).disabled(expired || disabled || accountsBusy)
                }
            }
        }
    }

    private struct TestStateLabelStyle: LabelStyle {
        let color: Color
        func makeBody(configuration: Configuration) -> some View {
            HStack(alignment: .firstTextBaseline, spacing: 5) {
                configuration.icon.font(.system(size: 7)).foregroundStyle(color).accessibilityHidden(true)
                configuration.title
            }
        }
    }

    private func accountSection(_ account: R25Account) -> some View {
        let disabled = regionBusy || accountBusy(account.id)
        return Section {
            accountSummary(account, disabled: disabled)
                .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                    if !disabled {
                        Button { requestDelete(account) } label: {
                            Label(t("删除", "Delete"), systemImage: CompatSymbol.resolve("trash"))
                        }.tint(.red)
                    }
                }
            if !account.isAPIKey {
                refreshRow(t("余额", "Balance"), value: balances[account.id] ?? "—",
                           actionLabel: t("刷新余额", "Refresh Balance"),
                           running: accountOperations[account.id] == .balance, disabled: disabled) {
                    startAccountRefresh(account, catalog: false)
                }
                if let message = balanceErrors[account.id] { Text(message).font(.footnote).foregroundStyle(.secondary) }
            }
            DisclosureGroup(t("账号详情与操作", "Account Details & Actions"),
                            isExpanded: selectionBinding(account.id, selection: $expandedAccounts)) {
                LabeledContent(t("账号 ID", "Account ID"), value: String(account.id.prefix(8)).uppercased())
                LabeledContent(t("凭据来源", "Credential Source"), value: account.isAPIKey ? "API Key" : t("迁移文件", "Migration File"))
                refreshRow(t("模型目录", "Model Catalog"), value: catalogs[account.id].map { String($0.count) } ?? "—",
                           actionLabel: t("刷新模型目录", "Refresh Model Catalog"),
                           running: accountOperations[account.id] == .catalog, disabled: disabled) {
                    startAccountRefresh(account, catalog: true)
                }
                if let message = catalogErrors[account.id] { Text(message).font(.footnote).foregroundStyle(.secondary) }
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
                    requestDelete(account)
                }.disabled(disabled)
            }
        }.task(id: autoMetadata && expandedAccounts.contains(account.id)) {
            guard autoMetadata, expandedAccounts.contains(account.id), !regionBusy, !accountBusy(account.id) else { return }
            await refreshAccountMetadata(account)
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
            refreshRow(t("本区模型目录", "Regional Model Catalog"),
                       actionLabel: t("刷新本区模型", "Refresh Regional Models"), running: directoryTask != nil,
                       disabled: regionalAccounts.isEmpty || regionBusy || accountsBusy,
                       cancel: { directoryTask?.cancel() }, action: refreshDirectories)
            ForEach(regionalAccounts.filter { catalogErrors[$0.id] != nil }) { account in
                Text(safeLabel(account) + " · " + (catalogErrors[account.id] ?? "")).font(.caption).foregroundStyle(.secondary)
            }
            TextField(t("搜索模型", "Search Models"), text: $modelQuery)
                .textInputAutocapitalization(.never).autocorrectionDisabled()
            if models.isEmpty {
                Text(query.isEmpty ? t("刷新目录或手动添加模型。", "Refresh the catalog or add a model manually.") : t("没有匹配的模型。", "No matching models.")).foregroundStyle(.secondary)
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

    private func importRow(_ row: R25Transfer.Preview) -> some View {
        let isChosen = Binding<Bool>(get: { importSelection.contains(row.id) }, set: { enabled in
            if singleImport { importSelection = enabled ? [row.id] : [] }
            else if enabled { importSelection.insert(row.id) }
            else { importSelection.remove(row.id) }
        })
        let fallback = t("迁移账号", "Migration account") + " · " + String(row.id.prefix(8)).uppercased()
        return Toggle(isOn: isChosen) {
            VStack(alignment: .leading) {
                Text(verbatim: importLabels[row.id] ?? fallback)
                Text(row.replacesExisting ? t("已存在 · 跳过", "Already on This Device · Skipped") : authorization(row.expiresAt))
                    .font(.caption).foregroundStyle(.secondary)
            }
        }.disabled(row.replacesExisting || writingAccounts)
    }

    private var importSheet: some View {
        NavigationStack {
            List {
                if let preview = importPreview {
                    Section {
                        LabeledContent(t("文件内重复", "Duplicates in File"), value: String(preview.duplicates))
                        LabeledContent(t("不支持的记录", "Unsupported Records"), value: String(preview.skipped))
                        if preview.accounts.isEmpty { Text(t("没有匹配的账号，请核对文件与分区。", "No matching accounts. Check the file and region.")) }
                        if !singleImport && !importableIDs.isEmpty {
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
                                if !singleImport && !selectable.isEmpty {
                                    let allSelected = selectable.isSubset(of: importSelection)
                                    Button(allSelected ? t("取消全选此区", "Deselect This Region") : t("全选此区", "Select This Region")) {
                                        if allSelected { importSelection.subtract(selectable) }
                                        else { importSelection.formUnion(selectable) }
                                    }.disabled(writingAccounts)
                                }
                                ForEach(rows) { row in
                                    importRow(row)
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
        guard start != "import" else { return }
        do {
            accounts = try await R25Vault.shared.accounts().filter { $0.region == region }
            if start == "accounts" {
                policy = R26Pool.policy(region)
                members = R26Pool.members(region)
                preferred = R26Pool.preferred(region)
                restoreCache()
            }
        } catch { status = t("无法读取本机账号。请在设备解锁后重试。", "Could not read local accounts. Unlock this device and try again.") }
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
                let universal = start == "import" && updateTarget == nil
                let (data, provider) = try await Task.detached(priority: .userInitiated) {
                    let bytes = try R25AccountsImportFile.readData(url)
                    let json = universal ? (try? R27ProviderTemplate.validate(bytes)) : nil
                    return (bytes, json)
                }.value
                if let provider {
                    pendingProvider = provider
                    confirmProvider = true
                    return
                }
                let existing = try await R25Vault.shared.accounts()
                let filterRegion = singleImport ? region : nil
                let (candidates, preview) = try await Task.detached(priority: .userInitiated) {
                    try R25AccountsImportFile.decode(data, existing: existing, updateID: updateTarget?.id, region: filterRegion)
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
                    importLabels = Dictionary(uniqueKeysWithValues: candidates.map { ($0.id, Self.accountLabel($0)) })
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
        guard !selected.isEmpty, !singleImport || (selected.count == 1 && selected.first?.region == region) else { return }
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
        importLabels.removeAll()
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
        guard !regionBusy, !accountBusy(account.id) else { return }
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

    private func requestDelete(_ account: R25Account) {
        guard !regionBusy, !accountBusy(account.id) else { return }
        pendingDelete = account
        confirmingDelete = true
    }

    private func deleteAccount(_ account: R25Account) {
        pendingDelete = nil
        guard !regionBusy, !accountBusy(account.id) else { return }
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

    private func startAccountRefresh(_ account: R25Account, catalog: Bool) {
        let id = account.id
        guard !regionBusy, !accountBusy(id) else { return }
        accountRefreshTasks[id] = Task {
            defer { accountRefreshTasks[id] = nil }
            guard !Task.isCancelled else { return }
            if catalog { await refreshCatalog(account, force: true) }
            else { await refreshBalance(account, force: true) }
        }
    }

    private func refreshAccountMetadata(_ account: R25Account) async {
        let id = account.id
        let now = ProcessInfo.processInfo.systemUptime
        if let last = attemptedAutoRefresh[id], now - last < 15 * 60 { return }
        await refreshCatalog(account, force: false)
        guard !Task.isCancelled, !regionBusy else { return }
        await refreshBalance(account, force: false)
        if !Task.isCancelled { attemptedAutoRefresh[id] = now }
    }

    private func refreshCatalog(_ account: R25Account, force: Bool) async {
        let id = account.id
        guard !Task.isCancelled, accountOperations[id] == nil else { return }
        accountOperations[id] = .catalog
        defer { accountOperations[id] = nil }
        do {
            _ = try await loadCatalog(account, force: force)
            catalogErrors[account.id] = nil
        } catch {
            if !Task.isCancelled { catalogErrors[account.id] = R25Buddy.userMessage(error) }
        }
    }

    private func refreshDirectories() {
        let candidates = regionalAccounts
        guard !regionBusy, !accountsBusy, !candidates.isEmpty else { return }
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
        guard !regionBusy, !accountsBusy, !candidates.isEmpty else { return }
        balanceTask = Task {
            defer { balanceTask = nil }
            for account in candidates {
                if Task.isCancelled { break }
                await refreshBalance(account, force: true)
            }
        }
    }

    private func refreshBalance(_ account: R25Account, force: Bool) async {
        let id = account.id
        guard !account.isAPIKey, !Task.isCancelled, accountOperations[id] == nil else { return }
        if !force, let cached = Self.balanceCache[id]?.fresh {
            balances[id] = cached
            return
        }
        accountOperations[id] = .balance
        defer { accountOperations[id] = nil }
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

    private func testBatch() { startTest(regionalAccounts) }

    private func startTest(_ candidates: [R25Account]) {
        guard !regionBusy, !accountsBusy, !candidates.isEmpty else { return }
        testTask = Task {
            defer { testTask = nil }
            for account in candidates {
                if Task.isCancelled { break }
                await testAccount(account)
            }
        }
    }

    private func testAccount(_ account: R25Account) async {
        let id = account.id
        guard !Task.isCancelled, accountOperations[id] == nil else { return }
        accountOperations[id] = .testCatalog
        defer { accountOperations[id] = nil }

        let model: LLMModel
        // A known enabled model (including a manually entered ID) can be
        // tested directly. The directory and model APIs fail independently.
        let local = store.entries(for: R26Pool.instanceID(account.region)).first { entry in
            !entry.isHidden && !entry.isUnavailableFromProvider &&
            R26Pool.knownModel(entry.baseModel.id, accountID: id) &&
            (entry.model.modalityOverride ?? entry.model.capabilities.supportedModalities).isSuperset(of: .textOnly)
        }
        if let local {
            model = local.model
        } else {
            do {
                let catalog = try await loadCatalog(account)
                guard let textModel = catalog.first(where: {
                    ($0.modalityOverride ?? $0.capabilities.supportedModalities).isSuperset(of: .textOnly)
                }) else { throw R25Buddy.Failure.noModels }
                try Task.checkCancellation()
                model = textModel
            } catch {
                guard !Task.isCancelled else { return }
                testResults[id] = TestResult(passed: false,
                    message: t("模型目录不可用 · 未发送测试消息", "Catalog unavailable · No test message sent"),
                    reason: R25Buddy.userMessage(error))
                return
            }
        }

        accountOperations[id] = .testModel
        do {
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
                testResults[id] = TestResult(passed: false, message: t("模型未返回文字", "No text returned by model"))
                return
            }
            testResults[id] = TestResult(passed: true, message: t("测试通过 · ", "Test passed · ") + String(format: "%.1f s", elapsed))
        } catch {
            guard !Task.isCancelled else { return }
            testResults[id] = TestResult(passed: false, message: t("模型请求失败", "Model request failed"),
                                         reason: R25Buddy.userMessage(error))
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
        guard let account, !regionBusy, !accountBusy(account.id) else { return }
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

enum R25AccountsImportFile {
    // Called on a detached task. Copy at most the transfer limit plus one sentinel byte.
    static func decode(_ data: Data, existing: [R25Account], updateID: String?, region: R25Region?) throws -> ([R25Account], R25Transfer.ImportPreview) {
        let parsed = try R25Transfer.parse(data)
        let accounts = parsed.accounts.filter { region == nil || $0.region == region }
        let preview = R25Transfer.ImportPreview(accounts: R25Transfer.preview(accounts: accounts, existing: existing),
                                                skipped: parsed.skipped, duplicates: parsed.duplicates)
        let newIDs = Set(preview.accounts.filter { !$0.replacesExisting }.map(\.id))
        let selected = accounts.filter { account in
            !account.isAPIKey && (updateID.map { $0 == account.id } ?? newIDs.contains(account.id))
        }
        return (selected, preview)
    }

    static func readData(_ url: URL) throws -> Data {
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
        return data
    }
}

struct R25AccountsExportDocument: FileDocument {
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
