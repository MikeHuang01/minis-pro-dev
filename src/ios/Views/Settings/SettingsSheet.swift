//
//  SettingsSheet.swift
//  Minis - home screen (session list, navigation, settings entry)
//
//  The settings screen presented from the home toolbar: its navigation
//  destinations and the top-level list linking to every settings page.
//
//  Map of the ContentView files: ContentView/ContentView.swift.
//

import SwiftUI

// MARK: - Settings Sheet

/// Settings routes. R19.6 made this internal so rows on pushed pages (for
/// example the AI provider definitions manager) can push through the SAME
/// typed navigation path as the settings root. Before that, the definitions
/// row used its own value type on a stack whose path binding was
/// `[SettingsDestination]`; UIKit showed the row highlight but the stack could
/// not represent the value, so the push never happened (the row only
/// "flashed").
enum SettingsDestination: Hashable {
    case providers
    /// Lazy value route for the (heavy) provider definitions manager. It must
    /// stay a value-driven row resolved by the root `navigationDestination`:
    /// a closure `NavigationLink { ProviderDefinitionViews() }` would build the
    /// view value on every list render and brought back the R19.4 diagnostic
    /// noise (`definition.init route constructed` every second).
    case providerDefinitions
    case subscriptionHub, localGateway, continuityOptions
    case regionalSubscription(region: R25Region, start: R26SubscriptionStart)
    case providerDetail(instanceId: String)
    case modelGroups
    case modelGroupDetail(groupId: String)
    case usage
    case skills
    case skillDetail(id: String)
    case skillFile(id: String, path: String)
    // [T-ios-assistant-header-open-soul]
    case soul
    // [T-tools-master-switch]
    case tools
    case subAgents
    // [T-opt-decouple]
    case modelOptimization
    case memory
    case contextManagement
    case storage
    case mountedFolders
    case sharedFolders
    // [T-net-ios-phase2] Built-in Tailscale + proxies + routing.
    case network
    // [T-ios-network-section] Separate rows for routing, proxies, Tailscale
    // and the Shell Container's DNS.
    case tailscale
    case proxies
    case proxyDetail(proxyId: String)
    case containerDns
    case logs
    case appearance
    case background
    case about
    case permissions
    case faceIDProtection
    case backupAndRestore
    case fileDeletionProtection
    case cloudSync
    case environments
    // [T-mcp-oauth-deeplink]
    case mcpIntegrations
    case mcpServerDetail(serverId: String)
}

/// Read-only evidence for an explicit tap when the typed path disagrees with
/// the screen. Never pop, present, install delegates or react to onAppear:
/// a parent can appear during an interactive swipe that is later cancelled.
final class SettingsTapSource: ObservableObject {
    weak var marker: UIView?
    var route: SettingsDestination?
    // The root owns the ticket for the whole sheet, including Skills pages.
    // Bookkeeping must not publish or invalidate List during a transition.
    var tapGeneration: UInt64 = 0
    var measuredFirstAppearance = false
    enum Repair: Equatable { case ignore, rebind, replace }

    // initiallyInteractive stays true after the finger lifts. UIKit may
    // refuse a late completion registration while retiring the coordinator.
    static func needsLateInteractionCheck(registered: Bool, initiallyInteractive: Bool,
                                          isInteractive: Bool, cancelled: Bool) -> Bool {
        !registered && initiallyInteractive && !isInteractive && !cancelled
    }

    @MainActor private var navigationController: UINavigationController? {
        var responder: UIResponder? = marker
        while let current = responder {
            if let nav = current as? UINavigationController { return nav }
            responder = current.next
        }
        return nil
    }

    @MainActor var transition: UIViewControllerTransitionCoordinator? {
        guard let nav = navigationController else { return nil }
        return nav.transitionCoordinator ?? nav.topViewController?.transitionCoordinator
    }

    @MainActor func repair(for path: [SettingsDestination], current: [SettingsDestination],
                           destination: SettingsDestination, elapsed: TimeInterval, hasPendingRoute: Bool) -> Repair {
        guard current != path, elapsed >= 0.5, !hasPendingRoute,
              confirmsVisiblePage(path) else { return .ignore }
        return current == path + [destination] ? .rebind : .replace
    }

    @MainActor func confirmsVisiblePage(_ path: [SettingsDestination]) -> Bool {
        guard route == path.last, let marker, let window = marker.window, !window.isHidden else { return false }
        // Hosting wrappers make controller counts unreliable on iOS 16.
        guard let nav = navigationController,
              let top = nav.topViewController, top === nav.visibleViewController,
              let page = top.viewIfLoaded, marker.isDescendant(of: page),
              nav.transitionCoordinator == nil, top.transitionCoordinator == nil,
              nav.presentedViewController == nil, top.presentedViewController == nil,
              !nav.isBeingDismissed, !top.isMovingFromParent else { return false }
        return true
    }
}

private struct SettingsTapMarker: UIViewRepresentable {
    let source: SettingsTapSource
    let route: SettingsDestination?

    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        view.isUserInteractionEnabled = false
        view.accessibilityElementsHidden = true
        return view
    }

    func updateUIView(_ view: UIView, context: Context) {
        source.marker = view
        source.route = route
    }
}

/// One full-width native button, like Permissions → Background. Activation
/// lights the fill; feedback state must never suppress a later real tap.
struct SettingsActionButton<Label: View>: View {
    let action: () -> Void
    let label: () -> Label
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var activated = false
    @State private var activation = 0
    @State private var lastActionAt: TimeInterval = -.infinity

    init(action: @escaping () -> Void, @ViewBuilder label: @escaping () -> Label) {
        self.action = action
        self.label = label
    }

    var body: some View {
        Button {
            let now = ProcessInfo.processInfo.systemUptime
            // Separate accidental double taps; never tie this to the lifetime
            // of an animation, a route, or the highlight's asynchronous task.
            guard now - lastActionAt >= 0.25 else { return }
            lastActionAt = now
            setHighlight(true)
            action()
        } label: {
            label()
        }
        .buttonStyle(SettingsRowButtonStyle(activated: activated))
        .onDisappear { activated = false }
        .task(id: activation) {
            guard activated else { return }
            // This only releases feedback. Each real tap gets its own timeout;
            // a cancelled task must never leave the next tap unable to act.
            let token = activation
            do { try await Task.sleep(nanoseconds: reduceMotion ? 120_000_000 : 320_000_000) }
            catch { return }
            guard !Task.isCancelled, token == activation else { return }
            setHighlight(false)
        }
    }

    private func setHighlight(_ on: Bool) {
        // A busy main thread may batch both writes in one SwiftUI update.
        // A generation is not tied to whether a previous Task got scheduled.
        activation &+= 1
        activated = on
    }
}

struct SettingsSheet: View {
    @Binding var showTerminal: Bool
    @AppStorage("appearanceMode") private var appearanceMode: Int = 0
    @Environment(\.locale) private var settingsLocale
    @Environment(\.presentationMode) private var presentationMode
    /// [T-ios26-settings-hang] Deliberately NOT `@ObservedObject`: subscribing
    /// to the whole coordinator made every one of its a dozen `@Published`
    /// writes (including the ones this sheet performs in `onAppear`) re-evaluate
    /// this entire body — 7 sections and 20 rows — while the sheet was still
    /// being laid out. Reads go through the singleton; the one event we actually
    /// care about is subscribed below.
    private var deepLink: DeepLinkCoordinator { DeepLinkCoordinator.shared }
    /// R19.7 crash fix (both device iOS 16.0.2 crash logs): keep the typed
    /// route values, but erase every large SwiftUI builder at a small boundary.
    /// Throwing away the erased NavigationPath or switching the root rows back
    /// to value links did not remove the real problem: `settingsDestination`
    /// still returned a 40-way nested `_ConditionalContent`, and the root List
    /// still built multi-row deeply-modified `TupleView` metadata eagerly.
    /// `Compat14PathStack`, each root section, each row, and `settingsDestination`
    /// now hand SwiftUI AnyView so metadata decoding never walks that giant tree.
    @State private var navPath: [SettingsDestination] = []
    // StateObject's autoclosure avoids allocating three discarded objects
    // whenever the presenting view reconstructs this SwiftUI value.
    @StateObject private var rootSource = SettingsTapSource()
    @StateObject private var skillsSource = SettingsTapSource()
    @StateObject private var detailSource = SettingsTapSource()
    @State private var navigationGeneration = 0
    @State private var lastSettingsPush: TimeInterval = -.infinity
    @State private var showFeedbackDialog = false
    // A View.init can run repeatedly while a child covers the root. Preserve
    // the first timestamp for this sheet identity, not a process-wide start.
    @State private var firstInitAt = ProcessInfo.processInfo.systemUptime
    nonisolated(unsafe) private static weak var visibleOwner: SettingsTapSource?
    /// [T-settings-represent-guard] While true, another "open Settings" request
    /// is dropped while the previous sheet is still present or dismissing.
    /// `endPresentation()` resets it when the presenting sheet actually dismisses;
    /// the 3 s stale window prevents a dropped request from wedging Settings.
    nonisolated(unsafe) private static var presentationInFlight = false
    /// When the in-flight flag was armed. A request that never turns into a
    /// visible sheet (another presentation was already up, so iOS dropped it)
    /// must not wedge Settings shut forever; past this window the flag is
    /// treated as stale and the next open is allowed through.
    nonisolated(unsafe) private static var presentationArmedAt: TimeInterval = 0
    nonisolated(unsafe) private static var lastDismissal: TimeInterval = -.infinity

    // The home gear can receive the tail of a dismissing gesture. Only
    // suppress that echo, never an explicit deep link or language restore.
    static func acceptsGearTap(elapsedSinceDismissal: TimeInterval) -> Bool {
        elapsedSinceDismissal >= 0.22
    }

    static func beginGearPresentation() -> Bool {
        guard acceptsGearTap(elapsedSinceDismissal: ProcessInfo.processInfo.systemUptime - lastDismissal) else { return false }
        return beginPresentation()
    }

    /// Ask for Settings without cycling an already-presented sheet.
    ///
    /// Returns true when the caller should perform the assignment
    /// (`activeToolSheet = .settings`), false when the request was redundant.
    static func beginPresentation() -> Bool {
        let now = ProcessInfo.processInfo.systemUptime
        guard visibleOwner == nil else { return false }
        if presentationInFlight {
            // A sheet that is genuinely being presented resolves this within a
            // runloop turn or two; anything older than this window was dropped.
            if now - presentationArmedAt < 3.0 { return false }
        }
        presentationInFlight = true
        presentationArmedAt = now
        return true
    }

    /// Called by the presenting ContentView's `.sheet(onDismiss:)`, i.e. only
    /// after UIKit has finished dismissing the modal.  A sheet's inner
    /// `onDisappear` can fire on navigation/coverage changes; tying the guard
    /// to the actual root dismissal prevents both a permanently wedged guard
    /// and a quick reopen racing the dismissal transition.
    static func endPresentation() {
        presentationInFlight = false
        if visibleOwner != nil || presentationArmedAt > 0 { lastDismissal = ProcessInfo.processInfo.systemUptime }
        visibleOwner?.tapGeneration &+= 1
        visibleOwner = nil
        presentationArmedAt = 0
    }

    init(showTerminal: Binding<Bool>) {
        self._showTerminal = showTerminal
    }

    /// Push/pop and tap bookkeeping change the path owner, not the eight
    /// sections. Keep the list builder lazy behind a small value boundary.
    /// The owner token prevents carrying actions into another presentation;
    /// row-local SwiftUI state and observed objects still invalidate themselves.
    private struct RootListContent: View, Equatable {
        let owner: ObjectIdentifier
        let biometricAvailable: Bool
        let feedbackPresented: Bool
        let locale: Locale
        let appearance: Int
        let iconStyle: String
        let build: () -> AnyView

        nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.owner == rhs.owner && lhs.biometricAvailable == rhs.biometricAvailable
                && lhs.feedbackPresented == rhs.feedbackPresented
                && lhs.locale == rhs.locale && lhs.appearance == rhs.appearance
                && lhs.iconStyle == rhs.iconStyle
        }

        var body: some View { build() }
    }

    @State private var updatedIconStyle: String?

    private var rootListContent: AnyView {
        AnyView(RootListContent(owner: ObjectIdentifier(rootSource),
                                biometricAvailable: BiometricAuth.isAvailable,
                                feedbackPresented: showFeedbackDialog,
                                locale: settingsLocale,
                                appearance: appearanceMode,
                                iconStyle: updatedIconStyle ?? SettingsIconStyle.current,
                                build: { settingsList })
            .equatable()
            .onReceive(NotificationCenter.default.publisher(for: SettingsIconStyle.didChange)) { _ in
                updatedIconStyle = SettingsIconStyle.current
            })
    }

    // Keep the root list's styling out of the already large body metadata.
    // Sampled in the light appearance; dark and high contrast remain adaptive.
    private var settingsList: AnyView {
        let surface = Color(UIColor { traits in
            if traits.userInterfaceStyle == .dark || traits.accessibilityContrast == .high {
                return .systemGroupedBackground
            }
            return UIColor(red: 237.0 / 255, green: 238.0 / 255, blue: 245.0 / 255, alpha: 1)
        })
        return AnyView(List {
            providersSection
            appearanceSection
            agentSection
            storageSection
            networkSection
            permissionsSection
            logsSection
            aboutSection
        }
        .compatInsetGroupedList()
        .scrollContentBackground(.hidden)
        .background(surface.ignoresSafeArea()))
    }

    var body: some View {
        let bodyStartedAt = ProcessInfo.processInfo.systemUptime
        let root = Compat14PathStack(path: $navPath) {
            rootListContent
            .background(SettingsTapMarker(source: rootSource, route: nil))
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .compatTopBarTrailing) {
                    Button("Done") { presentationMode.wrappedValue.dismiss() }
                }
            }
            .onAppear {
                recordFirstAppearance(bodyStartedAt: bodyStartedAt)
                applyPendingDeepLink()
                // Legacy flags — kept so older call sites keep working.
                if deepLink.showEnvironmentVariables {
                    appendSettingsDestination(.environments)
                    deepLink.showEnvironmentVariables = false
                }
                if deepLink.showPermissions {
                    appendSettingsDestination(.permissions)
                    deepLink.showPermissions = false
                }
                // Restore the user's location after a language-change rebuild.
                // AppearanceSettingsView's language picker writes this flag
                // right before flipping `appLanguage`, knowing the root
                // `.id(appLanguage)` will tear the whole tree down. ContentView
                // re-opens the sheet on re-mount; here we push back to the
                // destination so the user lands where they were, now rendered
                // in the new language.
                if let dest = UserDefaults.standard.string(forKey: "pendingSettingsReopen") {
                    UserDefaults.standard.removeObject(forKey: "pendingSettingsReopen")
                    switch dest {
                    case "appearance":
                        appendSettingsDestination(.appearance)
                    default:
                        break
                    }
                }
            }
            .onReceive(DeepLinkCoordinator.shared.$pendingSettingsTarget.dropFirst()) { target in
                // @Published sends from willSet. A synchronous clear would
                // re-enter this subscriber before that write committed. Ignore
                // clears and reconcile only the still-current target next turn.
                guard let target else { return }
                DispatchQueue.main.async {
                    guard deepLink.pendingSettingsTarget == target else { return }
                    applyPendingDeepLink()
                }
            }
        } destination: { dest in
            settingsDestination(dest)
        }
        .id(navigationGeneration)
        // R19.7: also erase the root before applying appearance modifiers.
        // The first R19.7 build proved destination erasure worked (930 B → 126 B)
        // but the body symbol stayed 950 B because the eight opaque sections and
        // onAppear/onReceive/toolbar builder still formed one long generic type.
        // AnyView here is the outermost small boundary; inner sections already
        // erase every row before their own TupleView is built.
        let decoratedRoot = AnyView(root)
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.willResignActiveNotification)) { _ in
            // A queued completion may run after a rapid foreground return.
            // Invalidate only the tap; keep the current navigation and edits.
            rootSource.tapGeneration &+= 1
        }
        .preferredColorScheme(appearanceMode == 1 ? .light : appearanceMode == 2 ? .dark : nil)
        .appFontScale()
        let bodyBuildMS = (ProcessInfo.processInfo.systemUptime - bodyStartedAt) * 1000
        let _ = Self.logBodyBuildIfSlow(bodyBuildMS)
        decoratedRoot
    }

    private func recordFirstAppearance(bodyStartedAt: TimeInterval) {
        guard !rootSource.measuredFirstAppearance else { return }
        rootSource.measuredFirstAppearance = true
        Self.visibleOwner = rootSource
        let now = ProcessInfo.processInfo.systemUptime
        let start = Self.presentationArmedAt
        let requested = start > 0 && start <= firstInitAt ? start : firstInitAt
        guard now - requested > 0.15 else { return }
        // Elapsed latency, not evidence of a continuously blocked main thread.
        NSLog("[SettingsSheet] first appearance requestToAppear=%.0f initToAppear=%.0f bodyToAppear=%.0f ms",
              start == requested ? (now - requested) * 1000 : -1,
              (now - firstInitAt) * 1000, (now - bodyStartedAt) * 1000)
    }

    private static func logBodyBuildIfSlow(_ elapsedMS: Double) {
        if elapsedMS > 100 {
            NSLog("[SettingsSheet] body build took %.0f ms", elapsedMS)
        }
    }


    /// A pushed page answers the row tap, releasing any held settings-button
    /// fill. The explicit AnyView return is essential: a `@ViewBuilder` switch
    /// over all routes becomes one deeply nested `_ConditionalContent` generic.
    private func settingsPage<Page: View>(_ page: Page) -> AnyView {
        AnyView(page.settingsNavigationResponse())
    }

    /// Settings push destination. Keep one non-@ViewBuilder switch whose
    /// branches return independent, type-erased pages. Do not collapse this
    /// back into `some View` or wrap the switch in Group: either recreates the
    /// recursive generic metadata that overflowed the iOS 16 stack.
    fileprivate func settingsDestination(_ dest: SettingsDestination) -> AnyView {
        switch dest {
        case .providers:
            return settingsPage(ProviderInstancesView())
        case .subscriptionHub:
            return settingsPage(R25SubscriptionHub { region, start in
                // A native menu selects the region before the value is pushed.
                guard navPath == [.subscriptionHub], !hasPendingSettingsRoute else { return }
                appendSettingsDestination(.regionalSubscription(region: region, start: start), animated: true)
            })
        case let .regionalSubscription(region, start):
            return settingsPage(R25AccountsView(region: region, start: start.rawValue))
        case .localGateway:
            return settingsPage(R25GatewaySettingsView())
        case .continuityOptions:
            return settingsPage(R25ContinuitySettingsView())
        case .providerDefinitions:
            return settingsPage(ProviderDefinitionViews())
        case .providerDetail(let id):
            return settingsPage(ProviderInstanceDetailView(instanceId: id))
        case .modelGroups:
            return settingsPage(ModelGroupsView())
        case .modelGroupDetail(let id):
            return settingsPage(ModelGroupDetailView(groupId: id))
        case .usage:
            return settingsPage(UsageStatsView())
        case .skills:
            return settingsPage(SkillsManagementView { skillId in
                pushTapped(.skillDetail(id: skillId), from: [.skills], source: skillsSource)
            }.background(SettingsTapMarker(source: skillsSource, route: dest)))
        case .skillDetail(let skillId):
            return settingsPage(SkillDetailView(skillId: skillId) { path in
                pushTapped(.skillFile(id: skillId, path: path),
                           from: [.skills, .skillDetail(id: skillId)], source: detailSource)
            }.background(SettingsTapMarker(source: detailSource, route: dest)))
        case .skillFile(let id, let path):
            return settingsPage(SkillFileScreen(skillId: id, relativePath: path))
        case .soul:
            return settingsPage(SoulSettingsView())
        case .tools:
            return settingsPage(ToolsSettingsView())
        case .subAgents:
            return settingsPage(HelperSettingsView())
        case .modelOptimization:
            return settingsPage(ModelOptimizationSettingsView())
        case .memory:
            return settingsPage(MemoryManagementView())
        case .contextManagement:
            return settingsPage(ContextManagementView())
        case .storage:
            return settingsPage(StorageManagementView())
        case .mountedFolders:
            return settingsPage(MountedFoldersSettingsView())
        case .sharedFolders:
            return settingsPage(SharedFoldersSettingsView())
        case .logs:
            // Pull a one-shot tab hint from the deep link router
            // (e.g. `?tab=config-audit`). LogManagementView clears its local
            // state independently; the published value is consumed once.
            return settingsPage(
                LogManagementView(initialTab: deepLink.pendingLogsTab ?? "logs")
                    .onAppear { deepLink.pendingLogsTab = nil }
            )
        // [T-ios-network-section] Settings › Network. Runtime is NetworkHub;
        // the three rows are pages of the one upstream NetworkSettingsView.
        case .network:
            return settingsPage(NetworkSettingsView(page: .routing))
        case .tailscale:
            return settingsPage(NetworkSettingsView(page: .tailscale))
        case .proxies:
            return settingsPage(NetworkSettingsView(page: .proxies))
        case .proxyDetail(let proxyId):
            return settingsPage(NetworkSettingsView(page: .proxies, initialEditProxyId: proxyId))
        case .containerDns:
            return settingsPage(ContainerDnsSettingsView())
        case .appearance:
            return settingsPage(AppearanceSettingsView())
        case .background:
            return settingsPage(EnhancedBackgroundSettingsView())
        case .about:
            return settingsPage(AboutView())
        case .environments:
            return settingsPage(EnvironmentVariablesView())
        case .permissions:
            return settingsPage(OffloadPermissionSettingsView())
        case .faceIDProtection:
            return settingsPage(FaceIDProtectionSettingsView())
        case .backupAndRestore:
            return settingsPage(BackupAndRestoreView())
        case .fileDeletionProtection:
            return settingsPage(FileGuardSettingsView())
        case .cloudSync:
            if #available(iOS 17.0, *) {
                return settingsPage(CloudSyncSettingsV2View())
            }
            return AnyView(EmptyView())
        // [T-mcp-oauth-deeplink] Detail opens the server's edit sheet on
        // appear; a deleted/unknown server lands on the list as before.
        case .mcpIntegrations:
            return settingsPage(MCPIntegrationsView())
        case .mcpServerDetail(let serverId):
            return settingsPage(MCPIntegrationsView(initialEditServerId: serverId))
        }
    }

    /// Ignore a second root tap during the push. The stack still owns the
    /// transition and the interactive back swipe; deep links restore silently.
    private func pushSettings(_ destination: SettingsDestination) {
        pushTapped(destination, from: [], source: rootSource)
    }

    private func pushTapped(_ destination: SettingsDestination, from path: [SettingsDestination],
                            source: SettingsTapSource) {
        let owner = rootSource
        owner.tapGeneration &+= 1
        // A legacy route can arrive while the root is already visible.
        // Consume it here as well as onAppear; a stale flag must not block
        // every subsequent row until the sheet is recreated.
        if hasPendingSettingsRoute {
            guard source.confirmsVisiblePage(path) else { return }
            if deepLink.pendingSettingsTarget != nil { applyPendingDeepLink(); return }
            if deepLink.showEnvironmentVariables {
                deepLink.showEnvironmentVariables = false
                appendSettingsDestination(.environments)
                return
            }
            if deepLink.showPermissions {
                deepLink.showPermissions = false
                appendSettingsDestination(.permissions)
                return
            }
            UserDefaults.standard.removeObject(forKey: "pendingSettingsReopen")
        }
        guard let coordinator = source.transition, let marker = source.marker else {
            commitTap(destination, from: path, source: source)
            return
        }

        // iOS 16 can deliver an incoming page's tap before an interactive pop
        // has reconciled its binding. Do not mutate the stack mid-transition.
        // Only the last tap can survive; a cancelled pop never replays it.
        let ticket = owner.tapGeneration
        let initialPath = navPath
        let finish: @MainActor () -> Void = { [weak marker] in
            guard let marker, marker === source.marker, Self.visibleOwner === owner,
                  ticket == owner.tapGeneration, !hasPendingSettingsRoute,
                  navPath == path || navPath == initialPath,
                  marker.window?.windowScene?.activationState == .foregroundActive,
                  source.confirmsVisiblePage(path) else { return }
            owner.tapGeneration &+= 1
            commitTap(destination, from: path, source: source)
        }
        let registered = coordinator.animate(alongsideTransition: nil) { context in
            guard !context.isCancelled else { return }
            // UIKit clears transitionCoordinator after the completion returns.
            DispatchQueue.main.async { finish() }
        }
        let missedAnimation = !registered && !coordinator.initiallyInteractive && !coordinator.isCancelled
        if missedAnimation || SettingsTapSource.needsLateInteractionCheck(
            registered: registered, initiallyInteractive: coordinator.initiallyInteractive,
            isInteractive: coordinator.isInteractive, cancelled: coordinator.isCancelled
        ) {
            // A completed transition may reject registration. In the settling
            // phase finish() still requires the coordinator to have cleared.
            // Recheck once; neither poll nor force-pop a covered page.
            DispatchQueue.main.async { finish() }
        }
    }

    private var hasPendingSettingsRoute: Bool {
        deepLink.pendingSettingsTarget != nil || deepLink.showEnvironmentVariables ||
            deepLink.showPermissions || UserDefaults.standard.string(forKey: "pendingSettingsReopen") != nil
    }

    private func commitTap(_ destination: SettingsDestination, from path: [SettingsDestination],
                           source: SettingsTapSource) {
        if navPath == path {
            appendSettingsDestination(destination, animated: true)
            return
        }
        // A push may already be queued but not visible to UIKit yet. Only a
        // later, verified tap on the actual top page can repair a stale path.
        let now = ProcessInfo.processInfo.systemUptime
        let repair = source.repair(for: path, current: navPath, destination: destination,
                                   elapsed: now - lastSettingsPush, hasPendingRoute: hasPendingSettingsRoute)
        guard repair != .ignore else { return }
        NSLog("[SettingsSheet] tapped visible page at depth %d; stale route depth %d", path.count, navPath.count)
        lastSettingsPush = now
        if repair == .rebind {
            // Assigning the identical path is a no-op. Rebind only this
            // demonstrably out-of-sync stack, never the sheet or app.
            navigationGeneration &+= 1
        } else {
            withAnimation { navPath = path + [destination] }
        }
    }

    private func appendSettingsDestination(_ destination: SettingsDestination, animated: Bool = false) {
        rootSource.tapGeneration &+= 1
        lastSettingsPush = ProcessInfo.processInfo.systemUptime
        var transaction = Transaction(animation: animated ? .default : nil)
        transaction.disablesAnimations = !animated
        withTransaction(transaction) {
            navPath.append(destination)
        }
    }

    private func resetSettingsPath() {
        rootSource.tapGeneration &+= 1
        var transaction = Transaction(animation: nil)
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            navPath = []
        }
    }

    /// No cell-selection highlight competing with our button. Erase both the
    /// label and row; never instantiate a destination in the root list.
    private func settingsNavigationRow<Label: View>(
        _ destination: SettingsDestination,
        id: String,
        @ViewBuilder label: () -> Label
    ) -> AnyView {
        let title = AnyView(label())
        return AnyView(SettingsActionButton {
            pushSettings(destination)
        } label: {
            HStack(spacing: 8) {
                title.frame(maxWidth: .infinity, alignment: .leading)
                Image(systemName: "chevron.forward")
                    .font(.footnote.weight(.semibold))
                    .foregroundColor(Color(UIColor.tertiaryLabel))
                    .accessibilityHidden(true)
            }
            .contentShape(Rectangle())
        }
        .foregroundColor(.primary)
        .listRowInsets(EdgeInsets())
        .accessibilityIdentifier(id)
        .id(id))
    }

    /// Split out of `body` — [T-ios26-settings-hang] the whole sheet used to
    /// be one expression, and iOS 26/27 spent the watchdog budget building it.
    private var providersSection: AnyView {
        AnyView(Section {
            settingsNavigationRow(.providers, id: "settings.providers") {
                if #available(iOS 26, *) {
                    Label { Text("Manage Providers") } icon: { SettingsRowIcon(symbol: "key.fill", size: 10.5, color: Color(UIColor.systemIndigo)) }
                } else {
                    Label { Text("Manage Providers") } icon: { SettingsRowIcon(symbol: "lock.fill", size: 10.5, color: Color(UIColor.systemIndigo)) }
                }
            }
            settingsNavigationRow(.subscriptionHub, id: "settings.subscriptionHub") {
                Label { Text(R20UIStrings.text("订阅与网关", "Subscriptions & Gateway")) } icon: {
                    SettingsRowIcon(symbol: "network", size: 10.5, color: .blue)
                }
            }
            settingsNavigationRow(.modelGroups, id: "settings.modelGroups") {
                Label { Text("Model Groups") } icon: { SettingsRowIcon(symbol: "gearshape.fill", size: 10.5, color: .orange) }
            }
            settingsNavigationRow(.usage, id: "settings.usage") {
                Label { Text("Token Usage") } icon: { SettingsRowIcon(symbol: "chart.line.uptrend.xyaxis", size: 10.5, color: .green) }
            }
        } header: {
            Text(AppLocalized("AI Providers")).textCase(nil)
        } footer: {
            Text("Configure which models the agent uses, manage API keys & OAuth for each provider, and create model groups for fallback or load balancing.")
        })
    }

    /// Split out of `body` — [T-ios26-settings-hang] the whole sheet used to
    /// be one expression, and iOS 26/27 spent the watchdog budget building it.
    private var appearanceSection: AnyView {
        AnyView(Section(header: Text("Appearance")) {
            settingsNavigationRow(.appearance, id: "settings.appearance") {
                Label {
                    Text("Appearance")
                } icon: {
                    SettingsRowIcon(symbol: "paintbrush.fill", size: 10.5, color: Color(UIColor.systemIndigo))
                }
            }
        })
    }

    /// Split out of `body` — [T-ios26-settings-hang] the whole sheet used to
    /// be one expression, and iOS 26/27 spent the watchdog budget building it.
    private var agentSection: AnyView {
        AnyView(Section(header: Text(AppLocalized("Agent Runtime")).textCase(nil)) {
            // [T-tools-granular-switches] First row: per-tool switches.
            settingsNavigationRow(.tools, id: "settings.agent.tools") {
                Label {
                    Text(AppLocalized("Agent Tools"))
                } icon: {
                    SettingsRowIcon(symbol: "wrench.and.screwdriver.fill", size: 10.5, color: Color(UIColor.systemIndigo))
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            // [T-sub-agents-v1] Directly under Agent Tools: the two pages
            // are the tool surface (which tools exist) and the delegation
            // surface (who runs a delegated task), so they read as a pair.
            settingsNavigationRow(.subAgents, id: "settings.agent.subagents") {
                Label {
                    Text(AppLocalized("Sub Agents"))
                } icon: {
                    // [T-agent-icon] Same violet and glyph the agent block
                    // and tool sheet use in chat, so the settings row reads
                    // as the same feature. `glyph` is the bare figure pair
                    // meant for a caller that already draws the disc — the
                    // wider person.2.wave.2 reached the edge of the 21pt
                    // circle at this section's icon size.
                    SettingsRowIcon(symbol: HelperAccent.glyph, size: 10.5, color: HelperAccent.color)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            settingsNavigationRow(.contextManagement, id: "settings.agent.contextManagement") {
                Label {
                    Text(AppLocalized("Context Management"))
                } icon: {
                    SettingsRowIcon(symbol: "arrow.down.right.and.arrow.up.left", size: 10.5, color: .teal)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            settingsNavigationRow(.skills, id: "settings.agent.skills") {
                Label {
                    Text("Skills")
                } icon: {
                    SettingsRowIcon(symbol: "puzzlepiece.extension", size: 10.5, color: .blue)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            // [T-skill-settings-row-identity] Stable row identity is retained
            // independently of the shared Button-based typed-path route.
            settingsNavigationRow(.soul, id: "settings.agent.soul") {
                Label {
                    Text("Soul")
                } icon: {
                    SettingsRowIcon(symbol: "sparkles", size: 11, color: .pink)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            settingsNavigationRow(.memory, id: "settings.agent.memory") {
                Label {
                    Text("Memory")
                } icon: {
                    SettingsRowIcon(symbol: "brain.head.profile", size: 10.5, color: .purple)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            settingsNavigationRow(.mcpIntegrations, id: "settings.agent.mcp") {
                Label {
                    Text("MCP Integrations")
                } icon: {
                    SettingsRowIcon(symbol: "square.stack.3d.up", size: 10.5, color: Color(UIColor.systemTeal))
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            settingsNavigationRow(.environments, id: "settings.agent.environmentVariables") {
                Label {
                    Text("Environment Variables")
                } icon: {
                    SettingsRowIcon(symbol: "terminal", size: 10.5, color: .green)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
        })
    }

    /// Split out of `body` — [T-ios26-settings-hang] the whole sheet used to
    /// be one expression, and iOS 26/27 spent the watchdog budget building it.
    private var storageSection: AnyView {
        AnyView(Section(header: Text("Storage")) {
            settingsNavigationRow(.storage, id: "settings.storage") {
                Label {
                    Text("Storage")
                } icon: {
                    SettingsRowIcon(symbol: "archivebox", size: 10.5, color: .blue)
                }
            }
            settingsNavigationRow(.sharedFolders, id: "settings.sharedFolders") {
                Label {
                    Text("Shared Folders")
                } icon: {
                    SettingsRowIcon(symbol: "folder.fill.badge.person.crop", size: 10.5, color: .green)
                }
            }
            settingsNavigationRow(.mountedFolders, id: "settings.mountedFolders") {
                Label {
                    Text("Mount External Folders")
                } icon: {
                    SettingsRowIcon(symbol: "externaldrive.badge.plus", size: 10.5, color: .orange)
                }
            }
            if #available(iOS 17.0, *) {
                settingsNavigationRow(.cloudSync, id: "settings.cloudSync") {
                    Label {
                        Text("iCloud Sync")
                    } icon: {
                        SettingsRowIcon(symbol: "icloud", size: 10.5, color: Color.compatCyan)
                    }
                }
            }
            settingsNavigationRow(.backupAndRestore, id: "settings.backupAndRestore") {
                Label {
                    // Not just "Backup": this screen is both halves of
                    // the feature, and on a new device restore is the
                    // only one the user is looking for.
                    Text("Backup & Restore")
                } icon: {
                    // arrow.triangle.2.circlepath reads as a round trip
                    // rather than a one-way export.
                    SettingsRowIcon(symbol: "arrow.triangle.2.circlepath", size: 10.5, color: Color(UIColor.systemIndigo))
                }
            }
            settingsNavigationRow(.fileDeletionProtection, id: "settings.storage.fileDeletionProtection") {
                Label {
                    Text("File Deletion Protection")
                } icon: {
                    SettingsRowIcon(symbol: "trash.slash", size: 10.5, color: .red)
                }
            }
        })
    }

    /// [T-net-ios-phase2] Built-in Tailscale + proxies.
    /// [T-ios-network-section] Its own section below Storage: routing, proxies,
    /// Tailscale and the Shell Container's DNS (the same `ContainerDnsSettings`
    /// values Rootfs Management edits). Local Discovery is one switch, not a
    /// page. Rows use the same typed path as every other Settings row so the
    /// iOS 14/15 fallback stack and the native NavigationStack behave alike.
    private var networkSection: AnyView {
        AnyView(Section(header: Text("Network"), footer: LocalDiscoveryToggle.explanation) {
            settingsNavigationRow(.network, id: "settings.network.routing") {
                Label {
                    Text("Network Routing")
                } icon: {
                    SettingsRowIcon(symbol: "network", size: 10.5, color: Color(UIColor.systemIndigo))
                }
            }
            settingsNavigationRow(.proxies, id: "settings.network.proxies") {
                Label {
                    Text("Proxies")
                } icon: {
                    SettingsRowIcon(symbol: "arrow.triangle.branch", size: 10.5, color: .orange)
                }
            }
            settingsNavigationRow(.tailscale, id: "settings.network.tailscale") {
                Label {
                    Text("Tailscale")
                } icon: {
                    SettingsRowIcon(symbol: "point.3.connected.trianglepath.dotted", size: 10.5, color: .blue)
                }
            }
            settingsNavigationRow(.containerDns, id: "settings.network.containerDns") {
                Label {
                    Text("Shell Container DNS")
                } icon: {
                    SettingsRowIcon(symbol: "server.rack", size: 10.5, color: Color(UIColor.systemTeal))
                }
            }
            // [FEAT-261019-10] minis-bonjour on/off (default on); independent
            // of Network Routing.
            LocalDiscoveryToggle()
                .listRowInsets(EdgeInsets())
        })
    }

    /// Split out of `body` — [T-ios26-settings-hang] the whole sheet used to
    /// be one expression, and iOS 26/27 spent the watchdog budget building it.
    private var permissionsSection: AnyView {
        AnyView(Section(header: Text("Permissions")) {
            settingsNavigationRow(.permissions, id: "settings.permissions") {
                Label {
                    Text("Permissions")
                } icon: {
                    SettingsRowIcon(symbol: "lock.shield", size: 10.5, color: .red)
                }
            }
            if BiometricAuth.isAvailable {
                settingsNavigationRow(.faceIDProtection, id: "settings.faceIDProtection") {
                    Label {
                        Text("\(BiometricAuth.biometryDisplayName) Protection")
                    } icon: {
                        // Match SF Symbol to the device's actual sensor — Touch ID
                        // devices showed a Face ID glyph here before.
                        SettingsRowIcon(symbol: BiometricAuth.biometryIconName, size: 11, color: Color(UIColor.systemTeal))
                    }
                }
            }
        })
    }

    /// Split out of `body` — [T-ios26-settings-hang] the whole sheet used to
    /// be one expression, and iOS 26/27 spent the watchdog budget building it.
    private var logsSection: AnyView {
        AnyView(Section(header: Text("Logs")) {
            settingsNavigationRow(.logs, id: "settings.logs") {
                Label {
                    Text("Logs")
                } icon: {
                    SettingsRowIcon(symbol: "doc.text", size: 10.5, color: .gray)
                }
            }
        })
    }

    /// Split out of `body` — [T-ios26-settings-hang] the whole sheet used to
    /// be one expression, and iOS 26/27 spent the watchdog budget building it.
    private var aboutSection: AnyView {
        AnyView(Section(header: Text("About")) {
            settingsNavigationRow(.about, id: "settings.about") {
                Label {
                    Text("About Minis")
                } icon: {
                    SettingsRowIcon(symbol: "info", size: 10.5, color: Color(UIColor.systemIndigo))
                }
            }
            AnyView(Link(destination: URL(string: "https://openminis.github.io/privacy-policy.html")!) {
                Label {
                    Text("Privacy Policy")
                } icon: {
                    SettingsRowIcon(symbol: "hand.raised", size: 10.5, color: Color(UIColor.systemTeal))
                }
            })
            aboutFeedbackRow
        })
    }

    /// The feedback button and its dialog are built behind their own AnyView
    /// boundary. Previously this row's confirmationDialog modifiers were
    /// flattened into the about Section's TupleView; together with the seven
    /// root sections that produced generic metadata deep enough to overflow
    /// the 1 MiB main-thread stack on iOS 16 during sheet presentation.
    private var aboutFeedbackRow: AnyView {
        let button = AnyView(
            Button {
                showFeedbackDialog = true
            } label: {
                Label {
                    Text("Feedback")
                } icon: {
                    SettingsRowIcon(symbol: "bubble.left.and.bubble.right.fill", size: 10.5, color: Color(UIColor.systemIndigo))
                }
            }
            .foregroundColor(.primary)
        )
        return AnyView(
            button
            .compatConfirmationDialog("Feedback", isPresented: $showFeedbackDialog, titleVisibility: .visible) {
                CompatAlertAction("Report a Bug (GitHub)") {
                    if let url = Self.makeBugReportURL() { UIApplication.shared.open(url) }
                }
                CompatAlertAction("Feedback (Telegram)") {
                    if let url = URL(string: "https://t.me/+2NzhOJuzRyI1YmM1") { UIApplication.shared.open(url) }
                }
                CompatAlertAction("Feedback (Email)") {
                    if let url = Self.makeFeedbackEmailURL() { UIApplication.shared.open(url) }
                }
                CompatAlertAction("Cancel", role: .cancel) {
                }
            }
        )
    }


    /// Translate `DeepLinkCoordinator.pendingSettingsTarget` into a
    /// NavigationStack push and clear the pending value. Called from
    /// `onAppear` (cold-start deep link) and `onChange` (deep link
    /// arriving while the sheet is already open).
    ///
    /// `.environments` keeps its existing prefill semantics — the
    /// environments view consumes `pendingEnvVarCreate` separately on
    /// appear, so we only have to navigate here.
    private func applyPendingDeepLink() {
        guard let target = deepLink.pendingSettingsTarget else { return }
        // Reset path so deep links are predictable: a deep link always
        // lands on the requested destination as the only stack entry,
        // not on top of whatever the user was browsing earlier.
        resetSettingsPath()
        switch target {
        case .home:
            break // already at Settings root
        case .providers:
            appendSettingsDestination(.providers)
        case .providerDetail(let id):
            appendSettingsDestination(.providers)
            appendSettingsDestination(.providerDetail(instanceId: id))
        case .modelGroups:
            appendSettingsDestination(.modelGroups)
        case .modelGroupDetail(let id):
            appendSettingsDestination(.modelGroups)
            appendSettingsDestination(.modelGroupDetail(groupId: id))
        case .usage:
            appendSettingsDestination(.usage)
        case .skills:
            appendSettingsDestination(.skills)
        case .soul:
            appendSettingsDestination(.soul)
        case .tools:
            appendSettingsDestination(.tools)
        case .modelOptimization:
            appendSettingsDestination(.modelOptimization)
        case .memory:
            appendSettingsDestination(.memory)
        case .storage:
            appendSettingsDestination(.storage)
        case .mountedFolders:
            appendSettingsDestination(.mountedFolders)
        case .sharedFolders:
            appendSettingsDestination(.sharedFolders)
        case .logs:
            appendSettingsDestination(.logs)
        case .appearance:
            appendSettingsDestination(.appearance)
        case .background:
            appendSettingsDestination(.background)
        case .about:
            appendSettingsDestination(.about)
        case .permissions:
            appendSettingsDestination(.permissions)
        case .environments:
            appendSettingsDestination(.environments)
        case .mcpIntegrations:
            appendSettingsDestination(.mcpIntegrations)
        case .mcpServerDetail(let id):
            appendSettingsDestination(.mcpServerDetail(serverId: id))
        case .network:
            appendSettingsDestination(.network)
        case .tailscale:
            appendSettingsDestination(.tailscale)
        case .proxies:
            appendSettingsDestination(.proxies)
        case .proxyDetail(let proxyId):
            appendSettingsDestination(.proxyDetail(proxyId: proxyId))
        case .containerDns:
            appendSettingsDestination(.containerDns)
        }
        deepLink.pendingSettingsTarget = nil
    }

    /// Compose the feedback mailto URL with a prefilled body that includes
    /// app version, iOS version, and a machine identifier, plus a prompt
    /// asking the user to attach a screenshot manually (mailto:// can't
    /// auto-attach). Using URLComponents so the subject and body go through
    /// proper URL encoding without hand-rolling addingPercentEncoding calls.
    fileprivate static func makeFeedbackEmailURL() -> URL? {
        let bundle = Bundle.main
        let appVersion = bundle.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?"
        let build = bundle.infoDictionary?["CFBundleVersion"] as? String ?? "?"
        let iosVersion = UIDevice.current.systemVersion
        let device = machineIdentifier()

        let body = """
        Please describe your feedback:


        ---
        App Version: \(appVersion) (\(build))
        iOS Version: \(iosVersion)
        Device: \(device)

        Screenshot (optional): Please attach a screenshot if relevant.
        """

        var components = URLComponents()
        components.scheme = "mailto"
        components.path = "dev@openminis.app"
        components.queryItems = [
            URLQueryItem(name: "subject", value: "Minis Feedback"),
            URLQueryItem(name: "body", value: body),
        ]
        return components.url
    }

    /// Build the GitHub Issue URL with a bilingual bug-report template
    /// pre-filled with platform / OS / app / device info. SwiftUI `Link`
    /// hands the URL to UIApplication.shared.open, which routes to Safari.
    fileprivate static func makeBugReportURL() -> URL? {
        let bundle = Bundle.main
        let appVersion = bundle.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?"
        let build = bundle.infoDictionary?["CFBundleVersion"] as? String ?? "?"
        let iosVersion = UIDevice.current.systemVersion
        let device = machineIdentifier()

        let body = """
        ## 📝 Problem Summary

        <!-- Briefly describe the issue you encountered -->


        ## 📱 Basic Information

        | Field | Value |
        |-------|-------|
        | Platform | iOS |
        | OS Version | iOS \(iosVersion) |
        | Minis Version | \(appVersion) (build \(build)) |
        | Device Model | \(device) |

        ## 🔁 Steps to Reproduce

        1.
        2.
        3.

        ## ❌ Error Details

        ```
        paste error here
        ```

        ## ✅ Expected Behavior



        ## 🗂️ Additional Information

        """

        var components = URLComponents(string: "https://github.com/OpenMinis/OpenMinis/issues/new")
        components?.queryItems = [
            URLQueryItem(name: "template", value: "bug_report.md"),
            URLQueryItem(name: "title", value: "[Bug] "),
            URLQueryItem(name: "body", value: body),
        ]
        return components?.url
    }

    /// Returns the hardware model identifier, e.g. "iPhone16,2".
    /// `UIDevice.current.model` returns the generic "iPhone" / "iPad" and
    /// isn't useful in a bug report, so we fall back to utsname.
    private static func machineIdentifier() -> String {
        var sys = utsname()
        uname(&sys)
        let id = withUnsafePointer(to: &sys.machine) {
            $0.withMemoryRebound(to: CChar.self, capacity: Int(_SYS_NAMELEN)) {
                String(cString: $0)
            }
        }
        return id.isEmpty ? UIDevice.current.model : id
    }
}

#Preview {
    ContentView()
}

// MARK: - Settings row icons [T-settings-plain-icons]

/// Appearance → Settings Icons: Colored (the original white glyph on a
/// colored disc) or Plain (a bare line glyph, like Claude's settings).
enum SettingsIconStyle: String {
    case colored
    case plain
    static let key = "settings.iconStyle"

    /// [T-settings-iconstyle-lookup] Process-wide cached value.
    ///
    /// Why not read `UserDefaults` at each of the ~30 icon call sites: every
    /// read is cheap on its own but the settings sheet builds all of its rows
    /// in one frame, and doing 30 store reads plus (with `@AppStorage`) 30
    /// observer registrations inside that frame is the difference the device
    /// log shows between the first open (8039/9619 ms) and the second
    /// (755 ms). One read, cached, refreshed only when the picker changes.
    nonisolated(unsafe) private static var cachedRaw: String?

    static var current: String {
        if let cachedRaw { return cachedRaw }
        let value = UserDefaults.standard.string(forKey: key) ?? SettingsIconStyle.colored.rawValue
        cachedRaw = value
        return value
    }

    /// Test/restore hook: drop the cache so the next read comes from the store.
    static func invalidateCache() {
        cachedRaw = nil
    }

    /// The picker calls this after writing the key. Every icon view reads
    /// `current`, so publishing one notification re-renders the visible pages
    /// without each row keeping its own observer alive.
    ///
    /// Deliberately does NOT write the key: the picker's `@AppStorage` already
    /// stored it, and writing again would fire a second store notification for
    /// the same change.
    static let didChange = Notification.Name("com.minis.settingsIconStyleDidChange")

    static func setCurrent(_ raw: String) {
        guard raw != current else { return }
        cachedRaw = raw
        // AppearanceStyleRefresh already re-lays out open chat surfaces; reuse
        // it so a style change is applied everywhere it is visible.
        AppearanceStyleRefresh.post()
        NotificationCenter.default.post(name: didChange, object: nil)
    }
}

struct SettingsRowIcon: View {
    let symbol: String
    var size: CGFloat = 10.5
    var color: Color = .blue
    /// The row used a plain `Label(systemImage:)` originally: keep that look
    /// in the Colored style.
    var classic: Bool = false
    /// [T-settings-iconstyle-lookup] NOT `@AppStorage`.
    ///
    /// This row is instantiated ~30 times per settings render (24 here plus the
    /// sub-pages). With `@AppStorage` every one of those instances registers its
    /// own UserDefaults observer and re-reads the store on subscription — 30
    /// observers built inside the sheet's first frame, which is exactly the
    /// frame the device log showed taking 8039 / 9619 ms (first open in a
    /// process) versus 755 ms on the second. The style still updates live: the
    /// one view that owns the picker (`AppearanceSettingsView`) writes the value
    /// and posts `SettingsIconStyle.didChange`, and a single process-wide
    /// observer keeps this cached value current.
    private var style: String { SettingsIconStyle.current }

    /// "key.circle.fill" → "key": the outline glyph without its disc
    /// (whole name components only, so "circlepath" survives).
    private var plainSymbol: String {
        let parts = symbol.split(separator: ".").filter { $0 != "circle" && $0 != "fill" }
        let name = parts.joined(separator: ".")
        if name == "info" { return "info.circle" }
        return name.isEmpty ? symbol : name
    }

    var body: some View {
        if style == SettingsIconStyle.plain.rawValue {
            Image(systemName: CompatSymbol.resolve(plainSymbol))
                .font(.system(size: 17, weight: .regular))
                .foregroundColor(.primary)
                .frame(width: 25, height: 25)
        } else if classic {
            Image(systemName: CompatSymbol.resolve(symbol))
        } else {
            Image(systemName: CompatSymbol.resolve(symbol))
                .font(.system(size: size))
                .foregroundColor(.white)
                .frame(width: 25, height: 25)
                .compatBackground(color, in: Circle())
        }
    }
}

/// [T-settings-plain-icons] The colored-disc icon tile used across the
/// settings sub-pages, honouring Appearance → Settings Icons: Plain draws the
/// glyph alone in the text color. The status-colored tiles (backup history,
/// server type) keep their color as the glyph tint, since there it carries
/// meaning.
struct SettingsIconChrome: ViewModifier {
    let color: Color
    var font: Font? = nil
    let width: CGFloat
    let height: CGFloat
    /// nil = circle.
    var cornerRadius: CGFloat? = nil
    var keepsTint: Bool = false
    /// [T-settings-iconstyle-lookup] Same reasoning as `SettingsRowIcon`: this
    /// modifier is applied per row across every settings sub-page, so an
    /// `@AppStorage` here means one UserDefaults observer per row.
    private var style: String { SettingsIconStyle.current }

    @ViewBuilder
    func body(content: Content) -> some View {
        if style == SettingsIconStyle.plain.rawValue {
            content
                .font(.system(size: max(15, min(width, height) * 0.62), weight: .regular))
                .foregroundColor(keepsTint ? color : .primary)
                .frame(width: width, height: height)
        } else if let cornerRadius {
            content
                .font(font)
                .foregroundColor(.white)
                .frame(width: width, height: height)
                .compatBackground(color, in: RoundedRectangle(cornerRadius: cornerRadius))
        } else {
            content
                .font(font)
                .foregroundColor(.white)
                .frame(width: width, height: height)
                .compatBackground(color, in: Circle())
        }
    }
}

extension View {
    func settingsIconChrome(_ color: Color, font: Font? = nil, width: CGFloat, height: CGFloat,
                            cornerRadius: CGFloat? = nil, keepsTint: Bool = false) -> some View {
        modifier(SettingsIconChrome(color: color, font: font, width: width, height: height,
                                    cornerRadius: cornerRadius, keepsTint: keepsTint))
    }
}
