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
    @State private var sentCount = 0
    @State private var passedCount = 0
    @State private var failedCount = 0
    @State private var testTotal = 0
    @State private var directoryFeedback: R32PoolUIFeedback?
    @State private var editingAlias: R25Account?
    @State private var aliasDraft = ""
    @State private var showingAliasEditor = false
    @State private var members: Set<String> = []
    @State private var policy: R26Pool.Policy = .smart
    @State private var preferred: String?
    @ObservedObject private var store = ProviderConfigStore.shared
    @State private var confirmingBatch = false
    @State private var directoryTask: Task<Void, Never>?
    @State private var metadataTask: Task<Void, Never>?
    @AppStorage(R31TestPolicy.autoMetadataKey) private var autoMetadata = false
    @State private var accountEditMode: EditMode = .inactive
    @State private var accountOrder: [String] = []
    @State private var authorizedTests: Set<R31TestPolicy.Scope> = []
    @State private var legacyAuthorizations: [R31TestPolicy.Scope: R25Account] = [:]
    @State private var pendingTest: TestPlan?
    private static var activeTestRegions: Set<R25Region> = []

    private struct TestItem {
        let account: R25Account
        let model: LLMModel
        let price: R31TestPolicy.Price
        var scope: R31TestPolicy.Scope {
            .init(region: account.region, accountID: account.id, authorizationVersion: account.authorizationVersion, modelID: model.id)
        }
    }

    private struct TestPlan {
        let items: [TestItem]
        let batch: Bool
    }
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
        var authorizationVersion: UUID? = nil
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

    private var regionalAccounts: [R25Account] {
        let local = accounts.filter { $0.region == region }
        let byID = Dictionary(uniqueKeysWithValues: local.map { ($0.id, $0) })
        return R31TestPolicy.orderedIDs(current: local.map(\.id), saved: accountOrder).compactMap { byID[$0] }
    }
    @State private var pendingDelete: R25Account?
    @State private var confirmingDelete = false
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.locale) private var locale
    @State private var writingAccounts = false
    @State private var status: String?

    @State private var catalogs: [String: [LLMModel]] = [:]
    @State private var balances: [String: String] = [:]
    @ObservedObject private var regionRefresh = R28RegionRefresh.shared
    @ObservedObject private var accountHealth = R32AccountHealth.shared

    private enum AccountOperation: Equatable { case catalog, balance, testCatalog, testModel }
    @State private var accountOperations: [String: AccountOperation] = [:]
    private var regionBusy: Bool {
        directoryTask != nil || metadataTask != nil || testTask != nil || writingAccounts ||
            regionRefresh.snapshot(for: region)?.isRefreshing == true
    }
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
                if !regionalAccounts.isEmpty {
                    modelPage(models)
                    Section { R26ManualModelRow(region: region, accounts: regionalAccounts) }
                }
            }
        }
        .environment(\.editMode, $accountEditMode)
        .navigationTitle(pageTitle)
        .navigationBarTitleDisplayMode(.inline)
        .task {
            if start == "accounts" { R31TestPolicy.migrateAutoMetadata(in: .standard) }
            await reload()
            if !Task.isCancelled { startAutoMetadata() }
        }
        .onChange(of: autoMetadata) { enabled in
            if enabled { startAutoMetadata() } else { metadataTask?.cancel() }
        }
        .onChange(of: testModelChoice) { UserDefaults.standard.set($0, forKey: preferenceKey + ".model") }
        .fileImporter(isPresented: $choosingImport, allowedContentTypes: [.json], allowsMultipleSelection: false) { result in
            acceptImport(result)
        }
        .alert(t("导出明文凭据？", "Export plaintext credentials?"), isPresented: $confirmingExport) {
            Button(t("取消", "Cancel"), role: .cancel) {}
            Button(t("继续保存", "Continue to Save"), role: .destructive, action: prepareExport)
        } message: { Text(t("文件未加密，仅包含所选迁移账号。请妥善保管。", "The file is unencrypted and includes only the selected migration accounts. Keep it private.")) }
        .confirmationDialog(t("确认可能收费的测试", "Confirm potentially billable tests"),
                            isPresented: $confirmingBatch, titleVisibility: .visible, presenting: pendingTest) { plan in
            Button(t("授权并测试", "Authorize and Test")) { approveTests(plan) }
            Button(t("取消", "Cancel"), role: .cancel) { cancelTestConfirmation() }
        } message: { plan in Text(testWarning(plan)) }
        .onChange(of: confirmingBatch) { presented in if !presented { cancelTestConfirmation() } }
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
            metadataTask?.cancel()
            confirmingBatch = false
            pendingTest = nil
            legacyAuthorizations = [:]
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

    private var accountHeader: some View {
        let rows = regionalAccounts
        let count = rows.filter { members.contains($0.id) }.count
        let title = t("账号池 · ", "Account pool · ") + String(count) + " / " + String(rows.count)
        return HStack {
            Text(title)
            Spacer()
            Button {
                accountEditMode = accountEditMode == .active ? .inactive : .active
            } label: {
                Text(accountEditMode == .active ? t("完成", "Done") : t("排序", "Reorder"))
            }
            .buttonStyle(.borderless)
            .disabled(accountEditMode != .active && (regionBusy || accountsBusy || regionalAccounts.count < 2))
            if let testTask {
                if testingAccount == nil {
                    Text("\(completedCount) / \(testTotal)").monospacedDigit()
                }
                ProgressView().compatControlSize(.small)
                Button { testTask.cancel() } label: {
                    Image(systemName: "xmark.circle").frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())
                }
                    .buttonStyle(.borderless)
                    .accessibilityLabel(t("停止测试", "Stop testing"))
            } else {
                Button { prepareTests(regionalAccounts, batch: true) } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .buttonStyle(.borderless)
                .accessibilityLabel(t("全部测试", "Test All"))
                .accessibilityIdentifier("workbuddy-pool-refresh")
                .disabled(regionBusy || accountsBusy || pendingTest != nil || accountEditMode == .active)
            }
        }.textCase(nil)
    }

    @ViewBuilder private var accountPage: some View {
        let rows = regionalAccounts
        if rows.isEmpty {
            Text(t("本区还没有账号。请在「添加 AI 服务商」中选择此区域。", "Select this region in Add AI Provider to add an account."))
                .foregroundStyle(.secondary)
        } else {
            Section {
                if accountEditMode == .active {
                    ForEach(rows) { accountSection($0) }.onMove(perform: moveAccounts)
                } else {
                    ForEach(rows) { accountSection($0) }
                }
            } header: {
                accountHeader
            } footer: {
                Text(t("勾选用于新会话。长按中间改名，左滑更新授权或删除。排序只调整显示顺序。顶部刷新会测试账号，可能消耗积分。", "Select for new chats. Hold the center to rename or swipe left to update or delete. Reordering only changes display order. Test All may use credits."))
            }
        }
    }

    private func poolSection(_ regionalModels: [LLMModel]) -> some View {
        Section {
            Picker(t("分配方式", "Assignment"), selection: $policy) {
                Text(t("智能", "Smart")).tag(R26Pool.Policy.smart)
                Text(t("轮换", "Round Robin")).tag(R26Pool.Policy.roundRobin)
                Text(t("手动", "Manual")).tag(R26Pool.Policy.manual)
            }
            .onChange(of: policy) { R26Pool.setPolicy($0, region: region) }
            .disabled(testTask != nil || pendingTest != nil || regionBusy || accountsBusy)
            if policy == .manual && !regionalAccounts.isEmpty {
                Picker(t("首选账号", "Preferred Account"), selection: $preferred) {
                    Text(t("未选择", "Not selected")).tag(nil as String?)
                    ForEach(regionalAccounts.filter { members.contains($0.id) }) { account in
                        Text(safeLabel(account)).tag(Optional(account.id))
                    }
                }.onChange(of: preferred) { R26Pool.setPreferred($0, region: region) }
            }
            if policy == .manual && !regionalAccounts.isEmpty {
                Picker(t("测试模型", "Test model"), selection: $testModelChoice) {
                    Text(t("自动跟随", "Follow chat")).tag("auto")
                    Text(t("仅免费模型", "Free only")).tag("free")
                    ForEach(regionalModels, id: \.id) { model in Text(verbatim: model.displayName).tag("id:" + model.id) }
                    if testModelChoice.hasPrefix("id:"), !regionalModels.contains(where: { "id:" + $0.id == testModelChoice }) {
                        Text(t("已选模型不可用", "Selected model unavailable")).tag(testModelChoice)
                    }
                }
                .disabled(testTask != nil || pendingTest != nil)
            }
            Toggle(t("自动刷新余额和模型目录", "Refresh balance and models automatically"), isOn: $autoMetadata)
            if !authorizedTests.isEmpty || !legacyAuthorizations.isEmpty {
                Button(t("撤销本区收费测试授权", "Revoke paid test approvals for this region")) {
                    authorizedTests.removeAll()
                    legacyAuthorizations.removeAll()
                    UserDefaults.standard.removeObject(forKey: authorizationKey)
                }
                .disabled(regionBusy || pendingTest != nil)
            }
        } header: { Text(t("账号池设置", "Pool settings")) }
        footer: {
            VStack(alignment: .leading, spacing: 4) {
                Text(t("智能：优先选未分配或最久未分配的可用账号。\n轮换：依次使用支持当前模型的入池账号。\n手动：仅使用首选账号。分配方式只影响新会话。",
                       "Smart: choose an eligible account independently of the preferred manual account; tests follow the latest regional model.\nRound Robin: cycle through eligible accounts for the current model; tests follow the latest regional model.\nManual: use only the preferred account for new chats and the model selected below for tests."))
                Text(t("自动刷新仅更新过期的余额和模型目录，不发送测试。自动跟随使用本区最近的会话模型，无记录时只选目录确认免费的模型。",
                       "Auto refresh only updates stale balances and catalogs; it never sends tests. Follow chat uses the last regional chat model, or only catalog-confirmed free models if none."))
                if policy == .manual && !regionalAccounts.isEmpty { Text(t("当前测试模型：", "Current test model: ") + testTargetDescription) }
            }
        }
    }

    private func accountSummary(_ account: R25Account, disabled: Bool) -> some View {
        let id = account.id
        let incident = accountHealth.incident(for: account)
        let result = incident == nil ? testResults[id] : nil
        let expired = account.expiresAt.map { $0 <= Date() } ?? false
        let operation = accountOperations[id]
        let testing = operation == .testCatalog || operation == .testModel
        let label: String
        switch operation {
        case .testCatalog: label = t("正在加载模型目录…", "Loading model catalog…")
        case .testModel: label = t("正在请求模型…", "Sending model request…")
        default: label = expired ? t("授权已过期", "Authorization expired") : (result?.message ?? t("未测试", "Not tested"))
        }
        let color: Color = expired ? .red : (result?.passed == true ? .green : (result == nil ? .secondary : .orange))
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
                HStack(alignment: .center, spacing: 4) {
                    if let incident, !testing {
                        Circle().fill(Color.orange).frame(width: 7, height: 7)
                        Text(incident.expired ? t("聊天授权已过期", "Chat authorization expired")
                                              : t("聊天授权失败", "Chat authorization failed"))
                            .foregroundStyle(Color.orange)
                        Text(incident.date, style: .relative)
                    } else if let result, !testing, !expired {
                        TimelineView(.periodic(from: result.date, by: 60)) { context in
                            let stale = R31TestPolicy.isStale(result.date, at: context.date)
                            let age = lastTestAge(result.date, at: context.date)
                            let ageLabel = age + (stale ? t(" · 已过时", " · Stale") : "")
                            HStack(spacing: 4) {
                                Circle().fill(stale ? Color.secondary : color).frame(width: 7, height: 7)
                                Text(verbatim: label + " · ").foregroundColor(.secondary)
                                    + Text(verbatim: ageLabel).foregroundColor(stale ? .orange : .secondary)
                            }
                            .accessibilityElement(children: .ignore)
                            .accessibilityLabel(Text(verbatim: label + " · " + t("上次手测：", "Last manual test: ") + ageLabel))
                        }
                    } else {
                        Circle().fill(testing ? Color.secondary : color).frame(width: 7, height: 7)
                        Text(label)
                    }
                }.font(.caption).foregroundStyle(.secondary)
                if let reason = result?.reason, !testing { Text(reason).font(.caption).foregroundStyle(.secondary) }
                if let error = balanceErrors[id] {
                    Text(t("余额：", "Balance: ") + error).font(.caption).foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            .overlay {
                if accountEditMode != .active { R31AccountRenameSurface { beginRename(account) } }
            }
            .accessibilityElement(children: .combine)
            .accessibilityAction(named: Text(t("修改账号名称", "Rename Account"))) {
                if accountEditMode != .active { beginRename(account) }
            }
            VStack(alignment: .trailing, spacing: 3) {
                if !account.isAPIKey { Text(balances[id] ?? "—").font(.subheadline.monospacedDigit()).foregroundStyle(.secondary) }
                if testing { ProgressView().compatControlSize(.small).frame(minWidth: 50, minHeight: 44) }
                else {
                    Button { prepareTests([account], batch: false) } label: {
                        Text(t("测试", "Test"))
                            .font(.caption.weight(.semibold))
                            .padding(.horizontal, 10)
                            .padding(.vertical, 4)
                            .compatBackground(Color.secondary.opacity(0.14), in: Capsule())
                            .foregroundStyle(Color.accentColor)
                            .frame(minWidth: 50, minHeight: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(expired || disabled || accountsBusy || pendingTest != nil)
                }
            }
        }.padding(.vertical, 1)
            .animation(.default, value: testing)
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
        guard !regionBusy, !accountBusy(account.id), pendingTest == nil, accountEditMode != .active else {
            status = t("账号正在刷新或测试，请稍后再试。", "Account busy refreshing or testing. Try again shortly.")
            return false
        }
        return true
    }

    private func moveAccounts(from offsets: IndexSet, to destination: Int) {
        guard accountEditMode == .active, !regionBusy, !accountsBusy, pendingTest == nil else { return }
        var order = regionalAccounts.map(\.id)
        order.move(fromOffsets: offsets, toOffset: destination)
        accountOrder = order
        UserDefaults.standard.set(order, forKey: orderKey)
    }

    private func lastTestAge(_ date: Date, at now: Date) -> String {
        let formatter = RelativeDateTimeFormatter()
        formatter.locale = locale
        formatter.unitsStyle = .abbreviated
        return formatter.localizedString(for: date, relativeTo: now)
    }

    private func accountSection(_ account: R25Account) -> some View {
        accountSummary(account, disabled: regionBusy || accountBusy(account.id) || accountEditMode == .active)
            .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                if !regionBusy && !accountsBusy && pendingTest == nil && accountEditMode != .active {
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
    }

    private var regionalModels: [LLMModel] {
        guard !regionalAccounts.isEmpty else { return [] }
        var byID: [String: LLMModel] = [:]
        for entry in store.entries(for: R26Pool.instanceID(region)) where validModelID(entry.model.id) {
            byID[entry.model.id] = entry.model
        }
        for account in regionalAccounts {
            for model in catalogs[account.id, default: []] {
                guard validModelID(model.id) else { continue }
                if var configured = byID[model.id] {
                    // Fresh catalog badges update metadata without replacing local model edits.
                    configured.workBuddyBadges = model.workBuddyBadges
                    byID[model.id] = configured
                } else {
                    byID[model.id] = model
                }
            }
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
                if let directoryTask {
                    ProgressView().compatControlSize(.small).frame(minWidth: 44, minHeight: 44)
                    Button(AppLocalized("Cancel")) { directoryTask.cancel() }
                        .buttonStyle(.borderless).frame(minHeight: 44)
                } else {
                    Button(action: refreshDirectories) {
                        Image(systemName: CompatSymbol.resolve("arrow.clockwise"))
                            .font(.body.weight(.semibold))
                            .frame(minWidth: 44, minHeight: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.borderless)
                    .accessibilityLabel(t("刷新模型目录", "Refresh model catalogs"))
                    .accessibilityIdentifier("workbuddy-directory-refresh")
                    .disabled(regionalAccounts.isEmpty || regionBusy || accountsBusy || pendingTest != nil || accountEditMode == .active)
                }
            }.textCase(nil)
        } footer: {
            VStack(alignment: .leading, spacing: 4) {
                if let directoryFeedback {
                    Text(directoryFeedback.message)
                        .font(.footnote)
                        .foregroundStyle(directoryFeedback.isSuccess ? Color.green : Color.secondary)
                        .accessibilityIdentifier("workbuddy-directory-refresh-result")
                        .transition(.opacity)
                }

            }
            .animation(.default, value: directoryFeedback)
            .animation(.default, value: directoryTask != nil)
        }
    }

    private func regionalModelRow(_ model: LLMModel, entry: ModelEntry?) -> some View {
        R30ModelRow(model: model, entry: entry, catalogRegion: region, edit: {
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
                accountOrder = prefs.stringArray(forKey: orderKey) ?? []
                authorizedTests = loadTestAuthorizations()
                testModelChoice = prefs.string(forKey: preferenceKey + ".model") ?? "auto"
                testResults = [:]
                for account in regionalAccounts {
                    if let data = prefs.data(forKey: resultKey(account.id)),
                       let item = try? JSONDecoder().decode(TestResult.self, from: data),
                       item.authorizationVersion == account.authorizationVersion { testResults[account.id] = item }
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
                accounts.removeAll { $0.id == account.id }
                directoryFeedback = nil
                if accounts.isEmpty { hiddenModelsExpanded = false; accountEditMode = .inactive }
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
        accountHealth.clear(id)
        R26Pool.invalidateAccountMetadata(id)
        regionRefresh.invalidate(id)
        catalogs[id] = nil
        balances[id] = nil
        testResults[id] = nil
        UserDefaults.standard.removeObject(forKey: resultKey(id))
        legacyAuthorizations = legacyAuthorizations.filter { $0.key.accountID != id }
        authorizedTests = Set(loadTestAuthorizations().filter { $0.accountID != id })
        persistTestAuthorizations()
        catalogErrors[id] = nil
        balanceErrors[id] = nil
        attemptedAutoRefresh[id] = nil
    }

    private func loadCatalog(_ account: R25Account, force: Bool = false) async throws -> [LLMModel] {
        guard let live = await liveAccount(matching: account) else { throw CancellationError() }
        if !force, let cached = regionRefresh.cachedCatalog(for: live, freshOnly: true) {
            catalogs[live.id] = cached
            return cached
        }
        let fetched = try await R25Buddy.catalog(live)
        guard await liveAccount(matching: live) != nil else { throw CancellationError() }
        var seen: Set<String> = []
        let safe = fetched.filter { safeModel($0) && seen.insert($0.id).inserted }
        guard !safe.isEmpty else { throw R25Buddy.Failure.noModels }
        regionRefresh.storeCatalog(safe, for: live)
        catalogs[live.id] = safe
        R26Pool.recordCatalog(Set(safe.map(\.id)), accountID: live.id)
        return safe
    }

    private func startAutoMetadata() {
        guard start == "accounts", autoMetadata, !regionBusy, !accountsBusy,
              accountEditMode != .active, pendingTest == nil else { return }
        let candidates = regionalAccounts
        metadataTask = Task {
            defer { metadataTask = nil }
            for account in candidates {
                guard !Task.isCancelled, autoMetadata, regionRefresh.snapshot(for: region)?.isRefreshing != true else { return }
                if !accountBusy(account.id), R26Pool.isLocallyUsable(account, region: region) {
                    await refreshAccountMetadata(account)
                }
            }
        }
    }

    private func refreshAccountMetadata(_ account: R25Account) async {
        let id = account.id
        let now = ProcessInfo.processInfo.systemUptime
        if let last = attemptedAutoRefresh[id], now - last < 15 * 60 { return }
        attemptedAutoRefresh[id] = now
        await refreshCatalog(account, force: false)
        if Task.isCancelled { attemptedAutoRefresh[id] = nil; return }
        guard autoMetadata, regionRefresh.snapshot(for: region)?.isRefreshing != true else { return }
        await refreshBalance(account, force: false)
        if Task.isCancelled { attemptedAutoRefresh[id] = nil }
    }

    @discardableResult
    private func refreshCatalog(_ account: R25Account, force: Bool) async -> Bool {
        let id = account.id
        guard !Task.isCancelled, accountOperations[id] == nil else { return false }
        accountOperations[id] = testTask == nil ? .catalog : .testCatalog
        defer { accountOperations[id] = nil }
        do {
            _ = try await loadCatalog(account, force: force)
            catalogErrors[account.id] = nil
            return true
        } catch {
            if !(error is CancellationError), await liveAccount(matching: account) != nil {
                catalogErrors[id] = t("模型目录：", "Model catalog: ") + R25Buddy.userMessage(error)
            }
            return false
        }
    }

    private func refreshDirectories() {
        let candidates = regionalAccounts
        guard !regionBusy, !accountsBusy, !candidates.isEmpty else { return }
        directoryFeedback = nil
        directoryTask = Task {
            defer { directoryTask = nil }
            let complete = candidates.allSatisfy { catalogs[$0.id] != nil }
            let previous = complete ? Set(catalogs.values.flatMap { $0.map(\.id) }) : nil
            var succeeded = 0
            var failed = 0
            var skipped = 0
            for account in candidates {
                guard !Task.isCancelled else { break }
                guard R26Pool.isLocallyUsable(account, region: region) else { skipped += 1; continue }
                let loaded = await refreshCatalog(account, force: true)
                guard !Task.isCancelled else { break }
                if loaded { succeeded += 1 } else { failed += 1 }
            }
            withAnimation(.default) {
                if !Task.isCancelled && succeeded == candidates.count {
                    directoryFeedback = .models(before: previous, after: Set(catalogs.values.flatMap { $0.map(\.id) }))
                } else {
                    directoryFeedback = .directory(succeeded: succeeded, failed: failed, skipped: skipped, cancelled: Task.isCancelled)
                }
            }
        }
    }

    private func refreshBalance(_ account: R25Account, force: Bool) async {
        let id = account.id
        guard !account.isAPIKey, !Task.isCancelled, accountOperations[id] == nil else { return }
        accountOperations[id] = .balance
        defer { accountOperations[id] = nil }
        guard let live = await liveAccount(matching: account) else { return }
        if !force, let cached = regionRefresh.cachedBalance(for: live, freshOnly: true) {
            balances[id] = cached
            return
        }
        do {
            let reported = try await R25Buddy.balance(live)
            guard await liveAccount(matching: live) != nil else { return }
            let formatter = NumberFormatter()
            formatter.numberStyle = .decimal
            let amount = formatter.number(from: reported)?.doubleValue
            let value: String
            if let amount, amount.isFinite, amount >= 0, !containsCredential(reported, of: live) {
                value = reported
                R26Pool.recordBalance(amount, accountID: id)
            } else {
                value = t("不可用", "Unavailable")
            }
            balances[id] = value
            regionRefresh.storeBalance(value, for: live)
            balanceErrors[id] = nil
        } catch {
            if await liveAccount(matching: live) != nil { balanceErrors[id] = R25Buddy.userMessage(error) }
        }
    }

    private func testModels(for account: R25Account, catalog: [LLMModel]) -> [LLMModel] {
        var byID: [String: LLMModel] = [:]
        for entry in store.entries(for: R26Pool.instanceID(account.region))
        where !entry.isHidden && !entry.isUnavailableFromProvider && R26Pool.knownModel(entry.baseModel.id, accountID: account.id) {
            byID[entry.model.id] = entry.model
        }
        for model in catalog { byID[model.id] = model }
        return byID.values.filter { model in
            safeModel(model) && (model.modalityOverride ?? model.capabilities.supportedModalities).isSuperset(of: .textOnly)
        }.sorted { $0.id.localizedStandardCompare($1.id) == .orderedAscending }
    }

    private var preferenceKey: String { "r29.workbuddy.test." + region.rawValue }
    private var orderKey: String { "r31.workbuddy.accountOrder." + region.rawValue }
    private var authorizationKey: String { "r31.workbuddy.testAuthorization." + region.rawValue }
    private func resultKey(_ id: String) -> String { preferenceKey + ".result." + id }

    private var testTarget: R31TestPolicy.Target {
        // The selection remains persisted for Manual mode, but Smart and
        // Round Robin always follow the current regional chat model.
        R32PoolUIFeedback.testTarget(policy: policy, manualChoice: testModelChoice,
                                     lastModel: R29CreditMeter.shared.lastModel(in: region))
    }

    private var testTargetDescription: String {
        switch testTarget {
        case .exact(let id): return validModelID(id) && !regionalAccounts.contains(where: { containsCredential(id, of: $0) }) ? id : "—"
        case .freeOnly: return t("仅免费模型", "Free only")
        }
    }

    private func loadTestAuthorizations() -> Set<R31TestPolicy.Scope> {
        guard let data = UserDefaults.standard.data(forKey: authorizationKey),
              let scopes = try? JSONDecoder().decode(Set<R31TestPolicy.Scope>.self, from: data) else { return [] }
        return R31TestPolicy.durableScopes(scopes, region: region)
    }

    private func persistTestAuthorizations() {
        if let data = try? JSONEncoder().encode(R31TestPolicy.durableScopes(authorizedTests, region: region)) {
            UserDefaults.standard.set(data, forKey: authorizationKey)
        }
    }

    private func needsConfirmation(_ item: TestItem) -> Bool {
        var grants = authorizedTests
        if let legacy = legacyAuthorizations[item.scope], legacy.matchesAuthorization(of: item.account) {
            grants.insert(item.scope)
        }
        return R31TestPolicy.needsConfirmation(price: item.price, scope: item.scope, authorized: grants)
    }

    private func testWarning(_ plan: TestPlan) -> String {
        let models = Set(plan.items.map { $0.model.id }).sorted().joined(separator: ", ")
        let count = String(plan.items.count)
        return models + " · " + count + "\n" + t("这些轻量请求可能消耗积分。授权仅适用于本区、这些账号的当前授权和所列模型。授权后手动测试不再重复确认，可在号池设置撤销。旧账号的测试授权仅在当前页面有效。",
                                                     "These lightweight requests may cost credits. Approval covers only this region, these accounts’ current authorization, and the listed model(s). Revoke approval in pool settings. For legacy accounts it lasts only on this page.")
    }

    private func prepareTests(_ candidates: [R25Account], batch: Bool) {
        guard pendingTest == nil, accountEditMode != .active, !candidates.isEmpty, canStartTests else { return }
        let target = testTarget // Freeze Follow Chat before any suspension; never substitute another exact model.
        authorizedTests = loadTestAuthorizations()
        testingAccount = batch ? nil : candidates.first
        testTotal = candidates.count
        completedCount = 0
        sentCount = 0
        passedCount = 0
        failedCount = 0
        status = nil
        runTestTask {
            var ready: [TestItem] = [], billable: [TestItem] = []
            for candidate in candidates {
                guard !Task.isCancelled else { return }
                guard let account = await liveAccount(matching: candidate) else { completedCount += 1; continue }
                let catalog = await catalogForTest(account, force: batch)
                guard !Task.isCancelled else { return }
                let available = testModels(for: account, catalog: catalog ?? regionRefresh.cachedCatalog(for: account) ?? [])
                let prices = Dictionary((catalog ?? []).map { ($0.id, R31TestPolicy.Price(reportedFree: $0.subscriptionZeroRate)) },
                                        uniquingKeysWith: { _, _ in .unknown })
                guard let modelID = R31TestPolicy.chooseModel(target: target, available: available.map(\.id), prices: prices),
                      let model = available.first(where: { $0.id == modelID }) else {
                    await refreshBalance(account, force: true)
                    completedCount += 1
                    continue
                }
                let item = TestItem(account: account, model: model, price: prices[model.id] ?? .unknown)
                if needsConfirmation(item) { billable.append(item) } else { ready.append(item) }
            }
            await sendTests(ready)
            guard !Task.isCancelled else { return }
            if billable.isEmpty { finishTestSummary(batch: batch) }
            else {
                pendingTest = TestPlan(items: billable, batch: batch)
                confirmingBatch = true
            }
        }
    }

    private var canStartTests: Bool {
        !regionBusy && !accountsBusy && !readingImport && !Self.activeTestRegions.contains(region)
    }

    private func runTestTask(_ operation: @escaping @MainActor () async -> Void) {
        Self.activeTestRegions.insert(region)
        testTask = Task {
            defer {
                Self.activeTestRegions.remove(region)
                testTask = nil
            }
            await operation()
            if Task.isCancelled { status = t("测试已停止。", "Testing stopped.") }
        }
    }

    private func cancelTestConfirmation() {
        guard let plan = pendingTest else { return }
        pendingTest = nil
        if plan.batch { finishTestSummary(batch: true) }
        else { status = t("已取消，未发送测试。", "Cancelled. No test sent.") }
    }

    private func approveTests(_ plan: TestPlan) {
        pendingTest = nil
        guard canStartTests else { finishTestSummary(batch: plan.batch); return }
        status = nil
        authorizedTests = loadTestAuthorizations()
        runTestTask {
            var approved: [TestItem] = []
            for item in plan.items {
                guard !Task.isCancelled else { return }
                guard await liveAccount(matching: item.account) != nil else { completedCount += 1; continue }
                if item.scope.authorizationVersion == nil { legacyAuthorizations[item.scope] = item.account }
                else { authorizedTests.insert(item.scope) }
                approved.append(item)
            }
            persistTestAuthorizations()
            await sendTests(approved)
            if !Task.isCancelled { finishTestSummary(batch: plan.batch) }
        }
    }

    private func liveAccount(matching expected: R25Account) async -> R25Account? {
        guard !Task.isCancelled, let current = try? await R25Vault.shared.accounts().first(where: { $0.id == expected.id }),
              !Task.isCancelled, current.matchesAuthorization(of: expected), R26Pool.isLocallyUsable(current, region: region) else { return nil }
        return current
    }

    private func catalogForTest(_ account: R25Account, force: Bool) async -> [LLMModel]? {
        guard !Task.isCancelled, !accountBusy(account.id) else { return nil }
        accountOperations[account.id] = .testCatalog
        defer { accountOperations[account.id] = nil }
        do {
            let catalog = try await loadCatalog(account, force: force || account.authorizationVersion == nil)
            catalogErrors[account.id] = nil
            return catalog
        } catch {
            if !(error is CancellationError), await liveAccount(matching: account) != nil {
                catalogErrors[account.id] = t("模型目录：", "Model catalog: ") + R25Buddy.userMessage(error)
            }
            return nil
        }
    }

    private func sendTests(_ items: [TestItem]) async {
        for item in items {
            guard !Task.isCancelled else { return }
            defer { if !Task.isCancelled { completedCount += 1 } }
            guard let account = await liveAccount(matching: item.account) else { continue }
            // A stale price is not a free price. Do not send if the current directory no longer proves it.
            if item.price == .free {
                let cached = regionRefresh.cachedCatalog(for: account, freshOnly: true)
                // Large batches can evict early catalog entries. Recheck evicted pricing rather than guessing.
                let currentCatalog: [LLMModel]?
                if let cached { currentCatalog = cached }
                else { currentCatalog = await catalogForTest(account, force: true) }
                guard currentCatalog?.contains(where: { $0.id == item.model.id && $0.subscriptionZeroRate == true }) == true else {
                    await refreshBalance(account, force: true)
                    continue
                }
            }
            guard !needsConfirmation(item), !Task.isCancelled, !accountBusy(account.id) else { continue }
            sentCount += 1
            let testStarted = Date()
            let result = await testAccount(account, model: item.model)
            guard !Task.isCancelled else { return }
            if let result, await liveAccount(matching: account) != nil {
                testResults[account.id] = result
                if result.passed {
                    accountHealth.clear(account.id, started: testStarted)
                    passedCount += 1
                } else { failedCount += 1 }
                if let data = try? JSONEncoder().encode(result) { UserDefaults.standard.set(data, forKey: resultKey(account.id)) }
            }
            await refreshBalance(account, force: true)
        }
    }

    private func finishTestSummary(batch: Bool) {
        if batch {
            status = R32PoolUIFeedback.testSummary(passed: passedCount, failed: failedCount, skipped: testTotal - sentCount)
        } else if sentCount == 0 {
            status = t("未发送测试。请选择账号支持的模型；仅免费模式要求目录明确标为免费。",
                       "No test sent. Choose a supported model. Free-only mode requires an explicitly free catalog model.")
        }
    }

    private func testAccount(_ account: R25Account, model: LLMModel) async -> TestResult? {
        let id = account.id
        guard !Task.isCancelled, accountOperations[id] == nil else { return nil }
        defer { accountOperations[id] = nil }
        accountOperations[id] = .testModel
        do {
            try Task.checkCancellation()
            // Fixed route; no publishing, pool allocation, transcript, or session binding.
            let provider = OpenAIProvider(apiKey: "", model: model, customBaseURL: R25Buddy.base(account.region), appendV1Suffix: false)
            provider.providerInstanceId = R25Buddy.instanceID(account)
            provider.subscriptionTestAccount = account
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
                return TestResult(passed: false, message: t("模型未返回文字", "No text returned by model"), modelID: model.id,
                                  maxOutputTokens: QuickTestTextSample.subscriptionOutputBudget, authorizationVersion: account.authorizationVersion)
            }
            return TestResult(passed: true, message: t("测试通过 · ", "Test passed · ") + String(format: "%.1f s", elapsed), modelID: model.id,
                              maxOutputTokens: QuickTestTextSample.subscriptionOutputBudget, authorizationVersion: account.authorizationVersion)
        } catch {
            guard !Task.isCancelled, !(error is CancellationError) else { return nil }
            return TestResult(passed: false, message: t("模型请求失败", "Model request failed"), reason: R25Buddy.userMessage(error), modelID: model.id,
                              maxOutputTokens: QuickTestTextSample.subscriptionOutputBudget, authorizationVersion: account.authorizationVersion)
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
