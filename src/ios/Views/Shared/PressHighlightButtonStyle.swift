//
//  PressHighlightButtonStyle.swift
//  Minis
//
//  Shared, transient press feedback for custom controls without native feedback.
//

import SwiftUI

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

/// Tracks which `List` row is physically held. A `ButtonStyle` cannot set
/// `listRowBackground` directly, so its `isPressed` change feeds this small
/// observable object; the owning settings row reads `pressedID` to paint the
/// native full-width row background (which the List clips to the card's corner
/// radius). Reference type so the ButtonStyle can report without owning state.
final class SettingsRowPressTracker: ObservableObject {
    @Published private(set) var pressedID: String?

    func setPressed(_ id: String, _ pressed: Bool) {
        if pressed {
            if pressedID != id { pressedID = id }
        } else if pressedID == id {
            pressedID = nil
        }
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
