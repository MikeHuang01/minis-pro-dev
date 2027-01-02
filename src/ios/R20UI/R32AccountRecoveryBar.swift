import SwiftUI

/// Ephemeral UI context only. No history, credentials, or response body.
struct R32PoolFailure {
    let id = UUID()
    let session: String
    let generation: UInt64
    let region: R25Region
    let entryID: String
    let model: String
    let account: String
    var shortID: String { String(account.prefix(8)).uppercased() }

    @MainActor static func capture(_ error: Error, in vm: AIChatViewModel) -> Self? {
        guard let failure = error as? R25Buddy.Failure, failure == .unauthorized || failure == .expired,
              let session = vm.sessionId, !session.isEmpty, !vm.isHelper, !vm.r20WillUsePrivateStorage,
              vm.remoteDeviceId == nil, vm.sessionSource != "shortcut",
              let entryID = vm.r32AttemptEntryID, let entry = ProviderConfigStore.shared.entry(for: entryID),
              let region = R26Pool.region(entry.providerInstanceId),
              let account = R26Pool.current(region, sessionID: session) else { return nil }
        return Self(session: session, generation: vm.sessionGeneration, region: region,
                    entryID: entryID, model: entry.model.id, account: account)
    }

    @MainActor func isCurrent(in vm: AIChatViewModel) -> Bool {
        guard vm.r32PoolFailure?.id == id, vm.sessionId == session, vm.sessionGeneration == generation,
              !vm.isProcessing, !vm.isCompacting, !vm.isLoadingSession, !vm.isHelper,
              !vm.r20WillUsePrivateStorage, vm.remoteDeviceId == nil, vm.sessionSource != "shortcut",
              vm.pendingMessageSaveFailure == nil, vm.pendingMessagePartsUpdateForCurrentSession == nil,
              vm.pendingR20ToolBatch == nil, !vm.isRetryingR20ToolBatchSave,
              let entry = vm.resolveCurrentEntry(), entry.id == entryID, entry.model.id == model,
              R26Pool.region(entry.providerInstanceId) == region else { return false }
        return R26Pool.current(region, sessionID: session) == account
    }
}

@MainActor struct R32AccountRecoveryBar: View {
    @ObservedObject var vm: AIChatViewModel
    let issue: R32PoolFailure
    @State private var showing = false
    @State private var displayName: String?

    var body: some View {
        HStack(spacing: 10) {
            Button { showing = true } label: {
                Label((displayName ?? issue.shortID) + R20UIStrings.text(" · 授权失败，换号", " · Authorization failed, change"),
                      systemImage: "person.crop.circle.badge.exclamationmark")
                    .font(.subheadline.weight(.medium)).frame(minHeight: 44)
            }
            Spacer()
            Button { vm.r32PoolFailure = nil } label: {
                Image(systemName: "xmark").frame(width: 44, height: 44).contentShape(Rectangle())
            }.foregroundStyle(.secondary).accessibilityLabel(R20UIStrings.text("关闭", "Dismiss"))
        }
        .padding(.leading, 14).background(Color.orange.opacity(0.1))
        .task(id: issue.id) {
            if let row = try? await R25Vault.shared.accounts().first(where: { $0.id == issue.account }),
               !Task.isCancelled, issue.isCurrent(in: vm) { displayName = R25AccountsView.accountLabel(row) }
        }
        .sheet(isPresented: $showing) {
            R32RecoverySheet(vm: vm, issue: issue)
        }
    }
}

@MainActor private struct R32RecoverySheet: View {
    struct Choice: Identifiable {
        let id: String
        let label: String
        let version: UUID?
    }
    @ObservedObject var vm: AIChatViewModel
    let issue: R32PoolFailure
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var phase
    @State private var choices: [Choice] = []
    @State private var current = ""
    @State private var status: String?
    @State private var busy = true
    @State private var selection: Choice?
    @State private var confirmed: Choice?

    var body: some View {
        NavigationStack {
            List {
                Section {
                    LabeledContent(R20UIStrings.text("当前账号", "Current account"), value: current)
                    LabeledContent(R20UIStrings.text("模型", "Model"), value: issue.model)
                } footer: {
                    Text(R20UIStrings.text("可以先在账号池更新原账号授权。更换仅影响本会话，不会自动发送消息或重新执行工具。", "You can renew the original account in the pool. Changing this chat’s account does not send messages or rerun tools."))
                }
                Section(R20UIStrings.text("可选账号", "Available accounts")) {
                    if busy { ProgressView() }
                    if let status { Text(status).font(.footnote).foregroundStyle(.secondary) }
                    ForEach(choices) { choice in
                        Button(choice.label) { selection = choice }.disabled(busy)
                    }
                }
            }
            .navigationTitle(R20UIStrings.text("更换会话账号", "Change chat account"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) {
                Button(R20UIStrings.text("取消", "Cancel")) { dismiss() }.disabled(confirmed != nil)
            } }
            .interactiveDismissDisabled(confirmed != nil)
            .alert(item: $selection) { choice in
                Alert(title: Text(R20UIStrings.text("确认更换账号？", "Change account?")),
                      message: Text(choice.label + "\n" + R20UIStrings.text("下次发送时，会话历史和工具结果可能随请求发给该账号，按实际模型计费。请先核对已完成的操作。", "Future requests may send chat history and tool results to this account. Model charges may apply. Check completed actions before continuing.")),
                      primaryButton: .default(Text(R20UIStrings.text("确认更换", "Change"))) { busy = true; confirmed = choice },
                      secondaryButton: .cancel())
            }
            .task(id: confirmed?.id) {
                if let confirmed { await replace(with: confirmed) } else if status == nil { await load() }
            }
        }
    }

    private var valid: Bool {
        !Task.isCancelled && phase == .active && issue.isCurrent(in: vm) &&
        !R26Pool.hasPendingReservation(region: issue.region, sessionID: issue.session)
    }

    private func load() async {
        defer { busy = false }
        do {
            guard await ChatStore.shared.sessionExists(id: issue.session) else { throw CancellationError() }
            let rows = try await R25Vault.shared.accounts()
            guard valid else { throw CancellationError() }
            current = rows.first { $0.id == issue.account }.map { R25AccountsView.accountLabel($0) } ?? "—"
            let manual = R26Pool.policy(issue.region) == .manual
            let members = R26Pool.members(issue.region)
            choices = rows.compactMap { row -> Choice? in
                guard row.id != issue.account, members.contains(row.id),
                      !manual || row.id == R26Pool.preferred(issue.region),
                      R26Pool.isLocallyUsable(row, region: issue.region),
                      R26Pool.knownModel(issue.model, accountID: row.id) else { return nil }
                return Choice(id: row.id, label: R25AccountsView.accountLabel(row), version: row.authorizationVersion)
            }
            if choices.isEmpty {
                status = manual ? R20UIStrings.text("请先在账号池手动选择另一个支持当前模型的首选账号。", "Choose another eligible manual account in the pool first.")
                    : R20UIStrings.text("暂无其他支持当前模型的入池账号，请检查授权和模型目录。", "No other eligible account. Check authorization and the model catalog.")
            }
        } catch { status = R20UIStrings.text("暂时无法读取此会话的可用账号。", "Accounts unavailable for this chat.") }
    }

    private func replace(with choice: Choice) async {
        do {
            guard valid, await ChatStore.shared.sessionExists(id: issue.session),
                  let row = try await R25Vault.shared.accounts().first(where: { $0.id == choice.id }),
                  row.authorizationVersion == choice.version, R25AccountsView.accountLabel(row) == choice.label,
                  valid else { throw CancellationError() }
            try await R26Pool.rebindAfterAuthorizationFailure(choice.id, expectedBoundAccountID: issue.account,
                region: issue.region, modelID: issue.model, sessionID: issue.session, expectedAuthorization: row,
                stillCurrent: { valid })
            guard vm.r32PoolFailure?.id == issue.id else { return }
            vm.idleSummaryTask?.cancel()
            vm.transientNotice = R20UIStrings.text("已更换账号，未自动重试。请核对工具结果后继续。", "Account changed. No automatic retry. Review tool results before continuing.")
            dismiss()
            vm.r32PoolFailure = nil
        } catch {
            guard !Task.isCancelled else { return }
            choices = []
            busy = false
            status = R20UIStrings.text("账号或会话状态已变化，未更换。请关闭后重新选择。", "Account or conversation changed. Reopen to choose again.")
            confirmed = nil
        }
    }
}

@MainActor struct R33PoolRecoveryToggle: View {
    let region: R25Region
    @State private var confirming = false
    @State private var enabled = false

    var body: some View {
        Toggle(R20UIStrings.text("授权失效时自动换号", "Switch accounts on authorization failure"), isOn: Binding(
            get: { enabled }, set: { value in
                if value { confirming = true }
                else { R26Pool.setRecovery(false, region: region); enabled = false }
            }))
        .onAppear { enabled = R26Pool.recoveryEnabled(region) }
        .alert(R20UIStrings.text("允许本区自动换号？", "Allow automatic switching in this region?"), isPresented: $confirming) {
            Button(AppLocalized("Cancel"), role: .cancel) {}
            Button(R20UIStrings.text("允许", "Allow")) {
                R26Pool.setRecovery(true, region: region)
                enabled = R26Pool.recoveryEnabled(region)
            }
        } message: {
            Text(R20UIStrings.text("普通会话授权失效时，当前请求和历史可能发给本区其他入池账号，并可能消耗积分。没有可用账号后，分组会尝试其他模型。",
                                   "If authorization fails, ordinary chats may send the request and history to other enrolled accounts in this region and spend credits. Groups can then try another model if none remain."))
        }
    }
}
