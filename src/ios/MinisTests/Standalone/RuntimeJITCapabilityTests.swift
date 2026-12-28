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
      settingsTools.contains("Text(AppLocalized(\"JIT Kernel\")).tag(LinuxAcceleration.jit)"))
check("the resolver never consults the signature",
      !between(capability, "static func resolve(_ facts: Facts)", "// MARK: - Presentation")
        .contains("platformApplication"))
check("the reason text is where the signature is mentioned",
      capability.contains("if facts.isTrollStore || facts.isJailbroken || (facts.platformApplication && facts.noSandbox)"))
check("the section explains its independence from AOJIT in the UI",
      section.contains("Runtime JIT is independent of AOJIT"))
check("full Runtime JIT card stays out of Settings › Tools; Tools keeps only the compact meter",
      settingsTools.components(separatedBy: "RuntimeJITSettingsSection()").count - 1 == 0
      && settingsTools.contains("if accelMode == LinuxAcceleration.jit {")
      && settingsTools.components(separatedBy: "RuntimeJITRegionUsageView()").count - 1 == 1
      && settingsTools.contains("} footer: {\n                VStack(alignment: .leading, spacing: 4) {\n                    Text(accelFooter)")
       && settingsTools.contains("Text(AppLocalized(\"Next launch\"))"))
check("the section reuses the existing attach sheet instead of a second flow",
      section.contains("JITSetupSheet(attached: $debuggerAttached)"))
check("the section does not claim platform-application is sufficient",
      // Spelling moved in the seventh pass: the two marks are computed into
      // locals so the whole diagnostic renders as ONE caption2 line instead of
      // two stacked label/value rows. The requirement is unchanged — both facts
      // must still be rendered, each with its own ✓/✗.
      section.contains("let signatureLabel = AppLocalized(\"Signature\")")
      && section.contains("let applicationMark = facts.platformApplication ? \"✓\" : \"✗\"")
      && section.contains("\": platform-application \" + applicationMark + \" no-sandbox \" + sandboxMark"))
check("the section renders a single self-contained Section",
      section.contains("var body: some View {\n        Section {")
      && section.contains("} header: {")
      && section.contains("} footer: {"))
check("a debugger route is not promised before the launch proves it",
      section.contains("case .pendingLaunch(.debugger) = RuntimeJITCapability.modeState(facts)")
      && section.contains("If the debugger does not answer at launch"))
check("both new files are registered in the Xcode project",
      // Four entries each (PBXBuildFile, PBXFileReference, group child,
      // Sources phase); the build-file line names the file twice.
      project.components(separatedBy: "RuntimeJITCapability.swift").count - 1 == 6
      && project.components(separatedBy: "RuntimeJITSettingsSection.swift").count - 1 == 6)

// MARK: - [2b] Two entry points, one stored mode

check("the Rootfs page hosts the very same section, where the VM is managed",
      rootfsPage.components(separatedBy: "RuntimeJITSettingsSection()").count - 1 == 1)
check("the Rootfs entry is gated like AOJIT's and owns no state of its own",
      rootfsPage.contains("if viewModel.isInstalled {\n                RuntimeJITSettingsSection()\n            }")
      && !rootfsPage.contains("LinuxAcceleration")
      && !rootfsPage.contains("agent.linux.acceleration.mode"))
let regionMeter = between(section, "struct RuntimeJITRegionUsageView: View {", "private struct RuntimeJITProbeSnapshot")
let regionMeterCode = code(regionMeter)
check("Rootfs remains the sole full Runtime JIT card host; Tools' compact meter shares the mode key without a second switch",
      settingsTools.components(separatedBy: "RuntimeJITSettingsSection()").count - 1 == 0
      && rootfsPage.components(separatedBy: "RuntimeJITSettingsSection()").count - 1 == 1
      && !rootfsPage.contains("RuntimeJITSettingsSection(mode:")
      && !settingsTools.contains("RuntimeJITSettingsSection(mode:")
      && rootfsPage.contains("if viewModel.isInstalled {\n                RuntimeJITSettingsSection()\n            }")
      && !rootfsPage.contains("RuntimeJITRegionUsageView()")
      && section.components(separatedBy: "struct RuntimeJITSettingsSection: View {").count - 1 == 1
      && section.components(separatedBy: "struct RuntimeJITRegionUsageView: View {").count - 1 == 1
      && section.components(separatedBy: "@AppStorage(LinuxAcceleration.modeKey) private var mode: String = LinuxAcceleration.optimized").count - 1 == 2
      && !regionMeter.isEmpty
      && regionMeterCode.contains("@AppStorage(LinuxAcceleration.modeKey) private var mode: String = LinuxAcceleration.optimized")
      && !regionMeterCode.contains("Toggle(")
      && !regionMeterCode.contains("JITSetupSheet(")
      && !regionMeterCode.contains("mode = "))
check("every writer of the mode reads the same key, so the pages cannot disagree",
      // The raw literal lives in exactly one place — LinuxAcceleration.modeKey —
      // and both switches (the Rootfs page's section and Tools' picker) reach it
      // through that constant. A literal anywhere else would be a second key.
      settingsTools.contains("static let modeKey = \"agent.linux.acceleration.mode\"")
      && settingsTools.components(separatedBy: "\"agent.linux.acceleration.mode\"").count - 1 == 1
      && section.contains("@AppStorage(LinuxAcceleration.modeKey) private var mode: String = LinuxAcceleration.optimized")
      && settingsTools.contains("@AppStorage(LinuxAcceleration.modeKey) private var accelMode: String = LinuxAcceleration.optimized")
      && !section.contains("\"agent.linux.acceleration.mode\"")
      && !rootfsPage.contains("LinuxAcceleration"))

// MARK: - [2c] Switch + status row layout
//
// [T-rootfs-ui-jit-card] Seventh device pass: the user asked for the opposite
// of the collapsed DisclosureGroup — "把详情都放到下面的小字里面去，简单描述
// 介绍JIT是什么，用来干什么的". The card is now:
//
//   row 1: Toggle + "Runtime JIT"          (never a sentence in this row)
//   (no duplicate status row; state details remain in the footer)
//   footer: caption2 — what JIT is, the state's explanation, the
//           route/signature diagnostics on ONE line, and the debugger caveat
//
// So the assertions below are inverted on purpose: the diagnostics must be
// VISIBLE (folded nothing hides them any more) and must stay captions.

check("Runtime JIT is presented as a toggle bound to the shared mode",
      section.contains("Toggle(isOn: jitEnabledBinding)")
      && section.contains("get: { mode == LinuxAcceleration.jit }")
      && section.contains("mode = LinuxAcceleration.optimized"))
check("status summary row is removed; details remain in footer",
      !section.contains("Text(AppLocalized(\"Status\"))")
      && !section.contains("Text(statusSummary)"))
check("unavailable JIT remains honest and offers the setup sheet",
      section.contains("RuntimeJITCapability.resolve(facts).isAvailable")
      && section.contains("showSetup = true")
      && section.contains("JITSetupSheet(attached: $debuggerAttached)"))
check("diagnostics are visible captions, not folded behind a DisclosureGroup",
      !section.contains("DisclosureGroup(")
      && !section.contains("showDiagnostics")
      && section.contains("let diagnostic = routeLabel + \": \" + route + \" · \" + signatureLabel")
      && section.contains("Text(diagnostic)")
      && section.contains(".font(.caption2)"))
check("the card explains what JIT is and does, in the footer",
      section.contains("Runtime JIT gives iSH") // the plain-language line
      && section.contains("executable memory so it can translate Linux code as it runs."))
check("the separate status badge row is removed, leaving only the footer detail",
      !section.contains("RuntimeJITCapability.badge(for:")
      && !section.contains("Text(statusSummary)"))
check("the footer status detail covers active, pending, unavailable and disabled modes",
      section.contains("private var statusDetail: String?")
      && section.contains("case .active")
      && section.contains("case .pendingLaunch")
      && section.contains("case .requestedUnavailable")
      && section.contains("case .off"))

// MARK: - [2d] The visible title is the full name
//
// The fourth device pass (2026-12-18) showed the acronym-only title was the
// wrong call for the new switch layout the user asked for: reference design
// (Rootfs page, dark) reads "Runtime JIT" with a toggle and a "status" line
// underneath. So the catalog values are back to the full name in all three
// shipped languages. Still a TEXT change only: the key stays "Runtime JIT"
// (Rootfs keeps the full section; Tools keeps its picker and compact live
// meter on the same mode key) and no capability logic moves.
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
check("card row and section header still share that one key",
      section.components(separatedBy: "AppLocalized(\"Runtime JIT\")").count - 1 == 2)
check("no second title key was invented in code",
      !section.contains("AppLocalized(\"JIT\")") && !section.contains("LKey(\"JIT\")"))
check("the rename is text only: the capability wiring is untouched",
      section.contains("RuntimeJITCapability.modeState(facts)")
      && section.contains("@AppStorage(LinuxAcceleration.modeKey) private var mode"))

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
check("the compact meter stays visible even after changing preference",
      settingsTools.contains("\n                RuntimeJITRegionUsageView()\n                DisclosureGroup")
      && !regionMeterCode.contains("if mode == LinuxAcceleration.jit")
      && regionMeterCode.contains("ISHKernel.jitRuntimeStatusReport()")
      && capability.contains("RegionUsage.parse(report)"))
check("the live meter refreshes on page appearance/mode or foreground, not polling",
      regionMeter.contains(".task(id: mode) { await refresh() }")
      && regionMeter.contains("willEnterForegroundNotification")
      && regionMeter.contains("Refresh JIT status")
      && !section.contains("Timer.publish") && !section.contains("DispatchSourceTimer"))
check("the native refresh row owns the live reading and leaves code region in its own Form row",
      regionMeterCode.contains(".buttonStyle(.automatic)")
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
check("device details are lazy and retain the original root gate, not an inferred JIT state",
      settingsTools.contains("if showDeviceCapabilities {") && settingsTools.contains("LinuxDeviceCapabilities(jitSupport:")
      && !permissions.contains("deviceCapabilitiesSection") && !permissions.contains("device.jitEnabled")
      && permissions.contains("if device.rootExecution == true {") && permissions.contains("DeviceRootExecution.enabledKey"))
check("RootFS capability card does not duplicate live code-region usage",
      !between(section, "struct RuntimeJITSettingsSection: View", "struct RuntimeJITRegionUsageView: View")
          .contains("JIT runtime")
      && !between(section, "struct RuntimeJITSettingsSection: View", "struct RuntimeJITRegionUsageView: View")
          .contains("regionUsage"))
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
    "Waiting for Linux", "Awaiting JIT initialization", "Status unavailable", "Refresh JIT status", "Next launch",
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
