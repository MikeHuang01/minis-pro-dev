import SwiftUI

struct ProviderSettingsLink<Content: View>: View {
    let action: () -> Void
    let label: Content
    init(action: @escaping () -> Void, @ViewBuilder label: () -> Content) {
        self.action = action
        self.label = label()
    }
    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                label.frame(maxWidth: .infinity, alignment: .leading)
                Image(systemName: "chevron.right").font(.caption.weight(.semibold))
                    .foregroundStyle(.tertiary).accessibilityHidden(true)
            }.foregroundColor(.primary).contentShape(Rectangle())
        }
    }
}

struct R26SubscriptionRegionLink: View {
    let region: R25Region
    let accountCount: Int?
    let modelCount: Int
    let instanceEnabled: Bool
    let onNavigate: (SettingsDestination) -> Void
    @ObservedObject private var refresh = R28RegionRefresh.shared
    @State private var members = 0

    static func title(for region: R25Region) -> String {
        "WorkBuddy · " + (region == .cn ? R20UIStrings.text("国内版", "China") : R20UIStrings.text("国际版", "Global"))
    }

    static func isActive(enabled: Bool, members: Int, modelCount: Int) -> Bool {
        enabled && members > 0 && modelCount > 0
    }

    var body: some View {
        let snapshot = accountCount == 0 ? nil : refresh.snapshot(for: region)
        let modelCount = accountCount == 0 ? 0 : self.modelCount
        let total = accountCount.map { "/" + String($0) } ?? ""
        ProviderSettingsLink { onNavigate(.regionalSubscription(region: region)) } label: {
            HStack(spacing: 12) {
                Circle().fill(Self.isActive(enabled: instanceEnabled, members: members, modelCount: modelCount)
                    ? Color.green : Color(UIColor.quaternaryLabel))
                    .frame(width: 8, height: 8)
                VStack(alignment: .leading, spacing: 2) {
                    Text(Self.title(for: region)).font(.body.weight(.medium))
                    Text(R20UIStrings.text("订阅账号 · 已入池 \(members)\(total)", "Subscription · In pool \(members)\(total)"))
                        .font(.caption).foregroundColor(.secondary)
                    if let snapshot {
                        Text(refreshSummary(snapshot)).font(.caption2).foregroundColor(.secondary)
                    } else {
                        Text(AppLocalized("\(modelCount) models")).font(.caption2).foregroundColor(Color(UIColor.tertiaryLabel))
                    }
                }
                Spacer(minLength: 0)
                if snapshot?.isRefreshing == true { ProgressView().controlSize(.small) }
            }.padding(.vertical, 2)
        }
        .onAppear { members = R26Pool.members(region).count }
        .compatSwipeActions(edge: .trailing, allowsFullSwipe: true) {
            CompatSwipeAction(R20UIStrings.text("全部刷新", "Refresh All"), systemImage: "arrow.clockwise", tint: .blue) {
                refresh.start(region)
            }
        }
        .accessibilityIdentifier("subscriptions.region.\(region.rawValue)")
    }

    private func refreshSummary(_ s: R28RegionRefresh.Snapshot) -> String {
        if s.failedToLoadAccounts { return R20UIStrings.text("账号读取失败", "Could not read accounts") }
        if s.isRefreshing { return R20UIStrings.text("正在刷新 \(s.completed)/\(s.total)", "Refreshing \(s.completed)/\(s.total)") }
        let count = AppLocalized("\(modelCount) models")
        if s.total == 0 { return R20UIStrings.text("尚未添加账号", "No accounts added") }
        return count + " · " + (s.failed > 0 ? R20UIStrings.text("\(s.failed) 项刷新失败", "\(s.failed) updates failed") : R20UIStrings.text("已刷新", "Updated"))
    }
}

struct R27GatewayLink: View {
    let onNavigate: (SettingsDestination) -> Void
    @ObservedObject private var gateway = R25GatewayController.shared
    var body: some View {
        ProviderSettingsLink { onNavigate(.localGateway) } label: {
            HStack {
                Label(R20UIStrings.text("本地 API 网关", "Local API Gateway"), systemImage: "network")
                Spacer()
                Text(gateway.running ? R20UIStrings.text("运行中", "Running") :
                    (gateway.enabled ? R20UIStrings.text("未启动", "Stopped") : R20UIStrings.text("关闭", "Off")))
                    .foregroundColor(.secondary).font(.subheadline)
            }
        }
    }
}
