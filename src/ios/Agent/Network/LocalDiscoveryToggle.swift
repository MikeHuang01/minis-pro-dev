import SwiftUI

/// [FEAT-261019-10] Settings › Network: whether `minis-bonjour` may find,
/// publish and reach Bonjour services. A row of its own in Settings, not a
/// page: it is one switch, and it does not depend on Network Routing.
///
/// [ios14] `.foregroundStyle` and `.background(_:in:)` are iOS 15/16; the
/// fork's deployment target is 14.0, so the row uses `foregroundColor` and
/// `compatBackground(_:in:)` instead. The look is unchanged.
struct LocalDiscoveryToggle: View {
    @ObservedObject private var hub = NetworkHub.shared

    var body: some View {
        Toggle(isOn: Binding(
            get: { hub.settings.bonjourEnabled },
            set: { on in hub.update { $0.bonjourEnabled = on } })) {
            Label {
                Text("Local Discovery")
            } icon: {
                #if os(macOS)
                NetworkIcon(symbol: "dot.radiowaves.left.and.right", color: Color(UIColor.systemTeal))
                #else
                SettingsRowIcon(symbol: "dot.radiowaves.left.and.right", color: Color(UIColor.systemTeal))
                #endif
            }
            #if os(iOS)
            // Match SettingsRowButtonStyle without adding 22 pt to the switch.
            .font(.body)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.vertical, 11)
            #endif
        }
        #if os(iOS)
        .padding(.horizontal, 16)
        #endif
        .accessibilityHint(Self.explanation)
    }

    static var explanation: Text {
        Text("Lets programs in the shell find and reach Bonjour devices nearby (minis-bonjour). Off: they cannot browse, publish or connect.")
    }
}

/// The 21pt white-on-colour circle the rest of Settings uses (`settingsRow` in
/// SettingsSheet, `settingsIcon` in CloudSyncSettingsView), so these pages
/// look like the Settings rows that open them.
struct NetworkIcon: View {
    let symbol: String
    let color: Color

    var body: some View {
        Image(systemName: symbol)
            .font(.system(size: 9))
            .foregroundColor(.white)
            .frame(width: 21, height: 21)
            .compatBackground(color, in: Circle())
    }
}
