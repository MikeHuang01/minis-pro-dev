import SwiftUI

enum R26SubscriptionStart: String, Hashable {
    case accounts, add, `import`, export
}

/// A value-only row shared by the hub and the providers list. The settings
/// stack creates the account screen only after the user follows a link.
struct R26SubscriptionRegionLink: View {
    let region: R25Region

    fileprivate static func title(for region: R25Region) -> String {
        region == .cn
            ? R20UIStrings.text("国内版", "China")
            : R20UIStrings.text("国际版", "Global")
    }

    var body: some View {
        NavigationLink(value: SettingsDestination.regionalSubscription(region: region, start: .accounts)) {
            Label("WorkBuddy · " + Self.title(for: region),
                  systemImage: CompatSymbol.resolve(region == .cn ? "person.crop.circle" : "globe"))
        }
        .accessibilityIdentifier("subscriptions.region.\(region.rawValue)")
    }
}

struct R25SubscriptionHub: View {
    let openRegionalAction: (R25Region, R26SubscriptionStart) -> Void
    // The system Label anchors its symbol to the first line. Keep the native
    // title column and move only the glyph by half the subtitle line + gap.
    @ScaledMetric(relativeTo: .caption) private var subtitleLine: CGFloat = 14
    @State private var providerShortcut: R26ProviderShortcut?
    @State private var importing = false
    @State private var exporting = false
    @State private var add = false
    @State private var transferMode: R27ProviderTransfer.Mode?

    var body: some View {
        List {
            Section {
                ForEach(R25Region.allCases, id: \.self) { region in
                    R26SubscriptionRegionLink(region: region)
                }
                ForEach(R26ProviderShortcut.allCases) { shortcut in
                    Button { providerShortcut = shortcut } label: {
                        Label {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(shortcut.title).foregroundColor(Color(uiColor: .label))
                                Text(R20UIStrings.text("账号授权", "Account authorization"))
                                    .font(.caption).foregroundColor(Color(uiColor: .secondaryLabel))
                            }
                        } icon: {
                            Image(systemName: CompatSymbol.resolve("person.crop.circle"))
                                .foregroundColor(.accentColor)
                                .offset(y: (subtitleLine + 2) / 2)
                        }
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("subscriptions.provider.\(shortcut.rawValue)")
                }
            } header: { Text(R20UIStrings.text("常用订阅服务", "Subscription services")) }
            gatewaySection
            Section {
                action(R20UIStrings.text("添加账号", "Add Account"), "person.badge.plus") { add = true }
                action(R20UIStrings.text("导入", "Import"), "square.and.arrow.down") { importing = true }
                action(R20UIStrings.text("导出", "Export"), "square.and.arrow.up") { exporting = true }
            } footer: {
                Text(R20UIStrings.text("支持 WorkBuddy 迁移文件和 Minis 服务商配置。API Key 请在 AI 服务商中添加。", "Supports WorkBuddy transfers and Minis provider files. Manage API keys in AI Providers."))
            }
        }
        .compatInsetGroupedList()
        .navigationTitle(R20UIStrings.text("订阅与网关", "Subscriptions & Gateway"))
        .navigationBarTitleDisplayMode(.inline)
        .confirmationDialog(R20UIStrings.text("添加账号", "Add account"), isPresented: $add, titleVisibility: .visible) {
            ForEach(R25Region.allCases, id: \.self) { region in
                Button("WorkBuddy · " + R26SubscriptionRegionLink.title(for: region)) { openRegionalAction(region, .add) }
            }
            ForEach(R26ProviderShortcut.allCases) { item in
                Button(item.title) { providerShortcut = item }
            }
        }
        .confirmationDialog(R20UIStrings.text("导入文件类型", "Import format"), isPresented: $importing, titleVisibility: .visible) {
            Button(R20UIStrings.text("WorkBuddy 账号", "WorkBuddy accounts")) { openRegionalAction(.cn, .import) }
            Button(R20UIStrings.text("Minis 服务商配置", "Minis provider configuration")) { presentTransfer(.importFile) }
        }
        .confirmationDialog(R20UIStrings.text("选择导出内容", "Export"), isPresented: $exporting, titleVisibility: .visible) {
            ForEach(R25Region.allCases, id: \.self) { region in
                Button("WorkBuddy · " + R26SubscriptionRegionLink.title(for: region)) { openRegionalAction(region, .export) }
            }
            Button(R20UIStrings.text("Minis 服务商配置", "Minis provider configuration")) { presentTransfer(.exportFile) }
        }
        .sheet(item: $providerShortcut) { item in
            CompatNavigationStack { AddProviderView(shortcut: item) }
        }
        .sheet(item: $transferMode) { R27ProviderTransfer(mode: $0) }
    }

    private func action(_ title: String, _ icon: String, perform: @escaping () -> Void) -> some View {
        Button(action: perform) { Label(title, systemImage: CompatSymbol.resolve(icon)).foregroundColor(.accentColor) }
    }

    private func presentTransfer(_ mode: R27ProviderTransfer.Mode) {
        transferMode = mode
    }

    private var gatewaySection: some View {
        Section {
            NavigationLink(value: SettingsDestination.localGateway) {
                Label(R20UIStrings.text("本地 API 网关", "Local API Gateway"), systemImage: CompatSymbol.resolve("network"))
            }
        } footer: {
            Text(R20UIStrings.text("Minis 聊天直接连接服务商。仅在需要向其他客户端共享所选模型时启动网关。",
                                   "Minis chats connect directly to the provider. Start the gateway only to share selected models with other clients."))
        }
    }
}
