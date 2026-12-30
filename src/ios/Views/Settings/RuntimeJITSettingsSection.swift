import SwiftUI
import Foundation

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
struct LinuxRowAccessory: View {
    let symbol: String
    var busy = false
    @ScaledMetric(relativeTo: .body) private var slot: CGFloat = 24

    init(symbol: String, busy: Bool = false) {
        self.symbol = symbol
        self.busy = busy
    }

    var body: some View {
        ZStack {
            if busy {
                ProgressView().controlSize(.small)
            } else {
                Image(systemName: symbol).font(.body).foregroundStyle(.tint)
            }
        }
        .frame(width: max(24, slot))
        .accessibilityHidden(true)
    }
}

/// A Form's automatic button style selects the whole UIKit cell, including
/// its old square highlight during a resize. Keep feedback on the label.
struct LinuxActionStyle: ButtonStyle {
    static let insets = EdgeInsets(top: 0, leading: 20, bottom: 0, trailing: 20)

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .padding(.vertical, 5)
            .frame(maxWidth: .infinity, minHeight: 44)
            .contentShape(Rectangle())
            .opacity(configuration.isPressed ? 0.45 : 1)
    }
}

/// One coherent sample on entry, mode change, foreground or explicit refresh.
struct RuntimeJITRegionUsageView: View {
    @AppStorage(LinuxAcceleration.modeKey) private var mode: String = LinuxAcceleration.optimized
    @State private var live: RuntimeJITCapability.LiveState?
    @State private var isRefreshing = false

    var body: some View {
        Button {
            Task { await refresh() }
        } label: {
            HStack(spacing: 8) {
                reading(AppLocalized("JIT runtime")) {
                    HStack(spacing: 6) {
                        Circle().fill(statusColor).frame(width: 8, height: 8)
                            .accessibilityHidden(true)
                        Text(status)
                    }
                }
                LinuxRowAccessory(symbol: "arrow.clockwise", busy: isRefreshing)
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
        guard !isRefreshing else { return }
        isRefreshing = true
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
