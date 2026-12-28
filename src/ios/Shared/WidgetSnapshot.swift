import Foundation

/// Only the aggregate and the civil day travel to the extension, never any
/// usage row, model, provider identity, or period boundary.
struct WidgetUsageTotal: Codable, Equatable, Sendable {
    let dayStart: Date
    let tokens: Int64

    func currentTotal(at date: Date, calendar: Calendar = .current) -> Int64? {
        guard calendar.startOfDay(for: date) == dayStart else { return nil }
        return tokens
    }
}

/// The App Group data contract shared by the app and the WidgetKit extension.
///
/// The main app writes this file; the extension never opens the chat database
/// and only renders the most recent snapshot.  The privacy preference is kept
/// in the same App Group defaults suite so a stale timeline can still redact
/// previews while the next snapshot is being written.
struct WidgetSnapshot: Codable, Equatable, Sendable {
    static let currentVersion = 1

    let v: Int
    let generatedAt: Int64
    let hideContent: Bool
    let recent: [WidgetChat]
    let unfinished: [WidgetUnfinished]
    let usageToday: WidgetUsageTotal?

    init(
        generatedAt: Int64 = Int64(Date().timeIntervalSince1970 * 1000),
        hideContent: Bool,
        recent: [WidgetChat],
        unfinished: [WidgetUnfinished] = [],
        usageToday: WidgetUsageTotal? = nil
    ) {
        self.v = Self.currentVersion
        self.generatedAt = generatedAt
        self.hideContent = hideContent
        self.recent = recent
        self.unfinished = unfinished
        self.usageToday = usageToday
    }

    private enum CodingKeys: String, CodingKey {
        case v, generatedAt, hideContent, recent, unfinished, usageToday
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.v = try container.decodeIfPresent(Int.self, forKey: .v) ?? Self.currentVersion
        self.generatedAt = try container.decodeIfPresent(Int64.self, forKey: .generatedAt) ?? 0
        // A missing privacy field is treated as hidden rather than exposing a
        // preview from an older/partial snapshot.
        self.hideContent = try container.decodeIfPresent(Bool.self, forKey: .hideContent) ?? true
        self.recent = try container.decodeIfPresent([WidgetChat].self, forKey: .recent) ?? []
        self.unfinished = try container.decodeIfPresent([WidgetUnfinished].self, forKey: .unfinished) ?? []
        self.usageToday = try container.decodeIfPresent(WidgetUsageTotal.self, forKey: .usageToday)
    }

    static var empty: WidgetSnapshot {
        WidgetSnapshot(hideContent: true, recent: [])
    }

    /// Content equality ignoring `generatedAt`/`v`: a throttled refresh whose
    /// visible snapshot did not change skips the disk write and timeline reload.
    func hasSamePublishedContent(as other: WidgetSnapshot) -> Bool {
        hideContent == other.hideContent && recent == other.recent && unfinished == other.unfinished
            && usageToday == other.usageToday
    }

    /// A second privacy boundary for extension code.  Even if an old file was
    /// written before the switch was enabled, no preview reaches the view.
    func redacted() -> WidgetSnapshot {
        WidgetSnapshot(
            generatedAt: generatedAt,
            hideContent: true,
            recent: recent.map { $0.redacted() },
            unfinished: unfinished,
            usageToday: usageToday
        )
    }
}

struct WidgetChat: Codable, Equatable, Identifiable, Sendable {
    let id: String
    let title: String
    let preview: String
    let previewLines: [String]
    let updatedAt: Int64
    let pinned: Bool
    let folderId: String?
    let icon: String
    let running: Bool
    let unread: Bool

    init(
        id: String,
        title: String,
        preview: String,
        previewLines: [String],
        updatedAt: Int64,
        pinned: Bool,
        folderId: String?,
        icon: String,
        running: Bool,
        unread: Bool
    ) {
        self.id = id
        self.title = title
        self.preview = preview
        self.previewLines = previewLines
        self.updatedAt = updatedAt
        self.pinned = pinned
        self.folderId = folderId
        self.icon = icon
        self.running = running
        self.unread = unread
    }

    private enum CodingKeys: String, CodingKey {
        case id, title, preview, previewLines, updatedAt, pinned, folderId, icon, running, unread
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try container.decodeIfPresent(String.self, forKey: .id) ?? ""
        self.title = try container.decodeIfPresent(String.self, forKey: .title) ?? ""
        self.preview = try container.decodeIfPresent(String.self, forKey: .preview) ?? ""
        self.previewLines = try container.decodeIfPresent([String].self, forKey: .previewLines) ?? []
        self.updatedAt = try container.decodeIfPresent(Int64.self, forKey: .updatedAt) ?? 0
        self.pinned = try container.decodeIfPresent(Bool.self, forKey: .pinned) ?? false
        self.folderId = try container.decodeIfPresent(String.self, forKey: .folderId)
        self.icon = try container.decodeIfPresent(String.self, forKey: .icon) ?? "bubble.left.fill"
        self.running = try container.decodeIfPresent(Bool.self, forKey: .running) ?? false
        self.unread = try container.decodeIfPresent(Bool.self, forKey: .unread) ?? false
    }

    func redacted() -> WidgetChat {
        WidgetChat(
            id: id,
            title: title,
            preview: "",
            previewLines: [],
            updatedAt: updatedAt,
            pinned: pinned,
            folderId: folderId,
            icon: icon,
            running: running,
            unread: unread
        )
    }
}

struct WidgetUnfinished: Codable, Equatable, Identifiable, Sendable {
    /// Reason recorded for a session whose saved task was interrupted/paused
    /// (SessionBadgeStore `.paused`) and can be resumed from the app.
    static let reasonPaused = "paused"

    let id: String
    let title: String
    let reason: String
    let updatedAt: Int64
}

enum WidgetSnapshotStore {
    static let appGroupID = "group.com.openminis.app"
    static let hideContentKey = "widgetHideContent"
    static let snapshotFileName = "widget-snapshot.json"
    static let chatsWidgetKind = "MinisChatsWidget"
    static let usageWidgetKind = "MinisUsageWidget"

    static var sharedDefaults: UserDefaults? {
        UserDefaults(suiteName: appGroupID)
    }

    /// Registering here is process-local, so both the app and extension get
    /// the fail-closed default even when a newly installed app has no key yet.
    static func registerDefaults() {
        sharedDefaults?.register(defaults: [hideContentKey: true])
    }

    /// Existing explicit values win; a missing value is privacy-safe by
    /// default.  Do not use `bool(forKey:)` alone because it returns false for
    /// an absent key.
    static var hideContent: Bool {
        guard let defaults = sharedDefaults else { return true }
        return defaults.object(forKey: hideContentKey) as? Bool ?? true
    }

    static var snapshotURL: URL? {
        FileManager.default
            .containerURL(forSecurityApplicationGroupIdentifier: appGroupID)?
            .appendingPathComponent(snapshotFileName, isDirectory: false)
    }

    /// Decode a snapshot file without applying the privacy preference. Used by
    /// the app's disk actor when scrubbing an existing file: the raw decode
    /// is immediately replaced by `.redacted()` before anything is written.
    static func rawSnapshot(from url: URL) -> WidgetSnapshot? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(WidgetSnapshot.self, from: data)
    }

    /// Read an existing snapshot for privacy scrubbing. Fail-closed: an
    /// unreadable or corrupt file returns nil so the actor removes it instead
    /// of leaving possibly unredacted bytes on disk behind a rewrite error.
    static func redactedSnapshot(at url: URL) -> WidgetSnapshot? {
        rawSnapshot(from: url)?.redacted()
    }

    /// Load a snapshot from an explicit file, applying the same fail-closed
    /// privacy rule as `load()`. `hideContent` defaults to the shared App
    /// Group setting; tests can pass it explicitly.
    static func load(from url: URL, hideContent: Bool = WidgetSnapshotStore.hideContent) -> WidgetSnapshot {
        guard let decoded = rawSnapshot(from: url) else { return .empty }
        // The defaults suite is an additional guard against a timeline that
        // was generated before the user enabled privacy mode.
        return hideContent ? decoded.redacted() : decoded
    }

    static func load() -> WidgetSnapshot {
        guard let url = snapshotURL else { return .empty }
        return load(from: url)
    }
}
