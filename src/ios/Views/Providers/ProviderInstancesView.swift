import SwiftUI

// R19.6: the definitions manager is pushed through the enclosing settings
// stack's `SettingsDestination.providerDefinitions` route. The previous
// private `ProviderDefinitionsRoute` was a second value type, but the stack's
// path binding was `[SettingsDestination]`: the link highlighted the row and
// then did nothing (user recording `6effc7f8…mp4`). `NavigationPath` plus the
// root `navigationDestination(for: SettingsDestination.self)` now owns the
// push, and `ProviderDefinitionViews()` is still only built when pushed.

/// Lists all configured provider instances grouped by provider type.
/// Replaces the old ProvidersView for the new multi-instance model.
struct ProviderInstancesView: View {
    @ObservedObject private var store = ProviderConfigStore.shared
    let onNavigate: (SettingsDestination) -> Void
    @AppStorage("providers.regionDisplayOrder") private var regionDisplayOrder = ""
    @State private var accountCounts: [R25Region: Int] = [:]
    @State private var showAddProvider = false
    @State private var transfer: R27ProviderTransfer.Mode?
    @State private var forceSyncToast: String?
    @AppStorage("cloudSync.v2.enabled") private var iCloudSyncEnabled: Bool = false
    @AppStorage("modelProviderDefinitions.enabled") private var providerDefinitionsEnabled: Bool = true
    /// Swipe-to-delete target. Deletion goes through the existing confirmation
    /// alert — a provider carries API keys and every model entry under it, so
    /// it must never be a one-swipe irreversible act.
    @State private var pendingDeleteInstance: ProviderInstance?
    @State private var showLegacyBindings = false

    var body: some View {
        let sections = InstanceSections(store.instances)
        return List {
            ForEach(ProviderType.allCases, id: \.self) { type in
                if let instancesOfType = sections.providers[type] {
                    Section(header: Text(type.displayName)) {
                        ForEach(instancesOfType) { instance in
                            providerRow(instance)
                            // [T-provider-group-swipe-actions] Swipe actions and
                            // `.onMove` coexist without extra work: UIKit routes a
                            // horizontal drag to the row's swipe actions and a
                            // vertical one to the reorder engine, and in edit mode
                            // the drag handles take over entirely. No custom
                            // gesture is introduced here precisely so that
                            // arbitration stays UIKit's.
                            .compatSwipeActions(edge: .trailing, allowsFullSwipe: false) {
                                // Destructive first = rightmost, the platform's
                                // position for Delete. `allowsFullSwipe: false`
                                // so a long swipe cannot delete a provider (and
                                // its keys) without the confirmation below.

                                CompatSwipeAction("Delete", systemImage: CompatSymbol.resolve("trash"), role: .destructive) {
                                    pendingDeleteInstance = instance
                                }
                                CompatSwipeAction("Edit", systemImage: CompatSymbol.resolve("pencil"), tint: .blue) {
                                    onNavigate(.providerDetail(instanceId: instance.id))
                                }
                            }
                        }
                        .onMove { source, destination in
                            moveInstances(visibleIDs: instancesOfType.map(\.id), from: source, to: destination)
                        }
                    }
                }
                // Anchor to the Responses slot, not to whether it has any rows.
                if type == .openAIResponses {
                    subscriptionSection(legacy: sections.legacy)
                    Section { R27GatewayLink(onNavigate: onNavigate) }
                }
            }
            // [T-mimo-shadow-voice] Voice Services = a read-only SHADOW view of any
            // instance that has audio-modality models, FOLDED by base URL so two
            // instances on the same host show one row (shares that instance's
            // credential/endpoint). Tapping opens the shadow detail (voice models
            // + a "disable this voice row" toggle).
            let shadows = store.shadowVoiceProviders().filter { !sections.subscriptionIDs.contains($0.instanceId) }
            if !shadows.isEmpty {
                Section(header: Text(LKey("Voice Services"))) {
                    if store.hasFoldedShadowDuplicates() {
                        // Non-destructive hint: same MiMo service configured twice.
                        HStack(alignment: .top, spacing: 8) {
                            Image(systemName: CompatSymbol.resolve("info.circle"))
                                .foregroundColor(.secondary)
                            Text(LKey(AppLocalized("A voice service is configured more than once. Voice is merged into a single row here; you can delete the extra provider above if you want.")),
                                 comment: "Duplicate voice provider hint")
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }
                    }
                    ForEach(shadows) { shadow in
                        NavigationLink {
                            ShadowVoiceProviderDetailView(instanceId: shadow.instanceId)
                        } label: {
                            ShadowVoiceRow(shadow: shadow)
                        }
                    }
                }
            }

            if store.instances.isEmpty {
                Section {
                    VStack(spacing: 8) {
                        Image(systemName: CompatSymbol.resolve("key.slash"))
                            .font(.system(size: 32))
                            .foregroundColor(Color(UIColor.quaternaryLabel))
                        Text(AppLocalized("No providers configured"))
                            .font(.subheadline)
                            .foregroundColor(.secondary)
                        Text(AppLocalized("Add a provider to get started."))
                            .font(.caption)
                            .foregroundColor(Color(UIColor.tertiaryLabel))
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 20)
                }
            }
            Section {
                NavigationLink(value: SettingsDestination.providerDefinitions) {
                    HStack {
                        Label(AppLocalized("AI Provider Definition Files"), systemImage: "curlybraces")
                        Spacer()
                        Text(providerDefinitionsEnabled ? AppLocalized("On") : AppLocalized("Off"))
                            .font(.subheadline).foregroundStyle(.secondary)
                    }
                }
            } footer: {
                Text(AppLocalized("Use JavaScript files to add support for new providers or customize provider requests."))
            }
        }
        .compatInsetGroupedList()
        .navigationTitle(LKey("Providers"))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItemGroup(placement: .compatTopBarTrailing) {
                EditButton()
                Menu {
                    Button {
                        showAddProvider = true
                    } label: {
                        Label(LKey("Add Provider"), systemImage: CompatSymbol.resolve("plus"))
                    }
                    Button {
                        transfer = .importFile
                    } label: {
                        Label(R20UIStrings.text("从文件导入", "Import from File"), systemImage: CompatSymbol.resolve("square.and.arrow.down"))
                    }
                    Button { transfer = .exportFile } label: {
                        Label(R20UIStrings.text("导出", "Export"), systemImage: "square.and.arrow.up")
                    }
                    if #available(iOS 17.0, *), iCloudSyncEnabled {
                        Divider()
                        Button {
                            Task { await forceSyncProviders() }
                        } label: {
                            Label(LKey("Force iCloud Sync"),
                                  systemImage: CompatSymbol.resolve("arrow.triangle.2.circlepath.icloud"))
                        }
                    }
                } label: {
                    Image(systemName: CompatSymbol.resolve("plus"))
                }
            }
        }
        .sheet(isPresented: $showAddProvider) {
            CompatNavigationStack {
                AddProviderView()
            }
        }
        .sheet(item: $transfer) { R27ProviderTransfer(mode: $0) }
        // Same wording and same call (`store.removeInstance`) as the Delete
        // button inside ProviderInstanceDetailView — the swipe is a shortcut to
        // the existing flow, not a second deletion path with its own semantics.
        .compatAlert(
            AppLocalized("Delete Provider"),
            isPresented: Binding(
                get: { pendingDeleteInstance != nil },
                set: { if !$0 { pendingDeleteInstance = nil } }
            ),
            presenting: pendingDeleteInstance,
            message: { _ in AppLocalized("This will remove the provider and all its model entries. API keys will be deleted from the Keychain.") }) { instance in

            CompatAlertAction(AppLocalized("Delete"), role: .destructive) {
                store.removeInstance(instance.id)
                pendingDeleteInstance = nil

            }
            CompatAlertAction(AppLocalized("Cancel"), role: .cancel) {
                pendingDeleteInstance = nil 
            }
        }
        .overlay(Group {
            if let msg = forceSyncToast {
                Text(msg)
                    .font(.subheadline.weight(.medium))
                    .foregroundColor(.white)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    .compatBackground(Color.accentColor, in: Capsule())
                    .padding(.top, 8)
                    .transition(.move(edge: .top).combined(with: .opacity))
            }
        }, alignment: .top)
        .animation(.spring(response: 0.3), value: forceSyncToast)
        // [R19.4 provider-hang diag] One lifecycle line only: distinguishes
        // "Providers list never appeared" from "appeared, then navigating into
        // the definition page stalled". No per-body logging, no state writes.
        .onAppear {
            ProviderDefinitionDiagnostics.log("providersList.appear",
                "instances=\(store.instances.count)")
        }
        .task(id: showAddProvider || transfer != nil) {
            if !showAddProvider && transfer == nil { await loadAccountCounts() }
        }
    }

    private func providerRow(_ instance: ProviderInstance) -> some View {
        ProviderSettingsLink {
            onNavigate(.providerDetail(instanceId: instance.id))
        } label: {
            InstanceRow(instance: instance)
        }
    }

    @MainActor private func loadAccountCounts() async {
        guard let accounts = try? await R25Vault.shared.accounts(), !Task.isCancelled else { return }
        var counts = Dictionary(uniqueKeysWithValues: R25Region.allCases.map { ($0, 0) })
        for account in accounts { counts[account.region, default: 0] += 1 }
        if counts != accountCounts { accountCounts = counts }
    }

    private func subscriptionSection(legacy: [ProviderInstance]) -> some View {
        let ordered = R31RegionOrder.decode(regionDisplayOrder)
        return Section {
            ForEach(ordered, id: \.self) { region in
                R26SubscriptionRegionLink(region: region, accountCount: accountCounts[region],
                                          modelCount: store.visibleEntryCount(for: R26Pool.instanceID(region)),
                                          instanceEnabled: store.instance(for: R26Pool.instanceID(region))?.isEnabled == true,
                                          onNavigate: onNavigate)
            }
            .onMove { source, destination in
                var reordered = ordered
                reordered.move(fromOffsets: source, toOffset: destination)
                regionDisplayOrder = R31RegionOrder.encode(reordered)
            }
            if !legacy.isEmpty {
                DisclosureGroup(isExpanded: $showLegacyBindings) {
                    if showLegacyBindings {
                        ForEach(legacy) { instance in
                            ProviderSettingsLink {
                                onNavigate(.providerDetail(instanceId: instance.id))
                            } label: {
                                Label(instance.label, systemImage: CompatSymbol.resolve("link"))
                            }
                        }
                    }
                } label: {
                    Text(R20UIStrings.text("已有模型绑定", "Existing Model Bindings"))
                }
                .accessibilityIdentifier("subscriptions.legacyBindings")
            }
        } header: {
            Text(R20UIStrings.text("号池", "Account pools"))
        }
    }

    /// Partition in one pass without looking up accounts, credentials, or models.
    private struct InstanceSections {
        var providers: [ProviderType: [ProviderInstance]] = [:]
        var legacy: [ProviderInstance] = []
        var subscriptionIDs: Set<String> = []

        init(_ instances: [ProviderInstance]) {
            for instance in instances {
                if R26Pool.region(instance.id) != nil {
                    subscriptionIDs.insert(instance.id)
                } else if R25Buddy.accountID(instance.id) != nil {
                    subscriptionIDs.insert(instance.id)
                    legacy.append(instance)
                } else {
                    providers[instance.providerType, default: []].append(instance)
                }
            }
        }
    }

    @available(iOS 17.0, *)
    private func forceSyncProviders() async {
        // [T-provider-forcesync-v3] markProvidersDirty now re-marks every v3
        // instance/entry/group/rule row (not just the v2 whole-file record that
        // v3 peers drop) and resets the pull-side full-history anchors.
        _ = await ForceSyncHelper.markProvidersDirty()
        await ForceSyncHelper.bidirectionalSync(recordTypes: [
            "ProviderConfig", "ProviderConfigV2",
            "ProviderInstanceV3", "ProviderModelEntryV3",
            "ProviderModelGroupV3", "ProviderThinkingRuleV3",
            "SubAgentV3",
        ])
        forceSyncToast = AppLocalized("Syncing providers via iCloud")
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) {
            forceSyncToast = nil
        }
    }

    // The move offsets index the rendered rows, never the hidden bindings.
    private func moveInstances(visibleIDs: [String], from source: IndexSet, to destination: Int) {
        let allIDs = store.instances.map(\.id)
        let members = Set(visibleIDs)
        guard (0...visibleIDs.count).contains(destination), source.allSatisfy(visibleIDs.indices.contains),
              allIDs.filter(members.contains) == visibleIDs else { return }
        var reordered = visibleIDs
        reordered.move(fromOffsets: source, toOffset: destination)
        guard reordered != visibleIDs else { return }
        var ordered = reordered.makeIterator()
        store.reorderInstances(allIDs.map { members.contains($0) ? (ordered.next() ?? $0) : $0 })
    }
}

// MARK: - Instance Row

/// [T-ios-provider-row-keychain-in-body] Per-row credential display state, resolved
/// ONCE per (instance, authRevision) instead of on every SwiftUI body evaluation.
///
/// `isConfigured` and `credentialSummary` were each reading Keychain directly from
/// `body`. Every `SecItemCopyMatching` is a synchronous XPC round-trip to
/// `securityd`, so one body pass over N provider rows cost 2N blocking IPCs on the
/// MAIN THREAD — a real user log shows 110 `caller=isConfigured` +
/// 110 `caller=credentialSummary` reads in a single session (655 Keychain reads
/// overall). A crash report from that same session caught the main thread parked
/// inside `SecItemCopyMatching` under `InstanceRow.body`.
///
/// This is the same hazard `ProviderCredentialCache`
/// ([T-new-session-hang-credential-cache]) already exists for; the row simply
/// bypassed it. A separate cache is used rather than `hasAnyCredential` because
/// the row needs strictly more than a Bool — it renders the MASKED KEY, and its
/// OAuth notion of "authenticated" is per-provider-manager, not the router's
/// any-credential test. Reusing `hasAnyCredential` here would silently change
/// what the row displays.
///
/// Keying on `authRevision` (bumped by `notifyAuthChanged` on every credential
/// write/delete) makes invalidation exact: the UI still updates immediately after
/// the user adds or removes a key. The TTL is only a backstop for credential
/// changes that happen outside the app (Keychain iCloud sync).
final class ProviderRowCredentialCache: @unchecked Sendable {
    static let shared = ProviderRowCredentialCache()

    struct Display {
        let isConfigured: Bool
        let summary: String
        /// [T-oauth-keep-credentials] OAuth credential kept but its refresh was
        /// rejected — row renders red until the user signs in again.
        var needsReauth = false
    }

    /// Backstop only — `authRevision` is the primary invalidation signal.
    private static let ttl: TimeInterval = 15

    private let lock = NSLock()
    private var entries: [String: (value: Display, revision: UInt, at: Date)] = [:]

    private init() {}

    /// Drop everything. Called from the SAME places that clear
    /// `ProviderCredentialCache`, because those events (Keychain iCloud
    /// `view-change`, app foreground) change credentials WITHOUT bumping
    /// `authRevision` — so the revision key alone would not notice them.
    func invalidateAll() {
        lock.lock()
        entries.removeAll()
        lock.unlock()
    }

    func value(for instanceId: String, revision: UInt, probe: () -> Display) -> Display {
        let now = Date()
        lock.lock()
        if let e = entries[instanceId], e.revision == revision,
           now.timeIntervalSince(e.at) < Self.ttl {
            lock.unlock()
            return e.value
        }
        lock.unlock()

        // Probe runs OUTSIDE the lock — it does Keychain XPC and must not
        // serialize concurrent probes for different instances.
        let fresh = probe()

        lock.lock()
        entries[instanceId] = (fresh, revision, now)
        lock.unlock()
        return fresh
    }
}

private struct InstanceRow: View {
    let instance: ProviderInstance
    @ObservedObject private var store = ProviderConfigStore.shared

    /// Both display properties come from one cached probe, so a body pass costs
    /// zero Keychain round-trips once warm.
    private var credentialDisplay: ProviderRowCredentialCache.Display {
        ProviderRowCredentialCache.shared.value(for: instance.id, revision: store.authRevision) {
            let configured: Bool
            let summary: String
            var needsReauth = false
            switch instance.credentialType {
            case .apiKey:
                // Single Keychain read serves BOTH the dot and the masked subtitle;
                // previously these were two independent reads of the same item.
                let key = ProviderKeychainHelper.loadAPIKey(instanceId: instance.id)
                // [T-empty-key-compat-endpoints] A keyless third-party
                // compatible endpoint is configured-by-definition; say so
                // instead of the alarming "No API key".
                if key == nil, instance.allowsEmptyAPIKey {
                    configured = true
                    summary = AppLocalized("No key required")
                } else {
                    configured = key != nil
                    summary = key.map(Self.maskKey) ?? AppLocalized("No API key")
                }
            case .oauth:
                let authed = Self.probeOAuthAuthenticated(instance)
                needsReauth = authed && ProviderKeychainHelper.oauthNeedsReauth(instanceId: instance.id)
                configured = authed && !needsReauth
                summary = needsReauth ? AppLocalized("Sign-in expired")
                    : authed ? AppLocalized("Authenticated")
                    : AppLocalized("Not authenticated")
            }
            return .init(isConfigured: configured, summary: summary, needsReauth: needsReauth)
        }
    }

    private var isConfigured: Bool { credentialDisplay.isConfigured }

    private var credentialSummary: String { credentialDisplay.summary }

    /// The uncached OAuth probe. `static` so the cache closure can call it without
    /// capturing `self` (the row is a short-lived struct; the cache outlives it).
    private static func probeOAuthAuthenticated(_ instance: ProviderInstance) -> Bool {
        // Manual OAuth token is always considered authenticated
        if ProviderKeychainHelper.loadOAuthString(instanceId: instance.id, account: "manual-oauth-token") != nil {
            return true
        }
        switch instance.providerType {
        case .anthropic: return ClaudeOAuthManager.shared.isAuthenticated(instanceId: instance.id)
        case .gemini: return GeminiOAuthManager.shared.isAuthenticated(instanceId: instance.id)
        case .openAI: return CodexOAuthManager.shared.isAuthenticated(instanceId: instance.id)
        case .antigravity: return AntigravityOAuthManager.shared.isAuthenticated(instanceId: instance.id)
        case .openRouter: return OpenRouterOAuthManager.shared.isAuthenticated(instanceId: instance.id)
        case .openAIResponses: return false // API key only
        case .xAI: return XAIOAuthManager.shared.isAuthenticated(instanceId: instance.id)
        case .kimiCode: return KimiOAuthManager.shared.isAuthenticated(instanceId: instance.id)
        case .githubCopilot: return CopilotOAuthManager.shared.isAuthenticated(instanceId: instance.id)
        case .unsupported: return false // synced from newer build
        }
    }

    private var modelCount: Int {
        // [R19.4 perf] Badge count only — sorting here built the release index
        // on the main thread for a number `filter(...).count` already knows.
        store.visibleEntryCount(for: instance.id)
    }

    var body: some View {
        let _ = store.authRevision  // subscribe to OAuth state changes
        HStack(spacing: 12) {
            Circle()
                .fill(credentialDisplay.needsReauth ? Color.red
                      : isConfigured && instance.isEnabled ? Color.green : Color(UIColor.quaternaryLabel))
                .frame(width: 8, height: 8)

            VStack(alignment: .leading, spacing: 2) {
                Text(instance.label)
                    .font(.body.weight(.medium))
                HStack(spacing: 6) {
                    Text(instance.credentialType == .apiKey ? "API Key" : "OAuth")
                        .font(.caption)
                        .foregroundColor(.secondary)
                    Text(AppLocalized("·"))
                        .font(.caption)
                        .foregroundColor(Color(UIColor.quaternaryLabel))
                    Text(credentialSummary)
                        .font(.caption)
                        .foregroundColor(credentialDisplay.needsReauth ? Color.red : Color(UIColor.secondaryLabel))
                        .lineLimit(1)
                }
                if modelCount > 0 {
                    Text(AppLocalized("\(modelCount) models"))
                        .font(.caption2)
                        .foregroundColor(Color(UIColor.tertiaryLabel))
                }
            }

            Spacer()

            if !instance.isEnabled {
                Text(AppLocalized("Disabled"))
                    .font(.caption2.weight(.medium))
                    .foregroundColor(.secondary)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Color(UIColor.quaternarySystemFill))
                    .clipShape(Capsule())
            }
        }
        .padding(.vertical, 2)
    }

    /// `static` (was an instance method) so the credential-cache probe closure can
    /// call it without capturing `self`. Pure function — no behaviour change.
    private static func maskKey(_ key: String) -> String {
        guard key.count > 8 else { return "****" }
        return String(key.prefix(6)) + "..." + String(key.suffix(4))
    }
}

// MARK: - Shadow Voice Row [T-mimo-shadow-voice]

/// A Voice Services row backed by another instance's audio-modality models.
private struct ShadowVoiceRow: View {
    let shadow: ProviderConfigStore.ShadowVoiceProvider

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: CompatSymbol.resolve("waveform"))
                .foregroundColor(.secondary)
                .frame(width: 22)
            VStack(alignment: .leading, spacing: 2) {
                Text(shadow.displayName)
                    .font(.body)
                let asr = shadow.inputModels.count
                let tts = shadow.outputModels.count
                Text(voiceSummary(asr: asr, tts: tts))
                    .font(.caption2)
                    .foregroundColor(Color(UIColor.tertiaryLabel))
            }
            Spacer()
        }
        .padding(.vertical, 2)
    }

    private func voiceSummary(asr: Int, tts: Int) -> String {
        var parts: [String] = []
        if asr > 0 { parts.append(AppLocalized("\(asr) speech-to-text", comment: "ASR model count")) }
        if tts > 0 { parts.append(AppLocalized("\(tts) text-to-speech", comment: "TTS model count")) }
        return parts.joined(separator: " · ")
    }
}
