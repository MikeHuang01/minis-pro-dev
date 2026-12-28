//
//  RuntimeJITSettingsSection.swift
//  Minis - Settings
//
//  [T-runtime-jit-gating] Settings section for Runtime JIT: the status of the
//  existing "ARM64 translator" engine mode, the route it would use, the reason
//  when this device has none, and the one action that changes it.
//
//  [T-rootfs-ui-jit-card] Keep the visible controls compact: a toggle, a short
//  always-visible explanatory / diagnostic footer copy.
//
//  This view is SELF-CONTAINED on purpose. It renders exactly one `Section`, so
//  the host settings page only has to place `RuntimeJITSettingsSection()` once
//  (see the note at the bottom of this file) — it does not need a row, a state
//  property or a probe of its own, and it can be dropped in or removed without
//  touching anything around it.
//
//  It introduces NO new preference. The switch it writes is
//  `agent.linux.acceleration.mode`, the key `ISHKernel.bootWithRootPath:` reads
//  to decide ISH_JIT and to install a JIT region. AOJIT (the AOT images linked
//  into the app, `aojitEnabled`) is a different mechanism with its own page and
//  is not touched from here.
//

import SwiftUI
import Foundation

struct RuntimeJITSettingsSection: View {
    /// The stored engine mode. Writing it here is the same write the Linux
    /// acceleration picker performs, which is why no second key is introduced.
    @AppStorage(LinuxAcceleration.modeKey) private var mode: String = LinuxAcceleration.optimized

    /// Probed device facts; nil until the first probe lands.
    @State private var facts: RuntimeJITCapability.Facts?
    /// [T-jit-probe-once] The stored mode `facts` was gathered for, so a plain
    /// re-appearance can skip the probe while a mode change still re-runs it.
    @State private var lastProbedMode: String?
    @State private var isProbing = true
    /// `JITSetupSheet`'s binding: whether a debugger is attached right now.
    @State private var debuggerAttached: Bool?
    @State private var showSetup = false

    var body: some View {
        Section {
            Toggle(isOn: jitEnabledBinding) {
                Label(AppLocalized("Runtime JIT"),
                      systemImage: CompatSymbol.resolve("bolt.fill"))
            }

        } header: {
            // Kept: the header is what anchors this card when it is dropped
            // into the Tools list after "Linux Acceleration". It names the
            // group; the row label names the switch. Same key on purpose.
            Text(AppLocalized("Runtime JIT"))
                .textCase(nil)
        } footer: {
            VStack(alignment: .leading, spacing: 5) {
                Text(AppLocalized("Runtime JIT gives iSH’s ARM64 translator executable memory so it can translate Linux code as it runs."))
                    .font(.caption2)
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                if let detail = statusDetail {
                    Text(detail)
                        .font(.caption2)
                        .foregroundColor(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                if let facts {
                    let route = resolvedRoute.map { RuntimeJITCapability.title(for: $0) }
                        ?? AppLocalized("Unavailable")
                    let routeLabel = AppLocalized("Route")
                    let signatureLabel = AppLocalized("Signature")
                    let applicationMark = facts.platformApplication ? "✓" : "✗"
                    let sandboxMark = facts.noSandbox ? "✓" : "✗"
                    let diagnostic = routeLabel + ": " + route + " · " + signatureLabel
                        + ": platform-application " + applicationMark + " no-sandbox " + sandboxMark
                    Text(diagnostic)
                        .font(.caption2)
                        .foregroundColor(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                // [T-aojit-independence] One short line, not the long comparison
                // this used to carry: the user asked for a plain explanation of
                // what JIT IS, and the old paragraph explained an internal
                // relationship instead. AOJIT still keeps its own switch, which
                // is the only fact a user needs from here.
                Text(AppLocalized("Runtime JIT is independent of AOJIT; AOJIT keeps its own switch."))
                    .font(.caption2)
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                // The debugger route is the only one Minis cannot confirm
                // ahead of time: whether StikDebug answers the handshake is
                // known at launch, not now. Say so instead of promising that
                // the next launch will definitely be faster.
                if let facts, case .pendingLaunch(.debugger) = RuntimeJITCapability.modeState(facts) {
                    Text(AppLocalized("If the debugger does not answer at launch, Minis keeps this setting but runs on the gadget engine."))
                        .font(.caption2)
                        .foregroundColor(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .compatTask {
            await probe()
        }
        .sheet(isPresented: $showSetup) {
            JITSetupSheet(attached: $debuggerAttached)
        }
    }

    /// Gathers the facts off the main thread: the self-map probe maps 1 MiB,
    /// flips it executable and CALLS into it, and the environment probe lists
    /// system directories. Neither belongs on a view update.
    private func probe() async {
        // [T-jit-probe-once] A same-mode re-entry reuses the capability facts;
        // changing the stored mode still requires a fresh decision. The
        // self-map capability probe itself is memoised by dispatch_once in ObjC.
        if facts != nil, lastProbedMode == mode {
            // The route/self-map probe is memoised for this stored mode.
            isProbing = false
            return
        }
        isProbing = true
        let snapshot = await Task.detached(priority: .userInitiated) { () -> RuntimeJITProbeSnapshot in
            let env = DeviceEnvironmentInfo.shared
            return RuntimeJITProbeSnapshot(
                osMajor: ProcessInfo.processInfo.operatingSystemVersion.majorVersion,
                selfMapAvailable: ISHKernel.jitSelfMapAvailable(),
                regionClaimed: ISHKernel.jitRegionClaimed(),
                debuggerAttached: ISHKernel.jitDebuggerAttached(),
                platformApplication: SigningEntitlements.platformApplication,
                noSandbox: SigningEntitlements.noSandbox,
                isTrollStore: env.isTrollStore,
                isJailbroken: env.isJailbroken)
        }.value
        // StikDebug availability asks UIApplication whether the scheme is
        // registered, so it stays on the main actor.
        let servicer = JITBootstrap.isStikDebugInstalled
        debuggerAttached = snapshot.debuggerAttached
        facts = RuntimeJITCapability.Facts(
            osMajorVersion: snapshot.osMajor,
            isArm64: Self.isArm64,
            debuggerAttached: snapshot.debuggerAttached,
            trapServicerInstalled: servicer,
            selfMapAvailable: snapshot.selfMapAvailable,
            regionClaimed: snapshot.regionClaimed,
            platformApplication: snapshot.platformApplication,
            noSandbox: snapshot.noSandbox,
            isTrollStore: snapshot.isTrollStore,
            isJailbroken: snapshot.isJailbroken,
            mode: mode
        )
        isProbing = false
        lastProbedMode = mode
    }

    private static var isArm64: Bool {
        #if arch(arm64)
        return true
        #else
        return false
        #endif
    }

    /// Re-probe after the mode changes so the status row reflects the new
    /// choice without leaving the page.
    private func refresh() {
        Task { @MainActor in await probe() }
    }

    /// Turning it on writes the mode the kernel boots with, and — exactly like
    /// the existing attach flow — takes a region right away when a debugger is
    /// still attached, because StikDebug lets go a moment after it relaunches
    /// the app.
    private func enable() {
        mode = LinuxAcceleration.jit
        JITBootstrap.claimIfPossible()
        refresh()
    }

    /// Do not let a green switch claim success before the executable-memory
    /// probe proves a route exists. The existing setup sheet remains the path
    /// for unavailable installs; choosing Off is always immediate.
    private var jitEnabledBinding: Binding<Bool> {
        Binding(
            get: { mode == LinuxAcceleration.jit },
            set: { enabled in
                guard enabled else {
                    mode = LinuxAcceleration.optimized
                    refresh()
                    return
                }
                guard let facts,
                      RuntimeJITCapability.resolve(facts).isAvailable else {
                    showSetup = true
                    return
                }
                enable()
            })
    }

    // MARK: - Presentation helpers

    /// The full-width caption explaining the current state, or nil while the
    /// first probe is still running.
    private var statusDetail: String? {
        guard let facts else {
            return isProbing
                ? nil
                : AppLocalized("Checks whether this install can run JIT-compiled code at all, and says why when it cannot.")
        }
        switch RuntimeJITCapability.modeState(facts) {
        case .active:
            return AppLocalized("This process already holds an executable region, so guest code started now runs on the ARM64 translator.")
        case .pendingLaunch:
            return AppLocalized("The mode is stored. Stored regions are claimed at launch, so quit and reopen Minis for it to take effect.")
        case .requestedUnavailable(let block):
            return RuntimeJITCapability.reason(for: block, facts: facts)
        case .off:
            return AppLocalized("Off. Guest code runs on the gadget dispatcher — slower, but it needs no executable memory and no debugger.")
        }
    }

    /// The route this process uses, or would use once the mode is read at
    /// boot. Nil while the mode is off on a device with no route at all.
    private var resolvedRoute: RuntimeJITCapability.Route? {
        guard let facts else { return nil }
        switch RuntimeJITCapability.modeState(facts) {
        case .active(let route), .pendingLaunch(let route):
            return route
        case .requestedUnavailable:
            return nil
        case .off:
            return RuntimeJITCapability.resolve(facts).route
        }
    }

}

/// One coherent sample on entry, mode change, foreground or explicit refresh.
struct RuntimeJITRegionUsageView: View {
    @AppStorage(LinuxAcceleration.modeKey) private var mode: String = LinuxAcceleration.optimized
    @State private var live: RuntimeJITCapability.LiveState?
    @State private var isRefreshing = false

    var body: some View {
        // Let Form supply the row hit area, margins and separator. A 44pt button
        // inside the row pushed the glyph inward and enlarged the row itself.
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
                Image(systemName: "arrow.clockwise")
                    .font(.body).foregroundStyle(.tint)
                    .frame(minWidth: 22)
                    .accessibilityHidden(true)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.automatic)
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
        case .pendingInitialization: return AppLocalized("Awaiting JIT initialization")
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
private struct RuntimeJITProbeSnapshot: Sendable {
    let osMajor: Int
    let selfMapAvailable: Bool
    let regionClaimed: Bool
    let debuggerAttached: Bool
    let platformApplication: Bool
    let noSandbox: Bool
    let isTrollStore: Bool
    let isJailbroken: Bool
}

// MARK: - Where this section is used
//
// Inserted exactly once, in `RootfsManagementView.body` when a rootfs is
// installed. ToolsSettingsView keeps the Linux Acceleration JIT controls
// directly in its own section:
//
//     RuntimeJITSettingsSection()
//
// That single call is the whole integration: the section renders its own
// Section, reads and writes `LinuxAcceleration.modeKey` and probes on appear,
// so the host page needs no state, no probe and no other change. Being
// self-contained is deliberate — several sessions edit settings sources at
// once, and a view that only adds one line cannot collide with them.
