//
//  PressHighlightButtonStyle.swift
//  Minis
//
//  Shared, transient press feedback for custom controls without native feedback.
//

import SwiftUI

extension Notification.Name {
    /// Posted when a settings navigation request has been answered — the
    /// pushed page or presented sheet is appearing. Persistent row highlights
    /// listen for it to release (R19.6).
    static let minisSettingsNavigationResolved = Notification.Name("Minis.SettingsNavigationResolved")
}

/// R19.6 — Bot keeps a tapped settings row highlighted until the destination
/// has answered (the pushed page is covering the list / the sheet is on
/// screen). The Pro recording showed the highlight dropping on touch-up,
/// roughly two frames in, while the page was still being built: "只是闪了一下".
enum SettingsRowPressSignal {
    /// Call from a destination's `.onAppear` (pushed page or sheet root). A
    /// plain NotificationCenter post: no observable object, no published
    /// state feeding the settings root's body, so the R19.4 rebuild storm
    /// cannot come back through this path.
    static func resolve() {
        NotificationCenter.default.post(name: .minisSettingsNavigationResolved, object: nil)
    }

    /// For system/UIKit presentations with no SwiftUI `onAppear` hook — a
    /// `fileImporter`, `fileExporter`, UIKit document picker, share sheet or
    /// an imperative presenter. Keeps the row filled through the presentation
    /// animation and then releases it (0.45 s), so such rows still read as
    /// "pressed → presented" instead of a one-frame flash.
    static func resolveAfterPresentation() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) {
            resolve()
        }
    }
}

extension View {
    /// Marks a pushed page or presented sheet root as the response to a
    /// settings navigation request; releases any held row highlight.
    func settingsNavigationResponse() -> some View {
        onAppear { SettingsRowPressSignal.resolve() }
    }
}

/// R19.4 press-feedback palette, measured pixel-for-pixel from the Minis Bot
/// recording (`03c285b5...mp4`, 592×1280):
/// - the pressed settings row is a FULL-WIDTH row background, not an inset
///   rectangle behind the label;
/// - its light-mode fill is ≈ RGB(202, 201, 208) — a slightly lavender light
///   grey, clearly lighter than Pro's old RGB(195,195,195) inset block.
/// The overlay tint produces that fill over the white grouped-list card:
/// 253 × (1−0.20) + (0,0,31) × 0.20 ≈ (202,202,208). Keeping it translucent
/// also lets text, icons and chevrons remain readable when used on capsules.
enum PressFeedback {
    static func overlayTint(_ colorScheme: ColorScheme) -> Color {
        colorScheme == .dark
            ? Color(red: 0.62, green: 0.62, blue: 0.70).opacity(0.18)
            : Color(red: 0.0, green: 0.0, blue: 0.12).opacity(0.20)
    }

    static func rowFill(_ colorScheme: ColorScheme) -> Color {
        colorScheme == .dark
            ? Color(red: 0.22, green: 0.22, blue: 0.26)
            : Color(red: 202.0 / 255.0, green: 201.0 / 255.0, blue: 208.0 / 255.0)
    }
}

/// Full-row press feedback for tappable rows built as `Button` (sheet launchers
/// such as Tools → Marketplace/Packages/Device Files and Permissions →
/// Background). Use with `.listRowInsets(EdgeInsets())` so the label spans the
/// whole inset-grouped card row; the style supplies the standard horizontal
/// and vertical padding itself. Native `NavigationLink` rows keep the system
/// highlight and must not use this style.
struct SettingsRowButtonStyle: ButtonStyle {
    private let activated: Bool
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.isEnabled) private var isEnabled

    init(activated: Bool = false) {
        self.activated = activated
    }

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.body)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 16)
            .padding(.vertical, 11)
            .contentShape(Rectangle())
            .background((configuration.isPressed || activated) && isEnabled
                ? PressFeedback.rowFill(colorScheme) : Color.clear)
            .opacity(isEnabled ? 1 : 0.45)
    }
}

/// Button style for settings rows that navigate (push a page or present a
/// sheet), matching Bot's durable row selection.
///
/// `configuration.isPressed` alone is only true while the finger is down, so
/// a quick tap flashes and the fill is gone before the next page appears.
/// This style remembers the touch-down → touch-up edge and keeps the same
/// full-row fill until:
///   * the destination reports itself on screen via
///     `settingsNavigationResponse()` / `SettingsRowPressSignal.resolve()`,
///   * the row leaves the hierarchy, or
///   * a 3 s safety net expires (so a row whose action turned out not to
///     navigate can never stay stuck).
///
/// State is local to the single row (`@State` inside the style body): pressing
/// a row re-renders that row only. Navigation is still performed by the
/// Button's own action immediately — nothing is delayed — and there is no
/// `.listRowBackground`, so inset-grouped cards keep their white background.
/// Use with `.listRowInsets(EdgeInsets())`, like `SettingsRowButtonStyle`.
/// Do NOT use it for in-place actions (toggles, pickers, "Probe again"):
/// those respond immediately and keep `SettingsRowButtonStyle`.
struct SettingsNavigationButtonStyle: ButtonStyle {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        SettingsNavigationButtonBody(configuration: configuration,
                                     colorScheme: colorScheme,
                                     isEnabled: isEnabled)
    }

    private struct SettingsNavigationButtonBody: View {
        let configuration: ButtonStyleConfiguration
        let colorScheme: ColorScheme
        let isEnabled: Bool
        @State private var isHolding = false
        @State private var holdGeneration = 0

        var body: some View {
            configuration.label
                .font(.body)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 16)
                .padding(.vertical, 11)
                .contentShape(Rectangle())
                .background((configuration.isPressed || isHolding)
                    ? PressFeedback.rowFill(colorScheme)
                    : Color.clear)
                .opacity(isEnabled ? 1 : 0.45)
                .onChange(of: configuration.isPressed) { pressed in
                    holdGeneration &+= 1
                    if pressed {
                        // A new touch replaces any previous hold.
                        isHolding = false
                    } else {
                        // Touch-up: the button action runs in this runloop
                        // turn. Keep the fill until the destination appears.
                        isHolding = true
                        let generation = holdGeneration
                        DispatchQueue.main.asyncAfter(deadline: .now() + 3.0) {
                            if holdGeneration == generation {
                                isHolding = false
                            }
                        }
                    }
                }
                .onReceive(NotificationCenter.default.publisher(for: .minisSettingsNavigationResolved)) { _ in
                    holdGeneration &+= 1
                    isHolding = false
                }
                .onDisappear {
                    holdGeneration &+= 1
                    isHolding = false
                }
        }
    }
}

/// Persistent fill for a `NavigationLink` or `Button` whose label already
/// supplies its own padding (for example the "More Models" card row in
/// `SessionModelPicker`, which cannot use `SettingsRowButtonStyle`'s 16/11
/// padding without growing the row). Same durable behaviour as
/// `SettingsNavigationButtonStyle` — fill on touch-down, kept after touch-up
/// until the destination calls `settingsNavigationResponse()` (or the 3 s
/// safety net).
struct SettingsNavigationPlainButtonStyle: ButtonStyle {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        SettingsNavigationPlainButtonBody(configuration: configuration,
                                          colorScheme: colorScheme,
                                          isEnabled: isEnabled)
    }

    private struct SettingsNavigationPlainButtonBody: View {
        let configuration: ButtonStyleConfiguration
        let colorScheme: ColorScheme
        let isEnabled: Bool
        @State private var isHolding = false
        @State private var holdGeneration = 0

        var body: some View {
            configuration.label
                .background((configuration.isPressed || isHolding)
                    ? PressFeedback.rowFill(colorScheme)
                    : Color.clear)
                .opacity(isEnabled ? 1 : 0.45)
                .onChange(of: configuration.isPressed) { pressed in
                    holdGeneration &+= 1
                    if pressed {
                        isHolding = false
                    } else {
                        isHolding = true
                        let generation = holdGeneration
                        DispatchQueue.main.asyncAfter(deadline: .now() + 3.0) {
                            if holdGeneration == generation { isHolding = false }
                        }
                    }
                }
                .onReceive(NotificationCenter.default.publisher(for: .minisSettingsNavigationResolved)) { _ in
                    holdGeneration &+= 1
                    isHolding = false
                }
                .onDisappear {
                    holdGeneration &+= 1
                    isHolding = false
                }
        }
    }
}

/// Press feedback for rows that must keep nested controls working and are
/// therefore built with `onTapGesture` rather than a `Button` (model picker
/// group / entry rows, provider model rows). A zero-distance simultaneous
/// DragGesture tracks touch-down without stealing the row's tap, context menu
/// or nested buttons.
///
/// - `holdsUntilResponse == false`: fill only while the finger is down
///   (selection rows, multi-select toggles — they answer immediately).
/// - `holdsUntilResponse == true`: fill stays after a stationary tap until the
///   destination calls `settingsNavigationResponse()` / a 3 s safety net, or
///   the row leaves the hierarchy. Scroll gestures (translation beyond 10 pt)
///   cancel the fill and never arm the hold.
private struct SettingsRowPressModifier: ViewModifier {
    let holdsUntilResponse: Bool
    @Environment(\.colorScheme) private var colorScheme
    @State private var isPressed = false
    @State private var isHolding = false
    @State private var holdGeneration = 0

    private func stationary(_ value: DragGesture.Value) -> Bool {
        abs(value.translation.width) < 10 && abs(value.translation.height) < 10
    }

    func body(content: Content) -> some View {
        content
            .background((isPressed || (holdsUntilResponse && isHolding))
                ? PressFeedback.rowFill(colorScheme)
                : Color.clear)
            .simultaneousGesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        if stationary(value) {
                            if !isPressed {
                                holdGeneration &+= 1
                                isPressed = true
                                isHolding = false
                            }
                        } else if isPressed {
                            // The finger started scrolling: the row is no
                            // longer being pressed.
                            isPressed = false
                        }
                    }
                    .onEnded { value in
                        isPressed = false
                        guard holdsUntilResponse, stationary(value) else { return }
                        holdGeneration &+= 1
                        isHolding = true
                        let generation = holdGeneration
                        DispatchQueue.main.asyncAfter(deadline: .now() + 3.0) {
                            if holdGeneration == generation { isHolding = false }
                        }
                    }
            )
            .onReceive(NotificationCenter.default.publisher(for: .minisSettingsNavigationResolved)) { _ in
                holdGeneration &+= 1
                isHolding = false
            }
            .onDisappear {
                holdGeneration &+= 1
                isPressed = false
                isHolding = false
            }
    }
}

extension View {
    /// Bot-style press fill for an `onTapGesture` row that keeps nested
    /// buttons alive. See `SettingsRowPressModifier`.
    func settingsRowPressFeedback(holdsUntilResponse: Bool = false) -> some View {
        modifier(SettingsRowPressModifier(holdsUntilResponse: holdsUntilResponse))
    }
}

/// Darkens only the control's own silhouette while it is physically pressed.
/// Native controls (Menu, Picker, Toggle, NavigationLink) should keep their
/// platform-provided feedback instead of stacking this style on top.
struct PressHighlightButtonStyle<S: Shape>: ButtonStyle {
    var shape: S

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .overlay {
                shape
                    .fill(configuration.isPressed
                        ? PressFeedback.overlayTint(colorScheme)
                        : Color.clear)
                    .allowsHitTesting(false)
            }
            .clipShape(shape)
            // Press down is immediate (no fade-in: Bot's shadow appears in one
            // frame); only release fades out (~0.12 s). Animating both
            // directions delayed the full tint until after a quick tap ended.
            .animation((configuration.isPressed || reduceMotion) ? nil : .easeOut(duration: 0.12),
                       value: configuration.isPressed)
    }
}
