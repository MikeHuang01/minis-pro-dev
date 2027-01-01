import SwiftUI

/// A value-only row in the native providers list. The settings
/// stack creates the account screen only after the user follows a link.
struct R26SubscriptionRegionLink: View {
    let region: R25Region

    fileprivate static func title(for region: R25Region) -> String {
        region == .cn
            ? R20UIStrings.text("国内版", "China")
            : R20UIStrings.text("国际版", "Global")
    }

    var body: some View {
        NavigationLink(value: SettingsDestination.regionalSubscription(region: region)) {
            Label("WorkBuddy · " + Self.title(for: region),
                  systemImage: CompatSymbol.resolve(region == .cn ? "person.crop.circle" : "globe"))
        }
        .accessibilityIdentifier("subscriptions.region.\(region.rawValue)")
    }
}

/// Isolate listener updates from the provider list and its edit state.
struct R27GatewayLink: View {
    @ObservedObject private var gateway = R25GatewayController.shared

    var body: some View {
        NavigationLink(value: SettingsDestination.localGateway) {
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
