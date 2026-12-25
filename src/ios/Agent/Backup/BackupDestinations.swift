import Foundation

private let logger = AppLogger(category: "Backup")

/// [T-backup-stop-during-upload] A cancellation signal that survives the hop
/// into a detached task.
///
/// Structured concurrency propagates cancellation to CHILD tasks only, and the
/// rclone upload deliberately runs detached (it is a long blocking call that
/// must not occupy a cooperative thread). Without this flag the detached work
/// had no way to observe Stop at all, which is why `RcloneChunkedUpload`'s
/// `isCancelled` hook sat at its `{ false }` default and every upload ran to
/// completion regardless.
final class CancellationFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var _cancelled = false

    var isCancelled: Bool {
        lock.lock(); defer { lock.unlock() }
        return _cancelled
    }

    func cancel() {
        lock.lock(); _cancelled = true; lock.unlock()
    }
}

/// The mounted folders a finished backup is delivered into
/// (docs/backup-restore-design.md §6.2 path 2).
///
/// Deliberately stores nothing but a set of `MountedFolderEntry` ids. The
/// bookmark, the security scope, the resolved URL and the writability probe all
/// stay owned by `MountedFoldersManager` — duplicating any of that here would
/// mean two places that can disagree about whether a folder is usable, and the
/// stale one would be the one deciding where a backup gets written.
///
/// This is also why network destinations need no networking code: the user
/// mounts an SMB / AFP / WebDAV / cloud folder in Files, authorises it once in
/// Minis, and iOS's FileProvider handles the protocol. From here it is an
/// ordinary directory.
@MainActor
enum BackupDestinations {

    private static let defaultsKey = "backup.destinations.mountIds"

    /// Ids of the mounted folders selected as backup destinations.
    ///
    /// Reads filter out ids that no longer exist, so a folder the user removed
    /// in Settings silently stops being a destination instead of failing every
    /// export forever.
    static var selectedIds: [UUID] {
        get {
            let raw = UserDefaults.standard.stringArray(forKey: defaultsKey) ?? []
            let known = Set(MountedFoldersManager.shared.entries.map(\.id))
            return raw.compactMap(UUID.init(uuidString:)).filter(known.contains)
        }
        set {
            UserDefaults.standard.set(newValue.map(\.uuidString), forKey: defaultsKey)
        }
    }

    static func isSelected(_ id: UUID) -> Bool { selectedIds.contains(id) }

    static func toggle(_ id: UUID, on: Bool) {
        var ids = selectedIds
        ids.removeAll { $0 == id }
        if on { ids.append(id) }
        selectedIds = ids
    }

    /// Register a folder the user picked in the Files browser as a destination,
    /// and select it.
    ///
    /// The Files picker IS the server browser: an SMB / WebDAV / cloud account
    /// connected in Files appears there as a location the user can drill into,
    /// so "choose a network drive, navigate to a directory, save here" is the
    /// system picker's own flow. Reimplementing it would mean writing SMB and
    /// WebDAV clients to duplicate something iOS already does — and something
    /// the user has already authenticated.
    ///
    /// Reuses `MountedFoldersManager.add`, so a destination added here is an
    /// ordinary Mounted Folder: it appears in Settings ▸ Mount External
    /// Folders, survives relaunch via the same security-scoped bookmark, and is
    /// governed by the same writability rules. No parallel storage.
    @discardableResult
    static func addDestination(pickedURL: URL) throws -> MountedFolderEntry {
        let entry = try MountedFoldersManager.shared.add(
            pickedURL: pickedURL,
            customName: suggestedName(for: pickedURL),
            userAllowWrite: true)
        register(entry.id)
        toggle(entry.id, on: true)
        logger.info("[Backup] destination added: '\(entry.name)'")
        return entry
    }

    /// A mount name derived from the folder, de-duplicated against existing
    /// mounts — `add` rejects a name that is already taken, and a user picking
    /// "Documents" on two different servers should not hit an error they can't
    /// interpret.
    private static func suggestedName(for url: URL) -> String {
        let raw = url.lastPathComponent
            .trimmingCharacters(in: .whitespaces)
            .replacingOccurrences(of: "/", with: "-")
        let base = raw.isEmpty ? "backup" : raw
        guard !MountedFoldersManager.shared.isNameAvailable(base) else { return base }
        for n in 2...99 {
            let candidate = "\(base)-\(n)"
            if MountedFoldersManager.shared.isNameAvailable(candidate) { return candidate }
        }
        return "\(base)-\(UUID().uuidString.prefix(4))"
    }

    /// Ids of mounts the user explicitly added HERE as backup destinations.
    ///
    /// [2026-08-16] Separate from the mount list on purpose. Mounted folders
    /// exist so the AGENT can read and write a user's Obsidian vault, Scriptable
    /// scripts and so on — they are working directories, not places to drop
    /// backup archives. Listing them all as destinations put four unrelated
    /// folders in front of the user and invited them to scatter `.minisbak`
    /// files through directories they use for something else.
    ///
    /// So this section shows only what was added through "Add Destination…".
    /// A mount added for the agent never appears here; a folder added here is
    /// still a real mount underneath (same bookmark, same lifecycle), it is
    /// just also tagged as somewhere backups may go.
    private static let registeredKey = "backup.destinations.registeredIds"

    static var registeredIds: [UUID] {
        get {
            let raw = UserDefaults.standard.stringArray(forKey: registeredKey) ?? []
            let known = Set(MountedFoldersManager.shared.entries.map(\.id))
            return raw.compactMap(UUID.init(uuidString:)).filter(known.contains)
        }
        set {
            UserDefaults.standard.set(newValue.map(\.uuidString), forKey: registeredKey)
        }
    }

    private static func register(_ id: UUID) {
        var ids = registeredIds
        guard !ids.contains(id) else { return }
        ids.append(id)
        registeredIds = ids
    }

    /// Forget a destination: it stops being offered here and is deselected.
    ///
    /// Deliberately does NOT remove the underlying mount — the user may have
    /// added the same folder for the agent, and deleting that from a backup
    /// screen would be a surprise. Removing the mount itself stays in
    /// Settings ▸ Mount External Folders.
    static func forget(_ id: UUID) {
        registeredIds = registeredIds.filter { $0 != id }
        toggle(id, on: false)
    }

    /// Destinations to show: only what was added here, and only while it is
    /// still writable.
    ///
    /// `effectiveWritable` covers both halves of the existing model: the OS
    /// probe (`isWritable`) and the user's own "don't let Minis write here"
    /// switch (`userAllowWrite`). Offering a read-only mount as a destination
    /// would only produce a failure at the end of a long export.
    static var eligibleFolders: [MountedFolderEntry] {
        let registered = Set(registeredIds)
        return MountedFoldersManager.shared.entries
            .filter { registered.contains($0.id) && $0.effectiveWritable }
    }

    /// Selected destinations, in the order the user's mounts are listed.
    static var selectedFolders: [MountedFolderEntry] {
        // Intersected with `registeredIds`, not just `selectedIds`. A build
        // before 2026-08-16 offered every mount here, so an upgrading user can
        // have an AGENT mount (an Obsidian vault, a Scriptable folder) sitting
        // in the selection. Delivering a backup archive into it would be a
        // write the user never asked for, into a directory they use for
        // something else — so the registration list is the authority.
        let ids = Set(selectedIds).intersection(registeredIds)
        return MountedFoldersManager.shared.entries.filter { ids.contains($0.id) }
    }

    /// Outcome of delivering one package to one destination.
    struct DeliveryResult: Identifiable {
        let id: UUID
        let folderName: String
        let destination: URL?
        let error: String?
        /// [T-backup-destination-detail] Backend tag (`smb`, `webdav`, …) and
        /// the remote folder, carried through so the history row can show
        /// WHERE the package landed. Nil for a mounted-folder destination,
        /// which has no remote of either kind.
        var kind: String? = nil
        var remotePath: String? = nil
        var succeeded: Bool { destination != nil }
    }

    /// Deliver `packageURL` to every selected destination.
    ///
    /// Each destination is independent: a failure is recorded and the loop
    /// continues. A backup that reached 2 of 3 places is a meaningfully
    /// different outcome from one that reached none, and the user has to be
    /// able to tell them apart — an unreachable SMB share is the expected
    /// steady state for a laptop that is asleep, not an error worth aborting
    /// the whole delivery over.
    ///
    /// The local copy in Minis ▸ Backups is written before this runs and is
    /// never affected by what happens here.
    /// [review I1] Async, and the copy itself runs OFF the main actor.
    ///
    /// The previous version was a synchronous function on this `@MainActor`
    /// type, so `MountedFolderCoordinator.copy` — an NSFileCoordinator copy of
    /// the whole package into a FileProvider-backed folder — executed on the
    /// main thread. For an SMB/WebDAV destination that is a network transfer of
    /// potentially hundreds of MB with no timeout, which froze the UI and
    /// risked a `0x8BADF00D` scene-update watchdog kill. MountedFolderCoordinator
    /// carries a comment warning about exactly this hazard for FileProvider
    /// paths, and delivery walked straight into it.
    ///
    /// Only the mount *lookup* genuinely needs the main actor
    /// (`MountedFoldersManager` is `@MainActor`), so the resolved roots are
    /// captured here and the transfer happens on a detached executor.
    static func deliver(packageURL: URL, backupId: String = "") async -> [DeliveryResult] {
        let folders = selectedFolders
        guard !folders.isEmpty || !RcloneRemoteStore.enabledRemotes.isEmpty else { return [] }

        // Resolve every root while still on the main actor, then hand plain
        // URLs to the background copy.
        let manager = MountedFoldersManager.shared
        let targets: [(id: UUID, name: String, root: URL?)] = folders.map {
            ($0.id, $0.name, manager.resolvedURL(for: $0.id))
        }

        // [T-backup-stop-during-upload] Same cancellation bridge as the remote
        // loop below — a detached task inherits nothing, so copying to a slow
        // mounted folder (a NAS over WebDAV) was equally unstoppable.
        let mountCancelFlag = CancellationFlag()
        let mountResults = await withTaskCancellationHandler {
            await Task.detached(priority: .utility) { () -> [DeliveryResult] in
            var results: [DeliveryResult] = []
            for target in targets {
                if mountCancelFlag.isCancelled {
                    logger.info("[Backup] delivery cancelled before folder '\(target.name)'")
                    break
                }
                guard let root = target.root else {
                    results.append(.init(id: target.id, folderName: target.name,
                                         destination: nil,
                                         error: AppLocalized("This folder isn't available right now.")))
                    continue
                }
                do {
                    // [R19.5 E3] Copying a backup into a mounted (potentially
                    // network-backed) folder is background bulk file I/O.
                    let dest = try await HeavyResourceScheduler.shared.withLease(.fileDecode, background: true) {
                        try BackupDelivery.copyToMountedFolder(packageURL, into: root)
                    }
                    logger.info("[Backup] delivered to '\(target.name)': \(dest.lastPathComponent)")
                    results.append(.init(id: target.id, folderName: target.name,
                                         destination: dest, error: nil))
                } catch {
                    logger.error("[Backup] delivery to '\(target.name)' failed: \(error.localizedDescription)")
                    results.append(.init(id: target.id, folderName: target.name,
                                         destination: nil, error: error.localizedDescription))
                }
            }
            return results
            }.value
        } onCancel: {
            mountCancelFlag.cancel()
        }

        // rclone remotes (SMB / WebDAV / S3 / …) — a second, independent
        // delivery path. Kept separate from the mounted-folder loop rather
        // than merged: one copies into a directory iOS already has mounted,
        // the other speaks a protocol. Failures stay isolated per destination
        // either way, and the local copy is untouched by both.
        let remoteResults = await deliverToRemotes(packageURL: packageURL,
                                                   backupId: backupId)
        return mountResults + remoteResults
    }

    /// Upload to every configured rclone remote, chunked and resumable.
    private static func deliverToRemotes(packageURL: URL,
                                         backupId: String) async -> [DeliveryResult] {
        // Disabled remotes stay configured but are skipped.
        let remotes = RcloneRemoteStore.enabledRemotes
        guard !remotes.isEmpty else { return [] }
        // [T-backup-sync-offmain] MUST wait: the detached upload below talks to
        // rclone immediately, and a half-written config would fail the transfer
        // with a bogus "remote not found".
        await RcloneRemoteStore.syncToRcloneAndWait()

        // [T-backup-stop-during-upload] A `Task.detached` does NOT inherit the
        // parent's cancellation, so Stop could not reach the upload — the
        // longest phase of a backup and the one users are most likely to want
        // to abort. The parent's state is captured into a flag the detached
        // work can poll, and a child task flips it when the parent is
        // cancelled. (Kept detached rather than a plain child task: the
        // rclone call below is a long BLOCKING synchronous call, and running it
        // on the caller's executor would stall whatever cooperative thread it
        // lands on.)
        let cancelFlag = CancellationFlag()
        return await withTaskCancellationHandler {
            await Task.detached(priority: .utility) { () -> [DeliveryResult] in
            var out: [DeliveryResult] = []
            for r in remotes {
                // Between destinations is a clean place to stop: the package
                // already delivered stays delivered, the next one never starts.
                if cancelFlag.isCancelled {
                    logger.info("[Backup] upload cancelled before remote '\(r.name)'")
                    break
                }
                do {
                    // Report bytes as they go. RcloneTransfer already polls
                    // core/stats for this; nothing was listening, so the UI sat
                    // on "Copying to destinations…" for the whole upload — the
                    // longest phase of a backup and the one most likely to
                    // stall.
                    // [R19.5 E3] A remote upload is background network work;
                    // it holds a background-class network lease (reserving a
                    // slot for foreground chat) for the transfer itself.
                    // [R19.6 E3] `RcloneTransfer.upload` is a long BLOCKING
                    // cgo call: `withLeaseOffloading` keeps it on a GCD
                    // background thread instead of occupying the Swift-
                    // concurrency cooperative thread this Task.detached runs
                    // on (the comment above already required that).
                    try await HeavyResourceScheduler.shared.withLeaseOffloading(.network, background: true) {
                        try RcloneTransfer.upload(packageURL: packageURL,
                                                  remote: r, backupId: backupId,
                                                  // [T-backup-stop-during-upload]
                                                  // Was left at its `{ false }`
                                                  // default, so the chunk loop's
                                                  // `if isCancelled()` check could
                                                  // never fire and an upload ran to
                                                  // completion no matter what Stop
                                                  // did.
                                                  isCancelled: { cancelFlag.isCancelled },
                                                  progress: { p in
                            Task { @MainActor in
                                BackupTransferStatus.shared.update(name: r.name,
                                                                   bytesSent: p.bytesSent)
                            }
                        })
                    }
                    logger.info("[Backup] uploaded to remote '\(r.name)'")
                    await MainActor.run {
                        BackupTransferStatus.shared.finish(name: r.name, error: nil)
                    }
                    out.append(.init(id: UUID(), folderName: r.name,
                                     destination: URL(fileURLWithPath: "\(r.name):\(r.path)"),
                                     error: nil,
                                     kind: r.backend, remotePath: r.path))
                } catch {
                    logger.error("[Backup] upload to '\(r.name)' failed: \(error.localizedDescription)")
                    await MainActor.run {
                        BackupTransferStatus.shared.finish(name: r.name,
                                                           error: error.localizedDescription)
                    }
                    out.append(.init(id: UUID(), folderName: r.name,
                                     destination: nil, error: error.localizedDescription,
                                     kind: r.backend, remotePath: r.path))
                }
            }
            return out
            }.value
        } onCancel: {
            cancelFlag.cancel()
        }
    }

    // MARK: - Reading packages back

    /// A `.minisbak` found inside a mounted destination.
    struct FoundPackage: Identifiable, Sendable {
        var id: URL { url }
        let url: URL
        let folderName: String
        let size: Int64
        let modified: Date
    }

    /// Outcome of scanning one destination asynchronously.
    /// [T-backup-recognize-existing-packages]
    struct PackageScanResult: Sendable {
        let packages: [FoundPackage]
        /// True when there is no usable root URL at all (mount never activated,
        /// permission denied, or the folder was removed while scanning). This
        /// is NOT the same as "the folder is reachable and simply has no
        /// backups" — the UI must not show the empty-folder message for it.
        let folderUnavailable: Bool
        static func unavailable() -> PackageScanResult {
            PackageScanResult(packages: [], folderUnavailable: true)
        }
    }

    /// The subfolder Minis' own visible storage ("On My iPhone → Minis Pro")
    /// keeps packages in. Sibling of `shared/` / `skills/` / `memory/` (see
    /// `BackupDelivery.backupsDirectoryName`).
    private static let packagesSubfolderName = "Backups"

    /// The pure directory read behind every destination listing. `nonisolated`
    /// so callers can run it on a detached task — enumerating a FileProvider
    /// folder (iCloud Drive, SMB, …) is blocking I/O and must never touch the
    /// main thread.
    ///
    /// [T-backup-recognize-existing-packages] It looks at the root itself AND
    /// at the bounded, known places where Minis stores packages below a picked
    /// folder:
    ///   1. `<root>/Backups/` — the folder the user picks as "Minis Pro" on
    ///      this iPhone is the app's visible storage root; its backups live in
    ///      the `Backups` child, not beside it. The old scan only read the
    ///      root's direct children, so it reported "No .minisbak files" while
    ///      Files clearly showed the backups inside.
    ///   2. `<root>/<name containing "minis">/Backups/` — when the picked
    ///      folder is the parent shown under "On My iPhone" / iCloud Drive.
    ///   3. The app's actual `Backups/` directory when it lies under `root`.
    ///
    /// Deliberately NOT a recursive walk of the whole tree: a user who picked
    /// iCloud Drive's root must not pay for enumerating every unrelated
    /// subfolder. Matching is case-insensitive (Files / iCloud may surface an
    /// uppercased extension); hidden and `.partial` scratch files are skipped.
    nonisolated static func scanPackages(in root: URL, folderName: String) -> [FoundPackage] {
        let fm = FileManager.default
        let packageSuffix = "." + BackupFormat.fileExtension.lowercased()
        var found: [FoundPackage] = []

        func collect(in directory: URL, names: [String]) {
            for name in names {
                // Hidden files: `.name.partial` (our in-flight scratch file),
                // `.DS_Store`, iCloud metadata, …
                guard !name.hasPrefix(".") else { continue }
                guard name.lowercased().hasSuffix(packageSuffix) else { continue }
                let url = directory.appendingPathComponent(name)
                let attrs = try? fm.attributesOfItem(atPath: url.path)
                // A directory whose name happens to end in .minisbak is not a
                // file we can hand to the importer.
                if (attrs?[.type] as? FileAttributeType) == .typeDirectory { continue }
                found.append(FoundPackage(
                    url: url,
                    folderName: folderName,
                    size: (attrs?[.size] as? Int64) ?? 0,
                    modified: (attrs?[.modificationDate] as? Date) ?? .distantPast))
            }
        }

        func subdirectoryNames(of directory: URL) -> [String]? {
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: directory.path, isDirectory: &isDir), isDir.boolValue else { return nil }
            return try? fm.contentsOfDirectory(atPath: directory.path)
        }

        guard let top = try? fm.contentsOfDirectory(atPath: root.path) else { return [] }
        collect(in: root, names: top)

        var scannedSubfolders = Set<String>()
        let backupsLower = packagesSubfolderName.lowercased()
        for name in top where !name.hasPrefix(".") {
            let lower = name.lowercased()
            let isBackups = lower == backupsLower
            let isMinisContainer = lower.contains("minis")
            guard isBackups || isMinisContainer else { continue }
            let sub = root.appendingPathComponent(name, isDirectory: true)
            guard let childNames = subdirectoryNames(of: sub) else { continue }
            scannedSubfolders.insert(sub.standardizedFileURL.path)
            collect(in: sub, names: childNames)
            guard isMinisContainer else { continue }
            // `Minis Pro/Backups/` when the parent of the app folder was picked.
            for childName in childNames where !childName.hasPrefix(".")
                && childName.lowercased() == backupsLower {
                let backupsDir = sub.appendingPathComponent(childName, isDirectory: true)
                guard !scannedSubfolders.contains(backupsDir.standardizedFileURL.path) else { continue }
                guard let names = subdirectoryNames(of: backupsDir) else { continue }
                scannedSubfolders.insert(backupsDir.standardizedFileURL.path)
                collect(in: backupsDir, names: names)
            }
        }

        // The app's real Backups directory, when the picked folder is an
        // ancestor of it on disk (the visible app folder or "On My iPhone").
        let ownBackups = BackupDelivery.backupsDirectory
        let ownPath = ownBackups.standardizedFileURL.path
        let rootPrefix = root.standardizedFileURL.path + "/"
        if ownPath.hasPrefix(rootPrefix), !scannedSubfolders.contains(ownPath),
           let names = subdirectoryNames(of: ownBackups) {
            collect(in: ownBackups, names: names)
        }

        return found.sorted {
            if $0.modified == $1.modified { return $0.url.lastPathComponent < $1.url.lastPathComponent }
            return $0.modified > $1.modified
        }
    }

    /// Async, off-main-thread scan of one destination.
    ///
    /// [T-backup-recognize-existing-packages] Two reasons the old listing came
    /// back empty for a Files/iCloud/On-My-iPhone folder that visibly held
    /// backups:
    ///   - The bookmark is resolved on a background task at launch for up to
    ///     several seconds (cold iCloud Drive was measured at ~5s). The restore
    ///     list read `resolvedURL` immediately, got nil, and showed "No
    ///     .minisbak files" without ever waiting or retrying.
    ///   - The directory read itself only looked at direct children (see
    ///     `scanPackages(in:folderName:)`).
    /// This waits for the in-flight activation, retries once if the first pass
    /// timed out, then enumerates on a detached task. The UI shows a distinct
    /// "unavailable" state instead of claiming the folder is empty.
    static func scanPackages(folderId: UUID) async -> PackageScanResult {
        let manager = MountedFoldersManager.shared
        await manager.ensureActiveForScan(id: folderId)
        guard let folder = manager.entries.first(where: { $0.id == folderId }),
              let root = manager.resolvedURL(for: folderId) else {
            let state = manager.activationStates[folderId].map { "\($0)" } ?? "not activated"
            logger.warning("[Backup] destination scan unavailable for id=\(folderId.uuidString.prefix(8)) state=\(state)")
            return .unavailable()
        }
        let folderName = folder.name
        let packages = await Task.detached(priority: .userInitiated) {
            Self.scanPackages(in: root, folderName: folderName)
        }.value
        logger.info("[Backup] scanned destination '\(folderName)': \(packages.count) package(s)")
        return PackageScanResult(packages: packages, folderUnavailable: false)
    }

    /// List the packages sitting in the selected destinations, newest first.
    ///
    /// Used by the restore screen so a user restoring onto a new device can
    /// pick straight off their NAS instead of hunting through the Files
    /// picker.
    ///
    /// Non-throwing by design: an unreachable mount contributes nothing rather
    /// than failing the whole listing, because the common case for multiple
    /// destinations is that some are offline.
    ///
    /// - Parameter folderId: when given, list only that destination.
    ///   [T-restore-destinations-first] The restore screen now browses ONE
    ///   destination at a time, and scanning every mount to then discard all
    ///   but one would make an offline share slow down a folder that is
    ///   perfectly reachable.
    static func listPackages(folderId: UUID? = nil) -> [FoundPackage] {
        var found: [FoundPackage] = []

        let folders = folderId.map { id in selectedFolders.filter { $0.id == id } }
            ?? selectedFolders
        for folder in folders {
            guard let root = MountedFoldersManager.shared.resolvedURL(for: folder.id) else {
                logger.info("[Backup] destination '\(folder.name)' is not currently available")
                continue
            }
            // Same scanner as the async restore list, so the debug RPC, the
            // destination detail screen and the restore screen agree.
            found.append(contentsOf: scanPackages(in: root, folderName: folder.name))
        }
        return found.sorted { $0.modified > $1.modified }
    }
}
