import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// Errors deliberately distinguish "not ours / not understood" from a
/// retryable I/O failure. None of them authorize deleting an existing tree.
enum R20RootfsInstallError: LocalizedError, Equatable {
    case inaccessible(errno: Int32, at: String)
    case incomplete(missing: String)
    case incompatible(found: String, expected: String)
    case unrecognizedExistingTree
    case insufficientSpace(required: Int64, available: Int64)
    case invalidRootfs(String)
    case transactionJournalUnreadable
    case transactionRecoveryDeferred

    var errorDescription: String? {
        switch self {
        case .inaccessible(let code, let at):
            return "RootFS is temporarily inaccessible (\(String(cString: strerror(code))) at \(at)); waiting for protected data or explicit maintenance."
        case .incomplete(let missing):
            return "RootFS is incomplete (missing \(missing)); the existing tree was preserved."
        case .incompatible(let found, let expected):
            return "RootFS architecture tag \(found) does not match \(expected); the existing tree was preserved."
        case .unrecognizedExistingTree:
            return "The existing RootFS path is not a recognized Minis RootFS; it was left untouched."
        case .insufficientSpace(let required, let available):
            return "Not enough free space to install RootFS safely (need \(required) bytes, have \(available) bytes); existing data was left untouched."
        case .invalidRootfs(let why):
            return "RootFS package validation failed: \(why)"
        case .transactionJournalUnreadable:
            return "RootFS install transaction journal is unreadable; no tree was changed."
        case .transactionRecoveryDeferred:
            return "RootFS transaction recovery needs manual inspection; both trees were preserved."
        }
    }
}

enum R20RootfsInstallResult: Equatable {
    case alreadyInstalled
    case installed
    case replacedPreservingOld(URL)
}

struct R20RootfsInstallHooks {
    /// Extract the already preflighted package into the supplied empty,
    /// same-volume staging directory.
    let extract: (URL) throws -> Void
    /// Validate required files, architecture and fakefs metadata. Called on
    /// the stage before any rename, and on the live target after rename.
    let verify: (URL) throws -> Void
}

/// Journaled root replacement. The old tree is only ever renamed to a unique
/// `.r20-rootfs-old-*` directory and is never deleted by this type. Staging and
/// replacement use same-volume renames under the RootFS parent directory.
struct R20RootfsInstallEngine {
    let rootURL: URL
    let journalURL: URL
    let expectedArch: String
    let minimumFreeBytes: Int64
    let fileManager: FileManager

    static let stagePrefix = ".r20-rootfs-stage-"
    static let oldPrefix = ".r20-rootfs-old-"
    static let rejectedPrefix = ".r20-rootfs-rejected-"
    static let ownerMarker = ".r20-rootfs-owner"

    init(rootURL: URL, journalURL: URL, expectedArch: String = "aarch64",
         minimumFreeBytes: Int64 = 16 * 1024 * 1024, fileManager: FileManager = .default) {
        self.rootURL = rootURL
        self.journalURL = journalURL
        self.expectedArch = expectedArch
        self.minimumFreeBytes = max(0, minimumFreeBytes)
        self.fileManager = fileManager
    }

    var parentURL: URL { rootURL.deletingLastPathComponent() }

    // MARK: - Journal

    func readJournal() throws -> R20RootfsTransactionRecord? {
        var st = stat()
        if lstat(journalURL.path, &st) != 0 {
            let code = errno
            if code == ENOENT { return nil }
            throw R20RootfsInstallError.inaccessible(errno: code, at: "transaction-journal")
        }
        guard (st.st_mode & mode_t(S_IFMT)) == mode_t(S_IFREG) else {
            throw R20RootfsInstallError.transactionJournalUnreadable
        }
        do {
            let data = try Data(contentsOf: journalURL)
            guard data.count > 0, data.count <= 64 * 1024 else {
                throw R20RootfsInstallError.transactionJournalUnreadable
            }
            return try JSONDecoder().decode(R20RootfsTransactionRecord.self, from: data)
        } catch let error as R20RootfsInstallError {
            throw error
        } catch {
            throw R20RootfsInstallError.transactionJournalUnreadable
        }
    }

    func writeJournal(_ record: R20RootfsTransactionRecord?) throws {
        if let record {
            let parent = journalURL.deletingLastPathComponent()
            try fileManager.createDirectory(at: parent, withIntermediateDirectories: true)
            let data = try JSONEncoder().encode(record)
            try data.write(to: journalURL, options: .atomic)
            // Best-effort durability for the rename ordering contract.
            let fd = open(journalURL.path, O_RDONLY | O_CLOEXEC)
            if fd >= 0 {
                _ = fsync(fd)
                close(fd)
            }
            let dirFD = open(parent.path, O_RDONLY | O_CLOEXEC)
            if dirFD >= 0 {
                _ = fsync(dirFD)
                close(dirFD)
            }
        } else {
            var st = stat()
            if lstat(journalURL.path, &st) == 0 {
                try fileManager.removeItem(at: journalURL)
            }
        }
    }

    // MARK: - Inspection helpers

    private func pathPresent(_ url: URL) -> Bool {
        var st = stat()
        if lstat(url.path, &st) == 0 { return true }
        return errno != ENOENT && errno != ENOTDIR
    }

    private func safeChild(_ name: String?, prefix: String) -> URL? {
        guard let name, name.hasPrefix(prefix),
              name.count > prefix.count,
              !name.contains("/"), !name.contains("\\"), name != ".", name != "..",
              !name.contains("\0") else { return nil }
        return parentURL.appendingPathComponent(name, isDirectory: true)
    }

    /// A tree is recognizable as a previous Minis RootFS when the fakefs
    /// backing pair (data + meta.db) is present as real entries. An arbitrary
    /// directory merely sharing the rootfs name is never eligible for repair.
    func isRecognizableExistingRootfs(_ url: URL) -> Bool {
        var rootStat = stat()
        guard lstat(url.path, &rootStat) == 0,
              (rootStat.st_mode & mode_t(S_IFMT)) == mode_t(S_IFDIR) else { return false }
        let data = url.appendingPathComponent("data", isDirectory: true)
        var dataStat = stat()
        guard lstat(data.path, &dataStat) == 0,
              (dataStat.st_mode & mode_t(S_IFMT)) == mode_t(S_IFDIR) else { return false }
        let meta = url.appendingPathComponent("meta.db", isDirectory: false)
        var metaStat = stat()
        guard lstat(meta.path, &metaStat) == 0,
              (metaStat.st_mode & mode_t(S_IFMT)) == mode_t(S_IFREG) else { return false }
        return true
    }

    func availableBytes(at url: URL) -> Int64? {
        var fs = statfs()
        if statfs(url.path, &fs) == 0 {
            let block = Int64(fs.f_bsize)
            let blocks = Int64(fs.f_bavail)
            if block > 0, blocks >= 0, blocks <= Int64.max / block {
                return blocks * block
            }
        }
        if let attrs = try? fileManager.attributesOfFileSystem(forPath: url.path),
           let free = attrs[.systemFreeSize] as? NSNumber {
            return free.int64Value
        }
        return nil
    }

    func requireFreeSpace(_ required: Int64) throws {
        let need = max(minimumFreeBytes, required)
        guard let available = availableBytes(at: parentURL) else {
            throw R20RootfsInstallError.inaccessible(errno: EIO, at: "disk-space")
        }
        guard available >= need else {
            throw R20RootfsInstallError.insufficientSpace(required: need, available: available)
        }
    }

    // MARK: - Owned stage cleanup

    private func removeOwnedStageIfOurs(_ stage: URL, transactionID: String) {
        guard safeChild(stage.lastPathComponent, prefix: Self.stagePrefix) != nil else { return }
        let marker = stage.appendingPathComponent(Self.ownerMarker, isDirectory: false)
        var st = stat()
        guard lstat(stage.path, &st) == 0,
              (st.st_mode & mode_t(S_IFMT)) == mode_t(S_IFDIR),
              lstat(marker.path, &st) == 0,
              (st.st_mode & mode_t(S_IFMT)) == mode_t(S_IFREG),
              let data = try? Data(contentsOf: marker),
              String(data: data, encoding: .utf8) == transactionID else { return }
        try? fileManager.removeItem(at: stage)
    }

    private func removeOwnerMarkerIfOurs(_ directory: URL, transactionID: String) {
        let marker = directory.appendingPathComponent(Self.ownerMarker, isDirectory: false)
        var st = stat()
        guard lstat(marker.path, &st) == 0,
              (st.st_mode & mode_t(S_IFMT)) == mode_t(S_IFREG),
              let data = try? Data(contentsOf: marker),
              String(data: data, encoding: .utf8) == transactionID else { return }
        try? fileManager.removeItem(at: marker)
    }

    // MARK: - Recovery

    /// Idempotent cold-start recovery. Never deletes a rootfs tree or an
    /// unrecognized directory. An unreadable journal/target leaves everything
    /// in place and returns `.waitForData`.
    @discardableResult
    func recover() -> R20RootfsRecoveryAction {
        let record: R20RootfsTransactionRecord?
        do {
            record = try readJournal()
        } catch {
            return .waitForData
        }
        guard let record else { return .none }
        guard safeChild(record.stageName, prefix: Self.stagePrefix) != nil else { return .waitForData }
        if record.hadOldTree {
            guard safeChild(record.oldTreeName, prefix: Self.oldPrefix) != nil else { return .waitForData }
        }
        if record.phase == .prepared {
            // prepared may still be extracting into the stage. The original
            // target is authoritative; never rename/restore over it.
            let current = R20RootfsInspection.inspect(root: rootURL, expectedArch: expectedArch)
            if current.isReady { return .keepCommittedNewTree(archiveOld: false) }
            if record.hadOldTree && !isRecognizableExistingRootfs(rootURL) {
                let oldURL = safeChild(record.oldTreeName, prefix: Self.oldPrefix)
                if oldURL.map(pathPresent) == true { return .waitForData }
            }
            return .none
        }
        let targetState = R20RootfsInspection.inspect(root: rootURL, expectedArch: expectedArch)
        let targetReady = targetState.isReady
        let targetPresent = pathPresent(rootURL)
        let oldURL = safeChild(record.oldTreeName, prefix: Self.oldPrefix)
        let oldPresent = oldURL.map(pathPresent) ?? false
        let action = R20RootfsRecovery.action(for: record, targetIsReadableReady: targetReady,
                                              targetPresent: targetPresent,
                                              oldTreePresent: oldPresent)
        switch action {
        case .none, .waitForData:
            return action
        case .keepCommittedNewTree:
            // Target is verified readable. Old quarantine (if any) stays.
            try? writeJournal(nil)
            return action
        case .restoreOldTree:
            guard let oldURL, oldPresent, !targetPresent else { return .waitForData }
            do {
                try fileManager.moveItem(at: oldURL, to: rootURL)
                try? writeJournal(nil)
                return .restoreOldTree
            } catch {
                return .waitForData
            }
        }
    }

    // MARK: - Install

    /// Installs only when missing, or transactionally replaces a recognizable
    /// incomplete/incompatible rootfs. The package is fully extracted and
    /// verified in a same-volume stage before the old target is renamed.
    @discardableResult
    func install(hooks: R20RootfsInstallHooks) throws -> R20RootfsInstallResult {
        let recovery = recover()
        guard recovery != .waitForData else {
            throw R20RootfsInstallError.transactionRecoveryDeferred
        }
        let state = R20RootfsInspection.inspect(root: rootURL, expectedArch: expectedArch)
        switch state {
        case .ready:
            return .alreadyInstalled
        case .inaccessible(let code, let at):
            throw R20RootfsInstallError.inaccessible(errno: code, at: at)
        case .missing:
            break
        case .incomplete(let missing):
            guard isRecognizableExistingRootfs(rootURL) else {
                throw R20RootfsInstallError.unrecognizedExistingTree
            }
            _ = missing
        case .incompatible(let found, let expected):
            guard isRecognizableExistingRootfs(rootURL) else {
                throw R20RootfsInstallError.unrecognizedExistingTree
            }
            _ = (found, expected)
        }

        var parentStat = stat()
        guard lstat(parentURL.path, &parentStat) == 0,
              (parentStat.st_mode & mode_t(S_IFMT)) == mode_t(S_IFDIR) else {
            throw R20RootfsInstallError.inaccessible(errno: ENOTDIR, at: "rootfs-parent")
        }

        let hadOld = !state.isMissing
        let tx = UUID().uuidString
        let stageName = Self.stagePrefix + tx
        let oldName: String? = hadOld ? Self.oldPrefix + tx : nil
        let stageURL = parentURL.appendingPathComponent(stageName, isDirectory: true)
        let oldURL = oldName.map { parentURL.appendingPathComponent($0, isDirectory: true) }

        var record = R20RootfsTransactionRecord(id: tx, phase: .prepared, hadOldTree: hadOld,
                                                oldTreeName: oldName, stageName: stageName)
        // This check happens before any rename or directory creation.
        try requireFreeSpace(minimumFreeBytes)
        try writeJournal(record)
        do {
            try fileManager.createDirectory(at: stageURL, withIntermediateDirectories: false)
            try Data(tx.utf8).write(to: stageURL.appendingPathComponent(Self.ownerMarker),
                                    options: .atomic)
            try hooks.extract(stageURL)
            let archURL = stageURL.appendingPathComponent(R20RootfsInspection.archTag, isDirectory: false)
            try Data((expectedArch + "\n").utf8).write(to: archURL, options: .atomic)
            try hooks.verify(stageURL)
        } catch {
            removeOwnedStageIfOurs(stageURL, transactionID: tx)
            try? writeJournal(nil)
            throw error
        }

        var oldMoved = false
        if hadOld, let oldURL {
            do {
                try fileManager.moveItem(at: rootURL, to: oldURL)
                oldMoved = true
            } catch {
                removeOwnedStageIfOurs(stageURL, transactionID: tx)
                try? writeJournal(nil)
                throw error
            }
            record = record.advanced(to: .oldMoved)
            do {
                try writeJournal(record)
            } catch {
                // Never continue without a durable oldMoved record.
                do {
                    try fileManager.moveItem(at: oldURL, to: rootURL)
                    removeOwnedStageIfOurs(stageURL, transactionID: tx)
                    try? writeJournal(nil)
                } catch {
                    // Both trees and the prepared journal stay for recovery.
                }
                throw error
            }
        }

        do {
            try fileManager.moveItem(at: stageURL, to: rootURL)
        } catch {
            if oldMoved, let oldURL, !pathPresent(rootURL) {
                do {
                    try fileManager.moveItem(at: oldURL, to: rootURL)
                    try? writeJournal(nil)
                } catch {
                    // Keep oldMoved journal and old tree for next-launch recovery.
                }
            }
            if !oldMoved { try? writeJournal(nil) }
            removeOwnedStageIfOurs(stageURL, transactionID: tx)
            throw error
        }
        removeOwnerMarkerIfOurs(rootURL, transactionID: tx)
        record = record.advanced(to: .installed)
        try? writeJournal(record)

        do {
            try hooks.verify(rootURL)
        } catch {
            // The stage passed verification but the live target did not. Keep
            // the rejected new tree, restore the old tree if we had one, and
            // leave both for inspection; never delete user data to hide it.
            let rejectedURL = parentURL.appendingPathComponent(Self.rejectedPrefix + tx,
                                                               isDirectory: true)
            if oldMoved, let oldURL, pathPresent(oldURL) {
                do {
                    try fileManager.moveItem(at: rootURL, to: rejectedURL)
                    try fileManager.moveItem(at: oldURL, to: rootURL)
                    try? writeJournal(nil)
                } catch {
                    // Journal remains installed/oldMoved; recovery preserves both.
                }
            } else if !hadOld {
                do {
                    try fileManager.moveItem(at: rootURL, to: rejectedURL)
                    try? writeJournal(nil)
                } catch {
                    // Leave journal for recovery.
                }
            }
            throw error
        }

        record = record.advanced(to: .verified)
        try? writeJournal(record)
        try? writeJournal(nil)
        if let oldURL { return .replacedPreservingOld(oldURL) }
        return .installed
    }
}
