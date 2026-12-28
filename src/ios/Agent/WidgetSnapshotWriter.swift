import Combine
import Foundation
import SQLite3
import UIKit
import WidgetKit

/// Writes the privacy-redacted home-screen widget snapshot in the app target.
/// The WidgetKit extension only reads `WidgetSnapshotStore.load()` and never
/// touches ChatStore or the SQLite database.
///
/// Snapshot values are gathered on the main actor (they read main-actor
/// trackers/badge stores); ChatStore is queried on its actor. Encoding, the
/// atomic App Group file write and `WidgetCenter.reloadTimelines` run on the
/// serial `WidgetSnapshotDiskWriter` actor. `WidgetSnapshotWriteGate` orders
/// generation checks against that commit and the synchronous privacy scrub,
/// so an older/off-main write can never overwrite a newer or redacted snapshot.
@MainActor
final class WidgetSnapshotCoordinator {
    static let shared = WidgetSnapshotCoordinator()

    private let logger = AppLogger(category: "Widget")
    private var observers: [NSObjectProtocol] = []
    private var cancellables: [AnyCancellable] = []
    private var pendingWrite: DispatchWorkItem?
    private let writeGate = WidgetSnapshotWriteGate()
    private var lastWriteStartedAt: Date?
    private var started = false

    private init() {}

    func start() {
        guard !started else { return }
        started = true
        // The gate is normally started by the app bootstrap. Starting it here
        // as well keeps the widget pipeline safe if the root scene is mounted
        // before another subsystem has installed the protected-data observers.
        ProtectedDataGate.start()
        WidgetSnapshotStore.registerDefaults()
        if WidgetSnapshotStore.hideContent {
            // Scrub the pre-existing file on the disk actor before the first
            // publish. No snapshot bytes are encoded or written on main.
            enqueuePrivacyScrubThenWrite(reason: "app-start")
        }

        let center = NotificationCenter.default
        let names: [(Notification.Name, String, Bool)] = [
            (.sessionDidUpdate, "sessionDidUpdate", false),
            (.sessionDidCreate, "sessionDidCreate", true),
            (.sessionAgentLoopDidEnd, "sessionAgentLoopDidEnd", true),
            (.sessionsDeletedElsewhere, "sessionsDeletedElsewhere", true),
            (.NSCalendarDayChanged, "usage-day", true),
            (.NSSystemTimeZoneDidChange, "usage-timezone", true),
            (ProtectedDataGate.didOpen, "protectedDataOpen", true),
            (UIApplication.didBecomeActiveNotification, "foreground", true)
        ]
        for (name, reason, urgent) in names {
            let observer = center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.scheduleWrite(reason: reason, urgent: urgent)
                }
            }
            observers.append(observer)
        }

        // SwiftUI's @AppStorage writes to the App Group defaults suite.  This
        // notification is cheap and causes a redacted file to replace any old
        // preview as soon as the setting changes.
        if let defaults = WidgetSnapshotStore.sharedDefaults {
            let observer = center.addObserver(forName: UserDefaults.didChangeNotification,
                                               object: defaults,
                                               queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.privacyDidChange(isHidden: WidgetSnapshotStore.hideContent)
                }
            }
            observers.append(observer)
        }

        // Running/sub-agent and unread/paused state live in observable stores,
        // not only in `.sessionDidUpdate`. These sinks feed the same debounced
        // scheduler (never a write per emission). `dropFirst` skips the current
        // values because `scheduleWrite(reason: "app-start")` runs below.
        cancellables.append(SessionBadgeStore.shared.$badgeStates
            .dropFirst()
            .sink { [weak self] _ in
                Task { @MainActor [weak self] in self?.scheduleWrite(reason: "badge-change") }
            })
        cancellables.append(SessionActivityTracker.shared.$busySessions
            .dropFirst()
            .sink { [weak self] _ in
                Task { @MainActor [weak self] in self?.scheduleWrite(reason: "activity-change") }
            })

        cancellables.append(ProviderConfigStore.shared.$config
            .map { Set($0.instances.map(\.id)) }.removeDuplicates().dropFirst()
            .sink { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard UsageCountingSettings.shared.scope.hideDeletedProviders else { return }
                    self?.scheduleWrite(reason: "usage-providers", urgent: true)
                }
            })

        if !WidgetSnapshotStore.hideContent {
            scheduleWrite(reason: "app-start", urgent: true)
        }
    }

    func scheduleWrite(reason: String, urgent: Bool = false) {
        if reason.hasPrefix("usage-") { HomeUsageSummary.shared.publish(nil) }
        // Keep the first pending regular refresh rather than extending the
        // debounce window on every streamed message. A stream therefore cannot
        // starve updates; subsequent writes are throttled to 15-second spacing.
        if pendingWrite != nil && !urgent { return }
        pendingWrite?.cancel()
        let generation = writeGate.advance()
        let work = DispatchWorkItem { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.writeGate.isCurrent(generation) else { return }
                self.pendingWrite = nil
                self.lastWriteStartedAt = Date()
                await self.writeSnapshot(reason: reason, generation: generation)
            }
        }
        pendingWrite = work
        let remainingThrottle = lastWriteStartedAt.map { max(0, 15.0 - Date().timeIntervalSince($0)) } ?? 0
        let delay = urgent ? 0.0 : max(5.0, remainingThrottle)
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    func privacyDidChange(isHidden: Bool) {
        // @AppStorage normally writes the shared suite before onChange, but a
        // direct caller/observer ordering must not leave the disk actor
        // reading the old preference while a privacy scrub is pending.
        if let defaults = WidgetSnapshotStore.sharedDefaults,
           (defaults.object(forKey: WidgetSnapshotStore.hideContentKey) as? Bool) != isHidden {
            defaults.set(isHidden, forKey: WidgetSnapshotStore.hideContentKey)
        }
        if isHidden {
            // Invalidate any snapshot already being encoded/written BEFORE the
            // privacy scrub. The gate lock makes the scrub and an in-flight
            // commit mutually exclusive: either the old write finished before
            // (and the scrub overwrites it with redacted bytes), or it sees
            // its stale generation and never commits.
            //
            // R19.6: the scrub itself runs on the serial disk actor under the
            // same write gate. All encoding/writes/reloads stay off main; the
            // generation bump above already blocks any older publish.
            let generation = writeGate.advance()
            Task { @MainActor [weak self] in
                guard let self else { return }
                let outcome = await WidgetSnapshotDiskWriter.shared.scrub(
                    generation: generation, gate: self.writeGate
                )
                self.logScrub(outcome, reason: "privacy-setting")
                // Schedule a fresh redacted snapshot after the scrub so the
                // widget also gets current titles/states once privacy is on.
                self.scheduleWrite(reason: "privacy-setting", urgent: true)
            }
        } else {
            scheduleWrite(reason: "privacy-setting", urgent: true)
        }
    }

    private func enqueuePrivacyScrubThenWrite(reason: String) {
        let generation = writeGate.advance()
        Task { @MainActor [weak self] in
            guard let self else { return }
            let outcome = await WidgetSnapshotDiskWriter.shared.scrub(
                generation: generation, gate: self.writeGate
            )
            self.logScrub(outcome, reason: reason)
            self.scheduleWrite(reason: reason, urgent: true)
        }
    }

    private func logScrub(_ outcome: WidgetSnapshotScrubResult, reason: String) {
        switch outcome {
        case .scrubbed:
            logger.info("[Widget] existing snapshot scrubbed (privacy redaction, reason=\(reason))")
        case .removed:
            logger.warning("[Widget] unreadable snapshot removed during privacy scrub reason=\(reason)")
        case .missing, .stale:
            break
        case .failed(let message):
            logger.error("[Widget] privacy scrub failed (\(message)) reason=\(reason)")
        }
    }

    private func writeSnapshot(reason: String, generation: Int) async {
        guard ProtectedDataGate.isAvailable else {
            logger.warning("[Widget] snapshot skipped (protected data not readable) reason=\(reason)")
            return
        }
        guard let sessions = await ChatStore.shared.widgetSnapshotSessions() else {
            logger.warning("[Widget] snapshot skipped (session store unusable) reason=\(reason)")
            return
        }
        guard writeGate.isCurrent(generation) else { return }
        // Bounded to today, coalesced by the existing snapshot scheduler. Keep
        // aggregation off both the main actor and the chat DB actor. The home
        // card still works on installs without the App Group container.
        var query = UsageQuery(range: .today, timeZone: .current, now: Date())
        query.countingScope = UsageCountingSettings.shared.scope
        if query.countingScope.hideDeletedProviders {
            query.liveInstances = Dictionary(ProviderConfigStore.shared.instances.map {
                ($0.id, (type: $0.providerType.rawValue, name: $0.label))
            }, uniquingKeysWith: { first, _ in first })
        }
        let rows = await ChatStore.shared.fetchUsageRows(since: UsageAggregator.boundedRangeStart(query))
        guard writeGate.isCurrent(generation) else { return }
        let total = await Task.detached(priority: .utility) { [query] in
            UsageAggregator.todayTotal(rows: rows, query: query)
        }.value
        guard writeGate.isCurrent(generation), ProtectedDataGate.isAvailable else { return }
        let usageToday = WidgetUsageTotal(dayStart: Calendar.current.startOfDay(for: query.now), tokens: total)
        HomeUsageSummary.shared.publish(usageToday)
        guard let url = WidgetSnapshotStore.snapshotURL else {
            logger.warning("[Widget] snapshot skipped (no App Group container) reason=\(reason)")
            return
        }
        // The value may have changed while the actor query was in flight. Read
        // it only after that await so a just-enabled privacy toggle cannot race
        // this write and accidentally encode a preview.
        let hideContent = WidgetSnapshotStore.hideContent
        let tracker = SessionActivityTracker.shared
        let activeIds = tracker.activeSessions
        let delegatingIds = tracker.delegatingSessions
        let badgeStore = SessionBadgeStore.shared
        let unreadIds = badgeStore.unreadSessionIds
        var pausedIds = Set<String>()
        for (sessionId, queue) in badgeStore.badgeStates where queue.contains(.paused) {
            pausedIds.insert(sessionId)
        }
        // The parent conversation shows as running while its own loop runs or
        // while it has sub agents/delegations working. Scheduled tasks merely
        // waiting for their next fire are NOT labelled running here.
        let isRunning: (ChatSession) -> Bool = { session in
            activeIds.contains(session.id) || delegatingIds.contains(session.id)
        }
        let titleOf: (ChatSession) -> String = { session in
            session.title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        }
        let recent = sessions
            .map { session in
                let title = titleOf(session)
                let preview = hideContent
                    ? ""
                    : String((session.lastMessage ?? "")
                        .replacingOccurrences(of: "\\r", with: " ")
                        .replacingOccurrences(of: "\\n", with: " ")
                        .prefix(100))
                return WidgetChat(
                    id: session.id,
                    title: title,
                    preview: preview,
                    previewLines: preview.isEmpty ? [] : [preview],
                    updatedAt: Int64(session.updatedAt.timeIntervalSince1970 * 1000),
                    pinned: session.isPinned,
                    folderId: session.folderId,
                    icon: widgetCategoryIcon(session.category),
                    running: isRunning(session),
                    unread: unreadIds.contains(session.id)
                )
            }
        // `unfinished` mirrors the sidebar's "paused/interrupted, tap Resume"
        // state. A session whose loop is actively running is not unfinished
        // (the sidebar suppresses the paused glyph in that case too). Titles
        // only: never message previews, so privacy mode keeps the same shape.
        let unfinished: [WidgetUnfinished] = sessions
            .compactMap { session in
                guard pausedIds.contains(session.id), !isRunning(session) else { return nil }
                return WidgetUnfinished(id: session.id,
                                        title: titleOf(session),
                                        reason: WidgetUnfinished.reasonPaused,
                                        updatedAt: Int64(session.updatedAt.timeIntervalSince1970 * 1000))
            }
        let snapshot = WidgetSnapshot(hideContent: hideContent, recent: Array(recent), unfinished: unfinished, usageToday: usageToday)

        // A newer request (most importantly a privacy toggle) supersedes this
        // query. Never allow an older result to overwrite its snapshot.
        guard writeGate.isCurrent(generation) else { return }

        // Encoding, temp/atomic write and WidgetKit reload are off the main
        // thread. The gate re-checks the generation under the same lock as the
        // file write and dedupes unchanged snapshots while the file exists.
        let outcome = await WidgetSnapshotDiskWriter.shared.publish(
            snapshot: snapshot, generation: generation, to: url, gate: writeGate
        )
        switch outcome {
        case .written:
            let runningCount = recent.filter { $0.running }.count
            let unreadCount = recent.filter { $0.unread }.count
            logger.info("[Widget] snapshot written (\(recent.count) chats, running=\(runningCount), unread=\(unreadCount), unfinished=\(unfinished.count)) reason=\(reason)")
        case .failed(let message):
            logger.error("[Widget] snapshot failed (\(message)) reason=\(reason)")
        case .unchanged, .stale:
            return
        }
    }
}

private enum WidgetSnapshotCommitResult: Sendable {
    case written
    case unchanged
    case stale
    case failed(String)
}

private enum WidgetSnapshotScrubResult: Sendable {
    case scrubbed
    case removed
    case missing
    case stale
    case failed(String)
}

/// Lock-protected generation + published-snapshot state shared by the main
/// actor scheduler and the background disk writer. Holding this lock
/// across the atomic write is intentional: a newer generation either observes
/// the commit completed (and writes/scrubs after it) or prevents the stale
/// commit before any bytes are replaced. Encoding and all directory creation
/// happen off the main thread and are not covered by the lock until commit.
private final class WidgetSnapshotWriteGate: @unchecked Sendable {
    private let lock = NSLock()
    private var generation = 0
    private var lastPublishedSnapshot: WidgetSnapshot?
    /// Exact bytes of the last successful commit. The dedupe cache is only
    /// trusted when both the snapshot content matches AND the file on disk
    /// still holds those exact bytes (so a scrub/replacement invalidates it).
    private var lastPublishedData: Data?

    func advance() -> Int {
        lock.lock()
        defer { lock.unlock() }
        generation += 1
        return generation
    }

    func isCurrent(_ generation: Int) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return self.generation == generation
    }

    /// Called from the disk-writer actor, never the main thread.
    func commit(data: Data, snapshot: WidgetSnapshot, generation: Int, to url: URL) -> WidgetSnapshotCommitResult {
        lock.lock()
        defer { lock.unlock() }
        guard self.generation == generation else { return .stale }
        // A privacy switch may have been persisted before the main-actor
        // observer advanced the generation. Never write unredacted bytes over
        // a hidden setting; the scrub/publish scheduled next will redact.
        if WidgetSnapshotStore.hideContent,
           (!snapshot.hideContent
            || snapshot.recent.contains(where: { !$0.preview.isEmpty || !$0.previewLines.isEmpty })) {
            return .stale
        }
        if let cachedSnapshot = lastPublishedSnapshot,
           cachedSnapshot.hasSamePublishedContent(as: snapshot),
           let cachedData = lastPublishedData,
           let existingData = try? Data(contentsOf: url),
           existingData == cachedData {
            return .unchanged
        }
        do {
            // Explicitly use complete-until-first-authentication protection;
            // NSFileProtectionComplete would make the extension unable to read
            // a valid snapshot when the device is locked after first unlock.
            try data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            lastPublishedSnapshot = snapshot
            lastPublishedData = data
            return .written
        } catch {
            // The previous file (if any) is still whatever it was; the cache
            // still describes that file, or is cleared when unknown.
            return .failed(error.localizedDescription)
        }
    }

    /// Commit a privacy scrub. The generation and hidden preference are
    /// re-checked under the same lock as the atomic write. If the redacted
    /// bytes cannot be written, the stale file is removed (fail closed).
    func commitScrub(data: Data, snapshot: WidgetSnapshot, generation: Int, to url: URL) -> WidgetSnapshotCommitResult {
        lock.lock()
        defer { lock.unlock() }
        guard self.generation == generation else { return .stale }
        guard WidgetSnapshotStore.hideContent else { return .stale }
        do {
            try data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            lastPublishedSnapshot = snapshot
            lastPublishedData = data
            return .written
        } catch {
            let writeError = error.localizedDescription
            lastPublishedSnapshot = nil
            lastPublishedData = nil
            do {
                if FileManager.default.fileExists(atPath: url.path) {
                    try FileManager.default.removeItem(at: url)
                }
                return .failed("redacted write failed (\(writeError)); stale snapshot removed")
            } catch {
                return .failed("redacted write failed (\(writeError)); removal failed (\(error.localizedDescription))")
            }
        }
    }

    /// Remove an unreadable/corrupt existing snapshot during a privacy scrub,
    /// serialized against publishes and generation-checked.
    func removeUnreadableSnapshot(at url: URL, generation: Int) -> WidgetSnapshotScrubResult {
        lock.lock()
        defer { lock.unlock() }
        guard self.generation == generation else { return .stale }
        guard WidgetSnapshotStore.hideContent else { return .stale }
        do {
            if FileManager.default.fileExists(atPath: url.path) {
                try FileManager.default.removeItem(at: url)
            }
            lastPublishedSnapshot = nil
            lastPublishedData = nil
            return .removed
        } catch {
            lastPublishedSnapshot = nil
            lastPublishedData = nil
            return .failed(error.localizedDescription)
        }
    }
}

/// Serial background executor for snapshot encoding, privacy scrubbing,
/// atomic file writes and WidgetKit timeline reloads. Actor isolation keeps
/// one write at a time; the gate re-checks that the request still owns the
/// latest generation before and during commit, so a slow old encode can never
/// overwrite a newer or redacted result. The coordinator never encodes or
/// writes snapshot bytes itself.
private actor WidgetSnapshotDiskWriter {
    static let shared = WidgetSnapshotDiskWriter()

    func publish(snapshot: WidgetSnapshot, generation: Int, to url: URL,
                 gate: WidgetSnapshotWriteGate) -> WidgetSnapshotCommitResult {
        guard gate.isCurrent(generation) else { return .stale }
        let data: Data
        do {
            data = try JSONEncoder().encode(snapshot)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                                    withIntermediateDirectories: true)
        } catch {
            return .failed(error.localizedDescription)
        }
        let result = gate.commit(data: data, snapshot: snapshot, generation: generation, to: url)
        if case .written = result {
            WidgetCenter.shared.reloadTimelines(ofKind: WidgetSnapshotStore.chatsWidgetKind)
            WidgetCenter.shared.reloadTimelines(ofKind: WidgetSnapshotStore.usageWidgetKind)
        }
        return result
    }

    /// Replace an existing snapshot with its redacted form, or remove it when
    /// it cannot be decoded. Pure FileManager/JSON work stays on this actor;
    /// only the generation/privacy decision and atomic commit take the gate
    /// lock, which is also what serializes this against `publish`.
    func scrub(generation: Int, gate: WidgetSnapshotWriteGate) -> WidgetSnapshotScrubResult {
        guard gate.isCurrent(generation) else { return .stale }
        guard WidgetSnapshotStore.hideContent else { return .stale }
        guard let url = WidgetSnapshotStore.snapshotURL else { return .missing }
        guard FileManager.default.fileExists(atPath: url.path) else { return .missing }
        guard let redacted = WidgetSnapshotStore.redactedSnapshot(at: url) else {
            let removed = gate.removeUnreadableSnapshot(at: url, generation: generation)
            if case .removed = removed { reloadTimelines() }
            return removed
        }
        let data: Data
        do {
            data = try JSONEncoder().encode(redacted)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                                    withIntermediateDirectories: true)
        } catch {
            let message = error.localizedDescription
            let removed = gate.removeUnreadableSnapshot(at: url, generation: generation)
            if case .removed = removed { reloadTimelines() }
            if case .failed(let removeMessage) = removed {
                return .failed("redacted encode failed (\(message)); removal failed (\(removeMessage))")
            }
            return .failed("redacted encode failed (\(message)); stale snapshot removed")
        }
        let result = gate.commitScrub(data: data, snapshot: redacted, generation: generation, to: url)
        switch result {
        case .written:
            reloadTimelines()
            return .scrubbed
        case .stale:
            return .stale
        case .unchanged:
            return .scrubbed
        case .failed(let message):
            // commitScrub already tried to remove the file; refresh timelines
            // so the extension cannot keep showing the stale preview.
            reloadTimelines()
            return .failed(message)
        }
    }

    func reloadTimelines() {
        WidgetCenter.shared.reloadTimelines(ofKind: WidgetSnapshotStore.chatsWidgetKind)
        WidgetCenter.shared.reloadTimelines(ofKind: WidgetSnapshotStore.usageWidgetKind)
    }
}

private func widgetCategoryIcon(_ category: String?) -> String {
    switch category {
    case "code": return "terminal.fill"
    case "writing": return "doc.text.fill"
    case "research": return "globe.americas.fill"
    case "analysis": return "chart.pie.fill"
    case "creative": return "paintbrush.pointed.fill"
    case "chat": return "bubble.left.fill"
    case "math": return "number.circle.fill"
    case "translation": return "character.bubble"
    case "health": return "heart.fill"
    case "finance": return "banknote.fill"
    case "travel": return "map.fill"
    case "education": return "book.closed.fill"
    case "design": return "paintpalette.fill"
    case "productivity": return "calendar.badge.checkmark"
    case "support": return "gearshape.fill"
    case "other": return "square.grid.2x2.fill"
    default: return "bubble.left.fill"
    }
}

/// A narrow read-only boundary for the widget writer. `listSessions` returns an
/// empty array when SQLite cannot prepare its query, which is indistinguishable
/// from a genuinely empty store. Probe the known session table first so the
/// writer can skip rather than publish a false empty snapshot on a degraded DB.
extension ChatStore {
    func widgetSnapshotSessions() -> [ChatSession]? {
        guard let db else { return nil }
        var statement: OpaquePointer?
        let result = sqlite3_prepare_v2(db, "SELECT count(*) FROM sessions", -1, &statement, nil)
        defer { sqlite3_finalize(statement) }
        guard result == SQLITE_OK,
              sqlite3_step(statement) == SQLITE_ROW else { return nil }
        // Preserve listSessions' canonical newest-first ordering and all its
        // filtering, but avoid materializing every row on the main actor. The
        // filter must precede the cap so child rows do not consume widget slots.
        return Array(listSessions(limit: nil)
            .lazy
            .filter { !$0.isChild }
            .prefix(20)
        )
    }
}
