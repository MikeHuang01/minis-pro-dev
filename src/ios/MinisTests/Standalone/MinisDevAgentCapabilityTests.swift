#!/usr/bin/env swift
// Run with `swift src/ios/MinisTests/Standalone/MinisDevAgentCapabilityTests.swift`.
//
// [T-minisdev-agent-capability] Source contracts for the Agent capability
// discovery chain.
//
// The bug this pins is NOT "a helper exists" — it is "the model, on a FRESH or
// RESUMED session, is actually told whether the MinisDev builder is usable". A
// prompt fragment nobody reads, a status snapshot that is never computed, or a
// snapshot that claims "available" from a bare path all pass a naive check
// while leaving the real bug (the agent spends its first turn saying "there is
// no build environment") in place.
//
// Every assertion is anchored on the SHIPPING code that builds and delivers the
// request prompt, or on the single verified state provider. Foundation only;
// there is no device here.
import Foundation

let ios = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
func source(_ path: String) -> String {
    (try? String(contentsOf: ios.appendingPathComponent(path), encoding: .utf8)) ?? ""
}
/// Slice of `text` from the first `start` up to the next `end` (exclusive).
func section(_ text: String, from start: String, to end: String) -> String {
    guard let a = text.range(of: start) else { return "" }
    guard let b = text.range(of: end, range: a.upperBound..<text.endIndex) else { return "" }
    return String(text[a.lowerBound..<b.lowerBound])
}
/// Slice of `text` from `start` to the very end.
func tail(_ text: String, from start: String) -> String {
    guard let a = text.range(of: start) else { return "" }
    return String(text[a.lowerBound...])
}
func occurrences(_ needle: String, in text: String) -> Int {
    guard !needle.isEmpty else { return 0 }
    return text.components(separatedBy: needle).count - 1
}

let rootfs = source("iSH/RootfsManager.swift")
let view = source("Views/Rootfs/RootfsManagementView.swift")
let systemPrompt = source("Agent/Chat/AIChatViewModel+SystemPrompt.swift")
let agentLoop = source("Agent/Chat/AIChatViewModel+AgentLoop.swift")

var failures = 0
func check(_ label: String, _ ok: Bool) {
    print(ok ? "PASS \(label)" : "FAIL \(label)")
    if !ok { failures += 1 }
}
// Advisory (non-fatal): visible in the log, does not turn the gate red while a
// contract detail owned by another file is still being finished.
var warnings = 0
func warn(_ label: String, _ ok: Bool) {
    print(ok ? "OK   \(label)" : "WARN \(label)")
    if !ok { warnings += 1 }
}

// MARK: - 0. Fail loudly if the shipping sources could not be read
check("shipping sources for the capability chain are readable",
      !rootfs.isEmpty && !view.isEmpty && !systemPrompt.isEmpty && !agentLoop.isEmpty)

// ---------------------------------------------------------------------------
// Locate the block that maps a verified state() to prompt text. Two layouts are
// acceptable: the accessor computes it inline (the chosen synchronous design),
// or it delegates to a refresh helper. Pick whichever actually holds the switch
// so the assertions do not double-count identical text in both, and do not
// depend on the retired helper being deleted first.
// ---------------------------------------------------------------------------
let accessorStart = "static func capabilitySnapshotForAgent() -> (revision: UInt64, fragment: String) {"
let accessorBody = section(rootfs, from: accessorStart, to: "\n    static func ")
let refreshBody = section(rootfs,
                          from: "static func refreshCapabilitySnapshotForAgent(",
                          to: "static func invalidateAgentCapabilitySnapshot()")
/// The one place the state -> text switch lives.
let fragmentBody = accessorBody.contains("case .installed:") ? accessorBody : refreshBody

// MARK: - 1. The snapshot is derived from the single verified state() provider
//
// Spec §6.1: the RootFS page and Agent discovery read the same verified
// provider. That provider is MinisDevEnvironmentInstaller.state().
check("the fragment mapping reads the single state() provider",
      !fragmentBody.isEmpty && fragmentBody.contains("state()"))
check("the accessor carries a revision token for the freeze key",
      accessorBody.contains("agentCapabilityRevision()")
        || accessorBody.contains("let revision = capabilityRevision"))
check("all four managed states are mapped, so none is left silently 'ready'",
      fragmentBody.contains("case .absent:")
        && fragmentBody.contains("case .installed:")
        && fragmentBody.contains("case .unmanagedConflict:")
        && fragmentBody.contains("case .invalidManaged:"))

// "available" wording appears exactly once, in the .installed branch.
let installedBranch = section(fragmentBody, from: "case .installed:", to: "case .unmanagedConflict:")
let absentBranch = section(fragmentBody, from: "case .absent:", to: "case .installed:")
let conflictBranch = section(fragmentBody, from: "case .unmanagedConflict:", to: "case .invalidManaged:")
let invalidBranch = tail(fragmentBody, from: "case .invalidManaged:")
check("only the verified .installed branch may claim an available environment",
      occurrences("MinisDev is installed at Linux /root/MinisDev", in: fragmentBody) == 1
        && installedBranch.contains("MinisDev is installed at Linux /root/MinisDev"))
check("absent reports not-installed, never 'installed'",
      absentBranch.contains("not installed") && !absentBranch.contains("MinisDev is installed"))
check("unmanaged content is reported as a conflict, never 'available'",
      conflictBranch.contains("unmanaged") && !conflictBranch.contains("MinisDev is installed"))
check("a failed managed payload says do not assume ready, never 'available'",
      invalidBranch.contains("do not assume ready") && !invalidBranch.contains("MinisDev is installed"))

// MARK: - 2. state() earns .installed from a verified receipt, not a marker name
let stateBody = section(rootfs, from: "static func state() -> State {", to: "// MARK: - RootHide hidden Documents")
check("state() validates the generic receipt schema and marker id",
      stateBody.contains("marker.schema == 1, marker.markerId == genericMarkerId"))
check("state() requires an APPROVED source digest, not any well-formed hash",
      stateBody.contains("isApprovedGenericSourceDigest(marker.archiveSHA256)"))
check("state() requires the structural build environment plus the v2 builder",
      stateBody.contains("looksLikeBuildEnvironment(root: targetHostURL)")
        && stateBody.contains("isRegularFile(targetHostURL.appendingPathComponent(\"v2/build-v2.py\"))"))
check("a receipt that fails verification is reported as a conflict, never installed",
      section(stateBody, from: "let marker = try? JSONDecoder().decode(GenericInstallMarker.self", to: "return .installed")
        .contains("return .unmanagedConflict"))
check("the approved-digest allowlist is the single trust anchor",
      rootfs.contains("static let approvedGenericSourceDigests: Set<String> = [")
        && rootfs.contains("static func isApprovedGenericSourceDigest(_ digest: String) -> Bool {"))

// MARK: - 3. Recommended injectable facts in the available fragment (spec §6.3)
//
// When the environment IS available the model must receive the root path and
// the build commands, otherwise it still has to guess and the "no environment"
// symptom persists.
check("available fragment names the root path", installedBranch.contains("/root/MinisDev"))
check("available fragment names the DEB builder", installedBranch.contains("build-v2.py"))
check("available fragment names the TIPA builder", installedBranch.contains("build-tipa.py"))
check("available fragment states artifacts are built, not installed",
      installedBranch.lowercased().contains("does not install")
        || installedBranch.lowercased().contains("builds/signs only"))
check("available fragment states the arm64e / iPhoneOS16.4 SDK target limits",
      installedBranch.lowercased().contains("arm64e")
        && installedBranch.lowercased().contains("iphoneos16.4"))
check("available fragment names where output is delivered",
      installedBranch.contains("Documents/Downloads") || installedBranch.contains("Downloads"))

// MARK: - 4. No user path or sensitive content in the injected text
//
// Rule: the prompt must not record the user's file name or a live container
// path. The fragment may name the *stable* RootHide Documents/Downloads idiom,
// but it must not interpolate a resolved `documentsPath` / source URL / name.
check("the fragment does not interpolate a resolved container path into the prompt",
      !installedBranch.contains("documentsPath")
        && !installedBranch.contains("sourceURL")
        && !installedBranch.contains("sourceName")
        && !installedBranch.contains("hidden.documentsPath"))

// MARK: - 5. The fragment reaches the ACTUAL request prompt
//
// [T-sysprompt-split] The request prompt is `userSystemPrompt`, seeded from
// `baseSystemPrompt = stableSystemPrompt + "\n\n" + frozenDynamicPrompt`. The
// capability fragment must live in buildDynamicPrompt() (the frozen dynamic
// half), not in a README or a helper nobody joins.
check("buildDynamicPrompt() appends the capability fragment to its parts",
      systemPrompt.contains("parts.append(MinisDevEnvironmentInstaller.capabilitySnapshotForAgent().fragment)"))
let buildDynamic = section(systemPrompt, from: "func buildDynamicPrompt(memoryAccess: R20MemorySearch.Access? = nil, cacheTemporary: Bool = false) -> String {", to: "var systemPromptFreezeKey")
check("the append sits INSIDE buildDynamicPrompt(), before the parts join",
      !buildDynamic.isEmpty
        && buildDynamic.contains("parts.append(MinisDevEnvironmentInstaller.capabilitySnapshotForAgent().fragment)")
        && buildDynamic.contains("return parts"))
check("baseSystemPrompt joins the static half and the frozen dynamic half",
      systemPrompt.contains("stableSystemPrompt + \"\\n\\n\" + frozenDynamicPrompt"))
check("the agent loop seeds the request prompt from baseSystemPrompt",
      agentLoop.contains("var userSystemPrompt = baseSystemPrompt"))
check("every provider request is handed userSystemPrompt (run + fallback/reminder)",
      occurrences("systemPrompt: userSystemPrompt", in: agentLoop) >= 2)
check("the fallback model-switch rebuild also reseeds from baseSystemPrompt",
      occurrences("= baseSystemPrompt", in: agentLoop) >= 2)
check("the cache keep-alive snapshot is taken from the same userSystemPrompt",
      agentLoop.contains("keepAliveSystemPrompt = userSystemPrompt"))

// MARK: - 6. The freeze key carries the capability revision
check("systemPromptFreezeKey mixes in the capability revision",
      systemPrompt.contains("|minisdev-\\(MinisDevEnvironmentInstaller.agentCapabilityRevision())"))
check("the freeze key is re-derived on every request (computed, read by frozenDynamicPrompt)",
      systemPrompt.contains("var systemPromptFreezeKey: String? {")
        && section(systemPrompt, from: "var frozenDynamicPrompt: String {", to: "func resetFrozenDynamicPrompt")
             .contains("guard let key = systemPromptFreezeKey else"))

// MARK: - 7. A bumped revision invalidates old sessions, not just new ones
let frozen = section(systemPrompt, from: "var frozenDynamicPrompt: String {", to: "func resetFrozenDynamicPrompt")
check("a freeze miss drops every stored variant for the session (no stale resurrection)",
      frozen.contains("FrozenDynamicPromptStore.shared.resetSession(sid)"))
check("a freeze miss rebuilds from the live buildDynamicPrompt(), not a copy",
      frozen.contains("let built = buildDynamicPrompt()")
        && frozen.contains("FrozenDynamicPromptStore.shared.store(built, for: key)"))
check("the revision is monotonic and lock-guarded",
      rootfs.contains("capabilityRevision &+= 1")
        && rootfs.contains("static func invalidateAgentCapabilitySnapshot() {")
        && rootfs.contains("private static let capabilityLock = NSLock()"))

// MARK: - 8. Every mutation path invalidates, success AND failure
check("a finished MinisDev operation invalidates the snapshot",
      section(view, from: "private func finishMinisDevOperation(", to: "private var availableMinisDevSpace")
        .contains("MinisDevEnvironmentInstaller.invalidateAgentCapabilitySnapshot()"))
check("reset invalidates on BOTH the success and the failure branch",
      occurrences("MinisDevEnvironmentInstaller.invalidateAgentCapabilitySnapshot()", in: view) >= 3)
check("RootFS reset invalidates even if the throw path runs",
      rootfs.contains("defer { MinisDevEnvironmentInstaller.invalidateAgentCapabilitySnapshot() }"))

// MARK: - 9. The accessor reflects the real state — never a permanent placeholder
//
// This is the regression this gate exists for. An accessor that returns a
// hardcoded "checking / not verified" literal on a cache miss (a cache nothing
// fills) reports the same non-answer for every session forever, and its
// revision never moves, so the freeze key never refreshes either.
//
// The chosen design computes the cheap state() synchronously on the prompt
// path (state() is a few lstat calls + small JSON marker reads — NOT the 115 MB
// toolchain hash), so both fresh and resumed sessions get real text with no
// warm-up trigger and no off-main callback. Require exactly that.
let accessorComputesSync = accessorBody.contains("state()")
let accessorReturnsLiteral = accessorBody.contains("return (revision, \"")
check("the accessor computes the verified state on the prompt path (not a cache-only read)",
      accessorComputesSync)
check("the accessor never answers a cache miss with a hardcoded status literal",
      !accessorReturnsLiteral)
check("no never-warmed store is required for correctness (no cachedCapability placeholder path)",
      accessorComputesSync || fragmentBody.contains("state()"))

// MARK: - 10. Actor / thread safety
//
// MinisDevEnvironmentInstaller is a plain enum and state()/the accessor are
// nonisolated and synchronous, so calling from the @MainActor prompt builder is
// safe and needs no main-hop. If a future change reintroduces an async refresh,
// it must compute off the prompt path, guard the cache against a revision race,
// and document that its completion runs off-main.
if !accessorComputesSync {
    let producerBody = section(rootfs,
                               from: "static func refreshCapabilitySnapshotForAgent(",
                               to: "static func invalidateAgentCapabilitySnapshot()")
    warn("an async accessor computes off the main thread", producerBody.contains("DispatchQueue.global"))
    warn("an async accessor guards the cache against a revision race",
         producerBody.contains("if capabilityRevision == revision"))
}

print(failures == 0 ? "PASS MinisDevAgentCapability" : "FAILURES \(failures)")
if warnings > 0 {
    print("ADVISORY \(warnings): see WARN lines")
}
exit(failures == 0 ? 0 : 1)
