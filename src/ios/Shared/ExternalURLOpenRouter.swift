import Foundation

private let openURLLog = AppLogger(category: "Share")

/// [T-r18-c1-url-router] Where an external URL entered the app. Logged as a
/// stable enum instead of the URL's query string.
enum ExternalURLSource: String {
    case coldLaunch = "cold-launch"
    case warmScene = "warm-scene"
    case swiftUIOnOpenURL = "swiftui-on-open-url"
}

/// [T-r18-c1-url-router] The single funnel for URLs opened from outside the
/// app (Files / AirDrop / open-in / `minis://` deep links).
///
/// Before this type the same event had three independent pipelines:
///   * `MinisApp.onOpenURL` held a locked URL in view `@State`, then had a
///     second, unreachable maintenance guard that put the URL in that SAME
///     lock-screen slot;
///   * two `.rootfsMaintenanceExited` observers drained two different holders;
///   * `SceneDelegate` (cold launch + warm `openURLContexts`) routed on its
///     own and never checked the app lock.
/// SwiftUI and the scene delegate BOTH deliver one share URL (see
/// `ShareCoordinator.raisePendingShare`'s note), so `minis://share` ran twice.
///
/// This router keeps one FIFO queue for everything that must wait (locked or
/// RootFS maintenance), replays it only when BOTH are clear, and ignores a
/// duplicate delivery of the same URL inside `dedupeWindow`. Routing order is
/// fixed: backup package → reserved plugin hook → generic file attachment →
/// deep link. `pluginHandler` is nil today: there is no plugin URL system yet,
/// only the reserved slot between backup and attachment.
@MainActor
final class ExternalURLOpenRouter {
    static let shared = ExternalURLOpenRouter()

    /// Short enough that opening the same file twice on purpose still works,
    /// long enough to cover the SwiftUI `.onOpenURL` + scene `openURLContexts`
    /// double delivery of one event.
    static let dedupeWindow: TimeInterval = 1.0

    /// Reserved precedence slot: backup > plugin > generic attachment >
    /// deep link. No plugin implementation exists, so this stays nil.
    static var pluginHandler: ((URL) -> Bool)?

    /// Monotonic clock; internal so the standalone test can advance time.
    nonisolated(unsafe) static var clock: () -> TimeInterval = {
        ProcessInfo.processInfo.systemUptime
    }

    struct PendingURL {
        let url: URL
        let source: ExternalURLSource
        let rid: String
    }

    private struct RecentReceipt {
        let at: TimeInterval
        let rid: String
    }

    private(set) var pending: [PendingURL] = []
    private var recentReceipts: [String: RecentReceipt] = [:]

    private init() {}

    /// True while an external URL must wait. Both conditions are re-read on
    /// every receive/replay — no stale cached lock/maintenance flag.
    var isHeld: Bool {
        SessionLockStore.shared.appIsLocked || RootfsMaintenanceState.shared.isActive
    }

    /// Enter from every delivery path (cold launch, warm scene, SwiftUI
    /// `.onOpenURL`). Safe to call repeatedly with the same event.
    func receive(_ url: URL, source: ExternalURLSource) {
        let now = Self.clock()
        pruneReceipts(now: now)
        let key = url.absoluteString
        if let recent = recentReceipts[key], now - recent.at < Self.dedupeWindow {
            openURLLog.info("[Share] url duplicate ignored rid=\(recent.rid) source=\(source.rawValue) ageMs=\(Int((now - recent.at) * 1000)) \(AppLogger.urlSummary(url))")
            return
        }
        let rid = String(UUID().uuidString.prefix(6))
        recentReceipts[key] = RecentReceipt(at: now, rid: rid)
        let entry = PendingURL(url: url, source: source, rid: rid)
        openURLLog.info("[Share] url received rid=\(rid) source=\(source.rawValue) \(AppLogger.urlSummary(url))")
        if isHeld {
            pending.append(entry)
            let locked = SessionLockStore.shared.appIsLocked
            let maintenance = RootfsMaintenanceState.shared.isActive
            openURLLog.info("[Share] url deferred rid=\(rid) locked=\(locked) maintenance=\(maintenance) pending=\(pending.count)")
            return
        }
        route(entry, phase: "immediate")
    }

    /// Called on unlock (the published lock state is also replayed on first
    /// subscription) and on `.rootfsMaintenanceExited`. Idempotent: entries are
    /// removed from the queue before routing, so repeated notifications cannot
    /// process the same URL twice.
    func replayIfPossible() {
        guard !isHeld, !pending.isEmpty else { return }
        let entries = pending
        pending.removeAll()
        for entry in entries {
            route(entry, phase: "replay")
        }
    }

    /// Test hook.
    func resetForTesting() {
        pending.removeAll()
        recentReceipts.removeAll()
        Self.pluginHandler = nil
    }

    private func pruneReceipts(now: TimeInterval) {
        recentReceipts = recentReceipts.filter { now - $0.value.at < Self.dedupeWindow }
    }

    private func route(_ entry: PendingURL, phase: String) {
        let url = entry.url
        let handledBy: String
        if BackupOpenRouter.handle(url) {
            handledBy = "backup"
        } else if let pluginHandler = Self.pluginHandler, pluginHandler(url) {
            handledBy = "plugin"
        } else if ExternalFileImporter.canIngest(url) {
            ExternalFileImporter.ingest(url, into: ShareCoordinator.shared)
            handledBy = "attachment"
        } else {
            DeepLinkRouter.handle(url: url, shareCoordinator: ShareCoordinator.shared)
            handledBy = "deepLink"
        }
        openURLLog.info("[Share] url routed by=\(handledBy) phase=\(phase) source=\(entry.source.rawValue) rid=\(entry.rid) \(AppLogger.urlSummary(url))")
    }
}
