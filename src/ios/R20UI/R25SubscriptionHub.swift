import SwiftUI

struct R25SubscriptionHub: View {
    var body: some View {
        Form {
            Section {
                NavigationLink(value: SettingsDestination.subscriptionAccounts) {
                    Label(AppLocalized("WorkBuddy Accounts"), systemImage: "person.crop.circle")
                }
                NavigationLink(value: SettingsDestination.localGateway) {
                    Label(AppLocalized("Local API Gateway"), systemImage: "network")
                }
            } footer: {
                Text(AppLocalized("Minis chats connect directly. Start the gateway only to share selected models with other clients."))
            }
            Section {
                NavigationLink(value: SettingsDestination.modelGroups) {
                    Label(AppLocalized("Model Groups"), systemImage: "square.stack.3d.up")
                }
                NavigationLink(value: SettingsDestination.usage) {
                    Label(AppLocalized("Token Usage"), systemImage: "chart.line.uptrend.xyaxis")
                }
            }
        }
        .navigationTitle(AppLocalized("Subscriptions & Gateway"))
        .navigationBarTitleDisplayMode(.inline)
    }
}
