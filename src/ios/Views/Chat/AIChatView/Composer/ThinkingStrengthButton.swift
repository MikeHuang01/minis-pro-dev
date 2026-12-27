//
//  ThinkingStrengthButton.swift
//  Minis - chat page (AIChatView)
//
//  Compact, neutral thinking-strength entry beside the "/" button.
//  The grouped picker is hosted on the page, not in this composer row.
//
//  Map of the AIChatView files: AIChatView/AIChatView.swift.
//

import SwiftUI

/// [T-composer-thinking-strength] Shows the current, model-clamped level.
/// Opening the picker never changes focus or the slash menu. The page owns
/// presentation so this button does not compete with the attachment dialog,
/// including on older iOS versions. Selection still uses `vm.setThinkingLevel`.
struct ThinkingStrengthButton: View {
    /// Used only to hide the control when the model has no reasoning tiers.
    let levels: [ThinkingLevel]
    let current: ThinkingLevel
    let supported: Bool
    let onOpen: () -> Void

    var body: some View {
        if levels.isEmpty && !supported {
            EmptyView()
        } else {
            Button(action: onOpen) {
                capsule
            }
            .buttonStyle(PressHighlightButtonStyle(shape: Capsule()))
            .disabled(!supported)
            .accessibilityLabel(Text(LKey("Thinking Intensity")))
            .accessibilityValue(Text(verbatim: accessibilityValue))
            .accessibilityHint(Text(verbatim: accessibilityHint))
        }
    }

    /// The level remains readable, but enabling thinking must not turn this
    /// secondary toolbar control into a blue, selected-looking button.
    private var capsule: some View {
        HStack(spacing: 2) {
            Image("ThinkingIcon")
                .renderingMode(.template)
                .resizable()
                .frame(width: 12, height: 12)
                .accessibilityHidden(true)
            Text(current.displayName)
                .font(.system(size: 11, weight: .medium))
                .lineLimit(1)
                .minimumScaleFactor(0.85)
                .truncationMode(.tail)
        }
        .foregroundColor(supported ? ChatColors.secondaryText : ChatColors.tertiaryText)
        .padding(.horizontal, 4)
        .frame(height: 34)
        // Compact labels (including 最大) fit at full size in 64 pt. Keep
        // the original width budget for longer localized tier names.
        .frame(maxWidth: current.displayName.count <= 3 ? 64 : 72)
        .background(Capsule().fill(ChatColors.inputIconBg))
        // [T-composer-outline-parity] Same 0.5pt inside outline as the plus,
        // mic and slash controls: 0.75 made this capsule read heavier than its
        // neighbours while keeping size, glyph and text unchanged.
        .overlay(Capsule().strokeBorder(ChatColors.inputIconBorder, lineWidth: 0.5)
            .allowsHitTesting(false))
        .contentShape(Capsule())
        .opacity(supported ? 1 : 0.55)
    }

    private var accessibilityValue: String {
        guard supported else { return AppLocalized("Not supported by current model") }
        return current.displayName
    }

    private var accessibilityHint: String {
        supported
            ? AppLocalized("Sets how hard the model thinks before answering",
                           comment: "VoiceOver hint for the composer thinking-strength control")
            : AppLocalized("Not supported by current model")
    }
}
