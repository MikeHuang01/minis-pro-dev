//
//  RootfsManager.swift
//  MinisApp
//
//  Manages Alpine Linux rootfs installation and paths
//

import Foundation
import Compression
import SQLite3
import Darwin
import CryptoKit
import zlib
import Combine

/// [T-rootfs-maintenance-pending] What a cold maintenance launch must do.
///
/// The kernel cannot be unmounted in-process, so a RootFS reset/restore that
/// happens while Linux is mounted has always required a relaunch. Until now the
/// user had to relaunch and then re-find and re-tap the action; worse, the
/// buttons were simply disabled with no path forward. A request now carries the
/// operation itself, so the maintenance page can execute it.
///
/// Stored as a small Codable payload under the same 10-minute TTL and the same
/// one-shot consumption as the maintenance timestamp: if the user does not
/// relaunch in time, the request expires and nothing destructive happens
/// unattended.
enum RootfsMaintenanceOperation: Codable, Equatable {
    /// Delete the RootFS and reinstall on the next launch.
    case reset(keepUserData: Bool)
    /// Restore a previously persisted /root backup into the installed RootFS.
    case restore(backupPath: String)
    /// Install the RootFS if it is missing.
    case install

    /// Short label for the queued-state row and the completion message.
    var localizedTitle: String {
        switch self {
        case .reset(let keepUserData):
            return keepUserData
                ? AppLocalized("Reset & Backup User Data")
                : AppLocalized("Reset Rootfs")
        case .restore:
            return AppLocalized("Restore User Data")
        case .install:
            return AppLocalized("Install Rootfs")
        }
    }
}

/// Lock-backed launch gate read safely from `KernelBootThread` and other
/// non-main callers. A maintenance session never mounts or boots iSH.
final class RootfsMaintenanceState: @unchecked Sendable {
    static let shared = RootfsMaintenanceState()
    static let requestKey = "rootfs.maintenance.nextLaunchAt"
    /// [T-rootfs-maintenance-pending] The operation queued for the same launch
    /// as `requestKey`. Written together with the timestamp so the two can never
    /// disagree; a payload without a live timestamp is ignored and deleted.
    static let operationKey = "rootfs.maintenance.operation"
    static let requestTTL: TimeInterval = 10 * 60

    private let lock = NSLock()
    private var active = false
    private var launchRequestConsumed = false
    private var deferredExternalURLs: [URL] = []
    /// [T-rootfs-maintenance-pending] Process-local copy of the queued
    /// operation, set once at launch and cleared when it is taken.
    private var queuedOperation: RootfsMaintenanceOperation?

    var isActive: Bool {
        lock.lock(); defer { lock.unlock() }
        return active
    }

    func setActive(_ active: Bool) {
        lock.lock(); defer { lock.unlock() }
        self.active = active
    }

    /// Keep explicit Files/open-in URLs received during a maintenance launch
    /// in memory. Do not silently discard a user-selected backup, provider file,
    /// or Deep Link; they are replayed only after maintenance exit.
    func deferExternalURL(_ url: URL) {
        lock.lock(); defer { lock.unlock() }
        deferredExternalURLs.append(url)
    }

    func takeDeferredExternalURLs() -> [URL] {
        lock.lock(); defer { lock.unlock() }
        let pending = deferredExternalURLs
        deferredExternalURLs.removeAll()
        return pending
    }

    static func shouldActivate(requestedAt: Double?, now: Date) -> Bool {
        guard let requestedAt else { return false }
        let current = now.timeIntervalSince1970
        return requestedAt <= current && current - requestedAt < requestTTL
    }

    /// Called synchronously from the app initializer, before any View can
    /// select a chat and start the irreversible iSH boot.
    @discardableResult
    func consumeRequestAtLaunch(now: Date = Date(), defaults: UserDefaults = .standard) -> Bool {
        lock.lock()
        if launchRequestConsumed {
            let current = active
            lock.unlock()
            return current
        }
        // Claim the single consume attempt before leaving the critical section.
        // A second scene launch racing the UserDefaults read must not reapply
        // an already-consumed request.
        launchRequestConsumed = true
        lock.unlock()
        let requestedAt = defaults.object(forKey: Self.requestKey) as? Double
        defaults.removeObject(forKey: Self.requestKey)
        // [T-rootfs-maintenance-pending] Consume the payload in the same
        // critical path as the timestamp. A payload is only honoured when the
        // timestamp is still live, and it is deleted either way: an expired
        // request must not leave a destructive operation armed for a launch
        // the user never made.
        let pendingOperation = Self.decodeOperation(defaults.object(forKey: Self.operationKey))
        defaults.removeObject(forKey: Self.operationKey)
        let shouldActivate = Self.shouldActivate(requestedAt: requestedAt, now: now)
        lock.lock()
        active = shouldActivate
        // Keep the queued operation process-local, exactly like `active`.
        queuedOperation = shouldActivate ? pendingOperation : nil
        lock.unlock()
        return shouldActivate
    }

    /// The operation this maintenance launch must execute, or nil.
    ///
    /// Read after `consumeRequestAtLaunch()`; cleared by `takePendingOperation()`
    /// so one launch cannot run the same destructive action twice.
    func pendingOperation() -> RootfsMaintenanceOperation? {
        lock.lock(); defer { lock.unlock() }
        return queuedOperation
    }

    @discardableResult
    func takePendingOperation() -> RootfsMaintenanceOperation? {
        lock.lock(); defer { lock.unlock() }
        let pending = queuedOperation
        queuedOperation = nil
        return pending
    }

    func clearPendingOperation() {
        lock.lock()
        queuedOperation = nil
        lock.unlock()
    }

    func requestForNextLaunch(now: Date = Date(), defaults: UserDefaults = .standard) {
        defaults.set(now.timeIntervalSince1970, forKey: Self.requestKey)
    }

    /// [T-rootfs-maintenance-pending] Queue the maintenance request AND the
    /// operation to run on that launch. Both are written here so a partially
    /// written request cannot leave an operation armed without a timestamp.
    func requestOperationForNextLaunch(_ operation: RootfsMaintenanceOperation,
                                       now: Date = Date(),
                                       defaults: UserDefaults = .standard) {
        Self.encodeOperation(operation, into: defaults)
        requestForNextLaunch(now: now, defaults: defaults)
    }

    private static func encodeOperation(_ operation: RootfsMaintenanceOperation,
                                        into defaults: UserDefaults) {
        guard let data = try? JSONEncoder().encode(operation) else {
            defaults.removeObject(forKey: operationKey)
            return
        }
        defaults.set(data, forKey: operationKey)
    }

    private static func decodeOperation(_ raw: Any?) -> RootfsMaintenanceOperation? {
        if let data = raw as? Data {
            return try? JSONDecoder().decode(RootfsMaintenanceOperation.self, from: data)
        }
        // `UserDefaults` normally round-trips `Data` as `Data`, but a value set
        // through a bridged/older path can come back as `NSData`.
        if let data = raw as? NSData {
            return try? JSONDecoder().decode(RootfsMaintenanceOperation.self, from: data as Data)
        }
        return nil
    }
}

/// UI-facing one-shot gate for a *cold* RootFS maintenance launch.
///
/// Only the request timestamp persists long enough for the user to force-quit
/// and reopen the app. The active gate is process-local, so an interrupted
/// maintenance launch can never strand a later launch in maintenance.
@MainActor
final class RootfsMaintenanceGate: ObservableObject {
    static let shared = RootfsMaintenanceGate()

    @Published private(set) var isActive = RootfsMaintenanceState.shared.isActive

    private init() {}

    /// A request affects only the next cold launch; current RootFS operations
    /// stay disabled while the current process still has a mounted kernel.
    func requestForNextLaunch(now: Date = Date(), defaults: UserDefaults = .standard) {
        RootfsMaintenanceState.shared.requestForNextLaunch(now: now, defaults: defaults)
    }

    func exit() {
        UserDefaults.standard.removeObject(forKey: RootfsMaintenanceState.requestKey)
        setActive(false)
    }

    private func setActive(_ active: Bool) {
        isActive = active
        RootfsMaintenanceState.shared.setActive(active)
    }
}

class RootfsManager {
    static let shared = RootfsManager()
    private let logger = AppLogger(category: "RootfsManager")
    private let lifecycleLock = NSRecursiveLock()
    /// [T-rootfs-size-cache] Directory totals are only a status detail. Every
    /// page entry used to re-walk the entire RootFS (tens of thousands of
    /// entries once MinisDev is deployed). Reuse a verified recent total for a
    /// short window; explicit RootFS/MinisDev mutations invalidate it at once.
    private let rootfsSizeCacheLock = NSLock()
    private var rootfsSizeCache: (bytes: Int64, at: Date)?
    private var rootfsSizeCacheGeneration: UInt64 = 0
    private let rootfsSizeCacheTTL: TimeInterval = 300
    private let rootfsSizeCacheQueue = DispatchQueue(label: "com.openminis.rootfs-size-cache",
                                                     qos: .utility)
    /// Root replacement is an on-disk transaction separate from MinisDev's
    /// sub-environment journal. A read-only or unrecognized existing tree is
    /// never implicitly deleted or overwritten.
    private lazy var rootInstallEngine: R20RootfsInstallEngine = {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return R20RootfsInstallEngine(rootURL: rootfsPath,
                                      journalURL: support.appendingPathComponent("RootfsInstallTransaction.json"),
                                      expectedArch: currentArch,
                                      minimumFreeBytes: 16 * 1024 * 1024)
    }()
    private static let rootfsSizeCacheBytesKey = "rootfs.sizeCache.v1.bytes"
    private static let rootfsSizeCacheAtKey = "rootfs.sizeCache.v1.at"
    private static let rootfsSizeCachePathKey = "rootfs.sizeCache.v1.path"

    /// [T-mcp-cli-help-and-readonly-ios] Guest path of the bundled minis-mcp-cli
    /// Python lib. Its files are mounted read-only (see applyDefaultMountOverlay).
    private static let mcpCliLibDir = "/usr/local/lib/minis-mcp-cli"
    private static let mcpCliLibPrefix = "/usr/local/lib/minis-mcp-cli/"

    /// [T-rootfs-reset-terminal-crash] Set once `reset()` deletes the rootfs
    /// directory from disk. The `ISHKernel` singleton boots exactly once per
    /// process and irreversibly becomes PID 1 via `become_first_process()`, so
    /// after a reset it is still `isBooted == true` but its fakefs is mounted
    /// against a `data/`/`meta.db` tree that no longer exists on disk. Reusing
    /// that stale mount (skipping install+boot because `isBooted` is true)
    /// crashes on the next `executeCommand`. Once this flag is set, the terminal
    /// must refuse to start a shell until the app is relaunched — there is no
    /// in-process way to un-boot or re-mount the kernel. Never cleared within a
    /// process lifetime; it is reset naturally on the next cold launch.
    private(set) var didResetWhileBooted = false

    private init() {}

    /// UI-facing compatibility helpers for the legacy RootHide hidden
    /// Documents copy. Canonical install/remove remains on
    /// `MinisDevEnvironmentInstaller`; these wrappers keep UI code independent
    /// of the installer implementation details.
    static func minisDevRootHideDocumentsState() -> MinisDevEnvironmentInstaller.RootHideDocumentsState {
        MinisDevEnvironmentInstaller.rootHideDocumentsState()
    }

    /// [T-roothide-documents-discovery] Read-only discovery detail behind the
    /// state above: which candidate source produced the hidden Documents path,
    /// and — when nothing resolved — the probe list naming each path that was
    /// tried and the step that rejected it. Safe to display: the text is a
    /// bounded (≤240 character) summary inside the fixed RootHide namespace and
    /// is empty when the path resolves.
    static func minisDevRootHideDocumentsDiagnostic() -> String {
        MinisDevEnvironmentInstaller.rootHideDocumentsDiagnostic()
    }

    static func prepareMinisDevImportedArchive(from sourceURL: URL, to destinationURL: URL) throws -> URL {
        try MinisDevEnvironmentInstaller.prepareImportedArchive(from: sourceURL, to: destinationURL)
    }

    /// True only when a direct gzip or a uniquely located ZIP member has the
    /// exact legacy archive digest. ZIP filenames/extensions never authorize it.
    static func isPinnedMinisDevArchive(from sourceURL: URL) -> Bool {
        MinisDevEnvironmentInstaller.isPinnedLegacyArchive(from: sourceURL)
    }

    static func sourceDigest(_ sourceURL: URL) -> String? {
        MinisDevEnvironmentInstaller.sourceDigest(sourceURL)
    }

    /// Basenames of a ZIP's entries, without extracting anything.
    ///
    /// Used only to decide whether a picked ZIP is the pinned kit's outer
    /// wrapper or a generic environment. A nil answer means "not a readable
    /// ZIP", and the caller then treats the file as generic so the generic
    /// path can produce the real error.
    static func zipEntryBasenames(_ url: URL) -> [String]? {
        MinisDevEnvironmentInstaller.zipEntryBasenames(url)
    }

    /// [T-minisdev-generic-archive] Deploy a user-provided environment archive.
    static func installGenericMinisDevEnvironment(from sourceURL: URL,
                                                  replacingManaged: Bool,
                                                  handle: DeviceShellProcessHandle,
                                                  progress: @escaping (String) -> Void) throws -> MinisDevEnvironmentInstaller.EnvironmentArchiveFormat {
        try MinisDevEnvironmentInstaller.installGenericEnvironment(from: sourceURL,
                                                                   replacingManaged: replacingManaged,
                                                                   handle: handle,
                                                                   progress: progress)
    }

    /// Serialize RootFS mutation with the only irreversible fakefs mount/boot.
    /// The recursive lock allows a boot transaction to call installIfNeeded()
    /// while holding the same gate through `ISHKernel.boot`.
    func withLifecycleLock<T>(_ body: () throws -> T) rethrows -> T {
        lifecycleLock.lock()
        defer { lifecycleLock.unlock() }
        return try body()
    }

    var rootfsPath: URL {
        let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        return documents.appendingPathComponent("alpine-rootfs")
    }

    var dataPath: URL {
        return rootfsPath.appendingPathComponent("data")
    }

    /// Current rootfs architecture tag — change this when switching guest arch
    private let currentArch = "aarch64"

    private var archTagPath: URL {
        return rootfsPath.appendingPathComponent(".arch")
    }

    /// Rich installation state: missing / ready / inaccessible(errno) /
    /// incomplete / incompatible. Uses lstat+read errors, never fileExists().
    var installState: R20RootfsInstallState {
        R20RootfsInspection.inspect(root: rootfsPath, expectedArch: currentArch)
    }

    var isInstalled: Bool { installState.isReady }

    /// Stable identity for the current rootfs tree. The inode changes on
    /// reset/replacement and the tag/meta fingerprints catch an in-place
    /// rewrite. Used to reject a boot result for an obsolete tree.
    func currentRootIdentity() -> String {
        var rootInfo = stat()
        guard lstat(rootfsPath.path, &rootInfo) == 0 else { return "missing" }
        var dataInfo = stat()
        let dataOK = lstat(dataPath.path, &dataInfo) == 0
        var metaInfo = stat()
        let metaOK = lstat(rootfsPath.appendingPathComponent("meta.db").path, &metaInfo) == 0
        var tagInfo = stat()
        let tagOK = lstat(archTagPath.path, &tagInfo) == 0
        let stamp = "\(rootInfo.st_dev):\(rootInfo.st_ino):\(rootInfo.st_mtimespec.tv_sec).\(rootInfo.st_mtimespec.tv_nsec)"
            + ":\(dataOK ? "\(dataInfo.st_ino):\(dataInfo.st_mtimespec.tv_sec).\(dataInfo.st_mtimespec.tv_nsec)" : "-")"
            + ":\(metaOK ? "\(metaInfo.st_ino):\(metaInfo.st_size):\(metaInfo.st_mtimespec.tv_sec).\(metaInfo.st_mtimespec.tv_nsec)" : "-")"
            + ":\(tagOK ? "\(tagInfo.st_ino):\(tagInfo.st_size):\(tagInfo.st_mtimespec.tv_sec).\(tagInfo.st_mtimespec.tv_nsec)" : "-")"
        return "\(didResetWhileBooted ? "reset" : "live"):\(stamp)"
    }

    /// Called once during cold launch BEFORE the kernel can mount the old
    /// tree. Committed new trees discard only the stale journal reference;
    /// quarantined `.r20-rootfs-old-*` trees remain for explicit reclaim.
    func recoverRootInstallIfNeeded() {
        lifecycleLock.lock(); defer { lifecycleLock.unlock() }
        guard !ISHKernel.shared.isBooted else { return }
        let action = rootInstallEngine.recover()
        if action == .waitForData {
            logger.warning("[Rootfs] install journal recovery deferred; preserved all trees")
        }
    }

    /// Why `isInstalled` came back false, as a short loggable string.
    ///
    /// [T-rootfs-arch-tag-observability] `isInstalled` collapses several very
    /// different situations into one `false`, and the caller that acts on it
    /// (`installIfNeeded`) then deletes the whole rootfs. When that happened on
    /// a test device on 2026-08-21, the logs could not say WHICH condition had
    /// tripped — the rootfs had booted fine hours earlier, so the arch tag went
    /// missing at some point in between and nothing recorded it. This
    /// distinguishes the cases so the next occurrence is diagnosable rather
    /// than another forensic reconstruction.
    private func archTagDiagnostic() -> String {
        let fm = FileManager.default
        if !fm.fileExists(atPath: dataPath.path) { return "data-dir-missing" }
        if !fm.fileExists(atPath: archTagPath.path) { return "arch-file-missing" }
        do {
            let raw = try String(contentsOf: archTagPath, encoding: .utf8)
            let tag = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if tag.isEmpty { return "arch-file-empty" }
            return tag == currentArch ? "ok(\(tag))" : "arch-mismatch(found=\(tag) want=\(currentArch))"
        } catch {
            // Exists but unreadable — permissions, or a partially written file.
            return "arch-file-unreadable(\(error.localizedDescription))"
        }
    }

    /// Explicit destructive reset only. Automatic installation uses the
    /// journaled replacement engine and never calls this helper.
    private func discardOldRootfs() throws {
        defer { MinisDevEnvironmentInstaller.invalidateRootHideDocumentsScan() }
        let fm = FileManager.default
        do {
            try fm.removeItem(at: rootfsPath)
            return
        } catch {
            let ns = error as NSError
            logger.warning(
                "[Rootfs] delete failed for \(rootfsPath.path) — "
                + "domain=\(ns.domain) code=\(ns.code) "
                + "underlying=\(String(describing: ns.userInfo[NSUnderlyingErrorKey])) "
                + "desc=\(error.localizedDescription). Falling back to move-aside."
            )
        }

        // Same parent directory: rename(2) cannot cross filesystems, and a
        // Documents -> tmp move would risk EXDEV on some configurations.
        let parent = rootfsPath.deletingLastPathComponent()
        let stamp = Int(Date().timeIntervalSince1970)
        let aside = parent.appendingPathComponent(".alpine-rootfs-broken-\(stamp)")
        do {
            try fm.moveItem(at: rootfsPath, to: aside)
            logger.warning("[Rootfs] moved undeletable rootfs aside to \(aside.lastPathComponent); install will continue")
        } catch {
            // Nothing left to try: we can neither delete nor move the old tree,
            // so installing on top of it would produce a mixed-version rootfs.
            // Fail loudly rather than silently corrupting it.
            logger.error("[Rootfs] move-aside ALSO failed for \(rootfsPath.path): \(error.localizedDescription)")
            throw error
        }

        // Best-effort reclaim. Expected to fail for exactly the reason the
        // original delete did; that is acceptable — correctness (a working
        // rootfs) matters more than the disk this leaks.
        //
        // [review] Also retry EVERY previously stranded tree, not just the one
        // we just created. The name is timestamped, so each occurrence makes a
        // new directory; without this sweep a device that hits this repeatedly
        // accumulates one full rootfs copy per occurrence with nothing ever
        // reclaiming them. A retry is worth attempting because the usual reason
        // the delete failed is a path that is too long *from this container's
        // prefix* — after an app container migration the prefix changes, and a
        // tree that was undeletable before can become deletable.
        for name in (try? fm.contentsOfDirectory(atPath: parent.path)) ?? []
        where name.hasPrefix(".alpine-rootfs-broken-") {
            let stranded = parent.appendingPathComponent(name)
            if (try? fm.removeItem(at: stranded)) != nil {
                logger.info("[Rootfs] reclaimed stranded \(name)")
                continue
            }
            let bytes = (try? stranded.resourceValues(forKeys: [.totalFileAllocatedSizeKey]))?
                .totalFileAllocatedSize ?? 0
            logger.warning(
                "[Rootfs] could not reclaim \(name) (~\(bytes) bytes); "
                + "left on disk. Delete it from the guest shell (paths are short there) "
                + "or via Files if space is needed."
            )
        }
    }

    func installIfNeeded() throws {
        lifecycleLock.lock(); defer { lifecycleLock.unlock() }
        guard !ISHKernel.shared.isBooted, !didResetWhileBooted else {
            throw NSError(domain: "RootfsManager", code: 5,
                          userInfo: [NSLocalizedDescriptionKey: "Quit and reopen Minis before installing or repairing RootFS; the Linux filesystem is already mounted."])
        }
        let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        guard isRealDirectoryWithoutFollowingSymlinks(documents) else {
            throw NSError(domain: "RootfsManager", code: 12,
                          userInfo: [NSLocalizedDescriptionKey: AppLocalized("RootFS Documents is not a real directory; installation stopped without changing it.")])
        }
        if pathExistsIncludingSymlink(rootfsPath), !isRealDirectoryWithoutFollowingSymlinks(rootfsPath) {
            throw NSError(domain: "RootfsManager", code: 13,
                          userInfo: [NSLocalizedDescriptionKey: AppLocalized("RootFS path is not a real directory; installation stopped without changing it.")])
        }
        guard let zipURL = Bundle.main.url(forResource: "alpine-rootfs", withExtension: "zip") else {
            throw NSError(
                domain: "RootfsManager",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "alpine-rootfs.zip not found in bundle"]
            )
        }
        defer { MinisDevEnvironmentInstaller.invalidateRootHideDocumentsScan() }

        logger.info("[Rootfs] installing from \(zipURL.path)")
        // The existing tree is never deleted here. Extract+validate in a
        // same-volume stage, journal prepared→oldMoved→installed→verified,
        // and retain the old tree as an .r20-rootfs-old-* quarantine.
        let zipURLForExtract = zipURL
        let expectedArch = currentArch
        let installedRoot = rootfsPath
        let result: R20RootfsInstallResult
        do {
            result = try rootInstallEngine.install(hooks: R20RootfsInstallHooks(
                extract: { stage in try self.unzipFile(at: zipURLForExtract, to: stage) },
                verify: { candidate in
                    try Self.validateRootfsTree(candidate, expectedArch: expectedArch)
                    let dirs = ["var/minis/attachments", "var/minis/offloads", "var/minis/workspace", "var/minis/skills", "var/minis/shared"]
                    for subdir in dirs {
                        try? FileManager.default.createDirectory(at: candidate.appendingPathComponent("data").appendingPathComponent(subdir),
                                                                 withIntermediateDirectories: true)
                    }
                }))
        } catch let error as R20RootfsInstallError {
            logger.warning("[Rootfs] install stopped without deleting old data: \(error.localizedDescription)")
            throw NSError(domain: "RootfsManager", code: 21,
                          userInfo: [NSLocalizedDescriptionKey: error.localizedDescription])
        }
        if case .alreadyInstalled = result {
            logger.info("[Rootfs] already installed (\(currentArch)) at \(installedRoot.path)")
            MinisDevEnvironmentInstaller.recoverInterruptedOperations()
            return
        }
        if case .replacedPreservingOld(let oldURL) = result {
            logger.warning("[Rootfs] replaced rootfs; previous tree retained at \(oldURL.path)")
        }
        // Flag fresh install so first-boot tasks (e.g. mirror auto-detect) can trigger.
        UserDefaults.standard.set(true, forKey: "rootfs.freshInstall")
        invalidateRootfsSizeCache()
        MinisDevEnvironmentInstaller.recoverInterruptedOperations()
        logger.info("[Rootfs] installation complete (\(currentArch)) at \(installedRoot.path)")
    }

    /// Validate a staged or live RootFS before any mount: required fakefs
    /// files/directories must be real (no symlinks), meta.db must be a readable
    /// SQLite database containing iSH's `paths` and `stats` tables, and the
    /// architecture tag must match.
    private static func validateRootfsTree(_ candidate: URL, expectedArch: String) throws {
        let manager = RootfsManager.shared
        guard manager.isRealDirectoryWithoutFollowingSymlinks(candidate) else {
            throw R20RootfsInstallError.invalidRootfs("rootfs root is not a real directory")
        }
        let data = candidate.appendingPathComponent("data", isDirectory: true)
        let meta = candidate.appendingPathComponent("meta.db", isDirectory: false)
        guard manager.isRealDirectoryWithoutFollowingSymlinks(data),
              manager.isRegularFileWithoutFollowingSymlinks(meta) else {
            throw R20RootfsInstallError.invalidRootfs("missing data/ or meta.db, or a symlink was used")
        }
        let tag = candidate.appendingPathComponent(R20RootfsInspection.archTag, isDirectory: false)
        guard manager.isRegularFileWithoutFollowingSymlinks(tag),
              let raw = try? String(contentsOf: tag, encoding: .utf8),
              raw.trimmingCharacters(in: .whitespacesAndNewlines) == expectedArch else {
            throw R20RootfsInstallError.invalidRootfs("architecture tag is missing or does not match \(expectedArch)")
        }
        var db: OpaquePointer?
        guard sqlite3_open_v2(meta.path, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX, nil) == SQLITE_OK,
              let db else {
            throw R20RootfsInstallError.invalidRootfs("meta.db cannot be opened")
        }
        defer { sqlite3_close(db) }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "PRAGMA quick_check", -1, &stmt, nil) == SQLITE_OK, let stmt else {
            throw R20RootfsInstallError.invalidRootfs("meta.db quick_check failed to prepare")
        }
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_step(stmt) == SQLITE_ROW,
              let text = sqlite3_column_text(stmt, 0),
              String(cString: text).lowercased() == "ok" else {
            throw R20RootfsInstallError.invalidRootfs("meta.db integrity check did not return ok")
        }
        var tableStmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT name FROM sqlite_master WHERE type='table' AND name IN ('paths','stats')", -1, &tableStmt, nil) == SQLITE_OK,
              let tableStmt else {
            throw R20RootfsInstallError.invalidRootfs("meta.db schema cannot be read")
        }
        defer { sqlite3_finalize(tableStmt) }
        var tables = Set<String>()
        while sqlite3_step(tableStmt) == SQLITE_ROW {
            if let name = sqlite3_column_text(tableStmt, 0) { tables.insert(String(cString: name)) }
        }
        guard tables == Set(["paths", "stats"]) else {
            throw R20RootfsInstallError.invalidRootfs("meta.db is missing required fakefs tables")
        }
    }

    /// Reset (delete) the rootfs, forcing a fresh install on next launch
    /// - Parameter keepUserData: If true, backs up /root directory before deletion
    /// - Returns: URL of backup directory if keepUserData was true, nil otherwise
    @discardableResult
    func reset(keepUserData: Bool = false) throws -> URL? {
        lifecycleLock.lock(); defer { lifecycleLock.unlock() }
        defer { MinisDevEnvironmentInstaller.invalidateAgentCapabilitySnapshot() }
        defer { MinisDevEnvironmentInstaller.invalidateRootHideDocumentsScan() }
        guard !ISHKernel.shared.isBooted, !didResetWhileBooted else {
            throw NSError(domain: "RootfsManager", code: 6,
                          userInfo: [NSLocalizedDescriptionKey: "Quit and reopen Minis before resetting RootFS; the Linux filesystem is already mounted."])
        }
        let fm = FileManager.default
        let documents = fm.urls(for: .documentDirectory, in: .userDomainMask)[0]
        guard isRealDirectoryWithoutFollowingSymlinks(documents) else {
            throw NSError(domain: "RootfsManager", code: 14,
                          userInfo: [NSLocalizedDescriptionKey: AppLocalized("RootFS Documents is not a real directory; reset stopped without changing it.")])
        }
        if pathExistsIncludingSymlink(rootfsPath) {
            guard isRealDirectoryWithoutFollowingSymlinks(rootfsPath),
                  isRealDirectoryWithoutFollowingSymlinks(dataPath) else {
                throw NSError(domain: "RootfsManager", code: 15,
                              userInfo: [NSLocalizedDescriptionKey: AppLocalized("RootFS and data must be real directories, not symlinks; reset stopped without changing them.")])
            }
        }
        logger.warning("[Rootfs] reset requested — deleting \(rootfsPath.path)")

        var backupURL: URL?

        if keepUserData {
            // Backup /root directory
            let userDataPath = dataPath.appendingPathComponent("root")
            if pathExistsIncludingSymlink(userDataPath) {
                guard isRealDirectoryWithoutFollowingSymlinks(userDataPath) else {
                    throw NSError(domain: "RootfsManager", code: 16,
                                  userInfo: [NSLocalizedDescriptionKey: AppLocalized("RootFS /root is not a real directory; backup and reset stopped without changing it.")])
                }
                let backupPath = FileManager.default.temporaryDirectory
                    .appendingPathComponent("rootfs-backup-\(UUID().uuidString)")
                    .appendingPathComponent("root")

                try FileManager.default.createDirectory(
                    at: backupPath.deletingLastPathComponent(),
                    withIntermediateDirectories: true
                )

                try fm.copyItem(at: userDataPath, to: backupPath)
                guard isRealDirectoryWithoutFollowingSymlinks(backupPath) else {
                    try? fm.removeItem(at: backupPath.deletingLastPathComponent())
                    throw NSError(domain: "RootfsManager", code: 17,
                                  userInfo: [NSLocalizedDescriptionKey: AppLocalized("The staged /root backup is not a real directory; reset stopped without deleting RootFS.")])
                }
                backupURL = backupPath
                logger.info("[Rootfs] user data backed up to \(backupPath.path)")
            }
        }

        // Delete rootfs. Uses the same move-aside fallback as installIfNeeded:
        // a reset exists precisely to recover from a broken rootfs, so it must
        // not be the one operation that a broken rootfs can block.
        if FileManager.default.fileExists(atPath: rootfsPath.path) {
            try discardOldRootfs()
            logger.warning("[Rootfs] rootfs removed from \(rootfsPath.path)")
        }

        // Defense in depth for a legacy/external boot path that does not take
        // the lifecycle gate. The entry guard above normally makes this branch
        // unreachable; if a kernel nevertheless appears mid-reset, mark the
        // session poisoned so terminal startup refuses the stale mount.
        if ISHKernel.shared.isBooted {
            didResetWhileBooted = true
            logger.warning("Rootfs reset while kernel booted; terminal disabled until app relaunch")
        }

        logger.info("[Rootfs] reset complete — installIfNeeded() will reinstall")

        return backupURL
    }

    /// Restore user data from a backup
    /// - Parameter backupURL: URL of backup created by reset(keepUserData: true)
    func restoreUserData(from backupURL: URL) throws {
        lifecycleLock.lock(); defer { lifecycleLock.unlock() }
        defer { MinisDevEnvironmentInstaller.invalidateRootHideDocumentsScan() }
        guard !ISHKernel.shared.isBooted, !didResetWhileBooted else {
            throw NSError(domain: "RootfsManager", code: 4,
                          userInfo: [NSLocalizedDescriptionKey: "Quit and reopen Minis before restoring RootFS data; the Linux filesystem is already mounted."])
        }
        guard isRealDirectoryWithoutFollowingSymlinks(rootfsPath),
              isRealDirectoryWithoutFollowingSymlinks(dataPath),
              isRegularFileWithoutFollowingSymlinks(rootfsPath.appendingPathComponent("meta.db")) else {
            throw NSError(domain: "RootfsManager", code: 7,
                          userInfo: [NSLocalizedDescriptionKey: AppLocalized("RootFS data/meta.db must be real directories/files, not symlinks")])
        }
        guard isInstalled else {
            throw NSError(
                domain: "RootfsManager",
                code: 3,
                userInfo: [NSLocalizedDescriptionKey: "Rootfs not installed. Run installIfNeeded() first."]
            )
        }
        guard isApprovedBackupDirectory(backupURL),
              isRealDirectoryWithoutFollowingSymlinks(backupURL) else {
            throw NSError(domain: "RootfsManager", code: 7,
                          userInfo: [NSLocalizedDescriptionKey: AppLocalized("Backup must be a real directory in Minis RootFS backup storage or its temporary backup location.")])
        }

        let fm = FileManager.default
        let token = UUID().uuidString
        let userDataPath = dataPath.appendingPathComponent("root", isDirectory: true)
        let stageParent = dataPath.appendingPathComponent(".root-restore-\(token)", isDirectory: true)
        let stagedRoot = stageParent.appendingPathComponent("root", isDirectory: true)
        let oldRoot = stageParent.appendingPathComponent("previous-root", isDirectory: true)
        var keepRecoveryStage = false
        defer { if !keepRecoveryStage { try? fm.removeItem(at: stageParent) } }

        // Copy first; until it is complete, the live /root and its metadata are
        // untouched. Stage on the RootFS volume so later renames are atomic.
        try fm.createDirectory(at: stageParent, withIntermediateDirectories: false)
        try fm.copyItem(at: backupURL, to: stagedRoot)
        guard isRealDirectoryWithoutFollowingSymlinks(stagedRoot) else {
            throw NSError(domain: "RootfsManager", code: 8,
                          userInfo: [NSLocalizedDescriptionKey: AppLocalized("Staged user-data backup is not a real directory.")])
        }

        var hadOldRoot = false
        let existingRoot = pathExistsIncludingSymlink(userDataPath)
        if existingRoot {
            guard isRealDirectoryWithoutFollowingSymlinks(userDataPath) else {
                throw NSError(domain: "RootfsManager", code: 9,
                              userInfo: [NSLocalizedDescriptionKey: AppLocalized("Existing /root is not a real directory; restore was stopped without changing it.")])
            }
            try fm.moveItem(at: userDataPath, to: oldRoot)
            hadOldRoot = true
        }
        guard removeFakefsPath("/root") else {
            if hadOldRoot {
                do { try fm.moveItem(at: oldRoot, to: userDataPath) }
                catch {
                    keepRecoveryStage = true
                    throw NSError(domain: "RootfsManager", code: 10,
                        userInfo: [NSLocalizedDescriptionKey: String(format: AppLocalized("Could not unregister existing /root metadata or restore its directory: %@. The old directory is preserved at %@."), error.localizedDescription, oldRoot.path)])
                }
            }
            throw NSError(domain: "RootfsManager", code: 11,
                          userInfo: [NSLocalizedDescriptionKey: AppLocalized("Could not unregister existing /root metadata; restore was stopped.")])
        }

        do {
            try fm.moveItem(at: stagedRoot, to: userDataPath)
            try registerManagedSubtreeInMetaDB(hostRoot: userDataPath)
            logger.info("[Rootfs] user data restored atomically from \(backupURL.path)")
        } catch {
            // Roll back the filesystem and fakefs index together. If rollback
            // itself fails, preserve the old tree and report both errors rather
            // than deleting user data to make the operation look successful.
            if pathExistsIncludingSymlink(userDataPath) {
                guard removeFakefsPath("/root") else {
                    keepRecoveryStage = true
                    throw NSError(domain: "RootfsManager", code: 12,
                                  userInfo: [NSLocalizedDescriptionKey: AppLocalized("Restore failed and the new /root metadata could not be removed; inspect the rootfs before retrying.")])
                }
                try fm.removeItem(at: userDataPath)
            }
            if hadOldRoot {
                do {
                    try fm.moveItem(at: oldRoot, to: userDataPath)
                    try registerManagedSubtreeInMetaDB(hostRoot: userDataPath)
                } catch {
                    keepRecoveryStage = true
                    throw NSError(domain: "RootfsManager", code: 13,
                        userInfo: [NSLocalizedDescriptionKey: String(format: AppLocalized("Restore failed and the previous /root needs recovery: %@. Recovery data is preserved at %@."), error.localizedDescription, oldRoot.path)])
                }
            }
            throw error
        }
        if hadOldRoot {
            do { try fm.removeItem(at: oldRoot) }
            catch {
                // The restored tree is now indexed and the old tree is retained
                // under a hidden recovery name rather than deleting user data.
                keepRecoveryStage = true
                logger.error("[Rootfs] restored /root but preserved old tree at \(oldRoot.path): \(error.localizedDescription)")
            }
        }
    }

    /// Backups are only restored from the app-owned persistent location or
    /// the unique temporary backup directory created by `reset(keepUserData:)`.
    /// Validate every managed path component with lstat before reading it.
    private func isApprovedBackupDirectory(_ url: URL) -> Bool {
        let fm = FileManager.default
        let candidate = url.standardizedFileURL
        guard candidate.lastPathComponent == "root" else { return false }
        let container = candidate.deletingLastPathComponent().standardizedFileURL
        let appSupport = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].standardizedFileURL
        let support = appSupport.appendingPathComponent("RootfsBackups", isDirectory: true).standardizedFileURL
        let persistent = UUID(uuidString: container.lastPathComponent) != nil
            && container.deletingLastPathComponent().standardizedFileURL == support
            && isRealDirectoryWithoutFollowingSymlinks(appSupport)
            && isRealDirectoryWithoutFollowingSymlinks(support)
            && isRealDirectoryWithoutFollowingSymlinks(container)
        let temporary = fm.temporaryDirectory.standardizedFileURL
        let temporaryBackup = container.lastPathComponent.hasPrefix("rootfs-backup-")
            && container.deletingLastPathComponent().standardizedFileURL == temporary
            && isRealDirectoryWithoutFollowingSymlinks(temporary)
            && isRealDirectoryWithoutFollowingSymlinks(container)
        return (persistent || temporaryBackup) && isRealDirectoryWithoutFollowingSymlinks(candidate)
    }

    /// Overlay default configuration files from the bundle onto the rootfs.
    /// Runs on every boot so app updates with new defaults take effect.
    func applyDefaultMountOverlay() {
        let totalStart = CFAbsoluteTimeGetCurrent()
        logger.info("[DefaultMount] applyDefaultMountOverlay() called")

        guard let overlayURL = Bundle.main.url(forResource: "default_mount", withExtension: nil) else {
            logger.info("[DefaultMount] No default_mount found in bundle")
            return
        }

        let fm = FileManager.default
        guard let enumerator = fm.enumerator(at: overlayURL, includingPropertiesForKeys: [.isRegularFileKey]) else {
            return
        }

        var fileCount = 0
        var copyTotalMs: Double = 0
        var metaDbTotalMs: Double = 0
        while let fileURL = enumerator.nextObject() as? URL {
            guard let values = try? fileURL.resourceValues(forKeys: [.isRegularFileKey]),
                  values.isRegularFile == true else { continue }

            // relativePath e.g. "/etc/pip/pip.conf"
            let relativePath = fileURL.path.replacingOccurrences(of: overlayURL.path, with: "")
            let destURL = dataPath.appendingPathComponent(relativePath)

            do {
                let copyStart = CFAbsoluteTimeGetCurrent()
                try fm.createDirectory(at: destURL.deletingLastPathComponent(), withIntermediateDirectories: true)
                if fm.fileExists(atPath: destURL.path) {
                    try fm.removeItem(at: destURL)
                }
                try fm.copyItem(at: fileURL, to: destURL)
                copyTotalMs += (CFAbsoluteTimeGetCurrent() - copyStart) * 1000
                fileCount += 1

                // Determine the fakefs mode. iOS strips POSIX execute bits
                // from some bundle resources during install, so reading
                // `attributesOfItem` is unreliable for the +x case. Fall
                // back to a path-based heuristic: anything shipped under
                // a standard *bin directory is forced to 0755 so scripts
                // like /usr/local/bin/minis-open are always executable.
                var posixMode: UInt16 = 0o644
                if let attrs = try? fm.attributesOfItem(atPath: fileURL.path),
                   let num = attrs[.posixPermissions] as? NSNumber {
                    posixMode = num.uint16Value
                }
                let binDirs = ["/bin/", "/sbin/", "/usr/bin/", "/usr/sbin/", "/usr/local/bin/", "/usr/local/sbin/"]
                if binDirs.contains(where: { relativePath.hasPrefix($0) }) {
                    posixMode = 0o755
                }
                // [T-mcp-cli-help-and-readonly-ios] The bundled minis-mcp-cli
                // Python lib is app-managed and shipped read-only so users
                // cannot tamper with it from inside iSH (e.g. `vi`). Register
                // these regular files as 0o444 (read-only) — iSH's access_check
                // then rejects writes in-guest. The host copy is unaffected, so
                // the every-boot overwrite still updates them on app upgrade.
                // Scoped to this lib subtree ONLY; the sh wrapper under
                // /usr/local/bin/ stays 0o755 (handled by binDirs above).
                if relativePath.hasPrefix(Self.mcpCliLibPrefix) {
                    posixMode = 0o444
                }
                let fakefsMode: UInt32 = 0o100000 | UInt32(posixMode)

                // Register in fakefs meta.db so iSH kernel can see the file
                let metaStart = CFAbsoluteTimeGetCurrent()
                ensureParentDirsInMetaDB(for: relativePath)
                ensureFakefsMetadata(for: relativePath, isDirectory: false, mode: fakefsMode)
                metaDbTotalMs += (CFAbsoluteTimeGetCurrent() - metaStart) * 1000
            } catch {
                logger.error("[DefaultMount] ERROR \(relativePath): \(error)")
            }
        }

        // [T-mcp-cli-help-and-readonly-ios] The per-file loop above stamped the
        // minis-mcp-cli lib FILES read-only (0o444), but ensureParentDirsInMetaDB
        // creates the containing directories with the default writable mode
        // (0o040755) — which would still let the guest create/delete files
        // inside them. Re-register the lib directories as 0o555 (read+execute,
        // no write) so the whole subtree is read-only to the guest. Idempotent:
        // ensureFakefsMetadata updates the stat row in place each boot.
        for dir in [Self.mcpCliLibDir, "\(Self.mcpCliLibDir)/transport", "\(Self.mcpCliLibDir)/utils"] {
            ensureFakefsMetadata(for: dir, isDirectory: true, mode: 0o040555)
        }

        // Remove PEP 668 EXTERNALLY-MANAGED marker so pip install works without
        // --break-system-packages. Safe in this embedded Alpine rootfs.
        let markerStart = CFAbsoluteTimeGetCurrent()
        removeExternallyManagedMarker()
        let markerMs = (CFAbsoluteTimeGetCurrent() - markerStart) * 1000

        let totalMs = (CFAbsoluteTimeGetCurrent() - totalStart) * 1000
        let avgCopyMs = fileCount > 0 ? copyTotalMs / Double(fileCount) : 0
        let avgMetaMs = fileCount > 0 ? metaDbTotalMs / Double(fileCount) : 0
        logger.info("[DefaultMount] Done. \(fileCount) file(s) overlaid in \(String(format: "%.1f", totalMs))ms — copy: \(String(format: "%.1f", copyTotalMs))ms (avg \(String(format: "%.2f", avgCopyMs))ms/file), metaDB: \(String(format: "%.1f", metaDbTotalMs))ms (avg \(String(format: "%.2f", avgMetaMs))ms/file), marker: \(String(format: "%.1f", markerMs))ms")
    }

    /// [T-aojit-restore] Copy the regular files of a bundle directory into the
    /// rootfs at `linuxDir` and register them in meta.db, the way
    /// applyDefaultMountOverlay does, so the guest can read them. Unlike the
    /// overlay this runs on demand, and the caller removes the files again
    /// from inside the guest (rm keeps meta.db in step).
    func stageFiles(from dir: URL, toLinuxDir linuxDir: String) throws {
        let fm = FileManager.default
        for name in try fm.contentsOfDirectory(atPath: dir.path) {
            let src = dir.appendingPathComponent(name)
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: src.path, isDirectory: &isDir), !isDir.boolValue else { continue }
            let relativePath = "\(linuxDir)/\(name)"
            let dest = dataPath.appendingPathComponent(String(relativePath.dropFirst()))
            try fm.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
            if fm.fileExists(atPath: dest.path) { try fm.removeItem(at: dest) }
            try fm.copyItem(at: src, to: dest)
            ensureParentDirsInMetaDB(for: relativePath)
            ensureFakefsMetadata(for: relativePath, isDirectory: false, mode: 0o100644)
        }
    }

    /// Remove the PEP 668 EXTERNALLY-MANAGED marker file from all Python versions.
    private func removeExternallyManagedMarker() {
        let fm = FileManager.default
        let usrLib = dataPath.appendingPathComponent("usr/lib")
        guard let contents = try? fm.contentsOfDirectory(atPath: usrLib.path) else { return }
        for entry in contents where entry.hasPrefix("python3") {
            let marker = usrLib.appendingPathComponent(entry).appendingPathComponent("EXTERNALLY-MANAGED")
            if fm.fileExists(atPath: marker.path) {
                try? fm.removeItem(at: marker)
                logger.info("[DefaultMount] removed EXTERNALLY-MANAGED from \(entry)")
            }
        }
    }

    // MARK: - Fakefs meta.db helpers

    private static let SQLITE_TRANSIENT = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    private func bindPathBlob(_ stmt: OpaquePointer, index: Int32, path: String) {
        let utf8 = Array(path.utf8)
        sqlite3_bind_blob(stmt, index, utf8, Int32(utf8.count), Self.SQLITE_TRANSIENT)
    }

    private func bindPathBlobChecked(_ stmt: OpaquePointer, index: Int32, path: String) -> Bool {
        let utf8 = Array(path.utf8)
        return sqlite3_bind_blob(stmt, index, utf8, Int32(utf8.count), Self.SQLITE_TRANSIENT) == SQLITE_OK
    }

    private func isRealDirectoryWithoutFollowingSymlinks(_ url: URL) -> Bool {
        var info = stat()
        guard lstat(url.path, &info) == 0 else { return false }
        return (info.st_mode & mode_t(S_IFMT)) == mode_t(S_IFDIR)
    }

    private func pathExistsIncludingSymlink(_ url: URL) -> Bool {
        var info = stat()
        return lstat(url.path, &info) == 0
    }

    private func isRegularFileWithoutFollowingSymlinks(_ url: URL) -> Bool {
        var info = stat()
        guard lstat(url.path, &info) == 0 else { return false }
        return (info.st_mode & mode_t(S_IFMT)) == mode_t(S_IFREG)
    }

    /// MinisDev recovery touches the fakefs backing tree directly. Validate
    /// Documents itself and each app-controlled child directory with lstat.
    /// Do not walk from `/`: on iOS `/var` may be a platform symlink, while
    /// ancestors above the sandbox Documents directory are not app-writable.
    func hasSafeBackingStore() -> Bool {
        let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let metadata = rootfsPath.appendingPathComponent("meta.db")
        return isRealDirectoryWithoutFollowingSymlinks(documents)
            && isRealDirectoryWithoutFollowingSymlinks(rootfsPath)
            && isRealDirectoryWithoutFollowingSymlinks(dataPath)
            && isRegularFileWithoutFollowingSymlinks(metadata)
    }

    func ensureFakefsMetadata(for linuxPath: String, isDirectory: Bool, mode: UInt32? = nil) {
        let metaDBPath = rootfsPath.appendingPathComponent("meta.db").path
        var db: OpaquePointer?
        guard sqlite3_open_v2(metaDBPath, &db, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK,
              let db else { return }
        defer { sqlite3_close(db) }

        let effectiveMode: UInt32 = mode ?? (isDirectory ? 0o040755 : 0o100644)
        _ = upsertFakefsMetadata(db: db, linuxPath: linuxPath, mode: effectiveMode)
    }

    /// Insert or update one fakefs path using an already-open database.
    /// Returns false on any SQLite error so bulk managed-tree registration can
    /// roll the complete change back instead of leaving a partially visible tree.
    private func upsertFakefsMetadata(db: OpaquePointer, linuxPath: String, mode effectiveMode: UInt32) -> Bool {
        var statBytes: [UInt8] = Array(repeating: 0, count: 16)
        let leMode = effectiveMode.littleEndian
        withUnsafeBytes(of: leMode) { src in
            for i in 0..<4 { statBytes[i] = src[i] }
        }

        // If the path already exists, update its stat row in place so we can
        // refresh mode bits (e.g. when a newer app version ships an updated
        // default_mount file with different permissions).
        var checkStmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT inode FROM paths WHERE path = ?", -1, &checkStmt, nil) == SQLITE_OK,
              let checkStmt else { return false }
        defer { sqlite3_finalize(checkStmt) }

        bindPathBlob(checkStmt, index: 1, path: linuxPath)
        let lookup = sqlite3_step(checkStmt)
        if lookup == SQLITE_ROW {
            let existingInode = sqlite3_column_int64(checkStmt, 0)
            var updateStmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, "UPDATE stats SET stat = ? WHERE inode = ?", -1, &updateStmt, nil) == SQLITE_OK,
                  let updateStmt else { return false }
            defer { sqlite3_finalize(updateStmt) }
            sqlite3_bind_blob(updateStmt, 1, statBytes, Int32(statBytes.count), Self.SQLITE_TRANSIENT)
            sqlite3_bind_int64(updateStmt, 2, existingInode)
            return sqlite3_step(updateStmt) == SQLITE_DONE
        }
        guard lookup == SQLITE_DONE else { return false }

        var insertStatStmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "INSERT INTO stats (stat) VALUES (?)", -1, &insertStatStmt, nil) == SQLITE_OK,
              let insertStatStmt else { return false }
        defer { sqlite3_finalize(insertStatStmt) }

        sqlite3_bind_blob(insertStatStmt, 1, statBytes, Int32(statBytes.count), Self.SQLITE_TRANSIENT)
        guard sqlite3_step(insertStatStmt) == SQLITE_DONE else { return false }

        var insertPathStmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "INSERT OR REPLACE INTO paths (path, inode) VALUES (?, last_insert_rowid())", -1, &insertPathStmt, nil) == SQLITE_OK,
              let insertPathStmt else { return false }
        defer { sqlite3_finalize(insertPathStmt) }

        bindPathBlob(insertPathStmt, index: 1, path: linuxPath)
        return sqlite3_step(insertPathStmt) == SQLITE_DONE
    }

    /// [T-minisdev-register-tree] Register an app-managed subtree with the real
    /// file type and POSIX mode from lstat, including symlinks. The generic
    /// registrar below is intentionally lightweight and historically treated
    /// every non-directory as a regular file; Theos SDKs require executable
    /// scripts and symlink headers/libraries, so a deployed SDK must retain
    /// those metadata distinctions. One SQLite transaction keeps a 14k-entry
    /// SDK registration bounded and all-or-nothing.
    func registerManagedSubtreeInMetaDB(hostRoot: URL) throws {
        struct Item {
            let linuxPath: String
            let mode: UInt32
            let isDirectory: Bool
        }

        let fm = FileManager.default
        let dataPrefix = dataPath.standardizedFileURL.path
        let root = hostRoot.standardizedFileURL.path
        guard isRealDirectoryWithoutFollowingSymlinks(rootfsPath),
              isRealDirectoryWithoutFollowingSymlinks(dataPath),
              isRegularFileWithoutFollowingSymlinks(rootfsPath.appendingPathComponent("meta.db")) else {
            throw NSError(domain: "RootfsManager", code: 19,
                          userInfo: [NSLocalizedDescriptionKey: AppLocalized("RootFS data/meta.db must be real directories/files, not symlinks")])
        }
        guard root.hasPrefix(dataPrefix + "/"), root != dataPrefix else {
            throw NSError(domain: "RootfsManager", code: 20,
                          userInfo: [NSLocalizedDescriptionKey: AppLocalized("Managed tree is outside the RootFS data directory")])
        }

        func item(at path: String) throws -> Item {
            var st = stat()
            guard lstat(path, &st) == 0 else {
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno),
                              userInfo: [NSFilePathErrorKey: path])
            }
            let kind = st.st_mode & mode_t(S_IFMT)
            guard kind == mode_t(S_IFDIR) || kind == mode_t(S_IFREG) || kind == mode_t(S_IFLNK) else {
                throw NSError(domain: "RootfsManager", code: 21,
                              userInfo: [NSLocalizedDescriptionKey: String(format: AppLocalized("Unsupported special file in managed tree: %@"), path)])
            }
            return Item(linuxPath: path == dataPrefix ? "/" : String(path.dropFirst(dataPrefix.count)),
                        mode: UInt32(st.st_mode), isDirectory: kind == mode_t(S_IFDIR))
        }

        var items: [Item] = []
        var stack: [String] = [root]
        while let current = stack.popLast() {
            let currentItem = try item(at: current)
            items.append(currentItem)
            guard currentItem.isDirectory else { continue }
            let children = try fm.contentsOfDirectory(atPath: current)
            for name in children {
                let child = (current as NSString).appendingPathComponent(name)
                let childItem = try item(at: child) // lstat: never follows symlink directories
                items.append(childItem)
                if childItem.isDirectory { stack.append(child) }
            }
        }

        // Include host-backed parents (normally /root) so fakefs can traverse
        // to the installed tree even on a repaired/custom rootfs.
        let rootLinux = try item(at: root).linuxPath
        var parent = (rootLinux as NSString).deletingLastPathComponent
        while parent != "/" && !parent.isEmpty {
            let host = dataPrefix + parent
            if fm.fileExists(atPath: host) {
                var st = stat()
                if lstat(host, &st) == 0, (st.st_mode & mode_t(S_IFMT)) == mode_t(S_IFDIR) {
                    items.append(Item(linuxPath: parent, mode: UInt32(st.st_mode), isDirectory: true))
                }
            }
            parent = (parent as NSString).deletingLastPathComponent
        }

        var unique: [String: Item] = [:]
        for entry in items { unique[entry.linuxPath] = entry }
        let ordered = unique.values.sorted {
            let ld = $0.linuxPath.filter { $0 == "/" }.count
            let rd = $1.linuxPath.filter { $0 == "/" }.count
            return ld == rd ? $0.linuxPath < $1.linuxPath : ld < rd
        }

        var db: OpaquePointer?
        let dbPath = rootfsPath.appendingPathComponent("meta.db").path
        guard sqlite3_open_v2(dbPath, &db, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK, let db else {
            throw NSError(domain: "RootfsManager", code: 22,
                          userInfo: [NSLocalizedDescriptionKey: AppLocalized("Could not open fakefs metadata database")])
        }
        defer { sqlite3_close(db) }
        guard sqlite3_exec(db, "BEGIN IMMEDIATE", nil, nil, nil) == SQLITE_OK else {
            throw NSError(domain: "RootfsManager", code: 23,
                          userInfo: [NSLocalizedDescriptionKey: AppLocalized("Could not begin fakefs metadata transaction")])
        }
        do {
            for entry in ordered where !upsertFakefsMetadata(db: db, linuxPath: entry.linuxPath, mode: entry.mode) {
                throw NSError(domain: "RootfsManager", code: 24,
                              userInfo: [NSLocalizedDescriptionKey: String(format: AppLocalized("Could not register fakefs path %@"), entry.linuxPath)])
            }
            guard sqlite3_exec(db, "COMMIT", nil, nil, nil) == SQLITE_OK else {
                throw NSError(domain: "RootfsManager", code: 25,
                              userInfo: [NSLocalizedDescriptionKey: AppLocalized("Could not commit fakefs metadata transaction")])
            }
        } catch {
            sqlite3_exec(db, "ROLLBACK", nil, nil, nil)
            throw error
        }
    }

    func ensureParentDirsInMetaDB(for linuxPath: String) {
        var current = (linuxPath as NSString).deletingLastPathComponent
        var dirs: [String] = []
        while current != "/" && !current.isEmpty {
            dirs.append(current)
            current = (current as NSString).deletingLastPathComponent
        }
        for dir in dirs.reversed() {
            ensureFakefsMetadata(for: dir, isDirectory: true)
        }
    }

    /// Remove a path (and, if it's a directory subtree, all of its descendants)
    /// from fakefs `meta.db`. Also drops orphaned `stats` rows. Safe to call on
    /// paths that don't exist in meta.db (it's a no-op in that case).
    @discardableResult
    func removeFakefsPath(_ linuxPath: String) -> Bool {
        let metaDBPath = rootfsPath.appendingPathComponent("meta.db").path
        var openedDB: OpaquePointer?
        let openResult = sqlite3_open_v2(metaDBPath, &openedDB, SQLITE_OPEN_READWRITE, nil)
        guard openResult == SQLITE_OK, let db = openedDB else {
            if let openedDB { sqlite3_close(openedDB) }
            return false
        }
        defer { sqlite3_close(db) }
        guard sqlite3_exec(db, "BEGIN IMMEDIATE", nil, nil, nil) == SQLITE_OK else { return false }
        var transactionOpen = true
        defer { if transactionOpen { sqlite3_exec(db, "ROLLBACK", nil, nil, nil) } }

        // Collect inodes of rows that will be deleted so we can drop their
        // stat rows too (meta.db has no FK cascade).
        var inodes: [Int64] = []
        let prefix = linuxPath.hasSuffix("/") ? linuxPath : linuxPath + "/"
        var selectStmt: OpaquePointer?
        let selectPrepareResult = sqlite3_prepare_v2(db,
            "SELECT inode FROM paths WHERE path = ? OR substr(path, 1, ?) = ?",
            -1, &selectStmt, nil)
        guard selectPrepareResult == SQLITE_OK, let selectStmt else {
            if let selectStmt { sqlite3_finalize(selectStmt) }
            return false
        }
        guard bindPathBlobChecked(selectStmt, index: 1, path: linuxPath) else {
            sqlite3_finalize(selectStmt)
            return false
        }
        guard sqlite3_bind_int(selectStmt, 2, Int32(Array(prefix.utf8).count)) == SQLITE_OK else {
            sqlite3_finalize(selectStmt)
            return false
        }
        guard bindPathBlobChecked(selectStmt, index: 3, path: prefix) else {
            sqlite3_finalize(selectStmt)
            return false
        }
        var selectResult = SQLITE_OK
        while true {
            selectResult = sqlite3_step(selectStmt)
            if selectResult == SQLITE_ROW {
                inodes.append(sqlite3_column_int64(selectStmt, 0))
            } else {
                break
            }
        }
        sqlite3_finalize(selectStmt)
        guard selectResult == SQLITE_DONE else { return false }

        var deletePathsStmt: OpaquePointer?
        let deletePathsPrepareResult = sqlite3_prepare_v2(db,
            "DELETE FROM paths WHERE path = ? OR substr(path, 1, ?) = ?",
            -1, &deletePathsStmt, nil)
        guard deletePathsPrepareResult == SQLITE_OK, let deletePathsStmt else {
            if let deletePathsStmt { sqlite3_finalize(deletePathsStmt) }
            return false
        }
        guard bindPathBlobChecked(deletePathsStmt, index: 1, path: linuxPath) else {
            sqlite3_finalize(deletePathsStmt)
            return false
        }
        guard sqlite3_bind_int(deletePathsStmt, 2, Int32(Array(prefix.utf8).count)) == SQLITE_OK else {
            sqlite3_finalize(deletePathsStmt)
            return false
        }
        guard bindPathBlobChecked(deletePathsStmt, index: 3, path: prefix) else {
            sqlite3_finalize(deletePathsStmt)
            return false
        }
        let deletePathsResult = sqlite3_step(deletePathsStmt)
        sqlite3_finalize(deletePathsStmt)
        guard deletePathsResult == SQLITE_DONE else { return false }

        var deleteStatsStmt: OpaquePointer?
        let deleteStatsPrepareResult = sqlite3_prepare_v2(db,
            "DELETE FROM stats WHERE inode = ? AND NOT EXISTS (SELECT 1 FROM paths WHERE inode = ?)",
            -1, &deleteStatsStmt, nil)
        guard deleteStatsPrepareResult == SQLITE_OK, let deleteStatsStmt else {
            if let deleteStatsStmt { sqlite3_finalize(deleteStatsStmt) }
            return false
        }
        for inode in inodes {
            guard sqlite3_reset(deleteStatsStmt) == SQLITE_OK,
                  sqlite3_bind_int64(deleteStatsStmt, 1, inode) == SQLITE_OK,
                  sqlite3_bind_int64(deleteStatsStmt, 2, inode) == SQLITE_OK,
                  sqlite3_step(deleteStatsStmt) == SQLITE_DONE else {
                sqlite3_finalize(deleteStatsStmt)
                return false
            }
        }
        sqlite3_finalize(deleteStatsStmt)
        guard sqlite3_exec(db, "COMMIT", nil, nil, nil) == SQLITE_OK else { return false }
        transactionOpen = false
        return true
    }

    /// Register every existing file/directory under `hostRoot` into `meta.db`,
    /// using Linux paths relative to `dataPath`. Used after copying a directory
    /// subtree from the host filesystem (e.g. FileBrowser import/copy/move)
    /// so that the iSH kernel can see the new entries.
    func registerSubtreeInMetaDB(hostRoot: URL) {
        let fm = FileManager.default
        let dataPrefix = dataPath.standardized.path
        let rootStd = hostRoot.standardized.path
        guard rootStd == dataPrefix || rootStd.hasPrefix(dataPrefix + "/") else { return }

        func linuxPath(for hostPath: String) -> String? {
            if hostPath == dataPrefix { return "/" }
            guard hostPath.hasPrefix(dataPrefix + "/") else { return nil }
            return String(hostPath.dropFirst(dataPrefix.count))
        }

        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: rootStd, isDirectory: &isDir) else { return }
        guard let rootLinux = linuxPath(for: rootStd) else { return }

        ensureParentDirsInMetaDB(for: rootLinux)
        ensureFakefsMetadata(for: rootLinux, isDirectory: isDir.boolValue)
        guard isDir.boolValue else { return }

        var stack: [URL] = [URL(fileURLWithPath: rootStd)]
        while let dir = stack.popLast() {
            guard let children = try? fm.contentsOfDirectory(at: dir,
                                                             includingPropertiesForKeys: [.isDirectoryKey],
                                                             options: []) else { continue }
            for child in children {
                let childStd = child.standardized.path
                guard let childLinux = linuxPath(for: childStd) else { continue }
                var childIsDir: ObjCBool = false
                fm.fileExists(atPath: childStd, isDirectory: &childIsDir)
                ensureFakefsMetadata(for: childLinux, isDirectory: childIsDir.boolValue)
                if childIsDir.boolValue {
                    stack.append(URL(fileURLWithPath: childStd))
                }
            }
        }
    }

    /// Drop the process-local RootFS size total so the next read re-walks the
    /// tree. Called on deploy/remove/reset/restore/install and by every
    /// explicit MinisDev invalidation.
    func invalidateRootfsSizeCache() {
        rootfsSizeCacheLock.lock()
        rootfsSizeCacheGeneration &+= 1
        rootfsSizeCache = nil
        let defaults = UserDefaults.standard
        defaults.removeObject(forKey: Self.rootfsSizeCacheBytesKey)
        defaults.removeObject(forKey: Self.rootfsSizeCacheAtKey)
        defaults.removeObject(forKey: Self.rootfsSizeCachePathKey)
        rootfsSizeCacheLock.unlock()
    }

    private func computeRootfsSize() throws -> Int64 {
        guard FileManager.default.fileExists(atPath: rootfsPath.path) else { return 0 }

        var totalSize: Int64 = 0
        let enumerator = FileManager.default.enumerator(at: rootfsPath, includingPropertiesForKeys: [.fileSizeKey])

        while let fileURL = enumerator?.nextObject() as? URL {
            if let attributes = try? FileManager.default.attributesOfItem(atPath: fileURL.path),
               let fileSize = attributes[.size] as? Int64 {
                totalSize += fileSize
            }
        }

        return totalSize
    }

    /// Get the size of the rootfs installation, reusing a recent total across
    /// page entries and launches. The producer is serialized off the main
    /// thread; an invalidation that lands while it walks prevents that stale
    /// result from entering the memory or persisted cache.
    /// - Returns: Size in bytes
    func getRootfsSize() throws -> Int64 {
        return try rootfsSizeCacheQueue.sync {
            let path = rootfsPath.standardizedFileURL.path
            while true {
                let now = Date()
                rootfsSizeCacheLock.lock()
                let generation = rootfsSizeCacheGeneration
                if let cached = rootfsSizeCache,
                   now.timeIntervalSince(cached.at) >= 0,
                   now.timeIntervalSince(cached.at) < rootfsSizeCacheTTL {
                    let bytes = cached.bytes
                    rootfsSizeCacheLock.unlock()
                    return bytes
                }
                rootfsSizeCacheLock.unlock()

                let defaults = UserDefaults.standard
                if let storedPath = defaults.string(forKey: Self.rootfsSizeCachePathKey),
                   storedPath == path,
                   let storedAt = defaults.object(forKey: Self.rootfsSizeCacheAtKey) as? NSNumber,
                   let storedBytes = defaults.object(forKey: Self.rootfsSizeCacheBytesKey) as? NSNumber {
                    let at = Date(timeIntervalSince1970: storedAt.doubleValue)
                    let age = now.timeIntervalSince(at)
                    if age >= 0, age < rootfsSizeCacheTTL {
                        rootfsSizeCacheLock.lock()
                        if rootfsSizeCacheGeneration == generation {
                            rootfsSizeCache = (storedBytes.int64Value, at)
                            rootfsSizeCacheLock.unlock()
                            return storedBytes.int64Value
                        }
                        rootfsSizeCacheLock.unlock()
                        continue
                    }
                }

                let bytes = try computeRootfsSize()
                let completedAt = Date()
                rootfsSizeCacheLock.lock()
                if generation == rootfsSizeCacheGeneration {
                    rootfsSizeCache = (bytes, completedAt)
                    defaults.set(NSNumber(value: bytes), forKey: Self.rootfsSizeCacheBytesKey)
                    defaults.set(NSNumber(value: completedAt.timeIntervalSince1970),
                                 forKey: Self.rootfsSizeCacheAtKey)
                    defaults.set(path, forKey: Self.rootfsSizeCachePathKey)
                }
                rootfsSizeCacheLock.unlock()
                return bytes
            }
        }
    }

    private func unzipFile(at sourceURL: URL, to destinationURL: URL) throws {
        let fileManager = FileManager.default

        guard let archive = ZIPArchive(url: sourceURL) else {
            throw NSError(
                domain: "RootfsManager",
                code: 2,
                userInfo: [NSLocalizedDescriptionKey: "Failed to open zip archive"]
            )
        }

        // Find common prefix to strip (e.g., "alpine-rootfs/")
        let prefix = "alpine-rootfs/"

        for entry in archive.entries {
            var relativePath = entry.path

            // Strip the common prefix if present
            if relativePath.hasPrefix(prefix) {
                relativePath = String(relativePath.dropFirst(prefix.count))
            }

            // Skip empty paths (the root directory itself)
            guard !relativePath.isEmpty else { continue }

            let entryPath = destinationURL.appendingPathComponent(relativePath)

            // Create parent directories if needed
            let parentDir = entryPath.deletingLastPathComponent()
            if !fileManager.fileExists(atPath: parentDir.path) {
                try fileManager.createDirectory(at: parentDir, withIntermediateDirectories: true)
            }

            // Extract entry
            if entry.isDirectory {
                try fileManager.createDirectory(at: entryPath, withIntermediateDirectories: true)
            } else {
                if let data = try archive.extractData(for: entry) {
                    try data.write(to: entryPath)
                }
            }
        }
    }
}

// MARK: - MinisDev build environment (T-minisdev-rootfs-install)

// BEGIN MinisDevScanCachePolicy
/// Pure validation policy for the persisted MinisDev scan cache.
///
/// Foundation only and free of filesystem/UI dependencies so the standalone
/// harness compiles this exact block. A cached verification is reusable only
/// when its schema, app version/build and complete cheap fingerprint all match.
/// Anything else — including a missing or undecodable document — asks for a
/// real rescan. It never turns a cache miss into an "installed" answer.
enum MinisDevScanCachePolicy {
    static let schema = 1

    struct Envelope<Value: Codable>: Codable {
        let schema: Int
        let appVersion: String
        let fingerprint: String
        let value: Value
    }

    enum Verdict: Equatable {
        case reusable
        case rescan
    }

    /// Generation/token bookkeeping for one producer. Invalidation advances
    /// the generation and detaches any in-flight ticket, so its late result
    /// can never be published over the newer state.
    struct Flight: Equatable {
        struct Ticket: Equatable {
            let generation: UInt64
            let id: UUID
        }

        private(set) var generation: UInt64 = 0
        private(set) var active: Ticket?

        mutating func invalidate() {
            generation &+= 1
            active = nil
        }

        mutating func begin(id: UUID = UUID()) -> Ticket? {
            guard active == nil else { return nil }
            let ticket = Ticket(generation: generation, id: id)
            active = ticket
            return ticket
        }

        mutating func finish(_ ticket: Ticket) -> Bool {
            guard active == ticket else { return false }
            active = nil
            return ticket.generation == generation
        }
    }

    static func appVersion(short: String?, build: String?) -> String {
        let short = (short ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let build = (build ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return "\(short)|\(build)"
    }

    static func verdict<Value: Codable>(cached: Envelope<Value>?,
                               currentFingerprint: String,
                               expectedAppVersion: String,
                               expectedSchema: Int = schema) -> Verdict {
        guard let cached,
              !currentFingerprint.isEmpty,
              cached.schema == expectedSchema,
              cached.appVersion == expectedAppVersion,
              !cached.fingerprint.isEmpty,
              cached.fingerprint == currentFingerprint else { return .rescan }
        return .reusable
    }

    static func encode<Value: Codable>(_ value: Value,
                                       fingerprint: String,
                                       appVersion: String,
                                       schema: Int = schema) -> Data? {
        let envelope = Envelope(schema: schema, appVersion: appVersion,
                                fingerprint: fingerprint, value: value)
        return try? JSONEncoder().encode(envelope)
    }

    static func decode<Value: Codable>(_ data: Data?,
                                       expectedAppVersion: String,
                                       expectedSchema: Int = schema) -> Envelope<Value>? {
        guard let data,
              let envelope = try? JSONDecoder().decode(Envelope<Value>.self, from: data),
              envelope.schema == expectedSchema,
              envelope.appVersion == expectedAppVersion,
              !envelope.fingerprint.isEmpty else { return nil }
        return envelope
    }
}
// END MinisDevScanCachePolicy

/// The offline kit's MinisDevOfflineKit.tar.gz digest, copied from its signed
/// sidecar and independently verified against the user-provided archive.
/// The SDK inside this kit is licensed for personal use; the app deliberately
/// does not bundle or publish the kit.
enum MinisDevEnvironmentInstaller {
    static let archiveSHA256 = "ce65e05da91b05d89e7eab98b174020b36fd785ae556e908802bc9b76417f888"
    /// Approved flat v3 archive digest. No archive bytes are bundled; an
    /// accepted file is still checked against the live structural contract.
    static let flatV3ArchiveSHA256 = "6ec64ca9de64ac4a29c3974083d1332a782244c9dad2915a2cfcb61b3c945351"
    static let archiveByteCount: Int64 = 423_673_169
    static let innerTarSHA256 = "f4d55d786784b8b81abb4b18f4f680dd7b52c643244be9087e1fbbccac6e0f29"
    static let innerTarByteCount: Int64 = 352_215_040
    /// Runtime cap and conservative preflight bound for the complete expanded
    /// legacy wrapper (including MinisDev.tar). This is an explicit accepted
    /// upper limit, not a claim that an absent archive fixture was measured.
    /// Reject larger wrappers before payload normalization.
    static let legacyWrapperExpandedBytes: Int64 = 512 * 1024 * 1024
    static let toolchainSHA256 = "3d0643480324e1b2708567e621a777ce6033d48e93566dbdeec273374f6c610c"
    static let expectedToolchainBytes: Int64 = 115_384_657
    static let expandedTreeBytes: Int64 = 333_453_808
    static let guestPath = "/root/MinisDev"
    // RFC 1952 magic + DEFLATE method are stable; flags vary with gzip metadata.
    private static let archiveFileSignature: [UInt8] = [0x1f, 0x8b, 0x08]
    private static let markerName = ".minisdev-install.json"
    private static let markerId = "com.openminis.app.minisdev-rootfs/v1"
    /// [T-minisdev-generic-archive] Marker for a user-provided environment
    /// deployed through the generic path. A different file name AND id so the
    /// pinned-kit checks (`hasManagedMarker`, `state()`, `isCompletePayload`)
    /// can never mistake one for the other.
    static let genericMarkerName = ".minisdev-generic.json"
    static let genericMarkerId = "com.openminis.app.minisdev-generic/v1"
    /// Digests with an explicitly approved provenance. Structural validation
    /// remains mandatory; this list is not a substitute for validating files.
    static let approvedGenericSourceDigests: Set<String> = [
        archiveSHA256,
        flatV3ArchiveSHA256
    ]

    static func isApprovedGenericSourceDigest(_ digest: String) -> Bool {
        approvedGenericSourceDigests.contains(digest)
    }
    private static let log = AppLogger(category: "MinisDevInstaller")
    private static let operationLock = NSLock()
    private static let capabilityLock = NSLock()
    private static var capabilityRevision: UInt64 = 0

    /// Cheap revision token for prompt-cache keys; does not touch disk.
    static func agentCapabilityRevision() -> UInt64 {
        capabilityLock.lock(); defer { capabilityLock.unlock() }
        return capabilityRevision
    }

    /// Build the agent-facing summary from lightweight marker/layout state.
    /// `state()` uses lstat and small marker reads; it does not hash the SDK.
    static func capabilitySnapshotForAgent() -> (revision: UInt64, fragment: String) {
        let revision = agentCapabilityRevision()
        let fragment: String
        switch state() {
        case .absent: fragment = "MinisDev RootFS environment: not installed."
        case .installed:
            let tipaBuilder = isRegularFile(targetHostURL.appendingPathComponent("v2/build-tipa.py"))
            let packageFact = tipaBuilder
                ? " `build-tipa.py` creates a package; output is delivered under active RootHide Documents/Downloads (builder validates path)."
                : " This approved legacy kit does not include `build-tipa.py`; it can build with its listed entry points but does not claim TIPA packaging."
            fragment = "MinisDev is installed at Linux /root/MinisDev. Build a project with `python3 /root/MinisDev/v2/build-v2.py <project-dir>`; the v1 `build-project.sh` path is also available.\(packageFact) This environment is build-only and does not install packages or auto-install optional debs. It targets RootHide arm64e and the bundled iPhoneOS16.4 SDK; newer SDK/API targets and non-RootHide hosts are not promised."
        case .unmanagedConflict: fragment = "MinisDev RootFS environment: unmanaged content exists; do not overwrite automatically."
        case .invalidManaged: fragment = "MinisDev RootFS environment: managed marker exists but payload validation failed; do not assume ready."
        }
        return (revision, fragment)
    }

    /// Call after any deployment/removal/reset that can change agent-visible
    /// state. Monotonic, process-local, and deliberately cheap.
    static func invalidateAgentCapabilitySnapshot() {
        capabilityLock.lock(); capabilityRevision &+= 1; capabilityLock.unlock()
    }

    struct InstallMarker: Codable {
        let schema: Int
        let markerId: String
        let archiveSHA256: String
        let toolchainSHA256: String
        let missingHostTools: [String]?
        let installedAt: Date
    }

    private struct TransactionJournal: Codable {
        enum Phase: String, Codable {
            case prepared, oldMoved, targetMoved, registered
            case rollbackTargetNeedsRegistration
            case removePending, removeRollbackPending
        }
        let phase: Phase
        let stageName: String?
        let backupName: String?
        let trashName: String?
        let transactionId: String
    }

    enum State: Equatable {
        case absent
        case installed(String)
        case unmanagedConflict
        case invalidManaged(String)
    }

    /// State of the legacy RootHide-visible copy under the active hidden
    /// Documents directory.  This is deliberately separate from `State`,
    /// which describes the canonical RootFS copy at `/root/MinisDev`.
    /// A directory without our marker, or with an incomplete payload, is a
    /// conflict: it is reported to the UI but is never removed automatically.
    enum RootHideDocumentsState: Equatable {
        case unavailable(String)
        case absent(path: URL)
        case installed(path: URL, digest: String)
        case legacy(path: URL)
        case conflict(path: URL?, reason: String)
    }

    enum InstallError: LocalizedError {
        case rootfsMissing
        case activeSession
        case noDeviceShell
        case requiresRootHide
        case kernelAlreadyBooted
        case noSpace(required: Int64, available: Int64)
        case wrongSize(Int64)
        case checksumMismatch
        case cancelled
        case targetConflict
        case currentAlreadyInstalled
        case missingHostTool(String)
        case shellFailed(String)
        case invalidPayload(String)
        case metadata(String)
        case notManaged
        case rootHideNotManaged
        /// [T-minisdev-generic-archive] A recognised archive format this build
        /// cannot unpack (RAR today), or a decoder the device does not have.
        case unsupportedEnvironmentArchive(String)

        var errorDescription: String? {
            switch self {
            case .rootfsMissing: return AppLocalized("RootFS is not installed. Install it first.")
            case .activeSession: return AppLocalized("Stop active agent tasks and terminals before changing the build environment.")
            case .noDeviceShell: return AppLocalized("A RootHide device shell is required to install this device-side build environment.")
            case .requiresRootHide: return AppLocalized("This kit's .deb delivery target is RootHide-specific; it can only be deployed on a detected RootHide install.")
            case .kernelAlreadyBooted: return AppLocalized("Quit and reopen Minis before deploying or removing this environment; the Linux filesystem is already mounted.")
            case .noSpace(let required, let available):
                return String(format: AppLocalized("Not enough free space: need about %@, have %@."),
                              ByteCountFormatter.string(fromByteCount: required, countStyle: .file),
                              ByteCountFormatter.string(fromByteCount: available, countStyle: .file))
            case .wrongSize(let size):
                return String(format: AppLocalized("Wrong archive size (%lld bytes). Select MinisDevOfflineKit.tar.gz, not the outer environment.zip."), size)
            case .checksumMismatch: return AppLocalized("Archive SHA-256 does not match the approved MinisDev kit. Nothing was installed.")
            case .cancelled: return AppLocalized("MinisDev deployment was cancelled.")
            case .targetConflict: return AppLocalized("The guest path /root/MinisDev already exists but is not managed by Minis. Move or back it up manually before installing.")
            case .currentAlreadyInstalled: return AppLocalized("This exact MinisDev kit is already deployed.")
            case .missingHostTool(let name):
                return String(format: AppLocalized("The device-side command '%@' is missing. Install the required RootHide host tools, then try again."), name)
            case .shellFailed(let output):
                // Translate our fixed diagnostics, never the shell commands or arbitrary tool output.
                switch output {
                case "": return AppLocalized("The device-side extraction command failed.")
                case "Refusing: Documents does not resolve into RootHide jbroot":
                    return AppLocalized("Refusing: Documents does not resolve into RootHide jbroot")
                case "Refusing: hidden Downloads is a symlink":
                    return AppLocalized("Refusing: hidden Downloads is a symlink")
                case "Refusing: Downloads is not a directory":
                    return AppLocalized("Refusing: Downloads is not a directory")
                case "Hidden Downloads is not writable by the mobile user":
                    return AppLocalized("Hidden Downloads is not writable by the mobile user")
                default: return String(format: AppLocalized("Device command failed: %@"), output)
                }
            case .invalidPayload(let reason):
                return String(format: AppLocalized("The archive contents did not pass validation: %@"), reason)
            case .metadata(let reason):
                return String(format: AppLocalized("Could not register the environment in the Linux filesystem: %@"), reason)
            case .notManaged: return AppLocalized("Refusing to remove /root/MinisDev because it is not marked as installed by Minis.")
            case .rootHideNotManaged: return AppLocalized("Refusing to remove hidden Documents/MinisDev because it is not a complete Minis-managed install.")
            case .unsupportedEnvironmentArchive(let reason): return reason
            }
        }
    }

    private static var rootHostURL: URL {
        RootfsManager.shared.dataPath.appendingPathComponent("root", isDirectory: true)
    }

    private static var targetHostURL: URL {
        rootHostURL.appendingPathComponent("MinisDev", isDirectory: true)
    }

    private static var markerURL: URL {
        targetHostURL.appendingPathComponent(markerName)
    }

    private static var journalURL: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("MinisDevInstallTransaction.json")
    }

    private static func writeJournal(_ journal: TransactionJournal?) throws {
        if let journal {
            try FileManager.default.createDirectory(at: journalURL.deletingLastPathComponent(),
                                                     withIntermediateDirectories: true)
            try JSONEncoder().encode(journal).write(to: journalURL, options: .atomic)
        } else {
            try? FileManager.default.removeItem(at: journalURL)
        }
    }

    private static func safeChild(_ name: String?, prefix: String) -> URL? {
        guard let name, name.hasPrefix(prefix), !name.contains("/"), name != ".", name != ".." else { return nil }
        return rootHostURL.appendingPathComponent(name, isDirectory: true)
    }

    private static func stageOwnerURL(for stage: URL) -> URL {
        stage.appendingPathComponent(".minisdev-transaction-owner", isDirectory: false)
    }

    /// After a stage is renamed into the final target, remove its transient
    /// ownership marker before fakefs registration. Recovery can safely retry
    /// this operation when the journal still records the transaction.
    private static func removeOwnedStageMarkerIfPresent(in directory: URL, transactionId: String) throws {
        let owner = stageOwnerURL(for: directory)
        guard pathExistsIncludingSymlink(owner) else { return }
        guard isRealDirectory(directory), isRegularFile(owner),
              (try? String(contentsOf: owner, encoding: .utf8)) == transactionId else {
            throw InstallError.metadata(AppLocalized("Refusing to remove an unowned MinisDev transaction marker"))
        }
        try FileManager.default.removeItem(at: owner)
    }

    /// Reserve an unpredictable stage directory with an in-tree owner marker
    /// tied to the journal transaction. The journal is written first; only
    /// after mkdir succeeds is the directory marked as safe to remove.
    private static func reserveOwnedStage(at stage: URL, transactionId: String) throws {
        guard UUID(uuidString: transactionId) != nil,
              stage.lastPathComponent == ".MinisDev.stage-\(transactionId)",
              safeChild(stage.lastPathComponent, prefix: ".MinisDev.stage-")?.standardizedFileURL.path
                == stage.standardizedFileURL.path,
              !pathExistsIncludingSymlink(stage) else {
            throw InstallError.metadata(AppLocalized("Invalid or already occupied MinisDev stage path"))
        }
        try FileManager.default.createDirectory(at: stage, withIntermediateDirectories: false)
        let owner = stageOwnerURL(for: stage)
        guard !pathExistsIncludingSymlink(owner) else {
            throw InstallError.metadata(AppLocalized("MinisDev stage owner record already exists"))
        }
        do {
            try Data(transactionId.utf8).write(to: owner, options: .atomic)
            guard isRegularFile(owner),
                  (try? String(contentsOf: owner, encoding: .utf8)) == transactionId else {
                throw InstallError.metadata(AppLocalized("Could not verify MinisDev stage ownership"))
            }
        } catch {
            // Remove only the exact, empty reservation created above. If
            // anything is present besides our verified marker, leave it for
            // recovery rather than deleting an unowned directory.
            try? removeOwnedStage(named: stage.lastPathComponent,
                                  transactionId: transactionId,
                                  allowEmptyUnmarked: true)
            throw error
        }
    }

    /// Remove only a real directory whose in-tree owner marker matches both its
    /// journaled name and transaction id. Missing stage is already clean; an
    /// unowned directory or symlink is preserved and leaves the journal.
    private static func removeOwnedStage(named name: String?, transactionId: String?,
                                         allowEmptyUnmarked: Bool = false) throws {
        guard let name else { return }
        guard let transactionId, UUID(uuidString: transactionId) != nil,
              name == ".MinisDev.stage-\(transactionId)",
              let stage = safeChild(name, prefix: ".MinisDev.stage-") else {
            throw InstallError.metadata(AppLocalized("Invalid MinisDev stage recovery identity"))
        }
        let owner = stageOwnerURL(for: stage)
        let stageExists = pathExistsIncludingSymlink(stage)
        guard stageExists else { return }
        guard isRealDirectory(stage) else {
            throw InstallError.metadata(AppLocalized("Refusing to remove a non-directory MinisDev stage"))
        }
        if isRegularFile(owner),
           (try? String(contentsOf: owner, encoding: .utf8)) == transactionId {
            try FileManager.default.removeItem(at: stage)
            return
        }
        let hasNoOwner = !pathExistsIncludingSymlink(owner)
        let isEmpty = (try? FileManager.default.contentsOfDirectory(atPath: stage.path).isEmpty) == true
        guard allowEmptyUnmarked, hasNoOwner, isEmpty else {
            throw InstallError.metadata(AppLocalized("Refusing to remove an unowned MinisDev stage"))
        }
        try FileManager.default.removeItem(at: stage)
    }

    /// Recover only our own interrupted rename transactions. A previous target
    /// wins over an incomplete stage; an installed marker wins over stale
    /// rollback folders. Unrecognised user directories are never deleted.
    static func recoverInterruptedOperations() {
        let fm = FileManager.default
        guard RootfsManager.shared.hasSafeBackingStore(), isRealDirectory(rootHostURL) else { return }
        let names = (try? fm.contentsOfDirectory(atPath: rootHostURL.path)) ?? []
        let backups = names.filter { $0.hasPrefix(".MinisDev.rollback-") }.sorted(by: >)
        let journal = (try? Data(contentsOf: journalURL)).flatMap { try? JSONDecoder().decode(TransactionJournal.self, from: $0) }
        guard journal != nil || !backups.isEmpty else { return }
        if let journal, pathExistsIncludingSymlink(targetHostURL),
           hasManagedMarker(at: targetHostURL),
           pathExistsIncludingSymlink(stageOwnerURL(for: targetHostURL)) {
            do {
                try removeOwnedStageMarkerIfPresent(in: targetHostURL, transactionId: journal.transactionId)
            } catch {
                log.error("[MinisDev] refusing recovery with an unowned target transaction marker: \(error.localizedDescription)")
                return
            }
        }
        if journal?.phase == .removePending {
            var deletionCompleted = false
            if let trash = safeChild(journal?.trashName, prefix: ".MinisDev.remove-") {
                if pathExistsIncludingSymlink(targetHostURL), hasManagedMarker(at: targetHostURL) {
                    do { try fm.moveItem(at: targetHostURL, to: trash) }
                    catch {
                        log.error("[MinisDev] remove recovery could not stage managed target: \(error.localizedDescription)")
                        return
                    }
                }
                if pathExistsIncludingSymlink(trash) {
                    guard hasManagedMarker(at: trash) else {
                        log.error("[MinisDev] refusing to delete unowned remove-trash \(trash.lastPathComponent)")
                        return
                    }
                    guard RootfsManager.shared.removeFakefsPath(guestPath) else {
                        log.error("[MinisDev] remove recovery could not clear fakefs metadata; preserving managed trash")
                        return
                    }
                    do {
                        try fm.removeItem(at: trash) // deletion was explicitly confirmed by the user
                        deletionCompleted = true
                    } catch {
                        log.error("[MinisDev] remove recovery could not delete managed trash: \(error.localizedDescription)")
                        return
                    }
                } else if !pathExistsIncludingSymlink(targetHostURL) {
                    guard RootfsManager.shared.removeFakefsPath(guestPath) else {
                        log.error("[MinisDev] remove recovery could not clear fakefs metadata after prior trash deletion")
                        return
                    }
                    deletionCompleted = true
                }
            }
            if deletionCompleted && !pathExistsIncludingSymlink(targetHostURL) {
                try? writeJournal(nil)
            }
        } else if journal?.phase == .removeRollbackPending {
            if !pathExistsIncludingSymlink(targetHostURL),
               let trash = safeChild(journal?.trashName, prefix: ".MinisDev.remove-"),
               hasManagedMarker(at: trash) {
                do { try fm.moveItem(at: trash, to: targetHostURL) }
                catch {
                    log.error("[MinisDev] could not restore environment after interrupted remove: \(error.localizedDescription)")
                    return
                }
            }
            guard hasManagedMarker(at: targetHostURL) else {
                log.error("[MinisDev] refusing to alter unowned target during remove rollback recovery")
                return
            }
            do {
                try RootfsManager.shared.registerManagedSubtreeInMetaDB(hostRoot: targetHostURL)
                try? writeJournal(nil)
            } catch {
                log.error("[MinisDev] retry remove rollback metadata registration failed: \(error.localizedDescription)")
            }
        } else if journal?.phase == .rollbackTargetNeedsRegistration {
            let backup = safeChild(journal?.backupName, prefix: ".MinisDev.rollback-")
            if let backup, hasManagedMarker(at: backup) {
                if pathExistsIncludingSymlink(targetHostURL) {
                    guard hasManagedMarker(at: targetHostURL) else {
                        log.error("[MinisDev] refusing to replace unowned target during managed rollback recovery")
                        return
                    }
                    guard RootfsManager.shared.removeFakefsPath(guestPath) else {
                        log.error("[MinisDev] rollback could not clear incomplete target metadata; preserving both trees")
                        return
                    }
                    do { try fm.removeItem(at: targetHostURL) }
                    catch {
                        log.error("[MinisDev] could not remove incomplete managed target during rollback: \(error.localizedDescription)")
                        return
                    }
                }
                do { try fm.moveItem(at: backup, to: targetHostURL) }
                catch {
                    log.error("[MinisDev] could not restore managed backup during rollback: \(error.localizedDescription)")
                    return
                }
            } else if journal?.backupName != nil, !hasManagedMarker(at: targetHostURL) {
                log.error("[MinisDev] rollback backup is absent and target is not marked as managed; preserving journal")
                return
            }
            guard hasManagedMarker(at: targetHostURL) else {
                log.error("[MinisDev] rollback target/backup is missing or not owned; preserving journal")
                return
            }
            do {
                try RootfsManager.shared.registerManagedSubtreeInMetaDB(hostRoot: targetHostURL)
                if let journal {
                    try removeOwnedStage(named: journal.stageName, transactionId: journal.transactionId,
                                         allowEmptyUnmarked: true)
                }
                if let backup, hasManagedMarker(at: backup) { try fm.removeItem(at: backup) }
                try writeJournal(nil)
                log.warning("[MinisDev] restored managed target and metadata after interrupted rollback")
            } catch {
                log.error("[MinisDev] rollback target metadata registration still failed: \(error.localizedDescription)")
            }
        } else {
            let journalBackup = safeChild(journal?.backupName, prefix: ".MinisDev.rollback-")
            let backup = journalBackup.flatMap { pathExistsIncludingSymlink($0) ? $0 : nil }
                ?? (journal == nil ? backups.first.map { rootHostURL.appendingPathComponent($0) } : nil)

            if journal == nil, !pathExistsIncludingSymlink(targetHostURL),
               let backup, hasManagedMarker(at: backup) {
                do {
                    try fm.moveItem(at: backup, to: targetHostURL)
                    try RootfsManager.shared.registerManagedSubtreeInMetaDB(hostRoot: targetHostURL)
                    try? writeJournal(nil)
                    log.warning("[MinisDev] restored marker-owned rollback left after completed update")
                } catch {
                    log.error("[MinisDev] could not restore marker-owned rollback: \(error.localizedDescription)")
                    return
                }
            } else if stateIsManaged() {
                do {
                    // Rename can land before the metadata commit. Re-register is
                    // idempotent; only discard the old copy after it succeeds.
                    try RootfsManager.shared.registerManagedSubtreeInMetaDB(hostRoot: targetHostURL)
                    if let journal {
                        try removeOwnedStage(named: journal.stageName, transactionId: journal.transactionId,
                                             allowEmptyUnmarked: true)
                    }
                    if let backup, hasManagedMarker(at: backup) { try fm.removeItem(at: backup) }
                    try writeJournal(nil)
                } catch {
                    if let backup, hasManagedMarker(at: backup) {
                        do {
                            try writeJournal(TransactionJournal(phase: .rollbackTargetNeedsRegistration,
                                                                 stageName: nil, backupName: backup.lastPathComponent,
                                                                 trashName: nil, transactionId: journal?.transactionId ?? UUID().uuidString))
                            guard RootfsManager.shared.removeFakefsPath(guestPath) else {
                                throw InstallError.metadata(AppLocalized("Could not remove failed target metadata before rollback"))
                            }
                            try fm.removeItem(at: targetHostURL)
                            try fm.moveItem(at: backup, to: targetHostURL)
                            try RootfsManager.shared.registerManagedSubtreeInMetaDB(hostRoot: targetHostURL)
                            try writeJournal(nil)
                        } catch {
                            log.error("[MinisDev] recovery rollback will be retried: \(error.localizedDescription)")
                        }
                    }
                    log.error("[MinisDev] recovery metadata registration failed: \(error.localizedDescription)")
                }
            } else if !pathExistsIncludingSymlink(targetHostURL), let backup, hasManagedMarker(at: backup) {
                do {
                    // Persist the recovery intent before moving the old
                    // target. If metadata registration then fails, recovery
                    // must never mistake this marker-owned damaged target for
                    // a first-install partial and delete it.
                    try writeJournal(TransactionJournal(phase: .rollbackTargetNeedsRegistration,
                                                         stageName: journal?.stageName, backupName: backup.lastPathComponent,
                                                         trashName: nil, transactionId: journal?.transactionId ?? UUID().uuidString))
                    try fm.moveItem(at: backup, to: targetHostURL)
                    try RootfsManager.shared.registerManagedSubtreeInMetaDB(hostRoot: targetHostURL)
                    if let journal {
                        try removeOwnedStage(named: journal.stageName, transactionId: journal.transactionId,
                                             allowEmptyUnmarked: true)
                    }
                    try writeJournal(nil)
                    log.warning("[MinisDev] rolled back interrupted update")
                } catch {
                    log.error("[MinisDev] interrupted update rollback will be retried: \(error.localizedDescription)")
                }
            } else if journal?.phase == .targetMoved, hasManagedMarker(at: targetHostURL), let backup,
                      hasManagedMarker(at: backup) {
                // A new target was renamed into place but metadata registration
                // did not complete; prefer the verified rollback over the
                // half-visible replacement.
                do {
                    try writeJournal(TransactionJournal(phase: .rollbackTargetNeedsRegistration,
                                                         stageName: nil, backupName: backup.lastPathComponent,
                                                         trashName: nil, transactionId: journal?.transactionId ?? UUID().uuidString))
                } catch {
                    log.error("[MinisDev] could not persist rollback intent; preserving both targets: \(error.localizedDescription)")
                    return
                }
                do {
                    guard RootfsManager.shared.removeFakefsPath(guestPath) else {
                        throw InstallError.metadata(AppLocalized("Could not remove incomplete target metadata before rollback"))
                    }
                    try fm.removeItem(at: targetHostURL)
                }
                catch {
                    log.error("[MinisDev] could not remove incomplete new target during rollback: \(error.localizedDescription)")
                    return
                }
                do {
                    try fm.moveItem(at: backup, to: targetHostURL)
                    try RootfsManager.shared.registerManagedSubtreeInMetaDB(hostRoot: targetHostURL)
                    try writeJournal(nil)
                    log.warning("[MinisDev] rolled back target whose fakefs metadata was incomplete")
                } catch {
                    log.error("[MinisDev] rollback metadata registration will be retried: \(error.localizedDescription)")
                }
            } else if journal?.backupName != nil, backup == nil,
                      hasManagedMarker(at: targetHostURL) {
                // The journal says this was an update, but its backup path is
                // gone. Never treat the surviving marked directory as a first
                // install and delete it. Re-index the only surviving managed
                // tree so it remains visible; if any step fails, retain the
                // journal and retry on the next launch.
                do {
                    try RootfsManager.shared.registerManagedSubtreeInMetaDB(hostRoot: targetHostURL)
                    if let journal {
                        try removeOwnedStage(named: journal.stageName, transactionId: journal.transactionId,
                                             allowEmptyUnmarked: true)
                    }
                    try writeJournal(nil)
                    log.error("[MinisDev] expected rollback backup is missing; preserved and re-registered the only remaining managed target")
                } catch {
                    log.error("[MinisDev] surviving managed target recovery will be retried: \(error.localizedDescription)")
                }
            } else if journal?.phase == .targetMoved, journal?.backupName == nil,
                      hasManagedMarker(at: targetHostURL), backup == nil {
                // First install was renamed into place but never became
                // visible in fakefs; it is ours (marker written in stage), so
                // discard only that incomplete managed target and retry later.
                guard RootfsManager.shared.removeFakefsPath(guestPath) else {
                    log.error("[MinisDev] incomplete first install metadata cleanup will be retried")
                    return
                }
                do { try fm.removeItem(at: targetHostURL) }
                catch {
                    log.error("[MinisDev] incomplete first install cleanup will be retried: \(error.localizedDescription)")
                    return
                }
                try? writeJournal(nil)
                log.warning("[MinisDev] removed interrupted first deployment")
            } else if journal?.phase == .prepared || journal?.phase == .oldMoved {
                var recovered = true
                var didRestoreBackup = false
                if journal?.backupName == nil, backup == nil,
                   pathExistsIncludingSymlink(targetHostURL), hasManagedMarker(at: targetHostURL) {
                    // First install's stage may have been renamed into place
                    // just before the process died, while the journal still
                    // says .prepared. A healthy payload was handled by
                    // stateIsManaged() above; this is only the incomplete
                    // marked first-install target. Remove it transactionally
                    // instead of clearing the journal and leaving ghost rows.
                    guard RootfsManager.shared.removeFakefsPath(guestPath) else {
                        log.error("[MinisDev] incomplete prepared first-install metadata cleanup will be retried")
                        return
                    }
                    do { try fm.removeItem(at: targetHostURL) }
                    catch {
                        log.error("[MinisDev] incomplete prepared first-install target cleanup will be retried: \(error.localizedDescription)")
                        return
                    }
                    log.warning("[MinisDev] removed incomplete first-install target from prepared phase")
                }
                if let backup, hasManagedMarker(at: backup) {
                    if pathExistsIncludingSymlink(targetHostURL) {
                        if hasManagedMarker(at: targetHostURL) {
                            // The new staged directory was renamed into place
                            // before the phase update; it is owned by this exact
                            // installer marker but may have incomplete metadata.
                            do {
                                guard RootfsManager.shared.removeFakefsPath(guestPath) else {
                                    throw InstallError.metadata(AppLocalized("Could not remove incomplete target metadata before rollback"))
                                }
                                try fm.removeItem(at: targetHostURL)
                            }
                            catch {
                                recovered = false
                                log.error("[MinisDev] incomplete target cleanup will be retried: \(error.localizedDescription)")
                            }
                        } else {
                            // A racing/unowned directory appeared at the target.
                            // Preserve both it and our rollback, and leave the
                            // journal for manual repair rather than guessing.
                            recovered = false
                        }
                    }
                    if recovered && !pathExistsIncludingSymlink(targetHostURL) {
                        do {
                            try writeJournal(TransactionJournal(phase: .rollbackTargetNeedsRegistration,
                                                                 stageName: journal?.stageName, backupName: backup.lastPathComponent,
                                                                 trashName: nil, transactionId: journal?.transactionId ?? UUID().uuidString))
                            try fm.moveItem(at: backup, to: targetHostURL)
                            try RootfsManager.shared.registerManagedSubtreeInMetaDB(hostRoot: targetHostURL)
                            didRestoreBackup = true
                        } catch {
                            recovered = false
                            log.error("[MinisDev] could not restore prior managed environment: \(error.localizedDescription)")
                        }
                    }
                }
                if recovered, let journal, journal.stageName != nil {
                    do {
                        try removeOwnedStage(named: journal.stageName, transactionId: journal.transactionId,
                                             allowEmptyUnmarked: true)
                    }
                    catch {
                        recovered = false
                        log.error("[MinisDev] stage cleanup will be retried: \(error.localizedDescription)")
                    }
                }
                // `backup == nil` can mean the journal names an old backup
                // that has gone missing. Only a transaction that never had an
                // old target may clear that record as a first install.
                if recovered, journal?.backupName == nil || didRestoreBackup {
                    try? writeJournal(nil)
                }
            }
        }
        if journal == nil, stateIsManaged() {
            // A kill may occur after the transaction journal was cleared but
            // before its previous managed copy was deleted. Clean only a copy
            // carrying our marker; never purge arbitrary user folders merely
            // because their names share a reserved-looking prefix.
            for name in backups {
                let backup = rootHostURL.appendingPathComponent(name, isDirectory: true)
                if hasManagedMarker(at: backup) { try? fm.removeItem(at: backup) }
            }
        }
    }

    static func state() -> State {
        let fm = FileManager.default
        guard pathExistsIncludingSymlink(targetHostURL) else { return .absent }
        guard isRealDirectory(targetHostURL) else { return .unmanagedConflict }
        if let data = try? Data(contentsOf: targetHostURL.appendingPathComponent(genericMarkerName)),
           let marker = try? JSONDecoder().decode(GenericInstallMarker.self, from: data) {
            guard marker.schema == 1, marker.markerId == genericMarkerId,
                  isSHA256(marker.archiveSHA256),
                  isApprovedGenericSourceDigest(marker.archiveSHA256),
                   looksLikeBuildEnvironment(root: targetHostURL),
                   isRealDirectory(targetHostURL.appendingPathComponent("v1")),
                   isRealDirectory(targetHostURL.appendingPathComponent("v2")),
                   isRealDirectory(targetHostURL.appendingPathComponent("shared/theos")),
                   isRealDirectory(targetHostURL.appendingPathComponent("shared/theos/sdks/iPhoneOS16.4.sdk")),
                   isRegularFile(targetHostURL.appendingPathComponent("v1/build-project.sh")),
                   isRegularFile(targetHostURL.appendingPathComponent("v2/build-v2.py")),
                   isRegularFile(targetHostURL.appendingPathComponent("v2/build-tipa.py")) else {
                return .unmanagedConflict
            }
            return .installed(String(marker.archiveSHA256.prefix(12)))
        }
        guard hasApprovedMarker(at: targetHostURL),
              let data = try? Data(contentsOf: markerURL),
              let marker = try? JSONDecoder().decode(InstallMarker.self, from: data),
              marker.schema == 1,
              marker.markerId == markerId,
              isSHA256(marker.archiveSHA256),
              isSHA256(marker.toolchainSHA256) else {
            return .unmanagedConflict
        }
        let v1 = targetHostURL.appendingPathComponent("v1/build-project.sh")
        let v2 = targetHostURL.appendingPathComponent("v2/build-v2.py")
        let toolchain = targetHostURL.appendingPathComponent("v2/toolchain.tar.gz")
        guard isRealDirectory(targetHostURL.appendingPathComponent("v1")),
               isRealDirectory(targetHostURL.appendingPathComponent("v2")),
               isRealDirectory(targetHostURL.appendingPathComponent("shared/theos")),
               isRealDirectory(targetHostURL.appendingPathComponent("shared/theos/sdks/iPhoneOS16.4.sdk")),
               isRegularFile(v1), isRegularFile(v2), isRegularFile(toolchain) else {
            return .invalidManaged(AppLocalized("required files or directories are missing or replaced by symlinks"))
        }
        return .installed(String(marker.archiveSHA256.prefix(12)))
    }

    // MARK: - RootHide hidden Documents compatibility surface

    /// [T-roothide-documents-discovery] The only two filesystem locations in
    /// which RootHide places its hidden jbroot. A `.jbroot-` directory found
    /// anywhere else is never treated as a jailbreak root.
    static let rootHideJbrootParents = [
        "/var/containers/Bundle/Application",
        "/var/mobile/Containers/Shared/AppGroup"
    ]

    /// A RootHide hidden root directory is literally `.jbroot-<token>`.
    static let rootHideJbrootPrefix = ".jbroot-"

    /// Strict jbroot component: `.jbroot-` plus a non-empty `[A-Za-z0-9_-]`
    /// token. No other spelling counts as a hidden root.
    static func isRootHideJbrootComponent(_ name: String) -> Bool {
        guard name.hasPrefix(rootHideJbrootPrefix) else { return false }
        let token = name.dropFirst(rootHideJbrootPrefix.count)
        guard !token.isEmpty else { return false }
        return token.allSatisfy { character in
            character.isASCII
                && (character.isLetter || character.isNumber || character == "_" || character == "-")
        }
    }

    /// Strip the fakefs `/rootfs/private` mirror and the `/private` alias so
    /// every probe is compared in one canonical namespace. Nothing else is
    /// rewritten: a path is never adjusted to fit an accepted shape.
    static func normalizedRootHidePath(_ path: String) -> String {
        for prefix in ["/rootfs/private/", "/private/"] where path.hasPrefix(prefix) {
            return String(path.dropFirst(prefix.count - 1))
        }
        return path
    }

    /// The only accepted Documents shapes.
    static let rootHideDocumentsShapes = [
        #"^/var/mobile/Containers/Shared/AppGroup/\.jbroot-[A-Za-z0-9_-]+/var/mobile/Documents$"#,
        #"^/var/containers/Bundle/Application/\.jbroot-[A-Za-z0-9_-]+/var/mobile/Documents$"#
    ]

    /// Resolve the *active* `/var/mobile/Documents` path to a verified
    /// RootHide jbroot. RootHide releases use both AppGroup and
    /// Bundle/Application layouts; accept only those exact jbroot path shapes,
    /// never ordinary Documents or an arbitrary path containing `.jbroot-`.
    static func rootHideDocumentsPath(fromResolvedPath resolvedPath: String) -> String? {
        let path = normalizedRootHidePath(
            URL(fileURLWithPath: resolvedPath, isDirectory: true).standardizedFileURL.path)
        guard rootHideDocumentsShapes.contains(where: {
            path.range(of: $0, options: .regularExpression) != nil
        }) else { return nil }
        return path
    }

    /// Validate a jbroot directory path itself: exactly one of the fixed
    /// RootHide parents plus a strict `.jbroot-<token>` final component.
    static func rootHideJbrootPath(_ path: String) -> String? {
        let normalized = normalizedRootHidePath(
            URL(fileURLWithPath: path, isDirectory: true).standardizedFileURL.path)
        let parent = (normalized as NSString).deletingLastPathComponent
        let name = (normalized as NSString).lastPathComponent
        guard rootHideJbrootParents.contains(parent), isRootHideJbrootComponent(name) else { return nil }
        return normalized
    }

    /// One read-only probe, retained so a failure reason can name the exact
    /// step that rejected a candidate instead of one generic message.
    struct RootHideDocumentsProbe: Equatable {
        enum Status: String {
            case accepted = "accepted"
            case rootHideNotDetected = "rootHide-not-detected"
            case activeUnreadable = "active-documents-unreadable"
            case notAJbroot = "not-a-jbroot-path"
            case noDocuments = "jbroot-has-no-documents"
            case documentsIsSymlink = "documents-is-a-symlink"
            case identityMismatch = "documents-identity-mismatch"
            case competing = "competing-candidates"
            /// A second path spelling that resolved to the SAME directory as
            /// an already-accepted candidate (same `st_dev`/`st_ino`). RootHide
            /// exposes one tree through both the Bundle and the App Group
            /// layout, so this is the normal case, not a conflict.
            case duplicateAlias = "duplicate-alias"
            case none = "no-candidate"
        }
        let source: String
        let path: String
        let resolved: String
        let status: Status
        /// Short `dev:ino` of the Documents directory actually reached, or
        /// empty when none could be stat()ed. Two probes with the SAME value
        /// are the same directory under different names.
        var identity: String = ""
    }

    /// `st_dev` + `st_ino` of a directory, used to prove that two path
    /// spellings are the *same* directory. This is the one signal that survives
    /// RootHide's user-space path redirection: `resolvingSymlinksInPath` can
    /// keep answering the literal `/var/mobile/Documents` while `stat` is
    /// already being redirected into the hidden root.
    private struct RootHideDirectoryIdentity: Equatable {
        let device: dev_t
        let inode: ino_t
    }

    private static func rootHideDirectoryIdentity(_ path: String,
                                                  follow: Bool) -> RootHideDirectoryIdentity? {
        var info = stat()
        let result = follow ? stat(path, &info) : lstat(path, &info)
        guard result == 0, (info.st_mode & mode_t(S_IFMT)) == mode_t(S_IFDIR) else { return nil }
        return RootHideDirectoryIdentity(device: info.st_dev, inode: info.st_ino)
    }

    /// Short, non-sensitive identity token for diagnostics. `st_dev`+`st_ino`
    /// are inode numbers, not content: two equal tokens prove "same directory",
    /// which is the whole point of printing them.
    ///
    /// `private` because its parameter type is private: an internal function
    /// cannot expose a private type (Swift rejects it as "method cannot be
    /// declared internal because its parameter uses a private type").
    private static func identitySummary(_ identity: RootHideDirectoryIdentity) -> String {
        String(format: "%llx:%llx", UInt64(truncatingIfNeeded: identity.device),
               UInt64(truncatingIfNeeded: identity.inode))
    }

    /// Fail-closed result of the RootHide Documents discovery.
    struct RootHideDocumentsResolution {
        let documentsPath: String?
        let jbrootPath: String?
        let source: String?
        let probes: [RootHideDocumentsProbe]

        var isResolved: Bool { documentsPath != nil }

        /// One probe as `source path→resolved [status] #dev:ino`.
        static func describe(_ probe: RootHideDocumentsProbe, includeIdentity: Bool) -> String {
            let display = probe.resolved.isEmpty || probe.resolved == probe.path
                ? probe.path
                : probe.path + "→" + probe.resolved
            let id = includeIdentity && !probe.identity.isEmpty ? " #\(probe.identity)" : ""
            return "\(probe.source) \(display) [\(probe.status.rawValue)]\(id)"
        }

        /// Bounded (≤240 characters) and content-free reason for the UI: which
        /// source was read, which path it produced, and which step failed.
        ///
        /// [T-roothide-documents-alias] A `competing-candidates` verdict is
        /// useless without its counterpart, so when candidates conflict the
        /// budget goes to those probes FIRST and each carries its identity.
        /// Every candidate is in the log at full length (paths only).
        var failureReason: String {
            guard !isResolved else { return "" }
            let competing = probes.filter { $0.status == .competing || $0.status == .duplicateAlias }
            let ordered = competing + probes.filter { $0.status != .competing && $0.status != .duplicateAlias }
            var parts: [String] = []
            for probe in ordered.prefix(4) {
                parts.append(Self.describe(probe, includeIdentity: true))
            }
            let joined = parts.isEmpty
                ? RootHideDocumentsProbe.Status.none.rawValue
                : parts.joined(separator: "; ")
            return joined.count <= 240 ? joined : String(joined.prefix(239)) + "…"
        }

        /// Full, unbounded probe list for the log. Paths and inode numbers
        /// only — never file contents, titles or user text.
        var diagnosticLogLine: String {
            probes.map { Self.describe($0, includeIdentity: true) }.joined(separator: " | ")
        }
    }

    /// Read-only, fail-closed discovery of the active RootHide hidden
    /// Documents directory.
    ///
    /// 1. `/var/mobile/Documents` realpath — authoritative when RootHide
    ///    exposes its hidden root as a symlink.
    /// 2. Strict `.jbroot-<token>` candidates that actually contain a real
    ///    `var/mobile/Documents`: siblings under the fixed RootHide parents, a
    ///    jbroot the app bundle itself sits inside, and any
    ///    `JBROOT`/`ROOTHIDE_JBROOT`/`jbroot` environment value. RootHide
    ///    redirects path *lookups* in user space, so on device
    ///    `/var/mobile/Documents` can stay a plain unrelated directory while
    ///    the app's real Documents is `<jbroot>/var/mobile/Documents`; the
    ///    realpath check alone cannot see the hidden root there.
    /// 3. Exactly one verified candidate wins. No candidate, or competing
    ///    jbroots, fail closed — a guessed directory must never become the
    ///    `.deb` delivery destination.
    static func rootHideDocumentsResolution() -> RootHideDocumentsResolution {
        var probes: [RootHideDocumentsProbe] = []
        func record(_ source: String, _ path: String, _ resolved: String,
                    _ status: RootHideDocumentsProbe.Status) {
            probes.append(RootHideDocumentsProbe(source: source, path: path,
                                                 resolved: resolved, status: status))
        }

        guard DeviceEnvironmentInfo.shared.kinds.contains(.roothide) else {
            record("device", "/var/mobile/Documents", "", .rootHideNotDetected)
            return RootHideDocumentsResolution(documentsPath: nil, jbrootPath: nil,
                                               source: nil, probes: probes)
        }

        // 1. The RootHide-aware path when it is a real symlink into the jbroot.
        let active = URL(fileURLWithPath: "/var/mobile/Documents", isDirectory: true)
        let resolved = active.resolvingSymlinksInPath().standardizedFileURL
        if let path = rootHideDocumentsPath(fromResolvedPath: resolved.path),
           isRealDirectory(URL(fileURLWithPath: path, isDirectory: true)) {
            record("active-documents", "/var/mobile/Documents", resolved.path, .accepted)
            return RootHideDocumentsResolution(
                documentsPath: path,
                jbrootPath: String(path.dropLast("/var/mobile/Documents".count)),
                source: "active-documents",
                probes: probes)
        }
        // `resolvingSymlinksInPath` only follows real symlinks. When RootHide
        // redirects the lookup instead, the literal path stays unknown here,
        // but the *identity* of whatever the lookup actually returned is still
        // observable and decides step 3.
        let activeIdentity = rootHideDirectoryIdentity("/var/mobile/Documents", follow: true)
        record("active-documents", "/var/mobile/Documents", resolved.path,
               activeIdentity == nil ? .activeUnreadable : .notAJbroot)

        // 2a. Siblings under the fixed RootHide parents only. `/private` is the
        // same tree as `/var`; both spellings are probed and deduplicated below.
        var candidates: [(jbroot: String, source: String)] = []
        for parent in rootHideJbrootParents {
            for alias in [parent, "/private" + parent] {
                let names = (try? FileManager.default.contentsOfDirectory(atPath: alias)) ?? []
                for name in names.sorted() where isRootHideJbrootComponent(name) {
                    candidates.append((alias + "/" + name, "jbroot-sibling"))
                }
            }
        }

        // 2b. A jailbreak-enabled app can itself be installed inside the jbroot.
        var ancestor = normalizedRootHidePath(Bundle.main.bundleURL.standardizedFileURL.path)
        while ancestor.count > 1 {
            if isRootHideJbrootComponent((ancestor as NSString).lastPathComponent) {
                candidates.append((ancestor, "bundle-ancestor"))
                break
            }
            ancestor = (ancestor as NSString).deletingLastPathComponent
        }

        // 2c. RootHide exports the hidden root to helper processes. The value
        // still has to pass the same jbroot shape test.
        for key in ["JBROOT", "ROOTHIDE_JBROOT", "jbroot"] {
            guard let value = ProcessInfo.processInfo.environment[key], !value.isEmpty else { continue }
            let normalized = normalizedRootHidePath(
                URL(fileURLWithPath: value, isDirectory: true).standardizedFileURL.path)
            guard rootHideJbrootPath(normalized) != nil else {
                record("jbroot-environment", key, normalized, .notAJbroot)
                continue
            }
            candidates.append((normalized, "jbroot-environment"))
        }

        // 3. Verify each candidate: a real, non-symlinked
        // `<jbroot>/var/mobile/Documents`, one distinct Documents DIRECTORY.
        //
        // [T-roothide-documents-alias] Dedup is by real identity (`st_dev` +
        // `st_ino`), never by path spelling. RootHide exposes ONE hidden tree
        // through both layouts — `/var/containers/Bundle/Application/.jbroot-…`
        // and `/var/mobile/Containers/Shared/AppGroup/.jbroot-…` — and device
        // logs showed exactly that: two candidates, same tree, path-only dedup
        // reported `competing-candidates`, every RootFS operation was refused,
        // and the refusal repeated on every refresh. Two spellings of one
        // directory are now one candidate; only two genuinely DIFFERENT
        // directories are ambiguous.
        var verified: [(documents: String, jbroot: String, source: String,
                        identity: RootHideDirectoryIdentity)] = []
        // Identity is only meaningful when the lookup really was redirected:
        // a reachable plain `/var/mobile/Documents` is a *different* directory
        // from the hidden one, which is exactly the rooted case, so it must not
        // veto the single strict candidate unless that candidate claims to be
        // the same directory while having another inode.
        var activeIsRedirected = false
        if let activeIdentity,
           let literal = rootHideDirectoryIdentity("/var/mobile/Documents", follow: false),
           literal != activeIdentity {
            activeIsRedirected = true
        }
        var seenJbroot = Set<String>()
        // Real-path dedup: the first spelling of a directory keeps the slot.
        for candidate in candidates {
            guard let jbroot = rootHideJbrootPath(candidate.jbroot),
                  seenJbroot.insert(jbroot).inserted else { continue }
            let documents = jbroot + "/var/mobile/Documents"
            let documentsURL = URL(fileURLWithPath: documents, isDirectory: true)
            if isSymlink(documentsURL) {
                record(candidate.source, jbroot, "symlinked documents", .documentsIsSymlink)
                continue
            }
            guard isRealDirectory(documentsURL) else {
                record(candidate.source, jbroot, "", .noDocuments)
                continue
            }
            // The identity of what we actually reached. `follow: false` keeps a
            // symlinked Documents (already rejected above) from borrowing its
            // target's identity.
            guard let identity = rootHideDirectoryIdentity(documents, follow: false) else {
                record(candidate.source, jbroot, documents, .noDocuments)
                continue
            }
            // When RootHide redirects the active lookup, the candidate must be
            // the directory that lookup actually resolves to. Otherwise the
            // hidden root seen by this scan is not the one the jailbreak uses,
            // and picking it would deliver the .deb to the wrong tree.
            if activeIsRedirected, let activeIdentity {
                guard identity == activeIdentity else {
                    record(candidate.source, jbroot, documents, .identityMismatch)
                    continue
                }
            }
            // [T-roothide-documents-alias] Same directory under another
            // spelling: record it as an alias of the accepted candidate and do
            // NOT let it vote twice.
            if let existing = verified.first(where: { $0.identity == identity }) {
                var probe = RootHideDocumentsProbe(source: candidate.source,
                                                   path: existing.jbroot,
                                                   resolved: documents,
                                                   status: .duplicateAlias)
                probe.identity = identitySummary(identity)
                probes.append(probe)
                continue
            }
            verified.append((documents, jbroot, candidate.source, identity))
        }

        // [T-roothide-documents-alias] Ambiguity is resolved by evidence, not by
        // luck: when two DIFFERENT directories survive, prefer the one that
        // actually holds a MinisDev payload (what every caller of this
        // resolution is about). Exactly one such candidate wins; none, or more
        // than one, stays a refusal.
        if verified.count > 1 {
            let withPayload = verified.filter { candidate in
                let target = URL(fileURLWithPath: candidate.documents, isDirectory: true)
                    .appendingPathComponent("MinisDev", isDirectory: true)
                return isRealDirectory(target) || pathExistsIncludingSymlink(target)
            }
            if withPayload.count == 1 {
                let chosen = withPayload[0]
                let rejected = verified.filter { $0.identity != chosen.identity }
                for other in rejected {
                    var probe = RootHideDocumentsProbe(source: other.source,
                                                       path: other.jbroot,
                                                       resolved: other.documents,
                                                       status: .competing)
                    probe.identity = identitySummary(other.identity)
                    probes.append(probe)
                }
                verified = withPayload
                log.info("[MinisDev] picked the only candidate holding MinisDev out of \(withPayload.count + rejected.count) verified jbroots")
            }
        }

        if verified.count == 1, let only = verified.first {
            var probe = RootHideDocumentsProbe(source: only.source, path: only.jbroot,
                                               resolved: only.documents, status: .accepted)
            probe.identity = identitySummary(only.identity)
            probes.append(probe)
            return RootHideDocumentsResolution(documentsPath: only.documents,
                                               jbrootPath: only.jbroot,
                                               source: only.source,
                                               probes: probes)
        }
        if verified.count > 1 {
            // Genuinely ambiguous: record EVERY candidate with its identity so
            // the diagnostic can name both sides of the conflict. The old code
            // truncated to two and the report could not show what it collided
            // with.
            for extra in verified {
                var probe = RootHideDocumentsProbe(source: extra.source,
                                                   path: extra.jbroot,
                                                   resolved: extra.documents,
                                                   status: .competing)
                probe.identity = identitySummary(extra.identity)
                probes.append(probe)
            }
            log.error("RootHide Documents ambiguous: \(verified.map { "\($0.documents)#\(identitySummary($0.identity))" }.joined(separator: " | "))")
            return RootHideDocumentsResolution(documentsPath: nil, jbrootPath: nil,
                                               source: nil, probes: probes)
        }
        record("jbroot-scan", rootHideJbrootParents.joined(separator: ","), "", .none)
        return RootHideDocumentsResolution(documentsPath: nil, jbrootPath: nil,
                                           source: nil, probes: probes)
    }

    /// Resolve the active app-visible path, following `/var/mobile/Documents`
    /// if it is a symlink, then validate the real path shape and final directory.
    private static func activeRootHideDocuments() -> URL? {
        guard let path = rootHideDocumentsResolution().documentsPath else { return nil }
        return URL(fileURLWithPath: path, isDirectory: true)
    }

    /// Read-only, bounded diagnostics for the UI: which sources were probed and
    /// which step rejected them. Empty when the Documents path resolves.
    static func rootHideDocumentsDiagnostic() -> String {
        rootHideDocumentsResolution().failureReason
    }

    // MARK: - Bounded persistent caching of the discovery scan
    //
    // [T-roothide-documents-scan-cache] Device logs showed the identical
    // `RootHide Documents unresolved: …` line repeating on every UI refresh
    // inside one minute (23:01–23:19). The scan walks both RootHide parents,
    // every `.jbroot-` sibling, checks payload layout and — for a marked or
    // legacy hidden copy — SHA-256 hashes the 115 MB toolchain. Caching that
    // only in process memory still repeated it on every cold launch, and two
    // page appearances could enter the producer together and both scan.
    //
    // The verified state + removal plan (plus, since R19.5, the canonical
    // RootFS deployment fields) now live in a small, versioned on-disk envelope
    // together with a cheap fingerprint of everything that can change the
    // answer (app version/build, RootFS identity/files, markers/payload
    // metadata, RootHide parents and active Documents). A matching fingerprint
    // reuses the verification; any mismatch, corrupt/oversized document, old
    // schema or app upgrade falls back to a real scan. Explicit deploy/remove/
    // reset/restore also advance the generation and delete the document so an
    // in-flight stale scan can neither publish nor overwrite the new answer.
    //
    // The destructive path deliberately does NOT read this cache — it
    // re-derives from scratch (`rootHideDocumentsResolution()`).
    private struct StoredRootHideScan: Codable, Equatable {
        let kind: String
        let targetPath: String?
        let digest: String?
        let detail: String?
        let documentsPath: String?
        let planKind: String?
        let planDirectoryPath: String?
        let planDocumentsPath: String?
        let planDetail: String?
        // R19.5: the same verified snapshot also carries the canonical
        // `/root/MinisDev` deployment, so first paint can show the last
        // verified "Deployed · <digest>" before the background revalidation.
        // Optional so the R19.4 envelope (schema v1, no canonical keys) stays
        // readable; missing fields fall back to a cheap live `state()` read.
        let canonicalKind: String?
        let canonicalDigest: String?
        let canonicalDetail: String?
    }

    private struct CachedRootHideScan {
        let generation: UInt64
        let envelope: MinisDevScanCachePolicy.Envelope<StoredRootHideScan>
        let documentsPath: String?
        let state: RootHideDocumentsState
        let plan: RootHideRemovalPlan?
        let canonicalState: State
    }

    /// Last verified MinisDev deployment for an instant first paint: canonical
    /// `/root/MinisDev` state (with its digest), the RootHide Documents copy and
    /// its removal plan. Delivered by `cachedMinisDevSnapshot()` from memory or
    /// the small persisted envelope; never fabricated on a cache miss.
    struct CachedMinisDevSnapshot {
        let canonicalState: State
        let rootHideState: RootHideDocumentsState
        let rootHideRemovalPlan: RootHideRemovalPlan?
    }

    private static let scanCacheLock = NSLock()
    private static var scanCacheFlight = MinisDevScanCachePolicy.Flight()
    private static var cachedScan: CachedRootHideScan?
    /// Serial producer: concurrent page/foreground triggers wait for the one
    /// real scan and then reuse its cached answer instead of scanning again.
    private static let scanCacheQueue = DispatchQueue(label: "com.openminis.minisdev.scan-cache",
                                                       qos: .utility)
    private static let scanCacheByteLimit = 64 * 1024

    private static var cacheAppVersion: String {
        let info = Bundle.main.infoDictionary
        return MinisDevScanCachePolicy.appVersion(short: info?["CFBundleShortVersionString"] as? String,
                                                  build: info?["CFBundleVersion"] as? String)
    }

    /// The v1 filename predates the R19.5 canonical fields. The schema stays 1
    /// and those fields are optional, so an R19.4 document remains readable
    /// (missing canonical fields are filled by a cheap live `state()` read).
    private static var scanCacheURL: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("MinisDevCache", isDirectory: true)
            .appendingPathComponent("RootHideScan-v\(MinisDevScanCachePolicy.schema).json",
                                    isDirectory: false)
    }

    private static func storedRootHideScan(state: RootHideDocumentsState,
                                           plan: RootHideRemovalPlan?,
                                           canonical: State) -> StoredRootHideScan? {
        func targetDocuments(_ target: URL) -> String? {
            let documents = target.deletingLastPathComponent().standardizedFileURL
            guard rootHideDocumentsPath(fromResolvedPath: documents.path) == documents.path,
                  target.standardizedFileURL == documents.appendingPathComponent("MinisDev", isDirectory: true).standardizedFileURL else {
                return nil
            }
            return documents.path
        }
        let canonicalKind: String
        let canonicalDigest: String?
        let canonicalDetail: String?
        switch canonical {
        case .absent:
            canonicalKind = "absent"; canonicalDigest = nil; canonicalDetail = nil
        case .installed(let digest):
            canonicalKind = "installed"; canonicalDigest = digest; canonicalDetail = nil
        case .unmanagedConflict:
            canonicalKind = "unmanagedConflict"; canonicalDigest = nil; canonicalDetail = nil
        case .invalidManaged(let detail):
            canonicalKind = "invalidManaged"; canonicalDigest = nil; canonicalDetail = detail
        }
        switch state {
        case .absent(let target):
            guard plan == nil, let documentsPath = targetDocuments(target) else { return nil }
            return StoredRootHideScan(kind: "absent", targetPath: target.path, digest: nil, detail: nil,
                                      documentsPath: documentsPath, planKind: nil, planDirectoryPath: nil,
                                      planDocumentsPath: nil, planDetail: nil,
                                      canonicalKind: canonicalKind, canonicalDigest: canonicalDigest,
                                      canonicalDetail: canonicalDetail)
        case .installed(let target, let digest):
            guard let plan, plan.kind == .managed,
                  let documentsPath = targetDocuments(target),
                  plan.documentsPath == documentsPath,
                  plan.directory.standardizedFileURL == target.standardizedFileURL else { return nil }
            return StoredRootHideScan(kind: "installed", targetPath: target.path, digest: digest, detail: nil,
                                      documentsPath: documentsPath, planKind: plan.kind.rawValue,
                                      planDirectoryPath: plan.directory.path,
                                      planDocumentsPath: plan.documentsPath, planDetail: plan.detail,
                                      canonicalKind: canonicalKind, canonicalDigest: canonicalDigest,
                                      canonicalDetail: canonicalDetail)
        case .legacy(let target):
            guard let plan, plan.kind == .legacy,
                  let documentsPath = targetDocuments(target),
                  plan.documentsPath == documentsPath,
                  plan.directory.standardizedFileURL == target.standardizedFileURL else { return nil }
            return StoredRootHideScan(kind: "legacy", targetPath: target.path, digest: nil, detail: nil,
                                      documentsPath: documentsPath, planKind: plan.kind.rawValue,
                                      planDirectoryPath: plan.directory.path,
                                      planDocumentsPath: plan.documentsPath, planDetail: plan.detail,
                                      canonicalKind: canonicalKind, canonicalDigest: canonicalDigest,
                                      canonicalDetail: canonicalDetail)
        case .conflict(let target, let reason):
            guard let target, let plan, plan.kind == .unmanagedConflict,
                  let documentsPath = targetDocuments(target),
                  plan.documentsPath == documentsPath,
                  plan.directory.standardizedFileURL == target.standardizedFileURL else { return nil }
            return StoredRootHideScan(kind: "conflict", targetPath: target.path, digest: nil, detail: reason,
                                      documentsPath: documentsPath, planKind: plan.kind.rawValue,
                                      planDirectoryPath: plan.directory.path,
                                      planDocumentsPath: plan.documentsPath, planDetail: plan.detail,
                                      canonicalKind: canonicalKind, canonicalDigest: canonicalDigest,
                                      canonicalDetail: canonicalDetail)
        case .unavailable:
            // A transient discovery failure is never persisted as a fact.
            return nil
        }
    }

    /// Decode the canonical RootFS half of a persisted snapshot. Unknown kinds
    /// or mismatched payload fields reject the whole snapshot (cache miss).
    private static func restoredCanonicalState(_ stored: StoredRootHideScan) -> State? {
        guard let kind = stored.canonicalKind else { return nil }
        switch kind {
        case "absent":
            guard stored.canonicalDigest == nil, stored.canonicalDetail == nil else { return nil }
            return .absent
        case "installed":
            guard let digest = stored.canonicalDigest, !digest.isEmpty,
                  stored.canonicalDetail == nil else { return nil }
            return .installed(digest)
        case "unmanagedConflict":
            guard stored.canonicalDigest == nil, stored.canonicalDetail == nil else { return nil }
            return .unmanagedConflict
        case "invalidManaged":
            guard let detail = stored.canonicalDetail, !detail.isEmpty,
                  stored.canonicalDigest == nil else { return nil }
            return .invalidManaged(detail)
        default:
            return nil
        }
    }

    private static func restoreStoredRootHideScan(_ stored: StoredRootHideScan) -> (state: RootHideDocumentsState,
                                                                                   plan: RootHideRemovalPlan?,
                                                                                   documentsPath: String,
                                                                                   canonicalState: State?)? {
        guard let targetPath = stored.targetPath, !targetPath.isEmpty,
              let documentsPath = stored.documentsPath, !documentsPath.isEmpty else { return nil }
        // A legacy envelope has no canonical keys at all (nil kind → allowed,
        // caller fills the live state); a present-but-invalid canonical record
        // rejects the snapshot.
        let canonicalState = restoredCanonicalState(stored)
        guard stored.canonicalKind == nil || canonicalState != nil else { return nil }
        let target = URL(fileURLWithPath: targetPath, isDirectory: true).standardizedFileURL
        let documents = URL(fileURLWithPath: documentsPath, isDirectory: true).standardizedFileURL
        guard rootHideDocumentsPath(fromResolvedPath: documents.path) == documents.path,
              target == documents.appendingPathComponent("MinisDev", isDirectory: true).standardizedFileURL else {
            return nil
        }
        func restoredPlan(_ kind: RootHideRemovalPlan.Kind, detail: String?) -> RootHideRemovalPlan? {
            guard stored.planKind == kind.rawValue,
                  let planDirectoryPath = stored.planDirectoryPath,
                  let planDocumentsPath = stored.planDocumentsPath,
                  URL(fileURLWithPath: planDirectoryPath, isDirectory: true).standardizedFileURL == target,
                  URL(fileURLWithPath: planDocumentsPath, isDirectory: true).standardizedFileURL == documents else {
                return nil
            }
            let planDetail = detail ?? ""
            if kind == .unmanagedConflict && planDetail.isEmpty { return nil }
            return RootHideRemovalPlan(kind: kind, directory: target,
                                       documentsPath: documents.path, detail: planDetail)
        }
        switch stored.kind {
        case "absent":
            guard stored.planKind == nil, stored.planDirectoryPath == nil,
                  stored.planDocumentsPath == nil, stored.digest == nil, stored.detail == nil else { return nil }
            return (.absent(path: target), nil, documents.path, canonicalState)
        case "installed":
            guard let digest = stored.digest, !digest.isEmpty, let plan = restoredPlan(.managed, detail: stored.planDetail) else {
                return nil
            }
            return (.installed(path: target, digest: digest), plan, documents.path, canonicalState)
        case "legacy":
            guard let plan = restoredPlan(.legacy, detail: stored.planDetail) else { return nil }
            return (.legacy(path: target), plan, documents.path, canonicalState)
        case "conflict":
            guard let reason = stored.detail, !reason.isEmpty,
                  let plan = restoredPlan(.unmanagedConflict, detail: stored.planDetail) else { return nil }
            return (.conflict(path: target, reason: reason), plan, documents.path, canonicalState)
        default:
            return nil
        }
    }

    private static func cachedDocumentsPath(for state: RootHideDocumentsState) -> String? {
        switch state {
        case .absent(let path), .installed(let path, _), .legacy(let path):
            return path.deletingLastPathComponent().standardizedFileURL.path
        case .conflict(let path, _):
            return path?.deletingLastPathComponent().standardizedFileURL.path
        case .unavailable:
            return nil
        }
    }

    private static func loadStoredRootHideEnvelope() -> MinisDevScanCachePolicy.Envelope<StoredRootHideScan>? {
        let url = scanCacheURL
        let fm = FileManager.default
        guard let attributes = try? fm.attributesOfItem(atPath: url.path),
              let size = (attributes[.size] as? NSNumber)?.int64Value,
              size > 0, size <= Int64(scanCacheByteLimit),
              let data = try? Data(contentsOf: url) else { return nil }
        let envelope: MinisDevScanCachePolicy.Envelope<StoredRootHideScan>? =
            MinisDevScanCachePolicy.decode(data, expectedAppVersion: cacheAppVersion)
        return envelope
    }

    private static func persistRootHideCacheLocked(_ data: Data) {
        let url = scanCacheURL
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                                    withIntermediateDirectories: true)
            try data.write(to: url, options: .atomic)
        } catch {
            log.error("[MinisDev] could not persist RootHide scan cache: \(error.localizedDescription)")
        }
    }

    private static func cacheFileStamp(_ url: URL) -> String {
        var info = stat()
        guard lstat(url.path, &info) == 0 else { return "missing" }
        let type = info.st_mode & mode_t(S_IFMT)
        return "\(type)|\(info.st_dev)|\(info.st_ino)|\(info.st_size)|\(info.st_mtimespec.tv_sec).\(info.st_mtimespec.tv_nsec)|\(info.st_ctimespec.tv_sec).\(info.st_ctimespec.tv_nsec)"
    }

    /// Cheap metadata-only fingerprint: no directory enumeration and no file
    /// content reads. SHA-256 compacts the component list for the cache file.
    private static func rootHideCacheFingerprint(documentsPath: String?) -> String {
        var parts: [String] = []
        parts.reserveCapacity(48)
        parts.append("schema=\(MinisDevScanCachePolicy.schema)")
        parts.append("app=\(cacheAppVersion)")
        let rootfs = RootfsManager.shared.rootfsPath
        let data = RootfsManager.shared.dataPath
        parts.append("rootfs.path=\(rootfs.standardizedFileURL.path)")
        parts.append("rootfs.stamp=\(cacheFileStamp(rootfs))")
        parts.append("data.stamp=\(cacheFileStamp(data))")
        parts.append("arch.stamp=\(cacheFileStamp(rootfs.appendingPathComponent(".arch")))")
        parts.append("canonical.target=\(cacheFileStamp(targetHostURL))")
        parts.append("canonical.marker=\(cacheFileStamp(markerURL))")
        parts.append("canonical.generic=\(cacheFileStamp(targetHostURL.appendingPathComponent(genericMarkerName)))")
        for relative in ["v1", "v2", "v2/toolchain.tar.gz", "v1/build-project.sh",
                         "v2/build-v2.py", "shared/theos/sdks/iPhoneOS16.4.sdk"] {
            parts.append("canonical.\(relative)=\(cacheFileStamp(targetHostURL.appendingPathComponent(relative)))")
        }
        let environment = ProcessInfo.processInfo.environment
        parts.append("roothide=\(DeviceEnvironmentInfo.shared.kinds.contains(.roothide) ? "1" : "0")")
        parts.append("bundle=\(Bundle.main.bundleURL.standardizedFileURL.path)")
        parts.append("bundle.stamp=\(cacheFileStamp(Bundle.main.bundleURL))")
        if let executable = Bundle.main.executableURL {
            parts.append("executable.stamp=\(cacheFileStamp(executable))")
        }
        for key in ["JBROOT", "ROOTHIDE_JBROOT", "jbroot"] {
            parts.append("env.\(key)=\(environment[key] ?? "<unset>")")
        }
        let activeDocuments = URL(fileURLWithPath: "/var/mobile/Documents", isDirectory: true)
        parts.append("active.lstat=\(cacheFileStamp(activeDocuments))")
        parts.append("active.resolved=\(activeDocuments.resolvingSymlinksInPath().standardizedFileURL.path)")
        var activeInfo = stat()
        if stat(activeDocuments.path, &activeInfo) == 0 {
            parts.append("active.identity=\(activeInfo.st_dev):\(activeInfo.st_ino)")
        } else {
            parts.append("active.identity=missing")
        }
        for parent in rootHideJbrootParents {
            for alias in [parent, "/private" + parent] {
                parts.append("parent.\(alias)=\(cacheFileStamp(URL(fileURLWithPath: alias, isDirectory: true)))")
            }
        }
        if let documentsPath, !documentsPath.isEmpty {
            let documents = URL(fileURLWithPath: documentsPath, isDirectory: true)
            let hiddenTarget = documents.appendingPathComponent("MinisDev", isDirectory: true)
            parts.append("hidden.docs=\(cacheFileStamp(documents))")
            parts.append("hidden.target=\(cacheFileStamp(hiddenTarget))")
            for relative in [markerName, genericMarkerName, "v1", "v2", "shared", "shared/theos",
                             "shared/theos/makefiles", "shared/theos/sdks/iPhoneOS16.4.sdk",
                             "v1/build-project.sh", "v2/build-v2.py", "v2/toolchain.tar.gz",
                             "v2/build-tipa.py", "shared/theos/makefiles/common.mk",
                             "theos", "build-project.sh"] {
                parts.append("hidden.\(relative)=\(cacheFileStamp(hiddenTarget.appendingPathComponent(relative)))")
            }
        }
        let joined = parts.joined(separator: "\n")
        return SHA256.hash(data: Data(joined.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    /// Cached `state` + removal plan, verified against the cheap fingerprint.
    /// A real scan runs only on a genuine miss; concurrent producers queue
    /// behind the one scanner and then hit the verified result.
    static func cachedRootHideStateAndPlan() -> (state: RootHideDocumentsState,
                                                 plan: RootHideRemovalPlan?) {
        return scanCacheQueue.sync {
            cachedRootHideStateAndPlanOnProducerQueue()
        }
    }

    private static func cachedRootHideStateAndPlanOnProducerQueue() -> (state: RootHideDocumentsState,
                                                                        plan: RootHideRemovalPlan?) {
        while true {
            let appVersion = cacheAppVersion

            // 1. Process-memory hit, revalidated with metadata only.
            scanCacheLock.lock()
            let memoryCandidate = cachedScan
            if let candidate = memoryCandidate,
               candidate.generation == scanCacheFlight.generation {
                scanCacheLock.unlock()
                let fingerprint = rootHideCacheFingerprint(documentsPath: candidate.documentsPath)
                let verdict = MinisDevScanCachePolicy.verdict(cached: candidate.envelope,
                                                              currentFingerprint: fingerprint,
                                                              expectedAppVersion: appVersion)
                scanCacheLock.lock()
                let sameCandidate = scanCacheFlight.generation == candidate.generation
                    && cachedScan?.generation == candidate.generation
                    && cachedScan?.envelope.fingerprint == candidate.envelope.fingerprint
                if sameCandidate, verdict == .reusable {
                    let answer = (state: candidate.state, plan: candidate.plan)
                    scanCacheLock.unlock()
                    return answer
                }
                if sameCandidate { cachedScan = nil }
                scanCacheLock.unlock()
                if !sameCandidate { continue }
            } else {
                scanCacheLock.unlock()
            }

            // 2. One producer at a time. Invalidation detaches its ticket so
            //    an older scan cannot publish over the explicit refresh.
            scanCacheLock.lock()
            guard let ticket = scanCacheFlight.begin() else {
                scanCacheLock.unlock()
                continue
            }
            scanCacheLock.unlock()

            // 3. Persistent verification from an earlier launch, still valid
            //    only when app version and the complete fingerprint match.
            if let envelope = loadStoredRootHideEnvelope(),
               let restored = restoreStoredRootHideScan(envelope.value) {
                let fingerprint = rootHideCacheFingerprint(documentsPath: restored.documentsPath)
                if MinisDevScanCachePolicy.verdict(cached: envelope,
                                                   currentFingerprint: fingerprint,
                                                   expectedAppVersion: appVersion) == .reusable {
                    scanCacheLock.lock()
                    let accepted = scanCacheFlight.finish(ticket)
                    if accepted {
                        cachedScan = CachedRootHideScan(generation: ticket.generation,
                                                        envelope: envelope,
                                                        documentsPath: restored.documentsPath,
                                                        state: restored.state,
                                                        plan: restored.plan,
                                                        canonicalState: restored.canonicalState
                                                            ?? (RootfsManager.shared.isInstalled ? state() : .absent))
                        let answer = (state: restored.state, plan: restored.plan)
                        scanCacheLock.unlock()
                        return answer
                    }
                    scanCacheLock.unlock()
                    continue
                }
            }

            // 4. Real scan. The before/after metadata check keeps a scan that
            //    overlapped a filesystem mutation from being persisted.
            scanCacheLock.lock()
            let stillWanted = scanCacheFlight.active == ticket
            scanCacheLock.unlock()
            if !stillWanted { continue }
            let fingerprintBefore = rootHideCacheFingerprint(documentsPath: nil)
            let fresh = rootHideStateAndRemovalPlan()
            // Cheap marker/lstat read, captured inside the same before/after
            // fingerprint window so a canonical change makes the scan unstable
            // and prevents persisting it. Mirrors the UI: no installed RootFS
            // means no canonical deployment to report.
            let canonical = RootfsManager.shared.isInstalled ? state() : .absent
            let documentsPath = cachedDocumentsPath(for: fresh.state)
            let stored = storedRootHideScan(state: fresh.state, plan: fresh.plan, canonical: canonical)
            let fingerprintAfter = rootHideCacheFingerprint(documentsPath: nil)
            let fingerprint = stored == nil ? "" : rootHideCacheFingerprint(documentsPath: documentsPath)
            let stable = fingerprintBefore == fingerprintAfter

            scanCacheLock.lock()
            let accepted = scanCacheFlight.finish(ticket)
            if accepted, let stored, stable, !fingerprint.isEmpty {
                let envelope = MinisDevScanCachePolicy.Envelope(schema: MinisDevScanCachePolicy.schema,
                                                                appVersion: appVersion,
                                                                fingerprint: fingerprint,
                                                                value: stored)
                cachedScan = CachedRootHideScan(generation: ticket.generation,
                                                envelope: envelope,
                                                documentsPath: documentsPath,
                                                state: fresh.state,
                                                plan: fresh.plan,
                                                canonicalState: canonical)
                if let data = MinisDevScanCachePolicy.encode(stored, fingerprint: fingerprint,
                                                              appVersion: appVersion) {
                    persistRootHideCacheLocked(data)
                }
                let answer = (state: fresh.state, plan: fresh.plan)
                scanCacheLock.unlock()
                return answer
            }
            scanCacheLock.unlock()
            if accepted {
                // Unavailable or changed-during-scan: answer honestly from the
                // fresh scan but do not persist an unverifiable result.
                // Any previously persisted snapshot is now stale relative to
                // this scan, so drop it too: the next first paint is an honest
                // cache miss instead of reviving an outdated answer.
                try? FileManager.default.removeItem(at: scanCacheURL)
                return (state: fresh.state, plan: fresh.plan)
            }
            // Invalidated while scanning: discard and produce the new state.
        }
    }

    /// Drop the cached scan. Called by explicit refresh and after any
    /// operation that can change what the scan reports.
    static func invalidateRootHideDocumentsScan() {
        let url = scanCacheURL
        scanCacheLock.lock()
        scanCacheFlight.invalidate()
        cachedScan = nil
        try? FileManager.default.removeItem(at: url)
        scanCacheLock.unlock()
        RootfsManager.shared.invalidateRootfsSizeCache()
    }

    /// Drop the cached scan only when the caller asked for a real refresher.
    ///
    /// `force` is what an explicit pull-to-refresh, a completed deploy, or a
    /// completed removal passes. Everything else (view appear, foreground,
    /// a re-render) keeps the cached answer, which is the whole point: the
    /// hidden root cannot move by itself, and re-walking it on every page
    /// visit was the repeated-scan cost seen in the device log.
    static func invalidateRootHideDocumentsScanIfNeeded(force: Bool) {
        guard force else { return }
        invalidateRootHideDocumentsScan()
    }

    /// Last verified MinisDev deployment snapshot — canonical `/root/MinisDev`
    /// state and digest plus the RootHide Documents copy and removal plan.
    ///
    /// R19.5: reads the in-process slot first and otherwise the small persisted
    /// envelope synchronously (so a cold launch still paints the previous
    /// verified "Deployed · <digest>" immediately). This reader never triggers
    /// a scan, never hashes a payload and deliberately does NOT validate the
    /// fingerprint: the background producer does that and the UI updates when
    /// the verified answer changes. A missing, corrupt, oversized or
    /// older-schema document returns nil — a cache miss is never turned into an
    /// "installed" answer. Callers that must have a freshly verified answer use
    /// `cachedRootHideStateAndPlan()` off the main thread.
    static func cachedMinisDevSnapshot() -> CachedMinisDevSnapshot? {
        scanCacheLock.lock()
        if let cached = cachedScan {
            let answer = CachedMinisDevSnapshot(canonicalState: cached.canonicalState,
                                                rootHideState: cached.state,
                                                rootHideRemovalPlan: cached.plan)
            scanCacheLock.unlock()
            return answer
        }
        scanCacheLock.unlock()
        guard let envelope = loadStoredRootHideEnvelope(),
              let restored = restoreStoredRootHideScan(envelope.value) else { return nil }
        // R19.4 envelopes predate the canonical fields: supplement them with
        // the cheap marker read instead of treating the whole snapshot as a
        // miss (which would flash "Checking…" after upgrading the app).
        let canonical = restored.canonicalState
            ?? (RootfsManager.shared.isInstalled ? state() : .absent)
        return CachedMinisDevSnapshot(canonicalState: canonical,
                                      rootHideState: restored.state,
                                      rootHideRemovalPlan: restored.plan)
    }

    /// Report the legacy hidden Documents copy without ever treating an
    /// unmarked/incomplete directory as ours.  `conflict` is intentionally
    /// non-destructive: callers may display a repair/manual-backup message.
    static func rootHideDocumentsState() -> RootHideDocumentsState {
        rootHideDocumentsState(resolution: rootHideDocumentsResolution())
    }

    /// Same decision, given an already computed discovery result, so a caller
    /// that must also hand the path to a helper process uses exactly the
    /// directory this state reports.
    static func rootHideDocumentsState(
        resolution: RootHideDocumentsResolution
    ) -> RootHideDocumentsState {
        guard let path = resolution.documentsPath else {
            // [T-roothide-documents-discovery] Never collapse the failure into
            // one opaque sentence: the device report showed only that generic
            // message, so neither the resolved `/var/mobile/Documents` value
            // nor the rejected candidates could be identified afterwards.
            // `failureReason` names each probe and the step that refused it,
            // keeping every candidate path in the fixed RootHide namespace.
            let reason = resolution.failureReason.isEmpty
                ? AppLocalized("Active Documents does not resolve to a RootHide jbroot.")
                : resolution.failureReason
            // The UI keeps the bounded sentence; the log keeps every probe at
            // full length so a `competing-candidates` report names both sides
            // of the conflict instead of the two that fit the budget.
            log.error("RootHide Documents unresolved: \(reason)")
            log.error("RootHide Documents probes: \(resolution.diagnosticLogLine)")
            return .unavailable(reason)
        }
        let documents = URL(fileURLWithPath: path, isDirectory: true)
        let target = documents.appendingPathComponent("MinisDev", isDirectory: true)
        guard pathExistsIncludingSymlink(target) else { return .absent(path: target) }
        guard isRealDirectory(target) else {
            return .conflict(path: target, reason: AppLocalized("Documents/MinisDev is not a real directory."))
        }
        if !hasApprovedMarker(at: target) {
            if pathExistsIncludingSymlink(target.appendingPathComponent(markerName)) {
                return .conflict(path: target, reason: AppLocalized("Documents/MinisDev has an invalid Minis marker."))
            }
            return isCompletePayload(at: target)
                ? .legacy(path: target)
                : .conflict(path: target, reason: AppLocalized("Documents/MinisDev has no recognized MinisDev payload."))
        }
        guard stateIsManaged(at: target) else {
            return .conflict(path: target, reason: AppLocalized("Documents/MinisDev is marked but incomplete or has invalid links/files."))
        }
        guard let data = try? Data(contentsOf: target.appendingPathComponent(markerName)),
              let marker = try? JSONDecoder().decode(InstallMarker.self, from: data) else {
            return .conflict(path: target, reason: AppLocalized("Documents/MinisDev marker could not be read."))
        }
        return .installed(path: target, digest: String(marker.archiveSHA256.prefix(12)))
    }

    // MARK: - Explicit removal of the RootHide Documents copy
    //
    // [T-minisdev-roothide-removal] The RootHide-visible copy is the only
    // MinisDev directory outside this RootFS. It used to be read-only by
    // contract, which dead-ended the user: the card DETECTED the copy, blocked
    // every new deployment because of it, and offered no way to act on it.
    //
    // The user may now remove exactly that one directory, after a confirmation
    // that names what was detected. The contract is deliberately narrower than
    // "delete the path the UI hands us", because this is the one destructive
    // operation that runs OUTSIDE the RootFS and therefore outside every
    // fakefs/meta.db safety net:
    //
    //   1. the directory is never taken from a UI value or a stored string; it
    //      is re-derived from a fresh `rootHideDocumentsResolution()` inside
    //      the delete and must equal the plan the confirmation showed;
    //   2. that resolution's Documents parent must still satisfy the strict
    //      jbroot shape, and be a real, non-symlink directory at delete time —
    //      the hidden root can move between the scan and the tap;
    //   3. the target itself must be a REAL directory (lstat), not a symlink,
    //      so a planted link cannot redirect the removal;
    //   4. only `<documents>/MinisDev` is touched. Siblings are never walked,
    //      and the RootFS copy at /root/MinisDev is a different path entirely;
    //   5. the directory is renamed aside INSIDE the same Documents directory
    //      (no cross-volume copy, no extra free space) and renamed back if the
    //      delete fails, so a transient IO error cannot destroy the copy;
    //   6. the post-condition is re-scanned: success means the state now
    //      reports `.absent`.

    /// What an explicit removal would delete, so the confirmation can name the
    /// detected kind honestly instead of promising a "managed" copy.
    struct RootHideRemovalPlan: Equatable {
        enum Kind: String, Equatable {
            /// Carries our install marker; the payload validated.
            case managed
            /// No marker, but the v1/v2/toolchain fingerprint matched.
            case legacy
            /// MinisDev-named directory that is neither. Removable only because
            /// the user confirmed THIS exact directory.
            case unmanagedConflict
        }
        let kind: Kind
        /// `<documents>/MinisDev`.
        let directory: URL
        /// The verified RootHide Documents directory the plan was built for.
        let documentsPath: String
        /// Why a non-managed copy is not verifiable. Empty for `.managed`.
        let detail: String

        var isVerifiedCopy: Bool { kind == .managed || kind == .legacy }
    }

    /// Build the plan for a state that is actually removable, or nil.
    ///
    /// `nil` is the answer for every state that must not produce a delete
    /// button: nothing there, or a hidden root that could not be verified.
    static func rootHideRemovalPlan(
        state: RootHideDocumentsState,
        resolution: RootHideDocumentsResolution
    ) -> RootHideRemovalPlan? {
        guard let documentsPath = resolution.documentsPath,
              let jbroot = resolution.jbrootPath,
              rootHideJbrootPath(jbroot) == jbroot,
              rootHideDocumentsPath(fromResolvedPath: documentsPath) == documentsPath else { return nil }
        let documents = URL(fileURLWithPath: documentsPath, isDirectory: true)
        let target = documents.appendingPathComponent("MinisDev", isDirectory: true)
        // The state's own path must be the target inside THIS Documents
        // directory. A state built from another resolution is refused rather
        // than trusted: the two would otherwise be able to disagree.
        func matches(_ path: URL?) -> Bool {
            guard let path else { return false }
            return path.standardizedFileURL == target.standardizedFileURL
        }
        switch state {
        case .installed(let path, _):
            guard matches(path) else { return nil }
            return RootHideRemovalPlan(kind: .managed, directory: target,
                                       documentsPath: documentsPath, detail: "")
        case .legacy(let path):
            guard matches(path) else { return nil }
            return RootHideRemovalPlan(kind: .legacy, directory: target,
                                       documentsPath: documentsPath, detail: "")
        case .conflict(let path, let reason):
            guard matches(path) else { return nil }
            return RootHideRemovalPlan(kind: .unmanagedConflict, directory: target,
                                       documentsPath: documentsPath, detail: reason)
        case .absent, .unavailable:
            return nil
        }
    }

    /// State plus the removal plan that matches it, from ONE scan.
    ///
    /// The two must never come from separate resolutions: the state that gates
    /// the button and the directory the button deletes have to be the same
    /// directory, or a hidden root that moved in between would delete the
    /// wrong tree. Callers that need both use this and nothing else.
    static func rootHideStateAndRemovalPlan() -> (state: RootHideDocumentsState,
                                                  plan: RootHideRemovalPlan?) {
        let resolution = rootHideDocumentsResolution()
        let state = rootHideDocumentsState(resolution: resolution)
        return (state, rootHideRemovalPlan(state: state, resolution: resolution))
    }

    /// Remove `<verified RootHide Documents>/MinisDev`.
    ///
    /// Serialized against deployment by the same operation lock, and against
    /// the only irreversible fakefs mount by the lifecycle lock, even though
    /// this path is device-side: a removal that overlapped a deployment could
    /// otherwise delete the tree the deployment just verified.
    @discardableResult
    static func removeRootHideMinisDev(_ plan: RootHideRemovalPlan) throws -> URL {
        operationLock.lock(); defer { operationLock.unlock() }
        return try RootfsManager.shared.withLifecycleLock {
            try removeRootHideMinisDevWhileLocked(plan)
        }
    }

    private static func removeRootHideMinisDevWhileLocked(_ plan: RootHideRemovalPlan) throws -> URL {
        // Re-derive; never trust the plan's path on its own.
        let resolution = rootHideDocumentsResolution()
        guard let documentsPath = resolution.documentsPath,
              documentsPath == plan.documentsPath,
              let jbroot = resolution.jbrootPath,
              rootHideJbrootPath(jbroot) == jbroot,
              rootHideDocumentsPath(fromResolvedPath: documentsPath) == documentsPath else {
            throw InstallError.rootHideNotManaged
        }
        let documents = URL(fileURLWithPath: documentsPath, isDirectory: true)
        guard isRealDirectory(documents), !isSymlink(documents) else {
            throw InstallError.rootHideNotManaged
        }
        let target = documents.appendingPathComponent("MinisDev", isDirectory: true)
        guard target.standardizedFileURL == plan.directory.standardizedFileURL else {
            throw InstallError.rootHideNotManaged
        }
        guard pathExistsIncludingSymlink(target) else {
            // Already gone (removed on a peer, or by the user in Files). That is
            // the post-condition this action promises, so report success.
            invalidateRootHideDocumentsScan()
            return target
        }
        // A symlink at the reserved name is never ours to delete: it also means
        // the tree we validated is not the tree the user is looking at.
        guard isRealDirectory(target), !isSymlink(target) else {
            throw InstallError.rootHideNotManaged
        }
        // The directory must still be the kind the confirmation described.
        switch rootHideDocumentsState(resolution: resolution) {
        case .installed, .legacy:
            break
        case .conflict:
            // Explicit-confirmation path: allowed only when the plan already
            // said `unmanagedConflict`, i.e. the confirmation text named it.
            guard plan.kind == .unmanagedConflict else { throw InstallError.rootHideNotManaged }
        case .absent:
            invalidateRootHideDocumentsScan()
            return target
        case .unavailable(let reason):
            throw InstallError.invalidPayload(String(format: AppLocalized("Could not verify the active RootHide Documents path: %@"), reason))
        }

        let fm = FileManager.default
        // Rename inside the same directory: atomic, no volume crossing, and no
        // free space equal to the tree (which is what this action frees).
        let trash = documents.appendingPathComponent(".MinisDev.remove-\(UUID().uuidString)",
                                                     isDirectory: true)
        try fm.moveItem(at: target, to: trash)
        do {
            try fm.removeItem(at: trash)
        } catch {
            // Put it back before reporting: a failed removal must not also be a
            // data loss. Removing a directory follows no symlink, so entries
            // planted inside are unlinked, never traversed.
            try? fm.moveItem(at: trash, to: target)
            log.error("[MinisDev] RootHide Documents removal failed: \(error.localizedDescription)")
            throw error
        }
        invalidateRootHideDocumentsScan()
        switch rootHideDocumentsState() {
        case .absent:
            break
        default:
            // Something recreated the directory between the delete and this
            // scan. Report a refusal rather than a success we cannot back.
            log.error("[MinisDev] RootHide Documents copy still present after removal")
            throw InstallError.rootHideNotManaged
        }
        log.info("[MinisDev] removed RootHide Documents copy at \(documentsPath)")
        return target
    }

    /// Basenames of a ZIP's entries, without extracting anything.
    ///
    /// Used only to decide whether a picked ZIP is the pinned kit's outer
    /// wrapper or a generic environment. A nil answer means "not a readable
    /// ZIP", and the caller then treats the file as generic so the generic
    /// path can produce the real error.
    static func zipEntryBasenames(_ url: URL) -> [String]? {
        guard let archive = ZIPArchive(url: url) else { return nil }
        return archive.entries.map { entry in
            String(entry.path.split(separator: "/", omittingEmptySubsequences: true).last ?? "")
        }
    }

    static func isPinnedLegacyArchive(from sourceURL: URL) -> Bool {
        guard isRegularFile(sourceURL), !isSymlink(sourceURL) else { return false }
        if detectEnvironmentArchiveFormat(sourceURL) == .gzip {
            let size = (try? FileManager.default.attributesOfItem(atPath: sourceURL.path)[.size] as? NSNumber)?.int64Value ?? -1
            return size == archiveByteCount
                && (try? sha256(of: sourceURL, progress: { _ in })) == archiveSHA256
        }
        guard detectEnvironmentArchiveFormat(sourceURL) == .zip,
              let archive = ZIPArchive(url: sourceURL) else { return false }
        let matches = archive.entries.filter { entry in
            let parts = entry.path.split(separator: "/", omittingEmptySubsequences: true)
            return !entry.isDirectory && parts.last == "MinisDevOfflineKit.tar.gz"
                && !entry.path.hasPrefix("/") && !parts.contains("..") && !parts.contains(".")
                && (entry.unixMode == 0 || (entry.unixMode & UInt32(S_IFMT)) == UInt32(S_IFREG))
                && entry.uncompressedSize == Int(archiveByteCount)
        }
        guard matches.count == 1, let entry = matches.first else { return false }
        let temp = FileManager.default.temporaryDirectory
            .appendingPathComponent("MinisDev-pinned-probe-\(UUID().uuidString).tar.gz")
        defer { _ = try? FileManager.default.removeItem(at: temp) }
        do {
            try archive.extractFile(for: entry, to: temp)
        } catch {
            return false
        }
        guard isRegularFile(temp) else { return false }
        return (try? sha256(of: temp, progress: { _ in })) == archiveSHA256
    }

    static func sourceDigest(_ sourceURL: URL) -> String? {
        guard isRegularFile(sourceURL), !isSymlink(sourceURL) else { return nil }
        return try? sha256(of: sourceURL, progress: { _ in })
    }

    /// Extract only one safely named wrapper payload, for subsequent digest
    /// routing. The caller owns/removes the returned temporary file.
    static func uniqueKitGzipPayload(from sourceURL: URL) -> URL? {
        guard detectEnvironmentArchiveFormat(sourceURL) == .zip,
              isRegularFile(sourceURL), !isSymlink(sourceURL),
              let archive = ZIPArchive(url: sourceURL) else { return nil }
        let matches = archive.entries.filter { entry in
            let parts = entry.path.split(separator: "/", omittingEmptySubsequences: false)
            return !entry.isDirectory && parts.last == "MinisDevOfflineKit.tar.gz"
                && !entry.path.hasPrefix("/") && !entry.path.contains("\\") && !entry.path.contains("\0")
                && !parts.contains("..") && !parts.contains(".")
                && !parts.contains(where: { $0.isEmpty })
                && (entry.unixMode == 0 || (entry.unixMode & UInt32(S_IFMT)) == UInt32(S_IFREG))
                && entry.uncompressedSize > 0 && entry.uncompressedSize <= 512 * 1024 * 1024
        }
        guard matches.count == 1, let entry = matches.first else { return nil }
        let payload = FileManager.default.temporaryDirectory
            .appendingPathComponent("MinisDev-kit-payload-\(UUID().uuidString).tar.gz")
        do {
            try archive.extractFile(for: entry, to: payload,
                                    ceiling: Int(EnvironmentArchiveLimits.singleEntryBytes))
            guard isRegularFile(payload), hasExpectedArchiveSignature(payload) else {
                try? FileManager.default.removeItem(at: payload)
                return nil
            }
            return payload
        } catch {
            try? FileManager.default.removeItem(at: payload)
            return nil
        }
    }

    /// Convert a Files-imported outer `environment.zip` into the exact
    /// `MinisDevOfflineKit.tar.gz` payload expected by `install`.  A direct
    /// `.tar.gz`/`.tgz` is copied as-is.  ZIPs must contain exactly one
    /// regular-file entry whose basename is `MinisDevOfflineKit.tar.gz`; all
    /// other entries are ignored, while traversal/absolute names are rejected.
    static func prepareImportedArchive(from sourceURL: URL, to destinationURL: URL) throws -> URL {
        guard isRegularFile(sourceURL), !isSymlink(sourceURL) else {
            throw InstallError.invalidPayload(AppLocalized("Selected archive is not a regular file."))
        }
        let ext = sourceURL.pathExtension.lowercased()
        let fm = FileManager.default
        try fm.createDirectory(at: destinationURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        if pathExistsIncludingSymlink(destinationURL) {
            guard isRegularFile(destinationURL), !isSymlink(destinationURL) else {
                throw InstallError.invalidPayload(AppLocalized("Archive destination is not a regular file."))
            }
        }
        let temporary = destinationURL.deletingLastPathComponent()
            .appendingPathComponent(".minisdev-import-\(UUID().uuidString).tmp")
        defer { try? fm.removeItem(at: temporary) }
        if ext == "zip" {
            guard let archive = ZIPArchive(url: sourceURL) else {
                throw InstallError.invalidPayload(AppLocalized("Could not open the selected ZIP archive."))
            }
            let matches = archive.entries.filter { entry in
                let path = entry.path.lowercased()
                let parts = entry.path.split(separator: "/", omittingEmptySubsequences: true)
                return !entry.isDirectory && parts.last == "MinisDevOfflineKit.tar.gz"
                    && !entry.path.hasPrefix("/") && !parts.contains("..") && !parts.contains(".")
            }
            guard matches.count == 1, let entry = matches.first else {
                throw InstallError.invalidPayload(AppLocalized("ZIP must contain exactly one safe MinisDevOfflineKit.tar.gz file."))
            }
            let parts = entry.path.split(separator: "/", omittingEmptySubsequences: true)
            guard !entry.path.hasPrefix("/"), !parts.contains(".."), !parts.contains("."),
                  (entry.unixMode == 0 || (entry.unixMode & UInt32(S_IFMT)) == UInt32(S_IFREG)),
                   entry.uncompressedSize == Int(archiveByteCount),
                   entry.uncompressedSize <= 512 * 1024 * 1024,
                   entry.uncompressedSize > 0 else {
                throw InstallError.invalidPayload(AppLocalized("ZIP payload path or contents are invalid."))
            }
            try archive.extractFile(for: entry, to: temporary)
        } else if ext == "gz" || ext == "tgz" {
            let size = (try? fm.attributesOfItem(atPath: sourceURL.path)[.size] as? NSNumber)?.int64Value ?? -1
            let digest = try sha256(of: sourceURL, progress: { _ in })
            guard size == archiveByteCount, digest == archiveSHA256, hasExpectedArchiveSignature(sourceURL) else {
                throw InstallError.invalidPayload(AppLocalized("Selected gzip archive does not match the approved legacy MinisDev kit digest, size, or format."))
            }
            try fm.copyItem(at: sourceURL, to: temporary)
        } else {
            throw InstallError.invalidPayload(AppLocalized("Select MinisDevOfflineKit.tar.gz or an environment ZIP."))
        }
        guard isRegularFile(temporary), hasExpectedArchiveSignature(temporary),
              (try sha256(of: temporary, progress: { _ in })) == archiveSHA256 else {
            throw InstallError.invalidPayload(AppLocalized("Prepared archive is not a regular gzip file."))
        }
        if fm.fileExists(atPath: destinationURL.path) { try fm.removeItem(at: destinationURL) }
        try fm.moveItem(at: temporary, to: destinationURL)
        return destinationURL
    }

    private static func hasExpectedArchiveSignature(_ url: URL) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }
        let signature = (try? handle.read(upToCount: archiveFileSignature.count)) ?? Data()
        return Array(signature) == archiveFileSignature
    }

    // MARK: - Generic environment archives (T-minisdev-generic-archive)
    //
    // The pinned kit path above stays EXACTLY as it was: one known archive,
    // verified by size and SHA-256, deployed through a journaled transaction.
    // A user who has some other environment tree (their own Theos layout, a
    // tarball from a build machine, a .tar.xz) can now deploy it too, through a
    // deliberately separate path with its own, stronger rules:
    //
    //   • format is decided by MAGIC BYTES, never by the extension. A `.zip`
    //     that is really a gzip is read as gzip; a `.tar.gz` that is really a
    //     RAR is refused with "RAR is not supported".
    //   • decompression happens BEFORE anything is written to the guest tree,
    //     into a staging directory that is a sibling of the final target and
    //     carries the transaction owner marker, exactly like the pinned path.
    //   • every entry is validated: no absolute path, no `..`, no symlink whose
    //     target escapes the archive root, bounded entry count and expanded
    //     size (zip bomb), and the resolved path must stay under the staging
    //     root.
    //   • the generic deploy is only accepted when a REQUIRED marker proves the
    //     tree is a build environment (`v2/build-v2.py` or `v1/build-project.sh`
    //     plus the `shared/theos` layout). This is not a general "unpack
    //     anything into /root" feature: an arbitrary archive is rejected.
    //   • the swap into /root/MinisDev is the same atomic move-aside the pinned
    //     path uses.

    /// What a file actually is, from its first bytes.
    enum EnvironmentArchiveFormat: String, Equatable {
        case zip
        case gzip  // .tar.gz / .tgz — gzip stream holding a tar
        case tar   // uncompressed tar
        case xz    // .tar.xz — needs a device-side decoder
        case bzip2 // .tar.bz2 — needs a device-side decoder
        case zstd  // .tar.zst — needs a device-side decoder
        case rar   // recognised only so it can be refused honestly
        case unknown

        var isSupported: Bool {
            switch self {
            case .zip, .gzip, .tar, .xz: return true
            case .bzip2, .zstd, .rar, .unknown: return false
            }
        }
    }

    /// Magic-byte sniff of the first 512 bytes.
    ///
    /// Recognising RAR as RAR matters: the honest answer for it is "not
    /// supported", not "this is not a valid environment archive", because the
    /// user's action (re-export as zip/tar.gz) is different.
    static func detectEnvironmentArchiveFormat(_ url: URL) -> EnvironmentArchiveFormat {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return .unknown }
        defer { try? handle.close() }
        guard let head = try? handle.read(upToCount: 512), !head.isEmpty else { return .unknown }
        let bytes = [UInt8](head)
        func has(_ signature: [UInt8], at offset: Int = 0) -> Bool {
            guard bytes.count >= offset + signature.count else { return false }
            return Array(bytes[offset..<(offset + signature.count)]) == signature
        }
        // RAR5 and RAR4.
        if has([0x52, 0x61, 0x72, 0x21, 0x1A, 0x07, 0x01, 0x00]) || has([0x52, 0x61, 0x72, 0x21, 0x1A, 0x07, 0x00]) {
            return .rar
        }
        // ZIP, including an empty archive and a spanned one.
        if has([0x50, 0x4B, 0x03, 0x04]) || has([0x50, 0x4B, 0x05, 0x06]) || has([0x50, 0x4B, 0x07, 0x08]) {
            return .zip
        }
        if has([0x1F, 0x8B]) { return .gzip }
        if has([0xFD, 0x37, 0x7A, 0x58, 0x5A, 0x00]) { return .xz }
        if has([0x42, 0x5A, 0x68]) { return .bzip2 }
        if has([0x28, 0xB5, 0x2F, 0xFD]) { return .zstd }
        // A tar has no leading magic: `ustar` sits at offset 257.
        if has(Array("ustar".utf8), at: 257) { return .tar }
        return .unknown
    }

    /// Hard limits shared by every generic extraction. Sized so a legitimate
    /// environment (the pinned kit expands to ~333 MB) fits with headroom while
    /// a zip bomb cannot exhaust storage or memory.
    enum EnvironmentArchiveLimits {
        /// Absolute ceiling for the expanded tree on disk.
        static let expandedBytes: Int64 = 4 * 1024 * 1024 * 1024
        /// Ceiling for a single entry's declared uncompressed size.
        static let singleEntryBytes: Int64 = 2 * 1024 * 1024 * 1024
        /// Entry count ceiling (the pinned kit has ~14k).
        static let entries: Int = 200_000
        /// Decompressed bytes held in memory at one time while streaming.
        static let chunkBytes: Int = 256 * 1024
    }

    /// The exact set of files that make an archive a MinisDev build environment
    /// rather than an arbitrary tree. Same rule the RootHide copy uses
    /// (`isCompletePayload`), so "recognised" means one thing everywhere.
    static func looksLikeBuildEnvironment(root: URL) -> Bool {
        func isDir(_ relative: String) -> Bool {
            var info = stat()
            let path = root.appendingPathComponent(relative).path
            return lstat(path, &info) == 0 && (info.st_mode & mode_t(S_IFMT)) == mode_t(S_IFDIR)
        }
        func isFile(_ relative: String) -> Bool {
            var info = stat()
            let path = root.appendingPathComponent(relative).path
            return lstat(path, &info) == 0 && (info.st_mode & mode_t(S_IFMT)) == mode_t(S_IFREG)
        }
        guard isDir("v1"), isDir("v2"), isDir("shared/theos"),
              isFile("v1/build-project.sh"), isFile("v2/build-v2.py") else { return false }
        return true
    }

    /// Which decoder actually exists on this device, probed once per process.
    ///
    /// [T-minisdev-generic-archive] Never assume `tar -xJf` works: a device
    /// without `xz`/`liblzma` (TrollStore hosts routinely lack it) would fail
    /// mid-extraction and leave a truncated tree. The answer is about the
    /// binaries on THIS host, so it is asked, not guessed.
    struct EnvironmentDecoderAvailability: Equatable {
        var tar: Bool = false
        var gzip: Bool = false
        var xz: Bool = false
        var bunzip2: Bool = false
        var zstd: Bool = false

        /// The one command a refusal should name, or nil when this format can
        /// be unpacked here.
        func missing(for format: EnvironmentArchiveFormat) -> String? {
            switch format {
            case .zip: return nil   // unpacked in-app, no device tool needed
            case .tar: return tar ? nil : "tar"
            case .gzip: return tar ? nil : "tar"     // `tar -xzf` carries gzip
            case .xz: return tar && xz ? nil : (tar ? "xz" : "tar")
            case .bzip2: return tar && bunzip2 ? nil : (tar ? "bunzip2" : "tar")
            case .zstd: return tar && zstd ? nil : (tar ? "zstd" : "tar")
            case .rar, .unknown: return nil
            }
        }
    }

    private static var cachedDecoderAvailability: EnvironmentDecoderAvailability?
    private static let decoderProbeLock = NSLock()

    /// Probe the device shell for the decoders this format needs.
    ///
    /// Cached: the answer is a property of the host, not of the archive, and
    /// probing spawns child processes that must not happen per refresh.
    /// `reset: true` forces a re-probe (used by the explicit refresh).
    ///
    /// [T-minisdev-generic-archive] Uses the SPAWNING overload of
    /// `DeviceShellExecutor.run` (the one that takes a handle). The other
    /// overload runs the in-process `ios_system` shell, which has no `tar` at
    /// all — probing there would answer "not available" on every device and
    /// silently disable TAR/TAR.GZ/TAR.XZ.
    static func environmentDecoderAvailability(reset: Bool = false,
                                               handle: DeviceShellProcessHandle? = nil) -> EnvironmentDecoderAvailability {
        decoderProbeLock.lock()
        if let cached = cachedDecoderAvailability, !reset {
            decoderProbeLock.unlock()
            return cached
        }
        decoderProbeLock.unlock()

        var availability = EnvironmentDecoderAvailability()
        guard DeviceEnvironmentInfo.shared.supportsDeviceShell, DeviceShellExecutor.hasShell else {
            // No device shell at all: only the in-app ZIP path can work, and the
            // caller learns that from `missing(for:)`.
            decoderProbeLock.lock(); cachedDecoderAvailability = availability; decoderProbeLock.unlock()
            return availability
        }
        // One shell invocation for all probes: each spawn is a process launch,
        // and this runs as a silent capability check rather than a user action.
        let probe = "for c in tar gzip xz bunzip2 zstd; do "
            + "if command -v \"$c\" >/dev/null 2>&1; then echo \"$c=1\"; else echo \"$c=0\"; fi; done"
        let result = DeviceShellExecutor.run(probe, timeout: 30,
                                             handle: handle ?? DeviceShellProcessHandle(),
                                             onLine: { _ in }, onPartial: { _ in },
                                             useRootPersona: false)
        for line in result.output.split(separator: "\n") {
            let parts = line.split(separator: "=")
            guard parts.count == 2 else { continue }
            let present = parts[1].trimmingCharacters(in: .whitespaces) == "1"
            switch parts[0].trimmingCharacters(in: .whitespaces) {
            case "tar": availability.tar = present
            case "gzip": availability.gzip = present
            case "xz": availability.xz = present
            case "bunzip2": availability.bunzip2 = present
            case "zstd": availability.zstd = present
            default: break
            }
        }
        log.info("[MinisDev] device decoders tar=\(availability.tar) gzip=\(availability.gzip) xz=\(availability.xz) bzip2=\(availability.bunzip2) zstd=\(availability.zstd)")
        decoderProbeLock.lock(); cachedDecoderAvailability = availability; decoderProbeLock.unlock()
        return availability
    }

    /// Extract a non-ZIP environment archive into `stage` through the device
    /// shell, with the traversal/bomb guards applied BEFORE extraction.
    ///
    /// Why the device shell and not in-app code: uncompressed tar and gzip are
    /// the two formats a build host produces and iOS has no tar reader. The
    /// listing step is run first and refused outright when any entry is
    /// absolute, contains `..`, is a device node, or when the declared total
    /// exceeds the limits. Only a listing that passed is extracted.
    private static func extractEnvironmentArchiveViaDeviceShell(
        _ sourceURL: URL,
        format: EnvironmentArchiveFormat,
        into stage: URL,
        handle: DeviceShellProcessHandle,
        progress: @escaping (String) -> Void
    ) throws {
        let availability = environmentDecoderAvailability(handle: handle)
        if let missing = availability.missing(for: format) {
            throw InstallError.missingHostTool(missing)
        }
        let archive = DeviceShellExecutor.shellQuote(sourceURL.path)
        let stagePath = DeviceShellExecutor.shellQuote(stage.path)
        // `tar -tf` reads the archive without writing anything.
        let listFlags: String
        let extractFlags: String
        switch format {
        case .tar: listFlags = "-tf"; extractFlags = "-xf"
        case .gzip: listFlags = "-tzf"; extractFlags = "-xzf"
        case .xz: listFlags = "-tJf"; extractFlags = "-xJf"
        default:
            throw InstallError.invalidPayload(AppLocalized("This archive type cannot be unpacked on this device."))
        }

        progress(AppLocalized("Listing archive contents…"))
        // `tar -t` reads the archive without writing anything. Listing first is
        // what lets every path check below run BEFORE a single file is written.
        let listResult = DeviceShellExecutor.run("tar \(listFlags) \(archive)",
                                                 timeout: 600, handle: handle,
                                                 onLine: { _ in }, onPartial: { _ in },
                                                 useRootPersona: false)
        guard listResult.exitCode == 0, !listResult.timedOut else {
            throw InstallError.shellFailed(listResult.output.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        let entries = listResult.output.split(separator: "\n").map(String.init)
        guard !entries.isEmpty else {
            throw InstallError.invalidPayload(AppLocalized("The archive is empty or unreadable."))
        }
        guard entries.count <= EnvironmentArchiveLimits.entries else {
            throw InstallError.invalidPayload(String(format: AppLocalized("The archive contains too many entries (%lld); the limit is %lld."),
                                                    Int64(entries.count), Int64(EnvironmentArchiveLimits.entries)))
        }
        for entry in entries {
            let trimmed = entry.hasSuffix("/") ? String(entry.dropLast()) : entry
            guard !trimmed.isEmpty else { continue }
            // Absolute path, traversal, or an entry that would land outside the
            // staging root. `tar` itself is not trusted to enforce this.
            guard !trimmed.hasPrefix("/"),
                  !trimmed.hasPrefix("~"),
                  !trimmed.split(separator: "/").contains(".."),
                  !trimmed.split(separator: "/").contains("") else {
                throw InstallError.invalidPayload(String(format: AppLocalized("The archive contains an unsafe path: %@"), trimmed))
            }
        }

        progress(AppLocalized("Unpacking the environment archive…"))
        // `--strip-components=1` is deliberately NOT used: a generic archive
        // may or may not have a single top-level directory, and guessing wrong
        // scatters the tree. The caller checks both shapes afterwards
        // (`locateBuildEnvironmentRoot`).
        let extractCommand = "set -eu; "
            + "tar \(extractFlags) \(archive) -C \(stagePath) --no-same-owner --no-same-permissions "
            + "&& chmod -R u+rwX \(stagePath)"
        let extractResult = DeviceShellExecutor.run(extractCommand, timeout: 2400, handle: handle,
                                                    onLine: { _ in }, onPartial: { _ in },
                                                    useRootPersona: false)
        guard extractResult.exitCode == 0, !extractResult.timedOut else {
            let output = extractResult.output.trimmingCharacters(in: .whitespacesAndNewlines)
            if output.contains("Missing device-side tar") {
                throw InstallError.missingHostTool("tar")
            }
            throw InstallError.shellFailed(output)
        }
        try verifyExpandedTreeLimits(at: stage)
    }

    /// Post-extraction guards: nothing outside the stage, no device nodes, and
    /// a bounded expanded size. Runs on the app side with lstat, so it does not
    /// trust the shell.
    static func verifyExpandedTreeLimits(at root: URL) throws {
        var total: Int64 = 0
        var count = 0
        guard let enumerator = FileManager.default.enumerator(
            at: root,
            includingPropertiesForKeys: [.isSymbolicLinkKey, .fileSizeKey, .isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else { return }
        let rootPath = root.standardizedFileURL.path
        for case let entry as URL in enumerator {
            count += 1
            guard count <= EnvironmentArchiveLimits.entries else {
                throw InstallError.invalidPayload(AppLocalized("The environment contains too many entries."))
            }
            let standardized = entry.standardizedFileURL.path
            guard standardized == rootPath || standardized.hasPrefix(rootPath + "/") else {
                throw InstallError.invalidPayload(String(format: AppLocalized("The archive contains an unsafe path: %@"), entry.lastPathComponent))
            }
            var info = stat()
            guard lstat(entry.path, &info) == 0 else { continue }
            let kind = info.st_mode & mode_t(S_IFMT)
            if kind == mode_t(S_IFLNK) {
                // A symlink is allowed only when its resolved target stays
                // inside the stage. The pinned kit's `theos`/`build-project.sh`
                // links satisfy this.
                let resolved = entry.resolvingSymlinksInPath().standardizedFileURL.path
                guard resolved == rootPath || resolved.hasPrefix(rootPath + "/") else {
                    throw InstallError.invalidPayload(String(format: AppLocalized("The archive contains a symlink that points outside it: %@"), entry.lastPathComponent))
                }
                continue
            }
            guard kind == mode_t(S_IFREG) || kind == mode_t(S_IFDIR) else {
                throw InstallError.invalidPayload(String(format: AppLocalized("The archive contains an unsupported special file: %@"), entry.lastPathComponent))
            }
            total += Int64(info.st_size)
            guard total <= EnvironmentArchiveLimits.expandedBytes else {
                throw InstallError.invalidPayload(AppLocalized("The archive expands to more than the allowed size."))
            }
        }
    }

    /// Find the actual tree root inside a staging directory.
    ///
    /// Archives come both ways: contents at the top level, or wrapped in one
    /// `MinisDev/`-style directory. Both are accepted; anything else is refused
    /// rather than guessed, because guessing is how a stray `__MACOSX` folder
    /// ends up as the deployed environment.
    static func locateBuildEnvironmentRoot(in stage: URL) throws -> URL {
        if looksLikeBuildEnvironment(root: stage) { return stage }
        let children = (try? FileManager.default.contentsOfDirectory(
            at: stage, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]
        )) ?? []
        let directories = children.filter { child in
            var info = stat()
            return lstat(child.path, &info) == 0 && (info.st_mode & mode_t(S_IFMT)) == mode_t(S_IFDIR)
        }
        // Ignore the wrapper directories every zip carries and nobody wants.
        let meaningful = directories.filter {
            !["__MACOSX"].contains($0.lastPathComponent)
        }
        for candidate in meaningful where looksLikeBuildEnvironment(root: candidate) {
            return candidate
        }
        throw InstallError.invalidPayload(AppLocalized("The archive does not contain a recognised build environment: it needs v1/build-project.sh, v2/build-v2.py and shared/theos."))
    }

    /// The offline kit intentionally does not install its RootHide-native deb
    /// dependencies. Expose the host tool gap so deployment never implies the
    /// builder is ready when ld64/ldid/etc. are absent.
    static func missingHostTools() -> [String]? {
        guard !isSymlink(targetHostURL),
              let data = try? Data(contentsOf: markerURL),
              let marker = try? JSONDecoder().decode(InstallMarker.self, from: data),
              marker.schema == 1, marker.markerId == markerId,
              isSHA256(marker.archiveSHA256), isSHA256(marker.toolchainSHA256) else { return nil }
        return marker.missingHostTools
    }

    private static func stateIsManaged() -> Bool {
        stateIsManaged(at: targetHostURL)
    }

    /// Ownership-only check for an interrupted rollback. Unlike
    /// `stateIsManaged(at:)`, this deliberately does not require every payload
    /// file to be healthy: a partially damaged old environment is still the
    /// one to restore when an update fails.
    private static func hasManagedMarker(at url: URL) -> Bool {
        let markerURL = url.appendingPathComponent(markerName)
        guard isRealDirectory(url), isRegularFile(markerURL),
              let data = try? Data(contentsOf: markerURL),
              let marker = try? JSONDecoder().decode(InstallMarker.self, from: data) else { return false }
        return marker.schema == 1 && marker.markerId == markerId
            && isSHA256(marker.archiveSHA256) && isSHA256(marker.toolchainSHA256)
    }

    /// Full ownership check for user-visible APIs.  A validly-shaped marker
    /// alone is not enough: only the digest pair pinned by this app version is
    /// considered Minis-managed, preventing deletion of an unrelated folder
    /// that copied our public marker id/schema.
    private static func hasApprovedMarker(at url: URL) -> Bool {
        let markerURL = url.appendingPathComponent(markerName)
        guard hasManagedMarker(at: url),
              let data = try? Data(contentsOf: markerURL),
              let marker = try? JSONDecoder().decode(InstallMarker.self, from: data) else { return false }
        return marker.archiveSHA256 == archiveSHA256 && marker.toolchainSHA256 == toolchainSHA256
    }

    /// Fingerprint the kit's stable structural and toolchain facts for a
    /// pre-marker RootHide install. This allows explicit recognition/removal
    /// of the user's existing copy without treating any same-named folder as
    /// ours. Deployment still requires the stronger app marker for updates.
    private static func isCompletePayload(at url: URL) -> Bool {
        guard isRealDirectory(url),
              isRealDirectory(url.appendingPathComponent("v1")),
              isRealDirectory(url.appendingPathComponent("v2")),
              isRealDirectory(url.appendingPathComponent("shared/theos")),
              isRegularFile(url.appendingPathComponent("v1/build-project.sh")),
              isRegularFile(url.appendingPathComponent("v2/build-v2.py")),
              isRegularFile(url.appendingPathComponent("v2/toolchain.tar.gz")),
              (try? FileManager.default.destinationOfSymbolicLink(atPath: url.appendingPathComponent("theos").path)) == "shared/theos",
              (try? FileManager.default.destinationOfSymbolicLink(atPath: url.appendingPathComponent("build-project.sh").path)) == "v1/build-project.sh" else { return false }
        let toolchain = url.appendingPathComponent("v2/toolchain.tar.gz")
        let size = (try? FileManager.default.attributesOfItem(atPath: toolchain.path)[.size] as? NSNumber)?.int64Value
        return size == expectedToolchainBytes
            && (try? sha256(of: toolchain, progress: { _ in })) == toolchainSHA256
    }

    private static func stateIsManaged(at url: URL) -> Bool {
        let fm = FileManager.default
        let markerURL = url.appendingPathComponent(markerName)
        guard isRealDirectory(url), isRegularFile(markerURL),
              let data = try? Data(contentsOf: markerURL),
              let marker = try? JSONDecoder().decode(InstallMarker.self, from: data),
              marker.schema == 1, marker.markerId == markerId,
              isSHA256(marker.archiveSHA256), isSHA256(marker.toolchainSHA256) else { return false }
        for relative in ["v1", "v2", "shared", "shared/theos",
                         "shared/theos/makefiles", "shared/theos/sdks/iPhoneOS16.4.sdk"] {
            guard isRealDirectory(url.appendingPathComponent(relative)) else { return false }
        }
        for relative in ["v1/build-project.sh", "v2/build-v2.py", "v2/toolchain.tar.gz",
                         "shared/theos/makefiles/common.mk"] {
            guard isRegularFile(url.appendingPathComponent(relative)) else { return false }
        }
        let toolchainURL = url.appendingPathComponent("v2/toolchain.tar.gz")
        let toolchainSize = (try? fm.attributesOfItem(atPath: toolchainURL.path)[.size] as? NSNumber)?.int64Value
        guard toolchainSize == expectedToolchainBytes,
              (try? sha256(of: toolchainURL, progress: { _ in })) == marker.toolchainSHA256 else { return false }
        guard (try? fm.destinationOfSymbolicLink(atPath: url.appendingPathComponent("theos").path)) == "shared/theos",
              (try? fm.destinationOfSymbolicLink(atPath: url.appendingPathComponent("build-project.sh").path)) == "v1/build-project.sh" else { return false }
        return true
    }

    static func install(from sourceURL: URL,
                        replacingManaged: Bool,
                        handle: DeviceShellProcessHandle,
                        progress: @escaping (String) -> Void) throws {
        defer { invalidateAgentCapabilitySnapshot() }
        defer { invalidateRootHideDocumentsScan() }
        operationLock.lock(); defer { operationLock.unlock() }
        try RootfsManager.shared.withLifecycleLock {
            try installWhileHoldingLifecycleLock(from: sourceURL,
                                                 replacingManaged: replacingManaged,
                                                 handle: handle,
                                                 progress: progress)
        }
    }

    private static func installWhileHoldingLifecycleLock(from sourceURL: URL,
                                                          replacingManaged: Bool,
                                                          handle: DeviceShellProcessHandle,
                                                          progress: @escaping (String) -> Void) throws {
        guard !ISHKernel.shared.isBooted, !RootfsManager.shared.didResetWhileBooted else {
            throw InstallError.kernelAlreadyBooted
        }
        guard RootfsManager.shared.hasSafeBackingStore(), isRealDirectory(rootHostURL) else {
            throw InstallError.invalidPayload(AppLocalized("RootFS backing store is missing or contains a symlinked directory"))
        }
        recoverInterruptedOperations()
        guard RootfsManager.shared.isInstalled else { throw InstallError.rootfsMissing }
        guard DeviceEnvironmentInfo.shared.supportsDeviceShell, DeviceShellExecutor.hasShell else {
            throw InstallError.noDeviceShell
        }
        guard DeviceEnvironmentInfo.shared.kinds.contains(.roothide) else { throw InstallError.requiresRootHide }
        // Resolve once, so the state this deployment is gated on and the path
        // handed to the device shell below can never disagree.
        let hiddenResolution = rootHideDocumentsResolution()
        switch rootHideDocumentsState(resolution: hiddenResolution) {
        case .absent: break
        case .unavailable(let reason):
            throw InstallError.invalidPayload(String(format: AppLocalized("Could not verify the active RootHide Documents path: %@"), reason))
        case .installed, .legacy, .conflict:
            throw InstallError.targetConflict
        }
        let current = state()
        switch current {
        case .installed(let digest):
            guard replacingManaged else { throw InstallError.targetConflict }
            // Same-version redeploy is useful to repair a manually removed
            // stage file/SDK. It still uses the rollback swap; never overwrite
            // files in-place.
            _ = digest // same digest is allowed only via explicit Replace confirmation
        case .absent: break
        case .unmanagedConflict: throw InstallError.targetConflict
        case .invalidManaged(let reason):
            guard replacingManaged else { throw InstallError.invalidPayload(reason) }
        }

        let fm = FileManager.default
        let attrs = try fm.attributesOfItem(atPath: sourceURL.path)
        let size = (attrs[.size] as? NSNumber)?.int64Value ?? -1
        guard size == archiveByteCount else { throw InstallError.wrongSize(size) }
        let free = ((try? fm.attributesOfFileSystem(forPath: RootfsManager.shared.dataPath.path)[.systemFreeSize]) as? NSNumber)?.int64Value ?? 0
        let targetAlreadyExists = fm.fileExists(atPath: targetHostURL.path)
        // The selected/downloaded 423 MB archive sits in tmp; the nested 352 MB
        // MinisDev.tar is staged beside the destination so its manifest hash
        // can be checked before extraction; the expanded tree is ~333 MB and an
        // update temporarily keeps the prior environment too.
        // The source archive has already been copied/downloaded into app tmp
        // before `install` is entered, so it already consumes part of the
        // volume's free space. Count only the remaining inner-tar + expanded
        // stage + optional old version + safety margin here.
        let required = legacyWrapperExpandedBytes + innerTarByteCount + expandedTreeBytes
            + (targetAlreadyExists ? expandedTreeBytes : 0) + 128 * 1024 * 1024
        guard free >= required else { throw InstallError.noSpace(required: required, available: free) }

        progress(AppLocalized("Verifying SHA-256…"))
        guard try sha256(of: sourceURL, progress: { _ in }, isCancelled: { handle.isCancelled }) == archiveSHA256 else {
            throw InstallError.checksumMismatch
        }
        guard !DeviceEnvironmentInfo.shared.isSandboxed else { throw InstallError.noDeviceShell }

        progress(AppLocalized("Checking the active RootHide Downloads destination…"))
        // Hand the device shell the directory this process just verified, so a
        // RootHide install whose `/var/mobile/Documents` is not a symlink can
        // still be deployed. The shell re-validates the exact shape and refuses
        // everything else; when the hint is absent it falls back to the live
        // `readlink -f` probe, which stays authoritative for the jailbreak
        // shell's own view of the hidden root.
        let hiddenDocuments = hiddenResolution.documentsPath ?? ""
        let downloadsSetup = "set -eu; "
            + "valid_jbroot() { case \"$1\" in .jbroot-*) id=${1#.jbroot-}; case \"$id\" in \"\"|*[!A-Za-z0-9_-]*) return 1;; esac;; *) return 1;; esac; }; "
            + "valid_docs() { case \"$1\" in /var/mobile/Containers/Shared/AppGroup/.jbroot-*/var/mobile/Documents|/var/containers/Bundle/Application/.jbroot-*/var/mobile/Documents) return 0;; *) return 1;; esac; }; "
            + "D='\(hiddenDocuments)'; "
            + "if ! valid_docs \"$D\"; then "
            + "P=$(readlink -f /var/mobile/Documents); "
            + "case \"$P\" in "
            + "/rootfs/private/var/mobile/Containers/Shared/AppGroup/.jbroot-*/var/mobile/Documents) D=${P#/rootfs/private};; "
            + "/var/mobile/Containers/Shared/AppGroup/.jbroot-*/var/mobile/Documents) D=$P;; "
            + "/rootfs/private/var/containers/Bundle/Application/.jbroot-*/var/mobile/Documents) D=${P#/rootfs/private};; "
            + "/var/containers/Bundle/Application/.jbroot-*/var/mobile/Documents) D=$P;; "
            + "*) echo 'Refusing: Documents does not resolve into RootHide jbroot' >&2; exit 2;; esac; "
            + "fi; "
            + "[ -d \"$D\" ] || { echo 'Refusing: RootHide Documents is not a directory' >&2; exit 2; }; "
            + "J=${D%/var/mobile/Documents}; J=${J##*/}; valid_jbroot \"$J\" || { echo 'Refusing: invalid RootHide jbroot component' >&2; exit 2; }; "
            + "case \"$D\" in \"/var/mobile/Containers/Shared/AppGroup/$J/var/mobile/Documents\"|\"/var/containers/Bundle/Application/$J/var/mobile/Documents\") ;; *) echo 'Refusing: Documents path shape changed' >&2; exit 2;; esac; "
            + "if [ -L \"$D/Downloads\" ]; then echo 'Refusing: hidden Downloads is a symlink' >&2; exit 2; "
            + "elif [ -e \"$D/Downloads\" ]; then [ -d \"$D/Downloads\" ] || { echo 'Refusing: Downloads is not a directory' >&2; exit 2; }; "
            + "else mkdir \"$D/Downloads\"; fi; "
            + "[ -w \"$D/Downloads\" ] || { echo 'Hidden Downloads is not writable by the mobile user' >&2; exit 2; }"
        let downloadsResult = runDeviceShell(downloadsSetup, handle: handle, timeout: 15)
        guard downloadsResult.exitCode == 0 else {
            throw InstallError.shellFailed(downloadsResult.output.trimmingCharacters(in: .whitespacesAndNewlines))
        }

        progress(AppLocalized("Checking device-side build tools (no packages will be installed)…"))
        // Shared native tools run on iOS through minis-device. The v2 build
        // brings its own Alpine clang/make/perl/xz runtime, whereas v1 invokes
        // the shared Theos Makefiles directly from the device shell and may
        // need these additional host commands.
        let nativeToolNames = ["ld64", "ldid", "lipo", "strip", "tar", "cp", "cat", "chown", "ln", "rm", "readlink", "sha256sum"]
        let v1HostToolNames = ["clang", "clang++", "make", "otool", "perl", "bash", "lzma", "gzip",
                               "grep", "sed", "cut", "tr", "du", "rsync", "find", "mktemp", "id",
                               "mkdir", "touch", "dirname", "mv"]
        let rootModeToolNames = ["sudo"]
        var hostToolProbe = "set -eu; for tool in \(nativeToolNames.joined(separator: " ")); do "
            + "if ! command -v \"$tool\" >/dev/null 2>&1; then printf 'MISSING:%s\\n' \"$tool\"; fi; done; "
            + "for tool in \(v1HostToolNames.joined(separator: " ")); do "
            + "if ! command -v \"$tool\" >/dev/null 2>&1; then printf 'MISSING:v1/%s\\n' \"$tool\"; fi; done; "
            + "if ! command -v md5 >/dev/null 2>&1 && ! command -v md5sum >/dev/null 2>&1; then printf 'MISSING:v1/md5-or-md5sum\\n'; fi; "
            + "for tool in libtool sysctl codesign_allocate swiftc; do if ! command -v \"$tool\" >/dev/null 2>&1; then printf 'MISSING:v1-optional/%s\\n' \"$tool\"; fi; done; "
            + "for tool in head od; do if ! command -v \"$tool\" >/dev/null 2>&1; then printf 'MISSING:v1-finalpackage/%s\\n' \"$tool\"; fi; done; "
            + "for tool in \(rootModeToolNames.joined(separator: " ")); do "
            + "if ! command -v \"$tool\" >/dev/null 2>&1; then printf 'MISSING:root-mode/%s\\n' \"$tool\"; fi; done; "
            + "if ! command -v fauxsu >/dev/null 2>&1 && ! command -v fakeroot-ng >/dev/null 2>&1 "
            + "&& ! command -v fakeroot >/dev/null 2>&1; then printf 'MISSING:v1/fakeroot-wrapper\\n'; fi"
        let probeResult = runDeviceShell(hostToolProbe, handle: handle, timeout: 30)
        guard probeResult.exitCode == 0, !probeResult.timedOut else {
            throw InstallError.shellFailed(probeResult.output.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        let missingHostTools = probeResult.output
            .split(whereSeparator: { $0.isNewline })
            .compactMap { line -> String? in
                guard line.hasPrefix("MISSING:") else { return nil }
                return String(line.dropFirst("MISSING:".count))
            }

        guard Self.isRealDirectory(RootfsManager.shared.rootfsPath),
              Self.isRealDirectory(RootfsManager.shared.dataPath),
              Self.isRegularFile(RootfsManager.shared.rootfsPath.appendingPathComponent("meta.db")) else {
            throw InstallError.invalidPayload(AppLocalized("RootFS data/meta.db must be real directories/files, not symlinks"))
        }
        if pathExistsIncludingSymlink(rootHostURL) {
            guard isRealDirectory(rootHostURL) else {
                throw InstallError.invalidPayload(AppLocalized("RootFS /root is not a real directory"))
            }
        } else {
            try fm.createDirectory(at: rootHostURL, withIntermediateDirectories: false)
        }
        let transaction = UUID().uuidString
        let stage = rootHostURL.appendingPathComponent(".MinisDev.stage-\(transaction)", isDirectory: true)
        let backup = rootHostURL.appendingPathComponent(".MinisDev.rollback-\(transaction)", isDirectory: true)
        // Persist update intent from the start, even while the old managed
        // target is still in place and the backup path does not yet exist.
        // Otherwise an invalid-but-owned target could be mistaken for an
        // incomplete first install if the process dies during extraction.
        let intendedBackupName = replacingManaged && hasManagedMarker(at: targetHostURL)
            ? backup.lastPathComponent : nil
        // Persist the generated stage name before creating the directory. If
        // the process dies between mkdir and the first journal write, recovery
        // otherwise cannot distinguish this empty stage from user data.
        try Self.writeJournal(TransactionJournal(phase: .prepared, stageName: stage.lastPathComponent,
                                                 backupName: intendedBackupName, trashName: nil,
                                                 transactionId: transaction))
        try Self.reserveOwnedStage(at: stage, transactionId: transaction)
        var stageExists = true
        var oldMoved = false
        var committed = false
        defer {
            if oldMoved && !committed && !pathExistsIncludingSymlink(targetHostURL) {
                do {
                    // Never move the old tree back unless recovery intent is
                    // durable. If writing fails, leave the backup in place so
                    // the existing .oldMoved/.targetMoved journal can recover it.
                    try Self.writeJournal(TransactionJournal(phase: .rollbackTargetNeedsRegistration,
                                                              stageName: stageExists ? stage.lastPathComponent : nil,
                                                              backupName: backup.lastPathComponent,
                                                              trashName: nil, transactionId: transaction))
                    try fm.moveItem(at: backup, to: targetHostURL)
                    try RootfsManager.shared.registerManagedSubtreeInMetaDB(hostRoot: targetHostURL)
                    if stageExists {
                        try Self.removeOwnedStage(named: stage.lastPathComponent, transactionId: transaction)
                        stageExists = false
                    }
                    try Self.writeJournal(nil)
                } catch {
                    log.error("[MinisDev] deferred rollback remains journaled for recovery: \(error.localizedDescription)")
                }
            }
            if stageExists {
                do {
                    try Self.removeOwnedStage(named: stage.lastPathComponent, transactionId: transaction)
                    stageExists = false
                } catch {
                    log.error("[MinisDev] uncommitted stage cleanup remains journaled: \(error.localizedDescription)")
                }
            }
            if committed { try? fm.removeItem(at: backup) }
        }

        progress(AppLocalized("Extracting the verified MinisDev tar stream…"))
        let archivePath = DeviceShellExecutor.shellQuote(sourceURL.path)
        let stagePath = DeviceShellExecutor.shellQuote(stage.path)
        let innerTarURL = stage.appendingPathComponent(".MinisDev.payload.tar")
        // The archive digest is the trust anchor. The embedded manifest is
        // nevertheless required to account for every regular archive member,
        // and its MinisDev.tar row must agree with the independently pinned
        // inner digest below. README/checksum prose is never trusted.
        let listingComplete = "MINISDEV_LIST_COMPLETE"
        let membersURL = stage.appendingPathComponent(".MinisDev-archive-members")
        let membersPath = DeviceShellExecutor.shellQuote(membersURL.path)
        let listPayload = "set -eu; tar -tzf \(archivePath) > \(membersPath); printf '\\n\(listingComplete)\\n' >> \(membersPath); "
            + "echo \(listingComplete)"
        let listResult = runDeviceShell(listPayload, handle: handle, timeout: 600)
        guard listResult.exitCode == 0, !listResult.timedOut else {
            throw InstallError.shellFailed(listResult.output.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        guard listResult.output.trimmingCharacters(in: .whitespacesAndNewlines) == listingComplete,
              isRegularFile(membersURL),
              let listingBytes = try? Data(contentsOf: membersURL), listingBytes.count <= 16 * 1024 * 1024 else {
            throw InstallError.invalidPayload(AppLocalized("Legacy archive listing was incomplete; refusing extraction."))
        }
        let listing = String(decoding: listingBytes, as: UTF8.self)
        let listingLines = listing.split(whereSeparator: { $0.isNewline }).map(String.init)
        guard listingLines.last == listingComplete else {
            throw InstallError.invalidPayload(AppLocalized("Legacy archive listing was incomplete; refusing extraction."))
        }
        let members = Array(listingLines.dropLast())
        guard !members.isEmpty, members.count <= EnvironmentArchiveLimits.entries,
              members.allSatisfy({ path in
                  let trimmed = path.hasSuffix("/") ? String(path.dropLast()) : path
                  let parts = trimmed.split(separator: "/", omittingEmptySubsequences: true)
                  return !trimmed.isEmpty && !trimmed.hasPrefix("/") && !trimmed.contains("\\")
                      && !parts.contains("..") && !parts.contains(".") && !trimmed.contains("\0")
                      && !trimmed.contains("\n") && !trimmed.contains("\r")
                      && parts.first == "MinisDevOfflineKit"
              }),
              members.filter({ $0 == "MinisDevOfflineKit/SHA256SUMS" }).count == 1,
              members.filter({ $0 == "MinisDevOfflineKit/MinisDev.tar" }).count == 1 else {
            throw InstallError.invalidPayload(AppLocalized("Legacy kit archive paths or required checksum members are invalid."))
        }
        let innerTarPath = DeviceShellExecutor.shellQuote(innerTarURL.path)
        let wrapperURL = stage.appendingPathComponent(".MinisDev-verified-wrapper", isDirectory: true)
        let wrapperPath = DeviceShellExecutor.shellQuote(wrapperURL.path)
        try fm.createDirectory(at: wrapperURL, withIntermediateDirectories: false)
        let extractWrapper = "set -eu; tar -xzf \(archivePath) -C \(wrapperPath) --no-same-owner --no-same-permissions; "
            + "test -f \(wrapperPath)/MinisDevOfflineKit/MinisDev.tar; "
            + "test -f \(wrapperPath)/MinisDevOfflineKit/SHA256SUMS"
        let wrapperResult = runDeviceShell(extractWrapper, handle: handle, timeout: 2400)
        guard wrapperResult.exitCode == 0, !wrapperResult.timedOut else {
            throw InstallError.invalidPayload(AppLocalized("Could not safely stage the approved legacy wrapper."))
        }
        let sumsURL = wrapperURL.appendingPathComponent("MinisDevOfflineKit/SHA256SUMS")
        guard isRegularFile(sumsURL), isRegularFile(wrapperURL.appendingPathComponent("MinisDevOfflineKit/MinisDev.tar")),
              directoryByteSize(wrapperURL) <= legacyWrapperExpandedBytes else {
            throw InstallError.invalidPayload(AppLocalized("Legacy wrapper expanded contents exceed the safe staging limit."))
        }
        let sums = try String(contentsOf: sumsURL, encoding: .utf8)
        let rows = sums.split(whereSeparator: { $0.isNewline }).compactMap { line -> (String, String)? in
            let columns = line.split(omittingEmptySubsequences: true, whereSeparator: \.isWhitespace)
            guard columns.count == 2 else { return nil }
            let digest = String(columns[0]).lowercased()
            var name = String(columns[1])
            if name.hasPrefix("*") { name.removeFirst() }
            if !name.hasPrefix("MinisDevOfflineKit/") { name = "MinisDevOfflineKit/" + name }
            return (digest, name)
        }
        let expectedNames = Set(members.filter { !$0.hasSuffix("/") && $0 != "MinisDevOfflineKit/SHA256SUMS" }.map { String($0) })
        guard rows.count == expectedNames.count,
              Set(rows.map { $0.1 }) == expectedNames,
              Set(rows.map { $0.1 }).count == rows.count,
              rows.allSatisfy({ isSHA256($0.0) }),
              let innerRow = rows.first(where: { $0.1 == "MinisDevOfflineKit/MinisDev.tar" }),
              innerRow.0 == innerTarSHA256 else {
            throw InstallError.invalidPayload(AppLocalized("Legacy kit SHA256SUMS does not uniquely cover all archive files and the approved inner tar."))
        }
        guard !rows.contains(where: { $0.1.hasSuffix("/") }) else {
            throw InstallError.invalidPayload(AppLocalized("Legacy kit SHA256SUMS contains a directory entry."))
        }
        for (expected, archivePathName) in rows {
            guard archivePathName.hasPrefix("MinisDevOfflineKit/") else {
                throw InstallError.invalidPayload(AppLocalized("Legacy kit SHA256SUMS contains an unsafe member path."))
            }
            let relative = String(archivePathName.dropFirst("MinisDevOfflineKit/".count))
            let parts = relative.split(separator: "/", omittingEmptySubsequences: false)
            guard !relative.isEmpty, !relative.hasPrefix("/"), !relative.contains("\\"),
                  !parts.contains(where: { $0.isEmpty || $0 == ".." || $0 == "." }) else {
                throw InstallError.invalidPayload(AppLocalized("Legacy kit SHA256SUMS contains an unsafe member path."))
            }
            let memberURL = wrapperURL.appendingPathComponent("MinisDevOfflineKit", isDirectory: true)
                .appendingPathComponent(relative)
            guard isRegularFile(memberURL),
                  try sha256(of: memberURL, progress: { _ in }, isCancelled: { handle.isCancelled }) == expected else {
                throw InstallError.invalidPayload(AppLocalized("Legacy kit member did not match SHA256SUMS."))
            }
        }
        let stagedInnerTar = wrapperURL.appendingPathComponent("MinisDevOfflineKit/MinisDev.tar")
        guard isRegularFile(stagedInnerTar) else {
            throw InstallError.invalidPayload(AppLocalized("Legacy inner tar is not a regular file."))
        }
        try fm.moveItem(at: stagedInnerTar, to: innerTarURL)
        try fm.removeItem(at: wrapperURL)
        try? fm.removeItem(at: membersURL)
        let innerAttrs = try fm.attributesOfItem(atPath: innerTarURL.path)
        let innerSize = (innerAttrs[.size] as? NSNumber)?.int64Value ?? -1
        guard innerSize == innerTarByteCount,
              try sha256(of: innerTarURL, progress: { _ in }, isCancelled: { handle.isCancelled }) == innerTarSHA256 else {
            throw InstallError.invalidPayload(AppLocalized("inner MinisDev.tar checksum/size mismatch"))
        }
        let innerListingComplete = "MINISDEV_INNER_LIST_COMPLETE"
        let innerMembersURL = stage.appendingPathComponent(".MinisDev-inner-members")
        let innerMembersPath = DeviceShellExecutor.shellQuote(innerMembersURL.path)
        let innerList = runDeviceShell("tar -tf \(innerTarPath) > \(innerMembersPath); printf '\\n\(innerListingComplete)\\n' >> \(innerMembersPath); echo \(innerListingComplete)",
                                       handle: handle, timeout: 300)
        guard innerList.exitCode == 0, !innerList.timedOut else {
            throw InstallError.invalidPayload(AppLocalized("Could not safely inspect the inner MinisDev.tar."))
        }
        guard innerList.output.trimmingCharacters(in: .whitespacesAndNewlines) == innerListingComplete,
              isRegularFile(innerMembersURL),
              let innerListingBytes = try? Data(contentsOf: innerMembersURL),
              innerListingBytes.count <= 16 * 1024 * 1024 else {
            throw InstallError.invalidPayload(AppLocalized("Inner archive listing was incomplete; refusing extraction."))
        }
        let innerLines = String(decoding: innerListingBytes, as: UTF8.self)
            .split(whereSeparator: { $0.isNewline }).map(String.init)
        guard innerLines.last == innerListingComplete else {
            throw InstallError.invalidPayload(AppLocalized("Inner archive listing was incomplete; refusing extraction."))
        }
        let innerMembers = Array(innerLines.dropLast())
        guard !innerMembers.isEmpty, innerMembers.count <= EnvironmentArchiveLimits.entries,
              innerMembers.allSatisfy({ path in
                  let trimmed = path.hasSuffix("/") ? String(path.dropLast()) : path
                  let parts = trimmed.split(separator: "/", omittingEmptySubsequences: false)
                  return trimmed.hasPrefix("MinisDev/") && !trimmed.hasPrefix("/")
                      && !trimmed.contains("\\") && !trimmed.contains("\0")
                      && !trimmed.contains("\n") && !trimmed.contains("\r")
                      && !parts.contains("..") && !parts.contains(".")
                      && !parts.contains(where: { $0.isEmpty })
              }) else {
            throw InstallError.invalidPayload(AppLocalized("Inner archive must contain exactly one safe MinisDev/ tree."))
        }
        try? fm.removeItem(at: innerMembersURL)
        progress(AppLocalized("Inner MinisDev.tar SHA-256 verified; extracting files…"))
        let expandPayload = "set -eu; tar -xf \(innerTarPath) -C \(stagePath) --strip-components=1; rm -f -- \(innerTarPath); "
            + "test -x \(stagePath)/v1/build-project.sh; "
            + "test -f \(stagePath)/v2/build-v2.py; "
            + "test -L \(stagePath)/theos; test \"$(readlink \(stagePath)/theos)\" = shared/theos"
        let expandResult = runDeviceShell(expandPayload, handle: handle, timeout: 2400)
        guard expandResult.exitCode == 0, !expandResult.timedOut else {
            throw InstallError.shellFailed(expandResult.output.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        stageExists = true

        progress(AppLocalized("Verifying build toolchain and entry points…"))
        let requiredFiles = ["v1/build-project.sh", "v2/build-v2.py", "v2/toolchain.tar.gz",
                             "shared/theos/makefiles/common.mk", "shared/theos/sdks/iPhoneOS16.4.sdk"]
        for relative in requiredFiles where !fm.fileExists(atPath: stage.appendingPathComponent(relative).path) {
            throw InstallError.invalidPayload(String(format: AppLocalized("missing %@"), relative))
        }
        let toolchain = stage.appendingPathComponent("v2/toolchain.tar.gz")
        let toolchainSize = (try fm.attributesOfItem(atPath: toolchain.path)[.size] as? NSNumber)?.int64Value ?? -1
        guard toolchainSize == expectedToolchainBytes,
              try sha256(of: toolchain, progress: { _ in }, isCancelled: { handle.isCancelled }) == toolchainSHA256 else {
            throw InstallError.invalidPayload(AppLocalized("v2 toolchain checksum mismatch"))
        }
        guard (try? fm.destinationOfSymbolicLink(atPath: stage.appendingPathComponent("theos").path)) == "shared/theos",
              (try? fm.destinationOfSymbolicLink(atPath: stage.appendingPathComponent("build-project.sh").path)) == "v1/build-project.sh" else {
            throw InstallError.invalidPayload(AppLocalized("compatibility symlinks do not match"))
        }

        progress(AppLocalized("Adapting v2 to use the RootFS-local Theos and dynamic RootHide output…"))
        try adaptV2EntryPoint(at: stage.appendingPathComponent("v2/build-v2.py"),
                              hiddenDocuments: hiddenDocuments)
        try writeRootfsIntegrationGuide(at: stage)

        let marker = InstallMarker(schema: 1, markerId: Self.markerId, archiveSHA256: archiveSHA256,
                                   toolchainSHA256: toolchainSHA256,
                                   missingHostTools: missingHostTools, installedAt: Date())
        try JSONEncoder().encode(marker).write(to: stage.appendingPathComponent(markerName), options: .atomic)

        progress(AppLocalized("Registering executable and symlink metadata in RootFS…"))
        if pathExistsIncludingSymlink(targetHostURL) {
            guard replacingManaged, hasManagedMarker(at: targetHostURL) else { throw InstallError.targetConflict }
            try Self.writeJournal(TransactionJournal(phase: .prepared, stageName: stage.lastPathComponent,
                                                     backupName: backup.lastPathComponent, trashName: nil,
                                                     transactionId: transaction))
            // Make target deletion and its fakefs index removal one ordered
            // operation: if sqlite cleanup fails, the original tree stays put.
            guard RootfsManager.shared.removeFakefsPath(guestPath) else {
                throw InstallError.metadata(AppLocalized("Could not clear current target metadata before replacement"))
            }
            try fm.moveItem(at: targetHostURL, to: backup)
            oldMoved = true
            try Self.writeJournal(TransactionJournal(phase: .oldMoved, stageName: stage.lastPathComponent,
                                                     backupName: backup.lastPathComponent, trashName: nil,
                                                     transactionId: transaction))
        } else {
            try Self.writeJournal(TransactionJournal(phase: .prepared, stageName: stage.lastPathComponent,
                                                     backupName: nil, trashName: nil,
                                                     transactionId: transaction))
        }
        try fm.moveItem(at: stage, to: targetHostURL)
        stageExists = false
        try Self.removeOwnedStageMarkerIfPresent(in: targetHostURL, transactionId: transaction)
        try Self.writeJournal(TransactionJournal(phase: .targetMoved, stageName: nil,
                                                 backupName: oldMoved ? backup.lastPathComponent : nil,
                                                 trashName: nil, transactionId: transaction))
        do {
            try RootfsManager.shared.registerManagedSubtreeInMetaDB(hostRoot: targetHostURL)
        } catch {
            do {
                // Do not physically remove the new target until its fakefs
                // rows were deleted transactionally. If this fails, retain
                // both physical trees and the .targetMoved journal for recovery.
                guard RootfsManager.shared.removeFakefsPath(guestPath) else {
                    throw InstallError.metadata(AppLocalized("Could not clear failed target fakefs metadata"))
                }
                try fm.removeItem(at: targetHostURL)
                if oldMoved {
                    // Persist rollback intent before consuming the backup path.
                    try Self.writeJournal(TransactionJournal(phase: .rollbackTargetNeedsRegistration,
                                                              stageName: nil, backupName: backup.lastPathComponent,
                                                              trashName: nil, transactionId: transaction))
                    try fm.moveItem(at: backup, to: targetHostURL)
                    try RootfsManager.shared.registerManagedSubtreeInMetaDB(hostRoot: targetHostURL)
                }
                try Self.writeJournal(nil)
            } catch let rollbackError {
                log.error("[MinisDev] metadata failure rollback remains journaled: \(rollbackError.localizedDescription)")
            }
            throw InstallError.metadata(error.localizedDescription)
        }
        try Self.writeJournal(TransactionJournal(phase: .registered, stageName: nil,
                                                 backupName: oldMoved ? backup.lastPathComponent : nil,
                                                 trashName: nil, transactionId: transaction))
        committed = true
        try Self.writeJournal(nil)
        log.info("[MinisDev] deployed verified kit \(archiveSHA256.prefix(12)) to \(guestPath); missingHostTools=\(missingHostTools)")
    }

    static func remove() throws {
        defer { invalidateAgentCapabilitySnapshot() }
        defer { invalidateRootHideDocumentsScan() }
        operationLock.lock(); defer { operationLock.unlock() }
        try RootfsManager.shared.withLifecycleLock {
            try removeWhileHoldingLifecycleLock()
        }
    }

    // MARK: - Generic environment deployment (T-minisdev-generic-archive)
    //
    // Separate from `install(from:replacingManaged:...)` on purpose. The pinned
    // path verifies a KNOWN archive by SHA-256; this one cannot (the content is
    // the user's), so it compensates with structural checks and never claims the
    // same provenance. Both share the same staging → atomic swap → fakefs
    // registration transaction, so an interrupted generic deploy recovers
    // through the exact same journal logic.

    /// Deploy a user-provided environment archive.
    ///
    /// - Parameters:
    ///   - sourceURL: a regular file, already copied out of Files/the network
    ///     into app storage by the caller (never a security-scoped URL).
    ///   - replacingManaged: true only when the user confirmed replacing a
    ///     managed copy.
    @discardableResult
    static func installGenericEnvironment(
        from sourceURL: URL,
        replacingManaged: Bool,
        handle: DeviceShellProcessHandle,
        progress: @escaping (String) -> Void
    ) throws -> EnvironmentArchiveFormat {
        defer { invalidateAgentCapabilitySnapshot() }
        defer { invalidateRootHideDocumentsScan() }
        operationLock.lock(); defer { operationLock.unlock() }
        return try RootfsManager.shared.withLifecycleLock {
            try installGenericEnvironmentWhileLocked(from: sourceURL,
                                                     replacingManaged: replacingManaged,
                                                     handle: handle,
                                                     progress: progress)
        }
    }

    private static func installGenericEnvironmentWhileLocked(
        from sourceURL: URL,
        replacingManaged: Bool,
        handle: DeviceShellProcessHandle,
        progress: @escaping (String) -> Void
    ) throws -> EnvironmentArchiveFormat {
        guard !ISHKernel.shared.isBooted, !RootfsManager.shared.didResetWhileBooted else {
            throw InstallError.kernelAlreadyBooted
        }
        guard RootfsManager.shared.hasSafeBackingStore(), isRealDirectory(rootHostURL) else {
            throw InstallError.invalidPayload(AppLocalized("RootFS backing store is missing or contains a symlinked directory"))
        }
        recoverInterruptedOperations()
        guard RootfsManager.shared.isInstalled else { throw InstallError.rootfsMissing }
        guard isRegularFile(sourceURL), !isSymlink(sourceURL) else {
            throw InstallError.invalidPayload(AppLocalized("Selected archive is not a regular file."))
        }

        guard let sourceDigest = try? sha256(of: sourceURL, progress: { _ in }, isCancelled: { handle.isCancelled }),
              isApprovedGenericSourceDigest(sourceDigest) else {
            throw InstallError.invalidPayload(AppLocalized("This generic archive digest is not approved for MinisDev deployment."))
        }

        // The RootHide copy blocks this the same way it blocks the pinned kit:
        // two MinisDev trees would silently diverge.
        let hiddenResolution = rootHideDocumentsResolution()
        switch rootHideDocumentsState(resolution: hiddenResolution) {
        case .absent:
            break
        case .unavailable(let reason):
            throw InstallError.invalidPayload(String(format: AppLocalized("Could not verify the active RootHide Documents path: %@"), reason))
        case .installed, .legacy, .conflict:
            throw InstallError.targetConflict
        }

        switch state() {
        case .installed:
            guard replacingManaged else { throw InstallError.targetConflict }
        case .absent:
            break
        case .unmanagedConflict:
            throw InstallError.targetConflict
        case .invalidManaged(let reason):
            guard replacingManaged else { throw InstallError.invalidPayload(reason) }
        }

        let format = detectEnvironmentArchiveFormat(sourceURL)
        // Refuse before doing any work, with a message that tells the user what
        // to do differently — not a generic "invalid archive".
        if format == .rar {
            throw InstallError.unsupportedEnvironmentArchive(
                AppLocalized("RAR archives are not supported. Extract the environment and re-export it as a ZIP or a .tar.gz, then choose that file."))
        }
        guard format.isSupported else {
            throw InstallError.unsupportedEnvironmentArchive(
                AppLocalized("This file is not a recognised environment archive. Supported formats are ZIP, TAR, TAR.GZ/.TGZ and TAR.XZ."))
        }

        let fm = FileManager.default
        // Free-space preflight. The expanded size is unknown before listing, so
        // this uses the archive size as a floor and the limits as a ceiling,
        // then re-checks after extraction.
        let sourceSize = (try fm.attributesOfItem(atPath: sourceURL.path)[.size] as? NSNumber)?.int64Value ?? 0
        let free = ((try? fm.attributesOfFileSystem(forPath: RootfsManager.shared.dataPath.path)[.systemFreeSize]) as? NSNumber)?.int64Value ?? 0
        let floor = sourceSize * 2 + 128 * 1024 * 1024
        guard free >= floor else {
            throw InstallError.noSpace(required: floor, available: free)
        }

        let transaction = UUID().uuidString
        let stage = rootHostURL.appendingPathComponent(".MinisDev.stage-\(transaction)", isDirectory: true)
        let backup = rootHostURL.appendingPathComponent(".MinisDev.rollback-\(transaction)", isDirectory: true)
        let intendedBackupName = replacingManaged && hasManagedMarker(at: targetHostURL)
            ? backup.lastPathComponent : nil
        try Self.writeJournal(TransactionJournal(phase: .prepared, stageName: stage.lastPathComponent,
                                                 backupName: intendedBackupName, trashName: nil,
                                                 transactionId: transaction))
        try Self.reserveOwnedStage(at: stage, transactionId: transaction)
        var stageExists = true
        var oldMoved = false
        var committed = false
        defer {
            if oldMoved && !committed && !pathExistsIncludingSymlink(targetHostURL) {
                do {
                    try Self.writeJournal(TransactionJournal(phase: .rollbackTargetNeedsRegistration,
                                                              stageName: stageExists ? stage.lastPathComponent : nil,
                                                              backupName: backup.lastPathComponent,
                                                              trashName: nil, transactionId: transaction))
                    try fm.moveItem(at: backup, to: targetHostURL)
                    try RootfsManager.shared.registerManagedSubtreeInMetaDB(hostRoot: targetHostURL)
                    if stageExists {
                        try Self.removeOwnedStage(named: stage.lastPathComponent, transactionId: transaction)
                        stageExists = false
                    }
                    try Self.writeJournal(nil)
                } catch {
                    log.error("[MinisDev] deferred generic rollback remains journaled: \(error.localizedDescription)")
                }
            }
            if stageExists {
                do {
                    try Self.removeOwnedStage(named: stage.lastPathComponent, transactionId: transaction)
                    stageExists = false
                } catch {
                    log.error("[MinisDev] uncommitted generic stage cleanup remains journaled: \(error.localizedDescription)")
                }
            }
            if committed { try? fm.removeItem(at: backup) }
        }

        // Extraction.
        if format == .zip {
            // In-app path: no device shell needed, and the same ZIP reader the
            // pinned kit uses. `extractGenericZip` re-applies the traversal
            // checks because it does not use the pinned single-member rules.
            progress(AppLocalized("Unpacking the environment ZIP…"))
            try extractGenericZip(sourceURL, into: stage)
        } else {
            // TAR / TAR.GZ / TAR.XZ through the device shell, with a listing
            // pass first. `xz` is probed rather than assumed.
            try extractEnvironmentArchiveViaDeviceShell(sourceURL, format: format, into: stage,
                                                        handle: handle, progress: progress)
        }

        // Locate the real tree root (top level, or one wrapper directory).
        let root = try locateBuildEnvironmentRoot(in: stage)
        if root.standardizedFileURL != stage.standardizedFileURL {
            // Move the wrapper's contents up one level so the deployed layout
            // is identical no matter how the archive was packed.
            try flattenEnvironmentRoot(root, into: stage)
        }
        guard isRealDirectory(stage.appendingPathComponent("shared/theos/sdks/iPhoneOS16.4.sdk")),
              isRegularFile(stage.appendingPathComponent("v2/build-tipa.py")) else {
            throw InstallError.invalidPayload(AppLocalized("Approved flat v3 environment is missing its iPhoneOS16.4 SDK or v2/build-tipa.py."))
        }
        try verifyExpandedTreeLimits(at: stage)
        let expanded = directoryByteSize(stage)
        let remainingFree = ((try? fm.attributesOfFileSystem(forPath: RootfsManager.shared.dataPath.path)[.systemFreeSize]) as? NSNumber)?.int64Value ?? 0
        let needed = expanded + (targetExistsAsManaged ? expanded : 0) + 64 * 1024 * 1024
        guard remainingFree >= needed else {
            throw InstallError.noSpace(required: needed, available: remainingFree)
        }

        progress(AppLocalized("Writing the environment marker…"))
        try writeGenericInstallMarker(at: stage, format: format, digest: sourceDigest,
                                      sourceName: sourceURL.lastPathComponent,
                                      hiddenDocuments: hiddenResolution.documentsPath ?? "")
        // Hand the user a note about what this copy is, next to the tree.
        try writeRootfsIntegrationGuide(at: stage)

        progress(AppLocalized("Registering the environment in the RootFS…"))
        if pathExistsIncludingSymlink(targetHostURL) {
            guard replacingManaged, hasManagedMarker(at: targetHostURL) else { throw InstallError.targetConflict }
            try Self.writeJournal(TransactionJournal(phase: .prepared, stageName: stage.lastPathComponent,
                                                     backupName: backup.lastPathComponent, trashName: nil,
                                                     transactionId: transaction))
            guard RootfsManager.shared.removeFakefsPath(guestPath) else {
                throw InstallError.metadata(AppLocalized("Could not clear current target metadata before replacement"))
            }
            try fm.moveItem(at: targetHostURL, to: backup)
            oldMoved = true
            try Self.writeJournal(TransactionJournal(phase: .oldMoved, stageName: stage.lastPathComponent,
                                                     backupName: backup.lastPathComponent, trashName: nil,
                                                     transactionId: transaction))
        } else {
            try Self.writeJournal(TransactionJournal(phase: .prepared, stageName: stage.lastPathComponent,
                                                     backupName: nil, trashName: nil,
                                                     transactionId: transaction))
        }
        try fm.moveItem(at: stage, to: targetHostURL)
        stageExists = false
        try Self.removeOwnedStageMarkerIfPresent(in: targetHostURL, transactionId: transaction)
        try Self.writeJournal(TransactionJournal(phase: .targetMoved, stageName: nil,
                                                 backupName: oldMoved ? backup.lastPathComponent : nil,
                                                 trashName: nil, transactionId: transaction))
        do {
            try RootfsManager.shared.registerManagedSubtreeInMetaDB(hostRoot: targetHostURL)
        } catch {
            do {
                guard RootfsManager.shared.removeFakefsPath(guestPath) else {
                    throw InstallError.metadata(AppLocalized("Could not clear failed target fakefs metadata"))
                }
                try fm.removeItem(at: targetHostURL)
                if oldMoved {
                    try Self.writeJournal(TransactionJournal(phase: .rollbackTargetNeedsRegistration,
                                                              stageName: nil, backupName: backup.lastPathComponent,
                                                              trashName: nil, transactionId: transaction))
                    try fm.moveItem(at: backup, to: targetHostURL)
                    try RootfsManager.shared.registerManagedSubtreeInMetaDB(hostRoot: targetHostURL)
                }
                try Self.writeJournal(nil)
            } catch let rollbackError {
                log.error("[MinisDev] generic metadata failure rollback remains journaled: \(rollbackError.localizedDescription)")
            }
            throw InstallError.metadata(error.localizedDescription)
        }
        try Self.writeJournal(TransactionJournal(phase: .registered, stageName: nil,
                                                 backupName: oldMoved ? backup.lastPathComponent : nil,
                                                 trashName: nil, transactionId: transaction))
        committed = true
        try Self.writeJournal(nil)
        log.info("[MinisDev] deployed generic environment (\(format.rawValue)) to \(guestPath)")
        return format
    }

    /// Extract a general ZIP with the same reader but without the pinned-kit
    /// assumptions (no single-member requirement, no fixed size).
    private static func extractGenericZip(_ sourceURL: URL, into stage: URL) throws {
        guard let archive = ZIPArchive(url: sourceURL) else {
            throw InstallError.invalidPayload(AppLocalized("Could not open the selected ZIP archive."))
        }
        let fm = FileManager.default
        guard archive.entries.count <= EnvironmentArchiveLimits.entries else {
            throw InstallError.invalidPayload(AppLocalized("The archive contains too many entries."))
        }
        var total: Int64 = 0
        let rootPath = stage.standardizedFileURL.path
        for entry in archive.entries {
            let parts = entry.path.split(separator: "/", omittingEmptySubsequences: true)
            guard !entry.path.hasPrefix("/"), !parts.contains(".."), !parts.contains("."),
                  !entry.path.contains("\0") else {
                throw InstallError.invalidPayload(String(format: AppLocalized("The archive contains an unsafe path: %@"), entry.path))
            }
            let destination = stage.appendingPathComponent(entry.path).standardizedFileURL
            guard destination.path == rootPath || destination.path.hasPrefix(rootPath + "/") else {
                throw InstallError.invalidPayload(String(format: AppLocalized("The archive contains an unsafe path: %@"), entry.path))
            }
            // Only regular files and directories. A ZIP entry marked as a
            // symlink is skipped rather than materialised: a link written by
            // the archive could still be swapped for an escape afterwards, and
            // the build-environment layout needs none.
            if entry.isDirectory {
                try fm.createDirectory(at: destination, withIntermediateDirectories: true)
                continue
            }
            guard entry.unixMode == 0 || (entry.unixMode & UInt32(S_IFMT)) == UInt32(S_IFREG) else {
                continue
            }
            guard Int64(entry.uncompressedSize) <= EnvironmentArchiveLimits.singleEntryBytes else {
                throw InstallError.invalidPayload(AppLocalized("An entry in the archive is larger than the allowed size."))
            }
            total += Int64(entry.uncompressedSize)
            guard total <= EnvironmentArchiveLimits.expandedBytes else {
                throw InstallError.invalidPayload(AppLocalized("The archive expands to more than the allowed size."))
            }
            try fm.createDirectory(at: destination.deletingLastPathComponent(),
                                   withIntermediateDirectories: true)
            if pathExistsIncludingSymlink(destination) {
                throw InstallError.invalidPayload(String(format: AppLocalized("The archive contains an unsafe path: %@"), entry.path))
            }
            try archive.extractFile(for: entry, to: destination,
                                    ceiling: Int(EnvironmentArchiveLimits.singleEntryBytes))
        }
    }

    /// Move a single wrapper directory's contents to the staging root.
    private static func flattenEnvironmentRoot(_ root: URL, into stage: URL) throws {
        let fm = FileManager.default
        let children = try fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil,
                                                 options: [])
        for child in children {
            let destination = stage.appendingPathComponent(child.lastPathComponent)
            if pathExistsIncludingSymlink(destination) {
                throw InstallError.invalidPayload(AppLocalized("The archive contains conflicting entries."))
            }
            try fm.moveItem(at: child, to: destination)
        }
        try? fm.removeItem(at: root)
    }

    /// Byte total of a directory tree, used for the post-extraction space check.
    private static func directoryByteSize(_ root: URL) -> Int64 {
        var total: Int64 = 0
        if let enumerator = FileManager.default.enumerator(at: root,
                                                           includingPropertiesForKeys: [.fileSizeKey]) {
            for case let url as URL in enumerator {
                var info = stat()
                guard lstat(url.path, &info) == 0,
                      (info.st_mode & mode_t(S_IFMT)) == mode_t(S_IFREG) else { continue }
                total += Int64(info.st_size)
            }
        }
        return total
    }

    private static var targetExistsAsManaged: Bool {
        pathExistsIncludingSymlink(targetHostURL)
    }

    /// Marker for a generic deploy.
    ///
    /// It deliberately carries a DIFFERENT `archiveSHA256` than the pinned kit:
    /// that field is what `state()` and the RootHide fingerprint compare, so a
    /// generic tree must not be able to pass as the pinned kit. `.generic`
    /// makes that explicit in the marker itself.
    private static func writeGenericInstallMarker(at stage: URL,
                                                 format: EnvironmentArchiveFormat,
                                                 digest: String,
                                                 sourceName: String,
                                                 hiddenDocuments: String) throws {
        let marker = GenericInstallMarker(
            schema: 1,
            markerId: Self.genericMarkerId,
            archiveSHA256: digest,
            format: format.rawValue,
            sourceName: sourceName,
            hiddenDocuments: hiddenDocuments,
            installedAt: Date()
        )
        try JSONEncoder().encode(marker).write(to: stage.appendingPathComponent(genericMarkerName),
                                               options: .atomic)
    }

    /// The generic marker, kept separate from `markerName` so the pinned-kit
    /// checks can never accidentally accept it.
    struct GenericInstallMarker: Codable {
        let schema: Int
        let markerId: String
        let archiveSHA256: String
        let format: String
        let sourceName: String
        let hiddenDocuments: String
        let installedAt: Date
    }

    private static func removeWhileHoldingLifecycleLock() throws {
        guard !ISHKernel.shared.isBooted, !RootfsManager.shared.didResetWhileBooted else {
            throw InstallError.kernelAlreadyBooted
        }
        guard RootfsManager.shared.hasSafeBackingStore(), isRealDirectory(rootHostURL) else {
            throw InstallError.invalidPayload(AppLocalized("RootFS backing store is missing or contains a symlinked directory"))
        }
        recoverInterruptedOperations()
        switch state() {
        case .installed, .invalidManaged: break
        default: throw InstallError.notManaged
        }
        let fm = FileManager.default
        let trash = rootHostURL.appendingPathComponent(".MinisDev.remove-\(UUID().uuidString)", isDirectory: true)
        let transaction = UUID().uuidString
        try Self.writeJournal(TransactionJournal(phase: .removePending, stageName: nil,
                                                 backupName: nil, trashName: trash.lastPathComponent,
                                                 transactionId: transaction))
        guard RootfsManager.shared.removeFakefsPath(guestPath) else {
            try? Self.writeJournal(nil)
            throw InstallError.metadata(AppLocalized("Could not clear fakefs metadata before removing the managed tree"))
        }
        try fm.moveItem(at: targetHostURL, to: trash)
        do {
            try fm.removeItem(at: trash)
            try Self.writeJournal(nil)
            log.info("[MinisDev] removed managed environment")
        } catch {
            do {
                try fm.moveItem(at: trash, to: targetHostURL)
                try RootfsManager.shared.registerManagedSubtreeInMetaDB(hostRoot: targetHostURL)
                try? Self.writeJournal(nil)
            } catch {
                // Tell startup recovery that the user-requested removal did not
                // complete but the managed target was restored. Re-register it
                // on next launch; do NOT leave removePending or recovery would
                // finish deleting the restored environment.
                try? Self.writeJournal(TransactionJournal(phase: .removeRollbackPending, stageName: nil,
                                                         backupName: nil, trashName: trash.lastPathComponent,
                                                         transactionId: UUID().uuidString))
            }
            throw error
        }
    }

    static func sha256(of url: URL,
                       progress: (Int64) -> Void,
                       isCancelled: () -> Bool = { false }) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        var total: Int64 = 0
        while let data = try handle.read(upToCount: 1024 * 1024), !data.isEmpty {
            guard !isCancelled() else { throw InstallError.cancelled }
            hasher.update(data: data)
            total += Int64(data.count)
            progress(total)
        }
        return Data(hasher.finalize()).map { String(format: "%02x", $0) }.joined()
    }

    /// Render a verified absolute path as a single-quoted Python literal. The
    /// value was already validated to the strict jbroot shape, so this only
    /// guards the quoting when a future path shape ever adds a character.
    private static func pythonStringLiteral(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "\\", with: "\\\\")
                 .replacingOccurrences(of: "'", with: "\\'") + "'"
    }

    private static func isSymlink(_ url: URL) -> Bool {
        var info = stat()
        guard lstat(url.path, &info) == 0 else { return false }
        return (info.st_mode & mode_t(S_IFMT)) == mode_t(S_IFLNK)
    }

    private static func pathExistsIncludingSymlink(_ url: URL) -> Bool {
        var info = stat()
        return lstat(url.path, &info) == 0
    }

    private static func isRealDirectory(_ url: URL) -> Bool {
        var info = stat()
        guard lstat(url.path, &info) == 0 else { return false }
        return (info.st_mode & mode_t(S_IFMT)) == mode_t(S_IFDIR)
    }

    private static func isRegularFile(_ url: URL) -> Bool {
        var info = stat()
        guard lstat(url.path, &info) == 0 else { return false }
        return (info.st_mode & mode_t(S_IFMT)) == mode_t(S_IFREG)
    }

    private static func isSHA256(_ value: String) -> Bool {
        value.count == 64 && value.unicodeScalars.allSatisfy {
            (48...57).contains($0.value) || (97...102).contains($0.value)
        }
    }

    private static func runDeviceShell(_ command: String,
                                       handle: DeviceShellProcessHandle,
                                       timeout: TimeInterval) -> DeviceShellExecutor.Result {
        DeviceShellExecutor.run(command, timeout: timeout, handle: handle,
                                onLine: { _ in }, onPartial: { _ in },
                                useRootPersona: false)
    }

    /// Adapt the exact, checksum-pinned kit's v2 entry point. The source kit
    /// currently fetches `shared/theos` from a second copy in RootHide
    /// Documents. Here that Theos already lives in this RootFS at
    /// `/root/MinisDev/shared/theos`; only final `.deb` delivery remains on the
    /// active RootHide `Downloads` path. Exact single-occurrence replacements
    /// make archive/version drift fail closed instead of silently deploying a
    /// partially adapted environment.
    private static func adaptV2EntryPoint(at url: URL, hiddenDocuments: String) throws {
        var source = try String(contentsOf: url, encoding: .utf8)
        // The generated script may not repeat what this process already
        // verified: it must receive the same directory the deployment was gated
        // on, and refuse anything that is not that exact shape.
        // Reuses the already-localized key so this hardening needs no new
        // catalog entry: the failure means the path-discovery step produced a
        // value that is not an active jbroot Documents directory.
        guard hiddenDocuments.isEmpty
                || rootHideDocumentsPath(fromResolvedPath: hiddenDocuments) == hiddenDocuments else {
            throw InstallError.invalidPayload(AppLocalized("Active Documents does not resolve to a RootHide jbroot."))
        }
        guard source.components(separatedBy: "import re\n").count == 2 else {
            throw InstallError.invalidPayload(AppLocalized("unexpected v2 script imports"))
        }
        source = source.replacingOccurrences(of: "import re\n", with: "import re\nimport shutil\n")

        let obsoleteDeviceRootOption = """
        p.add_argument('--device-root', default='/var/mobile/Documents/MinisDev',
                       help='compatibility path; environment name is resolved under the active RootHide jbroot')
        """
        guard source.components(separatedBy: obsoleteDeviceRootOption).count == 2 else {
            throw InstallError.invalidPayload(AppLocalized("v2 legacy device-root option was not recognized"))
        }
        source = source.replacingOccurrences(of: obsoleteDeviceRootOption, with: "")

        let begin = "requested = Path(a.device_root)\n"
        let end = "def transfer_path(path):\n"
        guard let startRange = source.range(of: begin),
              let endRange = source.range(of: end, range: startRange.lowerBound..<source.endIndex) else {
            throw InstallError.invalidPayload(AppLocalized("v2 path-discovery block was not recognized"))
        }
        let replacement = #"""
        rootfs_environment = Path(__file__).resolve().parent.parent
        local_theos = (rootfs_environment / 'shared' / 'theos').resolve(strict=True)
        if not (local_theos / 'makefiles/common.mk').is_file():
            p.error('RootFS-local Theos/SDK is missing; redeploy MinisDev from Rootfs Management.')
        root_hide_documents_shape = re.compile(r'/var/(?:mobile/Containers/Shared/AppGroup|containers/Bundle/Application)/\.jbroot-[A-Za-z0-9_-]+/var/mobile/Documents')
        # Pinned at deployment time from the path the app verified; the shell
        # still re-validates the shape and the directory itself.
        provided_hidden_docs = '__MINIS_PINNED_HIDDEN_DOCS__'
        if provided_hidden_docs and not root_hide_documents_shape.fullmatch(provided_hidden_docs):
            p.error('Pinned RootHide Documents path is not an active jbroot Documents directory')
        ordinary_docs = Path('/var/mobile/Documents').resolve()
        system_docs = Path('/rootfs/private/var/mobile/Documents')
        for label, path in (('project', project), ('scratch parent', output_parent)):
            if path is None:
                continue
            if path == ordinary_docs or ordinary_docs in path.parents or path == system_docs or system_docs in path.parents:
                p.error(f'{label} must not be inside ordinary system Documents: {path}')
        device_linux_root = subprocess.run(
            ['minis-device', 'set -eu; printf "%s\\n" "$LINUX_ROOT"'],
            check=True, capture_output=True, text=True).stdout.strip()
        if not re.fullmatch(r'(/private)?/var/mobile/Containers/Data/Application/[^/]+/Documents/alpine-rootfs/data', device_linux_root):
            p.error('Could not resolve the active Minis RootFS backing path on the device.')
        phone_root = device_linux_root + '/root/MinisDev'
        phone_theos = phone_root + '/shared/theos'
        hidden_docs_env = shlex.quote('__MINIS_PINNED_HIDDEN_DOCS__')
        resolver = ('valid_jbroot() { case "$1" in .jbroot-*) id=${1#.jbroot-}; case "$id" in ""|*[!A-Za-z0-9_-]*) return 1;; esac;; *) return 1;; esac; }; '
                    'valid_docs() { case "$1" in /var/mobile/Containers/Shared/AppGroup/.jbroot-*/var/mobile/Documents|/var/containers/Bundle/Application/.jbroot-*/var/mobile/Documents) return 0;; *) return 1;; esac; }; '
                    'D=' + hidden_docs_env + '; '
                    'if ! valid_docs "$D"; then '
                    'P=$(readlink -f /var/mobile/Documents); '
                    'case "$P" in '
                    '/rootfs/private/var/mobile/Containers/Shared/AppGroup/.jbroot-*/var/mobile/Documents) D=${P#/rootfs/private};; '
                    '/var/mobile/Containers/Shared/AppGroup/.jbroot-*/var/mobile/Documents) D=$P;; '
                    '/rootfs/private/var/containers/Bundle/Application/.jbroot-*/var/mobile/Documents) D=${P#/rootfs/private};; '
                    '/var/containers/Bundle/Application/.jbroot-*/var/mobile/Documents) D=$P;; '
                    '*) echo "Refusing: Documents does not resolve into RootHide jbroot" >&2; exit 1;; '
                    'esac; '
                    'fi; '
                    'test -d "$D" || { echo "Refusing: RootHide Documents is not a directory" >&2; exit 1; }; '
                    'J=${D%/var/mobile/Documents}; J=${J##*/}; valid_jbroot "$J" || { echo "Refusing: invalid RootHide jbroot component" >&2; exit 1; }; '
                    'case "$D" in "/var/mobile/Containers/Shared/AppGroup/$J/var/mobile/Documents"|"/var/containers/Bundle/Application/$J/var/mobile/Documents") :;; '
                    '*) echo "Refusing: Documents path shape changed" >&2; exit 1;; esac; '
                    'printf "%s\\n" "$D"')
        hidden_docs = subprocess.run(['minis-device', 'set -eu; ' + resolver], check=True,
                                     capture_output=True, text=True).stdout.strip()
        if not re.fullmatch(r'/var/(?:mobile/Containers/Shared/AppGroup|containers/Bundle/Application)/\.jbroot-[A-Za-z0-9_-]+/var/mobile/Documents', hidden_docs):
            p.error('Resolved package destination is not an active RootHide jbroot Documents path')
        phone_downloads = str(Path(hidden_docs) / 'Downloads')
        subprocess.run(['minis-device', 'set -eu; test -d ' + shlex.quote(phone_downloads) + '; test ! -L ' + shlex.quote(phone_downloads) + '; test -w ' + shlex.quote(phone_downloads)], check=True)

        """#
        source = String(source[..<startRange.lowerBound])
            + replacement
            + String(source[endRange.lowerBound...])

        let old_copy = #"""
                snapshot = stage / 'input.tar'
                snapshot.touch()
                ios_dst = '"$LINUX_ROOT"' + shlex.quote(str(snapshot))
                subprocess.run(['minis-device', 'set -eu; cd ' + root + '; tar -cf ' + ios_dst + ' theos'], check=True)
                with tarfile.open(snapshot) as archive:
                    def safe_member(member, dest):
                        # NIC template aliases are only for scaffolding on iOS. Keeping a
                        # back-link to this scratch Theos tree makes build scans recurse.
                        if (member.issym() and member.name.startswith('theos/vendor/templates/ios/')
                                and member.name.endswith('/theos')):
                            return None
                        return tarfile.data_filter(member, dest)
                    archive.extractall(stage, filter=safe_member)
                snapshot.unlink()
        """#
        let new_copy = #"""
                def ignore_template_backlinks(directory, names):
                    if '/vendor/templates/ios/' in directory and 'theos' in names:
                        return {'theos'}
                    return set()
                shutil.copytree(local_theos, stage / 'theos', symlinks=True,
                                ignore=ignore_template_backlinks)
        """#
        guard source.components(separatedBy: old_copy).count == 2 else {
            throw InstallError.invalidPayload(AppLocalized("v2 Theos transfer block was not recognized"))
        }
        source = source.replacingOccurrences(of: old_copy, with: new_copy)

        let envNeedle = "MINIS_PHONE_THEOS=phone_theos,"
        guard source.components(separatedBy: envNeedle).count == 2 else {
            throw InstallError.invalidPayload(AppLocalized("v2 environment export block was not recognized"))
        }
        source = source.replacingOccurrences(of: envNeedle,
                                             with: "MINIS_PHONE_THEOS=phone_theos,\n                   MINIS_PHONE_ROOT=phone_root,")

        let uidNeedle = "        env = dict(os.environ, THEOS_V2_HOME=str(stage / 'theos'),\n"
        guard source.components(separatedBy: uidNeedle).count == 2 else {
            throw InstallError.invalidPayload(AppLocalized("v2 environment setup block was not recognized"))
        }
        let uidPatch = #"""
                device_uid = subprocess.run(['minis-device', 'set -eu; id -u'],
                                            check=True, capture_output=True, text=True).stdout.strip()
                if not re.fullmatch(r'[0-9]+', device_uid):
                    p.error('minis-device returned an invalid uid; refusing to run native toolchain.')
                env = dict(os.environ, THEOS_V2_HOME=str(stage / 'theos'),
        """#
        source = source.replacingOccurrences(of: uidNeedle, with: uidPatch)
        let uidEnvNeedle = "                   MINIS_PHONE_ROOT=phone_root,\n"
        guard source.components(separatedBy: uidEnvNeedle).count == 2 else {
            throw InstallError.invalidPayload(AppLocalized("v2 device environment export was not recognized"))
        }
        source = source.replacingOccurrences(of: uidEnvNeedle,
                                             with: uidEnvNeedle
                                             + "                   MINIS_DEVICE_UID=device_uid,\n")

        // Pin the exact, already-verified Documents path into the generated
        // script instead of letting it re-discover one at build time. Both the
        // v2 resolver and the final package re-check use this single value, so
        // the destination cannot silently drift away from what was verified.
        let pinnedNeedle = "'__MINIS_PINNED_HIDDEN_DOCS__'"
        guard source.components(separatedBy: pinnedNeedle).count == 3 else {
            throw InstallError.invalidPayload(AppLocalized("v2 path-discovery block was not recognized"))
        }
        source = source.replacingOccurrences(of: pinnedNeedle, with: pythonStringLiteral(hiddenDocuments))

        let toolNeedle = """
                with tarfile.open(bundle) as archive:
                    archive.extractall(stage, filter='data')
        """
        guard source.components(separatedBy: toolNeedle).count == 2 else {
            throw InstallError.invalidPayload(AppLocalized("v2 toolchain setup block was not recognized"))
        }
        let toolPatch = #"""
                with tarfile.open(bundle) as archive:
                    archive.extractall(stage, filter='data')
                # [Minis RootFS adaptation] The device helper must map local
                # guest Theos/project paths to the current RootFS backing path,
                # not a duplicate MinisDev under hidden Documents.
                ios_tool = stage / 'toolchain/bin/ios-tool.py'
                ios_source = ios_tool.read_text()
                replacements = [
                    ("phone_theos = os.environ.get('MINIS_PHONE_THEOS', '/var/mobile/Documents/MinisDev/theos')",
                     "phone_theos = os.environ['MINIS_PHONE_THEOS']\nphone_root = os.environ['MINIS_PHONE_ROOT']"),
                    ("mount = '/var/minis/mounts/MinisDev/'", "mount = '/root/MinisDev/'"),
                    ("return s.replace(mount, '/var/mobile/Documents/MinisDev/').replace(cwd, marker + cwd)",
                     "return s.replace(mount, phone_root + '/').replace(cwd, marker + cwd)"),
                    ("prefix = 'cd ' + quote(cwd) + ' && LC_ALL=C /var/jb/usr/bin/sudo -n -u mobile /var/jb/usr/bin/' + tool",
                     "device_user = ('sudo -n -u mobile ' if os.environ.get('MINIS_DEVICE_UID') == '0' else '')\nprefix = 'cd ' + quote(cwd) + ' && LC_ALL=C ' + device_user + shlex.quote(tool)"),
                ]
                for old, new in replacements:
                    if ios_source.count(old) != 1:
                        p.error('Unexpected RootHide v2 helper layout; refusing partial RootFS adaptation.')
                    ios_source = ios_source.replace(old, new, 1)
                ios_tool.write_text(ios_source)
        """#
        source = source.replacingOccurrences(of: toolNeedle, with: toolPatch)

        let outputNeedle = "        commands = ['set -eu', 'D=' + shlex.quote(phone_downloads), 'test -d \"$D\"']\n"
        guard source.components(separatedBy: outputNeedle).count == 2 else {
            throw InstallError.invalidPayload(AppLocalized("v2 final package transfer block was not recognized"))
        }
        let outputPatch = #"""
                commands = [
                    'set -eu',
                    'valid_jbroot() { case "$1" in .jbroot-*) id=${1#.jbroot-}; case "$id" in ""|*[!A-Za-z0-9_-]*) return 1;; esac;; *) return 1;; esac; }',
                    'valid_docs() { case "$1" in /var/mobile/Containers/Shared/AppGroup/.jbroot-*/var/mobile/Documents|/var/containers/Bundle/Application/.jbroot-*/var/mobile/Documents) return 0;; *) return 1;; esac; }',
                    'D=' + shlex.quote(phone_downloads),
                    # The pinned destination comes from the deployment that this
                    # process verified, so it must still be an active jbroot
                    # Documents directory, not an ordinary one.
                    'DOCS=${D%/Downloads}',
                    'valid_docs "$DOCS" || { echo "Refusing: pinned delivery path is not a RootHide jbroot Documents directory" >&2; exit 4; }',
                    'P=$(readlink -f /var/mobile/Documents)',
                    'case "$P" in '
                    '/rootfs/private/var/mobile/Containers/Shared/AppGroup/.jbroot-*/var/mobile/Documents) P=${P#/rootfs/private};; '
                    '/var/mobile/Containers/Shared/AppGroup/.jbroot-*/var/mobile/Documents) :;; '
                    '/rootfs/private/var/containers/Bundle/Application/.jbroot-*/var/mobile/Documents) P=${P#/rootfs/private};; '
                    '/var/containers/Bundle/Application/.jbroot-*/var/mobile/Documents) :;; '
                    # The shell may still see plain system Documents even when the
                    # app verified a hidden jbroot copy; the pinned destination
                    # below is re-validated on its own, so that case is not an error.
                    '/var/mobile/Documents|/private/var/mobile/Documents|/rootfs/private/var/mobile/Documents) :;; '
                    '*) echo "Refusing: active Documents is neither RootHide jbroot nor plain system Documents" >&2; exit 4;; esac',
                    'J=${P%/var/mobile/Documents}; J=${J##*/}; valid_jbroot "$J" || { echo "Refusing: invalid RootHide jbroot component" >&2; exit 4; }',
                    'case "$P" in "/var/mobile/Containers/Shared/AppGroup/$J/var/mobile/Documents"|"/var/containers/Bundle/Application/$J/var/mobile/Documents") :;; '
                    '/var/mobile/Documents|/private/var/mobile/Documents|/rootfs/private/var/mobile/Documents) :;; '
                    '*) echo "Refusing: active Documents path shape changed" >&2; exit 4;; esac',
                    # A jailbreak shell that does resolve a hidden root must
                    # resolve exactly the directory this build delivers into, so
                    # the package never lands in a jbroot other than the active
                    # one. Plain system Documents is exempt because the pinned
                    # jbroot destination above is already shape-validated.
                    'case "$P" in '
                    '/var/mobile/Containers/Shared/AppGroup/.jbroot-*/var/mobile/Documents|/var/containers/Bundle/Application/.jbroot-*/var/mobile/Documents) '
                    'test "$P/Downloads" = "$D" || { echo "Refusing: delivery path is not the active RootHide Downloads" >&2; exit 4; };; '
                    '/var/mobile/Documents|/private/var/mobile/Documents|/rootfs/private/var/mobile/Documents) :;; '
                    '*) echo "Refusing: active RootHide Documents changed since deployment" >&2; exit 4;; esac',
                    'test -d "$D" && test ! -L "$D" && test -w "$D"',
                ]
        """#
        source = source.replacingOccurrences(of: outputNeedle, with: outputPatch)
        try source.write(to: url, atomically: true, encoding: .utf8)
    }

    private static func writeRootfsIntegrationGuide(at stage: URL) throws {
        let guide = """
        # MinisDev deployed in the Minis RootFS

        The environment is installed at Linux `/root/MinisDev`.
        Its original offline-kit checksum is pinned by Minis. v1 and v2 build
        scripts only create `.deb` files; they do not install them.

        ## v2 (build inside the Linux guest)

        First set Minis Settings > Agent Tools > Runtime Environment to Hybrid
        or Device; v2 uses the `minis-device` bridge to find the current RootFS
        backing directory and deliver the resulting package.

        `python3 /root/MinisDev/v2/build-v2.py /var/minis/workspace/PROJECT`

        The final `.deb` is delivered to the active RootHide hidden
        `var/mobile/Documents/Downloads`; ordinary system Documents is refused.

        ## v1 (invoke from the Minis device shell)

        Set Runtime Environment to Device or Hybrid. The device shell receives
        `LINUX_ROOT`, the dynamic host backing path for this RootFS. Use a
        project that is also visible to that shell:

        `"$LINUX_ROOT/root/MinisDev/v1/build-project.sh" "$LINUX_ROOT/var/minis/workspace/PROJECT"`

        ## Resetting RootFS

        Rootfs Reset removes `/root/MinisDev` with the RootFS. Keep the verified
        archive outside the RootFS and redeploy it from Settings > Rootfs
        Management after reset. Rootfs Manager stores its backup under the app's
        persistent Application Support directory and can restore it after the
        new RootFS is installed. Preserve the original kit archive separately;
        the RootFS backup is not a copy of this external SDK package.

        AOJIT is an independent runtime optimization and is not changed by this
        environment's install/update/remove actions.
        """
        try guide.write(to: stage.appendingPathComponent("ROOTFS-INTEGRATION.md"),
                        atomically: true, encoding: .utf8)
    }
}

// Minimal ZIP archive reader with safe unaligned memory access
private class ZIPArchive {
    /// Own logger: this is a separate type from RootfsManager, and its failures
    /// (a corrupt archive, an unsupported compression method) are exactly the
    /// kind that must survive in the daily log file rather than vanishing into
    /// a print() the way the rootfs lifecycle messages used to.
    private let logger = AppLogger(category: "RootfsZIP")

    struct Entry {
        let path: String
        let isDirectory: Bool
        let compressedSize: Int
        let uncompressedSize: Int
        let compressionMethod: UInt16
        let localHeaderOffset: UInt64
        let unixMode: UInt32
    }

    private let fileHandle: FileHandle
    private(set) var entries: [Entry] = []

    init?(url: URL) {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        self.fileHandle = handle

        do {
            try parseZipFile()
        } catch {
            logger.error("[RootfsZIP] parse error: \(error)")
            return nil
        }
    }

    deinit {
        try? fileHandle.close()
    }

    // Safe unaligned read helpers
    private func readUInt16(_ data: Data, at offset: Int) -> UInt16 {
        return UInt16(data[offset]) | (UInt16(data[offset + 1]) << 8)
    }

    private func readUInt32(_ data: Data, at offset: Int) -> UInt32 {
        return UInt32(data[offset]) |
               (UInt32(data[offset + 1]) << 8) |
               (UInt32(data[offset + 2]) << 16) |
               (UInt32(data[offset + 3]) << 24)
    }

    private func parseZipFile() throws {
        fileHandle.seekToEndOfFile()
        let fileSize = fileHandle.offsetInFile
        guard fileSize >= 22 else {
            throw MinisDevEnvironmentInstaller.InstallError.invalidPayload("Selected ZIP is too small to contain an end record")
        }

        // Search for End of Central Directory
        let searchSize: UInt64 = Swift.min(fileSize, 65557)
        fileHandle.seek(toFileOffset: fileSize - searchSize)
        let searchData = fileHandle.readDataToEndOfFile()

        guard let eocdOffset = findEOCD(in: searchData) else {
            throw NSError(domain: "ZIPArchive", code: 1, userInfo: [NSLocalizedDescriptionKey: "Invalid ZIP"])
        }

        let eocdStart = Int(fileSize - searchSize) + eocdOffset

        fileHandle.seek(toFileOffset: UInt64(eocdStart))
        let eocdData = fileHandle.readData(ofLength: 22)
        guard eocdData.count == 22 else { throw NSError(domain: "ZIPArchive", code: 2, userInfo: nil) }

        let centralDirOffset = readUInt32(eocdData, at: 16)
        let entryCount = readUInt16(eocdData, at: 10)

        fileHandle.seek(toFileOffset: UInt64(centralDirOffset))

        for _ in 0..<entryCount {
            guard let entry = readCentralDirectoryEntry() else { break }
            entries.append(entry)
        }
    }

    private func findEOCD(in data: Data) -> Int? {
        let signature: [UInt8] = [0x50, 0x4B, 0x05, 0x06]
        for i in stride(from: data.count - 22, through: 0, by: -1) {
            if data[i] == signature[0] && data[i+1] == signature[1] &&
               data[i+2] == signature[2] && data[i+3] == signature[3] {
                return i
            }
        }
        return nil
    }

    private func readCentralDirectoryEntry() -> Entry? {
        let headerData = fileHandle.readData(ofLength: 46)
        guard headerData.count == 46 else { return nil }

        let sig = readUInt32(headerData, at: 0)
        guard sig == 0x02014B50 else { return nil }

        let compressionMethod = readUInt16(headerData, at: 10)
        let compressedSize = readUInt32(headerData, at: 20)
        let uncompressedSize = readUInt32(headerData, at: 24)
        let fileNameLength = readUInt16(headerData, at: 28)
        let extraLength = readUInt16(headerData, at: 30)
        let commentLength = readUInt16(headerData, at: 32)
        let localHeaderOffset = readUInt32(headerData, at: 42)
        let externalAttributes = readUInt32(headerData, at: 38)
        let madeBy = readUInt16(headerData, at: 4)
        let hostSystem = madeBy >> 8
        let unixMode = hostSystem == 3 ? externalAttributes >> 16 : 0

        let fileNameData = fileHandle.readData(ofLength: Int(fileNameLength))
        let fileName = String(data: fileNameData, encoding: .utf8) ?? ""

        fileHandle.seek(toFileOffset: fileHandle.offsetInFile + UInt64(extraLength + commentLength))

        return Entry(
            path: fileName,
            isDirectory: fileName.hasSuffix("/"),
            compressedSize: Int(compressedSize),
            uncompressedSize: Int(uncompressedSize),
            compressionMethod: compressionMethod,
            localHeaderOffset: UInt64(localHeaderOffset),
            unixMode: unixMode
        )
    }

    func extractData(for entry: Entry) throws -> Data? {
        fileHandle.seek(toFileOffset: entry.localHeaderOffset)

        let localHeader = fileHandle.readData(ofLength: 30)
        guard localHeader.count == 30 else { return nil }

        let fileNameLen = readUInt16(localHeader, at: 26)
        let extraLen = readUInt16(localHeader, at: 28)

        fileHandle.seek(toFileOffset: fileHandle.offsetInFile + UInt64(fileNameLen + extraLen))

        let compressedData = fileHandle.readData(ofLength: entry.compressedSize)

        if entry.compressionMethod == 0 {
            return compressedData
        } else if entry.compressionMethod == 8 {
            return decompressDeflate(compressedData, expectedSize: entry.uncompressedSize)
        } else {
            logger.error("[RootfsZIP] unsupported compression method: \(entry.compressionMethod)")
            return nil
        }
    }

    /// Extract one selected ZIP member without holding the full expanded
    /// payload in RAM. The source SDK archive is ~424 MB, so using extractData
    /// here can exceed iPhone memory limits.
    func extractFile(for entry: Entry, to destination: URL, ceiling: Int? = nil) throws {
        try fileHandle.seek(toOffset: entry.localHeaderOffset)
        let localHeader = try fileHandle.read(upToCount: 30) ?? Data()
        guard localHeader.count == 30 else { throw MinisDevEnvironmentInstaller.InstallError.invalidPayload("Truncated ZIP local header") }
        let fileNameLen = Int(readUInt16(localHeader, at: 26))
        let extraLen = Int(readUInt16(localHeader, at: 28))
        try fileHandle.seek(toOffset: fileHandle.offsetInFile + UInt64(fileNameLen + extraLen))
        guard FileManager.default.createFile(atPath: destination.path, contents: nil) else {
            throw MinisDevEnvironmentInstaller.InstallError.invalidPayload("Could not create ZIP payload staging file")
        }
        let sink = try FileHandle(forWritingTo: destination)
        defer { try? sink.close() }

        if entry.compressionMethod == 0 {
            guard entry.compressedSize == entry.uncompressedSize else {
                throw MinisDevEnvironmentInstaller.InstallError.invalidPayload("Stored ZIP entry has mismatched compressed and uncompressed sizes")
            }
            var remaining = entry.compressedSize
            while remaining > 0 {
                try autoreleasepool {
                    let want = min(remaining, 4 * 1024 * 1024)
                    guard let chunk = try fileHandle.read(upToCount: want), !chunk.isEmpty else {
                        throw MinisDevEnvironmentInstaller.InstallError.invalidPayload("Truncated ZIP payload")
                    }
                    try sink.write(contentsOf: chunk)
                    remaining -= chunk.count
                }
            }
        } else if entry.compressionMethod == 8 {
            try inflateEntry(from: fileHandle, compressedSize: entry.compressedSize,
                             expectedSize: entry.uncompressedSize, to: sink, ceiling: ceiling)
        } else {
            throw MinisDevEnvironmentInstaller.InstallError.invalidPayload("Unsupported ZIP compression method \(entry.compressionMethod)")
        }
        try sink.close()
        let attrs = try FileManager.default.attributesOfItem(atPath: destination.path)
        guard (attrs[.size] as? NSNumber)?.int64Value == Int64(entry.uncompressedSize) else {
            throw MinisDevEnvironmentInstaller.InstallError.invalidPayload("ZIP payload size mismatch")
        }
    }

    private func inflateEntry(from source: FileHandle, compressedSize: Int,
                              expectedSize: Int, to sink: FileHandle,
                              ceiling: Int? = nil) throws {
        // [T-minisdev-generic-archive] The ceiling used to be the pinned kit's
        // exact archive size for EVERY caller. That is correct for the pinned
        // kit (its one member is exactly that size) and wrong for a generic
        // environment, where a legitimate member can be larger. The pinned
        // call sites keep the old, tighter bound by passing nothing; the
        // generic path passes the explicit zip-bomb limit.
        let limit = ceiling ?? Int(MinisDevEnvironmentInstaller.archiveByteCount)
        guard compressedSize >= 0, expectedSize > 0,
              expectedSize <= limit else {
            throw MinisDevEnvironmentInstaller.InstallError.invalidPayload("Invalid ZIP compressed or uncompressed size")
        }
        var stream = z_stream()
        let initStatus = inflateInit2_(&stream, -MAX_WBITS, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size))
        guard initStatus == Z_OK else {
            throw MinisDevEnvironmentInstaller.InstallError.invalidPayload("Could not initialize ZIP decompressor")
        }
        defer { inflateEnd(&stream) }

        var remaining = compressedSize
        var finished = false
        var written = 0
        while remaining > 0 && !finished {
            let amount = min(remaining, 256 * 1024)
            guard let chunk = try source.read(upToCount: amount), !chunk.isEmpty else {
                throw MinisDevEnvironmentInstaller.InstallError.invalidPayload("Truncated compressed ZIP payload")
            }
            remaining -= chunk.count
            try chunk.withUnsafeBytes { raw in
                guard let bytes = raw.bindMemory(to: Bytef.self).baseAddress else {
                    throw MinisDevEnvironmentInstaller.InstallError.invalidPayload("Invalid compressed ZIP input")
                }
                stream.next_in = UnsafeMutablePointer(mutating: bytes)
                stream.avail_in = uInt(chunk.count)
                repeat {
                    var output = [UInt8](repeating: 0, count: 256 * 1024)
                    let outputCapacity = output.count
                    let status: Int32 = output.withUnsafeMutableBytes { outputRaw in
                        guard let outputBase = outputRaw.bindMemory(to: Bytef.self).baseAddress else { return Z_STREAM_ERROR }
                        stream.next_out = outputBase
                        stream.avail_out = uInt(outputCapacity)
                        return inflate(&stream, remaining == 0 ? Z_FINISH : Z_NO_FLUSH)
                    }
                    let produced = output.count - Int(stream.avail_out)
                    if produced > 0 {
                        guard written <= expectedSize - produced else {
                            throw MinisDevEnvironmentInstaller.InstallError.invalidPayload("ZIP decompressed data exceeds its declared size")
                        }
                        try sink.write(contentsOf: Data(output.prefix(produced)))
                        written += produced
                    }
                    switch status {
                    case Z_STREAM_END: finished = true
                    case Z_OK:
                        if produced == 0 && stream.avail_in == 0 && remaining == 0 {
                            throw MinisDevEnvironmentInstaller.InstallError.invalidPayload("ZIP decompressor made no progress")
                        }
                    case Z_BUF_ERROR:
                        if remaining == 0 && produced == 0 {
                            throw MinisDevEnvironmentInstaller.InstallError.invalidPayload("Incomplete compressed ZIP payload")
                        }
                    default:
                        throw MinisDevEnvironmentInstaller.InstallError.invalidPayload("ZIP decompression failed (zlib \(status))")
                    }
                } while !finished && (stream.avail_in > 0 || remaining == 0)
            }
        }
        guard finished, written == expectedSize else {
            throw MinisDevEnvironmentInstaller.InstallError.invalidPayload("Incomplete or mismatched compressed ZIP payload")
        }
    }

    private func decompressDeflate(_ data: Data, expectedSize: Int) -> Data? {
        guard expectedSize > 0 else { return Data() }

        var decompressed = Data(count: expectedSize)
        let result = decompressed.withUnsafeMutableBytes { destPtr -> Int in
            data.withUnsafeBytes { srcPtr -> Int in
                let dstSize = expectedSize
                let status = compression_decode_buffer(
                    destPtr.baseAddress!.assumingMemoryBound(to: UInt8.self),
                    dstSize,
                    srcPtr.baseAddress!.assumingMemoryBound(to: UInt8.self),
                    data.count,
                    nil,
                    COMPRESSION_ZLIB
                )
                return status
            }
        }

        if result > 0 {
            decompressed.count = result
            return decompressed
        }
        return nil
    }
}
