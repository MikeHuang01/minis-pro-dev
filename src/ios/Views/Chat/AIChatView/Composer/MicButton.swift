//
//  MicButton.swift
//  Minis - chat page (AIChatView)
//
//  The composer's mic button: starts voice input on touch release (finger
//  lift) so a brushing touch does not activate it.
//
//  Map of the AIChatView files: AIChatView/AIChatView.swift.
//

import SwiftUI

// MARK: - Mic Button (touch-release activation)

/// Mic button that triggers on touch-release (finger lift) to avoid accidental activation.
/// Press highlight is provided via GestureState.
struct MicButton: View {
    @ObservedObject var speechManager: SpeechRecognitionManager
    @Binding var inputFocused: Bool
    /// Opens the voice-input (VAD) panel. The mic button no longer drives the
    /// in-bar SFSpeech live dictation directly — the panel (with the configured
    /// ASR provider, or the offline System fallback) is the single voice entry
    /// point. The SpeechRecognitionManager path stays in place but is no longer
    /// triggered from here.
    var onTap: () -> Void = {}
    /// True while inline voice mode is active — the button flips to a "T" glyph
    /// that switches back to text input.
    var isVoiceActive: Bool = false
    /// Injectable elapsed clock, independent of wall-clock corrections.
    var now: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    /// Press feedback for the custom-gesture button.
    @State private var micPressed = false
    @State private var press = VoicePressGesture()
    @GestureState private var gestureActive = false
    @Environment(\.scenePhase) private var scenePhase

    private static let diameter = CGFloat(VoicePressPolicy.defaultDiameter)
    private static let hitDiameter = CGFloat(VoicePressPolicy.defaultHitDiameter)

    private func point(_ p: CGPoint) -> VoicePoint {
        VoicePoint(x: Double(p.x), y: Double(p.y))
    }

    private func cancelPress(_ reason: VoicePressGesture.CancelReason) {
        press.systemCancelled(reason)
        if micPressed { micPressed = false }
    }

    private func finishTouch(_ value: DragGesture.Value) {
        let end = press.ended(at: point(value.location), time: now())
        micPressed = false
        guard end == .activate, scenePhaseActive, !inputFocused else { return }
        // The gesture was started inside the control, stayed inside without
        // leaving, and stayed short. Trigger the same entry point as keyboard
        // and VoiceOver activation.
        inputFocused = false
        onTap()
    }

    var body: some View {
        // The 44 pt interaction area is layout-owned outside the editor; the
        // visual disc stays 34 pt. This control must never be expanded over
        // the text field with a negative inset. Physical touch is owned by the
        // high-priority gesture: a SwiftUI Button could still activate after
        // a long press or leave/return. Accessibility uses a separate action.
        Image(systemName: CompatSymbol.resolve(isVoiceActive ? "keyboard" : "mic"))
            .font(.system(size: isVoiceActive ? 15 : 18, weight: .medium))
            .foregroundColor(ChatColors.secondaryText)
            .frame(width: Self.diameter, height: Self.diameter)
            .background(ChatColors.inputIconBg)
            .clipShape(Circle())
            .overlay(Circle().stroke(ChatColors.inputIconBorder, lineWidth: 0.5))
            .scaleEffect(micPressed ? 0.9 : 1.0)
            .frame(width: Self.hitDiameter, height: Self.hitDiameter)
            .contentShape(Circle())
            .accessibilityElement()
            .accessibilityAddTraits(.isButton)
            .accessibilityAction(.default) {
                guard scenePhaseActive else { return }
                cancelPress(.cancelledBySystem)
                inputFocused = false
                onTap()
            }
            .accessibilityLabel(isVoiceActive
                ? Text(LKey("Switch to text input"), comment: "Mic button exits voice mode")
                : Text(LKey("Voice input"), comment: "Mic button opens voice panel"))
            .highPriorityGesture(
                DragGesture(minimumDistance: 0)
                    .updating($gestureActive) { _, active, _ in active = true }
                    .onChanged { value in
                        let location = point(value.location), origin = point(value.startLocation)
                        if press.contactID == nil {
                            _ = press.began(fromButton: !inputFocused && scenePhaseActive,
                                            location: location, origin: origin, at: now())
                        } else {
                            if inputFocused || !scenePhaseActive { cancelPress(.cancelledBySystem) }
                            _ = press.changed(to: location, at: now())
                        }
                        micPressed = press.isPressing
                    }
                    .onEnded { value in finishTouch(value) }
            )
            .disabled(!scenePhaseActive)
            .onChange(of: gestureActive) { active in
                if !active {
                    press.resetContact()
                    micPressed = false
                }
            }
            .onChange(of: scenePhase) { phase in
                if phase != .active { cancelPress(.leftForeground) }
            }
            .onChange(of: inputFocused) { focused in
                if focused { cancelPress(.editorBecameActive) }
            }
            .onDisappear { cancelPress(.cancelledBySystem) }
    }

    private var scenePhaseActive: Bool { scenePhase == .active }
}
