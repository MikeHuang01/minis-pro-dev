//
//  MicButton.swift
//  Minis - chat page (AIChatView)
//
//  The composer's mic button: starts voice input on touch release (finger
//  lift) so a brushing touch does not activate it.
//
//  Map of the AIChatView files: AIChatView/AIChatView.swift.
//

import AVFoundation
import AVKit
import Combine
import GameController
import PhotosUI
import QuickLook
import QuickLook
import SwiftUI
import UIKit
import UniformTypeIdentifiers
import WebKit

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
    /// Injectable wall clock for deterministic gesture timeout tests. Production
    /// uses the reference-date clock; tests can advance it without sleeping.
    var now: () -> TimeInterval = { Date().timeIntervalSinceReferenceDate }
    /// Press feedback for the custom-gesture button.
    @State private var micPressed = false
    @State private var press = VoicePressGesture()
    @Environment(\.scenePhase) private var scenePhase

    private static let policy = VoicePressPolicy()
    private static let diameter = CGFloat(VoicePressPolicy.defaultDiameter)
    private static let hitDiameter = CGFloat(VoicePressPolicy.defaultHitDiameter)

    private func point(_ p: CGPoint) -> VoicePoint {
        let r = Self.policy.hitRadius
        return VoicePoint(x: Double(p.x) + r - Double(Self.diameter) / 2,
                          y: Double(p.y) + r - Double(Self.diameter) / 2)
    }

    private func cancelPress(_ reason: VoicePressGesture.CancelReason) {
        press.systemCancelled(reason)
        if micPressed { micPressed = false }
    }

    private func finishTouch(_ value: DragGesture.Value) {
        let now = self.now()
        let end = press.ended(VoicePressSample(location: point(value.location),
                                               startedAt: value.time.timeIntervalSinceReferenceDate,
                                               now: now,
                                               origin: point(value.startLocation)))
        micPressed = false
        guard end == .activate, scenePhaseActive, !inputFocused else { return }
        // The gesture was started inside the control, stayed inside without
        // leaving, and stayed short. Trigger the same entry point as keyboard
        // and VoiceOver activation.
        cancelPress(.cancelledBySystem)
        inputFocused = false
        onTap()
    }

    var body: some View {
        // The 44 pt interaction area is layout-owned outside the editor; the
        // visual disc stays 34 pt. This control must never be expanded over
        // the text field with a negative inset. Physical touch is owned by the
        // high-priority gesture: a SwiftUI Button would still activate after
        // a long press or leave/return, so the native button is exposed only
        // for VoiceOver / Switch Control / hardware-keyboard activation.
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
            .modifier(MicAccessibilityActivation(isVoiceActive: isVoiceActive, action: {
                guard scenePhaseActive else { return }
                cancelPress(.cancelledBySystem)
                inputFocused = false
                onTap()
            }))
            .accessibilityLabel(isVoiceActive
                ? Text(LKey("Switch to text input"), comment: "Mic button exits voice mode")
                : Text(LKey("Voice input"), comment: "Mic button opens voice panel"))
            .highPriorityGesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        guard !inputFocused else { cancelPress(.editorBecameActive); return }
                        let location = point(value.location), origin = point(value.startLocation)
                        if press.contactID == nil {
                            _ = press.began(fromButton: true, location: location, origin: origin, at: value.time.timeIntervalSinceReferenceDate)
                            micPressed = press.isPressing
                        } else {
                            _ = press.changed(VoicePressSample(location: location,
                                                               startedAt: value.time.timeIntervalSinceReferenceDate,
                                                                now: self.now(),
                                                               origin: origin))
                            micPressed = press.isPressing
                        }
                    }
                    .onEnded { value in finishTouch(value) }
            )
            .disabled(!scenePhaseActive)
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

/// A real accessibility element with an explicit activation action. Normal
/// touch is consumed exclusively by MicButton's drag state machine; VoiceOver,
/// Switch Control, Full Keyboard Access and XCTest synthesize a different
/// activation and are routed here. No normal-click Button duplicates a touch.
private struct MicAccessibilityActivation: ViewModifier {
    let isVoiceActive: Bool
    let action: () -> Void

    private var usesDiscreteActivation: Bool {
        UIAccessibility.isVoiceOverRunning || UIAccessibility.isSwitchControlRunning ||
            GCKeyboard.coalesced != nil ||
            ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
    }

    func body(content: Content) -> some View {
        if usesDiscreteActivation {
            Button(action: action) { content }
                .buttonStyle(MicActivationButtonStyle())
        } else {
            content
                .accessibilityElement()
                .accessibilityAddTraits(.isButton)
                .accessibilityAction(.default) {
                    guard ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil else { return }
                    action()
                }
        }
    }
}

private struct MicActivationButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View { configuration.label }
}
