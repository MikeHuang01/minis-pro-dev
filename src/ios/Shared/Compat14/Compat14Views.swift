//
//  Compat14Views.swift
//  Source-compatible aliases for iOS 15/16 SwiftUI and AVFoundation APIs.
//
//  The app deploys to iOS 16.0 (AgentWidget 16.2). Every iOS 14-only fallback
//  that used to live behind `#available(iOS 15/16.0, *)` has been removed;
//  call sites keep the `compat...` spelling and reach the native API directly.
//

import AVFoundation
import SwiftUI
import UIKit

// MARK: - Button(role:) — ButtonRole is iOS 15
//
// `CompatRoleButton` keeps the historical data-driven button shape used by
// call sites; `CompatButtonRole` mirrors the three role spellings.

extension CompatButtonRole {
    /// The colour the system would paint the title with.
    var compatTintColor: Color {
        switch self {
        case .destructive: return Color(UIColor.systemRed)
        case .cancel, .default: return Color.accentColor
        }
    }
}

struct CompatRoleButton<Label: View>: View {
    private let role: CompatButtonRole
    private let action: () -> Void
    private let label: Label

    init(_ role: CompatButtonRole,
         action: @escaping () -> Void,
         @ViewBuilder label: () -> Label) {
        self.role = role
        self.action = action
        self.label = label()
    }

    var body: some View {
        Button(action: action) { label }
            .compatTint(role.compatTintColor)
    }
}

extension CompatRoleButton where Label == Text {
    /// `Button("Title", role: .destructive) { }` — the title is already
    /// localized by the caller (`AppLocalized`), so it is used verbatim.
    init(_ role: CompatButtonRole, _ title: String, action: @escaping () -> Void) {
        self.init(role, action: action) { Text(title) }
    }
}

// MARK: - .controlSize(_:) — iOS 15
//
enum CompatControlSize {
    case mini, small, regular, large, extraLarge

    var native: ControlSize {
        switch self {
        case .mini: return .mini
        case .small: return .small
        case .regular: return .regular
        case .large: return .large
        case .extraLarge: return .large   // iOS 17 only; clamp down
        }
    }
}

extension View {
    func compatControlSize(_ size: CompatControlSize) -> some View {
        self.controlSize(size.native)
    }
}

// MARK: - .overlay(alignment:content:) / .background(alignment:content:) /
//         .mask(alignment:_:) — iOS 15
//
extension View {
    func compatOverlay<V: View>(alignment: Alignment = .center,
                                @ViewBuilder content: () -> V) -> some View {
        self.overlay(alignment: alignment, content: content)
    }

    func compatBackground<V: View>(alignment: Alignment = .center,
                                   @ViewBuilder content: () -> V) -> some View {
        self.background(alignment: alignment, content: content)
    }

    func compatMask<V: View>(alignment: Alignment = .center,
                             @ViewBuilder content: () -> V) -> some View {
        self.mask(alignment: alignment) { content() }
    }

    /// `.background(_:)` — without this the leading-dot colour overloads resolve
    /// to the ShapeStyle + `ignoresSafeAreaEdges` form (iOS 15). Taking a
    /// concrete `V: View` pins the 13-era View overload on every OS.
    func compatBackground<V: View>(_ content: V) -> some View {
        self.background(content)
    }
}

// MARK: - Color(uiColor:) — iOS 15
//
// The initialiser is 15; the components of the (resolved) UIColor rebuild the
// same colour through the sRGB initialiser, which is 13.

extension Color {
    init(compat14UIColor color: UIColor) {
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        if color.getRed(&r, green: &g, blue: &b, alpha: &a) {
            self.init(.sRGB, red: Double(r), green: Double(g), blue: Double(b), opacity: Double(a))
        } else {
            var white: CGFloat = 0
            color.getWhite(&white, alpha: &a)
            self.init(.sRGB, white: Double(white), opacity: Double(a))
        }
    }

    /// Hierarchical quaternary tone via the system label colour.
    static var compat14Quaternary: Color {
        Color(UIColor.quaternaryLabel)
    }
}

// MARK: - LabelStyle.titleAndIcon — iOS 14.5

extension View {
    func compatTitleAndIconLabelStyle() -> some View {
        self.labelStyle(.titleAndIcon)
    }
}

// MARK: - UIWindowScene.keyWindow — iOS 15

extension UIWindowScene {
    var compat14KeyWindow: UIWindow? {
        keyWindow
    }
}

// MARK: - UITextView(usingTextLayoutManager:) — iOS 16
//
enum Compat14TextViewFactory {
    static func make() -> UITextView {
        UITextView(usingTextLayoutManager: true)
    }
}

// MARK: - Accessibility modifiers — iOS 15 / 16
//
extension View {
    func compatAccessibilityRespondsToUserInteraction(_ enabled: Bool = true) -> some View {
        self.accessibilityRespondsToUserInteraction(enabled)
    }

    func compatAccessibilityActions<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        self.accessibilityActions { content() }
    }

    /// `.persistentSystemOverlays(.hidden)` — iOS 16.
    func compatPersistentSystemOverlaysHidden() -> some View {
        self.persistentSystemOverlays(.hidden)
    }

    /// `.contentShape(.contextMenuPreview, shape)` — iOS 15.
    func compatContextMenuPreviewShape<S: Shape>(_ shape: S) -> some View {
        self.contentShape(.contextMenuPreview, shape)
    }
}

// MARK: - ToolbarItemPlacement.secondaryAction / .keyboard — iOS 15/16
//
extension ToolbarItemPlacement {
    static var compatSecondaryAction: ToolbarItemPlacement {
        .secondaryAction
    }

    static var compatKeyboard: ToolbarItemPlacement {
        .keyboard
    }
}

// MARK: - .navigationSplitViewColumnWidth — iOS 16

extension View {
    func compatNavigationSplitViewColumnWidth(min: CGFloat? = nil,
                                             ideal: CGFloat,
                                             max: CGFloat? = nil) -> some View {
        self.navigationSplitViewColumnWidth(min: min, ideal: ideal, max: max)
    }
}

// MARK: - .scrollDismissesKeyboard — iOS 16 (thin alias so Views/ does not need
// the CompatToolbar enum at every call site)

extension View {
    func compat14ScrollDismissesKeyboardImmediately() -> some View {
        self.scrollDismissesKeyboard(.immediately)
    }
}

// MARK: - OpenURLAction.Result — iOS 15
//
// Call sites keep the mirror types; the handler reaches the native iOS 15
// `OpenURLAction.Result` directly.

enum CompatURLActionResult {
    case handled, discarded, systemAction

    var native: OpenURLAction.Result {
        switch self {
        case .handled: return .handled
        case .discarded: return .discarded
        case .systemAction: return .systemAction
        }
    }
}

struct CompatOpenURLAction {
    private let handler: (URL) -> CompatURLActionResult

    init(_ handler: @escaping (URL) -> CompatURLActionResult) {
        self.handler = handler
    }

    func callAsFunction(_ url: URL) -> CompatURLActionResult {
        handler(url)
    }

    func handle(_ url: URL) {
        _ = handler(url)
    }
}

extension View {
    func compatOpenURL(_ action: CompatOpenURLAction) -> some View {
        self.environment(\.openURL, OpenURLAction { url in action.callAsFunction(url).native })
    }
}

// MARK: - AVFoundation async loaders — iOS 15 / 16
//
// Call sites keep the async loader shape. The sync-property fallbacks were
// reachable only below iOS 15/16 and are gone at the iOS 16.0 floor.

enum Compat14MediaLoading {
    static func firstVideoTrack(of asset: AVAsset) async -> AVAssetTrack? {
        try? await asset.loadTracks(withMediaType: .video).first
    }

    static func naturalSizeAndTransform(of track: AVAssetTrack) async -> (CGSize, CGAffineTransform)? {
        try? await track.load(.naturalSize, .preferredTransform)
    }

    static func metadataItems(of asset: AVAsset, format: AVMetadataFormat) async -> [AVMetadataItem]? {
        try? await asset.loadMetadata(for: format)
    }

    static func commonMetadata(of asset: AVAsset) async -> [AVMetadataItem]? {
        try? await asset.load(.commonMetadata)
    }

    static func dataValue(of item: AVMetadataItem) async -> Data? {
        try? await item.load(.dataValue)
    }

    static func duration(of asset: AVAsset) async -> CMTime? {
        try? await asset.load(.duration)
    }

    static func image(at time: CMTime, from generator: AVAssetImageGenerator) async -> CGImage? {
        try? await generator.image(at: time).image
    }
}

// MARK: - `.dropDestination(for:action:isTargeted:)` — iOS 16
//
// `String` session ids travel as plain text/Transferable. The helper keeps the
// call-site shape — payload closure first, `isTargeted` second.

extension View {
    func compatDropDestinationOfText(_ action: @escaping ([String], CGPoint) -> Bool,
                                     isTargeted: @escaping (Bool) -> Void) -> some View {
        self.dropDestination(for: String.self) { items, location in
            action(items, location)
        } isTargeted: { targeted in
            isTargeted(targeted)
        }
    }

    /// `.draggable(_:)` (iOS 16) for a plain string payload.
    func compatDraggableText(_ text: String) -> some View {
        self.draggable(text)
    }

    /// `.contextMenu(menuItems:preview:)` (iOS 16).
    func compatContextMenu<M: View, P: View>(@ViewBuilder menu: @escaping () -> M,
                                            @ViewBuilder preview: @escaping () -> P) -> some View {
        self.contextMenu(menuItems: menu, preview: preview)
    }
}

// MARK: - System colours (iOS 15)
//
// [T-compat-color-recursion] These three used to return themselves on iOS 15+
// and froze the main thread; they now forward to the native colours directly.
extension Color {
    static var compatCyan: Color {
        Color.cyan
    }
    static var compatMint: Color {
        Color.mint
    }
    static var compatBrown: Color {
        Color.brown
    }
}
