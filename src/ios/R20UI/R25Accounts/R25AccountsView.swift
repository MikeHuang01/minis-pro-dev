import Foundation
import SwiftUI
import UniformTypeIdentifiers

@MainActor
struct R25AccountsView: View {
    @State private var accounts: [R25Account] = []
    private let region: R25Region
    private let start: String
    @State private var detailEntry: ModelEntry?
    @State private var hiddenModelsExpanded = false
    @State private var pendingModelDelete: ModelEntry?
    @State private var testingAccount: R25Account?
    @State private var testModelChoice = "auto"
    @State private var completedCount = 0
    @State private var editingAlias: R25Account?
    @State private var aliasDraft = ""
    @State private var showingAliasEditor = false
    @State private var members: Set<String> = []
    @State private var policy: R26Pool.Policy = .roundRobin
    @State private var preferred: String?
    @ObservedObject private var store = ProviderConfigStore.shared
    @State private var confirmingBatch = false
    @State private var directoryTask: Task<Void, Never>?
    @AppStorage("r26.workbuddy.autoMetadata") private var autoMetadata = false
    @State private var catalogErrors: [String: String] = [:]
    @State private var balanceErrors: [String: String] = [:]
    @State private var attemptedAutoRefresh: [String: TimeInterval] = [:]
    @State private var testResults: [String: TestResult] = [:]
    private struct TestResult: Codable {
        var date = Date()
        let passed: Bool
        let message: String
        var reason: String? = nil
        var modelID: String? = nil
        var maxOutputTokens: Int? = nil
    }
    @State private var editingKey: R25Account?
    @State private var replacementKey = ""
    @State private var showingKeyEditor = false
    @State private var updatingFromFile: R25Account?
    @State private var renewal: R25Account?
    @State private var importAfterDismiss = false
    @State private var testTask: Task<Void, Never>?

    init(region: R25Region = .cn, start: String = "accounts") {
        self.region = region
        self.start = start
    }

    private var regionalAccounts: [R25Account] { accounts.filter { $0.region == region } }
    @State private var pendingDelete: R25Account?
    @State private var confirmingDelete = false
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @State private var writingAccounts = false
    @State private var status: String?

    @State private var catalogs: [String: [LLMModel]] = [:]
    @State private var balances: [String: String] = [:]
    @ObservedObject private var regionRefresh = R28RegionRefresh.shared

    private enum AccountOperation: Equatable { case catalog, balance, testCatalog, testModel }
    @State private var accountOperations: [String: AccountOperation] = [:]
    private var regionBusy: Bool { directoryTask != nil || testTask != nil || writingAccounts || regionRefresh.snapshot(for: region)?.isRefreshing == true }
    private var accountsBusy: Bool { !accountOperations.isEmpty }
    private func accountBusy(_ id: String) -> Bool { accountOperations[id] != nil }

    @State private var choosingImport = false
    @State private var readingImport = false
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
            case "export": exportPage
            default:
                let models = regionalModels
                accountPage
                poolSection(models)
                R28AdvancedSections(region: region)
                modelPage(models)
                Section { R26ManualModelRow(region: region, accounts: regionalAccounts) }
            }
        }
        .navigationTitle(pageTitle)
        .navigationBarTitleDisplayMode(.inline)
        .task { await reload(); await refreshStaleAccounts() }
        .onChange(of: autoMetadata) { enabled in if enabled { Task { await refreshStaleAccounts() } } }
        .onChange(of: testModelChoice) { UserDefaults.standard.set($0, forKey: preferenceKey + ".model") }
        .fileImporter(isPresented: $choosingImport, allowedContentTypes: [.json], allowsMultipleSelection: false) { result in
            acceptImport(result)
        }
        .alert(t("导出明文凭据？", "Export plaintext credentials?"), isPresented: $confirmingExport) {
            Button(t("取消", "Cancel"), role: .cancel) {}
            Button(t("继续保存", "Continue to Save"), role: .destructive, action: prepareExport)
        } message: { Text(t("文件未加密，仅包含所选迁移账号。请妥善保管。", "The file is unencrypted and includes only the selected migration accounts. Keep it private.")) }
        .confirmationDialog(t("确认测试", "Confirm test"), isPresented: $confirmingBatch, titleVisibility: .visible) {
            Button(testingAccount == nil ? t("全部刷新", "Refresh All") : t("测试", "Test")) {
                startTest(testingAccount.map { [$0] } ?? regionalAccounts, refresh: testingAccount == nil)
            }
            Button(t("取消", "Cancel"), role: .cancel) {}
        } message: { Text(testWarning) }
        .alert(t("更新 API Key", "Update API key"), isPresented: $showingKeyEditor) {
            SecureField(t("新 API Key", "New API key"), text: $replacementKey)
            Button(t("保存", "Save"), action: updateKey)
            Button(t("取消", "Cancel"), role: .cancel) { editingKey = nil; replacementKey = "" }
        }
        .alert(t("修改账号名称", "Rename Account"), isPresented: $showingAliasEditor) {
            TextField(t("账号名称", "Account name"), text: $aliasDraft)
            Button(t("保存", "Save"), action: saveAlias)
            Button(t("取消", "Cancel"), role: .cancel) { editingAlias = nil; aliasDraft = "" }
        } message: { Text(t("仅在此设备上修改。不要输入手机号、邮箱或凭据。", "Local to this device. Do not enter a phone number, email, or credentials.")) }
        .sheet(item: $renewal, onDismiss: {
            if importAfterDismiss { importAfterDismiss = false; choosingImport = true }
        }) { account in
            CompatNavigationStack {
                Form {
                    R29BuddyLoginRow(region: region, replacing: account.id) { id in
                        clearAccountResults(id)
                        renewal = nil
                        Task { await reload() }
                    }
                    Section {
                        Button {
                            updatingFromFile = account
                            importAfterDismiss = true
                            renewal = nil
                        } label: { Label(t("从 JSON 文件更新", "Update from JSON"), systemImage: "square.and.arrow.down") }
                    }
                }.navigationTitle(t("更新授权", "Renew authorization")).navigationBarTitleDisplayMode(.inline)
            }
        }
        .sheet(item: $detailEntry) { ModelEntryDetailSheet(entry: $0) }
        .alert(t("移除模型配置？", "Remove this model configuration?"), isPresented: Binding(
            get: { pendingModelDelete != nil }, set: { if !$0 { pendingModelDelete = nil } })) {
            Button(t("删除", "Delete"), role: .destructive) {
                if let entry = pendingModelDelete { store.removeEntry(entry.id) }
                pendingModelDelete = nil
            }
            Button(t("取消", "Cancel"), role: .cancel) { pendingModelDelete = nil }
        } message: { Text(verbatim: pendingModelDelete?.model.id ?? "") }
        .onReceive(NotificationCenter.default.publisher(for: .r28RegionRefreshed)) { notification in
            guard let refreshedRegion = notification.object as? R25Region, refreshedRegion == region else { return }
            reloadCachedRegionMetadata()
        }
        .onDisappear {
            testTask?.cancel()
            directoryTask?.cancel()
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
        start == "export" ? regionTitle(region) + " · " + t("导出账号", "Export Accounts") : R26SubscriptionRegionLink.title(for: region)
    }

    @ViewBuilder private var accountPage: some View {
        if regionalAccounts.isEmpty {
            Text(t("本区还没有账号。请在「添加 AI 服务商」中选择此区域。", "Select this region in Add AI Provider to add an account."))
                .foregroundStyle(.secondary)
        } else {
            Section {
                ForEach(regionalAccounts) { accountSection($0) }
            } header: {
                HStack {
                    Text(t("账号池 · ", "Account pool · ") + String(regionalAccounts.filter { members.contains($0.id) }.count) + " / " + String(regionalAccounts.count))
                    Spacer()
                    if testTask != nil, testingAccount == nil {
                        Text("\(completedCount) / \(regionalAccounts.count)").monospacedDigit()
                    }
                    Button {
                        if let task = testTask { task.cancel() }
                        else { testingAccount = nil; confirmingBatch = true }
                    } label: {
                        Image(systemName: CompatSymbol.resolve(testTask == nil ? "arrow.clockwise" : "xmark.circle"))
                    }
                    .buttonStyle(.borderless)
                    .accessibilityLabel(Text(testTask == nil ? t("全部刷新", "Refresh All") : t("停止测试", "Stop testing")))
                    .accessibilityIdentifier("workbuddy-pool-refresh")
                    .disabled(testTask == nil && (regionBusy || accountsBusy))
                }
            } footer: {
                Text(t("勾选用于新会话。长按改名，左滑更新授权或删除。右上角刷新会测试所有账号，可能消耗积分。", "Select for new chats. Hold to rename or swipe to update or delete. The refresh button above tests all accounts and may cost credits."))
            }
        }
    }

    private func poolSection(_ regionalModels: [LLMModel]) -> some View {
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
            Picker(t("测试模型", "Test model"), selection: $testModelChoice) {
                Text(t("自动跟随", "Follow chat")).tag("auto")
                Text(t("仅免费模型", "Free only")).tag("free")
                ForEach(regionalModels, id: \.id) { model in Text(verbatim: model.displayName).tag("id:" + model.id) }
                if testModelChoice.hasPrefix("id:"), !regionalModels.contains(where: { "id:" + $0.id == testModelChoice }) {
                    Text(t("已选模型不可用", "Selected model unavailable")).tag(testModelChoice)
                }
            }.disabled(testTask != nil)
            Toggle(t("自动刷新余额和模型目录", "Refresh balance and models automatically"), isOn: $autoMetadata)
        } header: { Text(t("账号池设置", "Pool settings")) }
        footer: {
            Text(t("轮换：新会话依次使用支持所选模型的入池账号。\n智能：优先使用可用的首选账号，否则优先选未分配或最久未分配的账号。\n自动刷新：进入时只更新过期的余额和模型目录，不发送测试。\n自动跟随：测试使用本区最近的会话模型，无记录时只选免费模型。",
                   "Round Robin: assign eligible pool accounts in order.\nSmart: prefer the selected account when available, then one never assigned or assigned least recently.\nAuto refresh: update only stale balances and catalogs on entry, without testing.\nFollow chat: test the last regional chat model, or only free models if none."))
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
        let stale = result.map { Date().timeIntervalSince($0.date) > 86_400 } ?? true
        let color: Color = expired ? .red : stale ? .secondary : (result?.passed == true ? .green : .orange)
        let layout = dynamicTypeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 4))
            : AnyLayout(HStackLayout(alignment: .center, spacing: 6))
        return layout {
            Button {
                if members.contains(id) { members.remove(id) } else { members.insert(id) }
                R26Pool.setMembers(members, region: region)
                preferred = R26Pool.preferred(region)
            } label: {
                Image(systemName: members.contains(id) ? "checkmark.circle.fill" : "circle")
                    .font(.title3).frame(minWidth: 44, minHeight: 44, alignment: .leading)
                    .contentShape(Rectangle())
            }.buttonStyle(.borderless).disabled(disabled)
                .accessibilityLabel(members.contains(id) ? t("移出账号池", "Remove from pool") : t("加入账号池", "Add to pool"))
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: Self.safeAlias(account) ?? String(id.prefix(8)).uppercased())
                    .font(.body.weight(.medium)).fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 4) {
                    Text((account.isAPIKey ? "API Key" : account.webAuthorized == true ? t("网页登录", "Web") : t("文件导入", "Import")) + " · " + String(id.prefix(8)).uppercased())
                        .font(.caption2).foregroundStyle(.tertiary)
                        .layoutPriority(1)
                    if let model = result?.modelID, !testing {
                        Text(verbatim: model).font(.caption2).foregroundStyle(.secondary)
                            .truncationMode(.middle)
                    }
                }.lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 1)
                HStack(spacing: 4) {
                    Circle().fill(testing ? Color.secondary : color).frame(width: 7, height: 7)
                    Text(label)
                    if let result, !testing, !expired {
                        Text(result.date, style: .relative).lineLimit(1).layoutPriority(-1)
                    }
                }.font(.caption).foregroundStyle(.secondary)
                if let reason = result?.reason, !testing { Text(reason).font(.caption).foregroundStyle(.secondary) }
                if let error = balanceErrors[id] {
                    Text(t("余额：", "Balance: ") + error).font(.caption).foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            .contentShape(Rectangle())
            .simultaneousGesture(LongPressGesture(minimumDuration: 0.45, maximumDistance: 10)
                .onEnded { _ in beginRename(account) })
            .accessibilityElement(children: .combine)
            .accessibilityAction(named: Text(t("修改账号名称", "Rename Account"))) { beginRename(account) }
            VStack(alignment: .trailing, spacing: 3) {
                if !account.isAPIKey { Text(balances[id] ?? "—").font(.subheadline.monospacedDigit()).foregroundStyle(.secondary) }
                if testing { ProgressView() }
                else {
                    Button(t("测试", "Test")) { testingAccount = account; confirmingBatch = true }
                        .buttonStyle(.bordered).controlSize(.small).disabled(expired || disabled || accountsBusy)
                }
            }
        }.padding(.vertical, 2)
    }

    private func beginRename(_ account: R25Account) {
        guard !writingAccounts, !readingImport else {
            status = t("正在保存账号，请稍后再试。", "Saving account. Try again shortly.")
            return
        }
        if editingAlias?.id != account.id { aliasDraft = Self.safeAlias(account) ?? "" }
        editingAlias = account
        showingAliasEditor = true
    }

    private func canChangeAuthorization(_ account: R25Account) -> Bool {
        guard !regionBusy, !accountBusy(account.id) else {
            status = t("账号正在刷新或测试，请稍后再试。", "Account busy refreshing or testing. Try again shortly.")
            return false
        }
        return true
    }

    private func accountSection(_ account: R25Account) -> some View {
        accountSummary(account, disabled: regionBusy || accountBusy(account.id))
            .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                Button { requestDelete(account) } label: {
                    Label(t("删除", "Delete"), systemImage: CompatSymbol.resolve("trash"))
                }.tint(.red)
                Button {
                    guard canChangeAuthorization(account) else { return }
                    if account.isAPIKey {
                        editingKey = account
                        replacementKey = ""
                        showingKeyEditor = true
                    } else {
                        renewal = account
                    }
                } label: { Label(t("更新授权", "Update"), systemImage: "arrow.triangle.2.circlepath") }.tint(.blue)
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

    private func modelPage(_ matches: [LLMModel]) -> some View {
        let entries = store.entries(for: R26Pool.instanceID(region))
        let byID = Dictionary(entries.map { ($0.baseModel.id, $0) }, uniquingKeysWith: { first, _ in first })
        let visible = matches.filter { byID[$0.id]?.isHidden == false }
        let hidden = matches.filter { byID[$0.id]?.isHidden != false }
        return Section {
            ForEach(regionalAccounts.filter { catalogErrors[$0.id] != nil }) { account in
                Text(safeLabel(account) + " · " + (catalogErrors[account.id] ?? "")).font(.caption).foregroundStyle(.secondary)
            }
            if matches.isEmpty { Text(t("刷新目录或添加自定义模型。", "Refresh the catalog or add a custom model.")).foregroundStyle(.secondary) }
            ForEach(visible) { model in regionalModelRow(model, entry: byID[model.id]) }
            if !hidden.isEmpty {
                R30HiddenModelsToggle(count: hidden.count, expanded: $hiddenModelsExpanded)
                if hiddenModelsExpanded {
                    ForEach(hidden) { model in regionalModelRow(model, entry: byID[model.id]) }
                }
            }
        } header: {
            HStack {
                Text(t("模型", "Models"))
                Spacer()
                Button {
                    if let directoryTask { directoryTask.cancel() } else { refreshDirectories() }
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: CompatSymbol.resolve(directoryTask == nil ? "arrow.clockwise" : "xmark"))
                        Text(directoryTask == nil ? AppLocalized("Refresh") : AppLocalized("Cancel"))
                    }
                    .font(.caption)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .compatBackground(Color.secondary.opacity(0.15), in: Capsule())
                }
                .disabled(directoryTask == nil && (regionalAccounts.isEmpty || regionBusy || accountsBusy))
            }.textCase(nil)
        }
    }

    private func regionalModelRow(_ model: LLMModel, entry: ModelEntry?) -> some View {
        R30ModelRow(model: model, entry: entry, edit: {
            detailEntry = entry ?? ModelEntry(providerInstanceId: R26Pool.instanceID(region), model: model, isCustom: false, isHidden: true)
        }, toggleVisibility: {
            let enable = entry?.isHidden ?? true
            guard let updated = store.setRegionalModel(model, region: region, enabled: enable), updated.isHidden == !enable else {
                status = t("未能保存模型设置。", "Could not save model settings.")
                return
            }
        }, delete: { pendingModelDelete = $0 })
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
            if start == "accounts" {
                policy = R26Pool.policy(region)
                members = R26Pool.members(region)
                preferred = R26Pool.preferred(region)
                restoreCache()
                let prefs = UserDefaults.standard
                testModelChoice = prefs.string(forKey: preferenceKey + ".model") ?? "auto"
                testResults = [:]
                for account in regionalAccounts {
                    if let data = prefs.data(forKey: resultKey(account.id)),
                       let item = try? JSONDecoder().decode(TestResult.self, from: data) { testResults[account.id] = item }
                }
            }
        } catch { status = t("无法读取本机账号。请在设备解锁后重试。", "Could not read local accounts. Unlock this device and try again.") }
    }

    private func acceptImport(_ result: Result<[URL], Error>) {
        guard let updateTarget = updatingFromFile else { return }
        updatingFromFile = nil
        guard !readingImport, !writingAccounts else { return }
        guard case .success(let urls) = result, let url = urls.first else {
            if case .failure = result { status = t("无法打开账号文件。", "Could not open the account file.") }
            return
        }
        readingImport = true
        Task {
            defer { readingImport = false }
            do {
                let existing = try await R25Vault.shared.accounts()
                let targetRegion = region
                let (candidates, _) = try await Task.detached(priority: .userInitiated) {
                    let data = try R25AccountsImportFile.readData(url)
                    return try R25AccountsImportFile.decode(data, existing: existing, updateID: updateTarget.id, region: targetRegion)
                }.value
                guard let match = candidates.first(where: { $0.id == updateTarget.id && $0.region == region }) else {
                    status = t("没有找到此账号和分区的授权。", "No authorization matches this account and region.")
                    return
                }
                replaceAuthorization(match)
            } catch R25Transfer.Failure.fileTooLarge {
                status = t("账号文件超过 4 MiB。", "The account file is larger than 4 MiB.")
            } catch is R25Vault.Failure {
                status = t("无法读取本机账号。没有导入任何账号。", "Could not read local accounts. No account was imported.")
            } catch {
                status = t("无法读取迁移文件。没有更改任何账号。", "Could not read this migration file. No accounts were changed.")
            }
        }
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

    private func replaceAuthorization(_ account: R25Account) {
        guard canChangeAuthorization(account) else { return }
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
        guard canChangeAuthorization(account) else { return }
        pendingDelete = account
        confirmingDelete = true
    }

    private func deleteAccount(_ account: R25Account) {
        pendingDelete = nil
        guard canChangeAuthorization(account) else { return }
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
        let cachedCatalogs = Dictionary(regionalAccounts.compactMap { account in
            regionRefresh.cachedCatalog(for: account).map { (account.id, $0) }
        }, uniquingKeysWith: { first, _ in first })
        let cachedBalances = Dictionary(regionalAccounts.compactMap { account in
            regionRefresh.cachedBalance(for: account).map { (account.id, $0) }
        }, uniquingKeysWith: { first, _ in first })
        catalogs = cachedCatalogs
        balances = cachedBalances
    }

    private func reloadCachedRegionMetadata() { restoreCache() }

    private func clearAccountResults(_ id: String) {
        R26Pool.invalidateAccountMetadata(id)
        regionRefresh.invalidate(id)
        catalogs[id] = nil
        balances[id] = nil
        testResults[id] = nil
        UserDefaults.standard.removeObject(forKey: resultKey(id))
        catalogErrors[id] = nil
        balanceErrors[id] = nil
        attemptedAutoRefresh[id] = nil
    }

    private func loadCatalog(_ account: R25Account, force: Bool = false) async throws -> [LLMModel] {
        if !force, let cached = regionRefresh.cachedCatalog(for: account, freshOnly: true) {
            catalogs[account.id] = cached
            return cached
        }
        var seen: Set<String> = []
        let fetched = try await R25Buddy.catalog(account)
        try Task.checkCancellation()
        let safe = fetched.filter { safeModel($0) && seen.insert($0.id).inserted }
        guard !safe.isEmpty else { throw R25Buddy.Failure.noModels }
        regionRefresh.storeCatalog(safe, for: account)
        catalogs[account.id] = safe
        R26Pool.recordCatalog(Set(safe.map(\.id)), accountID: account.id)
        return safe
    }

    private func refreshStaleAccounts() async {
        guard start == "accounts", autoMetadata, !regionBusy else { return }
        for account in regionalAccounts {
            guard !Task.isCancelled, autoMetadata, !regionBusy else { return }
            if !accountBusy(account.id) { await refreshAccountMetadata(account) }
        }
    }

    private func refreshAccountMetadata(_ account: R25Account) async {
        let id = account.id
        let now = ProcessInfo.processInfo.systemUptime
        if let last = attemptedAutoRefresh[id], now - last < 15 * 60 { return }
        attemptedAutoRefresh[id] = now
        await refreshCatalog(account, force: false)
        guard !Task.isCancelled, !regionBusy else { return }
        await refreshBalance(account, force: false)
        if Task.isCancelled { attemptedAutoRefresh[id] = nil }
    }

    private func refreshCatalog(_ account: R25Account, force: Bool) async {
        let id = account.id
        guard !Task.isCancelled, accountOperations[id] == nil else { return }
        accountOperations[id] = testTask == nil ? .catalog : .testCatalog
        defer { accountOperations[id] = nil }
        do {
            _ = try await loadCatalog(account, force: force)
            catalogErrors[account.id] = nil
        } catch {
            if !Task.isCancelled {
                catalogErrors[id] = t("模型目录：", "Model catalog: ") + R25Buddy.userMessage(error)
            }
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

    private func refreshBalance(_ account: R25Account, force: Bool) async {
        let id = account.id
        guard !account.isAPIKey, !Task.isCancelled, accountOperations[id] == nil else { return }
        if !force, let cached = regionRefresh.cachedBalance(for: account, freshOnly: true) {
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
            balances[account.id] = value
            regionRefresh.storeBalance(value, for: account)
            balanceErrors[account.id] = nil
        } catch {
            if !Task.isCancelled { balanceErrors[account.id] = R25Buddy.userMessage(error) }
        }
    }

    private func testModels(for account: R25Account?) -> [LLMModel] {
        guard let account else { return [] }
        var byID: [String: LLMModel] = [:]
        for model in regionRefresh.cachedCatalog(for: account) ?? []
        where (model.modalityOverride ?? model.capabilities.supportedModalities).isSuperset(of: .textOnly) { byID[model.id] = model }
        for entry in store.entries(for: R26Pool.instanceID(account.region))
        where !entry.isHidden && !entry.isUnavailableFromProvider && R26Pool.knownModel(entry.baseModel.id, accountID: account.id) &&
            (entry.model.modalityOverride ?? entry.model.capabilities.supportedModalities).isSuperset(of: .textOnly) { byID[entry.model.id] = entry.model }
        return byID.values.sorted { $0.id.localizedStandardCompare($1.id) == .orderedAscending }
    }

    private var preferenceKey: String { "r29.workbuddy.test." + region.rawValue }
    private func resultKey(_ id: String) -> String { preferenceKey + ".result." + id }
    private var targetID: String? {
        if testModelChoice.hasPrefix("id:") { return String(testModelChoice.dropFirst(3)) }
        return testModelChoice == "auto" ? R29CreditMeter.shared.lastModel(in: region) : nil
    }
    private var testWarning: String {
        let name = targetID ?? t("仅免费模型", "Free only")
        let count = testingAccount == nil ? regionalAccounts.count : 1
        return "\(name) · " + t("轻量", "Light") + " × \(count)\n" + t("会发送真实请求，可能产生费用。不支持该模型的账号将跳过。", "These requests may cost credits. Unsupported accounts are skipped.")
    }

    private func startTest(_ candidates: [R25Account], refresh: Bool) {
        guard !regionBusy, !accountsBusy, !candidates.isEmpty else { return }
        let modelID = targetID
        completedCount = 0
        status = nil
        testTask = Task {
            defer { testTask = nil }
            var sent = 0, passed = 0
            for account in candidates {
                guard !Task.isCancelled else { return }
                let id = account.id
                if refresh || regionRefresh.cachedCatalog(for: account, freshOnly: true) == nil {
                    await refreshCatalog(account, force: refresh)
                }
                guard !Task.isCancelled else { return }
                let available = testModels(for: account).filter { safeModel($0) }
                let chosen: LLMModel?
                if let modelID {
                    chosen = available.first { $0.id == modelID }
                } else {
                    let fresh = catalogErrors[id] == nil ? (regionRefresh.cachedCatalog(for: account, freshOnly: true) ?? []) : []
                    chosen = available.first { candidate in
                        fresh.contains { $0.id == candidate.id && $0.subscriptionZeroRate == true }
                    }
                }
                if let chosen, R26Pool.isLocallyUsable(account, region: region) {
                    sent += 1
                    await testAccount(account, model: chosen)
                    guard !Task.isCancelled else { return }
                    if let result = testResults[id] {
                        if result.passed { passed += 1 }
                        if let data = try? JSONEncoder().encode(result) { UserDefaults.standard.set(data, forKey: resultKey(id)) }
                    }
                } else {
                    let reason = catalogErrors[id] ?? t("请手动选择该账号支持的模型。", "Choose a supported model for this account.")
                    testResults[id] = TestResult(passed: false, message: t("未发送测试", "Test skipped"), reason: reason)
                }
                if !Task.isCancelled { await refreshBalance(account, force: true) }
                completedCount += 1
            }
            if refresh { status = t("测试通过 ", "Passed ") + "\(passed)/\(sent) · " + t("跳过 ", "Skipped ") + String(candidates.count - sent) }
        }
    }

    private func testAccount(_ account: R25Account, model: LLMModel) async {
        let id = account.id
        guard !Task.isCancelled, accountOperations[id] == nil else { return }
        defer { accountOperations[id] = nil }
        accountOperations[id] = .testModel
        do {
            try Task.checkCancellation()
            // Fixed route; no publishing, pool allocation, transcript, or session binding.
            let provider = OpenAIProvider(apiKey: "", model: model, customBaseURL: R25Buddy.base(account.region), appendV1Suffix: false)
            provider.providerInstanceId = R25Buddy.instanceID(account)
            provider.subscriptionSettingsID = R26Pool.instanceID(account.region)
            provider.networkTag = NetworkSessionFactory.tag(forProvider: R26Pool.instanceID(account.region))
            if let instance = store.instance(for: R26Pool.instanceID(account.region)) {
                LLMProviderFactory.applyCustomUserAgent(provider, instance: instance)
            }
            let started = ProcessInfo.processInfo.systemUptime
            let prompt = "Reply OK."
            let stream = try await provider.streamMessage(messages: [LLMMessage(role: .user, content: prompt)],
                systemPrompt: nil, maxTokens: QuickTestTextSample.subscriptionOutputBudget, temperature: nil)
            var sample = QuickTestTextSample()
            for try await chunk in stream {
                try Task.checkCancellation()
                sample.receive(chunk, at: ProcessInfo.processInfo.systemUptime - started)
            }
            try Task.checkCancellation()
            sample.finish()
            let elapsed = ProcessInfo.processInfo.systemUptime - started
            guard !trimmed(sample.text).isEmpty else {
                testResults[id] = TestResult(passed: false, message: t("模型未返回文字", "No text returned by model"), modelID: model.id, maxOutputTokens: QuickTestTextSample.subscriptionOutputBudget)
                return
            }
            testResults[id] = TestResult(passed: true, message: t("测试通过 · ", "Test passed · " ) + String(format: "%.1f s", elapsed), modelID: model.id, maxOutputTokens: QuickTestTextSample.subscriptionOutputBudget)
        } catch {
            guard !Task.isCancelled else { return }
            testResults[id] = TestResult(passed: false, message: t("模型请求失败", "Model request failed"),
                                         reason: R25Buddy.userMessage(error), modelID: model.id, maxOutputTokens: QuickTestTextSample.subscriptionOutputBudget)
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
        guard let account = editingAlias, !writingAccounts else { return }
        guard name.isEmpty || Self.validAlias(name, for: account) else {
            aliasDraft = ""
            status = t("账号名称不能包含手机号、邮箱或凭据。", "Do not include a phone number, email, or credentials in the account name.")
            return
        }
        writingAccounts = true
        Task {
            defer { writingAccounts = false }
            do {
                try await R25Vault.shared.rename(id: account.id, label: name)
                editingAlias = nil
                aliasDraft = ""
                if let index = accounts.firstIndex(where: { $0.id == account.id }) {
                    accounts[index].label = name
                }
                status = t("已保存账号名称。", "Account name saved.")
            } catch { status = t("无法保存账号名称，请长按重试。", "Could not save the account name. Hold to retry.") }
        }
    }

    private func safeModel(_ model: LLMModel) -> Bool {
        validModelID(model.id) && (1...256).contains(model.displayName.utf8.count)
            && !model.displayName.unicodeScalars.contains { CharacterSet.controlCharacters.contains($0) || $0.properties.generalCategory == .format }
            && !regionalAccounts.contains { containsCredential(model.id, of: $0) || containsCredential(model.displayName, of: $0) }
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
