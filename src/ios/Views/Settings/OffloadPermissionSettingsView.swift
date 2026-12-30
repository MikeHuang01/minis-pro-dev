import SwiftUI

/// Settings → Permissions.
///
/// [T-permission-v2] Rebuilt around the three-part model from the spec:
///   1. a global **approval mode** (Automatic / Manual / Allow All),
///   2. per-**action category** overrides (shell, file writes, browser, …),
///   3. the existing per-command **privacy** rows for `apple-*`,
/// Device probes and the root control live in Tools → Linux Acceleration.
struct OffloadPermissionSettingsView: View {
    @ObservedObject private var manager = OffloadPermissionManager.shared
    @ObservedObject private var configGate = MinisConfigPermissionStore.shared
    @ObservedObject private var correctionConsent = VoiceCorrectionCollectionConsent.shared
    @ObservedObject private var device = PermissionDeviceCapabilities.shared
    @ObservedObject private var voiceCatalog = BackgroundVoiceCatalog.shared
    @State private var showClearCorrectionConfirm = false
    @State private var correctionDataCleared = false
    /// [T-r9-background-hang] Drives the lazy, sheet-presented Background page.
    /// Only set when the user actually taps the row, so the destination view is
    /// never constructed as part of this page's first frame.
    @State private var isBackgroundSheetPresented = false
    var body: some View {
        List {
            Section(header: Text(LKey("Background"))) {
                // [T-r9-background-hang] R8 kept the visible `NavigationLink`
                // and the device still froze on tapping Background. A pushed
                // destination is built inside this page's NavigationStack/List
                // pass, so the destination's first-frame work competes with the
                // push transition. Present it in a `.sheet` with its OWN
                // `CompatNavigationStack` instead: the tap returns at once and
                // the subpage renders in an independent presentation. The row is
                // still visually a settings link (icon + native-looking chevron),
                // its title/back come from the destination's own nav bar, and the
                // destination is not constructed until `isBackgroundSheetPresented` flips.
                SettingsActionButton {
                    isBackgroundSheetPresented = true
                } label: {
                    HStack(spacing: 8) {
                        Label { Text(LKey("Background")) } icon: {
                            SettingsRowIcon(symbol: "location.circle.fill", classic: true)
                        }
                        if !voiceCatalog.isReadyForCurrentLanguage {
                            ProgressView().compatControlSize(.mini)
                                .accessibilityLabel(Text(AppLocalized("Loading…")))
                        }
                        Spacer()
                        // A Button has no native disclosure chevron, so draw the
                        // one the row used to inherit from NavigationLink.
                        Image(systemName: CompatSymbol.resolve("chevron.right"))
                            .font(.footnote.weight(.semibold))
                            .foregroundColor(Color(UIColor.tertiaryLabel))
                    }
                }
                .listRowInsets(EdgeInsets())
            }

            Section {
                Toggle(AppLocalized("Allow minis-config"), isOn: $configGate.enabled)
            } header: {
                Text(AppLocalized("Configuration Tool"))
            } footer: {
                Text(AppLocalized("When disabled, the agent cannot read or modify any settings via minis-config. The change history at Logs → Config Changes remains accessible. The agent will receive a permission_denied error and can guide you via deep links instead."))
            }

            approvalModeSection
            actionCategorySection

            Section(header: Text(LKey("Privacy"))) {
                ForEach(settingsCommands, id: \.name) { cmd in
                    CommandPermissionRow(command: cmd)
                }
            }

            Section {
                Toggle(AppLocalized("Collect voice correction data",
                              comment: "Permissions: toggle for voice-correction learning data collection"),
                       isOn: $correctionConsent.isEnabled)
                CompatRoleButton(.destructive) {
                    showClearCorrectionConfirm = true
                } label: {
                    Label(LKey("Clear Collected Data",
                                 comment: "Permissions: wipe voice-correction learning data"),
                          systemImage: CompatSymbol.resolve("trash"))
                }
            } header: {
                Text(AppLocalized("Voice Correction Learning"))
            } footer: {
                Text(AppLocalized("When enabled, your manual fixes to voice transcripts (original → corrected pairs), accepted/rejected AI corrections, and frequently typed terms are stored in a local on-device database to make future voice corrections smarter. Nothing is uploaded. Default is off; existing data stays until you clear it."))
            }
            .compatConfirmationDialog(
                AppLocalized("Clear all collected voice correction data?",
                       comment: "Permissions: confirm wipe of correction learning data"),
                isPresented: $showClearCorrectionConfirm,
                titleVisibility: .visible) {

                CompatAlertAction(AppLocalized("Clear All", comment: "Confirm clearing correction data"), role: .destructive) {
                    Task {
                        if let db = VoiceCorrectionDB.shared {
                            await db.clearTable("confusion_dictionary")
                            await db.clearTable("typed_vocabulary")
                            await db.clearTable("correction_events")
                        }
                        correctionDataCleared = true
                    }

                }
                CompatAlertAction(AppLocalized("Cancel", comment: "Cancel"), role: .cancel) {

                }
            }
            .compatAlert(AppLocalized("Voice correction data cleared",
                          comment: "Permissions: wipe done confirmation"),
                   isPresented: $correctionDataCleared) {

                CompatAlertAction(AppLocalized("OK")) {

                }
            }
        }
        .compatInsetGroupedList()
        .navigationTitle(LKey("Permissions"))
        .navigationBarTitleDisplayMode(.inline)
        // [T-r9-background-hang] Lazy, independent presentation of the
        // Background subpage. `isPresented:` with a plain builder means the
        // destination (EnhancedBackgroundSettingsView) is only constructed when
        // `isBackgroundSheetPresented` is true — never as a side effect of this page's
        // first frame. Its own CompatNavigationStack supplies the "Background"
        // title and a working back/Done affordance.
        .sheet(isPresented: $isBackgroundSheetPresented) {
            CompatNavigationStack {
                EnhancedBackgroundSettingsView()
                    // Explicit, discoverable dismiss for the sheet presentation
                    // (a sheet root has no natural back button; the subpage's own
                    // "Background" navigationTitle is still shown).
                    .toolbar {
                        ToolbarItem(placement: .compatTopBarTrailing) {
                            Button(AppLocalized("Done")) { isBackgroundSheetPresented = false }
                        }
                    }
            }
            .settingsNavigationResponse()
        }
        .toolbar {
            ToolbarItem(placement: .compatTopBarTrailing) {
                Button(AppLocalized("Allow All")) {
                    // [T-permission-v2] Was "Set All Bypass": flip the global
                    // mode instead of writing bypass into every row, and leave
                    // the blocked-level categories pinned to Ask Every Time.
                    manager.allowAllActions()
                    // The minis-config master switch is a separate store from
                    // OffloadPermissionManager (different subsystem) so its
                    // own setAllBypass doesn't touch it. Flip it on here so
                    // "Allow All" really does enable everything the user can
                    // see on this screen.
                    configGate.enabled = true
                }
            }
        }
        .onAppear {
            // The shared device probe already started asynchronously. Manual
            // refresh lives in Tools > Linux Acceleration, not on navigation.
            // [T-r9-background-hang] Warm the system TTS catalog AFTER the
            // first frame. This is a fire-and-forget detached build (never
            // gates navigation), but it is still kicked from a Task so the
            // Permissions screen itself paints without doing any extra work in
            // the appearance pass.
            Task { @MainActor in
                voiceCatalog.prefetchIfNeeded()
            }
        }
    }

    // MARK: - Section 1: approval mode

    private var approvalModeSection: some View {
        Section {
            ForEach(AgentPermissionMode.allCases) { mode in
                Button {
                    manager.setMode(mode)
                } label: {
                    HStack(spacing: 12) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(mode.title)
                                .foregroundColor(.primary)
                            Text(mode.subtitle)
                                .font(.caption)
                                .foregroundColor(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        Spacer()
                        if manager.mode == mode {
                            Image(systemName: CompatSymbol.resolve("checkmark"))
                                .font(.body.bold())
                                .foregroundColor(.accentColor)
                        }
                    }
                }
                .buttonStyle(SettingsRowButtonStyle())
                .listRowInsets(EdgeInsets())
            }
        } header: {
            Text(AppLocalized("Approval Mode"))
        } footer: {
            Text(AppLocalized("Automatic asks once per session for medium-risk actions and every time for high-risk ones. Allow All never asks — except for blocked-level actions, which always require approval."))
        }
    }

    // MARK: - Section 2: action categories

    private var actionCategorySection: some View {
        Section {
            ForEach(PermissionCategory.allCases) { category in
                if !category.isJailbreakOnly || device.isJailbroken {
                    CategoryPermissionRow(category: category)
                }
            }
        } header: {
            Text(AppLocalized("Action Categories"))
        } footer: {
            Text(AppLocalized("Follow Global uses the approval mode above. An explicit choice here overrides it for that action category."))
        }
    }

    private var settingsCommands: [OffloadCommandInfo] {
        OffloadPermissionManager.allCommands.filter { $0.showInSettings }
    }
}

// MARK: - Rows

private struct CommandPermissionRow: View {
    let command: OffloadCommandInfo
    @ObservedObject private var manager = OffloadPermissionManager.shared

    @State private var level: OffloadPermissionLevel

    init(command: OffloadCommandInfo) {
        self.command = command
        _level = State(initialValue: OffloadPermissionManager.shared.permissionLevel(for: command.name))
    }

    var body: some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(command.displayLabel)
                Text(command.description)
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
            Spacer()
            Picker(AppLocalized(""), selection: $level) {
                ForEach(OffloadPermissionLevel.allCases, id: \.self) { lvl in
                    Text(lvl.displayName).tag(lvl)
                }
            }
            .pickerStyle(.menu)
            .onChange(of: level) { newValue in
                manager.setPermissionLevel(newValue, for: command.name)
            }
        }
    }
}

/// One action category with a Menu on the right (spec §5.5 Section 2).
private struct CategoryPermissionRow: View {
    let category: PermissionCategory
    @ObservedObject private var manager = OffloadPermissionManager.shared
    @State private var selection: OffloadPermissionLevel

    init(category: PermissionCategory) {
        self.category = category
        _selection = State(initialValue: OffloadPermissionManager.shared.overrideLevel(for: category))
    }

    var body: some View {
        HStack {
            Text(category.title)
            Spacer()
            Menu {
                option(.followGlobal)
                Divider()
                option(.bypass)
                option(.askOnce)
                option(.askEveryTime)
                option(.notAllowed)
            } label: {
                HStack(spacing: 4) {
                    Text(selection.displayName)
                        .foregroundColor(.accentColor)
                    Image(systemName: CompatSymbol.resolve("chevron.up.chevron.down"))
                        .font(.caption2)
                        .foregroundColor(.secondary)
                }
            }
        }
    }

    @ViewBuilder
    private func option(_ level: OffloadPermissionLevel) -> some View {
        Button {
            selection = level
            manager.setOverride(level, for: category)
        } label: {
            if selection == level {
                Label(level.displayName, systemImage: CompatSymbol.resolve("checkmark"))
            } else {
                Text(level.displayName)
            }
        }
    }
}

/// Lazy: no filesystem or root probe just to read the JIT meter.
struct LinuxDeviceCapabilities: View {
    let jitSupport: String
    let refreshSupport: () -> Void
    @ObservedObject private var device = PermissionDeviceCapabilities.shared
    @AppStorage(DeviceRootExecution.enabledKey) private var runAsRoot: Bool = true
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var refreshToken = 0

    // Use the nonblocking environment cache only to reserve layout, never
    // to grant access. The actual probe is still lazy and authoritative.
    private var awaitingFirstSample: Bool { device.isProbing && device.rootExecution == nil }
    private var showsDeviceRows: Bool {
        device.isJailbroken || (awaitingFirstSample && DeviceEnvironmentInfo.current.supportsDeviceShell)
    }

    @ViewBuilder private func detailRow<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        Divider()
        content()
            .fixedSize(horizontal: false, vertical: true)
            .padding(.vertical, 7)
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                LabeledContent(AppLocalized("JIT support"), value: jitSupport)
                if awaitingFirstSample {
                    ProgressView().controlSize(.small)
                        .accessibilityLabel(Text(AppLocalized("Checking…")))
                }
            }
            .fixedSize(horizontal: false, vertical: true)
            .padding(.vertical, 7)
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            if showsDeviceRows {
                detailRow { LabeledContent(AppLocalized("System File Access"), value: fileAccessText) }
                detailRow { LabeledContent(AppLocalized("Root Execution"), value: rootText) }
                // [T-signing-entitlements] What the installer actually kept.
                detailRow {
                    LabeledContent(AppLocalized("Signature Entitlements")) {
                        VStack(alignment: .trailing, spacing: 2) {
                            entitlementLine("no-sandbox", awaitingFirstSample ? nil : SigningEntitlements.noSandbox)
                            entitlementLine("platform-application", awaitingFirstSample ? nil : SigningEntitlements.platformApplication)
                            entitlementLine("persona-mgmt", awaitingFirstSample ? nil : SigningEntitlements.personaManagement)
                        }
                    }
                }
                // [T-trollstore-root] Only offered once root was really observed.
                if device.rootExecution == true {
                    detailRow {
                        Toggle(AppLocalized("Run Device Commands as Root"), isOn: $runAsRoot)
                            .toggleStyle(.switch)
                            .disabled(device.isProbing)
                    }
                } else if awaitingFirstSample && DeviceEnvironmentInfo.current.supportsDeviceShell {
                    detailRow {
                        HStack {
                            Text(AppLocalized("Run Device Commands as Root"))
                            Spacer(minLength: 8)
                            Capsule().fill(Color.secondary.opacity(0.12)).frame(width: 51, height: 31)
                        }
                        .redacted(reason: .placeholder)
                        .accessibilityHidden(true)
                        .allowsHitTesting(false)
                    }
                }
                Divider()
                Button {
                    guard !device.isProbing else { return }
                    refreshToken &+= 1
                    device.probe()
                    refreshSupport()
                } label: {
                    HStack(spacing: 8) {
                        Text(device.isProbing ? AppLocalized("Checking…") : AppLocalized("Probe Again"))
                            .foregroundColor(.accentColor)
                        Spacer(minLength: 0)
                        LinuxRefreshGlyph(token: refreshToken)
                    }
                }
                .buttonStyle(LinuxActionStyle())
                .disabled(device.isProbing)
                detailRow {
                    // [T-sandbox-detect] Say why everything reads "Unavailable" when the
                    // install itself is still sandboxed.
                    if DeviceEnvironmentInfo.current.isSandboxed {
                        Text(AppLocalized("These capabilities are detected, not granted here.")
                            + "\n\n"
                            + AppLocalized("This copy of Minis still runs inside the iOS app sandbox, because its signature carries no system entitlements. Install Minis-TrollStore.tipa with TrollStore (or sign the IPA with Minis-TrollStore.entitlements via ldid) to get system file access, a device shell and root."))
                    } else {
                        Text(AppLocalized("These capabilities are detected, not granted here."))
                    }
                }
                .font(.footnote)
                .foregroundColor(.secondary)
            }
        }
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.24),
                   value: showsDeviceRows)
    }

    private func entitlementLine(_ name: String, _ present: Bool?) -> some View {
        Text((present.map { $0 ? "✓ " : "✗ " } ?? "… ") + name)
            .font(.system(.caption, design: .monospaced))
            .foregroundColor(present.map { $0 ? Color.green : Color.red } ?? Color.secondary)
    }

    private var fileAccessText: String {
        switch device.fileAccess {
        case .unknown: return "…"
        case .none: return AppLocalized("Unavailable")
        case .readOnly: return AppLocalized("Read-only")
        case .readWrite: return AppLocalized("Read & Write")
        }
    }

    private var rootText: String {
        guard let root = device.rootExecution else { return "…" }
        guard root else { return AppLocalized("Unavailable") }
        return runAsRoot ? AppLocalized("On") : AppLocalized("Off")
    }
}
