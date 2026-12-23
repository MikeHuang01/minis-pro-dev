#!/usr/bin/env swift
// [T-minisdev-rootfs-install] Source-level contract for the opt-in, local-only
// MinisDev deployment. The archive is personal-use licensed, so the test pins
// its digest and checks that this app never embeds it, installs its native
// packages, touches AOJIT state, or writes the environment to ordinary iOS
// Documents. Device/runtime tests are separate because this harness runs
// without a RootHide iPhone.
//
// Run: swift MinisDevRootfsInstallerTests.swift
import Foundation

let ios = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
func source(_ relative: String) -> String {
    (try? String(contentsOf: ios.appendingPathComponent(relative), encoding: .utf8)) ?? ""
}
var failures = 0
func check(_ name: String, _ condition: Bool) {
    print(condition ? "PASS \(name)" : "FAIL \(name)")
    if !condition { failures += 1 }
}

let rootfs = source("iSH/RootfsManager.swift")
let view = source("Views/Rootfs/RootfsManagementView.swift")
let shell = source("Agent/Chat/AIChatViewModel+ISHCommand.swift")
let terminal = source("Views/Rootfs/ISHTerminalView.swift")
let chatMisc = source("Agent/Chat/AIChatViewModel+Misc.swift")
let xcode = source("Minis.xcodeproj/project.pbxproj")
let repo = ios.deletingLastPathComponent().deletingLastPathComponent()
let fakefs = (try? String(contentsOf: repo.appendingPathComponent("deps/ish/fs/fake.c"), encoding: .utf8)) ?? ""
let realfs = (try? String(contentsOf: repo.appendingPathComponent("deps/ish/fs/real.c"), encoding: .utf8)) ?? ""

check("pins the user-provided archive digest and size",
      rootfs.contains("ce65e05da91b05d89e7eab98b174020b36fd785ae556e908802bc9b76417f888")
      && rootfs.contains("archiveByteCount: Int64 = 423_673_169")
       && rootfs.contains("innerTarSHA256 = \"f4d55d786784b8b81abb4b18f4f680dd7b52c643244be9087e1fbbccac6e0f29\""))
check("flat v3 is allowlisted without claiming a bundled or measured archive",
       rootfs.contains("flatV3ArchiveSHA256 = \"6ec64ca9de64ac4a29c3974083d1332a782244c9dad2915a2cfcb61b3c945351\"")
       && rootfs.contains("isApprovedGenericSourceDigest(marker.archiveSHA256)")
       && rootfs.contains("looksLikeBuildEnvironment(root: targetHostURL)"))
check("agent capability APIs provide a cheap revision and a refreshable snapshot",
       rootfs.contains("static func agentCapabilityRevision() -> UInt64")
       && rootfs.contains("static func capabilitySnapshotForAgent() -> (revision: UInt64, fragment: String)")
       && rootfs.contains("static func invalidateAgentCapabilitySnapshot()")
       && rootfs.contains("switch state() {")
       && !rootfs.contains("refreshCapabilitySnapshotForAgent"))
check("installs under RootFS /root/MinisDev, not mobile Documents or jbroot",
      rootfs.contains("static let guestPath = \"/root/MinisDev\"")
      && rootfs.contains("RootfsManager.shared.dataPath.appendingPathComponent(\"root\"")
      && !rootfs.contains("/Documents/alpine-rootfs/data/root/MinisDev"))
check("uses dynamic RootHide Downloads only for final package delivery",
      rootfs.contains("readlink -f /var/mobile/Documents")
      && rootfs.contains(".jbroot-")
      && rootfs.contains("phone_downloads = str(Path(hidden_docs) / 'Downloads')"))
check("streams SHA-256 in bounded file chunks",
      rootfs.contains("read(upToCount: 1024 * 1024)")
      && rootfs.contains("hasher.update(data: data)"))
check("extracts only the expected inner MinisDev tar member",
      rootfs.contains("MinisDevOfflineKit/MinisDev.tar")
      && rootfs.contains("--strip-components=1")
      && rootfs.contains("innerTarSHA256")
      && rootfs.contains("inner MinisDev.tar checksum/size mismatch"))
check("never installs any bundled native .deb packages",
      !rootfs.contains("dpkg -i") && !rootfs.contains("--install-missing"))
check("does not change or reuse AOJIT state",
      !rootfs.contains("AOJITEnabledDefaultsKey")
      && !rootfs.contains("setAOJITEnabled"))
check("blocks RootFS mutation once the iSH kernel is live",
      rootfs.contains("guard !ISHKernel.shared.isBooted, !didResetWhileBooted")
      && view.contains("ISHKernel.shared.isBooted || RootfsManager.shared.didResetWhileBooted"))
check("refuses symlinked RootFS/data/meta.db parents before deploy or metadata registration",
      rootfs.contains("isRealDirectoryWithoutFollowingSymlinks(rootfsPath)")
      && rootfs.contains("isRegularFileWithoutFollowingSymlinks(rootfsPath.appendingPathComponent(\"meta.db\"))")
      && rootfs.contains("RootfsManager.shared.rootfsPath.appendingPathComponent(\"meta.db\")"))
check("rootfs deploy/remove and both boot paths share one lifecycle gate",
      rootfs.contains("func withLifecycleLock<T>")
      && rootfs.contains("try RootfsManager.shared.withLifecycleLock {")
      && terminal.contains("return RootfsManager.shared.withLifecycleLock {")
      && chatMisc.contains("return RootfsManager.shared.withLifecycleLock {"))
check("boot paths recheck the singleton kernel while holding the lifecycle gate",
      terminal.contains("if ISHKernel.shared.isBooted { return .booted }")
      && chatMisc.contains("if !ISHKernel.shared.isBooted {"))
check("background deploy cleanup captures archive ownership before dispatch",
      view.contains("let ownsArchive = pendingArchiveIsTemporary")
      && view.contains("defer { if ownsArchive { try? FileManager.default.removeItem(at: archive) } }"))
check("preserves executable/symlink metadata transactionally in fakefs",
      rootfs.contains("lstat(path, &st)")
      && rootfs.contains("mode: UInt32(st.st_mode)")
      && rootfs.contains("BEGIN IMMEDIATE")
      && rootfs.contains("ROLLBACK"))
check("host-backed relative symlinks use fakefs realfs readlink/open semantics",
      fakefs.contains("ssize_t err = realfs.readlink(mount, path, buf, bufsize)")
      && fakefs.contains("if (err == _EINVAL)")
      && realfs.contains("readlinkat(mount->root_fd, fix_path(path), buf, bufsize)")
      && fakefs.contains("fd = realfs.open(mount, path, flags, 0666)"))
check("only deletes a directory carrying the Minis-owned marker",
      rootfs.contains("marker.markerId == markerId")
      && rootfs.contains("case .installed, .invalidManaged: break")
      && rootfs.contains("rollbackTargetNeedsRegistration"))
check("fakefs metadata subtree deletion is transactional and checked before physical cleanup",
      rootfs.contains("func removeFakefsPath(_ linuxPath: String) -> Bool")
      && rootfs.contains("sqlite3_exec(db, \"BEGIN IMMEDIATE\"")
      && rootfs.contains("sqlite3_exec(db, \"COMMIT\"")
      && rootfs.contains("DELETE FROM stats WHERE inode = ? AND NOT EXISTS (SELECT 1 FROM paths WHERE inode = ?)")
      && rootfs.contains("guard RootfsManager.shared.removeFakefsPath(guestPath) else"))
check("recovery only deletes an interrupted first-install target with no journaled backup",
      rootfs.contains("journal?.phase == .targetMoved, journal?.backupName == nil")
      && rootfs.contains("if recovered, journal?.backupName == nil")
      && rootfs.contains("journal?.backupName != nil, backup == nil")
      && rootfs.contains("preserved and re-registered the only remaining managed target"))
check("stage is journaled before mkdir and rollback recovery retains its cleanup path",
      rootfs.contains("Persist the generated stage name before creating the directory")
      && rootfs.contains("stageName: journal?.stageName")
      && rootfs.contains("let intendedBackupName = replacingManaged && hasManagedMarker(at: targetHostURL)")
      && rootfs.contains("backupName: intendedBackupName"))
check("v2 Theos comes from RootFS and generated scripts are exact-layout guarded",
      rootfs.contains("local_theos = (rootfs_environment / 'shared' / 'theos').resolve(strict=True)")
      && rootfs.contains("source.components(separatedBy: old_copy).count == 2")
      && rootfs.contains("phone_root = os.environ['MINIS_PHONE_ROOT']")
      && rootfs.contains("MINIS_DEVICE_UID=device_uid")
      && rootfs.contains("if os.environ.get('MINIS_DEVICE_UID') == '0'"))
check("RootHide Downloads must be a writable real directory; symlinks are refused",
      rootfs.contains("phone_downloads")
      && rootfs.contains("if [ -L")
      && rootfs.contains("hidden Downloads is a symlink")
      && rootfs.contains("test ! -L "))
check("v2 re-resolves active RootHide Downloads immediately before package upload",
      rootfs.contains("v2 final package transfer block was not recognized")
        && rootfs.contains("test \"$P/Downloads\" = \"$D\"")
        && rootfs.contains("test -d \"$D\" && test ! -L \"$D\" && test -w \"$D\""))
check("deployment UI offers Files import and HTTPS download, separately from AOJIT",
      view.contains("Choose MinisDevOfflineKit.tar.gz from Files")
      && view.contains("URLSessionDownloadDelegate")
      && view.contains("AOJITSettingsSection()"))
check("both transfer sources preflight disk space and require a deploy confirmation",
      view.contains("hasSpaceForArchiveAndDeployment(sourceCopies:")
      && view.contains("Deploy MinisDev Environment?")
      && view.contains("Estimated additional space"))
check("missing host-side RootHide build tools are reported but not auto-installed",
       rootfs.contains("let nativeToolNames = [\"ld64\", \"ldid\", \"lipo\", \"strip\", \"tar\"")
        && rootfs.contains("let v1HostToolNames = [\"clang\", \"clang++\", \"make\", \"otool\", \"perl\", \"bash\", \"lzma\", \"gzip\"")
       && rootfs.contains("\"grep\", \"sed\", \"cut\", \"tr\", \"du\", \"rsync\", \"find\"")
       && rootfs.contains("\"dirname\", \"mv\"")
        && rootfs.contains("let rootModeToolNames = [\"sudo\"]")
        && rootfs.contains("MISSING:v1/md5-or-md5sum")
        && rootfs.contains("MISSING:v1-optional/%s")
        && rootfs.contains("MISSING:v1-finalpackage/%s")
       && rootfs.contains("MISSING:v1/fakeroot-wrapper")
       && rootfs.contains("MISSING:root-mode/%s")
       && rootfs.contains("missingHostTools: missingHostTools")
       && view.contains("V1 may need the listed host tools; v2 bundles its Alpine compiler runtime")
       && view.contains("root-mode/sudo is only needed if Run Device Commands as Root is enabled")
       && view.contains("archive’s optional debs were not installed"))
check("cancel removes temporary archives and the UI warns about RootFS reset",
        view.contains("discardPendingMinisDevArchiveIfIdle")
        && view.contains("RootFS Reset deletes the canonical copy"))
check("installer archive is not embedded in the app bundle resource phase",
      !xcode.contains("MinisDevOfflineKit.tar.gz in Resources")
      && !xcode.contains("MinisDevOfflineKit.tar.gz"))
check("device-shell override can force mobile user for safe extraction",
        shell.contains("useRootPersona: Bool? = nil")
        && shell.contains("useRootPersona ?? DeviceRootExecution.shouldSpawnAsRoot"))
check("RootHide hidden Documents state validates active path, pinned marker and a complete legacy fingerprint",
       rootfs.contains("enum RootHideDocumentsState")
       && rootfs.contains("static func rootHideDocumentsState()")
        && rootfs.contains("static func rootHideDocumentsPath(fromResolvedPath")
        && rootfs.contains("private static func activeRootHideDocuments()")
        && rootfs.contains(".jbroot-")
        && rootfs.contains("for prefix in [\"/rootfs/private/\", \"/private/\"]")
        && rootfs.contains("let target = documents.appendingPathComponent(\"MinisDev\", isDirectory: true)")
        && rootfs.contains("? .legacy(path: target)")
        && rootfs.contains("isCompletePayload(at: target)"))
// [T-minisdev-roothide-removal] This used to assert that NO removal API
// existed, which is what dead-ended the user. The replacement contract is
// narrower than a plain delete and is spelled out in RootHideReachabilityTests:
// re-derived target, strict jbroot shape, real non-symlink directory, only
// `<documents>/MinisDev`, rename-aside rollback, `.absent` post-condition.
check("RootHide Documents removal exists but stays inside the verified plan",
        rootfs.contains("static func removeRootHideMinisDev(_ plan: RootHideRemovalPlan) throws -> URL {")
        && rootfs.contains("static func rootHideRemovalPlan(")
        && !rootfs.contains("removeMinisDevRootHideDocuments")
        && !view.contains("removeLegacyRootHideMinisDev")
        && !view.contains("removeHiddenRootHideMinisDev")
        && view.contains("case .installed, .legacy, .conflict, .unavailable: return true")
        // R8：重复的橙色提示已从 minisDevDetails 去重，统一由 minisDevNotice
        // 展示；断言跟随真实展示点，仍要求 read-only/legacy 状态进入同一提示。
        && view.contains("if minisDevHasHiddenManaged || minisDevHasLegacyRootHideCopy {"))
check("outer environment ZIP import safely locates one named kit payload then hashes it",
       rootfs.contains("static func prepareImportedArchive(from sourceURL: URL, to destinationURL: URL)")
       && rootfs.contains("matches.count == 1")
       && rootfs.contains("parts.last == \"MinisDevOfflineKit.tar.gz\"")
       && rootfs.contains("isPinnedMinisDevArchive(from sourceURL: URL)")
       && view.contains("digest == MinisDevEnvironmentInstaller.archiveSHA256")
       && view.contains("digest == MinisDevEnvironmentInstaller.flatV3ArchiveSHA256")
       && rootfs.contains("!parts.contains(\"..\")")
       && rootfs.contains("ZIP payload path or contents are invalid"))
check("legacy kit SHA256SUMS coverage and inner digest are checked before normalization",
       rootfs.contains("MinisDevOfflineKit/SHA256SUMS")
       && rootfs.contains("rows.count == expectedNames.count")
       && rootfs.contains("innerRow.0 == innerTarSHA256")
       && rootfs.contains("innerSize == innerTarByteCount")
       && rootfs.contains("Legacy kit member did not match SHA256SUMS.")
       && rootfs.contains("MINISDEV_LIST_COMPLETE")
       && rootfs.contains("MINISDEV_INNER_LIST_COMPLETE")
       && rootfs.contains("--strip-components=1"))
check("legacy wrapper expanded-size cap is included in installer preflight before extraction",
       rootfs.contains("legacyWrapperExpandedBytes: Int64 = 512 * 1024 * 1024")
       && rootfs.contains("let required = legacyWrapperExpandedBytes + innerTarByteCount + expandedTreeBytes")
       && rootfs.contains("directoryByteSize(wrapperURL) <= legacyWrapperExpandedBytes")
       && rootfs.contains("try fm.moveItem(at: stagedInnerTar, to: innerTarURL)")
       && rootfs.contains("try fm.removeItem(at: wrapperURL)"))
check("outer ZIP and direct archive import peak copies are included in UI preflight",
       view.contains("outerZIP: format == .zip")
       && view.contains("importCopies = sourceBytes + 512 * 1024 * 1024")
       && view.contains("importCopies = Int64(max(0, sourceCopies)) * sourceBytes")
       && view.contains("try FileManager.default.moveItem(at: payload, to: destination)"))
check("generic archive import cannot mark an unapproved digest as managed",
       rootfs.contains("This generic archive digest is not approved for MinisDev deployment.")
       && rootfs.contains("approvedGenericSourceDigests.contains(digest)"))
check("RootfsManager exposes read-only RootHide status and archive-import wrappers",
        rootfs.contains("static func minisDevRootHideDocumentsState()")
         && rootfs.contains("static func minisDevRootHideDocumentsDiagnostic() -> String")
         && rootfs.contains("MinisDevEnvironmentInstaller.rootHideDocumentsDiagnostic()")
         && rootfs.contains("static func prepareMinisDevImportedArchive(from sourceURL: URL, to destinationURL: URL)")
         && rootfs.contains("static func minisDevRootHideDocumentsState() -> MinisDevEnvironmentInstaller.RootHideDocumentsState"))
// [T-minisdev-generic-archive] `extractFile`/`inflateEntry` gained an optional
// `ceiling`: the pinned kit keeps its exact-archive-size bound (nil argument),
// while the generic path passes the explicit zip-bomb limit. The streaming
// property is what this check is about, so it pins that, not the arity.
check("ZIP import streams stored and deflated payloads without allocating the whole kit",
        rootfs.contains("func extractFile(for entry: Entry, to destination: URL, ceiling: Int? = nil) throws")
        && rootfs.contains("while remaining > 0")
        && rootfs.contains("inflateEntry(from: fileHandle, compressedSize: entry.compressedSize,")
        && rootfs.contains("expectedSize: entry.uncompressedSize, to: sink, ceiling: ceiling)")
        && rootfs.contains("let limit = ceiling ?? Int(MinisDevEnvironmentInstaller.archiveByteCount)"))

// [T-roothide-documents-discovery] Deployment must not re-decide the RootHide
// destination on its own. The state that gates the deployment, the directory
// handed to the device shell, and the path pinned into the generated v2 script
// all come from one resolution, so they cannot disagree.
check("deployment resolves the hidden Documents directory exactly once",
       rootfs.contains("let hiddenResolution = rootHideDocumentsResolution()")
       && rootfs.contains("switch rootHideDocumentsState(resolution: hiddenResolution) {")
       && rootfs.contains("let hiddenDocuments = hiddenResolution.documentsPath ?? \"\""))
check("device-shell Downloads preflight consumes the resolved path and re-validates it",
       rootfs.contains("valid_docs() { case \"$1\" in /var/mobile/Containers/Shared/AppGroup/.jbroot-*/var/mobile/Documents|/var/containers/Bundle/Application/.jbroot-*/var/mobile/Documents) return 0;; *) return 1;; esac; }; ")
       && rootfs.contains("+ \"D='\\(hiddenDocuments)'; \"")
       && rootfs.contains("+ \"if ! valid_docs \\\"$D\\\"; then \"")
       && rootfs.contains("+ \"[ -d \\\"$D\\\" ] || { echo 'Refusing: RootHide Documents is not a directory' >&2; exit 2; }; \""))
check("generated v2 pin is shape-checked before it is written",
       rootfs.contains("private static func adaptV2EntryPoint(at url: URL, hiddenDocuments: String) throws {")
       && rootfs.contains("guard hiddenDocuments.isEmpty")
       && rootfs.contains("|| rootHideDocumentsPath(fromResolvedPath: hiddenDocuments) == hiddenDocuments else {")
       && rootfs.contains("RootHide Documents path is not an active jbroot Documents directory"))
check("generated v2 resolver and delivery re-check share the one pinned path",
       rootfs.contains("let pinnedNeedle = \"'__MINIS_PINNED_HIDDEN_DOCS__'\"")
       && rootfs.contains("guard source.components(separatedBy: pinnedNeedle).count == 3 else {")
       && rootfs.contains("source = source.replacingOccurrences(of: pinnedNeedle, with: pythonStringLiteral(hiddenDocuments))")
       && rootfs.contains("'valid_docs \"$DOCS\" || { echo \"Refusing: pinned delivery path is not a RootHide jbroot Documents directory\" >&2; exit 4; }'")
       && rootfs.contains("test \"$P/Downloads\" = \"$D\" || { echo \"Refusing: delivery path is not the active RootHide Downloads\" >&2; exit 4; }")
       && rootfs.contains("private static func pythonStringLiteral(_ value: String) -> String {"))
check("v2 never inherits a destination from the ambient environment",
       !rootfs.contains("MINIS_HIDDEN_DOCUMENTS=os.environ.get")
       && !rootfs.contains("provided_hidden_docs = os.environ.get"))


func sourceSection(_ text: String, from start: String, until end: String) -> String? {
    guard let startRange = text.range(of: start),
          let endRange = text.range(of: end, range: startRange.upperBound..<text.endIndex) else {
        return nil
    }
    return String(text[startRange.lowerBound..<endRange.lowerBound])
}

func sourceFunctionBody(_ signature: String, in text: String) -> String? {
    guard let signatureRange = text.range(of: signature),
          let openingBrace = text[signatureRange.lowerBound...].firstIndex(of: "{") else {
        return nil
    }
    let openingBraceIndex = text.index(after: openingBrace)
    guard let closingBrace = text.range(of: "\n    }", range: openingBraceIndex..<text.endIndex) else {
        return nil
    }
    return String(text[openingBraceIndex..<closingBrace.lowerBound])
}

let recoverySource = sourceSection(rootfs,
                                   from: "static func recoverInterruptedOperations() {",
                                   until: "static func state() -> State {") ?? ""
let recoverySafeStoreCheck = recoverySource.range(of: "RootfsManager.shared.hasSafeBackingStore()")?.lowerBound
let recoveryRootHostCheck = recoverySource.range(of: "isRealDirectory(rootHostURL)")?.lowerBound
let recoveryDirectoryRead = recoverySource.range(of: "contentsOfDirectory(atPath: rootHostURL.path)")?.lowerBound
let recoveryJournalRead = recoverySource.range(of: "Data(contentsOf: journalURL)")?.lowerBound
let recoveryNoJournalReturn = recoverySource.range(of: "guard journal != nil || !backups.isEmpty else { return }")?.lowerBound
check("every recovery entry validates safe backing store and real root before journal/quick return",
      recoverySafeStoreCheck != nil && recoveryRootHostCheck != nil
      && recoveryDirectoryRead != nil && recoveryJournalRead != nil && recoveryNoJournalReturn != nil
      && recoverySafeStoreCheck! < recoveryDirectoryRead!
      && recoveryRootHostCheck! < recoveryDirectoryRead!
      && recoverySafeStoreCheck! < recoveryJournalRead!
      && recoveryRootHostCheck! < recoveryJournalRead!
      && recoverySafeStoreCheck! < recoveryNoJournalReturn!
      && recoveryRootHostCheck! < recoveryNoJournalReturn!)

let safeBackingStoreBody = sourceFunctionBody("func hasSafeBackingStore()", in: rootfs) ?? ""
let rootfsPathBody = sourceSection(rootfs, from: "var rootfsPath: URL {", until: "var dataPath: URL {") ?? ""
let dataPathBody = sourceSection(rootfs, from: "var dataPath: URL {", until: "/// Current rootfs architecture tag") ?? ""
let documentsCheck = safeBackingStoreBody.range(of: "isRealDirectoryWithoutFollowingSymlinks(documents)")?.lowerBound
let rootfsCheck = safeBackingStoreBody.range(of: "isRealDirectoryWithoutFollowingSymlinks(rootfsPath)")?.lowerBound
let dataCheck = safeBackingStoreBody.range(of: "isRealDirectoryWithoutFollowingSymlinks(dataPath)")?.lowerBound
let metaCheck = safeBackingStoreBody.range(of: "isRegularFileWithoutFollowingSymlinks(metadata)")?.lowerBound
let realDirectoryBody = sourceFunctionBody("func isRealDirectoryWithoutFollowingSymlinks(", in: rootfs) ?? ""
let regularFileBody = sourceFunctionBody("func isRegularFileWithoutFollowingSymlinks(", in: rootfs) ?? ""
check("safe backing store requires real Documents RootFS/data and regular meta.db",
      rootfsPathBody.contains("FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)")
      && rootfsPathBody.contains("documents.appendingPathComponent(\"alpine-rootfs\")")
      && dataPathBody.contains("rootfsPath.appendingPathComponent(\"data\")")
      && safeBackingStoreBody.contains("let metadata = rootfsPath.appendingPathComponent(\"meta.db\")")
      && documentsCheck != nil && rootfsCheck != nil && dataCheck != nil && metaCheck != nil
      && documentsCheck! < rootfsCheck! && rootfsCheck! < dataCheck! && dataCheck! < metaCheck!
      && realDirectoryBody.contains("lstat(url.path, &info) == 0")
      && realDirectoryBody.contains("mode_t(S_IFDIR)")
      && regularFileBody.contains("lstat(url.path, &info) == 0")
      && regularFileBody.contains("mode_t(S_IFREG)"))

let stageRemovalBody = sourceFunctionBody("func removeOwnedStage(named", in: rootfs) ?? ""
let stageOwnerBody = sourceFunctionBody("func stageOwnerURL(for stage: URL)", in: rootfs) ?? ""
let stageReservationBody = sourceFunctionBody("func reserveOwnedStage(at stage: URL", in: rootfs) ?? ""
let stageMarkerRemovalBody = sourceFunctionBody("func removeOwnedStageMarkerIfPresent(in directory: URL", in: rootfs) ?? ""
let stageRealDirectoryBody = sourceFunctionBody("private static func isRealDirectory(_ url: URL)", in: rootfs) ?? ""
let stageRegularFileBody = sourceFunctionBody("private static func isRegularFile(_ url: URL)", in: rootfs) ?? ""
let removeStageDirectoryCheck = stageRemovalBody.range(of: "isRealDirectory(stage)")?.lowerBound
let removeStageMarkerCheck = stageRemovalBody.range(of: "isRegularFile(owner)")?.lowerBound
let removeStageMarkerContentCheck = stageRemovalBody.range(of: "== transactionId")?.lowerBound
let removeStageFilesystemDelete = stageRemovalBody.range(of: "removeItem(at: stage)")?.lowerBound
let recoveryOwnedStageCalls = recoverySource.components(separatedBy: "removeOwnedStage(named:").count - 1
let recoveryStageRemovalLines = recoverySource.components(separatedBy: .newlines)
    .filter { $0.contains("removeOwnedStage(named:") }
let deploySource = sourceSection(rootfs,
                                 from: "private static func installWhileHoldingLifecycleLock(",
                                 until: "static func remove() throws {") ?? ""
let deployJournalWrite = deploySource.range(of: "try Self.writeJournal(TransactionJournal(phase: .prepared, stageName: stage.lastPathComponent")?.lowerBound
let deployStageReserve = deploySource.range(of: "try Self.reserveOwnedStage(at: stage, transactionId: transaction)")?.lowerBound
let deployStageRemovalLines = deploySource.components(separatedBy: .newlines)
    .filter { $0.contains("removeOwnedStage(named:") }
let stageRemovalCount = stageRemovalBody.components(separatedBy: "removeItem(at: stage)").count - 1
let allStageRemovalCount = rootfs.components(separatedBy: "removeItem(at: stage)").count - 1
check("stage creation and all recovery/deploy cleanup use transaction-owned removal",
      !stageReservationBody.isEmpty
      && recoveryOwnedStageCalls > 0
      && recoveryStageRemovalLines.count == recoveryOwnedStageCalls
      && recoveryStageRemovalLines.allSatisfy({
          $0.contains("named: journal.stageName") && $0.contains("transactionId: journal.transactionId")
      })
      && deployStageRemovalLines.count >= 2
      && deployStageRemovalLines.allSatisfy({
          $0.contains("named: stage.lastPathComponent") && $0.contains("transactionId: transaction")
      })
      && !recoverySource.contains("removeItem(at: stage)")
      && !deploySource.contains("removeItem(at: stage)")
      && allStageRemovalCount == stageRemovalCount)
check("deployment journals its transaction before reserving an owned stage",
      deployJournalWrite != nil && deployStageReserve != nil
      && deployJournalWrite! < deployStageReserve!)
check("stage reservation creates a directory and embeds its transaction marker",
      stageReservationBody.contains("createDirectory(at: stage")
      && stageReservationBody.contains("stageOwnerURL(for: stage)")
      && stageReservationBody.contains("Data(transactionId.utf8).write(to: owner, options: .atomic)")
      && stageReservationBody.contains("isRegularFile(owner)")
      && stageReservationBody.contains("(try? String(contentsOf: owner, encoding: .utf8)) == transactionId")
      && stageReservationBody.contains("removeOwnedStage(named: stage.lastPathComponent")
      && stageReservationBody.contains("allowEmptyUnmarked: true")
      && stageOwnerBody.contains("stage.appendingPathComponent(\".minisdev-transaction-owner\", isDirectory: false)"))
check("owned-stage removal checks real directory and internal regular marker matching journal transaction before deletion",
      !stageRemovalBody.isEmpty
      && stageRemovalBody.contains("stageOwnerURL(for: stage)")
      && stageOwnerBody.contains("stage.appendingPathComponent(\".minisdev-transaction-owner\", isDirectory: false)")
      && stageRemovalBody.contains("name == \".MinisDev.stage-\\(transactionId)\"")
      && stageRemovalBody.contains("isRegularFile(owner)")
      && stageRemovalBody.contains("(try? String(contentsOf: owner, encoding: .utf8)) == transactionId")
      && removeStageDirectoryCheck != nil && removeStageMarkerCheck != nil
      && removeStageMarkerContentCheck != nil && removeStageFilesystemDelete != nil
      && removeStageDirectoryCheck! < removeStageMarkerCheck!
      && removeStageMarkerCheck! < removeStageMarkerContentCheck!
      && removeStageMarkerContentCheck! < removeStageFilesystemDelete!
      && stageRealDirectoryBody.contains("lstat(url.path, &info) == 0")
      && stageRealDirectoryBody.contains("mode_t(S_IFDIR)")
      && stageRegularFileBody.contains("lstat(url.path, &info) == 0")
      && stageRegularFileBody.contains("mode_t(S_IFREG)")
      && stageRemovalBody.contains("let hasNoOwner = !pathExistsIncludingSymlink(owner)")
      && stageRemovalBody.contains("let isEmpty = (try? FileManager.default.contentsOfDirectory(atPath: stage.path).isEmpty) == true")
      && stageRemovalBody.contains("guard allowEmptyUnmarked, hasNoOwner, isEmpty else"))
let deployStageMove = deploySource.range(of: "try fm.moveItem(at: stage, to: targetHostURL)")?.lowerBound
let deployStageMarkerRemoval = deploySource.range(of: "try Self.removeOwnedStageMarkerIfPresent(in: targetHostURL, transactionId: transaction)")?.lowerBound
let postRenameDeploySource = sourceSection(deploySource,
                                           from: "try Self.removeOwnedStageMarkerIfPresent(in: targetHostURL, transactionId: transaction)",
                                           until: "try Self.writeJournal(TransactionJournal(phase: .registered") ?? ""
let stageMarkerDirectoryCheck = stageMarkerRemovalBody.range(of: "isRealDirectory(directory)")?.lowerBound
let stageMarkerTypeCheck = stageMarkerRemovalBody.range(of: "isRegularFile(owner)")?.lowerBound
let stageMarkerContentCheck = stageMarkerRemovalBody.range(of: "== transactionId")?.lowerBound
let stageMarkerDelete = stageMarkerRemovalBody.range(of: "removeItem(at: owner)")?.lowerBound
check("renamed stage marker is removed only after ownership verification",
      deployStageMove != nil && deployStageMarkerRemoval != nil
      && deployStageMove! < deployStageMarkerRemoval!
      && postRenameDeploySource.contains("try RootfsManager.shared.registerManagedSubtreeInMetaDB(hostRoot: targetHostURL)")
      && stageMarkerRemovalBody.contains("stageOwnerURL(for: directory)")
      && stageMarkerDirectoryCheck != nil && stageMarkerTypeCheck != nil
      && stageMarkerContentCheck != nil && stageMarkerDelete != nil
      && stageMarkerDirectoryCheck! < stageMarkerTypeCheck!
      && stageMarkerTypeCheck! < stageMarkerContentCheck!
      && stageMarkerContentCheck! < stageMarkerDelete!)

check("missing-journal recovery keeps the marker-owned rollback path and no-work quick return",
      recoverySource.contains("guard journal != nil || !backups.isEmpty else { return }")
      && recoverySource.contains("if journal == nil, !pathExistsIncludingSymlink(targetHostURL)")
      && recoverySource.contains("if journal == nil, stateIsManaged()")
      && recoverySource.contains("if hasManagedMarker(at: backup) { try? fm.removeItem(at: backup) }"))

print(failures == 0 ? "ALL PASSED" : "\(failures) FAILED")
exit(failures == 0 ? 0 : 1)
