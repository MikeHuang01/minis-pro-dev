import SwiftUI
import Foundation
import UIKit

/// A shortcut to the existing engine preference, not evidence of live execution.
/// The live meter is the only row allowed to report an active translator.
struct RuntimeJITToggle: View {
    @Binding var mode: String
    let facts: RuntimeJITCapability.Facts?
    let openSetup: () -> Void

    var body: some View {
        Toggle(isOn: jitEnabledBinding) {
            Text(AppLocalized("Runtime JIT"))
        }
        .disabled(facts == nil && mode != LinuxAcceleration.jit)
    }

    private var jitEnabledBinding: Binding<Bool> {
        Binding(get: { mode == LinuxAcceleration.jit }, set: { enabled in
            guard enabled else {
                if mode == LinuxAcceleration.jit { mode = LinuxAcceleration.optimized }
                return
            }
            guard let facts, RuntimeJITCapability.resolve(facts).isAvailable else {
                openSetup()
                return
            }
            mode = LinuxAcceleration.jit
            JITBootstrap.claimIfPossible()
        })
    }
}

/// The inset-grouped Form uses a 20pt content margin and a 24pt accessory
/// slot at the default text size. Size the slot, not the individual glyph.
///
/// [T-refresh-feedback] The slot cross-fades between the symbol and the
/// spinner instead of swapping view identity, so starting or finishing a
/// refresh reads as one control changing state rather than a blink.
struct LinuxRowAccessory: View {
    let symbol: String
    var busy = false
    @ScaledMetric(relativeTo: .body) private var slot: CGFloat = 24
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(symbol: String, busy: Bool = false) {
        self.symbol = symbol
        self.busy = busy
    }

    var body: some View {
        ZStack {
            Image(systemName: symbol)
                .font(.body)
                .foregroundStyle(.tint)
                .opacity(busy ? 0 : 1)
            // Only install the spinner while it is actually needed: an idle
            // hidden UIActivityIndicator would keep animating behind opacity 0.
            if busy {
                ProgressView()
                    .controlSize(.small)
                    .transition(.opacity)
            }
        }
        .frame(width: max(24, slot))
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.18), value: busy)
        .accessibilityHidden(true)
    }
}

/// A Form's automatic button style selects the whole UIKit cell, including
/// its old square highlight during a resize. Keep feedback on the label.
///
/// [T-refresh-feedback] The label now owns transient feedback state (the
/// same pattern as `SettingsNavigationButtonStyle`): touch-down dims it
/// immediately and ticks one light impact (only on the down edge, so holding
/// does not buzz repeatedly); release fades back over 0.16 s. Reduce Motion
/// skips the fade but keeps the steady pressed dim and the tick, so a tap is
/// still answered instantly.
struct LinuxActionStyle: ButtonStyle {
    static let insets = EdgeInsets(top: 0, leading: 20, bottom: 0, trailing: 20)
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        LinuxActionLabel(configuration: configuration,
                         reduceMotion: reduceMotion,
                         isEnabled: isEnabled)
    }

    private struct LinuxActionLabel: View {
        let configuration: ButtonStyleConfiguration
        let reduceMotion: Bool
        let isEnabled: Bool
        @State private var wasPressed = false

        var body: some View {
            configuration.label
                .padding(.vertical, 5)
                .frame(maxWidth: .infinity, minHeight: 44)
                .contentShape(Rectangle())
                .opacity(configuration.isPressed ? 0.45 : 1)
                .animation((configuration.isPressed || reduceMotion) ? nil : .easeOut(duration: 0.16),
                           value: configuration.isPressed)
                .onChange(of: configuration.isPressed) { pressed in
                    defer { wasPressed = pressed }
                    guard pressed, !wasPressed, isEnabled else { return }
                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                }
                .onDisappear { wasPressed = false }
        }
    }
}

/// Shared refresh glyph for settings probes and status refresh actions.
/// [T-refresh-feedback] A fixed geometry and one short, eased clockwise turn
/// answer accepted refreshes without a perpetual spinner or scale bounce.
/// Reduce Motion leaves the glyph static; button press feedback remains owned
/// by LinuxActionStyle, and busy controls keep their existing disabled state.
struct LinuxRefreshGlyph: View {
    /// Incremented once per accepted refresh start.
    let token: Int
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ScaledMetric(relativeTo: .body) private var slot: CGFloat = 24
    @State private var angle: Double = 0
    @State private var seenToken: Int?

    var body: some View {
        Image(systemName: "arrow.clockwise")
            .font(.body)
            .foregroundStyle(.tint)
            .rotationEffect(.degrees(reduceMotion ? 0 : angle))
            .animation(reduceMotion ? nil : .easeOut(duration: 0.42), value: seenToken)
            .frame(width: max(24, slot))
            .accessibilityHidden(true)
            .onAppear { seenToken = token }
            .onChange(of: token) { newToken in
                guard newToken != seenToken else { return }
                if !reduceMotion { angle += 360 }
                seenToken = newToken
            }
            .onChange(of: reduceMotion) { reduced in if reduced { angle = 0 } }
    }
}

/// One coherent sample on entry, mode change, foreground or explicit refresh.
struct RuntimeJITRegionUsageView: View {
    @AppStorage(LinuxAcceleration.modeKey) private var mode: String = LinuxAcceleration.optimized
    @State private var live: RuntimeJITCapability.LiveState?
    @State private var isRefreshing = false
    @State private var refreshToken = 0

    var body: some View {
        Button {
            Task { await refresh(userInitiated: true) }
        } label: {
            HStack(spacing: 8) {
                reading(AppLocalized("JIT runtime")) {
                    HStack(spacing: 6) {
                        Circle().fill(statusColor).frame(width: 8, height: 8)
                            .accessibilityHidden(true)
                        Text(status)
                    }
                }
                // [T-refresh-feedback] Keep the glyph in place and answer an
                // accepted manual refresh with the same short turn as AOJIT
                // and device capability probes. Automatic samples stay silent.
                LinuxRefreshGlyph(token: refreshToken)
            }
        }
        .buttonStyle(LinuxActionStyle())
        .listRowInsets(LinuxActionStyle.insets)
        .disabled(isRefreshing)
        .accessibilityLabel(Text(AppLocalized("Refresh JIT status")))
        .accessibilityValue(Text(status))
        .task(id: mode) { await refresh() }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.willEnterForegroundNotification)) { _ in
            Task { await refresh() }
        }

        if case .active(let usage) = live {
            VStack(alignment: .leading, spacing: 5) {
                if usage.isFull {
                    reading(AppLocalized("Code Region")) {
                        Text(String(format: AppLocalized("%d MB capacity · allocation failed"), usage.capacityMB))
                    }
                    Text(AppLocalized("A code block fell back to the gadget engine. Exact usage is unavailable until restart."))
                        .font(.footnote).foregroundColor(.secondary)
                } else {
                    let fraction = min(max(usage.usedMB / Double(usage.capacityMB), 0), 1)
                    reading(AppLocalized("Code Region")) {
                        Text(String(format: AppLocalized("%.1f / %d MB · %.0f%%"), usage.usedMB, usage.capacityMB, fraction * 100))
                            .monospacedDigit()
                    }
                    ProgressView(value: fraction).accessibilityHidden(true)
                }
            }
        } else if live == .pendingInitialization {
            Text(AppLocalized("Linux has not reported its first translation yet. Refresh only checks the status."))
                .font(.footnote).foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        } else if live == .gadgets || live == .aotOnly {
            reading(AppLocalized("Code Region")) {
                Text(AppLocalized("Not allocated"))
            }
        }
    }

    // Measure the unwrapped pair before accepting the horizontal layout. Longer
    // translations and Dynamic Type can then use the full width on two lines.
    private func reading<Value: View>(_ title: String, @ViewBuilder value: () -> Value) -> some View {
        let label = Text(title).font(.body).foregroundColor(.primary)
        let detail = value().font(.subheadline).foregroundColor(.secondary)
        return ViewThatFits(in: .horizontal) {
            HStack(spacing: 0) {
                label.fixedSize(horizontal: true, vertical: false)
                Spacer(minLength: 12)
                detail.fixedSize(horizontal: true, vertical: false)
            }
            VStack(alignment: .leading, spacing: 4) {
                label
                detail
            }
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var status: String {
        switch live {
        case .active(let usage): return usage.isFull ? AppLocalized("JIT · partial fallback") : AppLocalized("Enabled")
        case .gadgets: return AppLocalized("Off · gadget engine")
        case .aotOnly: return AppLocalized("Off · AOT only")
        case .waiting: return AppLocalized("Waiting for Linux")
        case .pendingInitialization: return AppLocalized("Awaiting first translation")
        case .unknown: return AppLocalized("Status unavailable")
        case nil: return AppLocalized("Checking…")
        }
    }

    private var statusColor: Color {
        switch live {
        case .active(let usage): return usage.isFull ? .orange : .green
        case .gadgets, .aotOnly: return mode == LinuxAcceleration.jit ? .orange : .secondary
        default: return .secondary
        }
    }

    @MainActor private func refresh() async {
        await refresh(userInitiated: false)
    }

    /// - Parameter userInitiated: `true` only for a tap on the row. The
    ///   glyph's turn is reserved for that explicit request; the automatic
    ///   sample on appearance, mode change or foregrounding stays silent so
    ///   the row does not animate by itself when the page opens.
    @MainActor private func refresh(userInitiated: Bool) async {
        guard !isRefreshing else { return }
        isRefreshing = true
        if userInitiated { refreshToken &+= 1 }
        defer { isRefreshing = false }
        live = await Task.detached(priority: .utility) {
            guard ISHKernel.shared.isBooted else { return RuntimeJITCapability.LiveState.waiting }
            return RuntimeJITCapability.LiveState.read(ISHKernel.jitRuntimeStatusReport(), booted: true)
        }.value
    }
}

/// What one probe pass collects, gathered off the main thread.
///
/// File scope, not nested in the view: a nested type inside a `@MainActor` view
/// would be built from the detached task, and the isolation story is clearer
/// (and cannot silently become main-actor-only) when the snapshot is a plain
/// top-level `Sendable` value.
struct RuntimeJITProbeSnapshot: Sendable {
    let osMajor: Int
    let selfMapAvailable: Bool
    let regionClaimed: Bool
    let debuggerAttached: Bool
    let platformApplication: Bool
    let noSandbox: Bool
    let isTrollStore: Bool
    let isJailbroken: Bool
}
