import SwiftUI

/// Only mounted for normal local conversations. No credentials or history in view state.
@MainActor struct R26SessionAccountRow: View {
    let region: R25Region
    let modelID: String
    let sessionID: String
    @State private var labels: [String: String] = [:]
    @State private var bound: String?
    @State private var busy = false
    @State private var message: String?

    var body: some View {
        Group {
            if let id = bound, R26Pool.members(region).contains(id) {
                LabeledContent(R20UIStrings.text("本会话账号", "Conversation account")) {
                    Text(verbatim: labels[id] ?? String(id.prefix(8)).uppercased())
                }
                if let amount = R26Pool.balance(id) {
                    LabeledContent(R20UIStrings.text("上次查询积分", "Last reported credits"), value: amount.formatted())
                }
            } else {
                Menu {
                    ForEach(labels.keys.sorted(), id: \.self) { id in
                        Button(labels[id] ?? "—") { choose(id) }
                    }
                } label: {
                    LabeledContent(R20UIStrings.text("本会话账号", "Conversation account"),
                        value: bound == nil ? R26Pool.policy(region).localizedTitle : R20UIStrings.text("重新选择", "Choose again"))
                }.disabled(busy || labels.isEmpty)
                if bound != nil {
                    Button(R20UIStrings.text("解除已撤销的绑定", "Clear revoked binding")) {
                        if R26Pool.clearRevokedBinding(region, sessionID: sessionID) { bound = nil }
                    }.disabled(busy)
                }
            }
            if let message { Text(message).font(.footnote).foregroundStyle(.secondary) }
        }
        .task(id: sessionID) {
            bound = R26Pool.current(region, sessionID: sessionID)
            do {
                let accounts = try await R25Vault.shared.accounts()
                guard !Task.isCancelled else { return }
                let members = R26Pool.members(region)
                labels = Dictionary(uniqueKeysWithValues: accounts.filter {
                    members.contains($0.id) && R26Pool.isLocallyUsable($0, region: region)
                }.map { ($0.id, R25AccountsView.accountLabel($0)) })
            } catch { message = R20UIStrings.text("无法读取本机账号。", "Cannot read local accounts.") }
        }
    }

    private func choose(_ id: String) {
        guard !busy else { return }
        busy = true
        Task {
            defer { busy = false }
            do {
                try await R26Pool.bindManually(id, region: region, modelID: modelID, sessionID: sessionID)
                bound = id
                message = nil
            } catch let failure as R26Pool.Failure { message = failure.errorDescription }
            catch { message = R20UIStrings.text("无法选择此账号。", "Cannot select this account.") }
        }
    }
}
