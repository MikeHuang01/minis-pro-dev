import SwiftUI
import UIKit
import WidgetKit

struct ChatsWidgetEntry: TimelineEntry {
    let date: Date
    let snapshot: WidgetSnapshot
}

struct ChatsWidgetProvider: TimelineProvider {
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
        completion(ChatsWidgetEntry(date: Date(), snapshot: WidgetSnapshotStore.load()))
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<ChatsWidgetEntry>) -> Void) {
        let entry = ChatsWidgetEntry(date: Date(), snapshot: WidgetSnapshotStore.load())
        let nextRefresh = Calendar.current.date(byAdding: .minute, value: 15, to: Date()) ?? Date().addingTimeInterval(900)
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

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 5) {
                Image(systemName: "sparkles")
                    .foregroundColor(.accentColor)
                Text(NSLocalizedString("Chats", bundle: .main, comment: "Chats widget heading"))
                    .font(.headline)
                Spacer(minLength: 0)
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
                                Text(chat.title.isEmpty
                                     ? NSLocalizedString("New Chat", bundle: .main, comment: "Untitled chat")
                                     : chat.title)
                                    .font(.subheadline.weight(.semibold))
                                    .lineLimit(1)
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

    private func sessionURL(_ id: String) -> URL {
        let encoded = id.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? id
        return URL(string: "minis://sessions/\(encoded)") ?? URL(string: "minis://sessions")!
    }
}
