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
    @State private var providerShortcut: R26ProviderShortcut?

    var body: some View {
        List {
            subscriptionsSection
            commonProvidersSection
            gatewaySection
            accountActionsSection
        }
        .compatInsetGroupedList()
        .navigationTitle(R20UIStrings.text("订阅与网关", "Subscriptions & Gateway"))
        .navigationBarTitleDisplayMode(.inline)
        .sheet(item: $providerShortcut) { shortcut in
            CompatNavigationStack {
                AddProviderView(shortcut: shortcut)
            }
        }
    }

    private var subscriptionsSection: some View {
        Section {
            ForEach(R25Region.allCases, id: \.self) { region in
                R26SubscriptionRegionLink(region: region)
            }
        } header: {
            Text(R20UIStrings.text("订阅", "Subscriptions"))
        }
    }

    private var accountActionsSection: some View {
        Section {
            regionalAction(.add, title: R20UIStrings.text("添加账号", "Add Account"), icon: "key")
            // Import determines the region from each record, not from this default route value.
            NavigationLink(value: SettingsDestination.regionalSubscription(region: .cn, start: .import)) {
                Label(R20UIStrings.text("导入账号", "Import Accounts"),
                      systemImage: CompatSymbol.resolve("square.and.arrow.down"))
            }
            .accessibilityIdentifier("subscriptions.import")
            regionalAction(.export, title: R20UIStrings.text("导出账号", "Export Accounts"), icon: "square.and.arrow.up")
        } header: {
            Text(R20UIStrings.text("WorkBuddy 账号操作", "WorkBuddy Account Actions"))
        }
    }

    private func regionalAction(_ start: R26SubscriptionStart, title: String, icon: String) -> some View {
        Menu {
            ForEach(R25Region.allCases, id: \.self) { region in
                Button(R26SubscriptionRegionLink.title(for: region)) {
                    openRegionalAction(region, start)
                }
            }
        } label: {
            HStack {
                Label(title, systemImage: CompatSymbol.resolve(icon))
                Spacer()
                Image(systemName: CompatSymbol.resolve("chevron.up.chevron.down"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
            }
            .contentShape(Rectangle())
        }
        .accessibilityIdentifier("subscriptions.\(start.rawValue)")
    }

    private var commonProvidersSection: some View {
        Section {
            ForEach(R26ProviderShortcut.allCases) { shortcut in
                Button { providerShortcut = shortcut } label: {
                    Label {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(shortcut.title).foregroundStyle(.primary)
                            Text(shortcut.subtitle).font(.caption).foregroundStyle(.secondary)
                        }
                    } icon: {
                        Image(systemName: CompatSymbol.resolve(shortcut.credential == .oauth ? "person.crop.circle" : "key"))
                    }
                }
                .accessibilityIdentifier("subscriptions.provider.\(shortcut.rawValue)")
            }
        } header: {
            Text(R20UIStrings.text("常用服务", "Common Providers"))
        } footer: {
            Text(R20UIStrings.text("账号授权使用服务商的登录流程；API Key 需从服务商的开发者平台获取，不等同于订阅登录。",
                                   "Account authorization uses the provider’s sign-in flow. API keys come from its developer platform and do not sign you in to a subscription."))
        }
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
