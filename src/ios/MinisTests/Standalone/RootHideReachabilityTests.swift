#!/usr/bin/env swift
// Deterministic source contract for RootHide's active Documents resolver.
// Run: swift RootHideReachabilityTests.swift
import Foundation

let ios = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
let rootfs = try String(contentsOf: ios.appendingPathComponent("iSH/RootfsManager.swift"), encoding: .utf8)
let view = try String(contentsOf: ios.appendingPathComponent("Views/Rootfs/RootfsManagementView.swift"), encoding: .utf8)

var failures = 0
func check(_ label: String, _ value: Bool) {
    print(value ? "PASS \(label)" : "FAIL \(label)")
    if !value { failures += 1 }
}

func normalizedRootHideDocuments(_ resolvedPath: String) -> String? {
    var path = URL(fileURLWithPath: resolvedPath, isDirectory: true).standardizedFileURL.path
    for prefix in ["/rootfs/private/", "/private/"] where path.hasPrefix(prefix) {
        path = String(path.dropFirst(prefix.count - 1))
        break
    }
    let shapes = [
        #"^/var/mobile/Containers/Shared/AppGroup/\.jbroot-[A-Za-z0-9_-]+/var/mobile/Documents$"#,
        #"^/var/containers/Bundle/Application/\.jbroot-[A-Za-z0-9_-]+/var/mobile/Documents$"#
    ]
    return shapes.contains(where: { path.range(of: $0, options: .regularExpression) != nil }) ? path : nil
}

let activeDevicePath = "/var/containers/Bundle/Application/.jbroot-07E07C4907A52050/var/mobile/Documents"
check("accepts reported RootHide Bundle/Application real path",
      normalizedRootHideDocuments(activeDevicePath) == activeDevicePath)
check("accepts RootHide Bundle/Application under fakefs /rootfs/private alias",
      normalizedRootHideDocuments("/rootfs/private" + activeDevicePath) == activeDevicePath)
check("accepts existing RootHide AppGroup layout",
      normalizedRootHideDocuments("/var/mobile/Containers/Shared/AppGroup/.jbroot-A1_B-9/var/mobile/Documents") != nil)
check("accepts existing RootHide AppGroup layout under /private alias",
      normalizedRootHideDocuments("/private/var/mobile/Containers/Shared/AppGroup/.jbroot-A1_B-9/var/mobile/Documents") != nil)
for rejected in [
    "/var/mobile/Documents",
    "/private/var/mobile/Documents",
    "/var/containers/Bundle/Application/.jbroot-not-valid!/var/mobile/Documents",
    "/var/containers/Bundle/Application/random/.jbroot-A1/var/mobile/Documents",
    "/var/containers/Bundle/Application/.jbroot-A1/var/mobile/Documents/child",
    "/var/mobile/Containers/Data/Application/.jbroot-A1/var/mobile/Documents"
] {
    check("rejects noncanonical or arbitrary path: \(rejected)", normalizedRootHideDocuments(rejected) == nil)
}

check("production resolves app-visible Documents then validates its real path shape",
      rootfs.contains("active.resolvingSymlinksInPath().standardizedFileURL")
        && rootfs.contains("rootHideDocumentsPath(fromResolvedPath: resolved.path)")
        && rootfs.contains("isRealDirectory(URL(fileURLWithPath: path, isDirectory: true))"))

// [T-roothide-documents-discovery] The device still reported "Documents does
// not resolve to a RootHide jbroot" after the shape list was extended, because
// `/var/mobile/Documents` is not a symlink under RootHide: only path *lookups*
// are redirected. The resolver therefore has to fall back to strict jbroot
// candidates. These checks keep the production pattern list — not a copy of it
// — as the single source of truth for the accepted shapes, and pin the
// fail-closed candidate rules that decide what may become the .deb destination.

/// Read the production `rootHideDocumentsShapes` literals so the test cannot
/// drift away from the shipped patterns.
func productionShapes(_ text: String) -> [String] {
    guard let open = text.range(of: "static let rootHideDocumentsShapes = ["),
          // The patterns themselves end in `$"` and contain a `]` character
          // class, so the array close is located by its own indented line.
          let close = text.range(of: "\n    ]", range: open.upperBound..<text.endIndex) else { return [] }
    return text[open.upperBound..<close.lowerBound]
        .components(separatedBy: "\n")
        .compactMap { line in
            var trimmed = line.trimmingCharacters(in: .whitespaces)
            // The last element of a Swift array literal has no trailing comma.
            if trimmed.hasSuffix(",") { trimmed = String(trimmed.dropLast()) }
            guard trimmed.hasPrefix("#\"") else { return nil }
            let literal = trimmed
            guard literal.hasSuffix("\"#") else { return nil }
            return String(literal.dropFirst(2).dropLast(2))
        }
}

let shapes = productionShapes(rootfs)
print("production shapes: \(shapes.count)")
check("production exposes both RootHide Documents shapes to the resolver",
      shapes.count == 2
        && shapes.contains { $0.contains("Shared/AppGroup") }
        && shapes.contains { $0.contains("Bundle/Application") })

func acceptsProductionShape(_ path: String) -> Bool {
    var normalized = URL(fileURLWithPath: path, isDirectory: true).standardizedFileURL.path
    for prefix in ["/rootfs/private/", "/private/"] where normalized.hasPrefix(prefix) {
        normalized = String(normalized.dropFirst(prefix.count - 1))
        break
    }
    return shapes.contains { normalized.range(of: $0, options: .regularExpression) != nil }
}

check("production shapes accept the reported device path and the AppGroup layout",
      acceptsProductionShape(activeDevicePath)
        && acceptsProductionShape("/private" + activeDevicePath)
        && acceptsProductionShape("/rootfs/private" + activeDevicePath)
        && acceptsProductionShape("/var/mobile/Containers/Shared/AppGroup/.jbroot-A1_B-9/var/mobile/Documents"))
for rejected in [
    "/var/mobile/Documents",
    "/private/var/mobile/Documents",
    "/var/mobile/Containers/Shared/AppGroup/.jbroot-/var/mobile/Documents",
    "/var/mobile/Containers/Shared/AppGroup/.jbroot-bad!/var/mobile/Documents",
    "/var/containers/Bundle/Application/random/.jbroot-A1/var/mobile/Documents",
    "/var/containers/Bundle/Application/.jbroot-A1/var/mobile/Documents/child"
] {
    check("production shapes reject \(rejected)", !acceptsProductionShape(rejected))
}

check("jbroot discovery only accepts strict .jbroot-<token> components",
      rootfs.contains("static func isRootHideJbrootComponent(")
        && rootfs.contains("guard name.hasPrefix(rootHideJbrootPrefix)")
        && rootfs.contains("let token = name.dropFirst(rootHideJbrootPrefix.count)")
        && rootfs.contains("character == \"_\" || character == \"-\"")
        && rootfs.contains("static let rootHideJbrootPrefix = \".jbroot-\""))
check("jbroot discovery is limited to the two RootHide parents",
      rootfs.contains("static let rootHideJbrootParents = [")
        && rootfs.contains("\"/var/containers/Bundle/Application\",")
        && rootfs.contains("\"/var/mobile/Containers/Shared/AppGroup\"")
        && rootfs.contains("guard rootHideJbrootParents.contains(parent), isRootHideJbrootComponent(name)")
        && !rootfs.contains("FileManager.default.enumerator(atPath: \"/\")"))
check("discovery probes the verified objects read-only through lstat",
      rootfs.contains("private static func rootHideDirectoryIdentity(")
        && rootfs.contains("let result = follow ? stat(path, &info) : lstat(path, &info)")
        && rootfs.contains("RootHideDirectoryIdentity(device: info.st_dev, inode: info.st_ino)")
        && !rootfs.contains("createDirectory(at: URL(fileURLWithPath: path"))
check("a redirected active Documents lookup must match the candidate identity",
      rootfs.contains("let activeIdentity = rootHideDirectoryIdentity(\"/var/mobile/Documents\", follow: true)")
        && rootfs.contains("literal != activeIdentity")
        && rootfs.contains("if activeIsRedirected, let activeIdentity {")
        && rootfs.contains("guard identity == activeIdentity else {")
        && rootfs.contains(".identityMismatch"))
// [T-roothide-documents-alias] Path-only dedup reported two spellings of ONE
// tree (Bundle/Application and Shared/AppGroup) as `competing-candidates`,
// which blocked every RootFS operation and repeated on every refresh. Dedup is
// now by real identity, an alias is named as such, and a genuine conflict is
// resolved by evidence (which candidate actually holds a MinisDev payload).
check("candidates are deduplicated by real device+inode, not by path spelling",
      rootfs.contains("guard let identity = rootHideDirectoryIdentity(documents, follow: false) else {")
        && rootfs.contains("if let existing = verified.first(where: { $0.identity == identity }) {")
        && rootfs.contains("status: .duplicateAlias")
        && rootfs.contains("var identity: String = \"\"")
        && rootfs.contains("static func identitySummary(_ identity: RootHideDirectoryIdentity) -> String {"))
check("a genuine multi-directory conflict prefers the candidate holding a MinisDev payload",
      rootfs.contains("let withPayload = verified.filter { candidate in")
        && rootfs.contains("return isRealDirectory(target) || pathExistsIncludingSymlink(target)")
        && rootfs.contains("if withPayload.count == 1 {")
        && rootfs.contains("verified = withPayload"))
check("discovery fails closed only when candidates genuinely compete",
      rootfs.contains("if verified.count == 1, let only = verified.first {")
        && rootfs.contains("if verified.count > 1 {")
        && rootfs.contains(".competing)")
        && rootfs.contains("record(\"jbroot-scan\"")
        && rootfs.contains("documentsPath: nil, jbrootPath: nil,"))
check("the conflict diagnostic names every candidate and its identity",
      rootfs.contains("log.error(\"RootHide Documents ambiguous: \\(")
        && rootfs.contains("static func describe(_ probe: RootHideDocumentsProbe, includeIdentity: Bool) -> String {")
        && rootfs.contains("var diagnosticLogLine: String {")
        && rootfs.contains("log.error(\"RootHide Documents probes: \\(resolution.diagnosticLogLine)\")")
        && rootfs.contains("let competing = probes.filter { $0.status == .competing || $0.status == .duplicateAlias }"))
check("environment source never bypasses the jbroot shape check",
      rootfs.contains("for key in [\"JBROOT\", \"ROOTHIDE_JBROOT\", \"jbroot\"]")
        && rootfs.contains("guard rootHideJbrootPath(normalized) != nil else {")
        && rootfs.contains(".notAJbroot)"))
check("failure reason names each probe and stays bounded for the UI label",
      rootfs.contains("var failureReason: String {")
        && rootfs.contains("for probe in ordered.prefix(4) {")
        && rootfs.contains("return joined.count <= 240 ? joined : String(joined.prefix(239)) + \"…\"")
        && rootfs.contains("record(\"active-documents\", \"/var/mobile/Documents\", resolved.path,")
        && rootfs.contains("case activeUnreadable = \"active-documents-unreadable\"")
        && rootfs.contains(".noDocuments)")
        && rootfs.contains("log.error(\"RootHide Documents unresolved: \\(reason)\")"))
check("state failure carries the concrete probes instead of one opaque sentence",
      rootfs.contains("rootHideDocumentsState(resolution: rootHideDocumentsResolution())")
        && rootfs.contains("resolution: RootHideDocumentsResolution")
        && rootfs.contains("guard let path = resolution.documentsPath else {")
        && rootfs.contains("let reason = resolution.failureReason.isEmpty")
        && rootfs.contains("? AppLocalized(\"Active Documents does not resolve to a RootHide jbroot.\")")
        && rootfs.contains(": resolution.failureReason")
        && rootfs.contains("return .unavailable(reason)")
        && rootfs.contains("static func rootHideDocumentsDiagnostic() -> String {"))
check("deployment gates the state on the same resolution it hands to the shell",
      rootfs.contains("let hiddenResolution = rootHideDocumentsResolution()")
        && rootfs.contains("switch rootHideDocumentsState(resolution: hiddenResolution) {")
        && rootfs.contains("let hiddenDocuments = hiddenResolution.documentsPath ?? \"\"")
        && rootfs.contains("try adaptV2EntryPoint(at: stage.appendingPathComponent(\"v2/build-v2.py\"),\n                              hiddenDocuments: hiddenDocuments)"))
check("shell re-validates the pinned Documents shape instead of trusting it",
      rootfs.contains("valid_docs() { case \"$1\" in /var/mobile/Containers/Shared/AppGroup/.jbroot-*/var/mobile/Documents|/var/containers/Bundle/Application/.jbroot-*/var/mobile/Documents) return 0;; *) return 1;; esac; }")
        && rootfs.contains("if ! valid_docs \"$D\"; then ")
        && rootfs.contains("P=$(readlink -f /var/mobile/Documents); ")
        && rootfs.contains("[ -d \\\"$D\\\" ] || { echo 'Refusing: RootHide Documents is not a directory' >&2; exit 2; }; ")
        && rootfs.contains("valid_jbroot \\\"$J\\\" || { echo 'Refusing: invalid RootHide jbroot component' >&2; exit 2; }; "))
check("v2 pin is written only after the strict shape check",
      rootfs.contains("guard hiddenDocuments.isEmpty")
        && rootfs.contains("|| rootHideDocumentsPath(fromResolvedPath: hiddenDocuments) == hiddenDocuments else {")
        && rootfs.contains("let pinnedNeedle = \"'__MINIS_PINNED_HIDDEN_DOCS__'\"")
        && rootfs.contains("guard source.components(separatedBy: pinnedNeedle).count == 3 else {")
        && rootfs.contains("with: pythonStringLiteral(hiddenDocuments))")
        && !rootfs.contains("os.environ.get('MINIS_HIDDEN_DOCUMENTS', '')"))

check("production explicitly recognizes Bundle/Application and AppGroup jbroot layouts",
      rootfs.contains("^/var/containers/Bundle/Application/\\.jbroot-")
        && rootfs.contains("^/var/mobile/Containers/Shared/AppGroup/\\.jbroot-"))
// [T-minisdev-roothide-removal] The old contract was "read-only, no removal
// API", which dead-ended the user: the copy was detected, blocked every new
// deployment, and could not be acted on. The new contract is "explicit removal
// of exactly one verified directory", and it is narrower than a plain delete:
// re-derived inside the delete, strict jbroot shape re-checked, real directory
// (not a symlink), only `<documents>/MinisDev`, rename-aside rollback, and the
// post-condition is `.absent`.
check("the RootHide copy can be removed, but only through the verified plan",
      rootfs.contains("static func removeRootHideMinisDev(_ plan: RootHideRemovalPlan) throws -> URL {")
        && rootfs.contains("static func removeRootHideMinisDevWhileLocked(_ plan: RootHideRemovalPlan) throws -> URL {")
        && rootfs.contains("static func rootHideRemovalPlan(")
        && rootfs.contains("struct RootHideRemovalPlan: Equatable {")
        && view.contains("func removeRootHideMinisDevCopy()"))
check("the removal re-derives the target instead of trusting the plan path",
      rootfs.contains("// Re-derive; never trust the plan's path on its own.")
        && rootfs.contains("documentsPath == plan.documentsPath")
        && rootfs.contains("guard target.standardizedFileURL == plan.directory.standardizedFileURL else {")
        && rootfs.contains("rootHideDocumentsPath(fromResolvedPath: documentsPath) == documentsPath"))
check("the removal refuses a symlink or a name outside the verified Documents",
      rootfs.contains("guard isRealDirectory(documents), !isSymlink(documents) else {")
        && rootfs.contains("guard isRealDirectory(target), !isSymlink(target) else {")
        && rootfs.contains("throw InstallError.rootHideNotManaged"))
check("an unverified conflict directory requires the explicit confirmation kind",
      rootfs.contains("case .unmanagedConflict")
        && rootfs.contains("guard plan.kind == .unmanagedConflict else { throw InstallError.rootHideNotManaged }"))
check("the removal is rename-aside with rollback and re-scans the post-condition",
      rootfs.contains("let trash = documents.appendingPathComponent(\".MinisDev.remove-\\(UUID().uuidString)\"")
        && rootfs.contains("try? fm.moveItem(at: trash, to: target)")
        && rootfs.contains("invalidateRootHideDocumentsScan()")
        && rootfs.contains("log.error(\"[MinisDev] RootHide Documents copy still present after removal\")"))
check("the removal UI names the detected kind and the exact directory",
      view.contains("var rootHideRemovalConfirmationMessage: String {")
        && view.contains("func removeRootHideMinisDevCopy()")
        && view.contains("Remove Legacy RootHide Documents Copy")
        && view.contains("showRootHideRemovalConfirmation")
        && view.contains("canRemoveRootHideMinisDevCopy"))
check("the discovery scan is cached and only re-derived on an explicit refresh",
      rootfs.contains("static func cachedRootHideStateAndPlan()")
        && rootfs.contains("static func cachedMinisDevSnapshot()")
        && rootfs.contains("static func invalidateRootHideDocumentsScanIfNeeded(force: Bool) {")
        && rootfs.contains("guard force else { return }")
        && view.contains("func refresh(force: Bool = false) {"))
check("a completed deploy or removal invalidates the cached scan",
      view.contains("if forceRefresh { MinisDevEnvironmentInstaller.invalidateRootHideDocumentsScan() }")
        && view.contains("finishMinisDevOperation(success: true,\n                                                 message: AppLocalized(\"Legacy RootHide Documents environment removed.\"),\n                                                 forceRefresh: true)"))
check("legacy and managed RootHide copies are still recognised for display",
      view.contains("minisDevHasLegacyRootHideCopy")
        && rootfs.contains("? .legacy(path: target)")
        && rootfs.contains("isCompletePayload(at: target)"))
// The controls are deliberately no longer greyed out for an unresolved RootHide
// state (a dead-looking button explains nothing). Instead every entry point
// answers the tap with the concrete reason, which now carries the discovery
// probes, and only an operation in flight locks the controls.
check("unresolved RootHide state blocks both entry points with a reason, not a dead control",
      view.contains("minisDevDeploymentUnavailableReason")
        && view.contains("presentMinisDevBlocker")
        && view.contains("func beginMinisDevFileImport()")
        && view.contains("guard isRootHideTargetResolved else {")
        && view.contains("if isBlockedByExistingRootHideCopy {")
        && view.contains("viewModel.isProcessing || viewModel.isMinisDevOperation"))
check("both legacy and marker-managed RootHide copies still block deployment until removed",
      view.contains("case .installed, .legacy, .conflict, .unavailable: return true")
        && view.contains("if case .installed = minisDevRootHideState { return true }")
        && view.contains("if case .legacy = minisDevRootHideState { return true }")
        && view.contains("case .installed, .legacy:")
        && view.contains("func importMinisDevArchive(from url: URL)")
        && view.contains("func downloadMinisDevFromURL()")
        && view.contains("if let reason = minisDevDeploymentUnavailableReason"))
check("device-shell download resolver and generated v2 resolver support Bundle/Application jbroot",
      rootfs.components(separatedBy: "/var/containers/Bundle/Application/.jbroot-*/var/mobile/Documents").count >= 5
        && rootfs.contains("/var/(?:mobile/Containers/Shared/AppGroup|containers/Bundle/Application)/\\.jbroot-"))
check("RootHide Downloads is still checked as a non-symlink writable directory",
      rootfs.contains("hidden Downloads is a symlink")
        && rootfs.contains("test ! -L ")
        && rootfs.contains("test -w "))
// [T-minisdev-roothide-removal] Supersedes the pinned "no removal" assertion.
// The RootFS copy still has its own separate removal, and the RootHide button
// is labelled for the RootHide copy so the two can never be confused.
check("the RootFS copy keeps its own removal and the RootHide copy has a distinct one",
      view.contains("Remove MinisDev Environment")
        && view.contains("Remove RootHide Documents Copy")
        && view.contains("Remove Legacy RootHide Documents Copy")
        && rootfs.contains("static func remove() throws"))

// MARK: - Device-free behaviour of the discovery rule
//
// The production functions are source-checked above, but the *decision* they
// make can also be replayed here with no device: the candidate filter, the
// unique-candidate rule and the failure reason are pure string/plumbing work.
// That layer is exactly what produced the opaque device message, so it is
// worth an executable check rather than only a `contains` on source text.

let productionParents = ["/var/containers/Bundle/Application",
                          "/var/mobile/Containers/Shared/AppGroup"]

func productionJbrootComponent(_ name: String) -> Bool {
    guard name.hasPrefix(".jbroot-") else { return false }
    let token = name.dropFirst(".jbroot-".count)
    guard !token.isEmpty else { return false }
    return token.allSatisfy {
        $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_" || $0 == "-")
    }
}

/// Replay of `rootHideJbrootPath`: a fixed parent plus one strict component.
func productionJbrootPath(_ path: String) -> String? {
    var normalized = URL(fileURLWithPath: path, isDirectory: true).standardizedFileURL.path
    for prefix in ["/rootfs/private/", "/private/"] where normalized.hasPrefix(prefix) {
        normalized = String(normalized.dropFirst(prefix.count - 1))
        break
    }
    let parent = (normalized as NSString).deletingLastPathComponent
    let name = (normalized as NSString).lastPathComponent
    guard productionParents.contains(parent), productionJbrootComponent(name) else { return nil }
    return normalized
}

/// Replay of step 3: keep candidates that hold a real Documents directory,
/// accept exactly one, and fail closed on a tie.
enum DiscoveryOutcome: Equatable {
    case accepted(String)
    case rejected(Int)
}

func replayDiscovery(candidates: [String], readable: Set<String>) -> DiscoveryOutcome {
    var verified: [String] = []
    for candidate in candidates {
        guard let jbroot = productionJbrootPath(candidate) else { continue }
        let documents = jbroot + "/var/mobile/Documents"
        guard readable.contains(documents), !verified.contains(documents) else { continue }
        verified.append(documents)
    }
    if verified.count == 1 { return .accepted(verified[0]) }
    return .rejected(verified.count)
}

let deviceJbroot = "/var/containers/Bundle/Application/.jbroot-07E07C4907A52050"
let deviceDocuments = deviceJbroot + "/var/mobile/Documents"
check("the reported device jbroot validates as a candidate",
      productionJbrootPath(deviceJbroot) == deviceJbroot)
check("the reported device Documents becomes the accepted destination",
      replayDiscovery(candidates: [deviceJbroot], readable: [deviceDocuments])
        == .accepted(deviceDocuments))
check("a jbroot without a real Documents directory is not selected",
      replayDiscovery(candidates: [deviceJbroot], readable: []) == .rejected(0))
check("two competing jbroots fail closed instead of picking one",
      replayDiscovery(candidates: [deviceJbroot,
                                   "/var/mobile/Containers/Shared/AppGroup/.jbroot-OTHERS"],
                      readable: [deviceDocuments,
                                 "/var/mobile/Containers/Shared/AppGroup/.jbroot-OTHERS/var/mobile/Documents"])
        == .rejected(2))
check("the same jbroot reached twice still yields one candidate",
      replayDiscovery(candidates: [deviceJbroot, "/private" + deviceJbroot],
                      readable: [deviceDocuments])
        == .accepted(deviceDocuments))
for invalid in ["/var/containers/Bundle/Application/.jbroot-",
                "/var/containers/Bundle/Application/.jbroot-bad!",
                "/var/containers/Bundle/Application/not-a-jbroot",
                "/var/mobile/Documents/.jbroot-A1",
                "/var/mobile/Containers/Data/Application/.jbroot-A1"] {
    check("candidate rejected before any directory probe: \(invalid)",
          productionJbrootPath(invalid) == nil)
}

/// Replay of `failureReason`: every probe is named, the text stays bounded, and
/// a failing run never reports success.
struct DiscoveryProbe: Equatable {
    let source: String
    let path: String
    let resolved: String
    let status: String
}

func replayFailureReason(_ probes: [DiscoveryProbe]) -> String {
    var parts: [String] = []
    for probe in probes.prefix(4) {
        let display = probe.resolved.isEmpty || probe.resolved == probe.path
            ? probe.path
            : probe.path + "→" + probe.resolved
        parts.append("\(probe.source) \(display) [\(probe.status)]")
    }
    let joined = parts.isEmpty ? "no-candidate" : parts.joined(separator: "; ")
    return joined.count <= 240 ? joined : String(joined.prefix(239)) + "…"
}

let deviceProbes = [
    DiscoveryProbe(source: "active-documents", path: "/var/mobile/Documents",
                   resolved: "/private/var/mobile/Documents", status: "not-a-jbroot-path"),
    DiscoveryProbe(source: "jbroot-sibling", path: deviceJbroot,
                   resolved: "", status: "jbroot-has-no-documents")
]
let deviceReason = replayFailureReason(deviceProbes)
check("failure reason names both the active path and its resolved value",
      deviceReason.contains("active-documents /var/mobile/Documents→/private/var/mobile/Documents"))
check("failure reason names the rejected jbroot and the failing step",
      deviceReason.contains(deviceJbroot + " [jbroot-has-no-documents]"))
check("failure reason stays inside one line of UI text",
      deviceReason.count <= 240)
let longReason = replayFailureReason((0..<8).map {
    DiscoveryProbe(source: "jbroot-sibling",
                   path: "/var/mobile/Containers/Shared/AppGroup/.jbroot-CANDIDATE\($0)",
                   resolved: "", status: "jbroot-has-no-documents")
})
check("a long failure reason is truncated, never unbounded",
      longReason.count == 240 && longReason.hasSuffix("…"))
check("an empty probe list still produces a reason",
      replayFailureReason([]) == "no-candidate")

if failures > 0 { exit(1) }
print("RootHideReachabilityTests passed")
