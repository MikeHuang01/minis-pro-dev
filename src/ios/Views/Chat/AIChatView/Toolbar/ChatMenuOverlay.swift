//
// ChatMenuOverlay.swift
//
// Right-top anchored opt-in alternative for the chat overflow menu. UIKit's
// UIMenu does not expose its internal viewport height, so this view owns a
// small native-style surface and snaps only at complete row boundaries.
// The original UIKit UIMenu is the default; set `chat.navMenu.customOverlay`
// to true explicitly to use this overlay.
//

import SwiftUI
import UIKit

struct ChatMenuOverlayItem: Identifiable {
    let id: String
    let title: String
    let symbol: String
    let group: Int
    let enabled: Bool
    let destructive: Bool
    let selected: Bool?
    let action: () -> Void
    let children: [ChatMenuOverlayItem]

    init(id: String, title: String, symbol: String, group: Int,
         enabled: Bool = true, destructive: Bool = false, selected: Bool? = nil,
         action: @escaping () -> Void, children: [ChatMenuOverlayItem] = []) {
        self.id = id
        self.title = title
        self.symbol = symbol
        self.group = group
        self.enabled = enabled
        self.destructive = destructive
        self.selected = selected
        self.action = action
        self.children = children
    }
}

private struct ChatMenuOverlayRowHeightsKey: PreferenceKey {
    static var defaultValue: [String: CGFloat] = [:]
    static func reduce(value: inout [String: CGFloat], nextValue: () -> [String: CGFloat]) {
        value.merge(nextValue(), uniquingKeysWith: { _, new in new })
    }
}

extension ChatTrailingMenuButton {
    /// The same order and conditions as `buildMenu`. Submenus stay submenus in
    /// the overlay: tapping a parent expands its children in place, without
    /// moving Token Usage or introducing a second top-level grouping.
    var overlayItems: [ChatMenuOverlayItem] {
        var items: [ChatMenuOverlayItem] = [
            ChatMenuOverlayItem(id: "new", title: AppLocalized("New Chat"), symbol: CompatSymbol.resolve("square.and.pencil"), group: 0, action: onNewChat),
            ChatMenuOverlayItem(id: "share", title: AppLocalized("Share Chat…"), symbol: CompatSymbol.resolve("square.and.arrow.up"), group: 0, enabled: !messagesEmpty && !burnEnabled, action: onShare),
            ChatMenuOverlayItem(id: "export", title: AppLocalized("Export"), symbol: "square.and.arrow.down", group: 0, enabled: !messagesEmpty && !burnEnabled, action: {}, children: [
                ChatMenuOverlayItem(id: "export-json", title: "JSON", symbol: "curlybraces", group: 0, action: onExportJSON),
                ChatMenuOverlayItem(id: "export-text", title: AppLocalized("Plain text"), symbol: "doc.plaintext", group: 0, action: onExportText)
            ]),
            ChatMenuOverlayItem(id: "search", title: AppLocalized("Search in Chat"), symbol: CompatSymbol.resolve("magnifyingglass"), group: 0, enabled: !messagesEmpty, action: onSearchInChat),
            ChatMenuOverlayItem(id: "compact", title: AppLocalized("Compact Messages"), symbol: CompatSymbol.resolve("arrow.down.right.and.arrow.up.left"), group: 1, enabled: !messagesEmpty, action: onCompact),
            ChatMenuOverlayItem(id: "clear", title: AppLocalized("Clear Chat"), symbol: CompatSymbol.resolve("trash"), group: 1, enabled: !messagesEmpty, destructive: true, action: onClearChat)
        ]

        if #available(iOS 17.0, *), iCloudSyncEnabled {
            let syncEnabled = hasSession && !isForcePulling
            items += [
                ChatMenuOverlayItem(id: "sync", title: AppLocalized("Force iCloud Sync"), symbol: CompatSymbol.resolve("icloud.and.arrow.up"), group: 2, enabled: syncEnabled, action: onForceSync),
                ChatMenuOverlayItem(id: "pull", title: AppLocalized("Force Pull Messages"), symbol: CompatSymbol.resolve("icloud.and.arrow.down"), group: 2, enabled: syncEnabled, action: onForcePull)
            ]
        }

        items += [
            ChatMenuOverlayItem(id: "terminal", title: AppLocalized("Open Terminal"), symbol: CompatSymbol.resolve("terminal"), group: 3, enabled: workspaceItemsEnabled, action: onOpenTerminal),
            ChatMenuOverlayItem(id: "browser", title: AppLocalized("Open Browser"), symbol: CompatSymbol.resolve("globe"), group: 3, enabled: workspaceItemsEnabled, action: onOpenBrowser),
            ChatMenuOverlayItem(id: "files", title: AppLocalized("Browse Chat Files"), symbol: CompatSymbol.resolve("folder"), group: 3, enabled: workspaceItemsEnabled, action: onBrowseFiles)
        ]

        var session: [ChatMenuOverlayItem] = [
            ChatMenuOverlayItem(id: "skills", title: AppLocalized("Skills in Session"), symbol: CompatSymbol.resolve("puzzlepiece.extension"), group: 4, action: onSkills),
            ChatMenuOverlayItem(id: "mcps", title: AppLocalized("MCPs in Session"), symbol: CompatSymbol.resolve("wrench.and.screwdriver"), group: 4, action: onMCPs),
            ChatMenuOverlayItem(id: "memories", title: AppLocalized("Memories in Session"), symbol: CompatSymbol.resolve("brain.head.profile"), group: 4, action: onMemories),
            ChatMenuOverlayItem(id: "speak", title: AppLocalized("Speak Responses"), symbol: CompatSymbol.resolve("speaker.wave.2"), group: 4, selected: speakEnabled, action: { setSpeakEnabled(!speakEnabled) }),
            ChatMenuOverlayItem(id: "burn", title: R20UIStrings.burnTitle, symbol: burnEnabled ? "flame.fill" : "flame", group: 4, selected: burnEnabled, action: onBurn)
        ]
        if !ProcessInfo.processInfo.isiOSAppOnMac {
            session.append(ChatMenuOverlayItem(id: "awake", title: AppLocalized("Keep Screen On"), symbol: CompatSymbol.resolve(keepAwakeEnabled || screenSaverNowEnabled ? "sun.max.fill" : "sun.max"), group: 4, selected: keepAwakeEnabled || screenSaverNowEnabled, action: {}, children: [
                ChatMenuOverlayItem(id: "awake-toggle", title: AppLocalized("Keep Screen On"), symbol: CompatSymbol.resolve("sun.max"), group: 4, selected: keepAwakeEnabled, action: { setKeepAwake(!keepAwakeEnabled) }),
                ChatMenuOverlayItem(id: "saver-toggle", title: AppLocalized("Use Screen Saver"), symbol: CompatSymbol.resolve("moon.stars"), group: 4, selected: screenSaverNowEnabled, action: { setScreenSaverNow(!screenSaverNowEnabled) })
            ]))
        }
        items += session

        var model: [ChatMenuOverlayItem] = []
        if showEnhancedCacheToggle {
            model.append(ChatMenuOverlayItem(id: "cache", title: AppLocalized("Enhanced Cache"), symbol: CompatSymbol.resolve("clock.arrow.circlepath"), group: 5, selected: enhancedCacheEnabled, action: { setEnhancedCache(!enhancedCacheEnabled) }))
        }
        if showFastModeToggle && !showUltrafast {
            let on = speedTier != .standard
            model.append(ChatMenuOverlayItem(id: "fast", title: AppLocalized("Enable Fast Mode"), symbol: CompatSymbol.resolve(SpeedTier.fast.symbol), group: 5, selected: on, action: { setSpeedTier(on ? .standard : .fast) }))
        } else if showFastModeToggle {
            model.append(ChatMenuOverlayItem(id: "speed", title: AppLocalized("Fast Mode"), symbol: CompatSymbol.resolve(SpeedTier.entrySymbol), group: 5, selected: speedTier != .standard, action: {}, children: SpeedTier.allCases.map { tier in
                ChatMenuOverlayItem(id: "speed-\(tier.rawValue)", title: tier.title, symbol: CompatSymbol.resolve(tier.symbol), group: 5, selected: speedTier == tier, action: { setSpeedTier(tier) })
            }))
        }
        items += model
        items.append(ChatMenuOverlayItem(id: "token", title: AppLocalized("Token Usage"), symbol: CompatSymbol.resolve("number"), group: 6, action: onTokenUsage))

        #if DEBUG
        items += [
            ChatMenuOverlayItem(id: "copy-requests", title: "Copy Requests (\(LastAPIRequestBody.shared.getAll().count))", symbol: CompatSymbol.resolve("arrow.up.doc"), group: 7, action: onCopyRequests),
            ChatMenuOverlayItem(id: "copy-session", title: AppLocalized("Copy Session Data"), symbol: CompatSymbol.resolve("tray.and.arrow.up"), group: 7, action: onCopySessionData)
        ]
        #endif
        return items
    }
}

struct ChatMenuOverlayPanel: View {
    let menu: ChatTrailingMenuButton
    @Binding var isPresented: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var expandedIDs: Set<String> = []
    @State private var rowHeights: [String: CGFloat] = [:]
    @State private var restingOffset: CGFloat = 0
    @GestureState private var dragTranslation: CGFloat = 0

    private var items: [ChatMenuOverlayItem] {
        var result: [ChatMenuOverlayItem] = []
        for item in menu.overlayItems {
            result.append(item)
            if expandedIDs.contains(item.id) { result.append(contentsOf: item.children) }
        }
        return result
    }

    private func measuredTextWidth(_ text: String) -> CGFloat {
        let font = UIFont.preferredFont(forTextStyle: .body)
        let rect = (text as NSString).boundingRect(with: CGSize(width: CGFloat.greatestFiniteMagnitude, height: font.lineHeight), options: [.usesFontLeading], attributes: [.font: font], context: nil)
        return ceil(rect.width)
    }

    private func rowHeight(for item: ChatMenuOverlayItem) -> CGFloat { max(44, rowHeights[item.id] ?? 44) }

    private func contentHeight() -> CGFloat {
        var result: CGFloat = 24
        var previous: Int?
        for item in items {
            if let previous, previous != item.group { result += 1 }
            result += rowHeight(for: item)
            previous = item.group
        }
        return result
    }

    private func rowBoundaries() -> [CGFloat] {
        var result: [CGFloat] = [0]
        var cursor: CGFloat = 0
        var previous: Int?
        for item in items {
            if let previous, previous != item.group { cursor += 1 }
            cursor += rowHeight(for: item)
            result.append(cursor)
            previous = item.group
        }
        return result
    }

    private func rowView(_ item: ChatMenuOverlayItem) -> some View {
        let action: () -> Void = {
            if item.children.isEmpty {
                item.action()
                isPresented = false
            } else {
                withAnimation(reduceMotion ? nil : .easeOut(duration: 0.15)) {
                    if expandedIDs.contains(item.id) { expandedIDs.remove(item.id) } else { expandedIDs.insert(item.id) }
                }
            }
        }
        return Button(action: action) {
            HStack(spacing: 12) {
                Image(systemName: item.symbol).frame(width: 22)
                Text(item.title).font(.body).fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 4)
                if item.children.isEmpty {
                    if let selected = item.selected, selected { Image(systemName: "checkmark").font(.footnote.weight(.semibold)) }
                } else {
                    Image(systemName: expandedIDs.contains(item.id) ? "chevron.up" : "chevron.down").font(.caption.weight(.semibold))
                }
            }
            .foregroundColor(item.destructive ? .red : (item.enabled ? .primary : .secondary))
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!item.enabled)
        .accessibilityValue(Text(item.selected.map { $0 ? AppLocalized("On") : AppLocalized("Off") } ?? ""))
        .background(GeometryReader { proxy in Color.clear.preference(key: ChatMenuOverlayRowHeightsKey.self, value: [item.id: proxy.size.height]) })
    }

    private func focusEllipsisButton() {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let windows = scenes.flatMap { $0.windows }
        func find(_ view: UIView) -> UIView? {
            if view.accessibilityIdentifier == "chat-menu-ellipsis" { return view }
            for child in view.subviews {
                if let found = find(child) { return found }
            }
            return nil
        }
        let target = windows.compactMap(find).first
        UIAccessibility.post(notification: .layoutChanged, argument: target)
    }

    var body: some View {
        GeometryReader { proxy in
            let available = max(180, proxy.size.height - proxy.safeAreaInsets.top - proxy.safeAreaInsets.bottom - 24)
            let policyRows = items.map { ChatMenuGeometryPolicy.Row(height: rowHeight(for: $0), group: $0.group) }
            let prefix = ChatMenuGeometryPolicy.completePrefixHeight(rows: policyRows, availableHeight: available, topInset: 12, bottomInset: 12, separator: 1)
            let viewport = min(available, max(68, prefix.height))
            let content = contentHeight()
            let maxOffset = max(0, content - viewport)
            let maxWidth = max(180, proxy.size.width - 24)
            let longestTitle = items.map { measuredTextWidth($0.title) }.max() ?? 180
            let desiredWidth = min(maxWidth, max(180, max(180, longestTitle) + 84))
            let effectiveOffset = min(max(0, restingOffset - dragTranslation), maxOffset)

            ZStack(alignment: .topTrailing) {
                Color.black.opacity(0.001)
                    .ignoresSafeArea()
                    .contentShape(Rectangle())
                    .onTapGesture { isPresented = false }

                VStack(spacing: 0) {
                    VStack(spacing: 0) {
                        ForEach(items.indices, id: \.self) { index in
                            let item = items[index]
                            if index > 0 && items[index - 1].group != item.group {
                                Divider().padding(.leading, 16)
                            }
                            rowView(item)
                        }
                    }
                    .padding(.vertical, 12)
                    .offset(y: -effectiveOffset)
                }
                .frame(width: desiredWidth, height: viewport, alignment: .top)
                .background(.regularMaterial)
                .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous).stroke(Color.primary.opacity(0.12), lineWidth: 0.5))
                .shadow(color: .black.opacity(0.24), radius: 20, y: 8)
                .padding(.top, proxy.safeAreaInsets.top + 8)
                .padding(.trailing, 8)
                .clipped()
                .simultaneousGesture(DragGesture(minimumDistance: 8).updating($dragTranslation) { value, state, _ in
                    state = value.translation.height
                }.onEnded { value in
                    let proposed = min(max(0, restingOffset - value.translation.height), maxOffset)
                    if restingOffset <= 0.5, value.translation.height > 80 {
                        isPresented = false
                        return
                    }
                    let target = ChatMenuGeometryPolicy.snappedOffset(offset: proposed, viewport: viewport, content: content, rowBoundaries: rowBoundaries())
                    withAnimation(reduceMotion ? nil : .easeOut(duration: 0.16)) { restingOffset = target }
                })
                .accessibilityElement(children: .contain)
                .accessibilityAction(.escape) { isPresented = false }
                .onPreferenceChange(ChatMenuOverlayRowHeightsKey.self) { rowHeights = $0 }
            }
            .onAppear {
                restingOffset = 0
                UIAccessibility.post(notification: .screenChanged, argument: nil)
            }
            .onChange(of: isPresented) { presented in
                if !presented { focusEllipsisButton() }
            }
            .transition(reduceMotion ? .opacity : .opacity.combined(with: .scale(scale: 0.98, anchor: .topTrailing)))
            .animation(reduceMotion ? nil : .easeOut(duration: 0.16), value: isPresented)
        }
        .ignoresSafeArea()
    }
}

struct ChatMenuOverlayButton: View {
    let menu: ChatTrailingMenuButton
    @Binding var isPresented: Bool

    var body: some View {
        Button {
            isPresented.toggle()
        } label: {
            Image(systemName: CompatSymbol.resolve("ellipsis"))
                .font(.system(size: 14, weight: .medium))
                .foregroundColor(ChatColors.primaryText)
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(Rectangle())
        }
        .accessibilityLabel(Text(LKey("More options", comment: "VoiceOver label for the overflow menu button")))
        .accessibilityIdentifier("chat-menu-ellipsis")
        .accessibilityValue(Text(isPresented ? AppLocalized("Menu open") : AppLocalized("Menu closed")))
    }
}
