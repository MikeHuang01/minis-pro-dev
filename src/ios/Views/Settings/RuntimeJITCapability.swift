//
//  RuntimeJITCapability.swift
//  Minis - Settings
//
//  [T-runtime-jit-gating] Runtime JIT (the ARM64 translator instead of the
//  gadget dispatcher) is an EXISTING engine feature: ISHKernel reads
//  `agent.linux.acceleration.mode` at boot, and only when it is "jit" does it
//  set ISH_JIT=1 and try to install an executable region.
//
//  What did not exist is a HONEST ANSWER to "can this install do that at all,
//  and if not, why" — the old status row said "Debugger Attached" or
//  "Not Attached" and nothing else, so a device that can never grant
//  executable memory looked like one that merely had not attached StikDebug
//  yet. This type is that answer: a pure function from device facts to a route
//  (or a blocker with a reason). It does NOT introduce a second switch — it
//  reads and (through the Settings section) writes the one key the kernel
//  already uses.
//
//  Independence from AOJIT: nothing here touches `aojitEnabled` or
//  `jit_control`. AOJIT runs the AOT images linked into the app; runtime JIT
//  hands libish executable memory for blocks it compiles at run time. They are
//  separate switches over separate mechanisms and the test asserts this file
//  never mentions AOJIT.
//
//  Safety rule, stated once: a `platform-application` signature alone NEVER
//  makes JIT available. It is not used in `resolve` at all. Availability comes
//  only from a probe that actually obtained executable memory and ran code in
//  it (self-map self-test) or from a debugger that answered the trap protocol,
//  which are the same two conditions ISHKernel's installer checks.
//

import Foundation

/// [T-runtime-jit-gating] Whether this process can run JIT-compiled guest code,
/// by which route, and — when it cannot — what exactly is missing.
struct RuntimeJITCapability: Equatable {
    /// Bounds shared by the Settings stepper and the kernel clamp. The kernel
    /// (ObjC) keeps matching literals because it cannot import this Swift type.
    static let minRegionMB = 16
    static let maxRegionMB = 256
    static let defaultRegionMB = 192
    static let regionStepMB = 16

    /// The live code-region numbers libish prints in `/proc/ish/jit` and
    /// `ISHKernel.jitRuntimeStatusReport()`. Used to show the real mapped
    /// capacity and used/full state, never the configured preference alone.
    struct RegionUsage: Equatable, Sendable {
        let usedMB: Double
        let capacityMB: Int
        let isFull: Bool

        /// Parse the first `code region: 2.7 of 64 MB used` line (optionally
        /// followed by the full marker). Returns nil for off / AOT-only mode.
        static func parse(_ report: String) -> RegionUsage? {
            for line in report.components(separatedBy: .newlines) {
                let prefix = "code region: "
                guard line.hasPrefix(prefix) else { continue }
                let body = String(line.dropFirst(prefix.count))
                let parts = body.components(separatedBy: " ").filter { !$0.isEmpty }
                guard parts.count >= 4, parts[1] == "of", parts[3] == "MB",
                      let used = Double(parts[0]), let capacity = Int(parts[2]), capacity > 0 else {
                    continue
                }
                return RegionUsage(usedMB: used, capacityMB: capacity,
                                   isFull: body.contains("(full:"))
            }
            return nil
        }
    }

    /// A selection or a successful capability probe is never proof of execution.
    enum LiveState: Equatable, Sendable {
        case waiting, pendingInitialization, gadgets, aotOnly, unknown
        case active(RegionUsage)

        static func read(_ report: String, booted: Bool) -> Self {
            guard booted else { return .waiting }
            let first = report.prefix(while: { !$0.isNewline })
            switch String(first) {
            case "mode: pending initialization": return .pendingInitialization
            case "mode: off (gadgets only)": return .gadgets
            case "mode: AOT images only (no executable memory)": return .aotOnly
            case "mode: JIT", "mode: JIT, position-independent":
                guard let value = RegionUsage.parse(report), value.capacityMB > 0,
                      value.usedMB.isFinite, value.usedMB >= 0,
                      value.usedMB <= Double(value.capacityMB) else { return .unknown }
                return .active(value)
            default: return .unknown
            }
        }
    }

    /// How executable memory is obtained. Mirrors the two branches of
    /// `ISHKernel.installJITRegionIfEnabled`.
    enum Route: Equatable {
        /// Before iOS 26 the process may map its own RX alias (TrollStore /
        /// jailbreak, or a debugged build): libish maps its own region and no
        /// trap is ever issued.
        case selfMap
        /// An attached debugger answered the trap protocol and handed over a
        /// prepared RX/RW pair (StikDebug).
        case debugger
    }

    /// Why executable memory is not obtainable in this process.
    enum Block: Equatable {
        /// CS_DEBUGGED is set but nothing runs the trap-servicing script.
        /// ISHKernel refuses to trap in this state on purpose: a brk to a
        /// debugger that does not answer it freezes the app for good.
        case debuggerWithoutTrapServicer
        /// iOS 26+ (TXM) grants executable memory only to a debugged process or
        /// a platform binary installed by TrollStore/a jailbreak, and this
        /// process has neither.
        case needsDebugger
        /// The self-map probe failed on a system that does not enforce TXM, so
        /// the signature path did not actually produce runnable pages.
        case selfMapProbeFailed
        /// Not arm64, or libish was linked without `-Djit=true`.
        case unsupportedBuild
    }

    /// Everything the decision depends on, gathered from probes that already
    /// exist. Kept as plain data so the decision itself is testable.
    struct Facts: Equatable {
        /// `ProcessInfo.operatingSystemVersion.majorVersion`.
        var osMajorVersion: Int = 14
        /// libish ships the ARM64 translator only for arm64.
        var isArm64: Bool = true
        /// `ISHKernel.jitDebuggerAttached()` — csops CS_DEBUGGED, no code run.
        var debuggerAttached: Bool = false
        /// A debugger that will run the trap script is installed (StikDebug).
        /// ISHKernel is told this through `setJITTrapServicerExpected:`; without
        /// it the installer refuses before issuing a single `brk`.
        var trapServicerInstalled: Bool = false
        /// `ISHKernel.jitSelfMapAvailable()` — a real 1 MiB map, `mprotect(RX)`,
        /// protection re-read and a two-instruction self-test executed.
        var selfMapAvailable: Bool = false
        /// `ISHKernel.jitRegionClaimed()` — a region was installed in THIS
        /// process. False right after the user enables JIT, because the kernel
        /// only reads the mode at boot.
        var regionClaimed: Bool = false
        /// `SigningEntitlements.platformApplication` — diagnostic only. Never a
        /// reason to allow JIT (see the file header).
        var platformApplication: Bool = false
        /// `SigningEntitlements.noSandbox` — diagnostic only.
        var noSandbox: Bool = false
        /// `DeviceEnvironmentInfo.isTrollStore` — diagnostic only.
        var isTrollStore: Bool = false
        /// `DeviceEnvironmentInfo.isJailbroken` — diagnostic only.
        var isJailbroken: Bool = false
        /// `agent.linux.acceleration.mode` as stored right now.
        var mode: String = LinuxAcceleration.optimized

        /// iOS 26+ enforces TXM: W^X is not waived for a non-debugged process,
        /// however it was signed. Same predicate as `ish_os_enforces_txm()`.
        var enforcesTXM: Bool { osMajorVersion >= 26 }

        /// The mode the user chose means "run JIT".
        var requestsJIT: Bool { mode == LinuxAcceleration.jit }
    }

    /// Resolved route, nil when there is none.
    let route: Route?
    /// Resolved blocker, nil when a route exists.
    let block: Block?

    var isAvailable: Bool { route != nil }

    /// The decision.
    ///
    /// Order matters and follows `ISHKernel.installJITRegionIfEnabled` exactly:
    /// self-mapping is tried before the debugger path, a debugger without a
    /// trap servicer is a refusal (not a fallback to self-mapping — on iOS 26+
    /// there is nothing to fall back to), and TXM is what makes an attached
    /// debugger mandatory.
    static func resolve(_ facts: Facts) -> RuntimeJITCapability {
        // R0 — the translator only exists for arm64 libish builds.
        guard facts.isArm64 else {
            return RuntimeJITCapability(route: nil, block: .unsupportedBuild)
        }
        // R1 — self-mapped region (pre-TXM systems only).
        if !facts.enforcesTXM, facts.selfMapAvailable {
            return RuntimeJITCapability(route: .selfMap, block: nil)
        }
        // R2 — debugger-serviced region.
        if facts.debuggerAttached, facts.trapServicerInstalled {
            return RuntimeJITCapability(route: .debugger, block: nil)
        }
        // R3 — attached, but nothing would answer the trap.
        if facts.debuggerAttached {
            return RuntimeJITCapability(route: nil, block: .debuggerWithoutTrapServicer)
        }
        // R4 — TXM: only a debugger can grant executable memory.
        if facts.enforcesTXM {
            return RuntimeJITCapability(route: nil, block: .needsDebugger)
        }
        // R5 — pre-TXM and the self-map probe still failed.
        return RuntimeJITCapability(route: nil, block: .selfMapProbeFailed)
    }

    // MARK: - Presentation

    /// One line: is runtime JIT in effect for this process, chosen but not yet
    /// in effect, or off.
    enum ModeState: Equatable {
        /// Chosen and installed in this process.
        case active(Route)
        /// Chosen, a route exists, but the kernel has not booted with it yet:
        /// the mode is read once at boot, so this needs a relaunch.
        case pendingLaunch(Route)
        /// Chosen, but this process cannot obtain executable memory.
        case requestedUnavailable(Block)
        /// Not chosen; the gadget engine runs guest code.
        case off
    }

    static func modeState(_ facts: Facts) -> ModeState {
        let capability = resolve(facts)
        guard facts.requestsJIT else { return .off }
        guard let route = capability.route else {
            return .requestedUnavailable(capability.block ?? .selfMapProbeFailed)
        }
        return facts.regionClaimed ? .active(route) : .pendingLaunch(route)
    }

    static func title(for mode: ModeState) -> String {
        switch mode {
        case .active:
            return AppLocalized("On — the ARM64 translator runs guest code")
        case .pendingLaunch:
            return AppLocalized("On after the next launch")
        case .requestedUnavailable:
            return AppLocalized("Chosen, but unavailable on this device")
        case .off:
            return AppLocalized("Off — the gadget engine runs guest code")
        }
    }

    /// [T-rootfs-ui-jit-card] The one- or two-word badge for the compact title
    /// row. Deliberately NOT a sentence: `title(for:)` above is rendered as its
    /// own full-width, left-aligned line, because a trailing column on a phone
    /// is far too narrow for one and wrapped it into a stack of short lines.
    static func badge(for mode: ModeState) -> String {
        switch mode {
        case .active:
            return AppLocalized("On")
        case .pendingLaunch:
            return AppLocalized("Next launch")
        case .requestedUnavailable:
            return AppLocalized("Unavailable")
        case .off:
            return AppLocalized("Off")
        }
    }

    static func title(for route: Route) -> String {
        switch route {
        case .selfMap: return AppLocalized("Self-mapped executable memory")
        case .debugger: return AppLocalized("Debugger-attached executable memory")
        }
    }

    /// Why there is no route, in words that point at the next action.
    ///
    /// `facts` is consulted ONLY to word the explanation (install kind, TXM
    /// generation) — never to change the outcome, which `resolve` already
    /// decided without ever looking at the signature.
    static func reason(for block: Block, facts: Facts) -> String {
        switch block {
        case .unsupportedBuild:
            return AppLocalized("This build has no ARM64 translator to run. Runtime JIT needs an arm64 build built with -Djit=true.")
        case .debuggerWithoutTrapServicer:
            return AppLocalized("A debugger is attached but nothing answers the JIT traps it sends, so Minis will not issue one — an unanswered trap freezes the app. Install StikDebug, attach it, then relaunch.")
        case .needsDebugger:
            return String(format: AppLocalized("iOS %@ grants executable memory only to an attached debugger or to a platform binary. Attach StikDebug (or use TrollStore's “Open with JIT”), then relaunch."),
                          "\(facts.osMajorVersion)")
        case .selfMapProbeFailed:
            if facts.isTrollStore || facts.isJailbroken || (facts.platformApplication && facts.noSandbox) {
                return AppLocalized("This install is platform-signed, but the executable-memory test still failed, so the system did not actually allow it. Relaunch the app; if it keeps failing, this iOS build has no usable JIT route here.")
            }
            return AppLocalized("This install was not signed for executable memory (no TrollStore or jailbreak signature), and the app cannot grant it to itself. Install the TrollStore TIPA, or attach StikDebug.")
        }
    }
}
