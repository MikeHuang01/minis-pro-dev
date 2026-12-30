#!/usr/bin/env swift
// [T-runtime-jit-gating] Runtime JIT must be reachable and honest, without
// becoming a SECOND switch that disagrees with the engine.
//
// The engine side already exists, so this test pins three things instead of
// two booleans:
//
//   [1] the rules — which device facts yield which route, including the two
//       refusals that protect the process (a debugger that answers no trap, and
//       iOS 26+'s TXM), and the rule that a platform-application signature
//       alone never grants JIT;
//   [2] the wiring — the Settings section writes the SAME key the kernel reads
//       at boot, and nothing anywhere gains an `aojitEnabled` write, so runtime
//       JIT stays independent of AOJIT; the Rootfs page remains the sole host
//       of the full section, while Tools keeps its acceleration picker and a
//       compact read-only region meter bound to that same key (no second copy
//       of the switch or gating state);
//   [3] the build facts behind the reasons — the TrollStore entitlements do
//       carry dynamic-codesigning, while the iOS 15+ TIPA signature strips it,
//       which is exactly why "iOS 26+ needs a debugger" is a true statement and
//       "platform binary, therefore JIT" is not.
//
// Run: swift RuntimeJITCapabilityTests.swift
import Foundation

let root = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
let repo = root.deletingLastPathComponent().deletingLastPathComponent()
func source(_ path: String) -> String {
    (try? String(contentsOf: root.appendingPathComponent(path), encoding: .utf8)) ?? ""
}
func repoSource(_ path: String) -> String {
    (try? String(contentsOf: repo.appendingPathComponent(path), encoding: .utf8)) ?? ""
}
/// Index of `needle` in `haystack`, or the end — a missing anchor must fail the
/// assertion it feeds, never crash the run.
func idx(_ haystack: String, _ needle: String) -> String.Index {
    haystack.range(of: needle)?.lowerBound ?? haystack.endIndex
}
var failures = 0
func check(_ label: String, _ value: Bool) {
    print(value ? "PASS \(label)" : "FAIL \(label)")
    if !value { failures += 1 }
}
func between(_ text: String, _ start: String, _ end: String) -> String {
    guard let s = text.range(of: start), let e = text.range(of: end, range: s.upperBound..<text.endIndex) else {
        return ""
    }
    return String(text[s.upperBound..<e.lowerBound])
}
/// Strips `//` comment lines so "this file says nothing about AOJIT" means
/// exactly that in CODE — the header comments deliberately name AOJIT and
/// jit_control to explain why they are unrelated.
func code(_ text: String) -> String {
    text.split(separator: "\n", omittingEmptySubsequences: false)
        .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }
        .joined(separator: "\n")
}

// MARK: - [1] Rules (mirrored from RuntimeJITCapability.resolve)

struct Facts {
    var osMajorVersion = 14
    var isArm64 = true
    var debuggerAttached = false
    var trapServicerInstalled = false
    var selfMapAvailable = false
    var regionClaimed = false
    var platformApplication = false
    var noSandbox = false
    var isTrollStore = false
    var isJailbroken = false
    var mode = "optimized"

    var enforcesTXM: Bool { osMajorVersion >= 26 }
    var requestsJIT: Bool { mode == "jit" }
}

enum Route: String { case selfMap, debugger }

/// Same order as the production resolver: arm64, self-map, debugger, and then
/// the refusals.
func resolve(_ f: Facts) -> (route: Route?, block: String?) {
    guard f.isArm64 else { return (nil, "unsupportedBuild") }
    if !f.enforcesTXM, f.selfMapAvailable { return (.selfMap, nil) }
    if f.debuggerAttached, f.trapServicerInstalled { return (.debugger, nil) }
    if f.debuggerAttached { return (nil, "debuggerWithoutTrapServicer") }
    if f.enforcesTXM { return (nil, "needsDebugger") }
    return (nil, "selfMapProbeFailed")
}

func resolveModeState(_ f: Facts) -> (String, String?) {
    let r = resolve(f)
    guard f.requestsJIT else { return ("off", nil) }
    guard r.route != nil else { return ("requestedUnavailable", r.block) }
    return f.regionClaimed ? ("active", nil) : ("pendingLaunch", nil)
}

// A pre-TXM TrollStore/self-mapped install needs nothing else.
check("iOS 15 self-mapped region → route", resolve(Facts(osMajorVersion: 15, selfMapAvailable: true)).route == .selfMap)
check("iOS 15 self-map route reports no blocker", resolve(Facts(osMajorVersion: 15, selfMapAvailable: true)).block == nil)
check("iOS 18 self-mapped region → route", resolve(Facts(osMajorVersion: 18, selfMapAvailable: true)).route == .selfMap)

// iOS 26+ : a debugger is the only route, and only if something answers it.
check("iOS 26 debugger + StikDebug → route",
      resolve(Facts(osMajorVersion: 26, debuggerAttached: true, trapServicerInstalled: true)).route == .debugger)
check("iOS 26 debugger without a trap servicer is refused, not attempted",
      resolve(Facts(osMajorVersion: 26, debuggerAttached: true)).block == "debuggerWithoutTrapServicer")
check("iOS 26 with nothing attached → needsDebugger",
      resolve(Facts(osMajorVersion: 26)).block == "needsDebugger")
check("iOS 26 ignores a self-map claim — TXM is authoritative",
      resolve(Facts(osMajorVersion: 26, selfMapAvailable: true)).block == "needsDebugger")

// Pre-TXM, probe failed: no route, and no debugger fallback by assumption.
check("iOS 15 self-map probe failure blocks", resolve(Facts(osMajorVersion: 15)).block == "selfMapProbeFailed")

// THE safety rule: the signature is a diagnostic, never a permission.
var signatureOnly = Facts(osMajorVersion: 15)
signatureOnly.platformApplication = true
signatureOnly.noSandbox = true
signatureOnly.isTrollStore = true
check("platform-application + no-sandbox alone never grants JIT", resolve(signatureOnly).route == nil)
var signatureOnly26 = signatureOnly
signatureOnly26.osMajorVersion = 26
check("platform-application alone never grants JIT on iOS 26 either",
      resolve(signatureOnly26).route == nil && resolve(signatureOnly26).block == "needsDebugger")

// Debugger-without-servicer outranks the TXM message: the user's next action
// (install StikDebug) differs, and the kernel refuses before issuing a trap.
check("debugger-without-servicer is reported before the generic TXM reason",
      resolve(Facts(osMajorVersion: 27, debuggerAttached: true)).block == "debuggerWithoutTrapServicer")

// Non-arm64 builds have no translator at all.
check("non-arm64 build is unsupported", resolve(Facts(osMajorVersion: 15, isArm64: false, selfMapAvailable: true)).block == "unsupportedBuild")

// Mode state: chosen vs in effect vs off (the kernel only reads the mode at boot).
check("mode off", resolveModeState(Facts(mode: "optimized")).0 == "off")
check("mode jit + route + claimed → active", resolveModeState(Facts(osMajorVersion: 15, selfMapAvailable: true, regionClaimed: true, mode: "jit")).0 == "active")
check("mode jit + route + not yet booted → pending launch",
      resolveModeState(Facts(osMajorVersion: 15, selfMapAvailable: true, mode: "jit")).0 == "pendingLaunch")
check("mode jit + no route → requested but unavailable",
      resolveModeState(Facts(osMajorVersion: 26, mode: "jit")).0 == "requestedUnavailable")

// MARK: - [2] Wiring: one switch, and it is not AOJIT's

let kernel = source("iSH/ISHKernel.m")
let section = source("Views/Settings/RuntimeJITSettingsSection.swift")
let capability = source("Views/Settings/RuntimeJITCapability.swift")
let settingsTools = source("Views/Settings/ToolsSettingsView.swift")
let rootfsPage = source("Views/Rootfs/RootfsManagementView.swift")
let entitlements = source("Minis-TrollStore.entitlements")
let workflow = repoSource(".github/workflows/r18-build.yml")
let project = source("Minis.xcodeproj/project.pbxproj")

check("kernel boots the engine from the existing acceleration mode key",
      kernel.contains("stringForKey:@\"agent.linux.acceleration.mode\"")
      && kernel.contains("setenv(\"ISH_JIT\", jitPref ? \"1\" : \"0\", 1)"))
check("installer prefers self-mapping, then the debugger",
      idx(kernel, "ish_os_enforces_txm() && [self jitSelfMapAvailable]")
      < idx(kernel, "ish_ios_install_jit_region((size_t)mb << 20, &reason)")
      && kernel.contains("ish_os_enforces_txm() && [self jitSelfMapAvailable]"))
check("installer refuses to trap without CS_DEBUGGED",
      kernel.contains("if (!ish_cs_debugged()) {")
      && kernel.contains("no debugger attached (CS_DEBUGGED clear)"))
check("installer refuses to trap without a servicer",
      kernel.contains("if (!atomic_load(&g_jit_trap_servicer_expected)) {")
      && kernel.contains("nothing will answer JIT traps"))
check("the section writes the same key the kernel reads",
      section.contains("@AppStorage(LinuxAcceleration.modeKey) private var mode")
      && section.contains("mode = LinuxAcceleration.jit")
      && section.contains("mode = LinuxAcceleration.optimized"))
check("the capability model does not duplicate the key literal",
      !capability.contains("\"agent.linux.acceleration.mode\"")
      && capability.contains("LinuxAcceleration.jit"))
check("runtime JIT never writes the AOJIT key",
      !code(section).contains("aojitEnabled") && !code(capability).contains("aojitEnabled"))
check("runtime JIT does not drive AOJIT's jit_control",
      !code(section).contains("jit_control") && !code(capability).contains("jit_control"))
check("the old acceleration page keeps its own switch reachable",
      settingsTools.contains("modeChoice(AppLocalized(\"JIT Kernel\"), LinuxAcceleration.jit, selection: $accelMode)"))
check("the resolver never consults the signature",
      !between(capability, "static func resolve(_ facts: Facts)", "// MARK: - Presentation")
        .contains("platformApplication"))
check("the reason text is where the signature is mentioned",
      capability.contains("if facts.isTrollStore || facts.isJailbroken || (facts.platformApplication && facts.noSandbox)"))
// Runtime JIT moved from RootFS into the existing Linux Acceleration section.
// The switch is a shortcut, never a second source of truth or a second sheet.
let regionMeter = between(section, "struct RuntimeJITRegionUsageView: View {", "struct RuntimeJITProbeSnapshot")
let regionMeterCode = code(regionMeter)
let runtimeControl = between(section, "struct RuntimeJITToggle: View {", "struct LinuxActionStyle: ButtonStyle {")
check("only Tools owns the runtime controls; AOJIT remains under RootFS",
      rootfsPage.contains("AOJITSettingsSection()") && !rootfsPage.contains("RuntimeJIT")
      && !rootfsPage.contains("LinuxAcceleration") && !rootfsPage.contains("agent.linux.acceleration.mode")
      && settingsTools.components(separatedBy: "RuntimeJITToggle(mode: $accelMode, facts: jitFacts)").count == 2
      && settingsTools.components(separatedBy: "RuntimeJITRegionUsageView()").count == 2
      && settingsTools.contains("Runtime JIT is independent of AOJIT")
      && settingsTools.contains("Text(AppLocalized(\"Next launch\"))"))
check("all engine preference controls use one stored mode with no extra writes from the meter",
      settingsTools.components(separatedBy: "\"agent.linux.acceleration.mode\"").count == 2
      && settingsTools.contains("@AppStorage(LinuxAcceleration.modeKey) private var accelMode: String = LinuxAcceleration.optimized")
      && settingsTools.components(separatedBy: "selection: $accelMode)").count == 4
      && runtimeControl.contains("@Binding var mode: String")
      && runtimeControl.contains("Toggle(isOn: jitEnabledBinding)")
      && runtimeControl.contains("get: { mode == LinuxAcceleration.jit }")
      && runtimeControl.contains("if mode == LinuxAcceleration.jit { mode = LinuxAcceleration.optimized }")
      && regionMeterCode.contains("@AppStorage(LinuxAcceleration.modeKey) private var mode: String = LinuxAcceleration.optimized")
      && !regionMeterCode.contains("Toggle(") && !regionMeterCode.contains("mode = ")
      && !section.contains("\"agent.linux.acceleration.mode\""))
check("unavailable JIT uses the existing setup flow; a signature alone never promises translation",
      runtimeControl.contains("RuntimeJITCapability.resolve(facts).isAvailable")
      && runtimeControl.contains("openSetup()") && runtimeControl.contains("JITBootstrap.claimIfPossible()")
      && settingsTools.contains("JITSetupSheet(attached: $jitDebugger)")
      && settingsTools.contains("RuntimeJITCapability.reason(for: block, facts: facts)")
      && settingsTools.contains("If the debugger does not answer at launch")
      && !section.contains("This process already holds an executable region")
      && !regionMeterCode.contains("regionClaimed"))
check("only one capability sample feeds runtime preference and device details",
      settingsTools.contains("jitFacts = RuntimeJITCapability.Facts(")
      && settingsTools.contains("platformApplication: SigningEntitlements.platformApplication")
      && settingsTools.contains("noSandbox: SigningEntitlements.noSandbox")
      && !runtimeControl.contains("Task.detached") && !section.contains("JITSetupSheet("))
check("both files are registered in the Xcode project",
      project.components(separatedBy: "RuntimeJITCapability.swift").count - 1 == 6
      && project.components(separatedBy: "RuntimeJITSettingsSection.swift").count - 1 == 6)

let catalogData = try? Data(contentsOf: root.appendingPathComponent("Localizable.xcstrings"))
let catalog = (try? JSONSerialization.jsonObject(with: catalogData ?? Data())) as? [String: Any] ?? [:]
func localized(_ key: String, _ language: String) -> String? {
    guard let strings = catalog["strings"] as? [String: Any],
          let entry = strings[key] as? [String: Any],
          let localizations = entry["localizations"] as? [String: Any],
          let row = localizations[language] as? [String: Any],
          let unit = row["stringUnit"] as? [String: String],
          unit["state"] == "translated" else { return nil }
    return unit["value"]
}
check("the card's visible title is the full name in every shipped language",
      localized("Runtime JIT", "en") == "Runtime JIT"
      && localized("Runtime JIT", "zh-Hans") == "运行时 JIT"
      && localized("Runtime JIT", "zh-Hant") == "執行階段 JIT")
// The two Chinese titles must still be real translations, not the English
// string pasted over: the switch row is the only place a user reads the name.
check("the Chinese titles are translated, not copied from English",
      !(localized("Runtime JIT", "zh-Hans") ?? "").contains("Runtime")
      && !(localized("Runtime JIT", "zh-Hant") ?? "").contains("Runtime"))
check("single localized switch label, no extra header and no repeated probe",
      section.components(separatedBy: "AppLocalized(\"Runtime JIT\")").count == 2
      && !section.contains("AppLocalized(\"JIT\")") && !section.contains("LKey(\"JIT\")")
      && !section.contains("Text(statusSummary)"))

// MARK: - [3] Build facts behind the reasons
check("TrollStore entitlements carry the executable-memory keys",
      entitlements.contains("<key>dynamic-codesigning</key>")
      && entitlements.contains("<key>get-task-allow</key>")
      && entitlements.contains("<key>platform-application</key>"))
check("the iOS 15+ signature strips dynamic-codesigning / allow-jit",
      workflow.contains("for k in com.apple.security.cs.allow-jit com.apple.security.cs.allow-unsigned-executable-memory dynamic-codesigning; do")
      && workflow.contains("for banned in dynamic-codesigning com.apple.private.cs.debugger com.apple.private.skip-library-validation; do"))
check("the TIPA path is pinned to the proven r2 entitlement set",
      workflow.contains("entitlements match the proven r2 release set exactly"))
check("iOS 26+ TXM threshold in the capability model matches the kernel's",
      capability.contains("var enforcesTXM: Bool { osMajorVersion >= 26 }")
      && kernel.contains("majorVersion >= 26"))

// MARK: - [4] [T-jit-region-size] the code region honours agent.jit.regionMB
//
// Sixth device feedback: the "Code Region" stepper wrote `agent.jit.regionMB`
// but the self-map route (TrollStore below iOS 26) never read it — libish
// mapped a fixed 120 MB and /proc/ish/jit reported 120 whatever the user
// chose. These assertions pin the fix on both sides of the boundary. (The
// retired footer sentence is not reproduced here on purpose: this file is
// itself read as source text by the checks below.)
let jitC = repoSource("deps/ish/asbestos/guest-arm64/jit.c")
let jitH = repoSource("deps/ish/asbestos/guest-arm64/jit.h")
let jitAOT = repoSource("deps/ish/tools/jit_aot/gen.py")

check("jit.c maps the self-mapped region at the configured capacity, not the fixed REGION_SIZE",
      jitC.contains("map_dual(region_capacity)")
      && jitC.contains("map_jit(region_capacity)"))
check("jit.c exposes a size setter (declared in jit.h) for the self-map route",
      jitC.contains("void ish_jit_set_region_size(size_t bytes)")
      && jitH.contains("void ish_jit_set_region_size(size_t bytes)"))
check("the setter refuses sizes outside the safe [1 MiB, REGION_SIZE] band",
      jitC.contains("bytes < (1u << 20) || bytes > REGION_SIZE"))
check("/proc/ish/jit reports the real region_capacity, not the compile-time REGION_SIZE",
      jitC.contains("(region_full ? region_capacity : (size_t) region_used) / 1048576.0")
      && jitC.contains("(unsigned) (region_capacity >> 20)"))
check("the hard region ceiling is 256 MiB and the dispatch range test covers it",
      jitC.contains("#define REGION_SIZE (256u << 20)")
      && jitC.contains("_Static_assert(REGION_SIZE <= (256u << 20)")
      && jitC.contains("put(e, 0xD35CFD4Au);")
      && jitC.contains("lsr x10, x10, #28"))
check("shared-stub branches beyond b range get a same-reservation x11 trampoline",
      jitC.contains("extra_words = 4 * nfar + pad_words")
      && jitC.contains("put(e, 0x5800004Bu);")
      && jitC.contains("put(e, 0xD61F0160u);")
      && jitC.contains("REL_EXIT_FAR")
      && jitC.contains("far_exit")
      && jitC.contains("far_stub")
      && jitC.contains("#define JIT_CODE_VERSION 11"))
check("the AOT exporter keeps 4-word far trampolines and targets the image's own stub",
      jitAOT.contains("kind == 'far_exit'")
      && jitAOT.contains("kind == 'far_stub'")
      && jitAOT.contains("adrp x11, {sp[1]}@PAGE")
      && jitAOT.contains("add x11, x11, {sp[1]}@PAGEOFF")
      && jitAOT.contains("br x11")
      && jitAOT.contains("i += 4"))
check("AOT static direct links beyond b range fall back to unlinked slots",
      jitAOT.contains("def link_fits(site_off, dest_off)")
      && jitAOT.contains("slot not in far_links")
      && jitAOT.contains("seg['_far_links'] = far"))
check("a region allocation reserves code and trampolines together and cannot overflow",
      jitC.contains("pthread_mutex_lock(&region_lock);")
      && jitC.contains("off > region_capacity - code_rounded - extra_bytes")
      && jitC.contains("extra_bytes > region_capacity - code_rounded"))
check("the kernel clamps agent.jit.regionMB to 16...256, default 192, before either route",
      kernel.contains("if (mb < 16 || mb > 256) mb = 192;")
      && kernel.contains("if (bytes > (256u << 20)) bytes = 256u << 20;"))
check("capability constants mirror the 16...256 range, 192 default and 16 step",
      capability.contains("static let minRegionMB = 16")
      && capability.contains("static let maxRegionMB = 256")
      && capability.contains("static let defaultRegionMB = 192")
      && capability.contains("static let regionStepMB = 16"))
check("settings stepper exposes 16...256 in 16 MB steps and defaults to 192",
      settingsTools.contains("Stepper(value: $jitRegionMB, in: 16...256, step: 16)")
      && settingsTools.contains("@AppStorage(\"agent.jit.regionMB\") private var jitRegionMB: Int = 192"))
let selfMapBranch = between(kernel,
                            "if (!ish_os_enforces_txm() && [self jitSelfMapAvailable]) {",
                            "return YES;")
check("the self-map branch hands regionMB to libish before it claims the region",
      selfMapBranch.contains("ish_jit_set_region_size((size_t) mb << 20)"))
check("the size setter is a weak symbol, so an older libish still links",
      kernel.contains("ish_jit_set_region_size(size_t bytes) __attribute__((weak_import))"))
check("next launch capacity is separate from current reported usage",
      settingsTools.contains("192 MB default, 256 MB maximum")
      && settingsTools.contains("after restarting the app, not in the current process")
      && !regionMeterCode.contains("jitRegionMB"))
let disclosure = between(settingsTools, "private struct LinuxCapabilitiesDisclosure: View {", "struct ToolsSettingsView: View {")
check("the compact meter stays visible even after changing preference",
      settingsTools.contains("\n                RuntimeJITRegionUsageView()\n                LinuxCapabilitiesDisclosure(jitSupport:")
      && !disclosure.contains("RuntimeJITRegionUsageView()")
      && !regionMeterCode.contains("if mode == LinuxAcceleration.jit")
      && regionMeterCode.contains("ISHKernel.jitRuntimeStatusReport()")
      && capability.contains("RegionUsage.parse(report)"))
check("the live meter refreshes on page appearance/mode or foreground, not polling",
      regionMeter.contains(".task(id: mode) { await refresh() }")
      && regionMeter.contains("willEnterForegroundNotification")
      && regionMeter.contains("Refresh JIT status")
      && !section.contains("Timer.publish") && !section.contains("DispatchSourceTimer"))
check("the refresh row owns the live reading and leaves code region in its own Form row",
      regionMeterCode.contains(".buttonStyle(LinuxActionStyle())")
      && regionMeterCode.contains(".listRowInsets(LinuxActionStyle.insets)")
      && regionMeterCode.contains(".accessibilityValue(Text(status))")
      && regionMeterCode.contains("\n        if case .active(let usage) = live {")
      && !regionMeterCode.contains(".frame(width: 44, height: 44)")
      && !regionMeterCode.contains(".padding(.bottom,"))
check("status and region keep full-size text and can stack at large text sizes",
      regionMeterCode.contains("ViewThatFits(in: .horizontal)")
      && regionMeterCode.contains("detail.fixedSize(horizontal: true, vertical: false)")
      && regionMeterCode.contains(".fixedSize(horizontal: false, vertical: true)")
      && regionMeterCode.contains("reading(AppLocalized(\"JIT runtime\"))")
      && regionMeterCode.components(separatedBy: "reading(AppLocalized(\"Code Region\"))").count == 4
      && !regionMeterCode.contains(".minimumScaleFactor("))
check("only a booted kernel with valid region data can report JIT enabled",
      regionMeter.contains("ISHKernel.shared.isBooted")
      && capability.contains("value.capacityMB > 0") && capability.contains("value.usedMB.isFinite")
      && capability.contains("value.usedMB <= Double(value.capacityMB)")
      && capability.contains("case \"mode: JIT\", \"mode: JIT, position-independent\":")
      && !regionMeter.contains("jitAvailable"))
check("waiting, gadget, AOT-only and unreadable reports remain distinct",
      [".waiting", ".gadgets", ".aotOnly", ".unknown"].allSatisfy { regionMeter.contains($0) })
let fullBranch = between(regionMeter, "if usage.isFull {", "} else {")
check("allocation failure preserves capacity but never displays synthetic 100%",
      fullBranch.contains("%d MB capacity · allocation failed")
      && fullBranch.contains("Exact usage is unavailable until restart.")
      && !fullBranch.contains("ProgressView") && !fullBranch.contains("usage.usedMB")
      && regionMeter.contains("let fraction = min(max(usage.usedMB / Double(usage.capacityMB), 0), 1)"))
let permissions = source("Views/Settings/OffloadPermissionSettingsView.swift")
let deviceProbe = between(source("Agent/Offload/OffloadPermissionManager.swift"),
                          "final class PermissionDeviceCapabilities: ObservableObject {",
                          "nonisolated static func probeFileAccess()")
let probeStart = between(deviceProbe, "func probe() {", "DispatchQueue.global(qos: .utility).async {")
let backgroundProbe = between(deviceProbe, "DispatchQueue.global(qos: .utility).async {", "self.isProbing = false")
check("first expansion never scans markers, reads the signature or probes the filesystem on main",
      probeStart.contains("guard !isProbing else { return }") && probeStart.contains("isProbing = true")
      && !probeStart.contains("FileManager") && !probeStart.contains("fileExists(")
      && !probeStart.contains("SigningEntitlements") && !probeStart.contains("DeviceEnvironmentInfo.shared")
      && backgroundProbe.contains("fm.fileExists(atPath: $0)")
      && backgroundProbe.contains("let visible = found || deviceShell")
      && backgroundProbe.contains("let access = Self.probeFileAccess()")
      && backgroundProbe.contains("let root = deviceShell ? DeviceRootExecution.probe() : false")
      && idx(backgroundProbe, "SigningEntitlements.current") < idx(backgroundProbe, "self.isJailbroken = true")
      && backgroundProbe.contains("self.rootExecution = root"))
let supportProbe = between(settingsTools, "private func loadJITSupport(", "private var jitStatusText:")
check("JIT support reads run away from UI and obsolete mode results cannot request setup",
      settingsTools.contains(".task(id: jitSupportRevision)")
      && supportProbe.contains("await Task.detached(priority: .utility)")
      && supportProbe.contains("ISHKernel.jitSelfMapAvailable()")
      && supportProbe.contains("guard !Task.isCancelled, revision == jitSupportRevision")
      && supportProbe.contains("if accelMode == LinuxAcceleration.jit, !jitReady"))
// [T-capabilities-feedback] The disclosure keeps one stable header Button and
// animates with a single eased withAnimation; only the Reduce Motion branch
// uses the all-animations-off transaction. The chevron rotates one glyph.
let disclosureAnimation = between(disclosure, "private func setExpanded(", "var body: some View {")
let easedBranch = between(disclosure, "} else {", "var body: some View {")
check("one stable rounded cell pins its header above the natural-height reveal without fading through the footer",
      disclosure.contains("VStack(alignment: .leading, spacing: 0) {\n            Button {")
      && !disclosure.contains("Group {\n            Button {")
      && disclosure.contains(".fixedSize(horizontal: false, vertical: true)\n        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)")
      && disclosure.contains(".padding(.horizontal, 8)\n        .clipped()\n        .padding(.horizontal, -8)")
      && disclosure.contains("Divider().transition(.identity)") && !disclosure.contains(".transition(.opacity)")
      && disclosure.contains(".buttonStyle(CapabilityHeaderStyle())")
      && disclosure.contains(".listRowInsets(LinuxActionStyle.insets)")
      && !disclosure.contains(".buttonStyle(.automatic)")
      && disclosure.contains("DisclosureGroup(isExpanded: expansion)")
      && disclosure.contains("withTransaction(transaction) { showDeviceCapabilities = expanded }")
      && disclosure.contains("transaction.disablesAnimations = true")
      && disclosure.contains("if reduceMotion {")
      && disclosure.contains("LinuxDeviceCapabilities(jitSupport: jitSupport, refreshSupport: refreshSupport)")
      && !disclosure.contains("showDeviceCapabilities ? \"chevron.down\"")
      && !disclosure.contains("showDeviceCapabilities ? \"chevron.forward\"")
      && disclosure.contains(".rotationEffect(.degrees(showDeviceCapabilities ? 90 : 0))")
      && disclosure.contains("accessibilityReduceMotion")
      && disclosure.contains("@Environment(\\.accessibilityReduceMotion) private var reduceMotion"))
check("the disclosure's smooth branch is one eased disclosure, not a snap",
      disclosure.contains("withAnimation(Self.revealAnimation) { showDeviceCapabilities = expanded }")
      && disclosure.contains("private static let revealAnimation: Animation = .timingCurve(0.25, 0.1, 0.25, 1, duration: 0.40)")
      && !disclosureAnimation.isEmpty
      && easedBranch.contains("withAnimation(Self.revealAnimation) { showDeviceCapabilities = expanded }")
      && !easedBranch.contains("disablesAnimations")
      && !easedBranch.contains("Transaction(")
      && disclosure.contains(".buttonStyle(CapabilityHeaderStyle())")
      && !disclosure.contains(".buttonStyle(.plain)")
      && !disclosure.contains("onTapGesture")
      && !disclosure.contains(".equatable()")
      && !disclosure.contains(".id(")
      && !disclosure.contains(".onChange(of: showDeviceCapabilities)"))
check("the disclosure's own state changes through one guarded entry point",
      disclosure.contains("guard expanded != showDeviceCapabilities else { return }")
      && disclosure.contains("setExpanded(!showDeviceCapabilities)")
      && !disclosure.contains("showDeviceCapabilities.toggle()")
      && disclosure.components(separatedBy: "showDeviceCapabilities = expanded").count - 1 == 2)
// [T-capabilities-feedback] Reserve inert placeholders on supported devices;
// do not consult the signing cache on main while it is still warming.
let permissionsMotion = between(source("Views/Settings/OffloadPermissionSettingsView.swift"),
                               "struct LinuxDeviceCapabilities: View {", "private func entitlementLine")
let deviceEase = ".animation(reduceMotion ? nil : .easeInOut(duration: 0.24),"
check("device details reserve first-sample space without granting capabilities and honour Reduce Motion",
      permissionsMotion.contains("@Environment(\\.accessibilityReduceMotion) private var reduceMotion")
      && permissionsMotion.components(separatedBy: deviceEase).count == 2
      && permissionsMotion.contains("value: showsDeviceRows)")
      && permissionsMotion.contains("device.isJailbroken || (awaitingFirstSample && DeviceEnvironmentInfo.current.supportsDeviceShell)")
      && !permissionsMotion.contains("DeviceEnvironmentInfo.shared")
      && permissionsMotion.components(separatedBy: "awaitingFirstSample ? nil : SigningEntitlements.").count == 4
      && permissionsMotion.contains("device.isProbing && device.rootExecution == nil")
      && permissionsMotion.contains("VStack(alignment: .leading, spacing: 0) {")
      && permissionsMotion.contains("if awaitingFirstSample {")
      && permissionsMotion.contains("if showsDeviceRows {")
      && between(permissionsMotion, "if device.rootExecution == true {", "} else if awaitingFirstSample").contains("isOn: $runAsRoot")
      && permissionsMotion.contains(".accessibilityHidden(true)\n                        .allowsHitTesting(false)"))
let mirrorRows = between(source("Views/Rootfs/MirrorSpeedTestView.swift"), "struct MirrorsSectionView: View {", "private func latencyBadge")
check("mirror detection and category rows share the same icon slot, text gap and separator",
      mirrorRows.components(separatedBy: "HStack(spacing: 10)").count == 3
      && mirrorRows.components(separatedBy: ".frame(width: 25, height: 25)").count == 3
      && mirrorRows.components(separatedBy: ".alignmentGuide(.listRowSeparatorLeading) { $0[.leading] + 35 }").count == 3)
let headerStyle = between(settingsTools, "private struct CapabilityHeaderStyle: ButtonStyle {", "private struct CapabilityReveal:")
check("the title stays opaque while the detail mask reveals from the top; feedback is still tactile",
      !headerStyle.contains(".opacity(") && !headerStyle.contains(".scaleEffect(")
      && headerStyle.contains("UIImpactFeedbackGenerator(style: .light).impactOccurred()")
      && disclosure.contains(".transition(reduceMotion ? .identity : .modifier(")
      && disclosure.contains("active: CapabilityReveal(fraction: 0), identity: CapabilityReveal(fraction: 1)")
      && settingsTools.contains("content.clipShape(RevealRect(fraction: fraction))")
      && settingsTools.contains("visible.size.height = rect.height * min(1, max(0, fraction))"))
let engineChoice = between(settingsTools, "private func modeChoice(", "private var toolLoadingSection:")
let loadingChoice = between(settingsTools, "private var toolLoadingSection:", "private var jitReady:")
let choiceMark = between(settingsTools, "private struct SettingsChoiceMark: View {", "private struct CapabilityHeaderStyle:")
check("Linux engine and all available runtime choices share Tool Loading's exact symbol, insets and selected trait",
      [engineChoice, loadingChoice].allSatisfy { choice in
          choice.contains("SettingsChoiceMark()") && choice.contains(".buttonStyle(SettingsRowButtonStyle())")
              && choice.contains(".listRowInsets(EdgeInsets())") && choice.contains("? .isSelected : []")
      }
      && engineChoice.contains("selection.wrappedValue = value")
      && settingsTools.contains("ForEach(environmentOptions) { option in")
      && settingsTools.contains("modeChoice(option.displayName, option.rawValue, selection: $runEnvironment)")
      && ["source", "jit", "optimized"].allSatisfy { settingsTools.contains("LinuxAcceleration." + $0 + ", selection: $accelMode)") }
      && choiceMark.contains("CompatSymbol.resolve(\"checkmark\")")
      && choiceMark.contains(".font(.system(size: 14, weight: .semibold))")
      && choiceMark.contains(".foregroundColor(Color.accentColor)"))
// [T-refresh-feedback] The disclosure chevron rotates one glyph inside the
// same 24pt column; the JIT runtime row and AOJIT's awaiting-translation row
// keep the clockwise glyph on screen and turn it once per accepted refresh.
check("disclosure and refresh actions share the accessory column, with checking feedback",
      disclosure.contains("Image(systemName: \"chevron.forward\")")
      && disclosure.contains(".rotationEffect(.degrees(showDeviceCapabilities ? 90 : 0))")
      && disclosure.contains(".frame(width: 24)")
      && section.contains(".frame(width: max(24, slot))")
      && regionMeter.contains("LinuxRefreshGlyph(token: refreshToken)")
      && section.contains("struct LinuxRefreshGlyph: View {")
      && regionMeter.contains("refreshToken &+= 1")
      && regionMeter.contains("guard !isRefreshing else { return }")
      && regionMeter.contains(".accessibilityValue(Text(status))")
      && section.contains(".opacity(configuration.isPressed ? 0.45 : 1)")
      && section.contains("UIImpactFeedbackGenerator(style: .light).impactOccurred()")
      && section.contains("guard pressed, !wasPressed, isEnabled else { return }")
      && section.contains("(configuration.isPressed || reduceMotion) ? nil : .easeOut(duration: 0.16)")
      && section.contains(".onDisappear { wasPressed = false }")
      && section.contains("angle += 360")
      && section.contains("withAnimation(.easeInOut(duration: 0.45)) { angle += 360 }")
      && section.contains("guard !reduceMotion else { return }")
      && section.contains(".rotationEffect(.degrees(reduceMotion ? 0 : angle))")
      && !section.contains("DispatchQueue.main.asyncAfter")
      && permissions.contains("LinuxRefreshGlyph(token: refreshToken)")
      && permissions.contains("guard !device.isProbing else { return }")
      && permissions.contains("refreshToken &+= 1")
      && permissions.contains("Text(device.isProbing ? AppLocalized(\"Checking…\") : AppLocalized(\"Probe Again\"))")
      && permissions.contains(".buttonStyle(LinuxActionStyle())")
      && permissionsMotion.contains("ProgressView().controlSize(.small)")
      && permissions.contains(".disabled(device.isProbing)")
      && permissions.contains("device.probe()") && permissions.contains("refreshSupport()")
      && between(permissions, "Button {\n                    guard !device.isProbing", ".disabled(device.isProbing)").contains(".buttonStyle(LinuxActionStyle())"))
let aojitSource = source("Views/Rootfs/AOJITSettingsView.swift")
let aojitModel = between(aojitSource, "final class AOJITSettingsModel: ObservableObject {", "func setEnabled(_ on: Bool)")
let aojitRefresh = between(aojitSource, "func refreshRuntime() {", "/// Install the build the image was recorded from")
let aojitRefreshButton = between(aojitSource, "Button { model.refreshRuntime() } label: {", ".disabled(model.refreshingRuntime || model.fixing != nil)")
check("AOJIT's awaiting-first-translation refresh uses the same in-place tactile feedback",
      aojitModel.contains("@Published private(set) var runtimeRefreshToken = 0")
      && aojitRefresh.contains("guard didRefresh, !refreshingRuntime, enabled else { return }")
      && aojitRefresh.contains("refreshingRuntime = true\n        runtimeRefreshToken &+= 1")
      && aojitRefresh.contains("self.refreshingRuntime = false")
      && aojitRefresh.contains("self.runtime = AOJITRuntimeStatus(report: report)")
      && aojitSource.contains("LinuxRefreshGlyph(token: model.runtimeRefreshToken)")
      && aojitSource.contains("model.refreshRuntime()")
      && !aojitRefreshButton.isEmpty
      && aojitRefreshButton.contains(".buttonStyle(LinuxActionStyle())")
      && aojitRefreshButton.contains(".listRowInsets(LinuxActionStyle.insets)")
      && aojitRefreshButton.contains(".accessibilityLabel(Text(AppLocalized(\"Refresh\")))")
      && aojitRefreshButton.contains(".accessibilityValue(Text(status))")
      && aojitSource.contains(".disabled(model.refreshingRuntime || model.fixing != nil)")
      && !aojitRefreshButton.contains("onTapGesture"))
check("device details are lazy and retain the original root gate, not an inferred JIT state",
      disclosure.contains("if showDeviceCapabilities {\n                Divider().transition(.identity)\n                LinuxDeviceCapabilities(jitSupport:")
      && disclosure.components(separatedBy: "LinuxDeviceCapabilities(jitSupport:").count == 2
      && !disclosure.contains("PermissionDeviceCapabilities.shared")
      && !permissions.contains("deviceCapabilitiesSection") && !permissions.contains("device.jitEnabled")
      && permissions.contains("if device.rootExecution == true {") && permissions.contains("DeviceRootExecution.enabledKey"))
check("the meter owns the only live state; pending is not an allocation failure",
      regionMeter.contains("Awaiting first translation") && !runtimeControl.contains("regionUsage")
      && !rootfsPage.contains("RuntimeJITRegionUsageView()"))
check("the kernel runtime report is the live source, not the preference value",
      kernel.contains("+ (NSString *)jitRuntimeStatusReport")
      && capability.contains("static func parse(_ report: String) -> RegionUsage?"))
let jitRuntimeSource = repoSource("deps/ish/asbestos/guest-arm64/jit.c")
check("pending init is not a gadget fallback, even while the first translation is starting",
      jitRuntimeSource.contains("atomic_load_explicit(&jit_init_finished, memory_order_acquire)")
      && jitRuntimeSource.contains("jit_init_impl();\n    atomic_store_explicit(&jit_init_finished, true, memory_order_release)")
      && jitRuntimeSource.contains("mode: pending initialization")
      && capability.contains("case \"mode: pending initialization\": return .pendingInitialization")
      && regionMeter.contains("case .pendingInitialization:"))
check("the JIT report exposes mode and a sticky full marker, not a live fallback count",
      jitRuntimeSource.contains("const char *mode = !jit_on ? \"off (gadgets only)\"")
      && jitRuntimeSource.contains("region_full ? \" (full: blocks compiled since run as gadgets)\" : \"\"")
      && !jitRuntimeSource.contains("fallback_blocks"))
let regionCopyKeys = [
    "JIT runtime", "Code Region", "%.1f / %d MB · %.0f%%", "Not allocated", "Checking…",
    "%d MB capacity · allocation failed", "Off · gadget engine", "Off · AOT only", "JIT · partial fallback",
    "Waiting for Linux", "Awaiting first translation", "Status unavailable", "Refresh JIT status", "Next launch",
    "A code block fell back to the gadget engine. Exact usage is unavailable until restart.",
    "Code region: 192 MB default, 256 MB maximum. A change takes effect after restarting the app, not in the current process.",
]
check("all live-region labels are explicit localized source keys",
      regionCopyKeys.allSatisfy { key in
          section.contains("AppLocalized(\"\(key)\")")
              || settingsTools.contains("AppLocalized(\"\(key)\")")
      })

print(failures == 0 ? "ALL PASSED" : "\(failures) FAILED")
exit(failures == 0 ? 0 : 1)
