#!/usr/bin/env swift
// Run with `swift src/ios/MinisTests/Standalone/MinisDevGenericArchiveTests.swift`.
//
// [T-minisdev-generic-archive] Source contracts for the generic environment
// installer. Foundation only: this pins the SECURITY SHAPE of the code, because
// the failure mode here is "unpacked something unsafe into /root", not a wrong
// label.
import Foundation

let ios = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
func source(_ path: String) -> String {
    (try? String(contentsOf: ios.appendingPathComponent(path), encoding: .utf8)) ?? ""
}
func section(_ text: String, from start: String, to end: String) -> String {
    guard let a = text.range(of: start) else { return "" }
    guard let b = text.range(of: end, range: a.upperBound..<text.endIndex) else { return "" }
    return String(text[a.lowerBound..<b.lowerBound])
}

let rootfs = source("iSH/RootfsManager.swift")
let view = source("Views/Rootfs/RootfsManagementView.swift")

var failures = 0
func check(_ label: String, _ ok: Bool) {
    print(ok ? "PASS \(label)" : "FAIL \(label)")
    if !ok { failures += 1 }
}

// MARK: - 1. Format detection is by magic bytes

let detect = section(rootfs, from: "static func detectEnvironmentArchiveFormat(", to: "enum EnvironmentArchiveLimits")
check("format detection exists and is a pure sniff of the first bytes",
      !detect.isEmpty
        && detect.contains("guard let head = try? handle.read(upToCount: 512), !head.isEmpty"))
check("RAR is recognised by BOTH signatures so it can be refused by name",
      detect.contains("0x52, 0x61, 0x72, 0x21, 0x1A, 0x07, 0x01, 0x00")
        && detect.contains("0x52, 0x61, 0x72, 0x21, 0x1A, 0x07, 0x00"))
check("zip/gzip/xz/bzip2/zstd magic are all recognised",
      detect.contains("0x50, 0x4B, 0x03, 0x04")
        && detect.contains("0x1F, 0x8B")
        && detect.contains("0xFD, 0x37, 0x7A, 0x58, 0x5A, 0x00")
        && detect.contains("0x42, 0x5A, 0x68")
        && detect.contains("0x28, 0xB5, 0x2F, 0xFD"))
check("tar is recognised by the offset-257 ustar magic, not the extension",
      detect.contains("if has(Array(\"ustar\".utf8), at: 257) { return .tar }"))
check("the supported set is exactly zip/gzip/tar/xz",
      rootfs.contains("case .zip, .gzip, .tar, .xz: return true")
        && rootfs.contains("case .bzip2, .zstd, .rar, .unknown: return false"))

// MARK: - 2. RAR is refused by name, before any work

check("a RAR is refused with an actionable message, not a generic failure",
      rootfs.contains("if format == .rar {")
        && rootfs.contains("AppLocalized(\"RAR archives are not supported. Extract the environment and re-export it as a ZIP or a .tar.gz, then choose that file.\")")
        && rootfs.contains("throw InstallError.unsupportedEnvironmentArchive("))
check("an unrecognised file names the formats that DO work",
      rootfs.contains("AppLocalized(\"This file is not a recognised environment archive. Supported formats are ZIP, TAR, TAR.GZ/.TGZ and TAR.XZ.\")"))
check("the UI refuses RAR before it copies or deploys anything",
      view.contains("if format == .rar {")
        && view.contains("return .refused(AppLocalized(\"RAR archives are not supported.")
        && view.contains("case .refused(let reason):"))

// MARK: - 3. XZ is probed, never assumed

let probe = section(rootfs, from: "static func environmentDecoderAvailability(", to: "private static func extractEnvironmentArchiveViaDeviceShell(")
check("decoder availability is probed once and cached",
      !probe.isEmpty
        && probe.contains("if let cached = cachedDecoderAvailability, !reset {")
        // The cache lives beside the other static state immediately before
        // the function; the function-only excerpt cannot contain its declaration.
        && rootfs.contains("private static var cachedDecoderAvailability: EnvironmentDecoderAvailability?"))
check("the probe uses the SPAWNING shell overload, not the in-process builtin",
      probe.contains("handle: handle ?? DeviceShellProcessHandle()")
        && probe.contains("onLine: { _ in }, onPartial: { _ in }")
        && probe.contains("useRootPersona: false"))
check("the probe asks for tar/gzip/xz/bunzip2/zstd",
      probe.contains("for c in tar gzip xz bunzip2 zstd; do")
        && probe.contains("case \"xz\": availability.xz = present"))
check("XZ extraction requires BOTH tar and xz",
      rootfs.contains("case .xz: return tar && xz ? nil : (tar ? \"xz\" : \"tar\")"))
check("a missing decoder fails with the missing tool's name",
      rootfs.contains("if let missing = availability.missing(for: format) {")
        && rootfs.contains("throw InstallError.missingHostTool(missing)"))
check("no decoder means a hard error, never a silent partial success",
      rootfs.contains("guard listResult.exitCode == 0, !listResult.timedOut else {")
        && rootfs.contains("guard extractResult.exitCode == 0, !extractResult.timedOut else {"))

// MARK: - 4. Traversal / bomb / symlink guards

let extract = section(rootfs, from: "private static func extractEnvironmentArchiveViaDeviceShell(", to: "static func verifyExpandedTreeLimits(")
check("the archive is LISTED before anything is written",
      !extract.isEmpty
        && extract.contains("tar \\(listFlags) \\(archive)")
        && extract.range(of: "tar \\(listFlags)")!.lowerBound
            < extract.range(of: "tar \\(extractFlags)")!.lowerBound)
check("the listing refuses absolute paths and `..` before extraction",
      extract.contains("guard !trimmed.hasPrefix(\"/\"),")
        && extract.contains("!trimmed.split(separator: \"/\").contains(\"..\")")
        && extract.contains("throw InstallError.invalidPayload(String(format: AppLocalized(\"The archive contains an unsafe path: %@\"), trimmed))"))
check("the entry count is bounded before extraction",
      extract.contains("guard entries.count <= EnvironmentArchiveLimits.entries else {"))
check("extraction does not trust tar with ownership or a guessed strip level",
      extract.contains("--no-same-owner --no-same-permissions")
        // The comment explaining the decision mentions the flag; the COMMAND
        // must not use it, so match the argument position rather than the word.
        && !extract.contains("-C \\(stagePath) --strip-components"))
check("the expanded tree is walked with lstat and every path pinned under the stage",
      rootfs.contains("guard standardized == rootPath || standardized.hasPrefix(rootPath + \"/\") else {")
        && rootfs.contains("guard lstat(entry.path, &info) == 0 else { continue }"))
check("a symlink pointing outside the archive is refused",
      rootfs.contains("let resolved = entry.resolvingSymlinksInPath().standardizedFileURL.path")
        && rootfs.contains("AppLocalized(\"The archive contains a symlink that points outside it: %@\")"))
check("device nodes and other special files are refused",
      rootfs.contains("guard kind == mode_t(S_IFREG) || kind == mode_t(S_IFDIR) else {")
        && rootfs.contains("AppLocalized(\"The archive contains an unsupported special file: %@\")"))
check("a decompression bomb is capped per entry and in total",
      rootfs.contains("guard Int64(entry.uncompressedSize) <= EnvironmentArchiveLimits.singleEntryBytes else {")
        && rootfs.contains("guard total <= EnvironmentArchiveLimits.expandedBytes else {")
        && rootfs.contains("static let expandedBytes: Int64 = 4 * 1024 * 1024 * 1024")
        && rootfs.contains("static let singleEntryBytes: Int64 = 2 * 1024 * 1024 * 1024")
        && rootfs.contains("static let entries: Int = 200_000"))
check("the in-app ZIP path rejects traversal and refuses to materialise links",
      rootfs.contains("guard !entry.path.hasPrefix(\"/\"), !parts.contains(\"..\"), !parts.contains(\".\"),")
        && rootfs.contains("guard entry.unixMode == 0 || (entry.unixMode & UInt32(S_IFMT)) == UInt32(S_IFREG) else {")
        && rootfs.contains("// symlink is skipped rather than materialised"))

// MARK: - 5. Only a real build environment is accepted

check("the environment fingerprint is the same rule the RootHide copy uses",
      rootfs.contains("static func looksLikeBuildEnvironment(root: URL) -> Bool {")
        && rootfs.contains("guard isDir(\"v1\"), isDir(\"v2\"), isDir(\"shared/theos\"),")
        && rootfs.contains("isFile(\"v1/build-project.sh\"), isFile(\"v2/build-v2.py\") else { return false }"))
check("an arbitrary archive is refused instead of being unpacked into /root",
      rootfs.contains("throw InstallError.invalidPayload(AppLocalized(\"The archive does not contain a recognised build environment: it needs v1/build-project.sh, v2/build-v2.py and shared/theos.\"))"))
check("the tree root is located deterministically (top level or one wrapper)",
      rootfs.contains("static func locateBuildEnvironmentRoot(in stage: URL) throws -> URL {")
        && rootfs.contains("if looksLikeBuildEnvironment(root: stage) { return stage }")
        && rootfs.contains("![\"__MACOSX\"].contains($0.lastPathComponent)"))

// MARK: - 6. The pinned kit path is untouched

check("the pinned kit still verifies size, SHA-256 and the inner tar",
      rootfs.contains("guard size == archiveByteCount else { throw InstallError.wrongSize(size) }")
        && rootfs.contains("guard try sha256(of: sourceURL, progress: { _ in }, isCancelled: { handle.isCancelled }) == archiveSHA256 else {")
        && rootfs.contains("innerTarByteCount")
        && rootfs.contains("toolchainSHA256"))
check("the pinned ZIP locates one safe named MinisDevOfflineKit.tar.gz",
       rootfs.contains("guard matches.count == 1, let entry = matches.first else {")
         && rootfs.contains("parts.last == \"MinisDevOfflineKit.tar.gz\"")
         && rootfs.contains("isPinnedMinisDevArchive(from sourceURL: URL)"))
check("a generic deploy writes a DIFFERENT marker so it cannot pass as the pinned kit",
       rootfs.contains("static let genericMarkerName = \".minisdev-generic.json\"")
        && rootfs.contains("static let genericMarkerId = \"com.openminis.app.minisdev-generic/v1\"")
        && rootfs.contains("struct GenericInstallMarker: Codable {"))
check("flat v3 digest is allowlisted and generic receipt checks provenance plus structure",
      rootfs.contains("6ec64ca9de64ac4a29c3974083d1332a782244c9dad2915a2cfcb61b3c945351")
        && rootfs.contains("isApprovedGenericSourceDigest(marker.archiveSHA256)")
        && rootfs.contains("looksLikeBuildEnvironment(root: targetHostURL)"))
check("import route uses exact archive or extracted payload SHA-256, not size/suffix alone",
      view.contains("RootfsManager.sourceDigest(url)")
        && view.contains("digest == MinisDevEnvironmentInstaller.archiveSHA256")
        && view.contains("digest == MinisDevEnvironmentInstaller.flatV3ArchiveSHA256")
        && view.contains("defer { try? FileManager.default.removeItem(at: payload) }")
        && !view.contains("archive.filter({ $0.lowercased().hasSuffix(\".tar.gz\") }).count == 1"))
check("generic installer refuses unapproved source digests before extraction",
      rootfs.contains("isApprovedGenericSourceDigest(sourceDigest)")
        && rootfs.contains("This generic archive digest is not approved for MinisDev deployment."))
check("legacy import verifies fixed outer digest, manifest coverage and inner tar pin",
      rootfs.contains("digest == archiveSHA256")
        && rootfs.contains("Legacy kit SHA256SUMS does not uniquely cover all archive files")
        && rootfs.contains("innerSize == innerTarByteCount")
        && rootfs.contains("innerRow.0 == innerTarSHA256")
        && rootfs.contains("tar -xf \\(innerTarPath) -C \\(stagePath) --strip-components=1"))
check("only exact legacy or flat-v3 digest chooses an approved import route",
      view.contains("digest == MinisDevEnvironmentInstaller.archiveSHA256")
        && view.contains("digest == MinisDevEnvironmentInstaller.flatV3ArchiveSHA256")
        && view.contains("This gzip archive is not an approved MinisDev build archive."))

// MARK: - 7. Atomic swap and no main-thread IO

check("the generic deploy stages beside the target and swaps atomically",
      rootfs.contains("let stage = rootHostURL.appendingPathComponent(\".MinisDev.stage-\\(transaction)\", isDirectory: true)")
        && rootfs.contains("try fm.moveItem(at: stage, to: targetHostURL)")
        && rootfs.contains("try Self.reserveOwnedStage(at: stage, transactionId: transaction)"))
check("a failed metadata registration rolls the previous tree back",
      rootfs.contains("try Self.writeJournal(TransactionJournal(phase: .rollbackTargetNeedsRegistration,")
        && rootfs.contains("try fm.moveItem(at: backup, to: targetHostURL)"))
check("the generic path refuses while the kernel is mounted",
      rootfs.contains("guard isRegularFile(sourceURL), !isSymlink(sourceURL) else {")
        && section(rootfs, from: "private static func installGenericEnvironmentWhileLocked(",
                   to: "// Extraction.")
             .contains("throw InstallError.kernelAlreadyBooted"))
check("the generic path refuses a RootFS that is not installed",
      section(rootfs, from: "private static func installGenericEnvironmentWhileLocked(",
              to: "// Extraction.")
          .contains("guard RootfsManager.shared.isInstalled else { throw InstallError.rootfsMissing }"))
check("extraction runs off the main thread",
      view.contains("func confirmGenericEnvironmentDeployment(archive: URL,")
        && view.contains("DispatchQueue.global(qos: .userInitiated).async {\n            // This deploy owns `archive` from here on."))
check("deploy refuses when a RootHide copy would be duplicated",
      rootfs.contains("case .installed, .legacy, .conflict:\n            throw InstallError.targetConflict"))

// MARK: - 8. UI wiring

check("the deck names the format instead of quoting the pinned digest",
      view.contains("Replace the managed environment with this %@ archive at Linux /root/MinisDev?")
        && view.contains("This is not the pinned Minis kit, so its contents are not checksum-verified."))
check("the import route is decided once from the bytes",
      view.contains("static func importRoute(for url: URL,")
        && view.contains("static func stageImportedArchive(route: ImportRoute,")
        && view.contains("case .generic(let genericFormat):"))
check("a generic archive keeps its original suffix through staging",
       view.contains("appendingPathComponent(\"MinisDev-import-\\(UUID().uuidString).\\(suffix.isEmpty ? \"bin\" : suffix)\")"))
check("agent capability snapshot has a cheap revision and mutation invalidation",
      rootfs.contains("static func agentCapabilityRevision() -> UInt64")
        && rootfs.contains("static func capabilitySnapshotForAgent() -> (revision: UInt64, fragment: String)")
        && rootfs.contains("static func invalidateAgentCapabilitySnapshot()"))
check("agent capability accessor computes current state and returns complete build facts",
      rootfs.contains("static func capabilitySnapshotForAgent() -> (revision: UInt64, fragment: String)")
        && rootfs.contains("switch state() {")
        && rootfs.contains("/root/MinisDev") && rootfs.contains("build-v2.py")
        && rootfs.contains("build-tipa.py") && rootfs.contains("build-only")
        && rootfs.contains("RootHide arm64e") && rootfs.contains("iPhoneOS16.4 SDK")
        && !rootfs.contains("refreshCapabilitySnapshotForAgent")
        && !rootfs.contains("hidden.documentsPath.map { \"\\($0)/Downloads\""))

print(failures == 0 ? "PASS MinisDevGenericArchive" : "FAILURES \(failures)")
exit(failures == 0 ? 0 : 1)
