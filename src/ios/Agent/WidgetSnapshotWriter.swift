import Combine
import Foundation
import SQLite3
import UIKit
import WidgetKit

/// Writes the privacy-redacted home-screen widget snapshot in the app target.
/// The WidgetKit extension only reads `WidgetSnapshotStore.load()` and never
/// touches ChatStore or the SQLite database.
@MainActor
final class WidgetSnapshotCoordinator {
    static let shared = WidgetSnapshotCoordinator()

    private let logger = AppLogger(category: "Widget")
    private var observers: [NSObjectProtocol] = []
    private var cancellables: [AnyCancellable] = []
    private var pendingWrite: DispatchWorkItem?
    private var writeGeneration = 0
    private var lastWriteStartedAt: Date?
    /// Last snapshot actually written in this process. A throttled refresh whose
    /// content is byte-for-byte equivalent (ignoring `generatedAt`) skips both
    /// the atomic file write and the WidgetKit timeline reload.
    private var lastPublishedSnapshot: WidgetSnapshot?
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
            _ = WidgetSnapshotStore.scrubExistingSnapshot()
        }

        let center = NotificationCenter.default
        let names: [(Notification.Name, String, Bool)] = [
            (.sessionDidUpdate, "sessionDidUpdate", false),
            (.sessionDidCreate, "sessionDidCreate", true),
            (.sessionAgentLoopDidEnd, "sessionAgentLoopDidEnd", true),
            (.sessionsDeletedElsewhere, "sessionsDeletedElsewhere", true),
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

        scheduleWrite(reason: "app-start", urgent: true)
    }

    func scheduleWrite(reason: String, urgent: Bool = false) {
        // Keep the first pending regular refresh rather than extending the
        // debounce window on every streamed message. A stream therefore cannot
        // starve updates; subsequent writes are throttled to 15-second spacing.
        if pendingWrite != nil && !urgent { return }
        pendingWrite?.cancel()
        writeGeneration &+= 1
        let generation = writeGeneration
        let work = DispatchWorkItem { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.writeGeneration == generation else { return }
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
        if isHidden {
            if WidgetSnapshotStore.scrubExistingSnapshot() {
                WidgetCenter.shared.reloadTimelines(ofKind: WidgetSnapshotStore.chatsWidgetKind)
            } else {
                logger.warning("[Widget] snapshot skipped (privacy scrub failed)")
            }
        }
        scheduleWrite(reason: "privacy-setting", urgent: true)
    }

    private func writeSnapshot(reason: String, generation: Int) async {
        guard ProtectedDataGate.isAvailable else {
            logger.warning("[Widget] snapshot skipped (protected data not readable) reason=\(reason)")
            return
        }
        guard let url = WidgetSnapshotStore.snapshotURL else {
            logger.warning("[Widget] snapshot skipped (no App Group container) reason=\(reason)")
            return
        }

        guard let sessions = await ChatStore.shared.widgetSnapshotSessions() else {
            logger.warning("[Widget] snapshot skipped (session store unusable) reason=\(reason)")
            return
        }
        // The value may have changed while the actor query was in flight. Read
        // it only after that await so a just-enabled privacy toggle cannot race
        // this write and accidentally encode a preview.
        let hideContent = WidgetSnapshotStore.hideContent
        let visibleSessions = sessions.filter { !$0.isChild }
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
        let recent = visibleSessions
            .prefix(20)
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
        let unfinished: [WidgetUnfinished] = visibleSessions
            .prefix(20)
            .compactMap { session in
                guard pausedIds.contains(session.id), !isRunning(session) else { return nil }
                return WidgetUnfinished(id: session.id,
                                        title: titleOf(session),
                                        reason: WidgetUnfinished.reasonPaused,
                                        updatedAt: Int64(session.updatedAt.timeIntervalSince1970 * 1000))
            }
        let snapshot = WidgetSnapshot(hideContent: hideContent, recent: Array(recent), unfinished: unfinished)

        // A newer request (most importantly a privacy toggle) supersedes this
        // query. Never allow an older result to overwrite its snapshot.
        guard generation == writeGeneration else { return }
        if lastPublishedSnapshot == snapshot, FileManager.default.fileExists(atPath: url.path) {
            return
        }

        do {
            let data = try JSONEncoder().encode(snapshot)
            let directory = url.deletingLastPathComponent()
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            // Explicitly use complete-until-first-authentication protection;
            // NSFileProtectionComplete would make the extension unable to read
            // a valid snapshot when the device is locked after first unlock.
            try data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            lastPublishedSnapshot = snapshot
            WidgetCenter.shared.reloadTimelines(ofKind: WidgetSnapshotStore.chatsWidgetKind)
            let runningCount = recent.filter { $0.running }.count
            let unreadCount = recent.filter { $0.unread }.count
            logger.info("[Widget] snapshot written (\(recent.count) chats, running=\(runningCount), unread=\(unreadCount), unfinished=\(unfinished.count)) reason=\(reason)")
        } catch {
            logger.error("[Widget] snapshot failed (\(error.localizedDescription)) reason=\(reason)")
        }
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
        return listSessions(limit: nil)
    }
}
