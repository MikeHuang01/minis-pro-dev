import Foundation
import UIKit
import WebKit
import Combine
import os.log

private let logger = AppLogger(category: "BrowserTabPool")
private let registryLogger = AppLogger(category: "BrowserTabPoolRegistry")

/// Process-wide cap on live `WKWebView` tabs across all `BrowserTabPool`s.
///
/// Each tab keeps an out-of-process WebContent (~30-80 MB resident) plus
/// shared JS heap; under multi-session concurrency the per-pool `maxTabs=3`
/// cap doesn't bound total footprint, so heavy use trips iOS VM exhaustion
/// (`mach_vm_allocate_kernel failed` / `pmap_enter resource shortage`) which
/// surfaces as null-deref crashes inside WebCore. The registry coordinates
/// across pools so creating a tab in one session can reclaim an idle tab in
/// another.
@MainActor
final class BrowserTabPoolRegistry {
    static let shared = BrowserTabPoolRegistry(observeLifecycle: true)
    static let globalTabCap = 8
    private static var nextPoolSequence: UInt64 = 0
    private struct WeakPool { weak var pool: BrowserTabPool?; let id: String }
    private var pools: [ObjectIdentifier: WeakPool] = [:]
    private var observers: [NSObjectProtocol] = []
    private var wakeTask: Task<Void, Never>?

    let clock: BrowserLeaseClock
    let policy = BrowserLeasePolicy(capacity: BrowserTabPoolRegistry.globalTabCap)

    init(clock: BrowserLeaseClock = .live, observeLifecycle: Bool = false) {
        self.clock = clock
        guard observeLifecycle else { return }
        let nc = NotificationCenter.default
        observers.append(nc.addObserver(forName: UIApplication.didReceiveMemoryWarningNotification, object: nil, queue: .main) { _ in
            Task { @MainActor in BrowserTabPoolRegistry.shared.handleMemoryWarning() }
        })
        observers.append(nc.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { _ in
            Task { @MainActor in BrowserTabPoolRegistry.shared.pauseMaintenance() }
        })
        observers.append(nc.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { _ in
            Task { @MainActor in BrowserTabPoolRegistry.shared.resumeMaintenance() }
        })
        BrowserResourceMonitor.shared.livenessProbe = { [weak self] tabId in
            guard let self else { return nil }
            for pool in self.allPools {
                guard let tab = pool.tabs.first(where: { $0.id == tabId }) else { continue }
                guard pool.allowsDiagnostics(.diagnostics) else { return nil }
                return .init(hasURL: tab.manager.webView.url != nil, hasTitle: !(tab.manager.webView.title ?? "").isEmpty)
            }
            return nil
        }
    }
    private var allPools: [BrowserTabPool] { compactPools(); return pools.values.compactMap(\.pool) }
    static func allocatePoolID() -> String {
        let next = nextPoolSequence == UInt64.max ? 1 : nextPoolSequence + 1
        nextPoolSequence = next
        return "browser-pool-\(next)"
    }
    func register(_ pool: BrowserTabPool) { pools[ObjectIdentifier(pool)] = WeakPool(pool: pool, id: pool.poolID); rescheduleMaintenance() }
    func totalLiveTabs() -> Int { allPools.reduce(0) { $0 + $1.tabs.count } }
    private func compactPools() {
        for entry in pools.values where entry.pool == nil { policy.removePool(entry.id) }
        pools = pools.filter { $0.value.pool != nil }
    }

    func rescheduleMaintenance() {
        wakeTask?.cancel(); wakeTask = nil
        compactPools()
        let now = clock.now()
        guard let due = policy.nextMaintenanceDeadline(at: now) else { return }
        let clock = clock
        wakeTask = Task { @MainActor [weak self] in
            guard !Task.isCancelled else { return }
            do { try await clock.sleep(clock.delayNanoseconds(until: due, from: clock.now())) } catch { return }
            guard !Task.isCancelled else { return }
            guard let self else { return }
            self.wakeTask = nil
            let now = self.clock.now()
            for item in self.policy.idleCandidates(at: now) {
                if let pool = self.allPools.first(where: { $0.poolID == item.tab.poolID }) {
                    _ = pool.expireIdleTab(item, at: now)
                } else {
                    _ = self.policy.expireIfDue(poolID: item.tab.poolID, tabID: item.tab.tabID,
                                                generation: item.tab.generation, at: now)
                }
            }
            self.rescheduleMaintenance()
        }
    }
    private func pauseMaintenance() { wakeTask?.cancel(); wakeTask = nil; policy.pauseMaintenance() }
    private func resumeMaintenance() {
        let now = clock.now()
        for pool in allPools { pool.refreshVisibilityFromLifecycle() }
        for item in policy.resumeMaintenance(at: now) {
            allPools.first(where: { $0.poolID == item.tab.poolID })?.expireIdleTab(item, at: now)
        }
        rescheduleMaintenance()
    }
    func refreshIdleTimeout() { rescheduleMaintenance() }

    @discardableResult
    func requestSlot(for requester: BrowserTabPool) -> Bool {
        let now = clock.now()
        compactPools()
        if policy.totalTabs < Self.globalTabCap { return true }
        guard let victim = policy.evictionVictim(for: requester.poolID, at: now),
              let owner = allPools.first(where: { $0.poolID == victim.tab.poolID }),
              owner.evictIdleForCapacity(victim, at: now) else { return false }
        return true
    }
    private func handleMemoryWarning() {
        let now = clock.now(); var count = 0
        for item in policy.memoryPressureCandidates(at: now) {
            guard let pool = allPools.first(where: { $0.poolID == item.tab.poolID }) else { continue }
            if pool.expireIdleTab(item, at: now, reason: .memoryPressure) { count += 1 }
        }
        if count > 0 { registryLogger.info("Memory warning — evicted \(count) idle tab(s)") }
        rescheduleMaintenance()
    }
    struct TabSnapshot { let sessionId: String; let tabId: Int; let url: String; let title: String; let isLoading: Bool; let inUse: Bool; let lastActivityAgo: TimeInterval }
    func allTabSnapshots() -> [TabSnapshot] {
        let now = clock.now()
        return allPools.flatMap { pool in
            pool.tabs.map { tab in
                // Crash diagnostics contain only opaque identities/counts, never
                // URLs, titles, query strings or page content, even for ordinary.
                return TabSnapshot(sessionId: pool.diagnosticsSessionLabel, tabId: tab.id,
                    url: "", title: "",
                    isLoading: tab.manager.isLoading, inUse: pool.isTabInUse(tab, at: now),
                    lastActivityAgo: now.timeIntervalSince(pool.lastActivity(for: tab)))
            }
        }
    }
}

@MainActor
final class BrowserTabPool: ObservableObject {
    static let maxTabs = 3

    #if DEBUG
    /// Debug-only weak reference for the debug server to access the active pool.
    static weak var debugInstance: BrowserTabPool?
    #endif

    /// Default is 15 minutes; the Settings key below applies to all idle tabs.
    static let idleTimeout: TimeInterval = BrowserLeasePolicy.defaultIdleTimeout
    static let idleTimeoutKey = "BrowserIdleTabTimeoutSeconds"
    static let idleTimeoutPresets: [TimeInterval] = [5 * 60, 15 * 60, 30 * 60, 60 * 60]
    var currentIdleTimeout: TimeInterval { policy.idleTimeout }

    func setIdleTimeout(seconds: TimeInterval) {
        guard let valid = BrowserLeasePolicy.validTimeout(seconds), policy.setIdleTimeout(valid) else { return }
        UserDefaults.standard.set(valid, forKey: Self.idleTimeoutKey)
        registry.refreshIdleTimeout()
    }

    /// Settings is a single shared value. The next maintenance decision is
    /// derived again from each tab's real idle start, not from the edit time.
    func setIdleTimeout(minutes: Int) {
        setIdleTimeout(seconds: TimeInterval(minutes * 60))
    }

    private static func storedIdleTimeout() -> TimeInterval {
        let raw = UserDefaults.standard.double(forKey: idleTimeoutKey)
        let validated = BrowserLeasePolicy.validTimeout(raw) ?? Self.idleTimeout
        return validated
    }
    private(set) var poolID: String
    private(set) var browserPrivacyMode: BrowserPrivacyMode
    private var privacyIsValid: () -> Bool
    private var nextTabGeneration: UInt64 = 0
    private var tabGenerations: [Int: UInt64] = [:]
    private var transferTokens: [ObjectIdentifier: BrowserLeaseToken] = [:]
    private let registry: BrowserTabPoolRegistry
    /// Same registry-owned policy instance. The immutable reference is kept
    /// nonisolated so `deinit` can unregister without touching a MainActor
    /// computed property; every normal operation still runs on MainActor.
    nonisolated(unsafe) private let leasePolicy: BrowserLeasePolicy
    private var policy: BrowserLeasePolicy { leasePolicy }
    private var leaseNow: Date { registry.clock.now() }
    private var notificationObservers: [NSObjectProtocol] = []
    private var lifecycleObservation: AnyCancellable?
    private var isVisible: Bool = false
    private var sheetPresentationDepth = 0
    private let ephemeralWebsiteDataStore: WKWebsiteDataStore?

    struct Tab: Identifiable {
        let id: Int
        let manager: BrowserUseManager
        /// Legacy stored values are ignored; a live lease or its post-action
        /// grace is the only authority for this read-only compatibility view.
        var inUse: Bool = false
        var lastActivityDate: Date = .distantPast
        var generation: UInt64
        init(id: Int, manager: BrowserUseManager, inUse: Bool = false, generation: UInt64 = 1) {
            self.id = id
            self.manager = manager
            self.generation = generation
        }
    }

    /// Grace window kept after each action completes — see `Tab.inUse`.
    /// Matches the user's spec for #594 ("15s grace, re-armed on every action").
    static let postActionGraceSeconds: TimeInterval = 15

    /// Normal sessions only. Private tabs never read/write this map.
    private var savedURLs: [Int: String] = [:]

    // MARK: - Per-tab serialization (T-browser-use-per-tab-serial-ios)

    /// One FIFO per tab. Concurrent tool execution (TaskGroup)
    /// can call `execute(action:)` for the SAME tab id at the same time; the
    /// pool is @MainActor but each call `await`s `manager.execute`, releasing the
    /// actor and letting a sibling operate the same WKWebView mid-flight — the
    /// two stomp on each other (the "9to5Mac" red tool error). We serialize per
    /// tab id: an operation awaits the previous one for that tab before touching
    /// the manager. Different tab ids stay parallel.
    private var tabSlots: [Int: TabSlot] = [:]
    private var nextSerialToken: UInt64 = 0

    /// [T-browser-cli-timeout-reclaim] OpenMinis#245. The action currently
    /// holding each tab's serial slot, as a trigger that ends its
    /// `withDeadOnTimeout` race early. Firing it runs the ordinary dead-tab
    /// path — op task cancelled, tab rebuilt, slot released by the caller's
    /// `defer` — so an external caller (the CLI giving up at 90s) reclaims the
    /// tab without waiting out the 300s ceiling. Tagged with a token so a
    /// finished action only removes its own entry.
    private var inFlightAborts: [Int: (token: UInt64, abort: () -> Void)] = [:]

    /// Max time a browser_use call waits to acquire a tab id's serial slot, i.e.
    /// for the in-flight operation on that SAME tab to finish. This is the
    /// LOCK-WAIT timeout ONLY — it is deliberately separate from the per-action
    /// browser timeout (which is unchanged and applies AFTER the slot is held).
    /// Down from 60 s: with per-agent tab ownership the only thing that can
    /// be ahead in a tab's queue is the same caller's previous action.
    private static let serialWaitTimeout: TimeInterval = 20

    /// Observation only. All timers are derived by the registry's single
    /// lease registry; removing a tab tears down its native manager first.
    @Published var tabs: [Tab] = []
    // [T-p2-shared-workspace] One pool can now serve a parent agent and its
    // helpers. Each agent (`owner` = its session id) keeps its own default
    // tab, so an implicit-tab action from one agent never lands on the tab
    // the other is driving; explicit `tab_id` still reaches any tab.
    /// tab id → owner session id (the agent that opened / last drove it).
    private(set) var tabOwner: [Int: String] = [:]
    /// owner session id → the tab it acted on most recently.
    private var lastTabByOwner: [String: Int] = [:]

    /// The tab an implicit-tab action from `owner` should default to.
    // MARK: Ownership (T-browser-agent-isolation)
    //
    // One pool is shared by a chat and every agent it delegates to. Tabs are
    // tagged with the session id that created them; the chat itself and a
    // human taking over (`owner == nil`) may use any tab, an AGENT may only
    // use its own. Agents get a small quota, never see other owners' tabs in
    // list_tabs, never move the chat's selected tab, and give their tabs back
    // when their job ends. This is what stops three parallel research agents
    // from navigating each other's pages away (seen on device 2026-09-04).

    /// Tabs an agent may open at once; the chat itself keeps `maxTabs`.
    static let agentTabQuota = 2
    /// Absolute pool ceiling while agents run (the registry's global cap and
    /// memory-pressure reclaim still apply on top).
    static let maxTabsWithAgents = 6

    /// The chat that owns this pool, or a human (nil) — full access.
    private func isPrivileged(_ owner: String?) -> Bool {
        owner == nil || owner == sessionId
    }

    private func agentOwners() -> Set<String> {
        Set(tabOwner.values).subtracting([sessionId ?? ""])
    }

    /// Pool ceiling right now: 3 alone, +2 per active agent, capped at 6.
    func effectiveMaxTabs(requestingOwner: String?) -> Int {
        var owners = agentOwners()
        if let o = requestingOwner, !isPrivileged(o) { owners.insert(o) }
        return owners.isEmpty ? Self.maxTabs : min(Self.maxTabs + Self.agentTabQuota * owners.count, Self.maxTabsWithAgents)
    }

    /// True when `owner` (an agent) may act on `tabId`.
    private func mayUse(tabId: Int, owner: String?) -> Bool {
        if isPrivileged(owner) { return true }
        return tabOwner[tabId] == owner
    }

    private func notYourTabError(_ tabId: Int, owner: String) -> BrowserActionResult {
        let mine = tabIds(ownedBy: owner)
        let hint = mine.isEmpty ? "open one with action: new_tab" : "use your own tab id(s) \(mine.map(String.init).joined(separator: ", ")) or action: new_tab"
        return .error("Tab \(tabId) belongs to another agent or to the main chat and cannot be used from here — \(hint). list_tabs shows only your tabs.")
    }

    /// Close every tab an agent owns and forget its bookkeeping. Called when
    /// the agent's job ends so the slots go back to the chat and to other
    /// agents. Idempotent.
    func releaseTabs(owner: String) {
        let mine = tabIds(ownedBy: owner)
        for id in mine { _ = closeTab(id: id) }
        lastTabByOwner.removeValue(forKey: owner)
        if !mine.isEmpty { logger.info("[agent] released \(mine.count) tab(s) of owner \(owner.prefix(8))") }
    }

    private func preferredTab(for owner: String?) -> Int? {
        guard let owner, let id = lastTabByOwner[owner], tabs.contains(where: { $0.id == id }) else { return nil }
        return id
    }

    /// Tabs currently attributed to `owner`.
    func tabIds(ownedBy owner: String) -> [Int] {
        tabOwner.filter { $0.value == owner }.map(\.key).sorted()
    }

    @Published var selectedTabId: Int = 0 {
        didSet {
            rebindLoadingObservation()
            if oldValue != selectedTabId, isVisible { refreshSelectedTabVisibility() }
        }
    }
    /// The GLOBAL default profile (Browser Settings / minis-config), as this
    /// pool last read it from UserDefaults. It decides what a tab is CREATED
    /// with; it does not describe the tabs that are already open - each tab
    /// keeps the profile it was created or last switched with, in its own
    /// `BrowserUseManager.currentProfile`. See `syncGlobalDefaultsFromStore()`.
    @Published var userAgentProfile: UserAgentProfile = .mobileSafari
    @Published var customUserAgentString: String = ""

    /// Global custom viewport. Zero means "use the UA profile default".
    /// Persisted across launches via UserDefaults, and like the profile above
    /// only a default for tabs created later. Session-level overrides
    /// live in `sessionViewportWidth`/`sessionViewportHeight`.
    @Published var customViewportWidth: Int = 0
    @Published var customViewportHeight: Int = 0

    /// Per-session viewport override set via the `set_viewport` action.
    /// When both > 0 these shadow the global custom viewport. Persisted in
    /// the session tabs file, not UserDefaults, and cleared by
    /// `set_viewport --reset`.
    @Published private(set) var sessionViewportWidth: Int = 0
    @Published private(set) var sessionViewportHeight: Int = 0

    // MARK: - UA Defaults Keys
    private static let uaProfileKey = "BrowserUserAgentProfile"
    private static let uaCustomStringKey = "BrowserCustomUserAgentString"

    // MARK: - Viewport Defaults Keys (global)
    private static let viewportWidthKey = "BrowserCustomViewportWidth"
    private static let viewportHeightKey = "BrowserCustomViewportHeight"

    /// Ordinary session id for its existing recovery file. A private pool only
    /// retains the captured identity; it never uses it as a persistence key.
    var sessionId: String? {
        didSet {
            guard browserPrivacyMode.isOrdinary, privacyIsValid(), let sessionId, sessionId != oldValue else { return }
            loadPersistedURLs()
        }
    }
    private var loadingObservation: AnyCancellable?

    /// Whether the active tab's webview is currently loading a page.
    @Published var isBrowserLoading: Bool = false

    /// Whether the agent is actively executing a browser action on any tab.
    var isAgentBrowsing: Bool {
        let now = leaseNow
        return tabs.contains { isTabInUse($0, at: now) }
    }

    /// The manager for the currently selected UI tab.
    var activeManager: BrowserUseManager? {
        tabs.first { $0.id == selectedTabId }?.manager
    }

    /// True when any tab is mid-navigation — used by the per-tool-call stop
    /// button to decide whether there's a browser load worth cancelling.
    /// [T-ios-browser-tool-stop-button]
    var hasLoadingTab: Bool {
        tabs.contains { $0.manager.isLoading }
    }

    /// Stop in-flight page loads on EVERY tab. A hung `navigate` awaits the
    /// manager's navigationContinuation, which `stopLoading()` resolves (WebKit
    /// fires didFailProvisionalNavigation/cancelled), so the awaited
    /// `execute(action:)` returns and the tool call completes. Mirrors the
    /// "one stop tap cancels every in-flight shell" semantics for the browser
    /// side. Returns the number of tabs that were actually loading.
    /// [T-ios-browser-tool-stop-button]
    @discardableResult
    func stopAllLoading() -> Int {
        var stopped = 0
        for tab in tabs where tab.manager.isLoading {
            tab.manager.stopLoading()
            stopped += 1
        }
        return stopped
    }

    /// Fail closed for an unknown/expired/advanced handle. Ordinary callers
    /// keep the default persistent handle; runtime creates private pools only
    /// with the frozen session handle and its validity closure.
    init(privacy: BrowserPrivacyMode = .ordinary(SessionHandle(id: "legacy-browser")),
         validatePrivacy: @escaping () -> Bool = { true },
         registry: BrowserTabPoolRegistry? = nil) {
        let resolvedRegistry = registry ?? .shared
        self.registry = resolvedRegistry
        self.leasePolicy = resolvedRegistry.policy
        self.poolID = BrowserTabPoolRegistry.allocatePoolID()
        self.browserPrivacyMode = privacy
        self.privacyIsValid = validatePrivacy
        self.ephemeralWebsiteDataStore = privacy.isEphemeral ? .nonPersistent() : nil
        syncGlobalDefaultsFromStore()
        if policy.totalTabs == 0 { _ = policy.setIdleTimeout(Self.storedIdleTimeout()) }
        self.registry.register(self)
        let nc = NotificationCenter.default
        notificationObservers.append(nc.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.setBrowserVisible(false) }
        })
        notificationObservers.append(nc.addObserver(forName: UIApplication.willResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.setBrowserVisible(false) }
        })
        #if DEBUG
        Self.debugInstance = self
        #endif
    }

    /// A session VM may know its frozen R20 handle after initialization. Bind
    /// exactly once while empty; switching an active pool is refused.
    func bindPrivacy(_ mode: BrowserPrivacyMode, validate: @escaping () -> Bool) {
        guard tabs.isEmpty, browserPrivacyMode == .denied else { return }
        guard let handle = mode.handle, !handle.id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              validate() else { return }
        browserPrivacyMode = mode
        privacyIsValid = validate
        if mode.isOrdinary, let sid = sessionId, !sid.isEmpty { loadPersistedURLs() }
    }

    deinit {
        leasePolicy.removePool(poolID)
        notificationObservers.forEach(NotificationCenter.default.removeObserver)
    }

    // MARK: - R20 lease/domain boundary

    /// Safe metadata for diagnostics, without a URL, title, or real id.
    func allowsDiagnostics(_ action: BrowserPrivacyAction) -> Bool {
        BrowserPrivacyPolicy.allows(action, mode: browserPrivacyMode) && privacyIsValid()
    }

    func allowsBrowserAction(_ action: BrowserPrivacyAction) -> Bool {
        privacyIsValid() && BrowserPrivacyPolicy.allows(browserPrivacyMode, revoked: false, expired: false,
            generationCurrent: privacyIsValid(), nativeIsolation: browserPrivacyMode.isEphemeral ? .ephemeralNonPersistent : .ordinaryDefault)
            && BrowserPrivacyPolicy.allows(action, mode: browserPrivacyMode)
    }

    var diagnosticsSessionLabel: String {
        guard browserPrivacyMode.isOrdinary else { return "private" }
        return String((sessionId ?? "unknown").prefix(8))
    }

    var hasActiveBrowserView: Bool { isVisible }

    func setBrowserVisible(_ visible: Bool) {
        guard privacyIsValid() else {
            isVisible = false
            if !tabs.isEmpty { teardownAllTabs() }
            return
        }
        guard visible != isVisible else { return }
        isVisible = visible
        if visible {
            refreshSelectedTabVisibility()
        } else {
            let now = leaseNow
            for tab in tabs {
                for role in [BrowserLeaseRole.visible, .userTakeover] where policy.hasRole(role, poolID: poolID, tabID: tab.id, generation: tab.generation, at: now) {
                    if case .granted(let token) = policy.acquire(poolID: poolID, tabID: tab.id, generation: tab.generation, role: role, at: now) {
                        _ = policy.release(token, at: now)
                    }
                }
            }
        }
        registry.rescheduleMaintenance()
    }

    private func releaseVisibleRoles(except tabId: Int?, at now: Date) {
        for tab in tabs where tab.id != tabId && policy.hasRole(.visible, poolID: poolID, tabID: tab.id, generation: tab.generation, at: now) {
            if case .granted(let token) = policy.acquire(poolID: poolID, tabID: tab.id, generation: tab.generation, role: .visible, at: now) {
                _ = policy.release(token, at: now)
            }
        }
    }

    fileprivate func refreshVisibilityFromLifecycle() {
        guard UIApplication.shared.applicationState == .active else { return }
        guard privacyIsValid() else { setBrowserVisible(false); return }
        setBrowserVisible(sheetPresentationDepth > 0)
    }

    private func refreshSelectedTabVisibility() {
        guard isVisible else { return }
        let now = leaseNow
        for tab in tabs where policy.hasRole(.visible, poolID: poolID, tabID: tab.id, generation: tab.generation, at: now) {
            if case .granted(let token) = policy.acquire(poolID: poolID, tabID: tab.id, generation: tab.generation, role: .visible, at: now) {
                _ = policy.release(token, at: now)
            }
        }
        if let id = tabs.first(where: { $0.id == selectedTabId })?.id ?? tabs.first?.id {
            releaseVisibleRoles(except: id, at: now)
            _ = acquireRole(.visible, forTab: id, at: now)
        }
        registry.rescheduleMaintenance()
    }

    /// The owning sheet calls this onAppear and onDisappear. It is separate
    /// from the UI's local `tookOver` flag: the lifecycle registry owns the
    /// durable protection until the sheet really leaves or the tab changes.
    func noteBrowserSheetPresented(_ presented: Bool) {
        guard privacyIsValid() else { isVisible = false; if !tabs.isEmpty { teardownAllTabs() }; return }
        if presented {
            sheetPresentationDepth += 1
            if !isVisible { setBrowserVisible(true) }
        } else {
            sheetPresentationDepth = max(0, sheetPresentationDepth - 1)
            if sheetPresentationDepth == 0 { setBrowserVisible(false) }
        }
    }

    /// User takeover is a protective role, not a single boolean that can be
    /// accidentally cleared by the agent's completion callback. Keep the
    /// token id in the policy so repeated notifications are idempotent.
    func beginUserTakeover(tabId: Int? = nil) -> BrowserLeaseToken? {
        let id = tabId ?? selectedTabId
        if case .granted(let token) = acquireRole(.userTakeover, forTab: id) { return token }
        return nil
    }

    func endUserTakeover(tabId: Int? = nil) {
        let id = tabId ?? selectedTabId
        let now = leaseNow
        guard let tab = tabs.first(where: { $0.id == id }),
              policy.hasRole(.userTakeover, poolID: poolID, tabID: id, generation: tab.generation, at: now),
              case .granted(let token) = policy.acquire(poolID: poolID, tabID: id, generation: tab.generation, role: .userTakeover, at: now) else { return }
        _ = policy.release(token, at: now)
        registry.rescheduleMaintenance()
    }

    private func acquireRole(_ role: BrowserLeaseRole, forTab id: Int, at now: Date? = nil) -> BrowserLeaseGrant {
        guard privacyIsValid(), let tab = tabs.first(where: { $0.id == id }) else { return .unavailable }
        let grant = policy.acquire(poolID: poolID, tabID: id, generation: tab.generation, role: role, at: now ?? leaseNow)
        if case .granted = grant { registry.rescheduleMaintenance() }
        return grant
    }

    func isTabInUse(_ tab: Tab, at now: Date? = nil) -> Bool {
        policy.isAgentInUse(poolID: poolID, tabID: tab.id, generation: tab.generation, at: now ?? leaseNow)
    }

    func lastActivity(for tab: Tab) -> Date {
        let idle = policy.idleDeadline(poolID: poolID, tabID: tab.id, generation: tab.generation) ?? tab.lastActivityDate
        return idle.addingTimeInterval(-policy.idleTimeout)
    }

    private func attachTab(manager: BrowserUseManager, id: Int) -> Tab {
        nextTabGeneration &+= 1
        if nextTabGeneration == 0 { nextTabGeneration = 1 }
        let generation = nextTabGeneration
        guard privacyIsValid() else {
            manager.tearDownBrowserResources(erasePrivateStore: false)
            return Tab(id: id, manager: manager, generation: 0)
        }
        manager.onRuntimeRevoked = { [weak self] in self?.teardownAllTabs() }
        manager.configureRuntimeGate { [weak self, weak manager] in
            guard let self, let manager else { return false }
            return self.privacyIsValid() && self.tabs.contains { $0.manager === manager && $0.id == id }
        }
        guard policy.registerTab(poolID: poolID, tabID: id, generation: generation, at: leaseNow) != nil else {
            manager.tearDownBrowserResources()
            return Tab(id: id, manager: manager, generation: 0)
        }
        tabGenerations[id] = generation
        manager.onDownloadTransferChange = { [weak self, weak manager] active, downloadID in
            guard let self, let manager, let tab = self.tabs.first(where: { $0.manager === manager }) else { return }
            _ = self.updateTransfer(for: tab.id, downloadID: downloadID, active: active)
        }
        manager.onWebViewReplaced = { [weak self] in
            guard let self else { return }
            if let viewKey = self.policy.rotateView(poolID: self.poolID, tabID: id, at: self.leaseNow),
               let index = self.tabs.firstIndex(where: { $0.id == id }) {
                self.tabs[index].generation = viewKey.generation
                let refreshed = self.tabs[index]
                self.tabs[index] = refreshed
                if self.isVisible { self.refreshSelectedTabVisibility() }
            }
            self.registry.rescheduleMaintenance()
        }
        return Tab(id: id, manager: manager, generation: generation)
    }

    /// Necessary file transfers keep the tab alive across action completion.
    /// Wired from the manager's download delegate lifecycle.
    @discardableResult
    func updateTransfer(for tabId: Int, downloadID: ObjectIdentifier, active: Bool) -> BrowserLeaseToken? {
        guard let tab = tabs.first(where: { $0.id == tabId }) else { return nil }
        if active {
            guard transferTokens[downloadID] == nil,
                  case .granted(let token) = policy.acquire(poolID: poolID, tabID: tabId, generation: tab.generation, role: .transfer, at: leaseNow) else { return nil }
            transferTokens[downloadID] = token
            registry.rescheduleMaintenance()
            return token
        }
        guard let token = transferTokens.removeValue(forKey: downloadID) else { return nil }
        _ = policy.release(token, at: leaseNow)
        registry.rescheduleMaintenance()
        return token
    }

    /// Stop all new work and revoke a destroyed/expired session. This is called
    /// by the owner when its SessionHandle is no longer valid; it never calls
    /// deletePersistedData or clears ordinary cookies.
    func teardownAllTabs() {
        for tab in tabs {
            let id = tab.id
            let gen = tab.generation
            if let abort = inFlightAborts[id] { abort.abort() }
            policy.removeTab(poolID: poolID, tabID: id, generation: gen)
            transferTokens = transferTokens.filter { $0.value.tab.poolID != poolID || $0.value.tab.tabID != id }
            tab.manager.tearDownBrowserResources(erasePrivateStore: false)
            tabGenerations.removeValue(forKey: id)
        }
        tabs.removeAll()
        savedURLs.removeAll()
        tabOwner.removeAll()
        lastTabByOwner.removeAll()
        loadingObservation?.cancel()
        loadingObservation = nil
        isBrowserLoading = false
        for slot in tabSlots.values { slot.cancelAllWaiters() }
        tabSlots.removeAll()
        inFlightAborts.removeAll()
        transferTokens.removeAll()
        if let store = ephemeralWebsiteDataStore {
            store.removeData(ofTypes: WKWebsiteDataStore.allWebsiteDataTypes(), modifiedSince: .distantPast) {}
        }
        registry.rescheduleMaintenance()
    }

    /// Re-subscribe to the active manager's `isLoading` so `isBrowserLoading` stays in sync.
    private func rebindLoadingObservation() {
        loadingObservation?.cancel()
        refreshSelectedTabVisibility()
        guard let mgr = activeManager else {
            isBrowserLoading = false
            return
        }
        isBrowserLoading = mgr.isLoading
        loadingObservation = mgr.$isLoading
            .receive(on: DispatchQueue.main)
            .sink { [weak self] loading in
                self?.isBrowserLoading = loading
            }
    }

    // MARK: - Tab Lifecycle

    /// Compatibility entry point. It no longer creates a tab while ignoring a
    /// full registry; the tool path uses `execute`'s busy result instead.
    func acquireTab() -> Int {
        if let tab = tabs.first(where: { $0.id == 0 }), !isTabInUse(tab) { return 0 }
        if tabs.contains(where: { $0.id == 0 }) { return 0 }
        return createTabWithCapacity(url: nil, owner: nil, select: true)?.tabId ?? 0
    }

    private func createTabWithCapacity(url: String?, owner: String?, select: Bool) -> BrowserActionResult? {
        guard privacyIsValid(), tabs.count < effectiveMaxTabs(requestingOwner: owner) else {
            return .error("Browser is busy: its tab capacity is full or this session is no longer available. Retry after a tab closes.")
        }
        guard registry.requestSlot(for: self) else {
            return .error("Browser is busy: the shared tab capacity is full with active or visible tabs. Retry shortly without closing another session's work.")
        }
        let nextId = (tabs.map(\.id).max() ?? -1) + 1
        let manager = makeManager()
        let tab = attachTab(manager: manager, id: nextId)
        guard tab.generation > 0 else {
            return .error("Browser is busy: no lease slot is available. Retry shortly.")
        }
        tabs.append(tab)
        if select { selectedTabId = nextId }
        registry.rescheduleMaintenance()
        if let owner { tabOwner[nextId] = owner; lastTabByOwner[owner] = nextId }
        let trimmed = url?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let trimmed, !trimmed.isEmpty {
            guard allowsBrowserAction(.navigate) else { return .error("This browser session cannot navigate.") }
            manager.loadURL(trimmed)
        } else if browserPrivacyMode.isOrdinary {
            restoreSavedURL(for: nextId, manager: manager)
        }
        // Do not put URLs or titles in persistent logs, including ordinary mode.
        logger.info("Created browser tab id=\(nextId) total=\(self.tabs.count)")
        let suffix = trimmed?.isEmpty == false ? " at \(trimmed!)" : ""
        return BrowserActionResult(text: "Opened new tab \(nextId)\(suffix). You now have \(tabs.count) tab(s). Use tab_id: \(nextId) to target this tab.", tabId: nextId)
    }

    /// Ensure tab 0 exists for user-facing display without marking it as busy.
    func ensureTabForUI() {
        guard privacyIsValid(), !tabs.contains(where: { $0.id == 0 }) else { return }
        _ = createTabWithCapacity(url: nil, owner: nil, select: true)
    }

    /// Create a new tab (up to maxTabs). Returns a result with the new tab ID or an error.
    func newTab(url: String? = nil, owner: String? = nil) -> BrowserActionResult {
        if let owner, !isPrivileged(owner) {
            let mine = tabIds(ownedBy: owner)
            if mine.count >= Self.agentTabQuota {
                return .error("You already have \(mine.count) tab(s) (limit \(Self.agentTabQuota) per agent). Reuse tab id(s) \(mine.map(String.init).joined(separator: ", ")) — navigate them to the next page — or close_tab one of yours first.")
            }
        }
        let ceiling = effectiveMaxTabs(requestingOwner: owner)
        guard tabs.count < ceiling else {
            return isPrivileged(owner)
                ? .error("Browser is busy: maximum of \(ceiling) tabs reached. Close a tab or retry shortly.")
                : .error("Browser is busy: your tab limit is \(ceiling). Reuse your own tab or retry after a tab closes.")
        }
        guard let created = createTabWithCapacity(url: url, owner: owner, select: true) else {
            return .error("Browser is busy: no tab can be created right now. Retry shortly.")
        }
        return created
    }

    /// Open a URL in a new tab, or in the current tab if at max capacity.
    func openURL(_ url: URL) {
        if tabs.count < Self.maxTabs {
            _ = newTab(url: url.absoluteString)
        } else {
            // At capacity — load in current tab
            touchActivity()
            activeManager?.loadURL(url.absoluteString)
        }
    }

    /// Create a new tab using a pre-built WKWebViewConfiguration (for window.open / OAuth popups).
    /// Returns the new tab's WKWebView so the opener retains a window.opener reference.
    /// WebKit will automatically load the navigation into the returned WKWebView.
    @discardableResult
    func openWithConfiguration(_ configuration: WKWebViewConfiguration, url: URL?) -> WKWebView? {
        // Never transplant an opener's cookies/configuration into another
        // domain. Reject a cross-domain popup and never silently navigate the
        // opener's current tab as a substitute.
        guard privacyIsValid(), allowsBrowserAction(.windowOpen), tabs.count < Self.maxTabs,
               url.map({ browserPrivacyMode.isOrdinary || BrowserLogSanitizer.isWebScheme($0.absoluteString) }) ?? true,
              registry.requestSlot(for: self) else {
            logger.info("Suppressing window.open: domain boundary or tab capacity")
            return nil
        }
        let nextId = (tabs.map(\.id).max() ?? -1) + 1
        syncGlobalDefaultsFromStore()
        let ua = resolvedUserAgentString()
        let vp = resolvedViewportSize()
        let manager = BrowserUseManager(profile: userAgentProfile, customString: ua,
                                        configuration: configuration,
                                        viewportWidth: vp.width, viewportHeight: vp.height,
                                        browserPrivacy: browserPrivacyMode,
                                        ephemeralStore: ephemeralWebsiteDataStore)
        let tab = attachTab(manager: manager, id: nextId)
        guard tab.generation > 0 else { return nil }
        tabs.append(tab)
        selectedTabId = nextId
        registry.rescheduleMaintenance()
        logger.info("Created popup tab id=\(nextId) total=\(self.tabs.count)")
        return manager.webView
    }

    /// Close the tab that owns the given WKWebView (called when window.close() fires).
    func closeWebView(_ webView: WKWebView) {
        if let tab = tabs.first(where: { $0.manager.webView === webView }) {
            _ = closeTab(id: tab.id)
        }
    }

    /// Close a specific tab and release its manager, delegates, observer and
    /// exact-generation leases. A normal session can still restore a URL; a
    /// private session never writes/removes a normal recovery file here.
    func closeTab(id: Int) -> BrowserActionResult {
        guard let idx = tabs.firstIndex(where: { $0.id == id }) else {
            return .error("No tab with id \(id)")
        }
        let tab = tabs[idx]
        savedURLs.removeValue(forKey: id)
        policy.removeTab(poolID: poolID, tabID: id, generation: tab.generation)
        transferTokens = transferTokens.filter { $0.value.tab.poolID != poolID || $0.value.tab.tabID != id }
        tabGenerations.removeValue(forKey: id)
        if browserPrivacyMode.isOrdinary, privacyIsValid(), !tab.manager.currentURL.isEmpty {
            savedURLs[id] = tab.manager.currentURL
        }
        tabSlots[id]?.cancelAllWaiters()
        tabSlots.removeValue(forKey: id)
        inFlightAborts.removeValue(forKey: id)?.abort()
        tab.manager.tearDownBrowserResources(erasePrivateStore: false)
        tabs.remove(at: idx)
        tabOwner.removeValue(forKey: id)
        for (o, t) in lastTabByOwner where t == id { lastTabByOwner.removeValue(forKey: o) }
        if selectedTabId == id { selectedTabId = tabs.first?.id ?? 0 }
        if isVisible { refreshSelectedTabVisibility() }
        persistURLs()
        registry.rescheduleMaintenance()
        if let next = tabs.first(where: { $0.id == selectedTabId }) { _ = acquireRole(.visible, forTab: next.id) }
        logger.info("Closed browser tab id=\(id) remaining=\(self.tabs.count)")
        return BrowserActionResult(text: "Closed tab \(id). \(tabs.count) tab(s) remaining.")
    }

    /// List all open tabs with their URLs and titles.
    func listTabs(owner: String? = nil) -> BrowserActionResult {
        // An agent sees only its own tabs; the chat / a human sees everything
        // with each agent's tabs tagged.
        let visible = isPrivileged(owner) ? tabs : tabs.filter { tabOwner[$0.id] == owner }
        if visible.isEmpty {
            return BrowserActionResult(text: isPrivileged(owner)
                ? "No tabs open."
                : "You have no tabs yet (limit \(Self.agentTabQuota) per agent). Open one with action: new_tab, or just navigate.")
        }
        var lines: [String] = [isPrivileged(owner) ? "Open tabs:" : "Your tabs (\(visible.count)/\(Self.agentTabQuota)):"]
        for tab in visible {
            let url = tab.manager.currentURL.isEmpty ? "(blank)" : tab.manager.currentURL
            let title = tab.manager.pageTitle.isEmpty ? "(untitled)" : tab.manager.pageTitle
            let marker = isPrivileged(owner) && tab.id == selectedTabId ? " *" : ""
            let ownerTag = isPrivileged(owner)
                ? (tabOwner[tab.id].flatMap { $0 == sessionId ? nil : " [agent \($0.prefix(8))]" } ?? "")
                : ""
            lines.append("  Tab \(tab.id): \(title) — \(url)\(marker)\(ownerTag)")
        }
        return BrowserActionResult(text: lines.joined(separator: "\n"))
    }

    /// Acquire the serial slot for `tabId`, waiting at most `serialWaitTimeout`
    /// for the previous operation on that tab to finish. Returns a `release`
    /// closure on success (MUST be called when the operation completes, via
    /// `defer`), or `nil` if the wait timed out (caller should return the
    /// open-a-new-tab guidance error). The release is also what lets the NEXT
    /// queued operation for this tab proceed.
    ///
    /// Timeouts remove only the corresponding waiter. Never wait on another
    /// task's value: cancellation of that wait cannot interrupt the holder.
    private func acquireSerialSlot(tabId: Int) async -> (() -> Void)? {
        guard !Task.isCancelled else { return nil }
        let slot: TabSlot
        if let current = tabSlots[tabId] {
            slot = current
            guard await slot.wait(nanoseconds: UInt64(Self.serialWaitTimeout * 1_000_000_000)) else { return nil }
            if Task.isCancelled {
                _ = slot.handoff()
                return nil
            }
        } else {
            slot = TabSlot()
            tabSlots[tabId] = slot
        }
        var released = false
        return { [weak self] in
            guard !released else { return }
            released = true
            if !slot.handoff(), self?.tabSlots[tabId] === slot {
                self?.tabSlots.removeValue(forKey: tabId)
            }
        }
    }

    @MainActor final class TabSlot {
        private struct Waiter {
            let id: UUID
            let result: CheckedContinuation<Bool, Never>
            let deadline: Task<Void, Never>
            var cancelled = false
        }
        private var waiters: [Waiter] = []
        var waitingCount: Int { waiters.count }

        func wait(nanoseconds: UInt64) async -> Bool {
            let id = UUID()
            return await withTaskCancellationHandler {
                await withCheckedContinuation { continuation in
                    guard !Task.isCancelled else { continuation.resume(returning: false); return }
                    let deadline = Task { @MainActor [weak self] in
                        do { try await Task.sleep(nanoseconds: nanoseconds) }
                        catch { return }
                        self?.remove(id)
                    }
                    waiters.append(Waiter(id: id, result: continuation, deadline: deadline))
                }
            } onCancel: {
                Task { @MainActor [weak self] in self?.remove(id) }
            }
        }

        private func remove(_ id: UUID) {
            guard let i = waiters.firstIndex(where: { $0.id == id }) else { return }
            var waiter = waiters.remove(at: i)
            waiter.cancelled = true
            waiter.deadline.cancel()
            waiter.result.resume(returning: false)
        }

        func handoff() -> Bool {
            // Skip already-cancelled waiters: cancellation hops to MainActor, and
            // the slot can release before that hop runs. Never hand a slot to a
            // cancelled caller merely because its tombstone is still queued.
            while !waiters.isEmpty {
                var waiter = waiters.removeFirst()
                waiter.deadline.cancel()
                guard !waiter.cancelled else { continue }
                waiter.result.resume(returning: true)
                return true
            }
            return false
        }

        func cancelAllWaiters() {
            while !waiters.isEmpty {
                var waiter = waiters.removeFirst()
                waiter.deadline.cancel()
                waiter.cancelled = true
                waiter.result.resume(returning: false)
            }
        }
    }

    /// Execute a browser action on the specified tab (or default tab 0).
    ///
    /// `singleTab` (T-browser-executejs-stale-context-ios): when true, the
    /// implicit-tab fan-out below is bypassed and an action with no explicit
    /// `tab_id` always targets `selectedTabId` (the current / most-recently
    /// navigated tab), even while that tab is inside its inUse post-action
    /// grace window. This is the `minis-browser-use` CLI path: a human/script
    /// drives a SERIAL sequence (navigate → execute_js → navigate → …) and
    /// expects "read the page I just navigated to", so spreading the read
    /// across fan-out tabs (which the grace-based fan-out does, to keep the
    /// agent's CONCURRENT navigates from stomping each other) is wrong here.
    /// The per-tab serial slot below is still honoured, so concurrent calls
    /// on the same tab stay safe. Explicit `--tab-id` still routes normally.
    /// The agent tool path leaves this false → fan-out behaviour unchanged.
    /// [BrowserToolDiag] Resource/lifecycle tracing wrapper for the
    /// backgrounded-hang investigation (a browser action was observed not
    /// returning for ~287 minutes). This is the single chokepoint every browser
    /// action passes through, so instrumenting it covers the whole tool surface.
    ///
    /// The real body lives in `executeInner`. Wrapping rather than sprinkling
    /// `defer`s inside it is deliberate: `executeInner` has a dozen early
    /// `return`s plus a `throw` path, and a wrapper cannot be escaped by a
    /// future one — whereas an in-body flag would silently mis-report the day
    /// someone adds another `return`.
    func execute(
        action input: BrowserActionInput,
        singleTab: Bool = false,
        owner: String? = nil
    ) async throws -> BrowserActionResult {
        let diagId = BrowserResourceMonitor.shared.actionWillStart(
            action: input.action.rawValue, url: nil, tabId: input.tabId
        )
        // Action status is an enum/boolean only, never raw page errors or URLs.
        do {
            let result = try await executeInner(action: input, singleTab: singleTab, owner: owner)
            BrowserResourceMonitor.shared.actionDidFinish(diagId, success: result.success, error: nil)
            return result
        } catch {
            BrowserResourceMonitor.shared.actionDidFinish(diagId, success: false, error: "cancelled-or-threw")
            throw error
        }
    }

    private func executeInner(
        action input: BrowserActionInput,
        singleTab: Bool,
        owner: String?
    ) async throws -> BrowserActionResult {
        let poolStart = CFAbsoluteTimeGetCurrent()
        // The tab an implicit (no tab_id) action from this agent falls back to.
        let implicitDefault = preferredTab(for: owner) ?? selectedTabId
        logger.info("[PoolTiming] enter action=\(input.action.rawValue) tab_id=\(input.tabId.map(String.init) ?? "nil") singleTab=\(singleTab)")

        guard privacyIsValid() else {
            return .error("This browser session is no longer available. No page or file was changed.")
        }
        // Handle tab management actions
        switch input.action {
        case .newTab:
            // Pass input.url through so the new tab actually loads it — Android
            // already does this (BrowserTabPool.kt NEW_TAB branch).
            // [T-ios-new-tab-url-dropped]
            return newTab(url: input.url, owner: owner)
        case .closeTab:
            let tabId = input.tabId ?? implicitDefault
            if let owner, !mayUse(tabId: tabId, owner: owner) { return notYourTabError(tabId, owner: owner) }
            return closeTab(id: tabId)
        case .listTabs:
            return listTabs(owner: owner)
        default:
            break
        }

        // set_user_agent with a missing or unknown profile is an error, said
        // before any tab is picked or created. It used to fall back to mobile
        // Safari silently, so `user_agent: "desktop"` switched to MOBILE.
        if input.action == .setUserAgent, input.userAgent == nil {
            return .error(UserAgentProfile.invalidArgumentMessage(raw: input.userAgentRaw))
        }

        // Determine which tab to target.
        // Always go through ensureDefaultTab() when no tabs exist, even if
        // the model explicitly sends tab_id: 0 (which makes input.tabId non-nil).
        //
        // `explicitTabId`: did the model pin a specific tab? When it did NOT and
        // two such calls run concurrently (TaskGroup), both would otherwise land
        // on the SAME default tab and stomp / serialize-into-a-near-deadlock.
        // For an implicit-tab content action, if the default tab is already busy
        // with a sibling op AND we can still open another tab, give this call its
        // own fresh tab so the two navigates run in parallel and produce two tabs
        // (T-browser-use-per-tab-serial-ios — user's "should create two tabs, not
        // deadlock"). Only same explicit tab_id gets serialized below.
        let explicitTabId = input.tabId != nil
        // [T-ios-browser-readaction-tabid-monotonic-leak] Only *open-page*
        // actions (navigate) may fan out / create a fresh tab. Every other
        // action — read (get_readable, screenshot, get_text, get_page_info,
        // find_elements, get_backbone, get_cookies), exec (execute_js), and
        // operate (click, type, scroll, hover, …) — must run on an EXISTING
        // tab: the explicit tab_id if given, else the current / most-recently
        // active tab. Without this, a read action issued right after a
        // navigate saw tab 0 still `inUse` inside its 15s post-action grace,
        // found "no free tab", and fanned out to a blank new tab (the
        // monotonic 0→1→2 leak that returned empty text / blank screenshots).
        let isOpenPageAction = (input.action == .navigate)
        let targetId: Int
        // Set when an implicit navigate REUSES an idle tab that held a different
        // page — surfaced in the result so the model isn't left thinking the tab
        // still shows its old site. [T-browser-tab-reuse-silent-switch]
        var reusedTabSwitch: (tabId: Int, oldURL: String)? = nil
        if let requestedId = input.tabId, tabs.contains(where: { $0.id == requestedId }) {
            if let owner, !mayUse(tabId: requestedId, owner: owner) {
                return notYourTabError(requestedId, owner: owner)
            }
            targetId = requestedId
        } else if let owner, !isPrivileged(owner), !explicitTabId {
            // An agent's implicit target: its own last tab, else a free tab it
            // owns, else a fresh tab within its quota — NEVER the chat's
            // selected tab or another agent's.
            if let own = preferredTab(for: owner), mayUse(tabId: own, owner: owner) {
                targetId = own
            } else if let free = tabs.first(where: { !isTabInUse($0) && tabOwner[$0.id] == owner }) {
                targetId = free.id
            } else {
                let created = newTab(url: nil, owner: owner)
                guard let id = created.tabId else { return created }
                targetId = id
            }
        } else if !isOpenPageAction {
            // Read / exec / operate action without a valid explicit tab_id:
            // follow the current tab (selectedTabId) when it exists; otherwise
            // open the default tab. NEVER fan out to a fresh blank tab and
            // never block on a serial slot to acquire one — just target the
            // tab the agent is already looking at.
            let probe = input.tabId ?? implicitDefault
            targetId = tabs.contains(where: { $0.id == implicitDefault })
                ? implicitDefault
                : ensureDefaultTab()
        } else {
            // Before creating a default tab, surface a one-shot preempt
            // notice if the requested-or-default id was just reclaimed.
            // The agent's retry of this same action will sail through.
            let probe = input.tabId ?? 0
            // Implicit-tab content action: per spec [T-browser-implicit-tab-inuse-until-load-ios]
            // NEVER dispatch onto a tab that's still inUse (action in flight OR
            // within the 15s post-action grace). Otherwise back-to-back
            // navigates land on tab 0 and stomp each other's URLs. Try:
            //   1. Pick any existing tab whose `inUse=false` (prefers reuse).
            //   2. Otherwise, if capacity remains, fan out to a fresh tab.
            //   3. Otherwise, fall back to ensureDefaultTab() — at full
            //      capacity with everything busy, the agent will hit the
            //      serial-slot wait below or return a busy hint.
            if singleTab {
                // CLI single-tab mode: never fan out. Stick to the current /
                // most-recently navigated tab so a serial navigate → read
                // sequence reads the page it just loaded. ensureDefaultTab()
                // already returns selectedTabId when that tab exists, and
                // creates tab 0 (selecting it) when the pool is empty.
                targetId = tabs.contains(where: { $0.id == implicitDefault })
                    ? implicitDefault
                    : ensureDefaultTab()
            } else if !explicitTabId {
                // [T-p2-shared-workspace] Only reuse a tab that is free AND
                // either unowned or this agent's own: the parent's idle tab
                // must not be navigated away by a helper's implicit open
                // (device run 20:57 clobbered example.com with wikipedia).
                if let freeTab = tabs.first(where: { t in
                    !isTabInUse(t) && (owner == nil || tabOwner[t.id] == nil || tabOwner[t.id] == owner)
                }) {
                    targetId = freeTab.id
                    // [T-browser-tab-reuse-silent-switch] We're about to REUSE an
                    // idle tab that already holds a page (not a blank fresh tab)
                    // for a new navigate. Its id stays the same but its content is
                    // about to change out from under any earlier task that still
                    // thinks "tab N == the old site". Capture the old URL so the
                    // navigate result can tell the model the tab was repurposed.
                    let oldURL = freeTab.manager.currentURL
                    if !oldURL.isEmpty, oldURL != "about:blank",
                       let newURL = input.url, oldURL != newURL {
                        reusedTabSwitch = (tabId: freeTab.id, oldURL: oldURL)
                    }
                } else if tabs.count < effectiveMaxTabs(requestingOwner: owner),
                          let created = createTabWithCapacity(url: nil, owner: nil, select: false),
                          let nextId = created.tabId {
                    targetId = nextId
                } else if tabs.isEmpty {
                    return .error("Browser is busy: no tab can be opened right now. Retry shortly.")
                } else {
                    targetId = tabs.first(where: { $0.id == implicitDefault })?.id ?? tabs[0].id
                }
            } else {
                targetId = ensureDefaultTab()
            }
        }
        let tabResolvedMs = Int((CFAbsoluteTimeGetCurrent() - poolStart) * 1000)
        logger.info("[PoolTiming] tab_resolved elapsed=\(tabResolvedMs)ms targetId=\(targetId) action=\(input.action.rawValue)")
        guard let initialTab = tabs.first(where: { $0.id == targetId }) else {
            return .error("No tab with id \(targetId). Use list_tabs to see open tabs.")
        }
        let actionGeneration = initialTab.generation

        // The action first waits as `.waiting`, then promotes the SAME logical
        // lease only after it owns the serial slot. It never writes inUse early,
        // and no grace runs while a second action is queued or executing.
        guard case .granted(let waitingLease) = acquireRole(.waiting, forTab: targetId) else {
            return .error("Browser is busy: tab \(targetId) has too many pending actions or is being operated by the user. Retry shortly.")
        }
        var executionLease: BrowserLeaseToken? = nil
        defer {
            _ = policy.release(executionLease ?? waitingLease, at: leaseNow)
            registry.rescheduleMaintenance()
        }
        if isPrivileged(owner) { selectedTabId = targetId }
        if let owner {
            lastTabByOwner[owner] = targetId
            if tabOwner[targetId] == nil { tabOwner[targetId] = owner }
        }

        // Session-scoped viewport override. --reset clears, otherwise set.
        if input.action == .setViewport {
            if input.viewportReset == true {
                resetSessionViewport()
                let vp = resolvedViewportSize()
                return BrowserActionResult(
                    text: "Viewport reset to default (\(vp.width)x\(vp.height))"
                )
            }
            guard let w = input.viewportWidth, let h = input.viewportHeight,
                  w > 0, h > 0 else {
                return .error("set_viewport requires positive viewport_width and viewport_height, or reset=true")
            }
            setSessionViewport(width: w, height: h)
            return BrowserActionResult(
                text: "Viewport set to \(w)x\(h) for this session"
            )
        }

        // [T-browser-use-per-tab-serial-ios] Serialize per tab id. Acquire the
        // tab's serial slot, waiting at most serialWaitTimeout for any
        // in-flight op on this SAME tab. On timeout, tell the model to open a
        // fresh tab instead of contending. This wait is independent of the
        // per-action browser timeout below (manager.execute), which is unchanged.
        let serialWaitStart = CFAbsoluteTimeGetCurrent()
        guard let releaseSerialSlot = await acquireSerialSlot(tabId: targetId) else {
            let serialWaitMs = Int((CFAbsoluteTimeGetCurrent() - serialWaitStart) * 1000)
            logger.info("[PoolTiming] serial_slot_timeout elapsed=\(serialWaitMs)ms tab=\(targetId) action=\(input.action.rawValue)")
            if Task.isCancelled { throw CancellationError() }
            return .error("Browser is busy: tab \(targetId) is still in use. Retry shortly, or use a different tab.")
        }
        let serialAcquiredMs = Int((CFAbsoluteTimeGetCurrent() - serialWaitStart) * 1000)
        if serialAcquiredMs > 100 {
            logger.info("[PoolTiming] serial_slot_waited elapsed=\(serialAcquiredMs)ms tab=\(targetId)")
        }
        defer { releaseSerialSlot() }
        guard let liveIdx = tabs.firstIndex(where: { $0.id == targetId }) else {
            return .error("No tab with id \(targetId). Use list_tabs to see open tabs.")
        }
        guard tabs[liveIdx].generation == actionGeneration else {
            return .error("Browser tab \(targetId) was replaced or closed while waiting. Retry on the current tab.")
        }
        if policy.hasRole(.userTakeover, poolID: poolID, tabID: targetId, generation: actionGeneration, at: leaseNow) {
            return .error("Browser is busy: the user has taken over tab \(targetId). Retry after they finish.")
        }
        guard let executing = policy.promoteToExecuting(waitingLease, at: leaseNow) else {
            return .error("Browser tab \(targetId) was replaced or closed while waiting. Retry on the current tab.")
        }
        executionLease = executing
        let manager = tabs[liveIdx].manager
        guard manager.browserCanRun else {
            return .error("This browser session is no longer available. No page or file was changed.")
        }
        if input.action == .getCookies, let error = privacyDeniedForExecution(.getCookies, manager: manager) { return error }
        if input.action == .fetch, let error = privacyDeniedForExecution(.fetch, manager: manager) { return error }
        if input.action == .screenshot, let error = privacyDeniedForExecution(.screenshot, manager: manager) { return error }

        // set_user_agent switches THIS tab and nothing else. Done here, inside
        // the tab's serial slot, so the WebView is not swapped under another
        // action that is still running on the same tab.
        if input.action == .setUserAgent, let profile = input.userAgent {
            return setUserAgent(profile, onTab: targetId, manager: manager)
        }
        let managerStart = CFAbsoluteTimeGetCurrent()
        logger.info("[PoolTiming] manager_execute_start elapsed=\(Int((managerStart - poolStart) * 1000))ms tab=\(targetId) action=\(input.action.rawValue)")
        let result: BrowserActionResult
        do {
            // [T-browser-bg-stuck-diag] Hard wall-clock ceiling on a single
            // browser action. Beyond this the tab is considered DEAD, not slow:
            // on-device testing proved a WebContent process whose JS main thread
            // is pinned cannot be recovered by stopLoading / reload / loadBlank
            // (those messages queue behind the wedged thread and never run) — the
            // ONLY recovery is to drop the whole WKWebView and open a fresh tab
            // (a new tab gets its own WebContent process, verified responsive in
            // ~3ms). So on timeout we do exactly that and hand the model the new
            // tab id plus the reason, letting it decide whether to retry there.
            var r = try await withDeadOnTimeout(
                targetId: targetId,
                action: input.action.rawValue
            ) {
                try await manager.execute(action: input)
            }
            try Task.checkCancellation()
            guard manager.browserCanRun,
                  tabs.contains(where: { $0.id == targetId && $0.generation == actionGeneration && $0.manager === manager }) else {
                return .error("Browser tab was replaced, closed, or revoked before the action finished.")
            }
            let managerMs = Int((CFAbsoluteTimeGetCurrent() - managerStart) * 1000)
            logger.info("[PoolTiming] manager_execute_done elapsed=\(managerMs)ms tab=\(targetId) action=\(input.action.rawValue)")
            let pageURL = manager.webView.url?.absoluteString ?? manager.currentURL
            if BrowserPrivacyPolicy.canReturnURLToCaller(browserPrivacyMode), !pageURL.isEmpty {
                r.pageURL = pageURL
            }
            // Stamp the verified targetId — NOT selectedTabId or anything else
            // the manager might infer from global state — onto both the
            // structured result and the human-readable text. Fan-out paths can
            // mutate selectedTabId mid-flight, so only `targetId` (computed at
            // dispatch time) is guaranteed to identify the tab this action
            // actually ran on. [T-ios-browser-result-tab-id]
            // [T-browser-tab-reuse-silent-switch] If this navigate repurposed an
            // idle tab that had a different page, prepend an explicit heads-up so
            // the model updates its mental model (tab N is now this URL, no longer
            // the old one) rather than operating on stale assumptions.
            if let sw = reusedTabSwitch, sw.tabId == targetId, r.success {
                if browserPrivacyMode.isOrdinary {
                    r.text = "[Note] Reused existing tab \(targetId): it previously showed \(sw.oldURL) and has now been navigated to the new URL. Any earlier content on tab \(targetId) is gone; use tab_id \(targetId) to operate on THIS page.\n" + r.text
                } else {
                    r.text = "[Note] Reused existing tab \(targetId) for a different page; earlier content is gone.\n" + r.text
                }
            }
            // [T-ios-js-dialogs-256] If this tab's page tried to open an
            // alert/confirm/prompt, the agent browser answered it with a
            // default rather than showing a modal (which would hang an
            // unattended loop). Surface that here, on the next result for this
            // tab, so the model can react — otherwise the interception is
            // invisible and it keeps assuming the page did what it asked.
            // Prepended so it is read before the result it qualifies; draining
            // clears the queue, so each dialog is reported exactly once.
            if let dialogReport = manager.drainInterceptedDialogReport() {
                r.text = dialogReport + r.text
            }
            result = Self.stampTabId(r, targetId: targetId)
        } catch let dead as ActionDeadTimeout {
            guard manager.browserCanRun,
                  tabs.contains(where: { $0.id == targetId && $0.generation == actionGeneration && $0.manager === manager }) else {
                return .error("Browser tab was replaced, closed, or revoked before recovery.")
            }
            // [T-browser-bg-stuck-diag] The action blew past actionDeadTimeout
            // — or [T-browser-cli-timeout-reclaim] its caller gave up on it
            // first (`abortedByCaller`) and asked for the tab back.
            // The tab is wedged and unrecoverable in place; drop it and open a
            // fresh one, then tell the model exactly what happened, on which new
            // tab it can continue, and (if known) the URL that hung — so it can
            // decide to retry there, try a different approach, or give up.
            let elapsed = Int(CFAbsoluteTimeGetCurrent() - managerStart)
            // [T-ios-js-dialogs-256] Drain BEFORE rebuildDeadTab, which destroys
            // this manager and would take the queue with it. A page that opened
            // a confirm() and then wedged is precisely the case where knowing
            // about the dialog explains the wedge, so this is the last chance to
            // tell the model — losing it here would be a silent, permanent drop.
            let deadTabDialogReport = manager.drainInterceptedDialogReport()
            let (replacement, deadURL) = rebuildDeadTab(oldId: targetId)
            guard let newId = replacement else {
                return .error("The unresponsive tab was closed, but a replacement could not be opened. Retry opening a tab.")
            }
            logger.warning("[PoolTiming] action_DEAD elapsed=\(elapsed)s tab=\(targetId) action=\(input.action.rawValue) abortedByCaller=\(dead.abortedByCaller) → rebuilt as tab \(newId)")
            let urlPart = deadURL.isEmpty || browserPrivacyMode.isEphemeral ? "" : " while on \(deadURL)"
            let ranFor = dead.abortedByCaller ? elapsed : Int(Self.actionDeadTimeout)
            var msg = "Browser tab \(targetId) became unresponsive: the '\(input.action.rawValue)' action ran for over \(ranFor)s without completing\(urlPart) — its web page most likely wedged (an infinite script, a never-completing navigation, or a background-suspended renderer). The tab could not be recovered and was closed. A fresh tab (id \(newId)) has been opened for you. To continue, retry on tab_id \(newId)"
            if !deadURL.isEmpty, browserPrivacyMode.isOrdinary { msg += " (e.g. navigate it to \(deadURL) again, or take a different approach if that page keeps hanging)" }
            msg += "."
            var r = BrowserActionResult(text: deadTabDialogReport.map { $0 + msg } ?? msg,
                                        success: false, tabId: newId)
            r.pageURL = BrowserPrivacyPolicy.canReturnURLToCaller(browserPrivacyMode) && !deadURL.isEmpty ? deadURL : nil
            return r
        } catch {
            throw error
        }
        persistURLs()
        let totalMs = Int((CFAbsoluteTimeGetCurrent() - poolStart) * 1000)
        logger.info("[PoolTiming] total elapsed=\(totalMs)ms tab=\(targetId) action=\(input.action.rawValue) success=\(result.success)")
        return result
    }

    /// Hard ceiling for a single browser action. Past this the tab is treated as
    /// DEAD (WebContent wedged / navigation never completing / JS thread pinned),
    /// not merely slow, and is dropped-and-rebuilt. Chosen well above any
    /// legitimate action: navigation's own timeout is 30s and the serial wait is
    /// 60s, so 300s only ever trips on a genuine wedge. [T-browser-bg-stuck-diag]
    #if DEBUG
    /// Test override so device tests can trip the dead-tab path without waiting
    /// the full 300s. Set via debug.browser.setDeadTimeout; nil → the real value.
    static var actionDeadTimeoutOverride: TimeInterval?
    static var actionDeadTimeout: TimeInterval { actionDeadTimeoutOverride ?? 300 }
    #else
    static let actionDeadTimeout: TimeInterval = 300
    #endif

    /// Thrown internally by `withDeadOnTimeout` when the wall clock elapses, or
    /// when the action is aborted from outside (`abortedByCaller`: the awaiting
    /// task was cancelled, or `abortAndRebuildTab` fired).
    private struct ActionDeadTimeout: Error {
        var abortedByCaller = false
    }

    /// One-shot race arbiter: exactly one of {operation completes, timer fires}
    /// resumes the awaiting continuation; the other's `finish` is dropped. The
    /// two racers land on different threads (a Task vs a GCD timer queue), hence
    /// the lock + `@unchecked Sendable`. `finish` may be called before `attach`
    /// (timer wins instantly), so a pending result is buffered until attach.
    private final class RaceBox: @unchecked Sendable {
        private let lock = NSLock()
        private var done = false
        private var cont: CheckedContinuation<BrowserActionResult, Error>?
        private var pending: Result<BrowserActionResult, Error>?
        var onFinish: (() -> Void)?

        func attach(_ c: CheckedContinuation<BrowserActionResult, Error>) {
            lock.lock()
            if let p = pending {                 // result already arrived
                lock.unlock(); c.resume(with: p); return
            }
            cont = c
            lock.unlock()
        }

        func finish(_ result: Result<BrowserActionResult, Error>) {
            lock.lock()
            if done { lock.unlock(); return }
            done = true
            let c = cont; cont = nil
            if c == nil { pending = result }     // finished before attach
            let cleanup = onFinish; onFinish = nil
            lock.unlock()
            cleanup?()
            c?.resume(with: result)
        }
    }

    /// Run `operation` with a wall-clock deadline. If it completes first, return
    /// its result. If the deadline hits first, the underlying WKWebView is
    /// unrecoverable (proven on device: stopLoading/reload/loadBlank all fail to
    /// unwedge a pinned WebContent) — so close the poisoned tab, open a fresh one
    /// (fresh WebContent process), and return an informative result carrying the
    /// NEW tab id and the reason, so the model can decide whether to retry there.
    ///
    /// The timer is a GCD wall-clock source, NOT `Task.sleep`: on-device testing
    /// showed Task timers get stretched several-fold under background CPU
    /// throttling even when the app is kept alive by audio, whereas a GCD timer
    /// on a background queue keeps firing on schedule.
    private func withDeadOnTimeout(
        targetId: Int,
        action: String,
        _ operation: @escaping () async throws -> BrowserActionResult
    ) async throws -> BrowserActionResult {
        let start = CFAbsoluteTimeGetCurrent()
        // Read the MainActor-isolated timeout once, here, so the nonisolated
        // timer task below captures a plain value.
        let deadline = Self.actionDeadTimeout
        logger.info("[DeadTimeout] armed deadline=\(Int(deadline))s tab=\(targetId) action=\(action)")
        // A structured TaskGroup will NOT work here: it implicitly awaits ALL
        // child tasks before returning, and the wedged `operation()` doesn't
        // honour cooperative cancellation (it's parked on a WebKit callback that
        // never fires), so the group would block on it for the full 40s+ anyway
        // — verified on device. Instead race two independent tasks through a
        // one-shot box: whoever resumes first wins, and we DON'T wait for the
        // loser. The wedged operation task is abandoned (it leaks until its
        // WebView is torn down by the tab rebuild, which is exactly what we do).
        // A caller that has already given up must not start work on the tab:
        // its cancellation would fire the abort below at once and rebuild a
        // tab that was never wedged.
        try Task.checkCancellation()
        let box = RaceBox()
        let opTask = Task {
            do { let r = try await operation(); box.finish(.success(r)) }
            catch { box.finish(.failure(error)) }
        }
        let timer = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
        timer.schedule(deadline: .now() + deadline)
        timer.setEventHandler {
            logger.warning("[DeadTimeout] FIRED tab=\(targetId) action=\(action)")
            box.finish(.failure(ActionDeadTimeout()))
        }
        timer.resume()
        box.onFinish = { timer.cancel(); opTask.cancel() }

        // [T-browser-cli-timeout-reclaim] Let the action be ended from outside
        // too — by `abortAndRebuildTab`, or by cancelling the task awaiting us
        // (the CLI bridge does that when the sandbox's 90s wait expires). The
        // continuation below ignores cancellation on its own, so without this a
        // caller that already gave up kept the tab's serial slot for the full
        // `deadline`, and every follow-up command on that tab timed out on it.
        let abortToken = nextSerialToken
        nextSerialToken &+= 1
        let abort: @Sendable () -> Void = {
            logger.warning("[DeadTimeout] ABORTED by caller tab=\(targetId) action=\(action)")
            box.finish(.failure(ActionDeadTimeout(abortedByCaller: true)))
        }
        inFlightAborts[targetId] = (abortToken, abort)
        defer {
            if inFlightAborts[targetId]?.token == abortToken {
                inFlightAborts.removeValue(forKey: targetId)
            }
        }

        let raced: BrowserActionResult = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { cont in
                box.attach(cont)
            }
        } onCancel: {
            abort()
        }
        return raced
    }

    /// [T-browser-cli-timeout-reclaim] OpenMinis#245. Abort the action holding
    /// `tabId`'s serial slot and replace the tab with a fresh WebView.
    ///
    /// Everything runs through the action's own dead-tab path: its op task is
    /// cancelled, `rebuildDeadTab` swaps in a fresh tab, and the slot is
    /// released by `executeInner`'s `defer`. That way the slot is never freed
    /// while the old action still thinks it holds it, and the tab is never
    /// rebuilt twice.
    ///
    /// Returns false when nothing is running on `tabId`. The tab is then left
    /// alone: nothing shows it is wedged, and rebuilding it would throw away a
    /// working page.
    @discardableResult
    func abortAndRebuildTab(tabId: Int) -> Bool {
        guard let entry = inFlightAborts[tabId] else {
            logger.info("[DeadTimeout] abortAndRebuildTab tab=\(tabId): no action in flight — tab left as is")
            return false
        }
        entry.abort()
        return true
    }

    /// Drop a wedged tab and open a fresh replacement. Returns the new tab id.
    /// Separated so both the timeout path and future callers can reuse it.
    /// Returns (newTabId, deadURL). deadURL is the last-known URL of the wedged
    /// tab, surfaced to the model so it can choose to re-navigate.
    private func rebuildDeadTab(oldId: Int) -> (newId: Int?, deadURL: String) {
        // Force-remove the poisoned tab. Its WKWebView is unrecoverable (proven
        // on device), so we simply drop it — removing it from `tabs` frees its
        // slot in the registry, which counts live tabs directly (no separate
        // release call). Stash the last-known URL for the model.
        let deadURL = tabs.first(where: { $0.id == oldId })?.manager.currentURL ?? ""
        if let old = tabs.first(where: { $0.id == oldId }) {
            policy.removeTab(poolID: poolID, tabID: old.id, generation: old.generation)
            transferTokens = transferTokens.filter { $0.value.tab.poolID != poolID || $0.value.tab.tabID != oldId }
            tabGenerations.removeValue(forKey: oldId)
            old.manager.tearDownBrowserResources(erasePrivateStore: false)
        }
        tabs.removeAll { $0.id == oldId }
        if selectedTabId == oldId { selectedTabId = tabs.first?.id ?? 0 }
        if isVisible { refreshSelectedTabVisibility() }

        // Open a fresh tab (its own WebContent process). newTab selects it.
        let r = newTab(url: nil)
        guard let newId = r.tabId else { registry.rescheduleMaintenance(); return (nil, deadURL) }
        logger.warning("[PoolTiming] tab_rebuilt oldTab=\(oldId) newTab=\(newId) url_bytes=\(BrowserLogSanitizer.urlBytes(deadURL)) — dead tab dropped, fresh WebContent opened")
        return (newId, deadURL)
    }

    /// Release all tabs (called when isProcessing → false). Keeps WKWebViews alive
    /// but stamps lastActivityDate so the idle timer can reclaim them later.
    func releaseAllTabs() {
        // End of a turn must not strip another queued action's lease or a
        // visible/takeover tab. Executing actions release on their own defer.
        if browserPrivacyMode.isEphemeral, !privacyIsValid() {
            teardownAllTabs()
            return
        }
        persistURLs()
        registry.rescheduleMaintenance()
        logger.info("Turn settled; leases remain authoritative total=\(self.tabs.count)")
    }

    /// Stamp `targetId` onto a tab-contextual result so the Agent can see
    /// exactly which tab it just operated on, with no need to guess for
    /// follow-up reads/scrolls. Sets the structured `tabId` field and appends
    /// a `  tab_id: <N>` line to the human-readable text in the same indent
    /// style as the existing `Title:` / `Viewport:` lines. Idempotent — if
    /// the text already mentions `tab_id:` (e.g. `newTab` already embeds it
    /// in its narrative), skip the append. [T-ios-browser-result-tab-id]
    private static func stampTabId(_ result: BrowserActionResult, targetId: Int) -> BrowserActionResult {
        var r = result
        r.tabId = targetId
        if !r.text.contains("tab_id:") {
            // Append on its own indented line, matching the existing key:value
            // style. Adds a leading newline iff the text isn't empty and
            // doesn't already end with one.
            let needsNewline = !r.text.isEmpty && !r.text.hasSuffix("\n")
            r.text = r.text + (needsNewline ? "\n" : "") + "  tab_id: \(targetId)"
        }
        return r
    }

    /// Real user input in the sheet (address submission, back/forward/reload)
    /// advances only the idle clock of the selected tab. No content is logged.
    func touchActivity() {
        guard privacyIsValid(), let tab = tabs.first(where: { $0.id == selectedTabId }) else { return }
        _ = policy.noteUserActivity(poolID: poolID, tabID: tab.id, generation: tab.generation, at: leaseNow)
        registry.rescheduleMaintenance()
    }

    // MARK: - Idle Eviction (single registry timer)

    /// Called only from the registry's derived nearest-deadline wakeup. Recheck
    /// the full identity and every live role in the policy before removing.
    @discardableResult
    func expireIdleTab(_ item: BrowserIdleExpiry, at now: Date, reason: BrowserExpiryReason = .idleTTL) -> Bool {
        guard item.tab.poolID == poolID else { return false }
        guard privacyIsValid() else { teardownAllTabs(); return false }
        guard let idx = tabs.firstIndex(where: { $0.id == item.tab.tabID && $0.generation == item.tab.generation }) else {
            // Drop the exact orphaned entry; a replacement has a new generation.
            policy.removeTab(poolID: poolID, tabID: item.tab.tabID, generation: item.tab.generation)
            return false
        }
        guard case .expired = policy.expireIfDue(poolID: poolID, tabID: item.tab.tabID,
                                                 generation: item.tab.generation, at: now, reason: reason) else { return false }
        transferTokens = transferTokens.filter { $0.value.tab.poolID != poolID || $0.value.tab.tabID != item.tab.tabID }
        let tab = tabs[idx]
        if browserPrivacyMode.isOrdinary, !tab.manager.currentURL.isEmpty { savedURLs[tab.id] = tab.manager.currentURL }
        tabGenerations.removeValue(forKey: item.tab.tabID)
        tab.manager.tearDownBrowserResources(erasePrivateStore: false)
        tabs.remove(at: idx)
        tabOwner.removeValue(forKey: item.tab.tabID)
        for (o, t) in lastTabByOwner where t == item.tab.tabID { lastTabByOwner.removeValue(forKey: o) }
        if selectedTabId == item.tab.tabID { selectedTabId = tabs.first?.id ?? 0 }
        if isVisible, let next = tabs.first(where: { $0.id == selectedTabId }) {
            _ = acquireRole(.visible, forTab: next.id)
        }
        persistURLs()
        logger.info("Reclaimed idle browser tab id=\(item.tab.tabID) reason=\(reason.rawValue)")
        return true
    }

    // MARK: - Registry-driven Eviction

    /// Only a genuinely idle tab (no active role, takeover, visibility, or
    /// grace) is eligible. Recheck the exact generation instead of trusting a
    /// tab number. Busy tabs are never preempted.
    @discardableResult
    func evictIdleForCapacity(_ item: BrowserIdleExpiry, at now: Date) -> Bool {
        guard privacyIsValid(), item.tab.poolID == poolID,
              let idx = tabs.firstIndex(where: { $0.id == item.tab.tabID && $0.generation == item.tab.generation }) else { return false }
        guard case .expired = policy.expireIfDue(poolID: poolID, tabID: item.tab.tabID,
                                                 generation: item.tab.generation, at: now, reason: .memoryPressure) else { return false }
        transferTokens = transferTokens.filter { $0.value.tab.poolID != poolID || $0.value.tab.tabID != item.tab.tabID }
        let tab = tabs[idx]
        if browserPrivacyMode.isOrdinary, !tab.manager.currentURL.isEmpty { savedURLs[tab.id] = tab.manager.currentURL }
        tab.manager.tearDownBrowserResources(erasePrivateStore: false)
        tabs.remove(at: idx)
        tabOwner.removeValue(forKey: tab.id)
        for (o, t) in lastTabByOwner where t == tab.id { lastTabByOwner.removeValue(forKey: o) }
        tabGenerations.removeValue(forKey: tab.id)
        if selectedTabId == tab.id { selectedTabId = tabs.first?.id ?? 0 }
        persistURLs()
        logger.info("Reclaimed idle browser tab id=\(tab.id) for shared capacity")
        return true
    }

    func evictTabForRegistry(id: Int) {
        guard let tab = tabs.first(where: { $0.id == id }) else { return }
        _ = evictIdleForCapacity(BrowserIdleExpiry(tab: .init(poolID: poolID, tabID: id, generation: tab.generation),
                                                    dueAt: leaseNow, reason: .memoryPressure), at: leaseNow)
    }

    func evictAllIdleForMemoryWarning() -> Int {
        let now = leaseNow
        return policy.memoryPressureCandidates(at: now).filter {
            $0.tab.poolID == poolID && expireIdleTab($0, at: now, reason: .memoryPressure)
        }.count
    }

    private func privacyDeniedForExecution(_ action: BrowserPrivacyAction, manager: BrowserUseManager) -> BrowserActionResult? {
        manager.allowsBrowserAction(action) ? nil : .error("Private browser: \(action.rawValue) is disabled because it writes outside the private browser data store. No file or login data was changed.")
    }

    // MARK: - Private

    /// Create a BrowserUseManager wired to this pool.
    private func makeManager() -> BrowserUseManager {
        syncGlobalDefaultsFromStore()
        let ua = resolvedUserAgentString()
        let vp = resolvedViewportSize()
        let manager = BrowserUseManager(profile: userAgentProfile, customString: ua,
                                        viewportWidth: vp.width, viewportHeight: vp.height,
                                        browserPrivacy: browserPrivacyMode,
                                        ephemeralStore: ephemeralWebsiteDataStore)
        wireManager(manager)
        return manager
    }

    /// Wire a manager's handlers to this pool (window.open, window.close, downloads).
    private func wireManager(_ manager: BrowserUseManager) {
        manager.newWindowHandler = { [weak self] configuration, url in
            self?.openWithConfiguration(configuration, url: url)
        }
        manager.closeHandler = { [weak self] webView in
            self?.closeWebView(webView)
        }
        // Downloads land in this session's /var/minis/workspace/ so the agent
        // can read and operate on them in follow-up turns.
        manager.sessionIdProvider = { [weak self] in self?.sessionId }
        // [BrowserToolDiag] Let the manager name its own tab when its WebContent
        // process dies. Resolved by identity at call time rather than captured:
        // wireManager runs before the Tab is appended, and ids don't move once
        // assigned, so a lookup stays correct across close/reclaim/fan-out.
        manager.tabIdProvider = { [weak self, weak manager] in
            guard let self, let manager else { return nil }
            return self.tabs.first(where: { $0.manager === manager })?.id
        }
    }

    /// The effective UA string for the current profile.
    func resolvedUserAgentString() -> String? {
        if userAgentProfile == .custom {
            return customUserAgentString.isEmpty ? nil : customUserAgentString
        }
        return userAgentProfile.userAgentString
    }

    /// Resolved viewport for new WKWebViews and `desktopViewportScript` width.
    /// Priority: session override > global custom > UA profile default.
    func resolvedViewportSize() -> (width: Int, height: Int) {
        resolvedViewportSize(for: userAgentProfile)
    }

    /// The same priority for a tab whose own profile is `profile` - a tab can
    /// differ from the global default after `set_user_agent`, or because the
    /// default changed after the tab was opened.
    func resolvedViewportSize(for profile: UserAgentProfile) -> (width: Int, height: Int) {
        if sessionViewportWidth > 0 && sessionViewportHeight > 0 {
            return (sessionViewportWidth, sessionViewportHeight)
        }
        if customViewportWidth > 0 && customViewportHeight > 0 {
            return (customViewportWidth, customViewportHeight)
        }
        return profile.viewportSize
    }

    /// Bring this pool's copy of the GLOBAL browser defaults (UA profile,
    /// custom UA string, global custom viewport) up to what UserDefaults holds
    /// now. Called before every tab is created, never to change a tab that is
    /// already open.
    ///
    /// Each chat owns a pool, and a pool used to read these keys once, in
    /// `init`. Browser Settings edits the home screen's own pool and
    /// minis-config writes UserDefaults directly, so a chat that was already
    /// in memory kept opening tabs with the profile it had read at creation -
    /// "the browser is set to desktop but the session is still mobile"
    /// (ISS-033) - until the app was relaunched.
    func syncGlobalDefaultsFromStore() {
        let defaults = UserDefaults.standard
        let profile = defaults.string(forKey: Self.uaProfileKey).flatMap(UserAgentProfile.init) ?? .mobileSafari
        let custom = defaults.string(forKey: Self.uaCustomStringKey) ?? ""
        let width = defaults.integer(forKey: Self.viewportWidthKey)
        let height = defaults.integer(forKey: Self.viewportHeightKey)
        // Assign only on change: these are @Published and every open browser
        // panel observes the pool.
        if userAgentProfile != profile { userAgentProfile = profile }
        if customUserAgentString != custom { customUserAgentString = custom }
        if customViewportWidth != width { customViewportWidth = width }
        if customViewportHeight != height { customViewportHeight = height }
    }

    /// Whether a custom viewport (global or session) is currently active.
    func hasCustomViewport() -> Bool {
        return (sessionViewportWidth > 0 && sessionViewportHeight > 0)
            || (customViewportWidth > 0 && customViewportHeight > 0)
    }

    /// Set the global custom viewport (Browser Settings). Persists to
    /// UserDefaults as the default for tabs opened from now on, in every chat.
    /// Tabs that are already open keep the size they have. Pass
    /// width=height=0 to clear.
    func setGlobalViewport(width: Int, height: Int) {
        customViewportWidth = max(0, width)
        customViewportHeight = max(0, height)
        UserDefaults.standard.set(customViewportWidth, forKey: Self.viewportWidthKey)
        UserDefaults.standard.set(customViewportHeight, forKey: Self.viewportHeightKey)
    }

    /// Set a session-scoped viewport override. Persisted alongside the
    /// session's tab URL file so reopening the session restores it.
    /// Rebuilds all existing tab WebViews.
    func setSessionViewport(width: Int, height: Int) {
        sessionViewportWidth = max(0, width)
        sessionViewportHeight = max(0, height)
        applyViewportToAllTabs()
        persistURLs()
    }

    /// Clear the session viewport override so tabs fall back to the global
    /// setting. Does not touch UserDefaults.
    func resetSessionViewport() {
        sessionViewportWidth = 0
        sessionViewportHeight = 0
        applyViewportToAllTabs()
        persistURLs()
    }

    /// Re-apply the session viewport (set or just cleared) to every live tab.
    /// Each tab keeps its OWN profile and UA string; only its size changes, and
    /// with no session override it falls back to the global custom viewport as
    /// it stands now, then to its own profile's default.
    private func applyViewportToAllTabs() {
        syncGlobalDefaultsFromStore()
        for tab in tabs {
            let profile = tab.manager.currentProfile
            let vp = resolvedViewportSize(for: profile)
            tab.manager.setViewport(width: vp.width, height: vp.height,
                                    profile: profile, customUA: tab.manager.effectiveUserAgent)
        }
    }

    /// Browser Settings: make `profile` the global default and persist it.
    /// Every pool reads it back when it next creates a tab
    /// (`syncGlobalDefaultsFromStore`), so it applies to new tabs in every
    /// chat, old or new. Tabs that are already open are left exactly as they
    /// are - same UA, same viewport, same loaded page.
    func setUserAgentProfile(_ profile: UserAgentProfile) {
        userAgentProfile = profile
        UserDefaults.standard.set(profile.rawValue, forKey: Self.uaProfileKey)
        // Always persist the latest custom string so edits made while already
        // on the custom profile survive across launches.
        UserDefaults.standard.set(customUserAgentString, forKey: Self.uaCustomStringKey)
    }

    /// `set_user_agent`: switch ONE tab to `profile`. Nothing is persisted and
    /// neither the global default nor any other tab changes; the tab goes back
    /// to the global default when it is rebuilt (closed and reopened, reclaimed
    /// while idle, replaced after a crash or timeout).
    private func setUserAgent(_ profile: UserAgentProfile, onTab tabId: Int,
                              manager: BrowserUseManager) -> BrowserActionResult {
        // The custom string and the global viewport are global settings too.
        syncGlobalDefaultsFromStore()
        let ua: String?
        if profile == .custom {
            guard !customUserAgentString.isEmpty else {
                return .error("set_user_agent: no custom user agent is set in Browser Settings. Use desktop_safari or mobile_safari. Nothing was changed.")
            }
            ua = customUserAgentString
        } else {
            ua = profile.userAgentString
        }
        // The viewport is recomputed for the NEW profile (session > global >
        // profile default) and applied in the same rebuild. Switching the UA
        // alone kept the old 390×844 frame, so `screenshot()`'s
        // `WKSnapshotConfiguration.rect = (0, 0, 390, 844)` captured only the
        // left half of a page laid out at desktop width - the "screenshot is
        // cropped" bug. `setViewport` sets profile, UA and size together and
        // rebuilds the WebView once.
        let vp = resolvedViewportSize(for: profile)
        manager.setViewport(width: vp.width, height: vp.height, profile: profile, customUA: ua)
        // The panel's title icon follows the selected tab's profile, which
        // lives on the manager; tell the pool's observers it may have changed.
        objectWillChange.send()
        logger.info("set_user_agent tab=\(tabId) profile=\(profile.rawValue) viewport=\(vp.width)x\(vp.height) globalDefault=\(self.userAgentProfile.rawValue)")
        return BrowserActionResult(
            text: "Tab \(tabId) switched to \(profile.rawValue) (\(vp.width)x\(vp.height)). This tab only, and temporary: other tabs keep their own profile, new tabs use the Browser Settings default (\(userAgentProfile.rawValue)), and this tab returns to that default if it is rebuilt.",
            tabId: tabId)
    }

    /// Restore a previously saved URL into a newly created tab.
    private func restoreSavedURL(for tabId: Int, manager: BrowserUseManager) {
        guard browserPrivacyMode.isOrdinary, privacyIsValid(),
              let url = savedURLs.removeValue(forKey: tabId) else { return }
        logger.info("Restoring saved URL for tab id=\(tabId) url_bytes=\(BrowserLogSanitizer.urlBytes(url))")
        manager.loadURL(url)
        persistURLs()
    }

    /// Ensure tab 0 exists and return its ID.
    private func ensureDefaultTab() -> Int {
        if tabs.contains(where: { $0.id == 0 }) {
            return 0
        }
        return acquireTab()
    }

    // MARK: - Disk Persistence

    /// On-disk model for saved tab URLs.
    private struct PersistedTabs: Codable {
        var tabURLs: [Int: String]    // tab ID → URL (live + evicted)
        var selectedTabId: Int
        /// Session-scoped viewport override. nil = no override, fall back to global.
        var sessionViewportWidth: Int?
        var sessionViewportHeight: Int?
    }

    nonisolated private static func storeURL(for sessionId: String) -> URL {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
            .appendingPathComponent("MinisChat/browser_tabs", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("\(sessionId).json")
    }

    /// Collect all known URLs (live tabs + savedURLs) and write to disk.
    private func persistURLs() {
        guard browserPrivacyMode.isOrdinary, privacyIsValid(), let sessionId, !sessionId.isEmpty else { return }
        var allURLs = savedURLs
        for tab in tabs {
            let url = tab.manager.currentURL
            if !url.isEmpty {
                allURLs[tab.id] = url
            }
        }
        // A session viewport override is worth persisting even when there are
        // no tabs yet, so set_viewport survives an empty-session reopen.
        let hasSessionViewport = sessionViewportWidth > 0 && sessionViewportHeight > 0
        guard !allURLs.isEmpty || hasSessionViewport else {
            // Nothing to persist — remove file if it exists
            let url = Self.storeURL(for: sessionId)
            try? FileManager.default.removeItem(at: url)
            return
        }
        let data = PersistedTabs(
            tabURLs: allURLs,
            selectedTabId: selectedTabId,
            sessionViewportWidth: hasSessionViewport ? sessionViewportWidth : nil,
            sessionViewportHeight: hasSessionViewport ? sessionViewportHeight : nil
        )
        do {
            let encoded = try JSONEncoder().encode(data)
            try encoded.write(to: Self.storeURL(for: sessionId), options: .atomic)
            logger.info("Persisted \(allURLs.count) ordinary tab URL(s) sid=\(sessionId.prefix(8))")
        } catch {
            logger.error("Failed to persist ordinary tab URLs: \(BrowserLogSanitizer.error(error))")
        }
    }

    /// Load persisted tab URLs into savedURLs for lazy restoration.
    private func loadPersistedURLs() {
        guard browserPrivacyMode.isOrdinary, privacyIsValid(), let sessionId, !sessionId.isEmpty else { return }
        let url = Self.storeURL(for: sessionId)
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        do {
            let data = try Data(contentsOf: url)
            let persisted = try JSONDecoder().decode(PersistedTabs.self, from: data)
            // Merge persisted URLs into savedURLs (don't overwrite already-live tabs)
            let liveIds = Set(tabs.map(\.id))
            for (tabId, tabURL) in persisted.tabURLs where !liveIds.contains(tabId) {
                savedURLs[tabId] = tabURL
            }
            if !tabs.contains(where: { $0.id == persisted.selectedTabId }) {
                selectedTabId = persisted.selectedTabId
            }
            if let w = persisted.sessionViewportWidth, let h = persisted.sessionViewportHeight,
               w > 0, h > 0 {
                sessionViewportWidth = w
                sessionViewportHeight = h
                // Re-apply to any live tabs that predate load (rare: usually
                // sessionId is set before tabs exist, but be safe).
                if !tabs.isEmpty {
                    applyViewportToAllTabs()
                }
            }
            logger.info("Loaded \(persisted.tabURLs.count) persisted tab URL(s) for session \(sessionId.prefix(8))")
        } catch {
            logger.error("Failed to load ordinary tab URLs: \(BrowserLogSanitizer.error(error))")
        }
    }

    /// Delete persisted tab data for a session (called on session delete).
    nonisolated static func deletePersistedData(for sessionId: String) {
        let url = storeURL(for: sessionId)
        try? FileManager.default.removeItem(at: url)
    }
}
