//
//  PressHighlightButtonStyle.swift
//  Minis
//
//  Shared, transient press feedback for custom controls without native feedback.
//

import SwiftUI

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
                    .fill(Color.primary.opacity(configuration.isPressed
                        ? (colorScheme == .dark ? 0.15 : 0.20)
                        : 0))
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
