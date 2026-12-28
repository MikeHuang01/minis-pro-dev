import SwiftUI
import UIKit
import WidgetKit

/// Do not hand chat titles/previews to a widget that only needs a number.
private struct DailyUsageEntry: TimelineEntry {
    let date: Date
    let tokens: Int64?
}

private struct DailyUsageProvider: TimelineProvider {
    func placeholder(in context: Context) -> DailyUsageEntry {
        DailyUsageEntry(date: Date(), tokens: nil)
    }

    private func entry(at now: Date) -> DailyUsageEntry {
        DailyUsageEntry(date: now, tokens: WidgetSnapshotStore.load().usageToday?.currentTotal(at: now))
    }

    func getSnapshot(in context: Context, completion: @escaping (DailyUsageEntry) -> Void) {
        completion(context.isPreview ? placeholder(in: context) : entry(at: Date()))
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<DailyUsageEntry>) -> Void) {
        guard !context.isPreview else {
            completion(Timeline(entries: [placeholder(in: context)], policy: .never))
            return
        }
        let now = Date()
        var entries = [entry(at: now)]
        // Never carry yesterday's total over midnight, even if the app is
        // suspended and iOS has deferred its next background refresh.
        if let midnight = Calendar.current.dateInterval(of: .day, for: now)?.end {
            entries.append(DailyUsageEntry(date: midnight, tokens: nil))
        }
        completion(Timeline(entries: entries, policy: .after(now.addingTimeInterval(900))))
    }
}

struct DailyUsageWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: WidgetSnapshotStore.usageWidgetKind, provider: DailyUsageProvider()) { entry in
            DailyUsageWidgetView(entry: entry)
                .widgetURL(URL(string: "minis://settings/usage"))
        }
        .configurationDisplayName(LocalizedStringKey("Token Usage"))
        .description(LocalizedStringKey("Today"))
        .supportedFamilies([.systemSmall, .systemMedium])
    }
}

private struct DailyUsageWidgetView: View {
    let entry: DailyUsageEntry

    var body: some View {
        if #available(iOSApplicationExtension 17.0, *) {
            content.containerBackground(for: .widget) { Color(UIColor.systemBackground) }
        } else {
            content.padding(12).background(Color(UIColor.systemBackground))
        }
    }

    private var content: some View {
        VStack(alignment: .leading, spacing: 6) {
            Label("Token Usage", systemImage: "chart.line.uptrend.xyaxis")
                .font(.subheadline.weight(.semibold)).foregroundColor(.accentColor)
            Spacer(minLength: 0)
            Text("Today").font(.caption).foregroundColor(.secondary)
            Text(verbatim: entry.tokens.map { $0.formatted() } ?? "—")
                .font(.system(.title, design: .rounded).weight(.bold)).monospacedDigit()
                .lineLimit(1).minimumScaleFactor(0.55).privacySensitive()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
    }
}

struct ChatsWidgetEntry: TimelineEntry {
    let date: Date
    let snapshot: WidgetSnapshot
}

struct ChatsWidgetProvider: TimelineProvider {
    /// A real load goes through `WidgetSnapshotStore.load()`, which applies
    /// the App Group privacy preference fail-closed. Never bypass it here.
    private func currentEntry(at date: Date = Date()) -> ChatsWidgetEntry {
        ChatsWidgetEntry(date: date, snapshot: WidgetSnapshotStore.load())
    }

    func placeholder(in context: Context) -> ChatsWidgetEntry {
        ChatsWidgetEntry(date: Date(), snapshot: WidgetSnapshot(
            hideContent: true,
            recent: [
                WidgetChat(id: "placeholder-1", title: "Minis Pro", preview: "", previewLines: [], updatedAt: 0, pinned: false, folderId: nil, icon: "sparkles", running: false, unread: false),
                WidgetChat(id: "placeholder-2", title: "New Chat", preview: "", previewLines: [], updatedAt: 0, pinned: false, folderId: nil, icon: "bubble.left", running: false, unread: false)
            ]
        ))
    }

    func getSnapshot(in context: Context, completion: @escaping (ChatsWidgetEntry) -> Void) {
        if context.isPreview {
            // Widget gallery / gallery previews never read a real snapshot;
            // the placeholder is already redacted and carries no user data.
            completion(placeholder(in: context))
            return
        }
        completion(currentEntry())
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<ChatsWidgetEntry>) -> Void) {
        if context.isPreview {
            completion(Timeline(entries: [placeholder(in: context)], policy: .never))
            return
        }
        let now = Date()
        let entry = currentEntry(at: now)
        // The app reloads timelines explicitly whenever a snapshot is written;
        // this 15-minute `.after` refresh is only a fallback for missed
        // reloads. It is computed from the same `now` as the entry date.
        let nextRefresh = Calendar.current.date(byAdding: .minute, value: 15, to: now)
            ?? now.addingTimeInterval(900)
        completion(Timeline(entries: [entry], policy: .after(nextRefresh)))
    }
}

struct ChatsWidget: Widget {
    let kind = WidgetSnapshotStore.chatsWidgetKind

    var body: some WidgetConfiguration {
        StaticConfiguration(kind: kind, provider: ChatsWidgetProvider()) { entry in
            ChatsWidgetView(snapshot: entry.snapshot)
        }
        .configurationDisplayName(LocalizedStringKey("Chats"))
        .description(LocalizedStringKey("Recent conversations"))
        .supportedFamilies([.systemSmall, .systemMedium])
    }
}

struct ChatsWidgetView: View {
    let snapshot: WidgetSnapshot
    @Environment(\.widgetFamily) private var family

    private var visibleChats: ArraySlice<WidgetChat> {
        let count = family == .systemSmall ? 3 : 5
        return snapshot.recent.prefix(count)
    }

    private var unfinishedIds: Set<String> {
        Set(snapshot.unfinished.map(\.id))
    }

    private var visibleRunningCount: Int {
        visibleChats.filter { $0.running }.count
    }

    private var visibleUnreadCount: Int {
        visibleChats.filter { $0.unread }.count
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 5) {
                Image(systemName: "sparkles")
                    .foregroundColor(.accentColor)
                Text(NSLocalizedString("Chats", bundle: .main, comment: "Chats widget heading"))
                    .font(.headline)
                Spacer(minLength: 0)
                statusSummary
            }

            if visibleChats.isEmpty {
                Spacer(minLength: 0)
                Text(NSLocalizedString("No conversations yet", bundle: .main, comment: "Chats widget empty state"))
                    .font(.caption)
                    .foregroundColor(.secondary)
                Spacer(minLength: 0)
            } else {
                ForEach(visibleChats) { chat in
                    Link(destination: sessionURL(chat.id)) {
                        HStack(alignment: .top, spacing: 6) {
                            Image(systemName: chat.icon.isEmpty ? "bubble.left" : chat.icon)
                                .font(.caption)
                                .foregroundColor(.accentColor)
                                .frame(width: 15)
                            VStack(alignment: .leading, spacing: 1) {
                                // Status markers sit on the title line so the
                                // small widget keeps its existing row height.
                                HStack(spacing: 4) {
                                    Text(chat.title.isEmpty
                                         ? NSLocalizedString("New Chat", bundle: .main, comment: "Untitled chat")
                                         : chat.title)
                                        .font(.subheadline.weight(chat.unread ? .bold : .semibold))
                                        .lineLimit(1)
                                    if chat.running {
                                        Image(systemName: "arrow.triangle.2.circlepath")
                                            .font(.system(size: 9, weight: .semibold))
                                            .foregroundColor(.accentColor)
                                            .accessibilityLabel(Text(NSLocalizedString("Running", bundle: .main, comment: "Widget running chat indicator")))
                                    }
                                    if unfinishedIds.contains(chat.id) && !chat.running {
                                        Image(systemName: "pause.circle.fill")
                                            .font(.system(size: 10, weight: .semibold))
                                            .foregroundColor(.orange)
                                            .accessibilityLabel(Text(unfinishedLabel(for: chat.id)))
                                    }
                                    Spacer(minLength: 0)
                                    if chat.unread {
                                        Circle()
                                            .fill(Color.red)
                                            .frame(width: 6, height: 6)
                                            .accessibilityLabel(Text(NSLocalizedString("New", bundle: .main, comment: "Widget unread chat dot")))
                                    }
                                }
                                if !chat.preview.isEmpty {
                                    Text(chat.preview)
                                        .font(.caption2)
                                        .foregroundColor(.secondary)
                                        .lineLimit(family == .systemSmall ? 1 : 2)
                                }
                            }
                            Spacer(minLength: 0)
                        }
                    }
                    .buttonStyle(.plain)
                }
                Spacer(minLength: 0)
            }
        }
        .padding(12)
        .background(Color(UIColor.systemBackground))
    }

    /// Compact counts for the states a Home Screen glance needs. Each count is
    /// drawn only when non-zero; rows carry the same status markers.
    @ViewBuilder
    private var statusSummary: some View {
        HStack(spacing: 5) {
            if visibleRunningCount > 0 {
                HStack(spacing: 2) {
                    Image(systemName: "arrow.triangle.2.circlepath")
                    Text("\(visibleRunningCount)")
                }
                .font(.system(size: 10, weight: .semibold))
                .foregroundColor(.accentColor)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(Text(NSLocalizedString("Running", bundle: .main, comment: "Widget running count")))
                .accessibilityValue(Text("\(visibleRunningCount)"))
            }
            if !snapshot.unfinished.isEmpty {
                HStack(spacing: 2) {
                    Image(systemName: "pause.circle.fill")
                    Text("\(snapshot.unfinished.count)")
                }
                .font(.system(size: 10, weight: .semibold))
                .foregroundColor(.orange)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(Text(NSLocalizedString("Unfinished", bundle: .main, comment: "Widget unfinished count")))
                .accessibilityValue(Text("\(snapshot.unfinished.count)"))
            }
            if visibleUnreadCount > 0 {
                HStack(spacing: 2) {
                    Circle().fill(Color.red).frame(width: 6, height: 6)
                    Text("\(visibleUnreadCount)")
                }
                .font(.system(size: 10, weight: .semibold))
                .foregroundColor(.red)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(Text(NSLocalizedString("New", bundle: .main, comment: "Widget unread count")))
                .accessibilityValue(Text("\(visibleUnreadCount)"))
            }
        }
    }

    private func unfinishedLabel(for id: String) -> String {
        let reason = snapshot.unfinished.first(where: { $0.id == id })?.reason
        if reason == WidgetUnfinished.reasonPaused {
            return NSLocalizedString("Interrupted", bundle: .main, comment: "Widget interrupted chat indicator")
        }
        return NSLocalizedString("Unfinished", bundle: .main, comment: "Widget unfinished chat indicator")
    }

    private func sessionURL(_ id: String) -> URL {
        let encoded = id.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? id
        return URL(string: "minis://sessions/\(encoded)") ?? URL(string: "minis://sessions")!
    }
}
